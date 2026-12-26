import Accelerate
import Foundation
import MLX
import Synchronization

/// Precision the transformer layers run in. The STFT, masks and inverse STFT always stay in float32.
public enum ComputePrecision: String, Sendable, CaseIterable {
    case float32, float16, bfloat16
    /// bfloat16 maths with the linear layers' weights quantized to 8 or 4 bits (MLX affine, groups of 64).
    case int8, int4

    var dtype: DType {
        switch self {
        case .float32: .float32
        case .float16: .float16
        case .bfloat16, .int8, .int4: .bfloat16
        }
    }

    var bits: Int? {
        switch self {
        case .int8: 8
        case .int4: 4
        default: nil
        }
    }
}

/// What `ChunkSeparator` runs: BS-Roformer, or something simple for testing the code around it.
public protocol StemModel {
    /// `(batch, channels, samples)` in; `(batch, stems, channels, samples)` out, only the samples in `output` if given.
    func callAsFunction(_ audio: MLXArray, output: Range<Int>?) -> MLXArray
}

/// Runs BS-Roformer on one stretch of 44.1 kHz stereo at a time, for callers that schedule their own chunks.
public final class ChunkSeparator: @unchecked Sendable {
    public let config: BSRoformerConfig
    private let model: any StemModel

    public init(weights url: URL, config: BSRoformerConfig = .sw, precision: ComputePrecision = .float32) throws {
        self.config = config
        let dtype = precision.dtype
        var weights = try loadArrays(url: url).mapValues { $0.dtype == dtype ? $0 : $0.asType(dtype) }
        if let bits = precision.bits { weights = quantizeLinears(weights, bits: bits) }
        model = try BSRoformer(weights: weights, config: config)
    }

    /// Runs `model` in place of BS-Roformer.
    public init(config: BSRoformerConfig = .sw, model: any StemModel) {
        self.config = config
        self.model = model
    }

    public var stemCount: Int { config.instruments.count }

    /// Where the last `separate` call spent its time, in seconds.
    public struct Timing: Sendable {
        /// Scaling and copying the input in.
        public var prepare: Double
        /// Building MLX's lazy graph on the CPU.
        public var graph: Double
        /// Running the graph on the GPU (includes any wait for the GPU to be free).
        public var gpu: Double
        /// Copying the stems back out and undoing the scaling.
        public var readback: Double
        public var total: Double { prepare + graph + gpu + readback }
    }

    /// One chunk at a time: a stopping engine's last chunk can still be running as the next one starts.
    private let busy = NSLock()
    private let timing = Mutex(Timing(prepare: 0, graph: 0, gpu: 0, readback: 0))
    private let failureCount = Atomic<Int>(0)

    public var lastTiming: Timing { timing.withLock { $0 } }
    /// Chunks MLX couldn't compute (out of memory, a GPU error). They come back silent instead of
    /// crashing the app; callers watch this count and stop if it keeps rising.
    public var failures: Int { failureCount.load(ordering: .relaxed) }

    /// Separates `count` samples starting at each pointer. Returns the stems back to back,
    /// `[stem0 left, stem0 right, stem1 left, …]`, each `count` samples long.
    /// With `output`, returns only those samples of each stem (the model skips the rest of the work).
    public func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
                         output range: Range<Int>? = nil) -> [Float] {
        busy.lock()
        defer { busy.unlock() }
        let clock = ContinuousClock()
        let started = clock.now
        // The model was trained on mixes peaking at 0.9 or less; scale louder chunks down and undo it after.
        var peak: Float = 0, peakRight: Float = 0
        vDSP_maxmgv(left, 1, &peak, vDSP_Length(count))
        vDSP_maxmgv(right, 1, &peakRight, vDSP_Length(count))
        peak = max(peak, peakRight)
        var gain: Float = peak > 0.9 ? 0.9 / peak : 1

        var planar = [Float](repeating: 0, count: 2 * count)
        planar.withUnsafeMutableBufferPointer { buffer in
            vDSP_vsmul(left, 1, &gain, buffer.baseAddress!, 1, vDSP_Length(count))
            vDSP_vsmul(right, 1, &gain, buffer.baseAddress! + count, 1, vDSP_Length(count))
        }
        let padding = max(config.nFFT - count, 0)
        var mix = MLXArray(planar, [2, count])
        if padding > 0 { mix = MLX.padded(mix, widths: [0, [0, padding]]) }
        let prepared = clock.now
        var built = prepared, evaluated = prepared
        var values: [Float]
        do {
            values = try withError { error in
                let output = range.map { model(mix.expandedDimensions(axis: 0), output: $0)[0] }
                    ?? model(mix.expandedDimensions(axis: 0), output: nil)[0, 0..., 0..., 0 ..< count]
                built = clock.now
                eval(output)
                try error.check()   // there's nothing to read after a failure, and trying crashes
                evaluated = clock.now
                return output.asArray(Float.self)
            }
        } catch {
            failureCount.add(1, ordering: .relaxed)
            return [Float](repeating: 0, count: config.instruments.count * 2 * (range?.count ?? count))
        }
        if gain != 1 {
            var undo = 1 / gain
            vDSP_vsmul(values, 1, &undo, &values, 1, vDSP_Length(values.count))
        }
        let finished = clock.now
        timing.withLock {
            $0 = Timing(prepare: (prepared - started).seconds, graph: (built - prepared).seconds,
                        gpu: (evaluated - built).seconds, readback: (finished - evaluated).seconds)
        }
        return values
    }

    /// Whether the model can carry a stream on from one chunk to the next (`stream`).
    var canRemember: Bool { model is BSRoformer }
    func makeMemory() -> StreamMemory? { (model as? BSRoformer)?.makeMemory() }

    /// The next frames of a stream (see `BSRoformer.stream`): the stems' finished samples back to back, like
    /// `separate`. Nil if MLX failed; then `memory` is no longer any use.
    func stream(_ planar: [Float], settling: Int, lookahead: Int, limit: Int, memory: StreamMemory) -> [Float]? {
        guard let model = model as? BSRoformer else { return nil }
        busy.lock()
        defer { busy.unlock() }
        let clock = ContinuousClock()
        let started = clock.now
        // No scaling down here: the model's first layer evens out the level, and a gain that changed from
        // chunk to chunk would only get in the way.
        let audio = MLXArray(planar, [2, planar.count / 2])
        let prepared = clock.now
        var evaluated = prepared
        do {
            let values = try withError { error in
                let output = model.stream(audio, settling: settling, lookahead: lookahead, limit: limit, memory: memory)
                eval([output] + memory.arrays)
                try error.check()   // there's nothing to read after a failure, and trying crashes
                evaluated = clock.now
                return output.asArray(Float.self)
            }
            let finished = clock.now
            timing.withLock {
                // The graph is built and run block by block; building it is only about 2 ms.
                $0 = Timing(prepare: (prepared - started).seconds, graph: 0,
                            gpu: (evaluated - prepared).seconds, readback: (finished - evaluated).seconds)
            }
            return values
        } catch {
            failureCount.add(1, ordering: .relaxed)
            return nil
        }
    }

    /// Runs one step of `plan` on near-silence, which compiles the kernels it needs.
    public func warmUp(_ plan: StreamingPlan) {
        let streaming = StreamingSeparator(separator: self, plan: plan)
        let silence = [Float](repeating: 1e-4, count: plan.latency)
        streaming.append(left: silence, right: silence)
        _ = streaming.process()
    }

    /// Frees MLX's buffer cache (call when separation pauses for a while).
    public func releaseCache() { Memory.clearCache() }
}

/// How live separation slices the incoming stream.
///
/// Each chunk feeds the model `context` samples ending `lookahead` samples after the stretch it
/// emits, so the model hears what comes next before committing to a stem. Consecutive emissions
/// overlap by `crossfade` samples, which are blended so chunk seams don't click. From a sample
/// arriving to its stems being ready takes `latency` samples plus the time the model takes.
///
/// A plan with `settling` gives the model only the last `settling` samples, the new ones and the lookahead:
/// what it made of the `context` before them is remembered from earlier chunks. That's several times less
/// work, so the steps can be short. The longer it settles, the more of what followed was known when it was
/// remembered, and the closer the result is to starting from scratch every time. Its chunks join up by
/// themselves, without a crossfade.
public struct StreamingPlan: Sendable, Hashable, CustomStringConvertible {
    public var context: Int
    public var step: Int
    public var lookahead: Int
    public var crossfade: Int
    /// Nil to remember nothing.
    public var settling: Int?

    public init(context: Int, step: Int, lookahead: Int, crossfade: Int = 2_048) {
        precondition(step > 0 && lookahead >= 0 && crossfade >= 0 && context >= step + lookahead + crossfade)
        self.context = context
        self.step = step
        self.lookahead = lookahead
        self.crossfade = crossfade
    }

    /// Plan in seconds at 44.1 kHz.
    public static func seconds(context: Double, step: Double, lookahead: Double, crossfade: Double = 0.05) -> StreamingPlan {
        let rate = StreamingSeparator.sampleRate
        return StreamingPlan(context: Int(context * rate), step: Int(step * rate), lookahead: Int(lookahead * rate),
                             crossfade: Int(crossfade * rate))
    }

    /// A plan that remembers, in seconds at 44.1 kHz.
    public static func remembering(_ context: Double, step: Double, lookahead: Double, settling: Double) -> StreamingPlan {
        var plan = seconds(context: context, step: step, lookahead: lookahead, crossfade: 0)
        plan.settling = Int(settling * StreamingSeparator.sampleRate)
        return plan
    }

    public var latency: Int { step + crossfade + lookahead }

    public var description: String {
        let s = { (n: Int) in String(format: "%.2f", Double(n) / StreamingSeparator.sampleRate) }
        return "context \(s(context)) step \(s(step)) lookahead \(s(lookahead)) " + (settling.map { "settling \(s($0))" } ?? "xfade \(s(crossfade))")
    }
}

/// Separates an endless 44.1 kHz stereo stream in fixed steps.
///
/// Not thread-safe: append and process from one thread.
public final class StreamingSeparator: @unchecked Sendable {
    public static let sampleRate = 44_100.0

    public let separator: ChunkSeparator
    public private(set) var plan: StreamingPlan

    /// Input history. `history[0]` is absolute sample `origin`.
    private var historyLeft: [Float] = []
    private var historyRight: [Float] = []
    private var origin = 0
    private var received = 0
    private var emitted = 0
    /// The previous chunk's estimate of the next `crossfade` samples, per output channel.
    private var tail: [[Float]] = []
    private let fadeIn: [Float]
    /// What the model remembers of the stream (plans that remember only).
    private var memory: StreamMemory?

    public init(separator: ChunkSeparator, plan: StreamingPlan) {
        self.separator = separator
        self.plan = plan
        fadeIn = (0..<plan.crossfade).map { Float($0 + 1) / Float(plan.crossfade + 1) }
    }

    /// Stems plus the dry mix: `[stem0 L, stem0 R, …, mix L, mix R]`.
    public var outputChannels: Int { separator.stemCount * 2 + 2 }

    /// Samples received but not yet emitted.
    public var pending: Int { received - emitted }

    /// True once there's enough audio for the next step.
    public var canProcess: Bool { received - emitted >= plan.latency }

    public func append(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        historyLeft.append(contentsOf: UnsafeBufferPointer(start: left, count: count))
        historyRight.append(contentsOf: UnsafeBufferPointer(start: right, count: count))
        received += count
    }

    public func append(left: [Float], right: [Float]) {
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in append(left: l.baseAddress!, right: r.baseAddress!, count: min(l.count, r.count)) }
        }
    }

    /// Forgets everything (a new track, a seek).
    public func reset() {
        historyLeft.removeAll(keepingCapacity: true)
        historyRight.removeAll(keepingCapacity: true)
        origin = 0
        received = 0
        emitted = 0
        tail = []
        memory = nil
    }

    /// Longest stretch one chunk may emit when catching up: whatever leaves the model two seconds
    /// of past context.
    private var maximumStep: Int {
        max(plan.step, plan.context - plan.lookahead - plan.crossfade - Int(2 * Self.sampleRate))
    }

    /// Runs the model once and returns the next stretch of every output channel: `plan.step`
    /// samples, or more (up to `maximumStep`) when audio has piled up because the model fell
    /// behind, so a slow GPU costs latency rather than dropouts. Call only when `canProcess`.
    public func process() -> [[Float]] {
        precondition(canProcess)
        if let settling = plan.settling, separator.canRemember { return processRemembering(settling: settling) }
        let step = min(max(plan.step, received - emitted - plan.lookahead - plan.crossfade), maximumStep)
        let fade = plan.crossfade
        let end = emitted + step + fade + plan.lookahead
        // Early in a stream there's less history than a full context. Pad it with silence so every
        // chunk costs the same: a short first chunk would finish quickly and set up an underrun
        // when the next, longer one doesn't.
        let start = end - plan.context
        let count = plan.context
        // Only the emitted stretch and its crossfade tail are used, so only those are computed.
        let wanted = (emitted - start) ..< (emitted - start + step + fade)
        let stems: [Float]
        if start >= origin {
            let offset = start - origin
            stems = historyLeft.withUnsafeBufferPointer { l in
                historyRight.withUnsafeBufferPointer { r in
                    separator.separate(left: l.baseAddress! + offset, right: r.baseAddress! + offset, count: count, output: wanted)
                }
            }
        } else {
            let padding = [Float](repeating: 0, count: origin - start)
            let left = padding + historyLeft[0 ..< end - origin], right = padding + historyRight[0 ..< end - origin]
            stems = left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in
                    separator.separate(left: l.baseAddress!, right: r.baseAddress!, count: count, output: wanted)
                }
            }
        }

        let channels = outputChannels
        var output = [[Float]](repeating: [], count: channels)
        var nextTail = [[Float]](repeating: [], count: channels)
        for c in 0..<(channels - 2) {
            let base = c * wanted.count
            var block = Array(stems[base ..< base + step])
            if tail.count == channels {
                // Blend the previous chunk's estimate into this one.
                for i in 0..<fade { block[i] = tail[c][i] + (block[i] - tail[c][i]) * fadeIn[i] }
            }
            output[c] = block
            nextTail[c] = Array(stems[base + step ..< base + step + fade])
        }
        let mixStart = emitted - origin
        output[channels - 2] = Array(historyLeft[mixStart ..< mixStart + step])
        output[channels - 1] = Array(historyRight[mixStart ..< mixStart + step])
        tail = nextTail
        emitted += step
        dropHistory(before: emitted + plan.latency - plan.context)
        return output
    }

    /// `process` for a plan that remembers.
    private func processRemembering(settling: Int) -> [[Float]] {
        let config = separator.config
        let hop = config.hop, overlap = config.nFFT - hop
        // Every sample is covered by nFFT / hop windows, so the first ones begin before the stream does.
        let start = emitted == 0 ? -overlap : emitted
        let lookahead = max(0, plan.lookahead / hop - overlap / hop)
        // A step at a time, always the same size, because MLX can only reuse its buffers for the same shapes.
        // If the model has fallen behind, as many steps as there are, up to three seconds.
        let ready = (received - start - overlap) / hop - lookahead
        let step = max(1, plan.step / hop)
        let finished = step * max(1, min(ready / step, Int(3 * Self.sampleRate) / hop / step))
        let settling = settling / hop, first = start - settling * hop
        let count = (settling + finished + lookahead) * hop + overlap

        var planar = [Float](repeating: 0, count: 2 * count)
        let silence = max(0, -first), from = max(0, first) - origin
        planar.replaceSubrange(silence ..< count, with: historyLeft[from ..< from + count - silence])
        planar.replaceSubrange(count + silence ..< 2 * count, with: historyRight[from ..< from + count - silence])

        let memory = self.memory ?? separator.makeMemory()!
        let stems = separator.stream(planar, settling: settling, lookahead: lookahead, limit: plan.context / hop, memory: memory)
        self.memory = stems == nil ? nil : memory

        let length = finished * hop, early = emitted - start, emitting = length - early
        var output = (0 ..< outputChannels - 2).map { c in
            stems.map { Array($0[c * length + early ..< (c + 1) * length]) } ?? [Float](repeating: 0, count: emitting)
        }
        let mix = emitted - origin
        output.append(Array(historyLeft[mix ..< mix + emitting]))
        output.append(Array(historyRight[mix ..< mix + emitting]))
        emitted += emitting
        dropHistory(before: emitted - settling * hop)
        return output
    }

    /// Drops input the next chunk won't need.
    private func dropHistory(before sample: Int) {
        let keepFrom = max(origin, sample)
        let drop = keepFrom - origin
        if drop > 44_100 {
            historyLeft.removeFirst(drop)
            historyRight.removeFirst(drop)
            origin = keepFrom
        }
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

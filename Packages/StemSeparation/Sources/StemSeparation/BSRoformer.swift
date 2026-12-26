import Foundation
import MLX

/// Hyper-parameters of a BS-Roformer checkpoint.
public struct BSRoformerConfig: Sendable {
    public var dim = 256
    public var depth = 12
    public var channels = 2
    public var timeTransformerDepth = 1
    public var freqTransformerDepth = 1
    public var dimHead = 64
    public var heads = 8
    public var maskEstimatorDepth = 2
    public var mlpExpansion = 4
    public var nFFT = 2048
    public var hop = 512
    /// STFT frames per inference chunk (the checkpoint's inference dim_t minus one).
    public var chunkFrames = 800
    public var freqsPerBand: [Int]
    /// Output order of the mask estimators.
    public var instruments: [String]

    /// The 62 bands both published checkpoints use.
    static let standardBands = Array(repeating: 2, count: 24) + Array(repeating: 4, count: 12)
        + Array(repeating: 12, count: 8) + Array(repeating: 24, count: 8)
        + Array(repeating: 48, count: 8) + [128, 129]

    /// BS-Roformer SW by jarredou: six stems, 62 bands.
    public static let sw = BSRoformerConfig(freqsPerBand: standardBands,
                                            instruments: ["bass", "drums", "other", "vocals", "guitar", "piano"])

    /// MVSep Mega v1 by ZFTurbo: 53 instrument categories. They overlap (drums also holds kick, snare,
    /// hh and toms; vocal holds lead-vocal and back-vocal; guitar the electric and acoustic ones), and
    /// most are silent in any one song.
    public static let mega53 = BSRoformerConfig(mlpExpansion: 2, chunkFrames: 1100, freqsPerBand: standardBands, instruments: [
        "accordion", "acoustic-guitar", "back-vocal", "banjo", "bass", "bassoon", "bells", "bowed_strings", "brass",
        "cello", "clarinet", "congas", "digital-piano", "dobro", "double-bass", "drums", "electric-guitar", "flute",
        "french-horn", "glockenspiel", "guitar", "harmonica", "harp", "harpsichord", "hh", "keys", "kick", "lead-vocal",
        "mandolin", "marimba", "oboe", "organ", "percussion", "piano", "saxophone", "sitar", "snare", "strings", "synth",
        "tambourine", "timpani", "toms", "triangle", "trombone", "trumpet", "tuba", "ukulele", "viola", "violin", "vocal",
        "wind", "wind-chimes", "woodwind",
    ])
}

/// Weights keyed by the mlx-audio-separator naming scheme (see `BSRoformerWeights`).
typealias Weights = [String: MLXArray]

enum ModelError: LocalizedError {
    case missingWeight(String)
    var errorDescription: String? {
        switch self {
        case .missingWeight(let key): "The stem model is incomplete (missing \(key))."
        }
    }
}

private func weight(_ weights: Weights, _ key: String) throws -> MLXArray {
    guard let value = weights[key] else { throw ModelError.missingWeight(key) }
    return value
}

// MARK: - Quantization

/// Columns per scale and offset in quantized weights.
let quantizationGroupSize = 64

/// Swaps every linear layer's weight whose input size divides into groups for MLX's affine quantized
/// form: the packed `.weight` plus `.qscales` and `.qbiases`. The few that don't divide keep full precision.
func quantizeLinears(_ weights: Weights, bits: Int) -> Weights {
    var result = weights
    for (key, value) in weights where key.hasSuffix(".weight") && value.ndim == 2 && value.dim(1) % quantizationGroupSize == 0 {
        let prefix = key.dropLast(".weight".count)
        let packed = quantized(value, groupSize: quantizationGroupSize, bits: bits)
        result[key] = packed.wq
        result["\(prefix).qscales"] = packed.scales
        result["\(prefix).qbiases"] = packed.biases
    }
    eval(Array(result.values))
    return result
}

// MARK: - Fused kernels

// Each of these is several element-wise kernels over a large tensor; compiled, MLX fuses them into one
// pass (bit-identical, about 11% off a chunk for the GELU). Traced on first use; the separator runs one
// chunk at a time, so they're never first traced on two threads at once.
private let fusedL2Norm: @Sendable (MLXArray, MLXArray) -> MLXArray = compile(shapeless: true) { x, gain in
    x / maximum(sqrt(sum(x * x, axis: -1, keepDims: true)), 1e-12) * gain
}

private let fusedGelu: @Sendable (MLXArray) -> MLXArray = compile(shapeless: true) { h in
    0.5 * h * (1 + erf(h / Float(2).squareRoot()))
}

// MARK: - Layers

private struct Linear {
    let weight: MLXArray
    let bias: MLXArray?
    /// Set when `weight` is packed by `quantizeLinears`.
    let quantization: (scales: MLXArray, biases: MLXArray?, bits: Int)?

    init(_ w: Weights, _ prefix: String, bias: Bool = true) throws {
        let stored = try StemSeparation.weight(w, "\(prefix).weight")
        if let scales = w["\(prefix).qscales"] {
            // Packed into 32-bit words: (out, in · bits / 32), with one scale per group of inputs.
            let inputs = scales.dim(1) * quantizationGroupSize
            quantization = (scales, w["\(prefix).qbiases"], stored.dim(1) * 32 / inputs)
            weight = stored
        } else {
            quantization = nil
            weight = stored.T
        }
        self.bias = bias ? try StemSeparation.weight(w, "\(prefix).bias") : nil
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        if let quantization {
            let y = quantizedMM(x, weight, scales: quantization.scales, biases: quantization.biases,
                                transpose: true, groupSize: quantizationGroupSize, bits: quantization.bits)
            if let bias { return y + bias }
            return y
        }
        if let bias { return addMM(bias, x, weight) }
        return matmul(x, weight)
    }
}

/// `x / max(‖x‖, ε) · √dim · γ` (lucidrains' RMSNorm, which is an L2 norm in disguise).
private struct L2Norm {
    let gain: MLXArray

    init(_ w: Weights, _ prefix: String) throws {
        let gamma = try weight(w, "\(prefix).weight")
        gain = gamma * Float(gamma.dim(0)).squareRoot()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { fusedL2Norm(x, gain) }
}

/// The keys and values one attention layer keeps from the frames before a chunk (before the rotary embedding).
/// They're kept in 8 bits, chunk by chunk, and only joined up and unpacked while the layer runs: a few seconds
/// of all twelve layers would otherwise take more memory than the model.
private final class AttentionMemory {
    private struct Packed {
        let frames: Int
        /// Keys then values: the packed numbers, their scales and their offsets.
        let parts: [MLXArray]
    }

    private var chunks: [Packed] = []
    private var new: [MLXArray] = []

    var arrays: [MLXArray] { chunks.flatMap(\.parts) }

    /// Everything remembered followed by the new frames, and how many frames were remembered.
    func extend(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray, Int) {
        new = [keys, values]
        guard !chunks.isEmpty else { return (keys, values, 0) }
        let joined = (0..<6).map { part in concatenated(chunks.map { $0.parts[part] }, axis: 2) }
        let all = (0..<2).map { i in
            let old = dequantized(joined[3 * i], scales: joined[3 * i + 1], biases: joined[3 * i + 2],
                                  groupSize: quantizationGroupSize, bits: 8)
            return concatenated([old.asType(new[i].dtype), new[i]], axis: 2)
        }
        return (all[0], all[1], chunks.reduce(0) { $0 + $1.frames })
    }

    /// Remembers the first `count` of the new frames, and forgets the oldest chunks beyond `limit` frames.
    func keep(_ count: Int, limit: Int) {
        chunks.append(Packed(frames: count, parts: new.flatMap { array in
            let packed = quantized(array[0..., 0..., ..<count], groupSize: quantizationGroupSize, bits: 8)
            return [packed.wq, packed.scales, packed.biases!]
        }))
        new = []
        var total = chunks.reduce(0) { $0 + $1.frames }
        while total > limit, chunks.count > 1 { total -= chunks.removeFirst().frames }
    }
}

private struct Attention {
    let norm: L2Norm
    let toQKV: Linear
    let toGates: Linear
    let toOut: Linear
    let heads: Int
    let dimHead: Int

    init(_ w: Weights, _ prefix: String, heads: Int, dimHead: Int) throws {
        norm = try L2Norm(w, "\(prefix).norm")
        toQKV = try Linear(w, "\(prefix).to_qkv", bias: false)
        toGates = try Linear(w, "\(prefix).to_gates")
        toOut = try Linear(w, "\(prefix).to_out.layers.0", bias: false)
        self.heads = heads
        self.dimHead = dimHead
    }

    /// With `memory`, also attends to what it holds from before `input`, and leaves `input`'s own there.
    func callAsFunction(_ input: MLXArray, memory: AttentionMemory? = nil) -> MLXArray {
        let batch = input.dim(0), length = input.dim(1)
        let x = norm(input)
        // (b, n, 3·h·d) → 3 × (b, h, n, d)
        let qkv = toQKV(x).reshaped(batch, length, 3, heads, dimHead).transposed(2, 0, 3, 1, 4)
        let (keys, values, before) = memory?.extend(keys: qkv[1], values: qkv[2]) ?? (qkv[1], qkv[2], 0)
        // Interleaved rotary embeddings, as rotary-embedding-torch applies them. Only the distance between
        // two frames matters, so counting from the oldest one remembered keeps the angles small.
        let q = RoPE(qkv[0], dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: before)
        let k = RoPE(keys, dimensions: dimHead, traditional: true, base: 10_000, scale: 1, offset: 0)
        var out = scaledDotProductAttention(queries: q, keys: k, values: values,
                                            scale: 1 / Float(dimHead).squareRoot(), mask: nil)
        // Per-head sigmoid gates: (b, n, h) → (b, h, n, 1).
        let gates = sigmoid(toGates(x)).transposed(0, 2, 1).expandedDimensions(axis: -1)
        out = (out * gates).transposed(0, 2, 1, 3).reshaped(batch, length, heads * dimHead)
        return toOut(out)
    }
}

private struct FeedForward {
    let norm: L2Norm
    let up: Linear
    let down: Linear

    init(_ w: Weights, _ prefix: String) throws {
        norm = try L2Norm(w, "\(prefix).net.layers.0")
        up = try Linear(w, "\(prefix).net.layers.1")
        down = try Linear(w, "\(prefix).net.layers.4")
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        // Exact (erf) GELU, matching PyTorch's default.
        down(fusedGelu(up(norm(x))))
    }
}

private struct Transformer {
    let layers: [(attention: Attention, feedForward: FeedForward)]

    init(_ w: Weights, _ prefix: String, depth: Int, config: BSRoformerConfig) throws {
        layers = try (0..<depth).map { i in
            (try Attention(w, "\(prefix).layers_\(i).attn", heads: config.heads, dimHead: config.dimHead),
             try FeedForward(w, "\(prefix).layers_\(i).ff"))
        }
    }

    func callAsFunction(_ input: MLXArray, memory: ArraySlice<AttentionMemory>? = nil) -> MLXArray {
        var x = input
        for (i, layer) in layers.enumerated() {
            x = layer.attention(x, memory: memory.map { $0[$0.startIndex + i] }) + x
            x = layer.feedForward(x) + x
        }
        return x
    }
}

/// One small MLP per band, ending in a GLU.
private struct MaskEstimator {
    let bands: [(first: Linear, last: Linear)]

    init(_ w: Weights, _ prefix: String, bandCount: Int) throws {
        bands = try (0..<bandCount).map { i in
            (try Linear(w, "\(prefix).to_freqs_\(i).layers.0"), try Linear(w, "\(prefix).to_freqs_\(i).layers.2"))
        }
    }

    /// (b, t, bands, dim) → (b, t, Σ band inputs)
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let outputs = bands.enumerated().map { i, mlp in
            let h = mlp.last(tanh(mlp.first(x[.ellipsis, i, 0...])))
            let halves = h.split(parts: 2, axis: -1)
            return halves[0] * sigmoid(halves[1])
        }
        return concatenated(outputs, axis: -1)
    }
}

// MARK: - Model

/// What a stream leaves in the model for its next chunk.
final class StreamMemory {
    /// One per time-attention layer.
    fileprivate let attention: [AttentionMemory]
    /// The last frames' share of the samples the next ones finish: (stems · channels, nFFT − hop).
    fileprivate var overlap: MLXArray?

    fileprivate init(layers: Int) { attention = (0..<layers).map { _ in AttentionMemory() } }

    /// Everything to compute along with a chunk, or the graph would grow with the stream.
    var arrays: [MLXArray] { attention.flatMap(\.arrays) + [overlap].compactMap { $0 } }
}

/// Band-Split RoFormer (Lu et al., 2023) for music source separation, ported from
/// mlx-audio-separator's MLX implementation (MIT).
final class BSRoformer: StemModel {
    let config: BSRoformerConfig
    private let spectral: SpectralTransform
    private let bandSplit: [(norm: L2Norm, linear: Linear)]
    private let bandSplitPoints: [Int]
    private let blocks: [(time: Transformer, freq: Transformer)]
    private let finalNorm: L2Norm
    private let maskEstimators: [MaskEstimator]
    private let computeType: DType

    init(weights w: Weights, config: BSRoformerConfig) throws {
        self.config = config
        computeType = try weight(w, "final_norm.weight").dtype
        spectral = SpectralTransform(nFFT: config.nFFT, hop: config.hop)
        let bandInputs = config.freqsPerBand.map { $0 * 2 * config.channels }
        var points: [Int] = []
        var total = 0
        for width in bandInputs.dropLast() { total += width; points.append(total) }
        bandSplitPoints = points
        bandSplit = try bandInputs.indices.map { i in
            (try L2Norm(w, "band_split.to_features_\(i).norm"), try Linear(w, "band_split.to_features_\(i).linear"))
        }
        blocks = try (0..<config.depth).map { i in
            (try Transformer(w, "layers_\(i).time_transformer", depth: config.timeTransformerDepth, config: config),
             try Transformer(w, "layers_\(i).freq_transformer", depth: config.freqTransformerDepth, config: config))
        }
        finalNorm = try L2Norm(w, "final_norm")
        maskEstimators = try config.instruments.indices.map {
            try MaskEstimator(w, "mask_estimators_\($0)", bandCount: bandInputs.count)
        }
    }

    /// (batch, channels, samples) → (batch, stems, channels, samples), or only the samples in `output`
    /// (then (batch, stems, channels, output.count)): the transformer still sees every frame, but the
    /// masks and the inverse transform run only on the frames that reach those samples.
    func callAsFunction(_ audio: MLXArray, output: Range<Int>? = nil) -> MLXArray {
        let batch = audio.dim(0), channels = audio.dim(1), length = audio.dim(2)
        let spectrum = spectral.stft(audio.reshaped(batch * channels, length))
        let frames = spectrum.dim(1)

        // Frames whose window touches the requested samples (the STFT is centred: frame f covers
        // samples f·hop − nFFT/2 ..< f·hop + nFFT/2).
        let range = output ?? 0 ..< length
        let half = config.nFFT / 2, hop = config.hop
        let f0 = max(0, (range.lowerBound + half - config.nFFT + hop) / hop)
        let f1 = min(frames, (range.upperBound - 1 + half) / hop + 1)
        let separated = separate(spectrum, batch: batch, used: f0 ..< f1)
        return spectral.istft(separated, firstFrame: f0, totalFrames: frames, samples: range)
            .reshaped(batch, config.instruments.count, channels, range.count)
    }

    func makeMemory() -> StreamMemory { StreamMemory(layers: config.depth * config.timeTransformerDepth) }

    /// The next frames of a stream. `audio` is (channels, samples): the frames' windows, end to end. They are
    ///  - `settling` frames that have come out already, but are only now remembered for good, having since
    ///    been seen with more of what follows them;
    ///  - the new frames, which come back as (stems, channels, frames · hop) samples, starting where the
    ///    first one's window does;
    ///  - `lookahead` frames that only show what comes next.
    /// As many of the oldest frames as there are new ones go into `memory`, and up to `limit` stay there. The
    /// rest must be sent again.
    func stream(_ audio: MLXArray, settling: Int, lookahead: Int, limit: Int, memory: StreamMemory) -> MLXArray {
        let channels = audio.dim(0)
        let spectrum = spectral.frames(of: audio)
        let new = spectrum.dim(1) - settling - lookahead
        let separated = separate(spectrum, batch: 1, used: settling ..< settling + new, memory: memory)
        for layer in memory.attention { layer.keep(new, limit: limit) }
        let (samples, overlap) = spectral.overlapAdd(separated, onto: memory.overlap)
        memory.overlap = overlap
        return samples.reshaped(config.instruments.count, channels, new * config.hop)
    }

    /// Spectrum of the mix, (b·c, t, f) → spectra of the stems for the frames in `used`, (b·s·c, used, f).
    private func separate(_ spectrum: MLXArray, batch: Int, used range: Range<Int>, memory: StreamMemory? = nil) -> MLXArray {
        let channels = config.channels, bins = config.nFFT / 2 + 1
        let frames = spectrum.dim(1), used = range.count
        let real = spectrum.realPart(), imag = spectrum.imaginaryPart()
        // Features (b, t, f·c·2) ordered [freq][channel][re, im].
        // The transformer runs in the weights' precision; the STFT and masking stay in float32.
        let features = stacked([real, imag], axis: -1)
            .reshaped(batch, channels, frames, bins, 2)
            .transposed(0, 2, 3, 1, 4)
            .reshaped(batch, frames, bins * channels * 2)
            .asType(computeType)

        // Band split → (b, t, bands, dim)
        let splits = split(features, indices: bandSplitPoints, axis: -1)
        var x = stacked(zip(splits, bandSplit).map { $1.linear($1.norm($0)) }, axis: -2)

        let bands = x.dim(2), dim = config.dim
        for (index, block) in blocks.enumerated() {
            // Attend across time within each band, then across bands within each frame.
            var y = x.transposed(0, 2, 1, 3).reshaped(batch * bands, frames, dim)
            y = block.time(y, memory: memory?.attention.dropFirst(index * config.timeTransformerDepth))
            x = y.reshaped(batch, bands, frames, dim).transposed(0, 2, 1, 3)
            // The last frequency transformer works frame by frame, so it only needs the used frames.
            let last = index == blocks.count - 1
            if last { x = x[0..., range] }
            let count = last ? used : frames
            y = block.freq(x.reshaped(batch * count, bands, dim))
            x = y.reshaped(batch, count, bands, dim)
            // One block at a time, or the unpacked memories of several wait for the GPU at once (0.6 GB more).
            if memory != nil { eval(x) }
        }
        x = finalNorm(x)

        // Complex masks (b, s, t, f, c, 2) applied to the mixture spectrum (b, 1, t, f, c).
        let stems = config.instruments.count
        let masks = stacked(maskEstimators.map { $0(x) }, axis: 1)
            .reshaped(batch, stems, used, bins, channels, 2)
            .asType(.float32)
        let maskReal = masks[.ellipsis, 0], maskImag = masks[.ellipsis, 1]
        let mixReal = real.reshaped(batch, channels, frames, bins)[0..., 0..., range].transposed(0, 2, 3, 1).expandedDimensions(axis: 1)
        let mixImag = imag.reshaped(batch, channels, frames, bins)[0..., 0..., range].transposed(0, 2, 3, 1).expandedDimensions(axis: 1)
        let outReal = mixReal * maskReal - mixImag * maskImag
        let outImag = mixReal * maskImag + mixImag * maskReal

        // (b, s, t, f, c) → (b·s·c, t, f) for the inverse transform.
        let toFrames = { (part: MLXArray) in
            part.transposed(0, 1, 4, 2, 3).reshaped(batch * stems * channels, used, bins)
        }
        return toFrames(outReal) + toFrames(outImag) * MLXArray(real: 0, imaginary: 1)
    }
}

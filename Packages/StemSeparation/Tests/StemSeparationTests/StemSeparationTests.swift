import AVFoundation
import Foundation
import MLX
import Testing
@testable import StemSeparation

/// Model tests need local files:
///   STEM_SW_CHECKPOINT  BS-Roformer-SW.ckpt
///   STEM_SW_SAFETENSORS mlx-audio-separator's converted weights (reference for the converter)
///   STEM_SW_PARITY      folder with clip.wav and ref/clip_(<stem>)_BS-Roformer-SW.wav from the Python CLI
///   BEAT_PARITY         folder with <name>.audio (mono, 44.1 kHz) and <name>.ref (the probabilities Beat This! gives
///                       for its frames, beats then first beats), both raw float32
@Suite(.serialized) struct StemSeparationTests {
    nonisolated static let env = ProcessInfo.processInfo.environment
    nonisolated static let checkpoint = env["STEM_SW_CHECKPOINT"].map(URL.init(fileURLWithPath:))
    nonisolated static let reference = env["STEM_SW_SAFETENSORS"].map(URL.init(fileURLWithPath:))
    nonisolated static let parity = env["STEM_SW_PARITY"].map(URL.init(fileURLWithPath:))
    nonisolated static let beatParity = env["BEAT_PARITY"].map(URL.init(fileURLWithPath:))

    @Test(.enabled(if: beatParity != nil)) func beatsMatchThePythonModel() throws {
        let model = try BeatModel()
        let clips = try FileManager.default.contentsOfDirectory(at: Self.beatParity!, includingPropertiesForKeys: nil)
        for clip in clips where clip.pathExtension == "audio" {
            func floats(_ url: URL) throws -> [Float] { try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
            let audio = try floats(clip), reference = try floats(clip.deletingPathExtension().appendingPathExtension("ref"))
            _ = model(audio)
            let started = ContinuousClock.now
            let (beats, firsts) = try #require(model(audio))
            let errors = zip(beats + firsts, reference).map { Swift.abs($0 - $1) }
            print(clip.lastPathComponent, "\(ContinuousClock.now - started)", "worst", errors.max()!, "mean", errors.reduce(0, +) / Float(errors.count))
            #expect(beats.count * 2 == reference.count)
            #expect(errors.max()! < 0.05)
        }
    }

    @Test func stftRoundTripIsLossless() {
        let transform = SpectralTransform(nFFT: 2048, hop: 512)
        for length in [44_100, 409_600, 5_000] {
            let signal = MLXRandom.uniform(low: -1, high: 1, [2, length])
            let restored = transform.istft(transform.stft(signal), length: length)
            let error = abs(restored - signal).max().item(Float.self)
            #expect(error < 1e-4, "length \(length): max error \(error)")
        }
    }

    @Test func stftMatchesFramingConvention() {
        // center=True: frame 0 is centred on sample 0, so a lone impulse there lands in frame 0 only.
        let transform = SpectralTransform(nFFT: 2048, hop: 512)
        var samples = [Float](repeating: 0, count: 8_192)
        samples[4_096] = 1
        let spectrum = transform.stft(MLXArray(samples, [1, 8_192]))
        #expect(spectrum.shape == [1, 17, 1025])
        let energy = abs(spectrum).sum(axis: -1)[0].asArray(Float.self)
        #expect(energy.firstIndex(of: energy.max()!) == 8)
    }

    /// Without attention across time, frames don't depend on each other, so a stream that lines everything up
    /// gives exactly what one pass over the whole clip does, whatever its steps.
    @Test(arguments: [(0.0, 0.1), (0.2, 0.1), (0.2, 0.0)]) func rememberingLinesUpWithOnePass(settling: Double, lookahead: Double) throws {
        let model = try BSRoformer(weights: Self.randomWeights(acrossTime: false), config: Self.small)
        let clip = (0..<2).map { _ in (0..<66_150).map { _ in Float.random(in: -0.5...0.5) } }
        let whole = model(MLXArray(clip[0] + clip[1], [1, 2, clip[0].count]))[0].reshaped(4, clip[0].count)
        let streaming = StreamingSeparator(separator: ChunkSeparator(config: Self.small, model: model),
                                           plan: .remembering(0.5, step: 0.15, lookahead: lookahead, settling: settling))
        var output = [[Float]](repeating: [], count: 6)
        // A pile-up in the middle, as when the model falls behind.
        for piece in [0 ..< 9_000, 9_000 ..< 20_000, 20_000 ..< 50_000, 50_000 ..< 66_150] {
            streaming.append(left: Array(clip[0][piece]), right: Array(clip[1][piece]))
            while streaming.canProcess { for (c, block) in streaming.process().enumerated() { output[c] += block } }
        }
        let count = output[0].count
        #expect(count > 40_000 && output.allSatisfy { $0.count == count })
        #expect(output[4] == Array(clip[0].prefix(count)) && output[5] == Array(clip[1].prefix(count)))
        for c in 0..<4 {
            // One pass mirrors the clip before its start, where a stream has silence.
            let error = abs(MLXArray(output[c])[2_048...] - whole[c][2_048 ..< count]).max().item(Float.self)
            #expect(error < 1e-3, "channel \(c): max error \(error)")
        }
    }

    /// What's remembered has to reach the frames after it, and not beyond the plan's context.
    @Test func rememberingReachesBackAsFarAsTheContext() throws {
        let model = try BSRoformer(weights: Self.randomWeights(acrossTime: true), config: Self.small)
        func last(changing sample: Int) -> [Float] {
            var clip = (0..<88_200).map { sin(Float($0) * 0.05) * 0.3 }
            for i in sample ..< sample + 4_410 { clip[i] = -clip[i] * 2 }
            let streaming = StreamingSeparator(separator: ChunkSeparator(config: Self.small, model: model),
                                               plan: .remembering(0.5, step: 0.1, lookahead: 0.1, settling: 0))
            var output: [Float] = []
            for start in stride(from: 0, to: clip.count, by: 441) {
                streaming.append(left: Array(clip[start ..< start + 441]), right: Array(clip[start ..< start + 441]))
                if streaming.canProcess { output = streaming.process()[0] }
            }
            return output
        }
        #expect(last(changing: 60_000) != last(changing: 61_000))
        // Two blocks deep, a change can be passed on once, so it takes twice the context to be forgotten.
        #expect(last(changing: 10_000) == last(changing: 11_000))
    }

    static let small: BSRoformerConfig = {
        var config = BSRoformerConfig(freqsPerBand: [25, 100, 900], instruments: ["one", "two"])
        config.dim = 64
        config.depth = 2
        config.dimHead = 64
        config.heads = 2
        config.mlpExpansion = 2
        return config
    }()

    static func randomWeights(acrossTime: Bool) -> [String: MLXArray] {
        let c = small, inner = c.heads * c.dimHead, hidden = c.dim * c.mlpExpansion
        var weights: [String: MLXArray] = ["final_norm.weight": MLXArray.ones([c.dim])]
        func linear(_ name: String, _ inputs: Int, _ outputs: Int, bias: Bool = true) {
            weights["\(name).weight"] = MLXRandom.normal([outputs, inputs]) / Float(inputs).squareRoot()
            if bias { weights["\(name).bias"] = MLXArray.zeros([outputs]) }
        }
        for (i, bins) in c.freqsPerBand.enumerated() {
            weights["band_split.to_features_\(i).norm.weight"] = MLXArray.ones([bins * 4])
            linear("band_split.to_features_\(i).linear", bins * 4, c.dim)
            for stem in c.instruments.indices {
                linear("mask_estimators_\(stem).to_freqs_\(i).layers.0", c.dim, hidden)
                linear("mask_estimators_\(stem).to_freqs_\(i).layers.2", hidden, bins * 8)
            }
        }
        for block in 0..<c.depth {
            for axis in ["time", "freq"] {
                let prefix = "layers_\(block).\(axis)_transformer.layers_0"
                weights["\(prefix).attn.norm.weight"] = MLXArray.ones([c.dim])
                linear("\(prefix).attn.to_qkv", c.dim, inner * 3, bias: false)
                linear("\(prefix).attn.to_gates", c.dim, c.heads)
                linear("\(prefix).attn.to_out.layers.0", inner, c.dim, bias: false)
                if axis == "time", !acrossTime { weights["\(prefix).attn.to_out.layers.0.weight"] = MLXArray.zeros([c.dim, inner]) }
                weights["\(prefix).ff.net.layers.0.weight"] = MLXArray.ones([c.dim])
                linear("\(prefix).ff.net.layers.1", c.dim, hidden)
                linear("\(prefix).ff.net.layers.4", hidden, c.dim)
            }
        }
        return weights
    }

    @Test func chunkStartsCoverTheTail() {
        #expect(StemSplitter.chunkStarts(length: 882_000, chunk: 409_600, step: 352_800) == [0, 352_800, 472_400])
        #expect(StemSplitter.chunkStarts(length: 409_600, chunk: 409_600, step: 352_800) == [0])
    }

    @Test func overlapAddStreamsTheSameAsAWholeBuffer() throws {
        let (length, chunk, step, outputs) = (10_000, 1_500, 1_200, 3)
        var chunks: [Int: [Float]] = [:]
        let window = StemSplitter.hamming(chunk)
        for start in StemSplitter.chunkStarts(length: length, chunk: chunk, step: step) {
            chunks[start] = (0..<(outputs * chunk)).map { i in Float.random(in: -1...1) * window[i % chunk] }
        }
        // Reference: accumulate everything, then normalise.
        var sums = [[Float]](repeating: [Float](repeating: 0, count: length), count: outputs)
        var weights = [Float](repeating: 0, count: length)
        for (start, values) in chunks {
            for s in 0..<outputs { for i in 0..<chunk { sums[s][start + i] += values[s * chunk + i] } }
            for i in 0..<chunk { weights[start + i] += window[i] }
        }
        let expected = sums.map { sum in sum.indices.map { sum[$0] / max(weights[$0], 1e-10) * 0.5 } }

        var streamed = [[Float]](repeating: [], count: outputs)
        var next = 0
        try StemSplitter.overlapAdd(length: length, chunk: chunk, step: step, outputs: outputs, gain: 0.5, progress: { _ in },
                                    emit: { start, block in
                                        #expect(start == next)
                                        next = start + block[0].count
                                        for s in 0..<outputs { streamed[s] += block[s] }
                                    }, windowed: { chunks[$0]! })
        #expect(next == length)
        for s in 0..<outputs {
            let worst = zip(streamed[s], expected[s]).map { abs($0 - $1) }.max() ?? 0
            #expect(worst < 1e-5, "output \(s): \(worst)")
        }
    }

    /// STEM_MEGA_SAFETENSORS (converted weights) and STEM_MEGA_PARITY (clip.wav plus
    /// ref/clip_(<stem>)_mega53.wav from mlx-audio-separator) compare MVSep Mega with the Python port.
    nonisolated static let megaWeights = env["STEM_MEGA_SAFETENSORS"].map(URL.init(fileURLWithPath:))
    nonisolated static let megaParity = env["STEM_MEGA_PARITY"].map(URL.init(fileURLWithPath:))

    @Test(.enabled(if: megaWeights != nil && megaParity != nil), .timeLimit(.minutes(10)))
    func megaSeparationMatchesPython() throws {
        let splitter = try StemSplitter(weights: Self.megaWeights!, config: .mega53)
        let mix = try Self.read(Self.megaParity!.appendingPathComponent("clip.wav"))
        let clock = ContinuousClock(), start = clock.now
        let stems = try splitter.separate(left: mix[0], right: mix[1])
        print("Separated \(mix[0].count) samples into \(stems.count) stems in \(clock.now - start)")
        var compared = 0
        for stem in stems {
            let expected = try Self.read(Self.megaParity!.appendingPathComponent("ref/clip_(\(stem.name))_mega53.wav"))
            var energy = 0.0
            for channel in expected { for sample in channel { energy += Double(sample) * Double(sample) } }
            let level = 10 * log10(energy / Double(expected[0].count * 2) + 1e-20)
            guard level > -60 else { continue }   // near-silent categories: the ratio means nothing
            let sdr = Self.sdr(reference: expected, estimate: [stem.left, stem.right])
            print("  \(stem.name): \(String(format: "%.1f", sdr)) dB vs Python (level \(String(format: "%.0f", level)) dB)")
            #expect(sdr > 30, "\(stem.name) differs from the Python reference")
            compared += 1
        }
        #expect(compared >= 5)
    }

    @Test func keyMappingMatchesReference() {
        let cases = [
            "band_split.to_features.3.0.gamma": "band_split.to_features_3.norm.weight",
            "band_split.to_features.3.1.bias": "band_split.to_features_3.linear.bias",
            "layers.4.0.layers.0.0.to_qkv.weight": "layers_4.time_transformer.layers_0.attn.to_qkv.weight",
            "layers.4.1.layers.0.0.to_out.0.weight": "layers_4.freq_transformer.layers_0.attn.to_out.layers.0.weight",
            "layers.4.1.layers.0.1.net.0.gamma": "layers_4.freq_transformer.layers_0.ff.net.layers.0.weight",
            "layers.4.1.layers.0.1.net.4.bias": "layers_4.freq_transformer.layers_0.ff.net.layers.4.bias",
            "mask_estimators.5.to_freqs.61.0.2.weight": "mask_estimators_5.to_freqs_61.layers.2.weight",
            "final_norm.gamma": "final_norm.weight",
        ]
        for (torch, mlx) in cases {
            #expect(StemSplitter.mlxName(forTorchKey: torch, hasLinearTransformers: false) == mlx)
        }
        #expect(StemSplitter.mlxName(forTorchKey: "layers.0.0.layers.0.0.rotary_embed.freqs", hasLinearTransformers: false) == nil)
    }

    @Test(.enabled(if: checkpoint != nil && reference != nil), .timeLimit(.minutes(5)))
    func checkpointConversionMatchesPython() throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("sw-\(UUID()).safetensors")
        defer { try? FileManager.default.removeItem(at: output) }
        let count = try StemSplitter.convertCheckpoint(Self.checkpoint!, to: output)
        let ours = try loadArrays(url: output)
        let theirs = try loadArrays(url: Self.reference!)
        #expect(count == theirs.count)
        #expect(Set(ours.keys) == Set(theirs.keys))
        var worst: Float = 0
        for (key, value) in theirs {
            guard let mine = ours[key] else { continue }
            #expect(mine.shape == value.shape, "\(key)")
            worst = max(worst, abs(mine - value).max().item(Float.self))
        }
        #expect(worst == 0)
    }

    @Test(.enabled(if: reference != nil && parity != nil), .timeLimit(.minutes(5)))
    func separationMatchesPython() throws {
        let splitter = try StemSplitter(weights: Self.reference!)
        let mix = try Self.read(Self.parity!.appendingPathComponent("clip.wav"))
        let clock = ContinuousClock(), start = clock.now
        let stems = try splitter.separate(left: mix[0], right: mix[1])
        print("Separated \(mix[0].count) samples in \(clock.now - start)")
        for stem in stems {
            let expected = try Self.read(Self.parity!.appendingPathComponent("ref/clip_(\(stem.name))_BS-Roformer-SW.wav"))
            let sdr = Self.sdr(reference: expected, estimate: [stem.left, stem.right])
            print("  \(stem.name): \(String(format: "%.1f", sdr)) dB vs Python")
            #expect(sdr > 40, "\(stem.name) differs from the Python reference")
        }
    }

    // MARK: Helpers

    static func read(_ url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        return (0..<Int(buffer.format.channelCount)).map { Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: frames)) }
    }

    static func sdr(reference: [[Float]], estimate: [[Float]]) -> Double {
        var signal = 0.0, noise = 0.0
        for c in 0..<2 {
            let n = min(reference[c].count, estimate[c].count)
            for i in 0..<n {
                let r = Double(reference[c][i]), e = Double(estimate[c][i])
                signal += r * r
                noise += (r - e) * (r - e)
            }
        }
        return 10 * log10(signal / max(noise, 1e-20))
    }
}

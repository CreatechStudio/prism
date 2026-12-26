import Foundation
import MLX

/// Beat This! (Foscarin, Schlüter and Widmer, 2024), the small model: how much each moment of a song sounds like
/// a beat, and like the first beat of a bar. Ported from https://github.com/CPJKU/beat_this (MIT). The weights
/// are its `small0` checkpoint in half precision, and come with the package.
public final class BeatModel: @unchecked Sendable {
    /// Samples from one frame to the next, at 44.1 kHz (50 frames a second).
    public static let hop = 882
    /// Samples each frame is worked out from, half of them on either side of it.
    public static let window = 2_048

    private let hann: MLXArray
    private let melFilters: MLXArray
    private let melNorm: BatchNorm
    private let stem: Convolution
    private let blocks: [(acrossPitch: (Attention, FeedForward), acrossTime: (Attention, FeedForward), convolution: Convolution)]
    private let project: Linear
    private let layers: [(Attention, FeedForward)]
    private let norm: L2Norm
    private let head: Linear

    public init() throws {
        guard let url = Bundle.module.url(forResource: "BeatThis-small0", withExtension: "safetensors") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let w = try loadArrays(url: url).mapValues { $0.asType(.float32) }
        func pair(_ attention: String, _ feedForward: String, heads: Int) throws -> (Attention, FeedForward) {
            (try Attention(w, attention, heads: heads, dimHead: 32), try FeedForward(w, feedForward))
        }
        hann = MLXArray((0..<Self.window).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(Self.window)) })
        melFilters = Self.melFilters()
        melNorm = try BatchNorm(w, "frontend.stem.bn1d")
        stem = Convolution(weight: try weight(w, "frontend.stem.conv2d.weight"), norm: try BatchNorm(w, "frontend.stem.bn2d"))
        blocks = try (0..<3).map { i in
            let prefix = "frontend.blocks.\(i)", heads = 1 << i
            return (try pair("\(prefix).partial.attnF", "\(prefix).partial.ffF", heads: heads),
                    try pair("\(prefix).partial.attnT", "\(prefix).partial.ffT", heads: heads),
                    Convolution(weight: try weight(w, "\(prefix).conv2d.weight"), norm: try BatchNorm(w, "\(prefix).norm")))
        }
        project = try Linear(w, "frontend.linear")
        layers = try (0..<6).map { try pair("transformer_blocks.layers.\($0).0", "transformer_blocks.layers.\($0).1", heads: 4) }
        norm = try L2Norm(w, "transformer_blocks.norm")
        head = try Linear(w, "task_heads.beat_downbeat_lin")
    }

    /// How likely each frame is to be a beat, and the first beat of a bar. `audio` is mono at 44.1 kHz, and the
    /// frames are every whole window in it. Nil if MLX failed.
    public func callAsFunction(_ audio: [Float]) -> (beats: [Float], firsts: [Float])? {
        let frames = (audio.count - Self.window) / Self.hop + 1
        return try? withError { error in
            let windows = asStrided(MLXArray(audio), [frames, Self.window], strides: [Self.hop, 1])
            let output = sigmoid(run(logMel(windows)))
            eval(output)
            try error.check()   // there's nothing to read after a failure, and trying crashes
            let values = output.asArray(Float.self)
            return (Array(values[..<frames]), Array(values[frames...]))
        }
    }

    /// (frames, window) samples → (frames, 128) mel bands. The model was trained at 22.05 kHz with windows of 1,024:
    /// the lower half of this spectrum is the same one, twice as strong.
    private func logMel(_ windows: MLXArray) -> MLXArray {
        let spectrum = abs(rfft(windows * hann, axis: -1))[0..., ..<513] / 64
        return log1p(1_000 * matmul(spectrum, melFilters))
    }

    /// (frames, 128) → (2, frames) logits.
    private func run(_ mel: MLXArray) -> MLXArray {
        let frames = mel.dim(0)
        var x = stem(melNorm(mel).T.expandedDimensions(axis: -1))   // (pitch, frames, channels) from here on
        for block in blocks {
            // Attend across pitch within each frame, then across time within each pitch.
            x = Self.attend(x.transposed(1, 0, 2), block.acrossPitch).transposed(1, 0, 2)
            x = block.convolution(Self.attend(x, block.acrossTime))
        }
        x = project(x.transposed(1, 2, 0).reshaped(frames, -1)).expandedDimensions(axis: 0)
        for layer in layers { x = Self.attend(x, layer) }
        let logits = head(norm(x))[0]
        // The first beat of a bar is a beat too.
        return stacked([logits.sum(axis: -1), logits[0..., 1]])
    }

    private static func attend(_ x: MLXArray, _ layer: (attention: Attention, feedForward: FeedForward)) -> MLXArray {
        let y = x + layer.attention(x)
        return y + layer.feedForward(y)
    }

    /// Triangles on the Slaney mel scale from 30 Hz to 11 kHz, as torchaudio makes them: (513 bins, 128 bands).
    private static func melFilters() -> MLXArray {
        let bands = 128, breakpoint = 1_000.0, linear = 200.0 / 3, step = log(6.4) / 27
        func mel(_ hz: Double) -> Double { hz < breakpoint ? hz / linear : breakpoint / linear + log(hz / breakpoint) / step }
        func hertz(_ mel: Double) -> Double {
            mel < breakpoint / linear ? mel * linear : breakpoint * exp(step * (mel - breakpoint / linear))
        }
        let low = mel(30), high = mel(11_000)
        let edges = (0..<bands + 2).map { hertz(low + (high - low) * Double($0) / Double(bands + 1)) }
        let filters = (0..<513).flatMap { bin in
            let hz = Double(bin) * 22_050 / 1_024
            return (0..<bands).map { band in
                let rise = (hz - edges[band]) / (edges[band + 1] - edges[band])
                let fall = (edges[band + 2] - hz) / (edges[band + 2] - edges[band + 1])
                return Float(max(0, min(rise, fall)))
            }
        }
        return MLXArray(filters, [513, bands])
    }
}

/// Batch normalisation once trained: a gain and an offset per channel.
private struct BatchNorm {
    let gain: MLXArray
    let offset: MLXArray

    init(_ w: Weights, _ prefix: String) throws {
        gain = try weight(w, "\(prefix).weight") / sqrt(try weight(w, "\(prefix).running_var") + 1e-5)
        offset = try weight(w, "\(prefix).bias") - gain * weight(w, "\(prefix).running_mean")
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { x * gain + offset }
}

/// (pitch, frames, channels) → fewer pitches and more channels.
private struct Convolution {
    /// (out, pitch, time, in)
    let weight: MLXArray
    let norm: BatchNorm

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        fusedGelu(norm(conv2d(x.expandedDimensions(axis: 0), weight, stride: [weight.dim(1), 1], padding: [0, 1])[0]))
    }
}

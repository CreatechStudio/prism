import AVFoundation
import MLX
import StemSeparation
import Testing

/// Stands in for BS-Roformer: the first stem is the whole mix, and the rest are silent.
nonisolated struct Echo: StemModel {
    func callAsFunction(_ audio: MLXArray, output: Range<Int>?) -> MLXArray {
        let wanted = output.map { audio[0..., 0..., $0] } ?? audio
        let mix = wanted.expandedDimensions(axis: 1)
        return concatenated([mix] + (1..<stemCount).map { _ in MLXArray.zeros(like: mix) }, axis: 1)
    }
}

/// An `Echo` that sometimes asks the GPU for more memory than any Mac has.
nonisolated final class Failing: StemModel {
    private let fails: (Int) -> Bool
    private var chunk = 0

    /// `fails` gets the number of the chunk, from 0.
    init(when fails: @escaping (Int) -> Bool) { self.fails = fails }

    func callAsFunction(_ audio: MLXArray, output: Range<Int>?) -> MLXArray {
        defer { chunk += 1 }
        let echo = Echo()(audio, output: output)
        guard fails(chunk) else { return echo }
        let row = MLXArray.ones([1, 1 << 20]), column = MLXArray.ones([1 << 20, 1])
        return echo + (row + column).sum()
    }
}

nonisolated let stemCount = BSRoformerConfig.sw.instruments.count

extension ChunkSeparator {
    nonisolated static var echo: ChunkSeparator { ChunkSeparator(model: Echo()) }
}

extension StreamingPlan {
    /// Short steps, so live tests don't take long.
    nonisolated static let quick = StreamingPlan(context: 44_100, step: 8_820, lookahead: 4_410, crossfade: 1_024)
}

/// An output device, and an app to tap, that only move when told to.
nonisolated final class TestDevice: AudioIO, @unchecked Sendable {
    let sampleRate: Double
    let outputDeviceName = "Test"
    let outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    var deviceID: AudioObjectID { outputDeviceID }
    static let frames = 512
    private var render: ProcessTap.Render?

    init(sampleRate: Double = 44_100) { self.sampleRate = sampleRate }

    func start(_ render: @escaping ProcessTap.Render) { self.render = render }
    func stop() { render = nil }

    /// One callback: takes the app's sound and gives back what the speakers would play, left and right.
    @discardableResult
    func turn(left: [Float]? = nil, right: [Float]? = nil) -> (left: [Float], right: [Float]) {
        let frames = Self.frames
        var played = [Float](repeating: 0, count: frames * 2)
        let heard = left.map { left in (0..<frames * 2).map { $0 % 2 == 0 ? left[$0 / 2] : (right ?? left)[$0 / 2] } }
        played.withUnsafeMutableBytes { bytes in
            var output = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            if let heard { heard.withUnsafeBufferPointer { render?($0.baseAddress, 2, &output, frames) } } else { render?(nil, 1, &output, frames) }
        }
        return ((0..<frames).map { played[$0 * 2] }, (0..<frames).map { played[$0 * 2 + 1] })
    }
}

/// Sound whose every sample says where it is, so what comes out can be traced to the exact sample that went in.
nonisolated enum Ruler {
    static let length = 44_100 * 60
    static func sample(at index: Int) -> Float { Float(Double(index + 1) / Double(length) * 0.9) }
    static func index(of sample: Float) -> Int { Int((Double(sample) / 0.9 * Double(length)).rounded()) - 1 }
    static func block(_ number: Int) -> [Float] { (0..<TestDevice.frames).map { sample(at: number * TestDevice.frames + $0) } }
}

nonisolated enum TestFile {
    /// A WAV file; `sample` gives each frame's value in each channel.
    static func make(in folder: URL, rate: Double = 44_100, channels: Int = 2, seconds: Double,
                     sample: (_ frame: Int, _ channel: Int) -> Float) throws -> URL {
        let url = folder.appending(path: "\(UUID().uuidString).wav")
        let layout = AVAudioChannelLayout(layoutTag: channels == 6 ? kAudioChannelLayoutTag_MPEG_5_1_A
            : channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo)!
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let count = Int(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = buffer.frameCapacity
        for c in 0..<channels { for i in 0..<count { buffer.floatChannelData![c][i] = sample(i, c) } }
        try file.write(from: buffer)
        file.close()
        return url
    }

    static func ruler(in folder: URL, seconds: Double) throws -> URL {
        try make(in: folder, seconds: seconds) { frame, _ in Ruler.sample(at: frame) }
    }
}

/// A folder that goes away with the test.
nonisolated final class TestFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "PrismTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }

    /// Every file in it, by name.
    var files: [String] {
        (FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { !$0.hasDirectoryPath }.map(\.lastPathComponent).sorted()
    }
}

/// Repeats `step` until `done`, and fails the test if that takes too long.
func keepGoing(until done: () -> Bool, pause: Duration = .milliseconds(1), _ step: () -> Void = {},
               sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while !done() {
        try #require(ContinuousClock.now < deadline, "Took too long", sourceLocation: sourceLocation)
        step()
        try await Task.sleep(for: pause)
    }
}

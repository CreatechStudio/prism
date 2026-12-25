import AVFoundation
import Foundation
import StemSeparation

/// Reads an audio file as 44.1 kHz stereo, a stretch at a time.
nonisolated final class AudioFileReader {
    struct Unreadable: LocalizedError {
        let name: String
        var errorDescription: String? { "Prism couldn't open “\(name)”. It may be damaged, protected, or in a format macOS can't play." }
    }

    /// Seconds.
    let duration: Double
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let target = AVAudioFormat(standardFormatWithSampleRate: StreamingSeparator.sampleRate, channels: 2)!

    init(_ url: URL) throws {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
            throw Unreadable(name: url.lastPathComponent)
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        // Surround would otherwise lose its centre channel, where the vocals usually are.
        converter.downmix = file.processingFormat.channelCount > 2
        self.file = file
        self.converter = converter
        duration = Double(file.length) / file.processingFormat.sampleRate
    }

    func seek(to seconds: Double) {
        file.framePosition = min(max(0, AVAudioFramePosition(seconds * file.processingFormat.sampleRate)), file.length)
        converter.reset()
    }

    /// The next `count` samples of each channel; fewer only at the end of the file.
    func read(_ count: Int) throws -> [[Float]] {
        let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(count))!
        nonisolated(unsafe) var readError: (any Error)?
        var error: NSError?
        converter.convert(to: output, error: &error) { packets, status in
            let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(packets, 4_096))!
            do {
                if file.framePosition < file.length { try file.read(into: input) }
            } catch {
                readError = error
            }
            status.pointee = input.frameLength > 0 ? .haveData : .endOfStream
            return input.frameLength > 0 ? input : nil
        }
        if let error = readError ?? error { throw error }
        return (0..<2).map { Array(UnsafeBufferPointer(start: output.floatChannelData![$0], count: Int(output.frameLength))) }
    }
}

/// A file going through the separator, one step at a time, exactly as long as the file. Nothing has to
/// happen in real time, so it always uses the cleanest plan.
nonisolated final class FileStream {
    private let reader: AudioFileReader
    private let streaming: StreamingSeparator
    private var received = 0
    private var emitted = 0
    private var ended = false
    /// Set when the model couldn't compute a step (it comes back silent).
    private(set) var failed = false

    var duration: Double { reader.duration }

    init(reader: AudioFileReader, separator: ChunkSeparator) {
        self.reader = reader
        streaming = StreamingSeparator(separator: separator, plan: LatencyMode.studio.plan)
    }

    func seek(to seconds: Double) {
        reader.seek(to: seconds)
        streaming.reset()
        received = 0
        emitted = 0
        ended = false
    }

    /// The next stretch of every stem and the dry mix (`StreamingSeparator`'s channel order), or nil at the end.
    func next() throws -> [[Float]]? {
        let missing = streaming.plan.latency - streaming.pending
        if missing > 0 {
            let block = ended ? [[], []] : try reader.read(missing)
            received += block[0].count
            if block[0].count < missing {
                // Past the end, silence pushes the last of the song through the model's lookahead.
                ended = true
                let silence = [Float](repeating: 0, count: missing - block[0].count)
                streaming.append(left: block[0] + silence, right: block[1] + silence)
            } else {
                streaming.append(left: block[0], right: block[1])
            }
        }
        if ended && emitted >= received { return nil }
        let failures = streaming.separator.failures
        let output = streaming.process()
        failed = streaming.separator.failures != failures
        let count = min(output[0].count, received - emitted)
        emitted += output[0].count
        return count < output[0].count ? output.map { Array($0[0..<count]) } : output
    }
}

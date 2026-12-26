import Accelerate
import AVFoundation
import Foundation
import Synchronization

/// What a saved song is called.
nonisolated struct Song: Sendable, Hashable {
    var title: String
    var artist = ""
    /// Seconds, if the player says.
    var duration: Double?

    /// Players don't always report the same duration twice.
    func isSame(as other: Song) -> Bool { title == other.title && artist == other.artist }

    private var folderName: String { Self.fileName(artist.isEmpty ? title : "\(artist) - \(title)") }

    /// `<folder>/<Artist - Title>/<Title> - <Version>.m4a`
    func url(_ version: Preset, in folder: URL) -> URL {
        folder.appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("\(Self.fileName(title)) - \(version.title).m4a")
    }

    /// Safe as one path component, and short enough (in bytes) with a version added.
    static func fileName(_ text: String, maxBytes: Int = 200) -> String {
        var name = text.replacing(/[\/:\p{Cc}]/, with: "-").trimmingCharacters(in: .whitespaces)
        if name.hasPrefix(".") { name = "_" + name.dropFirst() }
        while name.utf8.count > maxBytes { name.removeLast() }
        return name.isEmpty ? "Untitled" : name
    }
}

/// Writes the chosen versions of one song, side by side, from separated audio. The files stay in a temporary
/// folder until `save`, so the library only ever holds finished songs.
nonisolated final class MixWriter {
    private var files: [Preset: AVAudioFile] = [:]
    private let stems: [String]
    private let scratch: URL
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    private(set) var frames = 0

    var seconds: Double { Double(frames) / 44_100 }
    var isEmpty: Bool { files.isEmpty }

    init(_ versions: [Preset], stems: [String]) throws {
        self.stems = stems
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("Unsung-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        for version in versions {
            files[version] = try AVAudioFile(forWriting: temporary(version), settings: [
                AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                AVEncoderBitDepthHintKey: 16,
            ])
        }
    }

    deinit { try? FileManager.default.removeItem(at: scratch) }

    private func temporary(_ version: Preset) -> URL { scratch.appendingPathComponent("\(version.id).m4a") }

    /// Stops writing any version that isn't in `versions`.
    func keep(only versions: Set<Preset>) { files = files.filter { versions.contains($0.key) } }

    /// `block` is every stem's left and right, then the dry mix's.
    func write(_ block: [[Float]], range: Range<Int>) throws {
        guard !range.isEmpty else { return }
        let count = vDSP_Length(range.count)
        for (version, file) in files {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(range.count))!
            buffer.frameLength = buffer.frameCapacity
            for side in 0..<2 {
                let mix = buffer.floatChannelData![side]
                vDSP_vclr(mix, 1, count)
                func add(_ channel: [Float], gain: Float) {
                    var gain = gain
                    channel.withUnsafeBufferPointer { vDSP_vsma($0.baseAddress! + range.lowerBound, 1, &gain, mix, 1, mix, 1, count) }
                }
                if version == .original {
                    add(block[stems.count * 2 + side], gain: 1)
                } else {
                    for (i, stem) in stems.enumerated() where version.gain(of: stem) > 0 {
                        add(block[i * 2 + side], gain: version.gain(of: stem))
                    }
                }
            }
            try file.write(from: buffer)
        }
        frames += range.count
    }

    /// Finishes the files and moves them into place. Never replaces a file that's already there.
    func save(as song: Song, in folder: URL) throws {
        for (version, file) in files {
            file.close()
            let destination = song.url(version, in: folder)
            guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: temporary(version), to: destination)
        }
        files = [:]
    }
}

/// Saves live audio song by song. The engine's worker hands over each separated block with the input frame
/// it starts at; the player's track changes arrive as marks on the same count of input frames, seconds
/// before their audio does. A song is kept only if it was heard from start to finish.
nonisolated final class SongRecorder: @unchecked Sendable {
    enum Status: Sendable, Equatable {
        case waiting
        case saving(String)
        case alreadySaved(String)
        case saved(String)
        case failed(String)
    }

    enum Scope: Sendable, Hashable {
        case off, every
        /// Only this song, or whichever is heard next; then saving stops.
        case one(Song?)
    }

    struct Settings: Sendable, Equatable {
        var scope: Scope
        var versions: Set<Preset>
        var folder: URL

        var isActive: Bool { scope != .off && !versions.isEmpty }

        func wants(_ song: Song) -> Bool {
            switch scope {
            case .off: false
            case .every: true
            case .one(let only): only?.isSame(as: song) ?? true
            }
        }
    }

    private struct Mark {
        var frame: Int
        var song: Song
        /// How far into the song the player was at `frame`, seconds.
        var position: Double
    }

    private let stems: [String]
    private let rate: Double
    /// For sources that don't say what's playing: each stretch of sound is saved under this name and the time.
    private let untitledName: String?
    private let report: @Sendable (Status) -> Void
    private let queue = DispatchQueue(label: "com.createchstudio.prism.saving", qos: .utility)
    private let active: Atomic<Bool>

    // Only touched on `queue`.
    private var settings: Settings
    private var marks: [Mark] = []
    private var take: (song: Song, writer: MixWriter)?
    private var finished = false

    /// `rate` is the input's sample rate, which `mark` and `append` count frames in.
    init(settings: Settings, stems: [String], rate: Double, untitledName: String?, report: @escaping @Sendable (Status) -> Void) {
        self.settings = settings
        self.stems = stems
        self.rate = rate
        self.untitledName = untitledName
        self.report = report
        active = Atomic(settings.isActive)
    }

    /// Versions and songs no longer wanted stop at once; versions added start with the next song.
    func update(_ settings: Settings) {
        active.store(settings.isActive, ordering: .relaxed)
        queue.async { [self] in
            self.settings = settings
            guard let take else { return }
            take.writer.keep(only: settings.versions)
            if take.writer.isEmpty || !settings.wants(take.song) { drop() }
        }
    }

    /// `song` was at `position` seconds when the input reached `frame`.
    func mark(_ song: Song, position: Double, frame: Int) {
        queue.async { [self] in marks.append(Mark(frame: frame, song: song, position: position)) }
    }

    /// Separated audio at 44.1 kHz whose first sample arrived at input frame `frame`.
    func append(_ block: [[Float]], frame: Int) {
        guard active.load(ordering: .relaxed) else { return }
        queue.async { [self] in
            guard !finished else { return }
            let count = block[0].count
            var start = 0
            while let mark = marks.first {
                let offset = Int(Double(mark.frame - frame) * 44_100 / rate)
                guard offset < count else { break }
                marks.removeFirst()
                let split = max(offset, start)
                write(block, start ..< split)
                start = split
                close(atNextSong: true)
                begin(mark.song, from: mark.position + Double(split - offset) / 44_100)
            }
            if take == nil, let untitledName {
                // Starts at the first sound.
                let left = block[block.count - 2], right = block[block.count - 1]
                guard let sound = (start..<count).first(where: { left[$0] != 0 || right[$0] != 0 }) else { return }
                start = sound
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
                begin(Song(title: "\(untitledName) \(formatter.string(from: Date()))"), from: 0)
            }
            write(block, start ..< count)
        }
    }

    /// Some audio went missing (a seek, a skip, a mode change, a GPU error).
    func interrupt() { queue.async { [self] in close() } }

    /// The source went quiet and everything it played has been appended.
    func soundEnded() {
        queue.async { [self] in
            // A quiet moment inside a song isn't its end.
            guard let take, untitledName != nil || take.song.duration.map({ take.writer.seconds >= $0 - 1 }) == true else { return }
            close()
        }
    }

    /// Finishes up; nothing is saved after this. Waits for the files to be in place.
    func finish() {
        queue.sync {
            close()
            finished = true
        }
    }

    // MARK: On the queue

    private func begin(_ song: Song, from position: Double) {
        guard settings.isActive else { return }
        // Joined partway through, or Music stopped (it announces a song with no name).
        guard position <= 1, !song.title.isEmpty, settings.wants(song) else { return report(.waiting) }
        let missing = settings.versions.filter { !FileManager.default.fileExists(atPath: song.url($0, in: settings.folder).path) }
        guard !missing.isEmpty else { return report(.alreadySaved(song.title)) }
        do {
            take = (song, try MixWriter(Array(missing), stems: stems))
            report(.saving(song.title))
        } catch {
            report(.failed(error.localizedDescription))
        }
    }

    private func write(_ block: [[Float]], _ range: Range<Int>) {
        guard let take else { return }
        do {
            try take.writer.write(block, range: range)
        } catch {
            self.take = nil
            report(.failed(error.localizedDescription))
        }
    }

    /// Saves the current song if all of it was heard, and drops it otherwise. The players announce the next
    /// song up to 12 s early when they crossfade, so a song that gave way to the next may end that much short.
    private func close(atNextSong: Bool = false) {
        guard let (song, writer) = take else { return }
        let complete = if untitledName != nil {
            writer.seconds >= 15   // not an alert or a notification sound
        } else if let duration = song.duration {
            writer.seconds >= duration - (atNextSong ? 15 : 1)
        } else {
            atNextSong
        }
        guard complete, writer.frames > 0 else { return drop() }
        take = nil
        do {
            try writer.save(as: song, in: settings.folder)
            if case .one = settings.scope {
                settings.scope = .off
                active.store(false, ordering: .relaxed)
            }
            report(.saved(song.title))
        } catch {
            report(.failed(error.localizedDescription))
        }
    }

    private func drop() {
        take = nil
        report(.waiting)
    }
}

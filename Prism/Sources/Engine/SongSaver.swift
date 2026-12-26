import Foundation
import StemSeparation

/// Which songs to save, as what and where, and how that's going. Live songs go through the engine's `SongRecorder`;
/// a local file is separated all at once.
@Observable
final class SongSaver {
    private let nowPlaying: NowPlaying
    private let mixer: Mixer
    private let metronome: Metronome
    /// The running engine's; a new engine brings a new one.
    @ObservationIgnored var recorder: () -> SongRecorder? = { nil }
    /// What to save changed.
    @ObservationIgnored var onChange: (() -> Void)?

    init(nowPlaying: NowPlaying, mixer: Mixer, metronome: Metronome) {
        self.nowPlaying = nowPlaying
        self.mixer = mixer
        self.metronome = metronome
    }

    /// Tells a running recorder about a change, the user's presets and the metronome included.
    func updateRecorder() {
        recorder()?.update(settings)
        onChange?()
    }

    /// Which live songs to save. Not kept between launches: Unsung asks each time.
    private(set) var saving = SongRecorder.Scope.off
    /// True from launch until the user has said whether to save songs.
    private(set) var asksToSave = true
    /// The one song to save was joined partway through, so it has to be played again from the start.
    private(set) var needsStartOver = false

    /// The song that's playing, for saving only that one; one with no song means the next to be heard.
    var thisSong: SongRecorder.Scope {
        .one(nowPlaying.supportsTransport ? nowPlaying.track.flatMap { $0.title.isEmpty ? nil : Song($0) } : nil)
    }

    func save(_ scope: SongRecorder.Scope) {
        asksToSave = false
        saving = scope
        needsStartOver = false
        if case .one(let song?) = scope {
            if !versions.isEmpty, missingVersions(of: song).isEmpty {
                saving = .off
                saveStatus = .alreadySaved(song.title)
            } else {
                needsStartOver = saveStatus != .saving(song.title)
            }
        }
        updateRecorder()
    }

    /// Plays the current song again from the top, so that all of it can be saved.
    func startOver() {
        nowPlaying.send("set player position to 0")
        nowPlaying.send("play")
        nowPlaying.refresh()   // Music doesn't announce a seek
    }

    func recorderReported(_ status: SongRecorder.Status) {
        saveStatus = status
        switch status {
        case .saving: needsStartOver = false
        case .saved(let title), .alreadySaved(let title):
            if case .one(let song) = saving, song == nil || song?.title == title { save(.off) }
        case .waiting: stopSavingIfMovedOn()
        case .failed: break
        }
    }

    // MARK: What the player and the engine did

    /// The player started `song`, or was found this many seconds into it.
    func songStarted(_ song: Song, at position: Double) {
        if case .one(let only?) = saving, only.isSame(as: song), position < 2 { needsStartOver = false }
        stopSavingIfMovedOn()
    }

    /// The one song to save belonged to the last source.
    func sourceChanged() {
        if case .one(_?) = saving { save(.off) }
    }

    /// Some of the song was never heard, so it can't be saved from here.
    func lostAudio() {
        if case .one(_?) = saving { needsStartOver = true }
    }

    /// A new engine starts with nothing recorded.
    func engineRebuilt() {
        saveStatus = .waiting
        lostAudio()
    }

    /// The player left the one song to save before it was heard to the end.
    private func stopSavingIfMovedOn() {
        guard case .one(let song?) = saving, saveStatus != .saving(song.title), let track = nowPlaying.track,
              !song.isSame(as: Song(track)) else { return }
        save(.off)
    }

    // MARK: As what, and where

    private func missingVersions(of song: Song) -> Set<Preset> {
        settings.versions.filter { !FileManager.default.fileExists(atPath: song.url($0, in: saveFolder, withClicks: savesClicks).path) }
    }

    /// The presets ticked for saving, by ID.
    var saveVersions = Set(UserDefaults.standard.stringArray(forKey: "saveVersions").flatMap { $0.isEmpty ? nil : $0 }
        ?? [Preset.instrumental.id]) {
        didSet {
            UserDefaults.standard.set(Array(saveVersions), forKey: "saveVersions")
            updateRecorder()
        }
    }
    /// Songs are saved in parts: Original isn't offered, and isn't saved even if it was ticked before, until the cover
    /// is clicked ten times. Ten more hide it again.
    var offersOriginal = UserDefaults.standard.bool(forKey: "offersOriginal") {
        didSet {
            UserDefaults.standard.set(offersOriginal, forKey: "offersOriginal")
            updateRecorder()
        }
    }
    /// The presets songs can be saved as.
    var choices: [Preset] { mixer.presets.filter { $0 != .original || offersOriginal } }
    /// The ones they are saved as.
    var versions: [Preset] { choices.filter { saveVersions.contains($0.id) } }
    /// Whether the metronome goes into the files.
    var savesClicks = UserDefaults.standard.bool(forKey: "savesClicks") {
        didSet {
            UserDefaults.standard.set(savesClicks, forKey: "savesClicks")
            if case .one(_?) = saving { needsStartOver = true }
            updateRecorder()
        }
    }
    /// Music/Unsung, or Music/Prism for someone who saved songs there before the app changed its name.
    private static var defaultSaveFolder: URL {
        let old = URL.musicDirectory.appendingPathComponent("Prism", isDirectory: true)
        return FileManager.default.fileExists(atPath: old.path) ? old : URL.musicDirectory.appendingPathComponent("Unsung", isDirectory: true)
    }
    var saveFolder = UserDefaults.standard.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? defaultSaveFolder {
        didSet {
            UserDefaults.standard.set(saveFolder.path, forKey: "saveFolder")
            updateRecorder()
        }
    }
    var settings: SongRecorder.Settings {
        .init(scope: saving, versions: Set(versions), folder: saveFolder,
              clicks: savesClicks ? metronome.settings : nil)
    }
    private(set) var saveStatus = SongRecorder.Status.waiting

    // MARK: Local files

    /// How far a local file's save has got, 0…1; nil when none is running.
    private(set) var fileSaveProgress: Double?
    private var fileSave: Task<Void, Never>?

    /// Separates the whole file and saves the chosen versions, much faster than playing it. `firstBeat` is where the
    /// listener heard a bar begin, in seconds, if they had to say so.
    func saveFile(_ url: URL, as song: Song, firstBeat: Double?, with separator: ChunkSeparator) {
        guard fileSave == nil else { return }
        let settings = settings
        let versions = missingVersions(of: song)
        guard !versions.isEmpty else { saveStatus = .alreadySaved(song.title); return }
        fileSaveProgress = 0
        fileSave = Task {
            do {
                try await Self.export(url, as: song, versions: Array(versions), clicks: settings.clicks, firstBeat: firstBeat,
                                      to: settings.folder, with: separator) { fraction in
                    Task { @MainActor in if self.fileSaveProgress != nil { self.fileSaveProgress = fraction } }
                }
                saveStatus = .saved(song.title)
            } catch {
                saveStatus = error is CancellationError ? .waiting : .failed(error.localizedDescription)
            }
            fileSaveProgress = nil
            fileSave = nil
        }
    }

    func cancelFileSave() { fileSave?.cancel() }

    @concurrent nonisolated static func export(_ url: URL, as song: Song, versions: [Preset], clicks: ClickSettings? = nil, firstBeat: Double? = nil,
                                               to folder: URL, with separator: ChunkSeparator,
                                               progress: @Sendable (Double) -> Void) async throws {
        let stream = FileStream(reader: try AudioFileReader(url), separator: separator)
        let writer = try MixWriter(versions, stems: separator.config.instruments)
        while let block = try stream.next() {
            if stream.failed { throw SeparationFailed() }
            try writer.write(block, range: 0 ..< block[0].count)
            if clicks != nil { writer.beats += stream.findBeats() }
            progress(min(1, writer.seconds / stream.duration))
            // Throws once cancelled; the pause also lets live playback have the GPU in between.
            try await Task.sleep(for: .milliseconds(20))
        }
        var clicks = clicks
        if let firstBeat { clicks?.beginBar(at: firstBeat * 44_100, in: writer.beats) }
        try writer.save(as: song, in: folder, clicks: clicks)
    }

    private struct SeparationFailed: LocalizedError {
        var errorDescription: String? { String(localized: "The GPU reported an error, so the file wasn't saved. Try again.") }
    }
}

extension Song {
    init(_ track: NowPlaying.Track) { self.init(title: track.title, artist: track.artist, duration: track.duration) }
}

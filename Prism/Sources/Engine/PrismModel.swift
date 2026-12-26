import AppKit
import AVFoundation
import CoreAudio
import MLX
import ServiceManagement
import StemSeparation
import SwiftUI

/// One stem's channel strip.
struct Stem: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let color: Color
    /// Fader position, 0…1 (gain is its square, so 1 is unity).
    var level: Double = 1
    var muted = false
    var soloed = false

    static let catalogue: [Stem] = [
        Stem(id: "vocals", title: "Vocals", symbol: "music.mic", color: Color(hex: 0xFF375F)),
        Stem(id: "drums", title: "Drums", symbol: "metronome", color: Color(hex: 0xFFD60A)),
        Stem(id: "bass", title: "Bass", symbol: "waveform.path", color: Color(hex: 0x5E5CE6)),
        Stem(id: "guitar", title: "Guitar", symbol: "guitars", color: Color(hex: 0xFF9F0A)),
        Stem(id: "piano", title: "Keys", symbol: "pianokeys", color: Color(hex: 0x66D4CF)),
        Stem(id: "other", title: "Other", symbol: "sparkles", color: Color(hex: 0x30B0C7)),
    ]
}

/// A mix to listen to, or to save songs as: one of Prism's own, or one the user made with the faders.
nonisolated struct Preset: Identifiable, Hashable, Codable, Sendable {
    struct Fader: Hashable, Codable, Sendable {
        var level = 1.0
        var muted = false
        var soloed = false
    }

    let id: String
    let title: String
    let symbol: String
    /// By stem; one that isn't here is at unity.
    let faders: [String: Fader]

    static let original = Preset(id: "original", title: "Original", symbol: "waveform", faders: [:])
    static let instrumental = Preset(id: "instrumental", title: "Instrumental", symbol: "mic.slash",
                                     faders: ["vocals": Fader(muted: true)])
    /// A faint guide vocal (−16 dB).
    static let karaoke = Preset(id: "karaoke", title: "Karaoke", symbol: "music.microphone", faders: ["vocals": Fader(level: 0.4)])
    static let acappella = Preset(id: "acappella", title: "A Cappella", symbol: "person.wave.2",
                                  faders: muting(["drums", "bass", "guitar", "piano", "other"]))
    static let rhythm = Preset(id: "rhythm", title: "Rhythm", symbol: "metronome",
                               faders: muting(["vocals", "guitar", "piano", "other"]))
    static let builtIn = [original, instrumental, karaoke, acappella, rhythm]

    private static func muting(_ stems: [String]) -> [String: Fader] {
        Dictionary(uniqueKeysWithValues: stems.map { ($0, Fader(muted: true)) })
    }

    /// How loud a stem is in a saved copy, matching what `PrismModel.applyGains` sets for listening.
    func gain(of stem: String) -> Float {
        let fader = faders[stem] ?? Fader()
        let audible = faders.values.contains(where: \.soloed) ? fader.soloed : !fader.muted
        return audible ? Float(fader.level * fader.level) : 0
    }
}

/// How far behind real time Prism plays, traded against how much the model hears before deciding.
nonisolated enum LatencyMode: String, CaseIterable, Identifiable {
    case responsive, balanced, studio
    var id: Self { self }

    var title: String {
        switch self {
        case .responsive: "Responsive"
        case .balanced: "Balanced"
        case .studio: "Studio"
        }
    }

    var detail: String {
        switch self {
        case .responsive: "about 3 s behind, works the GPU hardest"
        case .balanced: "about 5 s behind"
        case .studio: "about 8 s behind, cleanest and lightest"
        }
    }

    var plan: StreamingPlan {
        switch self {
        case .responsive: .seconds(context: 9.3, step: 1, lookahead: 0.5)
        case .balanced: .seconds(context: 9.3, step: 2, lookahead: 1)
        case .studio: .seconds(context: 9.3, step: 3, lookahead: 3)
        }
    }
}

@Observable
final class PrismModel {
    /// First run: where the stem model download has got to.
    struct Install: Equatable {
        enum Step: Equatable { case downloading, checking, preparing }
        var step = Step.downloading
        var received: Int64 = 0
        var total = ModelLocation.downloadBytes
        /// Smoothed estimate, once there's enough to go on.
        var secondsLeft: Double?
        var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    }

    enum Status: Equatable {
        case off
        /// First run only: fetching and preparing the stem model.
        case installing(Install)
        case loading
        case waiting(String)
        case live
        case failed(String)
    }

    private(set) var status = Status.off {
        didSet {
            // Once Prism is listening, the first-run setup page has done its job.
            switch status {
            case .waiting, .live: settingUp = false
            default: break
            }
        }
    }
    var stems = Stem.catalogue {
        didSet {
            // Any change to the mix leaves the untouched original.
            if bypass, stems != Stem.catalogue { bypass = false }
            applyGains()
        }
    }
    var bypass = false { didSet { applyGains() } }
    private(set) var source = AudioSource.spotify
    private(set) var sources: [AudioSource] = []
    var mode: LatencyMode = LatencyMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .balanced {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            guard source.file == nil else { return }   // files always play at their best
            engine?.setPlan(mode.plan)
            if engine != nil { perf.event("mode", "\(mode.title): \(mode.plan)") }
        }
    }
    private(set) var stats: LiveEngine.Stats?
    private(set) var permissionProblem = false
    let nowPlaying = NowPlaying()
    let lyrics = Lyrics()
    private let musicVolume: MusicVolume
    /// Keeps the original out of screen sharing, which would otherwise get it as well as Prism's mix. On
    /// unless the user turned it off.
    var hidesOriginal = UserDefaults.standard.object(forKey: "hidesOriginal") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hidesOriginal, forKey: "hidesOriginal")
            updateMusicVolume()
        }
    }
    /// Only Music: its volume is exactly known, and other apps' isn't.
    var canHideOriginal: Bool { source.bundleID == NowPlaying.music }
    let perf = PerfRecorder()

    private(set) var engine: LiveEngine?
    private var separator: ChunkSeparator?
    private var tappedProcesses: [AudioObjectID] = []
    private var listeners: [AudioListener] = []
    private var statsTimer: Timer?
    private var silentSince: Date?
    /// Set once the tap has delivered any sound, which proves Prism is allowed to record it.
    private var heardAudio = false
    /// Rebuilds the tap if the output device's sample rate changes under it (AirPods switching to a call).
    private var rateListener: AudioListener?
    /// The output device and its rate when the engine was last built.
    private var builtFor: (device: AudioObjectID, rate: Double) = (0, 0)
    private var outputChange: Task<Void, Never>?

    var isOn: Bool { status != .off }
    var isFailed: Bool { if case .failed = status { true } else { false } }

    init() {
        musicVolume = MusicVolume(player: nowPlaying)
        musicVolume.onGain = { [weak self] in self?.engine?.setInputGain($0) }
        if let saved = UserDefaults.standard.string(forKey: "source"),
           let match = AudioSource.available().first(where: { $0.id == saved }) ?? (saved == "system" ? .system : nil) {
            source = match
        }
        nowPlaying.bundleID = source.bundleID
        nowPlaying.onEvent = { [weak self] event in self?.handle(event) }
        nowPlaying.onSong = { [weak self] track, position in
            guard let self else { return }
            engine?.mark(Song(track), position: position)
            if case .one(let song?) = saving, song.isSame(as: Song(track)), position < 2 { needsStartOver = false }
            stopSavingIfMovedOn()
        }
        nowPlaying.refresh()
        refreshSources()
    }

    // MARK: Presets

    var activePreset: Preset? {
        if bypass { return .original }
        // Every stem at unity is the song: the Original tile lights up by itself.
        return presets.first { stems == configured($0) }
    }

    func apply(_ preset: Preset) {
        withAnimation(.snappy(duration: 0.25)) {
            if preset == .original {
                stems = Stem.catalogue
                bypass = true
                return
            }
            bypass = false
            stems = configured(preset)
        }
    }

    private func configured(_ preset: Preset) -> [Stem] {
        Stem.catalogue.map { stem in
            var stem = stem
            let fader = preset.faders[stem.id] ?? Preset.Fader()
            stem.level = fader.level
            stem.muted = fader.muted
            stem.soloed = fader.soloed
            return stem
        }
    }

    /// Mixes the user saved, oldest first.
    private(set) var customPresets = UserDefaults.standard.data(forKey: "customPresets")
        .flatMap { try? JSONDecoder().decode([Preset].self, from: $0) } ?? [] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(customPresets), forKey: "customPresets")
            engine?.recorder?.update(saveSettings)
        }
    }
    var presets: [Preset] { Preset.builtIn + customPresets }

    /// The preset already called `name`, ignoring case (as file names do).
    func preset(named name: String) -> Preset? {
        presets.first { $0.title.caseInsensitiveCompare(Self.presetName(name)) == .orderedSame }
    }

    /// Presets name saved files, so their names have to work there.
    private static func presetName(_ name: String) -> String { Song.fileName(name, maxBytes: 45) }

    /// Keeps the faders as they are now. A preset of the user's with the same name is replaced.
    func savePreset(named name: String) {
        let existing = preset(named: name)
        if let existing, Preset.builtIn.contains(existing) { return }
        let faders = stems.map { ($0.id, Preset.Fader(level: $0.level, muted: $0.muted, soloed: $0.soloed)) }
        let preset = Preset(id: existing?.id ?? UUID().uuidString, title: Self.presetName(name), symbol: "slider.horizontal.3",
                            faders: Dictionary(uniqueKeysWithValues: faders))
        if let i = customPresets.firstIndex(where: { $0.id == preset.id }) { customPresets[i] = preset } else { customPresets.append(preset) }
    }

    func deletePreset(_ preset: Preset) {
        customPresets.removeAll { $0.id == preset.id }
        saveVersions.remove(preset.id)
    }

    func toggleMute(_ id: String) {
        guard let i = stems.firstIndex(where: { $0.id == id }) else { return }
        bypass = false
        stems[i].muted.toggle()
    }

    func toggleSolo(_ id: String) {
        guard let i = stems.firstIndex(where: { $0.id == id }) else { return }
        bypass = false
        stems[i].soloed.toggle()
    }

    /// Gains in the engine's slot order.
    private func applyGains() {
        guard let engine else { return }
        let soloing = stems.contains(where: \.soloed)
        for (slot, name) in engine.stemNames.enumerated() {
            guard let stem = stems.first(where: { $0.id == name }) else { continue }
            let audible = !bypass && (soloing ? stem.soloed : !stem.muted)
            engine.targetGains[slot] = audible ? Float(stem.level * stem.level) : 0
        }
        engine.targetGains[engine.stemNames.count] = bypass ? 1 : 0
    }

    #if PROMO
    /// A take shows the app live on a given track without running the engine.
    func promoGoLive(title: String, artist: String, album: String, artwork: URL, latency: Double) {
        nowPlaying.promoShow(title: title, artist: artist, album: album, artwork: artwork)
        status = .live
        stats = LiveEngine.Stats(latency: latency, chunkMilliseconds: 600, load: 0.2, underruns: 0, receivingAudio: true,
                                 playing: true, plan: mode.plan)
    }
    #endif

    /// The gain a stem is heard at (for the UI).
    func isAudible(_ stem: Stem) -> Bool {
        let soloing = stems.contains(where: \.soloed)
        return (soloing ? stem.soloed : !stem.muted) && stem.level > 0
    }

    // MARK: Sources

    func refreshSources() {
        var list = AudioSource.available()
        if !list.contains(source), source != .system { list.insert(source, at: 0) }
        sources = list
    }

    /// Debug: listen to one process, with the speakers silent.
    func debugTap(pid: pid_t) {
        source = AudioSource(id: "pid-\(pid)", name: "Test player", target: .pids([pid]), bundleID: nil)
        debugSilent = true
    }

    private var debugSilent = false

    func select(_ newSource: AudioSource) {
        guard newSource != source else { return }
        if case .one(_?) = saving { save(.off) }   // that song belongs to the last source
        source = newSource
        nowPlaying.bundleID = newSource.bundleID
        nowPlaying.show(file: nil)
        filePosition = 0
        filePlaying = newSource.file != nil
        if newSource.file == nil { UserDefaults.standard.set(newSource.id, forKey: "source") }
        nowPlaying.refresh()
        updateMusicVolume()
        if isOn { rebuild() }
    }

    /// Listens to any app on the Mac, and keeps it in the source menu.
    func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.message = "Choose an app to split"
        panel.prompt = "Choose"
        NSApp.activate()
        guard panel.runModal() == .OK, let id = panel.url.flatMap(Bundle.init(url:))?.bundleIdentifier,
              id != Bundle.main.bundleIdentifier else { return }
        AudioSource.remember(bundleID: id)
        refreshSources()
        if let chosen = sources.first(where: { $0.id == id }) { select(chosen) }
    }

    // MARK: Local files

    /// Seconds, for the scrubber.
    private(set) var filePosition = 0.0
    private(set) var filePlaying = false
    var fileDuration: Double { nowPlaying.track?.duration ?? 0 }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.message = "Choose a song to split"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// Plays a file through Prism, turning it on if it's off.
    func open(_ url: URL) {
        let file = AudioSource.file(url)
        if file == source {   // the same file again starts over
            filePlaying = true
            seekFile(to: 0)
            engine?.setHold(false)
        }
        select(file)
        refreshSources()
        if !isOn || isFailed { turnOn() }
        Task {
            let asset = AVURLAsset(url: url)
            let metadata = (try? await asset.load(.commonMetadata)) ?? []
            func text(_ id: AVMetadataIdentifier) async -> String? {
                let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: id).first
                return (try? await item?.load(.stringValue)).flatMap { $0.isEmpty ? nil : $0 }
            }
            let title = await text(.commonIdentifierTitle) ?? file.name
            let artist = await text(.commonIdentifierArtist) ?? ""
            let duration = (try? await asset.load(.duration))?.seconds
            guard source == file else { return }
            nowPlaying.show(file: .init(id: file.id, title: title, artist: artist, album: "", duration: duration))
        }
    }

    func toggleFilePlaying() {
        if !filePlaying, fileDuration > 0, filePosition >= fileDuration - 0.1 { seekFile(to: 0) }
        filePlaying.toggle()
        engine?.setHold(!filePlaying)
    }

    func seekFile(to seconds: Double) {
        filePosition = seconds
        engine?.seek(to: seconds)
    }

    // MARK: Saving

    /// Which live songs to save. Not kept between launches: Prism asks each time.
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
            if !saveVersions.isEmpty, missingVersions(of: song).isEmpty {
                saving = .off
                saveStatus = .alreadySaved(song.title)
            } else {
                needsStartOver = saveStatus != .saving(song.title)
            }
        }
        engine?.recorder?.update(saveSettings)
    }

    /// Plays the current song again from the top, so that all of it can be saved.
    func startOver() {
        nowPlaying.send("set player position to 0")
        nowPlaying.send("play")
        nowPlaying.refresh()   // Music doesn't announce a seek
    }

    private func recorderReported(_ status: SongRecorder.Status) {
        saveStatus = status
        switch status {
        case .saving: needsStartOver = false
        case .saved(let title), .alreadySaved(let title):
            if case .one(let song) = saving, song == nil || song?.title == title { save(.off) }
        case .waiting: stopSavingIfMovedOn()
        case .failed: break
        }
    }

    /// The player left the one song to save before it was heard to the end.
    private func stopSavingIfMovedOn() {
        guard case .one(let song?) = saving, saveStatus != .saving(song.title), let track = nowPlaying.track,
              !song.isSame(as: Song(track)) else { return }
        save(.off)
    }

    private func missingVersions(of song: Song) -> Set<Preset> {
        saveSettings.versions.filter { !FileManager.default.fileExists(atPath: song.url($0, in: saveFolder).path) }
    }

    /// The presets songs are saved as, by ID.
    var saveVersions = Set(UserDefaults.standard.stringArray(forKey: "saveVersions").flatMap { $0.isEmpty ? nil : $0 }
        ?? [Preset.instrumental.id]) {
        didSet {
            UserDefaults.standard.set(Array(saveVersions), forKey: "saveVersions")
            engine?.recorder?.update(saveSettings)
        }
    }
    var saveFolder = UserDefaults.standard.string(forKey: "saveFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? URL.musicDirectory.appendingPathComponent("Prism", isDirectory: true) {
        didSet {
            UserDefaults.standard.set(saveFolder.path, forKey: "saveFolder")
            engine?.recorder?.update(saveSettings)
        }
    }
    private var saveSettings: SongRecorder.Settings {
        .init(scope: saving, versions: Set(presets.filter { saveVersions.contains($0.id) }), folder: saveFolder)
    }
    private(set) var saveStatus = SongRecorder.Status.waiting
    /// How far a local file's save has got, 0…1; nil when none is running.
    private(set) var fileSaveProgress: Double?
    private var fileSave: Task<Void, Never>?
    var canSaveFile: Bool { source.file != nil && nowPlaying.track != nil && separator != nil && !saveVersions.isEmpty }

    /// Separates the whole file and saves the chosen versions, much faster than playing it.
    func saveFile() {
        guard canSaveFile, fileSave == nil, let url = source.file, let track = nowPlaying.track, let separator else { return }
        let song = Song(track), settings = saveSettings
        let versions = missingVersions(of: song)
        guard !versions.isEmpty else { saveStatus = .alreadySaved(song.title); return }
        fileSaveProgress = 0
        fileSave = Task {
            do {
                try await Self.export(url, as: song, versions: Array(versions), to: settings.folder, with: separator) { fraction in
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

    @concurrent nonisolated static func export(_ url: URL, as song: Song, versions: [Preset], to folder: URL, with separator: ChunkSeparator,
                                               progress: @Sendable (Double) -> Void) async throws {
        let stream = FileStream(reader: try AudioFileReader(url), separator: separator)
        let writer = try MixWriter(versions, stems: separator.config.instruments)
        while let block = try stream.next() {
            if stream.failed { throw SeparationFailed() }
            try writer.write(block, range: 0 ..< block[0].count)
            progress(min(1, writer.seconds / stream.duration))
            // Throws once cancelled; the pause also lets live playback have the GPU in between.
            try await Task.sleep(for: .milliseconds(20))
        }
        try writer.save(as: song, in: folder)
    }

    private struct SeparationFailed: LocalizedError {
        var errorDescription: String? { "The GPU reported an error, so the file wasn't saved. Try again." }
    }

    /// Quitting: keep a recording that's under way.
    func finishSaving() { engine?.recorder?.finish() }

    // MARK: Screen sharing

    /// Music is only turned down while Prism is there to turn it back up.
    private func updateMusicVolume() {
        if hidesOriginal, canHideOriginal, engine != nil { musicVolume.lower() } else if musicVolume.isLowering { musicVolume.restore() }
    }

    /// Opening: undoes what a crash left behind. Quitting: puts Music back.
    func restoreMusicVolume() { musicVolume.restore() }
    func restoreMusicVolumeNow() { musicVolume.restoreNow() }

    // MARK: On / off

    func setOn(_ on: Bool) {
        if on { turnOn() } else { turnOff() }
    }

    func turnOn() {
        if isFailed { turnOff() }   // a retry starts from a clean slate
        guard status == .off else { return }
        UserDefaults.standard.set(true, forKey: "on")
        if separator != nil {
            // The model stays loaded while Prism is off, so turning back on is instant.
            status = .loading
            startListening()
            rebuild()
        } else if ModelLocation.isInstalled {
            load()
        } else {
            download()
        }
    }

    private var downloadTask: Task<Void, Never>?
    /// True from a first-run download until Prism is up, so the panel shows its setup page throughout.
    private(set) var settingUp = false
    var showsSetup: Bool {
        guard settingUp else { return false }
        switch status {
        case .installing, .loading, .failed: return true
        default: return false
        }
    }
    private var installing: Bool { if case .installing = status { true } else { false } }
    private var lastSample: (time: Date, bytes: Int64)?
    private var bytesPerSecond: Double?
    private var downloadStart = Date()
    /// Counts download attempts, so one that was cancelled can't act on the next one's behalf.
    private var downloadGeneration = 0

    /// First run: fetch the stem model, then carry on starting up.
    private func download() {
        settingUp = true
        status = .installing(Install())
        lastSample = nil
        bytesPerSecond = nil
        downloadStart = Date()
        downloadGeneration += 1
        let generation = downloadGeneration
        downloadTask = Task {
            do {
                try await ModelLocation.install { step in
                    Task { @MainActor in
                        guard generation == self.downloadGeneration else { return }
                        self.record(step)
                    }
                }
                guard generation == downloadGeneration, installing, !Task.isCancelled else { return }
                load()
            } catch {
                guard generation == downloadGeneration, installing, !Task.isCancelled else { return }   // cancelled or retried
                status = .failed(error.localizedDescription)
            }
        }
    }

    private func record(_ step: ModelLocation.Step) {
        guard case .installing(var install) = status else { return }
        switch step {
        case .checking: install.step = .checking; install.received = install.total; install.secondsLeft = nil
        case .preparing: install.step = .preparing; install.received = install.total; install.secondsLeft = nil
        case .downloading(let received, let total):
            if install.step != .downloading {
                // Either a late update from the download that just finished, or a retry starting over.
                guard received < install.received else { return }
                install.step = .downloading
            }
            if received < install.received {
                // Starting over (a retry): the old speed no longer applies.
                install.secondsLeft = nil
                lastSample = nil
                bytesPerSecond = nil
                downloadStart = Date()
            }
            let now = Date()
            if let last = lastSample {
                let dt = now.timeIntervalSince(last.time)
                guard dt >= 0.25 || received >= total else { return }   // a few updates a second is plenty
                // A slow average keeps the estimate from jumping with every burst of the connection.
                let instant = Double(received - last.bytes) / dt
                bytesPerSecond = bytesPerSecond.map { $0 * 0.94 + instant * 0.06 } ?? instant   // about a 4 s average
            }
            lastSample = (now, received)
            install.received = received
            install.total = total
            if let rate = bytesPerSecond, rate > 0, now.timeIntervalSince(downloadStart) > 2 {
                install.secondsLeft = Double(max(0, total - received)) / rate
            }
        }
        status = .installing(install)
    }

    private func load() {
        status = .loading
        let plan = mode.plan
        Task.detached(priority: .userInitiated) {
            do {
                let separator = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
                // MLX keeps freed buffers for reuse and by default lets that cache grow to gigabytes.
                // One chunk peaks at about 1.5 GB, so this still covers reuse, and the rest of the
                // Mac gets its memory back (paging under pressure is what made the audio glitch).
                Memory.cacheLimit = 1_600_000_000
                // Compile the kernels for this chunk size now, not on the first second of music.
                let silence = [Float](repeating: 1e-4, count: plan.context)
                silence.withUnsafeBufferPointer { s in _ = separator.separate(left: s.baseAddress!, right: s.baseAddress!, count: plan.context) }
                await MainActor.run {
                    self.separator = separator
                    guard self.status == .loading else { return }
                    self.startListening()
                    self.rebuild()
                }
            } catch {
                // A damaged copy would fail the same way every time; remove it so turning on downloads it again.
                let damaged = ModelLocation.isDamaged
                if damaged { try? FileManager.default.removeItem(at: ModelLocation.sw) }
                await MainActor.run {
                    self.settingUp = false   // the download itself worked; show this in the normal panel
                    self.status = .failed(damaged ? "Prism's model file was damaged, so it has been removed. Turn Prism on to download it again."
                                                  : error.localizedDescription)
                }
            }
        }
    }

    func turnOff() {
        downloadTask?.cancel()
        downloadTask = nil
        settingUp = false
        if engine != nil { perf.event("off") }
        perf.end()
        engine?.stop()
        engine = nil
        updateMusicVolume()
        listeners = []
        rateListener = nil
        statsTimer?.invalidate()
        statsTimer = nil
        stats = nil
        tappedProcesses = []
        permissionProblem = false
        silentSince = nil
        heardAudio = false
        status = .off
        UserDefaults.standard.set(false, forKey: "on")
        // Keep the model for a quick restart, but give its GPU buffers back.
        separator?.releaseCache()
    }

    /// Rebuilds the tap when the output device or the source's processes change.
    private func startListening() {
        statsTimer?.invalidate()
        let system = AudioObjectID(kAudioObjectSystemObject)
        listeners = [
            AudioObjects.listen(system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                MainActor.assumeIsolated { self?.outputChanged() }
            },
            AudioObjects.listen(system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
                MainActor.assumeIsolated { self?.processesChanged() }
            },
        ]
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
        // Common modes: a scheduled timer stops while a fader is dragged or a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        statsTimer = timer
    }

    /// Connecting AirPods and the like sends several notifications in a row. Wait for them to settle and
    /// rebuild once, or not at all if nothing changed: a rebuild cuts off the song being saved.
    private func outputChanged() {
        outputChange?.cancel()
        outputChange = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let device = AudioObjects.defaultOutputDevice
            if engine != nil, builtFor == (device, AudioObjects.sampleRate(device)) { return }
            rebuild()
        }
    }

    private func processesChanged() {
        refreshSources()
        guard isOn, source.target != .system else { return }
        if ProcessTap.processes(for: source.target) != tappedProcesses { rebuild() }
    }

    private func rebuild() {
        guard let separator, status != .off else { return }
        engine?.stop()
        engine = nil
        rateListener = nil
        permissionProblem = false
        silentSince = nil
        saveStatus = .waiting
        if case .one(_?) = saving { needsStartOver = true }
        let device = AudioObjects.defaultOutputDevice
        builtFor = (device, AudioObjects.sampleRate(device))
        if let file = source.file {
            tappedProcesses = []
            play(file, with: separator)
            return
        }
        let processes = ProcessTap.processes(for: source.target)
        tappedProcesses = processes
        if source.target != .system && processes.isEmpty {
            status = .waiting("Play something in \(source.name)")
            return
        }
        do {
            let tap = try ProcessTap(target: source.target, processes: processes)
            let recorder = SongRecorder(settings: saveSettings, stems: separator.config.instruments, rate: tap.sampleRate,
                                        untitledName: nowPlaying.supportsTransport ? nil : source.name) { [weak self] status in
                Task { @MainActor in self?.recorderReported(status) }
            }
            let engine = LiveEngine(tap: tap, separator: separator, plan: mode.plan, recorder: recorder)
            self.engine = engine
            if let track = nowPlaying.track { engine.mark(Song(track), position: nowPlaying.predictedPosition() ?? .infinity) }
            engine.silenceOutput = debugSilent
            engine.setInputGain(musicVolume.gain)
            MeterHub.shared.engine = engine
            applyGains()
            if nowPlaying.supportsTransport { engine.setHold(!nowPlaying.isPlaying && nowPlaying.track != nil) }
            try engine.start()
            rateListener = AudioObjects.listen(engine.outputDeviceID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
                MainActor.assumeIsolated { self?.outputChanged() }
            }
            status = .live
            perf.begin(mode: mode, engine: engine, source: source.name)
            perf.event("start", "\(source.name) → \(engine.outputDeviceName) at \(Int(engine.sampleRate)) Hz")
        } catch {
            engine = nil
            settingUp = false
            status = .failed(error.localizedDescription)
        }
    }

    private func play(_ file: URL, with separator: ChunkSeparator) {
        do {
            let stream = FileStream(reader: try AudioFileReader(file), separator: separator)
            let engine = LiveEngine(tap: SpeakerOutput(), file: stream, separator: separator, plan: LatencyMode.studio.plan)
            self.engine = engine
            MeterHub.shared.engine = engine
            applyGains()
            if filePosition > 0 { engine.seek(to: filePosition) }
            engine.setHold(!filePlaying)
            try engine.start()
            rateListener = AudioObjects.listen(engine.outputDeviceID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
                MainActor.assumeIsolated { self?.outputChanged() }
            }
            status = .live
        } catch {
            engine = nil
            settingUp = false
            status = .failed(error.localizedDescription)
        }
    }

    private func handle(_ event: NowPlaying.Event) {
        if event == .jumped { lyrics.jumped(engine) }
        guard let engine else { return }
        prismLog.notice("event \(String(describing: event), privacy: .public)")
        perf.event(String(describing: event), nowPlaying.track.map { "\($0.title) — \($0.artist)" } ?? "")
        switch event {
        case .paused: engine.setHold(true)
        case .resumed: engine.setHold(false)
        case .jumped:
            engine.flush()
            if case .one(_?) = saving { needsStartOver = true }
        }
    }

    private func updateStats() {
        updateMusicVolume()
        guard let engine else { return }
        nowPlaying.checkPosition()
        if engine.hasFailed {
            engine.stop()
            self.engine = nil
            status = .failed("Prism stopped because the GPU kept reporting errors. Turn Prism on to try again.")
            return
        }
        let latest = engine.stats
        if source.file == nil {
            perf.tick(engine: engine, stats: latest, mode: mode)
        } else if filePlaying {
            filePosition = engine.filePosition
            if engine.fileEnded {
                filePlaying = false
                filePosition = fileDuration
                engine.setHold(true)
            }
        }
        if stats?.latency.rounded(toPlaces: 1) != latest.latency.rounded(toPlaces: 1) || stats?.playing != latest.playing
            || stats?.receivingAudio != latest.receivingAudio || stats?.chunkMilliseconds != latest.chunkMilliseconds
            || stats?.underruns != latest.underruns {
            if stats?.playing != latest.playing || stats?.receivingAudio != latest.receivingAudio || stats?.underruns != latest.underruns {
                prismLog.notice("output \(latest.playing ? "playing" : "stopped", privacy: .public), input \(latest.receivingAudio ? "sound" : "silent", privacy: .public), latency \(latest.latency), chunk \(latest.chunkMilliseconds) ms, load \(latest.load), underruns \(latest.underruns)")
            }
            stats = latest
        }
        // The source is playing but the tap has never heard anything: almost always the audio-capture
        // permission, because without it Core Audio delivers silence instead of an error.
        if latest.receivingAudio { heardAudio = true }
        if !heardAudio, sourceIsPlaying {
            silentSince = silentSince ?? Date()
            permissionProblem = Date().timeIntervalSince(silentSince!) > 4
        } else {
            silentSince = nil
            permissionProblem = false
        }
    }

    private var sourceIsPlaying: Bool {
        if source.file != nil { return false }   // Prism plays it itself, so there's nothing to hear
        if nowPlaying.supportsTransport, nowPlaying.track != nil { return nowPlaying.isPlaying }
        // Browsers and the rest don't say, but Core Audio knows which apps have their output running.
        let processes = source.target == .system
            ? AudioObjects.processes.filter { AudioObjects.pid(ofProcess: $0) != getpid() } : tappedProcesses
        return processes.contains(where: AudioObjects.isRunningOutput)
    }

    // MARK: Windows

    /// The IDs of the windows that are open, minimized ones included. The menu bar panel isn't one.
    var openWindows: Set<String> = []
    /// Any window that opens at launch is open by now. Launched in the background, Prism may open none.
    var hasLaunched = false

    // MARK: Launch at login

    /// macOS keeps this, not Prism, and takes about 25 ms to answer. So it's asked now and then, never while
    /// drawing: the menu is rebuilt on every step of a fader drag.
    private(set) var launchesAtLogin = false

    func refreshLaunchesAtLogin() { launchesAtLogin = SMAppService.mainApp.status == .enabled }

    func setLaunchesAtLogin(_ on: Bool) {
        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        refreshLaunchesAtLogin()
    }
}

extension Song {
    init(_ track: NowPlaying.Track) { self.init(title: track.title, artist: track.artist, duration: track.duration) }
}

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = Foundation.pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

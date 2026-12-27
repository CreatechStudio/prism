import AppKit
import AVFoundation
import CoreAudio
import MLX
import StemSeparation
import SwiftUI

/// How far behind real time Unsung plays, traded against how much the model hears before deciding.
nonisolated enum LatencyMode: String, CaseIterable, Identifiable {
    case responsive, balanced, studio
    var id: Self { self }

    var title: String {
        switch self {
        case .responsive: String(localized: "Responsive")
        case .balanced: String(localized: "Balanced")
        case .studio: String(localized: "Studio")
        }
    }

    var detail: String {
        switch self {
        case .responsive: String(localized: "about 2 s behind, works the GPU hardest")
        case .balanced: String(localized: "about 4 s behind")
        case .studio: String(localized: "about 8 s behind, cleanest and lightest")
        }
    }

    var plan: StreamingPlan {
        switch self {
        case .responsive: .remembering(6, step: 0.5, lookahead: 1, settling: 1)
        case .balanced: .remembering(6, step: 1, lookahead: 2, settling: 0)
        case .studio: .seconds(context: 9.3, step: 3, lookahead: 3)
        }
    }
}

@Observable
final class PrismModel {
    enum Status: Equatable {
        case off
        /// First run only: fetching and preparing the stem model.
        case installing(InstallProgress)
        case loading
        case waiting(String)
        case live
        case failed(String)
    }

    private(set) var status = Status.off {
        didSet {
            // Once Unsung is listening, the first-run setup page has done its job.
            switch status {
            case .waiting, .live: settingUp = false
            default: break
            }
        }
    }
    private(set) var source = AudioSource.music
    private(set) var sources: [AudioSource] = []
    var mode: LatencyMode = LatencyMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .balanced {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            guard source.file == nil else { return }   // files always play at their best
            engine?.setPlan(mode.plan)
            metronome.startOver()
            if engine != nil { perf.event("mode", "\(mode.rawValue): \(mode.plan)") }
        }
    }
    private(set) var stats: LiveEngine.Stats?
    private(set) var permissionProblem = false
    let nowPlaying = NowPlaying()
    let lyrics = Lyrics()
    let mixer = Mixer()
    let metronome = Metronome()
    let saver: SongSaver
    private let musicVolume: MusicVolume
    /// Keeps the original out of screen sharing, which would otherwise get it as well as Unsung's mix. On
    /// unless the user turned it off.
    var hidesOriginal = UserDefaults.standard.object(forKey: "hidesOriginal") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(hidesOriginal, forKey: "hidesOriginal")
            updateMusicVolume()
        }
    }
    /// Only Music: its volume is exactly known, and other apps' isn't.
    var canHideOriginal: Bool { source.bundleID == NowPlaying.music }
    /// The way to keep any app's original out of a meeting.
    let microphone = MeetingMicrophone()
    let perf = PerfRecorder()

    private(set) var engine: LiveEngine? {
        didSet {
            if engine == nil { output.release() }
            microphone.use(engine)
        }
    }
    private var separator: ChunkSeparator?
    private var tappedProcesses: [AudioObjectID] = []
    private var listeners: [AudioListener] = []
    private var statsTimer: Timer?
    private var silentSince: Date?
    /// Set once the tap has delivered any sound, which proves Unsung is allowed to record it.
    private var heardAudio = false
    @ObservationIgnored private let output = OutputWatcher()
    @ObservationIgnored private let installer = ModelInstaller()

    var isOn: Bool { status != .off }
    var isFailed: Bool { if case .failed = status { true } else { false } }

    init() {
        musicVolume = MusicVolume(player: nowPlaying)
        saver = SongSaver(nowPlaying: nowPlaying, mixer: mixer, metronome: metronome)
        saver.recorder = { [weak self] in self?.engine?.recorder }
        saver.onChange = { [weak self] in self?.applyClicks() }
        metronome.onChange = { [weak self] in self?.saver.updateRecorder() }
        mixer.onChange = { [weak self] in self?.applyGains() }
        mixer.onPresetsChange = { [weak self] in self?.saver.updateRecorder() }
        output.onChange = { [weak self] in self?.rebuild() }
        microphone.onUsers = { [weak self] in self?.processesChanged() }
        musicVolume.onGain = { [weak self] in self?.engine?.setInputGain($0) }
        if let saved = UserDefaults.standard.string(forKey: "source"),
           let match = AudioSource.available().first(where: { $0.id == saved }) ?? (saved == "system" ? .system : nil) {
            source = match
        }
        nowPlaying.onEvent = { [weak self] event in self?.handle(event) }
        nowPlaying.onSong = { [weak self] track, position in
            guard let self else { return }
            if nowPlaying.supportsTransport { engine?.mark(Song(track), position: position) }
            if clickedSong?.isSame(as: Song(track)) != true { nextSongHeard = engine?.clock.fed ?? 0 }
            clickedSong = Song(track)
            saver.songStarted(Song(track), at: position)
        }
        nowPlaying.listen(to: source)
        nowPlaying.refresh()
        refreshSources()
    }

    // MARK: Mix

    private func applyGains() {
        guard let engine else { return }
        for (slot, gain) in mixer.gains(for: engine.stemNames).enumerated() { engine.targetGains[slot] = gain }
    }

    // MARK: Metronome

    /// The last song announced, and when it's heard (by `LiveEngine.clock`): until then, the corrections to the
    /// metronome are for the one before it.
    @ObservationIgnored private var clickedSong: Song?
    @ObservationIgnored private var nextSongHeard: Double?

    /// Finds out where the singing begins while the metronome counts it in.
    @ObservationIgnored private var singer: Task<Void, Never>?
    /// The engine that was last given the voice.
    @ObservationIgnored private weak var taught: LiveEngine?

    private func applyClicks() {
        let savesClicks = saver.savesClicks && saver.saving != .off
        let countsIn = engine != nil && metronome.countsIn && (metronome.isOn || savesClicks)
        if !countsIn {
            singer?.cancel()
            singer = nil
        } else if singer == nil {
            singer = Task { await lyrics.follow(self) }
        }
        guard let engine else { return }
        if countsIn, taught !== engine {
            taught = engine
            Task {
                engine.clicker.teach(await CountVoice.words(rate: engine.rate))
                engine.recorder?.teach(await CountVoice.words(rate: 44_100))
            }
        }
        var settings = metronome.settings
        if !metronome.isOn { settings.gain = 0 }
        engine.clicker.set(settings)
        engine.setFindsBeats(metronome.isOn || savesClicks)
    }

    func deletePreset(_ preset: Preset) {
        mixer.deletePreset(preset)
        saver.saveVersions.remove(preset.id)
    }

    #if PROMO
    /// A take shows the app live on a given track without running the engine.
    func promoGoLive(title: String, artist: String, album: String, artwork: URL, latency: Double) {
        nowPlaying.promoShow(title: title, artist: artist, album: album, artwork: artwork)
        saver.save(.off)   // no question about saving songs in the picture
        status = .live
        stats = LiveEngine.Stats(latency: latency, chunkMilliseconds: 600, load: 0.2, underruns: 0, receivingAudio: true,
                                 playing: true, plan: mode.plan)
    }
    #endif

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
        saver.sourceChanged()
        source = newSource
        metronome.newSong()
        nowPlaying.listen(to: newSource)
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
        panel.message = String(localized: "Choose an app to split")
        panel.prompt = String(localized: "Choose")
        NSApp.activate()
        guard panel.runOnTop() == .OK, let id = panel.url.flatMap(Bundle.init(url:))?.bundleIdentifier,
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
        panel.message = String(localized: "Choose a song to split")
        NSApp.activate()
        guard panel.runOnTop() == .OK, let url = panel.url else { return }
        open(url)
    }

    /// Plays a file through Unsung, turning it on if it's off.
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
            let track = await NowPlaying.Track(reading: file, at: url)
            guard source == file else { return }
            nowPlaying.show(file: track)
        }
    }

    func toggleFilePlaying() {
        if !filePlaying, fileDuration > 0, filePosition >= fileDuration - 0.1 { seekFile(to: 0) }
        filePlaying.toggle()
        engine?.setHold(!filePlaying)
    }

    func seekFile(to seconds: Double) {
        filePosition = seconds
        metronome.startOver()
        engine?.seek(to: seconds)
    }

    /// Separates the whole file and saves the chosen versions, much faster than playing it.
    func saveFile() {
        guard canSaveFile, let url = source.file, let track = nowPlaying.track, let separator else { return }
        // Saving goes from the start, where the bars may be counted differently than after a seek.
        let firstBeat = metronome.shift == 0 ? nil : engine?.lastFirstBeat.map { $0 - metronome.offset }
        saver.saveFile(url, as: Song(track), firstBeat: firstBeat, with: separator)
    }

    var canSaveFile: Bool { source.file != nil && nowPlaying.track != nil && separator != nil && !saver.versions.isEmpty }

    /// Quitting: keep a recording that's under way.
    func finishSaving() { engine?.recorder?.finish() }

    // MARK: Screen sharing

    /// Music is only turned down while Unsung is there to turn it back up.
    private func updateMusicVolume() {
        if hidesOriginal, canHideOriginal, engine != nil { musicVolume.lower() } else if musicVolume.isLowering { musicVolume.restore() }
    }

    /// Opening: undoes what a crash left behind. Quitting: puts Music back.
    func restoreMusicVolume() { musicVolume.restore() }
    func restoreMusicVolumeNow() { musicVolume.restoreNow() }

    // MARK: Other audio apps

    /// Another app that may play the original over Unsung's mix.
    private(set) var audioTool: AudioTool?

    /// Asked regularly, because macOS doesn't announce menu bar apps opening and closing.
    private func checkAudioTools() {
        let ignored = UserDefaults.standard.stringArray(forKey: "ignoredTools") ?? []
        let open = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let found = AudioTool.inTheWay(of: source, open: open, ignoring: ignored)
        if found != audioTool { audioTool = found }
    }

    /// Unsung can't see whether the user has excluded it over there, so they say so once.
    func ignore(_ tool: AudioTool) {
        UserDefaults.standard.set((UserDefaults.standard.stringArray(forKey: "ignoredTools") ?? []) + [tool.bundleID],
                                  forKey: "ignoredTools")
        checkAudioTools()
    }

    // MARK: On / off

    func setOn(_ on: Bool) {
        if on { turnOn() } else { turnOff() }
    }

    func turnOn() {
        if isFailed { turnOff() }   // a retry starts from a clean slate
        guard status == .off else { return }
        UserDefaults.standard.set(true, forKey: "on")
        if separator != nil {
            // The model stays loaded while Unsung is off, so turning back on is instant.
            status = .loading
            startListening()
            rebuild()
        } else if ModelLocation.isInstalled {
            load()
        } else {
            download()
        }
    }

    /// True from a first-run download until Unsung is up, so the panel shows its setup page throughout.
    private(set) var settingUp = false
    var showsSetup: Bool {
        guard settingUp else { return false }
        switch status {
        case .installing, .loading, .failed: return true
        default: return false
        }
    }

    /// First run: fetch the stem model, then carry on starting up.
    private func download() {
        settingUp = true
        installer.start { [weak self] in
            self?.status = .installing($0)
        } finished: { [weak self] error in
            if let error { self?.status = .failed(error.localizedDescription) } else { self?.load() }
        }
    }

    /// About what one chunk needs besides the weights and what the model remembers.
    nonisolated static let cacheLimit = 1_200_000_000

    private func load() {
        status = .loading
        let plan = mode.plan
        Task.detached(priority: .userInitiated) {
            do {
                let separator = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
                // MLX keeps freed buffers for reuse and by default lets that cache grow to gigabytes.
                // This still covers reuse, and the rest of the Mac gets its memory back (paging under
                // pressure is what made the audio glitch).
                Memory.cacheLimit = PrismModel.cacheLimit
                // Compile the kernels for this chunk size now, not on the first second of music.
                separator.warmUp(plan)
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
                    self.status = .failed(damaged ? String(localized: "Unsung's model file was damaged, so it has been removed. Turn Unsung on to download it again.")
                                                  : error.localizedDescription)
                }
            }
        }
    }

    func turnOff() {
        installer.cancel()
        settingUp = false
        if engine != nil { perf.event("off") }
        perf.end()
        engine?.stop()
        engine = nil
        applyClicks()
        updateMusicVolume()
        listeners = []
        statsTimer?.invalidate()
        statsTimer = nil
        stats = nil
        tappedProcesses = []
        permissionProblem = false
        audioTool = nil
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
                MainActor.assumeIsolated { self?.output.changed() }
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

    private func processesChanged() {
        refreshSources()
        guard isOn else { return }
        var tapped = tappedProcesses
        if source.target == .system {
            // One that was left out and has quit makes no difference.
            let running = Set(AudioObjects.processes)
            tapped.removeAll { !running.contains($0) }
        }
        if ProcessTap.processes(for: source.target, meetings: microphone.users) != tapped { rebuild() }
    }

    private func rebuild() {
        guard let separator, status != .off else { return }
        engine?.stop()
        engine = nil
        permissionProblem = false
        silentSince = nil
        saver.engineRebuilt()
        metronome.startOver()
        if nextSongHeard != nil { nextSongHeard = 0 }   // the new engine's clock starts at 0
        let speakers = OutputWatcher.Output.current
        if let file = source.file {
            tappedProcesses = []
            play(file, on: speakers, with: separator)
            return
        }
        let processes = ProcessTap.processes(for: source.target, meetings: microphone.users)
        tappedProcesses = processes
        if source.target != .system && processes.isEmpty {
            status = .waiting(String(localized: "Play something in \(source.name)"))
            return
        }
        do {
            let tap = try ProcessTap(target: source.target, processes: processes)
            let recorder = SongRecorder(settings: saver.settings, stems: separator.config.instruments, rate: tap.sampleRate,
                                        untitledName: nowPlaying.supportsTransport ? nil : source.name) { [weak self] status in
                Task { @MainActor in self?.saver.recorderReported(status) }
            }
            let engine = LiveEngine(tap: tap, separator: separator, plan: mode.plan, recorder: recorder)
            self.engine = engine
            if nowPlaying.supportsTransport, let track = nowPlaying.track { engine.mark(Song(track), position: nowPlaying.predictedPosition() ?? .infinity) }
            engine.silenceOutput = debugSilent
            engine.setInputGain(musicVolume.gain)
            MeterHub.shared.engine = engine
            applyGains()
            applyClicks()
            if nowPlaying.supportsTransport { engine.setHold(!nowPlaying.isPlaying && nowPlaying.track != nil) }
            try engine.start()
            output.use(speakers, on: engine.outputDeviceID)
            status = .live
            perf.begin(mode: mode, engine: engine, source: source.name)
            perf.event("start", "\(source.name) → \(engine.outputDeviceName) at \(Int(engine.sampleRate)) Hz")
        } catch {
            engine = nil
            settingUp = false
            status = .failed(error.localizedDescription)
        }
    }

    private func play(_ file: URL, on speakers: OutputWatcher.Output, with separator: ChunkSeparator) {
        do {
            let stream = FileStream(reader: try AudioFileReader(file), separator: separator)
            let engine = LiveEngine(tap: SpeakerOutput(), file: stream, separator: separator, plan: LatencyMode.studio.plan)
            self.engine = engine
            MeterHub.shared.engine = engine
            applyGains()
            applyClicks()
            if filePosition > 0 { engine.seek(to: filePosition) }
            engine.setHold(!filePlaying)
            try engine.start()
            output.use(speakers, on: engine.outputDeviceID)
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
            metronome.startOver()
            saver.lostAudio()
        }
    }

    private func updateStats() {
        updateMusicVolume()
        checkAudioTools()
        guard let engine else { return }
        nowPlaying.checkPosition()
        if let start = nextSongHeard, engine.clock.heard >= start {
            nextSongHeard = nil
            metronome.newSong()
        }
        if engine.hasFailed {
            engine.stop()
            self.engine = nil
            status = .failed(String(localized: "Unsung stopped because the GPU kept reporting errors. Turn Unsung on to try again."))
            return
        }
        let latest = engine.stats
        if source.file == nil {
            perf.tick(engine: engine, stats: latest, mode: mode)
        } else if filePlaying {
            filePosition = engine.filePosition
            if engine.fileEnded, let failure = engine.fileFailure {
                engine.stop()
                self.engine = nil
                status = .failed(failure)
                return
            }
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
        if source.file != nil { return false }   // Unsung plays it itself, so there's nothing to hear
        if nowPlaying.supportsTransport, nowPlaying.track != nil { return nowPlaying.isPlaying }
        // Browsers and the rest don't say, but Core Audio knows which apps have their output running.
        let processes = source.target == .system
            ? AudioObjects.processes.filter { !tappedProcesses.contains($0) } : tappedProcesses
        return processes.contains(where: AudioObjects.isRunningOutput)
    }

    // MARK: Windows

    /// The IDs of the windows that are open, minimized ones included. The menu bar panel isn't one.
    var openWindows: Set<String> = []
    /// The main window shows just the lyrics, as when they're opened from the menu bar. Lasts until it's closed.
    var onlyLyrics = false
    /// Any window that opens at launch is open by now. Launched in the background, Unsung may open none.
    var hasLaunched = false
}

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = Foundation.pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}

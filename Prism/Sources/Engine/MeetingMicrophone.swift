import AVFoundation
import CoreAudio
import Synchronization

/// One of the Mac's microphones, to take your voice from. The choice is in the settings, where the helper sees it too.
nonisolated struct VoiceChoice: Hashable, Sendable {
    /// Core Audio's UID.
    var id: String
    var name: String

    /// No microphone at all: the meeting only gets Unsung's mix.
    static let nobody = VoiceChoice(id: "", name: "")

    /// nil for the one that's chosen in System Settings.
    static var chosen: VoiceChoice? {
        get {
            guard let kept = UserDefaults.standard.stringArray(forKey: "voice"), kept.count == 2 else { return nil }
            return VoiceChoice(id: kept[0], name: kept[1])
        }
        set { UserDefaults.standard.set(newValue.map { [$0.id, $0.name] }, forKey: "voice") }
    }

    /// Every microphone there is, except Unsung's own devices.
    static var available: [VoiceChoice] {
        AudioObjects.list(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { device in
            guard !AudioObjects.list(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty,
                  AudioObjects.value(device, kAudioDevicePropertyIsHidden, default: UInt32(0)) == 0,
                  let id = AudioObjects.uid(device), !isOurs(id), let name = AudioObjects.name(device) else { return nil }
            return VoiceChoice(id: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The ones to try, best first: a chosen one may be unplugged. None if nobody is to be heard.
    static func inOrder(chosen: String?, system: String?) -> [String] {
        if chosen == nobody.id { return [] }
        return [chosen, system, "BuiltInMicrophoneDevice"].compactMap(\.self).filter { !isOurs($0) }
    }

    private static func isOurs(_ id: String) -> Bool { id.hasPrefix("com.createchstudio.prism") }
}

/// The microphone Unsung offers to meeting apps, so that the others hear your voice and Unsung's mix without the
/// original. Turns it on and off, and sends the mix to the process behind it (`MicrophoneHelper`).
@Observable
final class MeetingMicrophone {
    private(set) var isOn = UserDefaults.standard.bool(forKey: "offersMicrophone") {
        didSet { UserDefaults.standard.set(isOn, forKey: "offersMicrophone") }
    }
    /// It was wanted, but Unsung isn't allowed to use your microphone.
    private(set) var isDenied = false
    /// Just turned on: says what to do in the meeting.
    private(set) var isNew = false

    /// Where your voice comes from; nil for the one that's chosen in System Settings.
    var voice = VoiceChoice.chosen { didSet { VoiceChoice.chosen = voice } }
    private(set) var voices: [VoiceChoice] = []

    /// The apps that are using it. Their sound is the others in the meeting, who mustn't get it back.
    @ObservationIgnored private(set) var users: Set<pid_t> = [] { didSet { if users != oldValue { onUsers?() } } }
    @ObservationIgnored var onUsers: (() -> Void)?
    @ObservationIgnored private var watcher: Task<Void, Never>?

    @ObservationIgnored private var deviceListener: AudioListener?
    @ObservationIgnored private var helper: Process?
    @ObservationIgnored private var sender: MixSender?
    @ObservationIgnored private var mix: MixSender.Source?

    /// Launching: picks up where it was left.
    func restore() { if isOn { start() } }

    func set(_ on: Bool) {
        isOn = on
        isDenied = false
        isNew = on
        if on { start() } else { stop() }
    }

    func explained() { isNew = false }

    /// Sends what `engine` plays. Call it before the engine starts.
    func use(_ engine: LiveEngine?) {
        mix = engine.map { MixSender.Source(ring: RingBuffer(channels: 2, capacity: Int($0.rate)), rate: $0.rate) }
        engine?.recording = mix?.ring
        sender?.source.withLock { $0 = mix }
    }

    private func start() {
        Task {
            let isAllowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard isOn, helper == nil else { return }
            guard isAllowed else {
                isOn = false
                isNew = false
                isDenied = true
                return
            }
            launch()
            deviceListener = AudioObjects.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) { [weak self] in
                MainActor.assumeIsolated { self?.findVoices() }
            }
            findVoices()
            watcher = Task { await watchUsers() }
        }
    }

    /// Core Audio doesn't say who is using a tap's device, so while it's in use, that's every app that's taking in sound.
    private func watchUsers() async {
        var lastSeen: [pid_t: Date] = [:]
        while !Task.isCancelled {
            let found = await Task.detached { () -> Set<pid_t> in
                let device = AudioObjects.device(withUID: MicrophoneHelper.uid)
                guard device != kAudioObjectUnknown,
                      AudioObjects.value(device, kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0 else { return [] }
                return Set(AudioObjects.processes.filter { AudioObjects.isRunningInput($0) && !AudioObjects.isOurs($0) }
                    .map(AudioObjects.owner))
            }.value
            guard !Task.isCancelled else { return }
            for user in found { lastSeen[user] = .now }
            // Meeting apps let go and take it again while they start, and each change interrupts what's playing.
            users = Set(lastSeen.filter { $0.value.timeIntervalSinceNow > -10 }.keys)
            try? await Task.sleep(for: .seconds(0.5))
        }
    }

    /// Not on the main thread: while a meeting app starts, the Mac's audio can take half a minute to answer.
    private func findVoices() {
        Task { voices = await Task.detached { VoiceChoice.available }.value }
    }

    private func launch() {
        let process = Process(), pipe = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--microphone"]
        process.standardInput = pipe
        process.terminationHandler = { _ in Task { @MainActor in await self.ended(process) } }
        // Writing to a helper that's gone would otherwise end Unsung as well.
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { return prismLog.error("microphone: \(error, privacy: .public)") }
        helper = process
        let sender = MixSender(to: pipe.fileHandleForWriting)
        sender.source.withLock { $0 = mix }
        sender.start()
        self.sender = sender
    }

    private func stop() {
        deviceListener = nil
        watcher?.cancel()
        watcher = nil
        users = []
        sender?.stop()   // which ends the helper
        sender = nil
        helper = nil
    }

    /// It should only end when it's told to.
    private func ended(_ process: Process) async {
        guard helper === process else { return }
        prismLog.error("microphone: ended by itself (\(process.terminationStatus))")
        try? await Task.sleep(for: .seconds(2))
        guard helper === process else { return }
        sender?.stop()
        launch()
    }
}

/// Passes on what the speakers get, at the microphone's sample rate.
nonisolated final class MixSender: Sendable {
    struct Source: Sendable { var ring: RingBuffer; var rate: Double }

    let source = Mutex<Source?>(nil)
    private let output: FileHandle
    private let isRunning = Atomic<Bool>(true)

    init(to output: FileHandle) { self.output = output }

    func start() {
        let thread = Thread { self.work() }
        thread.name = "Unsung microphone"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() { isRunning.store(false, ordering: .relaxed) }

    private func work() {
        var current: Source?, resampler: StreamResampler?
        while isRunning.load(ordering: .relaxed) {
            usleep(20_000)
            let next = source.withLock { $0 }
            if next?.ring !== current?.ring {
                current = next
                resampler = next.flatMap { $0.rate == MicrophoneSound.rate ? nil : StreamResampler(from: $0.rate, to: MicrophoneSound.rate, channels: 2) }
            }
            guard let block = current?.ring.readAll(), !block.isEmpty else { continue }
            let sound = resampler?.process(block) ?? block
            let samples = zip(sound[0], sound[1]).flatMap { [$0, $1] }
            // The helper is gone.
            guard (try? output.write(contentsOf: samples.withUnsafeBytes { Data($0) })) != nil else { break }
        }
        try? output.close()
    }
}

import Accelerate
import AVFoundation
import CoreAudio
import Synchronization

/// What Unsung runs as with `--microphone`: a microphone for meetings, with your voice and Unsung's mix in it.
///
/// macOS has no way to make a microphone without a driver, but a tap can pass for one. This plays the two to the
/// built-in speakers, takes them away from there with a muted tap, so nobody hears them, and offers the tap as an
/// input device. It has to be a process of its own, because a tap can't tell this apart from what Unsung plays for you.
///
/// The mix comes in through standard input. When that ends, Unsung is gone, however it went, and so is the microphone.
final class MicrophoneHelper {
    /// Test copies have their own, by their bundle ID.
    nonisolated static let uid = "\(Bundle.main.bundleIdentifier ?? "com.createchstudio.prism").microphone"

    private let sound = MicrophoneSound()
    private let voice: Voice
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var speakers = AudioObjectID(kAudioObjectUnknown)
    /// Plays while a meeting is listening. The rest of the time your microphone is left alone.
    private var player: AUAudioUnit?
    private var listeners: [AudioListener] = []
    private var useListener: AudioListener?
    private var played = 0
    /// When it was last seen playing. This clock stands still while the Mac sleeps, as the sound does.
    private var lastPlayed = SuspendingClock.now

    static func run() -> Never {
        let helper = MicrophoneHelper()
        signal(SIGTERM, SIG_IGN)
        let ending = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        ending.setEventHandler { MainActor.assumeIsolated { helper.end() } }
        ending.resume()
        let sound = helper.sound
        Thread.detachNewThread {
            sound.readMix(from: STDIN_FILENO)
            DispatchQueue.main.async { helper.end() }
        }
        // macOS doesn't announce everything that can go wrong, so it also looks for itself.
        let timer = Timer(timeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { helper.lookAround() } }
        RunLoop.main.add(timer, forMode: .common)
        helper.lookAround()
        while true { RunLoop.main.run() }
    }

    private init() {
        voice = Voice(sound: sound)
        // Some meeting apps restart the Mac's audio, and everything made with it is gone then.
        listeners = [AudioObjects.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted) { [weak self] in
            MainActor.assumeIsolated { self?.close("the audio service restarted") }
        }]
    }

    private func end() {
        close("Unsung is done with it")
        exit(0)
    }

    private func lookAround() {
        do {
            if device == kAudioObjectUnknown { try open() }
            let isUsed = AudioObjects.value(device, kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0
            if isUsed, player == nil { try play() } else if !isUsed, player != nil { pause() }
        } catch {
            return close(error.localizedDescription)   // and try again in a second
        }
        guard player != nil else { return }
        voice.follow()
        let now = sound.played.load(ordering: .relaxed)
        if now != played {
            played = now
            lastPlayed = .now
        } else if SuspendingClock.now - lastPlayed > .seconds(3) {
            close("nothing has played for 3 seconds")
        }
    }

    // MARK: The device

    private func open() throws {
        let name = String(localized: "Unsung Microphone")
        // Both outlive a crash. Another copy's tap still has its process in it.
        let left = AudioObjects.device(withUID: Self.uid)
        if left != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(left) }
        for (tap, description) in AudioObjects.taps where description.name == name && description.processes.isEmpty {
            AudioHardwareDestroyProcessTap(tap)
        }

        // Always the built-in ones, so that headphones coming and going change nothing. Few Macs have none.
        speakers = AudioObjects.device(withUID: "BuiltInSpeakerDevice")
        if speakers == kAudioObjectUnknown { speakers = AudioObjects.defaultOutputDevice }
        guard let clock = AudioObjects.uid(speakers) else { throw CoreAudioError(what: "Finding the output device", status: -1) }

        let own = AudioObjects.processes.filter { AudioObjects.pid(ofProcess: $0) == getpid() }
        guard !own.isEmpty else { throw CoreAudioError(what: "Creating the audio tap", status: -1) }
        let description = CATapDescription(stereoMixdownOfProcesses: own)
        description.name = name
        description.isPrivate = false
        description.muteBehavior = .muted
        // Otherwise one that's left behind takes in whatever starts next with this bundle ID, and Unsung itself goes silent.
        description.isProcessRestoreEnabled = false
        try check(AudioHardwareCreateProcessTap(description, &tap), "Creating the audio tap")
        try check(AudioHardwareCreateAggregateDevice([
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: Self.uid,
            kAudioAggregateDeviceIsPrivateKey: false,
            // Without a real device's clock, Lark hears nothing and goes back to another microphone.
            kAudioAggregateDeviceClockDeviceKey: clock,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ] as CFDictionary, &device), "Creating the aggregate device")
        useListener = AudioObjects.listen(device, kAudioDevicePropertyDeviceIsRunningSomewhere) { [weak self] in
            MainActor.assumeIsolated { self?.lookAround() }
        }
        prismLog.notice("microphone: ready, played to \(clock, privacy: .public)")
    }

    private func close(_ reason: String) {
        prismLog.notice("microphone: closed, \(reason, privacy: .public)")
        pause()
        useListener = nil
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: Playing

    private func play() throws {
        prismLog.notice("microphone: in use")
        let unit = try AUAudioUnit(componentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        try unit.setDeviceID(speakers)
        try unit.inputBusses[0].setFormat(AVAudioFormat(standardFormatWithSampleRate: MicrophoneSound.rate, channels: 2)!)
        unit.maximumFramesToRender = AUAudioFrameCount(MicrophoneSound.maxFrames)
        sound.startOver()
        unit.outputProvider = sound.provider
        try unit.allocateRenderResources()
        try unit.startHardware()
        player = unit
        lastPlayed = .now
    }

    private func pause() {
        guard let player else { return }
        prismLog.notice("microphone: not in use")
        player.stopHardware()
        player.deallocateRenderResources()
        self.player = nil
        voice.stop()
    }
}

/// Your microphone.
private final class Voice {
    private let session = AVCaptureSession()
    private let receiver: Receiver
    private var used: AVCaptureDevice?

    init(sound: MicrophoneSound) {
        receiver = Receiver(sound: sound)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: MicrophoneSound.rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ]
        output.setSampleBufferDelegate(receiver, queue: DispatchQueue(label: "Unsung microphone", qos: .userInteractive))
        session.addOutput(output)
    }

    /// Moves to the microphone that's wanted now, if it isn't that one already.
    func follow() {
        let wanted = VoiceChoice.inOrder(chosen: VoiceChoice.chosen?.id, system: AudioObjects.uid(AudioObjects.defaultInputDevice))
        if wanted.isEmpty, used != nil {
            prismLog.notice("microphone: hearing nobody")
            stop()
        }
        for id in wanted {
            // One that has been unplugged stays disconnected, even once it's back: then it's another object.
            if let used, used.uniqueID == id, used.isConnected { return }
            guard let device = AVCaptureDevice(uniqueID: id), let input = try? AVCaptureDeviceInput(device: device) else { continue }
            return use(input)
        }
    }

    private func use(_ input: AVCaptureDeviceInput) {
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        if session.canAddInput(input) {
            session.addInput(input)
            used = input.device
            prismLog.notice("microphone: hearing \(input.device.localizedName, privacy: .public)")
        }
        session.commitConfiguration()
        if !session.isRunning { session.startRunning() }
    }

    func stop() {
        session.stopRunning()
        session.inputs.forEach(session.removeInput)
        used = nil
    }

    private nonisolated final class Receiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        private let feed: MicrophoneFeed
        private let canceller: EchoCanceller
        init(sound: MicrophoneSound) {
            feed = sound.voice
            canceller = EchoCanceller(mix: sound.speakers)
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let block = buffer.dataBuffer, let bytes = try? block.dataBytes() else { return }
            bytes.withUnsafeBytes { bytes in
                feed.ring.write([canceller.process(bytes.bindMemory(to: Float.self))])
            }
        }
    }
}

/// What the microphone carries: the voice, and Unsung's mix under it.
nonisolated final class MicrophoneSound: Sendable {
    static let rate = 48_000.0
    static let maxFrames = 4_096
    /// The mix is half as loud as you hear it, so that a voice stands out and the two together rarely go over full scale.
    static let mixGain: Float = 0.5

    let voice = MicrophoneFeed(channels: 1)
    let mix = MicrophoneFeed(channels: 2)
    /// The mix again, for `EchoCanceller`.
    let speakers = RingBuffer(channels: 2, capacity: Int(rate))
    /// Frames played so far.
    let played = Atomic<Int>(0)

    /// Forgets what came in while nobody was listening.
    func startOver() {
        voice.startOver()
        mix.startOver()
    }

    var provider: AURenderPullInputBlock {
        { [self] _, _, frames, _, output in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count == 2, let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self), frames <= Self.maxFrames else { return kAudioUnitErr_FormatNotSupported }
            play(left, right, frames: Int(frames))
            return noErr
        }
    }

    /// On the audio thread.
    func play(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int) {
        vDSP_vclr(left, 1, vDSP_Length(frames))
        vDSP_vclr(right, 1, vDSP_Length(frames))
        voice.add(to: left, right, frames: frames, gain: 1)
        mix.add(to: left, right, frames: frames, gain: Self.mixGain)
        var low: Float = -1, high: Float = 1
        vDSP_vclip(left, 1, &low, &high, left, 1, vDSP_Length(frames))
        vDSP_vclip(right, 1, &low, &high, right, 1, vDSP_Length(frames))
        played.add(frames, ordering: .relaxed)
    }

    /// Takes in Unsung's mix, stereo and interleaved, until there's no more.
    func readMix(from file: Int32) {
        let frame = 2 * MemoryLayout<Float>.size
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1_024 * frame, alignment: MemoryLayout<Float>.alignment)
        defer { buffer.deallocate() }
        var kept = 0   // of a frame that hasn't come in whole
        while true {
            let count = read(file, buffer.baseAddress! + kept, buffer.count - kept)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            let frames = (kept + count) / frame
            for ring in [mix.ring, speakers] {
                ring.write(interleaved: buffer.baseAddress!.assumingMemoryBound(to: Float.self), stride: 2, frames: frames)
            }
            kept = (kept + count) % frame
            memmove(buffer.baseAddress!, buffer.baseAddress! + frames * frame, kept)
        }
    }
}

/// Sound on its way from one device's clock to another's. The clocks never quite agree, so it keeps a little in hand,
/// and skips ahead if that ever grows.
nonisolated final class MicrophoneFeed: @unchecked Sendable {
    /// 50 ms.
    static let cushion = Int(MicrophoneSound.rate / 20)

    let ring: RingBuffer
    // Only the audio thread touches these.
    private var isFlowing = false
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: MicrophoneSound.maxFrames)

    init(channels: Int) { ring = RingBuffer(channels: channels, capacity: Int(MicrophoneSound.rate)) }
    deinit { scratch.deallocate() }

    /// Only while nothing plays.
    func startOver() {
        ring.discard(upTo: ring.writePosition)
        isFlowing = false
    }

    func add(to left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int, gain: Float) {
        if ring.available > Self.cushion * 4 { ring.discard(upTo: ring.writePosition - Self.cushion) }
        guard isFlowing || ring.available >= Self.cushion else { return }
        let count = min(frames, ring.available)
        var gain = gain
        for side in 0..<2 {
            let output = side == 0 ? left : right
            ring.peek(channel: min(side, ring.channels - 1), into: scratch, frames: count)
            vDSP_vsma(scratch, 1, &gain, output, 1, output, 1, vDSP_Length(count))
        }
        ring.consume(count)
        isFlowing = count == frames
    }
}

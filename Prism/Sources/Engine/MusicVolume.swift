import AppKit

/// Runs AppleScript against a player: `NowPlaying`, or a pretend one in the tests.
protocol ScriptRunner: AnyObject {
    func run(_ source: String, then handle: (@Sendable (NSAppleEventDescriptor) -> Void)?)
    func runNow(_ source: String) -> Bool
}

extension NowPlaying: ScriptRunner {}

/// Keeps Music out of screen sharing by turning its own volume almost all the way down.
///
/// Muting the tapped app only silences the speakers: anything else that records the Mac still gets the
/// original, on top of Unsung's mix, and macOS has no way to stop that. What it records is the sound after
/// Music's own volume, though, so Music plays about 40 dB down and the engine turns it back up. The samples
/// are floating point, so nothing is lost on the way.
final class MusicVolume {
    /// The lowest volume that isn't silence. Music's gain is (volume − 1) / 99.
    private static let low = 2
    /// The loudest Music can be at `low`, with room for peaks over full scale.
    nonisolated static let lowPeak: Float = 2 / 99

    /// What the engine multiplies Music's sound by.
    private(set) var gain: Float = 1 { didSet { if gain != oldValue { onGain?(gain) } } }
    var onGain: ((Float) -> Void)?

    private let player: any ScriptRunner
    private let settings: UserDefaults
    private(set) var isLowering = false
    private var asked = Date.distantPast
    private var observer: NSObjectProtocol?
    /// The volume to go back to. On disk, so that a crash doesn't leave Music quiet for good.
    private var kept: Int? {
        get { settings.object(forKey: "musicVolume") as? Int }
        set { settings.set(newValue, forKey: "musicVolume") }
    }

    init(player: any ScriptRunner, settings: UserDefaults = .standard) {
        self.player = player
        self.settings = settings
        // Music remembers its volume when it quits, so one that was closed while quiet opens quiet.
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let id = app?.bundleIdentifier
            MainActor.assumeIsolated { if id == NowPlaying.music, let self, !self.isLowering { self.restore() } }
        }
    }

    /// Turns Music down and keeps it there. Call it regularly: if the user moves Music's volume, that
    /// becomes the volume to play at.
    func lower() {
        isLowering = true
        guard Date().timeIntervalSince(asked) >= 1 else { return }
        asked = Date()
        player.run("if application \"Music\" is running then tell application \"Music\" to return sound volume") { result in
            let volume = Int(result.int32Value), answered = result.descriptorType != typeNull
            Task { @MainActor in if answered { self.found(volume) } }
        }
    }

    private func found(_ volume: Int) {
        guard isLowering else { return }
        if volume != Self.low || kept == nil { kept = volume }   // before turning it down, in case Unsung crashes
        guard volume != Self.low else { return apply() }
        player.run("if application \"Music\" is running then tell application \"Music\" to set sound volume to \(Self.low)") { _ in
            Task { @MainActor in self.apply() }
        }
    }

    private func apply() {
        guard isLowering, let kept else { return }
        gain = Float(max(kept - 1, 0))
    }

    /// Puts Music's volume back, unless it has been changed since.
    func restore() {
        isLowering = false
        asked = .distantPast
        gain = 1   // first, or the full volume would be turned up as well
        guard let kept else { return }
        player.run(Self.restoring(kept)) { result in
            let done = result.booleanValue
            Task { @MainActor in if done, !self.isLowering { self.kept = nil } }
        }
    }

    /// Quitting: the same, but finished before it returns.
    func restoreNow() {
        guard isLowering, let kept else { return }
        isLowering = false
        if player.runNow(Self.restoring(kept)) { self.kept = nil }
    }

    /// Answers true once it's done. Never opens Music just for this.
    private static func restoring(_ volume: Int) -> String {
        """
        if application "Music" is not running then return false
        with timeout of 2 seconds
            tell application "Music"
                if sound volume is \(low) then set sound volume to \(volume)
            end tell
        end timeout
        return true
        """
    }
}

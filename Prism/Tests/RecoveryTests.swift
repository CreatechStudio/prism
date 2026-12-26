import AppKit
import CoreAudio
import Testing

/// Music, as far as `MusicVolume`'s scripts can tell.
private final class PretendMusic: ScriptRunner {
    var volume = 80
    var isRunning = true

    func run(_ source: String, then handle: (@Sendable (NSAppleEventDescriptor) -> Void)?) { handle?(answer(source)) }
    func runNow(_ source: String) -> Bool { answer(source).booleanValue }

    private func answer(_ source: String) -> NSAppleEventDescriptor {
        if source.contains("return sound volume") { return isRunning ? NSAppleEventDescriptor(int32: Int32(volume)) : .null() }
        guard isRunning else { return NSAppleEventDescriptor(boolean: false) }
        if let match = source.firstMatch(of: /if sound volume is (\d+) then set sound volume to (\d+)/) {
            if volume == Int(match.1) { volume = Int(match.2)! }
        } else if let match = source.firstMatch(of: /set sound volume to (\d+)/) {
            volume = Int(match.1)!
        }
        return NSAppleEventDescriptor(boolean: true)
    }
}

/// Unsung turns Music almost off while it plays. If it crashes then, the next launch has to put Music right.
struct RecoveryTests {
    private let music = PretendMusic()
    private let suite = "PrismTests-\(UUID().uuidString)"
    private var settings: UserDefaults { UserDefaults(suiteName: suite)! }

    /// Turns Music down and then forgets all about it, as a crash would.
    private func crashWhilePlaying() async throws {
        let volume = MusicVolume(player: music, settings: settings)
        volume.lower()
        try await keepGoing(until: { volume.gain != 1 })
        #expect(music.volume == 2)
        #expect(volume.gain == 79)   // Music's gain is (volume − 1) / 99
    }

    private func forget() { settings.removePersistentDomain(forName: suite) }

    @Test func theNextLaunchTurnsMusicBackUp() async throws {
        defer { forget() }
        try await crashWhilePlaying()
        MusicVolume(player: music, settings: settings).restore()
        #expect(music.volume == 80)
        try await keepGoing(until: { settings.object(forKey: "musicVolume") == nil })
    }

    @Test func theNextLaunchLeavesAVolumeTheUserHasChanged() async throws {
        defer { forget() }
        try await crashWhilePlaying()
        music.volume = 50
        MusicVolume(player: music, settings: settings).restore()
        #expect(music.volume == 50)
    }

    @Test func theVolumeIsKeptUntilMusicIsOpen() async throws {
        defer { forget() }
        try await crashWhilePlaying()
        music.isRunning = false
        let volume = MusicVolume(player: music, settings: settings)
        volume.restore()
        try await Task.sleep(for: .milliseconds(50))
        #expect(settings.integer(forKey: "musicVolume") == 80)
        music.isRunning = true
        volume.restore()
        #expect(music.volume == 80)
    }

    @Test func startingAgainAfterACrashDoesNotTakeTheLowVolumeForTheUsers() async throws {
        defer { forget() }
        try await crashWhilePlaying()
        try await crashWhilePlaying()
        let volume = MusicVolume(player: music, settings: settings)
        volume.lower()
        try await keepGoing(until: { volume.gain != 1 })
        volume.restoreNow()
        #expect(music.volume == 80)
    }

    // MARK: Switching devices

    @Test func aDeviceThatComesAndGoesIsOneChange() async throws {
        var current = OutputWatcher.Output(device: 1, rate: 48_000), changes = 0
        let watcher = OutputWatcher { current }
        watcher.onChange = { changes += 1 }
        watcher.use(current, on: AudioObjectID(kAudioObjectUnknown))
        // AirPods connecting: several notifications in a row.
        for device: AudioObjectID in [2, 1, 2] {
            current.device = device
            watcher.changed()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(changes == 0)
        try await Task.sleep(for: .milliseconds(500))
        #expect(changes == 1)
    }

    @Test func aNewSampleRateIsAChangeAndNothingNewIsNot() async throws {
        var current = OutputWatcher.Output(device: 1, rate: 48_000), changes = 0
        let watcher = OutputWatcher { current }
        watcher.onChange = { changes += 1 }
        watcher.use(current, on: AudioObjectID(kAudioObjectUnknown))
        watcher.changed()
        try await Task.sleep(for: .milliseconds(500))
        #expect(changes == 0)
        current.rate = 24_000   // the same AirPods, in a call
        watcher.changed()
        try await Task.sleep(for: .milliseconds(500))
        #expect(changes == 1)
        // The engine couldn't start on the last one, so the same one is worth another try.
        watcher.release()
        watcher.changed()
        try await Task.sleep(for: .milliseconds(500))
        #expect(changes == 2)
    }
}

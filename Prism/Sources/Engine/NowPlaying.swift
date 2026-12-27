import AppKit
import Foundation
import os

nonisolated let prismLog = Logger(subsystem: "com.createchstudio.prism", category: "live")

/// Follows Spotify and Apple Music through the notifications they broadcast, so the pipeline can
/// hold on pause (instant, no latency on resume) and drop stale audio on a skip or seek.
///
/// Other apps are followed through `SystemPlayer`, for their songs' names, covers and lyrics. What they say is too
/// loose for the rest: another tab may be heard while a browser's song is paused, so nothing is held or dropped.
@Observable
final class NowPlaying {
    struct Track: Equatable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var duration: Double?
        var artwork: URL?
    }

    enum Event { case paused, resumed, jumped }

    private(set) var track: Track?
    private(set) var isPlaying = false
    /// The last track found to be playing in Dolby Atmos. Its mix can start later than the stereo one.
    private(set) var atmosID: String?
    /// True when macOS refused to let Unsung control the player (Automation permission).
    private(set) var automationDenied = false
    /// The app the notifications should come from (the tapped app). Changing it forgets the last
    /// app's track, so the header and the pause hold never show or act on another app's state.
    private(set) var bundleID: String?
    /// True while the songs come from `SystemPlayer`.
    private(set) var followsSystem = false
    /// The app that's playing, which with All Mac Audio can be any.
    private(set) var player: String?
    @ObservationIgnored private let system = SystemPlayer()
    @ObservationIgnored private var forgetting: Task<Void, Never>?
    var onEvent: ((Event) -> Void)?
    /// A song started (or Unsung found one already playing), this many seconds in.
    var onSong: ((Track, Double) -> Void)?

    private var position: Double?
    private var positionStamp = Date()
    /// Music said a song had started, but not where: `position` is a guess until it has been asked.
    private var positionIsGuess = false
    private var lastChecked = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private var artworkCache: [String: URL] = [:]

    static let spotify = "com.spotify.client"
    static let music = "com.apple.Music"

    init() {
        system.onReport = { [weak self] in self?.receive($0) }
        let center = DistributedNotificationCenter.default()
        for (name, app) in [("com.spotify.client.PlaybackStateChanged", Self.spotify), ("com.apple.Music.playerInfo", Self.music)] {
            observers.append(center.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] note in
                nonisolated(unsafe) let info = note.userInfo ?? [:]
                MainActor.assumeIsolated { self?.receive(info, from: app) }
            })
        }
    }

    /// Spotify and Music say exactly what they're doing, and do as they're told.
    var supportsTransport: Bool { bundleID == Self.spotify || bundleID == Self.music }
    /// Whether this source's songs can be known at all, and so have lyrics.
    var followsSongs: Bool { supportsTransport || followsSystem }
    /// Whether there's something to play, pause and skip.
    var canControl: Bool { supportsTransport || followsSystem && track != nil }

    func listen(to source: AudioSource) {
        let changed = bundleID != source.bundleID
        bundleID = source.bundleID
        let follows = !supportsTransport && (source.target == .system || source.bundleID != nil)
        if changed || follows != followsSystem {
            forget()
            automationDenied = false
        }
        player = supportsTransport ? bundleID : nil
        followsSystem = follows
        // Afresh, because it only speaks when something changes.
        system.stop()
        if follows { system.start() }
    }

    private func forget() {
        forgetting?.cancel()
        forgetting = nil
        track = nil
        isPlaying = false
        position = nil
    }

    /// Another app has something to say. Only one is heard about at a time: the last to start playing.
    func receive(_ report: SystemPlayer.Report) {
        guard followsSystem else { return }
        guard bundleID.map(report.isFrom) ?? true, let title = report.title, !title.isEmpty else {
            // It may only be between songs, or drowned out by a notification.
            if track != nil, forgetting == nil {
                forgetting = Task {
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { forget() }
                }
            }
            return
        }
        forgetting?.cancel()
        forgetting = nil
        player = report.parent ?? report.app
        reporter = report.app
        let artist = report.artist ?? "", id = "\(report.app ?? "")\n\(title)\n\(artist)", isNew = track?.id != id
        if let artwork = report.artwork {
            let file = Self.covers.appendingPathComponent(UUID().uuidString)
            if (try? artwork.write(to: file)) != nil { artworkCache[id] = file }
        }
        let expected = isNew ? 0 : predictedPosition() ?? 0
        isPlaying = report.playing
        position = report.elapsedtime ?? expected
        positionStamp = report.elapsedtime == nil ? Date() : Date(timeIntervalSince1970: report.timestamp)
        let new = Track(id: id, title: title, artist: artist, album: report.album ?? "", duration: report.duration.flatMap { $0 > 0 ? $0 : nil },
                        artwork: artworkCache[id])
        if track != new { track = new }
        if isNew { onSong?(new, position ?? 0) }
    }

    /// Whom to send commands: `player`, or the helper it plays through.
    @ObservationIgnored private var reporter: String?

    /// Shows a local file's details, or clears them (nil).
    func show(file track: Track?) {
        guard !followsSongs else { return }
        self.track = track
    }

    func predictedPosition(at date: Date = Date()) -> Double? {
        guard let position else { return nil }
        return isPlaying ? position + date.timeIntervalSince(positionStamp) : position
    }

    #if PROMO
    private var promoLocked = false

    func promoShow(title: String, artist: String, album: String, artwork: URL) {
        promoLocked = true
        followsSystem = false
        system.stop()
        bundleID = Self.spotify
        isPlaying = true
        track = Track(id: "promo", title: title, artist: artist, album: album, duration: nil, artwork: artwork)
    }
    #endif

    private func receive(_ info: [AnyHashable: Any], from app: String) {
        guard app == bundleID else { return }
        #if PROMO
        if promoLocked { return }
        #endif
        let state = info["Player State"] as? String ?? ""
        let nowPlaying = state == "Playing"
        let previous = track
        var id = (info["Track ID"] as? String) ?? Self.persistentID(info["PersistentID"]) ?? (info["Name"] as? String ?? "")
        // Music's notifications leave out the ID of a song that isn't in the library, but its scripts give one.
        // Without this, a pause would look like a new song starting from the top.
        if app == Self.music, let previous, previous.title == info["Name"] as? String,
           previous.artist == info["Artist"] as? String ?? "", previous.album == info["Album"] as? String ?? "" { id = previous.id }
        let durationMs = (info["Duration"] as? Double) ?? (info["Total Time"] as? Double)
        let expected = predictedPosition()
        // Music's notifications carry no position: keep time from the start of each track instead.
        let newPosition = info["Playback Position"] as? Double
            ?? (app == Self.music ? (previous?.id == id ? expected : 0) : nil)
        let duration = previous?.duration
        var startsSong = previous?.id != id

        if let previous, previous.id != id {
            // A new track. If the last one was nearly over it's a natural segue, and the tail still in
            // the pipeline should play out; otherwise it was a skip. Spotify announces the next track
            // when its crossfade starts (up to 12 s early), and a wrong flush cuts music while a missed
            // one only lets a few seconds of the old song finish, so only a clear skip flushes.
            let skipped = previous.duration.flatMap { duration in expected.map { $0 < duration - 15 } } ?? false
            prismLog.notice("track \(previous.title, privacy: .public) → \(info["Name"] as? String ?? "", privacy: .public): expected \(expected ?? -1) of \(previous.duration ?? -1), skipped \(skipped)")
            if skipped { onEvent?(.jumped) }
        } else if previous != nil, let newPosition, let expected, abs(newPosition - expected) > 1.5 {
            // Back to the start from the last few seconds is the same track looping (repeat one), not a seek.
            // Music has to be asked, so by then the track may be a few seconds in again.
            let looped = duration.map { expected > $0 - 15 && newPosition < max(3, expected - $0 + 1.5) } == true
            prismLog.notice("\(looped ? "loop" : "seek", privacy: .public) \(expected) → \(newPosition)")
            if !looped { onEvent?(.jumped) }
            startsSong = newPosition < 2
        }

        if nowPlaying != isPlaying || previous?.id != id {
            // A player that stops at the end of a playlist or album is seconds ahead of what Unsung is
            // playing: let that tail play out instead of holding it.
            let reachedEnd = !nowPlaying && previous?.id == id
                && duration.flatMap { duration in expected.map { $0 > duration - 2.5 } } == true
            if reachedEnd {
                prismLog.notice("end of \(previous?.title ?? "", privacy: .public): letting the tail play out")
            } else {
                onEvent?(nowPlaying ? .resumed : .paused)
            }
        }

        isPlaying = nowPlaying
        positionIsGuess = app == Self.music && info["Playback Position"] == nil && (positionIsGuess || previous?.id != id)
        position = newPosition
        positionStamp = Date()
        track = Track(id: id, title: info["Name"] as? String ?? "", artist: info["Artist"] as? String ?? "",
                      album: info["Album"] as? String ?? "", duration: durationMs.map { $0 / 1000 },
                      artwork: artworkCache[id] ?? (previous?.id == id ? previous?.artwork : nil))
        if startsSong, let track { onSong?(track, newPosition ?? 0) }
        if app == Self.spotify, track?.artwork == nil { fetchSpotifyArtwork(id) }
        if app == Self.music, previous?.id != id, track?.artwork == nil { fetchMusicArtwork(id) }
    }

    /// Covers from Music, which gives the picture itself. Old ones go when Unsung starts.
    nonisolated private static let covers: URL = {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "Unsung") covers", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// Asks Music for the cover, and again a little later: a song that has just started may not have it yet.
    private func fetchMusicArtwork(_ id: String) {
        Task {
            for wait in [0, 1, 3] {
                try? await Task.sleep(for: .seconds(wait))
                guard let track, track.id == id, track.artwork == nil else { return }
                run("tell application \"Music\" to return {name of current track, raw data of artwork 1 of current track}") { result in
                    guard result.atIndex(1)?.stringValue == track.title, let data = result.atIndex(2)?.data, !data.isEmpty else { return }
                    let file = Self.covers.appendingPathComponent(UUID().uuidString)
                    guard (try? data.write(to: file)) != nil else { return }
                    Task { @MainActor in
                        self.artworkCache[id] = file
                        if self.track?.id == id { self.track?.artwork = file }
                    }
                }
            }
        }
    }

    /// Spotify's public oEmbed endpoint gives the cover for a track URI without any sign-in.
    private func fetchSpotifyArtwork(_ id: String) {
        guard id.hasPrefix("spotify:track:"),
              let url = URL(string: "https://open.spotify.com/oembed?url=https://open.spotify.com/track/\(id.dropFirst(14))")
        else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let thumbnail = (json["thumbnail_url"] as? String).flatMap(URL.init(string:)) else { return }
            artworkCache[id] = thumbnail
            if track?.id == id { track?.artwork = thumbnail }
        }
    }

    /// Music's PersistentID arrives as a number; AppleScript's `persistent ID` is the same 64 bits in hex.
    private static func persistentID(_ value: Any?) -> String? {
        if let number = value as? NSNumber { return String(format: "%016llX", UInt64(bitPattern: number.int64Value)) }
        return value.map { "\($0)" }
    }

    /// AppleScript isn't safe to run on several threads at once: overlapping calls fail at random.
    private static let scripts = DispatchQueue(label: "com.createchstudio.prism.applescript")

    /// Runs a script against the player on the script queue; notes when Automation permission is denied.
    func run(_ source: String, then handle: (@Sendable (NSAppleEventDescriptor) -> Void)? = nil) {
        Self.scripts.async {
            var error: NSDictionary?
            let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
            let denied = (error?[NSAppleScript.errorNumber] as? Int) == -1743   // errAEEventNotPermitted
            let worked = error == nil
            Task { @MainActor in
                if denied { self.automationDenied = true } else if worked { self.automationDenied = false }
            }
            if let result, error == nil { handle?(result) }
        }
    }

    /// Runs a script after any that are waiting, and returns only when it's done. True if the script said so.
    func runNow(_ source: String) -> Bool {
        Self.scripts.sync {
            var error: NSDictionary?
            return NSAppleScript(source: source)?.executeAndReturnError(&error).booleanValue ?? false
        }
    }

    /// Asks the player app to do something (needs Automation permission the first time).
    func send(_ command: String) {
        if followsSystem, let reporter {
            let commands = ["playpause": "toggle", "next track": "next", "previous track": "previous"]
            if let command = commands[command] { system.send(command, to: reporter) }
            return
        }
        guard let bundleID, supportsTransport else { return }
        let app = bundleID == Self.spotify ? "Spotify" : "Music"
        run("tell application \"\(app)\" to \(command)")
    }

    /// Moves the player to `seconds` into the song.
    func seek(to seconds: Double) {
        if followsSystem, let reporter, track != nil {
            system.send("seek \(seconds)", to: reporter)
            // If it doesn't go there, it says so in a moment.
            onEvent?(.jumped)
            position = seconds
            positionStamp = Date()
            return
        }
        guard let bundleID, supportsTransport, let id = track?.id else { return }
        run("tell application \"\(bundleID == Self.spotify ? "Spotify" : "Music")\" to set player position to \(seconds)") { _ in
            let now = Date()
            Task { @MainActor in
                guard self.track?.id == id else { return }
                self.onEvent?(.jumped)
                self.position = seconds
                self.positionStamp = now
                self.positionIsGuess = false
                if seconds < 2, let track = self.track { self.onSong?(track, seconds) }
            }
        }
    }

    /// Music doesn't announce a seek, or a pause to load, so it has to be asked. Call it regularly: without
    /// it, a song that was moved forward seems to end early, like a skip, and its last seconds are dropped.
    func checkPosition() {
        guard bundleID == Self.music, isPlaying, let track, Date().timeIntervalSince(lastChecked) >= 2,
              NSRunningApplication.runningApplications(withBundleIdentifier: Self.music).isEmpty == false else { return }
        lastChecked = Date()
        let asked = positionStamp
        run("tell application \"Music\" to return {name of current track, player position, bit rate of current track}") { result in
            let now = Date()
            guard result.numberOfItems == 3, result.atIndex(1)?.stringValue == track.title,
                  let new = result.atIndex(2)?.doubleValue else { return }
            let isAtmos = result.atIndex(3)?.int32Value == 768   // what Apple Music streams Atmos at, and nothing else
            Task { @MainActor in
                if isAtmos { self.atmosID = track.id } else if self.atmosID == track.id { self.atmosID = nil }
                // Anything Music has said in the meantime is newer.
                guard self.track?.id == track.id, self.isPlaying, self.positionStamp == asked,
                      let last = self.position, let expected = self.predictedPosition(at: now) else { return }
                // Behind, but not back: it stopped to load, and nothing that's on its way to the speakers is stale.
                let stalled = new >= last - 0.2 && new < expected
                // A song can also start partway in (a crossfade, say). That isn't a seek either, and the last
                // song's tail is still playing.
                if stalled || self.positionIsGuess || abs(new - expected) <= 1.5 {
                    self.position = new
                    self.positionStamp = now
                    self.positionIsGuess = false
                } else {
                    var info: [String: Any] = ["Player State": "Playing", "Name": track.title, "Artist": track.artist,
                                               "Album": track.album, "Track ID": track.id, "Playback Position": new]
                    info["Duration"] = track.duration.map { $0 * 1000 }
                    self.receive(info, from: Self.music)
                }
            }
        }
    }

    /// Asks the player for its state (used when Unsung starts mid-song).
    func refresh() {
        guard let bundleID, supportsTransport,
              NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty == false else { return }
        let app = bundleID == Self.spotify ? "Spotify" : "Music"
        let script = """
        tell application "\(app)"
            set t to current track
            return {(player state as string), (name of t), (artist of t), (album of t), (\(app == "Music" ? "persistent ID" : "id") of t as string), (player position), (duration of t)}
        end tell
        """
        run(script) { result in
            guard result.numberOfItems == 7 else { return }
            let values = (1...7).map { result.atIndex($0)?.stringValue ?? "" }
            Task { @MainActor in
                let state = values[0].lowercased().contains("playing") ? "Playing" : "Paused"
                var duration = Double(values[6]) ?? 0
                if app == "Music" { duration *= 1000 }
                self.receive(["Player State": state, "Name": values[1], "Artist": values[2], "Album": values[3],
                              "Track ID": values[4], "Playback Position": Double(values[5]) ?? 0, "Duration": duration],
                             from: bundleID)
            }
        }
    }
}

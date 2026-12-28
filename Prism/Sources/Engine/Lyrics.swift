import AppKit
import MelismaKit

/// Finds the words to the song and keeps them in step with the speakers, which are seconds behind the player.
@Observable
final class Lyrics {
    /// What's known about one song. The next one is looked up while the last is still being heard.
    private struct Entry {
        var track: NowPlaying.Track
        var lyrics: FoundLyrics?
        var isAtmos = false
        /// How far the song runs behind the times in the lyrics.
        var delay: Double { isAtmos ? lyrics?.atmosDelay ?? 0 : 0 }
        /// Everywhere has been tried.
        var searched = false
        var artwork: CGImage?
        /// Where `artwork` is from, set as soon as it's asked for.
        var artworkURL: URL?
    }

    private var entries: [String: Entry] = [:]
    /// The song at the speakers.
    private var heardID: String?
    private(set) var isPlaying = false
    /// Moves the words, without SwiftUI redrawing anything.
    @ObservationIgnored let controller = LyricsController()

    private var heard: Entry? { heardID.flatMap { entries[$0] } }
    var track: NowPlaying.Track? { heard?.track }
    var artwork: CGImage? { heard?.artwork }
    /// Where the lyrics on screen are from; nil when there are none.
    var source: FoundLyrics.Source? { heard?.lyrics?.source }
    /// Where the singing begins in the song being heard; empty when that isn't known.
    private(set) var singing: [Double] = []
    /// Music has to be opened again before Apple's lyrics can be found.
    private(set) var isMusicCacheGone = false
    var notFound: Bool { heard.map { $0.searched && $0.lyrics == nil } ?? false }

    @ObservationIgnored private var timeline = LyricsTimeline()
    @ObservationIgnored private weak var engine: LiveEngine?
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var followers = 0
    @ObservationIgnored private var searchID: String?
    /// What the controller was last given.
    @ObservationIgnored private var installed: (id: String?, source: FoundLyrics.Source?)
    /// A line was clicked and the player hasn't moved yet.
    @ObservationIgnored private var clicked: Date?
    /// Waiting to go back to the line being heard.
    @ObservationIgnored private var goingBack: Task<Void, Never>?

    /// Runs for as long as something needs the lyrics, on screen or for counting in: nothing is looked up otherwise.
    func follow(_ model: PrismModel) async {
        if followers == 0 { timeline = LyricsTimeline() }
        followers += 1
        while !Task.isCancelled {
            model.nowPlaying.checkPosition()
            update(model)
            try? await Task.sleep(for: .milliseconds(250))
        }
        followers -= 1
        guard followers == 0 else { return }
        search?.cancel()
        searchID = nil
        engine?.expectSinging(in: nil)
    }

    /// The player went somewhere else, and Unsung dropped what it hadn't played yet.
    func jumped(_ engine: LiveEngine?) {
        clicked = nil
        if let engine { timeline.jumped(fed: engine.clock.fed) }
    }

    /// Plays on from a line. The words go there at once; the sound takes as long as Unsung is behind.
    func play(from seconds: Double, in model: PrismModel) {
        // The next song has already started in the player, so this one can't be moved around in any more.
        guard heardID == model.nowPlaying.track?.id else { return }
        clicked = Date()
        controller.synchronize(time: seconds, playing: false, seek: true, motion: .cascade)
        model.nowPlaying.seek(to: seconds + (heard?.delay ?? 0))
    }

    /// Someone is looking through the words. Once they've left them alone for a while, the line being heard comes
    /// back. MelismaKit would do that itself, but not while the pointer is over the words, as it is after scrolling.
    func scrolled() {
        goingBack?.cancel()
        goingBack = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { controller.followCurrentLyrics() }
        }
    }

    private func update(_ model: PrismModel) {
        let player = model.nowPlaying
        guard let track = player.track, !track.title.isEmpty, let position = player.predictedPosition() else {
            heardID = nil
            show(at: 0, playing: false)
            return
        }
        look(for: track, in: player)
        if entries[track.id]?.track != track { entries[track.id]?.track = track }   // browsers say it bit by bit
        if player.isPlaying { entries[track.id]?.isAtmos = player.atmosID == track.id }
        if let url = track.artwork { loadArtwork(url, for: track.id) }
        if engine !== model.engine {
            engine = model.engine
            timeline = LyricsTimeline()
        }
        if let clicked, Date().timeIntervalSince(clicked) < 1 { return }
        guard let engine else {   // Unsung is off, so the player is what's heard
            heardID = track.id
            show(at: position, playing: player.isPlaying)
            return
        }
        let clock = engine.clock
        timeline.update(song: track.id, position: position, playing: player.isPlaying, fed: clock.fed, held: player.supportsTransport)
        if player.isPlaying {
            let delay = entries[track.id]?.delay ?? 0
            engine.expectSinging(at: (entries[track.id]?.lyrics?.singing ?? []).map { $0 + delay }, position: position)
        }
        guard let now = timeline.heard(clock.heard) else { return }
        let isPaused = timeline.isPaused(at: clock.heard)
        heardID = now.song
        show(at: now.position, playing: engine.stats.playing && !isPaused)
        let place = now.position - (heard?.delay ?? 0)
        engine.expectSinging(in: isPaused ? nil : singing.first { $0 > place }.map { $0 - place })
    }

    private func show(at position: Double, playing: Bool) {
        if isPlaying != playing { isPlaying = playing }
        let lyrics = heard?.lyrics, position = max(0, position - (heard?.delay ?? 0))
        if installed != (heardID, lyrics?.source) {
            installed = (heardID, lyrics?.source)
            singing = lyrics?.singing ?? []
            if let lyrics {
                controller.install(document: lyrics.document, mediaDuration: heard?.track.duration, time: position, playing: playing)
            } else {
                controller.clear(time: position, playing: playing)
            }
        } else {
            controller.synchronize(time: position, playing: playing)
        }
    }

    private func look(for track: NowPlaying.Track, in player: NowPlaying) {
        guard searchID != track.id else { return }
        search?.cancel()
        searchID = track.id
        entries = entries.filter { $0.key == heardID || $0.key == track.id }
        if entries[track.id] == nil { entries[track.id] = Entry(track: track) }
        let fromMusic = player.player == NowPlaying.music, exact = player.supportsTransport
        search = Task {
            var tries = 0
            // By then the rest of what's known about it has come in, and nobody is asked about songs skipped past.
            if !exact { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled, let track = entries[track.id]?.track else { return }
            let song = Song(track)
            while !Task.isCancelled, entries[track.id]?.lyrics?.source != .apple {
                let isGone = fromMusic && AppleLyrics.isCacheGone
                if isMusicCacheGone != isGone { isMusicCacheGone = isGone }
                if fromMusic, let found = await AppleLyrics.find(song) {
                    entries[track.id]?.lyrics = found
                    return
                }
                // Music fetches its lyrics as the song starts, so it gets a moment before anyone else is asked.
                // After that Unsung keeps looking: opening the lyrics in Music brings Apple's own.
                if entries[track.id]?.searched == false, tries >= 2 || !fromMusic {
                    var found = await LRCLIB.find(song, album: track.album)
                    if found == nil, !exact { found = await LRCLIB.find(video: song) }
                    guard !Task.isCancelled else { return }
                    entries[track.id]?.lyrics = found
                    entries[track.id]?.searched = true
                }
                guard fromMusic else { return }
                tries += 1
                try? await Task.sleep(for: .seconds(tries < 3 ? 1 : 3))
            }
        }
    }

    private func loadArtwork(_ url: URL, for id: String) {
        guard entries[id]?.artworkURL != url else { return }
        entries[id]?.artworkURL = url
        Task { entries[id]?.artwork = await Self.image(at: url) }
    }

    /// Large enough for the cover beside the lyrics. The backdrop is a blur, and needs less.
    @concurrent nonisolated private static func image(at url: URL) async -> CGImage? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                              kCGImageSourceThumbnailMaxPixelSize: 640] as CFDictionary)
    }
}

/// Turns how much of the player's sound has been heard into a song and a place in it. The player says where it
/// is as the sound comes in; the same sound is heard seconds later, maybe after the player has changed songs.
nonisolated struct LyricsTimeline {
    private struct Stretch {
        let song: String
        /// How much had come in when it began, seconds.
        let start: Double
        /// Position in the song, less how much had come in.
        var offset: Double
        /// Where it's paused, if silence comes in from there.
        var end: Double?
    }

    private var stretches: [Stretch] = []
    private var restart: Double?

    /// Nothing that came in before `fed` will be heard any more.
    mutating func jumped(fed: Double) {
        stretches = []
        restart = fed
    }

    /// The player is `position` seconds into `song`, with `fed` seconds of sound come in. Unless it's `held` while
    /// paused, what comes in then is silence, and the song stays where it was.
    mutating func update(song: String, position: Double, playing: Bool, fed: Double, held: Bool = true) {
        let offset = position - fed
        if let last = stretches.last, last.song == song, !playing || abs(offset - last.offset) < 1.5 {
            stretches[stretches.count - 1].end = playing || held ? nil : position
            // The first word on where a song had got to can be a little out, and a better one arrives before
            // the sound is heard. While paused, the player's word is no better than it was.
            if playing, abs(offset - last.offset) > 0.05 { stretches[stretches.count - 1].offset = offset }
        } else {
            stretches.append(Stretch(song: song, start: restart ?? (stretches.isEmpty ? -.infinity : fed), offset: offset))
            restart = nil
        }
    }

    mutating func heard(_ seconds: Double) -> (song: String, position: Double)? {
        while stretches.count > 1, stretches[1].start <= seconds { stretches.removeFirst() }
        return stretches.first.map { ($0.song, min($0.end ?? .infinity, max(0, max(seconds, $0.start) + $0.offset))) }
    }

    /// Whether what's heard is the silence after a pause.
    mutating func isPaused(at seconds: Double) -> Bool {
        guard let now = heard(seconds), let end = stretches[0].end else { return false }
        return now.position >= end
    }
}

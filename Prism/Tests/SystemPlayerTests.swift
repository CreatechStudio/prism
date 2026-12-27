import Foundation
import Testing

struct VideoTitleTests {
    @Test(arguments: [
        (Song(title: "周杰倫 Jay Chou【晴天 Sunny Day】-Official Music Video", artist: "周杰倫 Jay Chou"), "晴天", "周杰伦"),
        (Song(title: "周杰倫 Jay Chou【晴天 Sunny Day】-Official Music Video", artist: "周杰倫 Jay Chou"), "Sunny Day", "Jay Chou"),
        (Song(title: "Adele - Hello (Official Music Video)", artist: "AdeleVEVO"), "Hello", "Adele"),
        (Song(title: "Queen – Bohemian Rhapsody (Official Video Remastered)", artist: "Queen Official"), "Bohemian Rhapsody", "Queen"),
        (Song(title: "Yellow", artist: "Coldplay - Topic"), "Yellow", "Coldplay"),
        (Song(title: "Don’t Stop Me Now | 4K", artist: "Queen"), "Don't Stop Me Now", "Queen"),
    ]) func findsTheSong(_ video: Song, title: String, artist: String) {
        #expect(VideoTitle(video).names(title, by: artist))
    }

    @Test(arguments: [("One", "Adele"), ("Hello", "Lionel Richie"), ("Hello World", "Adele"), ("", "Adele"), ("Hello", "")])
    func notAnotherSong(title: String, artist: String) {
        #expect(!VideoTitle(Song(title: "Adele - Hello, Someone (Official Music Video)", artist: "AdeleVEVO")).names(title, by: artist))
    }

    @Test func searchesInEachLanguage() {
        let queries = VideoTitle(Song(title: "周杰倫 Jay Chou【晴天 Sunny Day】-Official Music Video", artist: "周杰倫 Jay Chou")).queries
        #expect(queries.contains("周杰倫 晴天"))
        #expect(queries.contains("周杰伦 晴天"))
        #expect(queries.contains("Jay Chou Sunny Day"))
        #expect(VideoTitle(Song(title: "Adele - Hello (Official Music Video)", artist: "AdeleVEVO")).queries == ["Adele Hello"])
    }
}

struct LyricsTimelineTests {
    /// Other apps aren't held when they pause: the silence after it is heard as well.
    @Test func staysWhereItWasPaused() {
        var timeline = LyricsTimeline()
        timeline.update(song: "a", position: 10, playing: true, fed: 100)
        timeline.update(song: "a", position: 12, playing: false, fed: 102, held: false)
        #expect(timeline.heard(101)?.position == 11)
        let paused101 = timeline.isPaused(at: 101)
        #expect(!paused101)
        #expect(timeline.heard(104)?.position == 12)
        let paused104 = timeline.isPaused(at: 104)
        #expect(paused104)
        // Twenty seconds later it goes on, which is heard once the silence is over.
        timeline.update(song: "a", position: 12.5, playing: true, fed: 122.5, held: false)
        #expect(timeline.heard(120)?.position == 12)
        #expect(timeline.heard(123)?.position == 13)
        let paused123 = timeline.isPaused(at: 123)
        #expect(!paused123)
    }
}

@MainActor struct SystemPlayerTests {
    private func report(_ app: String, _ title: String?, parent: String? = nil, elapsed: Double? = 5, playing: Bool = true) -> SystemPlayer.Report {
        .init(app: app, parent: parent, title: title, artist: "Someone", duration: 200, elapsedtime: elapsed,
              timestamp: Date().timeIntervalSince1970, playing: playing)
    }

    /// Safari's reports come from its helper, and a web app of Chrome's has an ID of its own.
    @Test func knowsWhoseReportItIs() {
        #expect(report("com.apple.WebKit.GPU", "A", parent: "com.apple.Safari").isFrom("com.apple.Safari"))
        #expect(report("com.google.Chrome.app.abc", "A").isFrom("com.google.Chrome"))
        #expect(!report("com.google.Chrome", "A").isFrom("com.apple.Safari"))
        #expect(!report("com.google.ChromeBeta", "A").isFrom("com.google.Chrome"))
    }

    @Test func followsOnlyTheSource() throws {
        let player = NowPlaying()
        player.listen(to: .app(bundleID: "com.example.player", name: "Player"))
        #expect(player.followsSongs && !player.supportsTransport && !player.canControl)
        var songs: [String] = [], events = 0
        player.onSong = { track, _ in songs.append(track.title) }
        player.onEvent = { _ in events += 1 }

        player.receive(report("com.example.other", "Not This"))
        #expect(player.track == nil)
        player.receive(report("com.example.player", "First"))
        #expect(player.track?.title == "First" && player.isPlaying && player.canControl)
        #expect(abs(try #require(player.predictedPosition()) - 5) < 0.5)
        player.receive(report("com.example.player", "First", elapsed: 60, playing: false))
        #expect(!player.isPlaying && player.predictedPosition() == 60)
        player.receive(report("com.example.player", "Second"))
        #expect(songs == ["First", "Second"])
        #expect(events == 0)   // nothing is held or dropped for these

        player.listen(to: .file(URL(filePath: "/tmp/song.m4a")))
        #expect(player.track == nil && !player.followsSongs)
    }
}

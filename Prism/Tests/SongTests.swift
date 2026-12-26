import Foundation
import Synchronization
import Testing

/// Saving songs as they play, the lyrics' place in them, and the mix.
struct SongTests {
    // MARK: Lyrics

    @Test func lyricsFollowTheSpeakersNotThePlayer() {
        var timeline = LyricsTimeline()
        timeline.update(song: "a", position: 30, playing: true, fed: 5)
        #expect(timeline.heard(2)! == ("a", 27))
        #expect(timeline.heard(5)! == ("a", 30))
    }

    @Test func theLastSongIsHeardOutAfterThePlayerMovesOn() {
        var timeline = LyricsTimeline()
        timeline.update(song: "a", position: 100, playing: true, fed: 100)
        timeline.update(song: "b", position: 0, playing: true, fed: 200)
        #expect(timeline.heard(197)! == ("a", 197))
        #expect(timeline.heard(203)! == ("b", 3))
    }

    @Test func lyricsStartAfreshAfterASeek() {
        var timeline = LyricsTimeline()
        timeline.update(song: "a", position: 10, playing: true, fed: 10)
        timeline.jumped(fed: 12)
        #expect(timeline.heard(11) == nil)   // nothing from before will be heard
        timeline.update(song: "a", position: 90.5, playing: true, fed: 12.5)
        #expect(timeline.heard(11)! == ("a", 90))   // waits at the new place until its sound arrives
        #expect(timeline.heard(14)! == ("a", 92))
    }

    @Test func aBetterPositionCorrectsTheLyricsAndAPausedOneDoesNot() {
        var timeline = LyricsTimeline()
        timeline.update(song: "a", position: 1, playing: true, fed: 1)
        timeline.update(song: "a", position: 2.5, playing: true, fed: 2)
        #expect(timeline.heard(2)! == ("a", 2.5))
        timeline.update(song: "a", position: 2.5, playing: false, fed: 4)
        #expect(timeline.heard(3)! == ("a", 3.5))
    }

    // MARK: Saving live songs

    /// Plays three seconds of sound that starts `position` seconds into a song of that length.
    private func record(from position: Double, into folder: URL, interrupted: Bool = false) -> [SongRecorder.Status] {
        let reports = Box()
        let settings = SongRecorder.Settings(scope: .every, versions: [.instrumental], folder: folder)
        let recorder = SongRecorder(settings: settings, stems: ["bass", "vocals"], rate: 48_000, untitledName: nil) { status in
            reports.statuses.withLock { $0.append(status) }
        }
        recorder.mark(Song(title: "Song", artist: "Artist", duration: 3), position: position, frame: 0)
        let block = [[Float]](repeating: [Float](repeating: 0.25, count: 44_100), count: 6)
        for second in 0..<3 {
            recorder.append(block, frame: second * 48_000)
            if interrupted, second == 0 { recorder.interrupt() }
        }
        recorder.finish()
        return reports.statuses.withLock { $0 }
    }

    private nonisolated final class Box: Sendable { let statuses = Mutex<[SongRecorder.Status]>([]) }

    @Test func aSongHeardFromStartToFinishIsSaved() throws {
        let folder = try TestFolder()
        #expect(record(from: 0, into: folder.url) == [.saving("Song"), .saved("Song")])
        #expect(folder.files == ["Song - Instrumental.m4a"])
        #expect(record(from: 0, into: folder.url) == [.alreadySaved("Song")])
    }

    @Test func aSongJoinedPartwayOrInterruptedIsNot() throws {
        let folder = try TestFolder()
        #expect(record(from: 60, into: folder.url) == [.waiting])
        #expect(record(from: 0, into: folder.url, interrupted: true) == [.saving("Song"), .waiting])
        #expect(folder.files.isEmpty)
    }

    @Test func theOriginalIsOnlySavedOnceItIsOffered() {
        let saver = SongSaver(nowPlaying: NowPlaying(), mixer: Mixer(), metronome: Metronome())
        defer { ["saveVersions", "offersOriginal"].forEach(UserDefaults.standard.removeObject) }
        saver.offersOriginal = false
        saver.saveVersions = [Preset.original.id, Preset.karaoke.id]   // ticked before it was hidden
        #expect(!saver.choices.contains(.original))
        #expect(saver.settings.versions == [.karaoke])
        saver.offersOriginal = true
        #expect(saver.choices.contains(.original))
        #expect(saver.settings.versions == [.original, .karaoke])
    }

    // MARK: The mix

    @Test(arguments: Preset.builtIn + [
        Preset(id: "quiet", title: "Quiet", symbol: "", faders: ["drums": .init(level: 0.5), "bass": .init(muted: true)]),
        Preset(id: "solo", title: "Solo", symbol: "", faders: ["piano": .init(level: 0.7, soloed: true), "vocals": .init(soloed: true)]),
    ])
    func savedSongsSoundLikeTheMix(preset: Preset) {
        let mixer = Mixer(), stems = Stem.catalogue.map(\.id)
        mixer.apply(preset)
        let gains = mixer.gains(for: stems)
        if preset == .original {
            #expect(gains == [Float](repeating: 0, count: stems.count) + [1])   // the dry mix, not the sum of the stems
        } else {
            #expect(gains == stems.map(preset.gain) + [0])
        }
    }

    // MARK: The first-run download

    @Test func anotherAudioToolIsPointedOutUntilItsNoticeIsDismissed() {
        let soundSource = AudioTool.known[0], fineTune = AudioTool.known[1]
        func found(_ source: AudioSource, ignoring ignored: [String] = [], open: [AudioTool]) -> AudioTool? {
            AudioTool.inTheWay(of: source, open: Set(open.map(\.bundleID)), ignoring: ignored)
        }
        #expect(found(.music, open: []) == nil)
        #expect(found(.music, open: [fineTune]) == fineTune)
        #expect(found(.system, open: [soundSource, fineTune]) == soundSource)
        #expect(found(.system, ignoring: [soundSource.bundleID], open: [soundSource, fineTune]) == fineTune)
        #expect(found(.music, ignoring: [fineTune.bundleID], open: [fineTune]) == nil)
        #expect(found(.file(URL(filePath: "/song.m4a")), open: [fineTune]) == nil)
    }

    @Test func theDownloadEstimatesItsTimeAndStartsOverOnARetry() {
        let start = Date()
        var progress = InstallProgress(started: start)
        for second in 1...10 {
            progress.record(.downloading(received: Int64(second) * 10_000_000, total: 700_000_000), at: start + Double(second))
        }
        #expect(abs(progress.secondsLeft! - 60) < 1)
        progress.record(.downloading(received: 1_000, total: 700_000_000), at: start + 11)
        #expect(progress.secondsLeft == nil)
        #expect(progress.received == 1_000)
    }

    @Test func aLateReportDoesNotUndoTheNextStep() {
        var progress = InstallProgress()
        progress.record(.downloading(received: 700, total: 700))
        progress.record(.checking)
        progress.record(.downloading(received: 700, total: 700))
        #expect(progress.step == .checking)
    }
}

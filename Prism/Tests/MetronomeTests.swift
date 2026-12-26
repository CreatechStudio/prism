import AVFoundation
import MelismaKit
import Testing

/// Where the clicks go, how they're counted and how loud they are.
struct MetronomeTests {
    /// Beats one second apart, `first` seconds in, each knowing its place in a bar of any length.
    private func beats(_ count: Int, meter: Int = 4, from first: Double = 0, rate: Double = 1) -> [Beat] {
        (0..<count).map { i in
            var places = SIMD16<UInt8>()
            for length in 2...Beat.longestBar { places[length] = UInt8(i % length) }
            return Beat(position: (first + Double(i)) * rate, spacing: rate, bpm: 60, meter: meter, places: places, isClear: true)
        }
    }

    private func clicks(_ settings: ClickSettings, over beats: [Beat]) -> [ClickSettings.Click] {
        beats.flatMap { beat -> [ClickSettings.Click] in
            let (one, another) = settings.clicks(for: beat)
            return [one, another].compactMap { $0 }
        }
    }

    private func count(_ settings: ClickSettings, over beats: [Beat]) -> String {
        clicks(settings, over: beats).map { String($0.place + 1) }.joined()
    }

    @Test func countsTheBarsAsHeardOrAsTold() {
        #expect(count(.init(), over: beats(8)) == "12341234")
        #expect(count(.init(), over: beats(6, meter: 3)) == "123123")
        #expect(count(.init(meter: 3), over: beats(6)) == "123123")
        #expect(count(.init(shift: 1), over: beats(8)) == "23412341")
        #expect(count(.init(shift: -1), over: beats(8)) == "41234123")
        #expect(count(.init(shift: -9), over: beats(8)) == "41234123")
    }

    @Test func halvesAndDoublesTheTempo() {
        #expect(count(.init(pace: .half), over: beats(8)) == "1212")
        #expect(count(.init(meter: 4, pace: .half), over: beats(8)) == "1234")
        #expect(count(.init(meter: 7, pace: .half), over: beats(14)) == "1234567")
        #expect(count(.init(pace: .half), over: beats(6, meter: 3)) == "11")
        #expect(count(.init(meter: 4, pace: .double), over: beats(4)) == "12341234")
        #expect(count(.init(meter: 3, pace: .double), over: beats(3)) == "123123")
        #expect(count(.init(meter: 2, pace: .double), over: beats(2)) == "1212")
        // Half tempo can be on the wrong beats; one step moves it to the others.
        #expect(ClickSettings(pace: .half, shift: 1).clicks(for: beats(1)[0]).0 == nil)
        #expect(ClickSettings(pace: .double).clicks(for: beats(1)[0]).1?.position == 0.5)
    }

    @Test func aSongWithNoBeatHasNoClicks() {
        var beat = beats(1)[0]
        beat.isClear = false
        #expect(count(.init(), over: [beat]).isEmpty)
    }

    @Test(arguments: [0, 1, 3], [ClickSettings.Pace.half, .normal, .double])
    func aBarCanBeMadeToBeginAnywhere(shift: Int, pace: ClickSettings.Pace) {
        let beats = beats(40, rate: 44_100), heard = ClickSettings(pace: pace, shift: shift)
        let first = clicks(heard, over: Array(beats[20...])).first { $0.place == 0 }!
        var settings = ClickSettings(pace: pace)
        settings.beginBar(at: first.position + 300, in: beats)
        #expect(count(settings, over: beats) == count(heard, over: beats))
    }

    /// Plays `seconds` of silence, or of `music`, through the clicks.
    private func play(_ clicker: Clicker, seconds: Double, from start: Int = 0, music: Float = 0) -> [Float] {
        var left = [Float](repeating: music, count: Int(seconds * 48_000)), right = left
        for block in stride(from: 0, to: left.count, by: 512) {
            let count = min(512, left.count - block)
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    clicker.play(over: l.baseAddress! + block, r.baseAddress! + block, count: count, at: start + block)
                }
            }
        }
        #expect(left == right)
        return left
    }

    /// Where the sound starts after a silence.
    private func onsets(_ sound: [Float]) -> [Int] {
        var last = -48_000
        return sound.indices.filter { i in
            guard sound[i] != 0 else { return false }
            defer { last = i }
            return i - last > 1_000
        }
    }

    @Test func clicksAreHeardExactlyOnTheBeat() {
        let clicker = Clicker(rate: 48_000)
        clicker.send(beats(5, from: 0.25, rate: 48_000))
        clicker.set(ClickSettings(gain: 0.5, offset: 0.01))
        let sound = play(clicker, seconds: 5)
        // A click's first sample is zero.
        #expect(onsets(sound) == (0..<5).map { 12_000 + $0 * 48_000 + 480 + 1 })
        func peak(_ beat: Int) -> Float { sound[(12_000 + beat * 48_000)...].prefix(4_000).max()! }
        #expect(peak(0) == peak(4) && peak(0) > peak(1) * 1.5 && peak(0) < 0.5)
        #expect(clicker.heard == .init(place: 0, count: 4, bpm: 60))
        #expect(clicker.lastFirst == 12_000 + 4 * 48_000 + 480)
    }

    @Test func anOffMetronomeChangesNothing() {
        let clicker = Clicker(rate: 48_000)
        clicker.send(beats(3, rate: 48_000))
        #expect(play(clicker, seconds: 3, music: 0.7).allSatisfy { $0 == 0.7 })
    }

    @Test func aClickOverLoudMusicDoesNotDistort() {
        let clicker = Clicker(rate: 48_000)
        clicker.send(beats(2, rate: 48_000))
        clicker.set(ClickSettings(gain: 2))
        let sound = play(clicker, seconds: 2, music: 0.95)
        #expect(sound.allSatisfy { abs($0) <= 1.0001 })
        #expect(sound[12_000] == 0.95 && sound[47_999] == 0.95)   // and the music comes back
    }

    @Test func aSkipTakesTheOldClicksWithIt() {
        let clicker = Clicker(rate: 48_000)
        clicker.set(ClickSettings(gain: 1))
        clicker.send(beats(4, rate: 48_000))
        clicker.startOver()
        clicker.send(beats(1, from: 2.5, rate: 48_000))
        clicker.drop()
        #expect(onsets(play(clicker, seconds: 4)) == [120_001])
    }

    // MARK: Counting in

    /// What's said over clicks one second apart, as "place@second", when the singing begins at `singing`.
    private func said(before singing: Double?, meter: Int = 4, countsIn: Bool = true, unclear: Range<Int> = 0..<0) -> String {
        let clicker = Clicker(rate: 48_000)
        var beats = beats(16, meter: meter, from: 0.5, rate: 48_000)
        for i in unclear { beats[i].isClear = false }
        clicker.send(beats)
        clicker.teach(testWords(rate: 48_000))
        clicker.set(ClickSettings(gain: 1, countsIn: countsIn))
        clicker.expectSinging(at: singing.map { Int($0 * 48_000) })
        let sound = play(clicker, seconds: 16)
        return words(in: sound, rate: 48_000)
    }

    /// Every word is its own steady level, a little longer than a click.
    private func testWords(rate: Double) -> [CountVoice.Word] {
        (1...8).map { .init(samples: .init(repeating: Float($0) / 10, count: Int(rate / 5)), lead: Int(rate / 100)) }
    }

    /// 180 ms after the beat the click is over and the word isn't: it began 10 ms before the beat and lasts 200.
    private func words(in sound: [Float], rate: Int) -> String {
        (0 ..< (sound.count - rate / 2) / rate).compactMap { i in
            let beat = rate / 2 + i * rate, level = sound[beat + rate * 18 / 100]
            #expect(abs(level) < 0.01 || abs(sound[beat + rate * 192 / 1_000]) < 0.01)
            return abs(level) < 0.01 ? nil : "\(Int((level * 10).rounded()))@\(i)"
        }.joined(separator: " ")
    }

    @Test func countsTheLastWholeBarBeforeTheSinging() {
        #expect(said(before: 8.5) == "1@4 2@5 3@6 4@7")        // on the first beat of a bar
        #expect(said(before: 8.3) == "1@4 2@5 3@6 4@7")        // the same, timed a little early
        #expect(said(before: 8.0) == "1@4 2@5 3@6 4@7")        // half a beat before it
        #expect(said(before: 9.5) == "1@4 2@5 3@6 4@7")        // on the second beat
        #expect(said(before: 11.5) == "1@4 2@5 3@6 4@7")       // on the fourth, which would be too late to be told
        #expect(said(before: 9.5, meter: 3) == "1@6 2@7 3@8")
    }

    /// A saved file is done a second at a time, with more than one beat in it.
    @Test func everyWordIsSaidHoweverLongTheBuffer() {
        func sound(buffer: Int) -> [Float] {
            let clicker = Clicker(rate: 48_000)
            clicker.send((0..<16).map { beats(16, from: 0.5, rate: 24_000)[$0] })
            clicker.teach(testWords(rate: 48_000))
            clicker.set(ClickSettings(gain: 1, countsIn: true))
            clicker.expectSinging(at: 4 * 24_000 + 12_000)
            var left = [Float](repeating: 0, count: 384_000), right = left
            for at in stride(from: 0, to: left.count, by: buffer) {
                left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { r in
                    clicker.play(over: l.baseAddress! + at, r.baseAddress! + at, count: buffer, at: at)
                } }
            }
            return left
        }
        #expect(sound(buffer: 500).contains { $0 > 0 })
        #expect(sound(buffer: 48_000) == sound(buffer: 500))
    }

    @Test func saysNothingUnlessTheSingingIsKnownToCome() {
        #expect(said(before: nil) == "")
        #expect(said(before: 8.5, countsIn: false) == "")
        #expect(said(before: 2.5) == "")                       // no whole bar comes before it
        #expect(said(before: 8.5, unclear: 3..<6) == "")       // never from the middle of a bar
    }

    @Test func theVoiceKnowsItsNumbers() async {
        let words = await CountVoice.words(rate: 48_000)
        #expect(words.count == 8)
        for word in words {
            #expect(word.samples.count > 4_800 && word.samples.count < 30_000)
            #expect(word.lead < 9_600)
            #expect(abs(word.samples.map(abs).max()! - 1) < 0.2)
        }
    }

    @Test func theSingingBeginsAfterEveryLongBreak() {
        func line(_ start: Double, _ end: Double?) -> LyricGroup { LyricGroup(main: LyricLine(range: LyricRange(start: start, end: end), text: "La")) }
        let lyrics = FoundLyrics(document: LyricsDocument(groups: [line(12, 15), line(16, 19), line(30, 33), line(38, nil), line(46, 50)]), source: .apple)
        #expect(lyrics.singing == [12, 30, 46])
        #expect(FoundLyrics(document: LyricsDocument(groups: []), source: .apple).singing.isEmpty)
    }

    @Test func aSavedSongHasItsClicksThroughout() throws {
        let folder = try TestFolder(), song = Song(title: "Song", artist: "Artist", duration: 3)
        let settings = SongRecorder.Settings(scope: .every, versions: [.instrumental], folder: folder.url, clicks: .init(gain: 1))
        let recorder = SongRecorder(settings: settings, stems: ["bass", "vocals"], rate: 48_000, untitledName: nil) { _ in }
        recorder.mark(song, position: 0, frame: 24_000)
        let silence = [[Float]](repeating: [Float](repeating: 0, count: 44_100), count: 6)
        // The last beat of each block is really in the next one.
        for second in 0..<4 { recorder.append(silence, frame: second * 48_000, beats: beats(1, from: 1.1, rate: 44_100)) }
        recorder.finish()
        #expect(folder.files == ["Song - Instrumental + Metronome.m4a"])
        let file = try AVAudioFile(forReading: song.url(.instrumental, in: folder.url, withClicks: true))
        let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: sound)
        let left = Array(UnsafeBufferPointer(start: sound.floatChannelData![0], count: Int(sound.frameLength)))
        #expect(onsets(left) == [26_461, 70_561, 114_661])
    }

    @Test func aSavedSongIsCountedInToo() throws {
        let folder = try TestFolder(), counted = Song(title: "Counted", duration: 12), wordless = Song(title: "Wordless", duration: 12)
        let settings = SongRecorder.Settings(scope: .every, versions: [.instrumental], folder: folder.url, clicks: .init(gain: 1, countsIn: true))
        let recorder = SongRecorder(settings: settings, stems: ["bass", "vocals"], rate: 48_000, untitledName: nil) { _ in }
        recorder.teach(testWords(rate: 44_100))
        let first = 24_000, second = first + 12 * 48_000
        recorder.mark(counted, position: 0, frame: first)
        recorder.mark(wordless, position: 0, frame: second)
        let silence = [[Float]](repeating: [Float](repeating: 0, count: 44_100), count: 6)
        let beats = beats(26, from: 1, rate: 44_100)
        for i in 0..<25 {
            // The player is a little out at first. Its next song comes along while this one is still being written.
            if i == 1 { recorder.expectSinging(at: [first + 100_000, first + 900_000], songFrom: first - 24_000) }
            if i == 2 { recorder.expectSinging(at: [first + 408_000, second + 408_000], songFrom: first) }
            if i == 9 { recorder.expectSinging(at: [], songFrom: second) }
            let inBlock = beats.map { $0.moved(by: -Double(i) * 44_100) }.filter { 0..<44_100 ~= $0.position }
            recorder.append(silence, frame: i * 48_000, beats: inBlock)
        }
        recorder.finish()
        func said(in song: Song) throws -> String {
            let file = try AVAudioFile(forReading: song.url(.instrumental, in: folder.url, withClicks: true))
            let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: sound)
            return words(in: Array(UnsafeBufferPointer(start: sound.floatChannelData![0], count: Int(sound.frameLength))), rate: 44_100)
        }
        #expect(try said(in: counted) == "1@4 2@5 3@6 4@7")
        #expect(try said(in: wordless) == "")
    }
}

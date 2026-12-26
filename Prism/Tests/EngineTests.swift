import AVFoundation
import StemSeparation
import Testing

/// Everything that runs chunks through MLX, one test at a time: they share the GPU.
@Suite(.serialized) struct EngineTests {
    let folder: TestFolder
    init() throws { folder = try TestFolder() }

    // MARK: Reading files

    @Test(arguments: [8_000, 22_050, 44_100, 48_000, 96_000], [1, 2])
    func readsAnySampleRate(rate: Double, channels: Int) throws {
        let url = try TestFile.make(in: folder.url, rate: rate, channels: channels, seconds: 2) { frame, _ in
            0.5 * sin(2 * .pi * 440 * Float(frame) / Float(rate))
        }
        let sound = try readAll(AudioFileReader(url))
        #expect(abs(sound[0].count - 88_200) <= 2)
        for side in sound {
            // Away from the ends, where a resampler has nothing on one side.
            let error = (4_410..<83_790).map { abs(side[$0] - 0.5 * sin(2 * .pi * 440 * Float($0) / 44_100)) }.max()!
            #expect(error < 0.005)
        }
    }

    @Test func surroundKeepsItsCentreChannel() throws {
        // 5.1 in the order left, right, centre, LFE, and the two behind. The vocals are usually in the centre.
        let url = try TestFile.make(in: folder.url, rate: 48_000, channels: 6, seconds: 1) { frame, channel in
            channel == 2 ? 0.5 * sin(2 * .pi * 440 * Float(frame) / 48_000) : 0
        }
        for side in try readAll(AudioFileReader(url)) { #expect(side.map(abs).max()! > 0.1) }
    }

    @Test func seeksInAFile() throws {
        let reader = try AudioFileReader(TestFile.ruler(in: folder.url, seconds: 10))
        _ = try reader.read(1_000)
        reader.seek(to: 7)
        #expect(try Ruler.index(of: reader.read(100)[0][0]) == 7 * 44_100)
    }

    @Test(arguments: [44_100, 48_000])
    func separatesAFileFromEndToEnd(rate: Double) throws {
        let url = try TestFile.make(in: folder.url, rate: rate, seconds: 10.3) { frame, _ in Float(frame % 1_000) / 2_000 }
        let whole = try readAll(AudioFileReader(url))
        let stream = FileStream(reader: try AudioFileReader(url), separator: .echo)
        var stem: [Float] = [], mix: [Float] = []
        while let block = try stream.next() {
            stem += block[0]
            mix += block[stemCount * 2]
        }
        #expect(mix == whole[0])
        #expect(stem == whole[0])
    }

    @Test func refusesWhatIsNotAudio() throws {
        let url = folder.url.appending(path: "notes.mp3")
        try Data("not a song".utf8).write(to: url)
        #expect(throws: AudioFileReader.Unreadable.self) { try AudioFileReader(url) }
    }

    @Test func aFileThatGivesOutIsNotTheEndOfTheSong() throws {
        let url = try TestFile.ruler(in: folder.url, seconds: 30)
        let reader = try AudioFileReader(url)
        try cut(url, to: 12)
        #expect(throws: AudioFileReader.Interrupted.self) { _ = try readAll(reader) }
    }

    // MARK: Playing files

    @Test func playsAFileToItsEnd() async throws {
        let (engine, device) = try play(TestFile.ruler(in: folder.url, seconds: 15))
        defer { engine.stop() }
        var last: Float = 0
        try await keepGoing(until: { engine.fileEnded }) { if let heard = device.turn().left.last(where: { $0 != 0 }) { last = heard } }
        #expect(Ruler.index(of: last) == 15 * 44_100 - 1)
        #expect(engine.filePosition == 15)
        #expect(engine.fileFailure == nil)
    }

    @Test func pausesAndPlaysOnFromTheSameSample() async throws {
        let (engine, device) = try play(TestFile.ruler(in: folder.url, seconds: 30))
        defer { engine.stop() }
        try await keepGoing(until: { engine.filePosition > 2 }) { device.turn() }

        engine.setHold(true)
        for _ in 0..<5 { device.turn() }   // fades out
        let paused = engine.filePosition
        for _ in 0..<100 { #expect(device.turn().left.allSatisfy { $0 == 0 }) }
        #expect(engine.filePosition == paused)

        engine.setHold(false)
        var block: [Float] = []
        for _ in 0..<5 { block = device.turn().left }   // fades in
        #expect(Ruler.index(of: block.last!) + 1 == Int((paused * 44_100).rounded()) + 5 * TestDevice.frames)
        #expect(engine.stats.playing)
    }

    @Test(arguments: [1.0, 20])
    func seeksWhilePlaying(to target: Double) async throws {
        let (engine, device) = try play(TestFile.ruler(in: folder.url, seconds: 30))
        defer { engine.stop() }
        try await keepGoing(until: { engine.filePosition > 5 }) { device.turn() }

        engine.seek(to: target)
        #expect(engine.filePosition == target)   // the scrubber goes there at once
        var block: [Float] = []
        try await keepGoing(until: { engine.filePosition > target + 0.5 }) { block = device.turn().left }
        #expect(Ruler.index(of: block.last!) + 1 == Int((engine.filePosition * 44_100).rounded()))
    }

    @Test func playingSaysWhenAFileCouldNotBeRead() async throws {
        let url = try TestFile.ruler(in: folder.url, seconds: 30)
        let (engine, device) = try play(url) { try cut(url, to: 12) }
        defer { engine.stop() }
        try await keepGoing(until: { engine.fileEnded }) { device.turn() }
        #expect(engine.filePosition >= 6)   // what was read before still plays
        #expect(engine.fileFailure != nil)

        engine.seek(to: 0)   // the part that can be read plays again
        #expect(!engine.fileEnded)
        try await keepGoing(until: { engine.filePosition > 1 }) { device.turn() }
    }

    // MARK: Playing live

    @Test func pausingTheAppLosesNothing() async throws {
        let device = TestDevice(), engine = LiveEngine(tap: device, separator: .echo, plan: .quick)
        try engine.start()
        defer { engine.stop() }
        var block = 0, heard: [Float] = []
        func feed() { heard = device.turn(left: Ruler.block(block)).left; block += 1 }
        try await keepGoing(until: { engine.clock.heard > 1 }, feed)

        engine.setHold(true)
        for _ in 0..<5 { device.turn() }
        let paused = engine.clock
        for _ in 0..<100 { #expect(device.turn().left.allSatisfy { $0 == 0 }) }
        #expect(engine.clock == paused)

        engine.setHold(false)
        try await keepGoing(until: { engine.clock.heard > paused.heard + 1 }, feed)
        #expect(Ruler.index(of: heard.last!) + 1 == Int((engine.clock.heard * 44_100).rounded()))
    }

    @Test func aSkipDropsTheOldSongAndKeepsTheNewOneWhole() async throws {
        let device = TestDevice(), engine = LiveEngine(tap: device, separator: .echo, plan: .quick)
        try engine.start()
        defer { engine.stop() }
        let quiet = [Float](repeating: 0, count: TestDevice.frames)
        // The old song is only on the left, the new one only on the right.
        try await keepGoing(until: { engine.clock.heard > 1 }) { device.turn(left: .init(repeating: 0.25, count: TestDevice.frames), right: quiet) }

        engine.flush()
        var block = 0, old: [Float] = [], new: [Float] = []
        try await keepGoing(until: { new.count > 20_000 }) {
            let heard = device.turn(left: quiet, right: Ruler.block(block))
            block += 1
            new += heard.right.filter { $0 != 0 }
            if !new.isEmpty { old += heard.left.filter { $0 != 0 } }
        }
        #expect(old.isEmpty)
        // From its very first sample; the first few are faded in.
        #expect(Ruler.index(of: new[10_000]) == 10_000)
    }

    /// Headphones and speakers run at different rates, and Unsung builds a new engine for each.
    @Test(arguments: [16_000, 44_100, 48_000, 96_000])
    func soundsTheSameOnAnyDevice(rate: Double) async throws {
        let device = TestDevice(sampleRate: rate), engine = LiveEngine(tap: device, separator: .echo, plan: .quick)
        try engine.start()
        defer { engine.stop() }
        var frame = 0, heard: [Float] = []
        let half = Int(rate / 2)
        // Twice as fast as real time.
        try await keepGoing(until: { heard.count > half * 2 }, pause: .seconds(Double(TestDevice.frames) / rate / 2)) {
            let tone = (0..<TestDevice.frames).map { 0.5 * sin(2 * .pi * 440 * Float(Double(frame + $0) / rate)) }
            frame += TestDevice.frames
            let block = device.turn(left: tone).left
            if !heard.isEmpty || block.contains(where: { $0 != 0 }) { heard += block }
        }
        let sound = heard[half ..< half * 2]
        let crossings = zip(sound, sound.dropFirst()).count { $0 < 0 && $1 >= 0 }
        #expect(abs(crossings - 220) <= 1)
        #expect(abs(sound.max()! - 0.5) < 0.02)
    }

    // MARK: When the GPU fails

    @Test func oneFailedChunkIsSilentAndTheNextIsNot() {
        let separator = ChunkSeparator(model: Failing { $0 == 0 })
        let sound = [Float](repeating: 0.5, count: 44_100)
        let first = separator.separate(left: sound, right: sound, count: sound.count)
        #expect(first.count == sound.count * stemCount * 2)
        #expect(first.allSatisfy { $0 == 0 })
        #expect(separator.failures == 1)
        #expect(separator.separate(left: sound, right: sound, count: sound.count)[0] == 0.5)
        #expect(separator.failures == 1)
    }

    @Test func liveSoundComesBackAfterAFailure() async throws {
        let separator = ChunkSeparator(model: Failing { $0 == 2 || $0 == 3 })
        let device = TestDevice(), engine = LiveEngine(tap: device, separator: separator, plan: .quick)
        try engine.start()
        defer { engine.stop() }
        var block = 0, heard: [Float] = []
        try await keepGoing(until: { engine.clock.heard > 3 }) { heard = device.turn(left: Ruler.block(block)).left; block += 1 }
        #expect(separator.failures == 2)
        #expect(!engine.hasFailed)
        #expect(Ruler.index(of: heard.last!) + 1 == Int((engine.clock.heard * 44_100).rounded()))
    }

    @Test func theEngineGivesUpWhenTheGPUKeepsFailing() async throws {
        let (file, _) = try play(TestFile.ruler(in: folder.url, seconds: 30), with: ChunkSeparator(model: Failing { _ in true }))
        defer { file.stop() }
        try await keepGoing(until: { file.hasFailed })

        let device = TestDevice(), engine = LiveEngine(tap: device, separator: ChunkSeparator(model: Failing { _ in true }), plan: .quick)
        try engine.start()
        defer { engine.stop() }
        try await keepGoing(until: { engine.hasFailed }) { device.turn(left: .init(repeating: 0.5, count: TestDevice.frames)) }
    }

    // MARK: Saving a file

    @Test func savesEveryVersionOfAFile() async throws {
        let source = try TestFile.ruler(in: folder.url, seconds: 10), library = try TestFolder()
        let song = Song(title: "Song", artist: "Artist")
        try await SongSaver.export(source, as: song, versions: [.instrumental, .acappella], to: library.url, with: .echo) { _ in }
        #expect(library.files == ["Song - A Cappella.m4a", "Song - Instrumental.m4a"])
        // `Echo` puts everything in the bass, which only the instrumental has.
        let instrumental = try readAll(AudioFileReader(song.url(.instrumental, in: library.url)))[0]
        #expect(instrumental.count == 441_000)
        #expect(abs(instrumental[400_000] - Ruler.sample(at: 400_000)) < 0.001)
        #expect(try readAll(AudioFileReader(song.url(.acappella, in: library.url)))[0].allSatisfy { $0 == 0 })
    }

    @Test func savesNothingWhenTheGPUFails() async throws {
        let source = try TestFile.ruler(in: folder.url, seconds: 20), library = try TestFolder()
        await #expect(throws: (any Error).self) {
            try await SongSaver.export(source, as: Song(title: "Song"), versions: [.instrumental], to: library.url,
                                       with: ChunkSeparator(model: Failing { $0 == 2 })) { _ in }
        }
        #expect(library.files.isEmpty)
    }

    // MARK: -

    /// `opened` runs between opening the file and playing it.
    private func play(_ url: URL, with separator: ChunkSeparator = .echo, opened: () throws -> Void = {}) throws -> (LiveEngine, TestDevice) {
        let device = TestDevice(), stream = FileStream(reader: try AudioFileReader(url), separator: separator)
        try opened()
        let engine = LiveEngine(tap: device, file: stream, separator: separator, plan: LatencyMode.studio.plan)
        try engine.start()
        return (engine, device)
    }

    private func readAll(_ reader: AudioFileReader) throws -> [[Float]] {
        var sound: [[Float]] = [[], []]
        while true {
            let block = try reader.read(44_100)
            for side in 0..<2 { sound[side] += block[side] }
            if block[0].count < 44_100 { return sound }
        }
    }

    /// Leaves only the first few seconds of a stereo file, as a disk that goes away would.
    private func cut(_ url: URL, to seconds: Int) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(seconds * 44_100 * 8))
        try handle.close()
    }

    /// The worker takes whatever has come in, which is more after a slow chunk.
    @Test func resamplingLosesNothingHoweverTheSoundArrives() throws {
        let resampler = try #require(StreamResampler(from: 48_000, to: 44_100, channels: 2))
        var fed = 0, out: [Float] = []
        for i in 0..<240 {
            let count = (i * 7 % 20 + 1) * 512
            let block = (0..<count).map { Float(0.5 * sin(Double(fed + $0) * 0.05)) }
            out += resampler.process([block, block])[0]
            fed += count
        }
        // It keeps a little for the next block, but no more as time goes by.
        #expect(Double(fed) * 44_100 / 48_000 - Double(out.count) < 4_096)
        // In a steady tone, each sample follows from the two before it.
        let turn = Float(2 * cos(0.05 * 48_000 / 44_100))
        #expect((2_000 ..< out.count - 1).allSatisfy { abs(out[$0 + 1] + out[$0 - 1] - turn * out[$0]) < 0.002 })
    }
}

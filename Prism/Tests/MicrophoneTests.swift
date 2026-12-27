import Foundation
import Testing

/// The meeting microphone, without the devices: what goes into it, and how the mix gets there.
struct MicrophoneTests {
    private static let cushion = MicrophoneFeed.cushion
    private static let frames = 512

    /// What the microphone carries next.
    private func next(_ sound: MicrophoneSound) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 9, count: Self.frames), right = left
        sound.play(&left, &right, frames: Self.frames)
        return (left, right)
    }

    private func write(_ value: Float, frames: Int, to feed: MicrophoneFeed) {
        feed.ring.write([[Float]](repeating: [Float](repeating: value, count: frames), count: feed.ring.channels))
    }

    @Test func mixesTheVoiceWithUnsung() {
        let sound = MicrophoneSound()
        write(0.25, frames: Self.cushion, to: sound.voice)
        sound.mix.ring.write([[Float](repeating: 0.5, count: Self.cushion), [Float](repeating: -0.5, count: Self.cushion)])
        let heard = next(sound)
        #expect(heard.left.allSatisfy { $0 == 0.25 + 0.5 * MicrophoneSound.mixGain })
        #expect(heard.right.allSatisfy { $0 == 0.25 - 0.5 * MicrophoneSound.mixGain })
    }

    @Test func staysWithinFullScale() {
        let sound = MicrophoneSound()
        write(1, frames: Self.cushion, to: sound.voice)
        write(1, frames: Self.cushion, to: sound.mix)
        #expect(next(sound).left.allSatisfy { $0 == 1 })
    }

    @Test func eitherOneIsHeardWithoutTheOther() {
        let sound = MicrophoneSound()
        #expect(next(sound).left.allSatisfy { $0 == 0 })
        write(0.25, frames: Self.cushion, to: sound.voice)
        #expect(next(sound).left.allSatisfy { $0 == 0.25 })
    }

    @Test func waitsForACushionAgainAfterRunningOut() {
        let sound = MicrophoneSound()
        write(0.25, frames: Self.cushion - 1, to: sound.voice)
        #expect(next(sound).left[0] == 0)
        write(0.25, frames: 1, to: sound.voice)
        for _ in 0..<Self.cushion / Self.frames { #expect(next(sound).left[0] == 0.25) }
        _ = next(sound)   // what's left of it
        write(0.25, frames: Self.frames, to: sound.voice)
        #expect(next(sound).left[0] == 0)
        write(0.25, frames: Self.cushion, to: sound.voice)
        #expect(next(sound).left[0] == 0.25)
    }

    /// One clock is a little faster than the other, so without this the voice would fall further and further behind.
    @Test func catchesUpWhenTooMuchIsWaiting() {
        let sound = MicrophoneSound()
        write(0.1, frames: Self.cushion * 4, to: sound.voice)
        write(0.25, frames: Self.cushion, to: sound.voice)
        #expect(next(sound).left[0] == 0.25)
        #expect(sound.voice.ring.available == Self.cushion - Self.frames)
    }

    @Test func picksTheChosenMicrophoneFirst() {
        #expect(VoiceChoice.inOrder(chosen: "a", system: "b") == ["a", "b", "BuiltInMicrophoneDevice"])
        #expect(VoiceChoice.inOrder(chosen: nil, system: "b") == ["b", "BuiltInMicrophoneDevice"])
        // Hearing itself would be a loop.
        #expect(VoiceChoice.inOrder(chosen: nil, system: "com.createchstudio.prism.microphone") == ["BuiltInMicrophoneDevice"])
        // Not even the built-in one.
        #expect(VoiceChoice.inOrder(chosen: VoiceChoice.nobody.id, system: "b").isEmpty)
    }

    @Test func forgetsWhatCameInBeforeTheMeeting() {
        let sound = MicrophoneSound()
        write(0.1, frames: Self.cushion * 2, to: sound.voice)
        sound.startOver()
        write(0.25, frames: Self.cushion, to: sound.voice)
        #expect(next(sound).left[0] == 0.25)
    }

    /// From the engine's side to the helper's, through a real pipe.
    @Test(arguments: [16_000.0, 44_100, 48_000, 96_000])
    func theMixArrivesWhole(rate: Double) async throws {
        let pipe = Pipe(), sound = MicrophoneSound()
        let sender = MixSender(to: pipe.fileHandleForWriting)
        let ring = RingBuffer(channels: 2, capacity: Int(rate))
        sender.source.withLock { $0 = .init(ring: ring, rate: rate) }
        sender.start()
        let reader = pipe.fileHandleForReading.fileDescriptor
        let reading = Task.detached { sound.readMix(from: reader) }
        let count = Int(rate / 2), wave = (0..<count).map { 0.5 * sin(2 * .pi * 440 * Float($0) / Float(rate)) }
        for start in stride(from: 0, to: count, by: 512) {   // as the speakers' callbacks do
            let block = Array(wave[start..<min(start + 512, count)])
            ring.write([block, block.map { -$0 }])
            try await Task.sleep(for: .milliseconds(5))
        }
        let expected = Int(MicrophoneSound.rate / 2)
        // The resampler keeps the last few samples until more come in.
        try await keepGoing(until: { sound.mix.ring.available > expected - 200 })
        sender.stop()
        await reading.value   // ends with the pipe
        let heard = sound.mix.ring.readAll()
        #expect(abs(heard[0].count - expected) < 200)
        #expect(zip(heard[0], heard[1]).allSatisfy { abs($0 + $1) < 0.001 })
        let middle = 2_000..<expected - 2_000
        // The resampler may start a moment late, so it's the shape that's compared: a sine's middle is as loud all along.
        let loudness = (middle.reduce(Float(0)) { $0 + heard[0][$1] * heard[0][$1] } / Float(middle.count)).squareRoot()
        #expect(abs(loudness - 0.5 / Float(2).squareRoot()) < 0.01)
    }

    /// The pipe cuts wherever it likes, also in the middle of a sample.
    @Test func putsTornFramesBackTogether() async {
        let pipe = Pipe(), sound = MicrophoneSound()
        let reader = pipe.fileHandleForReading.fileDescriptor
        let reading = Task.detached { sound.readMix(from: reader) }
        let samples = (0..<2_000).map { Float($0) }
        var bytes = samples.withUnsafeBytes { Data($0) }
        for size in [3, 5, 1, 4_097, 7] {
            try? pipe.fileHandleForWriting.write(contentsOf: bytes.prefix(size))
            bytes = Data(bytes.dropFirst(size))
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? pipe.fileHandleForWriting.write(contentsOf: bytes)
        try? pipe.fileHandleForWriting.close()
        await reading.value
        let heard = sound.mix.ring.readAll()
        #expect(heard[0] == samples.enumerated().filter { $0.offset % 2 == 0 }.map(\.element))
        #expect(heard[1] == samples.enumerated().filter { $0.offset % 2 == 1 }.map(\.element))
    }
}

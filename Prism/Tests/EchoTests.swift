import Accelerate
import Foundation
import Testing

/// Taking the music from the speakers out of the voice, in a made-up room.
struct EchoTests {
    private static let second = Int(MicrophoneSound.rate)
    /// What comes from the capture session at a time.
    private static let block = 480

    /// The same every time.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64 = 1
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    /// Chords and drum hits, not the same on both sides.
    private static func music(seconds: Int, _ dice: inout Dice) -> [Float] {
        (0..<seconds * 4).flatMap { _ in
            let notes = (0..<4).map { _ in 2 * Float.pi * 110 * pow(2, Float(Int.random(in: 0...36, using: &dice)) / 12) / Float(second) }
            return (0..<second / 4).map { i in
                let time = Float(i) / Float(second)
                let chord = notes.reduce(Float(0)) { $0 + sin($1 * Float(i)) + sin(2 * $1 * Float(i)) / 2 }
                return chord * exp(-3 * time) / 16 + Float.random(in: -0.3...0.3, using: &dice) * exp(-40 * time)
            }
        }
    }

    /// How `sound` arrives at the microphone: late, and with the room in it.
    private static func echo(of sound: [Float], delay: Int, _ dice: inout Dice) -> [Float] {
        let room = [Float](repeating: 0, count: delay)
            + (0..<3_000).map { Float.random(in: -0.12...0.12, using: &dice) * exp(-Float($0) / 700) }
        let padded = [Float](repeating: 0, count: room.count - 1) + sound
        return vDSP.convolve(padded, withKernel: Array(room.reversed()))
    }

    private static func decibels(_ sound: some Collection<Float>) -> Float {
        10 * log10(sound.reduce(0) { $0 + $1 * $1 } / Float(sound.count) + 1e-12)
    }

    /// Feeds both to a canceller as they'd come in, the mix 20 ms at a time.
    private static func clean(_ voice: [Float], mix: [[Float]]) -> [Float] {
        let ring = RingBuffer(channels: 2, capacity: second)
        let canceller = EchoCanceller(mix: ring)
        var cleaned: [Float] = []
        for start in stride(from: 0, to: voice.count - 2 * block, by: 2 * block) {
            if !mix.isEmpty { ring.write(mix.map { Array($0[start..<start + 2 * block]) }) }
            for part in 0..<2 {
                voice.withUnsafeBufferPointer {
                    cleaned += canceller.process(UnsafeBufferPointer(rebasing: $0[(start + part * block)..<(start + (part + 1) * block)]))
                }
            }
        }
        return cleaned
    }

    @Test func takesTheMusicOutAndLeavesTheVoice() {
        var dice = Dice()
        let mix = (0..<2).map { _ in Self.music(seconds: 9, &dice) }
        let echo = vDSP.add(Self.echo(of: mix[0], delay: 1_500, &dice), Self.echo(of: mix[1], delay: 1_600, &dice))
        // Someone speaks from second 6 to 8.
        let voice = echo.indices.map { i -> Float in
            let time = Float(i) / Float(Self.second)
            guard (6..<8).contains(time) else { return 0 }
            return max(0, sin(2 * .pi * 3 * time)) * 0.2 * sin(2 * .pi * 180 * time + 3 * sin(2 * .pi * 5 * time))
        }
        let cleaned = Self.clean(vDSP.add(echo, voice), mix: mix)
        let alone = 5 * Self.second..<6 * Self.second - Self.block * 10
        #expect(Self.decibels(cleaned[alone]) < Self.decibels(echo[alone]) - 15)

        let speaking = 6 * Self.second..<8 * Self.second
        let wrong = speaking.map { cleaned[$0] - voice[$0] }
        #expect(Self.decibels(wrong) < Self.decibels(voice[speaking]) - 6)
    }

    @Test func leavesTheVoiceAloneWhileUnsungIsOff() {
        var dice = Dice()
        let voice = (0..<Self.second).map { _ in Float.random(in: -0.5...0.5, using: &dice) }
        let cleaned = Self.clean(voice, mix: [])
        #expect(cleaned == Array(voice[..<cleaned.count]))
        #expect(voice.count - cleaned.count <= 2 * Self.block)
    }

    /// Turning Unsung off mustn't cost any of what's said.
    @Test func losesNothingWhenTheMixStops() {
        let ring = RingBuffer(channels: 2, capacity: Self.second), canceller = EchoCanceller(mix: ring)
        let silence = [Float](repeating: 0, count: 2 * Self.block)
        var cleaned = 0
        for turn in 0..<100 {
            if turn < 50 { ring.write([silence, silence]) }
            silence.withUnsafeBufferPointer { cleaned += canceller.process($0).count }
        }
        #expect(cleaned == 100 * 2 * Self.block)
    }
}

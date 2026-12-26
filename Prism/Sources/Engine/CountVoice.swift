import AVFoundation
import Synchronization

/// Says "one" to "eight" for counting the singer in, with the Mac's own English voice. Counting is done in English
/// on stages everywhere, so it isn't translated.
nonisolated enum CountVoice {
    struct Word: Sendable {
        var samples: [Float]
        /// How long after its first sample the word is really heard: "three" and "four" begin with a hiss, and it's
        /// what comes after that belongs on the beat.
        var lead: Int
    }

    static func words(rate: Double) async -> [Word] {
        var words: [Word] = []
        let synthesizer = AVSpeechSynthesizer()
        for text in ["one", "two", "three", "four", "five", "six", "seven", "eight"] {
            let (sound, soundRate) = await Speaker().say(text, with: synthesizer)
            guard let word = word(from: sound, at: soundRate, rate: rate) else { return [] }
            words.append(word)
        }
        return words
    }

    private static func word(from sound: [Float], at soundRate: Double, rate: Double) -> Word? {
        guard let peak = sound.map(abs).max(), peak > 0,
              let first = sound.firstIndex(where: { abs($0) > 0.03 * peak }), let last = sound.lastIndex(where: { abs($0) > 0.03 * peak }),
              let resampler = StreamResampler(from: soundRate, to: rate, channels: 1),
              // Silence at the end pushes the last of it through.
              var samples = resampler.process([sound[first...last].map { $0 / peak } + [Float](repeating: 0, count: Int(soundRate * 0.02))]).first
        else { return nil }
        let fade = min(samples.count, Int(rate * 0.02))
        for i in 0..<fade { samples[samples.count - 1 - i] *= Float(i) / Float(fade) }
        return Word(samples: samples, lead: samples.firstIndex { abs($0) > 0.5 } ?? 0)
    }

    /// Speaks into memory instead of the speakers.
    private final class Speaker: NSObject, AVSpeechSynthesizerDelegate, Sendable {
        private struct State {
            var sound: [Float] = []
            var rate = 0.0
            var done: CheckedContinuation<([Float], Double), Never>?
        }
        private let state = Mutex(State())

        func say(_ text: String, with synthesizer: AVSpeechSynthesizer) async -> ([Float], Double) {
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
            synthesizer.delegate = self
            return await withCheckedContinuation { done in
                state.withLock { $0.done = done }
                synthesizer.write(utterance) { [self] buffer in
                    guard let buffer = buffer as? AVAudioPCMBuffer, let data = buffer.floatChannelData else { return }
                    state.withLock {
                        $0.rate = buffer.format.sampleRate
                        $0.sound += UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength))
                    }
                }
            }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { finish() }
        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { finish() }

        private func finish() {
            let (state, done) = state.withLock { state in
                defer { state.done = nil }
                return (state, state.done)
            }
            done?.resume(returning: (state.sound, state.rate))
        }
    }
}

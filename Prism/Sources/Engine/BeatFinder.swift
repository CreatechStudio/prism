import Accelerate
import Foundation
import StemSeparation

/// One beat of the music.
nonisolated struct Beat: Sendable {
    /// Bars of up to this many beats are followed: twice the longest one on offer, for clicks at half tempo.
    static let longestBar = 14

    /// Where it is, and how far it is to the next one. In samples of whatever it's in: a stream, a file, the output.
    var position: Double
    var spacing: Double
    var bpm: Float
    /// Beats in a bar, as far as the music tells.
    var meter: Int
    /// Where this beat would be in a bar of any length, from 0: the place for a bar of `n` is at `n`.
    var places: SIMD16<UInt8>
    /// False where the music has no beat to speak of.
    var isClear: Bool

    func moved(by offset: Double, scale: Double = 1) -> Beat {
        var beat = self
        beat.position = (position + offset) * scale
        beat.spacing *= scale
        return beat
    }
}

/// Follows the beat of a stream. `BeatModel` says how much each fiftieth of a second sounds like a beat; this
/// settles on a steady tempo that explains it and can change as the song does, and then on where the bars begin.
/// The separator is always a little ahead of what it gives out, and so are the beats: they cost no extra delay.
///
/// Not thread-safe: use it from one thread.
nonisolated final class BeatFinder {
    /// Loaded when it's first needed.
    private static let model = try? BeatModel()

    private static let hop = BeatModel.hop, half = BeatModel.window / 2
    /// How far back the model hears.
    private static let context = 12 * 50
    /// Frames before the newest one that aren't final yet, because what follows may change them.
    private static let settling = 25
    /// Beats are found this far beyond what was asked for, so that a click can be moved earlier.
    private static let extra = 12
    /// The model hears a beat this many frames, 10 ms, after it really begins (measured on fifteen songs).
    private static let lateness = 0.5

    /// Mono. `audio[0]` is sample `origin` of the stream.
    private var audio: [Float] = []
    private var origin = 0

    // From frame `first` on.
    private var first = 0
    private var beatiness: [Float] = []
    private var firstness: [Float] = []
    private var origins: [[UInt8]] = []
    private var tempo: Tempo?
    /// The first frame that isn't final, and the first whose beat hasn't been given out.
    private var final = 0
    private var decided = 0
    private var last = -Double.infinity
    private var strengths: [Float] = []
    private var spacings: [Double] = []
    private var isSure = false
    private var bars = Bars()

    func append(left: [Float], right: [Float]) {
        audio += vDSP.multiply(0.5, vDSP.add(left, right))
        let spare = audio.count - (Self.context + 250) * Self.hop
        if spare > 5 * 44_100 {
            audio.removeFirst(spare)
            origin += spare
        }
    }

    /// Forgets everything (a new track, a seek).
    func reset() {
        audio.removeAll(keepingCapacity: true)
        origin = 0
        forget(from: 0)
    }

    private func forget(from frame: Int) {
        first = frame
        beatiness = []
        firstness = []
        origins = []
        tempo = nil
        final = frame
        decided = frame
        last = -.infinity
        strengths = []
        spacings = []
        isSure = false
        bars = Bars()
    }

    /// The beats up to sample `end` of the stream that haven't been given out yet, and any just after it. If nobody has asked
    /// for a while, they begin a few seconds back.
    func find(upTo end: Int) -> [Beat] {
        let hop = Self.hop, half = Self.half
        let newest = (origin + audio.count - half) / hop + 1   // one past the last whole window
        guard newest > 0, let model = Self.model else { return [] }
        // Before the stream begins there's silence.
        let start = max(0, newest - Self.context, origin == 0 ? 0 : (origin + half + hop - 1) / hop)
        let from = start * hop - half - origin, to = (newest - 1) * hop + half - origin
        guard to - from >= BeatModel.window,
              let heard = model([Float](repeating: 0, count: max(0, -from)) + audio[max(0, from) ..< to]) else { return [] }

        if final < start { forget(from: start) }
        let drop = start - first
        if drop > 0 {
            beatiness.removeFirst(drop)
            firstness.removeFirst(drop)
            origins.removeFirst(drop)
            first = start
        }
        beatiness.replaceSubrange((final - first)..., with: heard.beats[(final - start)...])
        firstness.replaceSubrange((final - first)..., with: heard.firsts[(final - start)...])

        // What's final is worked out once; the rest again next time, with more of what follows it.
        origins.removeSubrange((final - first)...)
        var ahead = tempo
        for frame in final ..< newest {
            let step = Tempo.next(after: ahead, beatiness: beatiness[frame - first])
            ahead = step.tempo
            origins.append(step.origins)
            if frame < newest - Self.settling {
                final = frame + 1
                tempo = ahead
            }
        }

        // Back from the likeliest state now, through every beat on the way to it.
        var state = ahead!.likeliest, path: [(frame: Int, spacing: Int)] = []
        for frame in stride(from: newest - 1, through: max(decided, first + 1), by: -1) {
            let spacing = Tempo.spacing(of: state)
            if state == Tempo.firstState[spacing] {
                path.append((frame, spacing + Tempo.shortest))
                state = Tempo.lastState[Int(origins[frame - first][spacing])]
            } else {
                state -= 1
            }
        }
        var beats: [(position: Double, frame: Int, spacing: Int)] = []
        for (frame, spacing) in path.reversed() {
            let position = refined(frame), previous = beats.last?.position ?? last
            if position - previous >= 0.5 * Double(spacing) { beats.append((position, frame, spacing)) }
        }

        let until = min(newest, end / hop + 1 + Self.extra)
        guard until > decided else { return [] }
        decided = until
        let count = beats.prefix { $0.frame < until }.count
        return (0..<count).map { i in
            let beat = beats[i]
            bars.add(peak(of: firstness, around: beat.frame, reach: 3))
            // What comes next may show that the bar began elsewhere.
            var later = bars
            for next in beats[(i + 1)...] { later.add(peak(of: firstness, around: next.frame, reach: 3)) }
            strengths = strengths.suffix(7) + [peak(of: beatiness, around: beat.frame, reach: 2)]

            let measured = beat.position - last, expected = Double(beat.spacing)
            let spacing = abs(measured - expected) < 0.2 * expected ? measured : expected
            if let usual = spacings.last, abs(expected - usual) > 0.2 * usual { spacings = [] }
            spacings = spacings.suffix(7) + [spacing]
            let steady = spacings.reduce(0, +) / Double(spacings.count)
            // Guessing is worse than silence. Four beats have to agree before any is heard, and once they are it takes
            // more to stop them, or they would come and go.
            let strength = strengths.reduce(0, +) / Float(strengths.count)
            let unevenness = spacings.map { abs($0 - steady) }.reduce(0, +) / Double(spacings.count) / steady
            isSure = spacings.count >= 4 && strength >= (isSure ? 0.4 : 0.5) && unevenness < (isSure ? 0.08 : 0.05)
            last = beat.position
            let following = i + 1 < beats.count ? beats[i + 1].position - beat.position : steady
            return Beat(position: (beat.position - Self.lateness) * Double(hop), spacing: following * Double(hop), bpm: Float(3_000 / steady),
                        meter: later.meter, places: later.places(before: beats.count - i - 1),
                        isClear: isSure)
        }
    }

    private func peak(of values: [Float], around frame: Int, reach: Int) -> Float {
        values[max(0, frame - first - reach) ..< min(values.count, frame - first + reach + 1)].max()!
    }

    /// Where between the frames the beat is. Frames are 20 ms apart, and a click that far off sounds uneven.
    private func refined(_ frame: Int) -> Double {
        let range = max(0, frame - first - 3) ..< min(beatiness.count, frame - first + 4)
        guard beatiness[range].max()! > 0.1 else { return Double(frame) }
        var total = 0.0, sum = 0.0
        for i in range {
            let weight = Double(beatiness[i] * beatiness[i])
            total += weight
            sum += weight * Double(i + first)
        }
        return sum / total
    }
}

/// Every tempo, and every point between two beats, and how well each explains what has been heard so far. Tempos may
/// change from one beat to the next, a little at a time.
nonisolated private struct Tempo {
    /// Frames between beats, from 214 to 55 a minute.
    static let shortest = 14
    static let spacings = Array(shortest..<55)
    static let firstState: [Int] = spacings.reduce(into: [0]) { $0.append($0.last! + $1) }.dropLast()
    static let lastState = zip(firstState, spacings).map { $0 + $1 - 1 }
    static let owner = spacings.indices.flatMap { Array(repeating: $0, count: spacings[$0]) }
    static func spacing(of state: Int) -> Int { owner[state] }

    /// People feel music at about 115 beats a minute, rather than at half or twice that.
    private static let prior = spacings.map { spacing -> Float in
        let octaves = log2(3_000 / Double(spacing) / 115) / 0.8
        return Float(-0.5 * octaves * octaves)
    }
    /// For every spacing, how likely each of the ones before it is.
    private static let change: [[Float]] = {
        let rows = spacings.map { from -> [Double] in
            let likely = spacings.map { exp(-100 * abs(Double($0) / Double(from) - 1)) }, total = likely.reduce(0, +)
            return likely.map { log(max($0 / total, 1e-30)) }
        }
        return spacings.indices.map { to in spacings.indices.map { Float(rows[$0][to]) + 0.02 * prior[to] } }
    }()
    /// 1 for the states that are on a beat: the first moments after it.
    private static let onBeat = spacings.flatMap { spacing in
        (0..<spacing).map { $0 < max(1, Int((Double(spacing) / 16).rounded())) ? Float(1) : 0 }
    }

    private var scores: [Float]

    var likeliest: Int { Int(vDSP.indexOfMaximum(scores).0) }

    /// One frame on: for every spacing, also which one the beat before it had if a beat falls here.
    static func next(after tempo: Tempo?, beatiness: Float) -> (tempo: Tempo, origins: [UInt8]) {
        let likely = min(max(beatiness, 1e-4), 1 - 1e-4)
        let onBeat = log(likely), offBeat = log((1 - likely) / 15)
        var origins = spacings.indices.map(UInt8.init), scores: [Float]
        if let old = tempo?.scores {
            // Each state moves on by a frame; from the last before a beat, to the first after it at any tempo.
            scores = old
            scores.withUnsafeMutableBufferPointer { new in
                old.withUnsafeBufferPointer { (new.baseAddress! + 1).update(from: $0.baseAddress!, count: old.count - 1) }
            }
            let ends = lastState.map { old[$0] }
            for (to, first) in firstState.enumerated() {
                let (from, best) = vDSP.indexOfMaximum(vDSP.add(ends, change[to]))
                origins[to] = UInt8(from)
                scores[first] = best
            }
        } else {
            scores = owner.map { prior[$0] - log(Float(spacings[$0])) }
        }
        scores = vDSP.add(scores, vDSP.add(offBeat, vDSP.multiply(onBeat - offBeat, Self.onBeat)))
        scores = vDSP.add(-vDSP.maximum(scores), scores)
        return (Tempo(scores: scores), origins)
    }
}

/// Where the bars begin, for bars of every length, and which length fits best.
nonisolated private struct Bars {
    /// How much each length has to prove: most songs count four.
    private static let handicap: [Int: Float] = [2: 3, 3: 0.5, 4: 0, 5: 4, 6: 3, 7: 4]

    private var scores: [[Float]] = (0...Beat.longestBar).map { [Float](repeating: 0, count: $0) }
    private var fit = [Float](repeating: 0, count: Beat.longestBar + 1)
    private(set) var meter = 4

    /// The next beat, and how much it sounds like the first of a bar.
    mutating func add(_ firstness: Float) {
        let firstness = min(max(firstness, 0.03), 0.97)
        for length in 2...Beat.longestBar {
            var new = [scores[length].last!] + scores[length].dropLast()
            // Now and then a bar is cut short, or the count was wrong.
            let floor = new.max()! - 6
            for place in new.indices { new[place] = max(new[place], floor) + log(place == 0 ? firstness : 1 - firstness) }
            let top = new.max()!
            scores[length] = new.map { $0 - top }
            fit[length] = fit[length] * 0.94 + top
        }
        func score(_ length: Int) -> Float { fit[length] - Self.handicap[length]! }
        // Clearly better, or the clicks would keep changing their minds.
        let best = Self.handicap.keys.max { (score($0), -$0) < (score($1), -$1) }!
        if score(best) > score(meter) + 2.5 { meter = best }
    }

    /// Where in a bar of each length the beat was that came `count` before the last one.
    func places(before count: Int) -> SIMD16<UInt8> {
        var places = SIMD16<UInt8>()
        for length in 2...Beat.longestBar {
            let place = scores[length].firstIndex(of: scores[length].max()!)!
            places[length] = UInt8(((place - count) % length + length) % length)
        }
        return places
    }
}

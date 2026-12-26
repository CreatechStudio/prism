import Foundation
import Synchronization

/// How the clicks follow the beats.
nonisolated struct ClickSettings: Sendable, Equatable {
    enum Pace: Sendable, CaseIterable { case half, normal, double }

    /// 1 is as loud as the loudest music; 0 is off.
    var gain: Float = 0
    /// Clicks in a bar; nil to go by the music.
    var meter: Int?
    var pace = Pace.normal
    /// Moves the first beat of the bar this many places earlier.
    var shift = 0
    /// Seconds, earlier or later than the beat.
    var offset = 0.0
    /// Says the beats of the last bar before the singing.
    var countsIn = false

    struct Click: Equatable {
        var position: Double
        /// From 0, of `count`.
        var place: Int
        var count: Int
    }

    /// Shifts the bars so that one begins at `position`.
    mutating func beginBar(at position: Double, in beats: [Beat]) {
        func distance(_ shift: Int) -> Double {
            var settings = self
            settings.shift = shift
            return beats.flatMap { beat -> [Click] in
                let (one, another) = settings.clicks(for: beat)
                return [one, another].compactMap { $0 }
            }.filter { $0.place == 0 }.map { abs($0.position - position) }.min() ?? .infinity
        }
        shift = (0 ..< Beat.longestBar).map { ($0, distance($0)) }.min { $0.1 < $1.1 }!.0
    }

    /// The clicks for one beat: at half tempo every other beat has none, and at double tempo there's one more after it.
    func clicks(for beat: Beat) -> (Click?, Click?) {
        guard beat.isClear else { return (nil, nil) }
        func place(_ length: Int) -> Int { length < 2 ? 0 : Int(beat.places[length]) }
        func wrapped(_ place: Int, _ count: Int) -> Int { ((place + shift) % count + count) % count }
        switch pace {
        case .normal:
            let count = meter ?? beat.meter
            return (Click(position: beat.position, place: wrapped(place(count), count), count: count), nil)
        case .half:
            if meter == nil, beat.meter % 2 == 1 {   // an odd bar can't be halved, so it gets one click
                return (wrapped(place(beat.meter), beat.meter) == 0 ? Click(position: beat.position, place: 0, count: 1) : nil, nil)
            }
            let count = meter ?? max(2, beat.meter / 2), here = wrapped(place(count * 2), count * 2)
            return (here % 2 == 0 ? Click(position: beat.position, place: here / 2, count: count) : nil, nil)
        case .double:
            let count = meter ?? beat.meter * 2
            // An odd bar begins between two beats every other time.
            let here = 2 * place(count % 2 == 0 ? count / 2 : count)
            return (Click(position: beat.position, place: wrapped(here, count), count: count),
                    Click(position: beat.position + beat.spacing / 2, place: wrapped(here + 1, count), count: count))
        }
    }
}

/// Plays the clicks over the mix. The worker sends the beats ahead of time and the audio thread plays them as it gets
/// there; neither ever waits for the other. A saved song goes through here too, so it sounds the same.
nonisolated final class Clicker: @unchecked Sendable {
    private let rate: Double
    /// The first beat of a bar, and the others.
    private let first: UnsafeMutablePointer<Float>
    private let other: UnsafeMutablePointer<Float>
    private let length: Int

    private let shared = Mutex(ClickSettings())
    private let beats: UnsafeMutablePointer<Beat>
    static let capacity = 1_024
    private let sent = Atomic<Int>(0)
    /// Beats before this one belong to sound that was thrown away.
    private let validFrom = Atomic<Int>(0)
    private let heardClick = Atomic<UInt64>(0)
    private let heardFirst = Atomic<Int>(-1)
    /// The output frame where the singing begins next; -1 when that isn't known.
    private let singing = Atomic<Int>(-1)
    /// "One" to "eight", once they're there.
    private struct Word {
        let samples: UnsafeMutableBufferPointer<Float>
        let lead: Int
    }
    private let words = UnsafeMutablePointer<Word>.allocate(capacity: 8)
    private let hasWords = Atomic<Bool>(false)

    // Only touched where the clicks are played.
    private var settings = ClickSettings()
    private var next = 0
    private var sound: UnsafeMutablePointer<Float>?
    private var played = 0
    private var gain: Float = 0
    /// What's being said, and the output frame it begins at.
    private var word: UnsafeMutableBufferPointer<Float>?
    private var wordStart = 0
    /// The last click looked at for counting, and whether its bar is being counted.
    private var counted = -1
    private var countedPlace = 0
    private var counting = false
    /// What everything is turned down by while a click would push it over the top.
    private var duck: Float = 1

    init(rate: Double) {
        self.rate = rate
        length = Int(rate * 0.05)
        first = Self.sound(1_760, level: 1, length: length, rate: rate)
        other = Self.sound(1_100, level: 0.6, length: length, rate: rate)
        beats = .allocate(capacity: Self.capacity)
    }

    private static func sound(_ pitch: Double, level: Double, length: Int, rate: Double) -> UnsafeMutablePointer<Float> {
        let sound = UnsafeMutablePointer<Float>.allocate(capacity: length)
        for i in 0..<length {
            let time = Double(i) / rate
            sound[i] = Float(level * sin(2 * .pi * pitch * time) * exp(-70 * time))
        }
        return sound
    }

    deinit {
        first.deallocate()
        other.deallocate()
        beats.deallocate()
        if hasWords.load(ordering: .acquiring) { for i in 0..<8 { words[i].samples.deallocate() } }
        words.deallocate()
    }

    // MARK: Any thread

    func set(_ settings: ClickSettings) { shared.withLock { $0 = settings } }

    struct Heard: Equatable {
        var place: Int
        var count: Int
        var bpm: Int
    }

    /// The last click, once there has been one.
    var heard: Heard? {
        let packed = heardClick.load(ordering: .relaxed)
        return packed == 0 ? nil : Heard(place: Int(packed >> 24), count: Int(packed >> 16 & 0xFF), bpm: Int(packed & 0xFFFF))
    }

    /// The output frame of the last click that began a bar, once there has been one.
    var lastFirst: Int? {
        let position = heardFirst.load(ordering: .relaxed)
        return position < 0 ? nil : position
    }

    /// Seconds don't do here: the sound may stop and go on in between. Nil when nobody is known to sing.
    func expectSinging(at frame: Int?) { singing.store(frame ?? -1, ordering: .relaxed) }

    /// Main thread. The words are said at the clicker's own rate.
    func teach(_ new: [CountVoice.Word]) {
        guard new.count == 8, !hasWords.load(ordering: .relaxed) else { return }
        for (i, word) in new.enumerated() {
            let samples = UnsafeMutableBufferPointer<Float>.allocate(capacity: word.samples.count)
            _ = samples.initialize(from: word.samples)
            (words + i).initialize(to: Word(samples: samples, lead: word.lead))
        }
        hasWords.store(true, ordering: .releasing)
    }

    // MARK: The worker

    /// Beats in the order they're heard, by frame of the output.
    func send(_ new: [Beat]) {
        for beat in new {
            let index = sent.load(ordering: .relaxed)
            beats[index % Self.capacity] = beat
            sent.store(index + 1, ordering: .releasing)
        }
    }

    /// The sound the beats so far belong to is about to be thrown away. The audio thread calls `drop` when it does that.
    func startOver() { validFrom.store(sent.load(ordering: .relaxed), ordering: .releasing) }

    // MARK: Real-time

    func drop() {
        next = max(next, validFrom.load(ordering: .acquiring))
        sound = nil
        word = nil
        counting = false
        singing.store(-1, ordering: .relaxed)
        duck = 1
        heardClick.store(0, ordering: .relaxed)
    }

    /// Adds the clicks to the next `count` frames, the first of which is frame `position` of the output.
    func play(over left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int, at position: Int) {
        // Never waits: if the settings are being changed right now, the last ones do for one more buffer.
        if let latest = shared.withLockIfAvailable({ $0 }) { settings = latest }
        let end = sent.load(ordering: .acquiring)
        // A beat's clicks are never further from it than this.
        let reach = rate
        while next < end, beats[next % Self.capacity].position < Double(position) - reach { next += 1 }

        var done = 0
        func start(_ click: ClickSettings.Click, bpm: Float) {
            let at = Int(click.position + settings.offset * rate) - position
            guard at >= done, at < count else { return }
            mix(over: left, right, from: done, to: at, at: position)
            done = at
            sound = click.place == 0 ? first : other
            played = 0
            gain = settings.gain
            let pace: Float = switch settings.pace { case .half: 0.5; case .normal: 1; case .double: 2 }
            heardClick.store(UInt64(click.place) << 24 | UInt64(click.count) << 16 | UInt64((bpm * pace).rounded()), ordering: .relaxed)
            if click.place == 0 { heardFirst.store(position + at, ordering: .relaxed) }
        }
        func say(_ click: ClickSettings.Click, spacing: Double) {
            guard let start = wordStart(for: click, spacing: spacing, before: position + count) else { return }
            // The word before it may still be on its way: a saved file is done a whole second at a time.
            let at = max(done, start - position)
            mix(over: left, right, from: done, to: at, at: position)
            done = at
            word = words[click.place].samples
            wordStart = start
        }
        if settings.gain == 0 { heardClick.store(0, ordering: .relaxed) }
        var index = settings.gain > 0 ? next : end
        while index < end {
            let beat = beats[index % Self.capacity]
            if beat.position > Double(position + count) + reach { break }
            let (one, another) = settings.clicks(for: beat)
            if let one {
                say(one, spacing: beat.spacing)
                start(one, bpm: beat.bpm)
            }
            if let another {
                say(another, spacing: beat.spacing)
                start(another, bpm: beat.bpm)
            }
            if !beat.isClear, Int(beat.position) >= position, Int(beat.position) < position + count { heardClick.store(0, ordering: .relaxed) }
            index += 1
        }
        mix(over: left, right, from: done, to: count, at: position)
    }

    /// Where to begin saying the click's place in the bar, if this is the last whole bar before the singing. A bar counts as whole if the
    /// singing begins after its last beat, even halfway to the next one: many lines start a little early.
    private func wordStart(for click: ClickSettings.Click, spacing beatSpacing: Double, before end: Int) -> Int? {
        guard settings.countsIn, hasWords.load(ordering: .acquiring), click.count > 1, click.count <= 8 else { return nil }
        let at = Int(click.position + settings.offset * rate), start = at - words[click.place].lead
        guard at > counted, start < end else { return nil }
        let follows = click.place == countedPlace + 1
        counted = at
        countedPlace = click.place
        if click.place == 0 {
            let spacing = switch settings.pace { case .half: beatSpacing * 2; case .normal: beatSpacing; case .double: beatSpacing / 2 }
            let singing = singing.load(ordering: .relaxed)
            let left = (Double(singing - at) / spacing) - Double(click.count - 1)
            // Lyrics are rarely timed to the hundredth, so a third of a beat either way is on the beat.
            counting = singing >= 0 && left > 1 / 3 && left <= Double(click.count) + 1 / 3
        } else if !follows {
            counting = false
        }
        return counting ? start : nil
    }

    /// Loud songs leave no room for a click, so there the two together are turned down for a moment instead of distorting.
    private func mix(over left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, from: Int, to: Int, at position: Int) {
        guard sound != nil || word != nil || duck < 1 else { return }
        let recovery = Float(1 / (rate * 0.08))
        for i in from..<to {
            var click: Float = 0
            if let sound {
                click = sound[played] * gain
                played += 1
                if played == length { self.sound = nil }
            }
            if let word {
                let said = position + i - wordStart
                if said >= word.count { self.word = nil } else if said >= 0 { click += word[said] * settings.gain }
            }
            let limit = max(1, abs(left[i]), abs(right[i]))
            left[i] += click
            right[i] += click
            duck = min(1, duck + recovery, limit / max(abs(left[i]), abs(right[i]), limit))
            left[i] *= duck
            right[i] *= duck
        }
    }
}

/// The metronome's controls. Knows nothing of the engine: `PrismModel` passes the settings on.
@Observable
final class Metronome {
    /// Something changed, so the engine needs its settings again.
    @ObservationIgnored var onChange: (() -> Void)?

    /// Deliberately not kept: nobody expects clicks when Unsung opens.
    var isOn = false { didSet { onChange?() } }
    /// Fader position, 0…1. Like the stems', its square is the gain, but the top is twice as loud as the loudest music.
    var level = UserDefaults.standard.object(forKey: "clickLevel") as? Double ?? 0.5.squareRoot() {
        didSet {
            UserDefaults.standard.set(level, forKey: "clickLevel")
            onChange?()
        }
    }
    var gain: Float { Float(2 * level * level) }
    /// Seconds.
    var offset = UserDefaults.standard.double(forKey: "clickOffset") {
        didSet {
            UserDefaults.standard.set(offset, forKey: "clickOffset")
            onChange?()
        }
    }

    /// Has a voice count the last bar before the singing, in songs whose lyrics are known.
    var countsIn = UserDefaults.standard.bool(forKey: "countsIn") {
        didSet {
            UserDefaults.standard.set(countsIn, forKey: "countsIn")
            onChange?()
        }
    }

    // Corrections, for this song only.
    var meter: Int? { didSet { shift = 0 } }
    var pace = ClickSettings.Pace.normal { didSet { shift = 0 } }
    private(set) var shift = 0 { didSet { onChange?() } }

    func moveFirstBeat(earlier: Bool) { shift += earlier ? 1 : -1 }

    /// The beat is being found afresh, so the bars may begin somewhere else now.
    func startOver() { if shift != 0 { shift = 0 } }

    func newSong() {
        if pace != .normal { pace = .normal }
        if meter != nil { meter = nil }
        startOver()
    }

    /// Whether it's on or not: a song can be saved with clicks nobody has to listen to.
    var settings: ClickSettings { ClickSettings(gain: gain, meter: meter, pace: pace, shift: shift, offset: offset, countsIn: countsIn) }
}

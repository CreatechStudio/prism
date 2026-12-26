import SwiftUI

/// One stem's channel strip.
struct Stem: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let color: Color
    /// Fader position, 0…1 (gain is its square, so 1 is unity).
    var level: Double = 1
    var muted = false
    var soloed = false

    static let catalogue: [Stem] = [
        Stem(id: "vocals", title: String(localized: "Vocals"), symbol: "music.mic", color: Color(hex: 0xFF375F)),
        Stem(id: "drums", title: String(localized: "Drums"), symbol: "metronome", color: Color(hex: 0xFFD60A)),
        Stem(id: "bass", title: String(localized: "Bass"), symbol: "waveform.path", color: Color(hex: 0x5E5CE6)),
        Stem(id: "guitar", title: String(localized: "Guitar"), symbol: "guitars", color: Color(hex: 0xFF9F0A)),
        Stem(id: "piano", title: String(localized: "Keys"), symbol: "pianokeys", color: Color(hex: 0x66D4CF)),
        Stem(id: "other", title: String(localized: "Other"), symbol: "sparkles", color: Color(hex: 0x30B0C7)),
    ]
}

/// A mix to listen to, or to save songs as: one of Unsung's own, or one the user made with the faders.
nonisolated struct Preset: Identifiable, Hashable, Codable, Sendable {
    struct Fader: Hashable, Codable, Sendable {
        var level = 1.0
        var muted = false
        var soloed = false
    }

    let id: String
    /// In English for Unsung's own, because it also names the saved files: those mustn't change with the language.
    let title: String
    let symbol: String
    /// By stem; one that isn't here is at unity.
    let faders: [String: Fader]

    static let original = Preset(id: "original", title: "Original", symbol: "waveform", faders: [:])
    static let instrumental = Preset(id: "instrumental", title: "Instrumental", symbol: "mic.slash",
                                     faders: ["vocals": Fader(muted: true)])
    /// A faint guide vocal (−16 dB).
    static let karaoke = Preset(id: "karaoke", title: "Karaoke", symbol: "music.microphone", faders: ["vocals": Fader(level: 0.4)])
    static let acappella = Preset(id: "acappella", title: "A Cappella", symbol: "person.wave.2",
                                  faders: muting(["drums", "bass", "guitar", "piano", "other"]))
    static let rhythm = Preset(id: "rhythm", title: "Rhythm", symbol: "metronome",
                               faders: muting(["vocals", "guitar", "piano", "other"]))
    static let builtIn = [original, instrumental, karaoke, acappella, rhythm]

    /// The title to show.
    var name: String {
        switch self {
        case .original: String(localized: "Original")
        case .instrumental: String(localized: "Instrumental")
        case .karaoke: String(localized: "Karaoke")
        case .acappella: String(localized: "A Cappella")
        case .rhythm: String(localized: "Rhythm")
        default: title
        }
    }

    private static func muting(_ stems: [String]) -> [String: Fader] {
        Dictionary(uniqueKeysWithValues: stems.map { ($0, Fader(muted: true)) })
    }

    /// How loud a stem is in a saved copy, matching what `Mixer.gains` gives for listening.
    func gain(of stem: String) -> Float {
        let fader = faders[stem] ?? Fader()
        let audible = faders.values.contains(where: \.soloed) ? fader.soloed : !fader.muted
        return audible ? Float(fader.level * fader.level) : 0
    }
}

/// The faders, and the presets that set them. Knows nothing of the engine: `PrismModel` passes the gains on.
@Observable
final class Mixer {
    /// The mix changed, so the engine needs its gains again.
    @ObservationIgnored var onChange: (() -> Void)?
    /// The user's own presets changed, and songs may be being saved as one.
    @ObservationIgnored var onPresetsChange: (() -> Void)?

    var stems = Stem.catalogue {
        didSet {
            // Any change to the mix leaves the untouched original.
            if bypass, stems != Stem.catalogue { bypass = false }
            onChange?()
        }
    }
    var bypass = false { didSet { onChange?() } }

    // MARK: Presets

    var activePreset: Preset? {
        if bypass { return .original }
        // Every stem at unity is the song: the Original tile lights up by itself.
        return presets.first { stems == configured($0) }
    }

    func apply(_ preset: Preset) {
        withAnimation(.snappy(duration: 0.25)) {
            if preset == .original {
                stems = Stem.catalogue
                bypass = true
                return
            }
            bypass = false
            stems = configured(preset)
        }
    }

    private func configured(_ preset: Preset) -> [Stem] {
        Stem.catalogue.map { stem in
            var stem = stem
            let fader = preset.faders[stem.id] ?? Preset.Fader()
            stem.level = fader.level
            stem.muted = fader.muted
            stem.soloed = fader.soloed
            return stem
        }
    }

    /// Mixes the user saved, oldest first.
    private(set) var customPresets = UserDefaults.standard.data(forKey: "customPresets")
        .flatMap { try? JSONDecoder().decode([Preset].self, from: $0) } ?? [] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(customPresets), forKey: "customPresets")
            onPresetsChange?()
        }
    }
    var presets: [Preset] { Preset.builtIn + customPresets }

    /// The preset already called `name`, ignoring case (as file names do).
    func preset(named name: String) -> Preset? {
        let name = Self.presetName(name)
        return presets.first { [$0.title, $0.name].contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
    }

    /// Presets name saved files, so their names have to work there.
    private static func presetName(_ name: String) -> String { Song.fileName(name, maxBytes: 45) }

    /// Keeps the faders as they are now. A preset of the user's with the same name is replaced.
    func savePreset(named name: String) {
        let existing = preset(named: name)
        if let existing, Preset.builtIn.contains(existing) { return }
        let faders = stems.map { ($0.id, Preset.Fader(level: $0.level, muted: $0.muted, soloed: $0.soloed)) }
        let preset = Preset(id: existing?.id ?? UUID().uuidString, title: Self.presetName(name), symbol: "slider.horizontal.3",
                            faders: Dictionary(uniqueKeysWithValues: faders))
        if let i = customPresets.firstIndex(where: { $0.id == preset.id }) { customPresets[i] = preset } else { customPresets.append(preset) }
    }

    func deletePreset(_ preset: Preset) { customPresets.removeAll { $0.id == preset.id } }

    func toggleMute(_ id: String) {
        guard let i = stems.firstIndex(where: { $0.id == id }) else { return }
        bypass = false
        stems[i].muted.toggle()
    }

    func toggleSolo(_ id: String) {
        guard let i = stems.firstIndex(where: { $0.id == id }) else { return }
        bypass = false
        stems[i].soloed.toggle()
    }

    /// What the engine multiplies each stem by, in the order it asks for, and then the dry mix.
    func gains(for names: [String]) -> [Float] {
        let soloing = stems.contains(where: \.soloed)
        return names.map { name in
            guard let stem = stems.first(where: { $0.id == name }) else { return 1 }
            let audible = !bypass && (soloing ? stem.soloed : !stem.muted)
            return audible ? Float(stem.level * stem.level) : 0
        } + [bypass ? 1 : 0]
    }

    /// The gain a stem is heard at (for the UI).
    func isAudible(_ stem: Stem) -> Bool {
        let soloing = stems.contains(where: \.soloed)
        return (soloing ? stem.soloed : !stem.muted) && stem.level > 0
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

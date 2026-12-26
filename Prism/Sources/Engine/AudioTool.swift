import AppKit

/// An app that takes over other apps' sound, as Unsung does. Muting only reaches the speakers, so it still gets the
/// original and plays it over Unsung's mix. macOS doesn't let two such apps make room for each other, so all Unsung
/// can do is say so.
struct AudioTool: Equatable {
    let bundleID: String
    let name: String

    /// Only apps that tap others. The ones that add an output device of their own (eqMac, Background Music) get
    /// Unsung's mix like any speaker, and don't play the original.
    static let known = [("com.rogueamoeba.soundsource", "SoundSource"), ("com.finetuneapp.FineTune", "FineTune"),
                        ("com.staticz.SoundControl", "Sound Control"), ("com.eduardbruch.sounddialapp", "SoundDial"),
                        ("com.beyondthecode.soundflow", "SoundFlow"), ("app.sheltech.volumehub", "VolumeHub"),
                        ("app.gigaptera.fabar", "Fabar"), ("com.fedeinfe.tone", "Tone"),
                        ("com.ManyLattice.SoundControls", "SoundControls"), ("local.mixbar.audio", "MixBar"),
                        ("jazmin.MacMix", "MacMix"), ("dev.pantafive.fader", "Fader"),
                        ("com.southneuhof.Airwave", "Airwave"), ("dev.oprimo.voulum", "Voulum"),
                        ("com.jonathanreed.Waves", "Waves"), ("io.github.belugaming.Tapline", "Tapline"),
                        ("com.rokoov.smorza", "Smorza"), ("io.github.jpdominguez.volumist", "Volumist")]
        .map { AudioTool(bundleID: $0.0, name: $0.1) }

    /// The first one that's open and would get in the way. Files are never in the way: Unsung plays them itself.
    static func inTheWay(of source: AudioSource, open: Set<String>, ignoring ignored: [String]) -> AudioTool? {
        guard source.file == nil else { return nil }
        return known.first { open.contains($0.bundleID) && !ignored.contains($0.bundleID) }
    }

    func quit() {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach { $0.terminate() }
    }
}

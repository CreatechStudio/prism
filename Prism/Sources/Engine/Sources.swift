import AppKit
import CoreAudio

/// Something Unsung can listen to.
struct AudioSource: Identifiable, Hashable {
    let id: String
    let name: String
    let target: TapTarget
    /// The app whose icon and notifications represent this source.
    let bundleID: String?
    /// Set for a local audio file, which Unsung plays itself instead of tapping an app.
    var file: URL?

    static let spotify = AudioSource(id: NowPlaying.spotify, name: "Spotify", target: .apps([NowPlaying.spotify]),
                                     bundleID: NowPlaying.spotify)
    static let system = AudioSource(id: "system", name: String(localized: "All Mac Audio"), target: .system, bundleID: nil)

    static func file(_ url: URL) -> AudioSource {
        AudioSource(id: url.path, name: url.deletingPathExtension().lastPathComponent, target: .pids([]), bundleID: nil, file: url)
    }

    static func app(bundleID: String, name: String) -> AudioSource {
        // Safari and other WebKit apps play through the shared WebKit GPU process.
        if bundleID == "com.apple.Safari" {
            return AudioSource(id: bundleID, name: name, target: .apps(["com.apple.WebKit.GPU"]), bundleID: bundleID)
        }
        return AudioSource(id: bundleID, name: name, target: .apps([bundleID]), bundleID: bundleID)
    }

    var icon: NSImage? {
        if let file { return NSWorkspace.shared.icon(forFile: file.path) }
        guard let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    private static let known = [("com.spotify.client", "Spotify"), ("com.apple.Music", String(localized: "Music")), ("com.apple.Safari", "Safari"),
                                ("com.google.Chrome", "Chrome"), ("company.thebrowser.Browser", "Arc"), ("com.tidal.desktop", "TIDAL"),
                                ("com.deezer.deezer-desktop", "Deezer"), ("com.amazon.music", "Amazon Music")]

    /// Keeps an app the user picked in the menu; the last few are enough.
    static func remember(bundleID: String) {
        guard !known.contains(where: { $0.0 == bundleID }) else { return }
        let others = (UserDefaults.standard.stringArray(forKey: "chosenApps") ?? []).filter { $0 != bundleID }
        UserDefaults.standard.set([bundleID] + others.prefix(4), forKey: "chosenApps")
    }

    /// Music apps worth offering even when they're quiet, the apps the user picked, and whatever is making
    /// sound right now.
    static func available() -> [AudioSource] {
        var sources: [AudioSource] = []
        var seen = Set<String>()
        for (id, name) in known where NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil {
            sources.append(.app(bundleID: id, name: name))
            seen.insert(id)
        }
        for id in UserDefaults.standard.stringArray(forKey: "chosenApps") ?? [] {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
            let name = FileManager.default.displayName(atPath: url.path)
            sources.append(.app(bundleID: id, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name))
            seen.insert(id)
        }
        for process in AudioObjects.processes where AudioObjects.isRunningOutput(process) {
            let pid = AudioObjects.pid(ofProcess: process)
            guard pid != getpid(), let app = NSRunningApplication(processIdentifier: pid),
                  let id = app.bundleIdentifier, !seen.contains(id), app.activationPolicy == .regular else { continue }
            sources.append(.app(bundleID: id, name: app.localizedName ?? id))
            seen.insert(id)
        }
        return sources
    }
}

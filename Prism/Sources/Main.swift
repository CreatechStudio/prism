import Foundation

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--bench") { exit(Bench.run(arguments)) }
        if arguments.contains("--live-test") { exit(LiveTest.run(arguments)) }
        if arguments.contains("--perf-report") { exit(PerfReport.run(arguments)) }
        if arguments.contains("--microphone") { MicrophoneHelper.run() }
        #if PROMO
        if arguments.contains("--capture-app") { exit(PromoCommands.capture(arguments)) }
        if arguments.contains("--promo-stems") { exit(PromoCommands.stems(arguments)) }
        if arguments.contains("--promo-take") { exit(PromoTake.run(arguments)) }
        #endif
        importOldSettings()
        PrismApp.main()
    }

    /// Unsung began as com.mattfalconer.Prism, and macOS keeps settings by bundle ID. Copies them over once, before
    /// anything reads them. Test copies have other IDs and start fresh.
    private static func importOldSettings() {
        let settings = UserDefaults.standard
        guard Bundle.main.bundleIdentifier == "com.createchstudio.prism", !settings.bool(forKey: "importedSettings") else { return }
        for (key, value) in settings.persistentDomain(forName: "com.mattfalconer.Prism") ?? [:] {
            settings.set(value, forKey: key)
        }
        settings.set(true, forKey: "importedSettings")
    }
}

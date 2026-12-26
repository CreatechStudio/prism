import SwiftUI

struct PrismApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppDelegate.model
    @AppStorage("showsMenuBarIcon") private var showsMenuBarIcon = true
    @AppStorage("hidesDockIcon") private var hidesDockIcon = false

    /// The Dock icon only goes while the menu bar icon is there, so there's always a way back in.
    private var showsDockIcon: Bool {
        !hidesDockIcon || !showsMenuBarIcon || !model.openWindows.isEmpty || !model.hasLaunched
    }

    var body: some Scene {
        // A real window first: the menu bar icon is a shortcut, never the only way in.
        Window("Prism", id: "main") {
            MainWindow(model: model)
                .onAppear { model.openWindows.insert("main") }
                .onDisappear { model.openWindows.remove("main") }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Audio File…") { model.chooseFile() }.keyboardShortcut("o")
            }
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
            CommandGroup(replacing: .help) { ReportProblemButton() }
        }

        Window("Performance", id: "performance") {
            PerformanceView(model: model)
                .onAppear { model.openWindows.insert("performance") }
                .onDisappear { model.openWindows.remove("performance") }
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(isInserted: $showsMenuBarIcon) {
            PrismPanel(model: model)
        } label: {
            // The app icon in line: light goes into the prism, and the three rays come out while it's splitting.
            Image(model.status == .live ? "MenuPrismLive" : "MenuPrism")
                .accessibilityLabel("Prism")
        }
        .menuBarExtraStyle(.window)
        .onChange(of: showsDockIcon) { NSApp.setActivationPolicy(showsDockIcon ? .regular : .accessory) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let model = PrismModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would both tap and play the same app, which sounds like an echo. A second launch
        // brings the first forward and quits.
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first(where: { $0.processIdentifier != getpid() }) {
            other.activate()
            NSApp.terminate(nil)
            return
        }
        Self.model.hasLaunched = true
        Self.model.restoreMusicVolume()
        Updater.shared.start()
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "--tap-pid"), let pid = pid_t(arguments[i + 1]) { Self.model.debugTap(pid: pid) }
        if arguments.contains("--on") || UserDefaults.standard.bool(forKey: "on") { Self.model.turnOn() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.model.restoreMusicVolumeNow()
        Self.model.finishSaving()
    }

    /// Closing the window keeps the music flowing; Prism quits only when asked.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

import SwiftUI

struct PrismApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppDelegate.model
    @AppStorage("showsMenuBarIcon") private var showsMenuBarIcon = true
    @AppStorage("hidesDockIcon") private var hidesDockIcon = false
    @AppStorage("isPinned") private var isPinned = false

    /// The Dock icon only goes while the menu bar icon is there, so there's always a way back in.
    private var showsDockIcon: Bool {
        !hidesDockIcon || !showsMenuBarIcon || !model.openWindows.isEmpty || !model.hasLaunched
    }

    var body: some Scene {
        // A real window first: the menu bar icon is a shortcut, never the only way in.
        Window("Unsung", id: "main") {
            MainWindow(model: model)
                .onAppear { model.openWindows.insert("main") }
                .onDisappear {
                    model.openWindows.remove("main")
                    model.onlyLyrics = false
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .windowLevel(isPinned ? .floating : .normal)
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
            PrismPanel(model: model).environment(\.isInMenuBar, true)
        } label: {
            MenuBarIcon(model: model)
        }
        .menuBarExtraStyle(.window)
        .onChange(of: showsDockIcon) { NSApp.setActivationPolicy(showsDockIcon ? .regular : .accessory) }
    }
}

private struct MenuBarIcon: View {
    let model: PrismModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // The app icon's bars: hollow until it's splitting, then solid.
        Image(model.status == .live ? "MenuIconLive" : "MenuIcon")
            .accessibilityLabel("Unsung")
            .onAppear { MenuBarMenu.shared.start { openWindow.main(of: model) } }
    }
}

/// The menu bar icon's right-click menu. SwiftUI only opens the panel, whichever button is clicked, so this
/// catches the click before it gets there.
private final class MenuBarMenu: NSObject {
    static let shared = MenuBarMenu()
    private var monitor: Any?
    private var openMainWindow = {}

    func start(openMainWindow: @escaping () -> Void) {
        self.openMainWindow = openMainWindow
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  let button = event.window?.contentView?.statusBarButton else { return event }
            self.show(under: button)
            return nil
        }
    }

    private func show(under button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Open Main Window"), action: #selector(open), keyEquivalent: "").target = self
        button.highlight(true)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 5), in: button)
        button.highlight(false)
    }

    @objc private func open() { openMainWindow() }
}

private extension NSView {
    var statusBarButton: NSStatusBarButton? {
        self as? NSStatusBarButton ?? subviews.lazy.compactMap(\.statusBarButton).first
    }
}

extension EnvironmentValues {
    /// Whether this is the menu bar's panel and not the window's.
    @Entry var isInMenuBar = false
}

extension OpenWindowAction {
    /// Brings up the main window: all of it, or just the lyrics.
    func main(of model: PrismModel, onlyLyrics: Bool = false) {
        model.onlyLyrics = onlyLyrics
        self(id: "main")
        NSApp.activate()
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
        Self.model.microphone.restore()
        Updater.shared.start()
        let arguments = ProcessInfo.processInfo.arguments
        if let i = arguments.firstIndex(of: "--tap-pid"), let pid = pid_t(arguments[i + 1]) { Self.model.debugTap(pid: pid) }
        if arguments.contains("--on") || UserDefaults.standard.bool(forKey: "on") { Self.model.turnOn() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.model.restoreMusicVolumeNow()
        Self.model.finishSaving()
        // On the way out C++ takes MLX's globals apart while the model may still be running on another thread, which
        // crashes. The last handler added runs first, so this ends Unsung before that; everything is saved by now.
        atexit {
            fflush(nil)
            _exit(0)
        }
    }

    /// Closing the window keeps the music flowing; Unsung quits only when asked.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

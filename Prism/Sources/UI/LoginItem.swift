import Observation
import ServiceManagement

/// Whether Unsung opens at login. macOS keeps this, not Unsung, and takes about 25 ms to answer. So it's asked now and
/// then, never while drawing: the menu is rebuilt on every step of a fader drag.
@Observable
final class LoginItem {
    static let shared = LoginItem()

    private(set) var isEnabled = false

    func refresh() { isEnabled = SMAppService.mainApp.status == .enabled }

    func set(_ on: Bool) {
        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        refresh()
    }
}

import Foundation
import AppKit

/// Private mode: for when someone else uses this Mac. Nothing from the phone shows up
/// (no island messages, no panels, no clipboard sync), Orbit's windows close, and turning it
/// off — or opening the menu — needs your Touch ID / Mac password.
@MainActor
final class PrivateMode: ObservableObject {
    static let shared = PrivateMode()

    @Published private(set) var on: Bool = UserDefaults.standard.bool(forKey: "privateMode")

    func enter() {
        guard !on else { return }
        on = true
        UserDefaults.standard.set(true, forKey: "privateMode")
        SidePanel.shared.popover?.performClose(nil)
        SidePanel.shared.close()
        Hub.shared.closeAll()
        Island.shared.clearAll()
        PhoneNowPlaying.shared.clear()
        Diag.log("private mode on")
    }

    /// Asks for Touch ID / password. Returns true when Private mode is off.
    func unlock() async -> Bool {
        guard on else { return true }
        guard await Auth.confirm("turn off Private mode", always: true) else { return false }
        on = false
        UserDefaults.standard.set(false, forKey: "privateMode")
        Diag.log("private mode off")
        return true
    }

    func toggle() {
        if on { Task { _ = await unlock() } } else { enter() }
    }
}

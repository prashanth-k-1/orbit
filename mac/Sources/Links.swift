import AppKit

/// Send web links between the Mac and the phone (Nov 25).
/// Mac → phone: the current browser tab (shortcut / URL / right-click on the pill) or a link dragged onto
/// the notch's "Send to phone" side. The phone opens it right away if it's unlocked and in use; if it's
/// locked it shows a "Link from Mac" notification instead (Orbit never unlocks the phone).
/// Phone → Mac: share a link to Orbit on the phone → it opens in the Mac's default browser.
@MainActor
enum Links {
    /// Browsers Orbit can ask for their current tab (AppleScript; macOS asks once per browser).
    private static let browsers: [(id: String, script: String)] = [
        ("com.google.Chrome", "tell application id \"com.google.Chrome\" to get URL of active tab of front window"),
        ("com.apple.Safari", "tell application id \"com.apple.Safari\" to get URL of front document"),
        ("company.thebrowser.Browser", "tell application id \"company.thebrowser.Browser\" to get URL of active tab of front window"),
        ("com.brave.Browser", "tell application id \"com.brave.Browser\" to get URL of active tab of front window"),
        ("com.microsoft.edgemac", "tell application id \"com.microsoft.edgemac\" to get URL of active tab of front window"),
    ]

    /// Send the tab you're looking at: the front app if it's a browser, otherwise the first running one.
    static func sendCurrentTab() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let order = browsers.filter { $0.id == front } + browsers.filter { $0.id != front && running.contains($0.id) }
        guard !order.isEmpty else {
            Island.shared.notify(app: "Orbit", title: "No browser open", text: "Open the page in Chrome or Safari first.",
                                 key: "orbit-link", canReply: false)
            return
        }
        for b in order {
            var err: NSDictionary?
            let out = NSAppleScript(source: b.script)?.executeAndReturnError(&err).stringValue
            if let s = out, let url = URL(string: s) { send(url); return }
            if let err { Diag.log("link: couldn't read the tab from \(b.id): \(err[NSAppleScript.errorMessage] ?? err)") }
        }
        Island.shared.notify(app: "Orbit", title: "Couldn't read the tab",
                             text: "Allow Orbit to control your browser in System Settings › Privacy & Security › Automation.",
                             key: "orbit-link", canReply: false)
    }

    static func send(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let link = LinkServer.shared
        guard link.status == .connected else {
            Island.shared.notify(app: "Orbit", title: "Phone not connected", text: "The link wasn't sent.", key: "orbit-link", canReply: false)
            return
        }
        link.send(["t": "url", "url": url.absoluteString])
        Diag.log("link → phone: \(url.host ?? "?")")
        Island.shared.notify(app: "Orbit", title: "Sent to phone", text: url.host ?? url.absoluteString, key: "orbit-link", canReply: false)
    }

    /// A link from the phone: open it here.
    static func open(_ text: String) {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        Diag.log("link from phone: \(url.host ?? "?")")
        NSWorkspace.shared.open(url)
    }
}

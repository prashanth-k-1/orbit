import AppKit

/// "Keep windows below the notch" (Settings › General). The work is done by a separate tiny app,
/// **Orbit Window Helper** (`mac/Helper/NotchHelper.swift`, installed in ~/Library/Application Support/Orbit):
/// macOS ties the Accessibility permission to the exact build, and Orbit is rebuilt often, so the permission
/// kept getting lost. The helper is rebuilt only when its own source changes; allow it once in
/// Privacy & Security › Accessibility and it stays allowed. It reads this setting itself and quits with Orbit.
@MainActor
final class WindowNudge {
    static let shared = WindowNudge()
    private let helperID = "app.orbit.windowhelper"
    private var helperURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Orbit/Orbit Window Helper.app")
    }

    /// Always running now: it also types / clicks for Orbit (code auto-fill, phone as remote). It reads
    /// "keep windows below the notch" itself and only moves windows while that's on.
    func start() {
        InputHelper.shared.prepare()
        guard NSRunningApplication.runningApplications(withBundleIdentifier: helperID).isEmpty else { return }
        if !FileManager.default.fileExists(atPath: helperURL.path),
           let bundled = Bundle.main.url(forResource: "Orbit Window Helper", withExtension: "app") {
            // First launch on a new Mac: put the helper that ships inside Orbit.app in place (once).
            try? FileManager.default.createDirectory(at: helperURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try FileManager.default.copyItem(at: bundled, to: helperURL); Diag.log("notch: window helper installed from Orbit.app") }
            catch { Diag.log("notch: couldn't install the window helper: \(error.localizedDescription)") }
        }
        guard FileManager.default.fileExists(atPath: helperURL.path) else {
            Diag.log("notch: window helper isn't installed (run update.sh)")
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: helperURL, configuration: cfg) { _, error in
            Task { @MainActor in Diag.log("notch: window helper \(error == nil ? "started" : "failed: \(error!.localizedDescription)")") }
        }
    }

    func stop() {
        NSRunningApplication.runningApplications(withBundleIdentifier: helperID).forEach { $0.terminate() }
    }
}


/// Asks the Window Helper (which holds the Accessibility permission) to type, click or move the mouse.
/// Requests carry a random key from a file only this user can read; the helper ignores anything else.
@MainActor
final class InputHelper {
    static let shared = InputHelper()
    private var token = ""
    private var listening = false

    func prepare() {
        if token.isEmpty {
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Orbit")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("input.token")
            token = (0..<48).map { _ in String(format: "%x", Int.random(in: 0...15)) }.joined()
            FileManager.default.createFile(atPath: url.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        }
        guard !listening else { return }
        listening = true
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("app.orbit.input.result"), object: nil,
                                                            queue: .main) { n in
            let msg = n.userInfo?["msg"] as? String ?? ""
            Task { @MainActor in
                Diag.log("input helper: \(msg)")
                if msg == "needs Accessibility" { InputHelper.shared.askAccessibility() }
            }
        }
    }

    func send(_ op: String, _ args: [String: Any] = [:]) {
        prepare()
        if NSRunningApplication.runningApplications(withBundleIdentifier: "app.orbit.windowhelper").isEmpty { WindowNudge.shared.start() }
        var info = args
        info["op"] = op
        info["token"] = token
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("app.orbit.input"), object: nil,
                                                                     userInfo: info, deliverImmediately: true)
    }

    private var askedAt = Date.distantPast
    private func askAccessibility() {
        guard Date().timeIntervalSince(askedAt) > 600 else { return }
        askedAt = Date()
        Island.shared.notice(title: "Allow Orbit Window Helper",
                             text: "System Settings › Privacy & Security › Accessibility › Orbit Window Helper.",
                             symbol: "hand.raised", key: "orbit-ax")
    }

    /// One-time code arrived: type it into the text box you're in (if a text box has focus).
    func fillCode(_ code: String) {
        guard Look.shared.autoFillCodes else { return }
        send("fillcode", ["text": code])
    }
}

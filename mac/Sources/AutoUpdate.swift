import Foundation

/// Hands-free updates: when ~/Developer/orbit/.update-request appears (Claude drops it after
/// changing the code), Orbit runs update.sh by itself (Mac app + phone app over Orbit's
/// wireless connection) and logs everything to logs/update.log. No Terminal needed.
@MainActor
final class AutoUpdate {
    static let shared = AutoUpdate()

    private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer/orbit")
    private var request: URL { root.appendingPathComponent(".update-request") }
    private var timer: Timer?

    func start() {
        // Developer's Mac only (the project folder with update.sh); off for everyone else.
        guard timer == nil, FileManager.default.fileExists(atPath: root.appendingPathComponent("update.sh").path) else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in AutoUpdate.shared.check() }
        }
    }

    private func check() {
        guard FileManager.default.fileExists(atPath: request.path) else { return }
        // Wait until the request is a few seconds old so all changed files have landed.
        let attrs = try? FileManager.default.attributesOfItem(atPath: request.path)
        if let m = attrs?[.modificationDate] as? Date, Date().timeIntervalSince(m) < 4 { return }
        try? FileManager.default.removeItem(at: request)
        run()
    }

    private func run() {
        let script = root.appendingPathComponent("update.sh").path
        let logs = root.appendingPathComponent("logs")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logs.appendingPathComponent("update.log").path
        Diag.log("auto-update: starting")
        Notifier.shared.showInfo("Updating Orbit…", "Mac and phone apps are updating by themselves.")
        // Detached, so it keeps going while update.sh restarts Orbit.
        let cmd = """
        ( echo "=== $(date '+%H:%M:%S') auto-update ==="; \
          /bin/bash '\(script)' && echo "=== OK ===" || echo "=== FAILED ===" ) > '\(log)' 2>&1; \
        if grep -q '=== OK ===' '\(log)'; then \
          /usr/bin/osascript -e 'display notification "Mac and phone apps are up to date." with title "Orbit updated"'; \
        else \
          /usr/bin/osascript -e 'display notification "Claude can read the error in logs/update.log." with title "Orbit update failed"'; \
        fi
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        p.arguments = ["/bin/bash", "-c", cmd]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { Diag.log("auto-update: couldn't start: \(error)") }
    }
}

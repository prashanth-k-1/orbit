import Foundation
import AppKit
import SwiftUI
import LocalAuthentication

/// Touch ID (or your Mac password) before anything that opens up the phone.
@MainActor
enum Auth {
    private static var lastOK = Date.distantPast
    private static let validFor: TimeInterval = 3 * 60

    static var required: Bool {
        get { Store.bool("requireTouchID", default: true) }
        set { Store.set(newValue, "requireTouchID") }
    }

    /// Returns true if you confirmed (or confirmed in the last few minutes).
    /// `always`: ask every single time, even if Touch ID was just used (unlocking the phone).
    static func confirm(_ reason: String, always: Bool = false) async -> Bool {
        if !always {
            guard required else { return true }
            if Date().timeIntervalSince(lastOK) < validFor { return true }
        }
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let ok = (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        if ok { lastOK = Date() }
        return ok
    }

    static func forget() { lastOK = .distantPast }
}

/// What this Mac asked the phone to do, with times (~/Library/Application Support/Orbit/activity.log).
enum ActivityLog {
    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit", isDirectory: true).appendingPathComponent("activity.log")
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func add(_ text: String) {
        let line = "\(formatter.string(from: Date()))  \(text)\n"
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    static func open() {
        if !FileManager.default.fileExists(atPath: url.path) { add("Log started") }
        NSWorkspace.shared.open(url)
    }
}

/// Locks the phone when this Mac locks, sleeps, or its screen turns off.
@MainActor
final class LockWatcher {
    static let shared = LockWatcher()
    private var started = false

    var enabled: Bool {
        get { Store.bool("lockPhoneWithMac", default: true) }
        set { Store.set(newValue, "lockPhoneWithMac") }
    }

    func start() {
        guard !started else { return }
        started = true
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in LockWatcher.shared.macLocked() }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in LockWatcher.shared.macLocked() }
        }
    }

    func macLocked() {
        Auth.forget()
        guard enabled else { return }
        LinkServer.shared.lockPhone(reason: "Mac locked")
    }
}

/// Per-app on/off for phone notifications.
@MainActor
final class NotificationApps: ObservableObject {
    static let shared = NotificationApps()

    @Published private(set) var apps: [String: String] =
        (UserDefaults.standard.dictionary(forKey: "seenApps") as? [String: String]) ?? [:]
    @Published private(set) var muted: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "mutedApps") ?? [])

    func seen(pkg: String, name: String) {
        guard apps[pkg] != name else { return }
        apps[pkg] = name
        UserDefaults.standard.set(apps, forKey: "seenApps")
    }

    func isMuted(_ pkg: String) -> Bool { muted.contains(pkg) }

    func set(_ pkg: String, on: Bool) {
        if on { muted.remove(pkg) } else { muted.insert(pkg) }
        UserDefaults.standard.set(Array(muted), forKey: "mutedApps")
    }

    private var window: NSWindow?

    func showWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 440),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "Phone notifications"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: NotificationAppsView(store: self))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct NotificationAppsView: View {
    @ObservedObject var store: NotificationApps

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Choose which phone apps can show notifications on this Mac.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(14)
            Divider()
            if store.apps.isEmpty {
                Text("Apps appear here after they send their first notification.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
                Spacer()
            } else {
                List {
                    ForEach(store.apps.sorted { $0.value.localizedCaseInsensitiveCompare($1.value) == .orderedAscending },
                            id: \.key) { pkg, name in
                        HStack {
                            Text(name).font(.system(size: 13))
                            Spacer()
                            Toggle("", isOn: Binding(get: { !store.isMuted(pkg) },
                                                     set: { store.set(pkg, on: $0) }))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                    }
                }
            }
            Divider()
            Text("To hide message text until your Mac is unlocked: System Settings → Notifications → Orbit → Show previews → When Unlocked.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(14)
        }
        .frame(minWidth: 300, minHeight: 360)
    }
}

/// Technical log for troubleshooting: ~/Developer/orbit/logs/orbit.log (Claude can read it there).
enum Diag {
    static var url: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer/orbit", isDirectory: true)
        let base = FileManager.default.fileExists(atPath: home.path) ? home
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Orbit", isDirectory: true)
        return base.appendingPathComponent("logs/orbit.log")
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static var lastDay = ""
    static func log(_ text: String) {
        // A date line whenever the day changes (times alone made yesterday and today look the same).
        let day = DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .none)
        var line = "\(formatter.string(from: Date())) \(text)\n"
        if day != lastDay { lastDay = day; line = "===== \(day) =====\n" + line }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Keep it small.
        if let attrs = try? fm.attributesOfItem(atPath: url.path), let size = attrs[.size] as? Int, size > 400_000 {
            try? fm.removeItem(at: url)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

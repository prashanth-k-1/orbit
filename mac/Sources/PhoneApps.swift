import SwiftUI
import AppKit

/// The phone's app list and app icons (for notification cards, payment apps).
/// Opening phone apps on the Mac was removed Nov 25 (needed Developer options).
@MainActor
final class PhoneApps: ObservableObject {
    static let shared = PhoneApps()

    struct App: Identifiable, Hashable {
        var id: String { pkg }
        let pkg: String
        let label: String
    }

    @Published var apps: [App] = []
    @Published var icons: [String: NSImage] = [:]
    @Published var query = ""
    @Published var opening: String?
    /// A–Z (true) or the phone's own order.
    @Published var sortAZ: Bool = UserDefaults.standard.object(forKey: "appSortAZ") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sortAZ, forKey: "appSortAZ") }
    }
    /// Favourite (pinned) apps and the last ones you opened.
    @Published var favs: [String] = UserDefaults.standard.stringArray(forKey: "appFavs") ?? [] {
        didSet { UserDefaults.standard.set(favs, forKey: "appFavs") }
    }
    @Published var recent: [String] = UserDefaults.standard.stringArray(forKey: "appRecent") ?? [] {
        didSet { UserDefaults.standard.set(recent, forKey: "appRecent") }
    }

    func isFav(_ pkg: String) -> Bool { favs.contains(pkg) }
    func toggleFav(_ pkg: String) { if let i = favs.firstIndex(of: pkg) { favs.remove(at: i) } else { favs.append(pkg) } }
    func used(_ app: App) {
        recent.removeAll { $0 == app.pkg }
        recent.insert(app.pkg, at: 0)
        if recent.count > 8 { recent = Array(recent.prefix(8)) }
    }
    func app(_ pkg: String) -> App? { apps.first { $0.pkg == pkg } }
    private var window: NSWindow?
    private var asked = Set<String>()

    private let iconDir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit/app-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    var filtered: [App] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = q.isEmpty ? apps : apps.filter { $0.label.lowercased().contains(q) }
        return sortAZ ? list.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending } : list
    }

    /// An app icon for a notification card: from the Mac's cache, or ask the phone once.
    func ensureIcon(_ pkg: String) {
        guard icons[pkg] == nil else { return }
        if let img = NSImage(contentsOf: iconDir.appendingPathComponent(pkg + ".png")) { icons[pkg] = img; return }
        guard !asked.contains(pkg) else { return }
        asked.insert(pkg)
        LinkServer.shared.send(["t": "app_icons", "pkgs": [pkg]])
    }

    // MARK: From the phone

    func handle(_ m: [String: Any]) {
        if m["t"] as? String == "app_icons" {
            for (pkg, value) in m["icons"] as? [String: String] ?? [:] {
                guard let data = Data(base64Encoded: value), let img = NSImage(data: data) else { continue }
                icons[pkg] = img
                try? data.write(to: iconDir.appendingPathComponent(pkg + ".png"))
            }
            return
        }
        apps = (m["apps"] as? [[String: Any]] ?? []).compactMap {
            guard let p = $0["pkg"] as? String else { return nil }
            return App(pkg: p, label: $0["label"] as? String ?? p)
        }
        // Icons: from the Mac's cache first, ask the phone only for the missing ones.
        var missing: [String] = []
        for a in apps where icons[a.pkg] == nil {
            if let img = NSImage(contentsOf: iconDir.appendingPathComponent(a.pkg + ".png")) { icons[a.pkg] = img }
            else if !asked.contains(a.pkg) { missing.append(a.pkg); asked.insert(a.pkg) }
        }
        if !missing.isEmpty { LinkServer.shared.send(["t": "app_icons", "pkgs": missing]) }
    }
}

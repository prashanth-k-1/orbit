import AppKit

/// `orbitmac://…` actions, so Orbit can be driven from Terminal (`open orbitmac://ring`) for tests
/// and automations. Every action is written to orbit.log ("url action: …").
/// In Private mode only `status` and `private/off` work.
///
///   ring · ring/stop · lock · tab (send the browser tab to the phone) · link?u=<url>
///   quiet/on · quiet/off · private/on · private/off
///   media/toggle · media/next · media/prev
///   loc|dnd/on|off · ringer/normal|vibrate
///   info (ask the phone for signal / data / storage) · status (one line of state into orbit.log)
///   test/notif · test/link · test/call · test/otp · test/battery80  (notch tests, nothing sent to the phone)
///
/// Safety (Dec 1, before going public): any web page or app can open an `orbitmac://` link. Actions that
/// only open Orbit's own windows run as before. Everything that does something (ring, lock, switches,
/// sending a link, tests) needs `?k=<key>` from ~/Library/Application Support/Orbit/url.key (only
/// readable by you), or asks first. Phone updates (install-phone-app) need the key, no question.
///   open "orbitmac://ring?k=$(cat ~/Library/Application\ Support/Orbit/url.key)"
@MainActor
enum UrlActions {
    /// Open Orbit's own windows / read-only: harmless when a web page triggers them.
    private static let safe: Set<String> = ["menu", "settings", "hub", "calls", "photos", "panel", "find", "info", "status", "shelf"]

    static var keyFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit/url.key")
    }

    /// This Mac's secret for scripts (made once, owner-only file).
    static var key: String {
        if let k = try? String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), k.count >= 16 { return k }
        let k = OrbitCrypto.randomBytes(18).base64URL
        try? FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? k.write(to: keyFile, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        return k
    }

    static func hasKey(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "k" })?.value == key
    }

    /// Called for links from outside (browser, Terminal, Shortcuts). Orbit's own code calls `run` directly.
    static func open(_ url: URL) {
        guard let host = url.host?.lowercased() else { return }
        if safe.contains(host) || (host == "private" && url.lastPathComponent.lowercased() == "on") || hasKey(url) {
            run(url); return
        }
        let parts = [host] + url.pathComponents.filter { $0 != "/" }
        if host == "test" {
            Diag.log("url action refused (needs the key): \(parts.joined(separator: "/"))"); return
        }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Allow this Orbit action?"
        a.informativeText = "Something on this Mac (a web page, app or script) asked Orbit to: \(parts.joined(separator: " "))\(host == "link" ? "\n\n" + (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "u" })?.value ?? "") : "")"
        a.addButton(withTitle: "Allow")
        a.addButton(withTitle: "Don't Allow")
        if a.runModal() == .alertFirstButtonReturn { run(url) }
        else { Diag.log("url action refused by you: \(parts.joined(separator: "/"))") }
    }

    static func run(_ url: URL) {
        guard let host = url.host?.lowercased() else { return }
        let parts = [host] + url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        let action = parts.joined(separator: "/")
        let arg = parts.count > 1 ? parts[1] : ""
        let link = LinkServer.shared
        Diag.log("url action: \(action)")

        if PrivateMode.shared.on && action != "status" && action != "private/off" {
            Diag.log("url action ignored: Private mode is on")
            return
        }
        switch (host, arg) {
        case ("ring", ""): link.ringPhone()
        case ("ring", "stop"): link.send(["t": "ring_stop"])
        case ("lock", _): link.lockPhone(reason: "orbitmac:// URL")
        case ("quiet", "on"): NotifRules.shared.quiet = true
        case ("quiet", "off"): NotifRules.shared.quiet = false
        case ("private", "on"): if !PrivateMode.shared.on { PrivateMode.shared.toggle() }
        case ("private", "off"): if PrivateMode.shared.on { PrivateMode.shared.toggle() }   // asks Touch ID
        case ("media", let cmd) where ["toggle", "play", "pause", "next", "prev"].contains(cmd):
            link.send(["t": "media_cmd", "cmd": cmd, "pos": 0])
        case (let key, let v) where ["loc", "dnd"].contains(key) && (v == "on" || v == "off"):
            link.ccSet(key, on: v == "on")
        case ("pay", let v) where v == "on" || v == "off":
            PayMode.shared.set(v == "on")
        case ("ringer", let mode) where ["normal", "vibrate"].contains(mode):
            link.ccSet("ringer", mode: mode)
        case ("menu", _): Island.shared.openMenu()
        case ("settings", let page): SettingsWindow.shared.show(page: SettingsWindow.Page.allCases.first {
                $0.rawValue.lowercased().hasPrefix(page.isEmpty ? "general" : page) })
        case ("hub", let tab): Hub.shared.select(tab == "photos" ? .photos : .calls)
        case ("calls", _): Hub.shared.select(.calls)
        case ("photos", _): Hub.shared.select(.photos)          // side popover
        case ("panel", let k):
            SidePanel.shared.show(k == "clipboard" ? .clipboard : k == "received" ? .received : k == "files" ? .files
                                  : k == "photos" ? .photos : k == "quick" ? .quick : .notifications)
        case ("find", _): FindPhone.shared.open()
        case ("tab", _): Links.sendCurrentTab()
        case ("link", _):   // orbitmac://link?u=https://…  (test: send any link to the phone)
            if let u = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "u" })?.value,
               let target = URL(string: u) { Links.send(target) }
        case ("info", _): PhoneInfoModel.shared.refresh(force: true)
        case ("status", _):
            // Ask the phone for a fresh signal reading first (otherwise it is up to 2 min old).
            PhoneInfoModel.shared.refresh(force: true)
            Task { @MainActor in try? await Task.sleep(nanoseconds: 1_200_000_000); logStatus() }
        case ("test", "notif"):
            Island.shared.notify(app: "WhatsApp", title: "Test notification", text: "From orbitmac://test/notif",
                                 key: "test-notif", canReply: false, pkg: "com.whatsapp")
        case ("test", "otp"):
            Island.shared.textNotification(name: "Test sender", body: "Your code is 123456", key: "test-otp",
                                           canReply: false, code: "123456")
        case ("test", "battery80"): BatteryCare.alert(80)
        case ("test", "usage"): LinkServer.shared.send(["t": "usage_report"])
        case ("timer", let v):
            if v == "stop" { NotchTimer.shared.stop() } else if let m = Int(v) { NotchTimer.shared.start(minutes: m) }
        case ("shelf", _): Island.shared.toggleShelf()
        case ("test", "shelf"):
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("Orbit shelf test.txt")
            try? "Shelf test".write(to: f, atomically: true, encoding: .utf8)
            Shelf.shared.add([f])
            Island.shared.toggleShelf()
        case ("test", "link"):
            Island.shared.textNotification(name: "Test sender", body: "Look at this https://www.apple.com/macbook-air/",
                                           key: "test-link", canReply: true, code: nil, pkg: "com.whatsapp")
        case ("test", "call"):
            // Fake incoming-call card for 8 s (nothing sent to the phone; don't press Answer).
            Island.shared.incomingCall(name: "Test caller", number: "+91 00000 00000")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                Island.shared.callPhoto(Comms.shared.anyPhoto ?? NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: nil)!)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { Island.shared.callEnded() }
        default: Diag.log("url action unknown: \(action)")
        }
    }

    private static func logStatus() {
        let link = LinkServer.shared
        let info = PhoneInfoModel.shared
        var parts = [
            "link=\(link.status == .connected ? (link.viaBluetooth ? "Bluetooth" : "Wi-Fi") : "\(link.status)")",
            "ble=\(BleLink.shared.isConnected)",
            "battery=\(link.battery.map { "\($0)%" } ?? "?")\(link.charging ? "+" : "")",
            "hotspot=\(link.hotspotOn)", "locked=\(link.phoneLocked)",
            "quietNow=\(NotifRules.shared.quietNow)",
            "private=\(PrivateMode.shared.on)", "nowPlaying=\(PhoneNowPlaying.shared.active)",
        ]
        if let s = info.signal { parts.append("signal=\(s)/4\(info.dbm.map { " (\($0) dBm)" } ?? "") \(info.net) data=\(info.data)") }
        if let f = info.free { parts.append("free=\(ByteCountFormatter.string(fromByteCount: f, countStyle: .file))") }
        Diag.log("status: " + parts.joined(separator: " "))
    }
}

/// Battery care: a notch alert when the phone reaches 80% while charging.
@MainActor
enum BatteryCare {
    static var on: Bool {
        get { UserDefaults.standard.object(forKey: "batteryCare80") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "batteryCare80") }
    }

    /// Called on every battery update from the phone.
    static func check(level: Int, was: Int, charging: Bool) {
        guard on, charging, level >= 80, was < 80 else { return }
        alert(level)
    }

    static func alert(_ level: Int) {
        Diag.log("battery care: phone at \(level)% while charging")
        Island.shared.notify(app: "Orbit", title: "Phone at \(level)%",
                             text: "Unplug to look after the battery.", key: "orbit-battery80", canReply: false)
    }
}

/// Signal, mobile data and storage for the notch's hover view. Asked from the phone only on hover
/// (at most every 30 s), so it costs nothing while you aren't looking.
@MainActor
final class PhoneInfoModel: ObservableObject {
    static let shared = PhoneInfoModel()

    @Published private(set) var signal: Int?
    @Published private(set) var net = ""
    @Published private(set) var dbm: Int?
    @Published private(set) var data = false
    @Published private(set) var free: Int64?
    @Published private(set) var total: Int64?
    fileprivate(set) var asked = Date.distantPast
    private var timer: Timer?

    /// The notch always shows signal / 5G / storage: ask the phone every 2 minutes (not while Orbit sleeps),
    /// and right away when the link comes up.
    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in
                let m = PhoneInfoModel.shared
                guard LinkServer.shared.status == .connected, !SleepMode.shared.sleeping else { return }
                if m.signal == nil || Date().timeIntervalSince(m.asked) > 120 { m.refresh(force: true) }
            }
        }
    }

    func refresh(force: Bool = false) {
        guard LinkServer.shared.status == .connected else { return }
        guard force || Date().timeIntervalSince(asked) > 30 else { return }
        asked = Date()
        LinkServer.shared.send(["t": "info_query"])
    }

    /// "phone_info" from the phone.
    func handle(_ m: [String: Any]) {
        let s = (m["signal"] as? NSNumber)?.intValue ?? -1
        signal = s >= 0 ? s : nil
        net = m["net"] as? String ?? ""
        dbm = (m["dbm"] as? NSNumber)?.intValue
        data = m["data"] as? Bool ?? false
        free = (m["free"] as? NSNumber)?.int64Value
        total = (m["total"] as? NSNumber)?.int64Value
    }

    func clear() { signal = nil; net = ""; free = nil; total = nil; asked = .distantPast }

    var freeText: String? {
        guard let free else { return nil }
        let gb = Double(free) / 1_000_000_000
        return gb >= 10 ? "\(Int(gb)) GB" : String(format: "%.1f GB", gb)
    }
}

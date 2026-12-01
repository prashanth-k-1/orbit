import SwiftUI
import AppKit

/// The small panels behind the "›" arrows in the menu: Wi-Fi networks and
/// Bluetooth devices. Everything happens from the Mac; the phone stays in your pocket.
@MainActor
final class PhonePanels: ObservableObject {
    static let shared = PhonePanels()

    struct Network: Identifiable, Hashable {
        var id: String { ssid }
        let ssid: String
        let rssi: Int
        let sec: String
        let saved: Bool
        let connected: Bool
    }
    struct Device: Identifiable, Hashable {
        var id: String { addr }
        let name: String
        let addr: String
        let kind: String
        let connected: Bool
    }

    @Published var detail: String?          // "wifi", "data", "bt"
    @Published var loading = false
    @Published var error: String?
    @Published var networks: [Network] = []
    @Published var devices: [Device] = []
    @Published var connecting: String?

    func open(_ d: String) {
        detail = d
        error = nil
        loading = true
        let t = d == "wifi" ? "wifi_list" : "bt_list"
        LinkServer.shared.send(["t": t])
    }

    func close() { detail = nil; connecting = nil }

    func handle(_ m: [String: Any]) {
        let err = (m["err"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch m["t"] as? String ?? "" {
        case "wifi_list":
            loading = false
            error = err
            networks = (m["networks"] as? [[String: Any]] ?? []).map {
                Network(ssid: $0["ssid"] as? String ?? "", rssi: ($0["rssi"] as? NSNumber)?.intValue ?? -100,
                        sec: $0["sec"] as? String ?? "open", saved: $0["saved"] as? Bool ?? false,
                        connected: $0["connected"] as? Bool ?? false)
            }
            if let c = connecting, networks.contains(where: { $0.ssid == c && $0.connected }) { connecting = nil }
        case "bt_list":
            loading = false
            error = err
            devices = (m["devices"] as? [[String: Any]] ?? []).map {
                Device(name: $0["name"] as? String ?? "", addr: $0["addr"] as? String ?? "",
                       kind: $0["kind"] as? String ?? "other", connected: $0["connected"] as? Bool ?? false)
            }
        case "panel_result":
            if let err { error = err; connecting = nil }
        default:
            break
        }
    }

    // MARK: Actions

    func join(_ n: Network) {
        guard !n.connected else { return }
        var pass = ""
        if n.sec == "wpa2" || n.sec == "wpa3" {
            if let saved = WifiKeys.get(n.ssid) {
                pass = saved
            } else {
                guard let typed = askPassword(n.ssid) else { return }
                pass = typed
                WifiKeys.set(n.ssid, typed)
            }
        } else if n.sec == "other" {
            error = "\(n.ssid) needs a sign-in this panel can't do. Use the phone's Wi-Fi settings."
            return
        }
        connecting = n.ssid
        error = nil
        LinkServer.shared.send(["t": "wifi_connect", "ssid": n.ssid, "sec": n.sec, "pass": pass])
    }

    /// Wrong password remembered: ask again next time.
    func forgetPassword(_ ssid: String) { WifiKeys.set(ssid, nil) }

    private func askPassword(_ ssid: String) -> String? {
        let a = NSAlert()
        a.messageText = "Password for \"\(ssid)\""
        a.informativeText = "Your phone will join this Wi-Fi network."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        a.accessoryView = field
        a.addButton(withTitle: "Join")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }
}

/// Wi-Fi passwords you typed, kept only on this Mac (file readable by you only).
enum WifiKeys {
    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit/wifi-keys.json")
    }
    private static func load() -> [String: String] {
        guard let d = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: d)) ?? [:]
    }
    static func get(_ ssid: String) -> String? { load()[ssid] }
    static func set(_ ssid: String, _ pass: String?) {
        var all = load()
        all[ssid] = pass
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(all) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

// MARK: Views

struct PanelView: View {
    @EnvironmentObject var link: LinkServer
    @ObservedObject var p = PhonePanels.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button { p.close() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer()
                if p.loading { ProgressView().controlSize(.small) }
                else {
                    Button { if let d = p.detail { p.open(d) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            if let e = p.error {
                Text(e).font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(spacing: 2) {
                    switch p.detail ?? "" {
                    case "wifi": wifiRows
                    default: btRows
                    }
                }
            }
            .frame(height: 230)
        }
    }

    private var title: String { p.detail == "wifi" ? "Wi-Fi" : p.detail == "data" ? "Mobile data" : "Bluetooth" }
    @ViewBuilder private var wifiRows: some View {
        if !p.loading && p.networks.isEmpty && p.error == nil {
            hint(link.cc.wifi ? "No networks found" : "Wi-Fi is off on the phone")
        }
        ForEach(p.networks) { n in
            PanelRow(icon: bars(n.rssi), title: n.ssid,
                     subtitle: wifiStatus(n),
                     trailing: n.sec == "open" || n.sec == "owe" ? nil : "lock.fill",
                     selected: n.connected, busy: p.connecting == n.ssid) { p.join(n) }
            .contextMenu {
                if WifiKeys.get(n.ssid) != nil { Button("Forget password on this Mac") { p.forgetPassword(n.ssid) } }
            }
        }
    }

    @ViewBuilder private var btRows: some View {
        if !p.loading && p.devices.isEmpty && p.error == nil {
            hint(link.cc.bt ? "No paired devices" : "Bluetooth is off on the phone")
        }
        ForEach(p.devices) { d in
            PanelRow(icon: btIcon(d.kind), title: d.name, subtitle: d.connected ? "Connected" : "Paired",
                     trailing: nil, selected: d.connected, busy: false) {}
        }
        if !p.devices.isEmpty {
            Text("Android doesn't let other apps connect or disconnect Bluetooth devices.")
                .font(.system(size: 10)).foregroundStyle(.secondary).padding(.top, 6).padding(.horizontal, 6)
        }
    }

    private func wifiStatus(_ n: PhonePanels.Network) -> String? {
        if n.connected { return "Connected" }
        if p.connecting == n.ssid { return "Joining…" }
        return n.saved ? "Saved" : nil
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.vertical, 30)
    }

    private func bars(_ rssi: Int) -> String {
        rssi > -60 ? "wifi" : rssi > -75 ? "wifi.exclamationmark" : "wifi.slash"
    }

    private func btIcon(_ kind: String) -> String {
        switch kind {
        case "audio": return "headphones"
        case "watch": return "applewatch"
        case "computer": return "laptopcomputer"
        case "phone": return "iphone"
        case "input": return "keyboard"
        default: return "dot.radiowaves.left.and.right"
        }
    }
}

private struct PanelRow: View {
    let icon: String
    let title: String
    let subtitle: String?
    let trailing: String?
    let selected: Bool
    let busy: Bool
    let action: () -> Void
    @StateObject private var hover = Flag()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(selected ? Color.orbit : Color.primary.opacity(0.08)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if busy { ProgressView().controlSize(.mini) }
                else if let trailing {
                    Image(systemName: trailing).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(hover.on ? Color.primary.opacity(0.06) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
    }
}


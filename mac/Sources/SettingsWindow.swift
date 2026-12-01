import SwiftUI
import AppKit

/// Orbit Settings: its own window, sidebar on the left (with search), the chosen page on the right.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()

    enum Page: String, CaseIterable, Identifiable {
        case general = "General", controls = "Controls", shortcuts = "Shortcuts", notifications = "Notifications"
        case connection = "Connection", privacy = "Power & Privacy", appearance = "Appearance", advanced = "Advanced"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .controls: return "square.grid.2x2"
            case .shortcuts: return "command"
            case .notifications: return "bell"
            case .connection: return "wifi"
            case .privacy: return "shield"
            case .appearance: return "paintpalette"
            case .advanced: return "plus.forwardslash.minus"
            }
        }
    }

    final class Model: ObservableObject {
        @Published var page: Page = .general
        @Published var search = ""
    }

    let model = Model()
    private var window: NSWindow?

    func show(page: Page? = nil) {
        SidePanel.shared.closeAll()      // a window is opening: the menu steps aside
        if let page { model.page = page; model.search = "" }
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(model: model).environmentObject(LinkServer.shared))
            let w = NSWindow(contentViewController: host)
            w.title = "Orbit Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 780, height: 560))
            w.center()
            w.delegate = self
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// What's being dragged in Settings › Controls / Shortcuts.
@MainActor
final class DragState: ObservableObject {
    static let shared = DragState()
    @Published var id: String?
    @Published var shortcut: UUID?
}

/// One setting row (also used for search).
private struct SItem: Identifiable {
    let id: String
    let page: SettingsWindow.Page
    let section: String
    let title: String
    var keywords = ""
    let view: AnyView
}

struct SettingsView: View {
    @ObservedObject var model: SettingsWindow.Model
    @EnvironmentObject var link: LinkServer
    @ObservedObject private var look = Look.shared
    @ObservedObject private var controls = Controls.shared
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject private var drag = DragState.shared
    @ObservedObject private var apps = PhoneApps.shared
    @ObservedObject private var prefs = PrivacyPrefs.shared
    @ObservedObject private var sleep = SleepMode.shared
    @ObservedObject private var rules = NotifRules.shared
    @ObservedObject private var priv = PrivateMode.shared
    @ObservedObject private var info = PhoneInfoModel.shared
    @StateObject private var care = CareFlag()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            content
        }
        .frame(minWidth: 760, minHeight: 540)
        .tint(Color.orbit)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                OrbitMark().frame(width: 20, height: 20)
                Text("Orbit Settings").font(.system(size: 15, weight: .semibold))
            }
            .padding(.top, 34).padding(.bottom, 10).padding(.horizontal, 6)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search settings…", text: $model.search).textFieldStyle(.plain)
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07)))
            .padding(.bottom, 8)
            ForEach(SettingsWindow.Page.allCases) { p in
                Button { model.page = p; model.search = "" } label: {
                    HStack(spacing: 10) {
                        Image(systemName: p.icon).frame(width: 18)
                        Text(p.rawValue)
                        Spacer()
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .foregroundStyle(model.page == p && model.search.isEmpty ? Color.white : Color.primary)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(model.page == p && model.search.isEmpty ? Color.orbit : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(width: 210)
        .background(Color.primary.opacity(0.03))
    }

    // MARK: Content

    private var content: some View {
        let all = items()
        let q = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = q.isEmpty ? all.filter { $0.page == model.page }
            : all.filter { ($0.title + " " + $0.section + " " + $0.keywords).lowercased().contains(q) }
        let sections = shown.reduce(into: [String]()) { acc, i in
            let key = q.isEmpty ? i.section : "\(i.page.rawValue) › \(i.section)"
            if !acc.contains(key) { acc.append(key) }
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(q.isEmpty ? model.page.rawValue : "Search results")
                    .font(.system(size: 20, weight: .semibold))
                    .padding(.top, 30)
                if shown.isEmpty {
                    Text("Nothing matches “\(model.search)”.").foregroundStyle(.secondary)
                }
                ForEach(sections, id: \.self) { sec in
                    let rows = shown.filter { (q.isEmpty ? $0.section : "\($0.page.rawValue) › \($0.section)") == sec }
                    VStack(alignment: .leading, spacing: 6) {
                        if !sec.isEmpty {
                            Text(sec).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                                .padding(.leading, 4)
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { n, r in
                                r.view.padding(.horizontal, 14).padding(.vertical, 10)
                                if n < rows.count - 1 { Divider().padding(.leading, 14) }
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Rows

    private func toggle(_ title: String, _ sub: String? = nil, _ b: Binding<Bool>) -> AnyView {
        AnyView(HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let sub { Text(sub).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            Spacer()
            Toggle("", isOn: b).toggleStyle(.switch).labelsHidden()
        })
    }

    private func button(_ title: String, _ sub: String? = nil, role: String = "›", _ action: @escaping () -> Void) -> AnyView {
        AnyView(Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13))
                    if let sub { Text(sub).font(.system(size: 11)).foregroundStyle(.secondary) }
                }
                Spacer()
                if role == "›" { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                else { Text(role).foregroundStyle(.secondary) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain))
    }

    private func value(_ title: String, _ v: String) -> AnyView {
        AnyView(HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Text(v).font(.system(size: 13)).foregroundStyle(.secondary)
        })
    }

    private func hourPicker(_ title: String, _ b: Binding<Int>) -> AnyView {
        AnyView(HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Picker("", selection: b) {
                ForEach(0..<24, id: \.self) { Text(NotifRules.hourName($0)).tag($0) }
            }
            .labelsHidden().frame(width: 110)
        })
    }

    private var layoutPicker: AnyView {
        AnyView(HStack(spacing: 18) {
            ForEach([(0, "Compact"), (1, "Balanced")], id: \.0) { id, name in
                Button { look.layout = id } label: {
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.primary.opacity(0.08))
                            .overlay(
                                VStack(spacing: id == 0 ? 3 : id == 1 ? 4 : 5) {
                                    ForEach(0..<3, id: \.self) { _ in
                                        HStack(spacing: id == 0 ? 3 : id == 1 ? 4 : 5) {
                                            ForEach(0..<3, id: \.self) { _ in
                                                RoundedRectangle(cornerRadius: 2)
                                                    .fill(look.layout == id ? Color.orbit.opacity(0.8) : Color.primary.opacity(0.25))
                                                    .frame(width: CGFloat(10 + id * 2), height: CGFloat(8 + id * 2))
                                            }
                                        }
                                    }
                                }
                            )
                            .overlay(RoundedRectangle(cornerRadius: 8)
                                .stroke(look.layout == id ? Color.orbit : Color.clear, lineWidth: 2))
                            .frame(width: 80, height: 60)
                        Text(name).font(.system(size: 11))
                        Image(systemName: look.layout == id ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(look.layout == id ? Color.orbit : .secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer()
        })
    }

    private func controlRow(_ id: String) -> AnyView {
        AnyView(HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).frame(width: 16)
            Image(systemName: controls.icon(id)).frame(width: 22)
            Text(controls.title(id)).font(.system(size: 13))
            Spacer()
            Toggle("", isOn: Binding(get: { !controls.hidden.contains(id) }, set: { _ in controls.toggle(id) }))
                .toggleStyle(.switch).labelsHidden()
        }
        .contentShape(Rectangle())
        .opacity(drag.id == id ? 0.4 : 1)
        .onDrag { drag.id = id; return NSItemProvider(object: id as NSString) }
        .onDrop(of: [.text], isTargeted: nil) { _ in
            if let d = drag.id, d != id { controls.move(d, before: id) }
            drag.id = nil
            return true
        })
    }

    /// Drag handle · number · action icon · action (dropdown) · key combination · remove.
    private func shortcutRow(_ n: Int, _ sc: Shortcut) -> AnyView {
        let a = sc.action
        return AnyView(HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).frame(width: 16)
            Text("\(n + 1)").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                .frame(width: 18)
            ZStack {
                Circle().fill(Color.orbitSurface).frame(width: 26, height: 26)
                if let a, a.kind == "app", let pkg = a.pkg, let img = apps.icons[pkg] {
                    Image(nsImage: img).resizable().frame(width: 18, height: 18).clipShape(RoundedRectangle(cornerRadius: 4))
                } else if a?.icon == "bt.logo" {
                    BluetoothGlyph().stroke(Color.primary, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                        .frame(width: 7, height: 11)
                } else {
                    Image(systemName: a?.icon ?? "questionmark").font(.system(size: 11))
                        .foregroundStyle(a == nil ? Color.secondary : Color.primary)
                }
            }
            Menu {
                ForEach(ShortcutAction.builtIn, id: \.self) { b in
                    Button(b.label) { var s = sc; s.action = b; shortcuts.update(s) }
                }
                Divider()
                Button("None") { var s = sc; s.action = nil; shortcuts.update(s) }
            } label: {
                Text(a?.label ?? "Choose action")
            }
            .frame(width: 190, alignment: .leading)
            Spacer()
            KeyRecorder(shortcut: sc)
            Button { shortcuts.remove(sc.id) } label: { Image(systemName: "minus.circle").foregroundStyle(.secondary) }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove shortcut")
        }
        .contentShape(Rectangle())
        .opacity(drag.shortcut == sc.id ? 0.4 : 1)
        .onDrag { drag.shortcut = sc.id; return NSItemProvider(object: sc.id.uuidString as NSString) }
        .onDrop(of: [.text], isTargeted: nil) { _ in
            if let d = drag.shortcut, d != sc.id { shortcuts.move(d, before: sc.id) }
            drag.shortcut = nil
            return true
        })
    }

    private func items() -> [SItem] {
        var r: [SItem] = []
        func add(_ p: SettingsWindow.Page, _ sec: String, _ title: String, _ kw: String = "", _ v: AnyView) {
            r.append(SItem(id: "\(p.rawValue).\(sec).\(title)", page: p, section: sec, title: title, keywords: kw, view: v))
        }

        // General
        add(.general, "General", "Open Orbit at login", "start launch",
            toggle("Open Orbit at login", "Start Orbit automatically when you log in to the Mac.", $link.openAtLogin))
        add(.general, "General", "Sync clipboard automatically", "copy paste",
            toggle("Sync clipboard automatically", "Text both ways; pictures and files over Wi-Fi.", $link.autoClipboard))
        add(.general, "General", "Copy phone screenshots to Mac", "screenshot",
            toggle("Copy phone screenshots to Mac", nil, $link.phoneScreenshots))
        add(.general, "Status pill", "Show battery", "pill notch percent",
            toggle("Show battery", nil, $look.pillBattery))
        add(.general, "Status pill", "Show signal", "pill notch bars",
            toggle("Show signal", nil, $look.pillNetwork))
        add(.general, "Status pill", "Show network type", "pill notch 5g 4g",
            toggle("Show network type", "5G / 4G.", $look.pillNetType))
        add(.general, "Status pill", "Show internet speed", "pill notch speed download internet",
            toggle("Show internet speed", "The Mac's download speed right now.", $look.pillSpeed))
        add(.general, "Status pill", "Show connection type", "pill notch wifi bluetooth",
            toggle("Show connection type", "Wi-Fi or Bluetooth.", $look.pillConnection))
        add(.general, "Status pill", "Show eyes", "pill notch eyes follow mouse cursor",
            toggle("Show eyes", "They follow the mouse pointer.", $look.pillEyes))
        add(.general, "Dynamic Island", "Dynamic Island notifications", "notch notifications",
            toggle("Show phone notifications in the notch", "Off: only codes, calls and Orbit's own notices.", $look.islandNotifs))
        add(.general, "Dynamic Island", "Keep windows below the notch", "notch windows full screen move accessibility",
            toggle("Keep windows below the notch", "Moves app windows down so the notch never covers them (needs Accessibility). Full-screen apps can't be moved.", $look.keepBelowNotch))
        add(.general, "Menu", "Show phone quick settings", "location focus ring vibrate",
            toggle("Show phone quick settings", "Location, Focus and Ring/Vibrate in the menu.", $look.showQuickSettings))
        add(.general, "Menu", "Default menu layout", "compact balanced size", layoutPicker)

        // Controls
        for id in controls.utilityOrder { add(.controls, "Left column (drag to reorder)", controls.title(id), "control button", controlRow(id)) }
        for id in controls.order { add(.controls, "Grid (drag to reorder)", controls.title(id), "control button", controlRow(id)) }
        add(.controls, "", "Restore Default", "reset order",
            button("Restore Default", role: "Restore") { controls.restoreDefault() })

        // Shortcuts
        for (n, sc) in shortcuts.items.enumerated() {
            add(.shortcuts, "Keyboard shortcuts (drag to reorder · click a key box, then press keys)",
                "Shortcut \(n + 1) \(sc.action?.label ?? "")", "key hotkey", shortcutRow(n, sc))
        }
        add(.shortcuts, "Keyboard shortcuts (drag to reorder · click a key box, then press keys)", "Add shortcut", "new plus",
            AnyView(Button { shortcuts.add() } label: {
                HStack { Spacer(); Image(systemName: "plus"); Text("Add shortcut"); Spacer() }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.orbit)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)))
        add(.shortcuts, "Menu", "Show Shortcuts button in main menu", "button footer keyboard",
            toggle("Show Shortcuts button in main menu", "A keyboard button in the menu's footer lists your shortcuts.", $look.showShortcuts))
        add(.shortcuts, "Menu", "Restore default shortcuts", "reset",
            button("Restore default shortcuts", "⌥1 Notifications · ⌥2 Focus · ⌥3 Ring Phone · ⌥4 empty", role: "Restore") {
                if confirm("Restore default shortcuts?", "Your own shortcuts are replaced.", "Restore") { shortcuts.restoreDefault() }
            })
        add(.shortcuts, "Menu", "Private mode key", "option p",
            value("Private mode", "⌥P (always)"))

        // Notifications
        add(.notifications, "Phone notifications", "Show phone notifications", "sync",
            toggle("Show phone notifications", "In the notch and the Notifications panel.", $link.showNotifications))
        add(.notifications, "Phone notifications", "Notification apps", "mute choose",
            button("Notification apps…", "Choose which apps can show on the Mac.") { NotificationApps.shared.showWindow() })
        add(.notifications, "In the notch", "Show previews", "text hide",
            toggle("Show previews", "Off: only the app and sender, not the message.", $look.notifPreviews))
        add(.notifications, "In the notch", "Notification sound", "sound",
            toggle("Notification sound", "A soft sound when a phone notification arrives.", $look.notifSound))
        add(.notifications, "In the notch", "Quick reply", "reply",
            toggle("Quick reply", "Click a message to answer it.", $look.quickReply))
        add(.notifications, "In the notch", "Fill in codes", "otp code autofill",
            toggle("Fill in codes", "Type one-time codes into the box you're typing in.", $look.autoFillCodes))
        add(.notifications, "Do Not Disturb", "Sync Do Not Disturb", "dnd focus",
            value("Sync Do Not Disturb with the Mac", "Not available"))
        add(.notifications, "Do Not Disturb", "Why", "dnd focus",
            AnyView(Text("macOS doesn't let apps read or change Focus. Use Quiet hours (Power & Privacy) or the phone's Focus button in the menu.")
                .font(.system(size: 11)).foregroundStyle(.secondary)))

        // Connection
        add(.connection, "Phone", "Device", "name phone",
            AnyView(HStack(spacing: 12) {
                PhonePicture(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(link.phoneName ?? "Phone").font(.system(size: 14, weight: .semibold))
                    Text(statusLine).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
            }))
        add(.connection, "Phone", "Connection", "wifi bluetooth link",
            value("Connection", link.status == .connected ? (link.viaBluetooth ? "Bluetooth" : "Wi-Fi") : "Not connected"))
        add(.connection, "Phone", "Bluetooth", "ble",
            value("Bluetooth link", BleLink.shared.isConnected ? "Connected" : "Not connected"))
        if let ip = link.phoneIP { add(.connection, "Phone", "Phone address", "ip", value("Phone address", ip)) }
        if let f = info.freeText {
            let total = info.total.map { " of \(Int(Double($0) / 1_000_000_000)) GB" } ?? ""
            add(.connection, "Phone", "Storage", "space", value("Storage", "\(f) free\(total)"))
        }
        add(.connection, "Preferences", "Wi-Fi preference", "hotspot network",
            value("Wi-Fi", "Used first, whenever the Mac is on the phone's hotspot"))
        add(.connection, "Preferences", "Bluetooth preference", "ble",
            value("Bluetooth", "Always ready; takes over within seconds when Wi-Fi is off"))
        add(.connection, "Preferences", "Auto reconnect", "reconnect",
            value("Auto reconnect", "Always on"))
        add(.connection, "Preferences", "Discovery", "bonjour find",
            value("Discovery", "Bonjour on the hotspot · Bluetooth LE"))
        // Power & Privacy
        add(.privacy, "Privacy", "Private mode", "hide",
            toggle("Private mode (⌥P)", "Hides everything; only codes and calls show. Leaving needs Touch ID.",
                   Binding(get: { priv.on }, set: { $0 ? PrivateMode.shared.enter() : PrivateMode.shared.toggle() })))
        add(.privacy, "Privacy", "Touch ID for calls and photos", "touch id",
            toggle("Touch ID for calls and photos", nil, $prefs.touchID))
        add(.privacy, "Privacy", "Lock phone when Mac locks", "lock",
            toggle("Lock phone when Mac locks", nil, $prefs.lockWithMac))
        add(.privacy, "Privacy", "Lock Mac when I walk away", "walk away",
            toggle("Lock Mac when I walk away with my phone", nil, $prefs.walkAway))
        add(.privacy, "Power", "Sleep Orbit", "battery pause",
            toggle("Sleep Orbit (save battery)", "Pauses extras; checks the phone once a minute.", $sleep.sleeping))
        add(.privacy, "Power", "Battery care", "80 charge",
            toggle("Battery care (alert at 80%)", nil, $care.on))
        add(.privacy, "Quiet hours", "Quiet hours", "night calls codes",
            toggle("Quiet hours", "Only calls and codes show in the notch.", $rules.quiet))
        add(.privacy, "Quiet hours", "From", "start", hourPicker("From", $rules.from))
        add(.privacy, "Quiet hours", "Until", "end", hourPicker("Until", $rules.until))

        // Appearance
        add(.appearance, "Theme", "Appearance", "dark light system mode",
            AnyView(HStack {
                Text("Appearance").font(.system(size: 13))
                Spacer()
                Picker("", selection: $look.theme) {
                    Text("Follow macOS").tag(0)
                    Text("Dark").tag(1)
                    Text("Light").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }))
        add(.appearance, "Theme", "Accent colour", "color blue",
            AnyView(HStack {
                Text("Accent colour").font(.system(size: 13))
                Spacer()
                ForEach(Look.accents, id: \.id) { a in
                    Button { look.accent = a.id } label: {
                        Circle().fill(a.color).frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Color.primary, lineWidth: look.accent == a.id ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 3)
                }
            }))
        add(.appearance, "Menu", "Menu size", "compact balanced layout", layoutPicker)

        // Advanced
        add(.advanced, "Tools", "Notification apps", "mute",
            button("Notification apps…") { NotificationApps.shared.showWindow() })
        add(.advanced, "Tools", "Activity log", "history",
            button("Activity log") { ActivityLog.open() })
        add(.advanced, "Tools", "Diagnostics", "logs debug",
            button("Diagnostics", "Writes a status line to orbit.log and opens the logs folder.") {
                UrlActions.run(URL(string: "orbitmac://status")!)
                let logs = Diag.url.deletingLastPathComponent()
                NSWorkspace.shared.open(logs)
            })
        add(.advanced, "Reset", "Reset preferences", "defaults",
            button("Reset preferences", "Look, menu and quiet hours. Keeps pairing, shortcuts and history.", role: "Reset") {
                if confirm("Reset preferences?", "Orbit's look and menu settings go back to how they started.", "Reset") {
                    Look.shared.reset()
                }
            })
        if link.isPaired {
            add(.advanced, "Reset", "Unpair phone", "remove forget",
                button("Unpair phone…", role: "") {
                    if confirm("Unpair your phone?", "You'll need to scan the QR code again to use Orbit.", "Unpair") { link.unpair() }
                })
        }
        add(.advanced, "About", "About Orbit", "version",
            value("About Orbit", "Mac app \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") · private, no cloud"))
        return r
    }

    private var statusLine: String {
        var parts: [String] = []
        parts.append(link.status == .connected ? "Connected" : "Not connected")
        if let b = link.battery { parts.append("\(b)%\(link.charging ? " charging" : "")") }
        return parts.joined(separator: " · ")
    }
}

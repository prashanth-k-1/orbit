import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Which page the menu shows instead of its home (kept for the › panels' Back).
@MainActor
final class MenuNav: ObservableObject {
    static let shared = MenuNav()
    @Published var page: String?
}

/// The main popover (final spec): header · utility column | control grid · phone quick settings · footer.
/// Fixed width, never scrolls.
struct MenuView: View {
    @EnvironmentObject var link: LinkServer
    @ObservedObject private var look = Look.shared

    var body: some View {
        let s = look.scale
        VStack(alignment: .leading, spacing: 14 * s) {
            if link.pairingQR != nil {
                TitleHeader()
                PairView()
            } else if link.status == .unpaired {
                TitleHeader()
                UnpairedView()
            } else {
                MenuHeader()
                ControlArea()
                if let t = link.transfer { TransferRow(transfer: t) }
                if look.showQuickSettings {
                    Divider().opacity(0.25)
                    QuickSettingsRow()
                }
            }
            Divider().opacity(0.25)
            FooterView()
        }
        .padding(16 * s)
        .frame(width: 330 * s)
        .tint(Color.orbit)
        .background(Color.orbitBG.padding(-40))
        .environment(\.colorScheme, look.theme == 2 ? .light : .dark)
        .onAppear { PhoneInfoModel.shared.refresh() }
    }
}

// MARK: Header

/// Before pairing: just the app's name.
private struct TitleHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            OrbitMark().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("Orbit").font(.system(size: 15, weight: .semibold))
                Text("Your phone on Mac").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }
}

/// Orbit's ring logo.
struct OrbitMark: View {
    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.92)
            .stroke(AngularGradient(colors: [Color.orbit, .white.opacity(0.9), Color.orbit], center: .center),
                    style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(-60))
    }
}

/// A small phone picture (used in Settings and Find).
struct PhonePicture: View {
    var width: CGFloat = 40
    var body: some View {
        RoundedRectangle(cornerRadius: width * 0.2, style: .continuous)
            .fill(Color.orbitSurface)
            .overlay(RoundedRectangle(cornerRadius: width * 0.2, style: .continuous).stroke(Color.white.opacity(0.3), lineWidth: 1.5))
            .overlay(Image(systemName: "iphone").font(.system(size: width * 0.4)).foregroundStyle(Color.orbitSecondary))
            .frame(width: width, height: width * 1.7)
    }
}

/// Name and link on the left; connection state and battery on the right. No picture.
private struct MenuHeader: View {
    @EnvironmentObject var link: LinkServer
    @ObservedObject private var sleep = SleepMode.shared

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "iphone").font(.system(size: 26, weight: .ultraLight))
                .foregroundStyle(Color.orbitText)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(link.phoneName ?? "Phone").font(.system(size: 16, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    Image(systemName: linkSymbol)
                    Text(linkText)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(link.status == .connected ? Color.orbitGreen : Color.orbitSecondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Button {
                    SettingsWindow.shared.show(page: .connection)
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(state.1).frame(width: 6, height: 6)
                        Text(state.0).font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(state.1 == .gray ? Color.orbitSecondary : Color.orbitText)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .overlay(Capsule().stroke(state.1.opacity(0.6), lineWidth: 1))
                }
                .buttonStyle(.plain)
                HStack(spacing: 4) {
                    if let b = link.battery {
                        Image(systemName: BatteryIcon.name(b, link.charging))
                        Text("\(b)%").monospacedDigit()
                    } else {
                        Image(systemName: "battery.0")
                        Text("–")
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.orbitSecondary)
            }
        }
    }

    private var state: (String, Color) {
        if link.status != .connected && !BleLink.shared.isConnected { return ("Disconnected", .gray) }
        if sleep.sleeping { return ("Sleeping", .gray) }
        return ("Connected", Color.orbitGreen)
    }

    private var linkSymbol: String {
        switch link.status {
        case .connected: return link.viaBluetooth ? "dot.radiowaves.left.and.right" : "wifi"
        case .waiting: return BleLink.shared.isConnected ? "dot.radiowaves.left.and.right" : "wifi.slash"
        case .unpaired: return "link"
        }
    }
    private var linkText: String {
        switch link.status {
        case .connected: return link.viaBluetooth ? "Bluetooth" : "Wi-Fi"
        case .waiting: return BleLink.shared.isConnected ? "Bluetooth" : "Not connected"
        case .unpaired: return "Not paired"
        }
    }
}

enum BatteryIcon {
    static func name(_ level: Int, _ charging: Bool) -> String {
        if charging { return "battery.100.bolt" }
        switch level {
        case 88...: return "battery.100"
        case 63..<88: return "battery.75"
        case 38..<63: return "battery.50"
        case 13..<38: return "battery.25"
        default: return "battery.0"
        }
    }
}

// MARK: Pairing

private struct UnpairedView: View {
    @EnvironmentObject var link: LinkServer

    var body: some View {
        VStack(spacing: 10) {
            Text("Link your Android phone to use files, clipboard and notifications across both.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                link.startPairing()
            } label: {
                Label("Pair a phone", systemImage: "qrcode")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct PairView: View {
    @EnvironmentObject var link: LinkServer

    var body: some View {
        VStack(spacing: 12) {
            if let image = link.pairingQR {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 176, height: 176)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color.white))
            }
            Text("Scan with Orbit on your phone")
                .font(.system(size: 13, weight: .semibold))
            Text("Keep both on the same Wi-Fi, or connect this Mac to your phone's hotspot.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Cancel") { link.cancelPairing() }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}


// MARK: Controls

/// Left: four circular icons (Notifications, Send Files, Clipboard, Ring Phone), then a separator.
/// Right: circular buttons with labels in a 3-column grid (order and visibility from Settings › Controls).
private struct ControlArea: View {
    @EnvironmentObject var link: LinkServer
    @ObservedObject private var controls = Controls.shared
    @ObservedObject private var look = Look.shared
    @ObservedObject private var notifs = NotifHistory.shared

    var body: some View {
        let s = look.scale
        let on = link.status == .connected
        let ble = BleLink.shared.isConnected
        let cols = Array(repeating: GridItem(.flexible(), spacing: 6 * s), count: 3)
        HStack(alignment: .top, spacing: 12 * s) {
            if !controls.visibleUtility.isEmpty {
                VStack(spacing: 12 * s) {
                    ForEach(controls.visibleUtility, id: \.self) { id in
                        switch id {
                        case "notifications":
                            CircleButton(icon: "bell", title: "Notifications", size: 40 * s) { SidePanel.shared.toggle(.notifications) }
                                .overlay(alignment: .topTrailing) {
                                    if !notifs.items.isEmpty { Circle().fill(Color.orbit).frame(width: 8, height: 8).offset(x: -1, y: 1) }
                                }
                        case "files":
                            CircleButton(icon: "square.and.arrow.up", title: "Send Files", size: 40 * s,
                                         unavailable: on ? nil : "Files need the phone connected over Wi-Fi or Bluetooth.") { SidePanel.shared.toggle(.files) }
                        case "clipboard":
                            CircleButton(icon: "doc.on.clipboard", title: "Clipboard", size: 40 * s) { SidePanel.shared.toggle(.clipboard) }
                        default:
                            CircleButton(icon: "speaker.wave.2", title: "Ring Phone", size: 40 * s,
                                         unavailable: on || ble ? nil : "The phone isn't connected.") { link.ringPhone() }
                        }
                    }
                }
                .frame(width: 42 * s)
                Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1).padding(.vertical, 2)
            }
            LazyVGrid(columns: cols, spacing: 12 * s) {
                ForEach(controls.visible, id: \.self) { id in control(id, on: on, ble: ble) }
            }
        }
    }

    @ViewBuilder private func control(_ id: String, on: Bool, ble: Bool) -> some View {
        let s = look.scale
        let size = 46 * s
        let offline = "The phone isn't connected."
        switch id {
        case "lock":
            CircleButton(icon: link.phoneLocked ? "lock" : "lock.open", title: link.phoneLocked ? "Locked" : "Lock",
                         active: !link.phoneLocked, size: size, labelled: true,
                         unavailable: !on ? offline : nil) { link.toggleLock() }
        case "calls":
            CircleButton(icon: "phone", title: "Calls", size: size, labelled: true, unavailable: on ? nil : offline) { Hub.shared.select(.calls) }
        case "photos":
            CircleButton(icon: "photo.on.rectangle", title: "Photos", size: size, labelled: true,
                         unavailable: !on ? offline : link.viaBluetooth ? "Photos need Wi-Fi (the hotspot)." : nil) {
                Hub.shared.select(.photos)
            }
        case "find":
            CircleButton(icon: "magnifyingglass", title: "Find", size: size, labelled: true,
                         unavailable: on || ble ? nil : offline) { FindPhone.shared.open() }
        case "ring":
            CircleButton(icon: "speaker.wave.2", title: "Play Sound", size: size, labelled: true,
                         unavailable: on || ble ? nil : offline) { link.ringPhone() }
        default:
            CircleButton(icon: "folder", title: "Received", size: size, labelled: true) { SidePanel.shared.toggle(.received) }
        }
    }
}

func ringerIcon(_ r: String) -> String {
    r == "silent" ? "bell.slash" : r == "vibrate" ? "iphone.radiowaves.left.and.right" : "bell"
}

/// A circular button. Active = accent circle with a white icon; inactive = charcoal.
/// Unavailable = dimmed with a small restricted badge; a click explains why instead of acting.
struct CircleButton: View {
    let icon: String
    let title: String
    var active = false
    var size: CGFloat = 42
    var labelled = false
    var unavailable: String? = nil
    let action: () -> Void
    @StateObject private var hover = Flag()

    var body: some View {
        Button {
            if let why = unavailable {
                Island.shared.notify(app: "Orbit", title: "\(title) isn't available", text: why, key: "orbit-tip", canReply: false)
            } else { action() }
        } label: {
            VStack(spacing: 5) {
                ZStack {
                    Circle().fill(active ? Color.orbit : Color.orbitSurface).frame(width: size, height: size)
                        .overlay(Circle().fill(Color.white.opacity(hover.on && unavailable == nil ? 0.09 : 0)))
                    if icon == "bt.logo" {
                        BluetoothGlyph()
                            .stroke(active ? Color.white : Color.orbitText,
                                    style: StrokeStyle(lineWidth: max(1.4, size * 0.04), lineCap: .round, lineJoin: .round))
                            .frame(width: size * 0.28, height: size * 0.4)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: size * 0.36, weight: .regular))
                            .foregroundStyle(active ? Color.white : Color.orbitText)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if unavailable != nil {
                        Image(systemName: "nosign").font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.orbitSecondary)
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(Color.orbitBG))
                            .offset(x: 2, y: -2)
                    }
                }
                if labelled {
                    Text(title)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(active ? Color.white : Color.orbitText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .opacity(unavailable != nil ? 0.4 : 1)
        }
        .buttonStyle(PressStyle())
        .onHover { hover.on = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.on)
        .animation(.easeOut(duration: 0.18), value: active)
        .accessibilityLabel(title)
    }
}

// MARK: Phone quick settings

/// Location, Focus and Ring/Vibrate (the switches Orbit can do without Developer options);
/// "See all ›" opens the list (plus the Wi-Fi networks / Bluetooth devices pages) in the side popover.
private struct QuickSettingsRow: View {
    @EnvironmentObject var link: LinkServer
    @ObservedObject private var look = Look.shared

    var body: some View {
        let s = look.scale
        let c = link.cc
        let why: String? = link.status != .connected ? "The phone isn't connected."
            : !c.known ? "Waiting for the phone's settings." : nil
        VStack(alignment: .leading, spacing: 10 * s) {
            HStack {
                Text("Phone quick settings").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.orbitSecondary)
                Spacer()
                Button { SidePanel.shared.toggle(.quick) } label: {
                    HStack(spacing: 3) { Text("See all"); Image(systemName: "chevron.right") }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.orbitSecondary)
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8 * s) {
                QuickPill(icon: "location.fill", title: "Location", active: c.loc, unavailable: why) { link.ccSet("loc", on: !c.loc) }
                QuickPill(icon: "moon.fill", title: "Focus", active: c.dnd, unavailable: why) { link.ccSet("dnd", on: !c.dnd) }
                QuickPill(icon: c.ringer == "vibrate" ? "iphone.radiowaves.left.and.right" : "bell.fill",
                          title: c.ringer == "vibrate" ? "Vibrate" : "Ring", active: c.ringer == "vibrate", unavailable: why) {
                    link.ccSet("ringer", mode: c.ringer == "vibrate" ? "normal" : "vibrate")
                }
            }
        }
    }
}

@MainActor
func confirm(_ title: String, _ text: String, _ button: String) -> Bool {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    a.addButton(withTitle: button)
    a.addButton(withTitle: "Cancel")
    return a.runModal() == .alertFirstButtonReturn
}

private struct TransferRow: View {
    let transfer: Transfer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: transfer.incoming ? "arrow.down.circle" : "arrow.up.circle")
                Text(transfer.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(Int(transfer.progress * 100))%").monospacedDigit()
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            ProgressView(value: transfer.progress)
                .progressViewStyle(.linear)
        }
    }
}


// MARK: Footer: Settings · (Shortcuts) · Power

private struct FooterView: View {
    @ObservedObject private var look = Look.shared
    @EnvironmentObject var link: LinkServer

    var body: some View {
        HStack(spacing: 0) {
            Button { SettingsWindow.shared.show() } label: {
                HStack(spacing: 6) { Image(systemName: "gearshape"); Text("Settings") }
            }
            .buttonStyle(.plain)
            Spacer()
            if look.showShortcuts {
                ShortcutsMenuButton()
                Spacer()
            }
            Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 16).padding(.trailing, 14)
            if link.status != .unpaired {
                Button {
                    if confirm("Unpair your phone?", "You'll need to scan the QR code again to use Orbit.", "Unpair") { link.unpair() }
                } label: { Image(systemName: "iphone.slash") }
                .buttonStyle(.plain)
                .accessibilityLabel("Unpair phone")
                .padding(.trailing, 14)
            }
            Button {
                if confirm("Quit Orbit?", "Your phone stays paired. Orbit stops until you open it again.", "Quit") {
                    NSApp.terminate(nil)
                }
            } label: { Image(systemName: "power") }
            .buttonStyle(.plain)
            .accessibilityLabel("Quit")
        }
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(Color.orbitText.opacity(0.85))
        .frame(height: 20)
    }
}

final class Flag: ObservableObject { @Published var on = false }

/// Menu toggle for BatteryCare (saved in UserDefaults).
@MainActor
final class CareFlag: ObservableObject {
    @Published var on: Bool = BatteryCare.on { didSet { BatteryCare.on = on } }
}

@MainActor
final class PrivacyPrefs: ObservableObject {
    static let shared = PrivacyPrefs()
    @Published var touchID: Bool = Auth.required { didSet { Auth.required = touchID } }
    @Published var lockWithMac: Bool = LockWatcher.shared.enabled { didSet { LockWatcher.shared.enabled = lockWithMac } }
    @Published var walkAway: Bool = WalkAway.shared.enabled { didSet { WalkAway.shared.enabled = walkAway } }
}


/// A quick-setting button: icon + name in a rounded box, blue when on. Three share the row equally.
struct QuickPill: View {
    let icon: String
    let title: String
    var active = false
    var unavailable: String? = nil
    let action: () -> Void
    @ObservedObject private var look = Look.shared
    @StateObject private var hover = Flag()

    var body: some View {
        let s = look.scale
        Button {
            if let why = unavailable {
                Island.shared.notify(app: "Orbit", title: "\(title) isn't available", text: why, key: "orbit-tip", canReply: false)
            } else { action() }
        } label: {
            HStack(spacing: 6 * s) {
                Image(systemName: icon).font(.system(size: 12 * s, weight: .medium)).frame(width: 16 * s)
                Text(title).font(.system(size: 11.5 * s, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(active ? Color.white : Color.orbitText)
            .frame(maxWidth: .infinity)
            .frame(height: 34 * s)
            .background(RoundedRectangle(cornerRadius: 10 * s, style: .continuous)
                .fill(active ? Color.orbit : Color.orbitSurface)
                .overlay(RoundedRectangle(cornerRadius: 10 * s, style: .continuous).fill(Color.white.opacity(hover.on && unavailable == nil ? 0.07 : 0))))
            .opacity(unavailable == nil ? 1 : 0.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { hover.on = $0 }
    }
}

/// Buttons dip slightly while pressed and spring back (the only "custom" motion in the menu).
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

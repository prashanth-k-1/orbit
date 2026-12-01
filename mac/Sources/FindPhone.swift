import SwiftUI
import AppKit
import MapKit

/// Find my phone: a small window with the phone's place on a map, and Ring.
@MainActor
final class FindPhone: ObservableObject {
    static let shared = FindPhone()

    struct Spot: Identifiable { let id = UUID(); let coordinate: CLLocationCoordinate2D }

    @Published var region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 20.6, longitude: 78.9),
                                               span: MKCoordinateSpan(latitudeDelta: 20, longitudeDelta: 20))
    @Published var spot: Spot?
    @Published var accuracy: Double = 0
    @Published var fixTime: Date?
    @Published var error: String?
    @Published var locationOff = false
    @Published var loading = false
    private var window: NSWindow?

    func open() {
        SidePanel.shared.closeAll()      // a window is opening: the menu steps aside
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Find My Phone"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 560, height: 400)
            w.contentView = NSHostingView(rootView: FindPhoneView().environmentObject(self))
            w.center()
            w.setFrameAutosaveName("OrbitFindPhone2")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        refresh()
    }

    func refresh() {
        error = nil
        locationOff = false
        guard LinkServer.shared.status == .connected else {
            error = BleLink.shared.isConnected
                ? "Only a basic Bluetooth connection right now: you can ring the phone, but not see where it is."
                : "Your phone isn't connected to the Mac."
            return
        }
        loading = true
        LinkServer.shared.send(["t": "locate"])
    }

    func ring() { LinkServer.shared.ringPhone() }

    func turnLocationOn() {
        LinkServer.shared.ccSet("loc", on: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { FindPhone.shared.refresh() }
    }

    func handle(_ m: [String: Any]) {
        loading = false
        if let err = m["err"] as? String {
            error = err
            locationOff = m["off"] as? Bool ?? false
            return
        }
        guard let lat = (m["lat"] as? NSNumber)?.doubleValue, let lon = (m["lon"] as? NSNumber)?.doubleValue else { return }
        let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        accuracy = (m["acc"] as? NSNumber)?.doubleValue ?? 0
        fixTime = ((m["time"] as? NSNumber)?.doubleValue).map { Date(timeIntervalSince1970: $0 / 1000) }
        spot = Spot(coordinate: c)
        let span = max(0.004, min(0.2, accuracy / 40_000))
        region = MKCoordinateRegion(center: c, span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span))
    }

    func openInMaps() {
        guard let c = spot?.coordinate,
              let url = URL(string: "http://maps.apple.com/?daddr=\(c.latitude),\(c.longitude)&dirflg=w") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Header (pin · Find My Phone · device · online) · map · card (last location, time, battery)
/// · actions Play sound, Lock, Refresh, Open directions, More.
struct FindPhoneView: View {
    @EnvironmentObject var f: FindPhone
    @ObservedObject private var link = LinkServer.shared

    var body: some View {
        VStack(spacing: 0) {
            WindowHeader(icon: "mappin.and.ellipse", title: "Find My Phone") {
                HStack(spacing: 6) {
                    Text(link.phoneName ?? "Phone").font(.system(size: 12, weight: .medium))
                    Circle().fill(online ? Color.orbitGreen : Color.gray).frame(width: 7, height: 7)
                    Text(online ? "Online" : "Offline").font(.system(size: 12)).foregroundStyle(Color.orbitSecondary)
                }
            }
            ZStack(alignment: .bottom) {
                Map(coordinateRegion: $f.region, annotationItems: f.spot.map { [$0] } ?? []) { s in
                    MapAnnotation(coordinate: s.coordinate) {
                        ZStack {
                            Circle().fill(Color.orbit.opacity(0.2)).frame(width: 44, height: 44)
                            Circle().fill(Color.orbit).frame(width: 16, height: 16)
                                .overlay(Circle().stroke(Color.white, lineWidth: 3))
                        }
                    }
                }
                .overlay {
                    if f.loading && f.spot == nil {
                        VStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Finding your phone…").font(.system(size: 12))
                        }
                        .padding(14).background(RoundedRectangle(cornerRadius: 12).fill(Color.orbitBG.opacity(0.9)))
                    }
                }
                card.padding(14)
            }
        }
        .background(Color.orbitBG)
        .ignoresSafeArea()
        .tint(Color.orbit)
        .environment(\.colorScheme, .dark)
    }

    private var online: Bool { link.status == .connected || BleLink.shared.isConnected }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Last location").font(.system(size: 11, weight: .medium)).foregroundStyle(Color.orbitSecondary)
                    if let e = f.error {
                        Text(e).font(.system(size: 12)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if let c = f.spot?.coordinate {
                        Text(String(format: "%.5f, %.5f", c.latitude, c.longitude)).font(.system(size: 13, weight: .semibold))
                            .textSelection(.enabled)
                        Text("Within about \(Int(f.accuracy)) m").font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                    } else {
                        Text("Not known yet").font(.system(size: 13, weight: .semibold))
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    if let t = f.fixTime {
                        Text(t.formatted(.relative(presentation: .named))).font(.system(size: 12, weight: .medium))
                        Text(t.formatted(date: .omitted, time: .shortened)).font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: BatteryIcon.name(link.battery ?? 0, link.charging))
                        Text(link.battery.map { "\($0)%" } ?? "–").monospacedDigit()
                    }
                    .font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                }
            }
            HStack(spacing: 0) {
                action("speaker.wave.2", "Play Sound", enabled: online) { f.ring() }
                action("lock", "Lock", enabled: link.status == .connected) { link.lockPhone(reason: "Find") }
                action("arrow.clockwise", f.loading ? "Finding…" : "Refresh", enabled: !f.loading) { f.refresh() }
                action("arrow.triangle.turn.up.right.diamond", "Directions", enabled: f.spot != nil) { f.openInMaps() }
                Menu {
                    Button("Stop sound") { LinkServer.shared.send(["t": "ring_stop"]) }
                    if f.locationOff { Button("Turn on location") { f.turnLocationOn() } }
                    if let c = f.spot?.coordinate {
                        Button("Copy coordinates") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(String(format: "%.6f, %.6f", c.latitude, c.longitude), forType: .string)
                        }
                    }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "ellipsis").font(.system(size: 15)).frame(width: 38, height: 38)
                            .background(Circle().fill(Color.orbitSurface))
                        Text("More").font(.system(size: 10.5, weight: .medium))
                    }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(Color.orbitText)
        }
        .padding(14)
        .frame(maxWidth: 460)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.orbitBG.opacity(0.96)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.1)))
    }

    private func action(_ icon: String, _ title: String, enabled: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 15)).frame(width: 38, height: 38)
                    .background(Circle().fill(Color.orbitSurface))
                Text(title).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}

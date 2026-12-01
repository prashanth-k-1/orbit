import SwiftUI
import AppKit
import EventKit
import CoreAudio
import UniformTypeIdentifiers

// Notch extras (Nov 17): file shelf, timer, next calendar event, headphones battery.
// The shelf and the timer show as small black chips next to the resting pill (NotchSide).

// MARK: - File shelf

/// Files kept at the notch ("Keep here"): drag them out again anywhere. Kept across restarts of Orbit
/// (as file paths; the files themselves stay where they are).
@MainActor
final class Shelf: ObservableObject {
    static let shared = Shelf()
    @Published private(set) var files: [URL] = []

    private init() {
        files = (UserDefaults.standard.stringArray(forKey: "shelfFiles") ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func add(_ urls: [URL]) {
        for u in urls where !files.contains(u) { files.append(u) }
        save()
        Diag.log("shelf: kept \(urls.count) file(s), \(files.count) on the shelf")
    }

    func remove(_ u: URL) {
        files.removeAll { $0 == u }
        save()
        if files.isEmpty { Island.shared.closeShelf() }
    }

    func clear() {
        files.removeAll()
        save()
        Island.shared.closeShelf()
    }

    func sendAllToPhone() {
        guard !files.isEmpty else { return }
        LinkServer.shared.sendFiles(files)
        Island.shared.closeShelf()
    }

    private func save() {
        UserDefaults.standard.set(files.map(\.path), forKey: "shelfFiles")
        NotchSide.shared.layout()
    }
}

/// "Send to phone" / "Keep here", shown in the notch while files are dragged over it.
struct DropZones: View {
    @ObservedObject private var link = LinkServer.shared
    @ObservedObject private var island = Island.shared
    @StateObject private var overPhone = Flag()
    @StateObject private var overShelf = Flag()

    var body: some View {
        let connected = link.status == .connected
        HStack(spacing: 10) {
            zone(icon: "iphone.and.arrow.forward", title: connected ? "Send to phone" : "Phone not connected",
                 lit: overPhone.on || island.dropHover == 1, enabled: connected, flag: overPhone) { urls in
                Island.shared.dropped(urls, toPhone: true)
            }
            zone(icon: "tray.and.arrow.down", title: "Keep here", lit: overShelf.on || island.dropHover == 2, enabled: true, flag: overShelf) { urls in
                Island.shared.dropped(urls, toPhone: false)
            }
        }
        .frame(height: 78)
    }

    private func zone(icon: String, title: String, lit: Bool, enabled: Bool, flag: Flag,
                      _ drop: @escaping @MainActor ([URL]) -> Void) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 20, weight: .medium))
            Text(title).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(.white.opacity(enabled ? 1 : 0.35))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(lit && enabled ? Color.orbit.opacity(0.85) : Color.white.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.white.opacity(lit ? 0 : 0.18), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { flag.on }, set: { flag.on = $0 })) { providers in
            guard enabled else { return false }
            loadURLs(providers, drop)
            return true
        }
    }
}

/// The shelf's files, opened from the shelf chip next to the notch. Drag any file out.
struct ShelfView: View {
    @ObservedObject private var shelf = Shelf.shared
    @ObservedObject private var link = LinkServer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "tray.full").font(.system(size: 12, weight: .semibold))
                Text("Shelf").font(.system(size: 13, weight: .semibold))
                Text("\(shelf.files.count)").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                Spacer()
                if link.status == .connected {
                    small("iphone.and.arrow.forward") { shelf.sendAllToPhone() }
                }
                small("trash") { shelf.clear() }
                small("xmark") { Island.shared.closeShelf() }
            }
            .foregroundStyle(.white)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(shelf.files, id: \.self) { url in
                        ShelfTile(url: url)
                    }
                }
            }
        }
    }

    private func small(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
                .frame(width: 24, height: 24).background(Circle().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}

private struct ShelfTile: View {
    let url: URL
    @StateObject private var hover = Flag()

    var body: some View {
        VStack(spacing: 4) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 40, height: 40)
            Text(url.lastPathComponent).font(.system(size: 10)).foregroundStyle(.white.opacity(0.8))
                .lineLimit(1).truncationMode(.middle).frame(width: 64)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(hover.on ? 0.12 : 0)))
        .overlay(alignment: .topTrailing) {
            if hover.on {
                Button { Shelf.shared.remove(url) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .onHover { hover.on = $0 }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
    }
}

// MARK: - Timer

@MainActor
final class NotchTimer: ObservableObject {
    static let shared = NotchTimer()
    @Published private(set) var end: Date?
    @Published private(set) var now = Date()
    private var minutes = 0
    private var tick: Timer?

    var running: Bool { end != nil }
    var text: String {
        guard let end else { return "" }
        let s = max(0, Int(end.timeIntervalSince(now).rounded(.up)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    func start(minutes m: Int) {
        guard m > 0 else { return }
        minutes = m
        end = Date().addingTimeInterval(TimeInterval(m * 60))
        now = Date()
        tick?.invalidate()
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in NotchTimer.shared.step() }
        }
        Diag.log("timer: \(m) min")
        NotchSide.shared.layout()
    }

    func add(minutes m: Int) {
        guard let e = end else { start(minutes: m); return }
        end = e.addingTimeInterval(TimeInterval(m * 60))
        minutes += m
    }

    func stop() {
        tick?.invalidate(); tick = nil
        end = nil
        NotchSide.shared.layout()
    }

    private func step() {
        now = Date()
        guard let end, now >= end else { return }
        stop()
        NSSound(named: "Glass")?.play()
        Island.shared.notice(title: "Timer done", text: "\(minutes) min", symbol: "timer", key: "orbit-timer")
        Diag.log("timer: done")
    }
}

// MARK: - Side chips next to the pill

/// Small black chips hanging beside the resting pill: timer (left), shelf (right).
/// Hidden while the notch is grown (it would overlap them).
@MainActor
final class NotchSide {
    static let shared = NotchSide()
    private var left: NSPanel?
    private var right: NSPanel?
    private var hiddenByIsland = false

    func layout(hidden: Bool? = nil) {
        if let hidden { hiddenByIsland = hidden }
        guard let rest = Island.shared.restingRect else { return }
        let showTimer = NotchTimer.shared.running && !hiddenByIsland
        let showShelf = !Shelf.shared.files.isEmpty && !hiddenByIsland
        place(&left, show: showTimer, width: 66, x: rest.minX - 66 - 6, rest: rest) { AnyView(TimerChip()) }
        place(&right, show: showShelf, width: 50, x: rest.maxX + 6, rest: rest) { AnyView(ShelfChip()) }
    }

    private func place(_ panel: inout NSPanel?, show: Bool, width: CGFloat, x: CGFloat, rest: NSRect,
                       _ make: () -> AnyView) {
        guard show else { panel?.orderOut(nil); return }
        if panel == nil {
            let p = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = NSHostingView(rootView: make().environment(\.colorScheme, .dark))
            NotchSpace.shared.adopt(p, quiet: true)
            panel = p
        }
        panel?.setFrame(NSRect(x: x, y: rest.minY, width: width, height: rest.height), display: true)
        panel?.orderFrontRegardless()
    }
}

private struct TimerChip: View {
    @ObservedObject private var timer = NotchTimer.shared
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "timer").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.orange)
            Text(timer.text).font(.system(size: 11, weight: .semibold)).monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NotchShape(radius: 10).fill(Color.black))
        .contentShape(Rectangle())
        .contextMenu {
            Button("Add 1 minute") { timer.add(minutes: 1) }
            Button("Add 5 minutes") { timer.add(minutes: 5) }
            Button("Stop timer") { timer.stop() }
        }
        .onTapGesture { timer.add(minutes: 1) }
    }
}

private struct ShelfChip: View {
    @ObservedObject private var shelf = Shelf.shared
    @StateObject private var drop = Flag()
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "tray.full.fill").font(.system(size: 10, weight: .semibold))
            Text("\(shelf.files.count)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NotchShape(radius: 10).fill(drop.on ? Color.orbit : Color.black))
        .contentShape(Rectangle())
        .onTapGesture { Island.shared.toggleShelf() }
        // Drop straight onto the chip = keep on the shelf.
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { drop.on }, set: { drop.on = $0 })) { providers in
            loadURLs(providers) { Shelf.shared.add($0) }
            return true
        }
    }
}

// MARK: - Next calendar event

/// 10 minutes before an event in the Mac's Calendar, the notch says what's next. Off until turned on
/// (asks for calendar access once). Checks once a minute.
@MainActor
final class CalendarWatch {
    static let shared = CalendarWatch()
    private let store = EKEventStore()
    private var timer: Timer?
    private var shown = Set<String>()

    var enabled: Bool { UserDefaults.standard.bool(forKey: "calendarAlerts") }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "calendarAlerts")
        on ? start() : stop()
    }

    func start() {
        guard enabled else { return }
        let begin: (Bool) -> Void = { ok in
            Task { @MainActor in
                let me = CalendarWatch.shared
                guard ok else {
                    Diag.log("calendar: access not allowed")
                    Island.shared.notice(title: "Calendar", text: "Allow Orbit in System Settings › Privacy & Security › Calendars.",
                                         symbol: "calendar", key: "orbit-calendar")
                    return
                }
                Diag.log("calendar: watching for the next event")
                me.timer?.invalidate()
                me.timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                    Task { @MainActor in CalendarWatch.shared.check() }
                }
                me.check()
            }
        }
        if #available(macOS 14.0, *) {
            store.requestFullAccessToEvents { ok, _ in begin(ok) }
        } else {
            store.requestAccess(to: .event) { ok, _ in begin(ok) }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func check() {
        guard enabled, !SleepMode.shared.sleeping else { return }
        let now = Date()
        let pred = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(10 * 60), calendars: nil)
        for e in store.events(matching: pred) where !e.isAllDay && e.startDate > now {
            let id = (e.eventIdentifier ?? e.title ?? "") + "\(e.startDate.timeIntervalSince1970)"
            guard !shown.contains(id) else { continue }
            shown.insert(id)
            let mins = max(1, Int(e.startDate.timeIntervalSince(now) / 60 + 0.5))
            let f = DateFormatter(); f.timeStyle = .short
            var text = "In \(mins) min · \(f.string(from: e.startDate))"
            if let loc = e.location, !loc.isEmpty { text += " · \(loc)" }
            let title = PrivateMode.shared.on ? "Event soon" : (e.title ?? "Event")
            Island.shared.notice(title: title, text: PrivateMode.shared.on ? "" : text, symbol: "calendar", key: "orbit-cal-\(id)")
        }
    }
}

// MARK: - Headphones battery

/// When Bluetooth headphones become the Mac's sound output, the notch shows their battery
/// (as far as macOS knows it: AirPods and many others report it, some don't).
@MainActor
final class Headphones {
    static let shared = Headphones()
    private var lastName = ""

    func start() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { _, _ in
            Task { @MainActor in Headphones.shared.outputChanged() }
        }
    }

    private func outputChanged() {
        guard let (id, name) = Headphones.defaultOutput() else { return }
        let bt = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(Headphones.transport(id))
        guard bt, name != lastName else { if !bt { lastName = "" }; return }
        lastName = name
        Task.detached {
            let battery = Headphones.battery(for: name)
            await MainActor.run {
                Diag.log("headphones: \(name) connected, battery \(battery.isEmpty ? "unknown" : battery)")
                Island.shared.notice(title: name, text: battery.isEmpty ? "Connected" : battery,
                                     symbol: "headphones", key: "orbit-headphones")
            }
        }
    }

    nonisolated static func defaultOutput() -> (AudioObjectID, String)? {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioObjectPropertyName
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let n = name?.takeRetainedValue() else { return nil }
        return (id, n as String)
    }

    nonisolated static func transport(_ id: AudioObjectID) -> UInt32 {
        var t = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &t)
        return t
    }

    /// "L 80% · R 75% · Case 60%" or "80%" from System Information; empty when macOS doesn't know.
    nonisolated static func battery(for name: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPBluetoothDataType", "-json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["SPBluetoothDataType"] as? [[String: Any]] else { return "" }
        for c in list {
            for dev in c["device_connected"] as? [[String: Any]] ?? [] {
                guard let info = dev[name] as? [String: Any] ?? dev.first(where: { name.contains($0.key) || $0.key.contains(name) })?.value as? [String: Any]
                else { continue }
                var parts: [String] = []
                for (k, label) in [("device_batteryLevelLeft", "L"), ("device_batteryLevelRight", "R"),
                                   ("device_batteryLevelCase", "Case"), ("device_batteryLevelMain", "")] {
                    if let v = info[k] as? String { parts.append(label.isEmpty ? v : "\(label) \(v)") }
                }
                return parts.joined(separator: " · ")
            }
        }
        return ""
    }
}


// MARK: - Phone as Mac remote

/// The phone's "Mac remote" screen sends moves, clicks, keys and media buttons; the Window Helper does them.
@MainActor
enum MacRemote {
    private static var lastLog = Date.distantPast
    static func handle(_ m: [String: Any]) {
        guard !PrivateMode.shared.on else { return }
        let k = m["k"] as? String ?? ""
        if Date().timeIntervalSince(lastLog) > 120 { lastLog = Date(); Diag.log("mac remote: in use from the phone (\(k))") }
        var args = m
        args.removeValue(forKey: "t"); args.removeValue(forKey: "k")
        switch k {
        case "move", "click", "scroll", "key", "type", "media": InputHelper.shared.send(k, args)
        case "lock":
            // Same as Ctrl-Cmd-Q.
            InputHelper.shared.send("key", ["key": "q", "mods": "cmd ctrl"])
        default: break
        }
    }
}


// MARK: - Catching drops

/// The pill lives in its own always-on window-server space (NotchSpace), and macOS skips windows there when
/// it decides where a drop goes: files dragged onto the notch slid back. So an invisible normal window sits
/// permanently right under the resting pill (clicks still hit the pill, which is above it) and takes drags.
/// When files arrive it grows to the size of the open notch: left half = Send to phone, right half = Keep here.
/// Its colour must not be fully clear (alpha rounds to 0 below ~1/255 and macOS then lets drops pass through).
@MainActor
final class DropCatcher {
    static let shared = DropCatcher()
    private var window: NSWindow?

    /// Resting: exactly under the pill (so it never blocks clicks on windows below the notch).
    private var restRect: NSRect? {
        guard let r = Island.shared.restingRect else { return nil }
        return r
    }

    func start() {
        guard window == nil, let r = restRect else { return }
        let w = NSPanel(contentRect: r, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Must be BELOW macOS's drag-image layer (500): drop targets above it are skipped (tested Nov 17:
        // at 998 drops fell through to the desktop, at 101 they arrive). The pill (999) stays on top for clicks.
        w.level = .popUpMenu
        w.isOpaque = false
        w.backgroundColor = NSColor.black.withAlphaComponent(0.02)
        w.hasShadow = false
        w.hidesOnDeactivate = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.contentView = CatcherView(frame: NSRect(origin: .zero, size: r.size))
        window = w
        w.orderFrontRegardless()
    }

    /// Grow over the whole open notch while files are dragged here.
    func showNow() {
        guard let r = Island.shared.grownRect else { return }
        window?.setFrame(r, display: false)
        window?.contentView?.frame = NSRect(origin: .zero, size: r.size)
        window?.orderFrontRegardless()
    }

    /// Back to just under the resting pill.
    func hide() {
        guard let r = restRect else { return }
        window?.setFrame(r, display: false)
        window?.contentView?.frame = NSRect(origin: .zero, size: r.size)
    }
}

private final class CatcherView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .URL])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func zone(_ info: NSDraggingInfo) -> Int {
        convert(info.draggingLocation, from: nil).x < bounds.midX ? 1 : 2
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        if PrivateMode.shared.on { return [] }
        Diag.log("notch: files dragged to the notch")
        if !Island.shared.dropping { Island.shared.dragEntered() }
        return draggingUpdated(info)
    }

    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        guard Island.shared.dropping else { return [] }
        let z = zone(info)
        if Island.shared.dropHover != z { Island.shared.dropHover = z }
        if z == 1 && LinkServer.shared.status != .connected { return [] }
        return .copy
    }

    override func draggingExited(_ info: NSDraggingInfo?) {
        Island.shared.dropHover = 0
    }

    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let toPhone = zone(info) == 1
        if urls.isEmpty {
            // A web link (dragged from the address bar or a page): send it to the phone to open there.
            let web = (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? [])
                .first { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
            guard let web else { return false }
            Island.shared.droppedLink()
            Links.send(web)
            return true
        }
        guard !urls.isEmpty, !(toPhone && LinkServer.shared.status != .connected) else { return false }
        Diag.log("notch: \(urls.count) file(s) dropped → \(toPhone ? "phone" : "shelf")")
        Island.shared.dropped(urls, toPhone: toPhone)
        return true
    }
}

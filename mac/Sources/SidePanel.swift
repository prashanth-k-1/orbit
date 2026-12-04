import SwiftUI
import AppKit

// MARK: Clipboard history

/// Everything copied on the Mac or the phone (text), kept on this Mac only, removed after a while.
@MainActor
final class ClipHistory: ObservableObject {
    static let shared = ClipHistory()

    struct Item: Identifiable, Codable, Hashable {
        var id = UUID()
        let text: String
        let date: Date
        let fromPhone: Bool
        /// Screenshot / image: file name inside the clips folder.
        var image: String? = nil
        /// Pinned items stay at the top and are never removed automatically.
        var pinned: Bool? = nil
        var isPinned: Bool { pinned == true }
    }

    /// Pinned first, then newest.
    var sorted: [Item] { items.filter(\.isPinned) + items.filter { !$0.isPinned } }

    func togglePin(_ item: Item) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].pinned = item.isPinned ? nil : true
        save()
    }

    var clipsFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit/clips", isDirectory: true)
    }

    func imageURL(_ item: Item) -> URL? { item.image.map { clipsFolder.appendingPathComponent($0) } }

    /// An image copied on the phone: a copy is kept in the history.
    func addImage(copyingFrom file: URL, fromPhone: Bool) {
        let fm = FileManager.default
        try? fm.createDirectory(at: clipsFolder, withIntermediateDirectories: true)
        let name = UUID().uuidString + "." + (file.pathExtension.isEmpty ? "png" : file.pathExtension)
        guard (try? fm.copyItem(at: file, to: clipsFolder.appendingPathComponent(name))) != nil else { return }
        items.insert(Item(text: "Image", date: Date(), fromPhone: fromPhone, image: name), at: 0)
        prune()
        save()
    }

    /// A phone screenshot: kept here (not in Received) and put on the Mac's clipboard.
    func addImage(movingFrom file: URL, fromPhone: Bool) {
        let fm = FileManager.default
        try? fm.createDirectory(at: clipsFolder, withIntermediateDirectories: true)
        let name = UUID().uuidString + "." + (file.pathExtension.isEmpty ? "png" : file.pathExtension)
        let dest = clipsFolder.appendingPathComponent(name)
        do { try fm.moveItem(at: file, to: dest) } catch { return }
        let item = Item(text: "Screenshot", date: Date(), fromPhone: fromPhone, image: name)
        items.insert(item, at: 0)
        copy(item)
        prune()
        save()
    }

    @Published private(set) var items: [Item] = []
    /// Days to keep (1, 7, 30; 0 = keep forever).
    @Published var keepDays: Int = UserDefaults.standard.object(forKey: "clipKeepDays") as? Int ?? 7 {
        didSet { UserDefaults.standard.set(keepDays, forKey: "clipKeepDays"); prune(); save() }
    }

    private var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit/clipboard-history.json")
    }

    init() {
        if let d = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Item].self, from: d) { items = saved }
        // One-time codes don't belong in the history (older versions kept them): drop bare 4–8 digit entries.
        let before = items.count
        items.removeAll { $0.image == nil && !$0.isPinned && Self.looksLikeCode($0.text) }
        prune()
        if items.count != before { save() }
    }

    /// Codes Orbit itself just copied (from a text or notification): never stored in the history.
    private var secrets: [String: Date] = [:]
    func secret(_ code: String) { secrets[code] = Date() }
    static func looksLikeCode(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return (4...8).contains(s.count) && s.allSatisfy(\.isNumber)
    }

    func add(_ text: String, fromPhone: Bool) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        secrets = secrets.filter { Date().timeIntervalSince($0.value) < 120 }
        if secrets[t] != nil { return }
        items.removeAll { $0.image == nil && $0.text == text && !$0.isPinned }
        items.insert(Item(text: String(text.prefix(20_000)), date: Date(), fromPhone: fromPhone), at: 0)
        if items.count > 300 { items.suffix(items.count - 300).forEach(deleteImage); items.removeLast(items.count - 300) }
        prune()
        save()
    }

    func remove(_ item: Item) {
        deleteImage(item)
        items.removeAll { $0.id == item.id }
        save()
    }
    /// Clear history (pinned items stay).
    func clear() { items.filter { !$0.isPinned }.forEach(deleteImage); items.removeAll { !$0.isPinned }; save() }

    private func deleteImage(_ item: Item) {
        if let u = imageURL(item) { try? FileManager.default.removeItem(at: u) }
    }

    func copy(_ item: Item) {
        NSPasteboard.general.clearContents()
        if let u = imageURL(item), let img = NSImage(contentsOf: u) {
            NSPasteboard.general.writeObjects([img])
        } else {
            NSPasteboard.general.setString(item.text, forType: .string)
        }
        NSPasteboard.general.setData(Data(), forType: ClipboardSync.fromOrbit)   // don't send it back to the phone
    }

    private func prune() {
        guard keepDays > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86_400)
        items.filter { $0.date < cutoff && !$0.isPinned }.forEach(deleteImage)
        items.removeAll { $0.date < cutoff && !$0.isPinned }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(items) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

// MARK: Notification history

/// Phone notifications (and texts) from the last day, for the Notifications side panel.
/// Kept in memory only.
@MainActor
final class NotifHistory: ObservableObject {
    static let shared = NotifHistory()

    struct Item: Identifiable, Hashable {
        let id = UUID()
        let key: String
        let app: String
        let title: String
        let text: String
        let date: Date
        let canReply: Bool
        var sms: String? = nil
        var pkg: String = ""
    }

    @Published private(set) var items: [Item] = []

    func add(key: String, app: String, title: String, text: String, canReply: Bool, sms: String? = nil, pkg: String = "") {
        guard !(title.isEmpty && text.isEmpty) else { return }
        items.removeAll { $0.key == key && $0.text == text }
        items.insert(Item(key: key, app: app, title: title, text: text, date: Date(), canReply: canReply, sms: sms, pkg: pkg), at: 0)
        if !pkg.isEmpty { PhoneApps.shared.ensureIcon(pkg) }
        let cutoff = Date().addingTimeInterval(-86_400)
        items.removeAll { $0.date < cutoff }
        if items.count > 200 { items.removeLast(items.count - 200) }
    }

    /// Cleared on the phone: clear it here too.
    func removed(_ key: String) { items.removeAll { $0.key == key } }

    func dismiss(_ item: Item) {
        items.removeAll { $0.id == item.id }
        if item.sms == nil { LinkServer.shared.send(["t": "notif_dismiss", "key": item.key]) }
    }

    func clear() {
        for i in items where i.sms == nil { LinkServer.shared.send(["t": "notif_dismiss", "key": i.key]) }
        items = []
    }

    func reply(_ item: Item, _ text: String) {
        guard !text.isEmpty else { return }
        if let address = item.sms {
            LinkServer.shared.send(["t": "sms_send", "address": address, "text": text])
        } else {
            LinkServer.shared.send(["t": "notif_reply", "key": item.key, "text": text])
        }
        items.removeAll { $0.id == item.id }
    }
}

// MARK: Received files

@MainActor
final class ReceivedFiles: ObservableObject {
    static let shared = ReceivedFiles()

    struct File: Identifiable, Hashable {
        var id: URL { url }
        let url: URL
        let size: Int64
        let date: Date
    }

    @Published private(set) var files: [File] = []
    @Published var thumbs: [URL: NSImage] = [:]

    func reload() {
        let folder = FileReceiver.folder
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? []
        files = urls.compactMap { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true { return nil }
            return File(url: u, size: Int64(v?.fileSize ?? 0), date: v?.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.date > $1.date }
        for f in files.prefix(80) where thumbs[f.url] == nil {
            let ext = f.url.pathExtension.lowercased()
            if ["jpg", "jpeg", "png", "heic", "gif", "webp"].contains(ext), let img = NSImage(contentsOf: f.url) {
                thumbs[f.url] = img
            } else {
                thumbs[f.url] = NSWorkspace.shared.icon(forFile: f.url.path)
            }
        }
    }

    func trash(_ f: File) {
        try? FileManager.default.trashItem(at: f.url, resultingItemURL: nil)
        reload()
    }
}

// MARK: The secondary popover beside the menu

/// One secondary popover next to the main menu (native NSPopover, right side; AppKit moves it to the
/// left if there's no room). The main menu stays open and unchanged; picking another feature only
/// swaps this popover's content. Its own close button never closes the menu. A click outside Orbit closes both.
@MainActor
final class SidePanel {
    static let shared = SidePanel()
    weak var popover: NSPopover?           // the main menu

    enum Kind: Equatable { case received, clipboard, notifications, files, photos, quick, calls }

    final class Model: ObservableObject {
        @Published var kind: Kind = .notifications
    }
    let model = Model()
    private(set) var kind: Kind?
    private var side: NSPopover?
    private var monitors: [Any] = []

    func toggle(_ k: Kind) {
        if kind == k, side?.isShown == true { close(); return }
        show(k)
    }

    func show(_ k: Kind) {
        // From a shortcut or URL while the menu is closed: open the menu first.
        guard let main = popover, main.isShown, let anchor = main.contentViewController?.view else {
            Island.shared.openMenu()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if SidePanel.shared.popover?.isShown == true { SidePanel.shared.show(k) }
            }
            return
        }
        switch k {
        case .received: ReceivedFiles.shared.reload()
        case .photos: if PhoneGallery.shared.items.isEmpty { PhoneGallery.shared.load() }
        case .quick: LinkServer.shared.ccQuery()
        case .calls:
            LinkServer.shared.send(["t": "calls_query"])
            if Comms.shared.contacts.isEmpty { Comms.shared.loadContacts() }
        default: break
        }
        if k != .quick { PhonePanels.shared.close() }
        if k != .photos { PhoneGallery.shared.closePreview() }
        kind = k
        model.kind = k
        let p = side ?? makeSide()
        side = p
        if !p.isShown {
            p.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX)
        }
        // Keep the menu open while the side popover is up; a click outside Orbit closes both.
        main.behavior = .applicationDefined
        watchClicks()
    }

    /// Close only the side popover (its close button). The menu stays.
    func close() {
        kind = nil
        if side?.isShown == true { side?.performClose(nil) }
        PhonePanels.shared.close()
        PhoneGallery.shared.closePreview()
        stopWatching()
        popover?.behavior = .transient
    }

    /// Close everything (click outside Orbit).
    func closeAll() {
        close()
        popover?.performClose(nil)
    }

    private func makeSide() -> NSPopover {
        let host = NSHostingController(rootView: SideRoot(model: model)
            .environmentObject(LinkServer.shared)
            .environmentObject(Comms.shared)
            .environmentObject(PhoneGallery.shared)
            .environmentObject(PhoneApps.shared))
        host.sizingOptions = [.preferredContentSize]
        let p = NSPopover()
        p.contentViewController = host
        p.behavior = .applicationDefined
        p.appearance = NSAppearance(named: Look.shared.theme == 2 ? .aqua : .darkAqua)
        return p
    }

    private func watchClicks() {
        guard monitors.isEmpty else { return }
        // Clicks in other apps.
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { _ in
            Task { @MainActor in SidePanel.shared.closeAll() }
        }) { monitors.append(g) }
        // Clicks in Orbit's own windows that aren't the menu or this popover (not while an alert or file chooser is up).
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { e in
            let s = SidePanel.shared
            let mine = [s.popover?.contentViewController?.view.window, s.side?.contentViewController?.view.window]
            if NSApp.modalWindow == nil, let w = e.window, !mine.contains(where: { $0 === w }),
               !(w is NSPanel && w.className.contains("Menu")) {
                // The notch pill toggles the menu itself.
                if !(w is IslandPanel) { DispatchQueue.main.async { s.closeAll() } }
            }
            return e
        }) { monitors.append(l) }
    }

    private func stopWatching() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors = []
    }
}

/// The secondary popover's content (same dark style as the menu).
struct SideRoot: View {
    @ObservedObject var model: SidePanel.Model
    @ObservedObject private var panels = PhonePanels.shared
    @ObservedObject private var look = Look.shared

    var body: some View {
        Group {
            switch model.kind {
            case .notifications: NotificationsView()
            case .clipboard: ClipboardView()
            case .received: ReceivedView()
            case .files: FilesView()
            case .photos: PhotosSideView()
            case .calls: CallsSideView()
            case .quick:
                if panels.detail != nil { PanelView() } else { QuickSettingsList() }
            }
        }
        .id(model.kind)
        .transition(.opacity)
        .padding(14)
        .frame(width: 320)
        .animation(.easeOut(duration: 0.16), value: model.kind)
        .background(Color.orbitBG.padding(-40))
        .environment(\.colorScheme, look.theme == 2 ? .light : .dark)
        .tint(Color.orbit)
    }
}

/// Icon · title · (… menu) · close.
struct SideHeader<More: View>: View {
    let icon: String
    let title: String
    @ViewBuilder var more: () -> More

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium))
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer()
            Menu { more() } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(Color.orbitSecondary)
            .foregroundStyle(Color.orbitSecondary)
            Button { SidePanel.shared.close() } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    .frame(width: 22, height: 22).background(Circle().fill(Color.orbitSurface))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .foregroundStyle(Color.orbitText)
    }
}

/// "View all →" / "Show less" under a shortened list.
private struct ViewAll: View {
    @ObservedObject var all: Flag
    let count: Int
    let shown: Int
    var body: some View {
        if count > shown || all.on {
            HStack {
                Spacer()
                Button { all.on.toggle() } label: {
                    HStack(spacing: 4) { Text(all.on ? "Show less" : "View all"); Image(systemName: all.on ? "arrow.up" : "arrow.right") }
                }
                .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.orbitSecondary)
            }
        }
    }
}

/// A short list (first `limit` rows), or the whole list in a scroll area after "View all".
private struct ShortList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let limit: Int
    @ObservedObject var all: Flag
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        if all.on {
            ScrollView {
                LazyVStack(spacing: 0) { rows(items) }
            }
            .frame(height: 380)
        } else {
            VStack(spacing: 0) { rows(Array(items.prefix(limit))) }
        }
    }

    @ViewBuilder private func rows(_ list: [Item]) -> some View {
        ForEach(Array(list.enumerated()), id: \.element.id) { n, i in
            row(i)
            if n < list.count - 1 { Divider().opacity(0.35) }
        }
    }
}

private struct EmptyLine: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.vertical, 28)
    }
}

// MARK: Notifications

private struct NotificationsView: View {
    @ObservedObject var n = NotifHistory.shared
    @ObservedObject var apps = PhoneApps.shared
    @StateObject private var all = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SideHeader(icon: "bell", title: "Notifications") {
                Button("Clear All") { n.clear() }.disabled(n.items.isEmpty)
                Button("Notification Settings…") { SettingsWindow.shared.show(page: .notifications) }
            }
            if n.items.isEmpty {
                EmptyLine(text: "No notifications")
            } else {
                ShortList(items: n.items, limit: 5, all: all) { item in NotifRow(item: item, icon: apps.icons[item.pkg]) }
                ViewAll(all: all, count: n.items.count, shown: 5)
            }
        }
    }
}

/// App icon · app · time / title · preview. Hover: reply, open, dismiss. Click: read the whole message.
private struct NotifRow: View {
    let item: NotifHistory.Item
    let icon: NSImage?
    @StateObject private var hover = Flag()
    @StateObject private var draft = TextModel()
    @StateObject private var replying = Flag()
    @StateObject private var expanded = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                appIcon
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.title.isEmpty ? item.app : item.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 6)
                        if hover.on {
                            if item.canReply { small("arrowshape.turn.up.left", "Reply") { replying.on = true } }
                            small("xmark", "Dismiss") { NotifHistory.shared.dismiss(item) }
                        } else {
                            // Which app · when, e.g. "WhatsApp · 5m".
                            Text(item.app.isEmpty || item.app == item.title ? short(item.date) : "\(item.app) · \(short(item.date))")
                                .font(.system(size: 10.5)).foregroundStyle(Color.orbitSecondary).lineLimit(1)
                        }
                    }
                    if !item.text.isEmpty {
                        Text(item.text).font(.system(size: 11.5)).foregroundStyle(Color.orbitSecondary)
                            .lineLimit(expanded.on ? nil : 1).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: expanded.on)
                    }
                }
            }
            if replying.on {
                HStack(spacing: 6) {
                    TextField("Reply", text: $draft.text)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Color.orbitSurface))
                        .onSubmit { NotifHistory.shared.reply(item, draft.text) }
                    Button { NotifHistory.shared.reply(item, draft.text) } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 20))
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.orbit)
                }
                .padding(.leading, 38)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onHover { hover.on = $0 }
        .onTapGesture { expanded.on.toggle() }
    }

    private func small(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10.5)).frame(width: 18, height: 16) }
            .buttonStyle(.plain).foregroundStyle(Color.orbitSecondary).accessibilityLabel(label)
    }

    @ViewBuilder private var appIcon: some View {
        if let icon {
            Image(nsImage: icon).resizable().interpolation(.high)
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        } else {
            Image(systemName: item.sms != nil ? "message" : "bell")
                .font(.system(size: 12)).foregroundStyle(Color.orbitText)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.orbitSurface))
        }
    }
}

/// "Now", "5m", "2h", "Yesterday".
func short(_ d: Date) -> String {
    let s = Date().timeIntervalSince(d)
    if s < 60 { return "Now" }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86_400 { return "\(Int(s / 3600))h" }
    return Calendar.current.isDateInYesterday(d) ? "Yesterday" : d.formatted(.dateTime.day().month(.abbreviated))
}

// MARK: Clipboard

private struct ClipboardView: View {
    @ObservedObject var h = ClipHistory.shared
    @StateObject private var all = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SideHeader(icon: "doc.on.clipboard", title: "Clipboard") {
                Button("Clear History") {
                    if confirm("Clear clipboard history?", "Pinned items stay.", "Clear") { h.clear() }
                }
                .disabled(!h.items.contains { !$0.isPinned })
                Picker("Keep", selection: $h.keepDays) {
                    Text("1 day").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("Always").tag(0)
                }
            }
            if h.items.isEmpty {
                EmptyLine(text: "Things you copy on the Mac or the phone show up here")
            } else {
                ShortList(items: h.sorted, limit: 6, all: all) { item in ClipRow(item: item) }
                ViewAll(all: all, count: h.items.count, shown: 6)
            }
        }
    }
}

/// Icon · text (one line) or image. Click = copy. Hover: send to phone, pin, delete.
private struct ClipRow: View {
    let item: ClipHistory.Item
    @StateObject private var hover = Flag()
    private var isLink: Bool { item.text.hasPrefix("http://") || item.text.hasPrefix("https://") }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let u = ClipHistory.shared.imageURL(item), let img = NSImage(contentsOf: u) {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: isLink ? "link" : "doc.text").font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                }
            }
            .frame(width: 24, height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.orbitSurface))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            Text(item.image != nil ? item.text : item.text.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(Color.orbitText)
            Spacer(minLength: 4)
            if hover.on {
                if item.image == nil {
                    icon("iphone.and.arrow.forward", "Send to phone") { LinkServer.shared.send(["t": "clip", "text": item.text]) }
                }
                icon(item.isPinned ? "pin.slash" : "pin", item.isPinned ? "Unpin" : "Pin") { ClipHistory.shared.togglePin(item) }
                icon("trash", "Delete") { ClipHistory.shared.remove(item) }
            } else if item.isPinned {
                Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Color.orbitSecondary)
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onHover { hover.on = $0 }
        .onTapGesture { ClipHistory.shared.copy(item) }
        .contextMenu {
            Button("Copy") { ClipHistory.shared.copy(item) }
            if item.image == nil { Button("Send to phone") { LinkServer.shared.send(["t": "clip", "text": item.text]) } }
            Button(item.isPinned ? "Unpin" : "Pin") { ClipHistory.shared.togglePin(item) }
            Divider()
            Button("Delete") { ClipHistory.shared.remove(item) }
        }
    }

    private func icon(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10.5)).frame(width: 18, height: 16) }
            .buttonStyle(.plain).foregroundStyle(Color.orbitSecondary).accessibilityLabel(label)
    }
}

// MARK: Received files

private struct ReceivedView: View {
    @ObservedObject var r = ReceivedFiles.shared
    @ObservedObject var link = LinkServer.shared
    @StateObject private var all = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SideHeader(icon: "folder", title: "Received") {
                Button("Open in Finder") { NSWorkspace.shared.open(FileReceiver.folder) }
                Button("Refresh") { r.reload() }
            }
            if let t = link.transfer, t.incoming { TransferBar(t: t) }
            if r.files.isEmpty {
                EmptyLine(text: "Files from your phone show up here")
            } else {
                ShortList(items: r.files, limit: 5, all: all) { f in FileRow(file: f, icon: r.thumbs[f.url]) }
            }
            HStack {
                Button { NSWorkspace.shared.open(FileReceiver.folder) } label: {
                    HStack(spacing: 4) { Text("Open in Finder"); Image(systemName: "arrow.right") }
                }
                .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.orbitSecondary)
                Spacer()
                if r.files.count > 5 {
                    Button { all.on.toggle() } label: { Text(all.on ? "Show less" : "View all") }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.orbitSecondary)
                }
            }
        }
        .onChange(of: link.transfer == nil) { done in if done { r.reload() } }
    }
}

/// Name · progress bar · percent.
private struct TransferBar: View {
    let t: Transfer
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: t.incoming ? "arrow.down.circle" : "arrow.up.circle")
                Text(t.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(Int(t.progress * 100))%").monospacedDigit()
            }
            .font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
            ProgressView(value: t.progress).progressViewStyle(.linear).controlSize(.small)
        }
    }
}

/// Thumbnail · name · size · date. Hover: open, reveal, copy, delete.
private struct FileRow: View {
    let file: ReceivedFiles.File
    let icon: NSImage?
    @StateObject private var hover = Flag()

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon { Image(nsImage: icon).resizable().scaledToFill() } else { Color.orbitSurface }
            }
            .frame(width: 28, height: 28)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
                Text(file.url.lastPathComponent).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Text("\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) · \(short(file.date))")
                    .font(.system(size: 10.5)).foregroundStyle(Color.orbitSecondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hover.on {
                icon("arrow.up.forward.square", "Open") { NSWorkspace.shared.open(file.url) }
                icon("magnifyingglass", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                icon("doc.on.doc", "Copy") { copyFile() }
                icon("trash", "Move to Trash") { ReceivedFiles.shared.trash(file) }
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onHover { hover.on = $0 }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(file.url) }
        .onDrag { NSItemProvider(contentsOf: file.url) ?? NSItemProvider() }
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(file.url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            Button("Copy") { copyFile() }
            Divider()
            Button("Move to Trash") { ReceivedFiles.shared.trash(file) }
        }
    }

    private func copyFile() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([file.url as NSURL])
        NSPasteboard.general.setData(Data(), forType: ClipboardSync.fromOrbit)
    }

    private func icon(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10.5)).frame(width: 18, height: 16) }
            .buttonStyle(.plain).foregroundStyle(Color.orbitSecondary).accessibilityLabel(label)
    }
}

// MARK: Send files

/// Drop files here (or choose them) to send to the phone. Shows progress while sending.
private struct FilesView: View {
    @ObservedObject var link = LinkServer.shared
    @StateObject private var drop = Flag()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SideHeader(icon: "square.and.arrow.up", title: "Send Files") {
                Button("Choose Files…") { link.chooseFiles() }
                Button("Received Files") { SidePanel.shared.show(.received) }
            }
            VStack(spacing: 8) {
                Image(systemName: "arrow.down.doc").font(.system(size: 26, weight: .light)).foregroundStyle(Color.orbitSecondary)
                Text("Drop files to send to \(link.phoneName ?? "your phone")").font(.system(size: 12))
                Button("Choose Files…") { link.chooseFiles() }.controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .background(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(drop.on ? Color.orbit : Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
            .onDrop(of: [.fileURL], isTargeted: Binding(get: { drop.on }, set: { drop.on = $0 })) { providers in
                guard link.status == .connected else { return false }
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        if let url { Task { @MainActor in LinkServer.shared.sendFiles([url]) } }
                    }
                }
                return true
            }
            if let t = link.transfer, !t.incoming { TransferBar(t: t) }
            if link.status != .connected {
                Text("The phone isn't connected.").font(.system(size: 11)).foregroundStyle(.orange)
            } else if link.viaBluetooth {
                Text("On Bluetooth, files wait until the phone's hotspot is on.")
                    .font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
            }
        }
    }
}

// MARK: Phone quick settings (the › arrow)

/// Every phone switch as a list. Wi-Fi, Mobile Data and Bluetooth open their own page (with Back).
private struct QuickSettingsList: View {
    @EnvironmentObject var link: LinkServer
    @ObservedObject private var pay = PayMode.shared

    var body: some View {
        let c = link.cc
        let on = link.status == .connected && c.known
        VStack(alignment: .leading, spacing: 8) {
            SideHeader(icon: "switch.2", title: "Phone Quick Settings") {
                Button("Refresh") { link.ccQuery(); PayMode.shared.query() }
            }
            Text("Wi-Fi, mobile data, Bluetooth, hotspot and battery saver can only be switched on the phone itself.")
                .font(.system(size: 10.5)).foregroundStyle(Color.orbitSecondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                info("wifi", "Wi-Fi networks", c.wifi ? "On" : "Off", detail: "wifi")
                info("bt.logo", "Bluetooth devices", c.bt ? "On" : "Off", detail: "bt")
                row("location", "Location", c.loc, on) { link.ccSet("loc", on: $0) }
                row("moon", "Focus", c.dnd, on) { link.ccSet("dnd", on: $0) }
                row("creditcard", pay.minutesLeft.map { "Payment mode · \($0) min" } ?? "Payment mode", pay.on,
                    link.status == .connected) { pay.set($0) }
                // 5G only etc.: only the phone itself may change it, so this opens the phone's network-type
                // screen (Force LTE's screen). Choose "NR only" there.
                Button { link.send(["t": "network_type"]); Diag.log("network type: asked the phone to open it") } label: {
                    HStack(spacing: 10) {
                        glyph("antenna.radiowaves.left.and.right")
                        Text("Network type").font(.system(size: 12.5))
                        Spacer()
                        Text("Open on phone").font(.system(size: 11.5)).foregroundStyle(Color.orbitSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(link.status != .connected)
                .padding(.vertical, 4)
                SignalSpotsView()
                HStack(spacing: 10) {
                    glyph(ringerIcon(c.ringer))
                    Text("Sound").font(.system(size: 12.5)).lineLimit(1).fixedSize()
                    Spacer()
                    Picker("", selection: Binding(get: { link.cc.ringer }, set: { link.ringerFromPicker($0) })) {
                        Text("Ring").tag("normal")
                        Text("Vibrate").tag("vibrate")
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    .disabled(!(link.status == .connected && c.known))
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func glyph(_ name: String) -> some View {
        ZStack {
            Circle().fill(Color.orbitSurface).frame(width: 26, height: 26)
            if name == "bt.logo" {
                BluetoothGlyph().stroke(Color.orbitText, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 7, height: 11)
            } else {
                Image(systemName: name).font(.system(size: 11))
            }
        }
    }

    /// A row without a switch: shows the state and opens its page (list only; switching is on the phone).
    private func info(_ i: String, _ title: String, _ state: String, detail: String) -> some View {
        Button { PhonePanels.shared.open(detail) } label: {
            HStack(spacing: 10) {
                glyph(i)
                Text(title).font(.system(size: 12.5))
                Spacer()
                Text(state).font(.system(size: 11.5)).foregroundStyle(Color.orbitSecondary)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.orbitSecondary)
                    .frame(width: 18, height: 22)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    private func row(_ i: String, _ title: String, _ value: Bool, _ enabled: Bool, detail: String? = nil,
                     _ set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 10) {
            glyph(i)
            Text(title).font(.system(size: 12.5))
            Spacer()
            Toggle("", isOn: Binding(get: { value }, set: set))
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(!enabled)
            if let detail {
                Button { PhonePanels.shared.open(detail) } label: {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.orbitSecondary)
                        .frame(width: 18, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title) details")
            } else {
                Color.clear.frame(width: 18, height: 1)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: Bluetooth logo (no system symbol for it)

struct BluetoothGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let x = { (v: CGFloat) in r.minX + v * r.width }
        let y = { (v: CGFloat) in r.minY + v * r.height }
        p.move(to: CGPoint(x: x(0.22), y: y(0.30)))
        p.addLine(to: CGPoint(x: x(0.76), y: y(0.70)))
        p.addLine(to: CGPoint(x: x(0.50), y: y(0.92)))
        p.addLine(to: CGPoint(x: x(0.50), y: y(0.08)))
        p.addLine(to: CGPoint(x: x(0.76), y: y(0.30)))
        p.addLine(to: CGPoint(x: x(0.22), y: y(0.70)))
        return p
    }
}

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AVKit

/// The phone's photos and videos, browsed from the Mac. Copies land in Orbit's Received folder.
@MainActor
final class PhoneGallery: ObservableObject {
    static let shared = PhoneGallery()

    struct Item: Identifiable, Hashable {
        let id: Int64
        let name: String
        let size: Int64
        let date: Date
        let mime: String
        var isVideo: Bool { mime.hasPrefix("video") }
    }
    struct Album: Identifiable, Hashable {
        var id: String { name }
        let name: String
        let count: Int
    }

    /// "all" (photos and videos), "photos" or "videos".
    @Published var kind = "all"
    /// Everything of this kind on the phone (all albums).
    @Published var total = 0
    @Published var album: String?
    @Published var items: [Item] = []
    @Published var albums: [Album] = []
    @Published var thumbs: [Int64: NSImage] = [:]
    @Published var selection = Set<Int64>()
    @Published var query = ""
    @Published var newestFirst = true
    @Published var gridView = UserDefaults.standard.object(forKey: "photosGrid") as? Bool ?? true {
        didSet { UserDefaults.standard.set(gridView, forKey: "photosGrid") }
    }
    @Published var loading = false
    @Published var allowed = true
    @Published var hasMore = false
    private var page = 0
    private var asked = Set<Int64>()
    /// Drags waiting for their file to arrive from the phone.
    private var waiting: [Int64: [(URL?) -> Void]] = [:]

    /// Get one item's file from the phone (for dragging it out).
    func fetch(_ id: Int64, _ done: @escaping (URL?) -> Void) {
        let first = waiting[id] == nil
        waiting[id, default: []].append(done)
        if first { LinkServer.shared.send(["t": "gallery_get", "kind": kind, "ids": [id]]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            if let list = PhoneGallery.shared.waiting.removeValue(forKey: id) { list.forEach { $0(nil) } }
        }
    }

    /// A gallery file arrived. Returns true if a drag was waiting for it.
    func arrived(_ id: Int64, _ url: URL) -> Bool {
        guard let list = waiting.removeValue(forKey: id) else { return false }
        list.forEach { $0(url) }
        return true
    }

    /// Delete from the phone (asks first).
    func deleteSelected(_ only: Int64? = nil) {
        let ids = only.map { [$0] } ?? Array(selection)
        guard !ids.isEmpty else { return }
        let a = NSAlert()
        a.messageText = ids.count == 1 ? "Delete this from your phone?" : "Delete \(ids.count) items from your phone?"
        a.informativeText = "They're removed from the phone's storage. This can't be undone."
        a.alertStyle = .warning
        a.addButton(withTitle: "Delete")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        LinkServer.shared.send(["t": "gallery_delete", "kind": kind, "ids": ids])
    }

    func load(kind: String? = nil, album: String?? = nil) {
        if let kind, kind != self.kind { self.kind = kind; self.album = nil; thumbs = [:]; asked = [] }
        if let album { self.album = album }
        page = 0
        items = []
        selection = []
        loading = true
        request()
    }

    func more() { page += 1; loading = true; request() }

    private func request() {
        LinkServer.shared.send(["t": "gallery_list", "kind": kind, "album": album ?? "", "page": page])
    }

    func handle(_ m: [String: Any]) {
        switch m["t"] as? String ?? "" {
        case "gallery_list":
            guard m["kind"] as? String == kind else { return }
            loading = false
            allowed = m["allowed"] as? Bool ?? true
            let new = (m["items"] as? [[String: Any]] ?? []).map {
                Item(id: ($0["id"] as? NSNumber)?.int64Value ?? 0, name: $0["name"] as? String ?? "",
                     size: ($0["size"] as? NSNumber)?.int64Value ?? 0,
                     date: Date(timeIntervalSince1970: (($0["date"] as? NSNumber)?.doubleValue ?? 0) / 1000),
                     mime: $0["mime"] as? String ?? "")
            }
            items += new
            hasMore = new.count >= 60
            if page == 0 {
                total = (m["total"] as? NSNumber)?.intValue ?? 0
                albums = (m["albums"] as? [[String: Any]] ?? []).map {
                    Album(name: $0["name"] as? String ?? "", count: ($0["count"] as? NSNumber)?.intValue ?? 0)
                }
            }
            let need = new.map(\.id).filter { thumbs[$0] == nil && !asked.contains($0) }
            asked.formUnion(need)
            if !need.isEmpty { LinkServer.shared.send(["t": "gallery_thumbs", "kind": kind, "ids": need]) }
        case "gallery_deleted":
            let n = (m["count"] as? NSNumber)?.intValue ?? 0, asked = (m["asked"] as? NSNumber)?.intValue ?? 0
            if n < asked {
                Notifier.shared.showInfo("Some items weren't deleted",
                                         "\(asked - n) couldn't be removed. The phone may have asked first, or allow Media management for Orbit on the phone.")
                load()
            }
        case "gallery_thumbs":
            guard m["kind"] as? String == kind else { return }
            for (key, value) in m["thumbs"] as? [String: String] ?? [:] {
                if let id = Int64(key), let d = Data(base64Encoded: value), let img = NSImage(data: d) { thumbs[id] = img }
            }
        default:
            break
        }
    }

    func toggle(_ id: Int64) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    /// Copy the chosen items to the Mac (Received folder).
    func copySelected(_ only: Int64? = nil) {
        let ids = only.map { [$0] } ?? Array(selection)
        guard !ids.isEmpty else { return }
        LinkServer.shared.send(["t": "gallery_get", "kind": kind, "ids": ids])
        selection = []
    }
    /// Shown for a moment in the footer ("Copying…", "Copied 3 photos").
    @Published var note: String?

    /// Copy the chosen items to the Mac clipboard (Dec 1): ⌘V pastes them as pictures (Notes, WhatsApp,
    /// Mail, Pages) or as files (Finder). They come from the phone first, so this needs Wi-Fi.
    func copyToClipboard(_ only: Int64? = nil) {
        let ids = only.map { [$0] } ?? Array(selection)
        guard !ids.isEmpty else { return }
        note = ids.count == 1 ? "Copying…" : "Copying \(ids.count)…"
        fetchAll(ids) { urls in
            let g = PhoneGallery.shared
            guard !urls.isEmpty else { g.flash("Couldn't copy: photos need Wi-Fi"); return }
            let pb = NSPasteboard.general
            pb.clearContents()
            let items: [NSPasteboardItem] = urls.map { u in
                let it = NSPasteboardItem()
                it.setString(u.absoluteString, forType: .fileURL)
                if let t = UTType(filenameExtension: u.pathExtension), t.conforms(to: .image),
                   let img = NSImage(contentsOf: u), let tiff = img.tiffRepresentation {
                    it.setData(tiff, forType: .tiff)
                    if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        it.setData(png, forType: .png)
                    }
                }
                return it
            }
            pb.writeObjects(items)
            pb.setData(Data(), forType: ClipboardSync.fromOrbit)   // don't send it back to the phone
            g.flash(urls.count == 1 ? "Copied — ⌘V to paste" : "Copied \(urls.count) — ⌘V to paste")
            if only == nil { g.selection = [] }
        }
    }

    func flash(_ text: String) {
        note = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.note == text { self?.note = nil }
        }
    }

    /// Fetch several items, then run `done` with the files that arrived.
    func fetchAll(_ ids: [Int64], _ done: @escaping ([URL]) -> Void) {
        var urls: [URL] = []
        var left = ids.count
        guard left > 0 else { return }
        for id in ids {
            fetch(id) { url in
                if let url { urls.append(url) }
                left -= 1
                if left == 0 { done(urls) }
            }
        }
    }

    /// Previewed inside the Photos popover (no other window).
    @Published var previewing: Item?
    @Published var previewURL: URL?

    func preview(_ id: Int64) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        previewing = item
        previewURL = nil
        fetch(id) { url in
            if PhoneGallery.shared.previewing?.id == id { PhoneGallery.shared.previewURL = url }
        }
    }

    func closePreview() { previewing = nil; previewURL = nil }

    /// Previous / next item while previewing.
    func step(_ d: Int) {
        let list = items.sorted { newestFirst ? $0.date > $1.date : $0.date < $1.date }
        guard let cur = previewing, let i = list.firstIndex(of: cur), list.indices.contains(i + d) else { return }
        preview(list[i + d].id)
    }

    /// The macOS share menu for the chosen items.
    func share(_ ids: [Int64], from view: NSView?) {
        fetchAll(ids) { urls in
            guard !urls.isEmpty, let view = view ?? NSApp.keyWindow?.contentView else { return }
            let picker = NSSharingServicePicker(items: urls)
            picker.show(relativeTo: NSRect(x: view.bounds.maxX - 120, y: view.bounds.maxY - 50, width: 1, height: 1),
                        of: view, preferredEdge: .minY)
        }
    }
}

// MARK: Photos window


// MARK: Photos popover (beside the menu)

/// Photos · grid/list · … ; All / Photos / Videos; thumbnails; "N items" with download, share, delete.
struct PhotosSideView: View {
    @EnvironmentObject var g: PhoneGallery
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SideHeader(icon: "photo", title: "Photos") {
                Button(g.gridView ? "List View" : "Grid View") { g.gridView.toggle() }
                Menu("Album") {
                    Button(g.album == nil ? "✓ All" : "All") { g.load(album: .some(nil)) }
                    ForEach(g.albums) { a in
                        Button((g.album == a.name ? "✓ " : "") + "\(a.name) (\(a.count))") { g.load(album: .some(a.name)) }
                    }
                }
                Picker("Sort by date", selection: $g.newestFirst) {
                    Text("Newest first").tag(true)
                    Text("Oldest first").tag(false)
                }
                Divider()
                Button("Select All") { g.selection = Set(g.items.map(\.id)) }
                Button("Refresh") { g.load() }
            }
            if let item = g.previewing {
                PhotoPreview(item: item)
            } else {
                HStack(spacing: 6) {
                    chip("All", "all"); chip("Photos", "photos"); chip("Videos", "videos")
                    Spacer()
                }
                content.frame(height: 300)
            }
            HStack(spacing: 14) {
                Text(g.note ?? (g.selection.isEmpty ? "\((g.album == nil ? g.total : g.albums.first { $0.name == g.album }?.count ?? g.items.count).formatted()) items"
                                         : "\(g.selection.count) selected"))
                    .font(.system(size: 11.5)).foregroundStyle(Color.orbitSecondary)
                if !g.selection.isEmpty {
                    Button("Clear") { g.selection = [] }.buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Color.orbitSecondary)
                }
                Spacer()
                action("doc.on.doc", "Copy") { g.copyToClipboard() }
                action("square.and.arrow.down", "Download") { g.copySelected() }
                action("square.and.arrow.up", "Share") { g.share(Array(g.selection), from: nil) }
                action("trash", "Delete") { g.deleteSelected() }
            }
        }
    }

    @ViewBuilder private var content: some View {
        let list = g.items.sorted { g.newestFirst ? $0.date > $1.date : $0.date < $1.date }
        if !g.allowed {
            EmptyHint(icon: "lock.shield", title: "Allow Photos on Mac in Orbit on your phone")
        } else if list.isEmpty {
            VStack(spacing: 8) {
                if g.loading { ProgressView().controlSize(.small) }
                Text(g.loading ? "Loading…" : "Nothing here").font(.system(size: 12)).foregroundStyle(Color.orbitSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                if g.gridView {
                    LazyVGrid(columns: cols, spacing: 6) {
                        ForEach(list) { item in
                            Tile(item: item, image: g.thumbs[item.id], selected: g.selection.contains(item.id))
                                .onTapGesture(count: 2) { g.preview(item.id) }
                                .onTapGesture { g.toggle(item.id) }
                                .contextMenu { menu(item) }
                                .onDrag { dragProvider(item) }
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { item in
                            let sel = g.selection.contains(item.id)
                            HStack(spacing: 8) {
                                Color.orbitSurface.frame(width: 32, height: 32)
                                    .overlay { if let img = g.thumbs[item.id] { Image(nsImage: img).resizable().scaledToFill() } }
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                                    Text("\(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)) · \(short(item.date))")
                                        .font(.system(size: 10)).foregroundStyle(Color.orbitSecondary)
                                }
                                Spacer()
                                if item.isVideo { Image(systemName: "video").font(.system(size: 10)).foregroundStyle(Color.orbitSecondary) }
                                Image(systemName: sel ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(sel ? Color.orbit : Color.orbitSecondary)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { g.preview(item.id) }
                            .onTapGesture { g.toggle(item.id) }
                            .contextMenu { menu(item) }
                            .onDrag { dragProvider(item) }
                        }
                    }
                }
                if g.hasMore {
                    Button(g.loading ? "Loading…" : "Load more") { g.more() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                        .disabled(g.loading).padding(.vertical, 8)
                }
            }
        }
    }

    @ViewBuilder private func menu(_ item: PhoneGallery.Item) -> some View {
        Button("Preview") { g.preview(item.id) }
        Button("Copy") { g.copyToClipboard(item.id) }
        Button("Download to Mac") { g.copySelected(item.id) }
        Button("Share…") { g.share([item.id], from: nil) }
        Divider()
        Button("Delete from phone…") { g.deleteSelected(item.id) }
    }

    private func chip(_ title: String, _ kind: String) -> some View {
        let on = g.kind == kind
        return Button { g.load(kind: kind) } label: {
            Text(title).font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 5)
                .foregroundStyle(on ? Color.white : Color.orbitText)
                .background(Capsule().fill(on ? Color.orbit : Color.orbitSurface))
        }
        .buttonStyle(.plain)
    }

    private func action(_ icon: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Image(systemName: icon).font(.system(size: 13)) }
            .buttonStyle(.plain)
            .foregroundStyle(g.selection.isEmpty ? Color.orbitSecondary.opacity(0.5) : (label == "Delete" ? Color.red : Color.orbitText))
            .disabled(g.selection.isEmpty)
            .accessibilityLabel(label)
    }
}

/// One photo or video, inside the popover: back · name · ‹ › ; download / share / delete for this item.
private struct PhotoPreview: View {
    let item: PhoneGallery.Item
    @EnvironmentObject var g: PhoneGallery
    @StateObject private var player = PlayerBox()

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button { player.stop(); g.closePreview() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22).background(Circle().fill(Color.orbitSurface))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                Text(item.name).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { player.stop(); g.step(-1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain)
                Button { player.stop(); g.step(1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain)
            }
            .foregroundStyle(Color.orbitText)
            ZStack {
                Color.black
                if let url = g.previewURL {
                    if item.isVideo {
                        VideoPlayer(player: player.player(for: url))
                    } else if let img = NSImage(contentsOf: url) {
                        Image(nsImage: img).resizable().scaledToFit()
                    }
                } else {
                    if let t = g.thumbs[item.id] { Image(nsImage: t).resizable().scaledToFit().opacity(0.5) }
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onDrag { dragProvider(item) }
            HStack(spacing: 14) {
                if let n = g.note {
                    Text(n).font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                } else {
                    Text(item.date, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                        .font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                }
                Spacer()
                Button { g.copyToClipboard(item.id) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.plain)
                    .accessibilityLabel("Copy")
                Button { g.copySelected(item.id) } label: { Image(systemName: "square.and.arrow.down") }.buttonStyle(.plain)
                    .accessibilityLabel("Download")
                Button { g.share([item.id], from: nil) } label: { Image(systemName: "square.and.arrow.up") }.buttonStyle(.plain)
                    .accessibilityLabel("Share")
                Button { player.stop(); g.deleteSelected(item.id); g.closePreview() } label: { Image(systemName: "trash") }.buttonStyle(.plain)
                    .foregroundStyle(Color.red).accessibilityLabel("Delete")
            }
            .font(.system(size: 13))
            .foregroundStyle(Color.orbitText)
        }
        .onDisappear { player.stop() }
    }
}

/// Keeps one AVPlayer per previewed video.
final class PlayerBox: ObservableObject {
    private var url: URL?
    private var p: AVPlayer?
    func player(for u: URL) -> AVPlayer {
        if u != url { p?.pause(); url = u; p = AVPlayer(url: u) }
        return p!
    }
    func stop() { p?.pause() }
}

/// Drag a photo out of the window: the file is fetched from the phone when you drop it.
@MainActor
private func dragProvider(_ item: PhoneGallery.Item) -> NSItemProvider {
    let p = NSItemProvider()
    p.suggestedName = item.name
    let type = UTType(mimeType: item.mime) ?? (item.isVideo ? .movie : .image)
    let id = item.id
    p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
        Task { @MainActor in
            PhoneGallery.shared.fetch(id) { url in
                if let url { done(url, false, nil) }
                else { done(nil, false, NSError(domain: "Orbit", code: 1,
                                                userInfo: [NSLocalizedDescriptionKey: "The phone didn't send the file"])) }
            }
        }
        return nil
    }
    return p
}

/// Square thumbnail; name shows on hover or when selected; video badge; selection check.
private struct Tile: View {
    let item: PhoneGallery.Item
    let image: NSImage?
    let selected: Bool
    @StateObject private var hover = Flag()

    var body: some View {
        Color.orbitSurface
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                } else {
                    Image(systemName: item.isVideo ? "video" : "photo").foregroundStyle(Color.orbitSecondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .bottom) {
                HStack(spacing: 4) {
                    if item.isVideo { Image(systemName: "play.fill").font(.system(size: 9)) }
                    if hover.on || selected { Text(item.name).font(.system(size: 10)).lineLimit(1).truncationMode(.middle) }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(hover.on || selected ? Color.black.opacity(0.5) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .overlay(alignment: .topTrailing) {
                if selected || hover.on {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, selected ? Color.orbit : Color.black.opacity(0.35))
                        .padding(6)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(selected ? Color.orbit : .clear, lineWidth: 3))
            .contentShape(Rectangle())
            .onHover { hover.on = $0 }
    }
}

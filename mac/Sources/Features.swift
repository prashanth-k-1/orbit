import Foundation
import AppKit
import UserNotifications

struct Transfer: Equatable {
    var name: String
    var progress: Double
    var incoming: Bool
}

// MARK: - Clipboard

@MainActor
final class ClipboardSync {
    private var lastChange = NSPasteboard.general.changeCount
    private var timer: Timer?
    var onLocalCopy: ((String) -> Void)?
    /// An image or a file copied on the Mac (as a file ready to send).
    var onLocalImageOrFile: ((URL) -> Void)?

    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// Marks things Orbit itself put on the clipboard (so they aren't sent back to the phone).
    static let fromOrbit = NSPasteboard.PasteboardType("app.orbit.fromOrbit")
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    private func poll() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        // Skip passwords copied from password managers.
        if let types = pb.types, types.contains(Self.concealed) || types.contains(Self.transient)
            || types.contains(Self.fromOrbit) { return }
        if let file = copiedFile() { onLocalImageOrFile?(file); return }
        if let text = currentText() { onLocalCopy?(text) }
    }

    func currentText() -> String? {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty, text.utf8.count < 1_000_000 else { return nil }
        return text
    }

    /// A file copied in Finder, or an image (screenshot, copied picture) saved to a temp file.
    /// Small things only (under 25 MB).
    private func copiedFile() -> URL? {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let u = urls.first, !u.hasDirectoryPath,
           let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size < 25_000_000 {
            return u
        }
        guard pb.string(forType: .string) == nil else { return nil }
        // Use the copied picture's own pixels (full resolution), not a redrawn copy.
        var png: Data?
        if let d = pb.data(forType: .png) {
            png = d
        } else if let d = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: d) {
            png = rep.representation(using: .png, properties: [:])
        } else if let img = NSImage(pasteboard: pb) {
            // Largest bitmap inside the image (e.g. the Retina one).
            let reps = img.representations.compactMap { $0 as? NSBitmapImageRep }
            if let best = reps.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }) {
                png = best.representation(using: .png, properties: [:])
            } else if let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t) {
                png = rep.representation(using: .png, properties: [:])
            }
        }
        guard let png, png.count < 25_000_000 else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-clip", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("Copied image \(Int(Date().timeIntervalSince1970)).png")
        guard (try? png.write(to: f)) != nil else { return nil }
        return f
    }

    /// An image or file copied on the phone: put it on the Mac's clipboard.
    func setFromPhone(file url: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let img = NSImage(contentsOf: url), ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(url.pathExtension.lowercased()) {
            pb.writeObjects([img, url as NSURL])
        } else {
            pb.writeObjects([url as NSURL])
        }
        lastChange = pb.changeCount
    }

    func setFromPhone(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChange = pb.changeCount   // don't echo it back
    }
}

// MARK: - Incoming files

@MainActor
final class FileReceiver {
    private struct Item {
        let handle: FileHandle
        let url: URL
        let name: String
        let size: Int
        var received: Int
    }

    private var items: [UUID: Item] = [:]

    static var folder: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbit", isDirectory: true)
    }

    func begin(id: UUID, name: String, size: Int) -> Transfer? {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        var clean = (name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean == "." || clean == ".." { clean = "file" }
        if clean.hasPrefix(".") { clean = "_" + clean }
        let url = uniqueURL(Self.folder.appendingPathComponent(clean))
        guard fm.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else { return nil }
        items[id] = Item(handle: handle, url: url, name: url.lastPathComponent, size: size, received: 0)
        return Transfer(name: url.lastPathComponent, progress: 0, incoming: true)
    }

    func write(id: UUID, data: Data) -> Transfer? {
        guard var item = items[id] else { return nil }
        do { try item.handle.write(contentsOf: data) } catch { cancel(id); return nil }
        item.received += data.count
        items[id] = item
        let progress = item.size > 0 ? min(1, Double(item.received) / Double(item.size)) : 0
        return Transfer(name: item.name, progress: progress, incoming: true)
    }

    func finish(id: UUID) -> URL? {
        guard let item = items.removeValue(forKey: id) else { return nil }
        try? item.handle.close()
        return item.url
    }

    func cancel(_ id: UUID) {
        guard let item = items.removeValue(forKey: id) else { return }
        try? item.handle.close()
        try? FileManager.default.removeItem(at: item.url)
    }

    func cancelAll() {
        for id in Array(items.keys) { cancel(id) }
    }

    private func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

// MARK: - Notifications

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private let center = UNUserNotificationCenter.current()

    var onReply: ((String, String) -> Void)?
    var onSmsReply: ((String, String) -> Void)?
    var onCallAction: ((String) -> Void)?
    var onDismiss: ((String) -> Void)?

    func setup() {
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let reveal = UNNotificationAction(identifier: "reveal", title: "Show in Finder", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "phone.reply", actions: [reply], intentIdentifiers: [],
                                   options: [.customDismissAction]),
            UNNotificationCategory(identifier: "phone", actions: [], intentIdentifiers: [],
                                   options: [.customDismissAction]),
            UNNotificationCategory(identifier: "file", actions: [reveal], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "sms", actions: [reply], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "call", actions: [
                UNNotificationAction(identifier: "answer", title: "Answer", options: []),
                UNNotificationAction(identifier: "decline", title: "Decline", options: [.destructive]),
            ], intentIdentifiers: [], options: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func showPhone(key: String, app: String, title: String, text: String, canReply: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? app : title
        if !title.isEmpty { content.subtitle = app }
        content.body = text
        content.sound = .default
        content.threadIdentifier = app
        content.categoryIdentifier = canReply ? "phone.reply" : "phone"
        content.userInfo = ["key": key]
        center.add(UNNotificationRequest(identifier: "phone:" + key, content: content, trigger: nil))
    }

    func showSms(address: String, name: String, body: String, code: String?) {
        let content = UNMutableNotificationContent()
        content.title = name.isEmpty ? address : name
        content.subtitle = code.map { "Code \($0) copied" } ?? "Message"
        content.body = body
        content.sound = .default
        content.threadIdentifier = "sms:" + address
        content.categoryIdentifier = "sms"
        content.userInfo = ["sms": address]
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func showCall(number: String, name: String) {
        let content = UNMutableNotificationContent()
        content.title = name.isEmpty ? (number.isEmpty ? "Unknown caller" : number) : name
        content.subtitle = "Incoming call"
        content.body = name.isEmpty ? "Answer on your phone or decline here" : number
        content.sound = .default
        content.categoryIdentifier = "call"
        content.userInfo = ["call": true]
        if #available(macOS 12.0, *) { content.interruptionLevel = .timeSensitive }
        center.add(UNNotificationRequest(identifier: "call", content: content, trigger: nil))
    }

    func removeCall() {
        center.removeDeliveredNotifications(withIdentifiers: ["call"])
    }

    func remove(key: String) {
        center.removeDeliveredNotifications(withIdentifiers: ["phone:" + key])
    }

    func showFile(_ url: URL) {
        let content = UNMutableNotificationContent()
        content.title = "Received from phone"
        content.body = url.lastPathComponent
        content.categoryIdentifier = "file"
        content.userInfo = ["path": url.path]
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func showInfo(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        let typed = (response as? UNTextInputNotificationResponse)?.userText
        DispatchQueue.main.async {
            if let address = info["sms"] as? String {
                if action == "reply", let text = typed, !text.isEmpty { self.onSmsReply?(address, text) }
                else if action == UNNotificationDefaultActionIdentifier { Task { @MainActor in Comms.shared.openWindow(address: address) } }
            } else if info["call"] != nil {
                if action == "answer" || action == "decline" { self.onCallAction?(action) }
            } else if let key = info["key"] as? String {
                if action == "reply", let text = typed, !text.isEmpty {
                    self.onReply?(key, text)
                } else if action == UNNotificationDismissActionIdentifier {
                    self.onDismiss?(key)
                }
            } else if let path = info["path"] as? String {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        completionHandler()
    }
}

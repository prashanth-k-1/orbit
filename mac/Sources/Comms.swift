import SwiftUI
import AppKit

/// Messages & calls from the phone: SMS conversations, one-time codes, incoming calls, call history.
struct SmsThread: Identifiable, Hashable {
    var id: String { address }
    let address: String
    let name: String
    let snippet: String
    let date: Date
    let unread: Bool
    var thread: Int64 = 0
    var title: String { name.isEmpty ? address : name }
}

struct SmsMessage: Identifiable, Hashable {
    let id = UUID()
    let body: String
    let date: Date
    let out: Bool
    var smsId: Int64 = 0
}

struct Contact: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let number: String
    let photo: NSImage?
    /// Last 10 digits, to match call-log numbers.
    var key: String { String(number.filter(\.isNumber).suffix(10)) }
}

struct CallEntry: Identifiable, Hashable {
    let id = UUID()
    let number: String
    let name: String
    let type: String
    let date: Date
    let duration: Int
    var title: String { name.isEmpty ? (number.isEmpty ? "Unknown" : number) : name }
}

@MainActor
final class Comms: ObservableObject {
    static let shared = Comms()

    @Published var threads: [SmsThread] = []
    @Published var selected: String?
    @Published var messages: [SmsMessage] = []
    @Published var calls: [CallEntry] = []
    @Published var allowed = true
    @Published var tab = 0
    @Published var sending = false
    /// Incoming call right now (number, name), for the Calls pane.
    @Published var ringing: (number: String, name: String)?
    /// A call is going on (on the phone): show End call.
    @Published var inCall = false
    @Published var callQuery = ""
    @Published var contacts: [Contact] = []
    @Published var contactsAllowed = true
    @Published var contactQuery = ""
    /// Contact photos by number (last 10 digits), for Recents.
    private(set) var photoByNumber: [String: NSImage] = [:]

    var anyPhoto: NSImage? { photoByNumber.values.first }
    func photo(for number: String) -> NSImage? { photoByNumber[String(number.filter(\.isNumber).suffix(10))] }

    func loadContacts() {
        LinkServer.shared.send(["t": "contacts_query", "photos": !LinkServer.shared.viaBluetooth])
    }

    private var window: NSWindow?

    // MARK: From the phone

    func handle(_ m: [String: Any]) {
        switch m["t"] as? String ?? "" {
        case "sms_threads":
            allowed = m["allowed"] as? Bool ?? true
            threads = (m["threads"] as? [[String: Any]] ?? []).map {
                SmsThread(address: $0["address"] as? String ?? "", name: $0["name"] as? String ?? "",
                          snippet: $0["snippet"] as? String ?? "", date: date($0["date"]),
                          unread: $0["unread"] as? Bool ?? false,
                          thread: ($0["thread"] as? NSNumber)?.int64Value ?? 0)
            }
            if selected == nil, let first = threads.first { select(first.address) }
        case "sms_list":
            guard let a = m["address"] as? String, a == selected else { return }
            messages = (m["msgs"] as? [[String: Any]] ?? []).map {
                SmsMessage(body: $0["body"] as? String ?? "", date: date($0["date"]), out: $0["out"] as? Bool ?? false,
                           smsId: ($0["id"] as? NSNumber)?.int64Value ?? 0)
            }
            sending = false
        case "sms_new":
            let address = m["address"] as? String ?? ""
            let body = m["body"] as? String ?? ""
            Diag.log("text received (direct)")
            if recentTexts.contains(body) { return }       // already shown from the notification
            remember(body)
            let code = Self.oneTimeCode(in: body)
            if let code {
                NSPasteboard.general.clearContents()
                ClipHistory.shared.secret(code)
            NSPasteboard.general.setString(code, forType: .string)
            }
            Island.shared.sms(from: m["name"] as? String ?? "", address: address, body: body, code: code)
            NotifHistory.shared.add(key: "sms:" + address, app: "Messages",
                                    title: (m["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? address,
                                    text: body, canReply: true, sms: address, pkg: Self.smsPackage)
            if Hub.shared.isShowing(.calls) {
                LinkServer.shared.send(["t": "sms_threads"])
                if selected == address { LinkServer.shared.send(["t": "sms_thread", "address": address]) }
            }
        case "sms_deleted":
            if !(m["ok"] as? Bool ?? false) {
                Notifier.shared.showInfo("Couldn't delete", (m["msg"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                         ?? "Android only lets your Messages app delete texts.")
            }
        case "sms_sent":
            if let err = m["err"] as? String, !err.isEmpty {
                sending = false
                Notifier.shared.showInfo("SMS not sent", err)
            }
        case "calls_list":
            calls = (m["calls"] as? [[String: Any]] ?? []).map {
                CallEntry(number: $0["number"] as? String ?? "", name: $0["name"] as? String ?? "",
                          type: $0["type"] as? String ?? "", date: date($0["date"]),
                          duration: ($0["dur"] as? NSNumber)?.intValue ?? 0)
            }
        case "contacts":
            contactsAllowed = m["allowed"] as? Bool ?? true
            contacts = (m["items"] as? [[String: Any]] ?? []).map {
                let img = ($0["photo"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
                return Contact(name: $0["name"] as? String ?? "", number: $0["number"] as? String ?? "", photo: img)
            }
            var map: [String: NSImage] = [:]
            for c in contacts { if let p = c.photo, !c.key.isEmpty { map[c.key] = p } }
            photoByNumber = map
        case "call_state":
            switch m["state"] as? String ?? "" {
            case "ringing":
                ringing = (m["number"] as? String ?? "", m["name"] as? String ?? "")
                Island.shared.incomingCall(name: m["name"] as? String ?? "", number: m["number"] as? String ?? "")
            default:
                ringing = nil
                inCall = (m["state"] as? String ?? "") == "active"
                Notifier.shared.removeCall()
                Island.shared.callEnded()
                if Hub.shared.isShowing(.calls) { LinkServer.shared.send(["t": "calls_query"]) }
            }
        case "call_photo":
            if let img = (m["photo"] as? String).flatMap({ Data(base64Encoded: $0) }).flatMap({ NSImage(data: $0) }) {
                let k = String((m["number"] as? String ?? "").filter(\.isNumber).suffix(10))
                if !k.isEmpty { photoByNumber[k] = img }
                Island.shared.callPhoto(img)
            }
        case "call_error":
            Notifier.shared.showInfo("Call", m["msg"] as? String ?? "")
        default:
            break
        }
    }

    /// Texts already shown (the same text can arrive twice: directly and via the notification).
    private var recentTexts: [String] = []
    private func remember(_ body: String) {
        recentTexts.append(body)
        if recentTexts.count > 30 { recentTexts.removeFirst() }
    }

    /// A text seen through the phone's Messages notification (works even when Realme hides OTP texts).
    /// The phone's Messages app (learned from its notifications) — its icon is used for texts.
    static var smsPackage: String {
        get { UserDefaults.standard.string(forKey: "smsPackage") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "smsPackage") }
    }

    func smsFromNotification(key: String, name: String, body: String, canReply: Bool, pkg: String = "") {
        if !pkg.isEmpty, pkg != Self.smsPackage { Self.smsPackage = pkg }
        Diag.log("text received (notification)")
        if recentTexts.contains(body) { return }
        remember(body)
        let code = Self.oneTimeCode(in: body)
        if let code {
            NSPasteboard.general.clearContents()
            ClipHistory.shared.secret(code)
            NSPasteboard.general.setString(code, forType: .string)
        }
        Island.shared.textNotification(name: name, body: body, key: key, canReply: canReply, code: code, pkg: Self.smsPackage)
        NotifHistory.shared.add(key: key, app: "Messages", title: name, text: body, canReply: canReply, pkg: Self.smsPackage)
    }

    private func date(_ v: Any?) -> Date {
        Date(timeIntervalSince1970: ((v as? NSNumber)?.doubleValue ?? 0) / 1000)
    }

    /// "Your OTP is 482913", "123456 is your code", "G-482913" … → the code.
    static func oneTimeCode(in text: String) -> String? {
        let lower = text.lowercased()
        let hints = ["otp", "code", "verification", "verify", "password", "passcode", "pin", "one time", "one-time", "login"]
        guard hints.contains(where: lower.contains) else { return nil }
        guard let re = try? NSRegularExpression(pattern: "(?<![\\d])(\\d{4,8})(?![\\d])") else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        // Skip things that look like amounts or phone numbers next to currency words.
        for match in re.matches(in: text, range: range) {
            guard let r = Range(match.range(at: 1), in: text) else { continue }
            let before = text[text.startIndex..<r.lowerBound].suffix(4).lowercased()
            if before.contains("rs") || before.contains("₹") || before.contains("inr") || before.contains("$") { continue }
            return String(text[r])
        }
        return nil
    }

    // MARK: To the phone

    func select(_ address: String) {
        selected = address
        messages = []
        LinkServer.shared.send(["t": "sms_thread", "address": address])
    }

    func send(_ text: String) {
        guard let a = selected, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        sending = true
        messages.append(SmsMessage(body: text, date: Date(), out: true))
        LinkServer.shared.send(["t": "sms_send", "address": a, "text": text])
    }

    func delete(_ msg: SmsMessage) {
        guard msg.smsId > 0, confirm("Delete this message from your phone?") else { return }
        messages.removeAll { $0.id == msg.id }
        LinkServer.shared.send(["t": "sms_delete", "id": msg.smsId, "address": selected ?? ""])
    }

    func deleteThread(_ t: SmsThread) {
        guard t.thread > 0, confirm("Delete the whole conversation with \(t.title) from your phone?") else { return }
        threads.removeAll { $0.address == t.address }
        if selected == t.address { selected = nil; messages = [] }
        LinkServer.shared.send(["t": "sms_delete", "thread": t.thread])
    }

    private func confirm(_ text: String) -> Bool {
        let a = NSAlert()
        a.messageText = text
        a.informativeText = "This can't be undone."
        a.addButton(withTitle: "Delete")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    func newMessage(to number: String) {
        let n = number.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        if !threads.contains(where: { $0.address == n }) {
            threads.insert(SmsThread(address: n, name: "", snippet: "", date: Date(), unread: false), at: 0)
        }
        select(n)
    }

    func call(_ number: String) {
        Task {
            guard await Auth.confirm("make a call from your phone") else { return }
            LinkServer.shared.send(["t": "call_dial", "number": number])
        }
    }

    func refresh() {
        LinkServer.shared.send(["t": "sms_threads"])
        LinkServer.shared.send(["t": "calls_query"])
    }

    // MARK: Window

    func openWindow(address: String? = nil) {
        Task {
            // Messages are private: Touch ID first (remembered for a few minutes).
            guard await Auth.confirm("see your phone's messages") else { return }
            if let address { select(address) }
            refresh()
            Hub.shared.show(.calls)
        }
    }

    func answer() { LinkServer.shared.send(["t": "call_answer"]); ringing = nil }
    func decline() { LinkServer.shared.send(["t": "call_end"]); ringing = nil }
}

final class TextModel: ObservableObject { @Published var text = "" }

import Foundation

/// Payment mode (Nov 30, no helper): banking / UPI apps refuse to work while any accessibility service
/// is on. The phone switches only Orbit's own accessibility service off for 15 minutes, then back on.
/// Also a "Payment mode" quick-settings tile on the phone.
/// Messages: `pay_mode {on, minutes}` / `pay_query` → `pay_state {ok, on, until, err?}`.
@MainActor
final class PayMode: ObservableObject {
    static let shared = PayMode()
    @Published private(set) var on = false
    @Published private(set) var until: Date?
    @Published private(set) var allowed = true

    func set(_ want: Bool) {
        on = want
        Diag.log("payment mode \(want ? "on (15 min)" : "off") requested")
        LinkServer.shared.send(["t": "pay_mode", "on": want, "minutes": 15])
    }

    func query() { LinkServer.shared.send(["t": "pay_query"]) }

    func handle(_ m: [String: Any]) {
        allowed = m["ok"] as? Bool ?? true
        on = m["on"] as? Bool ?? false
        let ms = (m["until"] as? NSNumber)?.doubleValue ?? 0
        until = on && ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : nil
        if let err = m["err"] as? String {
            Island.shared.notify(app: "Orbit", title: "Payment mode", text: err, key: "orbit-pay", canReply: false)
        }
        Diag.log("payment mode is \(on ? "on" : "off")\((m["err"] as? String).map { " (\($0))" } ?? "")")
    }

    var minutesLeft: Int? {
        guard on, let until else { return nil }
        return max(1, Int(until.timeIntervalSinceNow / 60) + 1)
    }
}

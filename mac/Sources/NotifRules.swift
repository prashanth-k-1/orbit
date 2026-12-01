import Foundation

/// When phone notifications may show in the notch.
/// - Private mode: only one-time codes (the code alone — no sender, no text) and calls (no caller name).
/// - Quiet hours (default 10 PM – 7 AM): only calls and one-time codes.
/// Everything else is still kept, silently, in the Notifications panel.
@MainActor
final class NotifRules: ObservableObject {
    static let shared = NotifRules()

    @Published var quiet: Bool = UserDefaults.standard.object(forKey: "quietHours") as? Bool ?? true {
        didSet { UserDefaults.standard.set(quiet, forKey: "quietHours") }
    }
    @Published var from: Int = UserDefaults.standard.object(forKey: "quietFrom") as? Int ?? 22 {
        didSet { UserDefaults.standard.set(from, forKey: "quietFrom") }
    }
    @Published var until: Int = UserDefaults.standard.object(forKey: "quietUntil") as? Int ?? 7 {
        didSet { UserDefaults.standard.set(until, forKey: "quietUntil") }
    }

    /// Is it quiet hours right now?
    var quietNow: Bool {
        guard quiet, from != until else { return false }
        let h = Calendar.current.component(.hour, from: Date())
        return from < until ? (h >= from && h < until) : (h >= from || h < until)
    }

    static func hourName(_ h: Int) -> String {
        var c = DateComponents(); c.hour = h
        let d = Calendar.current.date(from: c) ?? Date()
        let f = DateFormatter(); f.dateFormat = "h a"
        return f.string(from: d)
    }
}

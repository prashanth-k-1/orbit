import AppKit
import SwiftUI

/// Speeder (the owner's separate multi-connection app, ~/Developer/speeder) can live in the pill:
/// while it runs, the pill shows a small orange ⚡ + Speeder's combined speed in place of
/// "↓ speed" and the link icon, and a click on it opens Speeder's popup under the notch.
/// Local Mac notifications only (DistributedNotificationCenter), nothing leaves the Mac:
///  • Speeder → Orbit "app.speeder.status" { rate, text, active } every second, { gone } on quit
///  • Orbit → Speeder "app.speeder.toggle" { x, y } (bottom-centre of the pill, screen coordinates)
///  • Orbit → Speeder "app.orbit.hello" once at launch, so a running Speeder answers at once
@MainActor
final class SpeederLink: ObservableObject {
    static let shared = SpeederLink()
    @Published private(set) var present = false
    @Published private(set) var text = "–"
    @Published private(set) var idle = true
    private var lastSeen = Date.distantPast
    private var started = false
    private var watchdog: Timer?

    func start() {
        guard !started else { return }
        started = true
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: .init("app.speeder.status"), object: nil, queue: .main) { n in
            let info = n.userInfo ?? [:]
            let gone = info["gone"] as? Bool ?? false
            let text = info["text"] as? String
            let rate = (info["rate"] as? NSNumber)?.doubleValue ?? 0
            Task { @MainActor in SpeederLink.shared.received(gone: gone, text: text, rate: rate) }
        }
        dc.postNotificationName(.init("app.orbit.hello"), object: nil, userInfo: nil, deliverImmediately: true)
        // Speeder crashed or was force-quit: give the pill back its own items after a few quiet seconds.
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in
                let s = SpeederLink.shared
                if s.present, Date().timeIntervalSince(s.lastSeen) > 5 { s.setPresent(false) }
            }
        }
    }

    private func received(gone: Bool, text: String?, rate: Double) {
        if gone { setPresent(false); return }
        lastSeen = Date()
        if let text, text != self.text { self.text = text }
        let i = rate < 1_000
        if i != idle { idle = i }
        setPresent(true)
    }

    private func setPresent(_ p: Bool) {
        guard p != present else { return }
        present = p
        Diag.log("speeder: \(p ? "shown in the pill" : "gone, pill items back")")
        NetSpeed.shared.update()        // Orbit's own speed counter isn't needed while Speeder shows its speed
    }

    /// Click on ⚡: Speeder opens (or closes) its popup under the pill.
    func toggle() {
        guard let r = Island.shared.restingRect else { return }
        DistributedNotificationCenter.default().postNotificationName(
            .init("app.speeder.toggle"), object: nil,
            userInfo: ["x": Double(r.midX), "y": Double(r.minY)], deliverImmediately: true)
    }
}

extension Color {
    static let speederOrange = Color(red: 0.97, green: 0.55, blue: 0.13)
}

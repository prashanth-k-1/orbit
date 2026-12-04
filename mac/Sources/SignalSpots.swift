import SwiftUI

/// The best signal and top speed the phone's Signal finder found while you walked around (`signal_best`).
/// Measuring happens on the phone; the Mac only shows the result.
final class SignalSpots: ObservableObject {
    static let shared = SignalSpots()
    struct Best: Equatable { var cell: Int?; var net = ""; var wifi: Int?; var mbps: Double?; var via = ""; var at: Date? }
    @Published var best = Best()

    func handle(_ m: [String: Any]) {
        guard let b = m["best"] as? [String: Any] else { return }
        let at = (b["at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let v = Best(cell: b["cell"] as? Int, net: b["net"] as? String ?? "", wifi: b["wifi"] as? Int,
                     mbps: (b["mbps"] as? NSNumber)?.doubleValue, via: b["via"] as? String ?? "",
                     at: (at?.timeIntervalSince1970 ?? 0) > 0 ? at : nil)
        DispatchQueue.main.async { self.best = v }
    }

    @MainActor func query() { LinkServer.shared.send(["t": "signal_best_query"]) }
}

/// "Best signal at home" row for Phone Quick Settings.
struct SignalSpotsView: View {
    @ObservedObject private var s = SignalSpots.shared

    var body: some View {
        let b = s.best
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle().fill(Color.orbitSurface).frame(width: 26, height: 26)
                Image(systemName: "house").font(.system(size: 11))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Best signal at home").font(.system(size: 12.5))
                if b.at == nil {
                    Text("On the phone: Orbit › Signal finder, then walk around.")
                        .font(.system(size: 10.5)).foregroundStyle(Color.orbitSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if let m = b.mbps {
                        Text("Max \(m >= 10 ? "\(Int(m))" : String(format: "%.1f", m)) Mbps\(b.via.isEmpty ? "" : " · \(b.via)")")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    }
                    Text("Mobile \(b.cell.map { "\($0) dBm" } ?? "—")\(b.net.isEmpty ? "" : " \(b.net)") · Wi-Fi \(b.wifi.map { "\($0) dBm" } ?? "—")")
                        .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Color.orbitSecondary)
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
        .onAppear { s.query() }
    }
}

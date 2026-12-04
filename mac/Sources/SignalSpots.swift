import SwiftUI

/// Spots saved by the phone's Signal finder (`signal_spots`): where at home the mobile (5G/4G) and Wi-Fi
/// signal is best. Measuring happens on the phone (you walk around with it); the Mac only shows the list.
final class SignalSpots: ObservableObject {
    static let shared = SignalSpots()
    struct Spot: Identifiable, Equatable {
        let name: String; let cell: Int?; let net: String; let wifi: Int?
        var id: String { name }
    }
    @Published var spots: [Spot] = []

    func handle(_ m: [String: Any]) {
        let list = (m["spots"] as? [[String: Any]] ?? []).map {
            Spot(name: $0["name"] as? String ?? "", cell: $0["cell"] as? Int, net: $0["net"] as? String ?? "",
                 wifi: $0["wifi"] as? Int)
        }
        DispatchQueue.main.async { self.spots = list }
    }

    @MainActor func query() { LinkServer.shared.send(["t": "signal_spots_query"]) }

    var bestCell: Spot? { spots.filter { $0.cell != nil }.max { $0.cell! < $1.cell! } }
    var bestWifi: Spot? { spots.filter { $0.wifi != nil }.max { $0.wifi! < $1.wifi! } }
}

/// "Best signal" block for Phone Quick Settings.
struct SignalSpotsView: View {
    @ObservedObject private var s = SignalSpots.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(Color.orbitSurface).frame(width: 26, height: 26)
                    Image(systemName: "house").font(.system(size: 11))
                }
                Text("Best signal at home").font(.system(size: 12.5))
                Spacer()
            }
            if s.spots.isEmpty {
                Text("On the phone: Orbit › Signal finder. Walk around and save spots.")
                    .font(.system(size: 10.5)).foregroundStyle(Color.orbitSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(s.spots.sorted { ($0.cell ?? -999) > ($1.cell ?? -999) }) { p in
                    HStack(spacing: 6) {
                        Text(p.name).font(.system(size: 11.5)).lineLimit(1)
                        if p == s.bestCell { tag("antenna.radiowaves.left.and.right", .orbit) }
                        if p == s.bestWifi { tag("wifi", .green) }
                        Spacer()
                        Text("\(p.cell.map { "\($0)" } ?? "—")\(p.net.isEmpty ? "" : " \(p.net)") · \(p.wifi.map { "\($0)" } ?? "—")")
                            .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Color.orbitSecondary)
                    }
                }
                Text("Mobile dBm · Wi-Fi dBm (closer to 0 is better)")
                    .font(.system(size: 9.5)).foregroundStyle(Color.orbitSecondary)
            }
        }
        .padding(.vertical, 6)
        .onAppear { s.query() }
    }

    private func tag(_ icon: String, _ c: Color) -> some View {
        Image(systemName: icon).font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(c))
    }
}

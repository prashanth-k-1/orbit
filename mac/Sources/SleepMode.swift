import Foundation
import AppKit

/// Sleep Orbit: pauses the background extras (clipboard sync, walk-away checks, screenshot copying,
/// lock-state checks on the phone).
@MainActor
final class SleepMode: ObservableObject {
    static let shared = SleepMode()

    @Published var sleeping: Bool = UserDefaults.standard.bool(forKey: "orbitSleeping") {
        didSet {
            UserDefaults.standard.set(sleeping, forKey: "orbitSleeping")
            LinkServer.shared.send(["t": "sleep", "on": sleeping])
            Diag.log("sleep mode \(sleeping ? "on" : "off")")
        }
    }
}

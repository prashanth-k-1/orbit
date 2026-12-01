import Foundation
import AppKit

/// Locks the Mac when you walk away with your phone (Bluetooth signal gets weak or disappears).
@MainActor
final class WalkAway {
    static let shared = WalkAway()

    var enabled: Bool {
        get { Store.bool("walkAwayLock", default: false) }
        set { Store.set(newValue, "walkAwayLock"); armed = true; weakCount = 0 }
    }

    /// Signal (dBm) below which the phone counts as "away". -82 ≈ a few metres / another room.
    private let awayLevel = -82.0
    private let nearLevel = -72.0
    private var smooth: Double?
    private var weakCount = 0
    private var armed = true          // re-armed once the phone is close again after a lock
    private var lostTask: Task<Void, Never>?

    func rssi(_ value: Int) {
        if SleepMode.shared.sleeping { return }
        guard value < 0, value > -120 else { return }   // 127 = "unknown"
        lostTask?.cancel(); lostTask = nil
        let v = Double(value)
        smooth = smooth.map { $0 * 0.6 + v * 0.4 } ?? v
        guard let s = smooth else { return }
        if s > nearLevel { armed = true; weakCount = 0; return }
        guard enabled, armed else { return }
        weakCount = s < awayLevel ? weakCount + 1 : 0
        if weakCount >= 3 { lock("phone signal weak (\(Int(s)) dBm)") }
    }

    /// Bluetooth link to the phone dropped. Only counts if the signal was already fading
    /// (a strong signal that suddenly vanishes is the phone app restarting, not you leaving).
    func lost() {
        guard enabled, armed, let s = smooth, s < -75 else { smooth = nil; return }
        lostTask?.cancel()
        lostTask = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            self.lock("phone out of Bluetooth range")
        }
    }

    private func lock(_ why: String) {
        armed = false
        weakCount = 0
        Diag.log("walk-away: locking the Mac (\(why))")
        ActivityLog.add("Locked the Mac: \(why)")
        Self.lockScreen()
    }

    static func lockScreen() {
        // Same as Control-Command-Q.
        typealias Fn = @convention(c) () -> Void
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
           let sym = dlsym(h, "SACLockScreenImmediate") {
            unsafeBitCast(sym, to: Fn.self)()
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        try? p.run()
    }
}

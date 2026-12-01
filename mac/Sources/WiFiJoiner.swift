import Foundation
import CoreWLAN
import CoreLocation

/// Joins the phone's hotspot automatically. Orbit remembers the hotspot's name the
/// first time this Mac is connected to it (macOS needs Location permission to read
/// Wi-Fi names), then uses the password macOS already saved in the keychain.
@MainActor
final class WiFiJoiner: NSObject, CLLocationManagerDelegate {
    static let shared = WiFiJoiner()
    private let location = CLLocationManager()

    private(set) var hotspotSSID: String? {
        get { UserDefaults.standard.string(forKey: "phoneHotspotSSID") }
        set { UserDefaults.standard.set(newValue, forKey: "phoneHotspotSSID") }
    }

    func start() {
        location.delegate = self
        if location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
    }

    private var interface: CWInterface? { CWWiFiClient.shared().interface() }

    /// True when this Mac's Wi-Fi is the phone's hotspot.
    var onPhoneHotspot: Bool {
        guard let ssid = hotspotSSID, !ssid.isEmpty else { return false }
        return interface?.ssid() == ssid
    }

    /// Called while the Mac is online through the phone's hotspot.
    func rememberHotspot() {
        if let ssid = interface?.ssid(), !ssid.isEmpty { hotspotSSID = ssid }
    }

    func joinPhoneHotspot() async {
        guard let ssid = hotspotSSID else {
            Notifier.shared.showInfo("Join your phone's hotspot",
                                     "Pick it from the Wi-Fi menu once. After that Orbit joins it by itself.")
            return
        }
        let device = interface?.interfaceName ?? "en0"
        if interface?.powerOn() == false { try? interface?.setPower(true) }
        // The hotspot takes a few seconds to appear; keep trying for ~40 s.
        for _ in 0..<10 {
            if interface?.ssid() == ssid { return }
            let r = await Sh.run("/usr/sbin/networksetup", ["-setairportnetwork", device, ssid], timeout: 20)
            if r.code == 0 && !r.out.lowercased().contains("could not") && !r.out.lowercased().contains("error") {
                return
            }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        }
        Notifier.shared.showInfo("Couldn't join \(ssid)", "Choose it from the Wi-Fi menu.")
    }
}

import Foundation
import AppKit
import CoreImage.CIFilterBuiltins

/// Local settings and the pairing key (stored in a 0600 file in Application Support).
enum Store {
    private static let defaults = UserDefaults.standard

    static var macId: String {
        if let id = defaults.string(forKey: "macId") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "macId")
        return id
    }

    static var pairedId: String? {
        get { defaults.string(forKey: "pairedId") }
        set { defaults.set(newValue, forKey: "pairedId") }
    }

    static var pairedName: String? {
        get { defaults.string(forKey: "pairedName") }
        set { defaults.set(newValue, forKey: "pairedName") }
    }

    static func bool(_ key: String, default value: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }

    static func set(_ value: Bool, _ key: String) { defaults.set(value, forKey: key) }

    private static var keyURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Orbit", isDirectory: true).appendingPathComponent("pair.key")
    }

    static func saveSecret(_ secret: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? secret.write(to: keyURL, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    }

    static func loadSecret() -> Data? {
        guard let d = try? Data(contentsOf: keyURL), d.count == 32 else { return nil }
        return d
    }

    static func clearPairing() {
        pairedId = nil
        pairedName = nil
        try? FileManager.default.removeItem(at: keyURL)
    }
}

enum Net {
    /// IPv4 addresses on Wi-Fi / Ethernet / tethering interfaces.
    static func localIPv4() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}

enum QR {
    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

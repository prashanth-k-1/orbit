import Foundation
import CryptoKit
import Security

enum OrbitError: Error {
    case closed, badFrame, badHandshake, notPairing, unknownDevice
}

enum OrbitCrypto {
    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "No secure random available")
        return data
    }

    /// HKDF-SHA256(secret, salt = phoneNonce || macNonce, info = "orbit v1") -> 64 bytes.
    static func deriveKeys(secret: Data, clientNonce: Data, serverNonce: Data) -> (c2s: SymmetricKey, s2c: SymmetricKey) {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: clientNonce + serverNonce,
            info: Data("orbit v1".utf8),
            outputByteCount: 64
        )
        let bytes = derived.withUnsafeBytes { Data($0) }
        return (SymmetricKey(data: bytes.prefix(32)), SymmetricKey(data: bytes.suffix(32)))
    }
}

/// AES-256-GCM with an implicit per-direction counter nonce.
final class FrameCipher {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private func nextNonce() throws -> AES.GCM.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        bytes.append(withUnsafeBytes(of: counter.bigEndian) { Data($0) })
        counter += 1
        return try AES.GCM.Nonce(data: bytes)
    }

    func seal(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: nextNonce())
        return box.ciphertext + box.tag
    }

    func open(_ body: Data) throws -> Data {
        guard body.count >= 16 else { throw OrbitError.badFrame }
        let data = Data(body)
        let box = try AES.GCM.SealedBox(nonce: nextNonce(),
                                        ciphertext: data.prefix(data.count - 16),
                                        tag: data.suffix(16))
        return try AES.GCM.open(box, using: key)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension UUID {
    var rawData: Data { withUnsafeBytes(of: uuid) { Data($0) } }

    init?(rawData d: Data) {
        let b = [UInt8](d)
        guard b.count == 16 else { return nil }
        self.init(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                         b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

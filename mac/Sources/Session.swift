import Foundation
import Network

extension NWConnection {
    func receiveExactly(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { cont.resume(throwing: error); return }
                if let data, data.count == count { cont.resume(returning: data); return }
                cont.resume(throwing: OrbitError.closed)
            }
        }
    }

    func sendAsync(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }
}

/// A byte pipe to the phone: Wi-Fi (TCP) or Bluetooth LE (GATT).
protocol LinkTransport: AnyObject {
    func receiveExactly(_ count: Int) async throws -> Data
    /// Queues bytes in call order (order matters: frames are encrypted with a running counter).
    func enqueue(_ data: Data) async throws
    func cancel()
    var remoteHost: String? { get }
    var isBluetooth: Bool { get }
}

final class NWTransport: LinkTransport, @unchecked Sendable {
    let conn: NWConnection
    init(_ conn: NWConnection) { self.conn = conn }

    func receiveExactly(_ count: Int) async throws -> Data { try await conn.receiveExactly(count) }

    func enqueue(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    func cancel() { conn.cancel() }

    var remoteHost: String? {
        if case .hostPort(let host, _) = conn.endpoint { return "\(host)".components(separatedBy: "%").first }
        return nil
    }

    var isBluetooth: Bool { false }
}

enum Frame {
    static let maxSize = 2 * 1024 * 1024

    static func wrap(_ body: Data) -> Data {
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    }

    static func read(_ c: LinkTransport) async throws -> Data {
        let header = try await c.receiveExactly(4)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= maxSize else { throw OrbitError.badFrame }
        return try await c.receiveExactly(length)
    }
}

enum Incoming {
    case json([String: Any])
    case chunk(UUID, Data)
}

/// One authenticated, encrypted connection to the paired phone.
actor PhoneSession {
    nonisolated let transport: LinkTransport
    nonisolated let deviceId: String
    nonisolated let name: String
    private let tx: FrameCipher
    private let rx: FrameCipher

    init(transport: LinkTransport, tx: FrameCipher, rx: FrameCipher, deviceId: String, name: String) {
        self.transport = transport
        self.tx = tx
        self.rx = rx
        self.deviceId = deviceId
        self.name = name
    }

    func send(_ message: [String: Any]) async throws {
        let json = try JSONSerialization.data(withJSONObject: message)
        try await sendPlain(Data([0]) + json)
    }

    func sendChunk(_ id: UUID, _ data: Data) async throws {
        try await sendPlain(Data([1]) + id.rawData + data)
    }

    /// Seal and hand to the socket without leaving the actor, so the
    /// nonce counter order always matches the order on the wire.
    private func sendPlain(_ plain: Data) async throws {
        let frame = Frame.wrap(try tx.seal(plain))
        try await transport.enqueue(frame)
    }

    func read() async throws -> Incoming {
        let body = try await Frame.read(transport)
        let plain = try rx.open(body)
        guard let kind = plain.first else { throw OrbitError.badFrame }
        let rest = Data(plain.dropFirst())
        switch kind {
        case 0:
            guard let obj = try JSONSerialization.jsonObject(with: rest) as? [String: Any] else {
                throw OrbitError.badFrame
            }
            return .json(obj)
        case 1:
            guard rest.count >= 16, let id = UUID(rawData: rest.prefix(16)) else { throw OrbitError.badFrame }
            return .chunk(id, Data(rest.dropFirst(16)))
        default:
            throw OrbitError.badFrame
        }
    }

    nonisolated func close() { transport.cancel() }
}

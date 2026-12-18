import Foundation
import CoreBluetooth

/// Bluetooth Low Energy link to the phone (no pairing needed, like Apple's Continuity).
/// Finds the phone by Orbit's service, writes this Mac's internet state / hotspot
/// commands to it, and carries the full encrypted Orbit link over plain GATT messages
/// (RX writes + TX notifications) when there's no Wi-Fi between the Mac and the phone.
@MainActor
final class BleLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = BleLink()

    static let service = CBUUID(string: "8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d40")   // v2.1 (new id so old Bluetooth caches can't interfere)
    static let services = [service]
    static let stateChar = CBUUID(string: "8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d32")
    static let rxChar = CBUUID(string: "8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d33")
    static let txChar = CBUUID(string: "8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d34")

    private var central: CBCentralManager!
    private var phone: CBPeripheral?
    private var state: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?
    private var link: GattTransport?
    private var linkOpening = false
    private var timer: Timer?
    /// Connected to the phone but its Orbit service wasn't there (it was still starting): retries so far.
    private var serviceMisses = 0

    private(set) var isConnected = false

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main)
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in BleLink.shared.tick() }
        }
        // Signal strength for "lock Mac when I walk away".
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in
                let me = BleLink.shared
                if WalkAway.shared.enabled, me.isConnected, let p = me.phone, p.state == .connected { p.readRSSI() }
            }
        }
    }

    private func tick() {
        guard central.state == .poweredOn else { return }
        if isConnected {
            sendState()
            if rx == nil || tx == nil, let p = phone {
                // Stale Bluetooth info about the phone: reconnect from scratch.
                Diag.log("BLE: phone's service is incomplete, reconnecting")
                central.cancelPeripheralConnection(p)
                return
            }
            openLinkIfNeeded()
        } else if let p = phone, p.state == .connected {
            // Connected, but the phone's Orbit service wasn't found (the app was still starting,
            // e.g. right after an update). Look again; after a few misses, reconnect from scratch.
            serviceMisses += 1
            if serviceMisses >= 3 {
                Diag.log("BLE: still no Orbit service on the phone, reconnecting")
                serviceMisses = 0
                central.cancelPeripheralConnection(p)
            } else {
                Diag.log("BLE: looking for the phone's Orbit service again (\(serviceMisses))")
                p.discoverServices(Self.services)
            }
        } else if phone == nil || phone?.state == .disconnected {
            if central.isScanning { central.stopScan() }   // restart the scan now and then
            scan()
        } else if phone?.state == .connecting, let p = phone {
            Diag.log("BLE: still connecting to the phone, retrying")
            central.cancelPeripheralConnection(p)
            phone = nil
            scan()
        }
    }

    private func scan() {
        guard central.state == .poweredOn, !central.isScanning else { return }
        central.scanForPeripherals(withServices: Self.services, options: nil)
        // The scan is restarted every 15 s while the phone isn't found (its Bluetooth off / out of range).
        // Log only the start of a search, then once every 10 min (Dec 18: these lines were half the log).
        if searchStarted == nil {
            searchStarted = Date()
            lastSearchLog = Date()
            Diag.log("BLE: looking for the phone")
        } else if let l = lastSearchLog, Date().timeIntervalSince(l) >= 600, let s = searchStarted {
            lastSearchLog = Date()
            Diag.log("BLE: still looking for the phone (\(Int(Date().timeIntervalSince(s) / 60)) min)")
        }
    }

    /// When the current search for the phone began (nil = not searching), for quieter logs.
    private var searchStarted: Date?
    private var lastSearchLog: Date?

    // MARK: Sending

    func sendState() {
        let s = LinkServer.shared.internetState
        sendCommand(s)
    }

    func sendCommand(_ c: Character) {
        guard let p = phone, let ch = state, let byte = c.asciiValue else { return }
        p.writeValue(Data([byte]), for: ch, type: .withoutResponse)
    }

    /// Soon after the Wi-Fi link drops.
    func kick() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { BleLink.shared.tick() }
    }

    /// No Wi-Fi link → subscribe to TX; the phone starts an Orbit session over the pipe.
    private func openLinkIfNeeded() {
        if let l = link, !LinkServer.shared.viaBluetooth, LinkServer.shared.status != .connected, !linkOpening,
           Date().timeIntervalSince(l.openedAt) > 20 {
            Diag.log("BLE: data pipe never became a session (\(l.stats)), retrying")
            l.cancel(); link = nil        // previous attempt never became a session: retry
            if let p = phone, let tx, tx.isNotifying { p.setNotifyValue(false, for: tx); return }
        }
        guard link == nil, !linkOpening, let p = phone, let rx, let tx,
              LinkServer.shared.status != .connected else { return }
        linkOpening = true
        Diag.log("BLE: opening data pipe (max \(p.maximumWriteValueLength(for: .withoutResponse)) bytes per message)")
        let t = GattTransport(peripheral: p, rx: rx)
        t.onClosed = {
            DispatchQueue.main.async {
                let me = BleLink.shared
                if me.link === t { me.link = nil }
            }
        }
        link = t
        p.setNotifyValue(true, for: tx)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { BleLink.shared.linkOpening = false }
    }

    func closeLinkChannel() {
        if let p = phone, let tx, tx.isNotifying { p.setNotifyValue(false, for: tx) }
        link?.cancel()
        link = nil
    }

    // MARK: CBCentralManagerDelegate

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let s = central.state
        Task { @MainActor in
            Diag.log("BLE: Mac Bluetooth state \(s.rawValue) (5 = on, 3 = not allowed for Orbit)")
            if s == .poweredOn { BleLink.shared.scan() }
            else {
                // Mac Bluetooth off (lid closed / sleep): forget the old pipe and phone, so waking up starts clean
                // (Nov 14: a pipe from before sleep was still waiting after wake-up).
                let me = BleLink.shared
                me.reset()
                me.phone = nil
                me.searchStarted = nil   // after wake-up, log the new search once
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            let me = BleLink.shared
            guard me.phone == nil || me.phone?.state == .disconnected else { return }
            Diag.log("BLE: found phone (signal \(RSSI))")
            me.searchStarted = nil
            me.central.stopScan()
            me.phone = peripheral
            peripheral.delegate = me
            me.central.connect(peripheral, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            Diag.log("BLE: connected to phone")
            peripheral.discoverServices(Self.services)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            Diag.log("BLE: connect failed: \(error?.localizedDescription ?? "?")")
            BleLink.shared.reset()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            Diag.log("BLE: disconnected (\(error?.localizedDescription ?? "normal"))")
            WalkAway.shared.lost()
            let me = BleLink.shared
            me.reset()
            // Reconnect automatically when it's back in range.
            me.phone = peripheral
            me.central.connect(peripheral, options: nil)
        }
    }

    private func reset() {
        isConnected = false
        state = nil
        rx = nil
        tx = nil
        link?.cancel()
        link = nil
        linkOpening = false
        if phone?.state != .connecting { phone = nil }
    }

    // MARK: CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            let all = peripheral.services ?? []
            guard let svc = all.first(where: { $0.uuid == Self.service }) else {
                Diag.log("BLE: phone has no Orbit service (phone app not updated?)")
                return
            }
            peripheral.discoverCharacteristics([Self.stateChar, Self.rxChar, Self.txChar], for: svc)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        Task { @MainActor in
            let me = BleLink.shared
            for c in service.characteristics ?? [] {
                if c.uuid == Self.stateChar { me.state = c }
                if c.uuid == Self.rxChar { me.rx = c }
                if c.uuid == Self.txChar { me.tx = c }
            }
            Diag.log("BLE: phone offers \((service.characteristics ?? []).map { String($0.uuid.uuidString.suffix(2)) })")
            guard me.state != nil else { return }
            me.isConnected = true
            me.serviceMisses = 0
            Diag.log("BLE: ready\(me.rx == nil ? " (phone app is older: no data pipe yet)" : "")")
            me.sendState()
            me.openLinkIfNeeded()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        let on = characteristic.isNotifying
        Task { @MainActor in
            let me = BleLink.shared
            me.linkOpening = false
            guard characteristic.uuid == Self.txChar else { return }
            if let error {
                Diag.log("BLE: data pipe failed: \(error.localizedDescription)")
                me.link?.cancel(); me.link = nil
                return
            }
            if on, let t = me.link {
                Diag.log("BLE: data pipe open")
                LinkServer.shared.accept(t)
            } else if !on {
                if let l = me.link { Diag.log("BLE: data pipe closed (\(l.stats))") }
                me.link?.cancel(); me.link = nil
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard characteristic.uuid.uuidString.lowercased() == "8f6b3a1e-6c1d-4b8e-9a2f-0b5e1c7a4d34", let d = characteristic.value, !d.isEmpty else { return }
        let data = Data(d)
        Task { @MainActor in BleLink.shared.link?.deliver(data) }
    }

    /// The phone's Orbit app restarted (e.g. after an update): forget the old pipe and rediscover.
    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        Task { @MainActor in
            let me = BleLink.shared
            Diag.log("BLE: phone's Bluetooth service changed, refreshing")
            me.link?.cancel(); me.link = nil
            me.rx = nil; me.tx = nil; me.state = nil
            me.linkOpening = false
            peripheral.discoverServices(Self.services)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let v = RSSI.intValue
        guard error == nil else { return }
        Task { @MainActor in WalkAway.shared.rssi(v) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let uuid = characteristic.uuid
        Task { @MainActor in
            guard uuid == BleLink.rxChar else { return }
            BleLink.shared.link?.wrote(error: error)
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        Task { @MainActor in BleLink.shared.link?.drain() }
    }
}

/// Orbit's encrypted session over GATT: writes to RX go to the phone, TX notifications come back.
final class GattTransport: LinkTransport, @unchecked Sendable {
    private let peripheral: CBPeripheral
    private let rx: CBCharacteristic
    var onClosed: (() -> Void)?

    private let lock = NSLock()
    private var buffer = Data()
    private var waiter: (count: Int, cont: CheckedContinuation<Data, Error>)?
    private var outbox = Data()
    private var closed = false
    private var bytesIn = 0
    private var bytesOut = 0
    let openedAt = Date()

    /// For the log: how much went through the pipe each way.
    var stats: String {
        lock.lock(); defer { lock.unlock() }
        return "phone→Mac \(bytesIn) bytes, Mac→phone \(bytesOut) bytes, queued \(outbox.count)"
    }

    var remoteHost: String? { nil }
    var isBluetooth: Bool { true }

    init(peripheral: CBPeripheral, rx: CBCharacteristic) {
        self.peripheral = peripheral
        self.rx = rx
    }

    func receiveExactly(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            if let ready = take(count, orWait: cont) { cont.resume(returning: ready) }
        }
    }

    private func take(_ count: Int, orWait cont: CheckedContinuation<Data, Error>) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if buffer.count >= count {
            let d = Data(buffer.prefix(count))
            buffer.removeFirst(count)
            return d
        }
        if closed {
            DispatchQueue.global().async { cont.resume(throwing: OrbitError.closed) }
            return nil
        }
        waiter = (count, cont)
        return nil
    }

    func enqueue(_ data: Data) async throws {
        guard push(data) else { throw OrbitError.closed }
        DispatchQueue.main.async { self.drain() }
    }

    private func push(_ data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if closed { return false }
        outbox.append(data)
        return true
    }

    /// Waiting for the phone to confirm a write sent "with response" (fallback, see drain()).
    private var awaitingResponse = false
    private var blockedSince: Date?
    private var loggedBlocked = false

    /// Main thread only: send as many messages as Bluetooth will take right now.
    /// macOS only says "ready" (peripheralIsReady) after a refused write, so if it isn't ready
    /// this checks again shortly, and after 0.3 s sends the next piece as a confirmed write
    /// (those don't depend on "ready"); the phone's confirmation continues the queue.
    func drain() {
        guard peripheral.state == .connected, !awaitingResponse else { return }
        let size = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse))
        while peripheral.canSendWriteWithoutResponse {
            guard let chunk = nextChunk(size) else { blockedSince = nil; return }
            blockedSince = nil
            peripheral.writeValue(chunk, for: rx, type: .withoutResponse)
        }
        lock.lock(); let pending = !outbox.isEmpty && !closed; lock.unlock()
        guard pending else { return }
        let since = blockedSince ?? Date()
        blockedSince = since
        if Date().timeIntervalSince(since) > 0.3 {
            if !loggedBlocked {
                loggedBlocked = true
                Diag.log("BLE: Mac isn't allowed to send quick writes right now; using confirmed writes")
            }
            // One ATT message (no multi-part "long write", which the phone doesn't handle).
            if let chunk = nextChunk(min(size, 512)) {
                awaitingResponse = true
                peripheral.writeValue(chunk, for: rx, type: .withResponse)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.drain() }
    }

    private func nextChunk(_ size: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        if outbox.isEmpty || closed { return nil }
        let chunk = Data(outbox.prefix(size))
        outbox.removeFirst(chunk.count)
        bytesOut += chunk.count
        return chunk
    }

    /// Main thread: the phone confirmed a "with response" write.
    func wrote(error: Error?) {
        awaitingResponse = false
        if let error { Diag.log("BLE: confirmed write failed: \(error.localizedDescription)"); cancel(); return }
        drain()
    }

    func deliver(_ d: Data) {
        lock.lock()
        buffer.append(d)
        bytesIn += d.count
        var ready: (CheckedContinuation<Data, Error>, Data)?
        if let w = waiter, buffer.count >= w.count {
            ready = (w.cont, Data(buffer.prefix(w.count)))
            buffer.removeFirst(w.count)
            waiter = nil
        }
        lock.unlock()
        if let r = ready { r.0.resume(returning: r.1) }
    }

    func cancel() {
        lock.lock()
        let w = waiter
        waiter = nil
        let was = closed
        closed = true
        lock.unlock()
        w?.cont.resume(throwing: OrbitError.closed)
        if !was { onClosed?() }
    }
}

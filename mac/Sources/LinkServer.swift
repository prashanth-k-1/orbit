import Foundation
import Network
import AppKit
import ImageIO
import ServiceManagement

@MainActor
final class LinkServer: ObservableObject {
    static let shared = LinkServer()
    static let port: UInt16 = 47823
    static let serviceType = "_orbit._tcp"
    static let macName = Host.current().localizedName ?? "Mac"

    enum Status { case unpaired, waiting, connected }

    @Published private(set) var status: Status = .unpaired
    @Published private(set) var phoneName: String?
    @Published private(set) var battery: Int?
    @Published private(set) var charging = false
    @Published private(set) var pairingQR: NSImage?
    @Published private(set) var transfer: Transfer?
    @Published private(set) var phoneIP: String?
    /// True while the only link to the phone is Bluetooth (no Wi-Fi between them).
    @Published private(set) var viaBluetooth = false
    private var pendingFiles: [(url: URL, kind: String?)] = []
    @Published private(set) var hotspotOn = false
    /// Phone lock state as last reported by the phone (or set by our own lock/unlock).
    @Published var phoneLocked = true
    /// Phone quick settings (Control Center), as last reported by the phone.
    @Published var cc = PhoneControls()
    /// When the sound mode last changed (from the phone or a Mac button): the Sound picker ignores
    /// what it reports right after, because redrawing it echoed old values back (seen Nov 25).
    var ringerChangedAt = Date.distantPast

    /// From the Sound picker in "See all": only a real choice, not a redraw echo.
    func ringerFromPicker(_ mode: String) {
        guard mode != cc.ringer, Date().timeIntervalSince(ringerChangedAt) > 1.5 else {
            Diag.log("control center: ignored sound picker echo (\(mode))")
            return
        }
        ccSet("ringer", mode: mode)
    }
    private var incomingKind: [UUID: String] = [:]
    /// Phone screenshots come to the Mac automatically.
    @Published var phoneScreenshots: Bool = Store.bool("phoneScreenshots", default: true) {
        didSet { Store.set(phoneScreenshots, "phoneScreenshots"); send(["t": "shots", "on": phoneScreenshots]) }
    }
    /// 'X' no internet, 'P' using the phone's hotspot, 'N' other internet.
    private(set) var internetState: Character = "N"

    @Published var autoClipboard: Bool { didSet { Store.set(autoClipboard, "autoClipboard") } }
    @Published var showNotifications: Bool { didSet { Store.set(showNotifications, "showNotifications") } }
    @Published var openAtLogin: Bool {
        didSet {
            guard openAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if openAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                openAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    private var listener: NWListener?
    private var session: PhoneSession?
    private var pendingSecret: Data?
    nonisolated let netQueue = DispatchQueue(label: "orbit.net", qos: .userInitiated)
    private let pathMonitor = NWPathMonitor()
    private let clipboard = ClipboardSync()
    private let files = FileReceiver()
    private var started = false
    private var lastHeard = Date()
    private var pendingInstall: URL?

    private init() {
        autoClipboard = Store.bool("autoClipboard", default: true)
        showNotifications = Store.bool("showNotifications", default: true)
        openAtLogin = SMAppService.mainApp.status == .enabled
        if Store.pairedId != nil {
            status = .waiting
            phoneName = Store.pairedName
        }
    }

    var isPaired: Bool { Store.pairedId != nil }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true

        Notifier.shared.setup()
        Notifier.shared.onReply = { [weak self] key, text in
            self?.send(["t": "notif_reply", "key": key, "text": text])
        }
        Notifier.shared.onSmsReply = { [weak self] address, text in
            self?.send(["t": "sms_send", "address": address, "text": text])
        }
        Notifier.shared.onCallAction = { [weak self] action in
            self?.send(["t": action == "answer" ? "call_answer" : "call_end"])
            Notifier.shared.removeCall()
        }
        Notifier.shared.onDismiss = { [weak self] key in
            self?.send(["t": "notif_dismiss", "key": key])
        }

        clipboard.onLocalImageOrFile = { [weak self] url in
            guard let self, self.autoClipboard, !SleepMode.shared.sleeping, !PrivateMode.shared.on else { return }
            self.sendFiles([url], kind: "clip")
        }
        clipboard.onLocalCopy = { [weak self] text in
            ClipHistory.shared.add(text, fromPhone: false)
            guard let self, self.autoClipboard, !SleepMode.shared.sleeping, !PrivateMode.shared.on else { return }
            self.send(["t": "clip", "text": text])
        }
        clipboard.start()

        pathMonitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            let gateways: [String] = path.gateways.compactMap {
                if case .hostPort(let host, _) = $0 { return "\(host)".components(separatedBy: "%").first }
                return nil
            }
            Task { @MainActor in
                let ls = LinkServer.shared
                ls.sendHosts()
                if !online { ls.internetState = "X" }
                else if let ip = ls.phoneIP ?? UserDefaults.standard.string(forKey: "lastPhoneIP"),
                        gateways.contains(ip) || WiFiJoiner.shared.onPhoneHotspot {
                    ls.internetState = "P"
                    WiFiJoiner.shared.rememberHotspot()
                }
                else { ls.internetState = "N" }
                BleLink.shared.sendState()
                // Mac lost its network while the link ran over the phone's hotspot: switch to
                // Bluetooth now instead of waiting a minute for the old link to time out.
                if !online, let cur = ls.session, !cur.transport.isBluetooth {
                    Diag.log("network gone: switching the link to Bluetooth now")
                    cur.close()
                }
            }
        }
        pathMonitor.start(queue: netQueue)

        startListener()
        BleLink.shared.start()
        LockWatcher.shared.start()
        WiFiJoiner.shared.start()
    }

    private func startListener() {
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true            // send taps immediately, don't batch small packets
            let params = NWParameters(tls: nil, tcp: tcp)
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            listener.service = NWListener.Service(name: Self.macName, type: Self.serviceType)
            let queue = netQueue
            listener.newConnectionHandler = { conn in
                conn.start(queue: queue)
                Task { @MainActor in LinkServer.shared.accept(NWTransport(conn)) }
            }
            listener.stateUpdateHandler = { state in
                if case .failed = state {
                    Task { @MainActor in LinkServer.shared.restartListener() }
                }
            }
            listener.start(queue: netQueue)
            self.listener = listener
        } catch {
            restartListener()
        }
    }

    private func restartListener() {
        listener?.cancel()
        listener = nil
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            startListener()
        }
    }

    // MARK: Connections

    /// A new link from the phone, over Wi-Fi or Bluetooth.
    func accept(_ conn: LinkTransport) {
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            if let g = conn as? GattTransport { Diag.log("BLE: handshake timed out after 10 s (\(g.stats))") }
            conn.cancel()
        }
        Task {
            do {
                let (s, pairing) = try await handshake(conn)
                watchdog.cancel()
                if pairing, let secret = pendingSecret {
                    Store.pairedId = s.deviceId
                    Store.pairedName = s.name
                    Store.saveSecret(secret)
                    pendingSecret = nil
                    pairingQR = nil
                    Notifier.shared.showInfo("Phone paired", "\(s.name) is now linked to this Mac.")
                }
                await run(s)
            } catch {
                watchdog.cancel()
                if let g = conn as? GattTransport { Diag.log("BLE: handshake failed: \(error) (\(g.stats))") }
                conn.cancel()
            }
        }
    }

    private func handshake(_ conn: LinkTransport) async throws -> (PhoneSession, Bool) {
        let helloData = try await Frame.read(conn)
        guard let hello = try JSONSerialization.jsonObject(with: helloData) as? [String: Any],
              hello["t"] as? String == "hello",
              let mode = hello["mode"] as? String,
              let dev = hello["dev"] as? String,
              let nonceText = hello["nonce"] as? String,
              let clientNonce = Data(base64Encoded: nonceText), clientNonce.count == 16
        else { throw OrbitError.badHandshake }

        let pairing = mode == "pair"
        let secret: Data
        if pairing {
            guard let pending = pendingSecret else { throw OrbitError.notPairing }
            secret = pending
        } else {
            guard dev == Store.pairedId, let stored = Store.loadSecret() else { throw OrbitError.unknownDevice }
            secret = stored
        }

        let serverNonce = OrbitCrypto.randomBytes(16)
        let reply: [String: Any] = ["t": "hello", "v": 1, "dev": Store.macId,
                                    "name": Self.macName, "nonce": serverNonce.base64EncodedString()]
        try await conn.enqueue(Frame.wrap(try JSONSerialization.data(withJSONObject: reply)))

        let keys = OrbitCrypto.deriveKeys(secret: secret, clientNonce: clientNonce, serverNonce: serverNonce)
        if pairing && conn.isBluetooth { throw OrbitError.notPairing }   // pair over Wi-Fi only
        let s = PhoneSession(transport: conn, tx: FrameCipher(key: keys.s2c), rx: FrameCipher(key: keys.c2s),
                             deviceId: dev, name: hello["name"] as? String ?? "Android")

        guard case .json(let first) = try await s.read(), first["t"] as? String == "auth" else {
            throw OrbitError.badHandshake
        }
        try await s.send(["t": "auth"])
        return (s, pairing)
    }

    private func run(_ s: PhoneSession) async {
        // Prefer Wi-Fi: a Bluetooth link never replaces a working Wi-Fi link.
        if s.transport.isBluetooth, let current = session, !current.transport.isBluetooth {
            s.close()
            return
        }
        session?.close()
        files.cancelAll()
        session = s
        status = .connected
        phoneName = s.name
        viaBluetooth = s.transport.isBluetooth
        Diag.log("link up via \(s.transport.isBluetooth ? "Bluetooth" : "Wi-Fi") \(s.transport.remoteHost ?? "")")
        send(["t": "shots", "on": phoneScreenshots])
        send(["t": "sleep", "on": SleepMode.shared.sleeping])
        phoneIP = s.transport.isBluetooth ? nil : s.transport.remoteHost
        if let ip = phoneIP { UserDefaults.standard.set(ip, forKey: "lastPhoneIP") }
        if !s.transport.isBluetooth {
            BleLink.shared.closeLinkChannel()
            runPendingWiFiActions()
        }
        send(["t": "hotspot_query"])
        PayMode.shared.query()
        sendHosts()
        if let apk = pendingInstall {
            pendingInstall = nil
            sendFiles([apk], install: true)
        }

        // The phone pings every 60 s; drop the link if nothing arrives for 150 s.
        lastHeard = Date()
        let idleWatch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Date().timeIntervalSince(lastHeard) > 150 { s.close() }
            }
        }

        do {
            while true {
                let message = try await s.read()
                lastHeard = Date()
                handle(message, from: s)
            }
        } catch {
            s.close()
        }
        idleWatch.cancel()

        if session === s {
            Diag.log("link down (\(s.transport.isBluetooth ? "Bluetooth" : "Wi-Fi"))")
            PhoneNowPlaying.shared.clear()
            PhoneInfoModel.shared.clear()
            BleLink.shared.kick()
            phoneIP = nil
            viaBluetooth = false
            session = nil
            files.cancelAll()
            transfer = nil
            battery = nil
            status = isPaired ? .waiting : .unpaired
        }
    }

    private func handle(_ incoming: Incoming, from s: PhoneSession) {
        switch incoming {
        case .chunk(let id, let data):
            if let t = files.write(id: id, data: data) { transfer = t }

        case .json(let m):
            switch m["t"] as? String {
            case "ping":
                Task { try? await s.send(["t": "pong"]) }
            case "status":
                let wasLevel = battery
                let wasCharging = charging
                battery = m["battery"] as? Int
                charging = m["charging"] as? Bool ?? false
                // Battery alerts: low (once at 20% and 10%) and fully charged.
                if let b = battery, let was = wasLevel {
                    if !charging, (b <= 20 && was > 20) || (b <= 10 && was > 10) {
                        Notifier.shared.showInfo("Phone battery low", "\(b)% left on \(phoneName ?? "your phone").")
                    }
                    BatteryCare.check(level: b, was: was, charging: charging)
                    if charging, wasCharging, b >= 100, was < 100 {
                        Notifier.shared.showInfo("Phone charged", "\(phoneName ?? "Your phone") is at 100%. You can unplug it.")
                    }
                }
                if let name = m["name"] as? String { phoneName = name }
            case "clip":
                if let text = m["text"] as? String, !text.isEmpty {
                    clipboard.setFromPhone(text)   // silent, like Universal Clipboard
                    ClipHistory.shared.add(text, fromPhone: true)
                }
            case "url":
                if let text = m["url"] as? String { Links.open(text) }
            case "file_offer":
                if let idText = m["id"] as? String, let id = UUID(uuidString: idText),
                   let name = m["name"] as? String {
                    transfer = files.begin(id: id, name: name, size: m["size"] as? Int ?? 0)
                    incomingKind[id] = m["kind"] as? String
                }
            case "file_end":
                if let idText = m["id"] as? String, let id = UUID(uuidString: idText),
                   let url = files.finish(id: id) {
                    transfer = nil
                    ReceivedFiles.shared.reload()
                    let kind = incomingKind.removeValue(forKey: id) ?? ""
                    if kind == "clip" {
                        // Copied on the phone: ready to paste on the Mac.
                        clipboard.setFromPhone(file: url)
                        let ext = url.pathExtension.lowercased()
                        if ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext) {
                            ClipHistory.shared.addImage(copyingFrom: url, fromPhone: true)
                        }
                        ReceivedFiles.shared.reload()
                    } else if kind.hasPrefix("gallery:"), let gid = Int64(kind.dropFirst(8)) {
                        // A photo you dragged out or copied from the Photos window.
                        if !PhoneGallery.shared.arrived(gid, url) { Notifier.shared.showFile(url) }
                    } else if kind == "screenshot" {
                        // Phone screenshot: straight to the Mac's clipboard (and Clipboard history), not Received.
                        ClipHistory.shared.addImage(movingFrom: url, fromPhone: true)
                        ReceivedFiles.shared.reload()
                        Diag.log("screenshot from phone copied to clipboard")
                        Notifier.shared.showInfo("Screenshot from your phone", "Copied. Paste it anywhere.")
                    } else {
                        Notifier.shared.showFile(url)
                    }
                }
            case "file_cancel":
                if let idText = m["id"] as? String, let id = UUID(uuidString: idText) {
                    files.cancel(id)
                    transfer = nil
                }
            case "notif_removed":
                if let key = m["key"] as? String { NotifHistory.shared.removed(key); Notifier.shared.remove(key: key) }
            case "notif":
                guard let key = m["key"] as? String else { return }
                if m["sms"] as? Bool == true {
                    // A text, seen through the Messages app's notification.
                    Comms.shared.smsFromNotification(key: key, name: m["title"] as? String ?? "",
                                                     body: m["text"] as? String ?? "", canReply: m["canReply"] as? Bool ?? false,
                                                     pkg: m["pkg"] as? String ?? "")
                    return
                }
                let pkg = m["pkg"] as? String ?? ""
                NotificationApps.shared.seen(pkg: pkg, name: m["app"] as? String ?? pkg)
                if NotificationApps.shared.isMuted(pkg) { return }
                NotifHistory.shared.add(key: key, app: m["app"] as? String ?? "Phone", title: m["title"] as? String ?? "",
                                        text: m["text"] as? String ?? "", canReply: m["canReply"] as? Bool ?? false, pkg: pkg)
                guard showNotifications else { return }
Island.shared.notify(app: m["app"] as? String ?? "Phone", title: m["title"] as? String ?? "",
                                     text: m["text"] as? String ?? "", key: key, canReply: m["canReply"] as? Bool ?? false, pkg: pkg)
            case "diag":
                Diag.log("[phone] " + (m["m"] as? String ?? ""))
            case "remote":
                MacRemote.handle(m)
            case "sms_threads", "sms_list", "sms_new", "sms_sent", "sms_deleted", "calls_list", "contacts", "call_state", "call_photo", "call_error", "call_audio":
                Comms.shared.handle(m)
            case "location":
                FindPhone.shared.handle(m)
            case "phone_info":
                PhoneInfoModel.shared.handle(m)
            case "media":
                PhoneNowPlaying.shared.handle(m)
            case "pay_state":
                PayMode.shared.handle(m)
            case "signal_spots":
                SignalSpots.shared.handle(m)
            case "gallery_list", "gallery_thumbs", "gallery_deleted":
                PhoneGallery.shared.handle(m)
            case "wifi_list", "bt_list", "panel_result":
                PhonePanels.shared.handle(m)
            case "apps_list", "app_icons":
                PhoneApps.shared.handle(m)
            case "cc_state":
                let before = cc.ringer
                cc = PhoneControls(m)
                if cc.ringer != before { ringerChangedAt = Date() }
                if let err = m["err"] as? String, !err.isEmpty { Notifier.shared.showInfo("Phone", err) }
            case "lock_state":
                phoneLocked = m["locked"] as? Bool ?? true
            case "hotspot_state":
                let wasOn = hotspotOn
                hotspotOn = m["on"] as? Bool ?? false
                Diag.log("hotspot_state \(m)")
                // Hotspot just went off while our Wi-Fi link runs over it: switch to Bluetooth right away.
                if wasOn, !hotspotOn, !s.transport.isBluetooth, internetState != "N" {
                    Diag.log("hotspot off: switching the link to Bluetooth now")
                    let old = s
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { old.close() }
                }
                if let msg = m["msg"] as? String, !msg.isEmpty {
                    Notifier.shared.showInfo("Hotspot", msg)
                }
            case "unpair":
                forgetPhone()
            default:
                break
            }
        }
    }

    // MARK: Actions

    func send(_ message: [String: Any]) {
        guard let s = session else { return }
        Task { try? await s.send(message) }
    }

    func sendHosts() {
        send(["t": "hosts", "hosts": Net.localIPv4(), "name": Self.macName])
    }

    func ringPhone() {
        ActivityLog.add("Rang the phone")
        if status == .connected {
            send(["t": "ring"])
        } else if BleLink.shared.isConnected {
            BleLink.shared.sendCommand("R")       // basic Bluetooth only: still rings
        }
    }

    /// Lock the phone now.
    func lockPhone(reason: String) {
        guard status == .connected else { return }
        ActivityLog.add("Locked the phone (\(reason))")
        send(["t": "lock_phone"])
        phoneLocked = true
    }

    /// Control Center: ask the phone for its current quick settings.
    func ccQuery() { if status == .connected { send(["t": "cc_query"]) } }

    /// Control Center: change one phone setting (shown right away, confirmed by the phone).
    func ccSet(_ key: String, on: Bool? = nil, mode: String? = nil, value: Double? = nil) {
        guard status == .connected else { return }
        var m: [String: Any] = ["t": "cc_set", "key": key]
        if let on { m["on"] = on; cc.set(key, on) }
        if let mode { m["mode"] = mode; cc.ringer = mode; if key == "ringer" { ringerChangedAt = Date() } }
        if let value { m["value"] = value }
        Diag.log("control center: \(key) \(on.map { "\($0)" } ?? mode ?? value.map { String(format: "%.2f", $0) } ?? "")")
        send(m)
    }

    /// Lock button: locks the phone (unlocking from the Mac was removed Nov 25).
    func toggleLock() {
        lockPhone(reason: "from Mac")
    }


    func sendClipboard() {
        if let text = clipboard.currentText() { send(["t": "clip", "text": text]) }
    }

    func chooseFiles() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Send"
        if panel.runModal() == .OK { sendFiles(panel.urls) }
    }

    /// Sends a freshly built Orbit APK; the phone installs it by itself.
    func installOnPhone(_ apk: URL) {
        if status == .connected {
            Diag.log("phone update: sending \(apk.lastPathComponent) (\(viaBluetooth ? "waits for Wi-Fi" : "Wi-Fi"))")
            sendFiles([apk], install: true)
        } else {
            Diag.log("phone update: phone not connected, will send when it connects")
            pendingInstall = apk
            Notifier.shared.showInfo("Phone update ready", "It will be sent as soon as your phone connects.")
        }
    }

    /// Files need Wi-Fi: if we're only on Bluetooth, keep them until the phone's hotspot is on
    /// (Orbit can't switch it on from the Mac since Nov 25) and join it when it appears.
    func needWiFi(files: [URL] = [], kind: String? = nil) {
        pendingFiles += files.map { (url: $0, kind: kind) }
        if kind == nil { Notifier.shared.showInfo("Files need Wi-Fi", "Turn on your phone's hotspot; they'll send by themselves.") }
        Task { await WiFiJoiner.shared.joinPhoneHotspot() }
    }

    private func runPendingWiFiActions() {
        if !pendingFiles.isEmpty {
            let f = pendingFiles
            pendingFiles = []
            for (kind, group) in Dictionary(grouping: f, by: { $0.kind ?? "" }) {
                sendFiles(group.map(\.url), kind: kind.isEmpty ? nil : kind)
            }
        }
    }

    func sendFiles(_ urls: [URL], install: Bool = false, kind: String? = nil) {
        guard let s = session else { return }
        if s.transport.isBluetooth && !install && kind != nil {
            return   // clipboard items: Wi-Fi only
        }
        if s.transport.isBluetooth && !install {
            needWiFi(files: urls)
            return
        }
        Task {
            for original in urls {
                // iPhone/Mac HEIC photos: many Android galleries show only the small preview inside a HEIC,
                // so it looks blurry on the phone. Send a full-size, high-quality JPEG instead.
                let url = (install || kind != nil) ? original : (Self.phoneFriendly(original) ?? original)
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                      values.isDirectory != true,
                      let handle = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? handle.close() }
                let size = values.fileSize ?? 0
                let id = UUID()
                let name = url.lastPathComponent
                transfer = Transfer(name: name, progress: 0, incoming: false)
                do {
                    var offer: [String: Any] = ["t": "file_offer", "id": id.uuidString, "name": name, "size": size,
                                                "install": install]
                    if let kind { offer["kind"] = kind }
                    try await s.send(offer)
                    var sent = 0
                    while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                        try await s.sendChunk(id, chunk)
                        sent += chunk.count
                        transfer = Transfer(name: name, progress: size > 0 ? Double(sent) / Double(size) : 0,
                                            incoming: false)
                    }
                    try await s.send(["t": "file_end", "id": id.uuidString])
                } catch {
                    break
                }
            }
            transfer = nil
        }
    }

    /// HEIC/HEIF → JPEG at full resolution (quality 0.95, photo details and rotation kept). nil = not needed or failed.
    static func phoneFriendly(_ url: URL) -> URL? {
        guard ["heic", "heif"].contains(url.pathExtension.lowercased()),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-send", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".jpg")
        try? FileManager.default.removeItem(at: out)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(dest, src, CGImageSourceGetPrimaryImageIndex(src),
                                             [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        Diag.log("send: \(url.lastPathComponent) → JPEG for the phone")
        return out
    }

    func startPairing() {
        let secret = OrbitCrypto.randomBytes(32)
        pendingSecret = secret
        var c = URLComponents()
        c.scheme = "orbit"
        c.host = "pair"
        c.queryItems = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "id", value: Store.macId),
            URLQueryItem(name: "n", value: Self.macName),
            URLQueryItem(name: "p", value: String(Self.port)),
            URLQueryItem(name: "h", value: Net.localIPv4().joined(separator: ",")),
            URLQueryItem(name: "k", value: secret.base64URL),
        ]
        pairingQR = c.string.flatMap { QR.image(for: $0) }
    }

    func cancelPairing() {
        pendingSecret = nil
        pairingQR = nil
    }

    func unpair() {
        send(["t": "unpair"])
        let s = session
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            s?.close()
        }
        forgetPhone()
    }

    private func forgetPhone() {
        Store.clearPairing()
        session?.close()
        session = nil
        phoneName = nil
        battery = nil
        transfer = nil
        status = .unpaired
    }

    func openReceivedFolder() {
        try? FileManager.default.createDirectory(at: FileReceiver.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(FileReceiver.folder)
    }
}


/// Snapshot of the phone's quick settings.
struct PhoneControls {
    var known = false
    var wifi = false, data = false, bt = false, loc = false
    var dnd = false, saver = false, torch = false
    var ringer = "normal"
    var vol = 0.5, bright = 0.5

    init() {}
    init(_ m: [String: Any]) {
        known = true
        wifi = m["wifi"] as? Bool ?? false
        data = m["data"] as? Bool ?? false
        bt = m["bt"] as? Bool ?? false
        loc = m["loc"] as? Bool ?? false
        dnd = m["dnd"] as? Bool ?? false
        saver = m["saver"] as? Bool ?? false
        torch = m["torch"] as? Bool ?? false
        ringer = m["ringer"] as? String ?? "normal"
        vol = (m["vol"] as? NSNumber)?.doubleValue ?? 0.5
        bright = (m["bright"] as? NSNumber)?.doubleValue ?? 0.5
    }

    mutating func set(_ key: String, _ on: Bool) {
        switch key {
        case "wifi": wifi = on
        case "data": data = on
        case "bt": bt = on
        case "loc": loc = on
        case "dnd": dnd = on
        case "saver": saver = on
        case "torch": torch = on
        default: break
        }
    }
}

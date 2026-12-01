import AppKit
import ApplicationServices

// "Orbit Window Helper": keeps other apps' windows below Orbit's notch pill.
// A separate tiny app ON PURPOSE: macOS ties the Accessibility permission to the exact build, and Orbit
// itself is rebuilt often. This helper is only rebuilt when this file changes, so the permission, given
// once, stays. Orbit starts it at launch and it quits with Orbit.
// It also does Orbit's typing/clicking (Nov 17): code auto-fill and "phone as Mac remote". Orbit asks over a
// distributed notification carrying a secret token from a 0600 file only this user can read, so other apps
// can't make it type or click.

let orbitID = "app.orbit.mac" as CFString

func log(_ text: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    let line = "\(f.string(from: Date())) notch helper: \(text)\n"
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/orbit/logs/orbit.log")
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
}

final class Helper: NSObject, NSApplicationDelegate {
    var observer: AXObserver?
    var appElement: AXUIElement?
    var watchingPid: pid_t = 0
    var work: DispatchWorkItem?
    var trusted = false
    var moved = 0

    var enabled: Bool {
        CFPreferencesAppSynchronize(orbitID)
        return (CFPreferencesCopyAppValue("keepBelowNotch" as CFString, orbitID) as? Bool) ?? true
    }
    var orbitRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: orbitID as String).isEmpty }

    func applicationDidFinishLaunching(_ n: Notification) {
        if !AXIsProcessTrusted() {
            if !UserDefaults.standard.bool(forKey: "asked") {
                UserDefaults.standard.set(true, forKey: "asked")
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
            log("waiting for Accessibility (Privacy & Security › Accessibility › Orbit Window Helper)")
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.attachFront() }
        ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.soon() }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("app.orbit.input"), object: nil,
                                                            queue: .main) { n in Input.shared.handle(n.userInfo) }
        tick()
    }

    func tick() {
        if !orbitRunning { log("Orbit quit, quitting"); NSApp.terminate(nil) }
        let now = AXIsProcessTrusted()
        if now && !trusted { log("Accessibility allowed, keeping windows below the notch") }
        trusted = now
        if trusted && watchingPid == 0 { attachFront() }
    }

    func detach() {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode) }
        observer = nil; appElement = nil; watchingPid = 0
    }

    func attachFront() {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        if pid == watchingPid { soon(); return }
        detach()
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, ref in
            guard let ref else { return }
            Unmanaged<Helper>.fromOpaque(ref).takeUnretainedValue().soon()
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return }
        let el = AXUIElementCreateApplication(pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
                  kAXFocusedWindowChangedNotification, kAXWindowDeminiaturizedNotification] {
            AXObserverAddNotification(obs, el, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs; appElement = el; watchingPid = pid
        soon()
    }

    /// A moment after things settle, and never while the mouse button is down (no fighting a drag).
    func soon() {
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons != 0 { self.soon(); return }
            self.fix()
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    func fix() {
        guard enabled, let app = appElement, let screen = NSScreen.screens.first else { return }
        // The pill: 300 pt wide at the top-centre of the main screen, menu-bar height + 6 (same as Orbit's Island).
        let bar = max(22, screen.frame.maxY - screen.visibleFrame.maxY)
        let pillLeft = screen.frame.midX - 150, pillRight = screen.frame.midX + 150
        let pillBottom = bar + 6 + 2
        let screenBottom = screen.frame.height

        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        for win in windows {
            if bool(win, "AXFullScreen") || bool(win, kAXMinimizedAttribute) { continue }
            if let sub = string(win, kAXSubroleAttribute), sub != (kAXStandardWindowSubrole as String) { continue }
            guard let pos = point(win), let size = size(win) else { continue }
            guard pos.x < pillRight, pos.x + size.width > pillLeft, pos.y >= 0, pos.y < pillBottom,
                  pos.y + size.height > pillBottom else { continue }
            var newPos = CGPoint(x: pos.x, y: pillBottom)
            var newSize = size
            if newPos.y + newSize.height > screenBottom { newSize.height = max(200, screenBottom - newPos.y) }
            if let v = AXValueCreate(.cgPoint, &newPos) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v) }
            if newSize != size, let v = AXValueCreate(.cgSize, &newSize) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v) }
            moved += 1
            if moved <= 3 || moved % 25 == 0 {
                log("moved a \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") window below the notch (\(moved) so far)")
            }
        }
    }

    func bool(_ el: AXUIElement, _ attr: String) -> Bool {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return false }
        return (v as? Bool) ?? false
    }
    func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }
    func point(_ el: AXUIElement) -> CGPoint? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }
    func size(_ el: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }
}

// MARK: - Typing / clicking for Orbit

final class Input {
    static let shared = Input()
    private var token = ""
    private let src = CGEventSource(stateID: .hidSystemState)

    private func validToken(_ t: String?) -> Bool {
        guard let t, t.count >= 32 else { return false }
        if t != token {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Orbit/input.token")
            token = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        return !token.isEmpty && t == token
    }

    func handle(_ info: [AnyHashable: Any]?) {
        guard let info, validToken(info["token"] as? String) else { log("input: refused a request without Orbit's key"); return }
        guard AXIsProcessTrusted() else { reply("needs Accessibility"); return }
        let num = { (k: String) -> Double in (info[k] as? NSNumber)?.doubleValue ?? Double(info[k] as? String ?? "") ?? 0 }
        switch info["op"] as? String ?? "" {
        case "fillcode": fillCode(info["text"] as? String ?? "")
        case "type": type(info["text"] as? String ?? "")
        case "move": move(dx: num("dx"), dy: num("dy"))
        case "click": click(right: (info["button"] as? String) == "right", count: max(1, Int(num("count"))))
        case "scroll": scroll(dx: num("dx"), dy: num("dy"))
        case "key": key(info["key"] as? String ?? "", mods: info["mods"] as? String ?? "")
        case "media": media(info["action"] as? String ?? "")
        default: break
        }
    }

    private func reply(_ msg: String) {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("app.orbit.input.result"), object: nil,
                                                                     userInfo: ["msg": msg], deliverImmediately: true)
    }

    /// Types a one-time code, but only into a text box that has the keyboard focus.
    private func fillCode(_ code: String) {
        guard !code.isEmpty, code.count <= 12 else { return }
        let sys = AXUIElementCreateSystemWide()
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v else {
            reply("code not filled: no text box has focus"); return
        }
        let el = v as! AXUIElement
        var r: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &r)
        let role = r as? String ?? ""
        guard ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) else {
            reply("code not filled: the focused item is \(role.isEmpty ? "unknown" : role), not a text box"); return
        }
        type(code)
        reply("code filled into a \(role)")
    }

    private func type(_ text: String) {
        for ch in text.prefix(2000) {
            let u = Array(String(ch).utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                e.post(tap: .cghidEventTap)
            }
            usleep(4000)
        }
    }

    private var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func move(dx: Double, dy: Double) {
        var p = cursor
        p.x += dx; p.y += dy
        // Keep it on a screen (global coordinates, top-left origin).
        let frames = NSScreen.screens.map { s -> CGRect in
            let h = NSScreen.screens.first?.frame.height ?? 0
            return CGRect(x: s.frame.minX, y: h - s.frame.maxY, width: s.frame.width, height: s.frame.height)
        }
        if !frames.contains(where: { $0.contains(p) }), let f = frames.min(by: { dist($0, p) < dist($1, p) }) {
            p.x = min(max(p.x, f.minX), f.maxX - 1); p.y = min(max(p.y, f.minY), f.maxY - 1)
        }
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    private func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let x = min(max(p.x, r.minX), r.maxX), y = min(max(p.y, r.minY), r.maxY)
        return hypot(p.x - x, p.y - y)
    }

    private func click(right: Bool, count: Int) {
        let p = cursor
        let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) = right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for i in 1...min(count, 3) {
            for t in [down, up] {
                let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: btn)
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                e?.post(tap: .cghidEventTap)
            }
        }
    }

    private func scroll(dx: Double, dy: Double) {
        CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)?
            .post(tap: .cghidEventTap)
    }

    private func key(_ name: String, mods: String) {
        let codes: [String: CGKeyCode] = ["left": 123, "right": 124, "down": 125, "up": 126, "return": 36, "delete": 51,
                                          "escape": 53, "space": 49, "tab": 48, "f": 3, "w": 13, "q": 12,
                                          "=": 24, "-": 27, "[": 33, "]": 30, "f3": 99, "f11": 103]
        guard let code = codes[name] else { return }
        var flags = CGEventFlags()
        if mods.contains("cmd") { flags.insert(.maskCommand) }
        if mods.contains("shift") { flags.insert(.maskShift) }
        if mods.contains("ctrl") { flags.insert(.maskControl) }
        if mods.contains("alt") { flags.insert(.maskAlternate) }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    /// Media / volume keys, like the keyboard's own F7–F12.
    private func media(_ action: String) {
        let keys: [String: Int32] = ["playpause": 16, "next": 17, "prev": 18, "volup": 0, "voldown": 1, "mute": 7]
        guard let k = keys[action] else { return }
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((k << 16) | ((down ? 0xa : 0xb) << 8))
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                               windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

let app = NSApplication.shared
let delegate = Helper()
app.delegate = delegate
app.setActivationPolicy(.prohibited)
app.run()

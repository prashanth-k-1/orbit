import SwiftUI
import AppKit
import Carbon.HIToolbox

/// What a shortcut does.
struct ShortcutAction: Codable, Hashable {
    var kind: String          // app, ring, lock, dnd, silent (= ring/vibrate), clip, notifs, clipboard, received, apps, calls, photos, find, files
    var pkg: String? = nil
    var label: String

    static let builtIn: [ShortcutAction] = [
        .init(kind: "notifs", label: "Notifications"),
        .init(kind: "dnd", label: "Focus"),
        .init(kind: "silent", label: "Vibrate"),
        .init(kind: "ring", label: "Ring Phone"),
        .init(kind: "lock", label: "Lock Phone"),
        .init(kind: "clip", label: "Send Clipboard to Phone"),
        .init(kind: "tab", label: "Send Browser Tab to Phone"),
        .init(kind: "clipboard", label: "Clipboard History"),
        .init(kind: "files", label: "Send Files"),
        .init(kind: "received", label: "Received Files"),
        .init(kind: "calls", label: "Calls"),
        .init(kind: "photos", label: "Photos"),
        .init(kind: "find", label: "Find My Phone"),
    ]

    var icon: String {
        switch kind {
        case "ring": return "speaker.wave.2"
        case "lock": return "lock"
        case "dnd": return "moon"
        case "silent": return "iphone.radiowaves.left.and.right"
        case "clip": return "doc.on.clipboard"
        case "tab": return "safari"
        case "clipboard": return "list.clipboard"
        case "files": return "square.and.arrow.up"
        case "received": return "folder"
        case "notifs": return "bell"
        case "calls": return "phone"
        case "photos": return "photo.on.rectangle"
        case "find": return "magnifyingglass"
        default: return "app"
        }
    }
}

/// One shortcut: an action and its key combination (Carbon key code + modifiers). Either may be empty.
struct Shortcut: Codable, Identifiable, Hashable {
    var id = UUID()
    var action: ShortcutAction?
    var key: UInt32?
    var mods: UInt32 = UInt32(optionKey)
    var keyLabel = ""

    var keyText: String {
        guard key != nil else { return "" }
        var s = ""
        if mods & UInt32(controlKey) != 0 { s += "⌃" }
        if mods & UInt32(optionKey) != 0 { s += "⌥" }
        if mods & UInt32(shiftKey) != 0 { s += "⇧" }
        if mods & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + keyLabel
    }
}

/// Your shortcuts (Settings › Shortcuts), as many as you like. Also the menu's Shortcuts button.
@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()

    @Published var items: [Shortcut] {
        didSet { save(); ShortcutKeys.shared.register() }
    }

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "shortcutList"), let s = try? JSONDecoder().decode([Shortcut].self, from: data) {
            items = s
        } else if let data = d.data(forKey: "shortcutSlots"),
                  let old = try? JSONDecoder().decode([ShortcutAction?].self, from: data) {
            // From the old four slots (⌥1 – ⌥4 with one shared modifier choice).
            let mods: UInt32 = [UInt32(optionKey), UInt32(controlKey | optionKey), UInt32(shiftKey | optionKey),
                                UInt32(cmdKey | optionKey)][max(0, min(3, d.integer(forKey: "shortcutMods")))]
            let keys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4]
            items = old.enumerated().map { i, a in
                Shortcut(action: a, key: UInt32(keys[i]), mods: mods, keyLabel: "\(i + 1)")
            }
        } else {
            items = Self.defaults
        }
    }

    /// ⌥1 Notifications · ⌥2 Focus · ⌥3 Ring Phone · ⌥4 empty.
    static var defaults: [Shortcut] {
        [Shortcut(action: .init(kind: "notifs", label: "Notifications"), key: UInt32(kVK_ANSI_1), keyLabel: "1"),
         Shortcut(action: .init(kind: "dnd", label: "Focus"), key: UInt32(kVK_ANSI_2), keyLabel: "2"),
         Shortcut(action: .init(kind: "ring", label: "Ring Phone"), key: UInt32(kVK_ANSI_3), keyLabel: "3"),
         Shortcut(action: nil, key: UInt32(kVK_ANSI_4), keyLabel: "4")]
    }

    private func save() {
        if let d = try? JSONEncoder().encode(items) { UserDefaults.standard.set(d, forKey: "shortcutList") }
    }

    func add(_ a: ShortcutAction? = nil) { items.append(Shortcut(action: a, key: nil)) }
    func remove(_ id: UUID) { items.removeAll { $0.id == id } }
    func update(_ s: Shortcut) { if let i = items.firstIndex(where: { $0.id == s.id }) { items[i] = s } }
    func restoreDefault() { items = Self.defaults }

    func move(_ id: UUID, before target: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), let j = items.firstIndex(where: { $0.id == target }), i != j else { return }
        var o = items
        let s = o.remove(at: i)
        o.insert(s, at: j > i ? j - 1 : j)
        items = o
    }

    /// Another shortcut already uses this key (or it's ⌥P, Private mode).
    func conflict(key: UInt32, mods: UInt32, except id: UUID) -> Bool {
        if key == UInt32(kVK_ANSI_P) && mods == UInt32(optionKey) { return true }
        return items.contains { $0.id != id && $0.key == key && $0.mods == mods }
    }

    func run(id: UUID) {
        guard let a = items.first(where: { $0.id == id })?.action else { return }
        run(a)
    }

    func run(_ a: ShortcutAction) {
        let link = LinkServer.shared
        let c = link.cc
        switch a.kind {
        case "ring": link.ringPhone()
        case "lock": link.toggleLock()
        case "dnd": link.ccSet("dnd", on: !c.dnd)
        case "silent": link.ccSet("ringer", mode: c.ringer == "vibrate" ? "normal" : "vibrate")   // "silent" = old name, now Ring ⇄ Vibrate
        case "clip": link.sendClipboard()
        case "tab": Links.sendCurrentTab()
        case "notifs": SidePanel.shared.toggle(.notifications)
        case "clipboard": SidePanel.shared.toggle(.clipboard)
        case "received": SidePanel.shared.toggle(.received)
        case "files": SidePanel.shared.toggle(.files)
        case "calls": Hub.shared.select(.calls)
        case "photos": Hub.shared.select(.photos)
        case "find": FindPhone.shared.open()
        default: break
        }
    }
}

// MARK: Global keys

@MainActor
final class ShortcutKeys {
    static let shared = ShortcutKeys()
    private var refs: [EventHotKeyRef?] = []
    private var ids: [UInt32: UUID] = [:]
    private var installed = false
    /// While a key is being recorded in Settings, shortcuts don't fire.
    var paused = false { didSet { register() } }

    func start() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let n = id.id
            DispatchQueue.main.async {
                Task { @MainActor in ShortcutKeys.shared.fired(n) }
            }
            return noErr
        }, 1, &spec, nil, nil)
        register()
    }

    private func fired(_ n: UInt32) {
        if n == 999 { PrivateMode.shared.toggle(); return }          // ⌥P
        guard !PrivateMode.shared.on, let id = ids[n] else { return }
        ShortcutStore.shared.run(id: id)
    }

    func register() {
        guard installed else { return }
        for r in refs { if let r { UnregisterEventHotKey(r) } }
        refs = []
        ids = [:]
        func reg(_ key: UInt32, _ mods: UInt32, _ n: UInt32) {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(key, mods, EventHotKeyID(signature: OSType(0x4F524254), id: n),    // 'ORBT'
                                GetApplicationEventTarget(), 0, &ref)
            refs.append(ref)
        }
        reg(UInt32(kVK_ANSI_P), UInt32(optionKey), 999)
        guard !paused else { return }
        for (i, s) in ShortcutStore.shared.items.enumerated() {
            guard let key = s.key, s.action != nil else { continue }
            let n = UInt32(i + 1)
            ids[n] = s.id
            reg(key, s.mods, n)
        }
    }
}

// MARK: Key recorder (Settings › Shortcuts)

/// Click, then press a key combination (with ⌥, ⌃ or ⌘). Esc cancels, Delete clears.
struct KeyRecorder: View {
    let shortcut: Shortcut
    @StateObject private var rec = Flag()
    @StateObject private var monitor = MonitorBox()

    var body: some View {
        Button { rec.on ? stop() : start() } label: {
            Text(rec.on ? "Type keys…" : (shortcut.keyText.isEmpty ? "Record" : shortcut.keyText))
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(rec.on ? Color.orbit : (shortcut.keyText.isEmpty ? Color.secondary : Color.primary))
                .frame(width: 82, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(rec.on ? Color.orbit : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onDisappear { stop() }
    }

    private func start() {
        rec.on = true
        ShortcutKeys.shared.paused = true
        let id = shortcut.id
        monitor.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            Task { @MainActor in handle(e, id) }
            return nil
        }
    }

    private func stop() {
        if let t = monitor.token { NSEvent.removeMonitor(t) }
        monitor.token = nil
        if rec.on { rec.on = false; ShortcutKeys.shared.paused = false }
    }

    private func handle(_ e: NSEvent, _ id: UUID) {
        let store = ShortcutStore.shared
        guard var s = store.items.first(where: { $0.id == id }) else { stop(); return }
        if e.keyCode == UInt16(kVK_Escape) { stop(); return }
        if e.keyCode == UInt16(kVK_Delete) || e.keyCode == UInt16(kVK_ForwardDelete) {
            s.key = nil; s.keyLabel = ""; store.update(s); stop(); return
        }
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0
        if f.contains(.control) { mods |= UInt32(controlKey) }
        if f.contains(.option) { mods |= UInt32(optionKey) }
        if f.contains(.shift) { mods |= UInt32(shiftKey) }
        if f.contains(.command) { mods |= UInt32(cmdKey) }
        guard mods & UInt32(controlKey | optionKey | cmdKey) != 0 else { NSSound.beep(); return }   // needs ⌥, ⌃ or ⌘
        let key = UInt32(e.keyCode)
        if store.conflict(key: key, mods: mods, except: id) { NSSound.beep(); return }
        s.key = key
        s.mods = mods
        s.keyLabel = Self.label(e)
        store.update(s)
        stop()
    }

    static func label(_ e: NSEvent) -> String {
        switch Int(e.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default: break
        }
        let fkeys: [Int: String] = [kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
                                    kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"]
        if let f = fkeys[Int(e.keyCode)] { return f }
        // The key's own character, ignoring ⌥ (which would turn 1 into ¡).
        let src = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
        if let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var len = 0
            data.withUnsafeBytes { raw in
                if let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) {
                    UCKeyTranslate(layout, e.keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                   OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                }
            }
            if len > 0 { return String(utf16CodeUnits: chars, count: len).uppercased() }
        }
        return e.charactersIgnoringModifiers?.uppercased() ?? "?"
    }
}

final class MonitorBox: ObservableObject { var token: Any? }

// MARK: Footer button

/// The menu's optional Shortcuts button (Settings › Shortcuts › Show Shortcuts button in main menu).
struct ShortcutsMenuButton: View {
    @ObservedObject var store = ShortcutStore.shared

    var body: some View {
        Menu {
            ForEach(store.items.filter { $0.action != nil }) { s in
                Button {
                    store.run(id: s.id)
                } label: {
                    Text(s.keyText.isEmpty ? s.action!.label : "\(s.action!.label)   \(s.keyText)")
                }
            }
            if !store.items.isEmpty { Divider() }
            Button("Edit Shortcuts…") { SettingsWindow.shared.show(page: .shortcuts) }
        } label: {
            HStack(spacing: 6) { Image(systemName: "keyboard"); Text("Shortcuts") }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(Color.orbitText.opacity(0.85))
        .foregroundStyle(Color.orbitText.opacity(0.85))
        .fixedSize()
    }
}

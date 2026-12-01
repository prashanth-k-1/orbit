import SwiftUI
import AppKit

/// Look & layout preferences (Settings › General / Appearance / Controls). Saved in UserDefaults.
@MainActor
final class Look: ObservableObject {
    static let shared = Look()
    private let d = UserDefaults.standard

    private static func bool(_ key: String, _ def: Bool) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? def }

    // Notch
    @Published var pillBattery = bool("pillBattery", true) { didSet { d.set(pillBattery, forKey: "pillBattery") } }
    /// Signal bars.
    @Published var pillNetwork = bool("pillNetwork", true) { didSet { d.set(pillNetwork, forKey: "pillNetwork") } }
    /// 5G / 4G.
    @Published var pillNetType = bool("pillNetType", true) { didSet { d.set(pillNetType, forKey: "pillNetType") } }
    @Published var pillSpeed = bool("pillSpeed", true) { didSet { d.set(pillSpeed, forKey: "pillSpeed"); NetSpeed.shared.update() } }
    @Published var pillConnection = bool("pillConnection", true) { didSet { d.set(pillConnection, forKey: "pillConnection") } }
    /// Two eyes at the left of the pill that follow the mouse pointer.
    @Published var pillEyes = bool("pillEyes", true) { didSet { d.set(pillEyes, forKey: "pillEyes") } }
    /// Phone notifications appear in the notch (off: only codes, calls and Orbit's own notices).
    @Published var islandNotifs = bool("islandNotifs", true) { didSet { d.set(islandNotifs, forKey: "islandNotifs") } }
    /// Move app windows down so their tops sit below the notch pill (needs Accessibility).
    @Published var keepBelowNotch = bool("keepBelowNotch", true) {
        didSet {
            d.set(keepBelowNotch, forKey: "keepBelowNotch")
            Task { @MainActor in WindowNudge.shared.start() }   // the helper reads the setting itself
        }
    }

    // Menu
    @Published var showQuickSettings = bool("menuQuickSettings", true) { didSet { d.set(showQuickSettings, forKey: "menuQuickSettings") } }
    @Published var showShortcuts = bool("menuShortcuts", true) { didSet { d.set(showShortcuts, forKey: "menuShortcuts") } }
    /// 0 compact · 1 balanced
    @Published var layout = UserDefaults.standard.object(forKey: "menuLayout") as? Int ?? 1 { didSet { d.set(layout, forKey: "menuLayout") } }

    // Appearance: 0 system · 1 dark · 2 light
    @Published var theme = UserDefaults.standard.object(forKey: "theme") as? Int ?? 1 {
        didSet { d.set(theme, forKey: "theme"); applyTheme() }
    }
    @Published var accent = UserDefaults.standard.string(forKey: "accent") ?? "blue" { didSet { d.set(accent, forKey: "accent") } }

    // Notifications
    @Published var notifSound = bool("notifSound", false) { didSet { d.set(notifSound, forKey: "notifSound") } }
    @Published var notifPreviews = bool("notifPreviews", true) { didSet { d.set(notifPreviews, forKey: "notifPreviews") } }
    @Published var quickReply = bool("quickReply", true) { didSet { d.set(quickReply, forKey: "quickReply") } }
    /// Type one-time codes into the text box you're in (via the Window Helper).
    @Published var autoFillCodes = bool("autoFillCodes", true) { didSet { d.set(autoFillCodes, forKey: "autoFillCodes") } }

    static let accents: [(id: String, name: String, color: Color)] = [
        ("blue", "Blue", Color(red: 0x08/255, green: 0x7A/255, blue: 1.0)),
        ("purple", "Purple", Color(red: 0.62, green: 0.36, blue: 0.95)),
        ("pink", "Pink", Color(red: 0.98, green: 0.32, blue: 0.58)),
        ("orange", "Orange", Color(red: 1.0, green: 0.58, blue: 0.0)),
        ("green", "Green", Color(red: 0x30/255, green: 0xD1/255, blue: 0x58/255)),
        ("graphite", "Graphite", Color(white: 0.55)),
    ]

    var accentColor: Color { Self.accents.first { $0.id == accent }?.color ?? Self.accents[0].color }

    /// Size factor for the menu layout.
    var scale: CGFloat { layout == 0 ? 0.9 : 1 }

    func applyTheme() {
        switch theme {
        case 1: NSApp.appearance = NSAppearance(named: .darkAqua)
        case 2: NSApp.appearance = NSAppearance(named: .aqua)
        default: NSApp.appearance = nil
        }
    }

    /// Settings › Advanced › Reset preferences (keeps pairing, PIN, Wi-Fi passwords and history).
    func reset() {
        for k in ["pillBattery", "pillNetwork", "pillNetType", "pillSpeed", "pillConnection", "pillEyes", "islandNotifs", "keepBelowNotch", "menuQuickSettings",
                  "menuShortcuts", "menuLayout", "theme", "accent", "notifSound", "notifPreviews", "quickReply",
                  "menuControls", "menuControlsHidden", "menuUtility", "menuUtilityHidden", "quietHours", "quietFrom", "quietUntil",
                  "batteryCare80"] {
            d.removeObject(forKey: k)
        }
        pillBattery = true; pillNetwork = true; pillNetType = true; pillSpeed = true; pillConnection = true; pillEyes = true
        islandNotifs = true; keepBelowNotch = true; showQuickSettings = true; showShortcuts = true; layout = 1
        theme = 1; accent = "blue"; notifSound = false; notifPreviews = true; quickReply = true
        Controls.shared.restoreDefault()
        NotifRules.shared.quiet = true; NotifRules.shared.from = 22; NotifRules.shared.until = 7
        BatteryCare.on = true
        Diag.log("preferences reset")
    }
}

extension Color {
    /// Orbit's accent (Settings › Appearance). Default #087AFF.
    @MainActor static var orbit: Color { Look.shared.accentColor }
    /// Final-spec palette.
    static let orbitGreen = Color(red: 0x30/255, green: 0xD1/255, blue: 0x58/255)    // #30D158
    static let orbitBG = Color(red: 0x17/255, green: 0x19/255, blue: 0x1E/255)       // #17191E
    static let orbitSurface = Color(red: 0x24/255, green: 0x26/255, blue: 0x2D/255)  // #24262D
    static let orbitText = Color(red: 0xF2/255, green: 0xF2/255, blue: 0xF4/255)     // #F2F2F4
    static let orbitSecondary = Color(red: 0x99/255, green: 0x9C/255, blue: 0xA5/255) // #999CA5
}

/// The main menu's 9 controls (Settings › Controls): 3 in the left column, 6 in the 3×2 grid
/// (same height on both sides, Nov 25).
/// Order and visibility are saved; each group keeps its own order.
@MainActor
final class Controls: ObservableObject {
    static let shared = Controls()

    struct Item { let id: String; let title: String; let icon: String }

    static let utility: [Item] = [
        Item(id: "notifications", title: "Notifications", icon: "bell"),
        Item(id: "files", title: "Send Files", icon: "square.and.arrow.up"),
        Item(id: "clipboard", title: "Clipboard", icon: "doc.on.clipboard"),
    ]
    static let grid: [Item] = [
        Item(id: "lock", title: "Lock", icon: "lock"),
        Item(id: "calls", title: "Calls", icon: "phone"),
        Item(id: "photos", title: "Photos", icon: "photo.on.rectangle"),
        Item(id: "find", title: "Find", icon: "magnifyingglass"),
        Item(id: "ring", title: "Play Sound", icon: "speaker.wave.2"),
        Item(id: "received", title: "Received", icon: "folder"),
    ]
    static var all: [Item] { utility + grid }

    @Published var order: [String] { didSet { UserDefaults.standard.set(order, forKey: "menuControls") } }
    @Published var utilityOrder: [String] { didSet { UserDefaults.standard.set(utilityOrder, forKey: "menuUtility") } }
    @Published var hidden: Set<String> { didSet { UserDefaults.standard.set(Array(hidden), forKey: "menuControlsHidden") } }

    private static func load(_ key: String, _ ids: [String]) -> [String] {
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        return saved.filter { ids.contains($0) } + ids.filter { !saved.contains($0) }
    }

    init() {
        order = Self.load("menuControls", Self.grid.map(\.id))
        utilityOrder = Self.load("menuUtility", Self.utility.map(\.id))
        hidden = Set(UserDefaults.standard.stringArray(forKey: "menuControlsHidden") ?? [])
    }

    var visible: [String] { order.filter { !hidden.contains($0) } }
    var visibleUtility: [String] { utilityOrder.filter { !hidden.contains($0) } }

    func title(_ id: String) -> String { Self.all.first { $0.id == id }?.title ?? id }
    func icon(_ id: String) -> String { Self.all.first { $0.id == id }?.icon ?? "circle" }

    /// Drag-and-drop reorder inside a group (Settings › Controls).
    func move(_ id: String, before target: String) {
        if let i = order.firstIndex(of: id), let j = order.firstIndex(of: target) {
            var o = order; o.remove(at: i); o.insert(id, at: j > i ? j - 1 : j); order = o
        } else if let i = utilityOrder.firstIndex(of: id), let j = utilityOrder.firstIndex(of: target) {
            var o = utilityOrder; o.remove(at: i); o.insert(id, at: j > i ? j - 1 : j); utilityOrder = o
        }
    }

    func toggle(_ id: String) {
        if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
    }

    func restoreDefault() {
        order = Self.grid.map(\.id)
        utilityOrder = Self.utility.map(\.id)
        hidden = []
    }
}

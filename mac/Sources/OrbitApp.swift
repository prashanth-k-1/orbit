import SwiftUI
import AppKit
import Combine

@main
struct OrbitApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// Menu-bar icon + popover. The icon itself accepts dropped files,
/// so you can drag from Finder straight onto it without opening anything.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static weak var shared: AppDelegate?
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var watch: AnyCancellable?
    private var lastClosed = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        _ = UrlActions.key          // make this Mac's script key file (for update.sh / Shortcuts)
        let link = LinkServer.shared
        link.start()
        AutoUpdate.shared.start()
        ShortcutKeys.shared.start()
        // One time (Nov 25): Orbit now carries the eyes and the Halo switcher, so it opens at login by default.
        // Turning it off later in Settings › General sticks.
        if !UserDefaults.standard.bool(forKey: "openAtLoginDefaultApplied") {
            UserDefaults.standard.set(true, forKey: "openAtLoginDefaultApplied")
            link.openAtLogin = true
            Diag.log("login: open at login turned on (\(link.openAtLogin ? "ok" : "failed"))")
        }
        Halo.shared.start()                 // arc app switcher: ⌥Space, middle button, the pill's eyes
        Look.shared.applyTheme()
        PhoneInfoModel.shared.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let drop = StatusDropView(frame: button.bounds)
            drop.autoresizingMask = [.width, .height]
            drop.onClick = { [weak self] in self?.togglePopover() }
            drop.canDrop = { LinkServer.shared.status == .connected }
            drop.onDrop = { urls in LinkServer.shared.sendFiles(urls) }
            button.addSubview(drop)
        }
        updateIcon()
        statusItem.isVisible = false        // the island at the top-centre is Orbit's button now
        watch = link.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateIcon() }
        }

        let host = NSHostingController(rootView: MenuView().environmentObject(link))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        SidePanel.shared.popover = popover
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        Island.shared.showIdle()           // the pill at the top-centre: click it for this menu
        NSApp.servicesProvider = ServiceProvider.shared
        NSUpdateDynamicServices()
    }

    private func updateIcon() {
        let s = LinkServer.shared.status
        let name = s == .connected ? "iphone.radiowaves.left.and.right" : "iphone"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Orbit")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.appearsDisabled = s != .connected
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        openMenu(from: button, rect: button.bounds)
    }

    /// Opens the menu under the menu-bar icon or under the island pill.
    /// In Private mode it asks for Touch ID / your password first (and turns Private mode off).
    func openMenu(from view: NSView, rect: NSRect) {
        if popover.isShown {
            SidePanel.shared.closeAll()      // side popover first, or the menu can't close
            return
        }
        // A click first closes a transient popover; don't reopen it.
        if Date().timeIntervalSince(lastClosed) < 0.25 { return }
        if PrivateMode.shared.on {
            Task {
                guard await PrivateMode.shared.unlock() else { return }
                self.showMenu(from: view, rect: rect)
            }
            return
        }
        showMenu(from: view, rect: rect)
    }

    private func showMenu(from view: NSView, rect: NSRect) {
        NSApp.activate(ignoringOtherApps: true)
        LinkServer.shared.ccQuery()
        if PhoneApps.shared.apps.isEmpty { LinkServer.shared.send(["t": "apps_query"]) }
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closeMenu() { if popover.isShown { popover.performClose(nil) } }

    /// orbitmac://install-phone-app?path=/…/app-debug.apk  (used by update.sh); other actions: UrlActions.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "orbitmac" && url.host != "install-phone-app" { UrlActions.open(url) }
        for url in urls where url.scheme == "orbitmac" && url.host == "install-phone-app" {
            // Pushes an app to the phone, which installs it by itself: only with this Mac's key (update.sh).
            guard UrlActions.hasKey(url) else { Diag.log("phone update refused: link without the key"); continue }
            guard let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "path" })?.value else { continue }
            let apk = URL(fileURLWithPath: path)
            guard apk.pathExtension.lowercased() == "apk",
                  FileManager.default.fileExists(atPath: apk.path) else { continue }
            LinkServer.shared.installOnPhone(apk)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        lastClosed = Date()
        SidePanel.shared.close()
        MenuNav.shared.page = nil
    }
}

/// Sits on top of the status-bar button: handles clicks and file drops.
final class StatusDropView: NSView {
    var onClick: (() -> Void)?
    var onDrop: (([URL]) -> Void)?
    var canDrop: (() -> Bool)?
    private var highlighted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canDrop?() == true, !fileURLs(sender).isEmpty else { return [] }
        highlighted = true
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        highlighted ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlighted = false }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted = false
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draw(_ dirtyRect: NSRect) {
        guard highlighted else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.4).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 5, yRadius: 5).fill()
    }
}

/// Finder: right-click a file → Services → Send to Phone.
final class ServiceProvider: NSObject {
    static let shared = ServiceProvider()

    @objc func sendToPhone(_ pboard: NSPasteboard, userData: String?,
                           error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self],
                                       options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        DispatchQueue.main.async {
            if LinkServer.shared.status == .connected {
                LinkServer.shared.sendFiles(urls)
            } else {
                Notifier.shared.showInfo("Phone not connected", "Orbit couldn't send the file.")
            }
        }
    }
}

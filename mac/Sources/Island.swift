import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// "Dynamic Island" for the phone: a black pill at the top-centre of the screen that grows to show
/// a notification, a text (with its one-time code copied), or an incoming call — then shrinks away.
/// Replaces the Mac's own notification banners for phone notifications.
@MainActor
final class Island: ObservableObject {
    static let shared = Island()

    struct Item: Identifiable, Equatable {
        let id = UUID()
        var app: String
        var title: String
        var text: String
        var key: String = ""
        var canReply = false
        var sms: String? = nil
        var code: String? = nil
        var call = false
        /// The phone app it came from (for its real icon); empty = Orbit's own symbol.
        var pkg = ""
        /// A button for an Orbit notice (none used since Nov 25).
        var action: String? = nil
        /// Caller's contact photo (calls only).
        var photo: NSImage? = nil
        /// First web link in the message: "Open on Mac" button.
        var link: URL? = nil
        /// Orbit's own card symbol (timer, calendar, headphones…); empty = the usual one.
        var symbol = ""
    }

    @Published private(set) var current: Item?
    @Published var hovering = false
    @Published var replying = false
    @Published var draft = ""
    /// Files are being dragged over the notch: show "Send to phone" / "Keep here".
    @Published private(set) var dropping = false
    /// Which drop zone the dragged files are over (from DropCatcher): 0 none, 1 phone, 2 keep.
    @Published var dropHover = 0
    /// Where the notch sits when grown (screen coordinates): DropCatcher covers exactly this.
    var grownRect: NSRect? {
        guard let screen = NSScreen.main else { return nil }
        let f = screen.frame
        return NSRect(x: f.midX - 230, y: f.maxY - 170, width: 460, height: 170)
    }
    /// The file shelf is open in the notch.
    @Published private(set) var shelfOpen = false
    private var queue: [Item] = []
    private var panel: IslandPanel?
    private var hideTask: Task<Void, Never>?

    // MARK: Showing

    func notify(app: String, title: String, text: String, key: String, canReply: Bool, pkg: String = "") {
        if !pkg.isEmpty { PhoneApps.shared.ensureIcon(pkg) }
        enqueue(Item(app: app, title: title, text: text, key: key, canReply: canReply, pkg: pkg))
    }

    func sms(from name: String, address: String, body: String, code: String?) {
        let pkg = Comms.smsPackage
        if !pkg.isEmpty { PhoneApps.shared.ensureIcon(pkg) }
        enqueue(Item(app: "Messages", title: name.isEmpty ? address : name, text: body,
                     key: "sms:" + address, canReply: true, sms: address, code: code, pkg: pkg))
    }

    /// A text from the phone's Messages notification (reply goes back through that notification).
    func textNotification(name: String, body: String, key: String, canReply: Bool, code: String?, pkg: String = "") {
        if !pkg.isEmpty { PhoneApps.shared.ensureIcon(pkg) }
        enqueue(Item(app: "Messages", title: name, text: body, key: key, canReply: canReply, sms: nil, code: code, pkg: pkg))
    }

    func incomingCall(name: String, number: String) {
        let hide = PrivateMode.shared.on
        let item = Item(app: "Phone",
                        title: hide ? "Incoming call" : (name.isEmpty ? (number.isEmpty ? "Unknown caller" : number) : name),
                        text: hide ? "" : (name.isEmpty ? "Incoming call" : number), call: true,
                        photo: hide ? nil : Comms.shared.photo(for: number))
        queue.removeAll()
        present(item)           // calls jump the queue and stay until answered / ended
    }

    func runAction() {
        guard current != nil else { return }
        dismiss()
    }

    /// The caller's photo arrives a moment after the ringing card.
    func callPhoto(_ img: NSImage) {
        guard var c = current, c.call, !PrivateMode.shared.on else { return }
        c.photo = img
        current = c
    }

    func callEnded() {
        if current?.call == true { dismiss() }
    }

    func clearAll() {
        queue.removeAll()
        if current?.call != true { dismiss() }
    }

    /// The pill is always there (like a notch): call once at launch.
    func showIdle() {
        ensurePanel()
        panel?.orderFrontRegardless()
        WindowNudge.shared.start()
        NotchSide.shared.layout()
        Headphones.shared.start()
        CalendarWatch.shared.start()
        DropCatcher.shared.start()
        SpeederLink.shared.start()
    }

    /// Click on the pill: open Orbit's menu under it (Private mode asks for Touch ID / password first).
    func openMenu() {
        guard let view = panel?.contentView else { return }
        AppDelegate.shared?.openMenu(from: view, rect: menuAnchor(in: view))
    }

    private func enqueue(_ item: Item) {
        var item = item
        if PrivateMode.shared.on {
            // Only the code, nothing about who sent it or what it says.
            guard let code = item.code else { return }
            item = Item(app: "Messages", title: "Code", text: "", key: item.key, code: code)
        } else if NotifRules.shared.quietNow && item.code == nil && item.app != "Orbit" && !item.key.hasPrefix("test-") {
            return      // quiet hours: kept in the Notifications panel only
        }
        // Settings › General › Dynamic Island notifications off: only codes, calls and Orbit's own notices.
        if !Look.shared.islandNotifs, item.code == nil, item.app != "Orbit" { return }
        if current == nil { present(item) } else if queue.count < 20 { queue.append(item) }
    }

    private func present(_ item: Item) {
        var item = item
        let look = Look.shared
        if !look.notifPreviews, item.code == nil, !item.call, item.app != "Orbit" { item.text = "" }
        if !look.quickReply { item.canReply = false }
        if item.link == nil, item.code == nil, !item.call { item.link = Island.firstLink(in: item.text) }
        if look.notifSound, !item.call, item.app != "Orbit" { NSSound(named: "Tink")?.play() }
        ensurePanel()
        setBig(true)
        replying = false
        draft = ""
        current = item
        if let code = item.code, !locked { InputHelper.shared.fillCode(code) }
        if !locked { panel?.orderFrontRegardless() }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard let c = current, !c.call else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if let f = self.panel?.frame {
                let top = NSRect(x: f.minX, y: f.maxY - 100, width: f.width, height: 100)
                self.hovering = top.contains(NSEvent.mouseLocation) && self.hovering
            }
            if self.hovering || self.replying { self.scheduleHide(); return }
            self.dismiss()
        }
    }

    /// Card symbol for Orbit's own extras (timer done, calendar, headphones).
    func notice(title: String, text: String, symbol: String, key: String) {
        var item = Item(app: "Orbit", title: title, text: text, key: key)
        item.symbol = symbol
        if current == nil { present(item) } else if queue.count < 20 { queue.append(item) }
    }

    static func firstLink(in text: String) -> URL? {
        guard text.count < 2000, let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let m = d.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        guard let u = m?.url, ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { return nil }
        return u
    }

    func openLink() {
        guard let u = current?.link else { return }
        NSWorkspace.shared.open(u)
        ActivityLog.add("Opened a link from the phone on the Mac")
        dismiss()
    }

    /// Click on a card: a message you can answer opens the reply box; anything else goes away.
    func tapCard() {
        guard let c = current, !c.call, !replying else { return }
        if c.canReply { startReply() } else { dismiss() }
    }

    func cancelReply() {
        replying = false
        draft = ""
        scheduleHide()
    }

    // MARK: Files dragged to the notch

    private var dropWatch: Timer?
    func dragEntered() {
        guard !dropping, !PrivateMode.shared.on else { return }
        hideTask?.cancel()
        dropping = true
        shelfOpen = false
        setBig(true)
        DropCatcher.shared.showNow()
        // The drag can end anywhere (or leave the notch): check the mouse instead of trusting drop callbacks.
        dropWatch?.invalidate()
        dropWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            Task { @MainActor in Island.shared.checkDrag() }
        }
    }

    private func checkDrag() {
        guard dropping else { dropWatch?.invalidate(); return }
        let inside = panel.map { $0.frame.insetBy(dx: -10, dy: -10).contains(NSEvent.mouseLocation) } ?? false
        if NSEvent.pressedMouseButtons == 0 || !inside { dragEnded() }
    }

    func dragEnded() {
        dropHover = 0
        DropCatcher.shared.hide()
        guard dropping else { return }
        dropWatch?.invalidate(); dropWatch = nil
        dropping = false
        afterOverlay()
    }

    /// Drop zones handled a drop.
    func dropped(_ urls: [URL], toPhone: Bool) {
        dropping = false
        dropHover = 0
        DropCatcher.shared.hide()
        dropWatch?.invalidate(); dropWatch = nil
        if toPhone { LinkServer.shared.sendFiles(urls) } else { Shelf.shared.add(urls) }
        afterOverlay()
    }

    /// A web link was dropped (sent to the phone by `Links.send`).
    func droppedLink() {
        dropping = false
        dropHover = 0
        DropCatcher.shared.hide()
        dropWatch?.invalidate(); dropWatch = nil
        afterOverlay()
    }

    func toggleShelf() {
        if shelfOpen { closeShelf(); return }
        guard !Shelf.shared.files.isEmpty else { return }
        hideTask?.cancel()
        shelfOpen = true
        setBig(true)
    }

    func closeShelf() {
        guard shelfOpen else { return }
        shelfOpen = false
        afterOverlay()
    }

    /// Drop zones / shelf closed: back to the card that was showing, or to the resting pill.
    private func afterOverlay() {
        if current != nil { scheduleHide(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.current == nil, !self.dropping, !self.shelfOpen else { return }
            self.setBig(false)
        }
    }

    func dismiss() {
        hideTask?.cancel()
        replying = false
        current = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            if let next = self.queue.first { self.queue.removeFirst(); self.present(next); return }
            // Back to the resting pill: the window shrinks only after the notch has finished shrinking.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.current == nil, self.queue.isEmpty, !self.dropping, !self.shelfOpen else { return }
                self.setBig(false)
            }
        }
    }

    // MARK: Actions

    func sendReply() {
        guard let c = current, !draft.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if let address = c.sms {
            LinkServer.shared.send(["t": "sms_send", "address": address, "text": draft])
        } else {
            LinkServer.shared.send(["t": "notif_reply", "key": c.key, "text": draft])
        }
        dismiss()
    }

    func startReply() {
        replying = true
        hideTask?.cancel()
        panel?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
    }

    func answer() { LinkServer.shared.send(["t": "call_answer"]); dismiss() }
    func decline() { LinkServer.shared.send(["t": "call_end"]); dismiss() }

    func copyCode() {
        guard let code = current?.code else { return }
        NSPasteboard.general.clearContents()
        ClipHistory.shared.secret(code)
            NSPasteboard.general.setString(code, forType: .string)
    }

    // MARK: Window

    private func ensurePanel() {
        guard panel == nil else { position(); return }
        let p = IslandPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 150),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Above the menu bar, so it joins it like a notch.
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)   // above the menu popover too
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = NSHostingView(rootView: IslandView().environmentObject(self))
        panel = p
        position()
        NotchSpace.shared.adopt(p)
        watchLock()
        NotchBand.shared.start()
    }

    /// Never on the Mac's lock screen (the pill's own "space" sits above everything, see NotchSpace).
    private var locked = false
    private var watchingLock = false
    private func watchLock() {
        guard !watchingLock else { return }
        watchingLock = true
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in Island.shared.locked = true; Island.shared.panel?.orderOut(nil); NotchBand.shared.setLocked(true) }
        }
        dc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in Island.shared.locked = false; Island.shared.panel?.orderFrontRegardless(); NotchBand.shared.setLocked(false) }
        }
    }

    /// Top-centre of the main screen, just under the menu bar (where the notch is).
    /// Small while resting (so it never covers what's under it), big while showing something.
    private var big = false
    /// The resting pill never changes size (final spec): 300 pt on Macs without a notch (the owner's
    /// M1 Air). On a Mac with a real camera notch it spans the notch plus room for icons on each side.
    static var pillWidth: CGFloat {
        let n = HardwareNotch.width
        return n > 0 ? n + 2 * HardwareNotch.side : 300
    }
    /// Height of the menu bar on this screen (the notch hangs from the top edge through it).
    @Published private(set) var barHeight: CGFloat = 24
    /// How far the pill hangs below the menu-bar line (0 while the full-screen band is shown: flush with it).
    @Published private(set) var hang: CGFloat = 6
    private func position() {
        guard let p = panel, let screen = NSScreen.main else { return }
        let f = screen.frame
        barHeight = max(22, f.maxY - screen.visibleFrame.maxY)
        if let band = NotchBand.shared.activeHeight { barHeight = band; hang = 0 } else { hang = 6 }
        let w: CGFloat = big ? max(460, Island.pillWidth + 20) : Island.pillWidth, h: CGFloat = big ? 170 : barHeight + hang
        p.setFrame(NSRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h), display: true)
        NotchSide.shared.layout(hidden: big)
        if !dropping { DropCatcher.shared.hide() }     // keep the drop catcher under the pill
    }

    /// Where the resting pill sits (screen coordinates), for WindowNudge.
    var restingRect: NSRect? {
        guard let screen = NSScreen.main else { return nil }
        let f = screen.frame, h = barHeight + hang
        return NSRect(x: f.midX - Island.pillWidth / 2, y: f.maxY - h, width: Island.pillWidth, height: h)
    }

    /// The pill itself (the top strip of the panel), even while the notch is grown for a notification.
    private func menuAnchor(in view: NSView) -> NSRect {
        let h = barHeight + hang
        return NSRect(x: view.bounds.midX - 70, y: view.isFlipped ? 0 : view.bounds.height - h, width: 140, height: h)
    }

    /// The full-screen band appeared or went: re-fit the pill (flush with the band, or hanging as usual).
    func bandChanged() { position() }
    var pillWindowNumber: Int? { panel?.windowNumber }

    private func setBig(_ b: Bool) {
        guard b != big else { return }
        big = b
        position()
        NotchSide.shared.layout(hidden: b)
        // The panel just changed width: keep an open menu pointing at the pill (it used to jump sideways).
        if let view = panel?.contentView, let pop = SidePanel.shared.popover, pop.isShown {
            view.layoutSubtreeIfNeeded()
            pop.positioningRect = menuAnchor(in: view)
        }
    }
}

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }       // so the reply box can take typing
}

struct IslandView: View {
    @EnvironmentObject var island: Island
    @ObservedObject private var apps = PhoneApps.shared
    /// One spring for everything the notch does: grow for a notification, morph between two, shrink back.
    private let spring = Animation.spring(response: 0.36, dampingFraction: 0.84)

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if island.dropping {
                    DropZones()
                        .padding(.horizontal, 14)
                        .padding(.top, island.barHeight + 4)
                        .padding(.bottom, 12)
                        .frame(width: 440)
                        .transition(.opacity)
                } else if island.shelfOpen {
                    ShelfView()
                        .padding(.horizontal, 14)
                        .padding(.top, island.barHeight + 4)
                        .padding(.bottom, 12)
                        .frame(width: 440)
                        .transition(.opacity)
                } else if let item = island.current {
                    // The notch grows down from the top edge of the screen.
                    card(item)
                        .padding(.leading, 12)
                        .padding(.trailing, 14)
                        .padding(.top, island.barHeight + 2)
                        .padding(.bottom, 12)
                        .frame(minWidth: Island.pillWidth, minHeight: island.barHeight + 50)
                        .frame(maxWidth: max(440, Island.pillWidth))
                        .fixedSize(horizontal: true, vertical: false)
                        .contentShape(Rectangle())
                        .onHover { h in island.hovering = h }
                        .onTapGesture { island.tapCard() }
                        .id(item.key + (item.code ?? ""))
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)))
                } else {
                    IdlePill(height: island.barHeight + island.hang)
                        .transition(.opacity)
                }
            }
            .background(
                NotchShape(radius: grown ? 22 : 12).fill(Color.black)
                    .shadow(color: .black.opacity(grown ? 0.35 : 0), radius: 10, y: 3)
            )
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(spring, value: island.current?.key)
        .animation(spring, value: island.replying)
        .animation(spring, value: island.dropping)
        .animation(spring, value: island.shelfOpen)
        .animation(.easeOut(duration: 0.15), value: island.hovering)
        .environment(\.colorScheme, .dark)
    }

    /// Room for the text: narrower when the card has two buttons (link + reply), so nothing is cut off.
    private func textWidth(_ item: Island.Item) -> CGFloat {
        (item.link != nil ? 1 : 0) + (item.canReply ? 1 : 0) >= 2 ? 250 : 300
    }

    private var grown: Bool { island.current != nil || island.dropping || island.shelfOpen }

    /// Icon · who (bold) over the message (up to two lines) or the code · actions.
    @ViewBuilder private func card(_ item: Island.Item) -> some View {
        HStack(spacing: 11) {
            if !item.call, !item.pkg.isEmpty, let img = apps.icons[item.pkg] {
                // The app's own coloured icon, like an iPhone notification.
                Image(nsImage: img).resizable().interpolation(.high)
                    .frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if item.call, let p = item.photo {
                Image(nsImage: p).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    .frame(width: 30, height: 30).clipShape(Circle())
            } else {
                ZStack {
                    Circle().fill(item.call ? Color.green : Color.white.opacity(0.16)).frame(width: 30, height: 30)
                    Image(systemName: icon(item)).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                }
            }
            if island.replying {
                TextField("Reply to \(item.title)", text: $island.draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
                    .frame(width: 270)
                    .onSubmit { island.sendReply() }
                    .onExitCommand { island.cancelReply() }
                Button { island.sendReply() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(Color.orbit)
                }
                .buttonStyle(.plain)
                Button { island.cancelReply() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white.opacity(0.7))
                        .frame(width: 26, height: 26).background(Circle().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        // Which app it came from (not for calls / Orbit's own notices).
                        if !item.call, item.action == nil, !item.app.isEmpty, item.app != item.title, item.app != "Orbit" {
                            Text(item.app).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                                .layoutPriority(-1)
                        }
                    }
                    .frame(maxWidth: textWidth(item), alignment: .leading)
                    if let code = item.code {
                        HStack(spacing: 6) {
                            Text(code).font(.system(size: 18, weight: .bold, design: .rounded)).foregroundStyle(.white)
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 12))
                            Text("Copied").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                        }
                    } else if !item.text.isEmpty {
                        Text(item.text)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            // A long message gets a real width, so its second line is counted in the height.
                            .frame(width: item.text.count > 42 ? textWidth(item) : nil, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                if item.call {
                    roundButton("phone.down.fill", .red) { island.decline() }
                    roundButton("phone.fill", .green) { island.answer() }
                } else if item.action != nil {
                    roundButton("personalhotspot", Color.orbit) { island.runAction() }
                } else {
                    if item.link != nil {
                        roundButton("safari", Color.orbit) { island.openLink() }
                    }
                    if item.canReply {
                        roundButton("arrowshape.turn.up.left.fill", Color.white.opacity(0.2)) { island.startReply() }
                    }
                }
            }
        }
    }

    private func icon(_ item: Island.Item) -> String {
        if !item.symbol.isEmpty { return item.symbol }
        if item.call { return "phone.fill" }
        if item.sms != nil || item.app == "Messages" { return item.code != nil ? "key.fill" : "message.fill" }
        return "bell.fill"
    }

    private func roundButton(_ icon: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(color))
        }
        .buttonStyle(.plain)
    }
}


/// The resting pill at the top-centre. Fixed size; nothing changes on hover.
/// phone · battery · signal · 5G/4G · storage · link · status dot. A missing value shows a dim "–".
/// Left-click = menu, right-click = Private mode, drop files = send to the phone.
private struct IdlePill: View {
    let height: CGFloat
    @ObservedObject var link = LinkServer.shared
    @ObservedObject var priv = PrivateMode.shared
    @ObservedObject var info = PhoneInfoModel.shared
    @ObservedObject var look = Look.shared
    @ObservedObject var speed = NetSpeed.shared
    @ObservedObject var speeder = SpeederLink.shared
    @StateObject private var drop = Flag()

    private var connected: Bool { link.status == .connected }
    private let dim = Color.white.opacity(0.35)

    var body: some View {
        Group {
            let notch = HardwareNotch.width
            if notch > 0 {
                // Real camera notch: icons on both sides of it, nothing behind the camera.
                HStack(spacing: 0) {
                    HStack(spacing: 7) { leftItems }.frame(width: HardwareNotch.side)
                    Color.clear.frame(width: notch)
                    HStack(spacing: 7) { rightItems }.frame(width: HardwareNotch.side)
                }
            } else {
                HStack(spacing: 9) { leftItems; rightItems }
            }
        }
        .lineLimit(1)
        .foregroundStyle(connected || priv.on ? Color.white : Color.white.opacity(0.55))
        .padding(.top, 2)
        .frame(width: Island.pillWidth, height: height)
        .background(NotchShape(radius: 12).fill(Color.black))
        .overlay(NotchShape(radius: 12).stroke(drop.on ? Color.orbit : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onTapGesture { Island.shared.openMenu() }
        .contextMenu {
            Button(priv.on ? "Turn off Private mode…" : "Private mode") { PrivateMode.shared.toggle() }
            if !priv.on { Button("Send browser tab to phone") { Links.sendCurrentTab() } }
            Menu("Timer") {
                ForEach([1, 5, 10, 15, 25, 30, 45, 60], id: \.self) { m in
                    Button("\(m) min") { NotchTimer.shared.start(minutes: m) }
                }
                if NotchTimer.shared.running { Divider(); Button("Stop timer") { NotchTimer.shared.stop() } }
            }
            Button(CalendarWatch.shared.enabled ? "Stop showing calendar events" : "Show calendar events") {
                CalendarWatch.shared.setEnabled(!CalendarWatch.shared.enabled)
            }
            if !Shelf.shared.files.isEmpty { Button("Open shelf") { Island.shared.toggleShelf() } }
        }
        // Files dragged here: the notch opens "Send to phone" / "Keep here" (DropZones).
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { drop.on }, set: { on in
            drop.on = on
            if on { Island.shared.dragEntered() }
        })) { providers in
            guard !priv.on else { return false }
            loadURLs(providers) { Island.shared.dropped($0, toPhone: connected) }
            return true
        }
    }

    /// Eyes · phone · battery (left of the notch).
    @ViewBuilder private var leftItems: some View {
        if look.pillEyes && !priv.on {
            PillEyes().frame(width: 26, height: 14)
        }
        Image(systemName: priv.on ? "lock" : (connected || BleLink.shared.isConnected ? "iphone" : "iphone.slash"))
            .font(.system(size: 11, weight: .medium))
        if priv.on {
            Text("Private").font(.system(size: 11, weight: .semibold))
        } else if look.pillBattery {
            HStack(spacing: 2) {
                if let b = link.battery { Text("\(b)%").monospacedDigit() } else { Text("–").foregroundStyle(dim) }
                if link.charging { Image(systemName: "bolt.fill").font(.system(size: 8)).foregroundStyle(Color.orbitGreen) }
            }
            .font(.system(size: 11, weight: .semibold))
        }
    }

    /// Signal · 5G/4G · speed · link · status dot (right of the notch).
    @ViewBuilder private var rightItems: some View {
        if !priv.on {
            if look.pillNetwork {
                Image(systemName: "cellularbars", variableValue: Double(info.signal ?? 0) / 4)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(info.signal == nil ? dim : (info.data ? Color.white : Color.white.opacity(0.5)))
            }
            if look.pillNetType {
                Text(info.net.isEmpty || !info.data ? "–" : info.net)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(info.net.isEmpty || !info.data ? dim : Color.white)
            }
            if speeder.present {
                // Speeder is running: its ⚡ + combined speed take the place of "↓ speed" and the link icon.
                HStack(spacing: 2) {
                    Image(systemName: "bolt.fill").font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.speederOrange)
                    Text(speeder.text).monospacedDigit()
                        .foregroundStyle(speeder.idle ? dim : Color.white)
                }
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 3).padding(.vertical, 3)
                .contentShape(Rectangle())
                .onTapGesture { SpeederLink.shared.toggle() }
            } else if look.pillSpeed {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.down").font(.system(size: 8, weight: .bold))
                    Text(speed.text).monospacedDigit()
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(speed.idle ? dim : Color.white)
            }
            if look.pillConnection && !speeder.present {
                Image(systemName: connected ? (link.viaBluetooth ? "dot.radiowaves.left.and.right" : "wifi") : "wifi.slash")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(connected ? Color.white : dim)
            }
        }
        Circle().fill(connected ? Color.orbitGreen : (BleLink.shared.isConnected ? Color.orange : Color.gray))
            .frame(width: 6, height: 6)
    }
}


/// The MacBook's real camera notch (14"/16" Pro, M2 Air and newer). 0 on Macs without one (the owner's
/// M1 Air) and on external displays. Test on a Mac without a notch:
///   defaults write app.orbit.mac testNotchWidth 190   (then relaunch Orbit; `defaults delete … testNotchWidth` to undo)
@MainActor
enum HardwareNotch {
    /// Room for the icons on each side of the notch.
    static let side: CGFloat = 118

    static var width: CGFloat {
        let fake = UserDefaults.standard.double(forKey: "testNotchWidth")
        if fake > 0 { return CGFloat(fake) }
        guard let s = NSScreen.main, s.safeAreaInsets.top > 0,
              let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea else { return 0 }
        return max(0, s.frame.width - l.width - r.width)
    }
}


/// Flat top (touching the screen edge), rounded bottom corners — like the MacBook notch.
struct NotchShape: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }
    func path(in r: CGRect) -> Path {
        let rad = min(radius, r.height / 2, r.width / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - rad))
        p.addQuadCurve(to: CGPoint(x: r.maxX - rad, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + rad, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - rad), control: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}


/// Keeps the pill on screen like a hardware notch: also while macOS slides between desktops and full-screen
/// apps (an ordinary window, even "on all spaces", is hidden during that slide). It puts the pill in its own
/// always-shown window-server "space" above the others. This uses macOS's private window-server calls
/// (looked up at run time: if a macOS update removes them, the pill simply behaves as before).
@MainActor
final class NotchSpace {
    static let shared = NotchSpace()
    private var space: UInt64 = 0

    private typealias DefaultConn = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int32, CFDictionary?) -> UInt64
    private typealias SpaceSetLevel = @convention(c) (Int32, UInt64, Int32) -> Void
    private typealias SpacesArr = @convention(c) (Int32, CFArray) -> Void
    private typealias AddWindows = @convention(c) (Int32, CFArray, CFArray) -> Void

    private func sym<T>(_ name: String, _ type: T.Type) -> T? {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    func adopt(_ window: NSWindow, quiet: Bool = false) {
        guard let conn = sym("_CGSDefaultConnection", DefaultConn.self),
              let create = sym("CGSSpaceCreate", SpaceCreate.self),
              let setLevel = sym("CGSSpaceSetAbsoluteLevel", SpaceSetLevel.self),
              let show = sym("CGSShowSpaces", SpacesArr.self),
              let add = sym("CGSAddWindowsToSpaces", AddWindows.self) else {
            Diag.log("notch: own space not available on this macOS (pill may hide while switching desktops)")
            return
        }
        let c = conn()
        if space == 0 {
            space = create(c, 1, nil)
            guard space != 0 else { Diag.log("notch: couldn't create its own space"); return }
            setLevel(c, space, Int32.max)
            show(c, [NSNumber(value: space)] as CFArray)
        }
        add(c, [NSNumber(value: window.windowNumber)] as CFArray, [NSNumber(value: space)] as CFArray)
        if !quiet { Diag.log("notch: pill in its own always-on space") }
    }
}


/// Full-screen apps "around the notch", like a MacBook with a real one. macOS won't let anyone move a
/// full-screen window, but with System Settings › Menu Bar › "Automatically hide and show the menu bar" set to
/// **On Desktop Only**, macOS itself keeps the menu bar in full screen and puts the app *below* it. Orbit then
/// covers that strip with a black band (the pill sits in its middle) so it looks like a built-in notch;
/// moving the mouse to the very top lifts the band to show the menu bar, exactly as on notched Macs.
/// Without that setting nothing here ever shows.
@MainActor
final class NotchBand {
    static let shared = NotchBand()
    private var window: NSPanel?
    private var started = false
    private var locked = false
    private var revealed = false
    private var revealTimer: Timer?
    /// Height of the band while a full-screen app with the menu bar is in front, else nil.
    private(set) var activeHeight: CGFloat?

    func start() {
        guard !started else { return }
        started = true
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    NotchBand.shared.check()
                    try? await Task.sleep(nanoseconds: 700_000_000)      // after the slide between spaces
                    NotchBand.shared.check()
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in Task { @MainActor in NotchBand.shared.check() } }
        check()
    }

    func setLocked(_ l: Bool) { locked = l; if l { window?.orderOut(nil) } else { check(force: true) } }

    /// A full-screen app that macOS has placed under the menu bar: an ordinary window as wide as the screen,
    /// reaching the bottom, whose top is exactly one menu bar down.
    private func detect() -> CGFloat? {
        guard let screen = NSScreen.main else { return nil }
        let size = screen.frame.size
        let me = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"] else { continue }
            if x <= 0, width >= size.width, y >= 18, y <= 48, y + height >= size.height - 1 { return y }
        }
        return nil
    }

    func check(force: Bool = false) {
        let h = locked ? nil : detect()
        guard h != activeHeight || force else { return }
        activeHeight = h
        if let h, let screen = NSScreen.main {
            let p = window ?? make()
            window = p
            p.setFrame(NSRect(x: screen.frame.minX, y: screen.frame.maxY - h, width: screen.frame.width, height: h), display: true)
            p.alphaValue = 1
            revealed = false
            if let pill = Island.shared.pillWindowNumber { p.order(.below, relativeTo: pill) } else { p.orderFrontRegardless() }
            NotchSpace.shared.adopt(p, quiet: true)
            if let pill = Island.shared.pillWindowNumber { p.order(.below, relativeTo: pill) }
            watchMouse(true)
            Diag.log("notch: full-screen app under the menu bar, band shown (\(Int(h)) pt)")
        } else {
            window?.orderOut(nil)
            watchMouse(false)
            if !locked { Diag.log("notch: band hidden") }
        }
        Island.shared.bandChanged()
    }

    private func make() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = true
        p.backgroundColor = .black
        p.hasShadow = false
        p.ignoresMouseEvents = true          // clicks always reach the menu bar underneath
        p.hidesOnDeactivate = false
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return p
    }

    /// Mouse at the very top edge → lift the band (menu bar visible); away from the strip → band back.
    private func watchMouse(_ on: Bool) {
        revealTimer?.invalidate(); revealTimer = nil
        guard on else { return }
        revealTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { _ in
            Task { @MainActor in
                let me = NotchBand.shared
                guard let h = me.activeHeight, let screen = NSScreen.main, let p = me.window else { return }
                let y = NSEvent.mouseLocation.y
                let want = me.revealed ? (y >= screen.frame.maxY - h - 2 || NSEvent.pressedMouseButtons != 0) : y >= screen.frame.maxY - 2
                guard want != me.revealed else { return }
                me.revealed = want
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    p.animator().alphaValue = want ? 0 : 1
                }
            }
        }
    }
}


/// The Mac's live download speed for the pill (Wi-Fi/Ethernet "en" interfaces, counted once a second —
/// reading the counters costs next to nothing). Paused while the pill item is hidden or the Mac's screen is locked.
@MainActor
final class NetSpeed: ObservableObject {
    static let shared = NetSpeed()
    @Published private(set) var text = "–"
    @Published private(set) var idle = true
    private var timer: Timer?
    private var last: (bytes: UInt64, at: Date)?
    private var locked = false

    private init() {
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in NetSpeed.shared.locked = true; NetSpeed.shared.update() }
        }
        dc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in NetSpeed.shared.locked = false; NetSpeed.shared.update() }
        }
        update()
    }

    func update() {
        let want = Look.shared.pillSpeed && !locked && !SpeederLink.shared.present
        if want, timer == nil {
            last = nil
            tick()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                Task { @MainActor in NetSpeed.shared.tick() }
            }
        } else if !want, let t = timer {
            t.invalidate(); timer = nil; last = nil
        }
    }

    private func tick() {
        let now = Date(), bytes = Self.received()
        defer { last = (bytes, now) }
        guard let l = last else { return }
        // A counter passed 4 GB and started again from 0: count across the wrap.
        let got = bytes >= l.bytes ? bytes - l.bytes : bytes &+ (1 << 32) &- l.bytes
        guard got < (1 << 31) else { return }               // an interface came or went: skip this tick
        let secs = max(now.timeIntervalSince(l.at), 0.2)
        let rate = Double(got) / secs                       // bytes per second
        let t = Self.format(rate)
        if t != text { text = t }
        let i = rate < 1_000
        if i != idle { idle = i }
    }

    /// Shown in bytes per second (KB/s, MB/s), the same unit Chrome and Safari show for downloads (owner's choice Dec 5).
    static func format(_ bytesPerSec: Double) -> String {
        switch bytesPerSec {
        case ..<1_000: return "0 KB/s"
        case ..<1_000_000: return "\(Int(bytesPerSec / 1_000)) KB/s"
        case ..<10_000_000: return String(format: "%.1f MB/s", bytesPerSec / 1_000_000)
        default: return "\(Int(bytesPerSec / 1_000_000)) MB/s"
        }
    }

    /// Total bytes received on the Mac's en* interfaces since boot. macOS only gives apps 32-bit
    /// counters (even through sysctl), so they wrap every 4 GB; tick() allows for that.
    private static func received() -> UInt64 {
        var total: UInt64 = 0
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return 0 }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p {
            if String(cString: a.pointee.ifa_name).hasPrefix("en"),
               a.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               let d = a.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                total += UInt64(d.pointee.ifi_ibytes)
            }
            p = a.pointee.ifa_next
        }
        return total
    }
}


/// Reads file URLs out of a drop.
func loadURLs(_ providers: [NSItemProvider], _ done: @escaping @MainActor ([URL]) -> Void) {
    var urls: [URL] = []
    let group = DispatchGroup()
    let lock = NSLock()
    for p in providers {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            if let url { lock.lock(); urls.append(url); lock.unlock() }
            group.leave()
        }
    }
    group.notify(queue: .main) { let u = urls; Task { @MainActor in if !u.isEmpty { done(u) } } }
}

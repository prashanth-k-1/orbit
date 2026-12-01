import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Calls and Photos (side popover beside the menu). They ask for Touch ID (cached a few minutes).
@MainActor
final class Hub: ObservableObject {
    static let shared = Hub()

    enum Tab: Int, CaseIterable { case messages, calls, photos }

    var isVisible: Bool { SidePanel.shared.kind == .calls || SidePanel.shared.kind == .photos }
    func isShowing(_ t: Tab) -> Bool { SidePanel.shared.kind == (t == .photos ? .photos : .calls) }

    /// Calls and Photos live in the side popover beside the menu (no windows since Nov 13; window code removed Nov 25).
    func show(_ t: Tab) { SidePanel.shared.show(t == .photos ? .photos : .calls) }

    func closeAll() {}

    /// Calls and Photos open in the side popover beside the menu (no window); they're private
    /// (Touch ID, cached a few minutes). Apps opens the Apps window.
    func select(_ t: Tab) {
        let kind: SidePanel.Kind = t == .photos ? .photos : .calls
        if SidePanel.shared.kind == kind { SidePanel.shared.close(); return }
        Task {
            guard await Auth.confirm("see your phone's \(t == .photos ? "photos" : "calls")") else { return }
            SidePanel.shared.show(kind)
        }
    }
}

// MARK: Shared pieces

/// Window header: room for the traffic lights, icon + title, then the window's own controls.
struct WindowHeader<Trailing: View>: View {
    let icon: String
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 62, height: 1)
            Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.orbitSecondary)
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
    }
}

struct SearchField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat? = nil
    var onSubmit: () -> Void = {}
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.orbitSecondary).font(.system(size: 12))
            TextField(placeholder, text: $text).textFieldStyle(.plain).font(.system(size: 13)).onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.orbitSecondary) }
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(width: width)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orbitSurface))
    }
}

/// Circle with the contact's photo, or the first letter.
struct Avatar: View {
    let title: String
    var photo: NSImage? = nil
    var size: CGFloat = 34
    var body: some View {
        let letter = title.first(where: { $0.isLetter }).map { String($0).uppercased() }
        ZStack {
            if let photo {
                Image(nsImage: photo).resizable().scaledToFill()
            } else {
                Circle().fill(Color.orbitSurface)
                if let letter { Text(letter).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(Color.orbitText) }
                else { Image(systemName: "person").font(.system(size: size * 0.42)).foregroundStyle(Color.orbitSecondary) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct EmptyHint: View {
    let icon: String
    let title: String
    var text: String = ""
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(Color.orbitSecondary)
            Text(title).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center)
            if !text.isEmpty {
                Text(text).font(.system(size: 11)).foregroundStyle(Color.orbitSecondary).multilineTextAlignment(.center)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Apps window


private struct CallBanner: View {
    @EnvironmentObject var comms: Comms
    var body: some View {
        HStack(spacing: 12) {
            if let r = comms.ringing {
                Avatar(title: r.name.isEmpty ? r.number : r.name, photo: comms.photo(for: r.number), size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name.isEmpty ? (r.number.isEmpty ? "Unknown caller" : r.number) : r.name)
                        .font(.system(size: 14, weight: .semibold))
                    Text("Incoming call").font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                }
                Spacer()
                round("phone.down.fill", .red) { comms.decline() }
                round("phone.fill", Color.orbitGreen) { comms.answer() }
            } else {
                Image(systemName: "phone.connection")
                    .font(.system(size: 18)).foregroundStyle(Color.orbitGreen)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Call in progress").font(.system(size: 13, weight: .medium))
                    Text("Talking on the phone").font(.system(size: 11)).foregroundStyle(Color.orbitSecondary)
                }
                Spacer()
                round("phone.down.fill", .red) { comms.decline(); comms.inCall = false }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.orbitSurface))
    }

    private func round(_ icon: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(.white)
                .frame(width: 36, height: 36).background(Circle().fill(color))
        }
        .buttonStyle(.plain)
    }
}

private struct RecentsList: View {
    @EnvironmentObject var comms: Comms
    var body: some View {
        VStack(spacing: 8) {
            SearchField(placeholder: "Search", text: $comms.callQuery)
            if !comms.allowed {
                EmptyHint(icon: "lock.shield", title: "Allow calls in Orbit on your phone",
                          text: "Orbit on the phone → Finish setup → Messages & calls on Mac")
            } else if comms.calls.isEmpty {
                EmptyHint(icon: "phone", title: "No recent calls")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(comms.calls.filter { c in
                            let q = comms.callQuery.trimmingCharacters(in: .whitespaces).lowercased()
                            return q.isEmpty || c.title.lowercased().contains(q) || c.number.contains(q)
                        }) { c in CallRow(c: c) }
                    }
                }
            }
        }
    }
}

private struct CallRow: View {
    @EnvironmentObject var comms: Comms
    let c: CallEntry

    var body: some View {
        HStack(spacing: 10) {
            Avatar(title: c.title, photo: comms.photo(for: c.number), size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.title).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(c.type == "missed" ? Color.red : Color.orbitText).lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: icon).font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(c.type == "missed" || c.type == "declined" ? Color.red : Color.orbitSecondary)
                    if !c.name.isEmpty && !c.number.isEmpty { Text(c.number) }
                    else { Text(kind) }
                }
                .font(.system(size: 11)).foregroundStyle(Color.orbitSecondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 2) {
                Text(c.date, format: .dateTime.day().month(.abbreviated).hour().minute())
                if c.duration > 0 { Text(duration).monospacedDigit() }
            }
            .font(.system(size: 10.5)).foregroundStyle(Color.orbitSecondary)
            Button { comms.call(c.number) } label: {
                Image(systemName: "phone").font(.system(size: 13)).foregroundStyle(Color.orbit)
                    .frame(width: 28, height: 28).background(Circle().fill(Color.orbitSurface))
            }
            .buttonStyle(.plain)
            .disabled(c.number.isEmpty)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Call") { comms.call(c.number) }
            Button("Copy number") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c.number, forType: .string)
            }
        }
    }

    private var duration: String {
        c.duration >= 3600 ? String(format: "%d:%02d:%02d", c.duration / 3600, c.duration % 3600 / 60, c.duration % 60)
            : String(format: "%d:%02d", c.duration / 60, c.duration % 60)
    }
    private var kind: String {
        switch c.type { case "in": return "Incoming"; case "out": return "Outgoing"; case "missed": return "Missed"
        case "declined": return "Declined"; default: return "Call" }
    }
    private var icon: String {
        switch c.type {
        case "in": return "phone.arrow.down.left"
        case "out": return "phone.arrow.up.right"
        case "missed", "declined": return "phone.down"
        default: return "phone"
        }
    }
}

private struct ContactsList: View {
    @EnvironmentObject var comms: Comms
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                SearchField(placeholder: "Search contacts", text: $comms.contactQuery)
                Button { comms.loadContacts() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).foregroundStyle(Color.orbitSecondary)
            }
            if !comms.contactsAllowed {
                EmptyHint(icon: "lock.shield", title: "Allow Contacts in Orbit on your phone",
                          text: "Orbit on the phone → Finish setup → Messages & calls on Mac")
            } else if comms.contacts.isEmpty {
                EmptyHint(icon: "person.2", title: "Loading contacts…")
            } else {
                let q = comms.contactQuery.trimmingCharacters(in: .whitespaces).lowercased()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(comms.contacts.filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.number.contains(q) }) { c in
                            HStack(spacing: 10) {
                                Avatar(title: c.name, photo: c.photo, size: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    Text(c.number).font(.system(size: 11)).foregroundStyle(Color.orbitSecondary).lineLimit(1)
                                }
                                Spacer()
                                Button { comms.call(c.number) } label: {
                                    Image(systemName: "phone").font(.system(size: 13)).foregroundStyle(Color.orbit)
                                        .frame(width: 28, height: 28).background(Circle().fill(Color.orbitSurface))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button("Call") { comms.call(c.number) }
                                Button("Copy number") {
                                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c.number, forType: .string)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
        }
    }
}

/// Keypad, backspace and call. Typing on the Mac keyboard works too.
private struct Dialpad: View {
    @EnvironmentObject var comms: Comms
    @StateObject private var number = TextModel()
    private let keys: [(String, String)] = [("1", ""), ("2", "ABC"), ("3", "DEF"), ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
                                            ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"), ("*", ""), ("0", "+"), ("#", "")]
    private let cols = Array(repeating: GridItem(.fixed(56), spacing: 18), count: 3)

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 2)
            TextField("", text: $number.text)
                .textFieldStyle(.plain)
                .font(.system(size: 28, weight: .light))
                .multilineTextAlignment(.center)
                .frame(width: 280, height: 36)
                .onSubmit { if !number.text.isEmpty { comms.call(number.text) } }
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(keys, id: \.0) { k in
                    Button { number.text += k.0 } label: {
                        VStack(spacing: 0) {
                            Text(k.0).font(.system(size: 22, weight: .regular))
                            Text(k.1).font(.system(size: 8, weight: .semibold)).foregroundStyle(Color.orbitSecondary)
                                .frame(height: 9)
                        }
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.orbitSurface))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 18) {
                Color.clear.frame(width: 56, height: 1)
                Button { comms.call(number.text) } label: {
                    Image(systemName: "phone.fill").font(.system(size: 22)).foregroundStyle(.white)
                        .frame(width: 56, height: 56).background(Circle().fill(Color.orbitGreen))
                }
                .buttonStyle(.plain)
                .disabled(number.text.isEmpty)
                Button { if !number.text.isEmpty { number.text.removeLast() } } label: {
                    Image(systemName: "delete.left").font(.system(size: 18)).frame(width: 56, height: 56)
                }
                .buttonStyle(.plain).foregroundStyle(Color.orbitSecondary)
                .opacity(number.text.isEmpty ? 0 : 1)
            }
            Spacer(minLength: 2)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: Calls in the side popover

/// Recents / Contacts / Dialpad inside the popover beside the menu. An incoming or active call shows on top.
struct CallsSideView: View {
    @EnvironmentObject var comms: Comms
    @StateObject private var tab = TextModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SideHeader(icon: "phone", title: "Calls") {
                Button("Refresh") { LinkServer.shared.send(["t": "calls_query"]); comms.loadContacts() }
            }
            Picker("", selection: Binding(get: { tab.text.isEmpty ? "recents" : tab.text }, set: { tab.text = $0 })) {
                Text("Recents").tag("recents")
                Text("Contacts").tag("contacts")
                Text("Dialpad").tag("dialpad")
            }
            .pickerStyle(.segmented).labelsHidden()
            if comms.ringing != nil || comms.inCall { CallBanner() }
            Group {
                switch tab.text {
                case "contacts": ContactsList()
                case "dialpad": Dialpad()
                default: RecentsList()
                }
            }
            .frame(height: 400)
        }
    }
}

// MARK: Apps (side popover)


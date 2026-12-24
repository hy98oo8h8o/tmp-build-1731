import SwiftUI

/// Recent calls. Tap = call. Swipe = text, call or remove. Missed ones are red.
struct CallsView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    let openMessages: (String) -> Void
    @State private var filter = Filter.all
    @State private var info: PhoneEntry?
    @State private var problem: String?
    @State private var clearing = false
    @ObservedObject private var extras = ArcExtras.shared

    private enum Filter: String, CaseIterable { case all = "All", missed = "Missed", incoming = "Incoming", outgoing = "Outgoing" }

    init(bridge: BluetoothBridgeService, sim: SimFeatures, openMessages: @escaping (String) -> Void) {
        self.bridge = bridge
        self.sim = sim
        self.openMessages = openMessages
    }

    private var calls: [RelayRecentCall] {
        switch filter {
        case .all: bridge.recentCalls
        case .missed: bridge.recentCalls.filter(\.isMissed)
        case .incoming: bridge.recentCalls.filter { !$0.outgoing }
        case .outgoing: bridge.recentCalls.filter(\.outgoing)
        }
    }

    var body: some View {
        let shown = calls
        List {
            PageTitle(title: "Calls") {
                if !bridge.recentCalls.isEmpty {
                    Menu {
                        Button(role: .destructive) { clearing = true } label: { Label(L("Clear this list"), systemImage: "trash") }
                    } label: { IconFace(icon: "ellipsis") }.accessibilityLabel(L("More"))
                }
            }.arcRow(line: false)
            if !extras.favorites.isEmpty {
                FavoritesRow(bridge: bridge, call: { problem = bridge.placeCall($0) }, text: openMessages).arcRow()
            }
            FilterStrip(items: Filter.allCases, title: \.rawValue, chosen: $filter).arcRow()
            if shown.isEmpty {
                EmptyNote(title: L(filter == .all ? "No calls yet" : "Nothing here"), text: L("Calls through your SIM phone appear here.")).arcRow(line: false)
            }
            ForEach(shown) { call in row(call) }
        }
        .arcList()
        .modifier(PullToSync(on: sim.has(.history) && bridge.isConnected) { sim.syncHistory() })
        .problemAlert($problem, bridge: bridge)
        .sheet(item: $info) { ContactSheet(bridge: bridge, sim: sim, entry: $0).arcSurroundings() }
        .confirmationDialog(L("Remove these calls from ArcRing? The SIM phone keeps its own list."), isPresented: $clearing, titleVisibility: .visible) {
            Button(L("Remove"), role: .destructive) { bridge.deleteRecents(shown.map(\.id)) }
            Button(L("Cancel"), role: .cancel) {}
        }
    }

    private func row(_ call: RelayRecentCall) -> some View {
        let name = bridge.shownName(call.number, fallback: call.name)
        let red = call.isMissed
        return HStack(spacing: 4) {
            Button { problem = bridge.placeCall(call.number) } label: {
                HStack(spacing: 14) {
                    PersonTile(name: name, number: call.number)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.arc(.headline, .medium)).foregroundStyle(red ? ArcRingPalette.redOnPage : ArcRingPalette.textOnPage).lineLimit(1)
                        Text(detail(call)).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Text(ArcFormat.when(call.date)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                }.padding(.vertical, 11).contentShape(Rectangle())
            }
            .buttonStyle(RowStyle()).accessibilityElement(children: .combine).accessibilityHint(L("Calls this number"))
            Button { info = PhoneEntry(name: name, number: call.number) } label: { IconFace(icon: "info.circle", size: 19) }
                .buttonStyle(PressStyle()).padding(.trailing, -10).accessibilityLabel(L("Details for %@", name))
        }
        .arcRow()
        .contextMenu {
            if !PhoneEntry.digits(call.number).isEmpty {
                Button { openMessages(call.number) } label: { Label(L("Text"), systemImage: "text.bubble") }
                RemindMenu(title: L("Call back %@", name), text: ltr(PhoneNumbers.pretty(call.number)), number: call.number) { problem = $0 }
                Button { extras.toggleFavorite(call.number) } label: {
                    Label(L(extras.isFavorite(call.number) ? "Remove from favorites" : "Add to favorites"), systemImage: extras.isFavorite(call.number) ? "star.slash" : "star")
                }
                Button { UIPasteboard.general.string = PhoneNumbers.dialable(call.number) } label: { Label(L("Copy number"), systemImage: "doc.on.doc") }
            }
        }
        .swipeActions(edge: .leading) {
            if !PhoneEntry.digits(call.number).isEmpty {
                Button { openMessages(call.number) } label: { Label(L("Text"), systemImage: "text.bubble") }.tint(Color(white: 0.2))
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { bridge.deleteRecents([call.id]) } label: { Label(L("Remove"), systemImage: "trash") }.tint(ArcRingPalette.redFill)
        }
    }

    private func detail(_ call: RelayRecentCall) -> String {
        if call.isMissed { return L("Missed") }
        let way = L(call.outgoing ? "Outgoing" : "Incoming")
        guard let seconds = call.seconds, seconds > 0 else { return way }
        return way + " · " + ltr(ArcFormat.duration(seconds))
    }
}

/// Pull down to get the SIM phone's list again, only when it can give one.
struct PullToSync: ViewModifier {
    let on: Bool
    let run: () -> Void
    func body(content: Content) -> some View {
        if on { content.refreshable { run(); try? await Task.sleep(for: .milliseconds(600)) } } else { content }
    }
}

import SwiftUI

/// What is being dialed. The number stands on the page, the keys are in the glass; both read this.
@MainActor
final class Dialer: ObservableObject {
    @Published private(set) var number = ""
    @Published var problem: String?
    /// A carrier code waiting for H's yes.
    @Published var askCode: String?

    func type(_ key: Character) {
        guard number.count < 40 else { return }
        number.append(key)
        Haptic.key()
        ArcSounds.shared.key(key)
    }
    func deleteLast() { if !number.isEmpty { number.removeLast(); Haptic.key() } }
    func set(_ text: String) { number = String(text.prefix(40)) }

    func paste() {
        let text = PhoneNumbers.dialable(UIPasteboard.general.string ?? "")
        if text.isEmpty || text.contains(where: \.isLetter) || PhoneNumbers.latin(text).allSatisfy({ !$0.isNumber }) { problem = "There is no phone number to paste." }
        else { set(text) }
    }

    func call(_ target: String, _ bridge: BluetoothBridgeService) {
        guard !target.isEmpty else { problem = "Type a number first."; return }
        if SimFeatures.isCarrierCode(target) {
            if bridge.sim.has(.ussd) { askCode = target } else { problem = "This SIM phone can't send carrier codes." }
            return
        }
        problem = bridge.placeCall(target)
    }
}

/// The page above the keys: the number, very large, and who it probably is.
struct KeypadPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var dialer: Dialer
    let openSettings: () -> Void
    let openMessages: () -> Void
    @ObservedObject private var extras = ArcExtras.shared
    @State private var match: PhoneEntry?
    @State private var page: Page?
    private enum Page: String, Identifiable { case today, emergency; var id: String { rawValue } }

    init(bridge: BluetoothBridgeService, dialer: Dialer, openSettings: @escaping () -> Void, openMessages: @escaping () -> Void) {
        self.bridge = bridge
        self.dialer = dialer
        self.openSettings = openSettings
        self.openMessages = openMessages
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if bridge.isConnected, !bridge.isSample {
                    Button(action: openSettings) {
                        HStack(spacing: 8) {
                            Circle().fill(ArcRingPalette.greenOnPage).frame(width: 8, height: 8)
                            Text(L("Connected")).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityHint(L("Opens Settings"))
                }
                Spacer()
                Button { page = .emergency } label: {
                    HStack(spacing: 7) { Image(systemName: "light.beacon.max").font(.system(size: 15, weight: .semibold)); Text(L("Emergency")).font(.arc(.subheadline, .semibold)) }
                        .foregroundStyle(ArcRingPalette.redOnPage).frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Emergency numbers"))
            }.frame(minHeight: 44)
            if dialer.number.isEmpty { ViewThatFits(in: .vertical) { glance; todayLine; Color.clear.frame(height: 0) } }
            Spacer(minLength: 0)
            number
            suggestion.frame(height: 68).animation(.easeOut(duration: 0.18), value: match?.number)
        }
        .padding(.horizontal, 24).padding(.bottom, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .task(id: dialer.number) {
            // The one contact that fits best: digits of the number, or the letters on the keys (2-2-6 = "Cam").
            let typed = dialer.number
            match = PhoneEntry.digits(typed).count >= 2 && !SimFeatures.isCarrierCode(typed) ? bridge.searchContacts(typed).first : nil
        }
        .problemAlert($dialer.problem, bridge: bridge)
        .sheet(item: $page) { choice in
            HandySheet {
                if choice == .emergency { EmergencyPage(bridge: bridge) }
                else { TodayPage(bridge: bridge, sim: bridge.sim) { page = nil; openMessages() } }
            }
        }
        .alert(L("Send this code to your carrier?"), isPresented: Binding(get: { dialer.askCode != nil }, set: { if !$0 { dialer.askCode = nil } }), presenting: dialer.askCode) { code in
            Button(L("Send")) { dialer.problem = bridge.sim.startCarrierCode(code) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { code in Text(L("The SIM phone sends %@. Some codes cost money or change your plan.", ltr(code))) }
    }

    /// The free space above the keys: what is waiting. Gone as soon as a number is typed.
    private var glance: some View {
        let back = extras.callsToReturn(bridge.recentCalls).count, texts = bridge.unreadTexts
        return Button { page = .today } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(L("Today")).font(.arcBig(34, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                    Image(systemName: "chevron.forward").font(.system(size: 17, weight: .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                }
                if back + texts == 0 { Text(L("All done for now")).font(.arc(.title3)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
                if back > 0 { fact(back, "Calls to return") }
                if texts > 0 { fact(texts, "Unread texts") }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).padding(.top, 12).arrives(2).accessibilityElement(children: .combine)
    }
    private var todayLine: some View {
        Button { page = .today } label: { Text(L("Today")).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).frame(minHeight: 44).contentShape(Rectangle()) }.buttonStyle(PressStyle())
    }
    private func fact(_ count: Int, _ title: String) -> some View {
        HStack(spacing: 10) {
            Text(ArcFormat.count(count)).font(.arcFixed(20, .semibold)).foregroundStyle(ArcRingPalette.redOnPage).rolls(count)
            Text(L(title)).font(.arc(.title3)).foregroundStyle(ArcRingPalette.textOnPage)
        }
    }

    private var number: some View {
        let empty = dialer.number.isEmpty
        return Text(empty ? " " : PhoneNumbers.pretty(dialer.number))
            .font(.arcBig(54, .regular)).foregroundStyle(ArcRingPalette.textOnPage).minimumScaleFactor(0.35).lineLimit(1)
            .rolls(dialer.number)
            .frame(maxWidth: .infinity, minHeight: 72).contentShape(Rectangle())
            .environment(\.layoutDirection, .leftToRight)
            .overlay {
                if empty { Text(L("Type a number")).font(.arc(.title3)).foregroundStyle(ArcRingPalette.secondaryOnPage).allowsHitTesting(false) }
            }
            .contextMenu {
                Button { dialer.paste() } label: { Label(L("Paste"), systemImage: "doc.on.clipboard") }
                if !empty {
                    Button { UIPasteboard.general.string = dialer.number } label: { Label(L("Copy"), systemImage: "doc.on.doc") }
                    Button(role: .destructive) { dialer.set("") } label: { Label(L("Clear"), systemImage: "xmark") }
                }
            }
            .gesture(DragGesture(minimumDistance: 24).onEnded { value in
                if abs(value.translation.width) > abs(value.translation.height) { dialer.deleteLast() }
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(empty ? L("No number typed") : dialer.number)
            .accessibilityHint(L("Hold to paste. Swipe to delete the last digit."))
    }

    @ViewBuilder private var suggestion: some View {
        if let match {
            HStack(spacing: 12) {
                Button { dialer.set(match.dialableNumber) } label: {
                    HStack(spacing: 12) {
                        PersonTile(name: match.name, number: match.number, size: 44, round: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(match.name).font(.arc(.headline, .semibold)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(1)
                            Text(ltr(PhoneNumbers.pretty(match.number))).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnGlass).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(RowStyle())
                Button { dialer.call(match.dialableNumber, bridge) } label: {
                    Image(systemName: "phone.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnGreen)
                        .frame(width: 44, height: 44).background(ArcRingPalette.greenFill, in: Circle()).contentShape(Circle())
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Call %@", match.name))
            }
            .padding(.horizontal, 12).frame(maxHeight: .infinity).background { GlossPiece(corner: 24) }
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        } else {
            Color.clear
        }
    }
}

/// The glossy keys on the page, with add, call and delete under them.
struct DialKeys: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var dialer: Dialer
    let height: CGFloat
    @State private var deleting: Task<Void, Never>?
    @State private var repeated = false
    @State private var adding = false
    @State private var choosing: SpeedKey?

    init(bridge: BluetoothBridgeService, dialer: Dialer, height: CGFloat) {
        self.bridge = bridge
        self.dialer = dialer
        self.height = height
    }

    var body: some View {
        // The page above keeps at least 190 pt, also on a small iPhone.
        let key = min(66, max(44, (height - 190 - 186) / 4))
        let empty = dialer.number.isEmpty
        VStack(spacing: 12) {
            KeySheet(keyHeight: key, longZero: true, hold: holdKey) { dialer.type($0) }
            HStack(spacing: 12) {
                Button { adding = true } label: { side("person.badge.plus") }
                    .buttonStyle(PressStyle()).accessibilityLabel(L("Add to contacts"))
                    .disabled(PhoneEntry.digits(dialer.number).isEmpty).opacity(PhoneEntry.digits(dialer.number).isEmpty ? 0.35 : 1)
                Button {
                    Haptic.answer()
                    // Empty line: the last number comes back, a second tap calls it.
                    if empty, let last = bridge.recentCalls.first(where: \.outgoing) { dialer.set(PhoneNumbers.dialable(last.number)) } else { dialer.call(dialer.number, bridge) }
                } label: {
                    Image(systemName: "phone.fill").font(.system(size: 25, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnGreen)
                        .frame(maxWidth: .infinity, minHeight: 64)
                        .background {
                            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
                            shape.fill(ArcRingPalette.greenFill)
                                .overlay { shape.fill(LinearGradient(colors: [.white.opacity(0.28), .clear], startPoint: .top, endPoint: .center)) }
                                .shadow(color: .black.opacity(0.20), radius: 7, y: 4)
                        }
                        .contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Call"))
                Button { if !repeated { dialer.deleteLast() } } label: { side("delete.left") }
                    .buttonStyle(PressStyle()).opacity(empty ? 0.35 : 1)
                    .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in startDeleting() }.onEnded { _ in stopDeleting() })
                    .accessibilityLabel(L("Delete")).accessibilityHint(L("Hold to delete repeatedly"))
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.horizontal, 22).padding(.top, 10).padding(.bottom, 14)
        .sheet(item: $choosing) { item in SpeedPicker(bridge: bridge, item: item) { choosing = nil } }
        .sheet(isPresented: $adding) {
            ContactEditor(bridge: bridge, sim: bridge.sim, mode: .new(number: dialer.number)).arcSurroundings()
        }
    }

    /// Only on an empty line: in the middle of a number a slow finger must not start a call.
    private func holdKey(_ key: Character) {
        guard dialer.number.isEmpty else { dialer.type(key); return }
        if let number = ArcExtras.shared.speed[String(key)] { Haptic.answer(); dialer.call(number, bridge) } else { Haptic.tap(); choosing = SpeedKey(key: key) }
    }

    private func side(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 22, weight: .regular)).foregroundStyle(ArcRingPalette.textOnGlass)
            .frame(width: 78, height: 64).background { GlossPiece(corner: 26) }.contentShape(Rectangle())
    }

    private func startDeleting() {
        guard deleting == nil else { return }
        repeated = false
        deleting = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            while !Task.isCancelled, !dialer.number.isEmpty {
                repeated = true
                dialer.deleteLast()
                try? await Task.sleep(for: .milliseconds(70))
            }
        }
    }

    private func stopDeleting() {
        deleting?.cancel()
        deleting = nil
        Task { @MainActor in
            await Task.yield()
            if deleting == nil { repeated = false }
        }
    }
}

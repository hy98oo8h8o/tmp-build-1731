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
    @State private var match: PhoneEntry?

    init(bridge: BluetoothBridgeService, dialer: Dialer, openSettings: @escaping () -> Void) {
        self.bridge = bridge
        self.dialer = dialer
        self.openSettings = openSettings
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
            }.frame(minHeight: 44)
            Spacer(minLength: 0)
            number
            suggestion.frame(height: 64)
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
        .alert(L("Send this code to your carrier?"), isPresented: Binding(get: { dialer.askCode != nil }, set: { if !$0 { dialer.askCode = nil } }), presenting: dialer.askCode) { code in
            Button(L("Send")) { dialer.problem = bridge.sim.startCarrierCode(code) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { code in Text(L("The SIM phone sends %@. Some codes cost money or change your plan.", ltr(code))) }
    }

    private var number: some View {
        let empty = dialer.number.isEmpty
        return Text(empty ? " " : PhoneNumbers.pretty(dialer.number))
            .font(.arcBig(60)).foregroundStyle(ArcRingPalette.textOnPage).minimumScaleFactor(0.35).lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading).contentShape(Rectangle())
            .environment(\.layoutDirection, .leftToRight)
            .overlay(alignment: .leading) {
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
                        PersonTile(name: match.name, number: match.number, size: 42)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(match.name).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                            Text(ltr(PhoneNumbers.pretty(match.number))).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(RowStyle())
                Button { dialer.call(match.dialableNumber, bridge) } label: {
                    Image(systemName: "phone.fill").font(.system(size: 20, weight: .medium)).foregroundStyle(ArcRingPalette.greenOnPage)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Call %@", match.name))
            }
        } else {
            Color.clear
        }
    }
}

/// The keys in the raised glass, with add, call and delete under them.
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
        let key = min(70, max(44, (height - 190 - 150) / 4))
        let empty = dialer.number.isEmpty
        VStack(spacing: 10) {
            KeySheet(keyHeight: key, longZero: true, hold: holdKey) { dialer.type($0) }
            HStack(spacing: 10) {
                Button { adding = true } label: { side("person.badge.plus") }
                    .buttonStyle(PressStyle()).accessibilityLabel(L("Add to contacts"))
                    .disabled(PhoneEntry.digits(dialer.number).isEmpty).opacity(PhoneEntry.digits(dialer.number).isEmpty ? 0.35 : 1)
                Button { Haptic.answer(); dialer.call(dialer.number, bridge) } label: {
                    Image(systemName: "phone.fill").font(.system(size: 25, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnGreen)
                        .frame(maxWidth: .infinity, minHeight: 62)
                        .background(ArcRingPalette.greenFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Call"))
                Button { if !repeated { dialer.deleteLast() } } label: { side("delete.left") }
                    .buttonStyle(PressStyle()).opacity(empty ? 0.35 : 1)
                    .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in startDeleting() }.onEnded { _ in stopDeleting() })
                    .accessibilityLabel(L("Delete")).accessibilityHint(L("Hold to delete repeatedly"))
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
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
            .frame(width: 84, height: 62).contentShape(Rectangle())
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

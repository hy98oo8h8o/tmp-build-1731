import SwiftUI
import Combine

extension PhoneEntry {
    /// A number H typed, cleaned up for dialing; nil when the text is a name or too short to be a number.
    static func typedNumber(_ text: String) -> String? {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.contains(where: \.isLetter), digits(source).count >= 3 else { return nil }
        var result = source.hasPrefix("+") ? "+" : ""
        for character in source {
            if let digit = character.wholeNumberValue, (0...9).contains(digit) { result += String(digit) }
            else if character == "*" || character == "#" { result.append(character) }
        }
        return result
    }

    /// One key per person: +98 912…, 0098 912… and 0912… are the same conversation. Named senders keep their name.
    static func threadKey(_ sender: String) -> String {
        let trimmed = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = national(digits(trimmed))
        return number.isEmpty || trimmed.contains(where: \.isLetter) ? trimmed.lowercased() : number
    }
}

/// What is open above the pages.
@MainActor
enum AppSheets {
    private static var windows: [UIWindow] { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows) }
    static var pages: UIWindow? { windows.first { $0.windowLevel == .normal } }
    static var open: Bool { pages?.rootViewController?.presentedViewController != nil }

    static func close(then go: @escaping () -> Void) {
        guard open, let root = pages?.rootViewController else { go(); return }
        root.dismiss(animated: false) { go() }
    }

    static func askEmergency(_ service: ServiceNumber, call: @escaping () -> Void) {
        guard var top = (windows.first(where: \.isKeyWindow) ?? pages)?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        guard !(top is UIAlertController) else { return }
        let alert = UIAlertController(title: L("Call %@?", ltr(service.number) + " " + L(service.name)), message: L(service.note), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: L("Call"), style: .destructive) { _ in call() })
        top.present(alert, animated: true)
    }
}

extension BluetoothBridgeService {
    /// Dials, or says why it can't. The call screen opens by itself once this works.
    /// Emergency numbers always ask first, wherever the tap came from.
    func placeCall(_ number: String, confirmed: Bool = false) -> String? {
        let clean = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !PhoneEntry.digits(clean).isEmpty, !clean.contains(where: \.isLetter) else { return "This sender has no phone number to call." }
        if isSample { return "The sample phone can't make calls. Connect your own SIM phone for that." }
        guard canDial else { return "ArcRing is not connected to the SIM phone." }
        if outgoingCallID != nil, activeCallID == nil { return "A call is already being placed." }
        if !confirmed, let service = ServiceNumber.emergencyOne(clean) {
            AppSheets.askEmergency(service) { [weak self] in
                guard let self, let why = self.placeCall(clean, confirmed: true) else { return }
                self.sim.notice = L(why)
            }
            return nil
        }
        let before = outgoingCallID
        dialOnAndroid(clean)
        guard outgoingCallID != before else { return lastSendStatus.isEmpty ? "The SIM phone could not be reached. Try again." : lastSendStatus }
        return nil
    }
}

// MARK: - Connecting

/// One connect attempt, shared by every Connect / tap-to-retry button, so each of them shows progress and the reason.
@MainActor
final class ConnectAttempt: ObservableObject {
    static let shared = ConnectAttempt()
    @Published private(set) var running = false
    @Published private(set) var failure: String?

    func begin(_ bridge: BluetoothBridgeService) {
        guard !running, !bridge.isConnected else { return }
        running = true
        failure = nil
        bridge.reconnect()
        Task {
            var left = 15.0
            var extended = false
            while left > 0, !bridge.isConnected {
                try? await Task.sleep(for: .milliseconds(250))
                left -= 0.25
                if !extended, Self.waitsForApproval(bridge) { extended = true; left = 60 }
            }
            running = false
            failure = bridge.isConnected ? nil : Self.reason(bridge)
        }
    }

    func clearFailure() { if failure != nil { failure = nil } }

    private static func waitsForApproval(_ bridge: BluetoothBridgeService) -> Bool {
        bridge.status.localizedCaseInsensitiveContains("approval")
    }

    private static func reason(_ bridge: BluetoothBridgeService) -> String {
        if waitsForApproval(bridge) { return L("The SIM phone has not approved this iPhone. Approve it there, then try again.") }
        let base = L("The SIM phone did not answer. Open ArcRing Bridge on it, with both phones on the same Wi-Fi or this one on its hotspot.")
        if let error = bridge.connectionError { return error.contains("Local Network") ? L(error) : base + " " + L(error) }
        return base
    }
}

/// "Can't do that" with a way forward, instead of a button that silently does nothing.
private struct ProblemAlert: ViewModifier {
    @Binding var problem: String?
    @ObservedObject var bridge: BluetoothBridgeService
    func body(content: Content) -> some View {
        content.alert(L("Couldn't do that"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            if !bridge.isConnected, !bridge.isSample { Button(L("Connect")) { ConnectAttempt.shared.begin(bridge) } }
            Button(L("OK"), role: .cancel) {}
        } message: { Text(L(problem ?? "")) }
    }
}

extension View {
    func problemAlert(_ problem: Binding<String?>, bridge: BluetoothBridgeService) -> some View {
        modifier(ProblemAlert(problem: problem, bridge: bridge))
    }
}

/// An empty page says so in one or two plain sentences. No picture.
struct EmptyNote: View {
    let title: String
    let text: String
    var surface = ArcSurface.page
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.arc(.title3, .semibold)).foregroundStyle(surface.text)
            Text(text).font(.arc(.subheadline)).foregroundStyle(surface.secondary)
        }
        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 24)
        .accessibilityElement(children: .combine)
    }
}

/// Search: a word on the page with the line under it. The line turns black while you type.
struct SearchField: View {
    @Binding var text: String
    var prompt = "Search"
    var surface = ArcSurface.page
    @FocusState private var typing: Bool
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 16, weight: .medium)).foregroundStyle(surface.secondary)
            TextField("", text: $text, prompt: Text(L(prompt)).foregroundStyle(surface.secondary))
                .font(.arc(.body)).foregroundStyle(surface.text).tint(surface.text).focused($typing)
                .autocorrectionDisabled().submitLabel(.search).accessibilityLabel(L(prompt))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(surface.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Clear search"))
            }
        }
        .frame(minHeight: 46).contentShape(Rectangle()).onTapGesture { typing = true }
        .overlay(alignment: .bottom) { Rectangle().fill(typing ? surface.text : surface.hairline).frame(height: typing ? 1.5 : 0.7) }
    }
}

extension View {
    /// Lists here are plain rows on the page, divided by hairlines.
    func arcRow(line: Bool = true) -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 22))
            .listRowBackground(Color.clear)
            .listRowSeparator(line ? .visible : .hidden, edges: .bottom).listRowSeparator(.hidden, edges: .top)
            .listRowSeparatorTint(ArcRingPalette.hairlineOnPage)
    }
    func arcList() -> some View {
        listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 1).background(ArcBackground())
    }
    /// Forms use the same plain rows.
    func arcForm(_ title: String) -> some View {
        foregroundStyle(ArcRingPalette.textOnPage).font(.arc(.body))
            .scrollDismissesKeyboard(.interactively).scrollContentBackground(.hidden).background(ArcBackground())
            .navigationTitle(L(title)).navigationBarTitleDisplayMode(.inline)
    }
}

/// Swipe back from the edge; iOS takes that away when its own bar is hidden.
private struct EdgeBack: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    let on: Bool
    let back: () -> Void
    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 25, coordinateSpace: .global).onEnded { value in
            guard on, abs(value.translation.height) < 80 else { return }
            let flipped = direction == .rightToLeft
            let fromEdge = flipped ? UIScreen.main.bounds.width - value.startLocation.x : value.startLocation.x
            if fromEdge < 28, (flipped ? -1 : 1) * value.translation.width > 90 { back() }
        })
    }
}

extension View {
    func edgeBack(_ on: Bool = true, _ back: @escaping () -> Void) -> some View { modifier(EdgeBack(on: on, back: back)) }
}

/// A name for a caller or sender: the contact, or the number in a readable form.
extension BluetoothBridgeService {
    func shownName(_ number: String, fallback: String? = nil) -> String {
        if let name = displayName(number) ?? fallback, !name.isEmpty, name != number { return name }
        if let service = ServiceNumber.find(number) { return L(service.name) }
        return number.isEmpty ? L("Unknown caller") : ltr(PhoneNumbers.pretty(number))
    }
}

enum AppSettings {
    @MainActor static func open() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}

// MARK: - Messages: unread and unsent

/// Which received texts H has seen. Everything already on the phone at the first start counts as seen.
@MainActor
final class ReadState: ObservableObject {
    static let shared = ReadState()
    private static let key = "arcRingSeenMessages"
    @Published private var seen = Set(UserDefaults.standard.stringArray(forKey: ReadState.key) ?? [])

    func prepare(_ messages: [RelayMessage]) {
        if UserDefaults.standard.object(forKey: Self.key) == nil { seen = Set(messages.map(\.id)); save() }
    }
    func isUnread(_ message: RelayMessage) -> Bool { message.outgoing != true && !seen.contains(message.id) }
    func markRead(_ messages: [RelayMessage]) {
        let new = messages.filter(isUnread).map(\.id)
        guard !new.isEmpty else { return }
        seen.formUnion(new)
        save()
    }
    private func save() { UserDefaults.standard.set(Array(seen), forKey: Self.key) }
}

/// Texts on their way out. The bridge only adds a text to the thread after the SIM phone confirms it, so without
/// this a failed text simply vanished.
@MainActor
final class Outbox: ObservableObject {
    static let shared = Outbox()
    enum State: String, Codable { case sending, failed, unconfirmed }
    struct Item: Identifiable, Codable {
        var id = UUID().uuidString
        let number: String
        let text: String
        var date = Date()
        var state = State.sending
        var reason = ""
    }

    private static let key = "arcRingOutbox"
    @Published private(set) var items: [Item] = [] { didSet { save() } }
    private weak var bridge: BluetoothBridgeService?
    private var known = Set<String>()
    private var bag = Set<AnyCancellable>()

    func attach(_ bridge: BluetoothBridgeService) {
        guard self.bridge == nil else { return }
        self.bridge = bridge
        known = Set(bridge.messages.map(\.id))
        if let data = UserDefaults.standard.data(forKey: Self.key), var saved = try? JSONDecoder().decode([Item].self, from: data) {
            for index in saved.indices where saved[index].state == .sending { saved[index].state = .unconfirmed }
            items = saved
        }
        bridge.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.sync() }.store(in: &bag)
    }

    func items(for key: String) -> [Item] { items.filter { PhoneEntry.threadKey($0.number) == key } }

    /// Returns why it could not even start, or nil.
    func send(_ text: String, to number: String) -> String? {
        if let problem = blocked(number) { return problem }
        let item = Item(number: number, text: text)
        items.append(item)
        start(item.id)
        return nil
    }

    func retry(_ item: Item) -> String? {
        if let problem = blocked(item.number) { return problem }
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return nil }
        items[index].state = .sending
        items[index].reason = ""
        items[index].date = Date()
        start(item.id)
        return nil
    }

    func delete(_ item: Item) { items.removeAll { $0.id == item.id } }

    private func blocked(_ number: String) -> String? {
        guard let bridge, bridge.canSendSMS else { return "ArcRing is not connected to the SIM phone. The text was not sent." }
        if PhoneEntry.digits(number).isEmpty { return "This sender can't receive replies." }
        return bridge.isSending ? "The last text is still being sent. Try again in a moment." : nil
    }

    private func start(_ id: String) {
        guard let bridge, let item = items.first(where: { $0.id == id }) else { return }
        bridge.sendReply(to: item.number, text: item.text)
        // Refused on the spot: smsProgress may still hold the result of an older text, so don't read it here.
        if !bridge.isSending, let index = items.firstIndex(where: { $0.id == id }) {
            items[index].state = .failed
            items[index].reason = "The SIM phone could not be reached."
        }
    }

    private func sync() {
        guard let bridge else { return }
        for message in bridge.messages where !known.contains(message.id) {
            known.insert(message.id)
            guard message.outgoing == true else { continue }
            // Only a text from after the attempt can be its confirmation; an older one with the same words comes from the history.
            let matches = items.filter { $0.text == message.body && message.receivedAt > $0.date && PhoneEntry.threadKey($0.number) == PhoneEntry.threadKey(message.sender) }
            if let done = matches.first(where: { $0.state == .sending }) ?? matches.first { delete(done) }
        }
        guard !bridge.isSending, let index = items.firstIndex(where: { $0.state == .sending }) else { return }
        let progress = bridge.smsProgress ?? ""
        if progress.hasPrefix("Sent") {
            items.remove(at: index)
        } else if progress.isEmpty || progress.hasPrefix("Sending") || progress.hasPrefix("Not confirmed") {
            items[index].state = .unconfirmed
        } else {
            items[index].state = .failed
            items[index].reason = progress
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

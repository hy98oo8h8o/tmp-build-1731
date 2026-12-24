import Combine
import Foundation
import UserNotifications

/// Texts that wait: for a chosen time, or a few seconds so H can still take them back.
/// A text leaves this list BEFORE it goes to the outbox, so it can never go out twice.
@MainActor
final class SendLater: ObservableObject {
    static let shared = SendLater()
    struct Item: Identifiable, Codable, Equatable {
        var id = UUID().uuidString
        let number: String
        let text: String
        var due: Date
        /// Only the short pause for "Undo".
        var undo = false
        /// Its time passed without a SIM phone. Never sent without asking after that.
        var missed = false
    }

    private static let key = "arcRingSendLater"
    private static let patience: TimeInterval = 900
    private static let notice = "later-"
    @Published private(set) var items: [Item] = [] {
        didSet { if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: Self.key) } }
    }
    /// 0 = texts go out at once.
    @Published var undoSeconds = UserDefaults.standard.integer(forKey: "arcRingUndoSend") { didSet { UserDefaults.standard.set(undoSeconds, forKey: "arcRingUndoSend") } }
    private weak var bridge: BluetoothBridgeService?
    private var loop: Task<Void, Never>?

    func attach(_ bridge: BluetoothBridgeService) {
        guard self.bridge == nil else { return }
        self.bridge = bridge
        if let data = UserDefaults.standard.data(forKey: Self.key), let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved.map { item in
                var item = item
                if Date().timeIntervalSince(item.due) > (item.undo ? 120 : Self.patience) { item.missed = true }
                return item
            }
        }
        run()
    }

    func items(for key: String) -> [Item] { items.filter { PhoneEntry.threadKey($0.number) == key }.sorted { $0.due < $1.due } }

    /// Returns why it did not work, or nil.
    func add(_ text: String, to number: String, at due: Date, undo: Bool = false) -> String? {
        guard let bridge, !bridge.isSample else { return "The sample phone can't send texts later." }
        guard due > Date() else { return "That time has already passed today." }
        let item = Item(number: number, text: text, due: due, undo: undo)
        items.append(item)
        warn(item, name: bridge.shownName(number))
        run()
        return nil
    }

    func delete(_ item: Item) { items.removeAll { $0.id == item.id }; unwarn(item) }

    /// Returns why it could not even start, or nil.
    func sendNow(_ item: Item) -> String? {
        guard let bridge, !bridge.isSample else { return "The sample phone can't send texts later." }
        guard let place = items.firstIndex(where: { $0.id == item.id }) else { return nil }
        let kept = items.remove(at: place)
        if let problem = Outbox.shared.send(kept.text, to: kept.number) { items.append(kept); return problem }
        unwarn(kept)
        return nil
    }

    /// ArcRing leaves the screen: what only waited for "Undo" goes out now.
    func leaving() {
        guard items.contains(where: { $0.undo && !$0.missed }) else { return }
        for index in items.indices where items[index].undo && !items[index].missed { items[index].due = min(items[index].due, Date()) }
        step()
        run()
    }

    private func run() {
        loop?.cancel()
        guard items.contains(where: { !$0.missed }) else { loop = nil; return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.step()
                guard let next = self.items.filter({ !$0.missed }).map(\.due).min() else { return }
                let wait = next.timeIntervalSinceNow
                try? await Task.sleep(for: .seconds(wait <= 0 ? 1 : min(wait, 20)))
            }
        }
    }

    private func step() {
        guard let bridge, !bridge.isSample else { return }
        let now = Date()
        guard let item = items.filter({ !$0.missed && $0.due <= now }).min(by: { $0.due < $1.due }), let place = items.firstIndex(where: { $0.id == item.id }) else { return }
        if now.timeIntervalSince(item.due) > (item.undo ? 120 : Self.patience) { items[place].missed = true; return }
        guard bridge.canSendSMS, !bridge.isSending else { return }
        _ = sendNow(item)
    }

    /// If iOS stopped ArcRing before that time, H hears about it. Taken back as soon as the text is on its way.
    private func warn(_ item: Item, name: String) {
        let content = UNMutableNotificationContent()
        content.title = L("Text to %@ not sent yet", name)
        content.body = L("Open ArcRing to send it.")
        content.sound = .default
        content.userInfo = ["message": item.number]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, item.due.timeIntervalSinceNow + 90), repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notice + item.id, content: content, trigger: trigger), withCompletionHandler: nil)
    }
    private func unwarn(_ item: Item) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notice + item.id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notice + item.id])
    }
}

import Combine
import Foundation
import UserNotifications

/// H's own additions to people and texts: favorites, pins, mutes, notes, saved texts, quick replies, quiet hours. Only on this iPhone.
@MainActor
final class ArcExtras: ObservableObject {
    static let shared = ArcExtras()
    private static let store = UserDefaults.standard

    /// Keys from PhoneEntry.threadKey.
    @Published private(set) var pinned = ArcExtras.set("arcRingPinned") { didSet { Self.save(pinned, "arcRingPinned") } }
    @Published private(set) var muted = ArcExtras.set("arcRingMuted") { didSet { Self.save(muted, "arcRingMuted") } }
    @Published private(set) var saved = ArcExtras.set("arcRingSavedTexts") { didSet { Self.save(saved, "arcRingSavedTexts") } }
    /// In the order they were added.
    @Published private(set) var favorites = ArcExtras.store.stringArray(forKey: "arcRingFavorites") ?? [] { didSet { Self.store.set(favorites, forKey: "arcRingFavorites") } }
    @Published private var notes = (ArcExtras.store.dictionary(forKey: "arcRingNotes") as? [String: String]) ?? [:] { didSet { Self.store.set(notes, forKey: "arcRingNotes") } }
    /// Key "2"..."9" -> number.
    @Published private(set) var speed = (ArcExtras.store.dictionary(forKey: "arcRingSpeedDial") as? [String: String]) ?? [:] { didSet { Self.store.set(speed, forKey: "arcRingSpeedDial") } }
    func setSpeed(_ key: Character, _ number: String?) { speed[String(key)] = number.map { PhoneNumbers.dialable($0) } }
    /// nil = the built-in ones, in the chosen language.
    @Published private var ownReplies = ArcExtras.store.stringArray(forKey: "arcRingQuickReplies") { didSet { Self.store.set(ownReplies, forKey: "arcRingQuickReplies") } }

    @Published var quietAds = ArcExtras.store.bool(forKey: "arcRingQuietAds") { didSet { Self.store.set(quietAds, forKey: "arcRingQuietAds") } }
    @Published var quietHours = ArcExtras.store.bool(forKey: "arcRingQuietHours") { didSet { Self.store.set(quietHours, forKey: "arcRingQuietHours") } }
    /// Minutes since midnight.
    @Published var quietFrom = ArcExtras.store.object(forKey: "arcRingQuietFrom") as? Int ?? 23 * 60 { didSet { Self.store.set(quietFrom, forKey: "arcRingQuietFrom") } }
    @Published var quietTo = ArcExtras.store.object(forKey: "arcRingQuietTo") as? Int ?? 7 * 60 { didSet { Self.store.set(quietTo, forKey: "arcRingQuietTo") } }

    private static func set(_ key: String) -> Set<String> { Set(store.stringArray(forKey: key) ?? []) }
    private static func save(_ set: Set<String>, _ key: String) { store.set(Array(set), forKey: key) }
    private static func flip(_ set: inout Set<String>, _ key: String) { if set.remove(key) == nil { set.insert(key) } }

    // MARK: people

    func isPinned(_ number: String) -> Bool { pinned.contains(PhoneEntry.threadKey(number)) }
    func isMuted(_ number: String) -> Bool { muted.contains(PhoneEntry.threadKey(number)) }
    func togglePinned(_ number: String) { Self.flip(&pinned, PhoneEntry.threadKey(number)) }
    func toggleMuted(_ number: String) { Self.flip(&muted, PhoneEntry.threadKey(number)) }

    func isFavorite(_ number: String) -> Bool {
        let key = PhoneEntry.threadKey(number)
        return favorites.contains { PhoneEntry.threadKey($0) == key }
    }
    func toggleFavorite(_ number: String) {
        let key = PhoneEntry.threadKey(number)
        if isFavorite(number) { favorites.removeAll { PhoneEntry.threadKey($0) == key } } else { favorites.append(PhoneNumbers.dialable(number)) }
    }

    func note(_ number: String) -> String { notes[PhoneEntry.threadKey(number)] ?? "" }
    func setNote(_ text: String, for number: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        notes[PhoneEntry.threadKey(number)] = clean.isEmpty ? nil : clean
    }

    // MARK: calls to return

    /// Number key -> when H said it is settled.
    @Published private var settled = (ArcExtras.store.dictionary(forKey: "arcRingSettledCalls") as? [String: Date]) ?? [:] { didSet { Self.store.set(settled, forKey: "arcRingSettledCalls") } }
    /// Missed calls of the last two weeks.
    func callsToReturn(_ calls: [RelayRecentCall]) -> [CallToReturn] { CallToReturn.open(calls, done: settled, since: Date().addingTimeInterval(-14 * 86_400)) }
    func settle(_ item: CallToReturn) { settled[item.id] = Date() }

    // MARK: texts

    func isSaved(_ message: RelayMessage) -> Bool { saved.contains(message.id) }
    func toggleSaved(_ message: RelayMessage) { Self.flip(&saved, message.id) }

    private var kinds: [String: (code: String?, ad: Bool)] = [:]
    /// Remembered per text: the lists ask for it again and again.
    private func kind(_ message: RelayMessage) -> (code: String?, ad: Bool) {
        if let known = kinds[message.id] { return known }
        let made = message.outgoing == true ? (code: nil, ad: false)
            : (code: CodeFinder.find(in: message.body), ad: TextKinds.isAd(sender: message.sender, body: message.body))
        kinds[message.id] = made
        return made
    }
    func code(_ message: RelayMessage) -> String? { kind(message).code }
    func isAd(_ message: RelayMessage, known: Bool) -> Bool { !known && kind(message).ad }

    /// Should this text arrive without a sound? Codes always ring.
    func isSilent(_ message: RelayMessage, known: Bool, now: Date = Date()) -> Bool {
        if code(message) != nil { return false }
        if isMuted(message.sender) || (quietAds && isAd(message, known: known)) { return true }
        guard quietHours else { return false }
        let time = Calendar.current.dateComponents([.hour, .minute], from: now)
        return TextKinds.isQuiet((time.hour ?? 0) * 60 + (time.minute ?? 0), from: quietFrom, to: quietTo)
    }

    // MARK: quick replies

    static let builtIn = ["Can't talk right now.", "I'll call you back.", "On my way.", "Text me please."]
    var replies: [String] { ownReplies ?? Self.builtIn.map { ArcLanguage.text($0) } }
    func setReplies(_ list: [String]) { ownReplies = list }
    func resetReplies() { ownReplies = nil }
    var hasOwnReplies: Bool { ownReplies != nil }

    // MARK: reminders

    enum Later: String, CaseIterable, Identifiable {
        case tenMinutes = "In 10 minutes", hour = "In 1 hour", evening = "This evening at 8", tomorrow = "Tomorrow at 9"
        var id: String { rawValue }
        /// nil = that time has passed today.
        func date(_ now: Date = Date()) -> Date? {
            let calendar = Calendar.current
            switch self {
            case .tenMinutes: return now.addingTimeInterval(600)
            case .hour: return now.addingTimeInterval(3600)
            case .evening: return calendar.date(bySettingHour: 20, minute: 0, second: 0, of: now).flatMap { $0 > now ? $0 : nil }
            case .tomorrow: return calendar.date(byAdding: .day, value: 1, to: now).flatMap { calendar.date(bySettingHour: 9, minute: 0, second: 0, of: $0) }
            }
        }
    }

    struct Reminder: Identifiable, Equatable { let id: String; let title: String; let text: String; let date: Date }
    nonisolated static let remindPrefix = "remind-"

    /// Returns why it did not work, or nil.
    func remind(_ later: Later, title: String, text: String, number: String) async -> String? {
        guard let date = later.date() else { return "That time has already passed today." }
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return "Notifications are off for ArcRing, so it can't remind you." }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        content.userInfo = ["message": number, "at": date.timeIntervalSince1970]                    // opens the conversation, which has the call button
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
        do { try await center.add(UNNotificationRequest(identifier: Self.remindPrefix + UUID().uuidString, content: content, trigger: trigger)) }
        catch { return "The reminder could not be saved." }
        return nil
    }

    func reminders() async -> [Reminder] {
        await UNUserNotificationCenter.current().pendingNotificationRequests().compactMap { request -> Reminder? in
            guard request.identifier.hasPrefix(Self.remindPrefix), let at = request.content.userInfo["at"] as? Double else { return nil }
            return Reminder(id: request.identifier, title: request.content.title, text: request.content.body, date: Date(timeIntervalSince1970: at))
        }.sorted { $0.date < $1.date }
    }
    func removeReminder(_ id: String) { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id]) }
}

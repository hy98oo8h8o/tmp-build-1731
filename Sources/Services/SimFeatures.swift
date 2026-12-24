import Combine
import Foundation

/// Everything the SIM phone offers besides calls and texts: old texts and calls, its contacts, its status, "find my phone"
/// and carrier codes. All of it is optional, asked for one page at a time, and stands still during a call.
@MainActor
final class SimFeatures: ObservableObject {
    enum Feature: String, CaseIterable { case history, contacts, status, find, ussd, delete, swap }
    struct PhoneStatus: Equatable { var battery: Int?; var charging: Bool; var carrier: String; var bars: Int?; var airplane: Bool; var updated: Date }
    enum SyncState: Equatable { case idle, running, paused, done(Date), failed(String) }
    struct CarrierSession: Equatable {
        enum Step: Equatable { case waiting, reply(text: String, more: Bool), failed(String) }
        var code: String
        var step: Step
    }

    @Published private(set) var available: Set<Feature> = []
    @Published private(set) var phone: PhoneStatus?
    @Published private(set) var historyState = SyncState.idle
    @Published private(set) var contactsState = SyncState.idle
    @Published private(set) var syncedTexts = 0
    @Published private(set) var isFinding = false
    @Published private(set) var carrier: CarrierSession?
    /// The SIM phone refused something afterwards (deleting, find my phone). The screen shows it once and sets it to nil.
    @Published var notice: String?

    static let packetTypes: Set<String> = ["features", "status", "history_sms", "history_calls", "contacts_page", "contacts_same", "contact_result",
                                           "find_status", "ussd_reply", "sms_deleted"]
    private static let sampleAnswer = "This is the sample phone. That needs a real SIM phone."

    private unowned let bridge: BluetoothBridgeService
    init(bridge: BluetoothBridgeService) { self.bridge = bridge }

    func has(_ feature: Feature) -> Bool { available.contains(feature) }

    // MARK: called by the bridge service

    private var helloAt: TimeInterval?
    func gotHello() { helloAt = arcUptime() }

    func linkLost() {
        helloAt = nil
        waitingPulls = []
        if pull != nil { stopPull("The link was lost. It starts again when the SIM phone is back.") }
        if isFinding { isFinding = false }
        if carrier?.step == .waiting { failCarrier("The link was lost. The code is not sent again by itself.") }
    }

    /// Runs with the bridge's own loop.
    func tick(_ now: TimeInterval) {
        if let helloAt, now - helloAt > 6 { self.helloAt = nil; if !available.isEmpty { available = [] } }     // an old bridge took over
        if let asked = carrierAskedAt, now - asked > 70 { failCarrier("The network did not answer.") }
        guard let current = pull else { startNextPull(); return }
        if bridge.hasCall { pull?.tries = 0; setState(.paused, of: current.kind); return }
        if state(of: current.kind) == .paused { setState(.running, of: current.kind); ask(); return }
        guard let asked = current.askedAt, now - asked > 15 else { return }
        if current.tries < 3 { ask() } else { stopPull("The SIM phone did not answer.") }
    }
    var isBusy: Bool { pull != nil || carrierAskedAt != nil || !waitingPulls.isEmpty }

    func receive(_ type: String, _ data: Data) {
        switch type {
        case "history_sms", "history_calls", "contacts_page":
            // Up to 64 KB with pictures in it: read it off the main thread.
            Task { [weak self] in
                guard let page = await Self.read(type, data) else { return }
                self?.gotPage(page)
            }
        default:
            guard let packet = HistoryMerge.object(data) else { return }
            handle(type, packet)
        }
    }

    private func handle(_ type: String, _ packet: [String: Any]) {
        let id = packet["id"] as? String, body = packet["body"] as? String
        switch type {
        case "features":
            helloAt = nil
            available = Set((body ?? "").split(separator: ",").compactMap { Feature(rawValue: $0.trimmingCharacters(in: .whitespaces)) })
            if has(.history), isDue(.texts) { enqueue(.texts); enqueue(.calls) }
            if has(.contacts), isDue(.contacts) { enqueue(.contacts) }
        case "status":
            let values = (packet["body"] as? [String: Any]) ?? body.flatMap { HistoryMerge.object(Data($0.utf8)) }
            guard let values else { return }
            phone = PhoneStatus(battery: HistoryMerge.number(values["battery"]).flatMap { (0...100).contains($0) ? Int($0) : nil },
                                charging: HistoryMerge.flag(values["charging"]) ?? false,
                                carrier: HistoryMerge.string(values["carrier"]) ?? "",
                                bars: HistoryMerge.number(values["bars"]).flatMap { (0...5).contains($0) ? Int($0) : nil },
                                airplane: HistoryMerge.flag(values["airplane"]) ?? false, updated: Date())
        case "contacts_same":
            guard let current = pull, current.kind == .contacts, id == current.id else { return }
            finishPull()
        case "contact_result":
            guard let id, let waiter = waiters.removeValue(forKey: id) else { return }
            waiter.resume(returning: ["Saved", "Deleted"].contains(body ?? "") ? nil : body ?? "The SIM phone did not say whether it worked.")
        case "find_status":
            guard id == findID else { return }
            let on = HistoryMerge.flag(packet["on"]) ?? false
            if !on, isFinding, arcUptime() - findSince < 3, let body, !body.isEmpty { notice = body }        // it never started
            if isFinding != on { isFinding = on }
        case "sms_deleted":
            guard let id, let asked = deleting.removeValue(forKey: id) else { return }
            let gone = (packet["entries"] as? [Any])?.count ?? 0
            if body != "Deleted" { notice = body ?? "The SIM phone did not say whether it worked." }
            else if gone < asked { notice = "Some texts are still on the SIM phone. They are gone from ArcRing." }
        case "ussd_reply":
            guard carrier != nil, let id, id == carrierID else { return }
            carrierAskedAt = nil
            let text = HistoryMerge.clean(body ?? "")
            if HistoryMerge.flag(packet["failed"]) == true { failCarrier(text.isEmpty ? "The network did not answer." : text); return }
            carrier?.step = .reply(text: text.isEmpty ? "The network answered without a text." : text, more: HistoryMerge.flag(packet["more"]) ?? false)
        default:
            break
        }
    }

    // MARK: getting lists, page by page

    private enum Kind: String { case texts, calls, contacts }
    private struct Page: Sendable {
        var type: String
        var id: String?
        var next: String?
        var body: String?
        var first: Bool
        var rows: Int
        var texts: [HistoryMerge.Text] = []
        var calls: [HistoryMerge.Call] = []
        var contacts: [(contact: SimContact, photo: Data?)] = []
    }
    private struct Pull {
        let kind: Kind
        var id = UUID().uuidString
        var cursor = "0"
        var used: Set<String> = ["0"]                              // a cursor that comes twice would go round for ever
        var askedAt: TimeInterval?
        var tries = 0
        var hash = ""                                             // of the contacts we have
        var newHash = ""                                          // of the ones that are coming in
        var known: Set<String> = []
        var texts: [HistoryMerge.Text] = []
        var calls: [HistoryMerge.Call] = []
        var contacts: [SimContact] = []
        var photos: [String: Data] = [:]
    }
    private var pull: Pull?
    private var waitingPulls: [Kind] = []
    private var textsProblem: String?

    private nonisolated static func read(_ type: String, _ data: Data) async -> Page? {
        await Task.detached(priority: .utility) { () -> Page? in
            guard let object = HistoryMerge.object(data) else { return nil }
            var page = Page(type: type, id: object["id"] as? String, next: HistoryMerge.next(object), body: object["body"] as? String, first: HistoryMerge.flag(object["first"]) ?? false,
                            rows: HistoryMerge.entries(object).count)
            switch type {
            case "history_sms": page.texts = HistoryMerge.texts(object)
            case "history_calls": page.calls = HistoryMerge.calls(object)
            default: page.contacts = SimContacts.read(object)
            }
            return page
        }.value
    }

    func syncHistory() {
        if bridge.isSample { return }
        guard bridge.isConnected else { historyState = .failed("ArcRing is not connected to the SIM phone."); return }
        guard has(.history) else { historyState = .failed("The SIM phone needs a newer ArcRing Bridge for this."); return }
        UserDefaults.standard.set(false, forKey: Self.completeKey)
        enqueue(.texts); enqueue(.calls)
    }

    func syncContacts() {
        if bridge.isSample { return }
        guard bridge.isConnected else { contactsState = .failed("ArcRing is not connected to the SIM phone."); return }
        guard has(.contacts) else { contactsState = .failed("The SIM phone needs a newer ArcRing Bridge for this."); return }
        enqueue(.contacts)
    }

    private static let completeKey = "arcRingHistoryComplete"
    private static let contactsHashKey = "arcRingSimContactsHash"
    private var lastDone: [Kind: TimeInterval] = [:]
    private func isDue(_ kind: Kind) -> Bool { lastDone[kind].map { arcUptime() - $0 > 600 } ?? true }

    private func enqueue(_ kind: Kind) {
        guard pull?.kind != kind, !waitingPulls.contains(kind) else { return }
        waitingPulls.append(kind)
        if pull == nil { startNextPull() }
        bridge.wakeLoop()
    }

    private func startNextPull() {
        guard pull == nil, let kind = waitingPulls.first, bridge.isConnected, !bridge.hasCall else { return }
        waitingPulls.removeFirst()
        var next = Pull(kind: kind)
        if kind == .texts { syncedTexts = 0; next.known = bridge.knownTextIDs() }
        if kind == .contacts { next.hash = bridge.simContactCount == 0 ? "" : UserDefaults.standard.string(forKey: Self.contactsHashKey) ?? "" }
        pull = next
        setState(.running, of: kind)
        ask()
    }

    private func ask() {
        guard var current = pull else { return }
        current.askedAt = arcUptime()
        current.tries += 1
        pull = current
        var packet: [String: Any] = ["id": current.id, "since": current.cursor]
        switch current.kind {
        case .texts: packet["type"] = "history_get"; packet["body"] = "sms"
        case .calls: packet["type"] = "history_get"; packet["body"] = "calls"
        case .contacts: packet["type"] = "contacts_get"; packet["body"] = current.hash
        }
        bridge.sendObject(packet)
    }

    private func gotPage(_ page: Page) {
        guard var current = pull, page.id == current.id else { return }
        let kinds: [Kind: String] = [.texts: "history_sms", .calls: "history_calls", .contacts: "contacts_page"]
        guard kinds[current.kind] == page.type, current.askedAt != nil else { return }
        // "" and no next = the list could not be read; the sentence says why. (For contacts `body` is the hash, one word.)
        if page.rows == 0, page.next == nil, let why = page.body, why.contains(" ") { stopPull(why); return }
        current.askedAt = nil
        current.tries = 0
        if page.first { current.contacts = []; current.photos = [:]; current.used = ["0"] }        // the contacts changed meanwhile
        current.texts += page.texts
        current.calls += page.calls
        for row in page.contacts {
            current.contacts.append(row.contact)
            if let photo = row.photo, current.photos[row.contact.key] == nil { current.photos[row.contact.key] = photo }
        }
        if current.kind == .contacts { current.newHash = page.body ?? "" }
        if current.kind == .texts { syncedTexts = current.texts.count }

        // Everything on this page is here already, and so is what is older: done.
        let caughtUp = current.kind == .texts && UserDefaults.standard.bool(forKey: Self.completeKey) && !page.texts.isEmpty
            && page.texts.allSatisfy { current.known.contains($0.id.uppercased()) }
        guard let next = page.next, !caughtUp else { pull = current; store(current); return }
        guard current.used.insert(next).inserted, current.used.count < 400 else { pull = current; stopPull("The SIM phone sent the same page twice."); return }
        current.cursor = next
        current.id = UUID().uuidString
        pull = current
        let id = current.id
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))        // leave room for calls and texts
            guard let self, let now = self.pull, now.id == id, now.askedAt == nil else { return }
            if self.bridge.hasCall { self.setState(.paused, of: now.kind) } else { self.ask() }
        }
    }

    private func store(_ done: Pull) {
        Task { [weak self] in
            guard let bridge = self?.bridge else { return }
            var problem: String?
            switch done.kind {
            case .texts:
                problem = await bridge.takeOldTexts(done.texts) ? nil : "The old texts could not be saved."
                if problem == nil { UserDefaults.standard.set(true, forKey: Self.completeKey) }
            case .calls:
                await bridge.takeOldCalls(done.calls)
            case .contacts:
                if done.contacts.isEmpty, bridge.simContactCount > 0 { problem = "The SIM phone sent an empty contact list. The old one is kept." }
                else if await !bridge.takeSimContacts(done.contacts, photos: done.photos) { problem = "The contacts could not be saved." }
                else { UserDefaults.standard.set(done.newHash, forKey: Self.contactsHashKey) }
            }
            guard let self, self.pull?.id == done.id else { return }
            if let problem { self.stopPull(problem) } else { self.finishPull() }
        }
    }

    private func finishPull() {
        guard let done = pull else { return }
        pull = nil
        lastDone[done.kind] = arcUptime()
        // Texts and calls are one job for H: done when both are, failed when one is.
        if done.kind == .texts { textsProblem = nil }
        if done.kind == .calls, let textsProblem { setState(.failed(textsProblem), of: .calls) }
        else if done.kind != .texts || !waitingPulls.contains(.calls) { setState(.done(Date()), of: done.kind) }
        startNextPull()
    }

    private func stopPull(_ why: String) {
        guard let current = pull else { return }
        pull = nil
        if current.kind == .texts { textsProblem = why }
        setState(.failed(why), of: current.kind)
        startNextPull()
    }

    private func state(of kind: Kind) -> SyncState { kind == .contacts ? contactsState : historyState }
    private func setState(_ state: SyncState, of kind: Kind) {
        if kind == .contacts { if contactsState != state { contactsState = state } }
        else if historyState != state { historyState = state }
    }

    // MARK: SIM phone contacts

    private var waiters: [String: CheckedContinuation<String?, Never>] = [:]

    func saveContact(name: String, number: String, replacing old: String?) async -> String? {
        let name = HistoryMerge.clean(name), number = PhoneNumbers.dialable(number)
        guard !name.isEmpty else { return "Type a name." }
        guard PhoneNumbers.isNumber(number) else { return "Type a phone number." }
        if let problem = notNow(.contacts) { return problem }
        let previous = old.map { PhoneNumbers.dialable($0) } ?? ""
        if let problem = await request(["type": "contact_save", "callerName": name, "callerNumber": number, "body": previous]) { return problem }
        await bridge.changeSimContact(old: previous.isEmpty ? nil : previous, new: SimContact(name: name, number: number, label: nil, hasPhoto: false))
        enqueue(.contacts)
        return nil
    }

    func deleteContact(number: String) async -> String? {
        if let problem = notNow(.contacts) { return problem }
        if let problem = await request(["type": "contact_delete", "callerNumber": PhoneNumbers.dialable(number)]) { return problem }
        await bridge.changeSimContact(old: number, new: nil)
        enqueue(.contacts)
        return nil
    }

    private func request(_ packet: [String: Any]) async -> String? {
        let id = UUID().uuidString
        var packet = packet
        packet["id"] = id
        guard !bridge.hasCall else { return "Not during a call." }
        guard bridge.sendObject(packet) else { return "ArcRing is not connected to the SIM phone." }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            self?.waiters.removeValue(forKey: id)?.resume(returning: "The SIM phone did not answer. Check there before trying again.")
        }
        return await withCheckedContinuation { waiters[id] = $0 }
    }

    /// Why a feature can't be used at this moment, or nil.
    private func notNow(_ feature: Feature) -> String? {
        if bridge.isSample { return Self.sampleAnswer }
        guard bridge.isConnected else { return "ArcRing is not connected to the SIM phone." }
        guard has(feature) else { return "The SIM phone needs a newer ArcRing Bridge for this." }
        return nil
    }

    // MARK: deleting texts there

    private var deleting: [String: Int] = [:]

    /// The dates protect a text that has got the same id after a restore. False = the link is gone.
    func deleteTexts(_ texts: [RelayMessage]) -> Bool {
        for start in stride(from: 0, to: texts.count, by: 100) {
            let part = texts[start..<min(start + 100, texts.count)]
            let ids = part.compactMap(\.idOnSIMPhone), id = UUID().uuidString
            let entries: [[String: Any]] = part.compactMap { text in
                text.idOnSIMPhone.map { ["id": $0, "date": Int64((text.receivedAt.timeIntervalSince1970 * 1000).rounded())] }
            }
            guard bridge.sendObject(["type": "sms_delete", "id": id, "body": ids.joined(separator: ","), "entries": entries]) else { return false }
            deleting[id] = ids.count
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                guard let self, self.deleting.removeValue(forKey: id) != nil else { return }
                self.notice = "The SIM phone did not confirm the deletion. Check there."
            }
        }
        return true
    }

    // MARK: find my SIM phone

    private var findRound = 0
    private var findID: String?
    private var findSince: TimeInterval = 0

    func find(_ on: Bool) -> String? {
        if on {
            if let problem = notNow(.find) { return problem }
            guard !bridge.hasCall else { return "Not during a call." }
        }
        findRound += 1
        let id = UUID().uuidString
        if on { findID = id; findSince = arcUptime() }
        let sent = bridge.sendObject(["type": "find", "id": id, "body": on ? "on" : "off"])
        isFinding = on && sent
        guard on else { return nil }
        guard sent else { return "ArcRing is not connected to the SIM phone." }
        let round = findRound
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))              // the SIM phone stops by itself then, too
            guard let self, self.findRound == round else { return }
            self.isFinding = false
        }
        return nil
    }

    // MARK: carrier codes

    private var carrierID: String?
    private var carrierAskedAt: TimeInterval?

    nonisolated static func isCarrierCode(_ text: String) -> Bool {
        let code = PhoneNumbers.latin(text).filter { !$0.isWhitespace }
        guard let first = code.first, "*#".contains(first), code.last == "#", (4...60).contains(code.count) else { return false }
        return code.allSatisfy { ("0"..."9").contains($0) || "*#".contains($0) } && code.contains { ("0"..."9").contains($0) }
    }

    func startCarrierCode(_ code: String) -> String? {
        guard Self.isCarrierCode(code) else { return "That is not a carrier code. It looks like *141#." }
        if let problem = notNow(.ussd) { return problem }
        guard !bridge.hasCall else { return "Not during a call." }
        guard carrier?.step != .waiting else { return "The last code is still waiting for its answer." }
        let clean = PhoneNumbers.latin(code).filter { !$0.isWhitespace }
        let id = UUID().uuidString
        // Sent once and never repeated: a code can cost money or change something.
        guard bridge.sendObject(["type": "ussd", "id": id, "body": clean]) else { return "ArcRing is not connected to the SIM phone." }
        carrierID = id
        carrierAskedAt = arcUptime()
        carrier = CarrierSession(code: clean, step: .waiting)
        bridge.wakeLoop()
        return nil
    }

    func answerCarrier(_ text: String) -> String? {
        let text = HistoryMerge.clean(PhoneNumbers.latin(text))
        guard !text.isEmpty else { return "Type an answer." }
        guard case .reply(text: _, more: true)? = carrier?.step, let id = carrierID else { return "The network is not waiting for an answer." }
        guard bridge.isConnected, bridge.sendObject(["type": "ussd_answer", "id": id, "body": text]) else { return "ArcRing is not connected to the SIM phone." }
        carrierAskedAt = arcUptime()
        carrier?.step = .waiting
        bridge.wakeLoop()
        return nil
    }

    func closeCarrier() {
        if let id = carrierID, carrier != nil { bridge.sendObject(["type": "ussd_cancel", "id": id]) }
        carrier = nil; carrierID = nil; carrierAskedAt = nil
    }

    private func failCarrier(_ why: String) {
        carrierAskedAt = nil
        carrier?.step = .failed(why)
    }

    // MARK: sample phone

    func showSample(_ on: Bool) {
        available = on ? [.status, .contacts] : []
        phone = on ? PhoneStatus(battery: 82, charging: true, carrier: "Sample", bars: 4, airplane: false, updated: Date()) : nil
        historyState = .idle; contactsState = .idle
    }
}

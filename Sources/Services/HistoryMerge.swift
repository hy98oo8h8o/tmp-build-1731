import Foundation

/// Old texts and calls from the SIM phone. Pure functions: reading the pages and merging them without doubles.
enum HistoryMerge {
    struct Text: Equatable, Sendable { var id: String; var number: String; var text: String; var date: Date; var out: Bool }
    struct Call: Equatable, Sendable { var id: String; var number: String; var date: Date; var seconds: Int?; var out: Bool; var missed: Bool? }

    /// Deleted in ArcRing: must not come back with the next sync.
    struct Removed: Codable, Equatable, Sendable {
        var id: String?
        var key: String
        var date: Date
        var out: Bool
        var hash: UInt64
    }

    /// Our own copy of a sent text is dated when the SIM phone confirmed it, so the two can be minutes apart.
    static let textWindow: TimeInterval = 900
    static let callWindow: TimeInterval = 150

    /// Stable between app starts (Swift's own hashes are not).
    static func fingerprint(_ text: String) -> UInt64 {
        text.utf8.reduce(0xcbf29ce484222325) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    }
    static func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: reading a page

    static func object(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    static func entries(_ page: [String: Any]) -> [[String: Any]] { page["entries"] as? [[String: Any]] ?? [] }
    static func next(_ page: [String: Any]) -> String? {
        guard let text = string(page["next"]), !text.isEmpty else { return nil }
        return text
    }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        return (value as? NSNumber)?.stringValue
    }
    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        return (value as? String).flatMap { Double($0) }
    }
    static func flag(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        return (value as? String).map { $0 == "1" || $0.lowercased() == "true" }
    }
    private static func moment(_ value: Any?) -> Date? {
        guard let ms = number(value), ms > 0, ms < 1e14 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    static func texts(_ page: [String: Any]) -> [Text] {
        entries(page).compactMap { entry in
            guard let id = string(entry["id"]), !id.isEmpty, let text = string(entry["text"]), !clean(text).isEmpty, let date = moment(entry["date"]) else { return nil }
            let number = string(entry["number"]) ?? ""
            return Text(id: id, number: number.isEmpty ? "Unknown" : number, text: text, date: date, out: flag(entry["out"]) ?? false)
        }
    }

    static func calls(_ page: [String: Any]) -> [Call] {
        entries(page).compactMap { entry in
            guard let id = string(entry["id"]), !id.isEmpty, let date = moment(entry["date"]) else { return nil }
            return Call(id: id, number: string(entry["number"]) ?? "", date: date, seconds: number(entry["seconds"]).map { Int(max(0, min($0, 1e6))) },
                        out: flag(entry["out"]) ?? false, missed: flag(entry["missed"]))
        }
    }

    // MARK: merging

    private struct Spot: Hashable { let key: String; let text: String }

    /// The nearest unused entry within `window`, and marks it as used.
    private static func take(_ open: inout [Int], date: Date, window: TimeInterval, dateOf: (Int) -> Date) -> Int? {
        var best: (place: Int, gap: TimeInterval)?
        for (place, index) in open.enumerated() {
            let gap = abs(dateOf(index).timeIntervalSince(date))
            if gap <= window, best == nil || gap < best!.gap { best = (place, gap) }
        }
        return best.map { open.remove(at: $0.place) }
    }

    /// Adds what is missing; the texts that are already here keep their id, name and state. Newest first.
    static func merge(_ existing: [RelayMessage], with old: [Text], removed: [Removed]) -> (messages: [RelayMessage], added: [String]) {
        var result = existing
        var keys: [String: String] = [:]
        func key(_ number: String) -> String {
            if let known = keys[number] { return known }
            let made = PhoneNumbers.key(number)
            keys[number] = made
            return made
        }
        var bodies: [String: Set<String>] = [:]                   // SIM id -> texts we have under it (ids without upper/lower case)
        var own: [String: Int] = [:]                              // sent from here: from bridge 0.8.0 on the SIM phone keeps our id
        var spelling: [String: String] = [:]                      // one conversation per person
        var open: [Spot: [Int]] = [:]                             // sent from here, SIM id not known yet
        for (index, message) in existing.enumerated() {
            if let id = message.idOnSIMPhone { bodies[id.uppercased(), default: []].insert(clean(message.body)) }
            else if message.outgoing == true { own[message.id.uppercased()] = index; open[Spot(key: key(message.sender), text: clean(message.body)), default: []].append(index) }
            if spelling[key(message.sender)] == nil { spelling[key(message.sender)] = message.sender }
        }
        var goneIDs: [String: Set<UInt64>] = [:]
        var goneSent: [Spot: [Int]] = [:]
        for (index, item) in removed.enumerated() {
            if let id = item.id { goneIDs[id.uppercased(), default: []].insert(item.hash) }
            else { goneSent[Spot(key: item.key, text: String(item.hash)), default: []].append(index) }
        }

        var added: [String] = []
        /// Our copy of a sent text learns the SIM phone's id and time; both are needed to delete it there.
        func adopt(_ index: Int, _ item: Text) {
            result[index].simID = item.id
            result[index].receivedAt = item.date
            bodies[item.id.uppercased(), default: []].insert(clean(item.text))
        }
        for item in old where item.out {                          // the sure ones first
            guard let index = own[item.id.uppercased()], result[index].simID == nil else { continue }
            adopt(index, item)
            let spot = Spot(key: key(existing[index].sender), text: clean(existing[index].body))
            open[spot]?.removeAll { $0 == index }
        }
        for item in old {
            let person = key(item.number), hash = fingerprint(clean(item.text)), simID = item.id.uppercased()
            if goneIDs[simID]?.contains(hash) == true || bodies[simID]?.contains(clean(item.text)) == true { continue }
            if item.out {
                let spot = Spot(key: person, text: clean(item.text))
                if var list = open[spot], let index = take(&list, date: item.date, window: textWindow, dateOf: { existing[$0].receivedAt }) {
                    open[spot] = list
                    adopt(index, item)
                    continue
                }
                let gone = Spot(key: person, text: String(hash))
                if var list = goneSent[gone], take(&list, date: item.date, window: textWindow, dateOf: { removed[$0].date }) != nil {
                    goneSent[gone] = list
                    continue
                }
            }
            // After a restore of the SIM phone an old id can belong to another text.
            let id = bodies[simID] == nil ? item.id : item.id + "#" + String(Int(item.date.timeIntervalSince1970 * 1000))
            bodies[simID, default: []].insert(clean(item.text))
            let sender = spelling[person] ?? item.number
            spelling[person] = sender
            result.append(RelayMessage(id: id, sender: sender, body: item.text, receivedAt: item.date, outgoing: item.out ? true : nil, simID: item.id, imported: true))
            added.append(id)
        }
        if result != existing { result.sort { $0.receivedAt > $1.receivedAt } }
        return (result, added)
    }

    /// A call seen by both sides becomes one row; what this iPhone saw itself wins, the SIM phone fills the gaps.
    static func merge(_ existing: [RelayRecentCall], with old: [Call], removed: [Removed], limit: Int = 400) -> [RelayRecentCall] {
        var result = existing
        let known = Set(existing.compactMap { $0.simID?.uppercased() })
        let goneIDs = Set(removed.compactMap { $0.id?.uppercased() })
        let same = Dictionary(existing.indices.filter { existing[$0].simID == nil }.map { (existing[$0].id.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var open: [Spot: [Int]] = [:], gone: [Spot: [Int]] = [:]
        for (index, call) in existing.enumerated() where call.simID == nil {
            open[Spot(key: PhoneNumbers.key(call.number), text: call.outgoing ? "out" : "in"), default: []].append(index)
        }
        for (index, item) in removed.enumerated() where item.id == nil {
            gone[Spot(key: item.key, text: item.out ? "out" : "in"), default: []].append(index)
        }
        var seen = Set<String>()
        func adopt(_ index: Int, _ call: Call) {
            result[index].simID = call.id
            if result[index].seconds == nil { result[index].seconds = call.seconds }
            if result[index].missed == nil { result[index].missed = call.missed }
        }
        for call in old {                                         // the same id is the same call
            guard let index = same[call.id.uppercased()], seen.insert(call.id.uppercased()).inserted else { continue }
            adopt(index, call)
            open[Spot(key: PhoneNumbers.key(existing[index].number), text: existing[index].outgoing ? "out" : "in")]?.removeAll { $0 == index }
        }
        for call in old where !known.contains(call.id.uppercased()) && !goneIDs.contains(call.id.uppercased()) && seen.insert(call.id.uppercased()).inserted {
            let spot = Spot(key: PhoneNumbers.key(call.number), text: call.out ? "out" : "in")
            if var list = open[spot], let index = take(&list, date: call.date, window: callWindow, dateOf: { existing[$0].date }) {
                open[spot] = list
                adopt(index, call)
                continue
            }
            if var list = gone[spot], take(&list, date: call.date, window: callWindow, dateOf: { removed[$0].date }) != nil {
                gone[spot] = list
                continue
            }
            result.append(RelayRecentCall(id: "sim-" + call.id, name: nil, number: PhoneNumbers.pretty(call.number), outgoing: call.out, date: call.date,
                                          seconds: call.seconds, missed: call.missed, simID: call.id))
        }
        return Array(result.sorted { $0.date > $1.date }.prefix(limit))
    }
}

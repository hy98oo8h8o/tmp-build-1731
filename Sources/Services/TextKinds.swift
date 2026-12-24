import Foundation

/// What sort of text is it. Pure functions, no state.
enum TextKinds {
    /// An advertisement: it says how to unsubscribe, or uses at least two advertising words. Never a person's mobile number,
    /// a text with a code in it, or one about money that moved.
    static func isAd(sender: String, body: String) -> Bool {
        let number = PhoneNumbers.key(sender)
        if number.count == 11, number.hasPrefix("09") { return false }
        let text = fold(body)
        if money.contains(where: text.contains) || CodeFinder.find(in: body) != nil { return false }
        if optOut(text) { return true }
        return adWords.filter(text.contains).count >= 2
    }

    private static let money = ["مانده", "برداشت", "واریز", "موجودی", "balance", "withdraw", "deposit"]
    private static let adWords = ["تخفیف", "جشنواره", "قرعه", "فروش ویژه", "جایزه", "رایگان", "هدیه", "پیشنهاد", "خرید کن", "حراج", "% off", "discount", "sale", "offer", "free ", "coupon", "winner"]

    /// "لغو11", "لغو 11", "لغو۱۱", "unsubscribe", "stop to 1234".
    private static func optOut(_ text: String) -> Bool {
        if text.contains("unsubscribe") || text.contains("stop to ") { return true }
        var rest = Substring(text)
        while let found = rest.range(of: "لغو") {
            rest = rest[found.upperBound...]
            if let next = rest.first(where: { !" :=-_.\u{200C}\n".contains($0) }), ("0"..."9").contains(next) { return true }
        }
        return false
    }

    static func fold(_ text: String) -> String {
        PhoneNumbers.latin(text).lowercased().replacingOccurrences(of: "ي", with: "ی").replacingOccurrences(of: "ك", with: "ک")
    }

    /// Quiet from `from` up to `to` (minutes since midnight); over midnight works too. The same time twice = never.
    static func isQuiet(_ minute: Int, from: Int, to: Int) -> Bool {
        from == to ? false : from < to ? minute >= from && minute < to : minute >= from || minute < to
    }
}

/// Numbers about the calls of a period. Pure.
struct CallTotals: Equatable {
    struct Person: Equatable, Identifiable {
        let id: String
        var number: String
        var calls = 0, missed = 0, seconds = 0
    }
    var incoming = 0, outgoing = 0, missed = 0, seconds = 0, longest = 0
    /// Most calls first; the longer talking time decides between equals.
    var people: [Person] = []
    var calls: Int { incoming + outgoing + missed }
    /// Of the calls that had talking time.
    var average = 0

    init(_ list: [RelayRecentCall], since: Date?) {
        var found: [String: Person] = [:], talked = 0
        for call in list where since.map({ call.date >= $0 }) ?? true {
            let time = max(0, call.seconds ?? 0)
            if call.isMissed { missed += 1 } else if call.outgoing { outgoing += 1 } else { incoming += 1 }
            seconds += time; longest = max(longest, time); if time > 0 { talked += 1 }
            guard !call.number.isEmpty else { continue }
            let key = PhoneNumbers.key(call.number)
            var person = found[key] ?? Person(id: key, number: call.number)
            person.calls += 1; person.seconds += time; if call.isMissed { person.missed += 1 }
            found[key] = person
        }
        average = talked == 0 ? 0 : seconds / talked
        people = found.values.sorted { ($0.calls, $0.seconds, $1.id) > ($1.calls, $1.seconds, $0.id) }
    }
}

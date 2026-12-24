import Foundation

/// Finds the verification code in a text ("رمز پویا: ۴۸۲۹۱۷", "123456 is your code"). Pure, no state, no logging.
///
/// Every number is judged by the word nearest to it: "code", "رمز" … make it a code; "amount", "کارت", "کد پیگیری" … don't.
enum CodeFinder {
    /// The code in Latin digits, or nil.
    static func find(in text: String) -> String? {
        let s = fold(text)
        let runs = digitRuns(s)
        let labels = findLabels(s)
        var best: (score: Int, code: String)?
        for index in runs.indices {
            guard let (start, end, code) = candidate(s, runs, index), !looksLikeOther(s, start, end),
                  let points = score(s, runs, labels, start, end, code) else { continue }
            if best == nil || points < best!.score { best = (score: points, code: code) }
        }
        return best?.code
    }

    private typealias Scalar = Unicode.Scalar
    private typealias Run = (start: Int, end: Int)
    private enum Kind { case good, bad, soft }
    private typealias Label = (start: Int, end: Int, kind: Kind)

    // MARK: words

    private static let good = [
        "code", "otp", "pin", "verification", "verify", "passcode", "password", "one-time", "one time", "2fa",
        "کد", "کدتایید", "کد تایید", "کدفعالسازی", "کد شما", "رمز", "رمزپویا", "رمز پویا", "پویا", "پویای", "تایید", "یکبار مصرف", "یکبارمصرف",
        "رمزتان", "رمزتون", "کدتان", "کدتون", "کود", "التحقق", "تحقق"
    ]
    private static let bad = [
        "amount", "balance", "card", "phone", "tel", "call", "tracking", "ref", "reference", "invoice", "postal", "zip",
        "promo code", "discount code", "coupon code", "area code", "zip code", "postal code", "error code", "tracking code", "reference code",
        "مبلغ", "مانده", "موجودی", "کارت", "تلفن", "تماس", "پشتیبانی", "پیگیری", "رهگیری", "شناسه", "فاکتور", "مرسوله", "کد تخفیف", "تخفیف",
        "کد پیگیری", "کد رهگیری", "کد ملی", "کد پستی", "کدپستی", "کد مرسوله", "کد شعبه", "کد دستوری", "تایید شد", "تاریخ", "date"
    ]
    /// "حساب 12345678" is an account, but "کد تایید حساب: 1234" is a code.
    private static let soft = ["account", "order", "حساب", "سفارش"]
    private static let units = [
        "ریال", "تومان", "تومن", "هزار", "میلیون", "rial", "toman", "irr", "irt", "usd", "eur", "$", "€", "£", "%", "٪",
        "ثانیه", "دقیقه", "ساعت", "روز", "second", "sec", "minute", "min", "hour", "day", "kb", "mb", "gb", "گیگ", "گیگابایت", "مگابایت"
    ].map { Array($0.unicodeScalars) }

    private static let words: [(text: [Scalar], kind: Kind)] = {
        let all = good.map { ($0, Kind.good) } + bad.map { ($0, Kind.bad) } + soft.map { ($0, Kind.soft) }
        return all.map { (text: Array($0.0.unicodeScalars), kind: $0.1) }.sorted { $0.text.count > $1.text.count }
    }()

    // MARK: steps

    /// Latin digits, one spelling for Persian/Arabic letters, lower case, no invisible marks.
    private static func fold(_ text: String) -> [Scalar] {
        var out: [Scalar] = []
        for scalar in text.lowercased().precomposedStringWithCanonicalMapping.unicodeScalars {
            let v = scalar.value
            var folded: Scalar? = scalar
            switch v {
            case 0x06F0...0x06F9: folded = Scalar(v - 0x06F0 + 48)
            case 0x0660...0x0669: folded = Scalar(v - 0x0660 + 48)
            case 0xFF10...0xFF19: folded = Scalar(v - 0xFF10 + 48)
            case 0x064A, 0x0649, 0x0626: folded = "ی"
            case 0x0643: folded = "ک"
            case 0x0622, 0x0623, 0x0625: folded = "ا"
            case 0x200C, 0x00A0, 0x202F, 0x2009, 0x09: folded = " "
            case 0x0D: folded = "\n"
            case 0x2010...0x2015, 0x2212: folded = "-"
            case 0x200B, 0x200D...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0xFEFF, 0x064B...0x0655, 0x0640: folded = nil
            default: break
            }
            guard let folded else { continue }
            if folded == " ", out.last == " " { continue }
            out.append(folded)
        }
        return out
    }

    private static func isDigit(_ s: [Scalar], _ i: Int) -> Bool { s.indices.contains(i) && (48...57).contains(s[i].value) }
    private static func isLetter(_ s: [Scalar], _ i: Int) -> Bool { s.indices.contains(i) && s[i].properties.isAlphabetic }
    private static func isLatinLetter(_ s: [Scalar], _ i: Int) -> Bool { s.indices.contains(i) && (97...122).contains(s[i].value) }
    private static func has(_ s: [Scalar], _ i: Int, _ set: String) -> Bool { s.indices.contains(i) && set.unicodeScalars.contains(s[i]) }
    private static func matches(_ s: [Scalar], _ i: Int, _ word: [Scalar]) -> Bool {
        i + word.count <= s.count && s[i..<(i + word.count)].elementsEqual(word)
    }

    private static func digitRuns(_ s: [Scalar]) -> [Run] {
        var runs: [Run] = []
        var i = 0
        while i < s.count {
            guard isDigit(s, i) else { i += 1; continue }
            var end = i
            while isDigit(s, end) { end += 1 }
            runs.append((start: i, end: end))
            i = end
        }
        return runs
    }

    private static func findLabels(_ s: [Scalar]) -> [Label] {
        var labels: [Label] = []
        var i = 0
        while i < s.count {
            if !isLetter(s, i - 1), let word = words.first(where: { matches(s, i, $0.text) && !isLetter(s, i + $0.text.count) }) {
                labels.append((start: i, end: i + word.text.count, kind: word.kind))
                i += word.text.count
            } else { i += 1 }
        }
        return labels
    }

    /// 4-8 digits in one piece, or "123-456" / "123 456".
    private static func candidate(_ s: [Scalar], _ runs: [Run], _ index: Int) -> (Int, Int, String)? {
        let run = runs[index]
        func text(_ r: Run) -> String { String(String.UnicodeScalarView(s[r.start..<r.end])) }
        if run.end - run.start == 3, index + 1 < runs.count {
            let next = runs[index + 1]
            let joined = next.end - next.start == 3 && next.start == run.end + 1 && has(s, run.end, "- ")
            let alone = !(has(s, run.start - 1, "- ") && isDigit(s, run.start - 2)) && !(has(s, next.end, "- ") && isDigit(s, next.end + 1))
            return joined && alone ? (run.start, next.end, text(run) + text(next)) : nil
        }
        return (4...8).contains(run.end - run.start) ? (run.start, run.end, text(run)) : nil
    }

    /// Amounts, dates, phone numbers, dial codes, links, serial numbers, durations.
    private static func looksLikeOther(_ s: [Scalar], _ start: Int, _ end: Int) -> Bool {
        let joiners = ".,/:-_٫٬،"
        if has(s, start - 1, joiners), isDigit(s, start - 2) { return true }
        if has(s, end, joiners), isDigit(s, end + 1) { return true }
        if has(s, start - 1, "+*$€£") || has(s, end, "*#") { return true }
        if isLatinLetter(s, start - 1) || isLatinLetter(s, end) { return true }
        var from = start
        while from > 0, !has(s, from - 1, " \n") { from -= 1 }
        let before = String(String.UnicodeScalarView(s[from..<start]))
        if before.contains("://") || before.contains("www.") || (before.contains("/") && before.contains(".")) { return true }
        if has(s, start - 1, " "), has(s, start - 2, "$€£") { return true }
        let after = has(s, end, " ") ? end + 1 : end
        return units.contains { unit in
            guard matches(s, after, unit) else { return false }
            let next = after + unit.count
            return !isLetter(s, next) || (has(s, next, "s") && !isLetter(s, next + 1))
        }
    }

    /// Lower is better; nil = not a code.
    private static func score(_ s: [Scalar], _ runs: [Run], _ labels: [Label], _ start: Int, _ end: Int, _ code: String) -> Int? {
        var before: Int?
        var real: Int?                                            // plain distance, for numbers that look like a year or a date
        for index in labels.indices.reversed() where labels[index].end <= start {
            let label = labels[index]
            let distance = start - label.end
            guard distance <= 45 else { break }
            if label.kind == .good { before = distance; real = distance; break }
            // "account 1234: 556677 is your code": the account label belongs to the first number only.
            if runs.contains(where: { $0.start >= label.end && $0.end <= start }) { continue }
            guard label.kind == .soft, index > 0, labels[index - 1].kind == .good, label.start - labels[index - 1].end <= 6 else { return nil }
            before = distance + 20; real = distance
            break
        }
        var after: Int?
        if let label = labels.first(where: { $0.start >= end }), label.kind == .good, label.start - end <= 20 { after = label.start - end }
        if looksLikeDate(code), (real ?? 99) > 8, (after ?? 99) > 14 { return nil }
        let scores = [before, after.map { $0 + 10 }].compactMap { $0 }
        return scores.min()
    }

    private static func looksLikeDate(_ code: String) -> Bool {
        guard code.count == 4 || code.count == 8, let year = Int(code.prefix(4)) else { return false }
        guard (1380...1420).contains(year) || (1990...2050).contains(year) else { return false }
        if code.count == 4 { return true }
        guard let month = Int(code.dropFirst(4).prefix(2)), let day = Int(code.suffix(2)) else { return false }
        return (1...12).contains(month) && (1...31).contains(day)
    }
}

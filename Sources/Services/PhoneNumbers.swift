import Foundation

/// Phone numbers as text. Pure functions, no state.
enum PhoneNumbers {
    /// Persian, Arabic and full-width digits become 0-9; everything else stays.
    static func latin(_ text: String) -> String {
        String(text.map { character -> Character in
            if let digit = character.wholeNumberValue, (0...9).contains(digit) { return Character(String(digit)) }
            return character
        })
    }

    static func isNumber(_ text: String) -> Bool {
        text.contains(where: { $0.wholeNumberValue != nil }) && !text.contains(where: \.isLetter) && !text.contains("@")
    }

    /// Only what can be dialed: a leading +, digits, * and #. Names are returned unchanged.
    static func dialable(_ text: String) -> String {
        guard isNumber(text) else { return text }
        let kept = latin(text).filter { ("0"..."9").contains($0) || "+*#".contains($0) }
        return (kept.hasPrefix("+") ? "+" : "") + kept.filter { $0 != "+" }
    }

    /// The same for +98 912…, 0098 912…, 98 912…, 0912… and 912…. Names give their lower-case form.
    static func key(_ text: String) -> String {
        guard isNumber(text) else { return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let clean = dialable(text)
        var digits = clean.filter { $0 != "+" }
        if digits.hasPrefix("00") { digits = String(digits.dropFirst(2)) }
        else if !clean.hasPrefix("+"), digits.count == 10, digits.hasPrefix("9") { return "0" + digits }
        if digits.hasPrefix("98"), digits.count >= 12 { return "0" + digits.dropFirst(2).drop(while: { $0 == "0" }) }
        return digits
    }

    /// For the eye: "0912 123 4567", "+98 912 123 4567", "071 3234 5678". What it doesn't know stays as it is.
    static func pretty(_ text: String) -> String {
        guard isNumber(text) else { return text }
        let clean = dialable(text)
        guard !clean.contains("*"), !clean.contains("#") else { return clean }
        let local = key(clean)
        if local.count == 11, local.hasPrefix("0") {
            let abroad = clean.hasPrefix("+") || clean.hasPrefix("00") || clean.hasPrefix("98")
            let start = abroad ? "+98 " : "0"
            let rest = Array(local.dropFirst())
            if rest[0] == "9" { return start + String(rest[0..<3]) + " " + String(rest[3..<6]) + " " + String(rest[6...]) }
            return start + String(rest[0..<2]) + " " + String(rest[2..<6]) + " " + String(rest[6...])
        }
        let digits = Array(clean.filter { $0 != "+" })
        if clean.hasPrefix("+1"), digits.count == 11 {
            return "+1 (" + String(digits[1..<4]) + ") " + String(digits[4..<7]) + "-" + String(digits[7...])
        }
        return clean
    }
}

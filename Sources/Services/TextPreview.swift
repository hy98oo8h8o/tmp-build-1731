import Foundation

/// The first words of a text: for notifications, the conversation list and closed bubbles. Every text goes through here.
enum TextPreview {
    static let key = "arcRingPreviewLength"
    /// Letters; chosen in Settings. 0 = not chosen yet.
    static var limit: Int { let chosen = UserDefaults.standard.integer(forKey: key); return chosen > 0 ? chosen : 60 }

    /// The first words and "…", or nil when the text is short enough to be shown whole.
    static func short(_ text: String, limit: Int = TextPreview.limit) -> String? {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")       // ads come with many empty lines
        guard line.count > limit else { return nil }
        let head = line.prefix(limit)
        let cutsWord = line[head.endIndex] != " "
        var words = head
        if cutsWord, let space = head.lastIndex(of: " "), head.distance(from: head.startIndex, to: space) >= limit / 2 { words = head[..<space] }
        while let last = words.last, last == " " || ".,،؛:;-–—".contains(last) { words = words.dropLast() }
        return words.isEmpty ? String(head) + "…" : String(words) + "…"
    }

    /// One line in any case.
    static func line(_ text: String) -> String { short(text) ?? text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

import Foundation

/// Conversations made from the flat list of texts, once per change instead of for every row on screen. Pure.
struct TextIndex {
    let conversations: [ArcConversation]
    let unread: Int
    private let threads: [String: [RelayMessage]]

    init(_ messages: [RelayMessage], key: (String) -> String, isUnread: (RelayMessage) -> Bool) {
        var keys: [String: String] = [:]                          // few senders, many texts
        var groups: [String: [RelayMessage]] = [:]
        var counts: [String: Int] = [:]
        for message in messages.reversed() {
            let id: String
            if let known = keys[message.sender] { id = known } else { id = key(message.sender); keys[message.sender] = id }
            groups[id, default: []].append(message)
            if isUnread(message) { counts[id, default: 0] += 1 }
        }
        for (id, list) in groups where !zip(list, list.dropFirst()).allSatisfy({ $0.receivedAt <= $1.receivedAt }) {
            groups[id] = list.sorted { $0.receivedAt < $1.receivedAt }
        }
        threads = groups
        unread = counts.values.reduce(0, +)
        conversations = groups.compactMap { id, list in
            list.last.map { ArcConversation(id: id, number: $0.sender, last: $0, unread: counts[id] ?? 0) }
        }.sorted { $0.last.receivedAt == $1.last.receivedAt ? $0.id < $1.id : $0.last.receivedAt > $1.last.receivedAt }
    }

    func thread(_ id: String) -> [RelayMessage] { threads[id] ?? [] }

    // MARK: search

    /// One spelling for searching: Latin digits, Persian ی and ک, no accents, no half-spaces, lower case.
    static func fold(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x06F0...0x06F9: out.append(Unicode.Scalar(UInt8(v - 0x06F0 + 48)))
            case 0x0660...0x0669: out.append(Unicode.Scalar(UInt8(v - 0x0660 + 48)))
            case 0x064A, 0x0649: out.append("ی")
            case 0x0643: out.append("ک")
            case 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x0640: break
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// Every word must be in the text. Newest first.
    static func search(_ messages: [RelayMessage], for query: String, key: (String) -> String, limit: Int = 200) -> [TextHit] {
        let words = fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var hits: [TextHit] = []
        for message in messages.sorted(by: { $0.receivedAt > $1.receivedAt }) {
            let text = fold(message.body)
            guard words.allSatisfy({ text.contains($0) }) else { continue }
            hits.append(TextHit(message: message, conversation: key(message.sender)))
            if hits.count == limit { break }
        }
        return hits
    }
}

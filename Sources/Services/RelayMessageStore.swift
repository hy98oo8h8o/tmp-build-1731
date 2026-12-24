import Foundation

/// Texts on disk. Never throws history away: an unreadable file is kept, not overwritten.
final class RelayMessageStore {
    private var fileURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return folder.appendingPathComponent("SkylineMessages.json")
    }
    /// The file is there but could not be opened (phone not unlocked since it was switched on).
    private var locked = false

    /// One broken entry must not cost the whole history.
    private struct Lossy: Decodable {
        let message: RelayMessage?
        init(from decoder: Decoder) throws { message = try? RelayMessage(from: decoder) }
    }

    func load() -> [RelayMessage] {
        locked = false
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        guard let data = try? Data(contentsOf: fileURL) else { locked = true; return [] }
        if let items = try? JSONDecoder().decode([Lossy].self, from: data) { return items.compactMap(\.message) }
        let spare = fileURL.deletingPathExtension().appendingPathExtension("broken.json")
        try? FileManager.default.removeItem(at: spare)
        try? FileManager.default.moveItem(at: fileURL, to: spare)
        return []
    }

    @discardableResult
    func save(_ messages: [RelayMessage]) -> Bool {
        var messages = messages
        if locked {
            let stored = load()
            guard !locked else { return false }
            let known = Set(messages.map(\.id))
            messages = (messages + stored.filter { !known.contains($0.id) }).sorted { $0.receivedAt > $1.receivedAt }
        }
        let folder = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(messages)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }
}

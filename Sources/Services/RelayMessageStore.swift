import Foundation

/// Texts on disk. Never throws history away: an unreadable file is kept, not overwritten.
final class RelayMessageStore: @unchecked Sendable {
    private var fileURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return folder.appendingPathComponent("SkylineMessages.json")
    }
    /// The file is there but could not be opened (phone not unlocked since it was switched on).
    private(set) var locked = false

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

    /// Returns what is on disk now, or nil when it could not be written.
    func save(_ messages: [RelayMessage]) -> [RelayMessage]? {
        var messages = messages
        if locked {
            let stored = load()
            guard !locked else { return nil }
            let known = Set(messages.map(\.id))
            messages = (messages + stored.filter { !known.contains($0.id) }).sorted { $0.receivedAt > $1.receivedAt }
        }
        let folder = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(messages)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return messages
        } catch {
            return nil
        }
    }
}

/// Writes the texts off the main thread. Several changes in a row become one write; `done` always means "this change is on
/// disk" (true) or "it is not" (false).
@MainActor
final class MessageWriter {
    let store = RelayMessageStore()
    /// Texts that were locked away when ArcRing started are back.
    var onRecovered: (([RelayMessage]) -> Void)?
    private let queue = DispatchQueue(label: "arcring.texts", qos: .userInitiated)
    private var next: [RelayMessage]?
    private var waiting: [(Bool) -> Void] = []
    private var busy = false
    private var failed = false
    /// Everything that was handed over is on disk.
    var isClean: Bool { !busy && next == nil && !failed }

    func save(_ messages: [RelayMessage], done: ((Bool) -> Void)? = nil) {
        next = messages
        if let done { waiting.append(done) }
        if !busy { write() }
    }

    private func write() {
        guard !busy, let messages = next else { return }
        let callbacks = waiting, store = store
        next = nil; waiting = []; busy = true
        queue.async {
            let wasLocked = store.locked
            let written = store.save(messages)
            Task { @MainActor in
                self.busy = false
                self.failed = written == nil
                if wasLocked, let written, written.count != messages.count { self.onRecovered?(written) }
                callbacks.forEach { $0(written != nil) }
                self.write()
            }
        }
    }
}

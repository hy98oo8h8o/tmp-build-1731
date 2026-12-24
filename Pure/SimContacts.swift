import Foundation

struct SimContact: Codable, Equatable, Sendable {
    var name: String
    var number: String
    var label: String?
    var hasPhoto: Bool
    var key: String { PhoneNumbers.key(number) }
}

/// The SIM phone's address book, kept inside ArcRing. Reading and merging are pure; `Store` is the files on disk.
enum SimContacts {
    /// One row of a page, with its photo.
    static func read(_ page: [String: Any]) -> [(contact: SimContact, photo: Data?)] {
        HistoryMerge.entries(page).compactMap { entry in
            let number = HistoryMerge.clean(HistoryMerge.string(entry["number"]) ?? "")
            let name = HistoryMerge.clean(HistoryMerge.string(entry["name"]) ?? "")
            guard !name.isEmpty, PhoneNumbers.isNumber(number) else { return nil }
            let photo = (entry["photo"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { data in
                data.count <= 65536 && data.starts(with: [0xFF, 0xD8]) ? data : nil          // JPEG only
            }
            let label = HistoryMerge.string(entry["label"]).map(HistoryMerge.clean).flatMap { $0.isEmpty ? nil : $0 }
            return (SimContact(name: name, number: number, label: label, hasPhoto: photo != nil), photo)
        }
    }

    /// One entry per number (0912… = +98 912…), the first one wins, sorted by name.
    static func unique(_ list: [SimContact]) -> [SimContact] {
        var seen = Set<String>()
        return list.filter { !$0.key.isEmpty && seen.insert($0.key).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func replacing(_ old: String?, with new: SimContact?, in list: [SimContact]) -> [SimContact] {
        var gone = Set<String>()
        if let old { gone.insert(PhoneNumbers.key(old)) }
        if let new { gone.insert(new.key) }
        return unique(list.filter { !gone.contains($0.key) } + (new.map { [$0] } ?? []))
    }

    enum Store {
        private static var folder: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
        private static var file: URL { folder.appendingPathComponent("ArcSimContacts.json") }
        private static var photos: URL { folder.appendingPathComponent("ArcSimPhotos", isDirectory: true) }
        static func photoURL(_ key: String) -> URL { photos.appendingPathComponent(String(HistoryMerge.fingerprint(key), radix: 16) + ".jpg") }

        static func load() -> [SimContact] {
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([SimContact].self, from: $0) } ?? []
        }

        /// `newPhotos` nil: only the list changed.
        static func save(_ list: [SimContact], newPhotos: [String: Data]?) -> Bool {
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            do {
                try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
                if let newPhotos {
                    let keep = Set(newPhotos.keys.map { photoURL($0).lastPathComponent })
                    for name in try FileManager.default.contentsOfDirectory(atPath: photos.path) where !keep.contains(name) {
                        try? FileManager.default.removeItem(at: photos.appendingPathComponent(name))
                    }
                    for (key, data) in newPhotos { try data.write(to: photoURL(key), options: options) }
                }
                try JSONEncoder().encode(list).write(to: file, options: options)
                return true
            } catch { return false }
        }
    }
}

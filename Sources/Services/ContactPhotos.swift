import Combine
import Contacts
import UIKit

/// Contact pictures, loaded when a row needs one: the iPhone's own, else the one from the SIM phone.
@MainActor
final class ContactPhotos: ObservableObject {
    static let shared = ContactPhotos()
    enum Place: Sendable { case iPhone(String), simPhone(URL) }
    /// Set by the bridge service.
    var place: (String) -> Place? = { _ in nil }

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        return cache
    }()
    private var loading = Set<String>()
    private var missing = Set<String>()
    private var round = 0

    func photo(_ number: String) -> UIImage? {
        let key = PhoneNumbers.key(number)
        if let image = cache.object(forKey: key as NSString) { return image }
        guard !missing.contains(key), !loading.contains(key), let found = place(key) else { return nil }
        loading.insert(key)
        let started = round
        Task { [weak self] in
            let image = await Self.load(found)
            guard let self, started == self.round else { return }
            self.loading.remove(key)
            guard let image else { self.missing.insert(key); return }
            self.objectWillChange.send()
            self.cache.setObject(image, forKey: key as NSString)
        }
        return nil
    }

    /// Contacts changed: look again.
    func forget() {
        round += 1
        objectWillChange.send()
        cache.removeAllObjects()
        loading = []; missing = []
    }

    private nonisolated static func load(_ place: Place) async -> UIImage? {
        await Task.detached(priority: .utility) { () -> UIImage? in
            switch place {
            case .simPhone(let url):
                return (try? Data(contentsOf: url)).flatMap { UIImage(data: $0) }?.preparingForDisplay()
            case .iPhone(let id):
                let contact = try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor])
                return contact?.thumbnailImageData.flatMap { UIImage(data: $0) }?.preparingForDisplay()
            }
        }.value
    }
}

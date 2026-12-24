import Combine
import Foundation

/// English or Persian, following the iPhone or chosen in Settings. Works at once, without a restart.
@MainActor
final class ArcLanguage: ObservableObject {
    enum Choice: String, CaseIterable { case system, english, persian }
    static let shared = ArcLanguage()

    @Published var choice: Choice {
        didSet {
            UserDefaults.standard.set(choice.rawValue, forKey: Self.key)
            Self.table.use(Self.isPersian(choice))
        }
    }
    var locale: Locale { Locale(identifier: Self.table.persian ? "fa_IR" : "en_US") }
    var isRightToLeft: Bool { Self.table.persian }

    private nonisolated static let key = "arcRingLanguage"
    private nonisolated static let table = Table(persian: isPersian(savedChoice))
    private nonisolated static var savedChoice: Choice { UserDefaults.standard.string(forKey: key).flatMap { Choice(rawValue: $0) } ?? .system }
    private nonisolated static func isPersian(_ choice: Choice) -> Bool {
        switch choice {
        case .system: return Locale.preferredLanguages.first?.hasPrefix("fa") ?? false
        case .english: return false
        case .persian: return true
        }
    }

    private init() { choice = Self.savedChoice }

    /// An English sentence in the chosen language; the sentence itself when there is no translation.
    nonisolated static func text(_ english: String) -> String { table.look(up: english) }

    /// Persian digits when Persian is chosen. Only for showing.
    nonisolated static func digits(_ text: String) -> String {
        guard table.persian else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            (48...57).contains(scalar.value) ? Unicode.Scalar(scalar.value - 48 + 0x06F0) ?? scalar : scalar
        }))
    }

    /// Read from any thread.
    private final class Table: @unchecked Sendable {
        private let lock = NSLock()
        private var isPersian: Bool
        private let bundle = Bundle.main.path(forResource: "fa", ofType: "lproj").flatMap { Bundle(path: $0) }
        init(persian: Bool) { isPersian = persian }
        var persian: Bool { lock.lock(); defer { lock.unlock() }; return isPersian }
        func use(_ persian: Bool) { lock.lock(); isPersian = persian; lock.unlock() }
        func look(up english: String) -> String {
            guard persian, !english.isEmpty, let bundle else { return english }
            return bundle.localizedString(forKey: english, value: english, table: nil)
        }
    }
}

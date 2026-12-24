import Combine
import AudioToolbox
import Foundation

/// Keypad tones, sent / received, and two beeps after the other side hung up. Played as system sounds: they follow the
/// silent switch and never touch the audio session, so they cannot disturb a call.
@MainActor
final class ArcSounds: ObservableObject {
    static let shared = ArcSounds()
    @Published var keypadTones = ArcSounds.saved("arcRingKeypadTones") { didSet { UserDefaults.standard.set(keypadTones, forKey: "arcRingKeypadTones") } }
    @Published var messageSounds = ArcSounds.saved("arcRingMessageSounds") { didSet { UserDefaults.standard.set(messageSounds, forKey: "arcRingMessageSounds") } }
    @Published var hangUpBeeps = ArcSounds.saved("arcRingHangUpBeeps") { didSet { UserDefaults.standard.set(hangUpBeeps, forKey: "arcRingHangUpBeeps") } }
    enum Style: String, CaseIterable, Identifiable {
        case classic, glass, wood, deep
        var id: String { rawValue }
        var title: String { switch self { case .classic: "Classic"; case .glass: "Glass"; case .wood: "Wood"; case .deep: "Deep" } }
        /// Sent, received.
        var parts: ([ToneMaker.Part], [ToneMaker.Part]) {
            switch self {
            case .classic: ([.init(pitches: [660], seconds: 0.06), .init(pitches: [990], seconds: 0.09)], [.init(pitches: [880], seconds: 0.08), .init(pitches: [587], seconds: 0.12)])
            case .glass: ([.init(pitches: [1568, 3136], seconds: 0.07, level: 0.25), .init(pitches: [2093, 4186], seconds: 0.12, level: 0.2)],
                          [.init(pitches: [2093, 4186], seconds: 0.09, level: 0.25), .init(pitches: [1568, 3136], seconds: 0.09, level: 0.2), .init(pitches: [1319, 2637], seconds: 0.16, level: 0.16)])
            case .wood: ([.init(pitches: [420, 1130], seconds: 0.035, level: 0.5), .init(pitches: [], seconds: 0.03), .init(pitches: [560, 1510], seconds: 0.035, level: 0.5)],
                         [.init(pitches: [560, 1510], seconds: 0.035, level: 0.5), .init(pitches: [], seconds: 0.05), .init(pitches: [420, 1130], seconds: 0.045, level: 0.5)])
            case .deep: ([.init(pitches: [220, 330], seconds: 0.1, level: 0.5), .init(pitches: [294, 440], seconds: 0.12, level: 0.45)],
                         [.init(pitches: [294, 440], seconds: 0.12, level: 0.5), .init(pitches: [196, 294], seconds: 0.2, level: 0.45)])
            }
        }
    }
    @Published var style = Style(rawValue: UserDefaults.standard.string(forKey: "arcRingSoundStyle") ?? "") ?? .classic { didSet { UserDefaults.standard.set(style.rawValue, forKey: "arcRingSoundStyle") } }
    /// Set by the bridge service. Nothing plays during a call: the microphone would pick it up.
    var inCall: () -> Bool = { false }

    private var ids: [String: SystemSoundID] = [:]
    private static func saved(_ key: String) -> Bool { (UserDefaults.standard.object(forKey: key) as? Bool) ?? true }

    /// A key of the dialer.
    func key(_ key: Character) {
        guard keypadTones, let digit = PhoneNumbers.latin(String(key)).first, let parts = ToneMaker.key(digit) else { return }
        play("key-" + String(digit.unicodeScalars.first?.value ?? 0), parts)
    }
    func sent() {
        if messageSounds { play("sent-" + style.rawValue, style.parts.0) }
    }
    func received() {
        if messageSounds { play("received-" + style.rawValue, style.parts.1) }
    }
    func hungUp() {
        if hangUpBeeps { play("hung-up", [.init(pitches: [480], seconds: 0.18), .init(pitches: [], seconds: 0.14), .init(pitches: [480], seconds: 0.18)]) }
    }

    private func play(_ name: String, _ parts: [ToneMaker.Part]) {
        guard !inCall() else { return }
        if let id = ids[name] { AudioServicesPlaySystemSound(id); return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("arc-" + name + ".wav")
        var id: SystemSoundID = 0
        guard (try? ToneMaker.wav(parts).write(to: file)) != nil, AudioServicesCreateSystemSoundID(file as CFURL, &id) == kAudioServicesNoError else { return }
        ids[name] = id
        AudioServicesPlaySystemSound(id)
    }
}

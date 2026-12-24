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
        if messageSounds { play("sent", [.init(pitches: [660], seconds: 0.06), .init(pitches: [990], seconds: 0.09)]) }
    }
    func received() {
        if messageSounds { play("received", [.init(pitches: [880], seconds: 0.08), .init(pitches: [587], seconds: 0.12)]) }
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

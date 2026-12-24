import SwiftUI
import AVFAudio

/// The circle and caption of an in-call button (also the label of the Audio and More menus).
struct InCallLabel: View {
    let title: String
    let icon: String
    var on = false
    var size: CGFloat = 84
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: size * 0.33, weight: .medium))
                .foregroundStyle(on ? ArcRingPalette.textOnWhite : ArcRingPalette.textOnCard)
                .frame(width: size, height: size)
                .background(Circle().fill(on ? ArcRingPalette.whiteFill : ArcRingPalette.control))
            Text(title).font(.system(size: 15)).foregroundStyle(ArcRingPalette.textOnCard).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// Round button with a label underneath, like the Phone app's in-call buttons.
struct InCallButton: View {
    let title: String
    let icon: String
    var on = false
    var size: CGFloat = 84
    let action: () -> Void
    var body: some View {
        Button(action: action) { InCallLabel(title: title, icon: icon, on: on, size: size) }
            .buttonStyle(PressStyle())
            .accessibilityLabel(title)
    }
}

/// In-call keypad (sends real keypad tones through the SIM phone).
struct InCallKeypad: View {
    var keySize: CGFloat = 84
    let press: (Character) -> Void
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
            ForEach(Array("123456789*0#"), id: \.self) { key in
                Button { press(key) } label: {
                    VStack(spacing: 0) {
                        Text(String(key)).font(.system(size: keySize * 0.42))
                        if let letters = KeyLetters.map[key] {
                            Text(letters).font(.system(size: 11, weight: .bold)).tracking(2)
                        }
                    }
                    .foregroundStyle(ArcRingPalette.textOnCard)
                    .frame(width: keySize, height: keySize)
                    .background(Circle().fill(ArcRingPalette.control))
                    .contentShape(Circle())
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel(KeyLetters.spoken(key))
            }
        }
    }
}

enum KeyLetters {
    static let map: [Character: String] = ["2": "ABC", "3": "DEF", "4": "GHI", "5": "JKL", "6": "MNO", "7": "PQRS", "8": "TUV", "9": "WXYZ", "0": "+"]
    static func spoken(_ key: Character) -> String {
        switch key {
        case "*": "Star"
        case "#": "Pound"
        default: String(key)
        }
    }
}

enum AudioRoutes {
    struct Option: Identifiable { let id: String; let name: String; let icon: String; let port: AVAudioSessionPortDescription? }

    private static let inputs: Set<AVAudioSession.Port> = [.bluetoothHFP, .headsetMic, .usbAudio, .carAudio, .bluetoothLE]
    private static let outputs: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones, .carAudio, .usbAudio]

    private static func icon(for port: AVAudioSession.Port) -> String {
        switch port {
        case .carAudio: "car.fill"
        case .headsetMic, .headphones, .usbAudio: "headphones"
        default: "airpodspro"
        }
    }

    /// iPhone (earpiece), Speaker, then each Bluetooth / wired device the call can use.
    static func options() -> [Option] {
        let session = AVAudioSession.sharedInstance()
        var list = [Option(id: "iphone", name: "iPhone", icon: "iphone", port: nil),
                    Option(id: "speaker", name: "Speaker", icon: "speaker.wave.3.fill", port: nil)]
        for port in session.availableInputs ?? [] where inputs.contains(port.portType) {
            list.append(Option(id: port.uid, name: port.portName, icon: icon(for: port.portType), port: port))
        }
        // Headphones without a microphone are in use but are no input: still show where the sound is.
        let now = current()
        if !list.contains(where: { $0.id == now }), let out = session.currentRoute.outputs.first(where: { $0.uid == now }) {
            list.append(Option(id: out.uid, name: out.portName, icon: icon(for: out.portType), port: nil))
        }
        return list
    }

    static func select(_ option: Option) {
        let session = AVAudioSession.sharedInstance()
        let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
        switch option.id {
        case "speaker":
            try? session.setPreferredInput(builtIn)
            CallAudioLink.shared.setSpeaker(true)
        case "iphone":
            CallAudioLink.shared.setSpeaker(false)
            try? session.setPreferredInput(builtIn)
        default:
            CallAudioLink.shared.setSpeaker(false)
            try? session.setPreferredInput(option.port)      // Bluetooth / wired: sound AND microphone go through it
        }
    }

    static func current() -> String {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        if let input = route.inputs.first, inputs.contains(input.portType),
           !route.outputs.contains(where: { $0.portType == .builtInSpeaker }) { return input.uid }
        if let out = route.outputs.first(where: { outputs.contains($0.portType) }) {
            return (session.availableInputs ?? []).first { inputs.contains($0.portType) && $0.portName == out.portName }?.uid ?? out.uid
        }
        // Outside a call the iPhone always plays through its loudspeaker; that is not a choice made for this call.
        if session.category == .playAndRecord, route.outputs.contains(where: { $0.portType == .builtInSpeaker }) { return "speaker" }
        return "iphone"
    }
}

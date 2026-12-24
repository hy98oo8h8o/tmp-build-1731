import SwiftUI
import AVFAudio

/// One part of the bar at the bottom of the call screen: Mute | End | Audio. Also the label of the Audio menu.
struct BarPart: View {
    let title: String
    let icon: String
    var fill: Color = .clear
    var ink: Color = ArcRingPalette.textOnGlass
    var height: CGFloat = 86
    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 25, weight: .medium)).frame(height: 30)
            Text(title).font(.arc(.footnote, .medium)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 6).frame(maxWidth: .infinity).frame(height: height)
        .background(fill).contentShape(Rectangle())
    }
}

/// The bar itself: one raised piece, its parts divided by grooves.
struct CallBar<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 0) { content }
            .background(ArcRingPalette.raised)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct BarGroove: View {
    var body: some View { Rectangle().fill(ArcRingPalette.groove).frame(width: 0.7).frame(maxHeight: 50) }
}

/// The quiet row above the bar: an icon and a word, nothing around them.
struct QuietLabel: View {
    let title: String
    let icon: String
    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 21, weight: .regular)).frame(height: 26)
            Text(title).font(.arc(.footnote)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(ArcRingPalette.textOnGlass)
        .frame(maxWidth: .infinity, minHeight: 62).contentShape(Rectangle())
    }
}

struct QuietButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { QuietLabel(title: L(title), icon: icon) }.buttonStyle(PressStyle()).accessibilityLabel(L(title))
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

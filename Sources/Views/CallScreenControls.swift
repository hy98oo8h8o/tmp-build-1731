import SwiftUI
import AVFAudio

/// A round glass button with its word under it. Also the label of the menus.
struct RoundCall: View {
    let title: String
    let icon: String
    var fill: Color?
    var ink: Color = ArcRingPalette.textOnGlass
    var size: CGFloat = 80
    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: size * 0.35, weight: .medium)).foregroundStyle(ink)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size, height: size).background { ClearRound(fill: fill) }
            Text(title).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(1).minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity).contentShape(Rectangle())
    }
}

/// The colour of the person (or their photo, out of focus) over the black glass. It drifts slowly, as light does.
struct CallBackdrop: View {
    let name: String
    let photo: UIImage?
    /// Quiet when the call is over.
    let awake: Bool
    @State private var far = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { screen in
            let w = screen.size.width, h = screen.size.height
            ZStack {
                if let photo {
                    Image(uiImage: photo).resizable().scaledToFill().frame(width: w, height: h).clipped()
                        .scaleEffect(1.4).blur(radius: 50, opaque: true)
                        .overlay(LinearGradient(colors: [.black.opacity(0.62), .black.opacity(0.86)], startPoint: .top, endPoint: .bottom))
                } else {
                    let shade = PersonTile.shade(name)
                    light(shade, w * 2.1).position(x: w * (far ? 0.80 : 0.22), y: h * (far ? 0.12 : 0.24))
                    light(shade, w * 1.5).opacity(0.7).position(x: w * (far ? 0.08 : 0.92), y: h * (far ? 0.62 : 0.80))
                }
            }.frame(width: w, height: h).clipped()
        }
        .opacity(awake ? 1 : 0.35).animation(.easeOut(duration: 0.6), value: awake)
        .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 9).repeatForever(autoreverses: true)) { far = true }
        }
    }
    private func light(_ color: Color, _ size: CGFloat) -> some View {
        RadialGradient(colors: [color.opacity(0.9), color.opacity(0.45), color.opacity(0)], center: .center, startRadius: 0, endRadius: size / 2).frame(width: size, height: size)
    }
}

/// Who it is, large and round. It breathes while it rings and rests when you talk.
struct CallFace: View {
    let name: String
    let number: String
    let size: CGFloat
    let waiting: Bool
    @State private var here = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        PersonTile(name: name, number: number, size: size, round: true)
            .shadow(color: .black.opacity(0.35), radius: 22, y: 12)
            .phaseAnimator(waiting && !reduceMotion ? [1.0, 1.06] : [1.0]) { face, scale in face.scaleEffect(scale) } animation: { _ in .easeInOut(duration: 1.1) }
            .scaleEffect(here || reduceMotion ? 1 : 0.6).opacity(here ? 1 : 0)
            .onAppear { withAnimation(.spring(response: 0.55, dampingFraction: 0.62).delay(0.08)) { here = true } }
    }
}

/// Words with a light that passes over them.
struct PassingLight: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var words: some View { Text(text).font(.arc(.title3, .medium)).lineLimit(1).minimumScaleFactor(0.7) }
    var body: some View {
        words.foregroundStyle(ArcRingPalette.textOnGlass.opacity(reduceMotion ? 1 : 0.72))
            .overlay {
                if !reduceMotion {
                    GeometryReader { box in
                        LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 90)
                            .keyframeAnimator(initialValue: CGFloat(-0.6), repeating: true) { light, place in light.offset(x: place * box.size.width) } keyframes: { _ in
                                LinearKeyframe(1.2, duration: 1.7)
                                LinearKeyframe(1.2, duration: 0.7)
                            }
                    }.mask { words }.environment(\.layoutDirection, .leftToRight)
                }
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

import SwiftUI

// The black glass: one slab that rests on the bottom edge of the page and rises when the keypad or a call needs it.

@MainActor
final class GlassState: ObservableObject {
    static let shared = GlassState()
    static let corner: CGFloat = 26
    /// One spring for every rise and fall.
    static let motion = Animation.spring(response: 0.42, dampingFraction: 0.88)
    static let fade = Animation.easeOut(duration: 0.15)

    /// The call covers the screen.
    @Published var isRisen = false
    /// Where the top edge of the resting slab is, in screen coordinates. A call grows out of it and sinks back to it.
    @Published private(set) var restTop: CGFloat = .infinity

    func rests(at top: CGFloat) { if abs(restTop - top) > 0.5 { withAnimation(isRisen ? nil : Self.motion) { restTop = top } } }
}

/// Polished black with a thin edge of light on top. Runs on below the home indicator.
struct GlassSlab: ViewModifier {
    @ObservedObject private var looks = ArcLooks.shared
    func body(content: Content) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: GlassState.corner, topTrailingRadius: GlassState.corner, style: .continuous)
        content
            .frame(maxWidth: .infinity)
            .background {
                shape.fill(ArcRingPalette.glass).overlay(alignment: .top) { GlassRim() }.ignoresSafeArea(edges: .bottom)
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { GlassState.shared.rests(at: $0) }
            .tint(ArcRingPalette.textOnGlass)
    }
}

/// The light on the edge: strongest in the middle, gone at the corners.
struct GlassRim: View {
    var body: some View {
        LinearGradient(colors: [.clear, Color.white.opacity(0.42), .clear], startPoint: .leading, endPoint: .trailing)
            .frame(height: 0.7).padding(.horizontal, GlassState.corner).allowsHitTesting(false)
    }
}

extension View {
    func glassSlab() -> some View { modifier(GlassSlab()) }
}

// MARK: - The silver line

/// The measured voice levels of the last seconds, ten times a second. It invents nothing: no packets, no level, no movement.
@MainActor
final class VoiceFeed: ObservableObject {
    static let length = 27
    static let step = 0.1
    /// Newest first, 0...1.
    private(set) var caller = [CGFloat](repeating: 0, count: length)
    private(set) var mine = [CGFloat](repeating: 0, count: length)
    private(set) var ticks = 0
    private(set) var stamp = Date()
    /// False = the line is flat and nothing has to be drawn again.
    @Published private(set) var moving = false
    var muted = false
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        let made = Timer(timeInterval: Self.step, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        made.tolerance = 0.01
        RunLoop.main.add(made, forMode: .common)
        timer = made
    }

    func stop() {
        timer?.invalidate(); timer = nil
        caller = [CGFloat](repeating: 0, count: Self.length)
        mine = caller
        if moving { moving = false }
    }

    private func tick() {
        let stats = CallAudioLink.shared.stats, now = CallAudioLink.shared.levelsNow()
        let on = stats.running && stats.connected
        caller.insert(on && stats.packetsIn > 0 ? Self.height(now.caller) : 0, at: 0); caller.removeLast()
        mine.insert(on && stats.packetsOut > 0 && !muted ? Self.height(now.mic) : 0, at: 0); mine.removeLast()
        ticks += 1
        stamp = Date()
        let alive = caller.contains { $0 > 0 } || mine.contains { $0 > 0 }
        if moving != alive { moving = alive }
    }

    /// Loudness as the ear hears it: -50 dB and below is flat, full scale is 1.
    private static func height(_ peak: Float) -> CGFloat {
        guard peak.isFinite, peak > 0.003 else { return 0 }
        return CGFloat(min(1, max(0, (20 * log10(Double(peak)) + 50) / 50)))
    }
}

/// Silk made of light, in the colour of the person. In a call it moves with the two voices: the caller's runs from the middle
/// to one side, H's to the other. While it rings it flows by itself; without sound it lies almost still.
struct VoiceSilk: View {
    let color: Color
    /// true = a call that is not connected yet.
    let waiting: Bool
    var muted = false
    @StateObject private var feed = VoiceFeed()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let threads = 30, steps = 44

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 40, paused: reduceMotion)) { time in
            Canvas { context, size in draw(&context, size, time.date) }
        }
        .environment(\.layoutDirection, .leftToRight)
        .onAppear { feed.muted = muted; if !waiting { feed.start() } }
        .onDisappear { feed.stop() }
        .onChange(of: waiting) { _, now in if now { feed.stop() } else { feed.start() } }
        .onChange(of: muted) { _, now in feed.muted = now }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    /// How loud it was, the longer ago the further from the middle.
    private func level(_ x: Double, _ part: Double) -> Double {
        let levels = x < 0 ? feed.caller : feed.mine
        let place = max(0, abs(x) * Double(levels.count - 2) - part)
        let low = min(levels.count - 1, Int(place)), high = min(levels.count - 1, low + 1), rest = place - Double(low)
        return Double(levels[low]) * (1 - rest) + Double(levels[high]) * rest
    }

    private func draw(_ context: inout GraphicsContext, _ size: CGSize, _ date: Date) {
        let t = reduceMotion ? 0 : date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 6283.185)
        let part = min(1, max(0, date.timeIntervalSince(feed.stamp) / VoiceFeed.step))
        // The height of the silk along the screen, once for all threads.
        var lifts = [Double](), places = [Double]()
        for step in 0...Self.steps {
            let x = Double(step) / Double(Self.steps) * 2 - 1
            let calm = waiting ? 0.62 + 0.16 * sin(t * 1.4 + x) : 0.16 + 0.95 * level(x, part)
            places.append(x)
            lifts.append(calm * (0.35 + 0.65 * cos(x * .pi / 2)))          // the ends come together
        }
        let half = Double(size.height) / 2 - 2
        let shading = GraphicsContext.Shading.linearGradient(Gradient(colors: [color.opacity(0.15), color, .white, color, color.opacity(0.15)]),
                                                             startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
        context.blendMode = .plusLighter
        for thread in 0..<Self.threads {
            let u = Double(thread) / Double(Self.threads - 1) * 2 - 1
            var path = Path()
            for (step, x) in places.enumerated() {
                let long = sin(x * 2.6 + t * 0.9 + u * 0.9), short = sin(x * 5.2 - t * 1.3 + u * 2.1)
                let fold = u * cos(x * 1.7 + t * 0.5)                      // the silk turns over itself
                let y = half + half * lifts[step] * (0.46 * long + 0.18 * short + 0.36 * fold)
                let point = CGPoint(x: (x + 1) / 2 * Double(size.width), y: y + 2)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.opacity = 0.16 + 0.5 * (1 - abs(u)) * (1 - abs(u))
            context.stroke(path, with: shading, style: StrokeStyle(lineWidth: abs(u) < 0.05 ? 1.6 : 0.9, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - Keys

/// Twelve glossy keys, each its own piece; in a call they are round. A key turns silver under the finger. Always left to right.
struct KeySheet: View {
    let keyHeight: CGFloat
    var round = false
    var longZero = false
    /// Holding 2 to 9. nil = these keys have no second meaning (during a call).
    var hold: ((Character) -> Void)?
    let press: (Character) -> Void
    /// The key a wave of light runs out from, and how many waves there were.
    @State private var source: Character = "5"
    @State private var waves = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: round ? 14 : 10) {
            ForEach(["123", "456", "789", "*0#"], id: \.self) { keys in
                HStack(spacing: round ? 26 : 12) {
                    ForEach(Array(keys), id: \.self) { key in
                        face(key).modifier(KeyWave(waves: waves, distance: Self.distance(key, source), corner: round ? keyHeight / 2 : 22, still: reduceMotion))
                    }
                }.frame(height: keyHeight)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func touch(_ key: Character, _ typed: Character) { source = key; waves += 1; press(typed) }

    @ViewBuilder private func face(_ key: Character) -> some View {
        if key == "0", longZero { HoldKey(key: "0", height: keyHeight, spoken: "Plus", press: { touch("0", "0") }, hold: { touch("0", "+") }) }
        else if let hold, "23456789".contains(key) {
            HoldKey(key: key, height: keyHeight, spoken: "Speed dial", press: { touch(key, key) }, hold: { hold(key) })
        }
        else {
            Button { touch(key, key) } label: { Color.clear.frame(width: round ? keyHeight : nil, height: keyHeight).frame(maxWidth: round ? nil : .infinity).contentShape(Rectangle()) }
                .buttonStyle(KeyStyle(key: key, height: keyHeight, round: round)).accessibilityLabel(L(KeyLetters.spoken(key)))
        }
    }

    private static func distance(_ a: Character, _ b: Character) -> Double {
        let order = Array("123456789*0#")
        guard let one = order.firstIndex(of: a), let two = order.firstIndex(of: b) else { return 9 }
        return hypot(Double(one % 3 - two % 3), Double(one / 3 - two / 3))
    }
}

/// Light that runs from the touched key through the others: later and weaker the further away.
private struct KeyWave: ViewModifier {
    let waves: Int
    let distance: Double
    let corner: CGFloat
    let still: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if !still {
                let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
                Color.clear.keyframeAnimator(initialValue: 0.0, trigger: waves) { empty, light in
                    empty.overlay {
                        ZStack {
                            shape.fill(ArcRingPalette.silver.opacity(0.30 * light))
                            shape.strokeBorder(Color.white.opacity(0.95 * light), lineWidth: 1.2)
                        }
                    }
                } keyframes: { _ in
                    LinearKeyframe(0, duration: 0.01 + 0.055 * distance)
                    CubicKeyframe(max(0, 1 - distance * 0.24), duration: 0.09)
                    CubicKeyframe(0, duration: 0.42)
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

/// A piece of polished black: lighter at the top, a thin edge of light. The keys, the card above them and the buttons beside the call button.
struct GlossPiece: View {
    var corner: CGFloat = 22
    var down = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        shape.fill(down ? AnyShapeStyle(ArcRingPalette.silverFill) : AnyShapeStyle(ArcRingPalette.glass))
            .overlay { shape.fill(LinearGradient(colors: [.white.opacity(down ? 0 : 0.13), .clear], startPoint: .top, endPoint: .center)) }
            .overlay { shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: 0.8) }
            .shadow(color: .black.opacity(0.20), radius: 7, y: 4)
    }
}

/// Clear glass on the colour of the call.
struct ClearRound: View {
    var fill: Color?
    var body: some View {
        Circle().fill(fill ?? Color.white.opacity(0.15))
            .overlay { Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom), lineWidth: 0.8) }
    }
}

private struct KeyFace: View {
    let key: Character
    let height: CGFloat
    let down: Bool
    var round = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 0) {
            Text(String(key)).font(.arcFixed(min(35, height * 0.5), .regular))
            if let letters = KeyLetters.map[key], height >= 48 {
                Text(letters).font(.arcFixed(11, .medium)).tracking(1.5)
                    .foregroundStyle(down ? ArcRingPalette.textOnSilver : round ? ArcRingPalette.textOnGlass.opacity(0.86) : ArcRingPalette.secondaryOnGlass)
            }
        }
        .foregroundStyle(down ? ArcRingPalette.textOnSilver : ArcRingPalette.textOnGlass)
        .frame(width: round ? height : nil, height: height).frame(maxWidth: round ? nil : .infinity)
        .background { if round { ClearRound(fill: down ? ArcRingPalette.silverFill : nil) } else { GlossPiece(down: down) } }
        .contentShape(Rectangle())
        .scaleEffect(down && !reduceMotion ? 0.93 : 1)
        .animation(down ? .easeOut(duration: 0.05) : .spring(response: 0.32, dampingFraction: 0.55), value: down)
    }
}

private struct KeyStyle: ButtonStyle {
    let key: Character
    let height: CGFloat
    let round: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay { KeyFace(key: key, height: height, down: configuration.isPressed, round: round).allowsHitTesting(false) }
    }
}

/// Tap = the key, hold = its second meaning. Two gestures: as a button, the hold came before the key was typed.
private struct HoldKey: View {
    let key: Character
    let height: CGFloat
    let spoken: String
    let press: () -> Void
    let hold: () -> Void
    @State private var down = false
    var body: some View {
        KeyFace(key: key, height: height, down: down)
            .onTapGesture(perform: press)
            .onLongPressGesture(minimumDuration: 0.5, perform: hold) { down = $0 }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(KeyLetters.spoken(key)).accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, press)
            .accessibilityAction(named: Text(L(spoken)), hold)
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

// MARK: - The running call, folded into the resting glass

/// Name and timer of a call whose screen was put away. Tap: the glass rises again.
struct CallStrip: View {
    @ObservedObject var session: CallSession
    var body: some View {
        if let call = session.call, session.minimized {
            HStack(spacing: 12) {
                Button { session.minimized = false } label: {
                    HStack(spacing: 12) {
                        Text(session.name(of: call)).font(.arc(.headline, .semibold)).lineLimit(1)
                        Spacer(minLength: 8)
                        CallStatusText(session: session).font(.arc(.headline, .medium))
                            .foregroundStyle(session.endedReason == nil ? ArcRingPalette.greenOnGlass : ArcRingPalette.redOnGlass).lineLimit(1)
                    }.frame(minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(RowStyle())
                .accessibilityElement(children: .combine).accessibilityHint(L("Opens the call screen"))
                if session.live {
                    Button { session.end() } label: {
                        Image(systemName: "phone.down.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnRed)
                            .frame(width: 52, height: 40).background(ArcRingPalette.redFill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .frame(height: 48).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityLabel(L("End call"))
                }
            }
            .foregroundStyle(ArcRingPalette.textOnGlass)
            .padding(.horizontal, 20).padding(.top, 8)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.groove).frame(height: 0.7).padding(.horizontal, 20) }
            .transition(.opacity)
        }
    }
}

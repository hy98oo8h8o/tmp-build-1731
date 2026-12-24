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

/// One thin silver line. In a call the caller's voice runs from the middle to one side and H's voice to the other.
/// While it rings it breathes slowly. Without sound it is flat and still.
struct SilverLine: View {
    enum Mode { case still, ringing, voices }
    let mode: Mode
    var muted = false
    @StateObject private var feed = VoiceFeed()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let breathing = mode == .ringing && !reduceMotion
        TimelineView(.animation(paused: !(breathing || (mode == .voices && feed.moving)))) { time in
            Canvas { context, size in
                let path = breathing ? breath(size, at: time.date) : mode == .voices ? voices(size, at: time.date) : flat(size)
                context.stroke(path, with: .color(ArcRingPalette.silver), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .onAppear { feed.muted = muted; if mode == .voices { feed.start() } }
        .onDisappear { feed.stop() }
        .onChange(of: mode) { _, now in if now == .voices { feed.start() } else { feed.stop() } }
        .onChange(of: muted) { _, now in feed.muted = now }
        .accessibilityHidden(true)
    }

    private func flat(_ size: CGSize) -> Path {
        Path { $0.move(to: CGPoint(x: 1, y: size.height / 2)); $0.addLine(to: CGPoint(x: size.width - 1, y: size.height / 2)) }
    }

    private func breath(_ size: CGSize, at date: Date) -> Path {
        let lift = CGFloat(sin(date.timeIntervalSinceReferenceDate * 2 * .pi / 4.5)) * min(14, size.height / 3)
        return Path {
            $0.move(to: CGPoint(x: 1, y: size.height / 2))
            $0.addCurve(to: CGPoint(x: size.width - 1, y: size.height / 2),
                        control1: CGPoint(x: size.width / 3, y: size.height / 2 - lift), control2: CGPoint(x: size.width * 2 / 3, y: size.height / 2 + lift))
        }
    }

    private func voices(_ size: CGSize, at date: Date) -> Path {
        let part = CGFloat(min(1, max(0, date.timeIntervalSince(feed.stamp) / VoiceFeed.step)))
        let left = side(feed.caller, part, size, direction: -1), right = side(feed.mine, part, size, direction: 1)
        return Path { path in
            // edge to the middle, then the middle to the other edge, as one smooth stroke
            let points: [CGPoint] = Array(left.reversed()) + Array(right.dropFirst())
            guard let first = points.first, let last = points.last else { return }
            path.move(to: first)
            for (a, b) in zip(points.dropFirst(), points.dropFirst(2)) {
                path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
            }
            path.addLine(to: last)
        }
    }

    private func side(_ levels: [CGFloat], _ part: CGFloat, _ size: CGSize, direction: CGFloat) -> [CGPoint] {
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        let reach = size.width / 2 - 1
        let last = CGFloat(levels.count - 1)
        var points = [middle]
        for (index, level) in levels.enumerated() {
            let place = min(last, CGFloat(index) + part)
            let taper = min(1, place / 4) * min(1, (last - place) / 4)          // both ends rest on the line
            let up: CGFloat = (feed.ticks - index) % 2 == 0 ? 1 : -1            // a bump keeps its side while it travels
            points.append(CGPoint(x: middle.x + direction * reach * place / last, y: middle.y - up * level * taper * (size.height / 2 - 2)))
        }
        return points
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

    var body: some View {
        VStack(spacing: round ? 14 : 10) {
            ForEach(["123", "456", "789", "*0#"], id: \.self) { keys in
                HStack(spacing: round ? 26 : 12) {
                    ForEach(Array(keys), id: \.self) { key in
                        if key == "0", longZero { HoldKey(key: "0", height: keyHeight, spoken: "Plus", press: { press("0") }, hold: { press("+") }) }
                        else if let hold, "23456789".contains(key) {
                            HoldKey(key: key, height: keyHeight, spoken: "Speed dial", press: { press(key) }, hold: { hold(key) })
                        }
                        else {
                            Button { press(key) } label: { Color.clear.frame(width: round ? keyHeight : nil, height: keyHeight).frame(maxWidth: round ? nil : .infinity).contentShape(Rectangle()) }
                                .buttonStyle(KeyStyle(key: key, height: keyHeight, round: round)).accessibilityLabel(L(KeyLetters.spoken(key)))
                        }
                    }
                }.frame(height: keyHeight)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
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

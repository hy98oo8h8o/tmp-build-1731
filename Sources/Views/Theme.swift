import SwiftUI

/// ArcRing's look: glossy white pages, matte black cards and buttons, and a matte black call screen.
/// The main app is locked to light and the call window to dark; the iPhone's own setting never changes either.
/// Colour only where it means something: green = call / connected, red = end / decline / not connected / failed.
///
/// Every colour says what it goes ON, so the same colour can't end up on itself:
/// …OnPage on the white pages, …OnCard on carbon, control and the call screen, textOn<Fill> on that fill.
/// Lowest contrast (WCAG) of each on its lightest / darkest surface is checked: text 4.5 or more, icons 3 or more.
enum ArcRingPalette {
    // on the white page and white form rows
    static let textOnPage = Color(white: 0.06)
    static let secondaryOnPage = Color(white: 0.38)
    static let redOnPage = Color(red: 0.72, green: 0.08, blue: 0.12)
    static let greenOnPage = Color(red: 0.04, green: 0.42, blue: 0.20)
    static let hairlineOnPage = Color.black.opacity(0.14)
    static let bubbleOnPage = Color(white: 0.89)                         // the other person's texts, with textOnPage
    static let pageBar = Color(white: 0.98).opacity(0.96)                // conversation header and composer

    // on matte black: cards, buttons, fields, the call screen
    static let textOnCard = Color(white: 0.97)
    static let secondaryOnCard = Color(white: 0.72)
    static let redOnCard = Color(red: 1.0, green: 0.45, blue: 0.45)
    static let greenOnCard = Color(red: 0.20, green: 0.80, blue: 0.42)
    static let hairlineOnCard = Color.white.opacity(0.14)
    static let selectedOnCard = Color.white.opacity(0.16)                // behind the selected tab
    /// Matte black carbon: a dark brushed gradient with a faint top sheen.
    static let carbon = LinearGradient(colors: [Color(white: 0.17), Color(white: 0.07), Color(white: 0.11)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
    static let control = Color(white: 0.24)                              // round buttons on the call screen
    static let callScreen = LinearGradient(colors: [Color(white: 0.14), Color(white: 0.03)], startPoint: .top, endPoint: .bottom)

    // fills, each with the only colour that goes on it
    static let greenFill = greenOnCard
    static let textOnGreen = Color(white: 0.03)
    static let redFill = Color(red: 0.80, green: 0.13, blue: 0.17)
    static let textOnRed = Color.white
    static let whiteFill = Color.white
    static let whiteFillOff = Color(white: 0.65)                         // a white button that is waiting
    static let textOnWhite = Color(white: 0.03)
}

/// For the few views that appear both on the white pages and in the black call window.
enum ArcSurface {
    case page, call
    var text: Color { self == .page ? ArcRingPalette.textOnPage : ArcRingPalette.textOnCard }
    var secondary: Color { self == .page ? ArcRingPalette.secondaryOnPage : ArcRingPalette.secondaryOnCard }
    var green: Color { self == .page ? ArcRingPalette.greenOnPage : ArcRingPalette.greenOnCard }
    var scheme: ColorScheme { self == .page ? .light : .dark }
}

/// Glossy white page, or the matte black of the call screen.
struct GlassBackground: View {
    var surface = ArcSurface.page
    var body: some View {
        Group {
            if surface == .page {
                LinearGradient(colors: [.white, Color(white: 0.955)], startPoint: .top, endPoint: .bottom)
            } else {
                ArcRingPalette.callScreen
            }
        }.ignoresSafeArea()
    }
}

/// Section title in a form; the system's own grey is too faint on the white page.
struct FormHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View { Text(title).font(.footnote.weight(.semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
}

/// Visible press feedback for round and custom buttons (no movement, so nothing changes with Reduce Motion).
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
    }
}

struct GlassPanel: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(20)
            .foregroundStyle(ArcRingPalette.textOnCard).tint(ArcRingPalette.textOnCard)
            .background(ArcRingPalette.carbon, in: RoundedRectangle(cornerRadius: 26))
            .overlay(RoundedRectangle(cornerRadius: 26).stroke(ArcRingPalette.hairlineOnCard, lineWidth: 0.7))
    }
}

/// Initials circle (shade picked from the name so each person keeps the same one; white stays readable on all of them).
struct ContactMonogram: View {
    let name: String
    var size: CGFloat = 52
    private static let pairs: [(Color, Color)] = [
        (Color(white: 0.34), Color(white: 0.16)),
        (Color(white: 0.42), Color(white: 0.24)),
        (Color(white: 0.30), Color(white: 0.20)),
        (Color(white: 0.40), Color(white: 0.30)),
        (Color(white: 0.38), Color(white: 0.20)),
    ]
    var body: some View {
        let words = name.split(separator: " ")
        let letters = words.prefix(2).compactMap { $0.first }.filter { $0.isLetter }.map(String.init).joined()
        let index = name.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % Self.pairs.count }
        let pair = Self.pairs[index]
        ZStack {
            Circle().fill(LinearGradient(colors: [pair.0, pair.1], startPoint: .topLeading, endPoint: .bottomTrailing))
            if letters.isEmpty {
                Image(systemName: "person.fill").font(.system(size: size * 0.42)).foregroundStyle(ArcRingPalette.textOnCard)
            } else {
                Text(letters.uppercased()).font(.system(size: size * 0.38, weight: .semibold, design: .rounded)).foregroundStyle(ArcRingPalette.textOnCard)
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
        .accessibilityHidden(true)
    }
}

/// Small round glass icon button (back, filter, add, info…).
struct CircleIconButton: View {
    let systemName: String
    let label: String
    var size: CGFloat = 44
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(ArcRingPalette.textOnCard).frame(width: size, height: size)
                .background(ArcRingPalette.carbon, in: Circle())
                .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
                .contentShape(Circle())
        }.buttonStyle(PressStyle()).accessibilityLabel(label)
    }
}

/// Big round call-control button with a caption under it (Remind Me, Message, Decline).
struct CallControlButton: View {
    let title: String
    let systemName: String
    var fill: AnyShapeStyle = AnyShapeStyle(ArcRingPalette.control)
    var size: CGFloat = 72
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: systemName).font(.system(size: size * 0.36, weight: .medium))
                    .foregroundStyle(ArcRingPalette.textOnCard)
                    .frame(width: size, height: size)
                    .background(fill, in: Circle())
                    .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
                Text(title).font(.footnote).foregroundStyle(ArcRingPalette.textOnCard)
            }.frame(minWidth: 76).contentShape(Rectangle())
        }.buttonStyle(PressStyle()).accessibilityLabel(title)
    }
}

/// "via iPhone 5" pill shown on call screens.
struct BridgePill: View {
    let name: String
    var body: some View {
        Label("via \(name)", systemImage: "iphone.gen1")
            .font(.subheadline.weight(.medium)).foregroundStyle(ArcRingPalette.textOnCard).lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(ArcRingPalette.carbon, in: Capsule())
            .overlay(Capsule().strokeBorder(ArcRingPalette.hairlineOnCard))
    }
}

enum ArcFormat {
    /// Time today ("9:16 AM"), "Yesterday", weekday within a week, otherwise short date.
    static func when(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
    static func duration(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

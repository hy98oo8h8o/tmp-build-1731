import SwiftUI
import CoreText

// ArcRing's look: one piece of polished black glass on white porcelain, and one silver line. See DESIGN-0.11.
// The main app is locked to light and the call window to dark; the iPhone's own setting never changes either.

// MARK: - Words

/// Every sentence on the screen goes through here, so the in-app language switch works at once.
/// The English sentence is the key in fa.lproj/Localizable.strings.
func L(_ english: String) -> String { ArcLanguage.text(english) }
func L(_ english: String, _ values: CVarArg...) -> String { String(format: ArcLanguage.text(english), arguments: values) }

/// Phone numbers and codes keep their left-to-right order inside a Persian sentence.
@MainActor func ltr(_ text: String) -> String { ArcLanguage.shared.isRightToLeft ? "\u{2066}" + text + "\u{2069}" : text }

struct ArcSurroundings: ViewModifier {
    @ObservedObject private var language = ArcLanguage.shared
    func body(content: Content) -> some View {
        content
            .environment(\.locale, language.locale)
            .environment(\.layoutDirection, language.isRightToLeft ? .rightToLeft : .leftToRight)
            .font(.arc(.body))
    }
}

extension View {
    /// Language, direction and type for the root of a window or a sheet.
    func arcSurroundings() -> some View { modifier(ArcSurroundings()) }
}

// MARK: - Colour

/// Colour only where it means something: green = answer / call / connected, red = end / decline / missed / unread / failed.
/// Every colour says what it goes ON. Lowest contrast on any surface where it is used: text 4.5, icons 3.
enum ArcRingPalette {
    // on the white page
    static let textOnPage = Color(white: 0.06)
    static let secondaryOnPage = Color(white: 0.38)
    static let redOnPage = Color(red: 0.827, green: 0.078, blue: 0.122)     // #d3141f
    static let greenOnPage = Color(red: 0.04, green: 0.42, blue: 0.20)
    static let hairlineOnPage = Color.black.opacity(0.13)
    static let bubbleOnPage = Color(white: 0.91)                            // the other person's texts, with textOnPage

    // on the black glass
    static let textOnGlass = Color(white: 0.97)
    static let secondaryOnGlass = Color(white: 0.72)
    static let redOnGlass = Color(red: 1.0, green: 0.42, blue: 0.42)
    static let greenOnGlass = Color(red: 0.20, green: 0.80, blue: 0.42)
    static let silver = Color(white: 0.86)
    static let groove = Color.white.opacity(0.13)
    static let raised = Color(white: 0.20)                                  // buttons on the call screen
    static let glass = LinearGradient(colors: [Color(white: 0.13), Color(white: 0.055)], startPoint: .top, endPoint: .bottom)

    // fills, each with the only colour that goes on it
    static let greenFill = greenOnGlass
    static let textOnGreen = Color(white: 0.03)
    static let redFill = redOnPage
    static let textOnRed = Color.white
    static let silverFill = Color(white: 0.92)
    static let silverFillOff = Color(white: 0.65)
    static let textOnSilver = Color(white: 0.03)
}

/// For the few views that appear both on the white pages and on the black glass.
enum ArcSurface {
    case page, glass
    var text: Color { self == .page ? ArcRingPalette.textOnPage : ArcRingPalette.textOnGlass }
    var secondary: Color { self == .page ? ArcRingPalette.secondaryOnPage : ArcRingPalette.secondaryOnGlass }
    var green: Color { self == .page ? ArcRingPalette.greenOnPage : ArcRingPalette.greenOnGlass }
    var red: Color { self == .page ? ArcRingPalette.redOnPage : ArcRingPalette.redOnGlass }
    var hairline: Color { self == .page ? ArcRingPalette.hairlineOnPage : ArcRingPalette.groove }
    var scheme: ColorScheme { self == .page ? .light : .dark }
}

/// White porcelain, or the black glass.
struct ArcBackground: View {
    var surface = ArcSurface.page
    var body: some View {
        Group {
            if surface == .page {
                LinearGradient(colors: [.white, Color(white: 0.965)], startPoint: .top, endPoint: .bottom)
            } else {
                ArcRingPalette.glass
            }
        }.ignoresSafeArea()
    }
}

// MARK: - Type

/// "ArcRing Glass": Funnel Display with Vazirmatn's Persian (both OFL, see Resources/Fonts). Its numerals are all the same width.
enum ArcFont {
    enum Weight: String { case light = "Light", regular = "Regular", medium = "Medium", semibold = "SemiBold" }

    /// Registers the files once. If they are missing, iOS falls back to its own font.
    static let ready: Void = {
        let files = (Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? [])
            + (Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? [])
        for url in files { CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) }
    }()

    static func name(_ weight: Weight) -> String { _ = ready; return "ArcRingGlass-" + weight.rawValue }

    static func size(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 38
        case .title: 29
        case .title2: 23
        case .title3: 20
        case .callout: 16
        case .subheadline: 15
        case .footnote: 13
        case .caption: 12
        case .caption2: 11
        default: 17
        }
    }

    /// Titles of system navigation bars.
    @MainActor static func dressNavigationBars() {
        let ink = UIColor(white: 0.06, alpha: 1)
        let bar = UINavigationBar.appearance()
        if let small = UIFont(name: name(.semibold), size: 17) { bar.titleTextAttributes = [.font: small, .foregroundColor: ink] }
        if let large = UIFont(name: name(.semibold), size: 34) { bar.largeTitleTextAttributes = [.font: large, .foregroundColor: ink] }
    }
}

extension Font {
    static func arc(_ style: TextStyle, _ weight: ArcFont.Weight = .regular) -> Font {
        .custom(ArcFont.name(weight), size: ArcFont.size(style), relativeTo: style)
    }
    /// Big names and numerals: number, timer, keys.
    static func arcBig(_ size: CGFloat, _ weight: ArcFont.Weight = .light) -> Font {
        .custom(ArcFont.name(weight), size: size, relativeTo: .largeTitle)
    }
    /// For the fixed-height parts of the glass (tabs, key letters).
    static func arcFixed(_ size: CGFloat, _ weight: ArcFont.Weight = .medium) -> Font { .custom(ArcFont.name(weight), fixedSize: size) }
}

// MARK: - Touch

@MainActor enum Haptic {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    static func key() { light.impactOccurred(intensity: 0.7); light.prepare() }
    static func tap() { light.impactOccurred() }
    static func answer() { rigid.impactOccurred() }
    static func end() { medium.impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

/// Pressed = a little smaller and lighter, at once; it settles when the finger leaves.
struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(configuration.isPressed ? nil : .easeOut(duration: 0.18), value: configuration.isPressed)
    }
}

/// List rows: the row darkens a little, nothing moves.
struct RowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.5 : 1) }
}

// MARK: - Small parts

/// Section title in a form.
struct FormHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(L(title)).font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage).textCase(nil)
    }
}

/// The title of a page. It is part of the page and scrolls away with it.
struct PageTitle<Buttons: View>: View {
    let title: String
    @ViewBuilder let buttons: Buttons
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(L(title)).font(.arc(.largeTitle, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                .lineLimit(1).minimumScaleFactor(0.6).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            buttons
        }
        .padding(.top, 14).padding(.bottom, 6)
    }
}

/// A plain icon, no circle around it. The touch area is 44 pt.
struct IconButton: View {
    let icon: String
    let label: String
    var surface = ArcSurface.page
    var size: CGFloat = 20
    let action: () -> Void
    var body: some View {
        Button(action: action) { IconFace(icon: icon, surface: surface, size: size) }
            .buttonStyle(PressStyle()).accessibilityLabel(L(label))
    }
}

/// The same look for the label of a menu.
struct IconFace: View {
    let icon: String
    var surface = ArcSurface.page
    var size: CGFloat = 20
    var body: some View {
        Image(systemName: icon).font(.system(size: size, weight: .medium)).foregroundStyle(surface.text)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// The main button of a page: a piece of the black glass.
struct GlassButtonLabel: View {
    let title: String
    var icon: String?
    var green = false
    var body: some View {
        HStack(spacing: 10) {
            if let icon { Image(systemName: icon).font(.system(size: 17, weight: .semibold)) }
            Text(title).font(.arc(.headline, .semibold)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(green ? ArcRingPalette.textOnGreen : ArcRingPalette.textOnGlass)
        .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 54)
        .background(green ? AnyShapeStyle(ArcRingPalette.greenFill) : AnyShapeStyle(ArcRingPalette.glass),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// Photo, or initials on a black or silver tile. The shade comes from the name, so each person keeps the same one.
struct PersonTile: View {
    let name: String
    var number = ""
    var size: CGFloat = 46
    @ObservedObject private var photos = ContactPhotos.shared

    private static let tiles: [(top: Color, bottom: Color, ink: Color)] = [
        (Color(white: 0.20), Color(white: 0.07), ArcRingPalette.textOnGlass),
        (Color(white: 0.92), Color(white: 0.80), ArcRingPalette.textOnSilver),
        (Color(white: 0.30), Color(white: 0.17), ArcRingPalette.textOnGlass),
        (Color(white: 0.86), Color(white: 0.74), ArcRingPalette.textOnSilver),
    ]

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap { $0.first }.filter { $0.isLetter }
            .map { String($0).uppercased() }.joined(separator: "\u{200C}")          // keeps two Persian letters apart
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
        let tile = Self.tiles[name.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % Self.tiles.count }]
        Group {
            if !number.isEmpty, let photo = photos.photo(number) {
                Image(uiImage: photo).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [tile.top, tile.bottom], startPoint: .top, endPoint: .bottom)
                    if initials.isEmpty {
                        Image(systemName: "person.fill").font(.system(size: size * 0.4)).foregroundStyle(tile.ink)
                    } else {
                        Text(initials).font(.arcFixed(size * 0.36, .medium)).foregroundStyle(tile.ink).lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
            }
        }
        .frame(width: size, height: size).clipShape(shape)
        .overlay(shape.strokeBorder(Color(white: 0.5).opacity(0.35), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

@MainActor enum ArcFormat {
    private static func style(date: Date.FormatStyle.DateStyle?, time: Date.FormatStyle.TimeStyle?) -> Date.FormatStyle {
        let locale = ArcLanguage.shared.locale
        return Date.FormatStyle(date: date, time: time, locale: locale, calendar: locale.calendar)
    }
    static func time(_ date: Date) -> String { date.formatted(style(date: .omitted, time: .shortened)) }
    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return L("Today") }
        if calendar.isDateInYesterday(date) { return L("Yesterday") }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7, days >= 0 {
            return date.formatted(style(date: nil, time: nil).weekday(.wide))
        }
        return date.formatted(style(date: .abbreviated, time: .omitted))
    }
    /// Time today, "Yesterday", the weekday within a week, otherwise the date.
    static func when(_ date: Date) -> String { Calendar.current.isDateInToday(date) ? time(date) : day(date) }
    static func moment(_ date: Date) -> String { day(date) + " " + time(date) }
    /// Always left to right with 0-9, like a clock.
    static func duration(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
    static func count(_ number: Int) -> String { ArcLanguage.digits(String(number)) }
}

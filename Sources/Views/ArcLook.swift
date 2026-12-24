import SwiftUI
import UIKit

// The looks. Each one is a page, a glass, a line and a bubble that were chosen together. The contrast of every pair is
// checked by work/look-check.py: text 4.5, big parts 3. Red and green keep their meaning in all of them.

struct ArcLook: Identifiable, Equatable {
    let id: String
    let name: String
    let words: String
    let dark: Bool
    // on the page
    let page: [UInt32]          // top, bottom
    let ink: UInt32
    let second: UInt32
    let red: UInt32
    let green: UInt32
    let bubble: UInt32
    let accent: UInt32
    // the glass
    let glass: [UInt32]         // top, bottom
    let glassSecond: UInt32
    let raised: UInt32
    let line: UInt32
    // H's own texts
    let mine: [UInt32]

    static let all: [ArcLook] = [
        ArcLook(id: "porcelain", name: "Porcelain", words: "White page, black glass", dark: false,
                page: [0xFFFFFF, 0xF6F6F6], ink: 0x0F0F0F, second: 0x5C5C5C, red: 0xD3141F, green: 0x0A6B33, bubble: 0xE8E8E8, accent: 0x0F0F0F,
                glass: [0x212121, 0x0E0E0E], glassSecond: 0xB8B8B8, raised: 0x333333, line: 0xDBDBDB, mine: [0x212121, 0x0E0E0E]),
        ArcLook(id: "midnight", name: "Midnight", words: "Deep black, bright silver", dark: true,
                page: [0x000000, 0x070708], ink: 0xF5F5F7, second: 0xA6A6AB, red: 0xFF6B6B, green: 0x33CC6B, bubble: 0x232326, accent: 0xE4E4EA,
                glass: [0x2A2A2D, 0x161618], glassSecond: 0xBDBDC2, raised: 0x3A3A3E, line: 0xF2F2F7, mine: [0xE9E9EE, 0xC4C4CC]),
        ArcLook(id: "racing", name: "Racing Red", words: "Black, silver and red", dark: true,
                page: [0x0B0607, 0x050304], ink: 0xF7F3F3, second: 0xB3A6A7, red: 0xFF6B6B, green: 0x33CC6B, bubble: 0x2A2023, accent: 0xF0414B,
                glass: [0x2C1E21, 0x170F11], glassSecond: 0xC4B6B8, raised: 0x43303A, line: 0xF0414B, mine: [0xD3141F, 0x9E0D16]),
        ArcLook(id: "silver", name: "Brushed Silver", words: "Cool metal, black glass", dark: false,
                page: [0xE3E6EA, 0xCFD4DA], ink: 0x0D1013, second: 0x434A52, red: 0xA80D17, green: 0x07502A, bubble: 0xF6F8FA, accent: 0x1C232A,
                glass: [0x20252B, 0x0D1013], glassSecond: 0xB4BCC5, raised: 0x343B43, line: 0xE6EBF0, mine: [0x20252B, 0x0D1013]),
        ArcLook(id: "ocean", name: "Deep Sea", words: "Cool white, midnight blue", dark: false,
                page: [0xF8FBFF, 0xE9F0F8], ink: 0x071426, second: 0x465A73, red: 0xC4121C, green: 0x0A6035, bubble: 0xDCE7F3, accent: 0x0B4A8F,
                glass: [0x0F2F57, 0x071830], glassSecond: 0xAFC4DC, raised: 0x1F4674, line: 0x9CCBFF, mine: [0x0F4C94, 0x0A3164]),
        ArcLook(id: "plum", name: "Black Cherry", words: "Warm white, dark cherry", dark: false,
                page: [0xFFFBFB, 0xF6EDEE], ink: 0x1E0A10, second: 0x6B4E56, red: 0xC4121C, green: 0x0A6035, bubble: 0xF0DFE2, accent: 0x7A1230,
                glass: [0x47101F, 0x23070F], glassSecond: 0xD9B9C1, raised: 0x632336, line: 0xF3C9D2, mine: [0x7A1230, 0x500A1E]),
        ArcLook(id: "champagne", name: "Champagne", words: "Ivory, espresso, soft gold", dark: false,
                page: [0xFDFAF3, 0xF3ECDD], ink: 0x1C140B, second: 0x655845, red: 0xB8111B, green: 0x0A5A30, bubble: 0xEBE1CC, accent: 0x7D5A1C,
                glass: [0x33261A, 0x18110A], glassSecond: 0xD0BFA6, raised: 0x4C3B2A, line: 0xE6C88C, mine: [0x33261A, 0x18110A]),
        ArcLook(id: "emerald", name: "Emerald Night", words: "Black green, bright mint", dark: true,
                page: [0x040A08, 0x020504], ink: 0xF1F7F4, second: 0xA3B3AC, red: 0xFF6B6B, green: 0x33CC6B, bubble: 0x18241F, accent: 0x5FD3A6,
                glass: [0x15302A, 0x0A1A16], glassSecond: 0xB0C6BE, raised: 0x24473F, line: 0x7FE3BD, mine: [0x0B6B4E, 0x074A36]),
        ArcLook(id: "titanium", name: "Titanium", words: "Warm graphite, brushed metal", dark: true,
                page: [0x17161A, 0x0F0E11], ink: 0xF4F2EF, second: 0xB3AFA9, red: 0xFF7B7B, green: 0x3BD175, bubble: 0x2C2A2F, accent: 0xD8CFC2,
                glass: [0x35323A, 0x211F24], glassSecond: 0xC9C4BD, raised: 0x47434D, line: 0xE3DACD, mine: [0x6B6259, 0x4E4740]),
        ArcLook(id: "violet", name: "Royal Violet", words: "Soft white, deep violet", dark: false,
                page: [0xFCFBFF, 0xF0EDF8], ink: 0x140C26, second: 0x5B5172, red: 0xC4121C, green: 0x0A6035, bubble: 0xE4DEF2, accent: 0x4B2A8C,
                glass: [0x2C1A55, 0x150B2C], glassSecond: 0xC2B7DC, raised: 0x432C78, line: 0xCDBBFF, mine: [0x4B2A8C, 0x301861]),
    ]

    static let key = "arcRingLook"
    /// Changed only on the main thread, by ArcLooks.
    nonisolated(unsafe) fileprivate(set) static var now: ArcLook = find(UserDefaults.standard.string(forKey: key))
    static func find(_ id: String?) -> ArcLook { all.first { $0.id == id } ?? all[0] }

    var scheme: ColorScheme { dark ? .dark : .light }
    func gradient(_ colors: [UInt32]) -> LinearGradient { LinearGradient(colors: colors.map { Color(hex: $0) }, startPoint: .top, endPoint: .bottom) }
    /// Ink for H's own bubbles: dark on Midnight's silver.
    var mineInk: Color { Color(hex: id == "midnight" ? 0x0B0B0C : 0xFFFFFF) }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, opacity: 1)
    }
}

/// The chosen look, the colourful people and the icon.
@MainActor
final class ArcLooks: ObservableObject {
    static let shared = ArcLooks()
    @Published private(set) var look = ArcLook.now
    @Published var colorfulPeople = (UserDefaults.standard.object(forKey: "arcRingColorfulPeople") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(colorfulPeople, forKey: "arcRingColorfulPeople") }
    }

    /// Set while a new look rebuilds the pages.
    var cameFromLooks = false

    /// On: the last light look by day, the last dark one at night, as the iPhone itself changes.
    @Published var follows = UserDefaults.standard.bool(forKey: "arcRingFollowPhone") { didSet { UserDefaults.standard.set(follows, forKey: "arcRingFollowPhone"); if follows { remember(look) } } }
    private func remember(_ look: ArcLook) { UserDefaults.standard.set(look.id, forKey: look.dark ? "arcRingNightLook" : "arcRingDayLook") }
    func followPhone() {
        // The screen tells what the iPhone wants; ArcRing's own windows only know the look.
        guard follows, case let night = UIScreen.main.traitCollection.userInterfaceStyle == .dark, night != look.dark else { return }
        use(ArcLook.find(UserDefaults.standard.string(forKey: night ? "arcRingNightLook" : "arcRingDayLook") ?? (night ? "midnight" : "porcelain")))
        cameFromLooks = false
    }

    func use(_ new: ArcLook) {
        remember(new)
        guard new != look else { return }
        UserDefaults.standard.set(new.id, forKey: ArcLook.key)
        ArcLook.now = new
        cameFromLooks = true
        look = new
        ArcFont.dressNavigationBars()
        dressWindow()
    }
    /// Sheets and alerts take light or dark from the window, not from the iPhone.
    func dressWindow() { AppSheets.pages?.overrideUserInterfaceStyle = look.dark ? .dark : .light }

    enum Icon: String, CaseIterable, Identifiable {
        case white = "", black = "AppIconBlack", red = "AppIconRed", gold = "AppIconGold"
        var id: String { rawValue }
        var title: String { switch self { case .white: "White"; case .black: "Black"; case .red: "Red"; case .gold: "Gold" } }
        var preview: String { switch self { case .white: "IconWhite"; case .black: "IconBlack"; case .red: "IconRed"; case .gold: "IconGold" } }
    }
    var icon: Icon { Icon(rawValue: UIApplication.shared.alternateIconName ?? "") ?? .white }
    /// Returns why it did not work, or nil.
    func use(_ icon: Icon) async -> String? {
        guard UIApplication.shared.supportsAlternateIcons else { return "This iPhone can't change the icon." }
        do { try await UIApplication.shared.setAlternateIconName(icon.rawValue.isEmpty ? nil : icon.rawValue) } catch { return "The icon could not be changed." }
        objectWillChange.send()
        return nil
    }
}

// MARK: - The page to choose on

struct LooksPage: View {
    @ObservedObject private var looks = ArcLooks.shared
    @State private var shown = ArcLook.now.id
    @State private var icon = ArcLooks.shared.icon
    @State private var problem: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                TabView(selection: $shown) {
                    ForEach(ArcLook.all) { look in LookCard(look: look).padding(.horizontal, 24).tag(look.id) }
                }
                .tabViewStyle(.page(indexDisplayMode: .never)).frame(height: 440)
                swatches.padding(.top, 14)
                let look = ArcLook.find(shown)
                Button { Haptic.success(); looks.use(look) } label: {
                    GlassButtonLabel(title: L(look == looks.look ? "This is your look" : "Use this look"))
                }
                .buttonStyle(PressStyle()).disabled(look == looks.look).opacity(look == looks.look ? 0.55 : 1).padding(.horizontal, 24).padding(.top, 18)

                Toggle(L("Colorful people"), isOn: $looks.colorfulPeople).tint(ArcRingPalette.greenOnPage)
                    .font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).padding(.horizontal, 24).padding(.top, 30)

                Toggle(L("Change with the iPhone's day and night"), isOn: $looks.follows).tint(ArcRingPalette.greenOnPage)
                    .font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).padding(.horizontal, 24).padding(.top, 18)
                Text(L("Uses the light look and the dark look you chose last. It changes when you open ArcRing.")).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.horizontal, 24).padding(.top, 6)

                Text(L("App icon")).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).padding(.horizontal, 24).padding(.top, 32)
                HStack(spacing: 14) { ForEach(ArcLooks.Icon.allCases) { choice in iconButton(choice) } }.padding(.horizontal, 24).padding(.top, 14)
                if let problem { Text(L(problem)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.redOnPage).padding(24) }
            }.padding(.vertical, 16)
        }
        .background(ArcBackground()).navigationTitle(L("Look")).navigationBarTitleDisplayMode(.inline)
    }

    private var swatches: some View {
        ScrollViewReader { reader in ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(ArcLook.all) { look in
                    Button { withAnimation(.easeOut(duration: 0.25)) { shown = look.id } } label: {
                        HStack(spacing: 0) {
                            look.gradient(look.page)
                            look.gradient(look.glass)
                            Color(hex: look.line)
                        }
                        .frame(width: 54, height: 40).clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(shown == look.id ? ArcRingPalette.textOnPage : ArcRingPalette.hairlineOnPage, lineWidth: shown == look.id ? 2 : 0.7))
                        .frame(height: 48).contentShape(Rectangle())
                    }.buttonStyle(PressStyle()).accessibilityLabel(L(look.name)).accessibilityAddTraits(shown == look.id ? .isSelected : []).id(look.id)
                }
            }.padding(.horizontal, 24)
        }
        .onChange(of: shown, initial: true) { _, id in withAnimation(.easeOut(duration: 0.25)) { reader.scrollTo(id, anchor: .center) } } }
    }

    private func iconButton(_ choice: ArcLooks.Icon) -> some View {
        Button {
            Task { problem = await looks.use(choice); icon = looks.icon }
        } label: {
            VStack(spacing: 7) {
                Image(choice.preview).resizable().scaledToFit().frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(icon == choice ? ArcRingPalette.textOnPage : ArcRingPalette.hairlineOnPage, lineWidth: icon == choice ? 2 : 0.7))
                Text(L(choice.title)).font(.arc(.caption, icon == choice ? .semibold : .regular)).foregroundStyle(ArcRingPalette.textOnPage)
            }.frame(maxWidth: .infinity)
        }.buttonStyle(PressStyle()).accessibilityAddTraits(icon == choice ? .isSelected : [])
    }
}

/// A small conversation and a small keypad, drawn in that look.
private struct LookCard: View {
    let look: ArcLook
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L(look.name)).font(.arcBig(32, .semibold)).foregroundStyle(Color(hex: look.ink)).lineLimit(1).minimumScaleFactor(0.6)
                Text(L(look.words)).font(.arc(.subheadline)).foregroundStyle(Color(hex: look.second)).lineLimit(1).minimumScaleFactor(0.7)
            }.padding(.horizontal, 20).padding(.top, 20)
            Spacer(minLength: 6)
            VStack(spacing: 7) {
                HStack { bubble(L("Are you coming tonight?"), fill: AnyShapeStyle(Color(hex: look.bubble)), ink: Color(hex: look.ink)); Spacer(minLength: 40) }
                HStack { Spacer(minLength: 40); bubble(L("On my way."), fill: AnyShapeStyle(look.gradient(look.mine)), ink: look.mineInk) }
            }.padding(.horizontal, 18)
            Spacer(minLength: 6)
            VStack(spacing: 0) {
                Capsule().fill(Color(hex: look.line)).frame(height: 2).padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 8)
                ForEach(["123", "456"], id: \.self) { keys in
                    HStack(spacing: 0) { ForEach(Array(keys), id: \.self) { Text(String($0)).font(.arcFixed(27, .regular)).foregroundStyle(ArcRingPalette.textOnGlass).frame(maxWidth: .infinity) } }
                        .frame(height: 50)
                }
                .environment(\.layoutDirection, .leftToRight)
                HStack(spacing: 8) {
                    Image(systemName: "phone.fill").foregroundStyle(ArcRingPalette.textOnGreen).frame(maxWidth: .infinity).frame(height: 46)
                        .background(ArcRingPalette.greenFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Image(systemName: "phone.down.fill").foregroundStyle(ArcRingPalette.textOnRed).frame(width: 76, height: 46)
                        .background(ArcRingPalette.redFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }.padding(14)
            }
            .background(look.gradient(look.glass), in: UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24, style: .continuous))
        }
        .background(look.gradient(look.page))
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(Color.gray.opacity(0.4), lineWidth: 0.7))
        .accessibilityElement(children: .ignore).accessibilityLabel(L(look.name) + ". " + L(look.words))
    }

    private func bubble(_ text: String, fill: AnyShapeStyle, ink: Color) -> some View {
        Text(text).font(.arc(.subheadline)).foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 14).padding(.vertical, 9)
            .background(fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

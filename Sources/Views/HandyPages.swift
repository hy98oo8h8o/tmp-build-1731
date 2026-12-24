import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

// The handy pages of 0.12 and the page "Today" that leads to all of them.

/// Every handy page, once: Settings, Today and the Home Screen icon all use this list.
enum HandyPage: String, CaseIterable, Identifiable {
    case emergency = "Emergency numbers", callBack = "Calls to return", speedDial = "Speed dial", numbers = "Calls and texts in numbers", money = "Money texts",
         codes = "Latest codes", links = "Links in texts", later = "Texts to send later", saved = "Saved texts", reminders = "Reminders", blocked = "Blocked numbers", export = "Save as a file"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .emergency: "light.beacon.max"
        case .callBack: "phone.arrow.up.right"
        case .speedDial: "hare"
        case .numbers: "chart.bar"
        case .money: "creditcard"
        case .codes: "number"
        case .links: "link"
        case .later: "clock.arrow.circlepath"
        case .saved: "bookmark"
        case .reminders: "alarm"
        case .blocked: "hand.raised"
        case .export: "square.and.arrow.up"
        }
    }
    @MainActor @ViewBuilder func page(_ bridge: BluetoothBridgeService) -> some View {
        switch self {
        case .emergency: EmergencyPage(bridge: bridge)
        case .callBack: CallBackPage(bridge: bridge)
        case .speedDial: SpeedDialPage(bridge: bridge)
        case .numbers: InsightsPage(bridge: bridge, sim: bridge.sim)
        case .money: MoneyPage(bridge: bridge)
        case .codes: LatestCodesPage(bridge: bridge)
        case .links: LinksPage(bridge: bridge)
        case .later: LaterPage(bridge: bridge)
        case .saved: SavedTextsPage(bridge: bridge)
        case .reminders: RemindersPage()
        case .blocked: BlockedPage(bridge: bridge)
        case .export: ExportPage(bridge: bridge)
        }
    }
}

/// A page on its own, with a way to close it.
struct HandySheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @ViewBuilder let content: Content
    var body: some View {
        NavigationStack {
            content.toolbar { ToolbarItem(placement: .cancellationAction) { Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel(L("Done")) } }
        }.tint(ArcRingPalette.accent).preferredColorScheme(ArcLook.now.scheme).arcSurroundings()
    }
}

// MARK: - Movement

/// A page or a row comes in once: a little up, and visible. Nothing moves with Reduce Motion.
struct Arrive: ViewModifier {
    var delay = 0.0
    var distance: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var here = false
    func body(content: Content) -> some View {
        content.opacity(here || reduceMotion ? 1 : 0).offset(y: here || reduceMotion ? 0 : distance)
            .onAppear { withAnimation(.easeOut(duration: 0.28).delay(delay)) { here = true } }
    }
}

/// A new bubble grows out of the side it belongs to.
struct Pops: ViewModifier {
    let from: UnitPoint
    var on = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var here = false
    func body(content: Content) -> some View {
        let done = here || !on || reduceMotion
        content.scaleEffect(done ? 1 : 0.7, anchor: from).opacity(done ? 1 : 0).onAppear { withAnimation(GlassState.motion) { here = true } }
    }
}

extension View {
    func arrives(_ place: Int = 0) -> some View { modifier(Arrive(delay: min(0.3, Double(place) * 0.035))) }
    /// Digits roll instead of jumping.
    func rolls<Value: Equatable>(_ value: Value) -> some View { contentTransition(.numericText()).animation(.easeOut(duration: 0.22), value: value) }
}

/// Bars that grow out of the line. Every bar says its number.
struct BarRow: View {
    struct Bar: Identifiable { let id: Int; let label: String; let value: Int; var red = 0; var spoken = "" }
    let bars: [Bar]
    var height: CGFloat = 110
    var showValues = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var up = false
    var body: some View {
        let most = CGFloat(max(1, bars.map(\.value).max() ?? 1))
        HStack(alignment: .bottom, spacing: bars.count > 12 ? 3 : 9) {
            ForEach(bars) { bar in
                VStack(spacing: 5) {
                    if showValues { Text(bar.value == 0 ? " " : ArcFormat.count(bar.value)).font(.arcFixed(11, .medium)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1).fixedSize() }
                    VStack(spacing: 1) {
                        if bar.red > 0 { Rectangle().fill(ArcRingPalette.redOnPage).frame(height: height * CGFloat(bar.red) / most) }
                        Rectangle().fill(ArcRingPalette.accent).frame(height: max(bar.value == 0 ? 2 : 0, height * CGFloat(bar.value - bar.red) / most)).opacity(bar.value == 0 ? 0.25 : 1)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .scaleEffect(x: 1, y: up || reduceMotion ? 1 : 0.02, anchor: .bottom)
                    .animation(GlassState.motion.delay(Double(bar.id) * 0.03), value: up)
                    Text(bar.label).font(.arcFixed(11)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1).fixedSize()
                }.frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore).accessibilityLabel((bar.spoken.isEmpty ? bar.label : bar.spoken) + ": " + ArcFormat.count(bar.value))
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { up = true }
    }
}

// MARK: - Where a number is from

extension NumberPlace {
    @MainActor var text: String {
        switch self {
        case .landline(let province): L("Landline") + " · " + L(province)
        case .mobile(let network): network.map { L("Mobile") + " · " + L($0) } ?? L("Mobile")
        case .abroad(let code): ArcLanguage.shared.locale.localizedString(forRegionCode: code) ?? code
        }
    }
    /// Only for people who are not in the contacts: for the others the name says enough.
    @MainActor static func line(_ number: String, _ bridge: BluetoothBridgeService) -> String? {
        if let service = ServiceNumber.find(number) { return L(service.note) }
        return bridge.displayName(number) == nil ? find(number)?.text : nil
    }
}

// MARK: - Emergency

struct EmergencyPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var asking: ServiceNumber?
    @State private var problem: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(ServiceNumber.emergency.enumerated()), id: \.element.id) { place, item in
                    Button { Haptic.tap(); asking = item } label: { big(item) }.buttonStyle(PressStyle()).arrives(place)
                }
                Text(L("You are asked first, so a wrong tap calls nobody. No SIM phone nearby? Choose “With this iPhone”."))
                    .font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 4)
                list("At home and in the street", ServiceNumber.home)
                list("Information", ServiceNumber.information)
                Text(L("Numbers for Iran, checked in December 2026.")).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 14)
            }.padding(.horizontal, 22).padding(.vertical, 14)
        }
        .background(ArcBackground()).navigationTitle(L("Emergency numbers")).navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(asking.map { L("Call %@?", ltr($0.number) + " " + L($0.name)) } ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible, presenting: asking) { item in
            Button(L("With the SIM phone")) { problem = bridge.placeCall(item.number, confirmed: true) }
            Button(L("With this iPhone")) { if let url = URL(string: "tel:" + item.number) { openURL(url) } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { item in Text(L(item.note)) }
        .problemAlert($problem, bridge: bridge)
    }

    private func big(_ item: ServiceNumber) -> some View {
        HStack(spacing: 16) {
            Image(systemName: item.icon).font(.system(size: 22, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnRed)
                .frame(width: 50, height: 50).background(ArcRingPalette.redFill, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(L(item.name)).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(1).minimumScaleFactor(0.7)
                Text(L(item.note)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnGlass).lineLimit(2).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 6)
            Text(item.number).font(.arcFixed(33, .medium)).foregroundStyle(ArcRingPalette.textOnGlass).environment(\.layoutDirection, .leftToRight)
        }
        .padding(.horizontal, 16).padding(.vertical, 13).background(ArcRingPalette.glass, in: RoundedRectangle(cornerRadius: 22, style: .continuous)).contentShape(Rectangle())
        .accessibilityElement(children: .ignore).accessibilityLabel(L(item.name) + ", " + item.number).accessibilityAddTraits(.isButton)
    }

    @ViewBuilder private func list(_ title: String, _ items: [ServiceNumber]) -> some View {
        Text(L(title)).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).padding(.top, 20).accessibilityAddTraits(.isHeader)
        VStack(spacing: 0) {
            ForEach(items) { item in
                Button { Haptic.tap(); asking = item } label: {
                    HStack(spacing: 14) {
                        Image(systemName: item.icon).font(.system(size: 18, weight: .medium)).foregroundStyle(ArcRingPalette.textOnPage).frame(width: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L(item.name)).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
                            Text(L(item.note)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 6)
                        Text(ltr(item.number)).font(.arc(.title2, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
                    }.padding(.vertical, 10).contentShape(Rectangle())
                    .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.hairlineOnPage).frame(height: 0.7) }
                    .accessibilityElement(children: .ignore).accessibilityLabel(L(item.name) + ", " + item.number).accessibilityAddTraits(.isButton)
                }.buttonStyle(RowStyle())
            }
        }
    }
}

// MARK: - Calls to return

struct CallBackPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var extras = ArcExtras.shared
    @State private var problem: String?
    @State private var texting: PhoneEntry?

    var body: some View {
        let list = extras.callsToReturn(bridge.recentCalls)
        List {
            if list.isEmpty { EmptyNote(title: L("Nobody is waiting"), text: L("People whose call you missed and have not spoken to since appear here.")).arcRow(line: false) }
            ForEach(list) { item in
                let name = bridge.shownName(item.number, fallback: item.name)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        PersonTile(name: name, number: item.number, size: 50)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).font(.arc(.headline, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                            Text(item.times == 1 ? ArcFormat.moment(item.last) : L("%@ times", ArcFormat.count(item.times)) + " · " + ArcFormat.moment(item.last))
                                .font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.redOnPage).lineLimit(1)
                            if let place = NumberPlace.line(item.number, bridge) { Text(place).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1) }
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 8) {
                        action("Call", icon: "phone.fill", green: true) { problem = bridge.placeCall(item.number) }
                        action("Text", icon: "text.bubble") { texting = PhoneEntry(name: name, number: item.number) }
                        action("Done", icon: "checkmark") { withAnimation(.easeOut(duration: 0.25)) { extras.settle(item) }; Haptic.success() }
                    }
                }.padding(.vertical, 14).arcRow()
            }
        }
        .arcList().navigationTitle(L("Calls to return")).navigationBarTitleDisplayMode(.inline)
        .problemAlert($problem, bridge: bridge)
        .sheet(item: $texting) { person in ConversationView(bridge: bridge, sim: bridge.sim, session: CallSession.shared, number: person.number).preferredColorScheme(ArcLook.now.scheme).arcSurroundings() }
    }

    private func action(_ title: String, icon: String, green: Bool = false, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                Text(L(title)).font(.arc(.subheadline, .semibold)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(green ? ArcRingPalette.textOnGreen : ArcRingPalette.textOnPage).frame(maxWidth: .infinity, minHeight: 44)
            .background(green ? ArcRingPalette.greenFill : ArcRingPalette.bubbleOnPage, in: RoundedRectangle(cornerRadius: 14, style: .continuous)).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

// MARK: - Money

struct MoneyPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var found: [Entry] = []
    @State private var loaded = false
    @State private var month = Period.month
    struct Entry: Identifiable, Sendable { let id: String; let message: RelayMessage; let money: MoneyText }
    enum Period: String, CaseIterable { case week = "7 days", month = "30 days", all = "Everything" }

    var body: some View {
        let since: Date = month == .all ? .distantPast : Date().addingTimeInterval(month == .week ? -7 * 86_400 : -30 * 86_400)
        let list = found.filter { $0.message.receivedAt >= since }
        // Different units are never added together: the one most texts use is counted.
        let units = Dictionary(grouping: list, by: \.money.unit)
        let unit = units.max { ($0.value.count, $0.key.rawValue) < ($1.value.count, $1.key.rawValue) }?.key ?? .none
        let counted = units[unit] ?? []
        List {
            FilterStrip(items: Period.allCases, title: \.rawValue, chosen: $month).arcRow()
            if loaded, list.isEmpty {
                EmptyNote(title: L("No texts about money"), text: L("Texts from your bank with a clear amount appear here.")).arcRow(line: false)
            } else if !counted.isEmpty {
                HStack(alignment: .top, spacing: 20) {
                    sum("In", counted.filter { !$0.money.out }.reduce(0) { $0 + $1.money.amount }, unit, ArcRingPalette.greenOnPage)
                    sum("Out", counted.filter(\.money.out).reduce(0) { $0 + $1.money.amount }, unit, ArcRingPalette.textOnPage)
                }.padding(.vertical, 18).arcRow()
                if counted.count < list.count {
                    Text(L("%@ texts in another unit are not in these totals.", ArcFormat.count(list.count - counted.count))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.vertical, 8).arcRow(line: false)
                }
            }
            ForEach(list) { entry in
                NavigationLink { TextPage(bridge: bridge, message: entry.message) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(bridge.shownName(entry.message.sender)).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                            Text(ArcFormat.moment(entry.message.receivedAt)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                            if let left = entry.money.balance { Text(L("Balance %@", ltr(MoneyText.grouped(left)))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
                        }
                        Spacer(minLength: 6)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(ltr((entry.money.out ? "−" : "+") + MoneyText.grouped(entry.money.amount))).font(.arc(.headline, .semibold))
                                .foregroundStyle(entry.money.out ? ArcRingPalette.textOnPage : ArcRingPalette.greenOnPage).lineLimit(1).minimumScaleFactor(0.7)
                            if entry.money.unit != .none { Text(L(entry.money.unit.rawValue)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
                        }
                    }.padding(.vertical, 10)
                }.arcRow()
            }
            if !list.isEmpty {
                Text(L("Read from the texts on this iPhone. Texts that are not clear are left out, so your bank's own list is the right one."))
                    .font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.vertical, 12).arcRow(line: false)
            }
        }
        .arcList().navigationTitle(L("Money texts")).navigationBarTitleDisplayMode(.inline)
        .task(id: bridge.messages.count) {
            let all = bridge.messages
            found = await Task.detached(priority: .userInitiated) {
                all.prefix(5000).compactMap { message -> Entry? in
                    guard message.outgoing != true, let money = MoneyText.read(sender: message.sender, body: message.body) else { return nil }
                    return Entry(id: message.id, message: message, money: money)
                }
            }.value
            loaded = true
        }
    }

    private func sum(_ title: String, _ amount: Int, _ unit: MoneyText.Unit, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(title)).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            Text(ltr(MoneyText.grouped(amount))).font(.arcBig(29, .regular)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.45).rolls(amount)
            if unit != .none { Text(L(unit.rawValue)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}

/// One text on its own page.
struct TextPage: View {
    let bridge: BluetoothBridgeService
    let message: RelayMessage
    @ObservedObject private var extras = ArcExtras.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(message.outgoing == true ? L("You") : bridge.shownName(message.sender)).font(.arc(.title2, .semibold))
                Text(ArcFormat.moment(message.receivedAt)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                Text(message.body).font(.arc(.body)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                ShareLink(item: message.body) { GlassButtonLabel(title: L("Share"), icon: "square.and.arrow.up") }.buttonStyle(PressStyle()).padding(.top, 12)
            }.foregroundStyle(ArcRingPalette.textOnPage).padding(24)
        }
        .background(ArcBackground())
        .toolbar { Button { extras.toggleSaved(message) } label: { Image(systemName: extras.isSaved(message) ? "bookmark.fill" : "bookmark").contentTransition(.symbolEffect(.replace)) }.accessibilityLabel(L(extras.isSaved(message) ? "Remove from saved" : "Save")) }
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Links

struct LinksPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    /// nil = everybody.
    var key: String?
    @State private var found: [Found] = []
    @State private var loaded = false
    @State private var asking: Found?
    @Environment(\.openURL) private var openURL
    struct Found: Identifiable, Sendable { let id: String; let url: URL; let sender: String; let date: Date; let mine: Bool }

    var body: some View {
        List {
            if loaded, found.isEmpty { EmptyNote(title: L("No links"), text: L("Web addresses from your texts appear here.")).arcRow(line: false) }
            ForEach(found) { item in
                Button { asking = item } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(ltr(item.url.host() ?? item.url.absoluteString)).font(.arc(.headline, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(ArcFormat.when(item.date)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        }
                        Text(ltr(item.url.absoluteString)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1).truncationMode(.middle)
                        Text(item.mine ? L("You") : bridge.shownName(item.sender)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                    }.padding(.vertical, 10).contentShape(Rectangle())
                }.buttonStyle(RowStyle()).arcRow()
            }
        }
        .arcList().navigationTitle(L("Links in texts")).navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(asking.map { ltr($0.url.host() ?? "") } ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), titleVisibility: .visible, presenting: asking) { item in
            Button(L("Open")) { openURL(item.url) }
            Button(L("Copy")) { UIPasteboard.general.string = item.url.absoluteString; Haptic.success() }
            Button(L("Cancel"), role: .cancel) {}
        } message: { item in Text(ltr(item.url.absoluteString) + "\n\n" + L("Never type a password or card number on a page from a text you did not expect.")) }
        .task(id: bridge.messages.count) {
            let all = key.map { bridge.thread($0).reversed() } ?? bridge.messages
            found = await Task.detached(priority: .userInitiated) { Self.search(all) }.value
            loaded = true
        }
    }

    nonisolated private static func search(_ messages: [RelayMessage]) -> [Found] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var list: [Found] = []
        for message in messages where message.body.contains(".") {
            for (index, match) in detector.matches(in: message.body, range: NSRange(message.body.startIndex..., in: message.body)).enumerated() {
                guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
                list.append(Found(id: "\(message.id)/\(index)", url: url, sender: message.sender, date: message.receivedAt, mine: message.outgoing == true))
            }
            if list.count >= 300 { break }
        }
        return list
    }
}

// MARK: - Send later

struct LaterPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var later = SendLater.shared
    @State private var problem: String?
    var body: some View {
        let list = bridge.isSample ? [] : later.items.sorted { $0.due < $1.due }
        List {
            if list.isEmpty { EmptyNote(title: L("Nothing is waiting"), text: L("Write a text, hold the send button and choose a time.")).arcRow(line: false) }
            ForEach(list) { item in
                VStack(alignment: .leading, spacing: 5) {
                    Text(bridge.shownName(item.number)).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                    Text(item.text).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(3)
                    Text(item.missed ? L("Not sent at its time.") : ArcFormat.ahead(item.due)).font(.arc(.footnote, .semibold))
                        .foregroundStyle(item.missed ? ArcRingPalette.redOnPage : ArcRingPalette.textOnPage)
                    HStack(spacing: 20) {
                        Button(L("Send now")) { problem = later.sendNow(item) }.foregroundStyle(ArcRingPalette.accent)
                        Button(L("Delete")) { withAnimation { later.delete(item) } }.foregroundStyle(ArcRingPalette.redOnPage)
                    }.font(.arc(.subheadline, .semibold)).buttonStyle(.borderless).frame(minHeight: 40)
                }.padding(.vertical, 10).arcRow()
            }
            Picker(L("Time to take a text back"), selection: $later.undoSeconds) {
                Text(L("Off")).tag(0)
                ForEach([5, 10, 20], id: \.self) { Text(L("%@ seconds", ArcFormat.count($0))).tag($0) }
            }.font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).frame(minHeight: 54).arcRow()
            Text(L("ArcRing sends a text at its time if it is still running and the SIM phone is connected. It keeps trying for 15 minutes; after that it asks you."))
                .font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.vertical, 12).arcRow(line: false)
        }
        .arcList().navigationTitle(L("Texts to send later")).navigationBarTitleDisplayMode(.inline).problemAlert($problem, bridge: bridge)
    }
}

/// Any day and time.
struct TimeSheet: View {
    let choose: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date().addingTimeInterval(3600)
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            IconButton(icon: "xmark", label: "Cancel") { dismiss() }.padding(.leading, -12)
            Text(L("Send later")).font(.arc(.title, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
            DatePicker(L("Send later"), selection: $date, in: Date().addingTimeInterval(60)...).datePickerStyle(.graphical).labelsHidden().tint(ArcRingPalette.accent)
            Button { choose(date); dismiss() } label: { GlassButtonLabel(title: ArcFormat.ahead(date)) }.buttonStyle(PressStyle())
            Spacer(minLength: 0)
        }.padding(.horizontal, 24).padding(.vertical, 12).background(ArcBackground()).preferredColorScheme(ArcLook.now.scheme)
    }
}

/// A text of this conversation that still waits.
struct LaterBubble: View {
    let item: SendLater.Item
    let bridge: BluetoothBridgeService
    let problem: (String?) -> Void
    @ObservedObject private var later = SendLater.shared
    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack {
                Spacer(minLength: 56)
                Text(item.text).font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 15).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(ArcRingPalette.secondaryOnPage, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
            }
            Group {
                if item.missed { Text(L("Not sent at its time.")).foregroundStyle(ArcRingPalette.redOnPage) }
                else if item.undo {
                    TimelineView(.periodic(from: .now, by: 1)) { time in
                        let left = max(0, Int(item.due.timeIntervalSince(time.date).rounded(.up)))
                        Text(L("Goes out in %@ s", ArcFormat.count(left))).foregroundStyle(ArcRingPalette.secondaryOnPage).contentTransition(.numericText())
                    }
                } else { Text(ArcFormat.ahead(item.due)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
            }.font(.arc(.caption)).multilineTextAlignment(.trailing).padding(.top, 4)
            HStack(spacing: 4) {
                action(item.undo ? "Undo" : "Delete", ArcRingPalette.redOnPage) {
                    // Not in the sample, and not for words that have just gone out.
                    guard !bridge.isSample, later.items.contains(where: { $0.id == item.id }) else { return }
                    // "Undo" puts the words back into the text field.
                    if item.undo { bridge.drafts[item.number] = [item.text, bridge.drafts[item.number] ?? ""].filter { !$0.isEmpty }.joined(separator: "\n") }
                    later.delete(item); Haptic.tap()
                }
                action("Send now", ArcRingPalette.textOnPage) { problem(later.sendNow(item)) }
            }
        }.frame(maxWidth: .infinity, alignment: .trailing)
    }
    private func action(_ title: String, _ color: Color, run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(L(title)).font(.arc(.footnote, .semibold)).foregroundStyle(color).padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle()) }.buttonStyle(PressStyle())
    }
}

// MARK: - Blocked numbers

struct BlockedPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var new = ""
    var body: some View {
        List {
            HStack {
                TextField("", text: $new, prompt: Text(L("Block a number")).foregroundStyle(ArcRingPalette.secondaryOnPage)).keyboardType(.phonePad)
                    .font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).accessibilityLabel(L("Block a number"))
                if PhoneEntry.typedNumber(new) != nil {
                    Button(L("Block")) { if !bridge.isBlocked(new) { bridge.toggleBlocked(new) }; new = ""; Haptic.success() }.font(.arc(.body, .semibold)).foregroundStyle(ArcRingPalette.redOnPage).buttonStyle(.borderless)
                }
            }.frame(minHeight: 54).arcRow()
            let list = bridge.blockedList
            if list.isEmpty { EmptyNote(title: L("Nobody is blocked"), text: L("Calls and texts from a blocked number do not reach you in ArcRing. The SIM phone itself still gets them.")).arcRow(line: false) }
            ForEach(list, id: \.self) { number in
                HStack(spacing: 14) {
                    PersonTile(name: bridge.shownName(number), number: number, size: 42)
                    Text(bridge.shownName(number)).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                    Spacer(minLength: 6)
                    Button(L("Unblock")) { withAnimation { bridge.toggleBlocked(number) } }.font(.arc(.subheadline, .semibold)).foregroundStyle(ArcRingPalette.accent).buttonStyle(.borderless)
                }.padding(.vertical, 9).arcRow()
            }
        }.arcList().navigationTitle(L("Blocked numbers")).navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Save as a file

struct ExportPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var made: [String: URL] = [:]
    /// Files with private texts never stay behind, also not after a crash.
    static func sweep() {
        for file in ["ArcRing calls.csv", "ArcRing texts.txt", "ArcRing contacts.vcf"] { try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(file)) }
    }
    @State private var problem: String?
    var body: some View {
        List {
            row("Calls", note: "A table for Excel or Numbers", count: bridge.recentCalls.count, file: "ArcRing calls.csv") { callsTable() }
            row("Texts", note: "All conversations as text", count: bridge.messages.count, file: "ArcRing texts.txt") { allTexts() }
            row("Contacts", note: "A vCard that every phone can read", count: bridge.searchContacts("").count, file: "ArcRing contacts.vcf") { bridge.searchContacts("").map { QRPage.card($0) }.joined(separator: "\r\n") }
            if let problem { Text(problem).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.redOnPage).padding(.vertical, 10).arcRow(line: false) }
            Text(L("The file stays on this iPhone until you share it. It can hold private texts and codes.")).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.vertical, 14).arcRow(line: false)
        }
        .arcList().navigationTitle(L("Save as a file")).navigationBarTitleDisplayMode(.inline)
        .onAppear { if made.isEmpty { Self.sweep() } }
        .onDisappear { for url in made.values { try? FileManager.default.removeItem(at: url) }; made = [:] }
    }

    private func row(_ title: String, note: String, count: Int, file: String, text: @escaping () -> String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title)).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
                Text(ArcFormat.count(count) + " · " + L(note)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            }
            Spacer(minLength: 6)
            if let url = made[title] {
                ShareLink(item: url) { label("Share", dark: true) }.buttonStyle(.borderless)
            } else {
                Button {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(file)
                    do { try Data(((file.hasSuffix(".vcf") ? "" : "\u{FEFF}") + text()).utf8).write(to: url, options: [.atomic, .completeFileProtection]); withAnimation { made[title] = url }; Haptic.success() } catch { problem = error.localizedDescription }
                } label: { label("Make the file") }.buttonStyle(.borderless).disabled(count == 0).opacity(count == 0 ? 0.4 : 1)
            }
        }.padding(.vertical, 12).arcRow()
    }

    private func label(_ title: String, dark: Bool = false) -> some View {
        Text(L(title)).font(.arc(.subheadline, .semibold)).foregroundStyle(dark ? ArcRingPalette.textOnGlass : ArcRingPalette.textOnPage).padding(.horizontal, 14).frame(minHeight: 40)
            .background(dark ? AnyShapeStyle(ArcRingPalette.glass) : AnyShapeStyle(ArcRingPalette.bubbleOnPage), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func callsTable() -> String {
        func cell(_ text: String) -> String {
            let safe = text.first.map { "=+-@".contains($0) } == true ? "'" + text : text       // a name must never run as a formula
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let rows = bridge.recentCalls.map { call in
            [bridge.displayName(call.number) ?? call.name ?? "", call.number, L(call.isMissed ? "Missed" : call.outgoing ? "Outgoing" : "Incoming"), ArcFormat.stamp(call.date), String(call.seconds ?? 0)].map(cell).joined(separator: ",")
        }
        return ([["Name", "Number", "Kind", "Date", "Seconds"].map { cell(L($0)) }.joined(separator: ",")] + rows).joined(separator: "\r\n")
    }

    private func allTexts() -> String {
        bridge.conversations.map { one in
            let name = bridge.shownName(one.number)
            return "=== " + name + " ===\n" + bridge.thread(one.id).map { "[" + ArcFormat.stamp($0.receivedAt) + "] " + ($0.outgoing == true ? L("You") : name) + ": " + $0.body }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}

// MARK: - A person as a picture to scan

struct QRPage: View {
    let entry: PhoneEntry
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if let picture = Self.picture(Self.card(entry)) {
                    Image(uiImage: picture).interpolation(.none).resizable().scaledToFit().padding(20).background(.white, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Color.gray.opacity(0.35), lineWidth: 0.7)).frame(maxWidth: 300).arrives()
                        .accessibilityLabel(L("QR code with this contact"))
                }
                Text(entry.name).font(.arc(.title, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).multilineTextAlignment(.center)
                Text(ltr(PhoneNumbers.pretty(entry.number))).font(.arc(.title3)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                Text(L("Another phone's camera adds this contact by looking at it.")).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity).padding(28)
        }.background(ArcBackground()).navigationTitle(L("QR code")).navigationBarTitleDisplayMode(.inline)
    }

    static func card(_ entry: PhoneEntry) -> String {
        let name = entry.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        return "BEGIN:VCARD\r\nVERSION:3.0\r\nN:;" + name + ";;;\r\nFN:" + name + "\r\nTEL;TYPE=CELL:" + entry.dialableNumber + "\r\nEND:VCARD"
    }

    private static func picture(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8); filter.correctionLevel = "M"
        guard let made = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)), let image = CIContext().createCGImage(made, from: made.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

// MARK: - You and one person

struct PersonNumbersPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    let entry: PhoneEntry
    var body: some View {
        let key = PhoneNumbers.key(entry.number)
        let calls = bridge.recentCalls.filter { PhoneNumbers.key($0.number) == key }
        let totals = CallTotals(calls, since: nil)
        let texts = bridge.thread(PhoneEntry.threadKey(entry.number))
        let mine = texts.filter { $0.outgoing == true }.count
        let first = (calls.map(\.date) + texts.map(\.receivedAt)).min(), last = (calls.map(\.date) + texts.map(\.receivedAt)).max()
        List {
            VStack(alignment: .leading, spacing: 2) {
                Text(ltr(ArcFormat.duration(totals.seconds))).font(.arcBig(54)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1).minimumScaleFactor(0.5)
                Text(L("talking time")).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            }.padding(.vertical, 18).arcRow().arrives()
            DayBars(calls: calls, count: 14).padding(.vertical, 18).arcRow()
            line("Incoming", totals.incoming); line("Outgoing", totals.outgoing); line("Missed", totals.missed)
            words("Longest call", ltr(ArcFormat.duration(totals.longest)))
            line("Texts received", texts.count - mine); line("Texts sent", mine)
            if let first { words("First contact", ArcFormat.day(first)) }
            if let last { words("Last contact", ArcFormat.moment(last)) }
        }.arcList().navigationTitle(entry.name).navigationBarTitleDisplayMode(.inline)
    }
    private func line(_ title: String, _ number: Int) -> some View { words(title, ArcFormat.count(number)) }
    private func words(_ title: String, _ text: String) -> some View {
        HStack { Text(L(title)).foregroundStyle(ArcRingPalette.textOnPage); Spacer(); Text(text).foregroundStyle(ArcRingPalette.secondaryOnPage) }
            .font(.arc(.body)).padding(.vertical, 13).arcRow().accessibilityElement(children: .combine)
    }
}

/// Calls of the last days, red = missed.
struct DayBars: View {
    let calls: [RelayRecentCall]
    let count: Int
    var body: some View {
        let days = CallDays(calls, days: count)
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Calls in the last %@ days", ArcFormat.count(count))).font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            BarRow(bars: days.days.map { .init(id: $0.id, label: count > 7 ? ArcFormat.dayNumber($0.date) : ArcFormat.weekday($0.date), value: $0.calls, red: $0.missed, spoken: ArcFormat.day($0.date)) }).id(count)
        }
    }
}

/// When the phone is used most.
struct HourBars: View {
    let calls: [RelayRecentCall]
    let count: Int
    var body: some View {
        let days = CallDays(calls, days: count)
        VStack(alignment: .leading, spacing: 12) {
            Text(days.busiestHour.map { L("Busiest hour: %@ to %@", ArcFormat.count($0), ArcFormat.count(($0 + 1) % 24)) } ?? L("Busiest hour")).font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            BarRow(bars: days.hours.enumerated().map { .init(id: $0.offset, label: $0.offset % 6 == 0 ? ArcFormat.count($0.offset) : " ", value: $0.element, spoken: ArcFormat.count($0.offset)) }, height: 70, showValues: false).id(count)
        }.environment(\.layoutDirection, .leftToRight)
    }
}

// MARK: - Today

/// What needs H now, and the way to every handy page.
struct TodayPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    @ObservedObject private var extras = ArcExtras.shared
    @ObservedObject private var later = SendLater.shared
    @ObservedObject private var readState = ReadState.shared
    @State private var reminders = 0
    let openTexts: () -> Void

    var body: some View {
        let back = extras.callsToReturn(bridge.recentCalls).count
        let today = CallTotals(bridge.recentCalls, since: Calendar.current.startOfDay(for: Date()))
        let texts = bridge.messages.prefix { Calendar.current.isDateInToday($0.receivedAt) }.count
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(ArcFormat.long(Date())).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                Text(L(back + bridge.unreadTexts == 0 ? "All done for now" : "Waiting for you")).font(.arcBig(38, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(2).minimumScaleFactor(0.6).padding(.top, 2)
                VStack(spacing: 0) {
                    NavigationLink { CallBackPage(bridge: bridge) } label: { line("Calls to return", back, red: back > 0) }.buttonStyle(RowStyle())
                    Button(action: openTexts) { line("Unread texts", bridge.unreadTexts, red: bridge.unreadTexts > 0) }.buttonStyle(RowStyle())
                    NavigationLink { RemindersPage() } label: { line("Reminders", reminders) }.buttonStyle(RowStyle())
                    NavigationLink { LaterPage(bridge: bridge) } label: { line("Texts to send later", later.items.count) }.buttonStyle(RowStyle())
                }.padding(.top, 16).arrives(1)
                HStack(alignment: .top, spacing: 12) {
                    fact(ltr(ArcFormat.duration(today.seconds)), "talking time"); fact(ArcFormat.count(today.calls), "Calls"); fact(ArcFormat.count(texts), "Texts")
                }.padding(.vertical, 24).arrives(3)
                if let phone = sim.phone, let battery = phone.battery {
                    HStack(spacing: 12) {
                        Text(L("SIM phone")).foregroundStyle(ArcRingPalette.textOnPage)
                        Spacer()
                        GeometryReader { space in
                            ZStack(alignment: .leading) {
                                Capsule().fill(ArcRingPalette.bubbleOnPage)
                                Capsule().fill(battery <= 20 && !phone.charging ? ArcRingPalette.redOnPage : ArcRingPalette.greenOnPage).frame(width: max(8, space.size.width * CGFloat(min(100, battery)) / 100))
                            }
                        }.frame(width: 96, height: 9)
                        Text(ArcFormat.count(battery) + L("%")).foregroundStyle(ArcRingPalette.secondaryOnPage).monospacedDigit()
                    }.font(.arc(.subheadline)).padding(.bottom, 22).accessibilityElement(children: .combine).arrives(4)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(Array(HandyPage.allCases.enumerated()), id: \.element) { place, item in
                        NavigationLink { item.page(bridge) } label: { tile(item) }.buttonStyle(PressStyle()).arrives(place + 4)
                    }
                }
            }.padding(.horizontal, 22).padding(.vertical, 12)
        }
        .background(ArcBackground()).navigationTitle(L("Today")).navigationBarTitleDisplayMode(.inline)
        .task { reminders = await extras.reminders().count }
    }

    private func line(_ title: String, _ count: Int, red: Bool = false) -> some View {
        HStack {
            Text(L(title)).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
            Spacer()
            Text(ArcFormat.count(count)).font(.arc(.title2, .medium)).foregroundStyle(red ? ArcRingPalette.redOnPage : ArcRingPalette.secondaryOnPage).rolls(count)
            Image(systemName: "chevron.forward").font(.system(size: 12, weight: .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
        }.frame(minHeight: 54).contentShape(Rectangle()).overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.hairlineOnPage).frame(height: 0.7) }
        .accessibilityElement(children: .combine)
    }
    private func fact(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.arcBig(29, .regular)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1).minimumScaleFactor(0.5)
            Text(L(title)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
    private func tile(_ item: HandyPage) -> some View {
        let alarm = item == .emergency
        return VStack(alignment: .leading, spacing: 14) {
            Image(systemName: item.icon).font(.system(size: 21, weight: .medium)).frame(height: 26)
            Text(L(item.rawValue)).font(.arc(.subheadline, .semibold)).lineLimit(2).minimumScaleFactor(0.8).multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
        }
        .foregroundStyle(alarm ? ArcRingPalette.textOnRed : ArcRingPalette.textOnPage).padding(16)
        .background(alarm ? ArcRingPalette.redFill : ArcRingPalette.bubbleOnPage, in: RoundedRectangle(cornerRadius: 20, style: .continuous)).contentShape(Rectangle())
    }
}

@MainActor extension ArcFormat {
    private static func parts() -> Date.FormatStyle { let locale = ArcLanguage.shared.locale; return Date.FormatStyle(locale: locale, calendar: locale.calendar) }
    static func weekday(_ date: Date) -> String { date.formatted(parts().weekday(.abbreviated)) }
    static func dayNumber(_ date: Date) -> String { date.formatted(parts().day()) }
    static func long(_ date: Date) -> String { date.formatted(parts().weekday(.wide).day().month(.wide)) }
    /// A time that is still to come: "Tomorrow 09:00".
    static func ahead(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return L("Today") + " " + time(date) }
        if calendar.isDateInTomorrow(date) { return L("Tomorrow") + " " + time(date) }
        return date.formatted(parts().weekday(.abbreviated).day().month(.abbreviated)) + " " + time(date)
    }
    /// For files: the same in every language.
    static func stamp(_ date: Date) -> String {
        let made = DateFormatter(); made.locale = Locale(identifier: "en_US_POSIX"); made.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return made.string(from: date)
    }
}

// MARK: - The Home Screen icon, held

@MainActor
final class QuickAction: ObservableObject {
    static let shared = QuickAction()
    @Published var wanted: String?
    static let keypad = "keypad", text = "text"

    static func offer() {
        UIApplication.shared.shortcutItems = [
            item(HandyPage.emergency.rawValue, "Emergency numbers", "light.beacon.max"), item(HandyPage.codes.rawValue, "Latest codes", "number"),
            item(text, "New message", "square.and.pencil"), item(keypad, "Keypad", "circle.grid.3x3.fill")]
    }
    private static func item(_ type: String, _ title: String, _ icon: String) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(type: type, localizedTitle: L(title), localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: icon))
    }
}

final class ArcSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        QuickAction.shared.wanted = shortcutItem.type
        completionHandler(true)
    }
}

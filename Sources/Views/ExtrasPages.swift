import SwiftUI
import UIKit

// MARK: - Shared parts

/// Words in a row to choose what a list shows; the chosen one has the line under it.
struct FilterStrip<Item: Hashable>: View {
    let items: [Item]
    let title: (Item) -> String
    @Binding var chosen: Item
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 22) {
                ForEach(items, id: \.self) { item in
                    let on = item == chosen
                    Button { chosen = item } label: {
                        Text(L(title(item))).font(.arc(.subheadline, on ? .semibold : .regular))
                            .foregroundStyle(on ? ArcRingPalette.textOnPage : ArcRingPalette.secondaryOnPage)
                            .frame(minHeight: 44).contentShape(Rectangle())
                            .overlay(alignment: .bottom) { if on { Rectangle().fill(ArcRingPalette.textOnPage).frame(height: 1.5) } }
                    }.buttonStyle(PressStyle()).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }
}

/// "Remind me" with its four times, for any menu.
struct RemindMenu: View {
    let title: String
    let text: String
    let number: String
    let done: (String?) -> Void
    var body: some View {
        Menu {
            ForEach(ArcExtras.Later.allCases) { later in
                if later.date() != nil {
                    Button(L(later.rawValue)) {
                        Task {
                            let problem = await ArcExtras.shared.remind(later, title: title, text: text, number: number)
                            if problem == nil { Haptic.success() }
                            done(problem)
                        }
                    }
                }
            }
        } label: { Label(L("Remind me"), systemImage: "alarm") }
    }
}

/// A grey sentence at the end of a list.
private struct PageNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(L(text)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.vertical, 12).arcRow(line: false)
    }
}

/// The people H calls most, one tap away, above the calls.
struct FavoritesRow: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var extras = ArcExtras.shared
    let call: (String) -> Void
    let text: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(extras.favorites, id: \.self) { number in
                    let name = bridge.shownName(number)
                    Button { call(number) } label: {
                        VStack(spacing: 7) {
                            PersonTile(name: name, number: number, size: 62)
                            Text(name).font(.arc(.caption, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                        }.frame(width: 72).contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel(L("Call %@", name))
                    .contextMenu {
                        Button { call(number) } label: { Label(L("Call"), systemImage: "phone") }
                        Button { text(number) } label: { Label(L("Text"), systemImage: "text.bubble") }
                        Button(role: .destructive) { extras.toggleFavorite(number) } label: { Label(L("Remove from favorites"), systemImage: "star.slash") }
                    }
                }
            }.padding(.vertical, 12)
        }
    }
}

// MARK: - Latest codes

/// Every text with a code in it, newest first. Tap = copy.
struct LatestCodesPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var copied: String?
    init(bridge: BluetoothBridgeService) { self.bridge = bridge }

    private var found: [(message: RelayMessage, code: String)] {
        var list: [(message: RelayMessage, code: String)] = []
        for message in bridge.messages.prefix(1500) {
            guard let code = ArcExtras.shared.code(message) else { continue }
            list.append((message: message, code: code))
            if list.count == 60 { break }
        }
        return list
    }

    var body: some View {
        let list = found
        List {
            if list.isEmpty { EmptyNote(title: L("No codes yet"), text: L("Codes from your texts appear here.")).arcRow(line: false) }
            ForEach(list, id: \.message.id) { item in
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": item.code]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
                    copied = item.message.id
                    Haptic.success()
                } label: {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(ltr(item.code)).font(.arc(.title2, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                            Text(bridge.shownName(item.message.sender)).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Text(copied == item.message.id ? L("Copied") : ArcFormat.moment(item.message.receivedAt)).font(.arc(.footnote))
                            .foregroundStyle(copied == item.message.id ? ArcRingPalette.greenOnPage : ArcRingPalette.secondaryOnPage)
                    }.padding(.vertical, 11).contentShape(Rectangle())
                }.buttonStyle(RowStyle()).arcRow().accessibilityHint(L("Copies the code"))
            }
            if !list.isEmpty { PageNote("Tap a code to copy it. The copy disappears after 3 minutes.") }
        }
        .arcList().navigationTitle(L("Latest codes")).navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Saved texts

struct SavedTextsPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var extras = ArcExtras.shared
    init(bridge: BluetoothBridgeService) { self.bridge = bridge }
    var body: some View {
        let list = bridge.messages.filter(extras.isSaved)
        List {
            if list.isEmpty { EmptyNote(title: L("No saved texts"), text: L("Hold a text in a conversation and choose Save to keep it here.")).arcRow(line: false) }
            ForEach(list) { message in
                NavigationLink { SavedTextPage(bridge: bridge, message: message) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(message.outgoing == true ? L("You") : bridge.shownName(message.sender)).font(.arc(.subheadline, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(ArcFormat.when(message.receivedAt)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        }
                        Text(TextPreview.line(message.body)).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(2)
                    }.padding(.vertical, 9)
                }.arcRow()
                .swipeActions { Button { extras.toggleSaved(message) } label: { Label(L("Remove"), systemImage: "bookmark.slash") }.tint(ArcRingPalette.redFill) }
            }
        }
        .arcList().navigationTitle(L("Saved texts")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct SavedTextPage: View {
    let bridge: BluetoothBridgeService
    let message: RelayMessage
    @ObservedObject private var extras = ArcExtras.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(bridge.shownName(message.sender)).font(.arc(.title2, .semibold))
                Text(ArcFormat.moment(message.receivedAt)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                Text(message.body).font(.arc(.body)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                ShareLink(item: message.body) { GlassButtonLabel(title: L("Share"), icon: "square.and.arrow.up") }.buttonStyle(PressStyle()).padding(.top, 12)
            }.foregroundStyle(ArcRingPalette.textOnPage).padding(24)
        }
        .background(ArcBackground())
        .toolbar { Button { extras.toggleSaved(message) } label: { Image(systemName: extras.isSaved(message) ? "bookmark.fill" : "bookmark") }.accessibilityLabel(L(extras.isSaved(message) ? "Remove from saved" : "Save")) }
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Quick replies

struct QuickRepliesPage: View {
    @ObservedObject private var extras = ArcExtras.shared
    @State private var new = ""
    var body: some View {
        List {
            ForEach(Array(extras.replies.enumerated()), id: \.offset) { _, text in
                Text(text).font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).padding(.vertical, 13).arcRow()
            }
            .onDelete { offsets in var list = extras.replies; list.remove(atOffsets: offsets); extras.setReplies(list) }
            .onMove { from, to in var list = extras.replies; list.move(fromOffsets: from, toOffset: to); extras.setReplies(list) }
            HStack {
                TextField("", text: $new, prompt: Text(L("New quick reply")).foregroundStyle(ArcRingPalette.secondaryOnPage))
                    .font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).submitLabel(.done).onSubmit(add).accessibilityLabel(L("New quick reply"))
                if !new.trimmingCharacters(in: .whitespaces).isEmpty { Button(L("Add"), action: add).font(.arc(.body, .semibold)) }
            }.frame(minHeight: 50).arcRow()
            if extras.hasOwnReplies {
                Button(L("Back to the original ones")) { extras.resetReplies() }.font(.arc(.body)).frame(minHeight: 50).arcRow(line: false)
            }
            PageNote("They are above the keyboard in a conversation, and on the call screen when you can't answer.")
        }
        .arcList().toolbar { EditButton() }.navigationTitle(L("Quick replies")).navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        let clean = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        extras.setReplies(extras.replies + [clean])
        new = ""
    }
}

// MARK: - Reminders

struct RemindersPage: View {
    @State private var list: [ArcExtras.Reminder] = []
    @State private var loaded = false
    var body: some View {
        List {
            if loaded, list.isEmpty { EmptyNote(title: L("No reminders"), text: L("Hold a call or a text and choose Remind me.")).arcRow(line: false) }
            ForEach(list) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
                    if !item.text.isEmpty { Text(TextPreview.line(item.text)).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(2) }
                    Text(item.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: ArcLanguage.shared.locale, calendar: ArcLanguage.shared.locale.calendar)))
                        .font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                }.padding(.vertical, 11).arcRow()
                .swipeActions { Button { ArcExtras.shared.removeReminder(item.id); list.removeAll { $0.id == item.id } } label: { Label(L("Remove"), systemImage: "trash") }.tint(ArcRingPalette.redFill) }
            }
        }
        .arcList().navigationTitle(L("Reminders")).navigationBarTitleDisplayMode(.inline)
        .task { list = await ArcExtras.shared.reminders(); loaded = true }
    }
}

// MARK: - Quiet times

struct QuietPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var extras = ArcExtras.shared
    init(bridge: BluetoothBridgeService) { self.bridge = bridge }

    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date() },
                set: { let parts = Calendar.current.dateComponents([.hour, .minute], from: $0); minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) })
    }

    var body: some View {
        Form {
            Group {
                Section {
                    Toggle(L("Texts are silent at night"), isOn: $extras.quietHours).tint(ArcRingPalette.greenOnPage)
                    if extras.quietHours {
                        DatePicker(L("From"), selection: time($extras.quietFrom), displayedComponents: .hourAndMinute)
                        DatePicker(L("Until"), selection: time($extras.quietTo), displayedComponents: .hourAndMinute)
                    }
                    Toggle(L("Advertisements are silent"), isOn: $extras.quietAds).tint(ArcRingPalette.greenOnPage)
                }
                Section {
                    Text(L("Silent texts still arrive and show a notification, only without a sound. Calls and codes always ring."))
                        .font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                }
                let people = extras.muted.sorted()
                if !people.isEmpty {
                    Section(header: FormHeader("Muted conversations")) {
                        ForEach(people, id: \.self) { key in
                            HStack {
                                Text(bridge.shownName(key)).lineLimit(1)
                                Spacer()
                                Button(L("Unmute")) { extras.toggleMuted(key) }.buttonStyle(.borderless).font(.arc(.body, .semibold))
                            }
                        }
                    }
                }
            }.listRowBackground(Color.clear)
        }.arcForm("Quiet times")
    }
}

// MARK: - Numbers

/// Calls and texts of a period. Every person opens their own page.
struct InsightsPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    @State private var period = Period.week
    init(bridge: BluetoothBridgeService, sim: SimFeatures) { self.bridge = bridge; self.sim = sim }

    enum Period: String, CaseIterable {
        case week = "7 days", month = "30 days", all = "Everything"
        var since: Date? {
            switch self {
            case .week: Date().addingTimeInterval(-7 * 86_400)
            case .month: Date().addingTimeInterval(-30 * 86_400)
            case .all: nil
            }
        }
    }

    var body: some View {
        let since = period.since
        let totals = CallTotals(bridge.recentCalls, since: since)
        let texts = bridge.messages.filter { message in since.map { message.receivedAt >= $0 } ?? true }
        let sent = texts.filter { $0.outgoing == true }.count
        List {
            FilterStrip(items: Period.allCases, title: \.rawValue, chosen: $period).arcRow()
            VStack(alignment: .leading, spacing: 2) {
                Text(ltr(ArcFormat.duration(totals.seconds))).font(.arcBig(54)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1).minimumScaleFactor(0.5)
                Text(L("talking time")).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            }.padding(.vertical, 18).arcRow().accessibilityElement(children: .combine)
            line("Calls", totals.calls)
            line("Incoming", totals.incoming)
            line("Outgoing", totals.outgoing)
            line("Missed", totals.missed, red: totals.missed > 0)
            value("Average call", ltr(ArcFormat.duration(totals.average)))
            value("Longest call", ltr(ArcFormat.duration(totals.longest)))
            line("Texts received", texts.count - sent)
            line("Texts sent", sent)
            if !totals.people.isEmpty {
                Text(L("People you talk to most")).font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    .padding(.top, 24).padding(.bottom, 6).accessibilityAddTraits(.isHeader).arcRow()
                let most = max(1, totals.people.first?.calls ?? 1)
                ForEach(totals.people.prefix(15)) { person in
                    NavigationLink { ContactCard(bridge: bridge, sim: sim, entry: PhoneEntry(name: bridge.shownName(person.number), number: person.number)) } label: { row(person, most: most) }.arcRow()
                }
            }
            PageNote("Counted from the calls and texts on this iPhone.")
        }
        .arcList().navigationTitle(L("Calls and texts in numbers")).navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ person: CallTotals.Person, most: Int) -> some View {
        let name = bridge.shownName(person.number)
        return HStack(spacing: 14) {
            PersonTile(name: name, number: person.number, size: 42)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(name).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(L("%@ calls", ArcFormat.count(person.calls))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                }
                GeometryReader { space in
                    RoundedRectangle(cornerRadius: 2).fill(ArcRingPalette.textOnPage).frame(width: max(4, space.size.width * CGFloat(person.calls) / CGFloat(most)))
                }.frame(height: 4).accessibilityHidden(true)
                Text(ltr(ArcFormat.duration(person.seconds))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            }
        }.padding(.vertical, 10)
    }

    private func line(_ title: String, _ number: Int, red: Bool = false) -> some View { value(title, ArcFormat.count(number), red: red) }
    private func value(_ title: String, _ text: String, red: Bool = false) -> some View {
        HStack {
            Text(L(title)).foregroundStyle(ArcRingPalette.textOnPage)
            Spacer()
            Text(text).foregroundStyle(red ? ArcRingPalette.redOnPage : ArcRingPalette.secondaryOnPage)
        }.font(.arc(.body)).padding(.vertical, 13).arcRow().accessibilityElement(children: .combine)
    }
}

// MARK: - A conversation as a file of text

struct ExportSheet: View {
    let name: String
    let text: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            IconButton(icon: "xmark", label: "Done") { dismiss() }.padding(.leading, -12)
            Text(name).font(.arc(.title, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(2)
            ScrollView { Text(String(text.prefix(4000))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).frame(maxWidth: .infinity, alignment: .leading) }
            ShareLink(item: text) { GlassButtonLabel(title: L("Share the whole conversation"), icon: "square.and.arrow.up") }.buttonStyle(PressStyle())
        }
        .padding(.horizontal, 24).padding(.vertical, 12).background(ArcBackground())
    }

    static func text(_ messages: [RelayMessage], name: String) -> String {
        messages.map { "[" + ArcFormat.moment($0.receivedAt) + "] " + ($0.outgoing == true ? L("You") : name) + ": " + $0.body }.joined(separator: "\n")
    }
}

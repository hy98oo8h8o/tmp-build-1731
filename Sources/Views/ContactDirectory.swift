import SwiftUI
import Contacts
import UniformTypeIdentifiers

struct PhoneEntry: Identifiable, Codable, Sendable {
    let name: String
    let number: String
    var id: String { number }

    static func digits(_ value: String) -> String {
        value.compactMap { character -> String? in
            guard let digit = character.wholeNumberValue, (0...9).contains(digit) else { return nil }
            return String(digit)
        }.joined()
    }

    var dialableNumber: String {
        let source = number.trimmingCharacters(in: .whitespacesAndNewlines)
        return (source.hasPrefix("+") ? "+" : "") + Self.digits(source)
    }

    func matchScore(_ query: String) -> Int? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return 0 }
        let key = Self.national(Self.digits(term))
        let phone = Self.national(Self.digits(number))
        if !key.isEmpty, !term.contains(where: \.isLetter) {
            if phone == key { return 0 }
            if phone.hasPrefix(key) { return 1 }
            if phone.contains(key) { return 2 }
            let words = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .split(whereSeparator: { !$0.isLetter })
            let codes = words.map { $0.compactMap { Self.keypad[$0] }.map(String.init).joined() }
            if codes.joined().hasPrefix(key) || codes.contains(where: { $0.hasPrefix(key) }) { return 3 }
        }
        return name.localizedStandardContains(term) ? 4 : nil
    }

    /// Iranian numbers are saved both ways: +98 912… and 0912… — compare them in the local 0… form.
    static func national(_ digits: String) -> String {
        if digits.hasPrefix("0098") { return "0" + digits.dropFirst(4) }
        if digits.hasPrefix("98"), digits.count >= 12 { return "0" + digits.dropFirst(2) }
        return digits
    }

    private static let keypad: [Character: Character] = {
        let groups = ["abc", "def", "ghi", "jkl", "mno", "pqrs", "tuv", "wxyz"]
        return Dictionary(uniqueKeysWithValues: zip(groups, "23456789").flatMap { group, digit in
            group.map { ($0, digit) }
        })
    }()
}

struct ContactDirectory: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var search = ""
    @State private var importing = false
    @State private var adding = false
    @State private var name = ""
    @State private var number = ""
    @State private var problem = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sections: [(letter: String, entries: [PhoneEntry])] {
        let list = bridge.searchContacts(search).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var order: [String] = []
        var groups: [String: [PhoneEntry]] = [:]
        for entry in list {
            let first = entry.name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "#"
            let key = first.rangeOfCharacter(from: .letters) == nil ? "#" : first
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(entry)
        }
        if let index = order.firstIndex(of: "#") { order.remove(at: index); order.append("#") }      // numbers without a name go last
        return order.map { ($0, groups[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            let groups = sections
            ScrollViewReader { proxy in
                ZStack(alignment: .trailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ZStack {
                                Text("Contacts").font(.title3.weight(.semibold)).foregroundStyle(ArcRingPalette.textOnPage).accessibilityAddTraits(.isHeader)
                                HStack {
                                    Spacer()
                                    Menu {
                                        Button("Add contact") { adding = true }
                                        Button("Import vCard") { importing = true }
                                    } label: {
                                        Image(systemName: "plus").font(.system(size: 20, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnCard)
                                            .frame(width: 48, height: 48)
                                            .background(Circle().fill(ArcRingPalette.carbon))
                                            .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
                                    }.accessibilityLabel("Add or import contacts")
                                }
                            }.padding(.top, 6)
                            SearchPill(text: $search, prompt: "Search").padding(.vertical, 14)
                            if !bridge.contactProgress.isEmpty {
                                Text(bridge.contactProgress).font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage)
                            }
                            if !bridge.hasDeviceContactAccess {
                                // iOS asks only once; after a "no" the only way back is the Settings app.
                                Button {
                                    if bridge.shouldRequestContacts { Task { await bridge.refreshDeviceContacts(requestAccess: true) } }
                                    else { AppSettings.open() }
                                } label: {
                                    Label(bridge.shouldRequestContacts ? "Allow iPhone contacts" : "Allow contacts in iPhone Settings",
                                          systemImage: "person.crop.circle.badge.plus")
                                        .font(.subheadline.weight(.semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                                        .frame(minHeight: 44).contentShape(Rectangle())
                                }.buttonStyle(PressStyle())
                            }
                            if let error = bridge.deviceContactError { Text(error).font(.footnote).foregroundStyle(ArcRingPalette.redOnPage) }
                            if groups.isEmpty {
                                EmptyNote(title: search.isEmpty ? "No contacts" : "No match",
                                          text: search.isEmpty ? "Tap + to add someone, or allow iPhone contacts." : "Nobody matches “\(search)”.",
                                          icon: "person.crop.circle").padding(.top, 40)
                            }
                            ForEach(groups, id: \.letter) { group in
                                Text(group.letter).font(.footnote.weight(.semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                                    .padding(.top, 12).padding(.bottom, 2).id(group.letter).accessibilityAddTraits(.isHeader)
                                ForEach(group.entries) { entry in
                                    NavigationLink {
                                        ContactCard(bridge: bridge, entry: entry)
                                    } label: {
                                        HStack(spacing: 16) {
                                            ContactMonogram(name: entry.name, size: 52)
                                            Text(entry.name).font(.title3.weight(.medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                                            Spacer()
                                        }.padding(.vertical, 10).contentShape(Rectangle())
                                    }.buttonStyle(PressStyle())
                                    Divider().overlay(ArcRingPalette.hairlineOnPage).padding(.leading, 68)
                                }
                            }
                        }.padding(.leading, 20).padding(.trailing, 34)
                    }
                    .scrollDismissesKeyboard(.immediately)
                    if groups.count > 1, search.isEmpty {
                        LetterIndex(letters: groups.map(\.letter)) { letter in proxy.scrollTo(letter, anchor: .top) }
                    }
                }
            }
            .background(GlassBackground())
            .toolbar(.hidden, for: .navigationBar)
            .alert("New contact", isPresented: $adding) {
                TextField("Name", text: $name)
                TextField("Phone number", text: $number).keyboardType(.phonePad)
                Button("Save") {
                    bridge.mergeContacts([PhoneEntry(name: name.trimmingCharacters(in: .whitespaces).isEmpty ? number : name, number: number)])
                    name = ""; number = ""
                }.disabled(PhoneEntry.digits(number).isEmpty)
                Button("Cancel", role: .cancel) { name = ""; number = "" }
            } message: { Text("Type the name first, then the phone number.") }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.vCard]) { result in
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let cards = try CNContactVCardSerialization.contacts(with: Data(contentsOf: url))
                    let entries = cards.flatMap { card in
                        card.phoneNumbers.map { item in
                            PhoneEntry(name: CNContactFormatter.string(from: card, style: .fullName) ?? item.value.stringValue, number: item.value.stringValue)
                        }
                    }
                    bridge.mergeContacts(entries)
                    if entries.isEmpty { problem = "This file has no phone numbers." }
                } catch { problem = error.localizedDescription }
            }
            .alert("Contact import", isPresented: Binding(get: { !problem.isEmpty }, set: { if !$0 { problem = "" } })) {
                Button("OK") { problem = "" }
            } message: { Text(problem) }
        }
    }
}

/// The A-Z strip: slide or tap anywhere on it. Shows only as many letters as fit (Latin and Persian together are too many).
private struct LetterIndex: View {
    let letters: [String]
    let jump: (String) -> Void
    @State private var last = ""
    var body: some View {
        GeometryReader { geometry in
            let room = max(1, Int(geometry.size.height * 0.9 / 15))
            let step = max(1, Int((Double(letters.count) / Double(room)).rounded(.up)))
            let shown = letters.enumerated().filter { $0.offset % step == 0 }.map(\.element)
            let height = CGFloat(shown.count) * 15
            VStack(spacing: 0) {
                ForEach(shown, id: \.self) { letter in
                    Text(letter).font(.system(size: 11, weight: .bold)).foregroundStyle(ArcRingPalette.textOnPage).frame(width: 30, height: 15)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let index = min(letters.count - 1, max(0, Int(value.location.y / height * CGFloat(letters.count))))
                    guard letters[index] != last else { return }
                    last = letters[index]
                    UISelectionFeedbackGenerator().selectionChanged()
                    jump(last)
                }
                .onEnded { _ in last = "" })
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        .frame(width: 30)
        .accessibilityHidden(true)          // VoiceOver jumps by headings instead
    }
}

/// A contact card opened as a sheet, with a way to close it.
struct ContactSheet: View {
    @ObservedObject var bridge: BluetoothBridgeService
    let entry: PhoneEntry
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ContactCard(bridge: bridge, entry: entry)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.tint(ArcRingPalette.textOnPage).preferredColorScheme(.light)
    }
}

struct ContactCard: View {
    @ObservedObject var bridge: BluetoothBridgeService
    let entry: PhoneEntry
    @State private var renaming = false
    @State private var replacement = ""
    @State private var problem: String?

    private var displayName: String { bridge.displayName(entry.number) ?? entry.name }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                ContactMonogram(name: displayName, size: 88)
                Text(displayName).font(.largeTitle.bold()).multilineTextAlignment(.center).lineLimit(3).minimumScaleFactor(0.6)
                if entry.number != displayName {
                    Text(entry.number).font(.title3.monospacedDigit()).textSelection(.enabled)
                }
                if !PhoneEntry.digits(entry.number).isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { mainButtons }
                        VStack(spacing: 12) { mainButtons }
                    }
                    cardRow("Rename in ArcRing", icon: "pencil", color: ArcRingPalette.textOnCard) { replacement = displayName; renaming = true }
                    cardRow(bridge.isBlocked(entry.number) ? "Unblock in ArcRing" : "Block in ArcRing", icon: "hand.raised",
                            color: bridge.isBlocked(entry.number) ? ArcRingPalette.textOnCard : ArcRingPalette.redOnCard) { bridge.toggleBlocked(entry.number) }
                }
            }.frame(maxWidth: .infinity).modifier(GlassPanel()).padding()
        }.background(GlassBackground())
            .navigationBarTitleDisplayMode(.inline)
            .problemAlert($problem, bridge: bridge)
            .alert("Rename contact", isPresented: $renaming) {
                TextField("Name", text: $replacement)
                Button("Save") {
                    bridge.renameContact(entry.number, name: replacement.trimmingCharacters(in: .whitespacesAndNewlines))
                }.disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            }
    }

    @ViewBuilder private var mainButtons: some View {
        Button { problem = bridge.placeCall(entry.dialableNumber) } label: {
            Label("Call", systemImage: "phone.fill").font(.headline).foregroundStyle(ArcRingPalette.textOnGreen).lineLimit(1)
                .padding(.horizontal, 20).frame(minWidth: 124, minHeight: 50).background(ArcRingPalette.greenFill, in: Capsule())
        }.buttonStyle(PressStyle())
        NavigationLink { ConversationView(bridge: bridge, number: entry.dialableNumber) } label: {
            Label("Message", systemImage: "message.fill").font(.headline).foregroundStyle(ArcRingPalette.textOnWhite).lineLimit(1)
                .padding(.horizontal, 20).frame(minWidth: 124, minHeight: 50).background(ArcRingPalette.whiteFill, in: Capsule())
        }.buttonStyle(PressStyle())
    }

    private func cardRow(_ title: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

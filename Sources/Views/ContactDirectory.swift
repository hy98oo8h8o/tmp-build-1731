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
    @ObservedObject var sim: SimFeatures
    @State private var search = ""
    @State private var importing = false
    @State private var adding = false
    @State private var problem = ""

    init(bridge: BluetoothBridgeService, sim: SimFeatures) {
        self.bridge = bridge
        self.sim = sim
    }

    private var sections: [(letter: String, entries: [PhoneEntry])] {
        let locale = ArcLanguage.shared.locale
        var groups: [String: [(plain: String, entry: PhoneEntry)]] = [:]
        for entry in bridge.searchContacts(search) {
            let plain = NameLetter.plain(entry.name)
            // Sorted by what is read: a dot or a heart before the name does not count.
            let start = plain.firstIndex(where: \.isLetter) ?? plain.startIndex
            groups[NameLetter.section(entry.name), default: []].append((plain: String(plain[start...]), entry: entry))
        }
        let persian = ArcLanguage.shared.isRightToLeft
        return groups.keys.sorted { NameLetter.order($0, persianFirst: persian) < NameLetter.order($1, persianFirst: persian) }.map { letter in
            (letter, (groups[letter] ?? []).sorted { $0.plain.compare($1.plain, options: [.caseInsensitive, .numeric], locale: locale) == .orderedAscending }.map(\.entry))
        }
    }

    var body: some View {
        NavigationStack {
            let groups = sections
            ScrollViewReader { proxy in
                ZStack(alignment: .trailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            PageTitle(title: "Contacts") {
                                Menu {
                                    Button { adding = true } label: { Label(L("New contact"), systemImage: "person.badge.plus") }
                                    Button { importing = true } label: { Label(L("Import vCard"), systemImage: "square.and.arrow.down") }
                                    if sim.has(.contacts), bridge.isConnected, !bridge.isSample {
                                        Button { sim.syncContacts() } label: { Label(L("Get SIM phone contacts again"), systemImage: "arrow.clockwise") }
                                    }
                                } label: { IconFace(icon: "plus", size: 22) }.accessibilityLabel(L("Add or import contacts"))
                            }
                            SearchField(text: $search).padding(.bottom, 8)
                            notes
                            if search.isEmpty {
                                NavigationLink { EmergencyPage(bridge: bridge).toolbar(.visible, for: .navigationBar) } label: {
                                    HStack(spacing: 14) {
                                        Image(systemName: "light.beacon.max").font(.system(size: 18, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnRed)
                                            .frame(width: 46, height: 46).background(ArcRingPalette.redFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                        Text(L("Emergency numbers")).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
                                        Spacer(minLength: 0)
                                    }.padding(.vertical, 9).contentShape(Rectangle())
                                }.buttonStyle(RowStyle())
                            }
                            if groups.isEmpty {
                                EmptyNote(title: L(search.isEmpty ? "No contacts yet" : "Nothing found"),
                                          text: search.isEmpty ? L("Tap + to add someone, or allow iPhone contacts.") : L("Nobody matches “%@”.", search))
                            }
                            ForEach(groups, id: \.letter) { group in
                                Text(group.letter).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                                    .padding(.top, 22).padding(.bottom, 4).id(group.letter).accessibilityAddTraits(.isHeader)
                                ForEach(group.entries) { entry in
                                    NavigationLink { ContactCard(bridge: bridge, sim: sim, entry: entry) } label: {
                                        HStack(spacing: 14) {
                                            PersonTile(name: entry.name, number: entry.number)
                                            Text(entry.name).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                                            Spacer(minLength: 0)
                                        }.padding(.vertical, 9).contentShape(Rectangle())
                                    }.buttonStyle(RowStyle())
                                    Rectangle().fill(ArcRingPalette.hairlineOnPage).frame(height: 0.7).padding(.leading, 60)
                                }
                            }
                        }.padding(.leading, 22).padding(.trailing, 34).padding(.bottom, 16)
                    }
                    .scrollDismissesKeyboard(.immediately)
                    if groups.count > 1, search.isEmpty {
                        LetterIndex(letters: groups.map(\.letter)) { letter in proxy.scrollTo(letter, anchor: .top) }
                    }
                }
            }
            .background(ArcBackground())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $adding) { ContactEditor(bridge: bridge, sim: sim, mode: .new(number: "")).arcSurroundings() }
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
                    if entries.isEmpty { problem = L("This file has no phone numbers.") }
                } catch { problem = error.localizedDescription }
            }
            .alert(L("Contact import"), isPresented: Binding(get: { !problem.isEmpty }, set: { if !$0 { problem = "" } })) {
                Button(L("OK")) { problem = "" }
            } message: { Text(problem) }
        }
    }

    @ViewBuilder private var notes: some View {
        if !bridge.contactProgress.isEmpty { note(L(bridge.contactProgress)) }
        if case .running = sim.contactsState { note(L("Getting contacts from the SIM phone…")) }
        if case .failed(let why) = sim.contactsState { note(L(why), red: true) }
        if !bridge.hasDeviceContactAccess {
            // iOS asks only once; after a "no" the only way back is the Settings app.
            Button {
                if bridge.shouldRequestContacts { Task { await bridge.refreshDeviceContacts(requestAccess: true) } }
                else { AppSettings.open() }
            } label: {
                Text(L(bridge.shouldRequestContacts ? "Allow iPhone contacts" : "Allow contacts in iPhone Settings"))
                    .font(.arc(.subheadline, .semibold)).underline().foregroundStyle(ArcRingPalette.textOnPage)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(PressStyle())
        }
        if let error = bridge.deviceContactError { note(L(error), red: true) }
    }

    private func note(_ text: String, red: Bool = false) -> some View {
        Text(text).font(.arc(.footnote)).foregroundStyle(red ? ArcRingPalette.redOnPage : ArcRingPalette.secondaryOnPage).padding(.vertical, 6)
    }
}

/// The letter strip: slide or tap anywhere on it. Shows only as many letters as fit (Latin and Persian together are too many).
private struct LetterIndex: View {
    let letters: [String]
    let jump: (String) -> Void
    @State private var last = ""
    var body: some View {
        GeometryReader { geometry in
            let room = max(1, Int(geometry.size.height * 0.9 / 16))
            let step = max(1, Int((Double(letters.count) / Double(room)).rounded(.up)))
            let shown = letters.enumerated().filter { $0.offset % step == 0 }.map(\.element)
            let height = CGFloat(shown.count) * 16
            VStack(spacing: 0) {
                ForEach(shown, id: \.self) { letter in
                    Text(letter).font(.arcFixed(11, last == letter ? .semibold : .medium))
                        .foregroundStyle(last == letter ? ArcRingPalette.textOnPage : ArcRingPalette.secondaryOnPage).frame(width: 32, height: 16)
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
        .frame(width: 32)
        .accessibilityHidden(true)          // VoiceOver jumps by headings instead
    }
}

// MARK: - One person

/// A contact card opened as a sheet, with a way to close it.
struct ContactSheet: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    let entry: PhoneEntry
    var inConversation = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ContactCard(bridge: bridge, sim: sim, entry: entry, inSheet: true, inConversation: inConversation)
        }.tint(ArcRingPalette.accent).preferredColorScheme(ArcLook.now.scheme)
    }
}

struct ContactCard: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    let entry: PhoneEntry
    var inSheet = false
    var inConversation = false
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var renaming = false
    @State private var replacement = ""
    @State private var problem: String?
    @State private var asksDelete = false
    @State private var deleting = false
    @State private var noting = false
    @State private var note = ""
    @ObservedObject private var extras = ArcExtras.shared

    private var name: String { bridge.shownName(entry.number, fallback: entry.name) }
    private var dialable: Bool { !PhoneEntry.digits(entry.number).isEmpty }
    private var calls: [RelayRecentCall] {
        let key = PhoneNumbers.key(entry.number)
        return Array(bridge.recentCalls.filter { PhoneNumbers.key($0.number) == key }.prefix(5))
    }

    var body: some View {
        let info = bridge.contactInfo(entry.number)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    IconButton(icon: inSheet ? "xmark" : "chevron.backward", label: inSheet ? "Done" : "Back") { dismiss() }.padding(.leading, -12)
                    Spacer()
                }
                PersonTile(name: name, number: entry.number, size: 92).padding(.top, 8).arrives()
                Text(name).font(.arcBig(40, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(3).minimumScaleFactor(0.5)
                    .padding(.top, 16).accessibilityAddTraits(.isHeader)
                if dialable {
                    Text(ltr(PhoneNumbers.pretty(entry.number))).font(.arcBig(26)).foregroundStyle(ArcRingPalette.textOnPage).textSelection(.enabled).padding(.top, 2)
                }
                if case let about = extras.note(entry.number), !about.isEmpty {
                    Text(about).font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).padding(.top, 10)
                }
                if let place = NumberPlace.find(entry.number)?.text {
                    Text(place).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 4)
                }
                if let line = origin(info) {
                    Text(line).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 4)
                }
                if dialable {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { mainButtons }
                        VStack(spacing: 10) { mainButtons }
                    }.padding(.top, 24).padding(.bottom, 14)
                    rows(info)
                }
                if !calls.isEmpty {
                    Text(L("Recent calls")).font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        .padding(.top, 26).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
                    ForEach(calls) { call in
                        HStack {
                            Text(L(call.isMissed ? "Missed" : call.outgoing ? "Outgoing" : "Incoming"))
                                .foregroundStyle(call.isMissed ? ArcRingPalette.redOnPage : ArcRingPalette.textOnPage)
                            if let seconds = call.seconds, seconds > 0 { Text(ltr(ArcFormat.duration(seconds))).foregroundStyle(ArcRingPalette.secondaryOnPage) }
                            Spacer()
                            Text(ArcFormat.moment(call.date)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        }.font(.arc(.subheadline)).padding(.vertical, 8).accessibilityElement(children: .combine)
                    }
                }
            }.padding(.horizontal, 24).padding(.bottom, 30)
        }
        .background(ArcBackground())
        .toolbar(.hidden, for: .navigationBar)
        .edgeBack(!inSheet) { dismiss() }
        .problemAlert($problem, bridge: bridge)
        .sheet(isPresented: $editing) {
            ContactEditor(bridge: bridge, sim: sim, mode: info?.source == .simPhone ? .edit(name: name, number: entry.number) : .new(number: entry.number)).arcSurroundings()
        }
        .alert(L("Note about %@", name), isPresented: $noting) {
            TextField(L("Note"), text: $note)
            Button(L("Save")) { extras.setNote(note, for: entry.number) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { Text(L("Only on this iPhone. You also see it when this person calls.")) }
        .alert(L("Name in ArcRing"), isPresented: $renaming) {
            TextField(L("Name"), text: $replacement)
            Button(L("Save")) { bridge.renameContact(entry.number, name: replacement.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(L("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(L("Delete %@ from the SIM phone? This can't be undone.", name), isPresented: $asksDelete, titleVisibility: .visible) {
            Button(L("Delete"), role: .destructive) {
                deleting = true
                Task {
                    problem = await sim.deleteContact(number: entry.number)
                    deleting = false
                    if problem == nil { dismiss() }
                }
            }
            Button(L("Cancel"), role: .cancel) {}
        }
    }

    private func origin(_ info: ContactInfo?) -> String? {
        guard let info else { return nil }
        let place = L(info.source == .iPhone ? "iPhone contact" : info.source == .simPhone ? "SIM phone contact" : "ArcRing contact")
        guard let label = info.label, !label.isEmpty else { return place }
        return L(label) + " · " + place
    }

    @ViewBuilder private var mainButtons: some View {
        Button { problem = bridge.placeCall(entry.dialableNumber) } label: { GlassButtonLabel(title: L("Call"), icon: "phone.fill", green: true) }
            .buttonStyle(PressStyle()).accessibilityLabel(L("Call"))
        if !inConversation {
            NavigationLink { ConversationView(bridge: bridge, sim: sim, session: CallSession.shared, number: entry.dialableNumber) } label: {
                GlassButtonLabel(title: L("Message"), icon: "text.bubble")
            }.buttonStyle(PressStyle()).accessibilityLabel(L("Message"))
        }
    }

    @ViewBuilder private func rows(_ info: ContactInfo?) -> some View {
        let onSIM = info?.source == .simPhone && sim.has(.contacts) && bridge.isConnected
        if info == nil {
            row("Add to contacts") { editing = true }
        } else if onSIM {
            row("Edit on the SIM phone") { editing = true }
        } else {
            row("Name in ArcRing") { replacement = name; renaming = true }
        }
        row(extras.isFavorite(entry.number) ? "Remove from favorites" : "Add to favorites") { extras.toggleFavorite(entry.number); Haptic.tap() }
        row(extras.note(entry.number).isEmpty ? "Add a note" : "Change the note") { note = extras.note(entry.number); noting = true }
        row(extras.isMuted(entry.number) ? "Unmute texts" : "Mute texts") { extras.toggleMuted(entry.number); Haptic.tap() }
        go("You and this person in numbers") { PersonNumbersPage(bridge: bridge, entry: PhoneEntry(name: name, number: entry.number)) }
        go("Links in texts") { LinksPage(bridge: bridge, key: PhoneEntry.threadKey(entry.number)) }
        go("Show as QR code") { QRPage(entry: PhoneEntry(name: name, number: entry.number)) }
        row("Copy number") { UIPasteboard.general.string = entry.dialableNumber; Haptic.tap() }
        let blocked = bridge.isBlocked(entry.number)
        row(blocked ? "Unblock in ArcRing" : "Block in ArcRing", red: !blocked) { bridge.toggleBlocked(entry.number) }
        if onSIM { row(deleting ? "Deleting…" : "Delete from the SIM phone", red: true) { asksDelete = true }.disabled(deleting) }
    }

    private func go<Page: View>(_ title: String, @ViewBuilder _ page: @escaping () -> Page) -> some View {
        NavigationLink { page().toolbar(.visible, for: .navigationBar) } label: {
            HStack {
                Text(L(title)).font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage)
                Spacer(minLength: 6)
                Image(systemName: "chevron.forward").font(.system(size: 12, weight: .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            }
            .frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
            .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.hairlineOnPage).frame(height: 0.7) }
        }.buttonStyle(RowStyle())
    }

    private func row(_ title: String, red: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(L(title)).font(.arc(.body)).foregroundStyle(red ? ArcRingPalette.redOnPage : ArcRingPalette.textOnPage)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
                .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.hairlineOnPage).frame(height: 0.7) }
        }.buttonStyle(RowStyle())
    }
}

/// New contact, or a change to one that lives on the SIM phone.
struct ContactEditor: View {
    enum Mode { case new(number: String), edit(name: String, number: String) }
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var number: String
    @State private var onSIM = false
    @State private var saving = false
    @State private var problem: String?
    @FocusState private var focus: Int?

    init(bridge: BluetoothBridgeService, sim: SimFeatures, mode: Mode) {
        self.bridge = bridge
        self.sim = sim
        self.mode = mode
        switch mode {
        case .new(let number): _name = State(initialValue: ""); _number = State(initialValue: number)
        case .edit(let name, let number): _name = State(initialValue: name); _number = State(initialValue: number)
        }
    }

    private var old: String? { if case .edit(_, let number) = mode { number } else { nil } }
    private var canUseSIM: Bool { sim.has(.contacts) && bridge.isConnected && !bridge.isSample }
    private var ready: Bool { !PhoneEntry.digits(number).isEmpty && !saving }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                IconButton(icon: "xmark", label: "Cancel") { dismiss() }.padding(.leading, -12)
                Spacer()
            }
            Text(L(old == nil ? "New contact" : "Edit contact")).font(.arc(.largeTitle, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                .lineLimit(1).minimumScaleFactor(0.6).padding(.top, 6).padding(.bottom, 18).accessibilityAddTraits(.isHeader)
            field("Name", text: $name, tag: 0).textContentType(.name).submitLabel(.next).onSubmit { focus = 1 }
            field("Phone number", text: $number, tag: 1).keyboardType(.phonePad).environment(\.layoutDirection, .leftToRight)
            if old == nil, canUseSIM {
                Toggle(isOn: $onSIM) {
                    Text(L("Also save on the SIM phone")).font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage)
                }.tint(ArcRingPalette.greenOnPage).frame(minHeight: 60)
            }
            if let problem { Text(L(problem)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.redOnPage).padding(.top, 12) }
            Button(action: save) { GlassButtonLabel(title: L(saving ? "Saving…" : "Save")) }
                .buttonStyle(PressStyle()).disabled(!ready).opacity(ready ? 1 : 0.4).padding(.top, 26)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24).padding(.top, 8)
        .background(ArcBackground())
        .tint(ArcRingPalette.accent).preferredColorScheme(ArcLook.now.scheme)
        .onAppear { focus = 0 }
        .interactiveDismissDisabled(saving)
    }

    private func field(_ title: String, text: Binding<String>, tag: Int) -> some View {
        TextField("", text: text, prompt: Text(L(title)).foregroundStyle(ArcRingPalette.secondaryOnPage))
            .font(.arc(.title3)).foregroundStyle(ArcRingPalette.textOnPage).autocorrectionDisabled().focused($focus, equals: tag)
            .frame(minHeight: 56).accessibilityLabel(L(title))
            .overlay(alignment: .bottom) { Rectangle().fill(focus == tag ? ArcRingPalette.textOnPage : ArcRingPalette.hairlineOnPage).frame(height: focus == tag ? 1.5 : 0.7) }
    }

    private func save() {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = clean.isEmpty ? number : clean
        problem = nil
        if old == nil { bridge.mergeContacts([PhoneEntry(name: shown, number: number)]) }
        guard old != nil || (onSIM && canUseSIM) else { dismiss(); return }
        saving = true
        Task {
            problem = await sim.saveContact(name: shown, number: number, replacing: old)
            saving = false
            if problem == nil { Haptic.success(); dismiss() }
        }
    }
}

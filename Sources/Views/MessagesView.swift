import SwiftUI

/// All conversations: received, sent and not sent yet. Searches names and every text.
struct MessagesListView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    @ObservedObject var session: CallSession
    @Binding var path: [String]
    @Binding var compose: Bool
    @ObservedObject private var outbox = Outbox.shared
    @ObservedObject private var readState = ReadState.shared
    @State private var search = ""
    @State private var hits: [TextHit] = []
    @State private var filter = Filter.all
    @ObservedObject private var extras = ArcExtras.shared
    @State private var deleting: Conversation?
    @State private var problem: String?

    init(bridge: BluetoothBridgeService, sim: SimFeatures, session: CallSession, path: Binding<[String]>, compose: Binding<Bool>) {
        self.bridge = bridge
        self.sim = sim
        self.session = session
        _path = path
        _compose = compose
    }

    @ObservedObject private var later = SendLater.shared

    private enum Filter: String, CaseIterable { case all = "All", unread = "Unread", people = "People", codes = "Codes", ads = "Ads" }

    private func fits(_ row: Conversation, last: RelayMessage?) -> Bool {
        switch filter {
        case .all: return true
        case .unread: return row.unread > 0
        case .people: return bridge.displayName(row.number) != nil || PhoneNumbers.key(row.number).hasPrefix("09")
        case .codes: return last.map { extras.code($0) != nil } ?? false
        case .ads: return last.map { extras.isAd($0, known: bridge.displayName(row.number) != nil) } ?? false
        }
    }

    fileprivate struct Conversation: Identifiable {
        let id: String
        let number: String
        let name: String
        var preview: String
        var date: Date
        var unread: Int
        var unsent: Outbox.State?
        var draft = false
        var pinned = false
        var muted = false
    }

    private var rows: [Conversation] {
        var found: [String: Conversation] = [:]
        var lasts: [String: RelayMessage] = [:]
        for item in bridge.conversations {
            lasts[item.id] = item.last
            found[item.id] = Conversation(id: item.id, number: item.number, name: bridge.shownName(item.number), preview: item.last.body,
                                          date: item.last.receivedAt, unread: item.unread)
        }
        for item in outbox.items {
            let key = PhoneEntry.threadKey(item.number)
            var row = found[key] ?? Conversation(id: key, number: item.number, name: bridge.shownName(item.number), preview: "", date: .distantPast, unread: 0)
            if item.date >= row.date || item.state != .sending {
                row.preview = item.text; row.date = max(row.date, item.date); row.unsent = item.state
            }
            found[key] = row
        }
        for item in later.items where !bridge.isSample {
            let key = PhoneEntry.threadKey(item.number)
            var row = found[key] ?? Conversation(id: key, number: item.number, name: bridge.shownName(item.number), preview: item.text, date: min(item.due, Date()), unread: 0)
            if item.missed { row.preview = item.text; row.unsent = .failed }
            found[key] = row
        }
        for (number, text) in bridge.drafts where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let key = PhoneEntry.threadKey(number)
            if var row = found[key], row.unsent == nil { row.preview = text; row.draft = true; found[key] = row }
        }
        let wanted = search.trimmingCharacters(in: .whitespaces)
        let digits = PhoneEntry.digits(wanted)
        for key in found.keys { found[key]?.pinned = extras.pinned.contains(key); found[key]?.muted = extras.muted.contains(key) }
        return found.values.filter {
            guard fits($0, last: lasts[$0.id]) else { return false }
            return wanted.isEmpty || $0.name.localizedStandardContains(wanted) || (digits.count >= 2 && PhoneEntry.digits($0.number).contains(digits))
        }.sorted { $0.pinned != $1.pinned ? $0.pinned : $0.date > $1.date }
    }

    var body: some View {
        NavigationStack(path: $path) {
            let shown = rows
            let texts = search.isEmpty ? [] : hits
            List {
                PageTitle(title: "Messages") {
                    IconButton(icon: "square.and.pencil", label: "New message", size: 21) { compose = true }
                }.arcRow(line: false)
                SearchField(text: $search).padding(.bottom, 6).arcRow(line: false)
                FilterStrip(items: Filter.allCases, title: \.rawValue, chosen: $filter).arcRow()
                if case .running = sim.historyState, sim.syncedTexts > 0 {
                    Text(L("Getting older texts: %@", ArcFormat.count(sim.syncedTexts))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        .padding(.vertical, 6).arcRow(line: false)
                }
                if shown.isEmpty, texts.isEmpty {
                    EmptyNote(title: L(filter != .all ? "Nothing here" : search.isEmpty ? "No texts yet" : "Nothing found"),
                              text: filter != .all ? L("No conversation fits this choice.") : search.isEmpty ? L("Texts to your SIM number appear here.") : L("No name or text contains “%@”.", search)).arcRow(line: false)
                }
                ForEach(shown) { row in
                    Button { path = [row.number] } label: { ConversationRow(row: row) }
                        .buttonStyle(RowStyle()).arcRow()
                        .contextMenu {
                            Button { extras.togglePinned(row.number) } label: { Label(L(row.pinned ? "Unpin" : "Pin to the top"), systemImage: row.pinned ? "pin.slash" : "pin") }
                            Button { extras.toggleMuted(row.number) } label: { Label(L(row.muted ? "Unmute" : "Mute"), systemImage: row.muted ? "bell" : "bell.slash") }
                            RemindMenu(title: L("Answer %@", row.name), text: TextPreview.line(row.preview), number: row.number) { problem = $0 }
                        }
                        .swipeActions(edge: .leading) {
                            Button { extras.togglePinned(row.number) } label: { Label(L(row.pinned ? "Unpin" : "Pin"), systemImage: row.pinned ? "pin.slash" : "pin") }.tint(Color(white: 0.35))
                            if row.unread > 0 {
                                Button { readState.markRead(bridge.thread(row.id)) } label: { Label(L("Read"), systemImage: "envelope.open") }.tint(Color(white: 0.2))
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button { deleting = row } label: { Label(L("Delete"), systemImage: "trash") }.tint(ArcRingPalette.redFill)
                            if !PhoneEntry.digits(row.number).isEmpty {
                                Button { problem = bridge.placeCall(row.number) } label: { Label(L("Call"), systemImage: "phone") }.tint(Color(white: 0.2))
                            }
                        }
                }
                if !texts.isEmpty {
                    Text(L("In texts")).font(.arc(.footnote, .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        .padding(.top, 22).padding(.bottom, 4).accessibilityAddTraits(.isHeader).arcRow()
                    ForEach(texts) { hit in
                        Button { TextJump.target = hit.message.id; path = [hit.message.sender] } label: { HitRow(hit: hit, name: bridge.shownName(hit.message.sender)) }
                            .buttonStyle(RowStyle()).arcRow()
                    }
                }
            }
            .arcList()
            .scrollDismissesKeyboard(.immediately)
            .toolbar(.hidden, for: .navigationBar)
            .modifier(PullToSync(on: sim.has(.history) && bridge.isConnected) { sim.syncHistory() })
            .task(id: search) {
                let wanted = search.trimmingCharacters(in: .whitespaces)
                guard wanted.count >= 2 else { hits = []; return }
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                let found = await bridge.searchTexts(wanted)
                if !Task.isCancelled { hits = found }
            }
            .problemAlert($problem, bridge: bridge)
            .deleteQuestion("Delete this conversation?", item: $deleting, onSIM: { row in bridge.canDeleteOnSIMPhone(bridge.thread(row.id).map(\.id)) }) { row, both in
                for item in outbox.items(for: row.id) { outbox.delete(item) }
                for item in later.items(for: row.id) { later.delete(item) }
                bridge.drafts = bridge.drafts.filter { PhoneEntry.threadKey($0.key) != row.id }
                problem = bridge.thread(row.id).isEmpty ? nil : bridge.deleteConversation(row.id, alsoOnSIMPhone: both)
            }
            .navigationDestination(for: String.self) { ConversationView(bridge: bridge, sim: sim, session: session, number: $0).id($0) }
        }
    }
}

/// The text a search result points at; the conversation shows it when it opens.
@MainActor enum TextJump { static var target: String? }

private struct ConversationRow: View {
    let row: MessagesListView.Conversation
    private var note: String? {
        switch row.unsent {
        case .failed: L("Not sent")
        case .unconfirmed: L("Not confirmed")
        case .sending: L("Sending…")
        case nil: row.draft ? L("Draft") : nil
        }
    }
    private var serious: Bool { row.unsent == .failed || row.unsent == .unconfirmed }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            PersonTile(name: row.name, number: row.number, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(row.name).font(.arc(.headline, row.unread > 0 ? .semibold : .medium)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                    if row.pinned { Image(systemName: "pin.fill").font(.system(size: 11)).foregroundStyle(ArcRingPalette.secondaryOnPage).accessibilityLabel(L("Pinned")) }
                    if row.muted { Image(systemName: "bell.slash.fill").font(.system(size: 11)).foregroundStyle(ArcRingPalette.secondaryOnPage).accessibilityLabel(L("Muted")) }
                    Spacer(minLength: 8)
                    Text(ArcFormat.when(row.date)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                }
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        if let note {
                            Text(note).font(.arc(.footnote, .semibold)).foregroundStyle(serious ? ArcRingPalette.redOnPage : ArcRingPalette.secondaryOnPage)
                        }
                        Text(TextPreview.line(row.preview)).font(.arc(.subheadline)).foregroundStyle(row.unread > 0 ? ArcRingPalette.textOnPage : ArcRingPalette.secondaryOnPage)
                            .lineLimit(note == nil ? 2 : 1).multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    if row.unread > 0 {
                        Text(ArcFormat.count(row.unread)).font(.arc(.caption, .semibold)).foregroundStyle(ArcRingPalette.textOnRed)
                            .padding(.horizontal, 6).frame(minWidth: 21, minHeight: 21).background(ArcRingPalette.redFill, in: Capsule())
                            .accessibilityLabel(L("%@ unread", String(row.unread)))
                    }
                }
            }
        }.padding(.vertical, 12).contentShape(Rectangle())
    }
}

private struct HitRow: View {
    let hit: TextHit
    let name: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.arc(.subheadline, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                Spacer(minLength: 8)
                Text(ArcFormat.when(hit.message.receivedAt)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
            }
            Text(hit.message.body).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(3).multilineTextAlignment(.leading)
        }.padding(.vertical, 11).contentShape(Rectangle())
    }
}

// MARK: - Deleting always asks, and says where

private struct DeleteQuestion<Item>: ViewModifier {
    let title: String
    @Binding var item: Item?
    let onSIM: (Item) -> Bool
    let run: (Item, Bool) -> Void
    func body(content: Content) -> some View {
        content.confirmationDialog(L(title), isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } }), titleVisibility: .visible, presenting: item) { item in
            Button(L("Only in ArcRing"), role: .destructive) { run(item, false) }
            if onSIM(item) { Button(L("Here and on the SIM phone"), role: .destructive) { run(item, true) } }
            Button(L("Cancel"), role: .cancel) {}
        }
    }
}

extension View {
    func deleteQuestion<Item>(_ title: String, item: Binding<Item?>, onSIM: @escaping (Item) -> Bool, run: @escaping (Item, Bool) -> Void) -> some View {
        modifier(DeleteQuestion(title: title, item: item, onSIM: onSIM, run: run))
    }
}

// MARK: - One conversation

struct ConversationView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    @ObservedObject var session: CallSession
    @ObservedObject private var outbox = Outbox.shared
    let number: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var editing = false
    @State private var showCard = false
    @State private var problem: String?
    @State private var limit = 150
    @State private var deletingText: RelayMessage?
    @State private var deletingAll: String?
    @State private var marked: String?
    @State private var export: String?
    @ObservedObject private var later = SendLater.shared
    @State private var finding = false
    @State private var find = ""
    @State private var findPlace = 0
    @State private var findTarget: String?
    @State private var choosingTime = false
    @State private var showLinks = false
    @FocusState private var typingFind: Bool
    @ObservedObject private var extras = ArcExtras.shared
    @FocusState private var typing: Bool

    init(bridge: BluetoothBridgeService, sim: SimFeatures, session: CallSession, number: String) {
        self.bridge = bridge
        self.sim = sim
        self.session = session
        self.number = number
    }

    private var key: String { PhoneEntry.threadKey(number) }
    private var name: String { bridge.shownName(number) }
    private var canReply: Bool { !PhoneEntry.digits(number).isEmpty && !(number.contains(where: \.isLetter) && !number.contains("@")) }
    private var draft: Binding<String> {
        Binding(get: { bridge.drafts[number, default: ""] }, set: { bridge.drafts[number] = $0 })
    }

    private func send() {
        let text = draft.wrappedValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Haptic.tap()
        if later.undoSeconds > 0, bridge.canSendSMS, !bridge.isSample { problem = later.add(text, to: number, at: Date().addingTimeInterval(Double(later.undoSeconds)), undo: true) }
        else { problem = outbox.send(text, to: number) }
        if problem == nil { bridge.drafts[number] = nil }       // from here on it is a bubble with its own state
    }

    private func sendLater(at date: Date) {
        let text = draft.wrappedValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        problem = later.add(text, to: number, at: date)
        if problem == nil { bridge.drafts[number] = nil; Haptic.success() }
    }

    /// Texts with the searched words, newest first.
    private var found: [String] {
        let words = TextIndex.fold(find).split(whereSeparator: \.isWhitespace).map(String.init)
        guard find.trimmingCharacters(in: .whitespaces).count >= 2, !words.isEmpty else { return [] }
        return bridge.thread(key).reversed().filter { message in
            let text = TextIndex.fold(message.body)
            return words.allSatisfy { text.contains($0) }
        }.map(\.id)
    }
    private func go(_ step: Int) {
        let list = found
        guard !list.isEmpty else { return }
        findPlace = ((findPlace + step) % list.count + list.count) % list.count
        findTarget = nil
        Task { @MainActor in findTarget = list[findPlace] }
    }
    private var findBar: some View {
        let list = found
        return HStack(spacing: 2) {
            TextField("", text: $find, prompt: Text(L("Search in this conversation")).foregroundStyle(ArcRingPalette.secondaryOnPage)).focused($typingFind)
                .font(.arc(.body)).foregroundStyle(ArcRingPalette.textOnPage).autocorrectionDisabled().submitLabel(.search).onSubmit { go(0) }
                .accessibilityLabel(L("Search in this conversation"))
            if find.trimmingCharacters(in: .whitespaces).count >= 2 {
                Text(list.isEmpty ? L("Nothing found") : L("%@ of %@", ArcFormat.count(min(findPlace, list.count - 1) + 1), ArcFormat.count(list.count))).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage).fixedSize()
                IconButton(icon: "chevron.up", label: "Older") { go(1) }
                IconButton(icon: "chevron.down", label: "Newer") { go(-1) }
            }
            IconButton(icon: "xmark", label: "Clear search") { finding = false; find = ""; findPlace = 0 }
        }.padding(.leading, 20).padding(.trailing, 8).frame(minHeight: 48).onAppear { typingFind = true }
    }

    var body: some View {
        let all = bridge.thread(key)
        let items = Array(all.suffix(limit))
        let unsent = outbox.items(for: key)
        let waiting = bridge.isSample ? [] : later.items(for: key)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 5) {
                    if all.count > items.count {
                        Button { limit += 300 } label: {
                            Text(L("Show earlier texts")).font(.arc(.subheadline, .semibold)).foregroundStyle(ArcRingPalette.textOnPage)
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(PressStyle())
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, message in
                        VStack(spacing: 0) {
                            if index == 0 || message.receivedAt.timeIntervalSince(items[index - 1].receivedAt) > 3600 {
                                Text(ArcFormat.moment(message.receivedAt)).font(.arc(.caption)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                                    .padding(.top, 18).padding(.bottom, 8)
                            }
                            Bubble(text: message.body, mine: message.outgoing == true, marked: marked == message.id)
                                .modifier(Pops(from: message.outgoing == true ? .bottomTrailing : .bottomLeading, on: Date().timeIntervalSince(message.receivedAt) < 4))
                                .contextMenu { actions(message) }
                        }
                    }
                    ForEach(unsent) { item in
                        UnsentBubble(item: item, retry: { problem = outbox.retry(item) }, delete: { outbox.delete(item) }).modifier(Pops(from: .bottomTrailing, on: Date().timeIntervalSince(item.date) < 4))
                    }
                    ForEach(waiting) { item in LaterBubble(item: item, bridge: bridge) { problem = $0 }.modifier(Pops(from: .bottomTrailing)) }
                    if all.isEmpty && unsent.isEmpty && waiting.isEmpty {
                        EmptyNote(title: L("No texts yet"), text: L("Your texts with %@ appear here.", name)).padding(.top, 20)
                    }
                    Color.clear.frame(height: 6).id("bottom")
                }.padding(.horizontal, 18).padding(.top, 8)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: all.count + unsent.count + waiting.count) { old, now in
                if now > old, marked == nil { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                markRead()
            }
            .onChange(of: typing) { _, now in
                guard now else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))       // after the keyboard is up
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onAppear { markRead() }
            .task { await jump(proxy) }
            .task(id: findTarget) { if let findTarget { TextJump.target = findTarget; await jump(proxy) } }
            .onChange(of: find) { findPlace = 0; go(0) }
            .onChange(of: scenePhase) { _, phase in if phase == .active { markRead() } }
        }
        .background(ArcBackground())
        .toolbar(.hidden, for: .navigationBar)
        .edgeBack { dismiss() }
        .safeAreaInset(edge: .top, spacing: 0) { VStack(spacing: 0) { header; if finding { findBar } }.background(Color(hex: ArcLook.now.page[0])) }
        .sheet(isPresented: $choosingTime) { TimeSheet { sendLater(at: $0) }.arcSurroundings() }
        .sheet(isPresented: $showLinks) { HandySheet { LinksPage(bridge: bridge, key: key) } }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .problemAlert($problem, bridge: bridge)
        .deleteQuestion("Delete this text?", item: $deletingText, onSIM: { bridge.canDeleteOnSIMPhone([$0.id]) }) { message, both in
            problem = bridge.deleteTexts([message.id], alsoOnSIMPhone: both)
        }
        .deleteQuestion("Delete this conversation?", item: $deletingAll, onSIM: { bridge.canDeleteOnSIMPhone(bridge.thread($0).map(\.id)) }) { key, both in
            for item in outbox.items(for: key) { outbox.delete(item) }
            for item in later.items(for: key) { later.delete(item) }
            bridge.drafts[number] = nil
            problem = bridge.thread(key).isEmpty ? nil : bridge.deleteConversation(key, alsoOnSIMPhone: both)
            if problem == nil { dismiss() }
        }
        .sheet(isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } })) { ExportSheet(name: name, text: export ?? "").arcSurroundings() }
        .sheet(isPresented: $editing) { ContactEditor(bridge: bridge, sim: sim, mode: .new(number: number)).arcSurroundings() }
        .sheet(isPresented: $showCard) { ContactSheet(bridge: bridge, sim: sim, entry: PhoneEntry(name: name, number: number), inConversation: true).arcSurroundings() }
    }

    /// A search result was tapped: show that text and mark it for a moment.
    private func jump(_ proxy: ScrollViewProxy) async {
        guard let target = TextJump.target else { proxy.scrollTo("bottom", anchor: .bottom); return }
        TextJump.target = nil
        let all = bridge.thread(key)
        guard let index = all.firstIndex(where: { $0.id == target }) else { return }
        limit = max(limit, all.count - index + 20)
        marked = target
        try? await Task.sleep(for: .milliseconds(250))
        proxy.scrollTo(target, anchor: .center)
        try? await Task.sleep(for: .seconds(2))
        withAnimation(.easeOut(duration: 0.3)) { marked = nil }
    }

    private func markRead() {
        if UIApplication.shared.applicationState == .active { ReadState.shared.markRead(bridge.thread(key)) }
    }

    @ViewBuilder private func actions(_ message: RelayMessage) -> some View {
        if message.outgoing != true, let code = CodeFinder.find(in: message.body) {
            Button { UIPasteboard.general.string = code } label: { Label(L("Copy code %@", ltr(code)), systemImage: "number") }
        }
        Button { UIPasteboard.general.string = message.body } label: { Label(L("Copy"), systemImage: "doc.on.doc") }
        Button { extras.toggleSaved(message) } label: { Label(L(extras.isSaved(message) ? "Remove from saved" : "Save"), systemImage: extras.isSaved(message) ? "bookmark.slash" : "bookmark") }
        RemindMenu(title: L("Answer %@", name), text: TextPreview.line(message.body), number: number) { problem = $0 }
        ShareLink(item: message.body) { Label(L("Share"), systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { deletingText = message } label: { Label(L("Delete"), systemImage: "trash") }
    }

    private var header: some View {
        HStack(spacing: 6) {
            IconButton(icon: "chevron.backward", label: "Back") { dismiss() }
            Button { showCard = true } label: {
                HStack(spacing: 11) {
                    PersonTile(name: name, number: number, size: 38)
                    Text(name).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(RowStyle()).accessibilityLabel(L("Details for %@", name))
            if canReply {
                IconButton(icon: "phone", label: "Call this person") { problem = bridge.placeCall(number) }
            }
            Menu {
                if bridge.displayName(number) == nil, canReply {
                    Button { editing = true } label: { Label(L("Add to contacts"), systemImage: "person.badge.plus") }
                }
                Button { UIPasteboard.general.string = PhoneNumbers.dialable(number) } label: { Label(L("Copy number"), systemImage: "doc.on.doc") }
                Button { extras.togglePinned(number) } label: { Label(L(extras.isPinned(number) ? "Unpin" : "Pin to the top"), systemImage: extras.isPinned(number) ? "pin.slash" : "pin") }
                Button { extras.toggleMuted(number) } label: { Label(L(extras.isMuted(number) ? "Unmute" : "Mute"), systemImage: extras.isMuted(number) ? "bell" : "bell.slash") }
                Button { finding = true } label: { Label(L("Search in this conversation"), systemImage: "magnifyingglass") }
                Button { showLinks = true } label: { Label(L("Links in texts"), systemImage: "link") }
                Button { export = ExportSheet.text(bridge.thread(key), name: name) } label: { Label(L("Share conversation"), systemImage: "square.and.arrow.up") }
                Button(role: .destructive) { deletingAll = key } label: { Label(L("Delete conversation"), systemImage: "trash") }
            } label: { IconFace(icon: "ellipsis") }.accessibilityLabel(L("More"))
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color(hex: ArcLook.now.page[0]).opacity(0.97).ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.hairlineOnPage).frame(height: 0.7) }
    }

    /// The glass again, now holding the text field.
    private var composer: some View {
        let text = draft.wrappedValue
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = !empty && bridge.canSendSMS && !bridge.isSending
        let parts = Self.parts(text)
        return VStack(alignment: .leading, spacing: 0) {
            CallStrip(session: session)
            if !canReply {
                Text(L("This sender can't receive replies.")).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnGlass)
                    .frame(maxWidth: .infinity, minHeight: 56)
            } else {
                if !bridge.canSendSMS {
                    Text(L(bridge.isSample ? "Sample phone. Nothing here is real." : "Not connected to the SIM phone, so nothing can be sent right now."))
                        .font(.arc(.footnote)).foregroundStyle(bridge.isSample ? ArcRingPalette.secondaryOnGlass : ArcRingPalette.redOnGlass)
                        .padding(.horizontal, 22).padding(.top, 12)
                }
                if typing, empty, !extras.replies.isEmpty { quickReplies }
                HStack(alignment: .bottom, spacing: 4) {
                    TextField("", text: draft, prompt: Text(L("Text message")).foregroundStyle(ArcRingPalette.secondaryOnGlass), axis: .vertical)
                        .lineLimit(1...6).focused($typing).font(.arc(.body))
                        .foregroundStyle(ArcRingPalette.textOnGlass).tint(ArcRingPalette.textOnGlass)      // tint = the caret: black on black otherwise
                        .padding(.vertical, 17).padding(.leading, 22)
                        .accessibilityLabel(L("Text message"))
                    if parts > 1 {
                        Text(L("%@ texts", ArcFormat.count(parts))).font(.arc(.caption)).foregroundStyle(ArcRingPalette.secondaryOnGlass).padding(.bottom, 20)
                    }
                    if !empty {
                        // A plain button: a tap must always send. Holding it offers the times.
                        Button(action: send) {
                            Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)).foregroundStyle(ArcRingPalette.textOnSilver)
                                .frame(width: 44, height: 36)
                                .background(ready ? ArcRingPalette.silverFill : ArcRingPalette.silverFillOff, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .frame(width: 56, height: 56).contentShape(Rectangle())
                        }.buttonStyle(PressStyle())
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contextMenu {
                            let calendar = Calendar.current, now = Date()
                            Section(L("Send later")) {
                                Button(L("In 1 hour")) { sendLater(at: now.addingTimeInterval(3600)) }
                                if let evening = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: now), evening > now { Button(L("This evening") + " " + ArcFormat.time(evening)) { sendLater(at: evening) } }
                                if let next = calendar.date(byAdding: .day, value: 1, to: now), let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: next) { Button(ArcFormat.ahead(morning)) { sendLater(at: morning) } }
                                Button(L("Choose a time…")) { choosingTime = true }
                            }
                        }
                        .accessibilityLabel(L("Send")).accessibilityHint(L("Hold to send it later")).transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .padding(.trailing, 10).contentShape(Rectangle()).onTapGesture { typing = true }
                .animation(.easeOut(duration: 0.15), value: empty)
            }
        }
        .glassSlab()
    }

    /// Puts the words in the text field; nothing is sent until H taps Send.
    private var quickReplies: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(extras.replies.enumerated()), id: \.offset) { _, text in
                    Button { draft.wrappedValue = text } label: {
                        Text(text).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(1)
                            .padding(.horizontal, 13).frame(minHeight: 40).background(ArcRingPalette.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }.buttonStyle(PressStyle())
                }
            }.padding(.horizontal, 16).padding(.top, 12)
        }
    }

    /// How many SMS the network makes of it: 160 plain letters each, or 70 with Persian or emoji.
    static func parts(_ text: String) -> Int {
        let count = text.utf16.count
        let plain = text.allSatisfy(\.isASCII)
        let one = plain ? 160 : 70, more = plain ? 153 : 67
        return count <= one ? 1 : Int((Double(count) / Double(more)).rounded(.up))
    }
}

/// Mine: black glass. Theirs: silver. Links can be tapped.
private struct Bubble: View {
    let text: String
    let mine: Bool
    var marked = false
    @State private var open = false

    /// First words of the text, or nil when it is shown whole: short, opened, found by a search, or it holds a code.
    private var closed: String? {
        guard !open, !marked, let short = TextPreview.short(text), CodeFinder.find(in: text) == nil else { return nil }
        return short
    }

    private var linked: AttributedString {
        var result = AttributedString(text)
        guard text.contains("."), let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let from = AttributedString.Index(range.lowerBound, within: result), let to = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[from..<to].link = url
            result[from..<to].swiftUI.underlineStyle = .single
        }
        return result
    }

    @AppStorage("arcRingTextSize") private var textSize = 17.0

    var body: some View {
        let ink = mine ? ArcRingPalette.mineInk : ArcRingPalette.textOnPage
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 56) }
            VStack(alignment: .leading, spacing: 6) {
                if let closed {
                    Text(closed).font(.arcText(textSize)).fixedSize(horizontal: false, vertical: true)
                    Text(L("Show all")).font(.arc(.footnote, .semibold)).opacity(0.75)
                } else {
                    Text(linked).font(.arcText(textSize)).tint(ink).fixedSize(horizontal: false, vertical: true)
                    if open { Text(L("Show less")).font(.arc(.footnote, .semibold)).opacity(0.75) }
                }
            }
                .foregroundStyle(ink)
                .padding(.horizontal, 15).padding(.vertical, 10)
                .background(mine ? AnyShapeStyle(ArcRingPalette.mine) : AnyShapeStyle(ArcRingPalette.bubbleOnPage), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(ArcRingPalette.redFill, lineWidth: marked ? 2 : 0))
                .contentShape(Rectangle())
                .onTapGesture { if open || closed != nil { withAnimation(.easeOut(duration: 0.2)) { open.toggle() } } }
                .accessibilityElement(children: .combine)
                .accessibilityLabel((mine ? L("You") + ": " : "") + text)
            if !mine { Spacer(minLength: 56) }
        }
    }
}

/// A text the SIM phone has not confirmed: its state is under it, and a failed one can be sent again.
private struct UnsentBubble: View {
    let item: Outbox.Item
    let retry: () -> Void
    let delete: () -> Void
    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Bubble(text: item.text, mine: true)
            if item.state == .sending {
                Text(L("Sending…")).font(.arc(.caption)).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 4)
            } else {
                Text(item.state == .failed ? L("Not sent.") + " " + L(item.reason) : L("No confirmation from the SIM phone. It may have been sent."))
                    .font(.arc(.caption)).foregroundStyle(ArcRingPalette.redOnPage).multilineTextAlignment(.trailing).padding(.top, 4)
                HStack(spacing: 4) {
                    action("Delete", color: ArcRingPalette.secondaryOnPage, run: delete)
                    action(item.state == .failed ? "Try again" : "Send again", color: ArcRingPalette.textOnPage, run: retry)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func action(_ title: String, color: Color, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(L(title)).font(.arc(.footnote, .semibold)).foregroundStyle(color)
                .padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

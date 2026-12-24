import SwiftUI
import AVFAudio

enum ArcTab: String, CaseIterable {
    case calls, contacts, messages, settings, keypad
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .calls: "phone.fill"
        case .contacts: "person.crop.circle.fill"
        case .messages: "message.fill"
        case .settings: "gearshape.fill"
        case .keypad: "circle.grid.3x3.fill"
        }
    }
}

struct HomeView: View {
    @StateObject private var bridge = BluetoothBridgeService.shared
    @StateObject private var session = CallSession()
    @ObservedObject private var readState = ReadState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboardUp = false
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("arcRingSelectedTab") private var selectedTab = ArcTab.keypad.rawValue
    @State private var messagePath: [String] = []
    @State private var pendingConversation: String?
    @State private var compose = false
    @State private var showConnect = false
    @State private var connectLater = false

    private var tab: ArcTab { ArcTab(rawValue: selectedTab) ?? .keypad }

    var body: some View {
        // above the pages, not over them: as an inset it covered the Back button of an open conversation
        VStack(spacing: 0) { CallReturnBar(session: session); screens }
            .background(GlassBackground())
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                session.refreshPresentation()
                session.refreshRoute()
            }
            .sheet(isPresented: $compose, onDismiss: openPending) {
                PeoplePicker(bridge: bridge, title: "New Message", verb: "Text", icon: "message.fill", surface: .page, choose: { number in
                    pendingConversation = number
                    compose = false
                    return nil
                }, cancel: { compose = false })
            }
            .tint(ArcRingPalette.textOnPage).preferredColorScheme(.light)
    }

    private func openPending() {
        guard let number = pendingConversation else { return }
        selectedTab = ArcTab.messages.rawValue
        messagePath = [number]
        pendingConversation = nil
    }

    private var screens: some View {
        ZStack {
            GlassBackground()
            switch tab {
            case .calls: CallsView(bridge: bridge)
            case .contacts: ContactDirectory(bridge: bridge)
            case .messages: MessagesListView(bridge: bridge, path: $messagePath, compose: $compose)
            case .settings: SettingsView(bridge: bridge)
            case .keypad: KeypadView(bridge: bridge) { selectedTab = ArcTab.settings.rawValue }
            }
            if showConnect && !bridge.isConnected && !connectLater {
                ConnectPopup(bridge: bridge) { connectLater = true }
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showConnect && !bridge.isConnected && !connectLater)
        .task(id: bridge.isConnected) {
            if bridge.isConnected { showConnect = false; connectLater = false; ConnectAttempt.shared.clearFailure(); return }
            try? await Task.sleep(for: .seconds(3))      // don't flash during a quick reconnect
            if !Task.isCancelled && !bridge.isConnected { showConnect = true }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Out of the way while typing: it used to ride up on top of the keyboard.
            if !keyboardUp, tab != .messages || messagePath.isEmpty {
                ArcTabBar(selected: $selectedTab, unread: bridge.messages.filter(readState.isUnread).count)
            }
        }
        .onAppear {
            session.attach(bridge)
            Outbox.shared.attach(bridge)
            readState.prepare(bridge.messages)
            bridge.start()
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await bridge.refreshDeviceContacts(requestAccess: bridge.shouldRequestContacts) }
            if scenePhase == .active { bridge.appBecameActive() }
            if scenePhase == .background {
                bridge.appWentToBackground()
                bridge.presentRingingCallInBackground()
            }
        }
        .onChange(of: bridge.notificationDestination, initial: true) { _, destination in
            guard let destination else { return }
            if destination == .recents, bridge.waitingCall != nil {
                session.minimized = false       // "Another call" was tapped: its notice and Decline are on the call screen
                bridge.notificationDestination = nil
                return
            }
            if session.live, !session.ringing { session.minimized = true }      // show what was tapped, not the call screen
            if destination == .recents {
                selectedTab = ArcTab.calls.rawValue
            } else if case let .message(number) = destination {
                if compose {
                    pendingConversation = number
                    compose = false
                } else {
                    selectedTab = ArcTab.messages.rawValue
                    messagePath = [number]
                }
            }
            bridge.notificationDestination = nil
        }
    }
}

// MARK: - Floating tab bar (Calls · Contacts · Messages · Settings) + round keypad button

struct ArcTabBar: View {
    @Binding var selected: String
    var unread = 0
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                ForEach([ArcTab.calls, .contacts, .messages, .settings], id: \.self) { item in
                    let on = selected == item.rawValue
                    Button { selected = item.rawValue } label: {
                        VStack(spacing: 4) {
                            Image(systemName: item.icon).font(.system(size: 20)).frame(height: 24)
                                .overlay(alignment: .topTrailing) {
                                    if item == .messages, unread > 0 {
                                        Text(unread > 99 ? "99+" : String(unread)).font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(ArcRingPalette.textOnRed).padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                            .background(ArcRingPalette.redFill, in: Capsule()).fixedSize().offset(x: 12, y: -5)
                                    }
                                }
                            Text(item.title).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(on ? ArcRingPalette.textOnCard : ArcRingPalette.secondaryOnCard)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(Capsule().fill(on ? ArcRingPalette.selectedOnCard : Color.clear))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel(item == .messages && unread > 0 ? "Messages, \(unread) unread" : item.title)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(5)
            .background(ArcRingPalette.carbon, in: Capsule())
            .overlay(Capsule().strokeBorder(ArcRingPalette.hairlineOnCard))
            let onKeypad = selected == ArcTab.keypad.rawValue
            Button { selected = ArcTab.keypad.rawValue } label: {
                Image(systemName: ArcTab.keypad.icon).font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(onKeypad ? ArcRingPalette.textOnCard : ArcRingPalette.secondaryOnCard)
                    .frame(width: 62, height: 62)
                    .background(Circle().fill(onKeypad ? ArcRingPalette.selectedOnCard : Color.clear).padding(5))
                    .background(ArcRingPalette.carbon, in: Circle())
                    .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
            }.buttonStyle(PressStyle()).accessibilityLabel("Keypad").accessibilityAddTraits(onKeypad ? .isSelected : [])
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 4)
    }
}

// MARK: - Keypad

struct KeypadView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var dialNumber = ""
    @State private var deleteRepeat: Task<Void, Never>?
    @State private var didRepeatDelete = false
    @State private var addingDialContact = false
    @State private var dialContactName = ""
    @State private var problem: String?
    let openSettings: () -> Void

    init(bridge: BluetoothBridgeService, openSettings: @escaping () -> Void) {
        self.bridge = bridge
        self.openSettings = openSettings
    }

    /// The ONE contact that best matches what's typed (number digits, or the letters on the keys: 2-2-6 = "Cam").
    private var suggestion: PhoneEntry? {
        PhoneEntry.digits(dialNumber).count >= 2 ? bridge.searchContacts(dialNumber).first : nil
    }

    private func highlighted(_ number: String) -> AttributedString {
        var text = AttributedString(number)
        text.foregroundColor = ArcRingPalette.secondaryOnCard
        let typed = PhoneEntry.digits(dialNumber)
        guard !typed.isEmpty else { return text }
        // highlight the typed digits inside the shown number (ignoring spaces/dashes)
        let chars = Array(number)
        let digitPositions = chars.indices.filter { chars[$0].isNumber }
        let digitsOnly = String(digitPositions.map { chars[$0] })
        for key in [typed, PhoneEntry.national(typed), String(PhoneEntry.national(typed).dropFirst())] where !key.isEmpty {
            guard let range = digitsOnly.range(of: key) else { continue }
            let start = digitsOnly.distance(from: digitsOnly.startIndex, to: range.lowerBound)
            let first = digitPositions[start], last = digitPositions[start + key.count - 1]
            if let lo = AttributedString.Index(String.Index(utf16Offset: first, in: number), within: text),
               let hi = AttributedString.Index(String.Index(utf16Offset: last + 1, in: number), within: text) {
                text[lo..<hi].foregroundColor = ArcRingPalette.textOnCard
                text[lo..<hi].font = .subheadline.weight(.bold)
            }
            break
        }
        return text
    }

    private func call(_ number: String) {
        guard !number.isEmpty else { problem = "Type a number first."; return }
        problem = bridge.placeCall(number)
    }

    private func enter(_ key: Character) {
        if dialNumber.count < 40 { dialNumber.append(key) }
    }

    var body: some View {
        GeometryReader { geometry in layout(height: geometry.size.height) }
            .ignoresSafeArea(.keyboard)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .problemAlert($problem, bridge: bridge)
            .alert("Add contact", isPresented: $addingDialContact) {
                TextField("Name", text: $dialContactName)
                Button("Save") {
                    let name = dialContactName.trimmingCharacters(in: .whitespacesAndNewlines)
                    bridge.mergeContacts([PhoneEntry(name: name.isEmpty ? dialNumber : name, number: dialNumber)])
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(dialNumber) }
    }

    /// Everything fits without clipping from a small iPhone up: the keys take what the rest leaves.
    private func layout(height: CGFloat) -> some View {
        let compact = height < 640
        let gap: CGFloat = compact ? 8 : 14
        let bottomKey: CGFloat = compact ? 54 : 66
        let rest: CGFloat = 52 + 62 + 6 + (compact ? 44 : 56) + bottomKey + 8 + gap * 5 + 12
        let keyHeight = min(66, max(44, (height - rest - 36) / 4))
        let match = suggestion
        return VStack(spacing: gap) {
            HStack {
                ConnectionChip(bridge: bridge, whenConnected: openSettings)
                Spacer()
                CircleIconButton(systemName: "person.crop.circle.badge.plus", label: "Add to contacts") {
                    dialContactName = bridge.displayName(dialNumber) ?? ""
                    addingDialContact = true
                }
                .disabled(PhoneEntry.digits(dialNumber).isEmpty)
                .opacity(PhoneEntry.digits(dialNumber).isEmpty ? 0.35 : 1)
            }.padding(.horizontal, 22).padding(.top, 8)
            Spacer(minLength: 0)
            VStack(spacing: 6) {
                Text(dialNumber.isEmpty ? " " : dialNumber)
                    .font(.system(size: compact ? 36 : 46, weight: .regular, design: .rounded).monospacedDigit())
                    .foregroundStyle(ArcRingPalette.textOnPage).minimumScaleFactor(0.4).lineLimit(1)
                    .accessibilityLabel(dialNumber.isEmpty ? "No number typed" : dialNumber)
                Group {
                    if let match {
                        HStack(spacing: 12) {
                            Button { dialNumber = match.dialableNumber } label: {
                                HStack(spacing: 12) {
                                    ContactMonogram(name: match.name, size: 40)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(match.name).font(.headline).foregroundStyle(ArcRingPalette.textOnCard).lineLimit(1)
                                        Text(highlighted(match.number)).font(.subheadline).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }.buttonStyle(PressStyle())
                            Button { call(match.dialableNumber) } label: {
                                Image(systemName: "phone.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnGreen)
                                    .frame(width: 44, height: 44).background(Circle().fill(ArcRingPalette.greenFill)).contentShape(Circle())
                            }.buttonStyle(PressStyle()).accessibilityLabel("Call \(match.name)")
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 62)
                        .background(ArcRingPalette.carbon, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .transition(.opacity)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: 62)
                .animation(.easeOut(duration: 0.15), value: match?.dialableNumber)
            }.padding(.horizontal, 24)
            Spacer(minLength: 0)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3), spacing: 12) {
                ForEach(Array("123456789*0#"), id: \.self) { key in
                    if key == "0" {
                        // Tap = 0, hold = +. Two separate gestures: as a button, the hold came before the 0 was typed.
                        keyFace(key, height: keyHeight)
                            .onTapGesture { enter("0") }
                            .onLongPressGesture(minimumDuration: 0.5) {
                                enter("+")
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("0").accessibilityAddTraits(.isButton)
                            .accessibilityAction { enter("0") }
                            .accessibilityAction(named: "Plus") { enter("+") }
                    } else {
                        Button { enter(key) } label: { keyFace(key, height: keyHeight) }
                            .buttonStyle(PressStyle()).accessibilityLabel(KeyLetters.spoken(key))
                    }
                }
            }.padding(.horizontal, 22)
            HStack(spacing: 14) {
                Button { call(dialNumber) } label: {
                    Image(systemName: "phone.fill").font(.system(size: 26, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnGreen)
                        .frame(maxWidth: .infinity, minHeight: bottomKey)
                        .background(ArcRingPalette.greenFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Call")
                Button { if !didRepeatDelete, !dialNumber.isEmpty { dialNumber.removeLast() } } label: {
                    Image(systemName: "delete.left").font(.system(size: 22, weight: .medium)).foregroundStyle(ArcRingPalette.textOnCard)
                        .frame(width: 96, height: bottomKey)
                        .background(ArcRingPalette.carbon, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(ArcRingPalette.hairlineOnCard))
                }
                .buttonStyle(PressStyle())
                .simultaneousGesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard deleteRepeat == nil else { return }
                        didRepeatDelete = false
                        deleteRepeat = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            while !Task.isCancelled, !dialNumber.isEmpty {
                                didRepeatDelete = true
                                dialNumber.removeLast()
                                try? await Task.sleep(for: .milliseconds(70))
                            }
                        }
                    }
                    .onEnded { _ in
                        deleteRepeat?.cancel()
                        deleteRepeat = nil
                        Task { @MainActor in
                            await Task.yield()
                            if deleteRepeat == nil { didRepeatDelete = false }
                        }
                    })
                .accessibilityLabel("Delete").accessibilityHint("Hold to delete repeatedly")
            }.padding(.horizontal, 22)
        }
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func keyFace(_ key: Character, height: CGFloat) -> some View {
        VStack(spacing: 0) {
            Text(String(key)).font(.system(size: height < 56 ? 26 : 34, weight: .regular, design: .rounded))
            Text(KeyLetters.map[key] ?? " ").font(.system(size: 10, weight: .semibold)).tracking(2)
                .foregroundStyle(ArcRingPalette.secondaryOnCard)
        }
        .foregroundStyle(ArcRingPalette.textOnCard)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .background(ArcRingPalette.carbon, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ArcRingPalette.hairlineOnCard))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// Green dot when the SIM phone is linked (tap: Settings). Red when not: tap to connect, with progress.
struct ConnectionChip: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var attempt = ConnectAttempt.shared
    let whenConnected: () -> Void

    init(bridge: BluetoothBridgeService, whenConnected: @escaping () -> Void) {
        self.bridge = bridge
        self.whenConnected = whenConnected
    }

    private var text: String {
        if bridge.isConnected { return "Connected" }
        if attempt.running { return "Connecting…" }
        return attempt.failure == nil ? "Not connected · tap to connect" : "No answer · tap to retry"
    }

    var body: some View {
        // Reconnecting a working link would cut it (and the call on it), so that is left to Settings.
        Button { if bridge.isConnected { whenConnected() } else { attempt.begin(bridge) } } label: {
            HStack(spacing: 8) {
                if attempt.running && !bridge.isConnected {
                    ProgressView().controlSize(.small).tint(ArcRingPalette.textOnCard)
                } else {
                    Circle().fill(bridge.isConnected ? ArcRingPalette.greenFill : ArcRingPalette.redOnCard).frame(width: 8, height: 8)
                }
                Text(text).font(.footnote.weight(.medium)).foregroundStyle(ArcRingPalette.textOnCard).lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 14).frame(minHeight: 44)
            .background(ArcRingPalette.carbon, in: Capsule())
            .overlay(Capsule().strokeBorder(ArcRingPalette.hairlineOnCard))
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityHint(bridge.isConnected ? "Opens Settings" : "Connects to the SIM phone")
    }
}

/// Shown whenever the SIM phone isn't connected: one big Connect button, its progress, and why it failed.
struct ConnectPopup: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var attempt = ConnectAttempt.shared
    let later: () -> Void

    init(bridge: BluetoothBridgeService, later: @escaping () -> Void) {
        self.bridge = bridge
        self.later = later
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 18) {
                Text(attempt.running ? "Connecting…" : "Not connected").font(.title2.weight(.bold)).foregroundStyle(ArcRingPalette.textOnCard)
                Text(attempt.running ? bridge.status : attempt.failure ?? bridge.status)
                    .font(.subheadline).foregroundStyle(!attempt.running && attempt.failure != nil ? ArcRingPalette.redOnCard : ArcRingPalette.secondaryOnCard)
                    .multilineTextAlignment(.center).lineLimit(8).minimumScaleFactor(0.8).frame(maxWidth: 280)
                Button { attempt.begin(bridge) } label: {
                    Group {
                        if attempt.running { ProgressView().controlSize(.large).tint(ArcRingPalette.textOnWhite) }
                        else { Text(attempt.failure == nil ? "Connect" : "Try again").font(.title2.weight(.heavy)).foregroundStyle(ArcRingPalette.textOnWhite) }
                    }
                    .frame(width: 150, height: 150)
                    .background(Circle().fill(ArcRingPalette.whiteFill))
                    .contentShape(Circle())
                }
                .buttonStyle(PressStyle()).disabled(attempt.running)
                .accessibilityLabel(attempt.running ? "Connecting" : "Connect")
                if attempt.failure == nil {
                    Text("Keep ArcRing Bridge open on the SIM phone, on the same Wi-Fi or its hotspot.")
                        .font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnCard).multilineTextAlignment(.center).frame(maxWidth: 270)
                } else if !attempt.running {
                    popupButton("Check permissions in iPhone Settings") { AppSettings.open() }
                }
                popupButton("Later", action: later)
            }
            .padding(.horizontal, 24).padding(.top, 26).padding(.bottom, 14)
            .background(RoundedRectangle(cornerRadius: 32).fill(ArcRingPalette.carbon))
            .overlay(RoundedRectangle(cornerRadius: 32).strokeBorder(ArcRingPalette.hairlineOnCard))
            .padding(20)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityAddTraits(.isModal)
    }

    private func popupButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.callout.weight(.medium)).foregroundStyle(ArcRingPalette.textOnCard)
                .padding(.horizontal, 16).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

// MARK: - Calls

struct CallsView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var filter = 0      // 0 all, 1 incoming, 2 outgoing
    @State private var info: PhoneEntry?
    @State private var problem: String?

    private var filterName: String { filter == 0 ? "All" : filter == 1 ? "Incoming" : "Outgoing" }
    private var calls: [RelayRecentCall] {
        bridge.recentCalls.filter { filter == 0 || (filter == 1 ? !$0.outgoing : $0.outgoing) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Spacer()
                    Menu {
                        Picker("Show", selection: $filter) {
                            Text("All").tag(0)
                            Text("Incoming").tag(1)
                            Text("Outgoing").tag(2)
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease").font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(ArcRingPalette.textOnCard).frame(width: 44, height: 44)
                            .background(ArcRingPalette.carbon, in: Circle())
                            .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
                    }.accessibilityLabel("Filter calls").accessibilityValue(filterName)
                }
                Text("Calls").font(.system(size: 34, weight: .bold)).foregroundStyle(ArcRingPalette.textOnPage)
                    .padding(.top, 6).padding(.bottom, 10).accessibilityAddTraits(.isHeader)
                if calls.isEmpty {
                    EmptyNote(title: ["No recent calls", "No incoming calls", "No outgoing calls"][filter],
                              text: "Calls through your SIM phone show up here.", icon: "phone")
                        .padding(.top, 60)
                }
                ForEach(calls) { call in
                    let name = bridge.displayName(call.number) ?? call.name ?? (call.number.isEmpty ? "Unknown caller" : call.number)
                    HStack(spacing: 8) {
                        Button { problem = bridge.placeCall(call.number) } label: {
                            HStack(spacing: 14) {
                                ContactMonogram(name: name, size: 50)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name).font(.headline).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                                    HStack(spacing: 4) {
                                        Image(systemName: call.outgoing ? "phone.arrow.up.right" : "phone.arrow.down.left").font(.caption)
                                        Text(call.outgoing ? "Outgoing" : "Incoming")
                                    }.font(.subheadline).foregroundStyle(ArcRingPalette.secondaryOnPage)
                                }
                                Spacer(minLength: 6)
                                Text(ArcFormat.when(call.date)).font(.subheadline).foregroundStyle(ArcRingPalette.secondaryOnPage)
                            }
                            .padding(.vertical, 12).contentShape(Rectangle())
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityElement(children: .combine).accessibilityHint("Calls this number")
                        Button { info = PhoneEntry(name: name, number: call.number) } label: {
                            Image(systemName: "info.circle").font(.title2).foregroundStyle(ArcRingPalette.textOnPage)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(PressStyle()).accessibilityLabel("Details for \(name)")
                    }
                    Divider().overlay(ArcRingPalette.hairlineOnPage).padding(.leading, 64)
                }
            }.padding(.horizontal, 20)
        }
        .problemAlert($problem, bridge: bridge)
        .sheet(item: $info) { entry in
            ContactSheet(bridge: bridge, entry: entry)
        }
    }
}

// MARK: - Messages list + conversation

struct MessagesListView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @Binding var path: [String]
    @Binding var compose: Bool
    @ObservedObject private var readState = ReadState.shared
    @ObservedObject private var outbox = Outbox.shared
    @State private var search = ""

    init(bridge: BluetoothBridgeService, path: Binding<[String]>, compose: Binding<Bool>) {
        self.bridge = bridge
        _path = path
        _compose = compose
    }

    private var conversations: [Conversation] {
        var groups: [String: [RelayMessage]] = [:]
        for message in bridge.messages { groups[PhoneEntry.threadKey(message.sender), default: []].append(message) }
        var unsent: [String: Outbox.Item] = [:]
        for item in outbox.items { unsent[PhoneEntry.threadKey(item.number)] = item }      // the newest one wins
        return Set(groups.keys).union(unsent.keys).compactMap { key -> Conversation? in
            let messages = groups[key] ?? []
            let last = messages.max { $0.receivedAt < $1.receivedAt }
            guard let number = last?.sender ?? unsent[key]?.number else { return nil }
            let name = bridge.displayName(number) ?? PhoneNumbers.pretty(number)
            if !search.isEmpty, !name.localizedCaseInsensitiveContains(search), !number.localizedCaseInsensitiveContains(search),
               !messages.contains(where: { $0.body.localizedCaseInsensitiveContains(search) }) { return nil }
            var row = Conversation(id: key, number: number, name: name, preview: last?.body ?? "", date: last?.receivedAt ?? .distantPast,
                                   unread: messages.filter(readState.isUnread).count, unsent: nil)
            if let item = unsent[key], item.date >= row.date || item.state != .sending {
                row.preview = item.text; row.date = max(row.date, item.date); row.unsent = item.state
            }
            return row
        }.sorted { $0.date > $1.date }
    }

    var body: some View {
        NavigationStack(path: $path) {
            let rows = conversations
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Messages").font(.system(size: 34, weight: .bold)).foregroundStyle(ArcRingPalette.textOnPage)
                            .lineLimit(1).minimumScaleFactor(0.7).accessibilityAddTraits(.isHeader)
                        Spacer()
                        CircleIconButton(systemName: "square.and.pencil", label: "New message") { compose = true }
                    }.padding(.top, 6)
                    SearchPill(text: $search, prompt: "Search").padding(.vertical, 12)
                    if rows.isEmpty {
                        EmptyNote(title: search.isEmpty ? "No conversations" : "No match",
                                  text: search.isEmpty ? "Texts to your SIM number appear here." : "No conversation contains “\(search)”.",
                                  icon: "message").padding(.top, 50)
                    }
                    ForEach(rows) { row in
                        MessageRow(row: row)
                        Divider().overlay(ArcRingPalette.hairlineOnPage).padding(.leading, 66)
                    }
                }.padding(.horizontal, 20)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(GlassBackground())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: String.self) { number in ConversationView(bridge: bridge, number: number).id(number) }
        }
    }
}

private struct Conversation: Identifiable {
    let id: String
    let number: String
    let name: String
    var preview: String
    var date: Date
    let unread: Int
    var unsent: Outbox.State?
}

private struct MessageRow: View {
    let row: Conversation
    private var note: String? {
        switch row.unsent {
        case .failed: "Not sent"
        case .unconfirmed: "Not confirmed"
        case .sending: "Sending…"
        case nil: nil
        }
    }
    var body: some View {
        NavigationLink(value: row.number) {
            HStack(spacing: 14) {
                ContactMonogram(name: row.name, size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(row.name).font(.headline.weight(row.unread > 0 ? .bold : .semibold)).foregroundStyle(ArcRingPalette.textOnPage).lineLimit(1)
                        Spacer()
                        Text(ArcFormat.when(row.date)).font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage).lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                            .accessibilityHidden(true)
                    }
                    if let note {
                        Text(note).font(.footnote.weight(.semibold))
                            .foregroundStyle(row.unsent == .sending ? ArcRingPalette.secondaryOnPage : ArcRingPalette.redOnPage)
                    }
                    HStack(alignment: .top) {
                        Text(row.preview).font(.subheadline).foregroundStyle(row.unread > 0 ? ArcRingPalette.textOnPage : ArcRingPalette.secondaryOnPage)
                            .lineLimit(2).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        if row.unread > 0 {
                            Text(String(row.unread)).font(.caption.weight(.bold)).foregroundStyle(ArcRingPalette.textOnRed)
                                .padding(.horizontal, 7).frame(minWidth: 22, minHeight: 22)
                                .background(ArcRingPalette.redFill, in: Capsule())
                                .accessibilityLabel("\(row.unread) unread")
                        }
                    }
                }
            }.padding(.vertical, 10).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

struct SearchPill: View {
    @Binding var text: String
    var prompt: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(ArcRingPalette.secondaryOnCard)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(ArcRingPalette.secondaryOnCard))
                .foregroundStyle(ArcRingPalette.textOnCard).tint(ArcRingPalette.textOnCard)      // tint = the caret: black on black otherwise
                .autocorrectionDisabled().submitLabel(.search).accessibilityLabel(prompt)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(ArcRingPalette.secondaryOnCard)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 16).padding(.trailing, text.isEmpty ? 16 : 2).frame(minHeight: 46)
        .background(ArcRingPalette.carbon, in: Capsule())
        .overlay(Capsule().strokeBorder(ArcRingPalette.hairlineOnCard))
    }
}

struct ConversationView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var outbox = Outbox.shared
    let number: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var adding = false
    @State private var contactName = ""
    @State private var showCard = false
    @State private var problem: String?
    @FocusState private var typing: Bool

    init(bridge: BluetoothBridgeService, number: String) {
        self.bridge = bridge
        self.number = number
    }

    private var key: String { PhoneEntry.threadKey(number) }
    private var name: String { bridge.displayName(number) ?? PhoneNumbers.pretty(number) }
    private var canReply: Bool { !PhoneEntry.digits(number).isEmpty && !(number.contains(where: \.isLetter) && !number.contains("@")) }
    private var thread: [RelayMessage] {
        let wanted = self.key
        return bridge.messages.filter { PhoneEntry.threadKey($0.sender) == wanted }.sorted { $0.receivedAt < $1.receivedAt }
    }
    private var draft: Binding<String> {
        Binding(get: { bridge.drafts[number, default: ""] }, set: { bridge.drafts[number] = $0 })
    }

    private func send() {
        let text = draft.wrappedValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        problem = outbox.send(text, to: number)
        if problem == nil { bridge.drafts[number] = nil }       // from here on it is a bubble with its own state
    }

    var body: some View {
        let items = thread
        let unsent = outbox.items(for: key)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, message in
                        VStack(spacing: 0) {
                            if index == 0 || message.receivedAt.timeIntervalSince(items[index - 1].receivedAt) > 3600 {
                                DayHeader(date: message.receivedAt).padding(.top, 14).padding(.bottom, 8)
                            }
                            Bubble(text: message.body, mine: message.outgoing == true)
                        }
                    }
                    ForEach(unsent) { item in
                        UnsentBubble(item: item, retry: { problem = outbox.retry(item) }, delete: { outbox.delete(item) })
                    }
                    if items.isEmpty && unsent.isEmpty {
                        EmptyNote(title: "No messages yet", text: "Your texts with \(name) appear here.", icon: "message").padding(.top, 60)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(.horizontal, 16).padding(.top, 8)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: items.count + unsent.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
                markRead()
            }
            .onChange(of: typing) { _, now in
                guard now else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))       // after the keyboard is up
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom); markRead() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { markRead() } }
        }
        .background(GlassBackground())
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .problemAlert($problem, bridge: bridge)
        .alert("Add contact", isPresented: $adding) {
            TextField("Name", text: $contactName)
            Button("Save") { bridge.mergeContacts([PhoneEntry(name: contactName.isEmpty ? number : contactName, number: number)]) }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showCard) { ContactSheet(bridge: bridge, entry: PhoneEntry(name: name, number: number)) }
    }

    private func markRead() {
        if UIApplication.shared.applicationState == .active { ReadState.shared.markRead(thread) }
    }

    private var header: some View {
        ZStack {
            HStack {
                CircleIconButton(systemName: "chevron.left", label: "Back") { dismiss() }
                Spacer()
                Menu {
                    Button { problem = bridge.placeCall(number) } label: { Label("Call", systemImage: "phone") }
                    if bridge.displayName(number) == nil, canReply {
                        Button { contactName = ""; adding = true } label: { Label("Add to contacts", systemImage: "person.badge.plus") }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnCard)
                        .frame(width: 44, height: 44).background(ArcRingPalette.carbon, in: Circle())
                        .overlay(Circle().strokeBorder(ArcRingPalette.hairlineOnCard))
                }.accessibilityLabel("More")
            }
            Button { showCard = true } label: {
                VStack(spacing: -6) {
                    ContactMonogram(name: name, size: 54)
                    HStack(spacing: 3) {
                        Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(ArcRingPalette.textOnCard).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(ArcRingPalette.carbon, in: Capsule())
                    .overlay(Capsule().strokeBorder(ArcRingPalette.hairlineOnCard))
                }
            }.buttonStyle(PressStyle()).padding(.horizontal, 56).accessibilityLabel("Details for \(name)")
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .background(ArcRingPalette.pageBar.ignoresSafeArea(edges: .top))
    }

    private var composer: some View {
        let text = draft.wrappedValue
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = !empty && bridge.canSendSMS && !bridge.isSending
        return VStack(alignment: .leading, spacing: 6) {
            if !canReply {
                Text("This sender can't receive replies.").font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                if !bridge.canSendSMS {
                    Text("Not connected to the SIM phone, so nothing can be sent right now.")
                        .font(.caption).foregroundStyle(ArcRingPalette.redOnPage).padding(.leading, 4)
                }
                HStack(alignment: .bottom, spacing: 0) {
                    TextField("", text: draft, prompt: Text("Text message").foregroundStyle(ArcRingPalette.secondaryOnCard), axis: .vertical)
                        .lineLimit(1...5).focused($typing)
                        .foregroundStyle(ArcRingPalette.textOnCard).tint(ArcRingPalette.textOnCard).padding(.vertical, 11).padding(.leading, 16)
                        .accessibilityLabel("Text message")
                    if !empty {
                        Button(action: send) {
                            Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(ArcRingPalette.textOnWhite)
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(ready ? ArcRingPalette.whiteFill : ArcRingPalette.whiteFillOff))
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(PressStyle()).accessibilityLabel("Send")
                    }
                }
                .frame(minHeight: 44)
                .background(ArcRingPalette.carbon, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ArcRingPalette.hairlineOnCard))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(ArcRingPalette.pageBar.ignoresSafeArea(edges: .bottom))
    }
}

private struct DayHeader: View {
    let date: Date
    var body: some View {
        let cal = Calendar.current
        let day = cal.isDateInToday(date) ? "Today" : cal.isDateInYesterday(date) ? "Yesterday"
            : date.formatted(.dateTime.weekday(.wide).month().day())
        return (Text(day).fontWeight(.semibold) + Text(" " + date.formatted(date: .omitted, time: .shortened)))
            .font(.caption).foregroundStyle(ArcRingPalette.secondaryOnPage)
    }
}

/// Mine: matte black with white text. Theirs: light grey with black text.
private struct Bubble: View {
    let text: String
    let mine: Bool
    var body: some View {
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 60) }
            Text(text).textSelection(.enabled)
                .foregroundStyle(mine ? ArcRingPalette.textOnCard : ArcRingPalette.textOnPage)
                .tint(mine ? ArcRingPalette.textOnCard : ArcRingPalette.textOnPage)          // selection handles
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 15).padding(.vertical, 10)
                .background(mine ? AnyShapeStyle(ArcRingPalette.carbon) : AnyShapeStyle(ArcRingPalette.bubbleOnPage), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .accessibilityLabel((mine ? "You: " : "") + text)
            if !mine { Spacer(minLength: 60) }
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
                Text("Sending…").font(.caption).foregroundStyle(ArcRingPalette.secondaryOnPage).padding(.top, 4)
            } else {
                Text(item.state == .failed ? "Not sent. \(item.reason)" : "No confirmation from the SIM phone. It may have been sent.")
                    .font(.caption).foregroundStyle(ArcRingPalette.redOnPage).multilineTextAlignment(.trailing).padding(.top, 4)
                HStack(spacing: 4) {
                    action("Delete", color: ArcRingPalette.secondaryOnPage, run: delete)
                    action(item.state == .failed ? "Try again" : "Send again", color: ArcRingPalette.textOnPage, run: retry)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func action(_ title: String, color: Color, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(color)
                .padding(.horizontal, 10).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var attempt = ConnectAttempt.shared
    @AppStorage("arcRingBridgeName") private var bridgeName = "SIM phone"
    @State private var codesAddress = ""
    @State private var codesProblem: String?
    @FocusState private var editingCodes: Bool

    init(bridge: BluetoothBridgeService) { self.bridge = bridge }

    private func saveCodesAddress() {
        codesProblem = bridge.setCodesAddress(codesAddress)
        if codesProblem == nil { codesAddress = bridge.codesAddress }
    }

    private var microphone: String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: "Allowed"
        case .denied: "Off"
        default: "Not asked yet"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Image("SkylineLogo").resizable().frame(width: 54, height: 54).clipShape(RoundedRectangle(cornerRadius: 13))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("ArcRing").font(.headline)
                            Text(bridge.status).font(.subheadline).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        }
                    }.padding(.vertical, 4)
                    if !bridge.isConnected, !attempt.running, let error = attempt.failure ?? bridge.connectionError {
                        Text(error).font(.footnote).foregroundStyle(ArcRingPalette.redOnPage)
                    }
                    if bridge.isConnected {
                        Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(ArcRingPalette.greenOnPage)
                    } else {
                        Button { attempt.begin(bridge) } label: {
                            HStack {
                                Label(attempt.running ? "Connecting…" : attempt.failure == nil ? "Connect" : "Try again",
                                      systemImage: "antenna.radiowaves.left.and.right")
                                Spacer()
                                if attempt.running { ProgressView().tint(ArcRingPalette.textOnPage) }
                            }.contentShape(Rectangle())
                        }
                    }
                }
                Section(header: FormHeader("SIM phone")) {
                    LabeledContent("Name on calls") {
                        TextField("", text: $bridgeName, prompt: Text("SIM phone").foregroundStyle(ArcRingPalette.secondaryOnPage))
                            .multilineTextAlignment(.trailing).submitLabel(.done).accessibilityLabel("Name on calls")
                    }
                    row("Calls and texts", bridge.canDial ? "Ready" : "Waiting for the SIM phone")
                    if let wake = bridge.lastWake {
                        row("Last Shortcut wake-up", wakeText(wake))
                    }
                    Toggle(isOn: $bridge.stayConnected) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Stay connected in the background")
                            Text("Calls and texts keep arriving after you leave the app. Uses more battery. Swiping the app away stops it until you open it again or the Shortcuts action \"Keep ArcRing connected\" runs.")
                                .font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage)
                        }
                    }.tint(ArcRingPalette.greenOnPage)
                }
                Section(header: FormHeader("Codes")) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Fill in codes automatically (experimental)")
                        Text("Off while empty. Forwards texts with a code to this iPhone as an iMessage, so the keyboard can offer the code. Only works if iMessage is active on the SIM phone with the SIM's own number. You can always use Copy Code in the notification.")
                            .font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    }
                    TextField("", text: $codesAddress, prompt: Text("iMessage e-mail address").foregroundStyle(ArcRingPalette.secondaryOnPage))
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.done).focused($editingCodes).onSubmit(saveCodesAddress)
                        .onAppear { if !editingCodes { codesAddress = bridge.codesAddress } }
                        .onChange(of: editingCodes) { _, editing in if !editing { saveCodesAddress() } }
                        .accessibilityLabel("iMessage e-mail address of this iPhone")
                    if let codesProblem {
                        Text(codesProblem).font(.footnote).foregroundStyle(ArcRingPalette.redOnPage)
                    } else if !bridge.codesStatus.isEmpty {
                        Text(bridge.codesStatus).font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    }
                }
                Section(header: FormHeader("Permissions")) {
                    row("Microphone", microphone)
                    row("iPhone contacts", bridge.hasDeviceContactAccess ? "Allowed" : "Off")
                    if !bridge.hasDeviceContactAccess {
                        Button("Allow iPhone contacts") {
                            if bridge.shouldRequestContacts { Task { await bridge.refreshDeviceContacts(requestAccess: true) } }
                            else { AppSettings.open() }
                        }
                    }
                    if !bridge.contactProgress.isEmpty { Text(bridge.contactProgress).font(.footnote).foregroundStyle(ArcRingPalette.secondaryOnPage) }
                    Button("Open iPhone Settings for ArcRing") { AppSettings.open() }
                }
                Section {
                    NavigationLink("Call diagnostics") { CallDiagnosticsView() }
                    row("Version", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
                }
            }
            .foregroundStyle(ArcRingPalette.textOnPage)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(GlassBackground())
            .navigationTitle("Settings")
        }
    }

    private func wakeText(_ wake: BluetoothBridgeService.WakeRecord) -> String {
        let when = wake.date.formatted(date: .abbreviated, time: .shortened)
        if !wake.connected { return "\(when): SIM phone not found" }
        return wake.staysAwake ? "\(when): connected" : "\(when): connected, but iOS did not let it stay awake"
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).foregroundStyle(ArcRingPalette.secondaryOnPage) }
    }
}

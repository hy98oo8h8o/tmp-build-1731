import SwiftUI
import AVFAudio

enum ArcTab: String, CaseIterable {
    case calls, contacts, keypad, messages, settings
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .calls: "clock"
        case .contacts: "person.2"
        case .keypad: "circle.grid.3x3.fill"
        case .messages: "text.bubble"
        case .settings: "slider.horizontal.3"
        }
    }
}

/// The white page, with the black glass resting on its bottom edge.
struct HomeView: View {
    @StateObject private var bridge = BluetoothBridgeService.shared
    @StateObject private var session = CallSession.shared
    @StateObject private var language = ArcLanguage.shared
    @StateObject private var dialer = Dialer()
    @StateObject private var looks = ArcLooks.shared
    @ObservedObject private var readState = ReadState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("arcRingSelectedTab") private var selectedTab = ArcTab.keypad.rawValue
    @State private var keyboardUp = false
    @State private var messagePath: [String] = []
    @State private var pendingConversation: String?
    @State private var compose = false
    @State private var quickPage: HandyPage?
    @State private var showConnect = false
    @State private var connectLater = false
    @State private var cover = LockWindow()

    private var tab: ArcTab { ArcTab(rawValue: selectedTab) ?? .keypad }
    private var connectOpen: Bool { showConnect && !bridge.isConnected && !bridge.isSample && !connectLater }
    /// The conversation has the text field in its own glass.
    private var inConversation: Bool { tab == .messages && !messagePath.isEmpty }

    var body: some View {
        screens
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in if !AppSheets.open { keyboardUp = true } }        // a sheet's keyboard must not take the keys (and their sheet) away
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
            .onChange(of: scenePhase, initial: true) { _, phase in
                cover.update(active: phase == .active, session: session)
                guard phase == .active else { return }
                session.refreshPresentation()
                session.refreshRoute()
            }
            .onReceive(AppLock.shared.$isLocked.receive(on: DispatchQueue.main)) { _ in cover.update(active: scenePhase == .active, session: session) }
            .sheet(isPresented: $compose, onDismiss: openPending) {
                PeoplePicker(bridge: bridge, title: "New Message", verb: "Text %@", icon: "text.bubble", surface: .page, choose: { number in
                    pendingConversation = number
                    compose = false
                    return nil
                }, cancel: { compose = false }).arcSurroundings()
            }
            .modifier(SimPhoneHost(sim: bridge.sim))
            .sheet(item: $quickPage) { item in HandySheet { item.page(bridge) } }
            .onReceive(QuickAction.shared.$wanted.receive(on: DispatchQueue.main)) { wanted in
                guard let wanted else { return }
                QuickAction.shared.wanted = nil
                if session.live, !session.ringing { session.minimized = true }
                compose = false; quickPage = nil
                AppSheets.close {
                    if wanted == QuickAction.keypad { selectedTab = ArcTab.keypad.rawValue }
                    else if wanted == QuickAction.text { compose = true }
                    else { quickPage = HandyPage(rawValue: wanted) }
                }
            }
            .tint(ArcRingPalette.accent).preferredColorScheme(ArcLook.now.scheme)
            .arcSurroundings()
    }

    private func openPending() {
        guard let number = pendingConversation else { return }
        selectedTab = ArcTab.messages.rawValue
        messagePath = [number]
        pendingConversation = nil
    }

    private var screens: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                Group {
                    switch tab {
                    case .calls: CallsView(bridge: bridge, sim: bridge.sim, openMessages: openMessages)
                    case .contacts: ContactDirectory(bridge: bridge, sim: bridge.sim)
                    case .messages: MessagesListView(bridge: bridge, sim: bridge.sim, session: session, path: $messagePath, compose: $compose)
                    case .settings: SettingsView(bridge: bridge, sim: bridge.sim)
                    case .keypad: KeypadPage(bridge: bridge, dialer: dialer, openSettings: { selectedTab = ArcTab.settings.rawValue }, openMessages: { messagePath = []; selectedTab = ArcTab.messages.rawValue })
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                .arrives().id("\(language.choice)" + looks.look.id + tab.rawValue)           // a new language builds the page again
                // Under the page, not over it: the last row of every page stays free. It sits low, next to the home indicator.
                dock(height: geometry.size.height).padding(.bottom, keyboardUp ? 0 : -min(16, max(0, geometry.safeAreaInsets.bottom - 16)))
            }
            .background(ArcBackground())
            // Pages scroll away under the clock: keep it readable.
            .overlay(alignment: .top) {
                Color.clear.frame(height: 0).background(Color(hex: looks.look.page[0]), ignoresSafeAreaEdges: .top).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay {
            if connectOpen { ConnectPanel(bridge: bridge) { connectLater = true }.zIndex(10) }
        }
        .animation(reduceMotion ? GlassState.fade : GlassState.motion, value: connectOpen)
        .task(id: bridge.isConnected) {
            if bridge.isConnected {
                if showConnect || connectLater { Haptic.success() }
                showConnect = false; connectLater = false; ConnectAttempt.shared.clearFailure()
                return
            }
            try? await Task.sleep(for: .seconds(3))      // don't flash during a quick reconnect
            if !Task.isCancelled && !bridge.isConnected { showConnect = true }
        }
        .onAppear {
            ArcFont.dressNavigationBars()
            looks.dressWindow()
            session.attach(bridge)
            Outbox.shared.attach(bridge)
            SendLater.shared.attach(bridge)
            readState.prepare(bridge.messages)
            bridge.start()
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await bridge.refreshDeviceContacts(requestAccess: bridge.shouldRequestContacts) }
            if scenePhase == .active { bridge.appBecameActive(); if session.call == nil, !keyboardUp, !inConversation, !AppSheets.open { looks.followPhone() } }
            if scenePhase == .background {
                SendLater.shared.leaving()
                bridge.appWentToBackground()
                bridge.presentRingingCallInBackground()
            }
        }
        .onChange(of: language.choice) { _, _ in QuickAction.offer() }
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
                    openMessages(number)
                }
            }
            bridge.notificationDestination = nil
        }
    }

    private func openMessages(_ number: String) {
        selectedTab = ArcTab.messages.rawValue
        messagePath = [number]
    }

    /// What the resting glass holds: a running call, a missing link, the keys, and always the five places to go.
    @ViewBuilder private func dock(height: CGFloat) -> some View {
        let folded = session.call != nil && session.minimized
        let strip: CGFloat = folded ? 56 : !bridge.isConnected || bridge.isSample ? 48 : 0
        if !inConversation, folded || !keyboardUp {
            VStack(spacing: 0) {
                if !keyboardUp, tab == .keypad {
                    DialKeys(bridge: bridge, dialer: dialer, height: height - strip).transition(.opacity)
                }
                VStack(spacing: 0) {
                    CallStrip(session: session)
                    if !folded, !bridge.isConnected || bridge.isSample { LinkStrip(bridge: bridge) }
                    if !keyboardUp { ArcTabBar(selected: $selectedTab, unread: bridge.unreadTexts) }
                }
                .glassSlab()
            }
            .id("\(language.choice)" + looks.look.id)
            .animation(reduceMotion ? GlassState.fade : GlassState.motion, value: tab == .keypad)
            .animation(reduceMotion ? GlassState.fade : GlassState.motion, value: folded)
            .animation(reduceMotion ? GlassState.fade : GlassState.motion, value: bridge.isConnected)
        }
    }
}

// MARK: - The five places

struct ArcTabBar: View {
    @Binding var selected: String
    var unread = 0
    @Namespace private var line
    @State private var taps: [ArcTab: Int] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 0) {
            ForEach(ArcTab.allCases, id: \.self) { item in
                let on = selected == item.rawValue
                Button { if !on { Haptic.key(); if !reduceMotion { taps[item, default: 0] += 1 } }; selected = item.rawValue } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon).font(.system(size: 20, weight: on ? .semibold : .regular)).frame(height: 24).symbolEffect(.bounce, value: taps[item, default: 0])
                            .overlay(alignment: .topTrailing) {
                                if item == .messages, unread > 0 {
                                    Text(unread > 99 ? ArcFormat.count(99) + "+" : ArcFormat.count(unread)).font(.arcFixed(11, .semibold))
                                        .foregroundStyle(ArcRingPalette.textOnRed).padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                        .background(ArcRingPalette.redFill, in: Capsule()).fixedSize().rolls(unread).offset(x: 13, y: -5)
                                }
                            }
                        Text(L(item.title)).font(.arcFixed(11, on ? .semibold : .medium)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(on ? ArcRingPalette.textOnGlass : ArcRingPalette.secondaryOnGlass)
                    .frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
                    .overlay(alignment: .top) {
                        if on { Rectangle().fill(ArcRingPalette.silver).frame(width: 26, height: 2).matchedGeometryEffect(id: "line", in: line) }
                    }
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel(item == .messages && unread > 0 ? L("Messages, %@ unread", String(unread)) : L(item.title))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 2)
        .animation(reduceMotion ? nil : GlassState.motion, value: selected)
    }
}

// MARK: - No link

/// One line on the glass while the SIM phone is away: what is going on, and a way to do something about it.
struct LinkStrip: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var attempt = ConnectAttempt.shared

    init(bridge: BluetoothBridgeService) { self.bridge = bridge }

    private var text: String {
        if bridge.isSample { return L("Sample phone. Nothing here is real.") }
        if attempt.running { return L("Connecting…") }
        return L(attempt.failure == nil ? "Not connected to the SIM phone" : "The SIM phone did not answer")
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(text).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(2).minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            if attempt.running, !bridge.isSample {
                ProgressView().tint(ArcRingPalette.textOnGlass).frame(width: 44, height: 44)
            } else {
                Button { if bridge.isSample { bridge.stopSample() } else { attempt.begin(bridge) } } label: {
                    Text(L(bridge.isSample ? "Leave" : attempt.failure == nil ? "Connect" : "Try again"))
                        .font(.arc(.subheadline, .semibold)).foregroundStyle(ArcRingPalette.textOnSilver).lineLimit(1)
                        .padding(.horizontal, 14).frame(minHeight: 34).background(ArcRingPalette.silverFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PressStyle())
            }
        }
        .padding(.horizontal, 20).padding(.top, 4)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .overlay(alignment: .bottom) { Rectangle().fill(ArcRingPalette.groove).frame(height: 0.7).padding(.horizontal, 20) }
    }
}

/// Rises once when the SIM phone can't be found: what to do, Connect, and why it failed.
struct ConnectPanel: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject private var attempt = ConnectAttempt.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var up = false
    let later: () -> Void

    init(bridge: BluetoothBridgeService, later: @escaping () -> Void) {
        self.bridge = bridge
        self.later = later
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35).ignoresSafeArea().accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(L(attempt.running ? "Connecting…" : "Not connected")).font(.arc(.title, .semibold)).foregroundStyle(ArcRingPalette.textOnGlass)
                    .accessibilityAddTraits(.isHeader)
                Text(attempt.running ? L(bridge.status) : attempt.failure ?? L("Open ArcRing Bridge on the SIM phone. Both phones need the same Wi-Fi, or this one its hotspot."))
                    .font(.arc(.body)).foregroundStyle(!attempt.running && attempt.failure != nil ? ArcRingPalette.redOnGlass : ArcRingPalette.secondaryOnGlass)
                    .lineLimit(8).minimumScaleFactor(0.8).fixedSize(horizontal: false, vertical: true)
                Button { attempt.begin(bridge) } label: {
                    Group {
                        if attempt.running { ProgressView().tint(ArcRingPalette.textOnSilver) }
                        else { Text(L(attempt.failure == nil ? "Connect" : "Try again")).font(.arc(.title3, .semibold)).foregroundStyle(ArcRingPalette.textOnSilver) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .background(ArcRingPalette.silverFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle()).disabled(attempt.running).padding(.top, 14)
                .accessibilityLabel(L(attempt.running ? "Connecting…" : "Connect"))
                HStack {
                    quiet("Later", action: later)
                    Spacer()
                    if attempt.failure != nil, !attempt.running { quiet("Check permissions") { AppSettings.open() } }
                    else if !attempt.running { quiet("Look around with a sample") { if bridge.startSample() == nil { later() } } }
                }
            }
            .padding(.horizontal, 24).padding(.top, 26).padding(.bottom, 8)
            .glassPanel()
            .offset(y: up || reduceMotion ? 0 : 480)
        }
        .transition(.opacity)
        .onAppear { withAnimation(GlassState.motion) { up = true } }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityAddTraits(.isModal)
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(L(title)).font(.arc(.callout, .medium)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(1).minimumScaleFactor(0.7)
                .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PressStyle())
    }
}

private extension View {
    /// The same slab, without being the place a call rises from.
    func glassPanel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).background {
            UnevenRoundedRectangle(topLeadingRadius: GlassState.corner, topTrailingRadius: GlassState.corner, style: .continuous)
                .fill(ArcRingPalette.glass).overlay(alignment: .top) { GlassRim() }.ignoresSafeArea(edges: .bottom)
        }.tint(ArcRingPalette.textOnGlass)
    }
}

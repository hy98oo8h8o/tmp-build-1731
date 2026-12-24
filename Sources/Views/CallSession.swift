import SwiftUI
import Combine
import AVFoundation

/// What the call screen shows, kept OUTSIDE the screen, so putting it away (chevron) and opening it again changes nothing.
/// The bridge owns the truth about the call; this mirrors it and adds what only the screen needs: the short
/// "Call ended" at the end, the typed keys, the audio choice and whether the screen is put away.
@MainActor
final class CallSession: ObservableObject {
    @Published private(set) var call: RelayCall?
    @Published private(set) var outgoing = false
    /// The SIM phone is really dialing (before this: still asking it to).
    @Published private(set) var dialConfirmed = false
    @Published private(set) var connectedAt: Date?
    @Published private(set) var answering = false
    @Published private(set) var endedReason: String?
    @Published private(set) var endedAt: Date?
    @Published private(set) var muted = false
    @Published private(set) var route = AudioRoutes.current()
    @Published private(set) var routes = AudioRoutes.options()
    /// The first call, on hold while Add Call shows the second one.
    @Published private(set) var heldCall: RelayCall?
    @Published private var wantedRoute: String?
    @Published var note = ""
    @Published var typed = ""
    /// H put the call screen away to use the rest of the app; the green bar brings it back.
    @Published var minimized = false { didSet { refreshPresentation() } }

    var live: Bool { call != nil && endedReason == nil }
    var connected: Bool { connectedAt != nil }
    var ringing: Bool { live && !outgoing && !connected }

    private weak var bridge: BluetoothBridgeService?
    private let window = CallWindow()
    private var bag = Set<AnyCancellable>()
    private var linger: Task<Void, Never>?

    func attach(_ bridge: BluetoothBridgeService) {
        guard self.bridge == nil else { return }
        self.bridge = bridge
        // objectWillChange fires before the change; one hop later every value of that step is in place.
        bridge.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.sync() }.store(in: &bag)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshRoute() }.store(in: &bag)
        sync()
    }

    func name(of call: RelayCall) -> String {
        call.callerName ?? bridge?.displayName(call.callerNumber) ?? call.callerNumber
    }

    // MARK: following the bridge

    /// Runs after every change in the bridge, so it only writes what is really different.
    private func sync() {
        guard let bridge else { return }
        guard let current = bridge.incomingCall else {
            if let shown = call, endedReason == nil { finish(reason(for: shown)) }
            return
        }
        if call?.id != current.id || endedReason != nil { begin(current) }
        if call != current { call = current }
        if dialConfirmed != bridge.dialConfirmed { dialConfirmed = bridge.dialConfirmed }
        if answering != bridge.isAnswering { answering = bridge.isAnswering }
        if muted != bridge.isMuted { muted = bridge.isMuted }
        if heldCall != bridge.heldCall { heldCall = bridge.heldCall }
        let wasConnected = connected
        let since = bridge.callConnectedAt ?? (bridge.activeCallID == current.id ? connectedAt ?? Date() : nil)
        if connectedAt != since { connectedAt = since }
        if connected, !wasConnected { didConnect(current) }
    }

    private func begin(_ new: RelayCall) {
        // The second call is over and the bridge shows the first one again: say why, and keep the screen as it is.
        let back = live && heldCall?.id == new.id
        let why = back ? call.map { reason(for: $0) } : nil
        linger?.cancel(); linger = nil
        endedReason = nil; endedAt = nil
        typed = ""; wantedRoute = nil; dialConfirmed = false; answering = false
        connectedAt = nil
        call = new
        outgoing = bridge?.outgoingCallID == new.id
        note = why.map { "\($0). You are back on this call." } ?? ""
        if !back { minimized = false }
        refreshRoute()
        refreshPresentation()
    }

    private func didConnect(_ current: RelayCall) {
        if outgoing, note.isEmpty { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        refreshPresentation()
        // The voice starts now and sets the audio up again: make sure a device picked while it was calling is still used.
        guard wantedRoute != nil else { return }
        Task { [weak self] in
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, self.live, self.call?.id == current.id, let wanted = self.wantedRoute else { return }
                self.refreshRoute()
                if wanted != self.route, let option = self.routes.first(where: { $0.id == wanted }) { AudioRoutes.select(option) }
            }
            self?.wantedRoute = nil
        }
    }

    /// In words, from the bridge's own reason. Reads this session's state from just before the end.
    private func reason(for shown: RelayCall) -> String {
        guard let bridge, bridge.endedCallID == shown.id, let how = bridge.lastCallEnding else { return "Call ended" }
        switch how {
        case .byUser: return ringing && !answering ? "Declined" : "Call ended"
        case .missed: return bridge.isConnected ? "Missed call" : "Lost the link to the SIM phone"
        case .elsewhere: return "Answered on the SIM phone"
        case .remote: return bridge.isConnected ? "Call ended" : "Lost the link to the SIM phone"
        case .failed:
            if answering { return "The SIM phone could not answer" }
            var status = bridge.lastSendStatus
            if status.hasSuffix(".") { status.removeLast() }
            return status.isEmpty || status.hasPrefix("Calling") || status.hasPrefix("Requesting") ? "Call failed" : status
        }
    }

    private func finish(_ reason: String) {
        // The bridge keeps trying to hang up; say so when the SIM phone can't have heard it yet.
        let unheard = bridge?.lastCallEnding == .byUser && bridge?.commandReady != true
        endedReason = reason
        endedAt = Date()
        answering = false
        heldCall = nil
        note = unheard ? "The SIM phone is not connected. It hangs up as soon as the link is back, or end the call there." : ""
        refreshPresentation()
        UIAccessibility.post(notification: .announcement, argument: unheard ? reason + ". " + note : reason)
        let short = !unheard && ["Call ended", "Declined"].contains(reason)
        linger?.cancel()
        linger = Task { [weak self] in
            try? await Task.sleep(for: .seconds(short ? 1.4 : 4))
            guard !Task.isCancelled else { return }
            self?.dismissEnded()
        }
    }

    /// After "Call ended": by itself, or at once when H taps the chevron.
    func dismissEnded() {
        guard endedReason != nil else { return }
        linger?.cancel(); linger = nil
        call = nil
        endedReason = nil; endedAt = nil; connectedAt = nil; note = ""; typed = ""
        muted = false; minimized = false
    }

    // MARK: buttons

    /// End / Decline. The screen changes at once; the bridge repeats the hang-up until the SIM phone has done it.
    func end() {
        guard let bridge, let shown = call, endedReason == nil else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if !bridge.sendCallAction(ringing ? "decline" : "hangup", callID: shown.id) {
            note = "That did not reach the SIM phone. Tap again, or end the call there."
        }
        sync()
    }

    func answer() {
        guard let bridge, let shown = call, ringing, !answering else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        note = bridge.sendCallAction("answer", callID: shown.id) ? "" : "That did not work. Answer on the SIM phone."
    }

    func declineWaiting() {
        guard let bridge, let waiting = bridge.waitingCall else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if !bridge.sendCallAction("decline", callID: waiting.id) { note = "The other call could not be declined." }
    }

    func toggleMute() {
        guard let bridge, live else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        bridge.setMuted(!bridge.isMuted)
        sync()
    }

    func press(_ key: Character) {
        guard let bridge, let shown = call, endedReason == nil else { return }
        if bridge.sendCallAction("dtmf:\(key)", callID: shown.id) {
            typed.append(key)
            note = ""
        } else {
            note = "Not connected to the SIM phone, so the tone was not sent."
        }
    }

    func select(_ option: AudioRoutes.Option) {
        note = ""
        wantedRoute = option.id
        AudioRoutes.select(option)
        guard connected else { return }          // applied (and checked) once the voice starts
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.live else { return }
            self.wantedRoute = nil
            self.refreshRoute()
            if self.route != option.id {
                let actual = self.routes.first { $0.id == self.route }?.name ?? "the current device"
                self.note = "Could not switch to \(option.name). Sound is on \(actual)."
            }
        }
    }

    /// What the Audio button shows: the real route, or the choice waiting for the call to connect.
    var shownRoute: String { connected ? route : (wantedRoute ?? route) }

    func refreshRoute() {
        routes = AudioRoutes.options()
        route = AudioRoutes.current()
        updateProximity()
    }

    // MARK: screen

    func refreshPresentation() {
        if call != nil, !minimized, let bridge {
            window.show(IncomingCallView(bridge: bridge, session: self))
        } else {
            window.hide()
        }
        updateProximity()
    }

    /// At the ear the screen turns off, so a cheek can't press End or Mute.
    private func updateProximity() {
        let wanted = live && !minimized && (connected || outgoing) && shownRoute == "iphone"
        if UIDevice.current.isProximityMonitoringEnabled != wanted { UIDevice.current.isProximityMonitoringEnabled = wanted }
    }
}

/// The call screen lives in its own window. As a cover of the main screen it could not appear while a sheet
/// (New Message, a contact card) was open, so a call could ring with nothing on the screen.
@MainActor
final class CallWindow {
    private var window: UIWindow?
    private weak var previousKey: UIWindow?

    func show<Content: View>(_ content: Content) {
        guard window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .black
        host.view.accessibilityViewIsModal = true
        let made = UIWindow(windowScene: scene)
        made.windowLevel = .normal + 1
        made.overrideUserInterfaceStyle = .dark         // the app itself is locked to light
        made.tintColor = .white
        made.rootViewController = host
        previousKey = scene.keyWindow
        previousKey?.endEditing(true)
        window = made
        made.alpha = 0
        made.makeKeyAndVisible()
        UIView.animate(withDuration: 0.2) { made.alpha = 1 }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    func hide() {
        guard let old = window else { return }
        window = nil
        old.isUserInteractionEnabled = false
        previousKey?.makeKey()
        UIView.animate(withDuration: 0.2, animations: { old.alpha = 0 }, completion: { _ in
            old.isHidden = true
            old.rootViewController = nil
        })
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
}

/// The bar at the top of the app while a call runs and its screen is put away.
struct CallReturnBar: View {
    @ObservedObject var session: CallSession
    var body: some View {
        if let call = session.call, session.minimized {
            Button { session.minimized = false } label: {
                HStack(spacing: 10) {
                    Image(systemName: session.live ? "phone.fill" : "phone.down.fill").font(.system(size: 16, weight: .semibold))
                    Text(session.name(of: call)).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                    CallStatusText(session: session).font(.subheadline.weight(.medium)).lineLimit(1)
                    if session.live { Image(systemName: "chevron.up").font(.system(size: 13, weight: .bold)) }
                }
                .foregroundStyle(session.live ? ArcRingPalette.textOnGreen : ArcRingPalette.textOnRed)
                .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 48)
                .background(session.live ? ArcRingPalette.greenFill : ArcRingPalette.redFill, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .padding(.horizontal, 16).padding(.vertical, 4)
            .accessibilityHint("Opens the call screen")
        }
    }
}

/// "Calling…", the running timer, "Call ended": one source for the call screen and the bar.
struct CallStatusText: View {
    @ObservedObject var session: CallSession
    var body: some View {
        if let reason = session.endedReason {
            if let from = session.connectedAt, let to = session.endedAt {
                Text("\(reason) · \(ArcFormat.duration(max(0, Int(to.timeIntervalSince(from)))))").monospacedDigit()
            } else {
                Text(reason)
            }
        } else if let from = session.connectedAt {
            TimelineView(.periodic(from: from, by: 1)) { context in
                Text(ArcFormat.duration(max(0, Int(context.date.timeIntervalSince(from))))).monospacedDigit()
            }
        } else if session.outgoing {
            Text(session.dialConfirmed ? "Calling…" : "Starting the call…")
        } else {
            Text(session.answering ? "Answering…" : "Incoming call")
        }
    }
}

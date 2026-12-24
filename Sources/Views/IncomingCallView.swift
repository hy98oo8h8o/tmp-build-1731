import SwiftUI
import UserNotifications
import AVFAudio

/// The black glass at full height, for every call: ringing, calling out, connected, ended.
/// All state lives in CallSession, so putting the screen away and reopening it changes nothing.
struct IncomingCallView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var session: CallSession
    @ObservedObject private var glass = GlassState.shared
    @ObservedObject private var photos = ContactPhotos.shared
    @AppStorage("arcRingBridgeName") private var bridgeName = "SIM phone"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    @State private var drag: CGFloat = 0
    @State private var quickReplies = false
    @State private var keypad = false
    @State private var addCall = false

    @ObservedObject private var looks = ArcLooks.shared

    init(bridge: BluetoothBridgeService, session: CallSession) {
        self.bridge = bridge
        self.session = session
    }

    var body: some View {
        ZStack {
            slab
            GeometryReader { geometry in
                if let call = session.call {
                    content(call, size: geometry.size)
                        .padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 14)
                }
            }
            .opacity(glass.isRisen ? 1 : 0)
        }
        .ignoresSafeArea(.keyboard)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .tint(ArcRingPalette.textOnGlass)
        .id(looks.look.id)
        .preferredColorScheme(.dark)
        .onAppear { session.refreshRoute() }
        .onChange(of: session.live) { _, live in
            if !live { keypad = false; addCall = false; quickReplies = false }
        }
        .onChange(of: session.call?.id) { _, _ in addCall = false; quickReplies = false; drag = 0 }
        // Answered in the iOS call banner while a finger was on our slider or the replies were open.
        .onChange(of: session.answering) { _, _ in quickReplies = false; drag = 0 }
        .onChange(of: session.connected) { _, _ in quickReplies = false; drag = 0 }
        .confirmationDialog(L("Reply with a message"), isPresented: $quickReplies, titleVisibility: .visible) {
            ForEach(Array(ArcExtras.shared.replies.prefix(8).enumerated()), id: \.offset) { _, text in
                Button(text) { quickReply(text) }
            }
            Button(L("Cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $addCall) { AddCallSheet(bridge: bridge).arcSurroundings() }
    }

    /// From where the glass rests on the page up to the top of the screen, and back.
    private var slab: some View {
        GeometryReader { screen in
            let low = min(glass.restTop, screen.size.height)
            let top = glass.isRisen || reduceMotion ? 0 : low
            let corner = glass.isRisen || reduceMotion ? 0 : GlassState.corner
            UnevenRoundedRectangle(topLeadingRadius: corner, topTrailingRadius: corner, style: .continuous)
                .fill(ArcRingPalette.glass)
                .overlay(alignment: .top) { GlassRim().opacity(glass.isRisen ? 0 : 1) }
                .frame(height: max(0, screen.size.height - top))
                .frame(maxHeight: .infinity, alignment: .bottom)
                .opacity(reduceMotion && !glass.isRisen ? 0 : 1)
        }
        .ignoresSafeArea()
    }

    private func content(_ call: RelayCall, size: CGSize) -> some View {
        let small = size.height < 640
        let showKeypad = keypad && session.live && !session.ringing
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                IconButton(icon: "chevron.down", label: "Back to the app", surface: .glass) {
                    if session.live { session.minimized = true } else { session.dismissEnded() }
                }.padding(.leading, -12)
                Spacer()
                Text(L("via %@", bridgeName.isEmpty || bridgeName == "SIM phone" ? L("SIM phone") : bridgeName))
                    .font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnGlass).lineLimit(1)
            }
            title(call, small: small, compact: showKeypad).padding(.top, showKeypad || small ? 2 : 28)
            notes(short: showKeypad)
            if showKeypad {
                Spacer(minLength: 8)
                keypadControls(size: size)
            } else {
                Spacer(minLength: 8)
                SilverLine(mode: session.ringing ? .ringing : session.live && session.connected ? .voices : .still, muted: session.muted)
                    .frame(height: small ? 60 : 110).padding(.horizontal, -24)
                Spacer(minLength: 8)
                if session.ringing { ringingControls(call, width: size.width - 48) }
                else if session.live { connectedControls(call, small: small) }
                else { Color.clear.frame(height: small ? 150 : 170) }            // the line and the name stay where they were
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showKeypad)
    }

    /// Like a title page: what is happening, who, and the number or the time.
    private func title(_ call: RelayCall, small: Bool, compact: Bool) -> some View {
        let name = session.name(of: call)
        let number = ltr(PhoneNumbers.pretty(call.callerNumber))
        let timing = session.connected && session.live
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: compact ? 0 : 4) {
                if !timing {
                    CallStatusText(session: session).font(.arc(.title3))
                        .foregroundStyle(session.endedReason == nil ? ArcRingPalette.secondaryOnGlass : ArcRingPalette.redOnGlass)
                }
                Text(name).font(compact ? .arc(.title2, .semibold) : .arcBig(small ? 38 : 46, .semibold)).foregroundStyle(ArcRingPalette.textOnGlass)
                    .lineLimit(compact ? 1 : 2).minimumScaleFactor(0.5).accessibilityAddTraits(.isHeader)
                if timing {
                    CallStatusText(session: session).font(compact ? .arc(.title3) : .arcBig(small ? 34 : 42, .light))
                        .foregroundStyle(ArcRingPalette.textOnGlass)
                } else if name != number, !call.callerNumber.isEmpty {
                    Text(number).font(.arc(.title3)).foregroundStyle(ArcRingPalette.secondaryOnGlass)
                }
                if !timing, !compact, let place = NumberPlace.line(call.callerNumber, bridge) { Text(place).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnGlass) }
            }
            Spacer(minLength: 0)
            if !compact, let photo = photos.photo(call.callerNumber) {
                Image(uiImage: photo).resizable().scaledToFill().frame(width: small ? 64 : 84, height: small ? 64 : 84)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous)).accessibilityHidden(true)
            }
        }
    }

    /// Everything H should know about this call, in words, right under the name.
    @ViewBuilder private func notes(short: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.live, let held = session.heldCall {
                Text(L("%@ is on hold", session.name(of: held))).foregroundStyle(ArcRingPalette.secondaryOnGlass)
            }
            if session.live, bridge.switchingCalls { Text(L("Changing calls…")).foregroundStyle(ArcRingPalette.secondaryOnGlass) }
            if session.live, !bridge.isConnected {
                Text(L("Link to the SIM phone lost. Reconnecting…")).foregroundStyle(ArcRingPalette.redOnGlass)
            }
            if !short, let call = session.call, !AppLock.shared.isLocked, case let about = ArcExtras.shared.note(call.callerNumber), !about.isEmpty {
                Text(about).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(2)
            }
            if !session.note.isEmpty { Text(session.note).foregroundStyle(ArcRingPalette.textOnGlass) }
            if session.live, session.connected, !short, AVAudioApplication.shared.recordPermission == .denied {
                Button { AppSettings.open() } label: {
                    Text(L("The microphone is off for ArcRing, so the caller can't hear you. Tap to turn it on."))
                        .underline().foregroundStyle(ArcRingPalette.redOnGlass).frame(minHeight: 44)
                }.buttonStyle(PressStyle())
            }
            if session.live, let waiting = bridge.waitingCall { waitingNote(waiting) }
        }
        .font(.arc(.subheadline)).multilineTextAlignment(.leading).lineLimit(short ? 2 : 5).minimumScaleFactor(0.8).padding(.top, 8)
    }

    private func waitingNote(_ waiting: RelayCall) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(bridge.canHoldAndAnswer ? L("%@ is calling too.", session.name(of: waiting))
                                         : L("%@ is calling too. It rings here when this call ends.", session.name(of: waiting)))
                .foregroundStyle(ArcRingPalette.textOnGlass)
            HStack(spacing: 10) {
                Button { session.declineWaiting() } label: {
                    smallAction("Decline", fill: ArcRingPalette.redFill, ink: ArcRingPalette.textOnRed)
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Decline the other call"))
                if bridge.canHoldAndAnswer {
                    Button { session.holdAndAnswer() } label: {
                        smallAction("Hold and answer", fill: ArcRingPalette.greenFill, ink: ArcRingPalette.textOnGreen)
                    }.buttonStyle(PressStyle()).disabled(bridge.switchingCalls)
                }
            }
        }.padding(.top, 6)
    }

    private func smallAction(_ title: String, fill: Color, ink: Color) -> some View {
        Text(L(title)).font(.arc(.subheadline, .semibold)).foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 16).frame(minHeight: 44).background(fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: ringing

    private func ringingControls(_ call: RelayCall, width: CGFloat) -> some View {
        VStack(spacing: 12) {
            CallBar {
                Button { remindLater(call) } label: { BarPart(title: L("Remind Me"), icon: "alarm", height: 76) }
                    .buttonStyle(PressStyle()).accessibilityLabel(L("Remind Me"))
                BarGroove()
                Button { offerReplies(call) } label: { BarPart(title: L("Message"), icon: "text.bubble", height: 76) }
                    .buttonStyle(PressStyle()).accessibilityLabel(L("Message"))
                Button { session.end() } label: {
                    BarPart(title: L("Decline"), icon: "phone.down.fill", fill: ArcRingPalette.redFill, ink: ArcRingPalette.textOnRed, height: 76)
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Decline"))
            }
            answerSlide(width: width)
        }
    }

    /// Slide the green end across, or just tap it.
    private func answerSlide(width: CGFloat) -> some View {
        let height: CGFloat = 78, grip: CGFloat = 96
        let travel = max(1, width - grip)
        let idle = !session.answering
        let way: CGFloat = direction == .rightToLeft ? -1 : 1
        return ZStack(alignment: .leading) {
            ArcRingPalette.raised
            Text(L(session.answering ? "Answering…" : "Slide to answer"))
                .font(.arc(.title3, .medium)).foregroundStyle(ArcRingPalette.textOnGlass).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity).padding(.leading, idle ? grip : 0)
                .opacity(1 - Double(drag / travel) * 0.9)
            if idle {
                ZStack(alignment: .trailing) {
                    ArcRingPalette.greenFill
                    Image(systemName: "phone.fill").font(.system(size: 27, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnGreen)
                        .keyframeAnimator(initialValue: CGFloat(0), repeating: !reduceMotion && drag == 0) { icon, x in icon.offset(x: x * way) } keyframes: { _ in
                            LinearKeyframe(0, duration: 1.5)
                            SpringKeyframe(12, duration: 0.22)
                            SpringKeyframe(0, duration: 0.6)
                        }
                        .frame(width: grip)
                }
                .frame(width: grip + drag)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard session.ringing, !session.answering else { return }
                        drag = min(travel, max(0, value.translation.width * way))
                    }
                    .onEnded { value in
                        let tapped = abs(value.translation.width) < 8 && abs(value.translation.height) < 8
                        if tapped || drag >= travel * 0.6 { session.answer() }
                        withAnimation(reduceMotion ? nil : GlassState.motion) { drag = 0 }
                    })
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(session.answering ? "Answering" : "Answer call"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { session.answer() }
    }

    // MARK: connected

    private func endPart(height: CGFloat) -> some View {
        Button { session.end() } label: {
            BarPart(title: L("End"), icon: "phone.down.fill", fill: ArcRingPalette.redFill, ink: ArcRingPalette.textOnRed, height: height)
        }.buttonStyle(PressStyle()).accessibilityLabel(L("End call"))
    }

    private func keypadControls(size: CGSize) -> some View {
        let key = min(74, max(44, (size.height - 300) / 4))
        return VStack(spacing: 12) {
            Text(session.typed.isEmpty ? " " : session.typed).font(.arcFixed(34, .light)).foregroundStyle(ArcRingPalette.textOnGlass)
                .lineLimit(1).truncationMode(.head).frame(maxWidth: .infinity).frame(height: 42)
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityLabel(session.typed.isEmpty ? L("Nothing typed") : session.typed)
            KeySheet(keyHeight: key) { session.press($0) }
            CallBar {
                Button { keypad = false } label: { BarPart(title: L("Hide"), icon: "chevron.down", height: 72) }
                    .buttonStyle(PressStyle()).accessibilityLabel(L("Hide keypad"))
                endPart(height: 72)
                // Tones already sent to the call can't be taken back; this tidies what you see.
                Button { if !session.typed.isEmpty { session.typed.removeLast() } } label: {
                    BarPart(title: L("Delete"), icon: "delete.left", height: 72)
                }
                .buttonStyle(PressStyle())
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in session.typed = "" })
                .disabled(session.typed.isEmpty)
                .accessibilityLabel(L("Delete")).accessibilityHint(L("Hold to clear all"))
            }
        }
    }

    private func connectedControls(_ call: RelayCall, small: Bool) -> some View {
        let shown = session.routes.first { $0.id == session.shownRoute }
        let plain = session.shownRoute == "iphone"
        let height: CGFloat = small ? 78 : 90
        return VStack(spacing: small ? 8 : 14) {
            HStack(spacing: 0) {
                QuietButton(title: "Keypad", icon: "circle.grid.3x3.fill") { keypad = true }
                if session.heldCall != nil {
                    if bridge.canSwap { QuietButton(title: "Swap", icon: "arrow.left.arrow.right") { session.swap() }.disabled(bridge.switchingCalls) }
                } else if bridge.waitingCall == nil {
                    QuietButton(title: "Add Call", icon: "plus") { openAddCall() }
                }
                Menu {
                    Button { offerReplies(call) } label: { Label(L("Send a message"), systemImage: "text.bubble") }
                    Button { session.minimized = true } label: { Label(L("Back to the app"), systemImage: "chevron.down") }
                } label: { QuietLabel(title: L("More"), icon: "ellipsis") }
                    .accessibilityLabel(L("More"))
            }
            // The three that matter, next to each other where the thumb is.
            CallBar {
                Button { session.toggleMute() } label: {
                    BarPart(title: L(session.muted ? "Muted" : "Mute"), icon: session.muted ? "mic.slash.fill" : "mic.fill",
                            fill: session.muted ? ArcRingPalette.silverFill : .clear,
                            ink: session.muted ? ArcRingPalette.textOnSilver : ArcRingPalette.textOnGlass, height: height)
                }.buttonStyle(PressStyle()).accessibilityLabel(L("Mute")).accessibilityValue(L(session.muted ? "On" : "Off"))
                endPart(height: height)
                // Always a menu with iPhone (earpiece), Speaker, and every connected Bluetooth or wired device.
                Menu {
                    ForEach(session.routes) { option in
                        Button { session.select(option) } label: {
                            Label(L(option.name), systemImage: option.id == session.shownRoute ? "checkmark" : option.icon)
                        }
                    }
                } label: {
                    BarPart(title: plain ? L("Audio") : L(shown?.name ?? "Audio"), icon: plain ? "speaker.wave.2.fill" : shown?.icon ?? "speaker.wave.2.fill",
                            fill: plain ? .clear : ArcRingPalette.silverFill,
                            ink: plain ? ArcRingPalette.textOnGlass : ArcRingPalette.textOnSilver, height: height)
                }
                .accessibilityLabel(L("Audio")).accessibilityValue(L(shown?.name ?? "iPhone"))
            }
        }
    }

    /// Contacts are behind the app lock; answering and ending never are.
    private func openAddCall() {
        guard AppLock.shared.isLocked else { addCall = true; return }
        Task {
            if let problem = await AppLock.shared.unlock() { session.note = L(problem) } else if session.live { addCall = true }
        }
    }

    // MARK: actions

    private func offerReplies(_ call: RelayCall) {
        if PhoneEntry.digits(call.callerNumber).isEmpty { session.note = L("This caller hides their number, so there is nobody to text.") }
        else if !bridge.canSendSMS { session.note = L("Not connected to the SIM phone, so no text can be sent.") }
        else { quickReplies = true }
    }

    private func quickReply(_ text: String) {
        guard let call = session.call else { return }
        if let problem = Outbox.shared.send(text, to: call.callerNumber) { session.note = L(problem); return }
        if session.ringing { session.end() } else { session.note = L("Sending your text. You can follow it in Messages.") }
    }

    private func stillRinging(_ call: RelayCall) -> Bool { session.ringing && !session.answering && session.call?.id == call.id }

    private func remindLater(_ call: RelayCall) {
        let content = UNMutableNotificationContent()
        content.title = L("Call back %@", session.name(of: call))
        content.body = call.callerNumber
        content.sound = .default
        content.userInfo = ["call": call.id, "at": Date().addingTimeInterval(3600).timeIntervalSince1970]
        let request = UNNotificationRequest(identifier: "remind-\(call.id)", content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3600, repeats: false))
        Task { @MainActor in
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            // The question can take a moment: the call may have been answered in the iOS banner, or be another one by now.
            guard stillRinging(call) else { return }
            guard status == .authorized || status == .provisional else {
                session.note = L("Notifications are off for ArcRing, so it can't remind you. The call is still ringing.")
                return
            }
            do { try await UNUserNotificationCenter.current().add(request) }
            catch { session.note = L("The reminder could not be saved. The call is still ringing."); return }
            if stillRinging(call) { session.end() }
        }
    }
}

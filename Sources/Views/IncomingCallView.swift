import SwiftUI
import UserNotifications
import AVFAudio

/// Full-screen call UI for every call: ringing (slide to answer), calling out, connected, ended.
/// All state lives in CallSession, so putting the screen away and reopening it changes nothing.
struct IncomingCallView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var session: CallSession
    @AppStorage("arcRingBridgeName") private var bridgeName = "SIM phone"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: CGFloat = 0
    @State private var quickReplies = false
    @State private var keypad = false
    @State private var addCall = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                GlassBackground(surface: .call)
                if let call = session.call {
                    content(call, size: geometry.size)
                        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 20)
                }
            }
        }
        .ignoresSafeArea(.keyboard)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .tint(ArcRingPalette.textOnCard)
        .preferredColorScheme(.dark)
        .onAppear { session.refreshRoute() }
        .onChange(of: session.live) { _, live in
            if !live { keypad = false; addCall = false; quickReplies = false }
        }
        .onChange(of: session.call?.id) { _, _ in addCall = false; quickReplies = false; drag = 0 }
        // Answered in the iOS call banner while a finger was on our slider or the replies were open.
        .onChange(of: session.answering) { _, _ in quickReplies = false; drag = 0 }
        .onChange(of: session.connected) { _, _ in quickReplies = false; drag = 0 }
        .confirmationDialog("Reply with a message", isPresented: $quickReplies, titleVisibility: .visible) {
            ForEach(["Can't talk right now.", "I'll call you back.", "On my way.", "Text me please."], id: \.self) { text in
                Button(text) { quickReply(text) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $addCall) { AddCallSheet(bridge: bridge) }
    }

    private func content(_ call: RelayCall, size: CGSize) -> some View {
        let name = session.name(of: call)
        let small = size.height < 700
        let showKeypad = keypad && session.live && !session.ringing
        return VStack(spacing: 0) {
            HStack {
                CircleIconButton(systemName: "chevron.down", label: "Back to the app") {
                    if session.live { session.minimized = true } else { session.dismissEnded() }
                }
                Spacer()
                BridgePill(name: bridgeName.isEmpty ? "SIM phone" : bridgeName)
            }
            if !showKeypad {
                Spacer(minLength: 8)
                ContactMonogram(name: name, size: small ? 80 : 118)
            }
            Text(name).font(.system(size: showKeypad ? 22 : 32, weight: .bold)).foregroundStyle(ArcRingPalette.textOnCard)
                .multilineTextAlignment(.center).lineLimit(showKeypad ? 1 : 2).minimumScaleFactor(0.6)
                .padding(.top, showKeypad ? 4 : 18)
            CallStatusText(session: session).font(showKeypad ? .body : .title3)
                .foregroundStyle(session.endedReason == nil ? ArcRingPalette.secondaryOnCard : ArcRingPalette.redOnCard)
                .multilineTextAlignment(.center).padding(.top, 4)
            if session.ringing, name != call.callerNumber {
                Text(call.callerNumber).font(.subheadline).foregroundStyle(ArcRingPalette.secondaryOnCard).padding(.top, 2)
            }
            notes(short: showKeypad)
            Spacer(minLength: 8)
            if !session.live {
                Color.clear.frame(height: 1)
            } else if session.ringing {
                ringingControls(call, width: size.width - 48)
            } else if showKeypad {
                keypadControls(size: size)
            } else {
                connectedControls(call, button: min(84, (size.width - 48) / 3 - 10, size.height < 600 ? 70 : 84))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Everything H should know about this call, in words, right under the name.
    @ViewBuilder private func notes(short: Bool) -> some View {
        VStack(spacing: 6) {
            if session.live, let held = session.heldCall { Text("\(session.name(of: held)) is on hold").foregroundStyle(ArcRingPalette.secondaryOnCard) }
            if session.live, !bridge.isConnected {
                Text("Link to the SIM phone lost. Reconnecting…").foregroundStyle(ArcRingPalette.redOnCard)
            }
            if !session.note.isEmpty { Text(session.note).foregroundStyle(ArcRingPalette.textOnCard) }
            if session.live, session.connected, !short, AVAudioApplication.shared.recordPermission == .denied {
                Button { AppSettings.open() } label: {
                    Text("The microphone is off for ArcRing, so the caller can't hear you. Tap to turn it on.")
                        .underline().foregroundStyle(ArcRingPalette.redOnCard).frame(minHeight: 44)
                }.buttonStyle(PressStyle())
            }
            if session.live, let waiting = bridge.waitingCall {
                HStack(spacing: 12) {
                    Text("\(session.name(of: waiting)) is calling too. It rings here when this call ends.")
                        .foregroundStyle(ArcRingPalette.textOnCard).multilineTextAlignment(.leading)
                    Button { session.declineWaiting() } label: {
                        Text("Decline").font(.footnote.weight(.semibold)).foregroundStyle(ArcRingPalette.textOnRed)
                            .padding(.horizontal, 14).frame(minHeight: 44).background(ArcRingPalette.redFill, in: Capsule())
                    }.buttonStyle(PressStyle()).accessibilityLabel("Decline the other call")
                }
                .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 6)
                .background(ArcRingPalette.control, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
        }
        .font(.footnote).multilineTextAlignment(.center).lineLimit(short ? 2 : 5).minimumScaleFactor(0.8).padding(.top, 6)
    }

    // MARK: ringing

    private func ringingControls(_ call: RelayCall, width: CGFloat) -> some View {
        VStack(spacing: 28) {
            HStack(alignment: .top, spacing: 24) {
                CallControlButton(title: "Remind Me", systemName: "alarm", size: 62) { remindLater(call) }
                CallControlButton(title: "Message", systemName: "message.fill", size: 62) { offerReplies(call) }
                CallControlButton(title: "Decline", systemName: "phone.down.fill",
                                  fill: AnyShapeStyle(ArcRingPalette.redFill), size: 62) { session.end() }
            }
            slideToAnswer(width: width)
        }
    }

    private func slideToAnswer(width: CGFloat) -> some View {
        let knob: CGFloat = 66
        let travel = max(1, width - knob - 12)
        let idle = !session.answering
        return ZStack(alignment: .leading) {
            Capsule().fill(ArcRingPalette.control)
            Text(session.answering ? "Answering…" : "Slide to answer")
                .font(.title3).foregroundStyle(ArcRingPalette.textOnCard).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity).padding(.leading, idle ? knob * 0.8 : 0)
                .opacity(1 - Double(drag / travel) * 0.9)
            if idle {
                Image(systemName: "phone.fill").font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(ArcRingPalette.textOnGreen).frame(width: knob, height: knob)
                    .background(Circle().fill(ArcRingPalette.greenFill))
                    .padding(6).offset(x: drag)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard session.ringing, !session.answering else { return }
                            drag = min(travel, max(0, value.translation.width))
                        }
                        .onEnded { _ in
                            if drag >= travel * 0.75 { session.answer() }
                            withAnimation(reduceMotion ? nil : .spring()) { drag = 0 }
                        })
            }
        }
        .frame(height: knob + 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.answering ? "Answering" : "Answer call")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { session.answer() }
    }

    // MARK: connected

    // Same layout as the iPhone's Phone app: Audio / Add call / Mute, More / End / Keypad.
    private func endButton(size: CGFloat) -> some View {
        Button { session.end() } label: {
            Image(systemName: "phone.down.fill").font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(ArcRingPalette.textOnRed)
                .frame(width: size, height: size)
                .background(Circle().fill(ArcRingPalette.redFill))
                .contentShape(Circle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("End call")
    }

    private func keypadControls(size: CGSize) -> some View {
        // header, name, timer and the typed line take about 210 pt; the rest is five rows of keys
        let height = (size.height - 210 - 6 * 12) / 5
        let key = min(84, max(48, min(height, (size.width - 48 - 24) / 3)))
        return VStack(spacing: 12) {
            Text(session.typed.isEmpty ? " " : session.typed).font(.system(size: 28).monospacedDigit()).foregroundStyle(ArcRingPalette.textOnCard)
                .lineLimit(1).truncationMode(.head).frame(height: 34)
                .accessibilityLabel(session.typed.isEmpty ? "Nothing typed" : session.typed)
            InCallKeypad(keySize: key) { session.press($0) }
            HStack(spacing: 12) {
                Button { keypad = false } label: {
                    Text("Hide").font(.system(size: 17, weight: .medium)).foregroundStyle(ArcRingPalette.textOnCard)
                        .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                }.buttonStyle(PressStyle()).accessibilityLabel("Hide keypad")
                endButton(size: key).frame(maxWidth: .infinity)
                // Tones already sent to the call can't be taken back; this tidies what you see.
                Button { if !session.typed.isEmpty { session.typed.removeLast() } } label: {
                    Image(systemName: "delete.left").font(.system(size: 24, weight: .medium)).foregroundStyle(ArcRingPalette.textOnCard)
                        .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in session.typed = "" })
                .opacity(session.typed.isEmpty ? 0.35 : 1)
                .accessibilityLabel("Delete").accessibilityHint("Hold to clear all")
            }
        }
    }

    private func connectedControls(_ call: RelayCall, button: CGFloat) -> some View {
        let routeIcon = session.routes.first { $0.id == session.shownRoute }?.icon ?? "iphone"
        let routeName = session.routes.first { $0.id == session.shownRoute }?.name ?? "iPhone"
        return VStack(spacing: 22) {
            HStack(alignment: .top, spacing: 0) {
                // Audio: always a menu with iPhone (earpiece), Speaker, and every connected Bluetooth / wired device.
                Menu {
                    ForEach(session.routes) { option in
                        Button { session.select(option) } label: {
                            Label(option.name, systemImage: option.id == session.shownRoute ? "checkmark" : option.icon)
                        }
                    }
                } label: {
                    InCallLabel(title: session.shownRoute == "iphone" ? "Audio" : routeName, icon: routeIcon,
                                on: session.shownRoute != "iphone", size: button)
                }
                .accessibilityLabel("Audio").accessibilityValue(routeName)
                InCallButton(title: "Add Call", icon: "plus", size: button) { addCall = true }
                InCallButton(title: session.muted ? "Muted" : "Mute", icon: "mic.slash.fill", on: session.muted, size: button) { session.toggleMute() }
                    .accessibilityLabel("Mute").accessibilityValue(session.muted ? "On" : "Off")
            }
            HStack(alignment: .top, spacing: 0) {
                Menu {
                    Button { offerReplies(call) } label: { Label("Send a message", systemImage: "message") }
                    Button { session.minimized = true } label: { Label("Back to the app", systemImage: "chevron.down") }
                } label: { InCallLabel(title: "More", icon: "ellipsis", size: button) }
                    .accessibilityLabel("More")
                VStack(spacing: 8) {
                    endButton(size: button)
                    Text("End").font(.system(size: 15)).foregroundStyle(ArcRingPalette.textOnCard).accessibilityHidden(true)
                }.frame(maxWidth: .infinity)
                InCallButton(title: "Keypad", icon: "circle.grid.3x3.fill", size: button) { keypad = true }
            }
        }
    }

    // MARK: actions

    private func offerReplies(_ call: RelayCall) {
        if PhoneEntry.digits(call.callerNumber).isEmpty { session.note = "This caller hides their number, so there is nobody to text." }
        else if !bridge.canSendSMS { session.note = "Not connected to the SIM phone, so no text can be sent." }
        else { quickReplies = true }
    }

    private func quickReply(_ text: String) {
        guard let call = session.call else { return }
        if let problem = Outbox.shared.send(text, to: call.callerNumber) { session.note = problem; return }
        if session.ringing { session.end() } else { session.note = "Sending your text. You can follow it in Messages." }
    }

    private func stillRinging(_ call: RelayCall) -> Bool { session.ringing && !session.answering && session.call?.id == call.id }

    private func remindLater(_ call: RelayCall) {
        let content = UNMutableNotificationContent()
        content.title = "Call back \(session.name(of: call))"
        content.body = call.callerNumber
        content.sound = .default
        content.userInfo = ["call": call.id]
        let request = UNNotificationRequest(identifier: "remind-\(call.id)", content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3600, repeats: false))
        Task { @MainActor in
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            // The question can take a moment: the call may have been answered in the iOS banner, or be another one by now.
            guard stillRinging(call) else { return }
            guard status == .authorized || status == .provisional else {
                session.note = "Notifications are off for ArcRing, so it can't remind you. The call is still ringing."
                return
            }
            do { try await UNUserNotificationCenter.current().add(request) }
            catch { session.note = "The reminder could not be saved. The call is still ringing."; return }
            if stillRinging(call) { session.end() }
        }
    }
}

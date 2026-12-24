import SwiftUI
import AVFAudio

struct SettingsView: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    @ObservedObject private var lock = AppLock.shared
    @ObservedObject private var sounds = ArcSounds.shared
    @ObservedObject private var language = ArcLanguage.shared
    @ObservedObject private var looks = ArcLooks.shared
    @AppStorage("arcRingTextSize") private var textSize = 17.0
    @State private var showLooks = false
    @AppStorage(TextPreview.key) private var previewLength = 60
    @State private var problem: String?

    init(bridge: BluetoothBridgeService, sim: SimFeatures) {
        self.bridge = bridge
        self.sim = sim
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
                Group {
                    PageTitle(title: "Settings") { EmptyView() }.listRowSeparator(.hidden)
                    Section {
                        NavigationLink { SimPhonePage(bridge: bridge, sim: sim) } label: { SimPhoneSummary(bridge: bridge, sim: sim) }
                        if bridge.isSample {
                            Button(L("Leave the sample phone")) { bridge.stopSample() }
                        } else if !bridge.isConnected {
                            Button(L("Look around with a sample phone")) { problem = bridge.startSample() }
                        }
                    }
                    Section {
                        Button { showLooks = true } label: {
                            HStack(spacing: 14) {
                                HStack(spacing: 0) {
                                    looks.look.gradient(looks.look.page); looks.look.gradient(looks.look.glass); Color(hex: looks.look.line)
                                }
                                .frame(width: 54, height: 38).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ArcRingPalette.hairlineOnPage, lineWidth: 0.7))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(L("Look")).font(.arc(.headline, .medium)).foregroundStyle(ArcRingPalette.textOnPage)
                                    Text(L(looks.look.name)).font(.arc(.subheadline)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                            }.frame(minHeight: 48).contentShape(Rectangle())
                        }.buttonStyle(RowStyle())
                    }
                    Section(header: FormHeader("Handy")) {
                        NavigationLink(L("Speed dial")) { SpeedDialPage(bridge: bridge) }
                        NavigationLink(L("Calls and texts in numbers")) { InsightsPage(bridge: bridge, sim: sim) }
                        NavigationLink(L("Latest codes")) { LatestCodesPage(bridge: bridge) }
                        NavigationLink(L("Saved texts")) { SavedTextsPage(bridge: bridge) }
                        NavigationLink(L("Reminders")) { RemindersPage() }
                    }
                    Section(header: FormHeader("Texts")) {
                        Picker(L("Show of each text"), selection: $previewLength) {
                            Text(L("First words")).tag(60)
                            Text(L("A bit more")).tag(140)
                            Text(L("Everything")).tag(100_000)
                        }
                        NavigationLink(L("Quick replies")) { QuickRepliesPage() }
                        NavigationLink(L("Quiet times")) { QuietPage(bridge: bridge) }
                        NavigationLink(L("Codes")) { CodesPage(bridge: bridge) }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("Size of texts in a conversation"))
                            HStack(spacing: 12) {
                                Text(verbatim: "A").font(.arcFixed(14))
                                Slider(value: $textSize, in: 14...28, step: 1).accessibilityLabel(L("Size of texts in a conversation"))
                                Text(verbatim: "A").font(.arcFixed(25))
                            }
                        }
                        switchRow("Sounds for sent and received texts", isOn: $sounds.messageSounds)
                        if sounds.messageSounds {
                            Picker(L("Sound"), selection: $sounds.style) {
                                ForEach(ArcSounds.Style.allCases) { Text(L($0.title)).tag($0) }
                            }.onChange(of: sounds.style) { _, _ in sounds.received() }
                        }
                    }
                    Section(header: FormHeader("Calls")) {
                        switchRow("Keypad tones", isOn: $sounds.keypadTones)
                        switchRow("Two beeps when the other side hangs up", isOn: $sounds.hangUpBeeps)
                        NavigationLink(L("Call diagnostics")) { CallDiagnosticsView() }
                    }
                    Section(header: FormHeader("Privacy")) {
                        Toggle(isOn: Binding(get: { lock.isOn }, set: { on in Task { problem = await lock.setOn(on) } })) {
                            RowText("Lock ArcRing with %@", value: L(lock.kind), note: "Calls can always be answered, also while it is locked.")
                        }.tint(ArcRingPalette.greenOnPage)
                        if lock.isOn {
                            Picker(L("Lock"), selection: $lock.afterSeconds) {
                                Text(L("At once")).tag(0)
                                Text(L("After 1 minute")).tag(60)
                                Text(L("After 5 minutes")).tag(300)
                            }
                        }
                    }
                    Section(header: FormHeader("Language")) {
                        Picker(L("Language"), selection: $language.choice) {
                            Text(L("Same as iPhone")).tag(ArcLanguage.Choice.system)
                            Text(verbatim: "English").tag(ArcLanguage.Choice.english)
                            Text(verbatim: "فارسی").tag(ArcLanguage.Choice.persian)
                        }
                    }
                    Section(header: FormHeader("Permissions")) {
                        InfoRow("Microphone", L(microphone))
                        InfoRow("iPhone contacts", L(bridge.hasDeviceContactAccess ? "Allowed" : "Off"))
                        if !bridge.hasDeviceContactAccess {
                            Button(L("Allow iPhone contacts")) {
                                if bridge.shouldRequestContacts { Task { await bridge.refreshDeviceContacts(requestAccess: true) } }
                                else { AppSettings.open() }
                            }
                        }
                        Button(L("Open iPhone Settings for ArcRing")) { AppSettings.open() }
                    }
                    Section {
                        InfoRow("Version", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
                    }
                }.listRowBackground(Color.clear)
            }
            .arcForm("Settings")
            .toolbar(.hidden, for: .navigationBar)
            .problemAlert($problem, bridge: bridge)
            .navigationDestination(isPresented: $showLooks) { LooksPage() }
            .onAppear {
                // A new look builds every page again: come back to where it was chosen.
                guard looks.cameFromLooks else { return }
                looks.cameFromLooks = false
                var still = Transaction(); still.disablesAnimations = true
                withTransaction(still) { showLooks = true }
            }
        }
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(L(title), isOn: isOn).tint(ArcRingPalette.greenOnPage)
    }
}

/// A row title with an explanation under it.
private struct RowText: View {
    let title: String
    let note: String
    init(_ title: String, value: String? = nil, note: String) {
        self.title = value.map { L(title, $0) } ?? L(title)
        self.note = L(note)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(note).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
        }.padding(.vertical, 3)
    }
}

private struct InfoRow: View {
    let title: String
    let value: String
    init(_ title: String, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        LabeledContent(L(title)) { Text(value).foregroundStyle(ArcRingPalette.secondaryOnPage).multilineTextAlignment(.trailing) }
    }
}

/// First line of Settings: is the SIM phone there, and how is it.
private struct SimPhoneSummary: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    init(bridge: BluetoothBridgeService, sim: SimFeatures) { self.bridge = bridge; self.sim = sim }

    private var line: String {
        guard bridge.isConnected else { return L(ConnectAttempt.shared.running ? "Connecting…" : "Not connected") }
        var parts = [L(bridge.isSample ? "Sample" : "Connected")]
        if let phone = sim.phone {
            if let battery = phone.battery { parts.append(ArcLanguage.digits("\(battery)") + L("%")) }
            if !phone.carrier.isEmpty { parts.append(phone.carrier) }
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("SIM phone")).font(.arc(.title3, .semibold))
            Text(line).font(.arc(.subheadline)).foregroundStyle(bridge.isConnected ? ArcRingPalette.greenOnPage : ArcRingPalette.redOnPage)
        }.padding(.vertical, 8).accessibilityElement(children: .combine)
    }
}

// MARK: - SIM phone

/// Everything about the other phone on one page.
struct SimPhonePage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @ObservedObject var sim: SimFeatures
    @ObservedObject private var attempt = ConnectAttempt.shared
    @AppStorage("arcRingBridgeName") private var bridgeName = "SIM phone"
    @State private var problem: String?

    init(bridge: BluetoothBridgeService, sim: SimFeatures) {
        self.bridge = bridge
        self.sim = sim
    }

    var body: some View {
        Form {
            Group {
                Section(header: FormHeader("Link")) { link }
                if let phone = sim.phone {
                    Section(header: FormHeader(bridge.isConnected ? "Right now" : "Last known")) { status(phone) }
                }
                if sim.has(.find) {
                    Section {
                        Button { problem = sim.find(!sim.isFinding) } label: {
                            RowText(sim.isFinding ? "Stop the sound" : "Find my SIM phone", note: "It plays a loud tone for 15 seconds, also when it is on silent. Touching it stops the tone.")
                                .contentShape(Rectangle())
                        }.disabled(!bridge.isConnected || bridge.incomingCall != nil)
                    }
                }
                if sim.has(.history) || sim.has(.contacts) { Section(header: FormHeader("Copies on this iPhone")) { copies } }
                Section(header: FormHeader("Behavior")) { behavior }
            }.listRowBackground(Color.clear)
        }
        .arcForm("SIM phone")
        .problemAlert($problem, bridge: bridge)
    }

    @ViewBuilder private var link: some View {
        InfoRow("State", L(bridge.isSample ? "Sample phone" : bridge.isConnected ? "Connected" : attempt.running ? "Connecting…" : "Not connected"))
        if bridge.isConnected, !bridge.isSample {
            if bridge.link.way != .none { InfoRow("Over", L(way)) }
            if let since = bridge.link.since { InfoRow("Since", ArcFormat.moment(since)) }
            InfoRow("Calls and texts", L(bridge.canDial ? "Ready" : "Waiting for the SIM phone"))
        } else if !bridge.isSample {
            if let seen = bridge.link.lastSeen { InfoRow("Last seen", ArcFormat.moment(seen)) }
            if !attempt.running, let why = attempt.failure ?? bridge.connectionError.map({ L($0) }) {
                Text(why).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.redOnPage)
            }
            Button { attempt.begin(bridge) } label: {
                HStack {
                    Text(L(attempt.running ? "Connecting…" : attempt.failure == nil ? "Connect" : "Try again")).font(.arc(.body, .semibold))
                    Spacer()
                    if attempt.running { ProgressView().tint(ArcRingPalette.textOnPage) }
                }.contentShape(Rectangle())
            }.disabled(attempt.running)
        }
    }

    private var way: String {
        switch bridge.link.way {
        case .wifi: "Wi-Fi"
        case .hotspot: "Its hotspot"
        case .bluetooth: "Bluetooth"
        case .none: "–"
        }
    }

    @ViewBuilder private func status(_ phone: SimFeatures.PhoneStatus) -> some View {
        if let battery = phone.battery {
            InfoRow("Battery", ArcLanguage.digits("\(battery)") + L("%") + (phone.charging ? " · " + L("charging") : ""))
        }
        if phone.airplane {
            InfoRow("Network", L("Airplane mode is on"))
        } else {
            if !phone.carrier.isEmpty { InfoRow("Carrier", phone.carrier) }
            if let bars = phone.bars {
                LabeledContent(L("Signal")) { SignalBars(bars: bars) }
            }
        }
        if !bridge.isConnected { InfoRow("Reported", ArcFormat.moment(phone.updated)) }
    }

    @ViewBuilder private var copies: some View {
        if sim.has(.history) {
            InfoRow("Texts and calls", state(sim.historyState, count: sim.syncedTexts, unit: "%@ texts"))
            if case .running = sim.historyState {} else {
                Button(L("Get old texts and calls again")) { sim.syncHistory() }.disabled(!bridge.isConnected || bridge.isSample)
            }
        }
        if sim.has(.contacts) {
            InfoRow("Contacts", state(sim.contactsState, count: bridge.simContactCount, unit: "%@ contacts"))
            if case .running = sim.contactsState {} else {
                Button(L("Get SIM phone contacts again")) { sim.syncContacts() }.disabled(!bridge.isConnected || bridge.isSample)
            }
        }
    }

    private func state(_ state: SimFeatures.SyncState, count: Int, unit: String) -> String {
        switch state {
        case .idle: return count > 0 ? L(unit, ArcFormat.count(count)) : L("Not yet")
        case .running: return count > 0 ? L("Getting them…") + " " + ArcFormat.count(count) : L("Getting them…")
        case .paused: return L("Waits until the call is over")
        case .done(let date): return ArcFormat.moment(date)
        case .failed(let why): return L(why)
        }
    }

    @ViewBuilder private var behavior: some View {
        LabeledContent(L("Name on calls")) {
            TextField("", text: $bridgeName, prompt: Text(L("SIM phone")).foregroundStyle(ArcRingPalette.secondaryOnPage))
                .multilineTextAlignment(.trailing).submitLabel(.done).accessibilityLabel(L("Name on calls"))
        }
        Toggle(isOn: $bridge.stayConnected) {
            RowText("Stay connected in the background", note: "Calls and texts keep arriving after you leave the app. Uses more battery. Swiping the app away stops it until you open it again or the Shortcuts action \"Keep ArcRing connected\" runs.")
        }.tint(ArcRingPalette.greenOnPage)
        Toggle(isOn: $bridge.tellWhenOutOfReach) {
            RowText("Tell me when it is out of reach", note: "A quiet notification after 3 minutes without the SIM phone.")
        }.tint(ArcRingPalette.greenOnPage)
        Toggle(isOn: $bridge.wakeByBeacon) {
            RowText("Wake ArcRing when the SIM phone rings", note: "Experimental. For when ArcRing is closed. iOS asks for location \"Always\", because it counts the SIM phone's Bluetooth signal as location.")
        }.tint(ArcRingPalette.greenOnPage)
        if bridge.wakeByBeacon { Text(L(bridge.beaconStatus)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage) }
        if let wake = bridge.lastWake { InfoRow(wake.source == .shortcut ? "Last Shortcut wake-up" : "Last wake-up", wakeText(wake)) }
    }

    private func wakeText(_ wake: BluetoothBridgeService.WakeRecord) -> String {
        let result = !wake.connected ? "SIM phone not found" : wake.staysAwake ? "Connected" : "Connected, but iOS did not let it stay awake"
        return ArcFormat.moment(wake.date) + ": " + L(result)
    }
}

/// Five bars, the lit ones black.
private struct SignalBars: View {
    let bars: Int
    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(1...5, id: \.self) { bar in
                RoundedRectangle(cornerRadius: 1.5).fill(bar <= bars ? ArcRingPalette.textOnPage : ArcRingPalette.secondaryOnPage.opacity(0.35)).frame(width: 5, height: CGFloat(4 + bar * 3))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore).accessibilityLabel(L("%@ of 5 bars", String(max(0, min(5, bars)))))
    }
}

// MARK: - Codes

struct CodesPage: View {
    @ObservedObject var bridge: BluetoothBridgeService
    @State private var address = ""
    @State private var problem: String?
    @FocusState private var editing: Bool

    init(bridge: BluetoothBridgeService) { self.bridge = bridge }

    private func save() {
        problem = bridge.setCodesAddress(address)
        if problem == nil { address = bridge.codesAddress }
    }

    var body: some View {
        Form {
            Group {
                Section {
                    Text(L("When a text has a code in it, the notification shows the code and a Copy Code button. In a conversation, hold the text to copy the code."))
                }
                Section(header: FormHeader("Fill in codes automatically (experimental)")) {
                    Text(L("Off while empty. Forwards texts with a code to this iPhone as an iMessage, so the keyboard can offer the code. Only works if iMessage is active on the SIM phone with the SIM's own number."))
                        .font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    TextField("", text: $address, prompt: Text(L("iMessage e-mail address")).foregroundStyle(ArcRingPalette.secondaryOnPage))
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.done).focused($editing).onSubmit(save)
                        .onAppear { if !editing { address = bridge.codesAddress } }
                        .onChange(of: editing) { _, now in if !now { save() } }
                        .accessibilityLabel(L("iMessage e-mail address of this iPhone"))
                    if let problem {
                        Text(L(problem)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.redOnPage)
                    } else if !bridge.codesStatus.isEmpty {
                        Text(L(bridge.codesStatus)).font(.arc(.footnote)).foregroundStyle(ArcRingPalette.secondaryOnPage)
                    }
                }
            }.listRowBackground(Color.clear)
        }.arcForm("Codes")
    }
}

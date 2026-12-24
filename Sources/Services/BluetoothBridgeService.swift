import AVFoundation
import CallKit
import CoreBluetooth
import Contacts
import Combine
import UserNotifications
import Foundation
import UIKit

/// The one place that knows the state of the link, the current call and the texts.
///
/// Link: Wi-Fi / hotspot (`WiFiLink`) is the real one. Bluetooth is only tried when Wi-Fi has been gone for a while,
/// and it can never disturb a call or a text that is running over Wi-Fi.
/// Calls: `current` is the truth. The published `incomingCall`, `activeCallID`, `outgoingCallID` are made from it.
@MainActor
final class BluetoothBridgeService: NSObject, ObservableObject {
    /// The only one. Made at process start (`ArcRingAppDelegate`), so it also works when iOS starts ArcRing without a screen.
    /// `init` is private on purpose: two bridges would knock each other off the SIM phone.
    static let shared = BluetoothBridgeService()

    static let serviceUUID = CBUUID(string: "8F6D0001-3A4B-4C5D-9E10-112233445566")
    static let eventUUID = CBUUID(string: "8F6D0002-3A4B-4C5D-9E10-112233445566")
    static let commandUUID = CBUUID(string: "8F6D0003-3A4B-4C5D-9E10-112233445566")

    enum NotificationDestination: Equatable {
        case recents
        case message(String)
    }

    /// Why the last call went away. `missed`: it stopped ringing and nobody answered. `elsewhere`: answered on the SIM phone.
    enum CallEnding { case byUser, remote, missed, failed, elsewhere }

    // MARK: what the screens read

    @Published var notificationDestination: NotificationDestination?
    /// Unsent text per conversation. Kept on disk, so it survives a restart.
    @Published var drafts: [String: String] = (UserDefaults.standard.dictionary(forKey: "arcRingDrafts") as? [String: String]) ?? [:] {
        didSet { if drafts != oldValue, !isSample { UserDefaults.standard.set(drafts, forKey: "arcRingDrafts") } }
    }
    @Published private(set) var lastSendStatus = ""
    @Published private(set) var isSending = false
    @Published private(set) var commandReady = false
    @Published private(set) var connectionError: String?
    @Published private(set) var status = "Looking for your SIM phone"
    @Published private(set) var messages: [RelayMessage] = [] { didSet { textIndex = nil; textRevision += 1 } }
    /// The call on screen (ringing, calling out or connected). Its id stays the same for the whole call.
    @Published private(set) var incomingCall: RelayCall?
    /// Equal to `incomingCall.id` once both sides are connected.
    @Published private(set) var activeCallID: String?
    /// Equal to `incomingCall.id` for a call we started, until it ends.
    @Published private(set) var outgoingCallID: String?
    @Published private(set) var endedCallID: String?
    /// Belongs to `endedCallID`. Both are set before `incomingCall` changes.
    @Published private(set) var lastCallEnding: CallEnding?
    /// The first call, on hold while a second one is on screen. Nil as soon as that caller hangs up.
    @Published private(set) var heldCall: RelayCall?
    /// When the other person was connected; use it for the call timer.
    @Published private(set) var callConnectedAt: Date?
    /// Answer was pressed, waiting for the SIM phone.
    @Published private(set) var isAnswering = false
    /// An outgoing call that the SIM phone is really dialing now (before this: still asking it to).
    @Published private(set) var dialConfirmed = false
    @Published private(set) var isMuted = false
    /// Somebody else is calling while a call is on. It rings here when the current call ends.
    @Published private(set) var waitingCall: RelayCall?
    @Published private(set) var isConnected = false
    @Published private(set) var recentCalls: [RelayRecentCall] = []
    @Published private(set) var smsProgress: String?
    @Published private(set) var callPresentationStatus = ""
    /// Keep the link open after leaving the app (uses some battery). On by default.
    @Published var stayConnected: Bool = (UserDefaults.standard.object(forKey: "arcRingStayConnected") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(stayConnected, forKey: "arcRingStayConnected")
            keeper.enabled = stayConnected
            if stayConnected { keeper.ensure(force: true) } else { notice.cancel() }
        }
    }
    /// EXPERIMENTAL, off by default: let the SIM phone's beacon signal start ArcRing when a call rings. Turning it on asks
    /// for Location "Always".
    @Published var wakeByBeacon: Bool = UserDefaults.standard.bool(forKey: "arcRingWakeByBeacon") {
        didSet {
            guard wakeByBeacon != oldValue else { return }
            UserDefaults.standard.set(wakeByBeacon, forKey: "arcRingWakeByBeacon")
            if wakeByBeacon { beacon.enable(ask: true) } else { beacon.disable() }
        }
    }
    /// What `wakeByBeacon` is doing or still needs, in one sentence.
    @Published private(set) var beaconStatus = "Off"

    /// The last time ArcRing was woken without being opened, and whether that worked.
    struct WakeRecord: Codable, Equatable {
        enum Source: String, Codable { case shortcut, beacon }
        var source: Source
        var date: Date
        /// The SIM phone answered.
        var connected: Bool
        /// The silent audio started, so ArcRing stays awake.
        var staysAwake: Bool
    }
    @Published private(set) var lastWake: WakeRecord? = UserDefaults.standard.data(forKey: "arcRingLastWake")
        .flatMap { try? JSONDecoder().decode(WakeRecord.self, from: $0) }
    /// EXPERIMENTAL, off (empty) by default. This iPhone's iMessage address, to which the SIM phone forwards texts with a code.
    /// Only works if iMessage is active there with the SIM's own number. The normal way is our notification with Copy Code.
    @Published private(set) var codesAddress = UserDefaults.standard.string(forKey: "arcRingCodesTo") ?? ""
    /// What the SIM phone says about that, in one sentence.
    @Published private(set) var codesStatus = ""
    private var codesRequest: String?
    /// The SIM phone said "Ready", and it passes codes on right now (it doesn't during calls).
    private var codesForwarded: Bool { !codesAddress.isEmpty && isConnected && current == nil && codesStatus.hasPrefix("Ready") }
    /// The last code shown without sound because it should also arrive in Messages.
    private var silentCode: (message: RelayMessage, name: String, code: String, at: TimeInterval)?

    /// Called for every new ringing call. Free for the screens to use.
    var receivedCall: ((RelayCall) -> Void)?
    /// Close a call on this phone even though the SIM phone never confirmed it ("Close" on the call screen).
    var endedCall: ((String) -> Void)?
    var canDial: Bool { isConnected && commandReady }
    var canSendSMS: Bool { canDial }

    // MARK: private state

    /// One call. `call.id` is ours and never changes; `simID` is the SIM phone's id for the same call.
    private struct Live {
        enum Phase { case ringing, answering, dialing, active }
        var call: RelayCall                      // only its name can change (contacts loaded late)
        let outgoing: Bool
        var simID: String?
        var phase: Phase
        var since = arcUptime()                  // when this phase began
        var lastSent: TimeInterval = -100        // last answer / dial command
        var attempts = 0
        var acknowledged = false                 // the SIM phone said "Calling…"
        var connectedAt: Date?
        var maybeHeld = false                    // the SIM phone may have it on hold, and then does not report it
        func matches(_ id: String) -> Bool { simID == id || call.id == id }
    }
    private var current: Live?
    /// The first call, while Add Call shows the second one.
    private var held: Live? {
        didSet { if heldCall != held?.call { heldCall = held?.call } }
    }
    /// This bridge reports calls on hold (`call_held`), so a call on hold that it does not report is over.
    private var bridgeReportsHeld = false

    /// Hang-ups the SIM phone has not confirmed yet, by its call id.
    private struct HangUp {
        let verb: String
        let since = arcUptime()
        var lastSent: TimeInterval = -100
        var attempts = 0
    }
    private var hangUps: [String: HangUp] = [:]
    /// We ended an outgoing call before the SIM phone told us its id: end it as soon as it shows up.
    private var abandonedDial: (number: String, until: TimeInterval)?
    /// Calls the SIM phone reported since its last hello; at `reconcileAt` everything else is over.
    private var reported = Set<String>()
    private var reconcileAt: TimeInterval?
    private struct SavedCall: Codable { let call: RelayCall; let simID: String; let outgoing: Bool }
    private static let savedCallKey = "arcRingLiveCall"

    private var linkLostAt: TimeInterval?
    private var lastEndpointAt = arcUptime()
    private var wifiGoneSince = arcUptime()
    private var loop: Task<Void, Never>?
    private var inBackground = false

    private var callKit: RelayCallKitService?
    /// true while CallKit owns the audio session
    var callKitAudioActive = false
    private var manualAudio = false
    private var callFinishedAt: TimeInterval = 0
    private var muteTouched = false

    private struct Reply: Codable {
        let sender: String
        let text: String
        var createdAt: Date? = nil
        var acknowledged: Bool? = nil            // the SIM phone has it
    }
    private var pendingReplies: [String: Reply] = [:] {
        didSet {
            if let data = try? JSONEncoder().encode(pendingReplies) { UserDefaults.standard.set(data, forKey: "pendingSIM phoneReplies") }
        }
    }
    private struct Attempt { let since = arcUptime(); var lastSent = arcUptime(); var count = 1 }
    private var sending: [String: Attempt] = [:] { didSet { isSending = !sending.isEmpty } }
    private let texts = MessageWriter()
    private var textIndex: TextIndex?
    private var textRevision = 0
    /// Deleted in ArcRing; a sync must not bring them back.
    private var removedTexts: [HistoryMerge.Removed] = []
    private var removedCalls: [HistoryMerge.Removed] = []
    private var bag = Set<AnyCancellable>()

    /// Old texts, contacts, status, carrier codes … of the SIM phone.
    private(set) lazy var sim = SimFeatures(bridge: self)
    @Published private(set) var link = LinkInfo()
    @Published var tellWhenOutOfReach: Bool = (UserDefaults.standard.object(forKey: "arcRingOutOfReach") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(tellWhenOutOfReach, forKey: "arcRingOutOfReach") }
    }
    private var toldOutOfReach = false
    private var beepWhenQuiet = false

    /// Invented data, to look around without a SIM phone. Nothing is saved while true.
    @Published private(set) var isSample = false
    private struct Stash { let messages: [RelayMessage]; let calls: [RelayRecentCall]; let contacts: [PhoneEntry]; let sim: [SimContact]; let drafts: [String: String] }
    private var stash: Stash?

    // The second call
    private enum Switching: Equatable { case swap, answer(String) }
    private var switching: Switching? { didSet { if switchingCalls != (switching != nil) { switchingCalls = switching != nil } } }
    private var switchingSince: TimeInterval = 0
    /// Asked the SIM phone to change calls; it has not confirmed yet.
    @Published private(set) var switchingCalls = false
    /// What the SIM phone last said about its calls.
    private var simHeld = Set<String>()
    private var simActive: String?
    private let textNotices = TextNotices()
    /// Replies typed in a notification that the outbox has not accepted yet (no connection, or busy).
    private struct QueuedReply: Codable { let sender: String; let text: String; let date: Date }
    private var queuedReplies: [QueuedReply] = UserDefaults.standard.data(forKey: "arcRingQueuedReplies")
        .flatMap({ try? JSONDecoder().decode([QueuedReply].self, from: $0) }) ?? [] {
        didSet { if let data = try? JSONEncoder().encode(queuedReplies) { UserDefaults.standard.set(data, forKey: "arcRingQueuedReplies") } }
    }
    private var codeToCopy: String?

    private let wifi = WiFiLink()
    private let keeper = LinkKeeper()
    private let notice = SafetyNotice()
    private let beacon = BeaconWaker()
    private var everConnected = false
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var commandCharacteristic: CBCharacteristic?
    private var bluetoothApproved = false
    private var restoringSubscription = false
    private var receiveBuffer = Data()
    private var writes: [Data] = []
    private var writing = false
    private var setupTimer: Task<Void, Never>?
    private var searchTimeout: Task<Void, Never>?

    private var contactTransfer: String?
    private var contactPage = 0
    private var importedEntries: [PhoneEntry] = []

    // MARK: start

    private override init() {
        super.init()
        #if targetEnvironment(simulator)
        // Robot test only: the simulator has no real call screen. This branch does not exist in the app for a real iPhone.
        if ProcessInfo.processInfo.environment["ARC_TEST_NO_CALLKIT"] != "1" { callKit = RelayCallKitService(bridge: self) }
        #else
        callKit = RelayCallKitService(bridge: self)
        #endif
        endedCall = { [weak self] id in
            guard let self else { return }
            if let call = self.current, call.matches(id) { self.hangUp(call); self.finish(.byUser) }
            else { self.callKit?.reportEnded(callID: id, reason: .remoteEnded) }
        }
        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if let data = UserDefaults.standard.data(forKey: "androidContacts") { contacts = (try? JSONDecoder().decode([PhoneEntry].self, from: data)) ?? [] }
        messages = texts.store.load()
        texts.onRecovered = { [weak self] all in
            guard let self, !self.isSample else { return }
            let known = Set(self.messages.map(\.id))
            self.messages = (self.messages + all.filter { !known.contains($0.id) }).sorted { $0.receivedAt > $1.receivedAt }
        }
        removedTexts = Self.loadList("ArcRemovedTexts")
        removedCalls = Self.loadList("ArcRemovedCalls")
        simContacts = SimContacts.Store.load()
        if let data = UserDefaults.standard.data(forKey: "pendingSIM phoneReplies") {
            let saved = (try? JSONDecoder().decode([String: Reply].self, from: data)) ?? [:]
            pendingReplies = saved.filter { $0.value.createdAt.map { Date().timeIntervalSince($0) < 86_400 } ?? false }
        }
        if let saved = UserDefaults.standard.data(forKey: "arcRingRecentCalls") {
            recentCalls = ((try? JSONDecoder().decode([RelayRecentCall].self, from: saved)) ?? []).map {
                RelayRecentCall(id: $0.id, name: $0.name, number: PhoneNumbers.pretty($0.number), outgoing: $0.outgoing, date: $0.date,
                                seconds: $0.seconds, missed: $0.missed, simID: $0.simID)
            }
        }
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionRestoreIdentifierKey: "com.example.Skyline.central"])
        wifi.onPayload = { [weak self] in self?.consume($0, overWiFi: true) }
        wifi.onState = { [weak self] ready in
            guard let self else { return }
            if ready {
                if !self.isConnected { self.status = "Found SIM phone on Wi-Fi · connecting…" }
            } else {
                self.wifiGoneSince = arcUptime()
                self.linkChanged()
            }
        }
        wifi.onProblem = { [weak self] in self?.connectionError = $0 }
        for (name, background) in [(UIApplication.didEnterBackgroundNotification, true), (UIApplication.didBecomeActiveNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if background { self.appWentToBackground() } else { self.appBecameActive() }
                }
            }
        }
        inBackground = UIApplication.shared.applicationState == .background
        wifi.relaxed = inBackground
        keeper.enabled = stayConnected
        // The silent audio waits for a reason that iOS accepts: the app on screen, the Shortcuts action, or a wake-up.
        beacon.onStatus = { [weak self] text in
            guard let self, self.beaconStatus != text else { return }
            self.beaconStatus = text
        }
        beacon.onWake = { [weak self] in
            self?.keeper.holdAwake()                              // before returning: iOS may freeze us right after the callback
            Task { @MainActor in await self?.wake(.beacon, patience: 20) }
        }
        // Everything a notification button needs, also when iOS started us without a screen.
        textNotices.register()
        ReadState.shared.prepare(messages)
        Outbox.shared.attach(self)
        SendLater.shared.attach(self)
        textNotices.follow(self)
        ReadState.shared.objectWillChange.sink { [weak self] _ in self?.textIndex = nil }.store(in: &bag)
        ArcLanguage.shared.$choice.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in self?.textNotices.register() }.store(in: &bag)
        // Screens that only watch the bridge also follow these two.
        sim.$available.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        sim.$carrier.map { $0 != nil }.removeDuplicates().dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        ArcSounds.shared.inCall = { [weak self] in self?.hasCall ?? false }
        ContactPhotos.shared.place = { [weak self] key in
            if let device = self?.deviceInfo[key], device.hasPhoto { return .iPhone(device.identifier) }
            return self?.simByKey[key]?.hasPhoto == true ? .simPhone(SimContacts.Store.photoURL(key)) : nil
        }
        NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshDeviceContacts() }
        }
        Task { @MainActor [weak self] in await self?.refreshDeviceContacts() }      // a call may come before any screen exists
        if wakeByBeacon { beacon.enable(ask: false) }             // must listen before the launch is over
        wifi.start()
        startLoop()
    }

    // MARK: woken without a screen

    /// The Shortcuts action. Returns as soon as the SIM phone answers, at the latest after 8 seconds.
    func wakeFromShortcut() async {
        guard stayConnected else { return }                       // H switched staying connected off: respect that
        await wake(.shortcut, patience: 8)
    }

    private func wake(_ source: WakeRecord.Source, patience: TimeInterval) async {
        keeper.holdAwake()
        if stayConnected { keeper.permit(); keeper.ensure(force: true) }
        if !isConnected { wifi.start(); wifi.verifyNow() }
        startLoop()
        let end = arcUptime() + patience
        while !isConnected || (stayConnected && !keeper.isHolding && !keeper.yielded), arcUptime() < end {
            if stayConnected { keeper.ensure() }                  // tries again by itself every 3 s
            try? await Task.sleep(for: .milliseconds(200))
        }
        let record = WakeRecord(source: source, date: Date(), connected: isConnected, staysAwake: keeper.isHolding || keeper.yielded)
        lastWake = record
        if let data = try? JSONEncoder().encode(record) { UserDefaults.standard.set(data, forKey: "arcRingLastWake") }
    }

    /// Swiped away while running, or closed by iOS.
    func appWillTerminate() {
        if stayConnected, everConnected { notice.stoppedNow() }
    }

    /// Only when we really stay awake: a short wake-up that iOS freezes again must not announce a new stop each time.
    private func refreshNotice(force: Bool = false) {
        guard stayConnected, everConnected, !inBackground || keeper.isHolding || keeper.yielded else { return }
        notice.refresh(force: force)
    }

    /// Called when the main screen appears. Safe to call often.
    func start() {
        wifi.start()
        keeper.ensure()
    }

    /// Leaving the app: the Wi-Fi link stays up. The silent audio (`LinkKeeper`) keeps iOS from freezing us.
    func appWentToBackground() {
        guard !inBackground else { return }
        inBackground = true
        SendLater.shared.leaving()                                // before the link is closed
        wifi.relaxed = true
        if stayConnected {
            keeper.permit()
            keeper.ensure(force: true)
            refreshNotice(force: true)
        } else if current == nil {
            if isSending {                                        // first let the text on its way arrive
                keeper.holdAwake()
                Task { @MainActor [weak self] in
                    let end = arcUptime() + 20
                    while let self, self.isSending, arcUptime() < end { try? await Task.sleep(for: .milliseconds(250)) }
                    guard let self else { return }
                    if self.inBackground, self.current == nil { self.wifi.pause() }
                    self.keeper.releaseAwake()
                }
            } else {
                wifi.pause()                                      // say goodbye properly, so the SIM phone knows
            }
        }
        startLoop()
    }

    func appBecameActive() {
        inBackground = false
        wifi.relaxed = false
        keeper.permit()
        keeper.ensure(force: true)
        wifi.verifyNow()
        startLoop()
        copyWaitingCode()
    }

    /// Kept for the screens: every call is given to CallKit when it arrives; this repeats it if that failed.
    func presentRingingCallInBackground() {
        if let current, current.phase == .ringing { callKit?.reportIncoming(current.call) }
    }

    fileprivate func reconnectAfterStop() {
        if !isConnected { wifi.verifyNow() }
    }

    /// The "tap to connect" / Reconnect buttons: always start everything again and always show what is happening.
    func reconnect() {
        connectionError = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        status = "Searching for your SIM phone…"
        keeper.ensure(force: true)
        dropBluetooth()
        wifi.restart()
        searchBluetooth()
        startLoop()
        searchTimeout?.cancel()
        searchTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, !self.isConnected else { return }
            if self.wifi.isReady { return }                       // connected, waiting for the bridge or for approval
            self.status = "No SIM phone found · same Wi-Fi or its hotspot, with ArcRing Bridge open"
        }
    }

    // MARK: the loop: retries, timeouts, health checks

    private var busy: Bool {
        current != nil || !hangUps.isEmpty || reconcileAt != nil || !sending.isEmpty || keeper.yielded || abandonedDial != nil
    }

    /// Every second while something is going on, otherwise every ten.
    private func startLoop() {
        wifi.urgent = current != nil || !hangUps.isEmpty
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = self?.tick() else { return }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private func tick() -> Double {
        let now = arcUptime()
        if let at = reconcileAt, now >= at { reconcileAt = nil; reconcile() }
        if let abandonedDial, now > abandonedDial.until { self.abandonedDial = nil }
        checkCall(now)
        checkHangUps(now)
        checkReplies(now)
        sendQueuedReplies()
        if switching != nil, now - switchingSince > 10 { switching = nil; lastSendStatus = "The SIM phone did not switch the calls." }
        sim.tick(now)
        checkReach(now)

        if keeper.yielded, current == nil {
            let waited = now - callFinishedAt
            if (!callKitAudioActive && waited > 2) || waited > 10 { callKitAudioActive = false; keeper.resumeAfterCall() }
        }
        keeper.ensure()
        if current == nil, !keeper.yielded, keeper.isHolding { keeper.releaseAwake() }
        refreshNotice()

        // The bridge sends its audio address every 30 s. Silence on that means it stopped sending events: say hello again.
        if wifi.isApproved, now - lastEndpointAt > 80 { lastEndpointAt = now; wifi.sayHello() }
        if !wifi.isReady, !isConnected, peripheral == nil, !central.isScanning, now - wifiGoneSince > 20 { searchBluetooth() }

        wifi.urgent = current != nil || !hangUps.isEmpty
        return busy || sim.isBusy ? 1 : 10
    }

    // MARK: link state

    /// Work out from both links whether the SIM phone is really there.
    private func linkChanged() {
        let real = wifi.isApproved || (bluetoothApproved && commandCharacteristic != nil)
        let up = real || isSample
        if !isSample { noteLink(real) }
        if commandReady != up { commandReady = up }
        if isConnected != up { isConnected = up }
        if up {
            linkLostAt = nil
            if isSample { status = "Sample phone" }
            else if !wifi.isApproved { status = "Connected to SIM phone over Bluetooth" }
        } else {
            if linkLostAt == nil { linkLostAt = arcUptime() }
            reconcileAt = nil
            switching = nil
            sim.linkLost()
            status = current == nil ? "Looking for your SIM phone (Wi-Fi or hotspot)" : "Reconnecting to SIM phone…"
            if contactTransfer != nil {
                contactProgress = "Sync interrupted. Reconnect and start sync on SIM phone."
                contactTransfer = nil; importedEntries = []
            }
        }
        startLoop()
    }

    private func gotHello(overWiFi: Bool) {
        if isSample { stopSample() }                              // the real one is here
        connectionError = nil
        everConnected = true
        setupTimer?.cancel()
        searchTimeout?.cancel()
        if overWiFi {
            wifi.noteApproved()
            lastEndpointAt = arcUptime()
            dropBluetooth()                                       // one link at a time
            status = "Connected to SIM phone over Wi-Fi"
            // The bridge now lists every call it still has. What it does not list is over.
            reported = []
            reconcileAt = arcUptime() + 2.5
            simHeld = []; simActive = nil
            sim.gotHello()
            resumeReplies()
        } else {
            bluetoothApproved = true
        }
        linkChanged()
        sendCodesAddress()
    }

    private func reconcile() {
        guard wifi.isApproved else { return }
        for id in hangUps.keys where !reported.contains(id) { hangUps.removeValue(forKey: id) }
        if bridgeReportsHeld, let id = held?.simID, !reported.contains(id) { held = nil }
        guard let call = current else { UserDefaults.standard.removeObject(forKey: Self.savedCallKey); return }
        if let id = call.simID {
            if !reported.contains(id) && (bridgeReportsHeld || !call.maybeHeld) { finish(.remote) }
        }
    }

    // MARK: calls

    private func recordCall(id: String, name: String?, number: String, outgoing: Bool) {
        guard !recentCalls.contains(where: { $0.id == id }) else { return }
        recentCalls = Array(([RelayRecentCall(id: id, name: name, number: number, outgoing: outgoing, date: Date())] + recentCalls).prefix(400))
        saveRecents()
    }

    private func saveRecents() {
        guard !isSample, let encoded = try? JSONEncoder().encode(recentCalls) else { return }
        UserDefaults.standard.set(encoded, forKey: "arcRingRecentCalls")
    }

    /// How it went, for the list. nil = this iPhone doesn't know; the SIM phone's call history fills it in later.
    private func noteResult(_ id: String, seconds: Int?, missed: Bool) {
        guard let index = recentCalls.firstIndex(where: { $0.id == id }) else { return }
        recentCalls[index].seconds = seconds
        recentCalls[index].missed = missed
        saveRecents()
    }

    /// Copy `current` to the published properties, only where something changed.
    private func publishCall() {
        let id = current?.call.id
        let active = current?.phase == .active ? id : nil
        let outgoing = current?.outgoing == true ? id : nil
        let answering = current?.phase == .answering
        if activeCallID != active { activeCallID = active }
        let connectedAt = active == nil ? nil : current?.connectedAt
        if callConnectedAt != connectedAt { callConnectedAt = connectedAt }
        if outgoingCallID != outgoing { outgoingCallID = outgoing }
        if isAnswering != answering { isAnswering = answering }
        let confirmed = current.map { $0.outgoing && ($0.simID != nil || $0.phase == .active) } ?? false
        if dialConfirmed != confirmed { dialConfirmed = confirmed }
        if incomingCall != current?.call { incomingCall = current?.call }
        startLoop()
    }

    private func setPhase(_ phase: Live.Phase) {
        current?.phase = phase
        current?.since = arcUptime()
        current?.attempts = 0
        current?.lastSent = -100
    }

    private func ring(_ call: RelayCall) {
        callPresentationStatus = ""
        resetMute()
        current = Live(call: call, outgoing: false, simID: call.id, phase: .ringing)
        publishCall()
        keeper.holdAwake()                                        // the ringtone can interrupt the silent audio
        callKit?.reportIncoming(call)
        receivedCall?(call)
    }

    private func becameActive(resumed: Bool = false) {
        guard current != nil else { return }
        setPhase(.active)
        current?.connectedAt = Date()
        publishCall()
        guard let call = current else { return }
        if let simID = call.simID, let data = try? JSONEncoder().encode(SavedCall(call: call.call, simID: simID, outgoing: call.outgoing)) {
            UserDefaults.standard.set(data, forKey: Self.savedCallKey)
        }
        if call.outgoing { callKit?.reportOutgoingConnected(call.call.id) }
        if muteTouched { sendAction(isMuted ? "mute" : "unmute", id: call.simID ?? call.call.id) }
        // With CallKit the audio starts by itself (didActivate); without it, start it here.
        if resumed || callKit?.owns(call.call.id) != true { startVoice() }
    }

    /// The call is over on this phone. Brings back a first call, or rings the one that was waiting.
    private func finish(_ cause: CallEnding) {
        guard let call = current else { return }
        let how: CallEnding = cause == .remote && call.phase == .ringing ? .missed : cause
        lastCallEnding = how
        endedCallID = call.call.id
        noteResult(call.call.id, seconds: call.connectedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? (how == .elsewhere ? nil : 0), missed: how == .missed)
        beepWhenQuiet = how == .remote && call.connectedAt != nil && isConnected && held == nil && waitingCall == nil
        if how == .missed {
            notify(id: call.call.id, title: "Missed call", body: call.call.callerName ?? call.call.callerNumber, route: ["call": "1"])
        }
        if var first = held {
            clearMute(call.call.id)
            held = nil
            first.maybeHeld = true
            switching = nil
            current = first
            callKit?.transfer(from: call.call.id, to: first.call)
            publishCall()
            return
        }
        current = nil
        callFinishedAt = arcUptime()
        UserDefaults.standard.removeObject(forKey: Self.savedCallKey)
        resetMute()
        publishCall()                                             // the screen closes first; stopping the sound takes a moment
        stopVoice()
        switch how {
        case .byUser: callKit?.requestEnd(call.call.id)
        case .remote: callKit?.reportEnded(callID: call.call.id, reason: .remoteEnded)
        case .missed: callKit?.reportEnded(callID: call.call.id, reason: .unanswered)
        case .failed: callKit?.reportEnded(callID: call.call.id, reason: .failed)
        case .elsewhere: callKit?.reportEnded(callID: call.call.id, reason: .answeredElsewhere)
        }
        if waitingCall != nil {
            Task { @MainActor [weak self] in                      // let iOS close the first call before the next one rings
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.current == nil, let next = self.waitingCall else { return }
                self.waitingCall = nil
                self.ring(next)
            }
        }
    }

    /// End a call on the SIM phone, and keep trying until it is really gone.
    private func hangUp(_ call: Live) {
        let verb = call.phase == .ringing || call.phase == .answering ? "decline" : "hangup"
        if let simID = call.simID {
            hangUps[simID] = HangUp(verb: verb)
            sendHangUp(simID)
        } else {
            abandonedDial = (call.call.callerNumber, arcUptime() + 30)
            if call.attempts > 0, held == nil { sendAction("hangup", id: call.call.id) }
        }
        startLoop()
    }

    private func sendHangUp(_ simID: String) {
        guard commandReady, var pending = hangUps[simID] else { return }
        pending.lastSent = arcUptime()
        pending.attempts += 1
        hangUps[simID] = pending
        sendAction(pending.verb, id: simID)
    }

    private func checkHangUps(_ now: TimeInterval) {
        for (id, pending) in hangUps {
            if now - pending.since > 900 { hangUps.removeValue(forKey: id); continue }
            guard commandReady, reconcileAt == nil, now - pending.lastSent > 3 else { continue }
            // A new call is on: the old one is gone, and a repeated hang-up could hit the wrong call.
            if pending.attempts > 0, current != nil, held == nil { hangUps.removeValue(forKey: id); continue }
            if pending.attempts >= 5 {
                hangUps.removeValue(forKey: id)
                notify(id: "hangup-" + id, title: "Check the SIM phone", body: "It did not confirm that the call ended.")
                continue
            }
            sendHangUp(id)
        }
    }

    /// Time limits and retries for the call on screen.
    private func checkCall(_ now: TimeInterval) {
        guard let call = current else { return }
        let age = now - call.since
        switch call.phase {
        case .ringing:
            if let lost = linkLostAt, now - lost > 15 { finish(.remote) }
        case .answering:
            if age > 15 {
                hangUp(call)
                notify(id: "answer-" + call.call.id, title: "Couldn't answer the call", body: "The SIM phone did not respond.", route: ["call": "1"])
                finish(.failed)
            } else if commandReady, reconcileAt == nil, now - call.lastSent > 3, call.attempts < 4 {
                sendAnswer()
            }
        case .dialing:
            // Only the iPhone 5 bridge (Wi-Fi) ignores a repeated dial and reports dialing; Android does neither.
            if call.simID == nil, commandReady, reconcileAt == nil {
                if call.attempts == 0 {
                    if age > 20 { failDial("The SIM phone did not start the call.") }
                    else if age > 2 { sendDial() }                // CallKit did not get to it, or the link was down
                } else if wifi.isApproved {
                    if age > (call.acknowledged ? 45 : 20) { failDial("The SIM phone did not start the call.") }
                    else if !call.acknowledged, now - call.lastSent > 4, call.attempts < 3 { sendDial() }
                }
            } else if let lost = linkLostAt, now - lost > 45 {
                failDial("Lost the SIM phone.")
            }
        case .active:
            // CallKit normally starts the sound. If it has not after 3 seconds, do it ourselves.
            if age > 3, !callKitAudioActive, !manualAudio { startVoice() }
        }
    }

    private func failDial(_ reason: String) {
        guard let call = current else { return }
        hangUp(call)
        lastSendStatus = reason
        notify(id: call.call.id, title: "Call failed", body: reason, route: ["call": "1"])
        finish(.failed)
    }

    private func sendAnswer() {
        guard let id = current?.simID, commandReady else { return }
        if sendAction("answer", id: id) { current?.lastSent = arcUptime(); current?.attempts += 1 }
    }

    private func sendDial() {
        guard let call = current, call.phase == .dialing else { return }
        let packet = BridgePacket(type: "dial", id: call.call.id, sender: nil, body: nil, timestamp: Date(), callerName: nil, callerNumber: PhoneNumbers.dialable(call.call.callerNumber))
        if send(packet) { current?.lastSent = arcUptime(); current?.attempts += 1 }
    }

    func dialOnAndroid(_ number: String) {
        if isSample { lastSendStatus = "This is the sample phone. Calls need a real SIM phone."; return }
        guard canDial else { lastSendStatus = "Connect a SIM phone with calling enabled"; return }
        // Persian and Arabic digits become 0-9; brackets, spaces and dashes go away.
        let clean = String(number.compactMap { character -> Character? in
            if let digit = character.wholeNumberValue, (0...9).contains(digit) { return Character(String(digit)) }
            return "+*#".contains(character) ? character : nil
        })
        guard !clean.isEmpty else { lastSendStatus = "Enter a phone number"; return }
        let id = UUID().uuidString
        let call = RelayCall(id: id, callerName: displayName(number) ?? ServiceNumber.find(clean).map { L($0.name) }, callerNumber: PhoneNumbers.pretty(clean))
        let next = Live(call: call, outgoing: true, simID: nil, phase: .dialing)
        if let first = current {
            guard first.phase == .active, held == nil else { lastSendStatus = "Finish the current call first"; return }
            clearMute(first.call.id)
            held = first                                          // Add Call: same line for iOS, second call on the SIM phone
            current = next
            callKit?.transfer(from: first.call.id, to: call)
            sendDial()
        } else {
            resetMute()
            current = next
            callKit?.startOutgoing(call) { [weak self] in
                guard let self, self.current?.call.id == id, self.current?.attempts == 0 else { return }
                self.sendDial()
            }
        }
        lastSendStatus = "Requesting call on SIM phone"
        recordCall(id: id, name: call.callerName, number: call.callerNumber, outgoing: true)
        publishCall()
    }

    /// "answer", "decline", "hangup", "mute", "unmute", "dtmf:<key>". False = nothing to do it to.
    @discardableResult
    func sendCallAction(_ action: String, callID: String) -> Bool {
        if let waitingCall, waitingCall.id == callID {
            guard action == "decline" || action == "hangup" else { return false }
            let call = Live(call: waitingCall, outgoing: false, simID: waitingCall.id, phase: .ringing)
            self.waitingCall = nil
            hangUp(call)
            return true
        }
        guard let call = current, call.matches(callID) else { return false }
        switch action {
        case "decline", "hangup":
            hangUp(call)
            finish(.byUser)
            return true
        case "answer":
            guard call.phase == .ringing else { return call.phase == .answering }
            let id = call.call.id
            if let callKit { callKit.requestAnswer(id) { [weak self] in self?.answer(id) } } else { answer(id) }
            return true
        case "mute", "unmute":
            let on = action == "mute"
            applyMute(on)
            callKit?.requestMute(on, callID: call.call.id)
            return true
        default:
            return sendAction(action, id: call.simID ?? call.call.id)
        }
    }

    /// Mute this iPhone's microphone for the call.
    func setMuted(_ on: Bool) {
        guard let id = current?.call.id else { return }
        sendCallAction(on ? "mute" : "unmute", callID: id)
    }

    private func applyMute(_ on: Bool) {
        CallAudioLink.shared.muted = on
        guard isMuted != on else { return }
        isMuted = on
        muteTouched = true
        if let call = current, call.phase == .active { sendAction(on ? "mute" : "unmute", id: call.simID ?? call.call.id) }
    }

    /// Add Call changes the call on the line: the microphone is on again, here, in iOS and on the SIM phone.
    private func clearMute(_ callID: String) {
        guard isMuted else { return }
        applyMute(false)
        callKit?.requestMute(false, callID: callID)
    }

    private func resetMute() {
        CallAudioLink.shared.muted = false
        if isMuted { isMuted = false }
        muteTouched = false
    }

    @discardableResult
    private func sendAction(_ action: String, id: String) -> Bool {
        guard commandReady else { return false }
        return send(BridgePacket(type: "call_action", id: id, sender: nil, body: action, timestamp: Date(), callerName: nil, callerNumber: nil))
    }

    private func answer(_ id: String) {
        guard current?.call.id == id, current?.phase == .ringing else { return }
        setPhase(.answering)
        if reconcileAt == nil { sendAnswer() }                    // otherwise the loop sends it when the link is back
        publishCall()
    }

    // MARK: called by CallKit

    func callPresentationFailed(_ call: RelayCall, error: NSError, fallback: Bool) {
        guard incomingCall?.id == call.id else { return }
        callPresentationStatus = error.localizedDescription
        if fallback { notify(id: call.id, title: "Incoming call", body: call.callerName ?? call.callerNumber) }
    }

    func callKitStarted(_ id: String) -> Bool {
        guard current?.call.id == id, current?.phase == .dialing else { return false }
        keeper.yieldToCall()
        if current?.attempts == 0 { sendDial() }
        return true
    }

    func callKitAnswered(_ id: String) -> Bool {
        guard current?.call.id == id else { return false }
        keeper.yieldToCall()
        answer(id)
        return true
    }

    func callKitEnded(_ id: String) {
        guard let call = current, call.call.id == id else { return }
        if let first = held { held = nil; hangUp(first) }         // iOS shows one line, so End ends both
        hangUp(call)
        finish(.byUser)
    }

    func callKitMuted(_ on: Bool) { applyMute(on) }

    func callKitWasReset() {
        callKitAudioActive = false
        if let first = held { held = nil; hangUp(first) }
        if let call = current { hangUp(call); finish(.byUser) }
    }

    func callKitAudioStarted(_ session: AVAudioSession) {
        callKitAudioActive = true
        manualAudio = false
        keeper.yieldToCall(deactivate: false)
        guard current != nil else { return }
        startLink(session)
    }

    func callKitAudioStopped() {
        callKitAudioActive = false
        stopLink { [weak self] in
            guard let self, !self.callKitAudioActive, !self.manualAudio else { return }
            if self.current == nil || self.current?.phase == .ringing { self.keeper.resumeAfterCall() }
            self.beepIfHungUp()
        }
    }

    // MARK: call sound

    /// `CallAudioLink.stop()` can wait up to 0.6 s for the audio hardware, so it never runs on the main thread. One serial
    /// queue for start and stop: a new call's start can never overtake the old call's stop.
    private let voiceQueue = DispatchQueue(label: "arcring.voice", qos: .userInitiated)

    private func startLink(_ session: AVAudioSession) {
        let muted = isMuted
        voiceQueue.async {
            CallAudioLink.shared.muted = muted                    // stop() clears it, also when the sound only restarts
            CallAudioLink.shared.start(session: session)
        }
    }

    private func stopLink(then done: @escaping @MainActor () -> Void) {
        voiceQueue.async {
            CallAudioLink.shared.stop()
            Task { @MainActor in done() }
        }
    }

    /// Voice without CallKit (it refused the call, or the app was restarted during one). Normally CallKit does this.
    func startVoice() {
        guard !callKitAudioActive, !manualAudio else { return }
        keeper.yieldToCall()
        CallAudioLink.shared.prepareSession()
        let session = AVAudioSession.sharedInstance()
        do { try session.setActive(true) } catch { return }       // tried again by the loop
        manualAudio = true
        startLink(session)
    }

    func stopVoice() {
        let mine = manualAudio
        manualAudio = false
        stopLink { [weak self] in
            // Only switch off what we switched on, and not when the next call already uses it.
            guard mine, let self, !self.callKitAudioActive, !self.manualAudio else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            self.beepIfHungUp()
        }
    }

    /// Two short beeps when the other side hung up, only after the sound of the call is off.
    private func beepIfHungUp() {
        guard beepWhenQuiet, current == nil else { return }
        beepWhenQuiet = false
        guard arcUptime() - callFinishedAt < 4 else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            ArcSounds.shared.hungUp()
        }
    }

    // MARK: call packets

    private func callIncoming(_ packet: BridgePacket) {
        guard let number = packet.callerNumber, !isBlocked(number) else { return }
        let id = packet.id ?? UUID().uuidString
        reported.insert(id)
        if hangUps[id] != nil { sendHangUp(id); return }          // already declined here, the SIM phone missed it
        if held?.matches(id) == true || waitingCall?.id == id { return }
        if let call = current, call.matches(id) {
            if call.phase == .answering { sendAnswer() }
            return
        }
        let call = RelayCall(id: id, callerName: name(for: number, sent: packet.callerName),
                             callerNumber: number.isEmpty ? "Unknown caller" : PhoneNumbers.pretty(number))
        recordCall(id: id, name: call.callerName, number: PhoneNumbers.pretty(number), outgoing: false)
        if current?.phase == .ringing { finish(.remote) }         // its "ended" got lost: two calls cannot both be ringing first
        if current != nil {
            waitingCall = call
            notify(id: id, title: "Another call", body: call.callerName ?? call.callerNumber, route: ["call": "1"])
        } else {
            ring(call)
        }
    }

    /// An outgoing call appeared on the SIM phone. Is it the one we are dialing, or one we already gave up on?
    /// Returns true when it belongs to `current`.
    private func claimOutgoing(_ id: String, number: String?) -> Bool {
        if let call = current, call.phase == .dialing, call.simID == nil, call.acknowledged || abandonedDial == nil {
            current?.simID = id
            publishCall()
            return true
        }
        if let dial = abandonedDial, Self.sameNumber(dial.number, number) {
            abandonedDial = nil
            hangUps[id] = HangUp(verb: "hangup")
            sendHangUp(id)
        }
        return false
    }

    private static func sameNumber(_ first: String, _ second: String?) -> Bool {
        let a = PhoneEntry.digits(first), b = PhoneEntry.digits(second ?? "")
        return a.isEmpty || b.isEmpty || a.suffix(7) == b.suffix(7)
    }

    private func callDialing(_ id: String, number: String?) {
        reported.insert(id)
        if hangUps[id] != nil { sendHangUp(id); return }
        if current?.matches(id) == true || held?.matches(id) == true { return }
        _ = claimOutgoing(id, number: number)
    }

    private func callActive(_ id: String) {
        reported.insert(id)
        if hangUps[id] != nil { sendHangUp(id); return }
        simHeld.remove(id); simActive = id
        if held?.matches(id) == true { exchangeIfSwapped(); return }
        if waitingCall?.id == id {
            if switching == .answer(id), takeWaitingCall() { return }
            waitingCall = nil                                     // answered on the SIM phone itself
            return
        }
        if let call = current, call.matches(id) {
            switch call.phase {
            case .ringing: finish(.elsewhere)                     // answered on the SIM phone itself
            case .answering, .dialing: becameActive()
            case .active:                                         // the link came back during the call
                current?.maybeHeld = false
                if muteTouched { sendAction(isMuted ? "mute" : "unmute", id: id) }
            }
            return
        }
        if claimOutgoing(id, number: nil) { becameActive(); return }
        // ArcRing was closed during this call and opened again: show the call, with its End button.
        if current == nil, let data = UserDefaults.standard.data(forKey: Self.savedCallKey),
           let saved = try? JSONDecoder().decode(SavedCall.self, from: data), saved.simID == id {
            current = Live(call: saved.call, outgoing: saved.outgoing, simID: id, phase: .active)
            becameActive(resumed: true)
        }
    }

    private func callEnded(_ id: String) {
        hangUps.removeValue(forKey: id)
        reported.remove(id)
        simHeld.remove(id)
        if simActive == id { simActive = nil }
        if switching == .answer(id) { switching = nil }
        if let call = waitingCall, call.id == id {
            waitingCall = nil
            noteResult(id, seconds: 0, missed: true)
            notify(id: id, title: "Missed call", body: call.callerName ?? call.callerNumber, route: ["call": "1"])
        }
        if held?.matches(id) == true { held = nil }
        if current?.matches(id) == true { finish(.remote) }
        startLoop()
    }

    private func callStatus(_ packet: BridgePacket) {
        let body = packet.body ?? "SIM phone responded"
        let gone = body.contains("no longer") || body.contains("no accessible call")
        if !gone { lastSendStatus = body }
        guard let id = packet.id else { return }
        if switching != nil, id == held?.simID || id == waitingCall?.id {
            switching = nil                                       // for these two a status only comes when it was refused
            return
        }
        if let pending = hangUps[id] {
            if gone { hangUps.removeValue(forKey: id) }
            else if body.contains("not available"), pending.attempts > 1 {
                hangUps.removeValue(forKey: id)
                notify(id: "hangup-" + id, title: "End the call on the SIM phone", body: body)
            }
            return
        }
        guard let call = current, call.matches(id) else { return }
        switch call.phase {
        case .dialing where call.simID == nil:
            if body.hasPrefix("Calling") { current?.acknowledged = true; return }
            notify(id: call.call.id, title: "Call failed", body: body, route: ["call": "1"])
            finish(.failed)
        case .answering where gone || body.contains("not available") || body.hasPrefix("Call action failed"):
            notify(id: "answer-" + id, title: "Couldn't answer the call", body: body, route: ["call": "1"])
            if !gone { hangUp(call) }
            finish(.failed)
        default:
            if gone { finish(.remote) }
        }
    }

    // MARK: the second call

    var hasCall: Bool { current != nil || held != nil || waitingCall != nil || callKitAudioActive }
    var canSwap: Bool { held?.simID != nil && current?.phase == .active && sim.has(.swap) && commandReady }
    var canHoldAndAnswer: Bool { waitingCall != nil && held == nil && current?.phase == .active && sim.has(.swap) && commandReady }

    /// The id is the call that shall be heard now. The screen follows what the SIM phone reports.
    func swapCalls() -> String? {
        guard canSwap, let id = held?.simID else { return "The calls can't be switched right now." }
        guard switching == nil else { return nil }
        guard sendAction("swap", id: id) else { return "That did not reach the SIM phone." }
        switching = .swap; switchingSince = arcUptime()
        startLoop()
        return nil
    }

    func holdAndAnswer() -> String? {
        guard canHoldAndAnswer, let id = waitingCall?.id else { return "The other call can't be answered right now." }
        guard switching == nil else { return nil }
        guard sendAction("hold_answer", id: id) else { return "That did not reach the SIM phone." }
        switching = .answer(id); switchingSince = arcUptime()
        startLoop()
        return nil
    }

    /// The SIM phone reports our held call as the active one, and ours as held (or we asked for exactly that).
    private func exchangeIfSwapped() {
        guard let first = held, let firstID = first.simID, simActive == firstID, let shown = current, shown.phase == .active,
              let shownID = shown.simID, simHeld.contains(shownID) || switching == .swap else { return }
        switching = nil
        var next = first
        next.phase = .active
        next.maybeHeld = false
        show(next, insteadOf: shown)
    }

    private func takeWaitingCall() -> Bool {
        guard let waiting = waitingCall, held == nil, let shown = current, shown.phase == .active else { return false }
        switching = nil
        waitingCall = nil
        var next = Live(call: waiting, outgoing: false, simID: waiting.id, phase: .active)
        next.connectedAt = Date()
        show(next, insteadOf: shown)
        return true
    }

    /// Same line for iOS, same voice link, other person.
    private func show(_ next: Live, insteadOf shown: Live) {
        clearMute(shown.call.id)
        var first = shown
        first.maybeHeld = true
        held = first
        current = next
        callKit?.transfer(from: shown.call.id, to: next.call)
        if let simID = next.simID, let data = try? JSONEncoder().encode(SavedCall(call: next.call, simID: simID, outgoing: next.outgoing)) {
            UserDefaults.standard.set(data, forKey: Self.savedCallKey)
        }
        publishCall()
    }

    // MARK: texts

    func sendReply(to sender: String, text: String) {
        if isSample { sampleReply(to: sender, text: text); return }
        guard canSendSMS else { lastSendStatus = "Connect a SIM phone with SMS enabled"; return }
        let id = UUID().uuidString
        // The call screen hands over a number with spaces in it; the SIM phone gets it without.
        let to = PhoneNumbers.isNumber(sender) ? existingThread(for: PhoneNumbers.dialable(sender)) : sender
        let reply = Reply(sender: to, text: text, createdAt: Date())
        guard transmit(reply, id: id) else { smsProgress = lastSendStatus; return }
        pendingReplies[id] = reply
        sending[id] = Attempt()
        smsProgress = "Sending to SIM phone"
        startLoop()
    }

    private func transmit(_ reply: Reply, id: String) -> Bool {
        send(BridgePacket(type: "sms_reply", id: id, sender: reply.sender, body: reply.text, timestamp: reply.createdAt, callerName: nil, callerNumber: nil))
    }

    /// The bridge ignores an id it already has, so repeating the same id can never send a text twice.
    private func checkReplies(_ now: TimeInterval) {
        if isSample { return }
        for (id, attempt) in sending {
            guard let reply = pendingReplies[id] else { sending.removeValue(forKey: id); continue }
            if now - attempt.since > 75 {
                sending.removeValue(forKey: id)
                smsProgress = "Not confirmed by the SIM phone. Check there before sending again."
            } else if wifi.isApproved, reply.acknowledged != true, now - attempt.lastSent > 6, attempt.count < 4, transmit(reply, id: id) {
                sending[id]?.lastSent = now
                sending[id]?.count += 1
            }
        }
    }

    /// Link is back: finish what was cut off.
    private func resumeReplies() {
        for (id, reply) in pendingReplies {
            let age = reply.createdAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if reply.acknowledged == true { send(BridgePacket(type: "sms_query", id: id)) }
            else if age < 600, transmit(reply, id: id) { sending[id] = Attempt() }
        }
    }

    private func smsStatus(_ packet: BridgePacket) {
        let raw = packet.body ?? "SIM phone responded"
        let sent = raw.hasPrefix("Sent")
        let unconfirmed = raw.hasPrefix("Sending") && raw.contains("no confirmation")
        guard let id = packet.id else { return }
        guard let reply = pendingReplies[id] else {
            if !raw.hasPrefix("Sending") || unconfirmed { send(BridgePacket(type: "sms_received", id: id)) }
            return
        }
        let result = sent ? "Sent" : unconfirmed ? "Sent from the SIM phone, not confirmed by the network yet" : raw
        smsProgress = result
        lastSendStatus = result
        if raw.hasPrefix("Sending") && !unconfirmed {
            if reply.acknowledged != true { pendingReplies[id]?.acknowledged = true }
            return
        }
        sending.removeValue(forKey: id)
        if sent || unconfirmed {
            if !messages.contains(where: { $0.id == id }) {
                messages = [RelayMessage(id: id, sender: reply.sender, body: reply.text, receivedAt: Date(), outgoing: true)] + messages
                ArcSounds.shared.sent()
            }
            // Confirmed only once it is on disk; until then `pendingReplies` remembers it.
            texts.save(messages) { [weak self] saved in
                guard saved, let self else { return }
                self.pendingReplies.removeValue(forKey: id)
                self.send(BridgePacket(type: "sms_received", id: id))
            }
            if drafts[reply.sender]?.trimmingCharacters(in: .whitespacesAndNewlines) == reply.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                drafts.removeValue(forKey: reply.sender)
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if let self, self.smsProgress == result { self.smsProgress = nil }
            }
        } else {
            notify(id: id, title: "SMS update", body: result, route: ["message": reply.sender])
            pendingReplies.removeValue(forKey: id)
            send(BridgePacket(type: "sms_received", id: id))
        }
    }

    private func textArrived(_ packet: BridgePacket) {
        guard let from = packet.sender, let body = packet.body else { return }
        if isBlocked(from) {
            if let id = packet.id { send(BridgePacket(type: "sms_received", id: id)) }
            return
        }
        // Same person, other spelling (+98… / 0…): keep one conversation.
        let sender = existingThread(for: from)
        var id = packet.id ?? UUID().uuidString
        let simID = packet.id
        let print = HistoryMerge.fingerprint(HistoryMerge.clean(body))
        if let simID, removedTexts.contains(where: { $0.id?.uppercased() == simID.uppercased() && $0.hash == print }) {
            send(BridgePacket(type: "sms_received", id: simID))   // H deleted it here
            return
        }
        var twins = messages.filter { $0.id == id || $0.id.hasPrefix(id + "#") }
        // The list of old texts was faster than the text itself: H has not been told about it yet, so it counts as new.
        if let early = twins.first(where: { $0.body == body && $0.imported == true && $0.outgoing != true }) {
            twins.removeAll { $0.id == early.id }
            messages.removeAll { $0.id == early.id }
            id += "#live"
        }
        if !twins.contains(where: { $0.body == body }) {
            // The SIM phone numbers its texts by row; after a restore a NEW text can carry an old number.
            if !twins.isEmpty { id += "#" + UUID().uuidString }
            var item = RelayMessage(id: id, sender: sender, body: body, receivedAt: packet.timestamp ?? Date())
            if id != simID { item.simID = simID }
            messages = ([item] + messages).sorted { $0.receivedAt > $1.receivedAt }
            let code = CodeFinder.find(in: body)
            let title = name(for: from, sent: packet.callerName) ?? PhoneNumbers.pretty(from)
            // The SIM phone doesn't pass on codes older than 10 minutes.
            let quiet = code != nil && codesForwarded && Date().timeIntervalSince(item.receivedAt) < 540
            textNotices.show(item, name: title, code: code, quiet: quiet || ArcExtras.shared.isSilent(item, known: displayName(sender) != nil))
            if quiet, let code { silentCode = (message: item, name: title, code: code, at: arcUptime()) }
        } else if texts.isClean {
            if let simID { send(BridgePacket(type: "sms_received", id: simID)) }
            return
        }
        texts.save(messages) { [weak self] saved in               // not on disk: not confirmed, so it is sent again
            if saved, let simID { self?.send(BridgePacket(type: "sms_received", id: simID)) }
        }
    }

    // MARK: buttons on a text's notification

    /// Goes through the outbox like a text typed in the app. Until the outbox takes it, it is kept on disk.
    fileprivate func replyFromNotification(_ text: String, to sender: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let reply = QueuedReply(sender: sender, text: text, date: Date())
        queuedReplies.append(reply)
        markRead(sender)
        keeper.holdAwake()
        if !isConnected { wifi.start(); wifi.verifyNow() }
        startLoop()
        let waiting = { self.queuedReplies.contains { $0.date == reply.date && $0.text == reply.text } }
        let end = arcUptime() + 20                                // iOS gives about 30 s
        while waiting() || isSending, arcUptime() < end {
            sendQueuedReplies()
            try? await Task.sleep(for: .milliseconds(250))
        }
        if waiting() {
            notify(id: "reply-wait-" + sender, title: "Reply not sent yet", body: "ArcRing sends it if the SIM phone connects within 10 minutes.", route: ["message": sender])
        }
    }

    private func sendQueuedReplies() {
        guard !isSample, let next = queuedReplies.first else { return }
        if Date().timeIntervalSince(next.date) > 600 {            // too old to send without asking: back into the text field
            queuedReplies.removeFirst()
            drafts[next.sender] = [drafts[next.sender], next.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            notify(id: "reply-wait-" + next.sender, title: "Reply not sent", body: "The SIM phone was not connected. Your text is waiting in the conversation.", route: ["message": next.sender])
            return
        }
        guard canSendSMS, !isSending, Outbox.shared.send(next.text, to: next.sender) == nil else { return }
        queuedReplies.removeFirst()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["reply-wait-" + next.sender])
    }

    fileprivate func markRead(_ sender: String) {
        let key = Self.numberKey(sender)
        ReadState.shared.markRead(messages.filter { Self.numberKey($0.sender) == key })
    }

    fileprivate func copyCode(_ code: String) {
        codeToCopy = code
        if UIApplication.shared.applicationState == .active { copyWaitingCode() }     // otherwise in `appBecameActive`
    }

    /// Only on this iPhone, and gone after three minutes.
    private func copyWaitingCode() {
        guard let code = codeToCopy else { return }
        codeToCopy = nil
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: conversations

    private var index: TextIndex {
        if let textIndex { return textIndex }
        let made = TextIndex(messages, key: PhoneEntry.threadKey, isUnread: { ReadState.shared.isUnread($0) })
        textIndex = made
        return made
    }
    var conversations: [ArcConversation] { index.conversations }
    var unreadTexts: Int { index.unread }
    func thread(_ key: String) -> [RelayMessage] { index.thread(key) }

    func searchTexts(_ query: String) async -> [TextHit] {
        let all = messages
        return await Task.detached(priority: .userInitiated) { TextIndex.search(all, for: query, key: { PhoneEntry.threadKey($0) }) }.value
    }

    func canDeleteOnSIMPhone(_ ids: [String]) -> Bool {
        guard wifi.isApproved, sim.has(.delete), !isSample, !hasCall else { return false }
        let wanted = Set(ids)
        return messages.contains { wanted.contains($0.id) && $0.idOnSIMPhone != nil }
    }

    func deleteConversation(_ key: String, alsoOnSIMPhone: Bool) -> String? {
        deleteTexts(thread(key).map(\.id), alsoOnSIMPhone: alsoOnSIMPhone)
    }

    /// `alsoOnSIMPhone` only after H said yes to exactly that.
    func deleteTexts(_ ids: [String], alsoOnSIMPhone: Bool) -> String? {
        let wanted = Set(ids)
        let gone = messages.filter { wanted.contains($0.id) }
        guard !gone.isEmpty else { return nil }
        if isSample { messages.removeAll { wanted.contains($0.id) }; return nil }
        if alsoOnSIMPhone {
            guard canDeleteOnSIMPhone(ids) else { return "The SIM phone can't delete these texts right now. Nothing was deleted." }
            guard sim.deleteTexts(gone.filter { $0.idOnSIMPhone != nil }) else { return "The link was lost. Some texts may already be deleted on the SIM phone." }
        }
        removedTexts += gone.map {
            HistoryMerge.Removed(id: $0.idOnSIMPhone, key: PhoneNumbers.key($0.sender), date: $0.receivedAt, out: $0.outgoing == true,
                                 hash: HistoryMerge.fingerprint(HistoryMerge.clean($0.body)))
        }
        removedTexts = Self.saveList(removedTexts, "ArcRemovedTexts")
        messages.removeAll { wanted.contains($0.id) }
        texts.save(messages)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(wanted))
        return nil
    }

    func deleteRecents(_ ids: [String]) {
        let wanted = Set(ids)
        if !isSample {
            removedCalls += recentCalls.filter { wanted.contains($0.id) }.map {
                HistoryMerge.Removed(id: $0.simID, key: PhoneNumbers.key($0.number), date: $0.date, out: $0.outgoing, hash: 0)
            }
            removedCalls = Self.saveList(removedCalls, "ArcRemovedCalls")
        }
        recentCalls.removeAll { wanted.contains($0.id) }
        saveRecents()
    }

    private static let listQueue = DispatchQueue(label: "arcring.lists", qos: .utility)
    private static func listURL(_ name: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(name + ".json")
    }
    private static func loadList(_ name: String) -> [HistoryMerge.Removed] {
        (try? Data(contentsOf: listURL(name))).flatMap { try? JSONDecoder().decode([HistoryMerge.Removed].self, from: $0) } ?? []
    }
    /// The newest 5000 are enough: the SIM phone sends its newest 500 texts and 200 calls.
    private static func saveList(_ list: [HistoryMerge.Removed], _ name: String) -> [HistoryMerge.Removed] {
        let kept = Array(list.suffix(5000)), url = listURL(name)
        listQueue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(kept).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return kept
    }

    // MARK: old texts and calls

    func knownTextIDs() -> Set<String> { Set(messages.compactMap { $0.idOnSIMPhone?.uppercased() }).union(removedTexts.compactMap { $0.id?.uppercased() }) }

    /// Merged off the main thread; done again when a text came in meanwhile.
    func takeOldTexts(_ old: [HistoryMerge.Text]) async -> Bool {
        while !isSample {
            let before = messages, gone = removedTexts, revision = textRevision
            let merged = await Task.detached(priority: .utility) { HistoryMerge.merge(before, with: old, removed: gone) }.value
            guard revision == textRevision else { continue }
            guard merged.messages != before else { return true }
            let added = Set(merged.added)
            ReadState.shared.markRead(merged.messages.filter { added.contains($0.id) })        // old texts are not news
            messages = merged.messages
            return await withCheckedContinuation { done in texts.save(messages) { done.resume(returning: $0) } }
        }
        return false
    }

    func takeOldCalls(_ old: [HistoryMerge.Call]) async {
        while !isSample {
            let before = recentCalls, gone = removedCalls
            let merged = await Task.detached(priority: .utility) { HistoryMerge.merge(before, with: old, removed: gone) }.value
            guard before == recentCalls else { continue }
            if merged != before { recentCalls = merged; saveRecents() }
            return
        }
    }

    // MARK: link

    private func noteLink(_ up: Bool) {
        let way: LinkInfo.Way = wifi.isApproved ? (wifi.isHotspot ? .hotspot : .wifi) : up ? .bluetooth : .none
        guard way != link.way else { return }
        var new = link
        if link.way != .none { new.lastSeen = Date() }
        new.since = way == .none ? nil : link.way == .none ? Date() : link.since
        new.way = way
        link = new
    }

    /// One quiet notice when the SIM phone has been away for three minutes.
    private func checkReach(_ now: TimeInterval) {
        let id = "arcring-away"
        guard !isSample, let lost = linkLostAt else {
            if toldOutOfReach { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id]) }
            toldOutOfReach = false
            return
        }
        guard tellWhenOutOfReach, stayConnected, everConnected, inBackground, !toldOutOfReach, now - lost > 180 else { return }
        toldOutOfReach = true
        let content = UNMutableNotificationContent()
        content.title = ArcLanguage.text("SIM phone is out of reach")
        content.body = ArcLanguage.text("Calls and texts arrive again as soon as it is back on the same Wi-Fi or hotspot.")
        content.interruptionLevel = .passive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil), withCompletionHandler: nil)
    }

    func wakeLoop() { startLoop() }

    /// For the optional packets. Never over Bluetooth: too slow for lists.
    @discardableResult
    func sendObject(_ object: [String: Any]) -> Bool {
        guard !isSample, wifi.isApproved, let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return wifi.send(json: data)
    }

    // MARK: sample phone

    func startSample() -> String? {
        if isSample { return nil }
        guard !isConnected, !hasCall else { return "The real SIM phone is connected. The sample is for looking around without one." }
        guard sending.isEmpty else { return "A text is still being sent. Try again in a moment." }
        stash = Stash(messages: messages, calls: recentCalls, contacts: contacts, sim: simContacts, drafts: drafts)
        isSample = true
        messages = SamplePhone.messages()
        recentCalls = SamplePhone.calls()
        contacts = []
        simContacts = SamplePhone.people
        drafts = [:]
        sim.showSample(true)
        linkChanged()
        return nil
    }

    func stopSample() {
        guard isSample, let real = stash else { return }
        stash = nil
        sending = [:]
        smsProgress = nil
        messages = real.messages
        recentCalls = real.calls
        contacts = real.contacts
        simContacts = real.sim
        isSample = false                                          // from here on changes are saved again
        drafts = real.drafts
        sim.showSample(false)
        linkChanged()
    }

    private func sampleReply(to sender: String, text: String) {
        guard SamplePhone.owns(sender) else { lastSendStatus = "This is the sample phone. That needs a real SIM phone."; return }
        let id = "sample-" + UUID().uuidString
        sending[id] = Attempt()
        smsProgress = "Sending to SIM phone"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, self.isSample, self.sending[id] != nil else { return }
            self.messages = [RelayMessage(id: id, sender: sender, body: text, receivedAt: Date(), outgoing: true)] + self.messages
            self.smsProgress = "Sent"
            self.sending[id] = nil
            ArcSounds.shared.sent()
            try? await Task.sleep(for: .seconds(2))
            guard self.isSample else { return }
            self.messages = [RelayMessage(id: id + "-answer", sender: sender, body: "This is an example answer.", receivedAt: Date())] + self.messages
            ArcSounds.shared.received()
        }
    }

    // MARK: codes as iMessage

    /// Empty switches it off. Returns what is wrong with the address, or nil.
    func setCodesAddress(_ typed: String) -> String? {
        // E-mail only, like the bridge: a phone number could be reached by a paid SMS, or be the SIM's own number.
        let address = PhoneNumbers.latin(typed).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let form = "^[a-z0-9._%+-]{1,64}@[a-z0-9.-]{1,180}[.][a-z]{2,24}$"
        guard address.isEmpty || address.range(of: form, options: .regularExpression) != nil else {
            return "Type the e-mail address where this iPhone receives iMessages."
        }
        guard address != codesAddress else { return nil }
        codesAddress = address
        UserDefaults.standard.set(address, forKey: "arcRingCodesTo")
        sendCodesAddress()
        return nil
    }

    private func sendCodesAddress() {
        let id = UUID().uuidString
        codesRequest = id
        guard isConnected, send(BridgePacket(type: "codes_to", id: id, body: codesAddress)) else {
            codesStatus = codesAddress.isEmpty ? "" : "Waiting for the SIM phone."
            return
        }
        codesStatus = codesAddress.isEmpty ? "" : "No answer from the SIM phone yet. It may need a newer ArcRing Bridge."
    }

    private func existingThread(for sender: String) -> String {
        if messages.contains(where: { $0.sender == sender }) { return sender }
        let key = Self.numberKey(sender)
        return messages.first(where: { Self.numberKey($0.sender) == key })?.sender ?? sender
    }

    // MARK: packets

    @discardableResult
    private func send(_ packet: BridgePacket) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(packet), data.count <= 65536 else {
            lastSendStatus = "Message too long"
            return false
        }
        if wifi.isApproved { return wifi.send(json: data) }
        guard let peripheral, commandCharacteristic != nil else { lastSendStatus = "Connect your SIM phone first"; return false }
        var size = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &size) { Data($0) }
        frame.append(data)
        let chunkSize = max(1, min(20, peripheral.maximumWriteValueLength(for: .withResponse)))
        for offset in stride(from: 0, to: frame.count, by: chunkSize) {
            writes.append(frame.subdata(in: offset..<min(offset + chunkSize, frame.count)))
        }
        flushWrites()
        return true
    }

    private func flushWrites() {
        guard !writing, !writes.isEmpty, let peripheral, let commandCharacteristic else { return }
        writing = true
        peripheral.writeValue(writes.removeFirst(), for: commandCharacteristic, type: .withResponse)
    }

    private func notify(id: String, title: String, body: String, route: [String: String] = [:]) {
        let content = UNMutableNotificationContent()
        content.title = ArcLanguage.text(title)
        content.body = ArcLanguage.text(body)                     // names and numbers have no translation and stay as they are
        content.sound = .default
        content.userInfo = route
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private func consume(_ data: Data, overWiFi: Bool) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        struct Head: Decodable { let type: String }
        guard let head = try? decoder.decode(Head.self, from: data) else { return }
        if SimFeatures.packetTypes.contains(head.type) {
            if overWiFi, wifi.isApproved { sim.receive(head.type, data) }
            return
        }
        guard let packet = try? decoder.decode(BridgePacket.self, from: data) else { return }
        switch packet.type {
        case "relay_checked":
            if overWiFi { wifi.noteHeartbeat() }
        case "hello":
            gotHello(overWiFi: overWiFi)
        case "approval_required":
            setupTimer?.cancel()
            if overWiFi { wifi.noteAwaitingApproval(); linkChanged() }
            status = "Waiting for approval · tap GO on the SIM phone"
        case "audio_endpoint":
            if overWiFi { lastEndpointAt = arcUptime() }
            if let body = packet.body { CallAudioLink.shared.configure(endpoint: body) }
        case "codes_status":
            guard let body = packet.body, !codesAddress.isEmpty, packet.id == nil || packet.id == codesRequest else { return }
            codesStatus = body
            // It was not passed on after all: show it again, with sound.
            if !codesForwarded, let last = silentCode, arcUptime() - last.at < 60, ReadState.shared.isUnread(last.message) {
                textNotices.show(last.message, name: last.name, code: last.code, quiet: false)
                silentCode = nil
            }
        case "wake_beacon":
            if let body = packet.body { beacon.learn(body) }
        case "incoming_call": callIncoming(packet)
        case "call_dialing": if let id = packet.id { callDialing(id, number: packet.callerNumber) }
        case "call_active": if let id = packet.id { callActive(id) }
        case "call_held":
            guard let id = packet.id else { return }
            bridgeReportsHeld = true
            reported.insert(id)
            if hangUps[id] != nil { sendHangUp(id); return }
            simHeld.insert(id)
            if simActive == id { simActive = nil }
            exchangeIfSwapped()
        case "call_ended": if let id = packet.id { callEnded(id) }
        case "call_status": callStatus(packet)
        case "sms_status": smsStatus(packet)
        case "sms": textArrived(packet)
        case "contact_start":
            guard let id = packet.id else { return }
            importedEntries = []; contactPage = 0; contactTransfer = id
            contactProgress = "Receiving SIM phone contacts..."
            nextContactPage(id)
        case "contact_page":
            guard let id = packet.id, id == contactTransfer, packet.body == String(contactPage), let entries = packet.entries else { return }
            importedEntries.append(contentsOf: entries)
            contactProgress = "Received " + String(importedEntries.count) + " numbers"
            contactPage += 1
            nextContactPage(id)
        case "contact_end":
            guard let id = packet.id, id == contactTransfer else { return }
            mergeContacts(importedEntries)
            contactProgress = "Imported " + String(importedEntries.count) + " SIM phone numbers"
            contactTransfer = nil; importedEntries = []
        case "contact":
            if let number = packet.callerNumber { mergeContacts([PhoneEntry(name: packet.callerName ?? number, number: number)]) }
        default:
            break
        }
    }

    // MARK: contacts

    @Published private(set) var contacts: [PhoneEntry] = [] { didSet { nameIndex = nil } }
    @Published private(set) var hasDeviceContactAccess = false
    @Published private(set) var deviceContactError: String?
    @Published private(set) var contactProgress = ""
    @Published private var deviceContacts: [PhoneEntry] = [] { didSet { nameIndex = nil } }
    @Published private var blockedNumbers = Set(UserDefaults.standard.stringArray(forKey: "arcRingBlockedNumbers") ?? [])
    @Published private var contactNames: [String: String] = (UserDefaults.standard.dictionary(forKey: "arcRingContactNames") as? [String: String]) ?? [:] {
        didSet { nameIndex = nil }
    }
    private var nameIndex: [String: String]? { didSet { if nameIndex == nil { everyone = nil } } }
    private var everyone: [PhoneEntry]?

    /// The SIM phone's address book, as it was at the last sync.
    @Published private var simContacts: [SimContact] = [] {
        didSet {
            nameIndex = nil
            simByKey = Dictionary(simContacts.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    private var simByKey: [String: SimContact] = [:]
    private struct DevicePhone: Equatable, Sendable { let name: String; let label: String?; let identifier: String; let hasPhoto: Bool }
    private var deviceInfo: [String: DevicePhone] = [:]

    var shouldRequestContacts: Bool { CNContactStore.authorizationStatus(for: .contacts) == .notDetermined }

    /// One key for +98 912…, 0098912… and 0912…; names such as "Bank" stay names.
    private static func numberKey(_ value: String) -> String {
        let digits = PhoneEntry.digits(value)
        return digits.isEmpty ? value.lowercased() : PhoneEntry.national(digits)
    }

    func renameContact(_ number: String, name: String) {
        contactNames[PhoneEntry.digits(number)] = name
        UserDefaults.standard.set(contactNames, forKey: "arcRingContactNames")
        refreshCallNames()
    }

    var blockedList: [String] { blockedNumbers.sorted() }

    func isBlocked(_ number: String) -> Bool {
        let digits = PhoneEntry.digits(number)
        guard !digits.isEmpty, !blockedNumbers.isEmpty else { return false }
        let key = PhoneEntry.national(digits)
        return blockedNumbers.contains { PhoneEntry.national($0) == key }
    }

    func toggleBlocked(_ number: String) {
        let digits = PhoneEntry.digits(number)
        guard !digits.isEmpty else { return }
        if isBlocked(number) {
            let key = PhoneEntry.national(digits)
            blockedNumbers = blockedNumbers.filter { PhoneEntry.national($0) != key }
        } else {
            blockedNumbers.insert(digits)
        }
        UserDefaults.standard.set(Array(blockedNumbers), forKey: "arcRingBlockedNumbers")
    }

    func refreshDeviceContacts(requestAccess: Bool = false) async {
        do {
            if requestAccess, CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
                _ = try await CNContactStore().requestAccess(for: .contacts)
            }
            let status = CNContactStore.authorizationStatus(for: .contacts)
            hasDeviceContactAccess = status == .authorized
            if #available(iOS 18.0, *), status == .limited { hasDeviceContactAccess = true }
            guard hasDeviceContactAccess else {
                deviceContacts = []; deviceInfo = [:]
                deviceContactError = requestAccess ? "Contacts access is off in iPhone Settings." : nil
                return
            }
            let (found, info) = try await Task.detached(priority: .userInitiated) { () -> ([PhoneEntry], [String: DevicePhone]) in
                let keys: [CNKeyDescriptor] = [
                    CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                    CNContactPhoneNumbersKey as CNKeyDescriptor,
                    CNContactImageDataAvailableKey as CNKeyDescriptor
                ]
                var items: [PhoneEntry] = []
                var info: [String: DevicePhone] = [:]
                try CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
                    let name = CNContactFormatter.string(from: contact, style: .fullName)
                    for phone in contact.phoneNumbers {
                        let number = phone.value.stringValue
                        items.append(PhoneEntry(name: name ?? number, number: number))
                        let key = PhoneNumbers.key(number)
                        guard let name, info[key] == nil else { continue }
                        let label = phone.label.map { CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: $0) }
                        info[key] = DevicePhone(name: name, label: label, identifier: contact.identifier, hasPhoto: contact.imageDataAvailable)
                    }
                }
                return (items, info)
            }.value
            deviceContacts = found
            if info != deviceInfo { deviceInfo = info; ContactPhotos.shared.forget() }
            deviceContactError = nil
            refreshCallNames()
        } catch {                                                 // e.g. phone still locked: keep what we had
            deviceContactError = error.localizedDescription
        }
    }

    func searchContacts(_ query: String) -> [PhoneEntry] {
        let list: [PhoneEntry]
        if let everyone { list = everyone } else {
            // One row per number, the iPhone's own contact first: 0912… and +98 912… are the same person.
            var seen = Set<String>()
            list = (deviceContacts + contacts + simContacts.map { PhoneEntry(name: $0.name, number: $0.number) })
                .filter { !$0.dialableNumber.isEmpty && seen.insert(PhoneNumbers.key($0.number)).inserted }
                .map { PhoneEntry(name: displayName($0.number) ?? $0.name, number: $0.number) }
            everyone = list
        }
        return list.compactMap { entry -> (PhoneEntry, Int)? in
            entry.matchScore(query).map { (entry, $0) }
        }.sorted { first, second in
            if first.1 != second.1 { return first.1 < second.1 }
            let order = first.0.name.localizedStandardCompare(second.0.name)
            return order == .orderedSame ? first.0.number < second.0.number : order == .orderedAscending
        }.map { $0.0 }
    }

    func mergeContacts(_ entries: [PhoneEntry]) {
        var byNumber: [String: PhoneEntry] = [:]
        for entry in contacts + entries where !entry.dialableNumber.isEmpty {
            byNumber[entry.dialableNumber] = entry
        }
        contacts = byNumber.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !isSample, let data = try? JSONEncoder().encode(contacts) { UserDefaults.standard.set(data, forKey: "androidContacts") }
        refreshCallNames()
    }

    private func nextContactPage(_ id: String) {
        send(BridgePacket(type: "contact_next", id: id, body: String(contactPage)))
    }

    /// Looked up for every row on screen, so it reads from an index instead of walking all contacts each time.
    func displayName(_ sender: String) -> String? {
        guard !sender.isEmpty else { return nil }
        let index: [String: String]
        if let nameIndex { index = nameIndex } else {
            var made: [String: String] = [:]
            for entry in deviceContacts + contacts + simContacts.map({ PhoneEntry(name: $0.name, number: $0.number) }) where !entry.name.trimmingCharacters(in: .whitespaces).isEmpty {
                let key = PhoneNumbers.key(entry.number)
                if !key.isEmpty, made[key] == nil, PhoneNumbers.key(entry.name) != key { made[key] = entry.name }
            }
            for (digits, name) in contactNames where !digits.isEmpty && !name.isEmpty { made[PhoneNumbers.key(digits)] = name }
            nameIndex = made
            index = made
        }
        return index[PhoneNumbers.key(sender)]
    }

    var simContactCount: Int { simContacts.count }

    /// Who is this, and which address book says so.
    func contactInfo(_ number: String) -> ContactInfo? {
        guard let name = displayName(number) else { return nil }
        let key = PhoneNumbers.key(number)
        if let device = deviceInfo[key] { return ContactInfo(name: name, number: number, label: device.label, source: .iPhone) }
        if contacts.contains(where: { PhoneNumbers.key($0.number) == key }) { return ContactInfo(name: name, number: number, label: nil, source: .arcRing) }
        if let contact = simByKey[key] { return ContactInfo(name: name, number: number, label: contact.label, source: .simPhone) }
        return ContactInfo(name: name, number: number, label: nil, source: .arcRing)
    }

    func takeSimContacts(_ list: [SimContact], photos: [String: Data]) async -> Bool {
        let (unique, saved) = await Task.detached(priority: .utility) { () -> ([SimContact], Bool) in
            let unique = SimContacts.unique(list)
            return (unique, SimContacts.Store.save(unique, newPhotos: photos))
        }.value
        guard saved, !isSample else { return false }
        simContacts = unique
        // Copies from the old kind of import: the SIM phone's own list replaces them.
        let same = contacts.filter { simByKey[PhoneNumbers.key($0.number)]?.name == $0.name }.map(\.number)
        if !same.isEmpty {
            let gone = Set(same)
            contacts.removeAll { gone.contains($0.number) }
            if let data = try? JSONEncoder().encode(contacts) { UserDefaults.standard.set(data, forKey: "androidContacts") }
        }
        ContactPhotos.shared.forget()
        refreshCallNames()
        return true
    }

    func changeSimContact(old: String?, new: SimContact?) async {
        guard !isSample else { return }
        simContacts = SimContacts.replacing(old, with: new, in: simContacts)
        let list = simContacts
        _ = await Task.detached(priority: .utility) { SimContacts.Store.save(list, newPhotos: nil) }.value
        refreshCallNames()
    }

    /// Contacts first, then the name the SIM phone sent along. Nil when all there is, is the number.
    private func name(for number: String, sent: String?) -> String? {
        if let name = displayName(number) { return name }
        guard let sent = sent?.trimmingCharacters(in: .whitespacesAndNewlines), !sent.isEmpty,
              PhoneNumbers.key(sent) != PhoneNumbers.key(number) else { return nil }
        return sent
    }

    /// Contacts arrived or changed during a call: put the name on it, here and on the lock screen.
    private func refreshCallNames() {
        func renamed(_ call: RelayCall?) -> RelayCall? {
            guard var call, let name = displayName(call.callerNumber), name != call.callerName else { return nil }
            call.callerName = name
            return call
        }
        if let call = renamed(current?.call) {
            current?.call = call
            publishCall()
            callKit?.refresh(call)
        }
        if let call = renamed(held?.call) { held?.call = call }
        if let call = renamed(waitingCall) { waitingCall = call }
    }

    // MARK: Bluetooth fallback

    private func searchBluetooth() {
        guard central.state == .poweredOn, peripheral == nil, !wifi.isApproved else { return }
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func resetBluetooth() {
        setupTimer?.cancel()
        peripheral = nil
        commandCharacteristic = nil
        bluetoothApproved = false
        restoringSubscription = false
        writes.removeAll(); writing = false; receiveBuffer.removeAll()
    }

    /// Let go of Bluetooth on purpose. The bridge stops sending call events when its Bluetooth side goes away, even when
    /// Wi-Fi is fine, so introduce ourselves again right after.
    private func dropBluetooth() {
        guard let device = peripheral else {
            if central.state == .poweredOn, central.isScanning { central.stopScan() }
            return
        }
        resetBluetooth()
        if central.state == .poweredOn { central.cancelPeripheralConnection(device) }
        greetAgain()
    }

    private func greetAgain() {
        guard wifi.isApproved else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if let self, self.wifi.isApproved { self.wifi.sayHello() }
        }
    }

    /// Bluetooth went away by itself. Touches nothing that runs over Wi-Fi.
    private func bluetoothLost(_ reason: String?) {
        resetBluetooth()
        if wifi.isApproved { greetAgain(); return }
        if let reason { connectionError = reason }
        linkChanged()                                             // the loop searches again
    }

    private func watchSetup(_ device: CBPeripheral) {
        setupTimer?.cancel()
        setupTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(18))
            guard !Task.isCancelled, let self, self.peripheral === device, !self.bluetoothApproved else { return }
            if self.central.state == .poweredOn { self.central.cancelPeripheralConnection(device) }
            self.bluetoothLost(nil)
        }
    }
}

extension BluetoothBridgeService: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let device = restored.first {
            restoringSubscription = true
            keeper.permit()
            peripheral = device
            device.delegate = self
            watchSetup(device)                                    // continued in centralManagerDidUpdateState
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            let had = peripheral != nil
            resetBluetooth()
            if had && !wifi.isApproved { linkChanged() }
            return
        }
        guard let device = peripheral else { return }             // Wi-Fi first; the loop searches Bluetooth after 20 s
        if device.state == .connected { device.discoverServices([Self.serviceUUID]) } else { central.connect(device) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.peripheral == nil, !wifi.isApproved else { return }
        self.peripheral = peripheral
        watchSetup(peripheral)
        peripheral.delegate = self
        if !wifi.isReady { status = "Connecting to SIM phone over Bluetooth" }
        central.stopScan()
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        bluetoothLost(error?.localizedDescription ?? "Bluetooth could not connect to the SIM phone.")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else { return }
        watchSetup(peripheral)
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        bluetoothLost(nil)
    }
}

extension BluetoothBridgeService: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard self.peripheral === peripheral else { return }
        if invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }) { central.cancelPeripheralConnection(peripheral) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.eventUUID, Self.commandUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if error != nil { central.cancelPeripheralConnection(peripheral); return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == Self.commandUUID { commandCharacteristic = characteristic }
            if characteristic.uuid == Self.eventUUID { peripheral.setNotifyValue(true, for: characteristic) }
        }
        if restoringSubscription, service.characteristics?.contains(where: { $0.uuid == Self.eventUUID && $0.isNotifying }) == true {
            restoringSubscription = false
            if !wifi.isApproved { send(BridgePacket(type: "resume", id: UUID().uuidString)) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, let error else { return }
        if !wifi.isApproved { connectionError = "Bluetooth pairing: " + error.localizedDescription }
        central.cancelPeripheralConnection(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral else { return }
        writing = false
        guard error != nil else { flushWrites(); return }
        writes.removeAll()
        if !wifi.isApproved { lastSendStatus = "Bluetooth send failed. Reconnecting…" }
        central.cancelPeripheralConnection(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral else { return }
        guard characteristic.uuid == Self.eventUUID, error == nil, let data = characteristic.value else { return }
        receiveBuffer.append(data)
        while receiveBuffer.count >= 4 {
            let length = receiveBuffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0 && length <= 65536 else { receiveBuffer.removeAll(); return }
            guard receiveBuffer.count >= Int(length) + 4 else { break }
            let payload = Data(receiveBuffer.dropFirst(4).prefix(Int(length)))
            receiveBuffer = Data(receiveBuffer.dropFirst(4 + Int(length)))
            consume(payload, overWiFi: false)
        }
    }
}

extension BluetoothBridgeService: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let route: NotificationDestination?
        if let sender = info["message"] as? String { route = .message(sender) }
        else if info["call"] != nil { route = .recents }
        else { route = nil }
        let reconnect = info["reconnect"] != nil
        let action = response.actionIdentifier
        let sender = info["message"] as? String, code = info["code"] as? String
        let typed = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor in
            if action != UNNotificationDefaultActionIdentifier {  // a button: stay where we are
                if action == TextNotices.reply, let sender, let typed { await self.replyFromNotification(typed, to: sender) }
                else if action == TextNotices.read, let sender { self.markRead(sender) }
                else if action == TextNotices.copy, let code { self.copyCode(code) }
                completionHandler()
                return
            }
            if let route { self.notificationDestination = route }
            if reconnect { self.reconnectAfterStop() }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let request = notification.request
        if TextNotices.isText(request) {
            let id = request.identifier, quiet = request.content.sound == nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))    // an open conversation marks the text as seen first
                let seen = self.messages.first { $0.id == id }.map { !ReadState.shared.isUnread($0) } ?? false
                if seen { ArcSounds.shared.received() }
                completionHandler(seen ? [] : quiet ? [.banner, .list] : [.banner, .sound, .list])
            }
            return
        }
        // We are alive and on screen, so "ArcRing stopped" would be wrong.
        completionHandler(notification.request.identifier == SafetyNotice.id ? [] : [.banner, .sound, .list])
    }
}

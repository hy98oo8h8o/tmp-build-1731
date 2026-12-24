import AVFoundation
import Foundation
import Network
import UIKit

/// Seconds that never jump when the clock or time zone changes.
func arcUptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

/// Control link to the SIM phone (iPhone 5) over Wi-Fi: home Wi-Fi (found by Bonjour) or the SIM phone's own
/// Personal Hotspot when you're out (the SIM phone is always 172.20.10.1 there). Same framing as Bluetooth:
/// 4-byte big-endian length + JSON. The first packet is "wifi_hello" with this phone's private key; the SIM phone
/// asks once for approval and remembers the key.
///
/// A socket that is open is not proof that anybody is there: iOS accepts connections for a frozen bridge app, and a
/// phone that walks out of range never closes its side. So the link only counts as up after the bridge said hello,
/// and it is checked with a heartbeat ("relay_check", answered by every bridge since before 0.6.18).
@MainActor
final class WiFiLink {
    static let port: NWEndpoint.Port = 47497
    /// The socket is open.
    private(set) var isReady = false
    /// The bridge app answered and accepted this phone.
    private(set) var isApproved = false
    /// The SIM phone's address on this connection.
    private(set) var host: String?
    /// Its own Personal Hotspot always has this address.
    var isHotspot: Bool { host == "172.20.10.1" }
    var onPayload: ((Data) -> Void)?
    var onState: ((Bool) -> Void)?
    /// A plain sentence when iOS itself blocks the search (Local Network permission), nil when it is fine.
    var onProblem: ((String?) -> Void)?
    /// A call is going on: check and reconnect faster.
    var urgent = false { didSet { if urgent && !oldValue && running { startLoop() } } }
    /// App in the background: fewer checks, to save battery.
    var relaxed = false

    private var running = false
    private var browser: NWBrowser?
    private var candidate: NWConnection?         // tried ONE at a time: parallel tries to the same SIM phone knock each other off
    private var candidateSince: TimeInterval = 0
    private var candidateEndpoint: NWEndpoint?
    private var queue: [NWEndpoint] = []
    private var active: NWConnection?
    private var buffer = Data()
    private var loop: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var pathSignature: String?

    private var connectedAt: TimeInterval = 0
    private var searchingSince: TimeInterval = 0
    private var lastHeard: TimeInterval = 0
    private var pingSentAt: TimeInterval?
    private var pingPatience: TimeInterval = 6
    private var lastPing: TimeInterval = 0
    private var awaitingApproval = false
    private var answersPings = false

    private let key: String = {
        if let saved = UserDefaults.standard.string(forKey: "arcRingWiFiKey") { return saved }
        let made = UUID().uuidString + UUID().uuidString
        UserDefaults.standard.set(made, forKey: "arcRingWiFiKey")
        return made
    }()
    private var lastHost: String? {
        get { UserDefaults.standard.string(forKey: "arcRingWiFiHost") }
        set { UserDefaults.standard.set(newValue, forKey: "arcRingWiFiHost") }
    }

    func start() {
        guard !running else { return }
        running = true
        searchingSince = arcUptime()
        startBrowser()
        startMonitor()
        startLoop()
    }

    /// Hang up on purpose (only when "stay connected" is switched off and the app leaves the screen).
    func pause() {
        running = false
        loop?.cancel(); loop = nil
        monitor?.cancel(); monitor = nil; pathSignature = nil
        browser?.cancel(); browser = nil
        clearSearch()
        closeActive()
    }

    /// The Connect / tap-to-retry buttons: forget everything and begin again.
    func restart() {
        pause()
        start()
    }

    /// The app came back or the network changed: prove within 3 seconds that the link is alive, or replace it.
    func verifyNow() {
        guard running else { start(); return }
        if active == nil { searchingSince = arcUptime(); clearSearch(); startLoop(); return }
        if isApproved, pingSentAt == nil { sendPing(patience: 3) }
        startLoop()
    }

    /// Introduce ourselves again on the open socket. Heals a bridge that stopped sending events after its Bluetooth dropped.
    func sayHello() {
        guard active != nil else { return }
        sendPacket(["type": "wifi_hello", "id": UUID().uuidString, "body": key])
    }

    /// The bridge service tells us what the packets meant.
    func noteApproved() {
        guard active != nil else { return }
        if !isApproved { lastPing = -100 }                        // first heartbeat right away
        isApproved = true; awaitingApproval = false; pingSentAt = nil
        startLoop()
    }
    func noteAwaitingApproval() { isApproved = false; awaitingApproval = true }
    func noteHeartbeat() { answersPings = true }

    // MARK: the loop

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = self?.step() else { return }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// One look at the link; returns the seconds until the next look.
    private func step() -> Double {
        let now = arcUptime()
        guard active != nil else {
            if browser == nil { startBrowser() }
            if candidate != nil, now - candidateSince > 6 {       // Bonjour lookups have no time limit of their own
                dropCandidate()
                attemptNext()
            }
            if candidate == nil && queue.isEmpty { tryDirect() }
            let searching = now - searchingSince
            if urgent || !relaxed { return 3 }
            return searching < 60 ? 3 : searching < 600 ? 10 : 30
        }
        if !isApproved {
            // Connected but nobody home (frozen bridge app): try again instead of looking connected forever.
            if !awaitingApproval && now - connectedAt > 8 { dropActive(); return 1 }
            return 3
        }
        if let sent = pingSentAt {
            if lastHeard >= sent { pingSentAt = nil }
            else if now - sent > pingPatience, answersPings || now - lastHeard > 75 { dropActive(); return 1 }
            else if now - sent > 30 { pingSentAt = nil }          // a bridge that never answers pings
            else { return 1 }
        }
        let every: Double = urgent ? 5 : relaxed ? 20 : 10
        let due = lastPing + every - now
        if due <= 0 { sendPing(patience: 6); return 2 }
        return max(1, due)
    }

    private func sendPing(patience: TimeInterval) {
        lastPing = arcUptime()
        pingSentAt = lastPing
        pingPatience = patience
        sendPacket(["type": "relay_check", "id": UUID().uuidString])
    }

    // MARK: finding the SIM phone

    private func startBrowser() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_arcring._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self, self.active == nil else { return }
                for r in results { self.enqueue(r.endpoint) }
            }
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            Task { @MainActor in
                guard let self, let b, self.browser === b else { return }
                switch state {
                case .ready:
                    self.onProblem?(nil)
                case .waiting(let error):
                    if case .dns(let code) = error, code == -65570 {          // kDNSServiceErr_PolicyDenied
                        self.onProblem?("Local Network is off for ArcRing. Turn it on in Settings > ArcRing.")
                    }
                case .failed:
                    b.cancel()
                    self.browser = nil                                       // the loop starts a fresh one
                default:
                    break
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// Joining, leaving or switching networks: react at once instead of waiting for a timeout.
    private func startMonitor() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self, weak m] path in
            let names = path.availableInterfaces.map { $0.name }.joined(separator: ",")
            let gateways = path.gateways.map { "\($0)" }.joined(separator: ",")
            let signature = "\(path.status)|\(names)|\(gateways)"
            Task { @MainActor in
                guard let self, let m, self.monitor === m else { return }
                let before = self.pathSignature
                self.pathSignature = signature
                if let before, before != signature { self.verifyNow() }
            }
        }
        m.start(queue: .main)
        monitor = m
    }

    /// SIM phone's hotspot address, plus wherever we last found it on Wi-Fi.
    private func tryDirect() {
        guard running else { return }
        if let lastHost, !lastHost.isEmpty { enqueue(.hostPort(host: NWEndpoint.Host(lastHost), port: Self.port)) }
        if let browser { for r in browser.browseResults { enqueue(r.endpoint) } }
        enqueue(.hostPort(host: "172.20.10.1", port: Self.port))
    }

    private func enqueue(_ endpoint: NWEndpoint) {
        guard running, active == nil, candidateEndpoint != endpoint, !queue.contains(endpoint) else { return }
        queue.append(endpoint)
        attemptNext()
    }

    private func attemptNext() {
        guard running, active == nil, candidate == nil, !queue.isEmpty else { return }
        attempt(queue.removeFirst())
    }

    private func attempt(_ endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 4
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.prohibitedInterfaceTypes = [.cellular]          // the SIM phone is never on the other side of mobile data
        let c = NWConnection(to: endpoint, using: parameters)
        candidate = c
        candidateSince = arcUptime()
        candidateEndpoint = endpoint
        c.stateUpdateHandler = { [weak self, weak c] state in
            Task { @MainActor in
                guard let self, let c else { return }
                switch state {
                case .ready: self.adopt(c)
                case .failed, .cancelled: self.drop(c)
                case .waiting: if self.active === c { self.drop(c) } else { c.cancel() }
                default: break
                }
            }
        }
        c.start(queue: .main)
    }

    private func adopt(_ c: NWConnection) {
        guard running, active == nil, candidate === c else { c.cancel(); return }
        candidate = nil; candidateEndpoint = nil; queue = []
        active = c
        if case .hostPort(let host, _) = c.currentPath?.remoteEndpoint ?? c.endpoint {
            let text = "\(host)".split(separator: "%").first.map(String.init) ?? ""
            self.host = text
            if !text.isEmpty, !text.contains(":") { lastHost = text }
        }
        buffer = Data()
        connectedAt = arcUptime(); lastHeard = connectedAt; lastPing = connectedAt
        pingSentAt = nil; awaitingApproval = false; isApproved = false; answersPings = false
        receive(c)
        sayHello()
        setReady(true)
        startLoop()
    }

    // MARK: closing

    private func clearSearch() {
        queue = []
        dropCandidate()
    }

    private func dropCandidate() {
        let c = candidate
        candidate = nil; candidateEndpoint = nil
        c?.cancel()
    }

    private func closeActive() {
        let c = active
        active = nil
        isApproved = false; awaitingApproval = false; pingSentAt = nil
        buffer = Data()
        c?.cancel()
        setReady(false)
    }

    /// The live connection is dead: close it and look again right away.
    private func dropActive() {
        guard active != nil else { return }
        closeActive()
        searchingSince = arcUptime()
        if running { startLoop() }
    }

    private func drop(_ c: NWConnection) {
        if candidate === c {
            candidate = nil; candidateEndpoint = nil
            attemptNext()
        } else if active === c {
            dropActive()
        }
    }

    private func setReady(_ ready: Bool) {
        guard isReady != ready else { return }
        isReady = ready
        onState?(ready)
    }

    // MARK: bytes

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak c] data, _, done, error in
            Task { @MainActor in
                guard let self, let c, self.active === c else { return }
                if let data, !data.isEmpty {
                    self.lastHeard = arcUptime()
                    self.buffer.append(data)
                    self.drain()
                }
                guard self.active === c else { return }           // a packet can make us reconnect
                if done || error != nil { self.dropActive(); return }
                self.receive(c)
            }
        }
    }

    private func drain() {
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length > 0 && length <= 65536 else { dropActive(); return }
            guard buffer.count >= Int(length) + 4 else { break }
            let payload = Data(buffer.dropFirst(4).prefix(Int(length)))
            buffer = Data(buffer.dropFirst(4 + Int(length)))
            onPayload?(payload)
        }
    }

    private func sendPacket(_ object: [String: String]) {
        if let data = try? JSONSerialization.data(withJSONObject: object) { send(json: data) }
    }

    @discardableResult
    func send(json data: Data) -> Bool {
        guard let active, data.count <= 65536 else { return false }
        var size = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &size) { Data($0) }
        frame.append(data)
        active.send(content: frame, completion: .contentProcessed { [weak self, weak active] error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, let active, self.active === active else { return }
                self.dropActive()
            }
        })
        return true
    }
}

/// Keeps ArcRing running after H leaves the app, so the Wi-Fi link stays open and calls still arrive.
///
/// iOS freezes an app a few seconds after it leaves the screen, and a normal Apple ID gets no VoIP push to wake it.
/// What iOS does allow is an app that is playing audio. This plays silence in a session that mixes with everything:
/// music keeps playing, the lock-screen player is not touched, nothing is recorded.
///
/// Cost: the phone's audio path and Wi-Fi never fully sleep, so the battery drains somewhat faster, day and night.
/// It cannot survive: swiping ArcRing away in the app switcher, a restart of the phone, or iOS closing the app when
/// memory runs out. After any of those, ArcRing must be opened once or woken by the Shortcuts action. A long call in another app can also freeze it.
@MainActor
final class LinkKeeper {
    var enabled = true {
        didSet { if !enabled && oldValue { stop() } }
    }
    /// Started by iOS in the background, an app may not touch the audio before it has a reason to (Apple's forum has reports
    /// of the process being killed for it). `permit()` is that reason: on screen, the Shortcuts action, a wake-up or a call.
    private var permitted = false
    func permit() { permitted = true }
    /// The silence is really playing, so iOS keeps us awake.
    var isHolding: Bool { player?.isPlaying ?? false }
    /// A call owns the audio session; hands off until `resumeAfterCall`.
    private(set) var yielded = false

    private var player: AVAudioPlayer?
    private var lastAttempt: TimeInterval = -100
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = raw == AVAudioSession.InterruptionType.began.rawValue
            Task { @MainActor in self?.interrupted(began: began) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.ensure() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.player = nil                                // every audio object died with the media server
                self?.ensure(force: true)
            }
        })
    }

    /// Start the silence, or start it again if something stopped it. Safe to call often.
    func ensure(force: Bool = false) {
        guard enabled, permitted, !yielded else { return }
        if player?.isPlaying == true { return }
        let now = arcUptime()
        guard force || now - lastAttempt > 3 else { return }
        lastAttempt = now
        holdAwake()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setPreferredIOBufferDuration(0.09)       // calls ask for 0.02; silence can wake the phone far less often
            try session.setActive(true)
            let p: AVAudioPlayer
            if let player { p = player } else {
                p = try AVAudioPlayer(data: Self.silence, fileTypeHint: AVFileType.wav.rawValue)
                p.numberOfLoops = -1
                player = p
            }
            if p.play() { releaseAwake() } else { player = nil }
        } catch {
            player = nil                                          // another app holds the audio (a phone call): tried again soon
        }
    }

    private func stop() {
        player?.stop()
        player = nil
        if !yielded { try? AVAudioSession.sharedInstance().setActive(false) }
        releaseAwake()
    }

    /// A call is about to need the audio: let go completely, so CallKit can activate it cleanly for the call.
    func yieldToCall(deactivate: Bool = true) {
        guard !yielded else { return }
        yielded = true
        permitted = true
        holdAwake()
        guard let player else { return }
        player.stop()
        self.player = nil
        if deactivate { try? AVAudioSession.sharedInstance().setActive(false) }
    }

    func resumeAfterCall() {
        guard yielded else { return }
        yielded = false
        if enabled { ensure(force: true) } else { releaseAwake() }
    }

    private func interrupted(began: Bool) {
        guard !yielded else { return }
        if began { holdAwake() }                                  // about 30 s to get the audio back before iOS may freeze us
        else { ensure(force: true) }
    }

    func holdAwake() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "arcring.link") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.releaseAwake()
            }
        }
    }

    func releaseAwake() {
        guard backgroundTask != .invalid else { return }
        let ending = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(ending)
    }

    /// Ten seconds of nothing: 8 kHz, 16-bit, mono WAV. Long, so the loop point costs almost no work.
    private static let silence: Data = {
        let rate: UInt32 = 8000, bytes: UInt32 = rate * 2 * 10
        var wav = Data()
        func add32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func add16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); add32(36 + bytes)
        wav.append(contentsOf: Array("WAVEfmt ".utf8)); add32(16)
        add16(1); add16(1); add32(rate); add32(rate * 2); add16(2); add16(16)
        wav.append(contentsOf: Array("data".utf8)); add32(bytes)
        wav.append(Data(count: Int(bytes)))
        return wav
    }()
}

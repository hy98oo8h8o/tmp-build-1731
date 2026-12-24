import AVFoundation
import Network

/// What the call sound is doing right now, for a diagnostics page. No names or numbers in it.
struct CallAudioStats: Equatable {
    var running = false
    var connected = false
    /// Sound packets with the caller's voice, received in the last second (0 = the SIM phone sends nothing).
    var packetsIn = 0
    /// Your voice, sent in the last second (50 is right).
    var packetsOut = 0
    /// Any answer from the SIM phone in the last second, hello answers included.
    var answers = 0
    /// Caller's voice waiting to be played, and the reserve the link aims for.
    var delayMs = 0, reserveMs = 0
    /// This call so far: times the sound ran dry, packets known to be lost, big catch-ups, share of hidden gaps.
    var gaps = 0, lost = 0, catchUps = 0
    var hiddenPercent = 0.0
    /// Longest time between two packets with your voice in this call, in ms. 20 is right; the first 2 seconds do not count.
    var longestPauseMs = 0
    /// 0...1 peaks over the last second. micLevel 0 for long = the microphone delivers silence.
    var micLevel: Float = 0, callerLevel: Float = 0
    /// Times the microphone/speaker unit had to be restarted during this call.
    var audioRestarts = 0
    var route = ""
    var lastError: String?
}

/// Two-way call audio with the SIM phone (jailbroken iPhone 5) over Wi-Fi: home Wi-Fi, or the SIM phone's own
/// Personal Hotspot when you're out (that local link keeps working during a call even when mobile data drops).
///   SIM phone -> here : 'ARC1' | stream u8 | kind u8 | sequence u16 (0 = none) | rate u32 | int16 mono samples  (the caller's voice)
///   here -> SIM phone : 'ARC2' | token u32 | rate u32 | int16 mono samples                     (your microphone, 20 ms each)
///                       'ARC0' | token u32 | 0 u32  keep-alive, so the SIM phone learns where to send audio
///
/// Threads: `queue` = network and all state below marked (queue); `audioQueue` = the audio session and unit, which can block
/// for a while; the audio thread only touches CallAudioUnit. Public calls may come from any thread.
final class CallAudioLink {
    static let shared = CallAudioLink()

    private final class Link {
        let host: NWEndpoint.Host
        let connection: NWConnection
        let born: Double
        var ready = false, dead = false
        var lastHeard = 0.0
        init(host: NWEndpoint.Host, connection: NWConnection, born: Double) { self.host = host; self.connection = connection; self.born = born }
    }

    private let queue = DispatchQueue(label: "arcring.callaudio", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "arcring.callaudio.unit", qos: .userInteractive)

    // (queue)
    private var hosts: [NWEndpoint.Host] = []
    private var port: NWEndpoint.Port = 47496
    private var token: UInt32 = 0
    private var links: [Link] = []
    private var active: Link?
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var picker = CallAudioStreamPicker()
    private var playingStream: UInt8?
    private var resampler: CallAudioResampler?
    private var heardIn = 0, voiceIn = 0, voiceOut = 0
    private var firstVoice = 0.0, lastVoice = 0.0, longestPause = 0.0, voiceCall = -1
    private var lastSecond = 0.0
    private var lastRendered = 0, lastMic = 0
    private var badSeconds = 0, goodSeconds = 0, restartWait = 2
    private var interrupted = false, checking = false
    private let packet = UnsafeMutablePointer<Int16>.allocate(capacity: CallAudioUnit.packetSamples)

    // (behind `gate`)
    private let gate = CallAudioLock()
    private var isRunning = false, call = 0                         // `call` grows with every start/stop: late work for an old call is dropped
    private var speakerWanted = false
    private var status = "Voice link idle"
    private var latest = CallAudioStats()
    private var restarts = 0
    private var problem: String?
    private var routeText = ""

    private var unit: CallAudioUnit!                                // set once, in init

    private init() {
        packet.initialize(repeating: 0, count: CallAudioUnit.packetSamples)
        unit = CallAudioUnit(queue: queue, onMic: { [weak self] in self?.sendMicrophone() })
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            self?.interruption(began: raw == AVAudioSession.InterruptionType.began.rawValue)
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            self?.routeChanged(byChoice: raw == AVAudioSession.RouteChangeReason.override.rawValue)
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.restartAudio("iOS audio was reset") }
        }
    }

    // MARK: public

    var statusText: String { gate.locked { status } }
    var stats: CallAudioStats { gate.locked { latest } }
    /// The voices right now, for the line on the call screen (one reader, about ten times a second).
    func levelsNow() -> (mic: Float, caller: Float) { unit.levels() }

    /// Mute: the caller hears silence. Always off again for the next call.
    var muted: Bool {
        get { unit.muted }
        set { unit.muted = newValue }
    }

    /// Speaker: play the caller out loud instead of the earpiece / headphones. Always off again for the next call.
    func setSpeaker(_ on: Bool) {
        gate.locked { speakerWanted = on }
        audioQueue.async { try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none) }
    }

    /// Sets the audio session up for a call without switching it on. Best called BEFORE CallKit activates it
    /// (in the answer / start call action, before `fulfill()`); harmless at any other time.
    func prepareSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // changing the category of a live session restarts the audio hardware, so only touch it when it is wrong
            if session.category != .playAndRecord || session.mode != .voiceChat || !session.categoryOptions.contains(.allowBluetooth) {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
            }
            if abs(session.preferredIOBufferDuration - 0.02) > 0.001 { try session.setPreferredIOBufferDuration(0.02) }
        } catch { note("audio session: \((error as NSError).code)") }
    }

    /// "ip1,ip2:port:token" from the SIM phone's `audio_endpoint` packet.
    func configure(endpoint: String) {
        let parts = endpoint.split(separator: ":")
        guard parts.count == 3, let p = UInt16(parts[1]), let t = UInt32(parts[2], radix: 16),
              let newPort = NWEndpoint.Port(rawValue: p) else { return }
        let newHosts = parts[0].split(separator: ",").map { NWEndpoint.Host(String($0)) }
        queue.async {
            // the same addresses in another order, or only a new token, are no reason to drop a working link
            let moved = Set(newHosts) != Set(self.hosts) || newPort != self.port
            self.hosts = newHosts; self.port = newPort; self.token = t
            guard self.running else { return }
            if moved { self.connect() } else { self.sendHello(toAll: true) }
        }
    }

    /// Called when the audio session is active for an answered call (by CallKit, or by the app itself).
    /// Calling it again during a call is fine: it only makes sure the sound is really running.
    func start(session: AVAudioSession) {
        let fresh: Bool = gate.locked {
            if isRunning { return false }
            isRunning = true; call += 1; restarts = 0; problem = nil
            latest = CallAudioStats(); latest.running = true
            return true
        }
        guard fresh else { checkAudioSoon(); return }
        askForMicrophone()
        startAudio(reactivate: false, clear: true, attempt: 0)
        queue.async {
            guard self.running else { return }
            self.picker = CallAudioStreamPicker(); self.playingStream = nil; self.resampler = nil
            self.heardIn = 0; self.voiceIn = 0; self.voiceOut = 0; self.lastSecond = self.now
            self.lastRendered = 0; self.lastMic = 0; self.badSeconds = -2; self.goodSeconds = 0; self.restartWait = 2
            self.interrupted = false; self.ticks = 0
            self.connect()
            self.timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        unit.muted = false                                          // mute and speaker never survive into the next call
        let wasRunning: Bool = gate.locked {
            speakerWanted = false
            guard isRunning else { return false }
            isRunning = false; call += 1
            status = "Voice link idle"
            latest.running = false; latest.connected = false          // the numbers of the last second stay, to look at after the call
            return true
        }
        guard wasRunning else { return }
        queue.async {
            guard !self.running else { return }                     // the next call has already started
            self.timer?.cancel(); self.timer = nil
            self.links.forEach { $0.connection.cancel() }
            self.links = []; self.active = nil
        }
        // the caller switches the audio session off right after this, which fails while the unit still runs: wait briefly
        let done = DispatchSemaphore(value: 0)
        audioQueue.async {
            self.unit.stop()
            let session = AVAudioSession.sharedInstance()
            try? session.overrideOutputAudioPort(.none)
            try? session.setPreferredInput(nil)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.6)
    }

    // MARK: small helpers

    private var running: Bool { gate.locked { isRunning } }
    private var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private func note(_ text: String) { gate.locked { problem = text; latest.lastError = text } }

    private func askForMicrophone() {
        guard AVAudioApplication.shared.recordPermission == .undetermined else { return }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            guard granted else { return }
            self?.queue.async { self?.restartAudio(nil) }
        }
    }

    // MARK: audio unit

    /// `reactivate`: iOS took the session away (interruption, reset), so it must be switched on again.
    private func startAudio(reactivate: Bool, clear: Bool, attempt: Int) {
        let id = gate.locked { call }
        audioQueue.async {
            guard self.gate.locked({ self.isRunning && self.call == id }) else { return }
            self.unit.stop()
            self.unit.resetSound(counters: clear)
            self.prepareSession()
            let session = AVAudioSession.sharedInstance()
            if reactivate {
                do { try session.setActive(true) } catch { self.note("audio session on: \((error as NSError).code)") }
            }
            if let failure = self.unit.start() {
                self.note(failure)
                // the voice unit sometimes refuses for a moment while iOS is still switching the call audio on
                if attempt < 4 {
                    self.audioQueue.asyncAfter(deadline: .now() + 0.3) {
                        guard self.gate.locked({ self.isRunning && self.call == id }), !self.unit.isStarted else { return }
                        self.startAudio(reactivate: reactivate || attempt >= 1, clear: false, attempt: attempt + 1)
                    }
                }
                return
            }
            if self.gate.locked({ self.speakerWanted }) { try? session.overrideOutputAudioPort(.speaker) }
        }
    }

    /// (queue)
    private func restartAudio(_ reason: String?) {
        guard running else { return }
        if let reason { note(reason) }
        gate.locked { restarts += 1 }
        badSeconds = -2; goodSeconds = 0                            // two seconds to come up before it is judged again
        startAudio(reactivate: true, clear: false, attempt: 0)
    }

    private func interruption(began: Bool) {
        queue.async {
            guard self.running else { return }
            self.interrupted = began
            if began { self.note("interrupted by iOS") } else { self.restartAudio(nil) }
        }
    }

    private func routeChanged(byChoice: Bool) {
        guard running else { return }
        if byChoice {                                               // speaker switched from the audio menu: remember it for a restart
            let loud = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
            gate.locked { speakerWanted = loud }
        }
        checkAudioSoon()
    }

    /// The unit normally follows a new route by itself. Look 0.6 s and 1.2 s later whether sound still moves; restart it if not.
    private func checkAudioSoon() {
        let id = gate.locked { call }
        queue.asyncAfter(deadline: .now() + 0.6) {
            guard !self.checking else { return }                    // a route change comes as a burst of notifications: one look is enough
            self.checking = true
            let before = self.unit.counts
            self.queue.asyncAfter(deadline: .now() + 0.6) {
                self.checking = false
                // badSeconds < 0: it was started a moment ago, everySecond() judges it
                guard self.gate.locked({ self.isRunning && self.call == id }), !self.interrupted, self.badSeconds >= 0 else { return }
                let after = self.unit.counts
                if after.renderedFrames == before.renderedFrames || (self.micAllowed && after.micFrames == before.micFrames) {
                    self.restartAudio("sound stopped after a route change")
                }
            }
        }
    }

    private var micAllowed: Bool { AVAudioApplication.shared.recordPermission == .granted }

    // MARK: every quarter second (queue)

    private func tick() {
        guard running else { return }
        ticks += 1
        let t = now
        if let a = active, a.dead || t - a.lastHeard > 3 { active = nil }
        for (i, link) in links.enumerated() {
            let age = t - max(link.born, link.lastHeard)
            // a UDP socket that failed, or that hears nothing although we say hello, never comes back by itself
            if (link.dead && t - link.born > 0.5) || (active == nil && age > 3) {
                link.connection.cancel()
                links[i] = makeLink(link.host)
            }
        }
        if active == nil { sendHello(toAll: true) } else if ticks % 4 == 0 { sendHello(toAll: false) }
        if t - lastSecond >= 1 { everySecond(t) }
    }

    private func everySecond(_ t: Double) {
        let seconds = t - lastSecond; lastSecond = t
        let s = unit.snapshot()
        let rendered = Double(s.counters.renderedFrames - lastRendered) / seconds
        let heard = Double(s.counters.micFrames - lastMic) / seconds
        lastRendered = s.counters.renderedFrames; lastMic = s.counters.micFrames

        // Sound must move at 16000 samples a second both ways. Stopped or at a wrong speed for 2 s: restart, then wait longer each time.
        let right = 12000.0 ... 20000.0
        if right.contains(rendered) && (!micAllowed || right.contains(heard)) {
            badSeconds = 0; goodSeconds += 1
            if goodSeconds >= 5 { restartWait = 2 }
        } else {
            goodSeconds = 0; badSeconds += 1
            if badSeconds >= (interrupted ? 8 : restartWait) {
                restartWait = min(8, restartWait * 2)
                restartAudio(rendered < 12000 ? "speaker side stopped" : "microphone side stopped")
            }
        }
        if s.counters.micError != 0 { note("microphone read \(s.counters.micError)") }

        audioQueue.async { self.readRoute() }                       // can take a few ms: not on the voice queue
        gate.locked {
            guard isRunning else { return }
            latest = CallAudioStats(running: true, connected: active != nil,
                                    packetsIn: Int((Double(voiceIn) / seconds).rounded()), packetsOut: Int((Double(voiceOut) / seconds).rounded()),
                                    answers: Int((Double(heardIn) / seconds).rounded()),
                                    delayMs: s.delayMs, reserveMs: s.reserveMs, gaps: s.gaps, lost: s.lost, catchUps: s.jumps,
                                    hiddenPercent: s.played > 0 ? 100 * Double(s.concealed) / Double(s.played) : 0,
                                    longestPauseMs: voiceCall == call ? Int(max(longestPause, now - firstVoice > 2 ? now - lastVoice : 0) * 1000) : 0,
                                    micLevel: s.counters.micPeak, callerLevel: s.counters.callerPeak,
                                    audioRestarts: restarts, route: routeText, lastError: problem)
        }
        voiceIn = 0; voiceOut = 0; heardIn = 0
        refreshStatus()
    }

    /// (audioQueue) Port types only: device names can carry a person's name.
    private func readRoute() {
        let route = AVAudioSession.sharedInstance().currentRoute
        let from = route.inputs.map { $0.portType.rawValue }.joined(separator: "+")
        let to = route.outputs.map { $0.portType.rawValue }.joined(separator: "+")
        let ports = from + " -> " + to
        gate.locked { routeText = ports }
    }

    private func refreshStatus() {
        let text: String
        if AVAudioApplication.shared.recordPermission == .denied { text = "Microphone is off for ArcRing: Settings > ArcRing > Microphone" }
        else if hosts.isEmpty { text = "SIM phone has no Wi-Fi or hotspot address" }
        else if active == nil { text = "Connecting voice…" }
        else if interrupted { text = "Voice paused by another call" }
        else if badSeconds > 0 { text = "Restarting microphone…" }
        else { text = "Voice connected" }
        gate.locked { if isRunning { status = text } }
    }

    // MARK: network (queue)

    private func connect() {
        links.forEach { $0.connection.cancel() }
        active = nil
        links = hosts.map { makeLink($0) }
        refreshStatus()
    }

    private func makeLink(_ host: NWEndpoint.Host) -> Link {
        let parameters = NWParameters.udp
        parameters.serviceClass = .interactiveVoice                 // Wi-Fi sends it ahead of downloads
        parameters.prohibitedInterfaceTypes = [.cellular]           // the SIM phone is always on the local network
        let link = Link(host: host, connection: NWConnection(host: host, port: port, using: parameters), born: now)
        link.connection.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .ready:
                link.ready = true
                if self.active == nil { self.sendHello(on: link) }
            case .waiting(let error): link.ready = false; self.note("network waiting: \(error)")
            case .failed(let error): link.ready = false; link.dead = true; self.note("network: \(error)")
            case .cancelled: link.ready = false
            default: break
            }
        }
        link.connection.start(queue: queue)
        receive(on: link)
        return link
    }

    private func header(_ kind: UInt8, rate: UInt32, room: Int = 0) -> Data {
        var d = Data(capacity: 12 + room)
        d.append(contentsOf: [0x41, 0x52, 0x43, kind])              // "ARC" + kind
        withUnsafeBytes(of: token.littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: rate.littleEndian) { d.append(contentsOf: $0) }
        return d
    }

    /// Only the address in use gets hellos once it answers: the SIM phone sends the caller's voice to whoever spoke last.
    private func sendHello(toAll: Bool) {
        if !toAll, let active { sendHello(on: active) } else { links.forEach { sendHello(on: $0) } }
    }
    private func sendHello(on link: Link) {
        guard link.ready else { return }
        link.connection.send(content: header(UInt8(ascii: "0"), rate: 0), completion: .idempotent)
    }

    /// Your voice goes out from the first second, to every address until one has answered.
    private func sendMicrophone() {
        while unit.takeMicPacket(into: packet) {
            guard running else { continue }
            let bytes = CallAudioUnit.packetSamples * 2
            var data = header(UInt8(ascii: "2"), rate: UInt32(CallAudioUnit.rate), room: bytes)
            data.append(contentsOf: UnsafeRawBufferPointer(start: packet, count: bytes))
            let targets = active.map { [$0] } ?? links
            var sent = false
            for link in targets where link.ready {
                link.connection.send(content: data, completion: .idempotent)
                sent = true
            }
            if sent {
                voiceOut += 1
                let t = now, number = gate.locked { call }
                if number != voiceCall { voiceCall = number; firstVoice = t; longestPause = 0 } else if t - firstVoice > 2 { longestPause = max(longestPause, t - lastVoice) }
                lastVoice = t
            }
        }
    }

    private func receive(on link: Link) {
        link.connection.receiveMessage { [weak self, weak link] data, _, _, error in
            guard let self, let link else { return }
            if let data, data.count >= 12 { self.received(data, on: link) }
            // one refused packet used to end listening for the rest of the call: tick() opens a new socket instead
            if error != nil { link.dead = true; link.ready = false; return }
            self.receive(on: link)
        }
    }

    private func received(_ data: Data, on link: Link) {
        guard running, links.contains(where: { $0 === link }) else { return }
        let t = now
        var stream: UInt8 = 0, kind: UInt8 = 0, sequence: UInt16 = 0, rate: UInt32 = 0
        var samples: [Float] = []
        var peak: Float = 0
        let valid: Bool = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard raw[0] == 0x41, raw[1] == 0x52, raw[2] == 0x43, raw[3] == 0x31 else { return false }
            stream = raw[4]; kind = raw[5]
            sequence = UInt16(raw[6]) | UInt16(raw[7]) << 8
            rate = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            guard CallAudioStreamPicker.carriesCaller(kind: kind) else { return true }
            let n = min((raw.count - 12) / 2, 4096)
            samples.reserveCapacity(n)
            for i in 0 ..< n {
                let v = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 12 + 2 * i, as: Int16.self))) / 32768
                peak = max(peak, abs(v))
                samples.append(v)
            }
            return true
        }
        guard valid else { return }
        link.lastHeard = t; heardIn += 1
        if active == nil { active = link; refreshStatus() }         // stay on it until it goes quiet: no jumping between addresses
        guard !samples.isEmpty, rate >= 8000, rate <= 48000,
              picker.shouldPlay(stream: stream, peak: peak, now: t) else { return }
        voiceIn += 1
        let switched = playingStream != stream
        playingStream = stream
        if Double(rate) == CallAudioUnit.rate { resampler = nil }
        else {
            if switched || resampler?.inputRate != Double(rate) { resampler = CallAudioResampler(from: Double(rate), to: CallAudioUnit.rate) }
            if let resampler { samples = resampler.process(samples) }
        }
        unit.play(samples, sequence: sequence, newSource: switched)
    }
}

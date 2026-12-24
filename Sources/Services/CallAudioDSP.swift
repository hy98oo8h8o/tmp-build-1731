import Foundation

// Pure audio maths for the call link: no AVFoundation, no threads, no locks (the owner locks).
// D:/arcring/work/audio-sim/sim.py is a line-by-line port used to measure this design. Change both together.

/// Fills a gap by repeating the last pitch period: full for 10 ms, then fading to silence at 60 ms.
final class CallAudioConcealer {
    static let maxLag = 320
    private static let hold = 160, total = 960
    private let period = UnsafeMutablePointer<Float>.allocate(capacity: CallAudioConcealer.maxLag)
    private var length = 0
    private var position = 0
    private var offset: Float = 0

    deinit { period.deallocate() }

    /// `history` = the most recent samples, oldest first; `count` must be at least 480.
    func start(history h: UnsafePointer<Float>, count n: Int) {
        guard n >= 480 else { length = 0; return }
        let lag = Self.pitchLag(h, n)
        for i in 0 ..< lag { period[i] = h[n - lag + i] }
        offset = h[n - 1] - h[n - lag - 1]
        let overlap = min(32, lag / 2)                      // the end of the period leads smoothly into its start
        for i in 0 ..< overlap {
            let w = Float(i + 1) / Float(overlap + 1)
            period[lag - overlap + i] = period[lag - overlap + i] * (1 - w) + h[n - lag - overlap + i] * w
        }
        length = lag; position = 0
    }

    func stop() { length = 0 }

    func next() -> Float {
        guard length > 0, position < Self.total else { length = 0; return 0 }
        let i = position
        position += 1
        var y = period[i % length]
        if i < 32 { y += offset * (1 - Float(i) / 32) }
        if i > Self.hold { y *= Float(Self.total - i) / Float(Self.total - Self.hold) }
        return y
    }

    private static func pitchLag(_ h: UnsafePointer<Float>, _ n: Int) -> Int {
        let window = 160
        let a = h + (n - window)
        var energy: Float = 0
        for i in 0 ..< window { energy += a[i] * a[i] }
        var best: Float = -2, bestLag = maxLag, lag = 40
        while lag <= maxLag {
            let b = a - lag
            var cross: Float = 0, e: Float = 0
            for i in 0 ..< window { cross += a[i] * b[i]; e += b[i] * b[i] }
            let c = cross / (energy * e + 1e-9).squareRoot()
            if c > best { best = c; bestLag = lag }
            lag += 2
        }
        return bestLag
    }
}

/// 16 kHz mono jitter buffer. Keeps a small reserve (20-80 ms, learned from the network), hides gaps, and gets back to
/// that reserve by cutting or repeating single pitch periods, so the delay stays bounded without clicks or pitch change.
/// `pop` never allocates. Not thread safe: the owner holds a lock around every call.
final class CallAudioJitterBuffer {
    private static let ms = 16
    private static let capacity = 16000, storage = 2 * 16000 + 2048, headroom = 512
    private static let historySize = 640
    private static let prime = 60 * ms, marginMin = 20 * ms, marginStart = 30 * ms, marginMax = 80 * ms
    private static let lagLow = 40, lagHigh = 240, overlap = 80, match = 160
    private static let spliceGap = 60 * ms, hardLimit = 400 * ms

    private let x = UnsafeMutablePointer<Float>.allocate(capacity: CallAudioJitterBuffer.storage)
    private let played = UnsafeMutablePointer<Float>.allocate(capacity: CallAudioJitterBuffer.historySize)
    private let pushed = UnsafeMutablePointer<Float>.allocate(capacity: CallAudioJitterBuffer.historySize)
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: CallAudioJitterBuffer.overlap)
    private var head = CallAudioJitterBuffer.headroom
    private(set) var count = 0
    private let concealer = CallAudioConcealer()
    private let lossConcealer = CallAudioConcealer()

    private var playing = false, everPlayed = false, joining = false
    private(set) var margin = CallAudioJitterBuffer.marginStart
    private var trough = Int.max, window = 0, sinceUnderrun = 0, sinceSplice = 0, waiting = 0, pending = 0
    private var lows: (Int, Int, Int, Int) = (0, 0, 0, 0)
    private var lowCount = 0
    private var lastSequence: UInt16 = 0

    // counters for the stats page
    private(set) var underruns = 0
    private(set) var concealedSamples = 0
    private(set) var playedSamples = 0
    private(set) var lostPackets = 0
    private(set) var jumps = 0

    init() { reset(counters: true) }
    deinit { x.deallocate(); played.deallocate(); pushed.deallocate(); scratch.deallocate() }

    func reset(counters clear: Bool) {
        x.initialize(repeating: 0, count: Self.storage)
        played.initialize(repeating: 0, count: Self.historySize)
        pushed.initialize(repeating: 0, count: Self.historySize)
        scratch.initialize(repeating: 0, count: Self.overlap)
        head = Self.headroom; count = 0
        concealer.stop(); lossConcealer.stop()
        playing = false; everPlayed = false; joining = false
        margin = Self.marginStart
        trough = .max; window = 0; sinceUnderrun = 0; sinceSplice = 0; waiting = 0; pending = 0; lowCount = 0
        lastSequence = 0
        if clear { underruns = 0; concealedSamples = 0; playedSamples = 0; lostPackets = 0; jumps = 0 }
    }

    /// The sound now comes from another stream: its packet numbers have nothing to do with the old ones.
    func sourceChanged() { lastSequence = 0 }

    // MARK: in

    /// `sequence` 0 = this SIM phone version does not number its packets.
    func push(_ input: [Float], sequence: UInt16 = 0) {
        let n = input.count
        guard n > 0, n <= Self.capacity / 2 else { return }
        var s = input
        var joined = false
        if sequence != 0, lastSequence != 0 {
            let step = (Int(sequence) - Int(lastSequence) + 65535) % 65535
            if step == 0 || step > 65535 - 20 { return }            // duplicate or late
            if step > 1, step <= 4, (step - 1) * n <= Self.capacity / 2 {
                lostPackets += step - 1
                lossConcealer.start(history: pushed, count: Self.historySize)
                var fill = [Float](repeating: 0, count: (step - 1) * n)
                for i in fill.indices { fill[i] = lossConcealer.next() }
                append(fill)
                for i in 0 ..< min(40, n) {
                    let w = Float(i + 1) / 41
                    s[i] = s[i] * w + lossConcealer.next() * (1 - w)
                }
                joined = true
            } else if step > 1 { lostPackets += step - 1 }
        }
        if sequence != 0 { lastSequence = sequence }
        if !joined { declick(&s) }
        append(s)
        s.withUnsafeBufferPointer { Self.remember($0.baseAddress!, n, in: pushed) }
    }

    /// A lost packet nobody told us about leaves a step between two packets: spread that step over 4 ms.
    private func declick(_ s: inout [Float]) {
        let size = Self.historySize, m = min(s.count, 64)
        let step = 2 * pushed[size - 1] - pushed[size - 2] - s[0]
        guard abs(step) >= 0.01 else { return }
        var usual: Float = 0
        for i in (size - 63) ..< size { usual = max(usual, abs(pushed[i] - pushed[i - 1])) }
        for i in 1 ..< max(m, 1) where i < m { usual = max(usual, abs(s[i] - s[i - 1])) }
        guard abs(step) >= 1.5 * usual else { return }
        for i in 0 ..< m { s[i] += step * 0.5 * (1 + cos(Float.pi * Float(i) / 64)) }
    }

    private func append(_ s: [Float]) {
        let n = s.count
        if count + n > Self.capacity { let drop = count + n - Self.capacity; head += drop; count -= drop }
        if head + count + n > Self.storage {
            memmove(x + Self.headroom, x + head, count * MemoryLayout<Float>.stride)
            head = Self.headroom
        }
        s.withUnsafeBufferPointer { (x + head + count).update(from: $0.baseAddress!, count: n) }
        count += n
    }

    private static func remember(_ s: UnsafePointer<Float>, _ n: Int, in history: UnsafeMutablePointer<Float>) {
        let size = historySize
        if n >= size { history.update(from: s + (n - size), count: size); return }
        memmove(history, history + n, (size - n) * MemoryLayout<Float>.stride)
        (history + (size - n)).update(from: s, count: n)
    }

    // MARK: out

    /// Always writes exactly `n` samples.
    func pop(into out: UnsafeMutablePointer<Float>, count n: Int) {
        guard n > 0 else { return }
        sinceSplice += n; playedSamples += n
        if !playing {
            let need = everPlayed ? n + margin / 2 : max(Self.prime, n + margin)
            if count < need {
                for i in 0 ..< n { out[i] = concealer.next() }
                if everPlayed { concealedSamples += n }
                Self.remember(out, n, in: played)
                return
            }
            playing = true; everPlayed = true; joining = true
            trough = .max; window = 0; pending = 0; lowCount = 0
        }
        adjust(n)
        let k = min(n, count)
        if k > 0 { out.update(from: x + head, count: k); head += k; count -= k }
        if joining {
            let m = min(k, 80)
            for i in 0 ..< m {
                let w = Float(i + 1) / Float(m + 1)
                out[i] = out[i] * w + concealer.next() * (1 - w)
            }
            joining = false; concealer.stop()
        }
        if k < n {                                                  // ran dry: hide it and keep a bigger reserve from now on
            underruns += 1; concealedSamples += n - k
            playing = false
            margin = min(Self.marginMax, margin + 10 * Self.ms); sinceUnderrun = 0
            if k > 0 { Self.remember(out, k, in: played) }
            concealer.start(history: played, count: Self.historySize)
            for i in k ..< n { out[i] = concealer.next() }
            Self.remember(out + k, n - k, in: played)
            return
        }
        Self.remember(out, n, in: played)
        trough = min(trough, count); window += n; sinceUnderrun += n
        if window >= 500 * Self.ms { review() }
        if sinceUnderrun >= 5000 * Self.ms { sinceUnderrun = 0; margin = max(Self.marginMin, margin - 5 * Self.ms) }
    }

    /// Twice a second. Too little in reserve: act on this half second. Too much: only when the last 2 s agree, or it is far too much.
    private func review() {
        lows = (lows.1, lows.2, lows.3, trough); lowCount = min(4, lowCount + 1)
        let excess = trough - margin
        let calm = lowCount == 4 ? min(lows.0, lows.1, lows.2, lows.3) - margin : 0
        if pending == 0 {
            if excess < -10 * Self.ms { pending = excess }
            else if excess > 100 * Self.ms { pending = excess - 40 * Self.ms }
            else if calm > 15 * Self.ms { pending = calm }
            if pending != 0 { lowCount = 0 }
        }
        trough = .max; window = 0
    }

    private func adjust(_ n: Int) {
        if count > Self.hardLimit, count > n + margin + 20 * Self.ms + Self.overlap {
            cut(count - (n + margin + 20 * Self.ms)); jumps += 1
            pending = 0; trough = .max; window = 0; lowCount = 0
            return
        }
        guard pending != 0, sinceSplice >= Self.spliceGap,
              count >= Self.lagHigh + Self.match + (pending > 0 ? n : 0) else { return }
        let (quality, lag) = bestLag()
        waiting += n
        let urgent = waiting > 200 * Self.ms
        if quality < 0.6, !urgent { return }
        if pending > 0 {
            if lag > pending + 40, !urgent { return }
            cut(lag); pending = max(0, pending - lag)
        } else {
            guard head >= lag else { return }
            stretch(lag); pending = min(0, pending + lag)
        }
        sinceSplice = 0; waiting = 0
        if abs(pending) < 40 { pending = 0 }
    }

    /// Where the sound repeats itself best, so a cut there is not heard.
    private func bestLag() -> (Float, Int) {
        let p = x + head, w = Self.match
        var energy: Float = 0
        for i in 0 ..< w { energy += p[i] * p[i] }
        if energy < Float(w) * 1e-5 { return (1, Self.lagHigh) }     // quiet: any cut is fine, take the longest
        var best: Float = -2, bestLag = Self.lagHigh, lag = Self.lagLow
        while lag <= Self.lagHigh {
            let q = p + lag
            var cross: Float = 0, e: Float = 0
            for i in 0 ..< w { cross += p[i] * q[i]; e += q[i] * q[i] }
            let c = cross / (energy * e + 1e-9).squareRoot()
            if c > best { best = c; bestLag = lag }
            lag += 2
        }
        return (best, bestLag)
    }

    private func cut(_ lag: Int) {
        let p = x + head, m = Self.overlap
        scratch.update(from: p, count: m)
        for i in 0 ..< m { let w = Float(i + 1) / Float(m + 1); p[lag + i] = scratch[i] * (1 - w) + p[lag + i] * w }
        head += lag; count -= lag
    }

    private func stretch(_ lag: Int) {
        let p = x + head, m = Self.overlap
        (p - lag).update(from: p, count: lag)
        for i in 0 ..< m { let w = Float(i + 1) / Float(m + 1); p[i] = p[lag + i] * (1 - w) + p[i] * w }
        head -= lag; count += lag
    }
}

/// Streaming windowed-sinc rate converter (8 kHz callers, or any other rate a SIM phone version may send) to 16 kHz.
final class CallAudioResampler {
    let inputRate: Double
    private let step: Double
    private let half: Int
    private let table: [Float]
    private static let fine = 256
    private var history: [Float]
    private var position: Double

    init(from: Double, to: Double) {
        let cutoff = min(1, to / from) * 0.92
        let reach = Int((10 / cutoff).rounded(.up))
        let grid = CallAudioResampler.fine
        var t = [Float](repeating: 0, count: reach * grid + 2)
        for i in t.indices {
            let d = Double(i) / Double(grid), a = Double.pi * cutoff * d
            guard d < Double(reach) else { continue }
            let sinc: Double = d == 0 ? 1 : sin(a) / a
            let taper: Double = 0.5 * (1 + cos(Double.pi * d / Double(reach)))
            t[i] = Float(cutoff * sinc * taper)
        }
        inputRate = from
        step = from / to
        half = reach
        table = t
        history = [Float](repeating: 0, count: 2 * reach)
        position = Double(reach)
    }

    func process(_ input: [Float]) -> [Float] {
        history.append(contentsOf: input)
        var out = [Float]()
        out.reserveCapacity(Int(Double(input.count) / step) + 2)
        while Int(position) + half < history.count {
            let center = Int(position), fraction = position - Double(center)
            var y: Float = 0
            for j in (1 - half) ... half {
                let d = abs(Double(j) - fraction) * Double(Self.fine), i = Int(d)
                guard i + 1 < table.count else { continue }
                let f = Float(d - Double(i))
                y += history[center + j] * (table[i] * (1 - f) + table[i + 1] * f)
            }
            out.append(y)
            position += step
        }
        let drop = Int(position) - half
        if drop > 0 { history.removeFirst(min(drop, history.count)); position -= Double(drop) }
        return out
    }
}

/// Older SIM phone versions send several copies of the call sound (one per stage of its audio chain). Follow exactly one
/// and stay on it; leave only when it stops, or stays near silent while another one clearly talks.
struct CallAudioStreamPicker {
    static let steadyStream: UInt8 = 200                            // SIM phone 0.6.18+: "this is the one"
    private(set) var current: UInt8?
    private var lastSeen: [UInt8: Double] = [:]
    private var peaks: [UInt8: Float] = [:]
    private var windowStart = 0.0
    private var better: (stream: UInt8, windows: Int) = (0, 0)

    /// Speaker side only: never the SIM phone's own microphone chain (I O M X Y) or its hello answers (K).
    static func carriesCaller(kind: UInt8) -> Bool { !"IOMXYK".utf8.contains(kind) }

    mutating func shouldPlay(stream: UInt8, peak: Float, now: Double) -> Bool {
        lastSeen[stream] = now
        if stream == Self.steadyStream { current = stream; return true }
        guard let playing = current else { current = stream; windowStart = now; return true }
        if now - (lastSeen[playing] ?? 0) > (playing == Self.steadyStream ? 2 : 0.5) {
            current = stream; peaks = [:]; windowStart = now
            return true
        }
        if playing == Self.steadyStream { return false }
        peaks[stream] = max(peaks[stream] ?? 0, peak)
        if now - windowStart >= 1 {
            let mine = peaks[playing] ?? 0
            if let best = peaks.max(by: { $0.value < $1.value }), best.key != playing, best.value > 0.02, best.value > 4 * mine {
                let windows = better.stream == best.key ? better.windows + 1 : 1
                better = (stream: best.key, windows: windows)
                if better.windows >= 2 { current = best.key; better = (stream: 0, windows: 0) }
            } else { better = (stream: 0, windows: 0) }
            peaks = [:]; windowStart = now
        }
        return stream == current
    }
}

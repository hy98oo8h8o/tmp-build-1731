import AudioToolbox
import AVFoundation
import os

/// Small lock that is safe to take on the audio thread (it lends priority to whoever holds it).
final class CallAudioLock {
    private let raw = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    init() { raw.initialize(to: os_unfair_lock()) }
    deinit { raw.deinitialize(count: 1); raw.deallocate() }
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(raw)
        defer { os_unfair_lock_unlock(raw) }
        return try body()
    }
}

/// The microphone and the speaker of one call: a single voice processing unit (Apple's echo canceller), 16 kHz mono in
/// and out. The app-side format never changes, whatever the route does, so there is no tap or converter that can go stale.
/// (AVAudioEngine stopped itself with "iounit configuration changed" right after each start; nothing restarted it.)
/// start/stop: one serial queue only. Everything else is behind the lock.
final class CallAudioUnit {
    static let rate = 16000.0
    static let packetSamples = 320                                  // 20 ms
    private static let maxFrames = 4096, micCapacity = 8000

    struct Counters {
        var renderedFrames = 0, micFrames = 0, micDropped = 0
        var micPeak: Float = 0, callerPeak: Float = 0
        var micNow: Float = 0, callerNow: Float = 0               // since the last levels(), for the voice line on the screen
        var micError: OSStatus = 0
    }

    private let lock = CallAudioLock()
    private let jitter = CallAudioJitterBuffer()                    // lock
    private let mic = UnsafeMutablePointer<Int16>.allocate(capacity: CallAudioUnit.micCapacity)   // lock
    private var micCount = 0                                        // lock
    private var counters = Counters()                               // lock
    private var mutedFlag = false                                   // lock
    private var micGain: Float = 1                                  // lock
    private let micScratch = UnsafeMutablePointer<Int16>.allocate(capacity: CallAudioUnit.maxFrames)   // mic callback only
    private let playScratch = UnsafeMutablePointer<Float>.allocate(capacity: CallAudioUnit.maxFrames)  // speaker callback only
    private var unit: AudioUnit?                                    // changed only while the unit is stopped
    private let micReady: DispatchSourceUserDataAdd

    /// `onMic` runs on `queue` each time new microphone sound is waiting (then call `takeMicPacket`).
    init(queue: DispatchQueue, onMic: @escaping () -> Void) {
        micReady = DispatchSource.makeUserDataAddSource(queue: queue)
        mic.initialize(repeating: 0, count: CallAudioUnit.micCapacity)
        micScratch.initialize(repeating: 0, count: CallAudioUnit.maxFrames)
        playScratch.initialize(repeating: 0, count: CallAudioUnit.maxFrames)
        micReady.setEventHandler(handler: onMic)
        micReady.resume()
    }

    deinit {
        stop()
        micReady.cancel()
        mic.deallocate(); micScratch.deallocate(); playScratch.deallocate()
    }

    var isStarted: Bool { unit != nil }

    // MARK: control

    /// Returns nil, or what went wrong.
    func start() -> String? {
        stop()
        var wanted = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                               componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                                               componentManufacturer: kAudioUnitManufacturer_Apple,
                                               componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &wanted) else { return "no voice unit on this iPhone" }
        var created: AudioUnit?
        let made = AudioComponentInstanceNew(component, &created)
        guard made == noErr, let au = created else { return "voice unit \(made)" }

        var format = AudioStreamBasicDescription(mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                                 mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                                                 mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var on: UInt32 = 1, slice = UInt32(Self.maxFrames)
        let flagSize = UInt32(MemoryLayout<UInt32>.size)
        let me = Unmanaged.passUnretained(self).toOpaque()
        var micCallback = AURenderCallbackStruct(inputProc: callAudioMicProc, inputProcRefCon: me)
        var playCallback = AURenderCallbackStruct(inputProc: callAudioPlayProc, inputProcRefCon: me)
        let callbackSize = UInt32(MemoryLayout<AURenderCallbackStruct>.size)

        // bus 1 = microphone, bus 0 = speaker
        var steps: [(String, OSStatus)] = []
        steps.append(("mic on", AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, flagSize)))
        steps.append(("speaker on", AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &on, flagSize)))
        steps.append(("mic format", AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, formatSize)))
        steps.append(("speaker format", AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, formatSize)))
        steps.append(("block size", AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &slice, flagSize)))
        steps.append(("mic callback", AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &micCallback, callbackSize)))
        steps.append(("speaker callback", AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &playCallback, callbackSize)))
        if let bad = steps.first(where: { $0.1 != noErr }) {
            AudioComponentInstanceDispose(au)
            return "\(bad.0) \(bad.1)"
        }
        let ready = AudioUnitInitialize(au)
        guard ready == noErr else { AudioComponentInstanceDispose(au); return "voice unit setup \(ready)" }
        unit = au
        let started = AudioOutputUnitStart(au)
        guard started == noErr else { stop(); return "voice unit start \(started)" }
        return nil
    }

    func stop() {
        guard let au = unit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
    }

    /// Forget everything from the last call or before an interruption.
    func resetSound(counters clear: Bool) {
        lock.locked {
            jitter.reset(counters: clear); micCount = 0
            if clear { counters = Counters() }
        }
    }

    // MARK: shared state

    var muted: Bool {
        get { lock.locked { mutedFlag } }
        set { lock.locked { mutedFlag = newValue } }
    }

    func play(_ samples: [Float], sequence: UInt16, newSource: Bool) {
        lock.locked {
            if newSource { jitter.sourceChanged() }
            jitter.push(samples, sequence: sequence)
        }
    }

    /// Fills `packet` with the next 20 ms of microphone sound. False = not enough yet.
    func takeMicPacket(into packet: UnsafeMutablePointer<Int16>) -> Bool {
        lock.locked {
            let n = Self.packetSamples
            guard micCount >= n else { return false }
            packet.update(from: mic, count: n)
            micCount -= n
            memmove(mic, mic + n, micCount * 2)
            return true
        }
    }

    struct Snapshot {
        var counters = Counters()
        var delayMs = 0, reserveMs = 0, gaps = 0, lost = 0, jumps = 0, concealed = 0, played = 0
    }

    var counts: Counters { lock.locked { counters } }

    /// Reads the counters; the two peak levels start again from zero.
    func snapshot() -> Snapshot {
        lock.locked {
            let s = Snapshot(counters: counters, delayMs: jitter.count / 16, reserveMs: jitter.margin / 16, gaps: jitter.underruns,
                             lost: jitter.lostPackets, jumps: jitter.jumps, concealed: jitter.concealedSamples, played: jitter.playedSamples)
            counters.micPeak = 0; counters.callerPeak = 0
            return s
        }
    }

    /// Loudest sample of both voices since the last call of this function.
    func levels() -> (mic: Float, caller: Float) {
        lock.locked {
            let now = (counters.micNow, counters.callerNow)
            counters.micNow = 0; counters.callerNow = 0
            return now
        }
    }

    // MARK: audio thread (no allocation, no waiting)

    fileprivate func micCallback(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                                 _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let au = unit, frames > 0, Int(frames) <= Self.maxFrames else { return noErr }
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 2, mData: micScratch))
        let status = AudioUnitRender(au, flags, time, bus, frames, &list)
        let n = Int(frames)
        lock.locked {
            guard status == noErr else { counters.micError = status; return }
            counters.micFrames += n
            if micCount + n > Self.micCapacity {                    // the sender fell behind by half a second: keep only what is new
                counters.micDropped += micCount; micCount = 0
            }
            let target: Float = mutedFlag ? 0 : 1
            var peak: Float = 0
            for i in 0 ..< n {
                // muted = silence is sent (the line stays warm); 5 ms fade so the switch itself does not click
                if micGain != target { micGain = target > micGain ? min(1, micGain + 0.0125) : max(0, micGain - 0.0125) }
                let v = Float(micScratch[i]) * micGain
                peak = max(peak, abs(v))
                mic[micCount + i] = Int16(v)
            }
            micCount += n
            counters.micPeak = max(counters.micPeak, peak / 32768)
            counters.micNow = max(counters.micNow, peak / 32768)
        }
        micReady.add(data: 1)
        return status
    }

    fileprivate func playCallback(_ frames: UInt32, _ data: UnsafeMutablePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(data)
        let n = Int(frames)
        guard n > 0, n <= Self.maxFrames else {
            for b in list { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            return
        }
        var peak: Float = 0
        lock.locked {
            jitter.pop(into: playScratch, count: n)
            for i in 0 ..< n { peak = max(peak, abs(playScratch[i])) }
            counters.renderedFrames += n
            counters.callerPeak = max(counters.callerPeak, peak)
            counters.callerNow = max(counters.callerNow, peak)
        }
        for b in list {
            guard let p = b.mData?.assumingMemoryBound(to: Int16.self) else { continue }
            let room = min(n, Int(b.mDataByteSize) / 2)
            for i in 0 ..< room { p[i] = Int16(max(-1, min(1, playScratch[i])) * 32767) }
        }
    }
}

private func callAudioMicProc(_ ref: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                              _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                              _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    Unmanaged<CallAudioUnit>.fromOpaque(ref).takeUnretainedValue().micCallback(flags, time, bus, frames)
}

private func callAudioPlayProc(_ ref: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                               _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                               _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    if let data { Unmanaged<CallAudioUnit>.fromOpaque(ref).takeUnretainedValue().playCallback(frames, data) }
    return noErr
}

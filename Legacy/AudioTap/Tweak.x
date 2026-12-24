// ArcRing AudioTap 0.7.1: loaded into mediaserverd on the jailbroken iPhone 5 (iOS 10).
// During a phone call it sends the caller's voice to the main iPhone over UDP :47496 and puts the main iPhone's voice in
// place of this phone's microphone.
//
// OFF SWITCH: create an empty file /var/mobile/arcring-tap-off or /var/mobile/Media/arcring-tap-off (the second can be made
// over USB without SSH). At load: nothing is hooked at all. While running: noticed within 2 s, every hook just passes through.
// The Bridge app also reports the file through notify, in case mediaserverd's sandbox hides it.
//
// SAFETY: the hooks run on mediaserverd's realtime audio thread. There: no locks, no allocation, no logging, no
// Objective-C, no notify_get_state (that is a round trip to notifyd: at the start of a call it slowed the call's audio to
// a fifth of real time), no sockets. Everything of that kind happens on the control queue and the two network threads.
//   idevicesyslog | grep ArcRingTap
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <substrate.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/semaphore.h>
#include <notify.h>
#include <pthread.h>
#include <sched.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#import "../ArcMini.h"
#include "tap_core.h"

#define LINK_PORT 47496
#define LOADED_PORT 47495           // held (loopback) only so the Bridge app can see that the tap is loaded

#pragma mark shared state

static volatile int gOn;            // a call is running and the tap may work: the only thing hooks look at outside calls
static volatile int gReplace;       // the main iPhone's voice is really arriving (this phone's microphone is blocked with or without it)
static volatile int gMute;          // the main iPhone pressed mute: put silence in, whatever arrives
static volatile int gSel = -1;      // slot of the one stream that is the caller
static volatile uint32_t gToken;    // link password from the Bridge app
static volatile int gOff;
static volatile int gOwnMic;        // "Use this phone's microphone": only then may this phone's own microphone and earpiece take part
static volatile int gPass = 1;      // off file: every hook passes everything through
static tc_cycle gCycle;             // who is who in the call's audio cycle (tap_core.h)
static volatile uint32_t gLastAny, gLastVoice;   // ms clock of the last packet / voice packet from the main iPhone
static volatile int gVoiceSeen;     // voice has arrived in this call
static uint64_t gTicksPerMs = 24000;
static semaphore_t gWake;

static tc_fir firUp, firHalf, firThird;           // 8->16 and equal | 16->8 | 44.1/48->16
static tc_voice gVoice;
static tc_down gDown;
static tc_rs gDownRs;
static volatile int gDownBusy, gDownSel = -1, gVoiceBusy;
static volatile float gInjPeak, gInjLog;
static volatile uint32_t stBlocked, stOpen;       // mic converter runs that were blocked / let through
static volatile uint32_t stHello, stVoice, stOut, stDrop;

static uint32_t nowMs(void) { return (uint32_t)(mach_absolute_time() / gTicksPerMs); }
// ms from then to now. Another thread may write "then" just after we read the clock: that is 0, not 49 days.
static uint32_t since(uint32_t now, uint32_t then) { uint32_t d = now - then; return d > 0xFFFFFFFFu - 10000 ? 0 : d; }
static const tc_fir *firFor(double inRate, double outRate) {
    double r = inRate / outRate;
    return r <= 1.05 ? &firUp : r <= 2.1 ? &firHalf : &firThird;
}

#pragma mark stream table (lock-free)

#define MAXS 64                     // was 24: the caller's own streams come after number 24 and were never seen
typedef struct {
    volatile int state;             // 0 free, 1 being filled in, 2 in use
    uintptr_t key; char kind; uint32_t n;
    double rate; uint32_t ch, bits, flags;
    volatile uint32_t calls, frames, up, down; volatile int pos; volatile float peak;   // written by audio threads
    // control queue only
    uint32_t seenCalls, seenFrames, seenUp, seenDown, lastMs, logFrames; float logPeak;
} Slot;
static Slot slots[MAXS];
static volatile int nslots;

static int slotFor(uintptr_t key, char kind) {
    int n = TC_LOAD(&nslots);
    for (int i = 0; i < n; i++) if (slots[i].state == 2 && slots[i].key == key && slots[i].kind == kind) return i;
    for (int i = 0; i < MAXS; i++) {
        int zero = 0;
        if (slots[i].state != 0 || !__atomic_compare_exchange_n(&slots[i].state, &zero, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) continue;
        Slot *s = &slots[i]; s->key = key; s->kind = kind; s->n = 0; s->rate = 0; s->ch = s->bits = s->flags = 0; s->pos = 0; s->peak = 0;
        TC_STORE(&s->state, 2);
        int top = TC_LOAD(&nslots);
        while (top < i + 1 && !__atomic_compare_exchange_n(&nslots, &top, i + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {}
        return i;
    }
    return -1;
}
// Formats change while a stream lives (an "8000 Hz" stream once delivered 36864 frames a second), so ask again regularly:
// every time for the stream we send, every 16th time for the others.
static BOOL needFormat(int i) { return i >= 0 && ((slots[i].n++ & 15) == 0 || i == gSel || slots[i].bits == 0); }
static void setFormat(int i, const AudioStreamBasicDescription *f) {
    slots[i].rate = f->mSampleRate; slots[i].ch = f->mChannelsPerFrame; slots[i].bits = f->mBitsPerChannel; slots[i].flags = f->mFormatFlags;
}

#pragma mark samples in and out (every access checked against the buffer's real size)

typedef struct { const uint8_t *p; uint32_t step, bits, n; BOOL isFloat; } Reader;
static BOOL readerFor(Reader *r, const Slot *s, const AudioBufferList *bl, UInt32 frames) {
    if (!bl || bl->mNumberBuffers == 0 || !bl->mBuffers[0].mData || frames == 0 || frames > 16384) return NO;
    r->bits = s->bits; r->isFloat = (s->flags & kAudioFormatFlagIsFloat) != 0;
    if (!(r->bits == 16 && !r->isFloat) && r->bits != 32 && !(r->bits == 64 && r->isFloat)) return NO;
    uint32_t ch = (s->flags & kAudioFormatFlagIsNonInterleaved) ? 1 : bl->mBuffers[0].mNumberChannels; if (ch < 1) ch = 1; if (ch > 8) return NO;
    r->step = ch * r->bits / 8; r->p = (const uint8_t *)bl->mBuffers[0].mData;
    uint32_t have = bl->mBuffers[0].mDataByteSize / r->step;
    r->n = have < frames ? have : frames;
    return r->n > 0;
}
static inline float readAt(const Reader *r, uint32_t i) {
    const uint8_t *p = r->p + i * r->step;
    if (r->isFloat) return tc_clip(r->bits == 64 ? (float)*(const double *)p : *(const float *)p);
    return r->bits == 32 ? *(const int32_t *)p / 2147483648.0f : *(const int16_t *)p / 32768.0f;
}

// count a stream's frames and loudness; when it is the chosen caller stream, hand its sound to the network thread
static void tapStream(int i, const AudioBufferList *bl, UInt32 frames) {
    if (i < 0) return;
    Slot *s = &slots[i]; Reader r;
    s->calls++;
    if (!readerFor(&r, s, bl, frames)) return;
    float peak = 0;
    for (uint32_t k = 0; k < r.n; k += 4) { float v = readAt(&r, k); if (v < 0) v = -v; if (v > peak) peak = v; }
    s->frames += r.n; if (peak > s->peak) s->peak = peak;
    double rate = s->rate;
    if (i != gSel || !(rate >= 8000 && rate <= 96000)) return;
    if (__atomic_exchange_n(&gDownBusy, 1, __ATOMIC_ACQUIRE)) return;     // another thread is in here (stream change): skip, never wait
    static float in[TC_CHUNK]; static int16_t out[TC_CHUNK * 2 + 8];
    static double lastRate;
    if (gDownSel != i || lastRate != rate) { tc_rs_reset(&gDownRs); gDownSel = i; lastRate = rate; }
    const tc_fir *f = firFor(rate, 16000); double step = rate / 16000.0;
    for (uint32_t at = 0; at < r.n; ) {
        int c = r.n - at > TC_CHUNK ? TC_CHUNK : (int)(r.n - at);
        for (int k = 0; k < c; k++) in[k] = readAt(&r, at + (uint32_t)k);
        int m = tc_rs_run(&gDownRs, f, step, in, c, out, TC_CHUNK * 2 + 8);
        if (m && !tc_down_push(&gDown, out, m)) stDrop++;
        at += (uint32_t)c;
    }
    __atomic_store_n(&gDownBusy, 0, __ATOMIC_RELEASE);
    semaphore_signal(gWake);
}

static void silence(AudioBufferList *bl) {
    if (!bl) return;
    for (UInt32 c = 0; c < bl->mNumberBuffers; c++) if (bl->mBuffers[c].mData) arc_zero(bl->mBuffers[c].mData, bl->mBuffers[c].mDataByteSize);
}
static void putVoice(const AudioStreamBasicDescription *f, AudioBufferList *bl, UInt32 frames) {
    BOOL isFloat = (f->mFormatFlags & kAudioFormatFlagIsFloat) != 0; UInt32 bits = f->mBitsPerChannel;
    BOOL split = (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    if (frames > 16384 || !(bits == 32 || (bits == 16 && !isFloat)) || f->mSampleRate < 8000) { silence(bl); return; }
    static float v[TC_CHUNK];
    const tc_fir *fir = firFor(16000, f->mSampleRate); float top = 0;
    for (UInt32 at = 0; at < frames; ) {
        int c = frames - at > TC_CHUNK ? TC_CHUNK : (int)(frames - at);
        tc_voice_pull(&gVoice, fir, 16000.0 / f->mSampleRate, v, c);          // always runs, so mute does not build up a delay
        for (int k = 0; k < c; k++) { if (gMute) v[k] = 0; float m = v[k] < 0 ? -v[k] : v[k]; if (m > top) top = m; }
        for (UInt32 b = 0; b < bl->mNumberBuffers; b++) {
            AudioBuffer *buf = &bl->mBuffers[b]; if (!buf->mData) continue;
            tc_put(buf->mData, buf->mDataByteSize, isFloat, (int)bits, split ? 1 : (buf->mNumberChannels ? buf->mNumberChannels : 1), b == 0, at, v, c);
        }
        at += (UInt32)c;
    }
    if (top > gInjPeak) gInjPeak = top;
    if (top > gInjLog) gInjLog = top;
}

#pragma mark hooks (realtime audio thread)

static OSStatus (*origConvert)(AudioConverterRef, UInt32, const AudioBufferList *, AudioBufferList *);
static OSStatus hookConvert(AudioConverterRef conv, UInt32 frames, const AudioBufferList *in, AudioBufferList *out) {
    OSStatus r = origConvert(conv, frames, in, out);
    if (gPass || r || !out || out->mNumberBuffers == 0) return r;
    AudioStreamBasicDescription fi = {0}, fo = {0}; UInt32 sz = sizeof(fi);
    if (AudioConverterGetProperty(conv, kAudioConverterCurrentInputStreamDescription, &sz, &fi)) goto unknown;
    sz = sizeof(fo);
    if (AudioConverterGetProperty(conv, kAudioConverterCurrentOutputStreamDescription, &sz, &fo)) goto unknown;
    if (!(fo.mSampleRate >= 8000 && fo.mSampleRate <= 24000)) return r;       // not a phone call's converter
    if (!gOn && fo.mSampleRate != 8000 && fo.mSampleRate != 16000) return r;  // no call known here: leave every other sound alone
    int on = gOn, role, act = tc_on_convert(&gCycle, (uintptr_t)conv, (uintptr_t)pthread_self(), (int)fi.mChannelsPerFrame, (int)fo.mChannelsPerFrame, on, gOwnMic, gMute, &role);
    if (on && role != TC_OTHER) {                                             // copy first ...
        int i = slotFor((uintptr_t)conv, role == TC_MIC ? 'I' : 'S');         // I = this phone's microphones, S = caller on the way to the earpiece
        if (i >= 0) { setFormat(i, &fi); tapStream(i, in, frames); }
    }
    if (act == TC_VOICE && !__atomic_exchange_n(&gVoiceBusy, 1, __ATOMIC_ACQUIRE)) {   // ... then replace or blank
        putVoice(&fo, out, frames);
        __atomic_store_n(&gVoiceBusy, 0, __ATOMIC_RELEASE);
    } else if (act != TC_PASS) silence(out);
    if (on && role == TC_MIC) {
        if (act == TC_PASS) stOpen++; else stBlocked++;
        int i = slotFor((uintptr_t)conv, 'O');                                // O = what really goes into the call
        if (i >= 0) { setFormat(i, &fo); tapStream(i, out, frames); }
    }
    return r;
unknown:                                                                      // cannot tell what this is: on the call's thread rather silent than this room
    if (gOn && !gOwnMic && gCycle.io == (uintptr_t)pthread_self()) silence(out);
    return r;
}

static OSStatus (*origProcess)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, AudioBufferList *);
static OSStatus hookProcess(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 frames, AudioBufferList *data) {
    OSStatus r = origProcess(unit, flags, ts, frames, data);
    if (!gOn || r) return r;
    int up, down, pos, blank = tc_on_process(&gCycle, (uintptr_t)pthread_self(), gOwnMic, &up, &down, &pos);
    if (blank) silence(data);                                             // first of all: nothing below may skip it
    int i = slotFor((uintptr_t)unit, 'P');
    if (i < 0) return r;
    if (needFormat(i)) {
        AudioStreamBasicDescription f = {0}; UInt32 sz = sizeof(f);
        if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &f, &sz)) return r;
        setFormat(i, &f);
    }
    if (up) slots[i].up++;
    if (down) { slots[i].pos = pos; slots[i].down++; }
    tapStream(i, data, frames);
    return r;
}

// The echo canceller (2 inputs, 3 outputs) gets the caller's voice as its second input: the fallback source.
static OSStatus (*origProcessMulti)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, const AudioBufferList **, UInt32, AudioBufferList **);
static OSStatus hookProcessMulti(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 frames,
                                 UInt32 nIn, const AudioBufferList **in, UInt32 nOut, AudioBufferList **out) {
    OSStatus r = origProcessMulti(unit, flags, ts, frames, nIn, in, nOut, out);
    if (!gOn || r || nIn != 2 || nOut != 3 || !in || !in[1]) return r;
    int i = slotFor((uintptr_t)unit, 'Z');
    if (i < 0) return r;
    if (needFormat(i)) {
        AudioStreamBasicDescription f = {0}; UInt32 sz = sizeof(f);
        if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &f, &sz)) return r;
        setFormat(i, &f);
    }
    tapStream(i, in[1], frames);
    return r;
}

static OSStatus (*origRender)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);
static OSStatus hookRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *data) {
    OSStatus r = origRender(unit, flags, ts, bus, frames, data);
    if (!gOn || r || bus > 1) return r;                                   // outside calls (ringtone, tones, music): untouched
    int i = slotFor((uintptr_t)unit, bus == 1 ? 'M' : 'R');               // M = microphone bus, R = playback
    double rate = i >= 0 && !needFormat(i) ? slots[i].rate : 0;
    if (rate <= 0) {                                                      // new, or no slot left: the rate decides below, so ask
        AudioStreamBasicDescription f = {0}; UInt32 sz = sizeof(f);
        if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, bus == 1 ? kAudioUnitScope_Output : kAudioUnitScope_Input, bus, &f, &sz)) return r;
        rate = f.mSampleRate;
        if (i >= 0) setFormat(i, &f);
    }
    tc_on_render(&gCycle, (uintptr_t)pthread_self(), (int)bus, rate >= 8000 && rate <= 24000);
    if (i >= 0) tapStream(i, data, frames);
    // This phone plays nothing during a call, or the main iPhone's microphone would pick the caller up again (echo).
    // After tapStream: copy first, blank second.
    if (!gOwnMic && bus == 0 && rate > 24000) silence(data);
    return r;
}

#pragma mark network threads

static pthread_mutex_t linkMu = PTHREAD_MUTEX_INITIALIZER;     // msock + mainAddr, network threads and control queue only
static int msock = -1;
static struct sockaddr_in mainAddr;
static int haveMain;

static void raiseThread(void) {                                // keep up when the phone is busy at the start of a call
    struct sched_param p; int policy;
    if (pthread_getschedparam(pthread_self(), &policy, &p) == 0) { p.sched_priority = 45; pthread_setschedparam(pthread_self(), SCHED_RR, &p); }
}
static int openLink(void) {
    int s = socket(AF_INET, SOCK_DGRAM, 0); if (s < 0) return -1;
    int yes = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in a; arc_zero(&a, sizeof(a)); a.sin_family = AF_INET; a.sin_port = htons(LINK_PORT); a.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) { close(s); return -1; }
    return s;
}

static void takeVoice(const uint8_t *buf, ssize_t n) {
    uint32_t rate; arc_copy(&rate, buf + 8, 4);
    int count = (int)((n - 12) / 2);
    if (count <= 0 || rate < 8000 || rate > 48000) return;
    const int16_t *s = (const int16_t *)(buf + 12);
    if (rate == 16000) { tc_voice_push(&gVoice, s, count); return; }
    static tc_rs rs; static uint32_t lastRate; static float in[TC_CHUNK]; static int16_t out[8 + 4096 * 2]; int made = 0;
    if (lastRate != rate) { tc_rs_reset(&rs); lastRate = rate; }
    for (int at = 0; at < count; at += TC_CHUNK) {
        int c = count - at > TC_CHUNK ? TC_CHUNK : count - at;
        for (int k = 0; k < c; k++) in[k] = s[at + k] / 32768.0f;
        made += tc_rs_run(&rs, firFor(rate, 16000), rate / 16000.0, in, c, out + made, (int)(sizeof(out) / 2) - made);
    }
    tc_voice_push(&gVoice, out, made);
}

static void *receiver(void *arg) {
    static uint8_t buf[12 + 8192] __attribute__((aligned(8)));
    raiseThread();
    int errors = 0;
    for (;;) {
        pthread_mutex_lock(&linkMu); int s = msock; pthread_mutex_unlock(&linkMu);
        if (s < 0) {
            int fresh = openLink();
            if (fresh < 0) { sleep(2); continue; }             // port still held (old version shutting down): try again
            pthread_mutex_lock(&linkMu); msock = s = fresh; pthread_mutex_unlock(&linkMu); errors = 0;
        }
        struct sockaddr_in from; socklen_t len = sizeof(from);
        ssize_t n = recvfrom(s, buf, sizeof(buf), 0, (struct sockaddr *)&from, &len);
        if (n < 0) {
            if (errno == EINTR) continue;
            usleep(200000);                                    // never spin
            if (++errors >= 10) { pthread_mutex_lock(&linkMu); close(msock); msock = -1; pthread_mutex_unlock(&linkMu); }
            continue;
        }
        errors = 0;
        if (gOff || n < 12 || len < sizeof(from) || from.sin_family != AF_INET || !arc_eq(buf, "ARC", 3)) continue;
        uint32_t tok, want = gToken; arc_copy(&tok, buf + 4, 4);
        if (!want || tok != want) continue;                    // only the approved iPhone knows the token
        BOOL hello = buf[3] == '0', voice = buf[3] == '2' && n > 12;
        if (!hello && !voice) continue;
        uint32_t now = nowMs();
        pthread_mutex_lock(&linkMu);
        BOOL same = haveMain && mainAddr.sin_addr.s_addr == from.sin_addr.s_addr && mainAddr.sin_port == from.sin_port;
        // The main iPhone can say hello from two addresses (home Wi-Fi and hotspot). Stay with one; move only when it has
        // gone quiet, or when the voice now comes from the other one.
        if (!same && (!haveMain || since(now, gLastAny) > 2500 || (voice && since(now, gLastVoice) > 400))) { mainAddr = from; haveMain = 1; same = YES; }
        pthread_mutex_unlock(&linkMu);
        if (same) gLastAny = now;
        if (hello) {
            // answer every hello: this is how the main iPhone finds the address that works
            stHello++;
            uint8_t ping[12 + 128]; arc_zero(ping, sizeof(ping)); arc_copy(ping, "ARC1", 4); ping[5] = 'K';
            uint32_t r = 16000; arc_copy(ping + 8, &r, 4);
            sendto(s, ping, sizeof(ping), MSG_DONTWAIT, (struct sockaddr *)&from, sizeof(from));
        } else if (same && gOn) {
            takeVoice(buf, n);
            stVoice++; gLastVoice = now; gVoiceSeen = 1; if (!gOwnMic) gReplace = 1;
        }
    }
    return NULL;
}

static void *sender(void *arg) {
    static uint8_t pkt[12 + 640 * 2] __attribute__((aligned(8)));
    uint16_t seq = 0;
    raiseThread();
    for (;;) {
        mach_timespec_t wait = { 0, 250000000 };
        if (semaphore_timedwait(gWake, wait) == KERN_INVALID_ARGUMENT) usleep(20000);
        int n;
        while ((n = tc_down_pull(&gDown, (int16_t *)(pkt + 12), 160, 640)) > 0) {
            pthread_mutex_lock(&linkMu);
            int s = msock; struct sockaddr_in to = mainAddr;
            BOOL ok = gOn && haveMain && s >= 0 && since(nowMs(), gLastAny) < 6000;  // nobody there: throw it away, never queue it
            if (ok) {
                if (++seq == 0) seq = 1;
                arc_copy(pkt, "ARC1", 4); pkt[4] = 200; pkt[5] = 'P'; pkt[6] = (uint8_t)seq; pkt[7] = (uint8_t)(seq >> 8);
                uint32_t rate = 16000; arc_copy(pkt + 8, &rate, 4);
                ok = sendto(s, pkt, 12 + (size_t)n * 2, MSG_DONTWAIT, (struct sockaddr *)&to, sizeof(to)) > 0;
            }
            pthread_mutex_unlock(&linkMu);
            if (ok) stOut++; else stDrop++;
        }
    }
    return NULL;
}

#pragma mark control queue

@interface NSObject (ArcAssertion)
- (id)initWithPID:(int)pid flags:(unsigned)flags reason:(unsigned)reason name:(NSString *)name withHandler:(void (^)(BOOL))handler;
- (BOOL)valid;
- (void)invalidate;
@end

static dispatch_queue_t ctl;
static dispatch_source_t ctlTimer;
static int tokCall = -1, tokToken = -1, tokOff = -1, tokAwake = -1, tokOwnMic = -1;
static tc_cand cands[MAXS];
static tc_pick pick;
static id awake; static int awakePid;
static uint32_t beatValue, beatMs;            // the Bridge app's sign of life: changes every 5 s while it runs

static uint64_t stateOf(int tok) { uint64_t s = 0; if (tok >= 0) notify_get_state(tok, &s); return s; }
static BOOL offFile(void) { return access("/var/mobile/arcring-tap-off", F_OK) == 0 || access("/var/mobile/Media/arcring-tap-off", F_OK) == 0; }

// The Bridge app may not be suspended (it holds the control link). mediaserverd is allowed to ask iOS for that on behalf
// of another app: it is how every music app is kept running.
static void holdAwake(void) {
    uint64_t state = stateOf(tokAwake);       // low half: process id, high half: sign of life
    uint32_t beat = (uint32_t)(state >> 32); if (beat != beatValue || !beatMs) { beatValue = beat; beatMs = nowMs(); }
    // silent for 2 minutes: the app is gone, and by now its number may belong to some other program
    int pid = gOff || since(nowMs(), beatMs) > 120000 ? 0 : (int)(uint32_t)state;
    if (pid == awakePid && (!pid || (awake && [awake valid]))) return;
    static uint32_t last; uint32_t now = nowMs();
    if (pid && pid == awakePid && now - last < 30000) return;
    last = now;
    [awake invalidate]; awake = nil; awakePid = pid;
    if (pid <= 1) return;
    Class cls = NSClassFromString(@"BKSProcessAssertion");
    if (![cls instancesRespondToSelector:@selector(initWithPID:flags:reason:name:withHandler:)]) return;
    awake = [[cls alloc] initWithPID:pid flags:1 | 2 | 8 reason:1 name:@"arcring.bridge.audio" withHandler:^(BOOL ok) { NSLog(@"[ArcRingTap] keep bridge awake: %d", ok); }];
}

static void setTimer(BOOL fast) {
    uint64_t every = fast ? 100 * NSEC_PER_MSEC : NSEC_PER_SEC;
    dispatch_source_set_timer(ctlTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)every), every, every / 10);
}

static void chooseCaller(uint32_t now) {
    int n = TC_LOAD(&nslots); if (n > MAXS) n = MAXS;
    for (int i = 0; i < n; i++) {
        Slot *s = &slots[i]; tc_cand *c = &cands[i];
        if (TC_LOAD(&s->state) != 2) { c->used = 0; continue; }
        if (!c->used) { arc_zero(c, sizeof(*c)); c->used = 1; s->seenCalls = s->calls; s->seenFrames = s->frames; s->seenUp = s->up; s->seenDown = s->down; s->lastMs = now; s->logFrames = 0; s->logPeak = 0; continue; }
        uint32_t calls = s->calls, frames = s->frames, up = s->up, down = s->down;
        c->active = frames != s->seenFrames; c->up = up != s->seenUp; c->down = down != s->seenDown;
        c->kind = s->kind; c->rate = (float)s->rate; c->bits = (int)s->bits; c->pos = s->pos; c->peak = s->peak; s->peak = 0;
        s->logFrames += frames - s->seenFrames; if (c->peak > s->logPeak) s->logPeak = c->peak;
        if (calls != s->seenCalls) s->lastMs = now;
        s->seenCalls = calls; s->seenFrames = frames; s->seenUp = up; s->seenDown = down;
        if (now - s->lastMs > 10000 && i != gSel) { c->used = 0; TC_STORE(&s->state, 0); }      // gone for 10 s: free the slot
    }
    float inj = gInjPeak; gInjPeak = 0;
    int before = gSel, sel = tc_pick_tick(&pick, cands, n, inj);
    if (sel != before) {
        gSel = sel;
        if (sel >= 0) NSLog(@"[ArcRingTap] caller stream: %d%c %.0f Hz place %d", sel + 1, slots[sel].kind, slots[sel].rate, slots[sel].pos);
        else NSLog(@"[ArcRingTap] caller stream: none");
    }
}

static void logLine(void) {
    static uint32_t under, skips, over;
    float room = 0, sent = 0;                                  // the proof for a test call, once a second
    for (int i = 0; i < nslots; i++) if (slots[i].state == 2) { if (slots[i].kind == 'I' && slots[i].logPeak > room) room = slots[i].logPeak; if (slots[i].kind == 'O' && slots[i].logPeak > sent) sent = slots[i].logPeak; }
    NSLog(@"[ArcRingTap] own mic blocked: %@ (blocked %u, let through %u) | main voice level going in: %.2f | total into the call: %.2f | this room (not sent): %.2f%@",
        gOwnMic || stOpen ? @"NO" : @"YES", stBlocked, stOpen, gInjLog, sent, room, stBlocked + stOpen ? @"" : @" | no mic converter seen");
    stBlocked = stOpen = 0; gInjLog = 0;
    NSMutableString *line = [NSMutableString stringWithFormat:@"[ArcRingTap] main=%d replace=%d mute=%d hello %u voice-in %u caller-out %u drop %u | wait %u ms cushion %u gap %u jump %u full %u | caller=%d |",
        haveMain && since(nowMs(), gLastAny) < 3000, gReplace, gMute, stHello, stVoice, stOut, stDrop,
        (unsigned)((TC_LOAD(&gVoice.head) - TC_LOAD(&gVoice.tail)) / 16), (unsigned)(gVoice.cushion / 16),
        (unsigned)(gVoice.underruns - under), (unsigned)(gVoice.skips - skips), (unsigned)(gVoice.overruns - over), gSel + 1];
    stHello = stVoice = stOut = stDrop = 0; under = gVoice.underruns; skips = gVoice.skips; over = gVoice.overruns;
    for (int i = 0; i < nslots; i++) {
        Slot *s = &slots[i]; if (s->state != 2 || !s->logFrames) continue;
        [line appendFormat:@" %d%c%s%.0f:%u:%.2f", i + 1, s->kind, cands[i].upHold ? "^" : cands[i].hold ? "v" : "", s->rate, (unsigned)s->logFrames, s->logPeak];
        s->logFrames = 0; s->logPeak = 0;
    }
    NSLog(@"%@", line);
}

static void control(void) {
    static uint32_t n, lastFile, lastPick, lastLog; static BOOL file;
    uint32_t now = nowMs();
    if (!n++ || now - lastFile > 1500) { lastFile = now; file = offFile(); holdAwake(); }
    int off = file || stateOf(tokOff) != 0;
    if (off != gOff) { gOff = off; NSLog(@"[ArcRingTap] %@", off ? @"OFF (switch file found)" : @"on again"); holdAwake(); }
    gPass = off;
    int own = stateOf(tokOwnMic) == 1;                         // anything else, also "the app has not said yet", means blocked
    if (own != gOwnMic) { gOwnMic = own; NSLog(@"[ArcRingTap] this phone's own microphone and earpiece: %@", own ? @"ALLOWED (switch)" : @"blocked"); }
    gToken = (uint32_t)stateOf(tokToken);
    uint64_t call = off ? 0 : stateOf(tokCall);                // bit 0 = call audio wanted, bit 1 = muted
    int on = (int)(call & 1);
    // The app died in a call and nobody can tell us that the call is over: stop when the main iPhone is silent as well.
    if (on && beatMs && since(now, beatMs) > 120000 && since(now, gLastAny) > 120000) on = 0;
    gMute = (call & 2) != 0;
    if (on && !gOn) {
        gVoiceSeen = 0; gReplace = 0; gSel = -1; gInjPeak = gInjLog = 0; gDownSel = -1; stBlocked = stOpen = 0;
        tc_cycle_reset(&gCycle);
        tc_pick_reset(&pick); for (int i = 0; i < MAXS; i++) cands[i].used = 0;
        tc_voice_flush(&gVoice);                               // nothing of the previous call may be heard in this one
        lastPick = lastLog = now;
        __atomic_store_n(&gOn, 1, __ATOMIC_RELEASE);
        setTimer(YES); NSLog(@"[ArcRingTap] call audio on");
    } else if (!on && gOn) {
        gOn = 0; gReplace = 0; gSel = -1; tc_voice_flush(&gVoice);
        setTimer(NO); NSLog(@"[ArcRingTap] call audio off");
    }
    if (!on) return;
    // Is the main iPhone's voice arriving? Only for the log and to empty the buffer when it stops: this phone's own
    // microphone stays blocked either way.
    BOOL live = !own && gVoiceSeen && (since(now, gLastVoice) < 1500 || since(now, gLastAny) < 5000);
    if (live != (gReplace != 0)) { gReplace = live; if (!live) tc_voice_flush(&gVoice); NSLog(@"[ArcRingTap] microphone: %@", own ? @"this phone (switch)" : live ? @"main iPhone" : @"silence"); }
    static uint32_t lastTick; if (now - lastTick >= 95) { lastTick = now; tc_cycle_tick(&gCycle); }
    if (now - lastPick >= 190) { lastPick = now; chooseCaller(now); }
    if (now - lastLog >= 1000) { lastLog = now; logLine(); }
}

// mediaserverd restarting over and over (4 loads, each within 2 minutes of the one before) = stay out of it this time.
static BOOL crashLoop(void) {
    const char *paths[] = { "/var/mobile/Media/.arcring-tap-loads", "/var/tmp/arcring-tap-loads" };
    for (int i = 0; i < 2; i++) {
        int fd = open(paths[i], O_RDWR | O_CREAT, 0644); if (fd < 0) continue;
        int32_t v[2] = { 0, 0 }, now = (int32_t)time(NULL);
        if (read(fd, v, sizeof(v)) != (ssize_t)sizeof(v)) v[0] = v[1] = 0;
        int32_t gap = now - v[1];
        v[0] = (gap >= 0 && gap < 120) ? v[0] + 1 : 1; v[1] = now;
        lseek(fd, 0, SEEK_SET); BOOL saved = write(fd, v, sizeof(v)) == (ssize_t)sizeof(v); close(fd);
        if (saved) return v[0] >= 4;
    }
    return NO;
}

%ctor {
    @autoreleasepool {
        if (offFile()) { NSLog(@"[ArcRingTap] switch file found: not loading"); return; }
        if (crashLoop()) { NSLog(@"[ArcRingTap] mediaserverd keeps restarting: not loading this time"); return; }
        mach_timebase_info_data_t tb = {0, 0};
        if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer) gTicksPerMs = 1000000ULL * tb.denom / tb.numer;
        if (!gTicksPerMs) gTicksPerMs = 24000;
        if (semaphore_create(mach_task_self(), &gWake, SYNC_POLICY_FIFO, 0) != KERN_SUCCESS) { NSLog(@"[ArcRingTap] no semaphore: not loading"); return; }
        tc_fir_init(&firUp, 0.475); tc_fir_init(&firHalf, 0.2375); tc_fir_init(&firThird, 0.165);
        tc_voice_init(&gVoice); tc_pick_reset(&pick);

        int hold = socket(AF_INET, SOCK_DGRAM, 0);             // never read from: the voice comes only from the approved iPhone
        struct sockaddr_in me; arc_zero(&me, sizeof(me)); me.sin_family = AF_INET; me.sin_port = htons(LOADED_PORT); me.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (hold < 0 || bind(hold, (struct sockaddr *)&me, sizeof(me)) != 0) NSLog(@"[ArcRingTap] cannot bind %d: %d", LOADED_PORT, errno);

        ctl = dispatch_queue_create("arcring.tap", DISPATCH_QUEUE_SERIAL);
        notify_register_check("com.arcring.token", &tokToken);
        notify_register_check("com.arcring.call", &tokCall);
        notify_register_check("com.arcring.tapoff", &tokOff);
        notify_register_check("com.arcring.awake", &tokAwake);
        notify_register_check("com.arcring.ownmic", &tokOwnMic);
        ctlTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, ctl);
        dispatch_source_set_event_handler(ctlTimer, ^{ @autoreleasepool { control(); } });
        setTimer(NO); dispatch_resume(ctlTimer);
        const char *names[] = { "com.arcring.token", "com.arcring.call", "com.arcring.tapoff", "com.arcring.ownmic" };
        for (int i = 0; i < 4; i++) { int t; notify_register_dispatch(names[i], &t, ctl, ^(int tok) { @autoreleasepool { control(); } }); }

        pthread_t a, b;
        pthread_create(&a, NULL, receiver, NULL); pthread_create(&b, NULL, sender, NULL);

        MSHookFunction((void *)AudioConverterConvertComplexBuffer, (void *)hookConvert, (void **)&origConvert);
        MSHookFunction((void *)AudioUnitProcess, (void *)hookProcess, (void **)&origProcess);
        MSHookFunction((void *)AudioUnitRender, (void *)hookRender, (void **)&origRender);
        MSHookFunction((void *)AudioUnitProcessMultiple, (void *)hookProcessMulti, (void **)&origProcessMulti);
        NSLog(@"[ArcRingTap] 0.7.1 loaded");
    }
}

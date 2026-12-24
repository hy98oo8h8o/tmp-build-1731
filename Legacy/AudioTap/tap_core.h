// The number-crunching half of the ArcRing AudioTap: plain C, no system calls, no locks, no allocation, no libm.
// Used from mediaserverd's realtime audio thread, and compiled unchanged into the PC simulation (work/tap-sim).
#pragma once
#include <stdint.h>

#define TC_TAPS 64
#define TC_PHASES 64
#define TC_CHUNK 512
#define TC_LOAD(p) __atomic_load_n((p), __ATOMIC_ACQUIRE)
#define TC_STORE(p, v) __atomic_store_n((p), (v), __ATOMIC_RELEASE)

// ---------- windowed-sinc filters (built once at load time) ----------
typedef struct { float c[TC_PHASES + 1][TC_TAPS]; } tc_fir;

static double tc_sin(double x) {
    const double pi = 3.14159265358979323846;
    long turns = (long)(x / (2 * pi)); x -= (double)turns * 2 * pi;
    if (x > pi) x -= 2 * pi; else if (x < -pi) x += 2 * pi;
    double term = x, sum = x, x2 = x * x;
    for (int k = 1; k < 13; k++) { term *= -x2 / ((2 * k) * (2 * k + 1)); sum += term; }
    return sum;
}
static double tc_cos(double x) { return tc_sin(x + 3.14159265358979323846 / 2); }

// cut: end of the pass band as a fraction of the INPUT sample rate (0.5 = everything)
static void tc_fir_init(tc_fir *f, double cut) {
    const double pi = 3.14159265358979323846, half = TC_TAPS / 2;
    for (int p = 0; p <= TC_PHASES; p++) {
        double sum = 0, tmp[TC_TAPS];
        for (int k = 0; k < TC_TAPS; k++) {
            double t = k - (half - 1) - (double)p / TC_PHASES, u = t / half, w = 0;
            if (u > -1 && u < 1) w = 0.42 + 0.5 * tc_cos(pi * u) + 0.08 * tc_cos(2 * pi * u);
            double a = 2 * pi * cut * t, s = (t > -1e-9 && t < 1e-9) ? 2 * cut : tc_sin(a) / (pi * t);
            tmp[k] = s * w; sum += tmp[k];
        }
        for (int k = 0; k < TC_TAPS; k++) f->c[p][k] = (float)(tmp[k] / sum);
    }
}
static inline float tc_clip(float v) { if (v != v) return 0; return v > 1.0f ? 1.0f : v < -1.0f ? -1.0f : v; }
static inline int16_t tc_i16(float v) { v = tc_clip(v) * 32767.0f; return (int16_t)(v >= 0 ? v + 0.5f : v - 0.5f); }

// ---------- streaming resampler (float in, int16 out) ----------
typedef struct { float buf[TC_TAPS - 1 + TC_CHUNK]; double pos; } tc_rs;
static void tc_rs_reset(tc_rs *r) { for (int i = 0; i < TC_TAPS - 1 + TC_CHUNK; i++) ((volatile float *)r->buf)[i] = 0; r->pos = 0; }
// n <= TC_CHUNK. step = input rate / output rate. Returns samples written (never more than max).
static int tc_rs_run(tc_rs *r, const tc_fir *f, double step, const float *in, int n, int16_t *out, int max) {
    const int keep = TC_TAPS - 1; int made = 0;
    if (n <= 0 || n > TC_CHUNK) return 0;
    for (int i = 0; i < n; i++) r->buf[keep + i] = in[i];
    double pos = r->pos;
    while ((int)pos < n) {
        int i = (int)pos; float ph = (float)(pos - i) * TC_PHASES; int p = (int)ph; if (p >= TC_PHASES) p = TC_PHASES - 1; ph -= p;
        const float *a = f->c[p], *b = f->c[p + 1], *x = r->buf + i; float s = 0;
        for (int k = 0; k < TC_TAPS; k++) s += x[k] * (a[k] + ph * (b[k] - a[k]));
        if (made < max) out[made++] = tc_i16(s);
        pos += step;
    }
    r->pos = pos - n;
    for (int i = 0; i < keep; i++) r->buf[i] = r->buf[n + i];
    return made;
}

// ---------- one-writer one-reader ring: caller's voice, audio thread -> network thread ----------
#define TC_DR 8192            // 0.5 s at 16 kHz
typedef struct { int16_t b[TC_DR]; uint32_t head, tail; } tc_down;
static int tc_down_push(tc_down *d, const int16_t *s, int n) {
    uint32_t h = d->head, used = h - TC_LOAD(&d->tail);
    if (used + (uint32_t)n > TC_DR) return 0;                     // the network side is stuck: drop, never wait
    for (int i = 0; i < n; i++) d->b[(h + (uint32_t)i) & (TC_DR - 1)] = s[i];
    TC_STORE(&d->head, h + (uint32_t)n);
    return n;
}
static int tc_down_pull(tc_down *d, int16_t *s, int min, int max) {
    uint32_t t = d->tail, used = TC_LOAD(&d->head) - t; int n = used > (uint32_t)max ? max : (int)used;
    if (n < min) return 0;
    for (int i = 0; i < n; i++) s[i] = d->b[(t + (uint32_t)i) & (TC_DR - 1)];
    TC_STORE(&d->tail, t + (uint32_t)n);
    return n;
}

// ---------- jitter buffer: your voice, network thread -> audio thread (always 16 kHz) ----------
// Holds back a small cushion, keeps the delay constant by playing up to 0.8 % faster or slower (no pitch change you can
// hear), widens the cushion after a gap, and jumps forward with a short cross-fade after a network stall.
#define TC_VR 16384           // 1 s
#define TC_CUSHION 960        // 60 ms to start with
#define TC_CUSHION_MIN 640
#define TC_CUSHION_MAX 2560
#define TC_JUMP 1600          // more than 0.1 s behind the cushion: jump
#define TC_BACKLOG 2400       // and never more than 0.15 s extra, not even for a moment
#define TC_LIMIT 0.36f        // the phone amplifies this input about 2.6 times: more than this would clip inside iOS
#define TC_XFADE 48
typedef struct {
    int16_t b[TC_VR];
    uint32_t head, tail;
    uint32_t flushWant, flushDone;      // "throw everything away" requests, carried out by the reader
    uint32_t packet;                    // size of the last packet in samples
    // reader only
    int primed, winLeft, clean, xfLeft; uint32_t winMin, cushion, xfBack;
    double frac, speed; float gain, env, last;
    // counters for the log
    uint32_t underruns, skips, overruns;
} tc_voice;

static void tc_voice_init(tc_voice *v) {
    volatile unsigned char *z = (volatile unsigned char *)v; for (unsigned i = 0; i < sizeof(*v); i++) z[i] = 0;
    v->cushion = TC_CUSHION; v->speed = 1; v->packet = 320; v->winMin = 0xFFFFFFFFu;
}
static void tc_voice_flush(tc_voice *v) { __atomic_add_fetch(&v->flushWant, 1, __ATOMIC_ACQ_REL); }
static void tc_voice_push(tc_voice *v, const int16_t *s, int n) {
    if (n <= 0 || n > TC_VR / 2) return;
    uint32_t h = v->head, used = h - TC_LOAD(&v->tail);
    v->packet = (uint32_t)n;
    if (used + (uint32_t)n > TC_VR - TC_TAPS) {                   // nobody is reading: what is in here is old, not this packet
        if (TC_LOAD(&v->flushDone) == TC_LOAD(&v->flushWant)) { v->overruns++; tc_voice_flush(v); }
        return;
    }
    for (int i = 0; i < n; i++) v->b[(h + (uint32_t)i) & (TC_VR - 1)] = s[i];
    TC_STORE(&v->head, h + (uint32_t)n);
}
static inline float tc_voice_at(const tc_voice *v, const tc_fir *f, uint32_t at, double frac) {
    float ph = (float)frac * TC_PHASES; int p = (int)ph; if (p >= TC_PHASES) p = TC_PHASES - 1; ph -= p;
    const float *a = f->c[p], *b = f->c[p + 1]; float s = 0;
    for (int k = 0; k < TC_TAPS; k++) s += (float)v->b[(at + (uint32_t)k) & (TC_VR - 1)] * (a[k] + ph * (b[k] - a[k]));
    return s * (1.0f / 32768.0f);
}
// ratio = 16000 / output rate. Always fills n samples (silence when there is nothing to say).
static void tc_voice_pull(tc_voice *v, const tc_fir *f, double ratio, float *out, int n) {
    uint32_t want = TC_LOAD(&v->flushWant), h = TC_LOAD(&v->head), t = v->tail;
    if (want != v->flushDone) {
        t = h; v->primed = 0; v->frac = 0; v->winMin = 0xFFFFFFFFu; v->speed = 1; v->xfLeft = 0;
        TC_STORE(&v->flushDone, want);
    }
    uint32_t pkt = v->packet > 3200 ? 3200 : v->packet, start = v->cushion + pkt + TC_TAPS;
    if (!v->primed && h - t >= start) {
        t = h - start;                                            // begin with the newest voice, not with a backlog
        v->primed = 1; v->gain = 0; v->frac = 0; v->speed = 1; v->winMin = 0xFFFFFFFFu; v->winLeft = 0;
    }
    if (v->primed && !v->xfLeft && h - t > start + TC_BACKLOG) {  // a burst after a stall, or the call's audio ran slowly: catch up now
        v->xfBack = h - t - start; v->xfLeft = TC_XFADE; t += v->xfBack; v->skips++; v->speed = 1; v->winMin = 0xFFFFFFFFu; v->winLeft = 0;
    }
    double step = ratio * v->speed;
    for (int i = 0; i < n; i++) {
        float x;
        if (v->primed && h - t < TC_TAPS + 4) {                   // ran dry: fade out, wait for a bigger cushion
            v->primed = 0; v->underruns++; v->clean = 0; v->xfLeft = 0;
            v->cushion += 320; if (v->cushion > TC_CUSHION_MAX) v->cushion = TC_CUSHION_MAX;
        }
        if (v->primed) {
            x = tc_voice_at(v, f, t, v->frac);
            if (v->xfLeft > 0) { float w = (float)v->xfLeft-- / TC_XFADE; x = x * (1 - w) + w * tc_voice_at(v, f, t - v->xfBack, v->frac); }
            if (v->gain < 1) { v->gain += 0.025f; if (v->gain > 1) v->gain = 1; x *= v->gain; }
            v->frac += step; uint32_t adv = (uint32_t)v->frac; v->frac -= adv; t += adv;
        } else x = v->last * 0.85f;
        if (x < 1e-6f && x > -1e-6f) x = 0;
        v->last = x;
        float m = x < 0 ? -x : x; v->env = m > v->env ? m : v->env * 0.9995f;
        out[i] = v->env > TC_LIMIT ? x * (TC_LIMIT / v->env) : x;
    }
    if (v->primed) {
        uint32_t left = h - t; left = left > TC_TAPS ? left - TC_TAPS : 0;
        if (left < v->winMin) v->winMin = left;
        v->winLeft += (int)(n * ratio);
        if (v->winLeft >= 8000) {                                 // every half second: how much was left at the worst moment?
            int over = (int)v->winMin - (int)v->cushion;
            if (over > TC_JUMP) {
                v->xfBack = (uint32_t)over; v->xfLeft = TC_XFADE; t += (uint32_t)over; v->skips++; v->speed = 1;
            } else {
                double s = over / 160000.0; if (s > 0.008) s = 0.008; if (s < -0.008) s = -0.008; v->speed = 1 + s;
                if (++v->clean >= 20) { v->clean = 0; if (v->cushion > TC_CUSHION_MIN) v->cushion -= 80; }
            }
            v->winMin = 0xFFFFFFFFu; v->winLeft = 0;
        }
    }
    TC_STORE(&v->tail, t);
}

// ---------- who is who in the call's audio cycle, and what may pass ----------
// One cycle, always on one thread (every call in the logs):
//   mic converter (2 ch) -> our side's units -> R, M -> caller's units -> earpiece converter (mono)
// Rule while this phone's microphone is not allowed: whatever leaves a mic converter is the main iPhone's voice or silence,
// and only ONE converter ever gets the voice. Used by the hooks and, unchanged, by the simulation.
enum { TC_PASS, TC_SILENCE, TC_VOICE };
enum { TC_OTHER, TC_MIC, TC_EAR };
typedef struct {
    volatile uintptr_t io;              // the cycle's thread
    volatile int side, pos;             // 0 unknown, 1 our side, 2 caller's side, 3 cycle over (after the earpiece converter)
    volatile uintptr_t owner;           // the one converter that gets the voice
    volatile uint32_t ownerCalls, pairCalls;
    volatile int early;                 // units blanked before the cycle was recognised (at most 48, about 3 rounds)
    volatile int cycleMic, mono;        // mono: no 2-channel mic converter for a second (another route or a headset)
    uint32_t seenOwner, seenPair; int idleOwner, idlePair;      // control queue only
} tc_cycle;
static void tc_cycle_reset(tc_cycle *c) { c->io = 0; c->side = c->pos = c->cycleMic = c->mono = c->early = 0; c->idleOwner = c->idlePair = 0; __atomic_store_n(&c->owner, 0, __ATOMIC_RELEASE); }

// A converter whose OUTPUT runs at call rate (8-24 kHz) has just run.
static int tc_on_convert(tc_cycle *c, uintptr_t conv, uintptr_t self, int inCh, int outCh, int inCall, int ownMic, int mute, int *role) {
    int mic = inCh == 2;
    *role = TC_OTHER;
    // Before the call is known here (the first moments after answering, or the Bridge app is not running): blocked already.
    if (!inCall) return !ownMic && (mic || (inCh == 1 && outCh == 2)) ? TC_SILENCE : TC_PASS;
    if (mic) {
        c->io = self; c->pairCalls++;
        if (c->mono) { c->mono = 0; __atomic_store_n(&c->owner, 0, __ATOMIC_RELEASE); }
    } else {
        if (c->io && c->io != self) return TC_PASS;             // not the call's thread
        int side = c->side;
        if (side == 2 || (side == 0 && inCh == 1 && outCh == 2)) { if (side == 2) c->side = 3; *role = TC_EAR; return ownMic ? TC_PASS : TC_SILENCE; }
        if (side == 1) return TC_PASS;                          // inside our side: what goes in there is clean already
        if (!c->mono) return ownMic ? TC_PASS : TC_SILENCE;     // unknown: rather silent than this phone's room
    }
    c->side = 1; c->pos = 0; c->cycleMic = 1; *role = TC_MIC;
    if (ownMic) return mute ? TC_SILENCE : TC_PASS;
    uintptr_t none = 0;
    if (c->owner != conv) __atomic_compare_exchange_n(&c->owner, &none, conv, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
    if (c->owner != conv) return TC_SILENCE;                    // a second converter gets silence, never the voice again
    c->ownerCalls++;
    return TC_VOICE;
}
static void tc_on_render(tc_cycle *c, uintptr_t self, int bus, int callRate) {
    if (!callRate) return;
    if (bus == 1 && (!c->io || c->mono)) c->io = self;
    if (c->io == self) { c->side = 2; c->pos = 0; c->cycleMic = 0; }
}
// Returns 1 when this unit's output must be blanked: our side runs although no mic converter was seen in this cycle.
static int tc_on_process(tc_cycle *c, uintptr_t self, int ownMic, int *up, int *down, int *pos) {
    *up = *down = *pos = 0;
    if (!c->io) return !ownMic && c->early < 48 && ++c->early;   // first moments: silence, but never for long (it could be the caller)
    if (c->io != self) return 0;
    int side = c->side;
    if (side == 1 || side == 3) *up = 1; else if (side == 2) { *down = 1; *pos = c->pos++; }
    return side == 3 && !ownMic && !c->cycleMic;
}
// Ten times a second during a call: the owner is gone (route change) -> the next converter may have the voice.
static void tc_cycle_tick(tc_cycle *c) {
    if (c->ownerCalls != c->seenOwner) { c->seenOwner = c->ownerCalls; c->idleOwner = 0; }
    else if (c->owner && ++c->idleOwner >= 3) { __atomic_store_n(&c->owner, 0, __ATOMIC_RELEASE); c->idleOwner = 0; }
    if (c->pairCalls != c->seenPair) { c->seenPair = c->pairCalls; c->idlePair = 0; }
    else if (!c->mono && ++c->idlePair >= 10) { c->mono = 1; c->idlePair = 0; }
}
// Writes n samples to the FIRST channel of a mic converter's output and silence to every other one, so nothing of the room
// is left and the voice is in there once. (The iPhone 5 compares its two microphones and pushes down what is equally loud
// in both: log 13:20:24, 0.33 in, 0.02 out.)
static void tc_put(void *data, uint32_t bytes, int isFloat, int bits, uint32_t chans, int first, uint32_t at, const float *v, int n) {
    uint32_t room = bytes / (uint32_t)(bits / 8);
    for (uint32_t ch = 0; ch < chans; ch++) for (int k = 0; k < n; k++) {
        uint32_t idx = (at + (uint32_t)k) * chans + ch; if (idx >= room) break;
        float x = first && ch == 0 ? v[k] : 0;
        if (isFloat) ((float *)data)[idx] = x;
        else if (bits == 32) ((int32_t *)data)[idx] = (int32_t)(x * 2147483000.0f);
        else ((int16_t *)data)[idx] = tc_i16(x);
    }
}

// ---------- which stream is the caller? (called 5 times a second, not on the audio thread) ----------
// Order of the call's audio cycle, the same in every call logged on this iPhone 5:
//   microphone converter -> P P [echo/noise units] P P P -> R M -> P P P P ... -> speaker converter
// Everything between the microphone and R/M is OUR side (it carries the voice we inject). The first P after R/M is the
// caller, before any volume control. Second choice: what goes INTO the earpiece converter (S), taken before its output is
// blanked. Third: the echo canceller's reference input (Z).
#define TC_HIST 32            // 6.4 s
typedef struct {
    int used, active, bits; char kind; float rate;
    int up, down, pos;                  // cycles seen on our side / on the caller's side this tick, place in the cycle
    float peak;
    int upHold, hold, own, n; float hist[TC_HIST];   // kept between ticks
} tc_cand;
typedef struct { int sel, wait, quiet, n; float inj[TC_HIST]; } tc_pick;

static void tc_pick_reset(tc_pick *p) { p->sel = -1; p->wait = p->quiet = p->n = 0; for (int i = 0; i < TC_HIST; i++) ((volatile float *)p->inj)[i] = 0; }
static int tc_is_own(const tc_pick *p, const tc_cand *c) {        // moves exactly like the voice we inject, and as loud
    if (p->n < TC_HIST || c->n < TC_HIST) return 0;
    float ma = 0, mb = 0, sab = 0, saa = 0, sbb = 0;
    for (int i = 0; i < TC_HIST; i++) { ma += p->inj[i]; mb += c->hist[i]; }
    ma /= TC_HIST; mb /= TC_HIST;
    if (ma < 0.02f || mb < ma) return 0;
    for (int i = 0; i < TC_HIST; i++) { float a = p->inj[i] - ma, b = c->hist[i] - mb; sab += a * b; saa += a * a; sbb += b * b; }
    return saa > 0.002f && sab > 0 && sab * sab > 0.9f * saa * sbb;
}
static int tc_tier(const tc_cand *c) {
    if (!c->used || !c->active) return 0;
    int callRate = c->rate >= 8000 && c->rate <= 24000;
    if (c->kind == 'P' && callRate && c->bits <= 32 && !c->upHold && c->hold) return c->own ? 2 : 5;
    if (c->kind == 'S' && callRate && c->bits <= 32) return 4;
    if (c->kind == 'Z' && callRate && c->bits <= 32) return 3;
    if (c->kind == 'R' && c->rate > 24000) return 1;
    return 0;
}
static int tc_pick_tick(tc_pick *p, tc_cand *c, int n, float injected) {
    p->inj[p->n % TC_HIST] = injected;
    for (int i = 0; i < n; i++) {
        if (!c[i].used) continue;
        c[i].hist[p->n % TC_HIST] = c[i].active ? c[i].peak : 0; c[i].n++;   // same index as inj: they line up in time
        if (c[i].up) c[i].upHold = 10; else if (c[i].upHold) c[i].upHold--;
        if (c[i].down) c[i].hold = 10; else if (c[i].hold) c[i].hold--;
    }
    p->n++;
    for (int i = 0; i < n; i++) if (c[i].used && c[i].kind == 'P' && !c[i].own && tc_is_own(p, &c[i])) c[i].own = 1;   // for the rest of the call
    int best = -1, bt = 0, loud = -1; float lp = 0.02f;
    for (int i = 0; i < n; i++) {
        int t = tc_tier(&c[i]); if (!t) continue;
        int better = t > bt || (t == bt && (c[i].kind == 'P' ? c[i].pos < c[best].pos : c[i].peak > c[best].peak));
        if (better) { best = i; bt = t; }
        if (t == 5 && c[i].peak > lp) { lp = c[i].peak; loud = i; }
    }
    int cur = p->sel, ct = (cur >= 0 && cur < n) ? tc_tier(&c[cur]) : 0;
    if (bt == 0) { p->sel = -1; p->wait = 0; return -1; }
    if (ct >= bt) {
        p->wait = 0;
        // the chosen one stays silent while a later copy of the caller is clearly talking: move over
        if (ct == 5 && c[cur].peak >= 0.003f) p->quiet = 0;
        else if (ct == 5 && loud >= 0 && loud != cur && ++p->quiet >= 5) { p->sel = loud; p->quiet = 0; }
        return p->sel;
    }
    int need = bt == 5 ? 0 : bt >= 3 ? 2 : 5;                    // give the best kind a moment to show up first
    if (p->wait++ >= need) { p->sel = best; p->wait = 0; p->quiet = 0; }
    else if (!ct) p->sel = -1;
    return p->sel;
}

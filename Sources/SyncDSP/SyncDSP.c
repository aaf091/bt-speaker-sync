#include "SyncDSP.h"
#include <CoreAudio/HostTime.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define RING_FRAMES (1u << 18)  // 5.4 s at 48 kHz
#define RING_MASK (RING_FRAMES - 1)
#define HALF_TAPS 16
#define TAPS (2 * HALF_TAPS)
#define PHASES 512
#define FADE_SECONDS 0.010

double SSHostSeconds(uint64_t t) { return (double)AudioConvertHostTimeToNanos(t) * 1e-9; }

float SSChirp(bool falling, double t) {
    if (t < 0 || t >= SS_CHIRP_SECONDS) return 0;
    double lo = 800, hi = 6000, d = SS_CHIRP_SECONDS;
    double f0 = falling ? hi : lo, k = (falling ? lo - hi : hi - lo) / d;
    double edge = fmin(1, fmin(t, d - t) / 0.01);  // 10 ms fades
    return (float)(0.5 * sin(M_PI / 2 * edge) * sin(2 * M_PI * (f0 * t + k * t * t / 2)));
}

static void raisePeak(_Atomic float *peak, float v) {
    float old = atomic_load_explicit(peak, memory_order_relaxed);
    while (v > old && !atomic_compare_exchange_weak_explicit(
               peak, &old, v, memory_order_relaxed, memory_order_relaxed)) {}
}

// MARK: - Ring (one writer, many readers)

struct SSRing {
    double rate;
    float *data;  // interleaved stereo
    _Atomic uint64_t written;
    // Frame number <-> host time mapping, published with a sequence lock.
    _Atomic uint32_t seq;
    _Atomic double anchorFrame, anchorHost;
    _Atomic float peak;
};

SSRing *SSRingCreate(double rate, double startHost) {
    SSRing *r = calloc(1, sizeof *r);
    r->rate = rate;
    r->data = calloc(RING_FRAMES * 2, sizeof(float));
    atomic_store(&r->anchorHost, startHost);
    return r;
}

void SSRingDestroy(SSRing *r) {
    if (!r) return;
    free(r->data);
    free(r);
}

float SSRingTakePeak(SSRing *r) { return atomic_exchange(&r->peak, 0.0f); }
uint64_t SSRingFramesWritten(SSRing *r) { return atomic_load(&r->written); }

void SSRingWrite(SSRing *r, const float *L, const float *R, int stride, uint32_t n, double host) {
    uint64_t w = atomic_load_explicit(&r->written, memory_order_relaxed);
    float peak = 0;
    for (uint32_t i = 0; i < n; i++) {
        float a = L[(size_t)i * stride], b = R[(size_t)i * stride];
        size_t k = ((w + i) & RING_MASK) * 2;
        r->data[k] = a;
        r->data[k + 1] = b;
        peak = fmaxf(peak, fmaxf(fabsf(a), fabsf(b)));
    }
    raisePeak(&r->peak, peak);
    atomic_store_explicit(&r->written, w + n, memory_order_release);

    atomic_fetch_add_explicit(&r->seq, 1, memory_order_acq_rel);
    atomic_store(&r->anchorFrame, (double)w);
    atomic_store(&r->anchorHost, host);
    atomic_fetch_add_explicit(&r->seq, 1, memory_order_release);
}

static bool readAnchor(SSRing *r, double *frame, double *host) {
    for (int i = 0; i < 16; i++) {
        uint32_t a = atomic_load_explicit(&r->seq, memory_order_acquire);
        if (a & 1) continue;
        double f = atomic_load(&r->anchorFrame), h = atomic_load(&r->anchorHost);
        if (atomic_load(&r->seq) == a) {
            *frame = f;
            *host = h;
            return true;
        }
    }
    return false;
}

double SSRingStartHost(SSRing *r) {
    double f = 0, h = 0;
    while (!readAnchor(r, &f, &h)) {}
    return h - f / r->rate;
}

// MARK: - Lane

typedef struct { float b0, b1, b2, a1, a2, z[2][2]; } Biquad;

static void setShelf(Biquad *q, bool high, double f0, double rate, double dB) {
    double A = pow(10, dB / 40), w = 2 * M_PI * f0 / rate, c = cos(w);
    double alpha = sin(w) / 2 * M_SQRT2, s = 2 * sqrt(A) * alpha, d = high ? -1 : 1;
    double a0 = (A + 1) + d * (A - 1) * c + s;
    q->b0 = A * ((A + 1) - d * (A - 1) * c + s) / a0;
    q->b1 = d * 2 * A * ((A - 1) - d * (A + 1) * c) / a0;
    q->b2 = A * ((A + 1) - d * (A - 1) * c - s) / a0;
    q->a1 = d * -2 * ((A - 1) + d * (A + 1) * c) / a0;
    q->a2 = ((A + 1) + d * (A - 1) * c - s) / a0;
}

static inline float runBiquad(Biquad *q, int ch, float x) {
    float y = q->b0 * x + q->z[ch][0];
    q->z[ch][0] = q->b1 * x - q->a1 * y + q->z[ch][1];
    q->z[ch][1] = q->b2 * x - q->a2 * y;
    return y;
}

struct SSLane {
    SSRing *ring;
    double outRate;
    float (*kernel)[TAPS];  // PHASES + 1 rows

    // Written by the app, read by the audio thread.
    _Atomic double pDelay;
    _Atomic float pGain, pBass, pTreble;
    _Atomic int pMode;
    _Atomic int pSignal;
    // Written by the audio thread, read by the app.
    _Atomic float peak;
    _Atomic uint32_t underruns, jumps;
    _Atomic float wobbleOut;

    // Audio thread only.
    bool started;
    double anchorFrame, anchorHost;
    double pos, oldPos, error, delay;
    int fadeLeft, fadeLength;
    double played;  // seconds since start
    double firstStage;
    double speed;   // learned difference between the clocks
    double wobble;  // mean square clock error
    float gain, limiter, bass, treble;
    Biquad low, high;
};

static double bessel0(double x) {
    double sum = 1, term = 1;
    for (int k = 1; k < 30; k++) {
        term *= (x / 2 / k) * (x / 2 / k);
        sum += term;
    }
    return sum;
}

SSLane *SSLaneCreate(SSRing *ring, double outRate, SSParams p) {
    SSLane *l = calloc(1, sizeof *l);
    l->ring = ring;
    l->outRate = outRate;
    l->limiter = 1;
    l->fadeLength = (int)(outRate * FADE_SECONDS);
    setShelf(&l->low, false, 120, outRate, 0);
    setShelf(&l->high, true, 4000, outRate, 0);
    SSLaneSetParams(l, p);
    l->delay = p.delay;

    // Kaiser-windowed sinc, band-limited to whichever rate is lower.
    l->kernel = malloc(sizeof(float[TAPS]) * (PHASES + 1));
    double cutoff = 0.95 * fmin(1, outRate / ring->rate), beta = 8;
    for (int ph = 0; ph <= PHASES; ph++) {
        double sum = 0, row[TAPS];
        for (int t = 0; t < TAPS; t++) {
            double x = (t - (HALF_TAPS - 1)) - (double)ph / PHASES;
            double u = x / HALF_TAPS, y = M_PI * x * cutoff;
            double win = fabs(u) >= 1 ? 0 : bessel0(beta * sqrt(1 - u * u)) / bessel0(beta);
            row[t] = (fabs(y) < 1e-9 ? 1 : sin(y) / y) * win;
            sum += row[t];
        }
        for (int t = 0; t < TAPS; t++) l->kernel[ph][t] = (float)(row[t] / sum);
    }
    return l;
}

void SSLaneDestroy(SSLane *l) {
    if (!l) return;
    free(l->kernel);
    free(l);
}

void SSLaneSetParams(SSLane *l, SSParams p) {
    atomic_store(&l->pDelay, p.delay);
    atomic_store(&l->pGain, p.gain);
    atomic_store(&l->pBass, p.bassDB);
    atomic_store(&l->pTreble, p.trebleDB);
    atomic_store(&l->pMode, p.mode);
    atomic_store(&l->pSignal, p.signal);
}

float SSLaneTakePeak(SSLane *l) { return atomic_exchange(&l->peak, 0.0f); }
uint32_t SSLaneUnderruns(SSLane *l) { return atomic_load(&l->underruns); }
uint32_t SSLaneJumps(SSLane *l) { return atomic_load(&l->jumps); }
float SSLaneWobble(SSLane *l) { return atomic_load(&l->wobbleOut); }

// Captured audio at a fractional frame position. False if it has not arrived yet.
static bool fetch(const SSLane *l, uint64_t written, double pos, int signal, float out[2]) {
    out[0] = out[1] = 0;
    if (signal == SSChirpUp || signal == SSChirpDown) {
        double second = pos / l->ring->rate, whole = floor(second);
        bool odd = fmod(whole, 2) != 0;
        if (pos >= 0 && odd == (signal == SSChirpDown)) out[0] = out[1] = SSChirp(odd, second - whole);
        return true;
    }
    if (signal == SSClick) {
        double t = fmod(pos, l->ring->rate) / l->ring->rate;  // once a second
        if (pos >= 0 && t < 0.008)
            out[0] = out[1] = (float)(0.7 * sin(2 * M_PI * 2000 * t) * exp(-t * 600));
        return true;
    }
    if (pos < HALF_TAPS) return true;  // before the start of capture
    double base = floor(pos);
    uint64_t i = (uint64_t)base;
    if (i + HALF_TAPS >= written) return false;
    if (i + RING_FRAMES - 8192 < written) return true;  // long overwritten
    double ph = (pos - base) * PHASES;
    int p0 = (int)ph;
    float f = (float)(ph - p0), L = 0, R = 0;
    const float *k0 = l->kernel[p0], *k1 = l->kernel[p0 + 1], *d = l->ring->data;
    uint64_t first = i - (HALF_TAPS - 1);
    for (int t = 0; t < TAPS; t++) {
        float k = k0[t] + f * (k1[t] - k0[t]);
        size_t s = ((first + t) & RING_MASK) * 2;
        L += k * d[s];
        R += k * d[s + 1];
    }
    out[0] = L;
    out[1] = R;
    return true;
}

static void jump(SSLane *l, double to) {
    l->oldPos = l->pos;
    l->pos = to;
    l->fadeLeft = l->fadeLength;
}

void SSLaneRender(SSLane *l, float *outL, float *outR, int stride, uint32_t n, double host) {
    const double rate = l->ring->rate;
    const int signal = atomic_load(&l->pSignal);
    const int mode = outR ? atomic_load(&l->pMode) : SSMono;
    const float targetGain = atomic_load(&l->pGain);
    const double wantDelay = atomic_load(&l->pDelay);
    float bass = atomic_load(&l->pBass), treble = atomic_load(&l->pTreble);
    if (bass != l->bass) setShelf(&l->low, false, 120, l->outRate, l->bass = bass);
    if (treble != l->treble) setShelf(&l->high, true, 4000, l->outRate, l->treble = treble);

    readAnchor(l->ring, &l->anchorFrame, &l->anchorHost);  // on failure keep the previous one
    uint64_t written = atomic_load_explicit(&l->ring->written, memory_order_acquire);

    if (!l->started) {
        l->started = true;
        l->delay = wantDelay;
        l->pos = l->anchorFrame + (host - l->anchorHost - wantDelay) * rate;
    }
    // A moved slider shifts by exactly that amount, crossfaded so it does not click.
    if (l->fadeLeft == 0 && fabs(wantDelay - l->delay) > 1e-6) {
        jump(l, l->pos - (wantDelay - l->delay) * rate);
        l->delay = wantDelay;
    }
    // Follow the clock by resampling very slightly, or by jumping if far off. Bluetooth clock
    // readings wobble by milliseconds, and chasing that would roughen high notes, so the
    // correction learns the speaker's true speed: quickly at first, then ever more calmly.
    double dt = n / l->outRate;
    double target = l->anchorFrame + (host - l->anchorHost - l->delay) * rate;
    double err = (target - l->pos) / rate;  // seconds
    double pull = fmax(0.04, fmin(0.8, 4 / (l->played + 0.01)));
    double smooth = fmin(1, dt * pull / 0.1);  // two stages, so single readings leave no trace
    l->firstStage += (err - l->firstStage) * smooth;
    l->error += (l->firstStage - l->error) * smooth;
    l->wobble += (err * err - l->wobble) * fmin(1, dt / 5);
    double tolerance = l->played < 3 ? 0.001 : 0.004;
    if (l->fadeLeft == 0 && (fabs(err) > 0.1 || fabs(l->error) > tolerance)) {
        jump(l, target);
        l->error = l->firstStage = 0;
        if (l->played >= 3) {
            atomic_fetch_add(&l->jumps, 1);
            l->played = 1;  // the clock has shifted; learn it again
        }
    }
    l->played += dt;
    if (l->played > 1) l->speed += l->error * pull * pull / 4 * dt;
    l->speed = fmax(-0.0005, fmin(0.0005, l->speed));
    double trim = fmax(-0.001, fmin(0.001, l->speed + l->error * pull));
    atomic_store_explicit(&l->wobbleOut, (float)sqrt(l->wobble), memory_order_relaxed);
    double step = rate / l->outRate * (1 + trim);

    const float gainStep = 1 - expf(-1 / (0.02f * (float)l->outRate));
    const float release = 1 - expf(-1 / (0.1f * (float)l->outRate));
    bool missed = false;
    float peak = 0;
    for (uint32_t i = 0; i < n; i++) {
        float s[2];
        missed |= !fetch(l, written, l->pos, signal, s);
        if (l->fadeLeft > 0) {
            float o[2], g = (float)l->fadeLeft / l->fadeLength;
            fetch(l, written, l->oldPos, signal, o);
            s[0] += g * (o[0] - s[0]);
            s[1] += g * (o[1] - s[1]);
            l->oldPos += step;
            l->fadeLeft--;
        }
        l->pos += step;

        if (mode == SSMono) s[0] = s[1] = 0.5f * (s[0] + s[1]);
        else if (mode == SSLeft) s[1] = s[0];
        else if (mode == SSRight) s[0] = s[1];

        l->gain += (targetGain - l->gain) * gainStep;
        for (int c = 0; c < 2; c++)
            s[c] = runBiquad(&l->high, c, runBiquad(&l->low, c, s[c])) * l->gain;

        // Peak limiter, so boosted EQ cannot clip.
        float m = fmaxf(fabsf(s[0]), fabsf(s[1]));
        l->limiter += (1 - l->limiter) * release;
        if (m * l->limiter > 0.98f) l->limiter = 0.98f / m;
        s[0] *= l->limiter;
        s[1] *= l->limiter;
        peak = fmaxf(peak, m * l->limiter);

        outL[(size_t)i * stride] = s[0];
        if (outR) outR[(size_t)i * stride] = s[1];
    }
    raisePeak(&l->peak, peak);
    // Only a real dropout if capture is running; it stops when nothing is playing.
    if (missed && host - l->anchorHost < 0.25) atomic_fetch_add(&l->underruns, 1);
}

// MARK: - IOProcs

// The first two channels of a buffer list, interleaved or not.
static bool stereoPair(const AudioBufferList *abl, float **L, float **R, int *stride, uint32_t *n) {
    if (!abl || abl->mNumberBuffers == 0) return false;
    const AudioBuffer *b = &abl->mBuffers[0];
    if (!b->mData || b->mNumberChannels == 0) return false;
    *L = b->mData;
    *stride = (int)b->mNumberChannels;
    *n = b->mDataByteSize / (uint32_t)(sizeof(float) * b->mNumberChannels);
    if (b->mNumberChannels >= 2) *R = *L + 1;
    else if (abl->mNumberBuffers > 1 && abl->mBuffers[1].mNumberChannels == 1)
        *R = abl->mBuffers[1].mData;
    else *R = NULL;
    return true;
}

static double stamp(const AudioTimeStamp *t, const AudioTimeStamp *now) {
    return SSHostSeconds(t && (t->mFlags & kAudioTimeStampHostTimeValid) ? t->mHostTime
                                                                        : now->mHostTime);
}

OSStatus SSCaptureProc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                       const AudioTimeStamp *inTime, AudioBufferList *out,
                       const AudioTimeStamp *outTime, void *ring) {
    float *L, *R;
    int stride;
    uint32_t n;
    if (stereoPair(in, &L, &R, &stride, &n))
        SSRingWrite(ring, L, R ? R : L, stride, n, stamp(inTime, now));
    return noErr;
}

struct SSRecorder {
    double rate, firstHost;
    float *data;
    uint32_t capacity;
    _Atomic uint32_t count;
};

SSRecorder *SSRecorderCreate(double rate, double seconds) {
    SSRecorder *r = calloc(1, sizeof *r);
    r->rate = rate;
    r->capacity = (uint32_t)(rate * seconds);
    r->data = calloc(r->capacity, sizeof(float));
    return r;
}

void SSRecorderDestroy(SSRecorder *r) {
    if (!r) return;
    free(r->data);
    free(r);
}

const float *SSRecorderSamples(SSRecorder *r, uint32_t *count, double *firstHost) {
    *count = atomic_load_explicit(&r->count, memory_order_acquire);
    *firstHost = r->firstHost;
    return r->data;
}

OSStatus SSRecordProc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                      const AudioTimeStamp *inTime, AudioBufferList *out,
                      const AudioTimeStamp *outTime, void *client) {
    SSRecorder *r = client;
    float *L, *R;
    int stride;
    uint32_t n;
    if (!stereoPair(in, &L, &R, &stride, &n)) return noErr;
    double host = stamp(inTime, now);
    uint32_t at = atomic_load_explicit(&r->count, memory_order_relaxed);
    if (at == 0) r->firstHost = host;
    // Leave a silent gap if the system skipped a buffer, so later sound keeps its time.
    double expected = (host - r->firstHost) * r->rate;
    if (expected > at + 0.002 * r->rate) at = expected < r->capacity ? (uint32_t)expected : r->capacity;
    for (uint32_t i = 0; i < n && at < r->capacity; i++) r->data[at++] = L[(size_t)i * stride];
    atomic_store_explicit(&r->count, at, memory_order_release);
    return noErr;
}

OSStatus SSOutputProc(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in,
                      const AudioTimeStamp *inTime, AudioBufferList *out,
                      const AudioTimeStamp *outTime, void *lane) {
    float *L, *R;
    int stride;
    uint32_t n;
    for (uint32_t i = 0; out && i < out->mNumberBuffers; i++)
        if (out->mBuffers[i].mData) memset(out->mBuffers[i].mData, 0, out->mBuffers[i].mDataByteSize);
    if (stereoPair(out, &L, &R, &stride, &n))
        SSLaneRender(lane, L, R, stride, n, stamp(outTime, now));
    return noErr;
}

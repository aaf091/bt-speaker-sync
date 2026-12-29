// Real-time audio path: one capture ring, read by one "lane" per speaker.
//
// Every captured frame is stamped with the host clock. Each lane works out which
// captured frame should be leaving its speaker at a given host time, and resamples
// slightly to stay there. Both lanes follow the same clock, so they cannot drift apart.
#pragma once
#pragma clang diagnostic ignored "-Wnullability-completeness"
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct SSRing SSRing;
typedef struct SSLane SSLane;

typedef enum { SSStereo = 0, SSMono = 1, SSLeft = 2, SSRight = 3 } SSChannelMode;

/// What a lane plays. The chirps are for measuring: rising ones start on even seconds of
/// captured time, falling ones on odd seconds.
typedef enum { SSProgram = 0, SSClick = 1, SSChirpUp = 2, SSChirpDown = 3 } SSSignal;
#define SS_CHIRP_SECONDS 0.1

typedef struct {
    double delay;    // seconds: shared buffer + latency compensation + user's delay
    float gain;      // linear
    float bassDB;    // low shelf, 120 Hz
    float trebleDB;  // high shelf, 4 kHz
    int mode;        // SSChannelMode
    int signal;      // SSSignal
} SSParams;

double SSHostSeconds(uint64_t hostTime);
/// The chirp `t` seconds after it starts.
float SSChirp(bool falling, double t);

SSRing *SSRingCreate(double sampleRate, double startHostSeconds);
void SSRingDestroy(SSRing *);
/// Loudest captured sample since the last call.
float SSRingTakePeak(SSRing *);
uint64_t SSRingFramesWritten(SSRing *);
/// Host time at which captured frame 0 happened, extrapolated from the latest capture.
double SSRingStartHost(SSRing *);
void SSRingWrite(SSRing *, const float *left, const float *right, int stride,
                 uint32_t frames, double hostSeconds);

SSLane *SSLaneCreate(SSRing *, double outputRate, SSParams);
void SSLaneDestroy(SSLane *);
void SSLaneSetParams(SSLane *, SSParams);
float SSLaneTakePeak(SSLane *);
uint32_t SSLaneUnderruns(SSLane *);
/// Times the lane had to skip to stay in step, not counting start-up.
uint32_t SSLaneJumps(SSLane *);
/// Typical wobble of the speaker's clock readings, in seconds.
float SSLaneWobble(SSLane *);
/// `right` may be NULL for a one-channel output; the lane then mixes to mono.
void SSLaneRender(SSLane *, float *left, float *right, int stride,
                  uint32_t frames, double hostSeconds);

/// Records the first channel of an input device into memory.
typedef struct SSRecorder SSRecorder;
SSRecorder *SSRecorderCreate(double sampleRate, double seconds);
void SSRecorderDestroy(SSRecorder *);
const float *SSRecorderSamples(SSRecorder *, uint32_t *count, double *firstHostSeconds);

#pragma clang assume_nonnull begin
/// IOProcs. Client data is the SSRing / SSLane / SSRecorder.
OSStatus SSRecordProc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *,
                      const AudioTimeStamp *, AudioBufferList *, const AudioTimeStamp *, void *_Nullable);
OSStatus SSCaptureProc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *,
                       const AudioTimeStamp *, AudioBufferList *, const AudioTimeStamp *, void *_Nullable);
OSStatus SSOutputProc(AudioObjectID, const AudioTimeStamp *, const AudioBufferList *,
                      const AudioTimeStamp *, AudioBufferList *, const AudioTimeStamp *, void *_Nullable);
#pragma clang assume_nonnull end

// Apple's time-pitch unit (AUNewTimePitch) with Varispeed beside it, for the render thread. fed one of two ways:
// - pull: the unit asks a source for about rate × the frames it returns, so a rate over 1 drains Spotify's
//   mixer faster. this is how speed works.
// - in place: a finished buffer goes through a FIFO at rate 1. pitch only.
// the stretch delays the sound by 4096 frames (93 ms at 44.1 kHz). Render and Process never allocate, lock or
// log; the rest is for other threads.
#import <AudioToolbox/AudioToolbox.h>
#import <stdbool.h>

enum { kAuralisTimePitchMaxChannels = 2, kAuralisTimePitchMaxFrames = 4096 };

typedef struct AuralisTimePitch AuralisTimePitch;

// fills `data` (one buffer per channel) with the next `frames` frames of input.
typedef OSStatus (*AuralisTimePitchSource)(void *context, UInt32 frames, AudioBufferList *data);

// float, non-interleaved, 1 or 2 channels. pull mode with a source, in place without. NULL on failure.
AuralisTimePitch *AuralisTimePitchCreate(double sampleRate, UInt32 channels, AuralisTimePitchSource source, void *context);
// disposes the AudioUnits and frees buffers; only call after no render thread can access `unit`.
void AuralisTimePitchDestroy(AuralisTimePitch *unit);
double AuralisTimePitchSampleRate(const AuralisTimePitch *unit);
UInt32 AuralisTimePitchChannels(const AuralisTimePitch *unit);
// whether pitch can follow speed: pull mode, with Varispeed made.
bool AuralisTimePitchCanResample(const AuralisTimePitch *unit);

// any thread, from the next buffer. rate 1 is normal speed.
void AuralisTimePitchSetRate(AuralisTimePitch *unit, float rate);
void AuralisTimePitchSetSemitones(AuralisTimePitch *unit, float semitones);
// pull mode: speed by resampling (Varispeed), so pitch rises with speed like a record. Varispeed plays 1x too
// while following, and the semitones only apply at 1x.
void AuralisTimePitchSetFollows(AuralisTimePitch *unit, bool follows);

// which unit renders only changes in AuralisTimePitchReset, never mid-sound: true when the settings want the
// other, and the caller stops rendering, resets and starts again.
bool AuralisTimePitchSwitchPending(const AuralisTimePitch *unit);
// drops the sound held and picks the unit to render. only while nothing renders.
void AuralisTimePitchReset(AuralisTimePitch *unit);

// pull mode: `frames` frames of output into `data`.
OSStatus AuralisTimePitchRender(AuralisTimePitch *unit, UInt32 frames, AudioBufferList *data);
// in place mode: pitch-shifts each channel's `frames` samples; false, leaving them, when it can't.
bool AuralisTimePitchProcess(AuralisTimePitch *unit, float *const *channels, UInt32 frames);

// for the log: FIFO pulls it couldn't fully answer, failed renders, the most input asked for at once, and the
// seconds of input used.
typedef struct {
    UInt32 underruns, failures, largestPull;
    double consumed;
} AuralisTimePitchStats;
AuralisTimePitchStats AuralisTimePitchReadStats(AuralisTimePitch *unit);

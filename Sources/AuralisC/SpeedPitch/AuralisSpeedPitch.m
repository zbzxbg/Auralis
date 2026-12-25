// The calls Swift makes (include/AuralisSpeedPitch.h). SpeedPitchEngine.m changes the sound and
// SpeedPitchClock.x keeps Spotify's progress bar in step with it.
//
// Adapted from the upstream file of the same name: the log goes to a sink the Swift side passes
// in, and to NSLog until it does. The engine only logs off the render thread, so this is never
// called from a realtime callback.
#import "AuralisSpeedPitch.h"
#import "SpeedPitchPrivate.h"
#include <math.h>

static BOOL sg_reachable, sg_clockHooked;
static BOOL sg_verbose;
static void (^sg_logSink)(NSString *message);

static void writeLine(NSString *message) {
    void (^sink)(NSString *) = sg_logSink;
    if (sink != nil) {
        sink(message);
        return;
    }
    NSLog(@"[Auralis][SpeedPitch] %@", message);
}

void AuralisSpeedPitchSetVerboseLogging(BOOL verbose) {
    sg_verbose = verbose;
}

void AuralisSpeedPitchLog(NSString *format, ...) {
    if (!sg_verbose) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    writeLine(message);
}

BOOL AuralisSpeedPitchInstall(BOOL pitchFollowsSpeed, void (^log)(NSString *message)) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sg_logSink = [log copy];
        BOOL canSpeed = NO;
        sg_reachable = SpeedPitchEngineInstall(pitchFollowsSpeed, &canSpeed);
        sg_clockHooked = SpeedPitchClockInstall();
        SPLog(@"installed: output %@, speed %@", sg_reachable ? @"reached" : @"not reached",
              canSpeed && sg_clockHooked ? @"possible once Spotify connects its output" : @"off");
    });
    return sg_reachable;
}

BOOL AuralisSpeedPitchSpeedAvailable(void) {
    return sg_clockHooked && SpeedPitchEngineTapped();
}

BOOL AuralisSpeedPitchPitchAvailable(void) {
    return sg_reachable || SpeedPitchEngineTapped();
}

double AuralisSpeedPitchSpeed(void) {
    return SpeedPitchEngineSpeed();
}

void AuralisSpeedPitchSetSpeed(double speed) {
    if (!isfinite(speed)) speed = 1.0;
    float next = (float)fmax(0.25, fmin(speed, 4));
    // A speed set while the engine has lost Spotify's output waits for it to come back; 1x can
    // always be put back.
    if (!AuralisSpeedPitchSpeedAvailable() && next != 1) return;
    SpeedPitchClockSpeedWillChange(SpeedPitchEngineSpeed(), next);
    SpeedPitchEngineSetSpeed(next);
}

float AuralisSpeedPitchSemitones(void) {
    return SpeedPitchEngineSemitones();
}

void AuralisSpeedPitchSetSemitones(float semitones) {
    if (!AuralisSpeedPitchPitchAvailable()) return;
    if (!isfinite(semitones)) semitones = 0.0f;
    SpeedPitchEngineSetSemitones(fmaxf(-24, fminf(semitones, 24)));
}

BOOL AuralisSpeedPitchPitchFollowsSpeed(void) {
    return SpeedPitchEngineFollows();
}

void AuralisSpeedPitchSetPitchFollowsSpeed(BOOL follows) {
    SpeedPitchEngineSetFollows(follows);
}

double AuralisSpeedPitchSecondsSinceAudioRendered(void) {
    return SpeedPitchEngineSecondsSincePlayed();
}

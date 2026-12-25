// speed and pitch done to Spotify's sound (SpeedPitch/README.md).
// main thread only, except the log sink.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// hooks Spotify's audio output and player. call once at launch, before Spotify sets up its audio: a connection
// it made earlier is only taken over when it makes one again. `log` gets the engine's lines, on any thread but
// the render thread. NO when Spotify's output could not be reached at all.
BOOL AuralisSpeedPitchInstall(BOOL pitchFollowsSpeed, void (^log)(NSString *message));

// The audio graph, the mixer limit and the per-second stats are diagnostics, not events: they are
// written only while the debug page's detailed logging switch is on. Off by default.
void AuralisSpeedPitchSetVerboseLogging(BOOL verbose);

// speed needs Spotify's mixer fed through the engine, which happens once Spotify connects its output.
BOOL AuralisSpeedPitchSpeedAvailable(void);
BOOL AuralisSpeedPitchPitchAvailable(void);

// 1 is normal (0.25...4). while speed is unavailable only 1 is taken, and a speed set before waits for it.
double AuralisSpeedPitchSpeed(void);
void AuralisSpeedPitchSetSpeed(double speed);

// semitones up or down (-24...24). while pitch follows a speed other than 1, the speed sets the pitch instead.
float AuralisSpeedPitchSemitones(void);
void AuralisSpeedPitchSetSemitones(float semitones);

// speed by resampling (faster and higher, like a record) instead of the time stretch.
BOOL AuralisSpeedPitchPitchFollowsSpeed(void);
void AuralisSpeedPitchSetPitchFollowsSpeed(BOOL follows);

// seconds elapsed since local RemoteIO last rendered audio (INFINITY when never rendered).
// thread-safe read-only probe used to distinguish local AirPlay rendering from remote Spotify Connect.
double AuralisSpeedPitchSecondsSinceAudioRendered(void);

NS_ASSUME_NONNULL_END

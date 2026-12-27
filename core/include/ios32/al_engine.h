// OpenAL, on AVAudioEngine.
//
// OpenAL has been deprecated since iOS 9. The framework is still shipped and
// still works -- see al_bridge.mm, which forwards to it -- so this is not a
// repair of something broken, the way Ios32WebView is. It is the same API
// answered by something that is not on its way out, offered beside the
// framework rather than instead of it, and chosen in Settings.
//
// What it is held to is the framework's answers as a guest gets them through
// al_bridge.mm, measured call by call -- macOS's on a Mac and iOS's on iOS,
// which answer otherwise in a sixth of the calls asked (al_engine.mm, Rules;
// docs/audio.md, "What the engine answers on iOS"): m32run --aldiff asks both
// the same calls and prints the two answers side by side, and
// tests/checks/audio.py holds every difference to a written list on a Mac,
// and the engine's answers by iOS's rules to iOS's framework's, recorded in
// the iOS simulator (tests/data/aldiff-ios-27.2.txt) -- and, where an iPhone
// 5 on iOS 9.0.2 was asked the same, to its answers, which are right where the
// two differ (docs/audio.md, "What an iPhone 5 answered"). A guest that
// checks alGetError after every call -- many of this era do, and assert on
// anything at all -- stops on any error the framework would not have raised,
// and goes wrong on any it would have raised and this did not. So the errors
// are the framework's too, its quirks included, where they have been
// measured.
//
// What the system does to audio under a guest -- an interruption, a change of
// route or format, the media services reset, the app going to the background
// -- it survives: every source goes on from where it stood once the engine can
// run again (see "The system's side" below and docs/audio.md).
//
// What a source is heard as is the framework's too -- macOS's on a Mac,
// measured through its output capturer against a tap on this engine's output
// (m32run --alsound); iOS's on iOS, measured in the iOS simulator by what the
// framework tells its mixer, that mixer rendered offline, and not yet on a
// device (docs/audio.md): a mono source panned by equal power from its azimuth,
// quieter for distance by the context's model and for its cone, a stereo one
// not placed at all, and its pitch and Doppler shift one rate.
//
// How it is heard: every playing source is a voice of one mixer of the
// engine's own (rust/crates/ios32-almix), read and mixed into the output inside
// each render cycle by one AVAudioSourceNode connected straight to the output,
// as Apple's OpenAL mixes its sources -- so a play is heard from the next
// render, as the framework's is. See al_engine.mm and docs/audio.md.
//
// What this does not do yet is listed in docs/audio.md: delivering source
// notifications, more than one device.
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace ios32::alengine {

// ALC. Devices and contexts are opaque to the guest either way -- al_bridge
// hands out tokens for them -- so these return this implementation's own
// objects and nothing outside compares them with the framework's. A context
// keeps the attribute list it was made with, for alcGetIntegerv to read back,
// and the current context is not destroyed: it stays, current, as on the
// framework (see the definitions).
void* OpenDevice(const char* name);
bool CloseDevice(void* device);
void* CreateContext(void* device, const int* attrs);
void DestroyContext(void* context);
bool MakeContextCurrent(void* context);
void* GetCurrentContext();
void* GetContextsDevice(void* context);
// Both leave what is heard as it is, as on the framework, which renders a
// suspended context as any other (measured: a source plays on, one played
// while suspended plays and ends, a stream drains). Process also starts the
// engine again if the system stopped it and has let it go since.
void ProcessContext(void* context);
void SuspendContext(void* context);
// ALC's error, which is the device's and is not AL's: each has a slot of its
// own, and reading one leaves the other.
int GetContextError(void* device);
// alcGetIntegerv, as the framework answers it: the version, and the current
// context's attribute list; everything else is left as it was. See the
// definition.
void GetContextIntegers(void* device, int param, int size, int* values);

// The extensions and enum values, tables taken from the frameworks and kept
// here, one for each law -- macOS's, and iOS's, which has no AL_EXT_float32,
// no ALC_EXT_ASA_DISTORTION or ALC_EXT_ASA_ROGER_BEEP and
// ALC_EXT_OUTPUT_CAPTURER, and knows fewer names (see SetIOSLawForTesting).
// These need no device, no context and no AVFAudio: the libc bridge's
// alGetString and alcGetString answer their lists from them on either backend,
// so that the string a guest reads and the question it asks agree.
const char* ExtensionNames();         // AL_EXTENSIONS
const char* ContextExtensionNames();  // ALC_EXTENSIONS
// alGetString's string for `param` -- the vendor, the version, the renderer,
// AL_EXTENSIONS and the error names -- or null for an enum there is none for:
// the libc bridge answers alGetString from it on either backend, and the AL
// bridge answers an enum there is no string for, AL_INVALID_ENUM.
const char* StringOf(int param);
// A name is present if it is anywhere in the list, in any case -- which is how
// the framework answers, the empty name included.
bool IsExtensionPresent(const char* name);
bool ContextIsExtensionPresent(void* device, const char* name);
// The value of an AL or ALC name, or -1 for a name the framework does not know;
// one table for both calls, as the framework has it.
int GetEnumValue(const char* name);

// AL: buffers.
void GenBuffers(int n, unsigned* names);
void DeleteBuffers(int n, const unsigned* names);
void BufferData(unsigned buffer, int format, const void* data, int size,
                int frequency);
bool IsBuffer(unsigned buffer);
// AL_FREQUENCY, AL_BITS, AL_CHANNELS and AL_SIZE, as the guest gave them.
void GetBufferi(unsigned buffer, int param, int* value);
// Only AL_FREQUENCY as a float, and nothing by the float vector: the
// framework's answers.
void GetBufferf(unsigned buffer, int param, float* value);
void GetBufferfv(unsigned buffer, int param, float* values);
// OpenAL 1.1 has no property a buffer can be given and none of three numbers:
// every one of these is an error.
void BufferSet(unsigned buffer, int param);
void GetBuffer3(unsigned buffer, int param);

// AL: sources.
void GenSources(int n, unsigned* names);
void DeleteSources(int n, const unsigned* names);
bool IsSource(unsigned source);
void SourcePlay(unsigned source);
void SourceStop(unsigned source);
void SourcePause(unsigned source);
void SourceRewind(unsigned source);
void Sourcef(unsigned source, int param, float value);
void Source3f(unsigned source, int param, float x, float y, float z);
void Sourcefv(unsigned source, int param, const float* values);
void Sourcei(unsigned source, int param, int value);
void Source3i(unsigned source, int param, int x, int y, int z);
void Sourceiv(unsigned source, int param, const int* values);
void GetSourcef(unsigned source, int param, float* value);
void GetSource3f(unsigned source, int param, float* x, float* y, float* z);
void GetSourcefv(unsigned source, int param, float* values);
void GetSourcei(unsigned source, int param, int* value);
void GetSource3i(unsigned source, int param, int* x, int* y, int* z);
void GetSourceiv(unsigned source, int param, int* values);
// The queue. A static buffer is a queue of one as far as these go: see the
// definitions.
void SourceQueueBuffers(unsigned source, int n, const unsigned* buffers);
void SourceUnqueueBuffers(unsigned source, int n, unsigned* buffers);

// ALC_EXT_ASA: Apple's reverb, occlusion, obstruction, roger beep and
// distortion, each a word or a byte set and read for the current context's
// listener or for a source, each call answering an AL error code as the
// framework's do. Kept and read back; none of it is heard. `data` and `size`
// are never null here: al_bridge.mm answers those itself (the framework faults
// on some of them).
int ASASet(bool source, unsigned property, unsigned sid, const void* data, unsigned size);
int ASAGet(bool source, unsigned property, unsigned sid, void* data, unsigned* size);
// AL_EXT_SOURCE_NOTIFICATIONS: a registration of `who` -- the guest's
// procedure and data, or 0 for no procedure -- for a source and an event,
// recorded and answered as the framework answers it. Nothing is delivered
// yet: see docs/audio.md.
int SourceAddNotification(unsigned source, unsigned id, uint64_t who);
void SourceRemoveNotification(unsigned source, unsigned id, uint64_t who);

// AL: the listener, the current context's.
void Listenerf(int param, float value);
void Listener3f(int param, float x, float y, float z);
void Listenerfv(int param, const float* values);
void Listeneri(int param, int value);
void Listener3i(int param, int x, int y, int z);
void Listeneriv(int param, const int* values);
void GetListenerf(int param, float* value);
void GetListener3f(int param, float* x, float* y, float* z);
void GetListenerfv(int param, float* values);
void GetListeneri(int param, int* value);
void GetListener3i(int param, int* x, int* y, int* z);
void GetListeneriv(int param, int* values);

// AL: the global state, kept and read back -- each context's own, as its
// listener and its sources are, and heard in that context's sources (the
// Doppler velocity, OpenAL 1.0's, is kept and changes nothing, as on the
// framework).
void DistanceModel(int model);
void DopplerFactor(float value);
void DopplerVelocity(float value);
void SpeedOfSound(float value);
// AL_DISTANCE_MODEL, AL_DOPPLER_FACTOR, AL_DOPPLER_VELOCITY or
// AL_SPEED_OF_SOUND; anything else is AL_INVALID_ENUM and zero.
double GetGlobal(int param);

// AL's error: one for the process, as the framework keeps it -- an error
// raised in one context is the next alGetError's in another.
int GetError();

// Where a source was last heard from, -1 hard left to 1 hard right (the
// equal-power pan's place, before it is told to the node as a balance), or NaN
// for a name that is no source: for m32run --aldiff, which prints it, since
// the framework has no such question to compare it with. Raises nothing.
float SourcePan(unsigned source);
// For m32run --alsound, which compares what each backend makes heard: a tap on
// the mixer's output -- after the listener's gain, as the framework's output
// capturer hears it -- started and stopped; what it has heard since the last
// take, interleaved left and right, with the mixer's rate and the mixer's frame
// count at the first frame (-1 if nothing came); and the mixer's frame count at
// the end of its last render -- so the first frame of the next render is that
// frame.
void TapStart();
void TapStop();
size_t TapTake(std::vector<float>* lr, double* rate, int64_t* first);
int64_t MixerTimeNow();
// Which framework's law the engine follows -- iOS's (1) or macOS's (0) in
// place of the platform's own (-1 for it again; Reset() puts it back): what a
// source is heard as, every answer that differs between the two (al_engine.mm,
// Rules) and the extension and enum tables. m32run --alsound holds the iOS law
// of what is heard on a Mac to the spatial mixer configured as iOS's OpenAL
// configures it and rendered offline; m32run --aldiff, and the app's run of
// the same script, choose it on every engine run with IOS32_ALDIFF_LAW=ios or
// =macos, and tests/checks/audio.py holds the iOS answers on a Mac. And what a
// source would be heard as now, by the law in force: each side's gain, the
// listener's included, and its rate (NaN for a name that is no source).
// Nothing but the probes calls them; the app's launcher never does.
void SetIOSLawForTesting(int ios);
void HeardForTesting(unsigned source, float* left, float* right, float* rate);
// How many voices are playing, as the mixer last said -- at its last render,
// or at a pump when nothing renders: for m32run --aldiff, which holds a pool of
// idle sources to costing nothing, and a source's voice to being rendered only
// while it plays.
int VoicesRendering();
// What the API side holds for the mixer's render side -- the queues its voices
// read, and what waits to be freed until the render side cannot reach it --
// after giving back what it can: for m32run --aldiff and --alinterrupt, which
// hold a long stream, six thousand seeks and a run of interruptions to keeping
// a handful.
size_t HandoverHeld();
// For m32run --almix: the engine made, the next time one is, in AVAudioEngine's
// offline manual rendering mode at `rate`, rendering up to `frames` a call --
// false if an engine is already made -- and `frames` of it rendered through the
// engine into `left` and `right` (false, with nothing written, if there is no
// such engine running or `frames` is past what it renders a call). The host
// path rendered silently and read sample for sample; nothing but the probe
// calls them, and Reset() ends the mode with the device.
bool SetManualRenderingForTesting(double rate, unsigned frames);
bool RenderForTesting(unsigned frames, float* left, float* right);

// ---- The system's side
//
// What the system does to audio under the guest. An interruption -- a call,
// Siri, an alarm, another app taking the session -- and a change of route or
// format -- headphones, Bluetooth, an AirPlay rate -- stop the engine. The
// media services reset leaves the engine's objects dead, and the background
// (the launcher keeps no audio there: no UIBackgroundModes; a standalone app
// that declares it goes on, see heardInTheBackground) is where the
// system stops it anyway. The mixer is not the engine's: when the engine stops
// rendering, every source simply stands where the mixer last had it --
// AL_PLAYING, its offset and its AL_BUFFERS_PROCESSED held -- and goes on from
// there once the engine runs again: at an interruption's end that says to
// resume, when the guest takes its session back, after the change, on a new
// engine, back from the background; and a source the guest paused or stopped
// stays so. What may start the engine, and when, is in al_engine.mm ("who may
// start the engine") and docs/audio.md.
//
// Each notification is observed in al_engine.mm and answered on the engine's
// own serial queue, never on the thread that delivered it (the change of
// configuration comes on an internal queue of AVFAudio's, which must not be
// held), with the moment it was told, past which no source's clock is carried.
// These are those answers, queued the same way, for m32run, which has no audio
// session to be told by. Whether an end says to resume the observer reads from
// the notice; whether another app's audio would be stopped by a start is read
// on the engine's queue, outside the lock.
enum class SystemEvent {
    kInterruptionBegan,
    // AVAudioSessionInterruptionOptionShouldResume set: started again at once.
    kInterruptionEndedResume,
    // Not set: the session awaits the guest's taking of it, or the app's next
    // return.
    kInterruptionEnded,
    kConfigurationChanged,
    // The same, with the mixer connected again to the hardware's format before
    // the engine starts: what a change the restart alone did not survive gets.
    kConfigurationChangedNewFormat,
    kMediaServicesReset,
    kEnteredBackground,
    // UIApplicationWillEnterForegroundNotification: back from the background,
    // any interruption over.
    kEnteringForeground,
    // UIApplicationDidBecomeActiveNotification: any interruption over -- or,
    // the second, over another app's audio a start would stop, which starts
    // nothing. The observer queues the first; whether it is the second is
    // read on the engine's queue (see otherAudioWouldStop).
    kBecameActive,
    kBecameActiveOverOtherAudio,
};
void Notify(SystemEvent event);
// Waits until the queue has answered everything given it so far. Never with
// an OpenAL call in progress on the same thread.
void SystemEventsDrain();
// The guest took its session back -- AudioSessionSetActive(true),
// AudioSessionSetActiveWithFlags, -[AVAudioSession setActive:YES ...] -- and
// it was taken: the engine is started and the sources go on, at once.
void SessionActivated();
// What the system does to the engine and nothing more: -stop (which flushes
// the nodes) or -pause, and AVAudioEngineConfigurationChangeNotification
// posted for it. For m32run --alinterrupt.
void StopEngineAsTheSystemWould(bool flush);
void PostConfigurationChange();
bool EngineRunning();
// Also for m32run --alinterrupt: every start refused while `on` is set, as
// the system refuses one during a call; how many starts have been tried, and
// how many of them on a guest's thread rather than the engine's queue; the
// hold after a refused start or an unannounced stop, longer than its half
// second (0 for that again), so that a check of what happens within it does
// not race it; how many of the system's answers there have been, and how many
// ran anywhere but the engine's queue; a function called just after revive
// starts the engine again (the probe stops the engine there, as a second
// change of configuration would), or null; and the queue kept busy for `ms`,
// as an answer waits behind a guest's call that holds the lock.
void RefuseStartsForTesting(bool on);
void StartsTried(uint64_t* all, uint64_t* by_guests);
void SetStartHoldForTesting(double seconds);
void SystemAnswers(uint64_t* answered, uint64_t* elsewhere);
void OnHandedBackForTesting(void (*hook)());
void DelaySystemQueueForTesting(int ms);

// One line for the log at teardown, in the shape the other subsystems use.
// Says enough to tell "it ran" from "it was asked for and did nothing".
void Report();

// Everything this backend is holding, let go with the session that asked for
// it. The launcher runs one guest after another in one process, and a player
// node left attached to a live engine is a sound the next guest did not make;
// the counters go with it so the line above describes one session rather than
// all of them. Same reasoning as -[Ios32WebView ios32Retire].
void Reset();

}  // namespace ios32::alengine

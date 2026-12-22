// OpenAL entry points.
//
// The AL layer is the easy half: buffer and source names are ALuint, and every
// parameter is a 32-bit int, float or enum, so those forward directly and the
// out-parameters are written straight into guest memory.
//
// The ALC layer is the reason this file exists. alcOpenDevice and
// alcCreateContext return host pointers, which do not fit in a guest register
// and must not be truncated -- the guest hands them back later and a truncated
// pointer would be dereferenced by the host. They are handed out as tokens
// instead, and translated back on the way in.
//
// OpenAL has been deprecated since iOS 9 but the framework is still shipped,
// which is precisely the situation this project is built around: the guest is
// from that era, so its dependencies mostly still exist.
#include <Foundation/Foundation.h>

#include <algorithm>
#include <atomic>
#include <cstdarg>
#include <cstring>
#include <mutex>
#include <set>
#include <utility>

#include "ios32/bridge_sym.h"
#include "ios32/al_bridge.h"
#include "ios32/al_engine.h"
#include "ios32/audio_mute.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <OpenAL/al.h>
#include <OpenAL/alc.h>

namespace ios32 {

namespace {

class Args {
public:
    Args(CpuState& cpu, GuestMemory& memory) : cpu_(cpu), memory_(memory) {}
    uint32_t u() {
        if (core_ < 4) return cpu_.r[core_++];
        uint32_t v = memory_.read<uint32_t>(cpu_.sp() + stack_);
        stack_ += 4;
        return v;
    }
    int32_t i() { return static_cast<int32_t>(u()); }
    float f() {
        uint32_t bits = u();
        float v;
        memcpy(&v, &bits, 4);
        return v;
    }

private:
    CpuState& cpu_;
    GuestMemory& memory_;
    uint32_t core_ = 0, stack_ = 0;
};

// A trace of what the guest asks OpenAL and what it is told, switched on with
// IOS32_ALTRACE.
//
// The point of it is the comparison. When a guest loads for ever on the audio
// engine backend and gets through on the framework, the only question worth
// asking about that is which answer differs. Both backends go through the
// wrappers below, so one probe here traces either of them and the two runs diff
// line for line.
//
// Repeats are folded, because a guest that polls AL_SOURCE_STATE once a frame
// produces three hundred identical lines that say nothing one line and a count
// do not. Nothing here calls back into AL to read a value: every number logged
// is one the call already had in hand. A probe that asks a second time changes
// the timing of the very race being looked for -- that has already happened
// once, and made the failure intermittent.
bool traceOn() {
    static const bool on = getenv("IOS32_ALTRACE") != nullptr;
    return on;
}

__attribute__((format(__NSString__, 1, 2)))
void trace(NSString* fmt, ...) {
    if (!traceOn()) return;
    va_list ap;
    va_start(ap, fmt);
    NSString* line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    static std::mutex m;
    static NSString* last = nil;
    static uint64_t run = 0;
    std::lock_guard<std::mutex> g(m);
    if (last && [last isEqualToString:line]) {
        // A heartbeat while a run is still going, so a hang is visible in the
        // log as it happens rather than only once it ends.
        if ((++run % 64) == 0)
            NSLog(@"ios32: altrace %@ (x%llu so far)", line,
                  (unsigned long long)run + 1);
        [line release];
        return;
    }
    if (last && run)
        NSLog(@"ios32: altrace   ... the line above x%llu",
              (unsigned long long)run + 1);
    NSLog(@"ios32: altrace %@", line);
    [last release];
    last = line;
    run = 0;
}

// Whether this side answers itself the calls iOS's framework was found to end
// the process on, before that framework is asked (each is below, with what
// was measured): on iOS unless IOS32_AL_IOS_GUARDS=0, which hands them to the
// framework again to be measured; on a Mac only with IOS32_AL_IOS_GUARDS=1,
// which tests/checks/audio.py runs to hold every such answer to macOS's
// framework's. Each answer is said in the log, the first few times.
bool iosGuards() {
    static const bool on = [] {
        const char* v = getenv("IOS32_AL_IOS_GUARDS");
        if (v && *v) return strcmp(v, "0") != 0;
        return TARGET_OS_IPHONE != 0;
    }();
    return on;
}

// Said from the branch that answered, the first 32 times of each kind -- or
// every time where IOS32_AL_IOS_GUARDS=1 asks for the guards on a Mac, whose
// answers tests/checks/audio.py counts.
void saidIosGuard(const char* kind) {
    static const bool every = [] {
        const char* v = getenv("IOS32_AL_IOS_GUARDS");
        return v && !strcmp(v, "1");
    }();
    static std::mutex m;
    static std::unordered_map<std::string, int> said;
    {
        std::lock_guard<std::mutex> held(m);
        if (!every && ++said[kind] > 32) return;
    }
    NSLog(@"ios32: AL ios guard: %s, answered here as macOS's framework answers it", kind);
}

// The framework's output capturer (ALC_EXT_OUTPUT_CAPTURER), for IOS32_ALPEAK.
// Declared here because its header is the iOS SDK's alone, and this file is
// built for m32run on the Mac too, whose OpenAL exports the same functions.
bool peakOn() {
    static const bool on = getenv("IOS32_ALPEAK") != nullptr;
    return on;
}
struct Capturer {
    void (*prepare)(ALCuint, ALCenum, ALCsizei) = nullptr;
    void (*start)() = nullptr;
    void (*stop)() = nullptr;
    ALint (*available)() = nullptr;
    void (*samples)(ALCvoid*, ALCsizei) = nullptr;
    bool usable() const { return prepare && start && stop && available && samples; }
};
const Capturer& capturer() {
    static const Capturer c = [] {
        Capturer k;
        k.prepare = (void (*)(ALCuint, ALCenum, ALCsizei))alcGetProcAddress(nullptr, "alcOutputCapturerPrepare");
        k.start = (void (*)())alcGetProcAddress(nullptr, "alcOutputCapturerStart");
        k.stop = (void (*)())alcGetProcAddress(nullptr, "alcOutputCapturerStop");
        k.available = (ALint (*)())alcGetProcAddress(nullptr, "alcOutputCapturerAvailableSamples");
        k.samples = (void (*)(ALCvoid*, ALCsizei))alcGetProcAddress(nullptr, "alcOutputCapturerSamples");
        return k;
    }();
    return c;
}

// Apple's extensions that the extension lists name and no import of the
// guest's does: ALC_EXT_ASA's four calls and AL_EXT_SOURCE_NOTIFICATIONS' two.
// A guest reaches them through alcGetProcAddress or alGetProcAddress, which
// hand it a trap, and the trap comes back here under the call's own name. On
// the framework they are the framework's own, found the same way the
// capturer's are; null where it has none, and then the engine's answer is
// given instead.
struct AppleExtensions {
    ALenum (*asa_set_listener)(ALuint, ALvoid*, ALuint) = nullptr;
    ALenum (*asa_get_listener)(ALuint, ALvoid*, ALuint*) = nullptr;
    ALenum (*asa_set_source)(ALuint, ALuint, ALvoid*, ALuint) = nullptr;
    ALenum (*asa_get_source)(ALuint, ALuint, ALvoid*, ALuint*) = nullptr;
    ALenum (*add_notification)(ALuint, ALuint, void (*)(ALuint, ALuint, ALvoid*), ALvoid*) = nullptr;
    void (*remove_notification)(ALuint, ALuint, void (*)(ALuint, ALuint, ALvoid*), ALvoid*) = nullptr;
};
const AppleExtensions& appleExtensions() {
    static const AppleExtensions x = [] {
        AppleExtensions k;
        k.asa_set_listener = (ALenum (*)(ALuint, ALvoid*, ALuint))alcGetProcAddress(nullptr, "alcASASetListener");
        k.asa_get_listener = (ALenum (*)(ALuint, ALvoid*, ALuint*))alcGetProcAddress(nullptr, "alcASAGetListener");
        k.asa_set_source = (ALenum (*)(ALuint, ALuint, ALvoid*, ALuint))alcGetProcAddress(nullptr, "alcASASetSource");
        k.asa_get_source = (ALenum (*)(ALuint, ALuint, ALvoid*, ALuint*))alcGetProcAddress(nullptr, "alcASAGetSource");
        k.add_notification = (ALenum (*)(ALuint, ALuint, void (*)(ALuint, ALuint, ALvoid*), ALvoid*))alcGetProcAddress(
            nullptr, "alSourceAddNotification");
        k.remove_notification = (void (*)(ALuint, ALuint, void (*)(ALuint, ALuint, ALvoid*), ALvoid*))alcGetProcAddress(
            nullptr, "alSourceRemoveNotification");
        return k;
    }();
    return x;
}

// What the framework is handed for a guest's notification procedure. The
// guest's own is code in guest memory and is not called: a notification is
// registered and answered for, and not delivered (docs/audio.md).
void notificationNotDelivered(ALuint, ALuint, ALvoid*) {}

// ALC_ASA_REVERB_PRESET, ALC_ASA_ROGER_BEEP_PRESET and
// ALC_ASA_DISTORTION_PRESET, whose data is a file the framework opens rather
// than a number: never handed over.
bool isAsaPreset(ALuint property) {
    return property == 0x72767073 || property == 0x72627073 || property == 0x64737073;
}

// A value Apple's framework takes without a word and does not survive,
// refused here on both backends so that they answer alike: a reverb room type
// that is none of the named ones (ALC_ASA_REVERB_ROOM_TYPE_*, 0 to 12).
// Measured, each in a process of its own: -1 left the framework's IO thread
// spinning in the reverb's rendering and the next alcMakeContextCurrent --
// one that teardown makes too -- waiting for it for ever, and -2 killed the
// process (SIGTRAP); 13, 14, 100 and 2147483647 were survived, and are
// refused all the same, since only a few were tried and none of them names a
// room. A reverb level of any finite value and a distortion type of any value
// tried (2147483647 and its negative, 1000, -1, 22) were survived, and go to
// the framework as they come. AL_INVALID_VALUE, which is what the framework
// answers for the values it does hold to a range. A deliberate departure;
// docs/audio.md.
bool asaValueHangs(bool source, ALuint property, uint32_t word) {
    const int32_t i = static_cast<int32_t>(word);
    return !source && property == 0x72767274 && (i < 0 || i > 12);  // ALC_ASA_REVERB_ROOM_TYPE
}

}  // namespace

// Only while the context it hears is the current one, which is the context
// the capturer's calls act on: asked with another current, or none, they
// raise an ALC error that is the guest's to read next. OgreOggSound checks
// alcGetError after destroying the context it tried the device with -- made
// no longer current first -- and on that error left the device open and
// failed to open its own.
void AlBridge::drainHeard() {
    if (!hearing_ || alcGetCurrentContext() != heard_context_) return;
    const Capturer& c = capturer();
    int16_t frames[2048 * 2];
    for (ALint n = c.available(); n > 0;) {
        const ALint k = std::min<ALint>(n, 2048);
        c.samples(frames, k);
        for (ALint i = 0; i < k * 2; ++i) heard_peak_ = std::max(heard_peak_, std::abs(int(frames[i])));
        heard_frames_ += static_cast<uint64_t>(k);
        n -= k;
    }
}

// Which implementation answers the guest, chosen once per session.
//
// OpenAL still works -- this is not Ios32WebView, which replaced something
// broken -- so the framework stays the default and the engine is offered
// beside it. What the switch is for is the deprecation: the framework has been
// on notice since iOS 9, and the way to find out whether a replacement is
// good enough is to be able to run the same app both ways on the same phone.
//
// One wrapper per entry point rather than a branch at each of the forty-odd
// call sites below, so the code answering the guest stays shaped like the API
// it implements. Every AL entry point the engine answers goes to it, the
// three-number and vector forms included -- a call that went to the framework
// while the engine answered the rest was asked of a context it had never been
// given, and a getter that went there wrote nothing into the guest's words.
// The extension and enum-value queries and alcGetIntegerv are the engine's
// too, answered from a table taken from the framework. Where the engine has no
// answer -- recording -- the wrapper gives what OpenAL gives on a device that
// cannot do it, which is a case the guest already has to handle.
static bool g_engine_backend = false;

void AlBridge::useEngineBackend(bool on) {
    g_engine_backend = on;
}

bool AlBridge::engineBackend() {
    return g_engine_backend;
}

// A sound handed over in a format no OpenAL has -- none of the four PCM
// formats the AL_FORMAT_ names give, nor the two float ones macOS's takes --
// said once a format a process for each backend, before the backend is asked.
// Both refuse it, AL_INVALID_VALUE before they look at the bytes or at whether
// a source holds the buffer, and the buffer keeps what it held: macOS's
// framework and the engine as m32run --aldiff asks them ("buffer data/format
// 0" and the steps beside it), and iOS's framework to the same calls in the
// A/B crawl of 2026-12-17, the same call each time. What comes before it is
// the guest's loader handing over a format it never set: a value left from a
// client format ExtAudioFile refused ('fmt?'), from a file AudioFile would not
// open ('wht?'), or 0 from a decoder of the guest's own. The sound is silent
// on both backends alike, so the line is not the engine's: printed by the
// engine alone, as it once was, the crawl read it as the engine failing where
// the framework had not.
static void noteFormat(const char* fn, uint32_t buffer, int format) {
    switch (static_cast<uint32_t>(format)) {
        case AL_FORMAT_MONO8:
        case AL_FORMAT_MONO16:
        case AL_FORMAT_STEREO8:
        case AL_FORMAT_STEREO16:
        case 0x10010u:  // AL_FORMAT_MONO_FLOAT32, AL_EXT_float32
        case 0x10011u:  // AL_FORMAT_STEREO_FLOAT32
            return;
        default: break;
    }
    static std::mutex lock;
    static std::set<std::pair<bool, int>> said;
    {
        std::lock_guard<std::mutex> held(lock);
        if (!said.insert({g_engine_backend, format}).second) return;
    }
    NSLog(@"ios32: %s of buffer %u in format %#x, which no OpenAL has: the %s refuses it, as the other "
          @"backend does, and the buffer keeps what it held (said once a format)",
          fn, buffer, static_cast<uint32_t>(format), g_engine_backend ? "engine" : "framework");
}

#define ENG g_engine_backend

static void AL_GenBuffers(ALsizei n, ALuint* v) { ENG ? alengine::GenBuffers(n, v) : alGenBuffers(n, v); }
static void AL_DeleteBuffers(ALsizei n, const ALuint* v) { ENG ? alengine::DeleteBuffers(n, v) : alDeleteBuffers(n, v); }
static void AL_BufferData(ALuint b, ALenum f, const ALvoid* d, ALsizei s, ALsizei r) { ENG ? alengine::BufferData(b, f, d, s, r) : alBufferData(b, f, d, s, r); }
static ALboolean AL_IsBuffer(ALuint b) { return ENG ? (alengine::IsBuffer(b) ? AL_TRUE : AL_FALSE) : alIsBuffer(b); }
static void AL_GetBufferf(ALuint b, ALenum p, ALfloat* v) { ENG ? alengine::GetBufferf(b, p, v) : alGetBufferf(b, p, v); }
static void AL_GetBufferi(ALuint b, ALenum p, ALint* v) { ENG ? alengine::GetBufferi(b, p, v) : alGetBufferi(b, p, v); }
static void AL_GenSources(ALsizei n, ALuint* v) { ENG ? alengine::GenSources(n, v) : alGenSources(n, v); }
static void AL_DeleteSources(ALsizei n, const ALuint* v) { ENG ? alengine::DeleteSources(n, v) : alDeleteSources(n, v); }
static ALboolean AL_IsSource(ALuint s) { return ENG ? (alengine::IsSource(s) ? AL_TRUE : AL_FALSE) : alIsSource(s); }
static void AL_SourcePlay(ALuint s) { ENG ? alengine::SourcePlay(s) : alSourcePlay(s); }
static void AL_SourceStop(ALuint s) { ENG ? alengine::SourceStop(s) : alSourceStop(s); }
static void AL_SourcePause(ALuint s) { ENG ? alengine::SourcePause(s) : alSourcePause(s); }
static void AL_SourceRewind(ALuint s) { ENG ? alengine::SourceRewind(s) : alSourceRewind(s); }
static void AL_Sourcef(ALuint s, ALenum p, ALfloat v) { ENG ? alengine::Sourcef(s, p, v) : alSourcef(s, p, v); }
static void AL_Source3f(ALuint s, ALenum p, ALfloat x, ALfloat y, ALfloat z) { ENG ? alengine::Source3f(s, p, x, y, z) : alSource3f(s, p, x, y, z); }
static void AL_Sourcefv(ALuint s, ALenum p, const ALfloat* v) { ENG ? alengine::Sourcefv(s, p, v) : alSourcefv(s, p, v); }
static void AL_Sourcei(ALuint s, ALenum p, ALint v) { ENG ? alengine::Sourcei(s, p, v) : alSourcei(s, p, v); }
static void AL_GetSourcef(ALuint s, ALenum p, ALfloat* v) { ENG ? alengine::GetSourcef(s, p, v) : alGetSourcef(s, p, v); }
// The vector form, which for every property OpenAL has is either one float or
// three: the engine writes as many as the property has.
static void AL_GetSourcefv(ALuint s, ALenum p, ALfloat* v) {
    if (!v) return;
    ENG ? alengine::GetSourcefv(s, p, v) : alGetSourcefv(s, p, v);
}
static void AL_GetSource3f(ALuint s, ALenum p, ALfloat* x, ALfloat* y, ALfloat* z) { ENG ? alengine::GetSource3f(s, p, x, y, z) : alGetSource3f(s, p, x, y, z); }
static void AL_GetSourcei(ALuint s, ALenum p, ALint* v) { ENG ? alengine::GetSourcei(s, p, v) : alGetSourcei(s, p, v); }
static void AL_SourceQueueBuffers(ALuint s, ALsizei n, const ALuint* v) { ENG ? alengine::SourceQueueBuffers(s, n, v) : alSourceQueueBuffers(s, n, v); }
static void AL_SourceUnqueueBuffers(ALuint s, ALsizei n, ALuint* v) { ENG ? alengine::SourceUnqueueBuffers(s, n, v) : alSourceUnqueueBuffers(s, n, v); }
// The listener gain the framework is given for a guest's zero.
//
// Apple's OpenAL hands a listener gain to its mixer in decibels, and zero is
// minus infinity: the mixer refuses it, OpenAL raises nothing, reads the zero
// back, and the listener goes on at the gain it had before. Measured with the
// output capturer (alcOutputCapturer*) on the iOS 27.2 simulator and on macOS:
// 0.5 and then 0 still rendered at 0.5, and -0 the same; 1e-7 rendered silence.
// A source's gain of zero is honoured -- only the listener's is lost.
//
// A guest of the era set it to mute: CocosDenshion's -setMute: is a listener
// gain of zero, and so is many a game's own sound switch. So was this bridge's
// crawl silence (audio_mute.h), which was never silent on the framework. A gain
// far under the quietest step a 24-bit output can take is silence the mixer
// accepts. The engine backend's listener gain is a mixer node's volume, which
// takes a zero as it is.
constexpr ALfloat kSilentListenerGain = 1e-7f;
static void AL_Listenerf(ALenum p, ALfloat v) {
    if (ENG) return alengine::Listenerf(p, v);
    alListenerf(p, p == AL_GAIN && v == 0.0f ? kSilentListenerGain : v);
}
static void AL_Listener3f(ALenum p, ALfloat x, ALfloat y, ALfloat z) { ENG ? alengine::Listener3f(p, x, y, z) : alListener3f(p, x, y, z); }
static void AL_Listenerfv(ALenum p, const ALfloat* v) {
    if (ENG) return alengine::Listenerfv(p, v);
    if (p == AL_GAIN && v && v[0] == 0.0f) return alListenerf(AL_GAIN, kSilentListenerGain);
    alListenerfv(p, v);
}
// And read back as the zero the guest set.
static void AL_GetListenerf(ALenum p, ALfloat* v) {
    if (ENG) return alengine::GetListenerf(p, v);
    alGetListenerf(p, v);
    if (p == AL_GAIN && v && *v == kSilentListenerGain) *v = 0.0f;
}
// As many words as the property has: one for the gain, three for a position
// or a velocity, six for the orientation.
static void AL_GetListenerfv(ALenum p, ALfloat* v) {
    if (ENG) return alengine::GetListenerfv(p, v);
    alGetListenerfv(p, v);
    if (p == AL_GAIN && v && v[0] == kSilentListenerGain) v[0] = 0.0f;
}
static void AL_DistanceModel(ALenum m) { ENG ? alengine::DistanceModel(m) : alDistanceModel(m); }
static void AL_DopplerFactor(ALfloat v) { ENG ? alengine::DopplerFactor(v) : alDopplerFactor(v); }
static void AL_SpeedOfSound(ALfloat v) { ENG ? alengine::SpeedOfSound(v) : alSpeedOfSound(v); }
// OpenAL 1.0's multiplier on the speed of sound, deprecated by 1.1 but still
// exported -- and still called by apps of 2010. The engine backend keeps it
// and reads it back, and has no Doppler to apply it to.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void AL_DopplerVelocity(ALfloat v) { ENG ? alengine::DopplerVelocity(v) : alDopplerVelocity(v); }
#pragma clang diagnostic pop
static void AL_Enable(ALenum c) { if (!ENG) alEnable(c); }
static void AL_Disable(ALenum c) { if (!ENG) alDisable(c); }
static ALboolean AL_IsEnabled(ALenum c) { return ENG ? AL_FALSE : alIsEnabled(c); }
static ALenum AL_GetEnumValue(const ALchar* n) { return ENG ? alengine::GetEnumValue(n) : alGetEnumValue(n); }
static ALboolean AL_IsExtensionPresent(const ALchar* n) { return ENG ? (alengine::IsExtensionPresent(n) ? AL_TRUE : AL_FALSE) : alIsExtensionPresent(n); }
static ALenum AL_GetError(void) { return ENG ? alengine::GetError() : alGetError(); }

// The integer and vector spellings of the calls above, each the engine's own:
// a property of three numbers is a position, a velocity or a direction, and
// the integer getters answer it as the framework does (see GetSource3i).
static void AL_Source3i(ALuint s, ALenum p, ALint x, ALint y, ALint z) { ENG ? alengine::Source3i(s, p, x, y, z) : alSource3i(s, p, x, y, z); }
static void AL_Sourceiv(ALuint s, ALenum p, const ALint* v) {
    if (!v) return;
    ENG ? alengine::Sourceiv(s, p, v) : alSourceiv(s, p, v);
}
static void AL_GetSource3i(ALuint s, ALenum p, ALint* x, ALint* y, ALint* z) { ENG ? alengine::GetSource3i(s, p, x, y, z) : alGetSource3i(s, p, x, y, z); }
static void AL_GetSourceiv(ALuint s, ALenum p, ALint* v) {
    if (!v) return;
    ENG ? alengine::GetSourceiv(s, p, v) : alGetSourceiv(s, p, v);
}
static void AL_Listeneri(ALenum p, ALint v) { ENG ? alengine::Listeneri(p, v) : alListeneri(p, v); }
static void AL_Listener3i(ALenum p, ALint x, ALint y, ALint z) { ENG ? alengine::Listener3i(p, x, y, z) : alListener3i(p, x, y, z); }
static void AL_Listeneriv(ALenum p, const ALint* v) {
    if (!v) return;
    ENG ? alengine::Listeneriv(p, v) : alListeneriv(p, v);
}
static void AL_GetListeneri(ALenum p, ALint* v) { ENG ? alengine::GetListeneri(p, v) : alGetListeneri(p, v); }
static void AL_GetListener3i(ALenum p, ALint* x, ALint* y, ALint* z) { ENG ? alengine::GetListener3i(p, x, y, z) : alGetListener3i(p, x, y, z); }
static void AL_GetListener3f(ALenum p, ALfloat* x, ALfloat* y, ALfloat* z) { ENG ? alengine::GetListener3f(p, x, y, z) : alGetListener3f(p, x, y, z); }
static void AL_GetListeneriv(ALenum p, ALint* v) {
    if (!v) return;
    ENG ? alengine::GetListeneriv(p, v) : alGetListeneriv(p, v);
}
// OpenAL 1.1 defines no property a buffer can be given, so every setter is an
// error, which each implementation raises for itself.
static void AL_Bufferf(ALuint b, ALenum p, ALfloat v) { ENG ? alengine::BufferSet(b, p) : alBufferf(b, p, v); }
static void AL_Buffer3f(ALuint b, ALenum p, ALfloat x, ALfloat y, ALfloat z) { ENG ? alengine::BufferSet(b, p) : alBuffer3f(b, p, x, y, z); }
static void AL_Bufferfv(ALuint b, ALenum p, const ALfloat* v) { if (v) ENG ? alengine::BufferSet(b, p) : alBufferfv(b, p, v); }
static void AL_Bufferi(ALuint b, ALenum p, ALint v) { ENG ? alengine::BufferSet(b, p) : alBufferi(b, p, v); }
static void AL_Buffer3i(ALuint b, ALenum p, ALint x, ALint y, ALint z) { ENG ? alengine::BufferSet(b, p) : alBuffer3i(b, p, x, y, z); }
static void AL_Bufferiv(ALuint b, ALenum p, const ALint* v) { if (v) ENG ? alengine::BufferSet(b, p) : alBufferiv(b, p, v); }
// Every buffer property is one number, so the vector getters are the scalar
// ones, and none has three.
static void AL_GetBufferiv(ALuint b, ALenum p, ALint* v) { ENG ? alengine::GetBufferi(b, p, v) : alGetBufferiv(b, p, v); }
static void AL_GetBufferfv(ALuint b, ALenum p, ALfloat* v) { ENG ? alengine::GetBufferfv(b, p, v) : alGetBufferfv(b, p, v); }
static void AL_GetBuffer3i(ALuint b, ALenum p, ALint* x, ALint* y, ALint* z) { ENG ? alengine::GetBuffer3(b, p) : alGetBuffer3i(b, p, x, y, z); }
static void AL_GetBuffer3f(ALuint b, ALenum p, ALfloat* x, ALfloat* y, ALfloat* z) { ENG ? alengine::GetBuffer3(b, p) : alGetBuffer3f(b, p, x, y, z); }
// The global state, which the engine keeps and reads back.
//
// On the framework each is asked in its own type: it answers alGetDouble with
// AL_INVALID_ENUM for every one of them.
static double AL_GetGlobal(ALenum p) {
    const bool real = p == AL_DOPPLER_FACTOR || p == AL_DOPPLER_VELOCITY || p == AL_SPEED_OF_SOUND;
    if (ENG) return alengine::GetGlobal(p);
    return real ? alGetFloat(p) : alGetInteger(p);
}
static ALCenum AL_cGetEnumValue(ALCdevice* d, const ALCchar* n) { return ENG ? alengine::GetEnumValue(n) : alcGetEnumValue(d, n); }
// Recording, which only the framework does: the engine plays and nothing
// more, so on it a capture device cannot be opened, which is an answer a
// guest asking for the microphone already has to handle.
static ALCdevice* AL_cCaptureOpenDevice(const ALCchar* n, ALCuint f, ALCenum fmt, ALCsizei size) { return ENG ? nullptr : alcCaptureOpenDevice(n, f, fmt, size); }
static ALCboolean AL_cCaptureCloseDevice(ALCdevice* d) { return ENG ? ALC_FALSE : alcCaptureCloseDevice(d); }
static void AL_cCaptureStart(ALCdevice* d) { if (!ENG) alcCaptureStart(d); }
static void AL_cCaptureStop(ALCdevice* d) { if (!ENG) alcCaptureStop(d); }
static void AL_cCaptureSamples(ALCdevice* d, ALCvoid* buf, ALCsizei n) { if (!ENG) alcCaptureSamples(d, buf, n); }

static ALCdevice* AL_cOpenDevice(const ALCchar* n) { return ENG ? (ALCdevice*)alengine::OpenDevice(n) : alcOpenDevice(n); }
static ALCdevice* AL_cGetContextsDevice(ALCcontext* c) { return ENG ? (ALCdevice*)alengine::GetContextsDevice(c) : alcGetContextsDevice(c); }
// Whether the framework has made a context in this process, which its
// alcCloseDevice needs: with none ever made, closing a device faults in
// DeleteContextsOfThisDevice, which walks a table of contexts that the first
// alcCreateContext makes. A guest that opens a device and goes no further
// before the session ends has the teardown's close of it take the launcher
// down. A context made and destroyed beforehand is enough; the table
// outlives it.
static std::atomic<bool> g_framework_context_made{false};
static ALCcontext* AL_cCreateContext(ALCdevice* d, const ALCint* a) {
    if (ENG) return (ALCcontext*)alengine::CreateContext(d, a);
    ALCcontext* c = alcCreateContext(d, a);
    if (c) g_framework_context_made.store(true);
    return c;
}
static ALCboolean AL_cCloseDevice(ALCdevice* d) {
    if (ENG) return alengine::CloseDevice(d) ? ALC_TRUE : ALC_FALSE;
    if (d && !g_framework_context_made.load()) {
        if (ALCcontext* c = AL_cCreateContext(d, nullptr)) alcDestroyContext(c);
    }
    return alcCloseDevice(d);
}
static void AL_cDestroyContext(ALCcontext* c) { ENG ? alengine::DestroyContext(c) : alcDestroyContext(c); }
static ALCboolean AL_cMakeContextCurrent(ALCcontext* c) { return ENG ? (alengine::MakeContextCurrent(c) ? ALC_TRUE : ALC_FALSE) : alcMakeContextCurrent(c); }
static ALCcontext* AL_cGetCurrentContext(void) { return ENG ? (ALCcontext*)alengine::GetCurrentContext() : alcGetCurrentContext(); }
static void AL_cProcessContext(ALCcontext* c) { ENG ? alengine::ProcessContext(c) : alcProcessContext(c); }
static void AL_cSuspendContext(ALCcontext* c) { ENG ? alengine::SuspendContext(c) : alcSuspendContext(c); }
// ALC's error is the device's own and is not AL's: the engine keeps the two
// apart, as the framework does. It used to answer this from AL's, so a
// guest's alcGetError took the AL error its next alGetError was owed.
static ALCenum AL_cGetError(ALCdevice* d) { return ENG ? alengine::GetContextError(d) : alcGetError(d); }
static void AL_cGetIntegerv(ALCdevice* d, ALCenum p, ALCsizei n, ALCint* v) { ENG ? alengine::GetContextIntegers(d, p, n, v) : alcGetIntegerv(d, p, n, v); }
static ALCboolean AL_cIsExtensionPresent(ALCdevice* d, const ALCchar* n) { return ENG ? (alengine::ContextIsExtensionPresent(d, n) ? ALC_TRUE : ALC_FALSE) : alcIsExtensionPresent(d, n); }

#undef ENG

// IOS32_AL_DESTROY_DETACH=0 destroys a context the way it was done before
// the framework's render notification was taken off first; see
// _alcDestroyContext.
static bool destroyDetaches() {
    static const bool on = [] {
        const char* v = getenv("IOS32_AL_DESTROY_DETACH");
        return !(v && v[0] == '0' && !v[1]);
    }();
    return on;
}

uint32_t AlBridge::token(void* p) {
    if (!p) return 0;
    for (size_t i = 0; i < handles_.size(); ++i) {
        if (handles_[i] == p) return kHandleBase + static_cast<uint32_t>(i);
    }
    handles_.push_back(p);
    return kHandleBase + static_cast<uint32_t>(handles_.size() - 1);
}

void* AlBridge::handle(uint32_t tok) const {
    if (tok < kHandleBase) return nullptr;
    size_t i = tok - kHandleBase;
    return i < handles_.size() ? handles_[i] : nullptr;
}

// Whether alGetProcAddress could have this name at all: the library compares
// what it is asked against its own entry points, core and extension, and each
// of those is a C identifier that starts with "al".
static bool alProcName(const std::string& name) {
    if (name.size() < 3 || name.compare(0, 2, "al") != 0) return false;
    for (unsigned char ch : name) {
        if (!isalnum(ch) && ch != '_') return false;
    }
    return true;
}

bool AlBridge::call(const std::string& sym_name, Interpreter& interpreter, GuestMemory& memory,
                    std::string* err) {
    const Sym sym(sym_name);  // see bridge_sym.h
    if (sym.compare(0, 3, "_al") != 0) return false;

    CpuState& cpu = interpreter.cpu();
    Args a(cpu, memory);
    auto ret = [&](uint32_t v) { cpu.r[0] = v; };
    auto ptr = [&](uint32_t g) -> void* { return g ? memory.host(g) : nullptr; };
    // A guest string, bounded by the region it starts in: bridge code runs with
    // the guest fault handler disarmed.
    auto gstr = [&](uint32_t g) -> std::string {
        if (!g) return {};
        uint32_t end = memory.regionEnd(g);
        if (end <= g) return {};
        uint64_t cap = end - g;
        if (cap > 4096) cap = 4096;
        const char* p = reinterpret_cast<const char*>(memory.host(g));
        return std::string(p, strnlen(p, static_cast<size_t>(cap)));
    };

    // OpenAL errors are as sticky and as easily missed as GL's; attributing
    // them to the call that raised them is the only useful form. Reading one
    // clears it, though, and it is the guest's: a game that asks alGetError
    // after alGenSources to find it has run out of sources was told there was
    // nothing wrong. Kept for the guest's next alGetError, and only the first,
    // as OpenAL keeps only the first until it is asked.
    if (calls_ < 400) {
        if (ALenum e = AL_GetError()) {
            NSLog(@"ios32: AL error %#x raised by %s", e, last_.c_str());
            if (!held_error_) held_without_context_ = AL_cGetCurrentContext() == nullptr;
            if (!held_error_) held_error_ = e;
        }
        last_ = sym;
        NSLog(@"ios32: al %s", sym.c_str() + 1);
    }
    ++calls_;
    if (hearing_ && (calls_ & 63) == 0) drainHeard();
    // The bookkeeping's questions, asked without leaving an answer behind.
    // The framework's alIsSource and alIsBuffer raise AL_INVALID_NAME for a
    // name that is not one, which the specification does not have them do --
    // and after a delete that is every name asked about. The error was the
    // guest's next alGetError: a delete that went through read as a failure
    // to any guest that checks after each call, as Apple's SoundEngine does,
    // and asserts. So what the call itself raised is read out first and kept
    // as the guest's, and whatever the questions raised is dropped.
    auto quietly = [&](auto ask) {
        const ALenum own = AL_GetError();
        ask();
        AL_GetError();
        if (own && !held_error_) {
            held_error_ = own;
            held_without_context_ = AL_cGetCurrentContext() == nullptr;
        }
    };
    // An error this side raises in OpenAL's place, kept for the guest's next
    // alGetError as OpenAL keeps one: the first only. So whatever OpenAL has
    // pending is read out first and kept, as quietly does, and this one is
    // kept only if nothing was.
    auto refuse = [&](ALenum e) {
        const bool without_context = AL_cGetCurrentContext() == nullptr;
        if (const ALenum own = AL_GetError(); own && !held_error_) {
            held_error_ = own;
            held_without_context_ = without_context;
        }
        if (!held_error_) {
            held_error_ = e;
            held_without_context_ = without_context;
        }
    };
    // iOS's framework does not refuse a negative offset given as an integer:
    // each of these ended the process inside it, an exception out of
    // OALSource::SetQueueOffset (the iOS 27.2 simulator, one call to a
    // launch): alSourcei of AL_SEC_OFFSET, AL_SAMPLE_OFFSET and AL_BYTE_OFFSET
    // at -1 and of AL_SEC_OFFSET at the least int, a source initial; of
    // AL_SAMPLE_OFFSET -1 on one playing, paused, stopped, and holding no
    // buffer; and alSourceiv of AL_SAMPLE_OFFSET -1, initial and holding no
    // buffer. alSourceiv of the other two offsets, and other negative values,
    // are by analogy, not measured. As a float through alSourcef, every
    // negative value measured is refused there as on macOS, and is not
    // touched here: -1, -0.5, the least float and -infinity, of each offset,
    // on a source initial, playing, paused, stopped and holding no buffer.
    // Through alSourcefv each of those same sixty ended the process as the
    // integer forms do, and NaN and -0 were taken without a word, as
    // alSourcef takes them -- so negative here is less than zero, not NaN and
    // not -0.
    //
    // Decided as the engine decides. With no context, and for a name that is
    // no source, iOS's framework answers -- AL_INVALID_VALUE for a name that
    // is no source, its number for no context too in the integer forms -- and
    // is asked: alSourcei and alSourceiv of -1 measured, alSourcefv of -1 of
    // each offset and of -infinity of AL_SEC_OFFSET. Otherwise macOS's
    // framework answers AL_INVALID_VALUE and leaves the source as it was, an
    // empty queue or not, as the engine does, and so does this where
    // iosGuards() says, before the framework is asked.
    auto offsetRefused = [&](ALuint s, ALenum p, double v, const char* kind) {
        if (g_engine_backend || !iosGuards() || !(v < 0) ||
            (p != AL_SEC_OFFSET && p != AL_SAMPLE_OFFSET && p != AL_BYTE_OFFSET) || !AL_cGetCurrentContext())
            return false;
        ALboolean is = AL_FALSE;
        quietly([&] { is = AL_IsSource(s); });
        if (!is) return false;
        refuse(AL_INVALID_VALUE);
        saidIosGuard(kind);
        return true;
    };

    // ---- ALC: devices and contexts
    if (sym == "_alcOpenDevice") {
        uint32_t name = a.u();
        std::string s = gstr(name);
        ALCdevice* d = AL_cOpenDevice(name ? s.c_str() : nullptr);
        if (d) devices_.push_back(d);
        // Said, because the guest's own answer to a null device is usually an
        // exception and a sound system that never comes up, a long way from
        // the call that refused.
        else
            NSLog(@"ios32: alcOpenDevice(%s) answered no device (%zu open in this session)",
                  name ? s.c_str() : "NULL", devices_.size());
        ret(token(d));
        return true;
    }
    if (sym == "_alcCloseDevice") {
        ALCdevice* d = static_cast<ALCdevice*>(handle(a.u()));
        const ALCboolean closed = d ? AL_cCloseDevice(d) : ALC_FALSE;
        if (closed) devices_.erase(std::remove(devices_.begin(), devices_.end(), d),
                                   devices_.end());
        // A device takes its contexts with it, and their sources: the
        // library destroys every context made on a device it closes. They
        // are no longer live here either, so that neither the guest's own
        // alcDestroyContext afterwards -- a teardown in the wrong order --
        // nor this side's destroys one a second time, which the library
        // does not survive. See _alcDestroyContext.
        if (closed) {
            for (auto it = context_device_.begin(); it != context_device_.end();) {
                if (it->second != d) {
                    ++it;
                    continue;
                }
                void* const c = it->first;
                live_contexts_.erase(c);
                visited_contexts_.erase(c);
                sources_.erase(c);
                if (c == heard_context_) {
                    hearing_ = false;
                    heard_context_ = nullptr;
                }
                it = context_device_.erase(it);
            }
        }
        ret(closed);
        return true;
    }
    if (sym == "_alcCreateContext") {
        const uint32_t tok = a.u();
        ALCdevice* d = static_cast<ALCdevice*>(handle(tok));
        // The guest's attribute list, read to the zero that ends its pairs
        // within the region it starts in, and ended there if it runs out
        // first: both backends read it to that zero, the framework anywhere
        // it leads. A copy of it is what they are handed.
        const uint32_t list = a.u();
        std::vector<ALCint> pairs;
        for (uint32_t at = list; list && pairs.size() < 128 && memory.regionEnd(at) >= uint64_t(at) + 4; at += 8) {
            const int32_t key = memory.read<int32_t>(at);
            if (!key || memory.regionEnd(at) < uint64_t(at) + 8) break;
            pairs.push_back(key);
            pairs.push_back(memory.read<int32_t>(at + 4));
        }
        pairs.push_back(0);
        const ALCint* attrs = list ? pairs.data() : nullptr;
        // No device: no context, and ALC_INVALID_VALUE for the next
        // alcGetError, of the device or of none -- an iPhone 5's answer on iOS
        // 9.0.2 (tools/devprobe's fw.openal.alcCreateContext:noDevice), on
        // either backend; neither is asked. This answered nothing. A word that
        // is no device's token, which nothing has measured, answers no context
        // and nothing else, as before.
        if (!tok && !alc_error_) alc_error_ = ALC_INVALID_VALUE;
        ALCcontext* c = d ? AL_cCreateContext(d, attrs) : nullptr;
        if (c) contexts_.push_back(c);
        if (c) live_contexts_.insert(c);
        if (c) context_device_[c] = d;
        ret(token(c));
        return true;
    }
    if (sym == "_alcDestroyContext") {
        const uint32_t tok = a.u();
        ALCcontext* c = static_cast<ALCcontext*>(handle(tok));
        // Only a context the guest has and has not destroyed goes to the
        // library. The library does not look the word up first: handed a
        // context a second time, or one that went with its device, or a word
        // that never was one, the framework faults, and the fault is the
        // launcher's. Such a destroy changes nothing and leaves
        // ALC_INVALID_CONTEXT for the next alcGetError, as the refusal in
        // _alcMakeContextCurrent does. No token at all is nothing to do.
        if (!c || !live_contexts_.count(c)) {
            if (tok) {
                if (!alc_error_) alc_error_ = ALC_INVALID_CONTEXT;
                NSLog(@"ios32: alcDestroyContext(%#x) refused: %s", tok,
                      c ? "a context that was destroyed already, or a device"
                        : "not a context of OpenAL's");
            }
            return true;
        }
        // The current context is not destroyed: asked to, macOS's framework
        // leaves it current and raises nothing (measured on macOS 26.7: once
        // no context is current it goes, and without a word), and an iPhone 5
        // on iOS 9.0.2 and the iOS 27.2 simulator's framework leave it current
        // too (tools/devprobe's fw.openal.alcDestroyContext.current); so does
        // the engine. So the backend is asked as the guest asked it, and while
        // it still has the context current nothing here is let go of: not its
        // token, which the guest may make current again and destroy once it is
        // not, and not its sources, which this side used to stop and delete in
        // it first -- a guest that destroys its context before making none
        // current, and goes on in it, went on with none of them. Should a
        // backend take it after all, it is forgotten as below and asked
        // nothing again: the framework faults on a context destroyed twice.
        bool taken = false;
        if (AL_cGetCurrentContext() == c) {
            AL_cDestroyContext(c);
            if (AL_cGetCurrentContext() == c) return true;
            taken = true;
        }
        live_contexts_.erase(c);
        ALCdevice* const device = static_cast<ALCdevice*>(context_device_[c]);
        context_device_.erase(c);
        // Gone with its context; stopped only if it is the current one.
        if (hearing_ && c && c == heard_context_) {
            if (alcGetCurrentContext() == c) {
                drainHeard();
                capturer().stop();
            }
            hearing_ = false;
            heard_context_ = nullptr;
        }
        // Its sources first, deleted in it, and then the context. A context
        // destroyed with its sources still holding buffers leaves those
        // buffers in use by nothing that can be reached again: a teardown that
        // deletes after making no context current has every delete fail, and
        // then destroys the context -- and the sounds its sources held cannot
        // be deleted by anything afterwards. A source of a destroyed context is
        // unusable either way, so the guest sees no difference.
        //
        // Its own sources and no others. A source is a name in the context
        // that made it, and asked in this one every other context's source
        // is no source: asking about all of them here took the sources of
        // the contexts that stay out of what teardown gives back, and left
        // AL_INVALID_NAME -- the library's answer to each such question, and
        // the error is not kept per context -- for the guest's next
        // alGetError. So nothing is asked. What the guest's own calls had
        // raised before is read out first and kept as the guest's, and what
        // the stops and deletes raise is dropped; the context that was
        // current is current again afterwards.
        //
        // And on the framework, a context that has been current is made
        // current and then none before it goes, when another is current.
        // Apple's OpenAL puts a context's render notification on its device
        // when the context is made current, and takes it off only when that
        // context is followed by no context -- not when another is made
        // current in its place. Measured with libgmalloc, twenty rounds a
        // case: a second context made current, the first made current again,
        // and the second destroyed, faults on the device's IO thread in
        // OALContext::ContextNotificationProc, which writes into the freed
        // context, every time; the second destroyed with none current between
        // and the first current again after, the same; destroyed without ever
        // having been current, or made current again and then none before it
        // is destroyed, never. Without libgmalloc the write lands in whatever
        // was given the freed memory -- the runtime's weak references, once
        // -- and the process dies a while later somewhere else. This side
        // made the same sequence itself, by deleting a context's sources in
        // it and then going back. Now the context is made current only if
        // there is something to do in it or it has been current already
        // (visited_contexts_), followed by no context, destroyed, and then
        // the context that was current is current again.
        //
        // The brief turn with no context current may cut what the current
        // context is playing for a moment, and that is accepted: the other
        // way leaves a write into freed memory on a real-time thread for
        // every guest that destroys a context it has made current once --
        // a device tried with a trial context, a context per scene. The
        // destroy goes as before if the framework refuses a switch, or on the
        // engine backend, which has no such notification;
        // IOS32_AL_DESTROY_DETACH=0 goes as before always. (The current
        // context is not destroyed at all: above.) What the guest reads
        // afterwards is what it read before: the current context, alGetError's
        // and alcGetError's pending errors (read out first and kept as the
        // guest's), and the record of an error raised with no context, which
        // is the guest's alcMakeContextCurrent's and is not touched here.
        if (c) {
            ALCcontext* was = AL_cGetCurrentContext();
            const ALenum own = was ? AL_GetError() : 0;
            auto mine = sources_.find(c);
            const bool held = mine != sources_.end() && !mine->second.empty();
            const bool detach = !g_engine_backend && destroyDetaches() && was != c;
            // The engine drops a context's sources with it, and is not asked
            // to make it current first: a switch there holds every playing
            // source of the current context and plays it again, a gap in
            // what the guest is playing.
            const bool visit = !taken && !g_engine_backend && (!detach || held || visited_contexts_.count(c));
            // The framework's pending ALC error is taken into this side's slot,
            // which the guest's alcGetError reads first, and what the switches
            // leave is dropped -- unless that slot is taken already, when the
            // framework's is left where it is to be read second, as before.
            const bool keep_alc = detach && visit && device && !alc_error_;
            const ALCenum alc_own = keep_alc ? alcGetError(device) : 0;
            const bool in_c = visit && AL_cMakeContextCurrent(c);
            if (in_c) {
                if (mine != sources_.end()) {
                    for (ALuint name : mine->second) {
                        AL_SourceStop(name);
                        AL_DeleteSources(1, &name);
                    }
                }
                AL_GetError();
            }
            bool gone = false;
            if (in_c && detach && alcMakeContextCurrent(nullptr)) {
                alcDestroyContext(c);
                gone = true;
                if (was) alcMakeContextCurrent(was);
            }
            if (!gone && !taken) {
                if (in_c) AL_cMakeContextCurrent(was);
                AL_cDestroyContext(c);
            }
            if (keep_alc) {
                alcGetError(device);
                alc_error_ = alc_own;
            }
            sources_.erase(c);
            visited_contexts_.erase(c);
            if (own && !held_error_) {
                held_error_ = own;
                held_without_context_ = false;
            }
        }
        return true;
    }
    if (sym == "_alcMakeContextCurrent") {
        // A null token legitimately means "no context", so it is forwarded as
        // null rather than rejected.
        uint32_t tok = a.u();
        void* now = handle(tok);
        // But a word that is no context is refused, and nothing changes: not
        // a token this side gave for a context, or the token of one the guest
        // has destroyed. Such a word has no pointer behind it, and forwarded
        // as the null it translates to it was the one request OpenAL always
        // grants -- no context current -- so every call after it failed. One
        // engine hands over the context it draws with, an EAGLContext, after
        // every frame it renders: its sources stopped with an error from the
        // first frame on, and once its own recovery from those errors began
        // it never presented again. The library looks the word up among its
        // contexts and leaves the current one as it is when it is not there;
        // the refusal is answered ALC_FALSE with ALC_INVALID_CONTEXT for the
        // next alcGetError, the AL error state untouched.
        // IOS32_ALC_BAD_CONTEXT=0 forwards the word as before.
        static const bool forwarded = [] {
            const char* v = getenv("IOS32_ALC_BAD_CONTEXT");
            return v && v[0] == '0' && !v[1];
        }();
        if (tok && !forwarded && !(now && live_contexts_.count(now))) {
            if (!alc_error_) alc_error_ = ALC_INVALID_CONTEXT;
            // The first few, and then each time the count doubles: a guest
            // that does this does it every frame.
            const uint64_t n = ++refused_contexts_;
            if (n <= 4 || (n & (n - 1)) == 0)
                NSLog(@"ios32: alcMakeContextCurrent(%#x) refused: %s; the current "
                      @"context stays (%llu so far)",
                      tok, now ? "a context that was destroyed, or a device"
                               : "not a context of OpenAL's",
                      (unsigned long long)n);
            ret(ALC_FALSE);
            return true;
        }
        // What was heard in the context going out, while it is still the one
        // the capturer's calls reach.
        if (hearing_ && now != heard_context_ && alcGetCurrentContext() == heard_context_) {
            drainHeard();
            capturer().stop();
            hearing_ = false;
        }
        ALCcontext* const was = AL_cGetCurrentContext();
        const ALCboolean made = AL_cMakeContextCurrent(static_cast<ALCcontext*>(now));
        // Made current once: see _alcDestroyContext.
        if (made && now) visited_contexts_.insert(now);
        // An error raised while no context was current does not follow the
        // guest into the context it makes. An engine may set its volumes --
        // alSourcef on a name it does not have yet -- before it has opened a
        // device, and then make its context and ask alGetError after its
        // first alGenBuffers. The error is a context's, and a call with no
        // context had none to leave it in: the engine was answered
        // AL_NO_ERROR on its devices, and here it was handed the error of the
        // calls before, took its buffers for refused and gave up its audio
        // and everything it sets up after it. Today's library keeps such an
        // error itself and hands it over once a context is current, so it is
        // read out there too. IOS32_AL_NO_CONTEXT_ERROR=0 carries it in again.
        static const bool carried = [] {
            const char* v = getenv("IOS32_AL_NO_CONTEXT_ERROR");
            return v && v[0] == '0' && !v[1];
        }();
        if (made && now && !carried) {
            if (!was) {
                if (ALenum left = AL_GetError())
                    NSLog(@"ios32: AL error %#x was raised with no context current; "
                          @"dropped as a context becomes current", left);
            }
            if (held_error_ && held_without_context_) {
                NSLog(@"ios32: AL error %#x was raised with no context current; "
                      @"dropped as a context becomes current", held_error_);
                held_error_ = 0;
                held_without_context_ = false;
            }
        }
        // And silent from the start for a crawl, before the guest's first
        // source plays; its own alListenerf is held at zero above.
        if (made && tok && ios32::guestAudioMuted()) AL_Listenerf(AL_GAIN, 0.0f);
        // And heard from here on, with IOS32_ALPEAK (see al_bridge.h): the
        // capturer takes what the current context renders, two seconds of it
        // at a time, drained every sixty-four calls. Started again for each
        // context made current, because it hears only the one it started
        // on: OgreOggSound makes a context to try the device, destroys it, and
        // plays through a second.
        if (made && now && peakOn() && !g_engine_backend && !hearing_ && capturer().usable()) {
            capturer().prepare(44100, AL_FORMAT_STEREO16, 88200);
            capturer().start();
            hearing_ = true;
            heard_any_ = true;
            heard_context_ = now;
        }
        ret(made);
        return true;
    }
    // Apple's own additions to ALC, which this OpenAL still exports and which
    // an app of this era set as a matter of course. Each is a preference about
    // how the mixer runs rather than a question with an answer the guest reads
    // back, so the value is taken and the call is let through: the rate the
    // mixer really runs at is the audio session's, and the guest's opinion of
    // it was only ever advisory.
    // The same calls under the spelling they had before the X: an app built
    // against an iPhone OS of 2009 imports _alcMacOSMixerOutputRate, which
    // that OpenAL exported and this one does not.
    std::string mac;
    if (sym.compare(0, 9, "_alcMacOS") == 0) {
        mac = sym_name;
        if (mac.size() > 9 && mac[9] != 'X') mac.insert(9, "X");
    }
    if (mac == "_alcMacOSXMixerOutputRate" || mac == "_alcMacOSXMixerMaxiumumBusses" ||
        mac == "_alcMacOSXMixerMaximumBusses" || mac == "_alcMacOSXRenderingQuality" ||
        mac == "_alcMacOSXRenderChannelCount" || mac == "_alcMacOSXGetMixerOutputRate" ||
        mac == "_alcMacOSXGetMixerMaxiumumBusses" ||
        mac == "_alcMacOSXGetRenderingQuality" ||
        mac == "_alcMacOSXGetRenderChannelCount") {
        ++calls_;
        // The getters answer with what was last asked for, which is what a
        // guest that reads one back is checking. The setters take one word --
        // a double arrives as its two halves and only the value matters to a
        // caller that never looks again.
        static double g_mixer_rate = 44100.0;
        static uint32_t g_busses = 32, g_quality = 0, g_channels = 2;
        if (mac == "_alcMacOSXMixerOutputRate") {
            // A double, which this ABI passes as two core words.
            uint64_t lo = a.u();
            uint64_t bits = lo | (static_cast<uint64_t>(a.u()) << 32);
            memcpy(&g_mixer_rate, &bits, sizeof g_mixer_rate);
        } else if (mac == "_alcMacOSXGetMixerOutputRate") {
            uint64_t bits;
            memcpy(&bits, &g_mixer_rate, sizeof bits);
            cpu.r[0] = static_cast<uint32_t>(bits);
            cpu.r[1] = static_cast<uint32_t>(bits >> 32);
            return true;
        } else if (mac == "_alcMacOSXGetMixerMaxiumumBusses") {
            ret(g_busses);
            return true;
        } else if (mac == "_alcMacOSXGetRenderingQuality") {
            ret(g_quality);
            return true;
        } else if (mac == "_alcMacOSXGetRenderChannelCount") {
            ret(g_channels);
            return true;
        } else if (mac == "_alcMacOSXRenderingQuality") {
            g_quality = a.u();
        } else if (mac == "_alcMacOSXRenderChannelCount") {
            g_channels = a.u();
        } else {
            g_busses = a.u();
        }
        return true;
    }
    if (sym == "_alcProcessContext" || sym == "_alcSuspendContext") {
        ALCcontext* c = static_cast<ALCcontext*>(handle(a.u()));
        trace(@"%s", sym.c_str() + 1);
        if (c) {
            if (sym == "_alcProcessContext") AL_cProcessContext(c);
            else AL_cSuspendContext(c);
        }
        return true;
    }
    if (sym == "_alcGetCurrentContext") { ret(token(AL_cGetCurrentContext())); return true; }
    // Which device a context was made on. A caller asks in order to hand the
    // device back to alcGetError or alcCloseDevice, so the answer has to be
    // the same token it was given for that device in the first place -- which
    // is what token() does for a pointer it has already seen.
    if (sym == "_alcGetContextsDevice") {
        ALCcontext* c = static_cast<ALCcontext*>(handle(a.u()));
        ret(token(c ? AL_cGetContextsDevice(c) : nullptr));
        return true;
    }
    if (sym == "_alcGetError") {
        ALCdevice* d = static_cast<ALCdevice*>(handle(a.u()));
        // A refusal of this side's first: the library never heard of it. See
        // _alcMakeContextCurrent.
        ALCenum e = alc_error_;
        alc_error_ = 0;
        if (!e) e = AL_cGetError(d);
        if (e && calls_ < 400) NSLog(@"ios32: alcGetError answered %#x", e);
        ret(static_cast<uint32_t>(e));
        return true;
    }
    if (sym == "_alcIsExtensionPresent") {
        ALCdevice* d = static_cast<ALCdevice*>(handle(a.u()));
        std::string name = gstr(a.u());
        ret(AL_cIsExtensionPresent(d, name.c_str()));
        return true;
    }
    if (sym == "_alcGetProcAddress" || sym == "_alGetProcAddress") {
        // The host's address is unusable to the guest, and null is not a safe
        // answer either: callers store the result in a global and branch to it
        // without checking. Hand back a trap, which comes straight back here
        // under the extension's own name.
        //
        // That is for a name the library has. The library's own lookup is a
        // list of its entry points, every one of them spelled al...; for
        // anything else it answers NULL, and a guest that asks by a string it
        // never set -- one control character was seen -- is answered NULL
        // here too, rather than with a trap for an import that cannot exist
        // and that stops the thread when the guest's own null check passes.
        if (sym == "_alcGetProcAddress") a.u();
        std::string name = gstr(a.u());
        if (!alProcName(name)) {
            if (!name.empty()) {
                std::string shown;
                for (unsigned char ch : name.substr(0, 32)) {
                    char hex[8];
                    snprintf(hex, sizeof hex, ch < 0x20 || ch > 0x7E ? "\\x%02x" : "%c", ch);
                    shown += hex;
                }
                NSLog(@"ios32: %s(\"%s\") names nothing OpenAL has; answered NULL",
                      sym.c_str() + 1, shown.c_str());
            }
            ret(0);
            return true;
        }
        ret(interpreter.loaderRef().trapForSymbol("_" + name));
        return true;
    }
    // ALC_EXT_ASA: a property of the listener or of a source, set from the
    // guest's words or read into them, each call answering an AL error code.
    // Set takes the size of the data; get a pointer to it, which says how
    // much there is room for and is written with how much was written. The
    // data is bounded by the region it starts in, and by the size.
    //
    // Answered here, on either backend, before either is asked: a preset,
    // whose data is a file the framework would open (never read, as the
    // framework answers one: AL_INVALID_NAME; a set as one with no data:
    // AL_INVALID_VALUE), and no data or no size at all, which the framework
    // takes as AL_INVALID_VALUE from a listener's set and faults on otherwise
    // -- a read with either, a source's set with no data. So AL_INVALID_VALUE
    // for all of them.
    if (sym == "_alcASASetListener" || sym == "_alcASAGetListener" || sym == "_alcASASetSource" ||
        sym == "_alcASAGetSource") {
        const bool source = sym == "_alcASASetSource" || sym == "_alcASAGetSource";
        const bool set = sym == "_alcASASetSource" || sym == "_alcASASetListener";
        const ALuint property = a.u();
        const ALuint sid = source ? a.u() : 0;
        const uint32_t data = a.u();
        const uint32_t size = a.u();
        const uint64_t room = data ? memory.regionEnd(data) - uint64_t(data) : 0;
        const AppleExtensions& x = appleExtensions();
        ALenum e;
        // iOS's framework reads what is not there where macOS's refuses it,
        // and each of these faulted inside it (the iOS 27.2 simulator, one
        // call at a time): alcASAGetSource and alcASASetSource of a name that
        // is no source, at 0x1b0 and 0x50, and with no context current
        // alcASAGetListener and alcASASetListener at 0x1f4, alcASAGetSource at
        // 0x1b0 and alcASASetSource at 0x50. macOS's answers AL_INVALID_ENUM
        // with no context and AL_INVALID_NAME for a name that is no source, as
        // the engine does, and so does this where iosGuards() says, before the
        // framework is asked.
        const bool guarded = !g_engine_backend && iosGuards();
        const bool no_context = guarded && !AL_cGetCurrentContext();
        bool no_source = false;
        if (guarded && source && !no_context) quietly([&] { no_source = !AL_IsSource(sid); });
        if (set) {
            // A word at least, readable: some properties are read as one
            // whatever size is given.
            const uint64_t need = std::max<uint64_t>(size, 4);
            void* d = data && need <= room && memory.readable(data, static_cast<size_t>(need)) ? ptr(data) : nullptr;
            uint32_t word = 0;
            if (d) memcpy(&word, d, sizeof word);
            if (isAsaPreset(property) || !d || (size >= 4 && asaValueHangs(source, property, word))) e = AL_INVALID_VALUE;
            else if (no_context) {
                e = AL_INVALID_ENUM;
                saidIosGuard("an ASA set with no context");
            } else if (no_source) {
                e = AL_INVALID_NAME;
                saidIosGuard("an ASA set of a name that is no source");
            }
            else if (!g_engine_backend && (source ? x.asa_set_source != nullptr : x.asa_set_listener != nullptr))
                e = source ? x.asa_set_source(property, sid, d, size) : x.asa_set_listener(property, d, size);
            else e = alengine::ASASet(source, property, sid, d, size);
        } else {
            // A word at least, writable, for the data and for the size: the
            // framework writes a word whatever room is said to be there, and
            // a write into read-only guest memory is a bus error in the host.
            auto writable = [&](uint32_t at, uint64_t n) {
                return at && memory.regionEnd(at) >= uint64_t(at) + n && memory.isWritable(at) &&
                       memory.isWritable(static_cast<uint32_t>(at + n - 1));
            };
            ALuint* sp = writable(size, 4) ? static_cast<ALuint*>(ptr(size)) : nullptr;
            ALuint n = sp ? static_cast<ALuint>(std::min<uint64_t>(*sp, room)) : 0;
            void* d = writable(data, std::max<uint64_t>(n, 4)) ? ptr(data) : nullptr;
            if (isAsaPreset(property)) e = AL_INVALID_NAME;
            else if (!d || !sp) e = AL_INVALID_VALUE;
            else if (no_context) {
                e = AL_INVALID_ENUM;
                saidIosGuard("an ASA get with no context");
            } else if (no_source) {
                e = AL_INVALID_NAME;
                saidIosGuard("an ASA get of a name that is no source");
            }
            else if (!g_engine_backend && (source ? x.asa_get_source != nullptr : x.asa_get_listener != nullptr))
                e = source ? x.asa_get_source(property, sid, d, &n) : x.asa_get_listener(property, d, &n);
            else e = alengine::ASAGet(source, property, sid, d, &n);
            if (sp && e == AL_NO_ERROR) *sp = n;
        }
        trace(@"%s %#x source %u -> %#x", sym.c_str() + 1, property, sid, e);
        ret(static_cast<uint32_t>(e));
        return true;
    }
    // AL_EXT_SOURCE_NOTIFICATIONS: a procedure of the guest's registered for
    // a source's state, its processed buffers or its queue looping. On the
    // framework the registration is the framework's, with a procedure of this
    // side's that does nothing in place of the guest's and the guest's
    // procedure and data as its data, so that what is answered -- and
    // what a removal matches -- is the framework's own; on the engine it is
    // the engine's. Nothing is delivered either way: see
    // notificationNotDelivered.
    if (sym == "_alSourceAddNotification" || sym == "_alSourceRemoveNotification") {
        const bool add = sym == "_alSourceAddNotification";
        const ALuint sid = a.u(), id = a.u();
        const uint32_t proc = a.u(), user = a.u();
        const uint64_t who = proc ? (uint64_t(proc) << 32) | user : 0;
        const AppleExtensions& x = appleExtensions();
        if (!g_engine_backend && x.add_notification && x.remove_notification) {
            // The guest's procedure and data are the number itself: a host
            // word holds both, and the framework never looks inside it.
            void* token = reinterpret_cast<void*>(static_cast<uintptr_t>(who));
            auto fn = proc ? notificationNotDelivered : nullptr;
            if (add) ret(static_cast<uint32_t>(x.add_notification(sid, id, fn, token)));
            else x.remove_notification(sid, id, fn, token);
        } else if (add) {
            ret(static_cast<uint32_t>(alengine::SourceAddNotification(sid, id, who)));
        } else {
            alengine::SourceRemoveNotification(sid, id, who);
        }
        trace(@"%s source %u id %#x", sym.c_str() + 1, sid, id);
        return true;
    }
    if (sym == "_alBufferDataStatic") {
        // The real extension keeps the caller's buffer instead of copying it,
        // which would mean trusting the guest to outlive the buffer. Copying is
        // the same thing to the guest and cannot dangle.
        ALuint buf = a.u();
        ALenum fmt = a.i();
        uint32_t data = a.u();
        ALsizei size = a.i();
        ALsizei freq = a.i();
        trace(@"alBufferDataStatic buffer %u fmt %#x %d bytes at %d Hz "
              @"(%.2f s if 16-bit mono)", buf, fmt, size, freq,
              freq > 0 ? size / 2.0 / freq : 0.0);
        noteFormat("alBufferDataStatic", buf, fmt);
        AL_BufferData(buf, fmt, ptr(data), size, freq);
        return true;
    }
    if (sym == "_alcGetEnumValue") {
        ALCdevice* d = static_cast<ALCdevice*>(handle(a.u()));
        std::string name = gstr(a.u());
        ret(static_cast<uint32_t>(AL_cGetEnumValue(d, name.c_str())));
        return true;
    }
    // ---- ALC: recording
    //
    // A capture device is a device of its own kind, opened and closed with
    // calls of its own, so it has a list of its own for teardown. What the
    // guest reads it into is its own buffer, measured here against the format
    // the device was opened with before a byte is written.
    if (sym == "_alcCaptureOpenDevice") {
        uint32_t name = a.u();
        std::string s = gstr(name);
        const ALCuint freq = a.u();
        const ALCenum fmt = a.i();
        const ALCsizei size = a.i();
        ALCdevice* d = AL_cCaptureOpenDevice(name ? s.c_str() : nullptr, freq, fmt, size);
        if (d) capture_devices_.push_back({d, fmt == AL_FORMAT_STEREO16 ? 4u
                                              : fmt == AL_FORMAT_MONO16 || fmt == AL_FORMAT_STEREO8 ? 2u
                                                                                                    : 1u});
        ret(token(d));
        return true;
    }
    if (sym == "_alcCaptureCloseDevice" || sym == "_alcCaptureStart" ||
        sym == "_alcCaptureStop" || sym == "_alcCaptureSamples") {
        ALCdevice* d = static_cast<ALCdevice*>(handle(a.u()));
        auto it = std::find_if(capture_devices_.begin(), capture_devices_.end(),
                               [d](const CaptureDevice& c) { return c.device == d; });
        if (!d || it == capture_devices_.end()) {
            if (sym == "_alcCaptureCloseDevice") ret(ALC_FALSE);
            return true;
        }
        if (sym == "_alcCaptureStart") AL_cCaptureStart(d);
        else if (sym == "_alcCaptureStop") AL_cCaptureStop(d);
        else if (sym == "_alcCaptureSamples") {
            const uint32_t buf = a.u();
            const ALCsizei n = a.i();
            const uint64_t bytes = n > 0 ? static_cast<uint64_t>(n) * it->frame : 0;
            if (bytes && (!buf || memory.regionEnd(buf) < uint64_t(buf) + bytes)) {
                if (err) *err = "alcCaptureSamples: buffer is not mapped guest memory";
                return false;
            }
            if (bytes) AL_cCaptureSamples(d, ptr(buf), n);
        } else {
            const ALCboolean closed = AL_cCaptureCloseDevice(d);
            if (closed) capture_devices_.erase(it);
            ret(closed);
        }
        return true;
    }
    if (sym == "_alcGetIntegerv") {
        ALCdevice* d = static_cast<ALCdevice*>(handle(a.u()));
        ALCenum p = a.i();
        ALCsizei n = a.i();
        AL_cGetIntegerv(d, p, n, static_cast<ALCint*>(ptr(a.u())));
        return true;
    }

    // ---- AL: errors and extensions
    //
    // alGetString of an enum there is no string for: a null, and
    // AL_INVALID_ENUM for the guest's next alGetError, with a context or none
    // -- an iPhone 5's answer on iOS 9.0.2 (tools/devprobe's
    // fw.openal.alGetString) and macOS's framework's -- on either backend. The
    // strings themselves are the libc bridge's, which has the guest's memory
    // to keep them in (call_icu.mm), and which hands this one here: declined,
    // a call this side has no string for goes on to it.
    if (sym == "_alGetString") {
        if (!alengine::StringOf(static_cast<int>(cpu.r[0]))) {
            refuse(AL_INVALID_ENUM);
            ret(0);
            return true;
        }
        --calls_;
        return false;
    }
    if (sym == "_alGetError") {
        // A later error was set while the held one was pending, which OpenAL
        // would not have kept; it is read out and dropped.
        const ALenum later = AL_GetError();
        const ALenum e = held_error_ ? static_cast<ALenum>(held_error_) : later;
        held_error_ = 0;
        held_without_context_ = false;
        trace(@"alGetError -> %#x", e);
        ret(static_cast<uint32_t>(e));
        return true;
    }
    if (sym == "_alIsExtensionPresent") {
        std::string name = gstr(a.u());
        ret(AL_IsExtensionPresent(name.c_str()));
        return true;
    }
    if (sym == "_alGetEnumValue") {
        std::string name = gstr(a.u());
        ret(static_cast<uint32_t>(AL_GetEnumValue(name.c_str())));
        return true;
    }

    // ---- AL: global state, read back
    //
    // Every type asks the same question, so each is answered from one double:
    // a float comes back in r0 and a double in r0 and r1, softfp's way.
    if (sym == "_alGetInteger" || sym == "_alGetBoolean" || sym == "_alGetFloat" ||
        sym == "_alGetDouble") {
        const double v = AL_GetGlobal(a.i());
        if (sym == "_alGetFloat") {
            const float f = static_cast<float>(v);
            uint32_t bits;
            memcpy(&bits, &f, 4);
            ret(bits);
        } else if (sym == "_alGetDouble") {
            uint64_t bits;
            memcpy(&bits, &v, 8);
            cpu.r[0] = static_cast<uint32_t>(bits);
            cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        } else if (sym == "_alGetBoolean") {
            ret(v != 0.0 ? AL_TRUE : AL_FALSE);
        } else {
            ret(static_cast<uint32_t>(static_cast<int32_t>(v)));
        }
        return true;
    }
    if (sym == "_alGetIntegerv" || sym == "_alGetBooleanv" || sym == "_alGetFloatv" ||
        sym == "_alGetDoublev") {
        const double v = AL_GetGlobal(a.i());
        const uint32_t out = a.u();
        const uint32_t width = sym == "_alGetDoublev" ? 8 : sym == "_alGetBooleanv" ? 1 : 4;
        if (!out || memory.regionEnd(out) < uint64_t(out) + width) return true;
        if (sym == "_alGetDoublev") memory.write<double>(out, v);
        else if (sym == "_alGetFloatv") memory.write<float>(out, static_cast<float>(v));
        else if (sym == "_alGetBooleanv") memory.write<uint8_t>(out, v != 0.0 ? AL_TRUE : AL_FALSE);
        else memory.write<int32_t>(out, static_cast<int32_t>(v));
        return true;
    }

    // ---- AL: buffers
    if (sym == "_alGenBuffers") {
        ALsizei n = a.i();
        ALuint* names = static_cast<ALuint*>(ptr(a.u()));
        AL_GenBuffers(n, names);
        trace(@"alGenBuffers %d -> %u..%u", n, n > 0 && names ? names[0] : 0,
              n > 0 && names ? names[n - 1] : 0);
        quietly([&] {
            for (ALsizei i = 0; names && i < n; ++i)
                if (AL_IsBuffer(names[i])) buffers_.insert(names[i]);
        });
        return true;
    }
    if (sym == "_alDeleteBuffers") {
        ALsizei n = a.i();
        const ALuint* names = static_cast<const ALuint*>(ptr(a.u()));
        AL_DeleteBuffers(n, names);
        // Only with a context current, because without one the delete cannot
        // have happened and the question is not answered either: OpenAL says
        // no to everything. A guest that deletes its sounds after making no
        // context current still has every one of them. That was so when it was
        // found; measured on 2026-12-13, macOS 26.7's framework and iOS 27.2's
        // in the simulator delete a buffer, and answer alIsBuffer, with no
        // context and with no device (docs/audio.md), as the engine now does.
        // A delete is still believed only with a context current, and the rest
        // given back through a context of this side's own at teardown: on a
        // framework that answers as those do it costs only a wrong count in the
        // teardown's log line, and on one that answers as the older one did it
        // is what keeps the guest's sounds from staying for the process's life.
        quietly([&] {
            for (ALsizei i = 0; names && i < n && AL_cGetCurrentContext(); ++i)
                if (!AL_IsBuffer(names[i])) buffers_.erase(names[i]);
        });
        return true;
    }
    if (sym == "_alIsBuffer") { ret(AL_IsBuffer(a.u())); return true; }
    if (sym == "_alBufferData") {
        ALuint buf = a.u();
        ALenum fmt = a.i();
        uint32_t data = a.u();
        ALsizei size = a.i();
        ALsizei freq = a.i();
        // The guest's PCM stays in the guest window; OpenAL copies it, so
        // pointing the driver straight at guest memory is enough -- but only
        // once the range is known to be there. A guest that did not check its
        // own malloc would otherwise have OpenAL read from nothing.
        // Refused as OpenAL refuses it, with AL_INVALID_VALUE for the guest's
        // next alGetError, rather than by ending the guest's call: a loader
        // that did not check its decode stopped there, half way through its
        // loading phase, when a device would have gone on with one sound
        // silent.
        if (size < 0 || (size && (!data || memory.regionEnd(data) <
                                             uint64_t(data) + uint32_t(size)))) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 4)
                NSLog(@"ios32: alBufferData of %d bytes at %#x, which is not guest memory; "
                      @"AL_INVALID_VALUE", size, data);
            // After what OpenAL has pending, which is the first error and so
            // the guest's: it used to be dropped for this one.
            refuse(AL_INVALID_VALUE);
            return true;
        }
        trace(@"alBufferData buffer %u fmt %#x %d bytes at %d Hz", buf, fmt,
              size, freq);
        noteFormat("alBufferData", buf, fmt);
        AL_BufferData(buf, fmt, ptr(data), size, freq);
        return true;
    }
    if (sym == "_alGetBufferi") {
        ALuint b = a.u();
        ALenum p = a.i();
        AL_GetBufferi(b, p, static_cast<ALint*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alGetBufferf") {
        ALuint b = a.u();
        ALenum p = a.i();
        void* v = ptr(a.u());
        // iOS's framework reads the buffer of a name that is not one: its
        // alGetBufferf faulted at 0x130 on a name that is none (the iOS 27.2
        // simulator). The null buffer, which alIsBuffer says is one, it
        // answers, and so it does alGetBufferi, alGetBufferiv, alGetBufferfv,
        // alGetBuffer3f, alGetBuffer3i, alBufferi and alBufferf of a name that
        // is none and of 0: this one call alone. macOS's answers AL_INVALID_VALUE --
        // not AL_INVALID_NAME -- and writes nothing, as the engine does, and
        // so does this where iosGuards() says, before the framework is asked.
        if (!g_engine_backend && iosGuards()) {
            ALboolean is = AL_FALSE;
            quietly([&] { is = AL_IsBuffer(b); });
            if (!is) {
                refuse(AL_INVALID_VALUE);
                saidIosGuard("alGetBufferf of a name that is no buffer");
                return true;
            }
        }
        AL_GetBufferf(b, p, static_cast<ALfloat*>(v));
        return true;
    }
    if (sym == "_alGetBufferiv" || sym == "_alGetBufferfv") {
        ALuint b = a.u();
        ALenum p = a.i();
        void* v = ptr(a.u());
        if (sym == "_alGetBufferiv") AL_GetBufferiv(b, p, static_cast<ALint*>(v));
        else AL_GetBufferfv(b, p, static_cast<ALfloat*>(v));
        return true;
    }
    if (sym == "_alGetBuffer3i" || sym == "_alGetBuffer3f") {
        ALuint b = a.u();
        ALenum p = a.i();
        void* x = ptr(a.u());
        void* y = ptr(a.u());
        void* z = ptr(a.u());
        if (sym == "_alGetBuffer3i")
            AL_GetBuffer3i(b, p, static_cast<ALint*>(x), static_cast<ALint*>(y), static_cast<ALint*>(z));
        else
            AL_GetBuffer3f(b, p, static_cast<ALfloat*>(x), static_cast<ALfloat*>(y), static_cast<ALfloat*>(z));
        return true;
    }
    if (sym == "_alBufferf") { ALuint b = a.u(); ALenum p = a.i(); AL_Bufferf(b, p, a.f()); return true; }
    if (sym == "_alBufferi") { ALuint b = a.u(); ALenum p = a.i(); AL_Bufferi(b, p, a.i()); return true; }
    if (sym == "_alBuffer3f") {
        ALuint b = a.u();
        ALenum p = a.i();
        float x = a.f(), y = a.f(), z = a.f();
        AL_Buffer3f(b, p, x, y, z);
        return true;
    }
    if (sym == "_alBuffer3i") {
        ALuint b = a.u();
        ALenum p = a.i();
        ALint x = a.i(), y = a.i(), z = a.i();
        AL_Buffer3i(b, p, x, y, z);
        return true;
    }
    if (sym == "_alBufferfv") { ALuint b = a.u(); ALenum p = a.i(); AL_Bufferfv(b, p, static_cast<const ALfloat*>(ptr(a.u()))); return true; }
    if (sym == "_alBufferiv") { ALuint b = a.u(); ALenum p = a.i(); AL_Bufferiv(b, p, static_cast<const ALint*>(ptr(a.u()))); return true; }

    // ---- AL: sources
    if (sym == "_alGenSources") {
        ALsizei n = a.i();
        ALuint* names = static_cast<ALuint*>(ptr(a.u()));
        AL_GenSources(n, names);
        trace(@"alGenSources %d -> %u..%u", n, n > 0 && names ? names[0] : 0,
              n > 0 && names ? names[n - 1] : 0);
        quietly([&] {
            void* const made_in = AL_cGetCurrentContext();
            for (ALsizei i = 0; made_in && names && i < n; ++i)
                if (AL_IsSource(names[i])) sources_[made_in].insert(names[i]);
        });
        return true;
    }
    if (sym == "_alDeleteSources") {
        ALsizei n = a.i();
        const ALuint* names = static_cast<const ALuint*>(ptr(a.u()));
        AL_DeleteSources(n, names);
        quietly([&] {
            // Asked in the current context, about what was made in it.
            auto mine = sources_.find(AL_cGetCurrentContext());
            for (ALsizei i = 0; names && i < n && AL_cGetCurrentContext(); ++i)
                if (mine != sources_.end() && mine->second.count(names[i]) &&
                    !AL_IsSource(names[i]))
                    mine->second.erase(names[i]);
        });
        return true;
    }
    if (sym == "_alIsSource") { ret(AL_IsSource(a.u())); return true; }
    if (sym == "_alSourcePlay") {
        ALuint s = a.u();
        trace(@"alSourcePlay source %u", s);
        AL_SourcePlay(s);
        return true;
    }
    if (sym == "_alSourceStop") {
        ALuint s = a.u();
        trace(@"alSourceStop source %u", s);
        AL_SourceStop(s);
        return true;
    }
    if (sym == "_alSourcePause") {
        ALuint s = a.u();
        trace(@"alSourcePause source %u", s);
        AL_SourcePause(s);
        return true;
    }
    if (sym == "_alSourceRewind") {
        ALuint s = a.u();
        trace(@"alSourceRewind source %u", s);
        AL_SourceRewind(s);
        return true;
    }
    if (sym == "_alSourcef") {
        ALuint s = a.u();
        ALenum p = a.i();
        float v = a.f();
        trace(@"alSourcef source %u %#x = %g", s, p, v);
        // A gain bound past the range OpenAL 1.1 gives it, held to the range.
        // iPhone OS's own OpenAL took AL_MAX_GAIN 2.0 without a word; today's
        // answers it AL_INVALID_VALUE, and a game that checks alGetError
        // after setting up its sources calls exit(1) on any error at all.
        // The bound means the same at 1.0: OpenAL clamps the effective gain to
        // it, and a gain above one is clipped by the mixer either way.
        if ((p == AL_MAX_GAIN || p == AL_MIN_GAIN) && (v < 0.0f || v > 1.0f)) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 4)
                NSLog(@"ios32: alSourcef %s %g held to %g, the range today's OpenAL takes",
                      p == AL_MAX_GAIN ? "AL_MAX_GAIN" : "AL_MIN_GAIN", v,
                      v < 0.0f ? 0.0 : 1.0);
            v = v < 0.0f ? 0.0f : 1.0f;
        }
        AL_Sourcef(s, p, v);
        return true;
    }
    if (sym == "_alSource3f") {
        ALuint s = a.u();
        ALenum p = a.i();
        float x = a.f(), y = a.f(), z = a.f();
        AL_Source3f(s, p, x, y, z);
        return true;
    }
    if (sym == "_alSourcefv") {
        ALuint s = a.u();
        ALenum p = a.i();
        const uint32_t at = a.u();
        const ALfloat* v = static_cast<const ALfloat*>(ptr(at));
        // An offset's word, as alSourceiv's: read only where the framework is
        // guarded, the property is an offset and the word is there to read.
        if (!g_engine_backend && iosGuards() &&
            (p == AL_SEC_OFFSET || p == AL_SAMPLE_OFFSET || p == AL_BYTE_OFFSET) && at &&
            memory.readable(at, 4) && offsetRefused(s, p, *v, "alSourcefv of a negative offset"))
            return true;
        AL_Sourcefv(s, p, v);
        return true;
    }
    if (sym == "_alSourcei") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALint v = a.i();
        trace(@"alSourcei source %u %#x = %d", s, p, v);
        if (offsetRefused(s, p, v, "alSourcei of a negative offset")) return true;
        AL_Sourcei(s, p, v);
        return true;
    }
    if (sym == "_alGetSourcefv") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALfloat* v = static_cast<ALfloat*>(ptr(a.u()));
        AL_GetSourcefv(s, p, v);
        trace(@"alGetSourcefv source %u %#x -> %g", s, p, v ? v[0] : 0.0f);
        return true;
    }
    if (sym == "_alGetSourcef") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALfloat* v = static_cast<ALfloat*>(ptr(a.u()));
        AL_GetSourcef(s, p, v);
        trace(@"alGetSourcef source %u %#x -> %g", s, p, v ? *v : 0.0f);
        return true;
    }
    if (sym == "_alGetSourcei") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALint* v = static_cast<ALint*>(ptr(a.u()));
        AL_GetSourcei(s, p, v);
        // Read back out of the guest's own out-parameter. Asking AL again
        // would be a second query with its own timing, which is exactly what
        // must not happen here.
        trace(@"alGetSourcei source %u %#x -> %#x", s, p, v ? *v : 0);
        return true;
    }
    if (sym == "_alGetSource3f") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALfloat* x = static_cast<ALfloat*>(ptr(a.u()));
        ALfloat* y = static_cast<ALfloat*>(ptr(a.u()));
        AL_GetSource3f(s, p, x, y, static_cast<ALfloat*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alSource3i") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALint x = a.i(), y = a.i(), z = a.i();
        AL_Source3i(s, p, x, y, z);
        return true;
    }
    if (sym == "_alSourceiv") {
        ALuint s = a.u();
        ALenum p = a.i();
        const uint32_t at = a.u();
        const ALint* v = static_cast<const ALint*>(ptr(at));
        // An offset's word, as alSourcei's: read only where the framework is
        // guarded, the property is an offset and the word is there to read.
        if (!g_engine_backend && iosGuards() &&
            (p == AL_SEC_OFFSET || p == AL_SAMPLE_OFFSET || p == AL_BYTE_OFFSET) && at &&
            memory.readable(at, 4) && offsetRefused(s, p, *v, "alSourceiv of a negative offset"))
            return true;
        AL_Sourceiv(s, p, v);
        return true;
    }
    if (sym == "_alGetSourceiv") {
        ALuint s = a.u();
        ALenum p = a.i();
        AL_GetSourceiv(s, p, static_cast<ALint*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alGetSource3i") {
        ALuint s = a.u();
        ALenum p = a.i();
        ALint* x = static_cast<ALint*>(ptr(a.u()));
        ALint* y = static_cast<ALint*>(ptr(a.u()));
        AL_GetSource3i(s, p, x, y, static_cast<ALint*>(ptr(a.u())));
        return true;
    }
    // The vector forms of play, stop, pause and rewind: the same call once per
    // name, which is all the framework does with them, and on the engine the
    // only way there is.
    if (sym == "_alSourcePlayv" || sym == "_alSourceStopv" || sym == "_alSourcePausev" ||
        sym == "_alSourceRewindv") {
        const ALsizei n = a.i();
        const uint32_t names = a.u();
        if (n <= 0 || !names || memory.regionEnd(names) < uint64_t(names) + 4ull * n) return true;
        for (ALsizei i = 0; i < n; ++i) {
            const ALuint s = memory.read<uint32_t>(names + 4 * static_cast<uint32_t>(i));
            if (sym == "_alSourcePlayv") AL_SourcePlay(s);
            else if (sym == "_alSourceStopv") AL_SourceStop(s);
            else if (sym == "_alSourcePausev") AL_SourcePause(s);
            else AL_SourceRewind(s);
        }
        trace(@"%s %d sources, first %u", sym.c_str() + 1, n, memory.read<uint32_t>(names));
        return true;
    }
    if (sym == "_alSourceQueueBuffers") {
        ALuint s = a.u();
        ALsizei n = a.i();
        const ALuint* b = static_cast<const ALuint*>(ptr(a.u()));
        trace(@"alSourceQueueBuffers source %u n %d first %u", s, n,
              n > 0 && b ? b[0] : 0);
        AL_SourceQueueBuffers(s, n, b);
        return true;
    }
    if (sym == "_alSourceUnqueueBuffers") {
        ALuint s = a.u();
        ALsizei n = a.i();
        ALuint* b = static_cast<ALuint*>(ptr(a.u()));
        AL_SourceUnqueueBuffers(s, n, b);
        trace(@"alSourceUnqueueBuffers source %u n %d first %u", s, n,
              n > 0 && b ? b[0] : 0);
        return true;
    }

    // ---- AL: listener
    if (sym == "_alListenerf") {
        ALenum p = a.i();
        float v = a.f();
        // A crawl's silence is the listener's gain at zero, whatever the
        // guest sets; see audio_mute.h. A zero reaches the framework as
        // kSilentListenerGain, which it does not refuse (AL_Listenerf).
        if (p == AL_GAIN && ios32::guestAudioMuted()) v = 0.0f;
        AL_Listenerf(p, v);
        return true;
    }
    if (sym == "_alListener3f") {
        ALenum p = a.i();
        float x = a.f(), y = a.f(), z = a.f();
        AL_Listener3f(p, x, y, z);
        return true;
    }
    if (sym == "_alListenerfv") {
        ALenum p = a.i();
        AL_Listenerfv(p, static_cast<const ALfloat*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alGetListenerf") {
        ALenum p = a.i();
        AL_GetListenerf(p, static_cast<ALfloat*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alGetListenerfv") {
        ALenum p = a.i();
        AL_GetListenerfv(p, static_cast<ALfloat*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alGetListener3f") {
        ALenum p = a.i();
        ALfloat* x = static_cast<ALfloat*>(ptr(a.u()));
        ALfloat* y = static_cast<ALfloat*>(ptr(a.u()));
        AL_GetListener3f(p, x, y, static_cast<ALfloat*>(ptr(a.u())));
        return true;
    }
    if (sym == "_alListeneri") { ALenum p = a.i(); AL_Listeneri(p, a.i()); return true; }
    if (sym == "_alListener3i") {
        ALenum p = a.i();
        ALint x = a.i(), y = a.i(), z = a.i();
        AL_Listener3i(p, x, y, z);
        return true;
    }
    if (sym == "_alListeneriv") { ALenum p = a.i(); AL_Listeneriv(p, static_cast<const ALint*>(ptr(a.u()))); return true; }
    if (sym == "_alGetListeneri") { ALenum p = a.i(); AL_GetListeneri(p, static_cast<ALint*>(ptr(a.u()))); return true; }
    if (sym == "_alGetListeneriv") { ALenum p = a.i(); AL_GetListeneriv(p, static_cast<ALint*>(ptr(a.u()))); return true; }
    if (sym == "_alGetListener3i") {
        ALenum p = a.i();
        ALint* x = static_cast<ALint*>(ptr(a.u()));
        ALint* y = static_cast<ALint*>(ptr(a.u()));
        AL_GetListener3i(p, x, y, static_cast<ALint*>(ptr(a.u())));
        return true;
    }

    // ---- AL: global state
    if (sym == "_alDistanceModel") { AL_DistanceModel(a.i()); return true; }
    if (sym == "_alDopplerFactor") { AL_DopplerFactor(a.f()); return true; }
    if (sym == "_alSpeedOfSound") { AL_SpeedOfSound(a.f()); return true; }
    if (sym == "_alDopplerVelocity") { AL_DopplerVelocity(a.f()); return true; }
    if (sym == "_alEnable") { AL_Enable(a.i()); return true; }
    if (sym == "_alDisable") { AL_Disable(a.i()); return true; }
    if (sym == "_alIsEnabled") { ret(AL_IsEnabled(a.i())); return true; }

    // Not an AL entry point after all -- `_alloc`-style names share the prefix.
    --calls_;
    return false;
}

void AlBridge::teardown() {
    if (hearing_) {
        if (alcGetCurrentContext() == heard_context_) {
            drainHeard();
            capturer().stop();
        }
        hearing_ = false;
    }
    // Said even when the guest destroyed the context it was heard in before
    // the session ended.
    if (heard_any_) {
        heard_any_ = false;
        heard_context_ = nullptr;
        NSLog(@"ios32: OpenAL output heard: %llu frames, the loudest sample %d of 32767%s",
              (unsigned long long)heard_frames_, heard_peak_,
              guestAudioMuted() ? " (muted)" : "");
        heard_frames_ = 0;
        heard_peak_ = 0;
    }
    // A recording left running, stopped and closed before anything else: it
    // holds the microphone, which the next app may want.
    for (const CaptureDevice& c : capture_devices_) {
        AL_cCaptureStop(static_cast<ALCdevice*>(c.device));
        AL_cCaptureCloseDevice(static_cast<ALCdevice*>(c.device));
    }
    capture_devices_.clear();
    // The refusals of this session, counted, and the error the last of them
    // left: neither is the next guest's.
    if (refused_contexts_)
        NSLog(@"ios32: alcMakeContextCurrent refused what was no context %llu time%s",
              (unsigned long long)refused_contexts_, refused_contexts_ == 1 ? "" : "s");
    refused_contexts_ = 0;
    alc_error_ = 0;
    visited_contexts_.clear();
    if (devices_.empty() && contexts_.empty() && buffers_.empty() && sources_.empty()) {
        live_contexts_.clear();
        context_device_.clear();
        handles_.clear();
        return;
    }
    size_t had_sources = 0, gone_sources = 0;
    for (const auto& [c, names] : sources_) had_sources += names.size();
    const size_t had_buffers = buffers_.size();
    // A source is a name only in the context that made it, so each context is
    // made current in turn and gives back the sources made in it. Stopped
    // before it goes, and deleted before any buffer: a buffer a source still
    // holds cannot be deleted.
    //
    // Only the contexts the guest has not destroyed, and whose device it has
    // not closed. Which those are is this side's own record and not a
    // question for the library: it answers that a destroyed context can be
    // made current, and faults when one is destroyed a second time. Each is
    // taken out of the record as it is met, so one listed twice is met once.
    std::vector<void*> alive;
    for (void* c : contexts_) {
        if (!live_contexts_.erase(c)) continue;
        if (!AL_cMakeContextCurrent(static_cast<ALCcontext*>(c))) continue;
        alive.push_back(c);
        if (auto mine = sources_.find(c); mine != sources_.end()) {
            for (ALuint name : mine->second) {
                AL_SourceStop(name);
                AL_DeleteSources(1, &name);
                if (!AL_IsSource(name)) ++gone_sources;
            }
            sources_.erase(mine);
        }
        // A buffer is the device's, and any context on it may delete one.
        for (auto it = buffers_.begin(); it != buffers_.end();) {
            ALuint name = *it;
            if (AL_IsBuffer(name)) AL_DeleteBuffers(1, &name);
            it = AL_IsBuffer(name) ? std::next(it) : buffers_.erase(it);
        }
    }
    AL_cMakeContextCurrent(nullptr);
    for (void* c : alive) AL_cDestroyContext(static_cast<ALCcontext*>(c));
    // Closed whatever it still holds: the framework closes a device with
    // buffers on it and answers ALC_TRUE, as the engine does (measured on
    // macOS 26.7 by m32run --aldiff; it was once thought to refuse). The
    // buffers are deleted above all the same, and the count said below.
    size_t closed = 0;
    for (void* d : devices_)
        if (AL_cCloseDevice(static_cast<ALCdevice*>(d))) ++closed;
    // Buffers whose context is already gone: the guest's own teardown can
    // destroy its context and close its device after its deletes have failed,
    // and a buffer could only be deleted with some context current. So one is
    // made for the purpose and taken down again -- kept though the frameworks
    // measured on 2026-12-13 delete with none (see _alDeleteBuffers above).
    if (!buffers_.empty()) {
        ALCdevice* d = AL_cOpenDevice(nullptr);
        ALCcontext* c = d ? AL_cCreateContext(d, nullptr) : nullptr;
        if (c) {
            AL_cMakeContextCurrent(c);
            for (auto it = buffers_.begin(); it != buffers_.end();) {
                ALuint name = *it;
                if (AL_IsBuffer(name)) AL_DeleteBuffers(1, &name);
                it = AL_IsBuffer(name) ? std::next(it) : buffers_.erase(it);
            }
            AL_cMakeContextCurrent(nullptr);
            AL_cDestroyContext(c);
        }
        if (d) AL_cCloseDevice(d);
    }
    AL_GetError();  // sticky, and nothing of this session's is left to report it to
    held_error_ = 0;
    // And ALC's, which is just as sticky and is the device layer's: telling a
    // destroyed context from a live one above is done by failing to make it
    // current, and the ALC_INVALID_CONTEXT that leaves was the next guest's
    // first answer. OgreOggSound opens a device, asks alcGetError, throws
    // "Unable to open device" on that stale 0xA002 with the device still open
    // -- so its own open after it finds the one device taken -- and plays with
    // no listener until it faults.
    AL_cGetError(nullptr);
    NSLog(@"ios32: OpenAL given back: %zu of %zu sources and %zu of %zu buffers "
          @"deleted, %zu context%s destroyed, %zu of %zu device%s closed",
          gone_sources, had_sources,
          had_buffers - buffers_.size(), had_buffers, alive.size(),
          alive.size() == 1 ? "" : "s", closed, devices_.size(),
          devices_.size() == 1 ? "" : "s");
    contexts_.clear();
    live_contexts_.clear();
    context_device_.clear();
    devices_.clear();
    sources_.clear();
    buffers_.clear();
    handles_.clear();
}

}  // namespace ios32

#pragma clang diagnostic pop

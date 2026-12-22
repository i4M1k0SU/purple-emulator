// Part of core/host/m32run.cpp: `m32run IMAGE --classes 0 --aldiff`, the same
// OpenAL calls asked of Apple's OpenAL and of the AVAudioEngine backend
// (core/src/al_engine.mm), side by side.
//
// The engine backend is to become the default one day, and the only way to
// know it may is to ask both implementations the same questions and read the
// answers next to each other. Each is asked through an AlBridge of its own --
// the guest's door, with everything the bridge already corrects about the
// framework (a listener gain of zero, gain bounds, the errors it holds) -- so
// the reference is the framework as a guest is answered by it, not the bare
// library. The script is one function run twice, once per backend, so the two
// lists of steps line up one for one; nothing in it branches on an answer.
//
// Every step prints `label: fw=... | eng=...` and DIFF where the two differ,
// with alGetError and alcGetError read after it. A getter writes into words
// holding a canary, and `n=` is how many of them it wrote: a getter that writes
// three words where the guest gave it one has written over the guest's stack.
// Answers that depend on time are asked well clear of the edge -- a state long
// after a short sound's end, or early in a long one -- and when a sound ends is
// put in a bucket a few mixer periods wide (see timing()), so the comparison
// is exact and does not flap.
//
// It makes no sound: every buffer is silence, and the listener's gain is zero
// (which the bridge hands the framework as a gain it does accept, 1e-7). tests/
// checks/audio.py runs it and holds every DIFF to a list of the known ones.
// Every buffer is read on its way to a backend and the process ends at one
// that is not silence (Run::mustBeSilence, in run() only: m32run --alsound's
// Run hands over sines on purpose).
//
// The app compiles this file too, by including it, and runs it when launched
// with IOS32_ALDIFF (core/host/guest_runtime/aldiff_in_app.mm), so the same
// steps are asked of iOS's OpenAL and of the engine on iOS.
//
// After the steps, the memory each backend keeps over a number of screen-like
// cycles: open, make sources and buffers, fill, play, take everything back,
// close. The footprint after each cycle is printed per backend; and after each
// thousand of six thousand seeks of one playing source, with, on the engine,
// how many of the buffers those seeks cut are still alive at the end.
#include <mach/mach.h>
#include <TargetConditionals.h>
#if !TARGET_OS_IPHONE
#include <CoreAudio/AudioHardware.h>
#endif

#include "ios32/al_bridge.h"
#include "ios32/al_engine.h"

extern "C" void* objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void*);

namespace aldiff {

constexpr uint32_t kBase = 0xC0800000u, kSpan = 0x100000u;
constexpr uint32_t kOut = kBase + 0x100;     // 32 words, a canary in each
constexpr uint32_t kArgs = kBase + 0x400;    // vectors handed in
constexpr uint32_t kNames = kBase + 0x1000;  // up to 1024 names
constexpr uint32_t kStack = kBase + 0xF000;
constexpr uint32_t kPcm = kBase + 0x10000;   // silence
constexpr uint32_t kPcmSpan = kSpan - 0x10000;
constexpr uint32_t kCanary = 0xA5A5A5A5u;
constexpr int kOutWords = 32;

// The enums, written down rather than included: this file is C++ and the
// values are fixed by the specification.
enum : uint32_t {
    kSourceRelative = 0x202, kConeInner = 0x1001, kConeOuter = 0x1002, kPitch = 0x1003,
    kPosition = 0x1004, kDirection = 0x1005, kVelocity = 0x1006, kLooping = 0x1007,
    kBuffer = 0x1009, kGain = 0x100A, kMinGain = 0x100D, kMaxGain = 0x100E,
    kOrientation = 0x100F, kSourceState = 0x1010, kInitial = 0x1011, kPlaying = 0x1012,
    kPaused = 0x1013, kStopped = 0x1014, kQueued = 0x1015, kProcessed = 0x1016,
    kRefDistance = 0x1020, kRolloff = 0x1021, kConeOuterGain = 0x1022, kMaxDistance = 0x1023,
    kSecOffset = 0x1024, kSampleOffset = 0x1025, kByteOffset = 0x1026, kSourceType = 0x1027,
    kStatic = 0x1028, kStreaming = 0x1029, kUndetermined = 0x1030,
    kMono8 = 0x1100, kMono16 = 0x1101, kStereo8 = 0x1102, kStereo16 = 0x1103,
    kMonoIma4 = 0x1300, kMonoFloat32 = 0x10010, kStereoFloat32 = 0x10011,
    kFrequency = 0x2001, kBits = 0x2002, kChannels = 0x2003, kSize = 0x2004,
    kDopplerFactor = 0xC000, kSpeedOfSound = 0xC003, kDistanceModel = 0xD000,
    kLinearDistance = 0xD003, kUnknownEnum = 0x9999, kNoSuchName = 0xFFFF,
    kAlcMajor = 0x1000, kAlcMinor = 0x1001, kAlcAttributesSize = 0x1002, kAlcAllAttributes = 0x1003,
    kAlcFrequency = 0x1007, kAlcRefresh = 0x1008, kAlcSync = 0x1009, kAlcMonoSources = 0x1010,
    kAlcStereoSources = 0x1011, kAlcCaptureSamples = 0x312,
};

inline uint32_t bitsOf(float f) {
    uint32_t b;
    memcpy(&b, &f, 4);
    return b;
}
inline float floatOf(uint32_t b) {
    float f;
    memcpy(&f, &b, 4);
    return f;
}
inline void sleepMs(int ms) { usleep(static_cast<useconds_t>(ms) * 1000); }

inline std::string hex(uint32_t v) {
    char b[16];
    snprintf(b, sizeof b, "%#x", v);
    return b;
}

inline std::string stateName(uint32_t s) {
    switch (s) {
        case kInitial: return "INITIAL";
        case kPlaying: return "PLAYING";
        case kPaused: return "PAUSED";
        case kStopped: return "STOPPED";
        case kCanary: return "untouched";
        default: return hex(s);
    }
}
inline std::string typeName(uint32_t t) {
    switch (t) {
        case kStatic: return "STATIC";
        case kStreaming: return "STREAMING";
        case kUndetermined: return "UNDETERMINED";
        case kCanary: return "untouched";
        default: return hex(t);
    }
}

struct Step {
    std::string label, value;
};

// Whether every buffer handed to a backend must be silence
// (Run::mustBeSilence): set by run(), which m32run's --aldiff and the app's
// IOS32_ALDIFF go through, and by nothing else -- m32run --alsound uses Run
// too, and hands it sines on purpose, its process made inaudible first.
inline bool g_only_silence = false;
// IOS32_ALDIFF_LOUD=1 (see run()): one byte of the next buffer handed over
// is made loud, so that the guard is seen to end the run at it.
inline bool g_loud_once = false;
// Which framework's rules the engine answers by (alengine::SetIOSLawForTesting):
// -1 the platform's -- macOS's on a Mac, iOS's in the app on iOS -- or, with
// IOS32_ALDIFF_LAW=ios or =macos (see run()), iOS's (1) or macOS's (0), set
// on every engine Run as it is made, since alengine::Reset() puts the
// platform's back. tests/checks/audio.py runs the script on a Mac with iOS's
// and holds the engine's answers to iOS's framework's, recorded in the iOS
// simulator (tests/data/aldiff-ios-27.2.txt).
inline int g_engine_law = -1;

// This process made inaudible, read back: kAudioHardwarePropertyProcessIsAudible
// 0 on the system object, as m32run --alsound does. A Mac's only.
inline bool madeInaudible() {
#if TARGET_OS_IPHONE
    return false;
#else
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyProcessIsAudible, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    UInt32 v = 0, size = sizeof v;
    const OSStatus st = AudioObjectSetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, sizeof v, &v);
    v = 0xFFFFFFFFu;
    const bool read = AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size, &v) == noErr;
    printf("  silence: ProcessIsAudible set to 0 (status %d), reads %u\n", static_cast<int>(st),
           read ? v : 0xFFFFFFFEu);
    return st == noErr && read && v == 0;
#endif
}

// One backend's answers: an AlBridge of its own, a device and a context made
// current, the listener silent.
class Run {
public:
    Run(Interpreter& cpu, GuestMemory& memory, bool engine)
        : cpu_(cpu), memory_(memory), engine_(engine) {
        AlBridge::useEngineBackend(engine);
        if (engine && g_engine_law >= 0) alengine::SetIOSLawForTesting(g_engine_law);
    }
    // Everything given back as a session's end gives it back, and the
    // engine's own state with it, before the other backend is asked.
    ~Run() {
        al_.teardown();
        if (engine_) alengine::Reset();
        AlBridge::useEngineBackend(false);
    }

    uint32_t call(const char* sym, std::initializer_list<uint32_t> regs = {}) {
        for (int i = 0; i < 4; ++i) cpu_.cpu().r[i] = 0xDEADBEEFu;
        cpu_.cpu().sp() = kStack;
        uint32_t i = 0;
        for (uint32_t v : regs) {
            if (i < 4) cpu_.cpu().r[i] = v;
            else memory_.write<uint32_t>(kStack + (i - 4) * 4, v);
            ++i;
        }
        if (g_loud_once && !strcmp(sym, "_alBufferData") && static_cast<int32_t>(cpu_.cpu().r[3]) > 0 &&
            memory_.regionEnd(cpu_.cpu().r[2]) > cpu_.cpu().r[2]) {
            memory_.host(cpu_.cpu().r[2])[0] ^= 0x40;
            g_loud_once = false;
        }
        mustBeSilence(sym);
        std::string err;
        if (!al_.call(sym, cpu_, memory_, &err)) {
            declined_ += std::string(" ") + sym;
            return 0xDEADBEEFu;
        }
        return cpu_.cpu().r[0];
    }

    // Every buffer handed to either backend in run(), read before it goes:
    // silence is 128 in every byte of an eight-bit format, which is unsigned,
    // and 0 in every byte of any other. The script is run on a Mac by m32run
    // and in the app (core/host/guest_runtime/aldiff_in_app.mm) -- in a
    // simulator, whose sound is the Mac's, and on a phone in someone's hand --
    // and a step that would hand anything else ends the process here, before
    // either backend has it, with a line saying which. alBufferData's range is
    // bounded by the bridge, which refuses one that is not guest memory before
    // a backend is asked; alBufferDataStatic's is not, so here it has to be.
    void mustBeSilence(const char* sym) {
        if (!g_only_silence) return;
        const bool copied = !strcmp(sym, "_alBufferData");
        if (!copied && strcmp(sym, "_alBufferDataStatic")) return;
        const uint32_t fmt = cpu_.cpu().r[1], at = cpu_.cpu().r[2];
        const int32_t size = static_cast<int32_t>(cpu_.cpu().r[3]);
        if (size <= 0) return;
        const char* why = nullptr;
        if (!at || memory_.regionEnd(at) < uint64_t(at) + uint32_t(size)) {
            if (copied) return;
            why = "not all of it is guest memory";
        } else {
            const uint8_t quiet = fmt == kMono8 || fmt == kStereo8 ? 0x80 : 0;
            const uint8_t* p = memory_.host(at);
            for (int32_t i = 0; i < size && !why; ++i)
                if (p[i] != quiet) why = "a byte is not silence";
        }
        if (!why) return;
        printf("\n== OpenAL: %s of %d bytes at %#x in format %#x: %s; the run ends here, before "
               "either backend has it\n",
               sym + 1, size, at, fmt, why);
        fflush(stdout);
        _exit(3);
    }

    // The two error slots, read in the order a guest that checks both reads
    // them.
    std::string errors() {
        const uint32_t e = call("_alGetError");
        const uint32_t ce = call("_alcGetError", {dev});
        return "e=" + hex(e) + " ce=" + hex(ce);
    }
    void quiet() { errors(); }
    void step(const std::string& label, const std::string& value) {
        steps.push_back({label, value + (value.empty() ? "" : " ") + errors()});
    }

    void canary(uint32_t at = kOut, int words = kOutWords) {
        for (int i = 0; i < words; ++i) memory_.write<uint32_t>(at + 4 * i, kCanary);
    }
    // How many words a getter wrote, counted to the last one it touched.
    int written(uint32_t at = kOut, int words = kOutWords) {
        int n = 0;
        for (int i = 0; i < words; ++i)
            if (memory_.read<uint32_t>(at + 4 * i) != kCanary) n = i + 1;
        return n;
    }
    // What a getter left in kOut: the words it wrote, as floats, ints or
    // names.
    std::string out(char kind) {
        const int n = written();
        if (!n) return "untouched";
        std::string s = "n=" + std::to_string(n);
        for (int i = 0; i < n; ++i) {
            const uint32_t w = memory_.read<uint32_t>(kOut + 4 * i);
            char b[48];
            if (kind == 'f') snprintf(b, sizeof b, " %g", floatOf(w));
            else if (kind == 'x') snprintf(b, sizeof b, " %#x", w);
            else snprintf(b, sizeof b, " %d", static_cast<int32_t>(w));
            s += b;
        }
        return s;
    }

    // A buffer's name, as this run labelled it: the names themselves differ
    // between the two implementations.
    std::string name(uint32_t v) {
        if (v == 0) return "0";
        if (v == kCanary) return "untouched";
        auto it = labels_.find(v);
        return it == labels_.end() ? "?" : it->second;
    }

    uint32_t geti(uint32_t src, uint32_t p) {
        canary();
        call("_alGetSourcei", {src, p, kOut});
        return memory_.read<uint32_t>(kOut);
    }
    std::string state(uint32_t src) {
        const uint32_t st = geti(src, kSourceState), q = geti(src, kQueued),
                       p = geti(src, kProcessed), b = geti(src, kBuffer),
                       t = geti(src, kSourceType);
        return "state=" + stateName(st) + " q=" + std::to_string(static_cast<int32_t>(q)) +
               " p=" + std::to_string(static_cast<int32_t>(p)) + " buf=" + name(b) +
               " type=" + typeName(t);
    }

    uint32_t genSource() {
        memory_.write<uint32_t>(kNames, 0);
        call("_alGenSources", {1, kNames});
        return memory_.read<uint32_t>(kNames);
    }
    uint32_t genBuffer(const std::string& label) {
        memory_.write<uint32_t>(kNames, 0);
        call("_alGenBuffers", {1, kNames});
        const uint32_t b = memory_.read<uint32_t>(kNames);
        if (b) labels_[b] = label;
        return b;
    }
    // Silence, in the format asked: `secs` of it at `freq`.
    uint32_t buffer(const std::string& label, uint32_t fmt, double secs, uint32_t freq) {
        const uint32_t b = genBuffer(label);
        const uint32_t frame = (fmt == kMono8 ? 1 : fmt == kMono16 || fmt == kStereo8 ? 2 : 4);
        uint32_t bytes = static_cast<uint32_t>(secs * freq) * frame;
        if (bytes > kPcmSpan) bytes = kPcmSpan;
        // Eight-bit silence is 128, not 0.
        memset(memory_.host(kPcm), fmt == kMono8 || fmt == kStereo8 ? 0x80 : 0, bytes);
        call("_alBufferData", {b, fmt, kPcm, bytes, freq});
        memset(memory_.host(kPcm), 0, kPcmSpan);
        return b;
    }
    void unqueueStep(const std::string& label, uint32_t src, uint32_t n) {
        canary();
        call("_alSourceUnqueueBuffers", {src, n, kOut});
        std::string got = "out=";
        for (uint32_t i = 0; i < n; ++i) got += (i ? "," : "") + name(memory_.read<uint32_t>(kOut + 4 * i));
        step(label, got);
    }
    void queue(uint32_t src, std::initializer_list<uint32_t> bufs) {
        uint32_t i = 0;
        for (uint32_t b : bufs) memory_.write<uint32_t>(kArgs + 4 * i++, b);
        call("_alSourceQueueBuffers", {src, i, kArgs});
    }
    // Stopped, emptied and deleted, and whatever that raised read away: the
    // end of a scenario, which is not one of its steps.
    void drop(uint32_t src) {
        call("_alSourceStop", {src});
        call("_alSourcei", {src, kBuffer, 0});
        memory_.write<uint32_t>(kArgs, src);
        call("_alDeleteSources", {1, kArgs});
        quiet();
    }
    void dropBuffer(uint32_t b) {
        memory_.write<uint32_t>(kArgs, b);
        call("_alDeleteBuffers", {1, kArgs});
        quiet();
    }

    Interpreter& cpu_;
    GuestMemory& memory_;
    const bool engine_;
    AlBridge al_;
    std::vector<Step> steps;
    std::string declined_;
    std::map<uint32_t, std::string> labels_;
    uint32_t dev = 0, ctx = 0;
    uint32_t S = 0, L = 0, T = 0, U = 0, M = 0, H = 0;
};

// ---- the script

// A name into kArgs, for a delete of one.
inline void memory_write_name(Run& r, uint32_t name) { r.memory_.write<uint32_t>(kArgs, name); }

// The null buffer, name 0, by every getter and setter: what the framework
// answers depends on whether the process has made a buffer yet (and on
// nothing else measured: not a device closed and opened, not alBufferData on
// 0, not a buffer filled, attached or deleted -- m16_null.txt).
inline void nullBuffer(Run& r, const std::string& when) {
    const std::string k = "null buffer/" + when + ": ";
    const std::pair<const char*, uint32_t> props[] = {
        {"AL_FREQUENCY", kFrequency}, {"AL_BITS", kBits}, {"AL_CHANNELS", kChannels}, {"AL_SIZE", kSize},
        {"an unknown enum", kUnknownEnum}};
    for (const auto& [name, p] : props) {
        std::string got;
        r.canary();
        r.call("_alGetBufferi", {0, p, kOut});
        got += "i " + r.out('i') + " " + r.errors();
        r.canary();
        r.call("_alGetBufferiv", {0, p, kOut});
        got += " | iv " + r.out('i') + " " + r.errors();
        r.canary();
        r.call("_alGetBufferf", {0, p, kOut});
        got += " | f " + r.out('f') + " " + r.errors();
        r.canary();
        r.call("_alGetBufferfv", {0, p, kOut});
        got += " | fv " + r.out('f') + " " + r.errors();
        r.canary();
        r.call("_alGetBuffer3i", {0, p, kOut, kOut + 8, kOut + 16});
        got += " | 3i " + r.out('i') + " " + r.errors();
        r.canary();
        r.call("_alGetBuffer3f", {0, p, kOut, kOut + 8, kOut + 16});
        got += " | 3f " + r.out('f');
        r.step(k + name, got);
    }
    r.step(k + "alIsBuffer", std::to_string(r.call("_alIsBuffer", {0})));
    r.call("_alBufferi", {0, kFrequency, 8000});
    r.step(k + "alBufferi(AL_FREQUENCY)", "");
    r.call("_alBufferf", {0, kFrequency, bitsOf(8000.0f)});
    r.step(k + "alBufferf(AL_FREQUENCY)", "");
    r.memory_.write<uint32_t>(kArgs, 8000);
    r.call("_alBufferiv", {0, kFrequency, kArgs});
    r.step(k + "alBufferiv(AL_FREQUENCY)", "");
    r.call("_alBuffer3i", {0, kSize, 1, 2, 3});
    r.step(k + "alBuffer3i(AL_SIZE)", "");
}

inline void basics(Run& r) {
    r.dev = r.call("_alcOpenDevice", {0});
    r.ctx = r.dev ? r.call("_alcCreateContext", {r.dev, 0}) : 0;
    const uint32_t made = r.ctx ? r.call("_alcMakeContextCurrent", {r.ctx}) : 0;
    r.step("basics: a device, a context, made current",
           std::to_string(r.dev != 0) + " " + std::to_string(r.ctx != 0) + " " +
               std::to_string(made & 0xFF) + " current " +
               std::to_string(r.call("_alcGetCurrentContext") == r.ctx) + " its device " +
               std::to_string(r.call("_alcGetContextsDevice", {r.ctx}) == r.dev));
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    r.step("basics: listener gain zero", "");
    nullBuffer(r, "before the process has made a buffer");
    // A short sound, a long one, a short stereo one at another rate, and a
    // short mono one at that rate.
    r.S = r.buffer("S", kMono16, 0.1, 22050);
    r.L = r.buffer("L", kMono16, 1.5, 22050);
    r.T = r.buffer("T", kStereo16, 0.1, 44100);
    r.U = r.buffer("U", kMono16, 0.1, 44100);
    // And half a second and a quarter, for when a sound ends.
    r.M = r.buffer("M", kMono16, 0.5, 22050);
    r.H = r.buffer("H", kMono16, 0.25, 22050);
    r.step("basics: six buffers filled", "");
}

// Each of play, pause, stop and rewind from each of the four states, on a
// source holding one static buffer and on one holding a queue of two.
inline void stateTable(Run& r, bool streaming) {
    const char* kStates[] = {"INITIAL", "PLAYING", "PAUSED", "STOPPED"};
    const char* kOps[] = {"_alSourcePlay", "_alSourcePause", "_alSourceStop", "_alSourceRewind"};
    const std::string kind = streaming ? "state table, queue of two/" : "state table, static/";
    for (int from = 0; from < 4; ++from) {
        for (int op = 0; op < 4; ++op) {
            const uint32_t s = r.genSource();
            if (streaming) r.queue(s, {r.L, r.L});
            else r.call("_alSourcei", {s, kBuffer, r.L});
            if (from >= 1) {
                r.call("_alSourcePlay", {s});
                sleepMs(60);
            }
            if (from == 2) r.call("_alSourcePause", {s});
            if (from == 3) r.call("_alSourceStop", {s});
            if (from >= 2) sleepMs(20);
            const std::string at = kind + kStates[from] + ": ";
            if (op == 0) r.step(at + "before", r.state(s));
            r.call(kOps[op], {s});
            sleepMs(30);
            r.step(at + (kOps[op] + 3), r.state(s));
            r.drop(s);
        }
    }
}

inline void staticUnqueue(Run& r) {
    const std::string k = "static unqueue/";
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.step(k + "never played: attached", r.state(s));
        r.unqueueStep(k + "never played: unqueue(1)", s, 1);
        r.step(k + "never played: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourcePlay", {s});
        sleepMs(450);
        r.step(k + "played out: 0.45 s after a 0.1 s sound", r.state(s));
        r.unqueueStep(k + "played out: unqueue(1)", s, 1);
        r.step(k + "played out: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.step(k + "stopped while playing: stopped", r.state(s));
        r.unqueueStep(k + "stopped while playing: unqueue(1)", s, 1);
        r.step(k + "stopped while playing: after", r.state(s));
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "stopped while playing: AL_BUFFER 0", r.state(s));
        r.call("_alSourceRewind", {s});
        r.step(k + "stopped while playing: rewind", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.unqueueStep(k + "playing: unqueue(1)", s, 1);
        r.step(k + "playing: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.call("_alSourcePause", {s});
        sleepMs(30);
        r.unqueueStep(k + "paused: unqueue(1)", s, 1);
        r.step(k + "paused: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.call("_alSourceRewind", {s});
        sleepMs(30);
        r.step(k + "rewound after playing: rewound", r.state(s));
        r.unqueueStep(k + "rewound after playing: unqueue(1)", s, 1);
        r.step(k + "rewound after playing: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourcePlay", {s});
        sleepMs(450);
        r.unqueueStep(k + "two of one: unqueue(2)", s, 2);
        r.step(k + "two of one: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.unqueueStep(k + "then played: unqueue(1)", s, 1);
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.step(k + "then played: play with nothing attached", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(300);
        r.step(k + "looping: 0.3 s into a looping 0.1 s sound", r.state(s));
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.step(k + "looping: stopped", r.state(s));
        r.unqueueStep(k + "looping: unqueue(1)", s, 1);
        r.step(k + "looping: after", r.state(s));
        r.drop(s);
    }
    {
        // A sound object of the era tearing itself down: stopped and played,
        // waited for while it plays, stopped, its one buffer taken back,
        // AL_BUFFER 0 and a rewind -- alGetError after each, as it asks. Then
        // the buffer deleted, as the screen after it does.
        const uint32_t b = r.buffer("B", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        r.step(k + "teardown: alSourcei(AL_BUFFER)", "");
        r.call("_alSourceStop", {s});
        r.step(k + "teardown: alSourceStop", "");
        r.call("_alSourcePlay", {s});
        r.step(k + "teardown: alSourcePlay", "");
        for (int i = 0; i < 2000 && r.geti(s, kSourceState) == kPlaying; ++i) usleep(1000);
        r.step(k + "teardown: waited while AL_PLAYING", r.state(s));
        r.call("_alSourceStop", {s});
        r.step(k + "teardown: alSourceStop", "");
        r.unqueueStep(k + "teardown: unqueue(1)", s, 1);
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "teardown: AL_BUFFER 0", "");
        r.call("_alSourceRewind", {s});
        r.step(k + "teardown: rewind", r.state(s));
        memory_write_name(r, b);
        r.call("_alDeleteBuffers", {1, kArgs});
        r.step(k + "teardown: the buffer deleted", "");
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourceStop", {s});
        r.step(k + "stopped before playing: stopped", r.state(s));
        r.unqueueStep(k + "stopped before playing: unqueue(1)", s, 1);
        r.step(k + "stopped before playing: after", r.state(s));
        r.drop(s);
    }
    {
        // Which of the two ways of letting a played buffer go leaves it free
        // to delete.
        const uint32_t b = r.buffer("B2", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcePlay", {s});
        sleepMs(450);
        r.unqueueStep(k + "played, unqueued: unqueue(1)", s, 1);
        memory_write_name(r, b);
        r.call("_alDeleteBuffers", {1, kArgs});
        r.step(k + "played, unqueued: delete it", "is " + std::to_string(r.call("_alIsBuffer", {b}) & 0xFF));
        r.call("_alSourcei", {s, kBuffer, 0});
        memory_write_name(r, b);
        r.call("_alDeleteBuffers", {1, kArgs});
        r.step(k + "played, unqueued: AL_BUFFER 0, delete it", "is " + std::to_string(r.call("_alIsBuffer", {b}) & 0xFF));
        r.drop(s);
    }
}

inline std::string clockOf3(Run& r, uint32_t s, double expected_ms, double rate, int frame);
inline void streaming(Run& r) {
    const std::string k = "streaming/";
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S, r.S});
        r.step(k + "two short: queued", r.state(s));
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.step(k + "two short: playing", r.state(s));
        sleepMs(500);
        r.step(k + "two short: drained", r.state(s));
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.step(k + "two short: played again", r.state(s));
        sleepMs(500);
        r.step(k + "two short: drained again", r.state(s));
        r.unqueueStep(k + "two short: unqueue(2)", s, 2);
        r.step(k + "two short: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(400);
        r.step(k + "short then long: 0.4 s in", r.state(s));
        r.unqueueStep(k + "short then long: unqueue(1) the processed one", s, 1);
        r.step(k + "short then long: after", r.state(s));
        r.unqueueStep(k + "short then long: unqueue(1) the playing one", s, 1);
        r.queue(s, {r.S});
        r.step(k + "short then long: queued one while playing", r.state(s));
        r.call("_alSourcePause", {s});
        sleepMs(30);
        r.step(k + "short then long: paused", r.state(s));
        r.unqueueStep(k + "short then long: unqueue(1) while paused", s, 1);
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.step(k + "short then long: resumed", r.state(s));
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.step(k + "short then long: stopped", r.state(s));
        r.unqueueStep(k + "short then long: unqueue(2) when stopped", s, 2);
        r.step(k + "short then long: after", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S, r.S});
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "AL_BUFFER 0: on a queue never played", r.state(s));
        r.queue(s, {r.S, r.S});
        r.call("_alSourcePlay", {s});
        sleepMs(450);
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "AL_BUFFER 0: on a drained queue", r.state(s));
        r.queue(s, {r.L, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "AL_BUFFER 0: on a queue playing", r.state(s));
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.step(k + "AL_BUFFER: a static buffer on a stopped queue", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S, r.S});
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.step(k + "AL_BUFFER: a static buffer on a queue never played", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "AL_BUFFER 0: a static source playing", r.state(s));
        r.call("_alSourcePause", {s});
        sleepMs(30);
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.step(k + "AL_BUFFER: a static source paused", r.state(s));
        r.call("_alSourcei", {s, kBuffer, 0});
        r.step(k + "AL_BUFFER 0: a static source paused", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S});
        r.queue(s, {r.T});
        r.step(k + "formats: mono 22 kHz then stereo 44 kHz", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S});
        r.queue(s, {r.U});
        r.step(k + "formats: mono 22 kHz then mono 44 kHz", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S, r.T});
        r.step(k + "formats: both in one call", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.queue(s, {r.S});
        r.step(k + "a queue on a static source", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        const uint32_t e = r.genBuffer("E");
        r.queue(s, {e});
        r.step(k + "a buffer never filled", r.state(s));
        r.call("_alSourcePlay", {s});
        sleepMs(60);
        r.step(k + "a buffer never filled: played", r.state(s));
        r.drop(s);
        r.dropBuffer(e);
        const uint32_t s2 = r.genSource();
        r.queue(s2, {kNoSuchName});
        r.step(k + "a name that is no buffer", r.state(s2));
        r.queue(s2, {0});
        r.step(k + "the null buffer", r.state(s2));
        r.drop(s2);
    }
    // More of a buffer never filled, asked of iOS's framework by a program of
    // its own (tests/data/aldiff-ios-27.2.txt, class m), and of macOS's here:
    // attached; ahead of a sound in one call; the null buffer, not filled yet
    // in this script, behind a sound; and one ahead of a sound in a queue,
    // which has no rate of its own -- the sound is heard, and counted, at its
    // own.
    {
        auto queued = [&](uint32_t s) {
            return "q=" + std::to_string(static_cast<int32_t>(r.geti(s, kQueued)));
        };
        auto count = [&](uint32_t s) {
            return stateName(r.geti(s, kSourceState)) + " " + queued(s) +
                   " p=" + std::to_string(static_cast<int32_t>(r.geti(s, kProcessed)));
        };
        auto ends = [](double at) {
            return at < 0 ? "never ends" : at < 400 ? "ends early" : at <= 700 ? "ends on time" : "ends late";
        };
        auto until = [&](uint32_t s, std::chrono::steady_clock::time_point t0) {
            while (std::chrono::steady_clock::now() - t0 < std::chrono::milliseconds(1500)) {
                if (r.geti(s, kSourceState) != kPlaying)
                    return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
                usleep(2000);
            }
            return -1.0;
        };
        const uint32_t never = r.genBuffer("NEVER");
        {
            const uint32_t s = r.genSource();
            r.quiet();
            r.call("_alSourcei", {s, kBuffer, never});
            const std::string e = r.errors();
            r.call("_alSourcePlay", {s});
            r.step(k + "AL_BUFFER of a buffer never filled, then played",
                   e + " " + queued(s) + " | " + r.errors() + " " + stateName(r.geti(s, kSourceState)));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.quiet();
            r.queue(s, {never, r.M});
            r.step(k + "a buffer never filled and a sound, in one call", queued(s));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.queue(s, {r.M});
            r.quiet();
            r.queue(s, {0});
            const std::string e = r.errors();
            const auto t0 = std::chrono::steady_clock::now();
            r.call("_alSourcePlay", {s});
            r.step(k + "a sound, then the null buffer, not yet filled, played",
                   e + " " + queued(s) + " | " + ends(until(s, t0)) + ", " + count(s));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.queue(s, {never});
            r.queue(s, {r.M});
            r.quiet();
            const auto t0 = std::chrono::steady_clock::now();
            r.call("_alSourcePlay", {s});
            sleepMs(100);
            const double in = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
            r.step(k + "a buffer never filled, then 0.5 s at 22050 Hz: 0.1 s in",
                   clockOf3(r, s, in, 22050, 2) + ", " + count(s));
            r.step(k + "...played", std::string(ends(until(s, t0))) + ", " + count(s));
            r.drop(s);
        }
        r.dropBuffer(never);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.S, r.L});
        r.unqueueStep(k + "never played: unqueue(1)", s, 1);
        r.step(k + "never played: after", r.state(s));
        r.unqueueStep(k + "never played: unqueue(2) of one", s, 2);
        r.step(k + "never played: after that", r.state(s));
        r.drop(s);
    }
    {
        // A sound, then buffers with nothing to play: one filled with under a
        // frame, one at a rate of zero. They are queued behind a sound that is
        // still playing and must not end it.
        const uint32_t z1 = r.genBuffer("Z1"), z2 = r.genBuffer("Z2");
        r.call("_alBufferData", {z1, kMono16, kPcm, 1, 22050});
        r.call("_alBufferData", {z2, kMono16, kPcm, 4410, 0});
        r.step(k + "nothing to play: filled", "");
        for (uint32_t z : {z1, z2}) {
            const std::string at = k + (z == z1 ? "a sound, then under a frame: " : "a sound, then a rate of zero: ");
            const uint32_t s = r.genSource();
            r.queue(s, {r.M, z});
            r.call("_alSourcePlay", {s});
            sleepMs(60);
            r.step(at + "0.06 s in", r.state(s));
            sleepMs(700);
            r.step(at + "0.76 s in", r.state(s));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, z1});
            r.call("_alSourcePlay", {s});
            sleepMs(300);
            r.step(k + "under a frame, static: 0.3 s after play", r.state(s));
            r.drop(s);
        }
        r.dropBuffer(z1);
        r.dropBuffer(z2);
    }
    {
        // A guest that refills late: the queue ran dry and the source
        // stopped; it takes the buffer back, queues another and plays again.
        const uint32_t s = r.genSource();
        r.queue(s, {r.S});
        r.call("_alSourcePlay", {s});
        sleepMs(400);
        r.step(k + "refilled late: ran dry", r.state(s));
        r.queue(s, {r.S});
        r.step(k + "refilled late: one queued after", r.state(s));
        r.unqueueStep(k + "refilled late: unqueue(1)", s, 1);
        r.step(k + "refilled late: after", r.state(s));
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.step(k + "refilled late: played again", r.state(s));
        sleepMs(400);
        r.step(k + "refilled late: ran dry again", r.state(s));
        r.drop(s);
    }
}

inline void deletes(Run& r) {
    const std::string k = "delete/";
    // alIsBuffer and alIsSource are asked as steps of their own: the
    // framework's raise an error for a name that is none, and that error must
    // not be read as the delete's.
    auto isBuffer = [&](uint32_t b) { return "is " + std::to_string(r.call("_alIsBuffer", {b}) & 0xFF); };
    auto isSource = [&](uint32_t s) { return "is " + std::to_string(r.call("_alIsSource", {s}) & 0xFF); };
    auto del = [&](const char* sym, std::initializer_list<uint32_t> names) {
        uint32_t i = 0;
        for (uint32_t n : names) r.memory_.write<uint32_t>(kArgs + 4 * i++, n);
        r.call(sym, {i, kArgs});
    };
    {
        const uint32_t b = r.buffer("D1", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        del("_alDeleteBuffers", {b});
        r.step(k + "a buffer attached", "");
        r.step(k + "a buffer attached: still a buffer", isBuffer(b));
        r.drop(s);
        del("_alDeleteBuffers", {b});
        r.step(k + "...once its source is gone", "");
        r.step(k + "...once its source is gone: still a buffer", isBuffer(b));
        del("_alDeleteBuffers", {b});
        r.step(k + "...and deleted again", "");
    }
    {
        const uint32_t b = r.buffer("D2", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.queue(s, {b});
        del("_alDeleteBuffers", {b});
        r.step(k + "a buffer queued", "");
        r.step(k + "a buffer queued: still a buffer", isBuffer(b));
        r.drop(s);
        r.dropBuffer(b);
    }
    {
        const uint32_t b = r.buffer("D3", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        del("_alDeleteBuffers", {b});
        r.step(k + "a buffer playing", "");
        r.step(k + "a buffer playing: still a buffer", isBuffer(b));
        r.drop(s);
        r.dropBuffer(b);
    }
    del("_alDeleteBuffers", {kNoSuchName});
    r.step(k + "a buffer name that is none", "");
    del("_alDeleteBuffers", {0});
    r.step(k + "the null buffer", "");
    {
        const uint32_t b = r.buffer("D4", kMono16, 0.1, 22050);
        del("_alDeleteBuffers", {b, kNoSuchName});
        r.step(k + "a buffer and a name that is none", "");
        r.step(k + "a buffer and a name that is none: still a buffer", isBuffer(b));
        r.dropBuffer(b);
    }
    {
        const uint32_t b = r.buffer("D5", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        const uint32_t b2 = r.buffer("D6", kMono16, 0.1, 22050);
        r.quiet();
        del("_alDeleteBuffers", {b2, b});
        r.step(k + "a free buffer and one attached", "");
        r.step(k + "a free buffer and one attached: the free one still a buffer", isBuffer(b2));
        r.drop(s);
        r.dropBuffer(b);
        r.dropBuffer(b2);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        del("_alDeleteSources", {s});
        r.step(k + "a source playing", "");
        r.step(k + "a source playing: still a source", isSource(s));
    }
    del("_alDeleteSources", {kNoSuchName});
    r.step(k + "a source name that is none, with no source made", "");
    {
        const uint32_t s1 = r.genSource(), s2 = r.genSource(), s3 = r.genSource();
        r.quiet();
        del("_alDeleteSources", {kNoSuchName});
        r.step(k + "a source name that is none, with three made", "");
        del("_alDeleteSources", {s1, kNoSuchName});
        r.step(k + "a source and a name that is none", "");
        r.step(k + "a source and a name that is none: still a source", isSource(s1));
        del("_alDeleteSources", {s1, s2, s3, s1});
        r.step(k + "four names for three sources", "");
        r.step(k + "four names for three sources: still a source", isSource(s1));
        r.drop(s1);
        r.drop(s2);
        r.drop(s3);
    }
    r.step(k + "alIsBuffer(0)", isBuffer(0));
    r.step(k + "alIsSource(0)", isSource(0));
    r.step(k + "alIsBuffer of a name that is none", isBuffer(kNoSuchName));
    r.step(k + "alIsSource of a name that is none", isSource(kNoSuchName));
    r.step(k + "alIsBuffer of a source's name", isBuffer(r.genSource()));
}

inline void buffersAlone(Run& r, const std::string& k);
inline void bufferData(Run& r) {
    const std::string k = "buffer data/";
    auto info = [&](uint32_t b) {
        std::string s;
        for (uint32_t p : {kFrequency, kBits, kChannels, kSize}) {
            r.canary();
            r.call("_alGetBufferi", {b, p, kOut});
            s += (s.empty() ? "" : "; ") + r.out('i');
        }
        return s;
    };
    struct Fmt {
        const char* name;
        uint32_t fmt, bytes, freq;
    };
    const Fmt fmts[] = {
        {"MONO8", kMono8, 2205, 22050},
        {"MONO16", kMono16, 4410, 22050},
        {"STEREO8", kStereo8, 4410, 22050},
        {"STEREO16", kStereo16, 8820, 22050},
        {"MONO16 at 44.1 kHz", kMono16, 8820, 44100},
        {"MONO16 at 8 kHz", kMono16, 1600, 8000},
        {"MONO16, no bytes", kMono16, 0, 22050},
        {"MONO16, three bytes", kMono16, 3, 22050},
        {"STEREO16, six bytes", kStereo16, 6, 22050},
        {"an unknown format", 0x1234, 4410, 22050},
        // What guests' loaders were seen to hand over when a sound would not
        // load (the A/B crawl of 2026-12-17): 0, 4, -1, and a value never
        // set, left on the stack where ExtAudioFile refused a client format.
        {"format 0", 0, 4410, 22050},
        {"format 4", 4, 4410, 22050},
        {"format -1", 0xFFFFFFFFu, 4410, 22050},
        {"format 0x340ffa14, a value never set", 0x340ffa14u, 4410, 22050},
        {"MONO_FLOAT32", kMonoFloat32, 8820, 22050},
        {"STEREO_FLOAT32", kStereoFloat32, 8820, 22050},
        {"MONO_IMA4", kMonoIma4, 34 * 64, 22050},
        {"MONO16 at 0 Hz", kMono16, 4410, 0},
        {"MONO16 at -1 Hz", kMono16, 4410, 0xFFFFFFFFu},
    };
    for (const Fmt& f : fmts) {
        const uint32_t b = r.genBuffer("F");
        r.quiet();
        memset(r.memory_.host(kPcm), f.fmt == kMono8 || f.fmt == kStereo8 ? 0x80 : 0, f.bytes);
        r.call("_alBufferData", {b, f.fmt, kPcm, f.bytes, f.freq});
        const std::string filled = r.errors();
        memset(r.memory_.host(kPcm), 0, kPcmSpan);
        r.step(k + f.name, filled + " | " + info(b));
        r.dropBuffer(b);
    }
    // A fill refused for its format leaves the buffer as it was: one filled
    // before keeps that sound. A guest's loader that failed on a later file
    // hands over a format it never set, for a buffer it may have filled once.
    {
        const uint32_t b = r.genBuffer("F");
        r.call("_alBufferData", {b, kMono16, kPcm, 4410, 22050});
        r.quiet();
        for (uint32_t fmt : {0u, 4u, 0xFFFFFFFFu}) {
            r.call("_alBufferData", {b, fmt, kPcm, 2000, 8000});
            const std::string refused = r.errors();
            r.step(k + "filled, then refused in format " + hex(fmt), refused + " | " + info(b));
        }
        r.dropBuffer(b);
    }
    {
        const uint32_t b = r.genBuffer("F");
        r.step(k + "never filled", info(b));
        r.call("_alBufferData", {b, kMono16, kPcm, 4410, 22050});
        r.call("_alBufferData", {b, kStereo16, kPcm, 4410, 44100});
        r.step(k + "filled twice, the second answers", info(b));
        r.canary();
        r.call("_alGetBufferi", {b, kUnknownEnum, kOut});
        r.step(k + "alGetBufferi of an unknown enum", r.out('i'));
        r.canary();
        r.call("_alGetBufferf", {b, kFrequency, kOut});
        r.step(k + "alGetBufferf(AL_FREQUENCY)", r.out('f'));
        r.canary();
        r.call("_alGetBufferiv", {b, kSize, kOut});
        r.step(k + "alGetBufferiv(AL_SIZE)", r.out('i'));
        r.call("_alBufferi", {b, kFrequency, 8000});
        r.step(k + "alBufferi(AL_FREQUENCY)", info(b));
        r.call("_alBufferf", {b, kUnknownEnum, bitsOf(1.0f)});
        r.step(k + "alBufferf of an unknown enum", "");
        r.canary();
        r.call("_alGetBuffer3i", {b, kSize, kOut, kOut + 8, kOut + 16});
        r.step(k + "alGetBuffer3i(AL_SIZE)", r.out('i'));
        r.dropBuffer(b);
    }
    r.canary();
    r.call("_alGetBufferi", {kNoSuchName, kSize, kOut});
    r.step(k + "alGetBufferi of a name that is none", r.out('i'));
    r.call("_alBufferData", {kNoSuchName, kMono16, kPcm, 4410, 22050});
    r.step(k + "a name that is none", "");
    r.call("_alBufferData", {0, kMono16, kPcm, 4410, 22050});
    r.step(k + "the null buffer", "");
    nullBuffer(r, "once the process has made one, and alBufferData on it");
    // The last fill answers; one the framework refuses changes nothing.
    memset(r.memory_.host(kPcm), 0x80, 1000);
    r.call("_alBufferData", {0, kStereo8, kPcm, 1000, 11025});
    const std::string again = r.errors();
    memset(r.memory_.host(kPcm), 0, kPcmSpan);
    r.step("null buffer/filled again, STEREO8, 1000 bytes at 11025", again + " | " + info(0));
    r.call("_alBufferData", {0, 0x1234, kPcm, 100, 11025});
    const std::string refused = r.errors();
    r.step("null buffer/filled with an unknown format", refused + " | " + info(0));
    // Filled, the null buffer queues as a buffer does: alone it is not
    // played (-1, the source as it was); with another, both play out.
    {
        auto queueOf = [&](uint32_t s) {
            return "queued " + std::to_string(r.geti(s, kQueued)) + " type " + hex(r.geti(s, kSourceType)) +
                   " AL_BUFFER " + std::to_string(r.geti(s, kBuffer));
        };
        const uint32_t s = r.genSource();
        r.memory_.write<uint32_t>(kArgs, 0);
        r.call("_alSourceQueueBuffers", {s, 1, kArgs});
        const std::string e = r.errors();
        r.step("null buffer/queued, filled", e + " | " + queueOf(s));
        r.call("_alSourcePlay", {s});
        const std::string played = r.errors();
        r.step("null buffer/...played alone", played + " | " + r.state(s));
        r.canary();
        r.call("_alSourceUnqueueBuffers", {s, 1, kOut});
        r.step("null buffer/...taken back", r.out('i'));
        r.drop(s);
        const uint32_t s2 = r.genSource();
        r.memory_.write<uint32_t>(kArgs, 0);
        r.memory_.write<uint32_t>(kArgs + 4, r.S);
        r.call("_alSourceQueueBuffers", {s2, 2, kArgs});
        r.quiet();
        r.call("_alSourcePlay", {s2});
        const std::string both = r.errors();
        sleepMs(400);
        r.step("null buffer/queued before another, played", both + " | " + r.state(s2) + " processed " +
                                                              std::to_string(r.geti(s2, kProcessed)));
        r.drop(s2);
        const uint32_t s3 = r.genSource();
        r.memory_.write<uint32_t>(kArgs, 0);
        r.memory_.write<uint32_t>(kArgs + 4, 0);
        r.call("_alSourceQueueBuffers", {s3, 2, kArgs});
        r.quiet();
        r.call("_alSourcePlay", {s3});
        const std::string twice = r.errors();
        r.step("null buffer/queued twice, played", twice + " | " + r.state(s3));
        r.drop(s3);
        // Filled again while a source has it queued: in use, as any buffer.
        const uint32_t s4 = r.genSource();
        r.memory_.write<uint32_t>(kArgs, 0);
        r.call("_alSourceQueueBuffers", {s4, 1, kArgs});
        r.quiet();
        r.call("_alBufferData", {0, kMono16, kPcm, 4410, 22050});
        const std::string refill = r.errors();
        r.step("null buffer/filled again while queued", refill + " | " + info(0));
        r.drop(s4);
        // Its own sound is not heard: half a second of it ahead of a tenth of
        // another is gone at once, and the source has stopped a quarter of a
        // second in, both processed.
        r.call("_alBufferData", {0, kMono16, kPcm, 22050, 22050});
        r.quiet();
        const uint32_t s5 = r.genSource();
        r.memory_.write<uint32_t>(kArgs, 0);
        r.memory_.write<uint32_t>(kArgs + 4, r.S);
        r.call("_alSourceQueueBuffers", {s5, 2, kArgs});
        r.quiet();
        r.call("_alSourcePlay", {s5});
        sleepMs(250);
        r.step("null buffer/half a second of it ahead of a tenth of another, 0.25 s in", r.state(s5));
        r.drop(s5);
    }
    // With no context current.
    r.call("_alcMakeContextCurrent", {0});
    r.quiet();
    buffersAlone(r, "buffer data/with no context current: ");
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.quiet();
    r.call("_alBufferi", {kNoSuchName, kFrequency, 8000});
    r.step(k + "alBufferi of a name that is none", "");
    {
        const uint32_t b = r.buffer("Q", kMono16, 0.1, 22050);
        const uint32_t s = r.genSource();
        r.queue(s, {b});
        r.call("_alSourcePlay", {s});
        sleepMs(400);
        r.call("_alBufferData", {b, kMono16, kPcm, 4410, 22050});
        r.step(k + "a buffer queued on a drained stream", info(b));
        r.drop(s);
        r.dropBuffer(b);
    }
    {
        const uint32_t b = r.buffer("P", kMono16, 1.0, 22050);
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alBufferData", {b, kMono16, kPcm, 4410, 22050});
        r.step(k + "a buffer attached", info(b));
        // The format and the bytes are looked at before whether a source
        // holds the buffer: AL_INVALID_VALUE for either, not
        // AL_INVALID_OPERATION, and the buffer as it was.
        r.call("_alBufferData", {b, 0, kPcm, 4410, 22050});
        r.step(k + "a buffer attached, filled in format 0", info(b));
        r.call("_alBufferData", {b, kMono16, kPcm, 0, 22050});
        r.step(k + "a buffer attached, filled with no bytes", info(b));
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.call("_alBufferData", {b, kMono16, kPcm, 4410, 22050});
        r.step(k + "a buffer playing", info(b));
        r.drop(s);
        r.dropBuffer(b);
    }
    // Each property by each getter: the float one answers the rate alone, the
    // float vector none, the integer vector all four.
    {
        const uint32_t b = r.buffer("G", kStereo16, 0.1, 44100);
        for (uint32_t p : {kFrequency, kBits, kChannels, kSize, kUnknownEnum}) {
            std::string got;
            r.canary();
            r.call("_alGetBufferf", {b, p, kOut});
            got += "f " + r.out('f') + " " + r.errors();
            r.canary();
            r.call("_alGetBufferfv", {b, p, kOut});
            got += " | fv " + r.out('f') + " " + r.errors();
            r.canary();
            r.call("_alGetBufferiv", {b, p, kOut});
            got += " | iv " + r.out('i') + " " + r.errors();
            r.canary();
            r.call("_alGetBuffer3f", {b, p, kOut, kOut + 8, kOut + 16});
            got += " | 3f " + r.out('f');
            r.step(k + "the getters of " + hex(p), got);
        }
        r.dropBuffer(b);
        r.canary();
        r.call("_alGetBufferf", {kNoSuchName, kFrequency, kOut});
        r.step(k + "alGetBufferf of a name that is none", r.out('f'));
        r.canary();
        r.call("_alGetBufferfv", {kNoSuchName, kFrequency, kOut});
        r.step(k + "alGetBufferfv of a name that is none", r.out('f'));
    }
    // alBufferDataStatic, which a guest finds with alGetProcAddress: the
    // bridge copies, on either backend.
    {
        const uint32_t b = r.genBuffer("DS");
        r.call("_alBufferDataStatic", {b, kMono16, kPcm, 8820, 22050});
        const std::string e = r.errors();
        r.step(k + "by alBufferDataStatic", e + " | " + info(b));
        r.dropBuffer(b);
    }
}

inline void sourceParams(Run& r) {
    const std::string k = "source/";
    const uint32_t s = r.genSource();
    r.quiet();
    struct P {
        const char* name;
        uint32_t p;
    };
    const P floats[] = {
        {"AL_PITCH", kPitch}, {"AL_GAIN", kGain}, {"AL_MIN_GAIN", kMinGain},
        {"AL_MAX_GAIN", kMaxGain}, {"AL_MAX_DISTANCE", kMaxDistance},
        {"AL_ROLLOFF_FACTOR", kRolloff}, {"AL_REFERENCE_DISTANCE", kRefDistance},
        {"AL_CONE_OUTER_GAIN", kConeOuterGain}, {"AL_CONE_INNER_ANGLE", kConeInner},
        {"AL_CONE_OUTER_ANGLE", kConeOuter},
    };
    auto getf = [&](uint32_t p) {
        r.canary();
        r.call("_alGetSourcef", {s, p, kOut});
        return r.out('f');
    };
    for (const P& p : floats) {
        const std::string at = k + p.name;
        r.step(at + " default", getf(p.p));
        for (float v : {0.5f, 0.0f, -1.0f, NAN, INFINITY, -INFINITY, 0.25f, 400.0f}) {
            r.call("_alSourcef", {s, p.p, bitsOf(v)});
            const std::string e = r.errors();
            char what[64];
            snprintf(what, sizeof what, " set %g", v);
            r.step(at + what, e + " | " + getf(p.p));
        }
        r.canary();
        r.call("_alGetSourcei", {s, p.p, kOut});
        r.step(at + " as an int", r.out('i'));
        r.canary();
        r.call("_alGetSourcefv", {s, p.p, kOut});
        r.step(at + " by alGetSourcefv", r.out('f'));
        r.call("_alSourcei", {s, p.p, 2});
        r.step(at + " set by alSourcei(2)", getf(p.p));
    }
    // A cone outer gain of NaN or past one, after one it takes.
    for (float v : {NAN, INFINITY, 2.0f}) {
        r.call("_alSourcef", {s, kConeOuterGain, bitsOf(0.5f)});
        r.call("_alSourcef", {s, kConeOuterGain, bitsOf(v)});
        const std::string e = r.errors();
        char what[64];
        snprintf(what, sizeof what, "AL_CONE_OUTER_GAIN 0.5, then set %g", v);
        r.step(k + what, e + " | " + getf(kConeOuterGain));
    }
    // Back to the defaults, so that nothing after this reads a source the
    // loop above left strange.
    r.drop(s);

    const uint32_t s2 = r.genSource();
    auto geti = [&](uint32_t p) {
        r.canary();
        r.call("_alGetSourcei", {s2, p, kOut});
        return r.out('x');
    };
    const P ints[] = {{"AL_SOURCE_RELATIVE", kSourceRelative}, {"AL_LOOPING", kLooping}};
    for (const P& p : ints) {
        const std::string at = k + p.name;
        r.step(at + " default", geti(p.p));
        for (int v : {1, 0, 2, -1}) {
            r.call("_alSourcei", {s2, p.p, static_cast<uint32_t>(v)});
            const std::string e = r.errors();
            r.step(at + " set " + std::to_string(v), e + " | " + geti(p.p));
        }
        r.call("_alSourcef", {s2, p.p, bitsOf(1.0f)});
        r.step(at + " set by alSourcef(1)", geti(p.p));
        r.call("_alSourcei", {s2, p.p, 0});
        r.quiet();
    }
    r.step(k + "AL_BUFFER default", geti(kBuffer));
    r.call("_alSourcei", {s2, kBuffer, kNoSuchName});
    r.step(k + "AL_BUFFER set to a name that is none", geti(kBuffer));
    for (uint32_t p : {kSourceState, kQueued, kProcessed, kSourceType}) {
        r.call("_alSourcei", {s2, p, kStatic});
        r.step(k + "read-only " + hex(p) + " set", geti(p));
    }
    for (uint32_t p : {kSecOffset, kSampleOffset, kByteOffset}) {
        r.canary();
        r.call("_alGetSourcef", {s2, p, kOut});
        r.step(k + "offset " + hex(p) + " with nothing attached", r.out('f'));
    }
    {
        r.call("_alSourcei", {s2, kBuffer, r.L});
        r.call("_alSourcePlay", {s2});
        sleepMs(250);
        std::string got;
        for (uint32_t p : {kSecOffset, kSampleOffset, kByteOffset}) {
            r.canary();
            r.call("_alGetSourcef", {s2, p, kOut});
            got += std::string(got.empty() ? "" : " ") +
                   (floatOf(r.memory_.read<uint32_t>(kOut)) > 0.0f ? ">0" : "0");
        }
        r.step(k + "offsets 0.25 s into a sound", got);
        r.call("_alSourceStop", {s2});
        r.call("_alSourcei", {s2, kBuffer, 0});
        r.quiet();
    }

    const P vecs[] = {{"AL_POSITION", kPosition}, {"AL_VELOCITY", kVelocity},
                      {"AL_DIRECTION", kDirection}};
    auto get3f = [&](uint32_t p) {
        r.canary();
        r.call("_alGetSource3f", {s2, p, kOut, kOut + 8, kOut + 16});
        char b[96];
        auto one = [&](uint32_t at) {
            const uint32_t w = r.memory_.read<uint32_t>(at);
            return w == kCanary ? std::string("untouched") : std::to_string(floatOf(w)).substr(0, 6);
        };
        snprintf(b, sizeof b, "%s %s %s, n=%d", one(kOut).c_str(), one(kOut + 8).c_str(),
                 one(kOut + 16).c_str(), r.written());
        return std::string(b);
    };
    for (const P& p : vecs) {
        const std::string at = k + p.name;
        r.step(at + " default", get3f(p.p));
        r.call("_alSource3f", {s2, p.p, bitsOf(1.0f), bitsOf(2.0f), bitsOf(3.0f)});
        r.step(at + " by alSource3f", get3f(p.p));
        r.canary();
        r.call("_alGetSourcefv", {s2, p.p, kOut});
        r.step(at + " by alGetSourcefv", r.out('f'));
        r.memory_.write<uint32_t>(kArgs, bitsOf(4.0f));
        r.memory_.write<uint32_t>(kArgs + 4, bitsOf(5.0f));
        r.memory_.write<uint32_t>(kArgs + 8, bitsOf(6.0f));
        r.call("_alSourcefv", {s2, p.p, kArgs});
        r.step(at + " by alSourcefv", get3f(p.p));
        r.call("_alSource3i", {s2, p.p, 7, 8, 9});
        r.canary();
        r.call("_alGetSourceiv", {s2, p.p, kOut});
        r.step(at + " by alSource3i, read by alGetSourceiv", r.out('i'));
        r.canary();
        r.call("_alGetSource3i", {s2, p.p, kOut, kOut + 8, kOut + 16});
        r.step(at + " by alGetSource3i", r.out('i'));
        r.call("_alSourcef", {s2, p.p, bitsOf(1.0f)});
        r.step(at + " set by alSourcef", get3f(p.p));
        r.canary();
        r.call("_alGetSourcef", {s2, p.p, kOut});
        r.step(at + " read by alGetSourcef", r.out('f'));
        r.call("_alSource3f", {s2, p.p, 0, 0, 0});
        r.quiet();
    }
    r.call("_alSource3f", {s2, kPosition, bitsOf(NAN), 0, 0});
    r.step(k + "AL_POSITION set to NaN", get3f(kPosition));
    r.call("_alSource3f", {s2, kPosition, 0, 0, 0});
    r.quiet();
    r.call("_alSource3f", {s2, kGain, bitsOf(1.0f), 0, 0});
    r.step(k + "alSource3f(AL_GAIN)", "");

    // Names that are no enum and no source.
    r.call("_alSourcef", {s2, kUnknownEnum, bitsOf(1.0f)});
    r.step(k + "alSourcef of an unknown enum", "");
    r.call("_alSourcei", {s2, kUnknownEnum, 1});
    r.step(k + "alSourcei of an unknown enum", "");
    r.call("_alSource3f", {s2, kUnknownEnum, 0, 0, 0});
    r.step(k + "alSource3f of an unknown enum", "");
    r.call("_alSourcefv", {s2, kUnknownEnum, kArgs});
    r.step(k + "alSourcefv of an unknown enum", "");
    r.canary();
    r.call("_alGetSourcef", {s2, kUnknownEnum, kOut});
    r.step(k + "alGetSourcef of an unknown enum", r.out('f'));
    r.step(k + "alGetSourcei of an unknown enum", geti(kUnknownEnum));
    r.step(k + "alGetSource3f of an unknown enum", get3f(kUnknownEnum));
    r.canary();
    r.call("_alGetSourcefv", {s2, kUnknownEnum, kOut});
    r.step(k + "alGetSourcefv of an unknown enum", r.out('f'));
    r.canary();
    r.call("_alGetSourceiv", {s2, kUnknownEnum, kOut});
    r.step(k + "alGetSourceiv of an unknown enum", r.out('i'));
    r.canary();
    r.call("_alGetSourceiv", {s2, kLooping, kOut});
    r.step(k + "alGetSourceiv(AL_LOOPING)", r.out('i'));

    const uint32_t n = kNoSuchName;
    r.call("_alSourcef", {n, kGain, bitsOf(1.0f)});
    r.step(k + "no such source: alSourcef", "");
    r.canary();
    r.call("_alGetSourcef", {n, kGain, kOut});
    r.step(k + "no such source: alGetSourcef", r.out('f'));
    r.call("_alSourcei", {n, kLooping, 1});
    r.step(k + "no such source: alSourcei", "");
    r.canary();
    r.call("_alGetSourcei", {n, kSourceState, kOut});
    r.step(k + "no such source: alGetSourcei", r.out('x'));
    r.call("_alSource3f", {n, kPosition, 0, 0, 0});
    r.step(k + "no such source: alSource3f", "");
    r.canary();
    r.call("_alGetSource3f", {n, kPosition, kOut, kOut + 8, kOut + 16});
    r.step(k + "no such source: alGetSource3f", r.out('f'));
    for (const char* sym : {"_alSourcePlay", "_alSourceStop", "_alSourcePause", "_alSourceRewind"}) {
        r.call(sym, {n});
        r.step(k + "no such source: " + (sym + 1), "");
    }
    r.queue(n, {r.S});
    r.step(k + "no such source: alSourceQueueBuffers", "");
    r.unqueueStep(k + "no such source: alSourceUnqueueBuffers", n, 1);
    r.drop(s2);
}

inline void listener(Run& r) {
    const std::string k = "listener/";
    auto getf = [&](uint32_t p) {
        r.canary();
        r.call("_alGetListenerf", {p, kOut});
        return r.out('f');
    };
    auto getfv = [&](uint32_t p) {
        r.canary();
        r.call("_alGetListenerfv", {p, kOut});
        return r.out('f');
    };
    auto get3f = [&](uint32_t p) {
        r.canary();
        r.call("_alGetListener3f", {p, kOut, kOut + 8, kOut + 16});
        return r.out('f');
    };
    r.step(k + "AL_GAIN, set zero at the start", getf(kGain));
    r.step(k + "AL_GAIN by alGetListenerfv", getfv(kGain));
    // Nothing is playing, and every buffer is silence.
    r.call("_alListenerf", {kGain, bitsOf(0.25f)});
    r.step(k + "AL_GAIN set 0.25", getf(kGain));
    r.call("_alListenerf", {kGain, bitsOf(-1.0f)});
    r.step(k + "AL_GAIN set -1", getf(kGain));
    r.call("_alListenerf", {kGain, bitsOf(4.0f)});
    r.step(k + "AL_GAIN set 4", getf(kGain));
    r.call("_alListenerf", {kGain, bitsOf(NAN)});
    r.step(k + "AL_GAIN set NaN", getf(kGain));
    r.call("_alListenerf", {kGain, bitsOf(INFINITY)});
    r.step(k + "AL_GAIN set infinity", getf(kGain));
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    r.step(k + "AL_GAIN set zero again", getf(kGain));
    for (uint32_t p : {kPosition, kVelocity}) {
        const std::string at = k + (p == kPosition ? "AL_POSITION" : "AL_VELOCITY");
        r.step(at + " default", get3f(p));
        r.call("_alListener3f", {p, bitsOf(1.0f), bitsOf(2.0f), bitsOf(3.0f)});
        r.step(at + " by alListener3f", get3f(p));
        r.step(at + " by alGetListenerfv", getfv(p));
        r.memory_.write<uint32_t>(kArgs, bitsOf(4.0f));
        r.memory_.write<uint32_t>(kArgs + 4, bitsOf(5.0f));
        r.memory_.write<uint32_t>(kArgs + 8, bitsOf(6.0f));
        r.call("_alListenerfv", {p, kArgs});
        r.step(at + " by alListenerfv", getfv(p));
        r.call("_alListener3i", {p, 7, 8, 9});
        r.canary();
        r.call("_alGetListeneriv", {p, kOut});
        r.step(at + " by alListener3i, read by alGetListeneriv", r.out('i'));
        r.canary();
        r.call("_alGetListener3i", {p, kOut, kOut + 8, kOut + 16});
        r.step(at + " by alGetListener3i", r.out('i'));
        r.call("_alListenerf", {p, bitsOf(1.0f)});
        r.step(at + " set by alListenerf", getfv(p));
        r.step(at + " read by alGetListenerf", getf(p));
        r.call("_alListener3f", {p, 0, 0, 0});
        r.quiet();
    }
    r.step(k + "AL_ORIENTATION default", getfv(kOrientation));
    {
        const float o[6] = {0.0f, 0.0f, 1.0f, 0.0f, 1.0f, 0.0f};
        for (int i = 0; i < 6; ++i) r.memory_.write<uint32_t>(kArgs + 4 * i, bitsOf(o[i]));
        r.call("_alListenerfv", {kOrientation, kArgs});
        r.step(k + "AL_ORIENTATION by alListenerfv", getfv(kOrientation));
        r.canary();
        r.call("_alGetListeneriv", {kOrientation, kOut});
        r.step(k + "AL_ORIENTATION by alGetListeneriv", r.out('i'));
        const int32_t oi[6] = {0, 0, -1, 0, 1, 0};
        for (int i = 0; i < 6; ++i) r.memory_.write<int32_t>(kArgs + 4 * i, oi[i]);
        r.call("_alListeneriv", {kOrientation, kArgs});
        r.step(k + "AL_ORIENTATION by alListeneriv", getfv(kOrientation));
        r.step(k + "AL_ORIENTATION read by alGetListener3f", get3f(kOrientation));
    }
    r.call("_alListenerf", {kUnknownEnum, bitsOf(1.0f)});
    r.step(k + "alListenerf of an unknown enum", "");
    r.call("_alListener3f", {kGain, bitsOf(1.0f), 0, 0});
    r.step(k + "alListener3f(AL_GAIN)", getf(kGain));
    r.call("_alListener3f", {kUnknownEnum, 0, 0, 0});
    r.step(k + "alListener3f of an unknown enum", "");
    r.step(k + "alGetListenerf of an unknown enum", getf(kUnknownEnum));
    r.step(k + "alGetListenerfv of an unknown enum", getfv(kUnknownEnum));
    r.canary();
    r.call("_alGetListeneri", {kGain, kOut});
    r.step(k + "alGetListeneri(AL_GAIN)", r.out('i'));
    r.call("_alListeneri", {kGain, 1});
    r.step(k + "alListeneri(AL_GAIN)", getf(kGain));
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    r.quiet();
}

inline void globals(Run& r) {
    const std::string k = "globals/";
    auto f = [&](uint32_t p) {
        char b[32];
        snprintf(b, sizeof b, "%g", floatOf(r.call("_alGetFloat", {p})));
        return std::string(b);
    };
    r.step(k + "AL_DISTANCE_MODEL default", hex(r.call("_alGetInteger", {kDistanceModel})));
    r.call("_alDistanceModel", {kLinearDistance});
    r.step(k + "AL_DISTANCE_MODEL set linear", hex(r.call("_alGetInteger", {kDistanceModel})));
    r.call("_alDistanceModel", {kUnknownEnum});
    r.step(k + "AL_DISTANCE_MODEL set an unknown enum", hex(r.call("_alGetInteger", {kDistanceModel})));
    r.call("_alDistanceModel", {0xD002});
    r.quiet();
    r.step(k + "AL_DOPPLER_FACTOR default", f(kDopplerFactor));
    r.call("_alDopplerFactor", {bitsOf(2.0f)});
    r.step(k + "AL_DOPPLER_FACTOR set 2", f(kDopplerFactor));
    r.call("_alDopplerFactor", {bitsOf(-1.0f)});
    r.step(k + "AL_DOPPLER_FACTOR set -1", f(kDopplerFactor));
    r.call("_alDopplerFactor", {bitsOf(NAN)});
    r.step(k + "AL_DOPPLER_FACTOR set NaN", f(kDopplerFactor) + " " + r.errors());
    r.call("_alDopplerFactor", {bitsOf(INFINITY)});
    r.step(k + "AL_DOPPLER_FACTOR set infinity", f(kDopplerFactor) + " " + r.errors());
    r.call("_alDopplerFactor", {bitsOf(1.0f)});
    r.quiet();
    r.step(k + "AL_SPEED_OF_SOUND default", f(kSpeedOfSound));
    r.call("_alSpeedOfSound", {bitsOf(100.0f)});
    r.step(k + "AL_SPEED_OF_SOUND set 100", f(kSpeedOfSound));
    r.call("_alSpeedOfSound", {bitsOf(0.0f)});
    r.step(k + "AL_SPEED_OF_SOUND set 0", f(kSpeedOfSound));
    r.call("_alSpeedOfSound", {bitsOf(NAN)});
    r.step(k + "AL_SPEED_OF_SOUND set NaN", f(kSpeedOfSound) + " " + r.errors());
    r.call("_alSpeedOfSound", {bitsOf(INFINITY)});
    r.step(k + "AL_SPEED_OF_SOUND set infinity", f(kSpeedOfSound) + " " + r.errors());
    r.call("_alSpeedOfSound", {bitsOf(343.3f)});
    r.quiet();
    r.call("_alDopplerVelocity", {bitsOf(NAN)});
    r.step(k + "AL_DOPPLER_VELOCITY set NaN", f(0xC001) + " " + r.errors());
    r.call("_alDopplerVelocity", {bitsOf(1.0f)});
    r.quiet();
}

inline void looping(Run& r) {
    const std::string k = "looping changed/";
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.call("_alSourcei", {s, kLooping, 1});
        sleepMs(400);
        r.step(k + "on while playing: 0.4 s later", r.state(s));
        r.call("_alSourcei", {s, kLooping, 0});
        sleepMs(400);
        r.step(k + "on while playing: off, 0.4 s later", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(300);
        r.step(k + "looping from the start: 0.3 s in", r.state(s));
        r.call("_alSourcei", {s, kLooping, 0});
        sleepMs(400);
        r.step(k + "looping from the start: off, 0.4 s later", r.state(s));
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(300);
        r.step(k + "looping from the start: on again and played", r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.S});
        r.call("_alSourcePlay", {s});
        sleepMs(30);
        r.call("_alSourcePause", {s});
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(400);
        r.step(k + "on while paused, then resumed: 0.4 s later", r.state(s));
        r.drop(s);
    }
}

// When a sound ends, to within a few of the mixer's periods: a state polled
// every five milliseconds, and the time it changed put in a bucket wide
// enough that the framework lands in it every time. A static half second, and
// a stream of two quarters, whose first buffer is processed half way.
inline void timing(Run& r) {
    const std::string k = "timing/";
    using Clock = std::chrono::steady_clock;
    auto ms = [](Clock::time_point since) {
        return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - since).count();
    };
    auto bucket = [](long long at, long long from, long long to) {
        return at < 0 ? std::string("never") : at < from ? "early" : at <= to ? "on time" : "late";
    };
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        long long ended = -1;
        while (ms(t0) < 1200) {
            if (r.geti(s, kSourceState) != kPlaying) {
                ended = ms(t0);
                break;
            }
            usleep(5000);
        }
        r.step(k + "a 0.5 s sound ends at 0.4 to 0.65 s", bucket(ended, 400, 650) + " " + r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.H, r.H});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        long long first = -1, ended = -1;
        while (ms(t0) < 1200) {
            if (first < 0 && r.geti(s, kProcessed) >= 1) first = ms(t0);
            if (r.geti(s, kSourceState) != kPlaying) {
                ended = ms(t0);
                break;
            }
            usleep(5000);
        }
        r.step(k + "two 0.25 s buffers: the first processed at 0.15 to 0.4 s", bucket(first, 150, 400));
        r.step(k + "two 0.25 s buffers: the stream ends at 0.4 to 0.65 s", bucket(ended, 400, 650) + " " + r.state(s));
        r.drop(s);
    }
}

// ---- the offsets
//
// AL_SEC_OFFSET, AL_SAMPLE_OFFSET and AL_BYTE_OFFSET: what each state reads,
// what a set does in each, what is out of range, and the units against each
// other. A playing source's offset is compared with a clock started at its
// play or its seek, to within kClockMs: both backends' mixers move in periods
// of some 11 ms here, 21 on a phone, and each reads up to a period ahead of the
// clock -- a play is taken up at the mixer's next render -- while an offset of
// 0, or one a seek did not move, is hundreds of milliseconds off. Everything
// read while a source is not playing is compared exactly.
//
// The framework itself needs a fraction of the margin: measured, its offset
// is 1 to 9 ms ahead of the clock after a play, a resume or a seek. The engine
// was 23 to 27 ms behind after a play or a resume while every source was a
// player node, which started late -- on a phone at a 21.3 ms IO period, behind
// by more than the margin in 15 steps -- and since its mixer of stage 5b
// starts a source in the next render as the framework's does.
// The margin stays until a phone's run of the mixer says how far it can come
// down.
constexpr double kClockMs = 60.0;

// The most the engine held for its mixer's render side during the long stream
// -- the queues its voice read, and what waited to be freed until the render
// side could not reach it -- printed after the steps since the framework has
// no such number.
inline int g_long_stream_held = -1;

inline std::string clockOf(double sec, double expected_ms) {
    const double d = sec * 1000.0 - expected_ms;
    return std::fabs(d) <= kClockMs ? "with the clock" : d < 0 ? "behind the clock" : "ahead of the clock";
}

inline std::string offsetsOf(Run& r, uint32_t s) {
    float f[3];
    int32_t i[3];
    const uint32_t ps[3] = {kSecOffset, kSampleOffset, kByteOffset};
    for (int k = 0; k < 3; ++k) {
        r.memory_.write<uint32_t>(kOut, kCanary);
        r.call("_alGetSourcef", {s, ps[k], kOut});
        f[k] = floatOf(r.memory_.read<uint32_t>(kOut));
        r.memory_.write<uint32_t>(kOut, kCanary);
        r.call("_alGetSourcei", {s, ps[k], kOut});
        i[k] = static_cast<int32_t>(r.memory_.read<uint32_t>(kOut));
    }
    char b[160];
    snprintf(b, sizeof b, "sec %g sample %g byte %g, as ints %d %d %d, %s", f[0], f[1], f[2], i[0], i[1], i[2],
             stateName(r.geti(s, kSourceState)).c_str());
    return b;
}

inline float secOf(Run& r, uint32_t s) {
    r.memory_.write<uint32_t>(kOut, kCanary);
    r.call("_alGetSourcef", {s, kSecOffset, kOut});
    return floatOf(r.memory_.read<uint32_t>(kOut));
}

// The three units, each against the clock: the seconds by alGetSourcef, the
// frames by alGetSourcef and the bytes by alGetSourcei, read as seconds of a
// sound of `rate` Hz and `frame` bytes a frame.
inline std::string clockOf3(Run& r, uint32_t s, double expected_ms, double rate = 22050, int frame = 2) {
    const double sec = secOf(r, s);
    r.memory_.write<uint32_t>(kOut, kCanary);
    r.call("_alGetSourcef", {s, kSampleOffset, kOut});
    const double sample = floatOf(r.memory_.read<uint32_t>(kOut)) / rate;
    r.memory_.write<uint32_t>(kOut, kCanary);
    r.call("_alGetSourcei", {s, kByteOffset, kOut});
    const double byte = static_cast<int32_t>(r.memory_.read<uint32_t>(kOut)) / (rate * frame);
    const std::string a = clockOf(sec, expected_ms), b = clockOf(sample, expected_ms), c = clockOf(byte, expected_ms);
    return a == b && b == c ? "all three " + a : "sec " + a + ", sample " + b + ", byte " + c;
}

// The units against one another, on a source that is not moving: the frames
// are whole, the bytes are frames of `frame` bytes, the seconds frames of
// `rate` Hz, and the integers are the floats cut.
inline std::string unitsAgree(Run& r, uint32_t s, double rate, int frame) {
    float f[3];
    int32_t i[3];
    const uint32_t ps[3] = {kSecOffset, kSampleOffset, kByteOffset};
    for (int k = 0; k < 3; ++k) {
        r.memory_.write<uint32_t>(kOut, kCanary);
        r.call("_alGetSourcef", {s, ps[k], kOut});
        f[k] = floatOf(r.memory_.read<uint32_t>(kOut));
        r.memory_.write<uint32_t>(kOut, kCanary);
        r.call("_alGetSourcei", {s, ps[k], kOut});
        i[k] = static_cast<int32_t>(r.memory_.read<uint32_t>(kOut));
    }
    std::string out;
    out += f[1] > 0 && f[1] == std::floor(f[1]) ? "whole frames" : "not whole frames";
    out += f[2] == f[1] * frame ? ", bytes are frames" : ", bytes are not frames";
    out += std::fabs(f[0] - f[1] / rate) < 1e-6 ? ", seconds are frames" : ", seconds are not frames";
    out += i[0] == static_cast<int32_t>(f[0]) && i[1] == static_cast<int32_t>(f[1]) &&
                   i[2] == static_cast<int32_t>(f[2])
               ? ", the integers cut"
               : ", the integers do not cut";
    return out;
}

inline void offsets(Run& r) {
    const std::string k = "offsets/";
    using Clock = std::chrono::steady_clock;
    auto ms = [](Clock::time_point since) {
        return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - since).count() / 1000.0;
    };
    auto untilStopped = [&](uint32_t s, Clock::time_point since, double limit_ms) {
        while (ms(since) < limit_ms) {
            if (r.geti(s, kSourceState) != kPlaying) return ms(since);
            usleep(2000);
        }
        return -1.0;
    };
    auto ends = [](double at, double from, double to) {
        return at < 0 ? std::string("never") : at < from ? "early" : at <= to ? "on time" : "late";
    };
    auto setf = [&](uint32_t s, uint32_t p, float v) { r.call("_alSourcef", {s, p, bitsOf(v)}); };
    // A static source through every state.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.step(k + "initial", offsetsOf(r, s));
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(250);
        r.step(k + "playing, 0.25 s in", clockOf3(r, s, ms(t0)));
        sleepMs(500);
        r.step(k + "playing, 0.75 s in", clockOf3(r, s, ms(t0)));
        const double paused_at = ms(t0);
        r.call("_alSourcePause", {s});
        sleepMs(30);
        const float paused = secOf(r, s);
        r.step(k + "paused: where it was paused", clockOf(paused, paused_at));
        r.step(k + "paused: the units", unitsAgree(r, s, 22050, 2));
        sleepMs(100);
        r.step(k + "paused: 0.1 s later", secOf(r, s) == paused ? "the same" : "moved");
        const Clock::time_point t1 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.step(k + "resumed, 0.1 s in", clockOf3(r, s, paused * 1000.0 + ms(t1)));
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.step(k + "stopped", offsetsOf(r, s));
        r.call("_alSourceRewind", {s});
        sleepMs(30);
        r.step(k + "rewound", offsetsOf(r, s));
        const Clock::time_point t2 = Clock::now();
        r.call("_alSourcePlay", {s});
        untilStopped(s, t2, 2500);
        r.step(k + "played to the end", offsetsOf(r, s));
        r.drop(s);
    }
    // Set while initial, in each unit and form: read back as set, cut to a
    // whole frame, up to the whole sound and no further.
    {
        struct Set {
            const char* what;
            const char* sym;
            uint32_t p, v;
        };
        const Set sets[] = {
            {"AL_SEC_OFFSET 0.5", "_alSourcef", kSecOffset, bitsOf(0.5f)},
            {"AL_SEC_OFFSET 0.123456", "_alSourcef", kSecOffset, bitsOf(0.123456f)},
            {"AL_SEC_OFFSET 1.4999", "_alSourcef", kSecOffset, bitsOf(1.4999f)},
            {"AL_SEC_OFFSET 1.5, the whole sound", "_alSourcef", kSecOffset, bitsOf(1.5f)},
            {"AL_SEC_OFFSET 2, past the end", "_alSourcef", kSecOffset, bitsOf(2.0f)},
            {"AL_SEC_OFFSET -1", "_alSourcef", kSecOffset, bitsOf(-1.0f)},
            {"AL_SEC_OFFSET NaN", "_alSourcef", kSecOffset, bitsOf(NAN)},
            {"AL_SEC_OFFSET by alSourcei, 1", "_alSourcei", kSecOffset, 1},
            {"AL_SAMPLE_OFFSET 100.6", "_alSourcef", kSampleOffset, bitsOf(100.6f)},
            {"AL_SAMPLE_OFFSET 33074", "_alSourcei", kSampleOffset, 33074},
            {"AL_SAMPLE_OFFSET 33075, the whole sound", "_alSourcei", kSampleOffset, 33075},
            {"AL_SAMPLE_OFFSET 33076", "_alSourcei", kSampleOffset, 33076},
            {"AL_SAMPLE_OFFSET -1", "_alSourcei", kSampleOffset, 0xFFFFFFFFu},
            {"AL_BYTE_OFFSET 3", "_alSourcei", kByteOffset, 3},
            {"AL_BYTE_OFFSET 1001.7", "_alSourcef", kByteOffset, bitsOf(1001.7f)},
            {"AL_BYTE_OFFSET 66149", "_alSourcei", kByteOffset, 66149},
            {"AL_BYTE_OFFSET 66150, the whole sound", "_alSourcei", kByteOffset, 66150},
            {"AL_BYTE_OFFSET 66151", "_alSourcei", kByteOffset, 66151},
        };
        for (const Set& x : sets) {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            r.quiet();
            r.call(x.sym, {s, x.p, x.v});
            const std::string e = r.errors();
            r.step(k + "set while initial: " + x.what, e + " | " + offsetsOf(r, s));
            r.drop(s);
        }
        // On a source holding no buffer: -1 refused in every unit and form,
        // before anything else; 0 and a positive one taken without a word.
        {
            const uint32_t empty = r.genSource();
            r.quiet();
            std::string got;
            const std::pair<const char*, std::function<void()>> ways[] = {
                {"sample by alSourcei", [&] { r.call("_alSourcei", {empty, kSampleOffset, 0xFFFFFFFFu}); }},
                {"sec by alSourcei", [&] { r.call("_alSourcei", {empty, kSecOffset, 0xFFFFFFFFu}); }},
                {"byte by alSourcei", [&] { r.call("_alSourcei", {empty, kByteOffset, 0xFFFFFFFFu}); }},
                {"sample by alSourceiv", [&] {
                     r.memory_.write<uint32_t>(kArgs, 0xFFFFFFFFu);
                     r.call("_alSourceiv", {empty, kSampleOffset, kArgs});
                 }},
                {"sec by alSourcef", [&] { r.call("_alSourcef", {empty, kSecOffset, bitsOf(-1.0f)}); }},
                {"byte by alSourcefv", [&] {
                     r.memory_.write<uint32_t>(kArgs, bitsOf(-1.0f));
                     r.call("_alSourcefv", {empty, kByteOffset, kArgs});
                 }},
                {"0 by alSourcei", [&] { r.call("_alSourcei", {empty, kSampleOffset, 0}); }},
                {"0.5 by alSourcef", [&] { r.call("_alSourcef", {empty, kSecOffset, bitsOf(0.5f)}); }},
            };
            for (const auto& [what, set] : ways) {
                set();
                got += std::string(got.empty() ? "" : "; ") + what + " " + r.errors();
            }
            r.step(k + "-1 on a source holding no buffer", got);
            r.drop(empty);
        }
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.memory_.write<uint32_t>(kArgs, bitsOf(0.25f));
        r.call("_alSourcefv", {s, kSecOffset, kArgs});
        r.step(k + "set while initial: by alSourcefv", offsetsOf(r, s));
        r.memory_.write<uint32_t>(kArgs, 2205);
        r.call("_alSourceiv", {s, kSampleOffset, kArgs});
        r.step(k + "set while initial: by alSourceiv", offsetsOf(r, s));
        r.call("_alSource3i", {s, kSampleOffset, 1, 2, 3});
        r.step(k + "set while initial: by alSource3i", offsetsOf(r, s));
        setf(s, kSecOffset, 0.75f);
        r.quiet();
        r.canary();
        r.call("_alGetSourcefv", {s, kSecOffset, kOut});
        r.step(k + "read by alGetSourcefv", r.out('f'));
        r.canary();
        r.call("_alGetSourceiv", {s, kSampleOffset, kOut});
        r.step(k + "read by alGetSourceiv", r.out('i'));
        r.canary();
        r.call("_alGetSource3f", {s, kSecOffset, kOut, kOut + 8, kOut + 16});
        r.step(k + "read by alGetSource3f", r.out('f'));
        r.call("_alSourceRewind", {s});
        r.step(k + "set while initial, then rewound", offsetsOf(r, s));
        r.call("_alSourceStop", {s});
        r.step(k + "...then stopped", offsetsOf(r, s));
        r.drop(s);
    }
    // An offset set before a play is not where the play starts: the play
    // starts from the beginning and the sound ends a whole sound later.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        setf(s, kSecOffset, 0.3f);
        r.step(k + "set 0.3 before a play of 0.5 s", offsetsOf(r, s));
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.step(k + "...0.1 s into the play", clockOf3(r, s, ms(t0)));
        r.step(k + "...it ends at 0.4 to 0.7 s", ends(untilStopped(s, t0, 1500), 400, 700) + ", " + offsetsOf(r, s));
        r.drop(s);
    }
    // Set while playing: a seek, at once, and the sound ends as much sooner.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        setf(s, kSecOffset, 1.0f);
        const Clock::time_point t0 = Clock::now();
        const std::string e = r.errors();
        sleepMs(100);
        r.step(k + "playing, set 1.0", e + " | " + clockOf3(r, s, 1000.0 + ms(t0)));
        setf(s, kSecOffset, 2.0f);
        r.step(k + "playing, set past the end", "");
        setf(s, kSecOffset, 0.1f);
        const Clock::time_point t1 = Clock::now();
        sleepMs(50);
        r.step(k + "playing, set back to 0.1", clockOf3(r, s, 100.0 + ms(t1)));
        setf(s, kSecOffset, 1.2f);
        const Clock::time_point t2 = Clock::now();
        r.step(k + "playing, set 1.2: it ends at 0.2 to 0.45 s", ends(untilStopped(s, t2, 1500), 200, 450) + ", " + offsetsOf(r, s));
        r.drop(s);
    }
    // Set while paused: the source is initial, the offset read back, and the
    // next play starts from the beginning.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.call("_alSourcePause", {s});
        sleepMs(30);
        setf(s, kSecOffset, 1.0f);
        const std::string e = r.errors();
        r.step(k + "paused, set 1.0", e + " | " + offsetsOf(r, s) + " " + r.state(s));
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.step(k + "paused, set 1.0: played again", clockOf3(r, s, ms(t0)));
        r.drop(s);
    }
    // Set while stopped: nothing is left unprocessed, so anything but zero is
    // too far; zero makes the source initial.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.call("_alSourceStop", {s});
        sleepMs(30);
        setf(s, kSecOffset, 1.0f);
        const std::string e = r.errors();
        r.step(k + "stopped, set 1.0", e + " | " + offsetsOf(r, s));
        setf(s, kSecOffset, 0.0f);
        const std::string e2 = r.errors();
        r.step(k + "stopped, set 0", e2 + " | " + offsetsOf(r, s) + " " + r.state(s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        setf(s, kSecOffset, 0.5f);
        const std::string e = r.errors();
        r.step(k + "nothing attached, set 0.5", e + " | " + offsetsOf(r, s));
        r.drop(s);
    }
    // Looping after a seek, turned off and on again two laps later and then
    // off: the source ends at the end of the lap in progress, the loop turned
    // on again having gone on from where the lap it interrupted would have.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        setf(s, kSecOffset, 0.4f);
        const Clock::time_point t0 = Clock::now();
        sleepMs(1250);
        r.call("_alSourcei", {s, kLooping, 0});
        r.call("_alSourcei", {s, kLooping, 1});
        const Clock::time_point t1 = Clock::now();
        sleepMs(100);
        r.step(k + "looping, seeked to 0.4, off and on again two laps on",
               clockOf3(r, s, std::fmod(400.0 + ms(t0), 500.0)) + ", " + stateName(r.geti(s, kSourceState)));
        while (std::fmod(400.0 + ms(t0), 500.0) > 250.0 || std::fmod(400.0 + ms(t0), 500.0) < 150.0) usleep(2000);
        const double off_at = ms(t0);
        r.call("_alSourcei", {s, kLooping, 0});
        // The lap in progress ends where the seek's phase says.
        const double end = off_at + (500.0 - std::fmod(400.0 + off_at, 500.0));
        const double stopped = untilStopped(s, t0, 4000);
        r.step(k + "...then off: it ends with the lap in progress",
               stopped < 0 ? std::string("never") : stopped < end - 60 ? "early" : stopped <= end + 80 ? "on time" : "late");
        (void)t1;
        r.drop(s);
    }
    // Looping: the offset goes round with the sound, a seek goes round after
    // it, and once the loop is let go the source stops having played it all.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        r.call("_alSourcei", {s, kLooping, 1});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(750);
        r.step(k + "looping 0.5 s, 0.75 s in", clockOf3(r, s, std::fmod(ms(t0), 500.0)));
        setf(s, kSecOffset, 0.4f);
        const Clock::time_point t1 = Clock::now();
        sleepMs(200);
        r.step(k + "looping, set 0.4, 0.2 s later", clockOf3(r, s, std::fmod(400.0 + ms(t1), 500.0)));
        r.call("_alSourcei", {s, kLooping, 0});
        untilStopped(s, t1, 1500);
        r.step(k + "looping let go, ended", offsetsOf(r, s));
        r.drop(s);
    }
    // A queue: from its head as it stands, processed buffers included until
    // they are taken back.
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.M, r.H});
        r.step(k + "a queue of 0.5 and 0.25 s, initial", offsetsOf(r, s));
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(600);
        r.step(k + "...0.6 s in", clockOf3(r, s, ms(t0)) + ", " + std::to_string(r.geti(s, kProcessed)) + " processed");
        r.unqueueStep(k + "...the first taken back", s, 1);
        r.step(k + "...counted from the second", clockOf3(r, s, ms(t0) - 500.0));
        untilStopped(s, t0, 1500);
        r.step(k + "...drained", offsetsOf(r, s));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.M, r.M});
        setf(s, kSecOffset, 0.7f);
        r.step(k + "a queue of two 0.5 s, set 0.7 while initial", offsetsOf(r, s));
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        setf(s, kSecOffset, 0.9f);
        const Clock::time_point t0 = Clock::now();
        sleepMs(50);
        r.step(k + "...playing, set 0.9", clockOf3(r, s, 900.0 + ms(t0)) + ", " + std::to_string(r.geti(s, kProcessed)) + " processed");
        setf(s, kSecOffset, 0.6f);
        r.step(k + "...set 0.6, past what is left unprocessed", "");
        setf(s, kSecOffset, 0.2f);
        const Clock::time_point t1 = Clock::now();
        sleepMs(50);
        r.step(k + "...set 0.2, in the processed one", clockOf3(r, s, 200.0 + ms(t1)) + ", " + std::to_string(r.geti(s, kProcessed)) + " processed");
        r.drop(s);
    }
    // Taken back while paused, while initial with an offset set, and right
    // after a seek: the offsets count from the head as it is now.
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.M, r.M});
        r.call("_alSourcePlay", {s});
        sleepMs(650);
        r.call("_alSourcePause", {s});
        sleepMs(30);
        r.memory_.write<uint32_t>(kOut, kCanary);
        r.call("_alGetSourcei", {s, kSampleOffset, kOut});
        const int32_t before = r.memory_.read<int32_t>(kOut);
        r.unqueueStep(k + "paused in the second of two, the first taken back", s, 1);
        r.memory_.write<uint32_t>(kOut, kCanary);
        r.call("_alGetSourcei", {s, kSampleOffset, kOut});
        const int32_t after = r.memory_.read<int32_t>(kOut);
        r.step(k + "...its offset, paused", std::string(after == before - 11025 ? "less by the first's frames" : "not less by the first's frames") +
                                        ", " + r.state(s));
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.step(k + "...resumed", clockOf3(r, s, after / 22.05 + ms(t0)));
        r.drop(s);
        for (const auto& [b, at, what] : {std::tuple<uint32_t, float, const char*>{r.M, 0.1f, "two of 0.5 s, set 0.1"},
                                          {r.H, 0.3f, "0.5 and 0.25 s, set 0.3"}}) {
            const uint32_t q = r.genSource();
            r.queue(q, {r.M, b});
            setf(q, kSecOffset, at);
            r.unqueueStep(k + "initial, a queue of " + what + ", the first taken back", q, 1);
            r.step(k + "...its offset, " + what, offsetsOf(r, q));
            r.drop(q);
        }
        // Taken back once the mixer has taken the seek up. Asked at once, the
        // framework refuses it -- the seek is not taken up until its mixer's
        // next period, and neither is the buffer it passed processed -- and
        // so does the engine, until its node's next render; but whether two
        // calls in a row fall either side of a period is a race on both, and
        // it is not compared.
        const uint32_t t = r.genSource();
        r.queue(t, {r.M, r.M});
        r.call("_alSourcePlay", {t});
        sleepMs(100);
        setf(t, kSecOffset, 0.8f);
        const Clock::time_point t1 = Clock::now();
        sleepMs(50);
        r.unqueueStep(k + "playing, set 0.8, the first taken back 50 ms later", t, 1);
        r.step(k + "...counted from the second", clockOf3(r, t, 300.0 + ms(t1)) + ", " + r.state(t));
        r.drop(t);
    }
    // Seeks on a stream: into its third buffer, with a buffer queued after
    // the cut and the two it passed taken back.
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.M, r.M, r.M});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        setf(s, kSecOffset, 1.2f);
        const Clock::time_point t0 = Clock::now();
        sleepMs(60);
        r.step(k + "a queue of three 0.5 s, set 1.2 while playing",
               clockOf3(r, s, 1200.0 + ms(t0)) + ", " + std::to_string(r.geti(s, kProcessed)) + " processed");
        r.queue(s, {r.H});
        r.step(k + "...a buffer queued after it", r.state(s));
        r.unqueueStep(k + "...the two it passed taken back", s, 2);
        r.step(k + "...counted from the third", clockOf3(r, s, 200.0 + ms(t0)));
        r.step(k + "...it drains 0.55 s after the seek, at 0.45 to 0.8 s",
               ends(untilStopped(s, t0, 1500), 450, 800) + ", " + offsetsOf(r, s));
        r.drop(s);
    }
    // A long stream: two thousand buffers of 2.5 ms queued and taken back
    // while it plays, a guest refilling as the processed come back, and the
    // offset read as it goes -- what has been taken back and the offset
    // together are where the clock is.
    {
        const uint32_t s = r.genSource();
        std::vector<uint32_t> pool;
        for (int i = 0; i < 32; ++i) pool.push_back(r.buffer("Q", kMono16, 0.0025, 22050));
        const double each = 55.0 / 22050.0 * 1000.0;  // 2.5 ms is 55 frames
        for (uint32_t b : pool) r.queue(s, {b});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        int back = 0, reads = 0, with = 0, most = 0;
        bool stopped = false;
        while (back < 2000 && ms(t0) < 15000) {
            const uint32_t p = r.geti(s, kProcessed);
            if (p && p != kCanary) {
                r.memory_.write<uint32_t>(kArgs + 0x100, 0);
                r.call("_alSourceUnqueueBuffers", {s, p, kArgs + 0x100});
                for (uint32_t i = 0; i < p; ++i) {
                    const uint32_t b = r.memory_.read<uint32_t>(kArgs + 0x100 + 4 * i);
                    if (b) r.queue(s, {b});
                }
                back += static_cast<int>(p);
            }
            if (r.geti(s, kSourceState) != kPlaying) stopped = true;
            if ((back / 50) > reads) {
                ++reads;
                const double at = ms(t0);
                if (clockOf(secOf(r, s) + back * each / 1000.0, at) == "with the clock") ++with;
                if (r.engine_) most = std::max(most, static_cast<int>(alengine::HandoverHeld()));
            }
            usleep(1000);
        }
        if (r.engine_) g_long_stream_held = most;
        r.step(k + "a long stream, two thousand buffers taken back and queued again",
               std::string(back >= 2000 ? "all taken back" : "not all taken back") +
                   (stopped ? ", stopped on the way" : ", never stopped") +
                   (with == reads ? ", every offset with the clock" : ", not every offset with the clock"));
        r.drop(s);
        for (uint32_t b : pool) r.dropBuffer(b);
    }
    // Other formats: the bytes are frames of the format's size.
    {
        const uint32_t st = r.buffer("ST", kStereo16, 1.0, 44100);
        const uint32_t m8 = r.buffer("M8", kMono8, 1.0, 11025);
        for (const auto& [b, rate, frame, what] : {std::tuple<uint32_t, double, int, const char*>{st, 44100, 4, "stereo 16-bit at 44.1 kHz"},
                                                   {m8, 11025, 1, "mono 8-bit at 11 kHz"}}) {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, b});
            setf(s, kSecOffset, 0.5f);
            r.step(k + what + ", set 0.5", offsetsOf(r, s));
            r.call("_alSourcePlay", {s});
            sleepMs(150);
            r.call("_alSourcePause", {s});
            sleepMs(30);
            r.step(k + what + ", paused", unitsAgree(r, s, rate, frame));
            r.drop(s);
        }
        r.dropBuffer(st);
        r.dropBuffer(m8);
    }
    // How often a playing source's offset moves: once a mixer period, and
    // never back.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        std::vector<double> at;
        float last = 0.0f;
        bool back = false;
        while (ms(t0) < 450) {
            r.memory_.write<uint32_t>(kOut, kCanary);
            r.call("_alGetSourcef", {s, kSampleOffset, kOut});
            const float v = floatOf(r.memory_.read<uint32_t>(kOut));
            if (v < last) back = true;
            if (v != last) at.push_back(ms(t0));
            last = v;
            usleep(500);
        }
        std::vector<double> gaps;
        for (size_t i = 1; i < at.size(); ++i) gaps.push_back(at[i] - at[i - 1]);
        std::sort(gaps.begin(), gaps.end());
        const double median = gaps.empty() ? -1 : gaps[gaps.size() / 2];
        // Up to 50 ms: a Mac's mixer period is 10.7 ms, the simulator's 10, a
        // phone's 21.3, and a host whose period is 1024 or 2048 frames is to
        // read the same.
        r.step(k + "playing, how often it moves",
               std::string(median >= 5 && median <= 50 ? "every 5 to 50 ms" : "not every 5 to 50 ms") +
                   (back ? ", and back" : ", never back"));
        r.drop(s);
    }
    // A guest that seeks all the time: a thousand seeks, and then one every
    // frame for a second to where its clock says the music is.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(50);
        uint32_t errs = 0;
        for (int i = 0; i < 1000; ++i) {
            r.call("_alSourcef", {s, kSampleOffset, bitsOf(static_cast<float>((i * 997) % 30000))});
            errs |= r.call("_alGetError");
        }
        r.step(k + "a thousand seeks while playing", "errors " + hex(errs) + ", " + stateName(r.geti(s, kSourceState)));
        const Clock::time_point t0 = Clock::now();
        while (ms(t0) < 1000) {
            setf(s, kSecOffset, static_cast<float>(0.2 + ms(t0) / 1000.0));
            sleepMs(16);
        }
        r.step(k + "a seek every frame for a second, to the clock", clockOf3(r, s, 200.0 + ms(t0)));
        r.drop(s);
    }
    // The offsets under a pitch and a Doppler shift. Measured on the
    // framework: an offset is where the sound has got to, which moves at the
    // pitch times the clock (0.192 s 0.1 s into a pitch of 2, 0.917 s after 0.3
    // s at 1 and 0.3 at 2), and a pitch of 0 still moves, at a hundredth of the
    // mixer's rate over the buffer's. Each offset is read back over its rate and
    // compared with the clock, so that a node 25 ms late at its start is as
    // late at any rate.
    {
        auto overRate = [&](uint32_t s, double rate, double since_ms, double from_sec = 0) {
            return clockOf(from_sec + (secOf(r, s) - from_sec) / rate, since_ms);
        };
        for (float pitch : {2.0f, 0.5f}) {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            setf(s, kPitch, pitch);
            const Clock::time_point t0 = Clock::now();
            r.call("_alSourcePlay", {s});
            sleepMs(300);
            char lab[96];
            snprintf(lab, sizeof lab, "pitch %g, 0.3 s in: the offset over the pitch", pitch);
            r.step(k + lab, overRate(s, pitch, ms(t0)));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            const Clock::time_point t0 = Clock::now();
            r.call("_alSourcePlay", {s});
            sleepMs(200);
            const double at = ms(t0);
            const float before = secOf(r, s);
            setf(s, kPitch, 2.0f);
            sleepMs(250);
            r.step(k + "pitch 1 for 0.2 s, then 2 for 0.25 s",
                   overRate(s, 2.0, ms(t0) - at + before * 1000.0, before));
            const double paused_at = ms(t0);
            r.call("_alSourcePause", {s});
            sleepMs(30);
            const float paused = secOf(r, s);
            r.step(k + "...paused", clockOf(before + (paused - before) / 2.0, paused_at - at + before * 1000.0));
            sleepMs(100);
            r.step(k + "...0.1 s later", secOf(r, s) == paused ? "the same" : "moved");
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            setf(s, kPitch, 2.0f);
            const Clock::time_point t0 = Clock::now();
            r.call("_alSourcePlay", {s});
            r.step(k + "pitch 2: a 1.5 s sound ends at 0.65 to 0.95 s",
                   ends(untilStopped(s, t0, 2000), 650, 950) + ", " + offsetsOf(r, s));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            setf(s, kPitch, 2.0f);
            r.call("_alSourcePlay", {s});
            sleepMs(100);
            setf(s, kSecOffset, 0.5f);
            const Clock::time_point t1 = Clock::now();
            sleepMs(200);
            r.step(k + "pitch 2, set 0.5, 0.2 s later", overRate(s, 2.0, ms(t1) + 500.0, 0.5));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.queue(s, {r.L, r.L});
            setf(s, kPitch, 2.0f);
            const Clock::time_point t0 = Clock::now();
            r.call("_alSourcePlay", {s});
            sleepMs(950);
            const std::string at = overRate(s, 2.0, ms(t0));
            r.step(k + "a stream of two 1.5 s buffers at pitch 2, 0.95 s in",
                   at + ", processed " + std::to_string(static_cast<int32_t>(r.geti(s, kProcessed))));
            r.drop(s);
        }
        {
            // Half the speed of sound closing: twice the rate.
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            r.call("_alSource3f", {s, kPosition, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-10.0f)});
            r.call("_alSource3f", {s, kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(171.65f)});
            const Clock::time_point t0 = Clock::now();
            r.call("_alSourcePlay", {s});
            sleepMs(300);
            r.step(k + "a source closing at half the speed of sound, 0.3 s in: the offset over 2", overRate(s, 2.0, ms(t0)));
            r.drop(s);
        }
        {
            // A pitch the engine hears as one (within its dead band of a tenth
            // of a percent, see al_engine.mm's setRate), and so its offset
            // too: behind the framework's by 0.09% of the time it plays, 1.2
            // ms 1.3 s in, well inside the clock's margin.
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            setf(s, kPitch, 1.0009f);
            const Clock::time_point t0 = Clock::now();
            r.call("_alSourcePlay", {s});
            sleepMs(1300);
            r.step(k + "pitch 1.0009, 1.3 s in: the offset over the pitch", overRate(s, 1.0009, ms(t0)));
            r.drop(s);
        }
        {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            setf(s, kPitch, 0.0f);
            r.call("_alSourcePlay", {s});
            sleepMs(500);
            const float sec = secOf(r, s);
            // macOS's floor, a hundredth of the mixer's rate over the
            // buffer's, moves some 11 ms in the half second; iOS's, 0.1
            // whatever the rates, 50 ms. The line between is 30 ms: at 50 a
            // render's quantum put iOS's either side of it.
            r.step(k + "pitch 0, 0.5 s in", sec <= 0.0f ? "still" : sec < 0.03f ? "moved, under 30 ms" : "moved further");
            r.drop(s);
        }
    }
}

// ---- an offset set while a source is not playing, where the two frameworks
// part
//
// macOS's framework makes a source initial at such a set and drops the offset
// at the next play (offsets(), above); iOS's keeps one set while initial for
// that play and takes one set while paused or stopped without a word and
// keeps it nowhere (docs/audio.md, "What the engine answers on iOS"). These
// ask what the script above left open, each answered on iOS as a program of
// its own asked iOS's framework in the simulator (tests/data/aldiff-ios-27.2.txt,
// class m): past the end, at the very end, forgotten or kept on the way to the
// play, a paused source stopped, the second a stopped source refuses, a queue
// taken back from, and a buffer never filled behind a sound.
inline void offsetsKept(Run& r) {
    const std::string k = "offsets kept/";
    using Clock = std::chrono::steady_clock;
    auto ms = [](Clock::time_point since) {
        return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - since).count() / 1000.0;
    };
    auto untilStopped = [&](uint32_t s, Clock::time_point since, double limit_ms) {
        while (ms(since) < limit_ms) {
            if (r.geti(s, kSourceState) != kPlaying) return ms(since);
            usleep(2000);
        }
        return -1.0;
    };
    auto setf = [&](uint32_t s, uint32_t p, float v) { r.call("_alSourcef", {s, p, bitsOf(v)}); };
    // Played 0.1 s and read against the clock: from the start, or from `from`.
    auto played = [&](uint32_t s, double from_ms) {
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        const std::string e = r.errors();
        sleepMs(100);
        const uint32_t st = r.geti(s, kSourceState);
        return e + " | " + (st == kPlaying ? clockOf3(r, s, from_ms + ms(t0)) : offsetsOf(r, s));
    };
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.quiet();
        setf(s, kSecOffset, 2.0f);
        const std::string e = r.errors();
        r.step(k + "2 s set while initial, past the end of 1.5, then played", e + " | " + played(s, 0));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcei", {s, kSampleOffset, 33075});
        r.quiet();
        r.step(k + "the whole sound set while initial, then played", played(s, 0));
        r.call("_alSourcePlay", {s});
        r.step(k + "...and played again", r.errors() + " " + stateName(r.geti(s, kSourceState)));
        r.drop(s);
    }
    for (const char* then : {"rewound", "stopped", "given its buffer again"}) {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        setf(s, kSecOffset, 0.5f);
        if (!strcmp(then, "rewound")) r.call("_alSourceRewind", {s});
        else if (!strcmp(then, "stopped")) r.call("_alSourceStop", {s});
        else r.call("_alSourcei", {s, kBuffer, r.L});
        r.quiet();
        r.step(k + "0.5 set while initial, " + then + ", then played", played(s, 0));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.call("_alSourcePause", {s});
        sleepMs(30);
        const float paused = secOf(r, s);
        r.call("_alSourceStop", {s});
        sleepMs(30);
        const float now = secOf(r, s);
        const char* reads = now == paused ? "reads where it was paused"
                            : now == 1.5f ? "reads the whole sound"
                                          : "reads elsewhere";
        r.step(k + "paused, then stopped", std::string(reads) + ", " + stateName(r.geti(s, kSourceState)) +
                                               ", processed " + std::to_string(r.geti(s, kProcessed)));
        setf(s, kSecOffset, 1.4f);
        r.step(k + "...1.4 set", r.errors() + " " + stateName(r.geti(s, kSourceState)));
        r.step(k + "...then played", played(s, 0));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(200);
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.quiet();
        std::string got;
        using Set = std::tuple<const char*, uint32_t, uint32_t>;
        for (const auto& [what, p, v] : {Set{"sec 0.9999", kSecOffset, bitsOf(0.9999f)},
                                         Set{"sec 1", kSecOffset, bitsOf(1.0f)},
                                         Set{"sample 30000", kSampleOffset, 30000},
                                         Set{"sample 1", kSampleOffset, 1},
                                         Set{"byte 60000", kByteOffset, 60000}}) {
            r.call(p == kSecOffset ? "_alSourcef" : "_alSourcei", {s, p, v});
            got += std::string(got.empty() ? "" : "; ") + what + " " + r.errors();
        }
        r.step(k + "stopped 0.2 s into 1.5, offsets set", got + " | " + offsetsOf(r, s));
        r.step(k + "...then played", played(s, 0));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        untilStopped(s, t0, 1500);
        sleepMs(30);
        r.quiet();
        std::string got;
        for (float v : {0.6f, 5.0f}) {
            setf(s, kSecOffset, v);
            char b[32];
            snprintf(b, sizeof b, "%g ", v);
            got += std::string(got.empty() ? "" : "; ") + b + r.errors();
        }
        r.step(k + "0.5 s played out, offsets set", got + " | " + offsetsOf(r, s));
        r.drop(s);
    }
    // A sample or byte offset on a source stopped and asked nothing since,
    // each on a source of its own: macOS's makes it initial, keeping one
    // within the queue and refusing one past it; iOS's takes either and keeps
    // it nowhere.
    {
        using Set = std::tuple<const char*, uint32_t, uint32_t>;
        for (const auto& [what, p, v] : {Set{"sample 30000", kSampleOffset, 30000}, Set{"byte 60000", kByteOffset, 60000},
                                         Set{"sample 40000, past the end", kSampleOffset, 40000}}) {
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, r.L});
            r.call("_alSourcePlay", {s});
            sleepMs(200);
            r.call("_alSourceStop", {s});
            sleepMs(30);
            r.quiet();
            r.call("_alSourcei", {s, p, v});
            const std::string e = r.errors();
            r.step(k + "stopped 0.2 s into 1.5, " + what + " set", e + " | " + offsetsOf(r, s));
            r.drop(s);
        }
    }
    // Stopped while paused, an offset past the queue: macOS's refuses it and
    // leaves the source initial at 0 -- where a paused one refused stays
    // paused -- and iOS's takes it and keeps it nowhere.
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.call("_alSourcePause", {s});
        sleepMs(30);
        const float paused = secOf(r, s);
        r.call("_alSourceStop", {s});
        sleepMs(30);
        r.quiet();
        setf(s, kSecOffset, 2.0f);
        const std::string e = r.errors();
        const float now = secOf(r, s);
        const char* reads = now == paused ? "reads where it was paused"
                            : now == 0.0f ? "reads 0"
                            : now == 1.5f ? "reads the whole sound"
                                          : "reads elsewhere";
        r.step(k + "paused, then stopped, 2 s set, past the end",
               e + " " + reads + ", " + stateName(r.geti(s, kSourceState)));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        r.queue(s, {r.M, r.M});
        setf(s, kSecOffset, 0.1f);
        r.canary();
        r.call("_alSourceUnqueueBuffers", {s, 1, kOut});
        r.quiet();
        r.step(k + "two of 0.5 s, 0.1 set, the first taken back", offsetsOf(r, s));
        r.step(k + "...then played", played(s, 100));
        r.drop(s);
    }
    {
        const uint32_t s = r.genSource();
        const uint32_t never = r.genBuffer("NEVER");
        r.queue(s, {r.M});
        r.quiet();
        r.queue(s, {never});
        const std::string e = r.errors();
        r.step(k + "a sound, then a buffer never filled, queued", e + " | " + r.state(s));
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        const double end = untilStopped(s, t0, 1500);
        const char* ends = end < 0     ? "never ends"
                           : end < 400  ? "ends early"
                           : end <= 700 ? "ends on time"
                                        : "ends late";
        r.step(k + "...played", std::string(ends) + ", " + r.state(s));
        r.drop(s);
        r.dropBuffer(never);
    }
}

// ---- iOS's rules the script above did not ask, each answered on iOS as a
// program of its own asked iOS's framework (tests/data/aldiff-ios-27.2.txt,
// class m): alGetListeneri with no context, and a maximum distance and a
// cone outer gain of -0, and of 0 by alSourcei.
inline void rulesKept(Run& r) {
    const std::string k = "rules kept/";
    {
        r.call("_alcMakeContextCurrent", {0});
        r.quiet();
        r.canary();
        r.call("_alGetListeneri", {kGain, kOut});
        const std::string got = r.out('x');
        const std::string e = r.errors();
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.quiet();
        r.step(k + "alGetListeneri with no context", got + " " + e);
    }
    {
        const uint32_t s = r.genSource();
        r.quiet();
        auto setf = [&](uint32_t p, float v) { r.call("_alSourcef", {s, p, bitsOf(v)}); };
        setf(kMaxDistance, -0.0f);
        const std::string a = r.errors();
        r.call("_alSourcei", {s, kMaxDistance, 0});
        const std::string b = r.errors();
        setf(kConeOuterGain, 0.5f);
        r.quiet();
        setf(kConeOuterGain, -0.0f);
        const std::string c = r.errors();
        r.call("_alSourcei", {s, kConeOuterGain, 0});
        const std::string d = r.errors();
        r.canary();
        r.call("_alGetSourcef", {s, kConeOuterGain, kOut});
        r.step(k + "AL_MAX_DISTANCE and AL_CONE_OUTER_GAIN of -0, and of 0 by alSourcei",
               "max -0 " + a + "; max 0 by alSourcei " + b + "; cone -0 " + c + "; cone 0 by alSourcei " + d +
                   " | cone reads " + r.out('f'));
        r.drop(s);
    }
}

// ---- the ALC integers, the extensions and the enum values

inline void queries(Run& r) {
    const std::string k = "queries/";
    struct P {
        const char* name;
        uint32_t p;
    };
    const P ints[] = {
        {"ALC_MAJOR_VERSION", kAlcMajor}, {"ALC_MINOR_VERSION", kAlcMinor},
        {"ALC_ATTRIBUTES_SIZE", kAlcAttributesSize}, {"ALC_ALL_ATTRIBUTES", kAlcAllAttributes},
        {"ALC_FREQUENCY", kAlcFrequency}, {"ALC_REFRESH", kAlcRefresh}, {"ALC_SYNC", kAlcSync},
        {"ALC_MONO_SOURCES", kAlcMonoSources}, {"ALC_STEREO_SOURCES", kAlcStereoSources},
        {"ALC_CAPTURE_SAMPLES", kAlcCaptureSamples}, {"an unknown enum", kUnknownEnum},
    };
    auto geti = [&](uint32_t dev, uint32_t p, uint32_t n) {
        r.canary();
        r.call("_alcGetIntegerv", {dev, p, n, kOut});
        const std::string got = r.out('x');
        return got + " " + r.errors();
    };
    for (const P& p : ints) {
        r.step(k + "alcGetIntegerv(" + p.name + ")",
               "4 words: " + geti(r.dev, p.p, 4) + " | none: " + geti(r.dev, p.p, 0) +
                   " | no device: " + geti(0, p.p, 1) + " | no device, none: " + geti(0, p.p, 0));
    }
    r.call("_alcGetIntegerv", {r.dev, kAlcMajor, 1, 0});
    r.step(k + "alcGetIntegerv with no array", "");
    // A name into guest memory, for the calls that take one.
    auto ask = [&](const char* sym, bool device, uint32_t dev, const char* name) {
        const uint32_t at = kArgs + 0x200;
        memset(r.memory_.host(at), 0, 256);
        memcpy(r.memory_.host(at), name, strlen(name));
        const uint32_t v = device ? r.call(sym, {dev, at}) : r.call(sym, {at});
        return hex(v);
    };
    for (const char* n : {"AL_EXT_OFFSET", "AL_EXT_LINEAR_DISTANCE", "AL_EXT_EXPONENT_DISTANCE", "AL_EXT_float32",
                          "AL_EXT_FLOAT32", "AL_EXT_STATIC_BUFFER", "AL_EXT_SOURCE_NOTIFICATIONS",
                          "AL_EXT_SOURCE_SPATIALIZATION", "AL_EXT_MCFORMATS", "AL_EXT_IMA4", "AL_EXT_vorbis",
                          "al_ext_offset", "AL_EXT_OFFSET ", "AL_EXT", "", "ALC_EXT_CAPTURE", "ALC_ENUMERATION_EXT",
                          "ALC_EXT_MAC_OSX", "ALC_EXT_ASA", "ALC_EXT_ASA_REVERB", "ALC_EXT_ASA_DISTORTION",
                          "ALC_EXT_ASA_ROGER_BEEP", "ALC_EXT_OUTPUT_CAPTURER", "ALC_EXT_EFX", "ALC_ENUMERATE_ALL_EXT",
                          "alc_ext_capture", "ALC_EXT_disconnect"}) {
        r.step(k + "extension \"" + n + "\"",
               "al " + ask("_alIsExtensionPresent", false, 0, n) + ", alc " +
                   ask("_alcIsExtensionPresent", true, r.dev, n) + ", alc of no device " +
                   ask("_alcIsExtensionPresent", true, 0, n) + " " + r.errors());
    }
    // Every name below, by both calls, with a device and without: the
    // framework's table, which the engine keeps, and some names it does not
    // have. Thirty to a step.
    static const char* const kNames[] = {
        "ALC_ALL_ATTRIBUTES", "ALC_ALL_DEVICES_SPECIFIER", "ALC_ASA_DISTORTION_ENABLE",
        "ALC_ASA_DISTORTION_MIX", "ALC_ASA_DISTORTION_ON", "ALC_ASA_DISTORTION_PRESET",
        "ALC_ASA_DISTORTION_TYPE", "ALC_ASA_DISTORTION_TYPE_AlienChatter",
        "ALC_ASA_DISTORTION_TYPE_BitBrush", "ALC_ASA_DISTORTION_TYPE_BrokenSpeaker",
        "ALC_ASA_DISTORTION_TYPE_BufferBeats", "ALC_ASA_DISTORTION_TYPE_Cellphone",
        "ALC_ASA_DISTORTION_TYPE_CosmicInteference", "ALC_ASA_DISTORTION_TYPE_Decimated1",
        "ALC_ASA_DISTORTION_TYPE_Decimated2", "ALC_ASA_DISTORTION_TYPE_Decimated3",
        "ALC_ASA_DISTORTION_TYPE_Decimated4", "ALC_ASA_DISTORTION_TYPE_DistortedFunk",
        "ALC_ASA_DISTORTION_TYPE_DistortionCubed", "ALC_ASA_DISTORTION_TYPE_DistortionSquared",
        "ALC_ASA_DISTORTION_TYPE_Echo1", "ALC_ASA_DISTORTION_TYPE_Echo2",
        "ALC_ASA_DISTORTION_TYPE_EchoTight1", "ALC_ASA_DISTORTION_TYPE_EchoTight2",
        "ALC_ASA_DISTORTION_TYPE_EverythingBroken", "ALC_ASA_DISTORTION_TYPE_GoldenPi",
        "ALC_ASA_DISTORTION_TYPE_LoFi", "ALC_ASA_DISTORTION_TYPE_RadioTower",
        "ALC_ASA_DISTORTION_TYPE_Waves", "ALC_ASA_OBSTRUCTION", "ALC_ASA_OCCLUSION",
        "ALC_ASA_REVERB_EQ_BANDWIDTH", "ALC_ASA_REVERB_EQ_BANDWITH", "ALC_ASA_REVERB_EQ_FREQ",
        "ALC_ASA_REVERB_EQ_GAIN", "ALC_ASA_REVERB_GLOBAL_LEVEL", "ALC_ASA_REVERB_ON",
        "ALC_ASA_REVERB_PRESET", "ALC_ASA_REVERB_QUALITY", "ALC_ASA_REVERB_QUALITY_High",
        "ALC_ASA_REVERB_QUALITY_Low", "ALC_ASA_REVERB_QUALITY_Max", "ALC_ASA_REVERB_QUALITY_Medium",
        "ALC_ASA_REVERB_QUALITY_Min", "ALC_ASA_REVERB_ROOM_TYPE", "ALC_ASA_REVERB_ROOM_TYPE_Cathedral",
        "ALC_ASA_REVERB_ROOM_TYPE_LargeChamber", "ALC_ASA_REVERB_ROOM_TYPE_LargeHall",
        "ALC_ASA_REVERB_ROOM_TYPE_LargeHall2", "ALC_ASA_REVERB_ROOM_TYPE_LargeRoom",
        "ALC_ASA_REVERB_ROOM_TYPE_LargeRoom2", "ALC_ASA_REVERB_ROOM_TYPE_MediumChamber",
        "ALC_ASA_REVERB_ROOM_TYPE_MediumHall", "ALC_ASA_REVERB_ROOM_TYPE_MediumHall2",
        "ALC_ASA_REVERB_ROOM_TYPE_MediumHall3", "ALC_ASA_REVERB_ROOM_TYPE_MediumRoom",
        "ALC_ASA_REVERB_ROOM_TYPE_Plate", "ALC_ASA_REVERB_ROOM_TYPE_SmallRoom", "ALC_ASA_REVERB_SEND_LEVEL",
        "ALC_ASA_ROGER_BEEP_ENABLE", "ALC_ASA_ROGER_BEEP_GAIN", "ALC_ASA_ROGER_BEEP_ON",
        "ALC_ASA_ROGER_BEEP_PRESET", "ALC_ASA_ROGER_BEEP_SENSITIVITY",
        "ALC_ASA_ROGER_BEEP_SENSITIVITY_Heavy", "ALC_ASA_ROGER_BEEP_SENSITIVITY_Light",
        "ALC_ASA_ROGER_BEEP_SENSITIVITY_Medium", "ALC_ASA_ROGER_BEEP_TYPE", "ALC_ASA_ROGER_BEEP_TYPE_CB",
        "ALC_ASA_ROGER_BEEP_TYPE_SB", "ALC_ASA_ROGER_BEEP_TYPE_TC", "ALC_ASA_ROGER_BEEP_TYPE_WT",
        "ALC_ATTRIBUTES_SIZE", "ALC_CAPTURE_DEFAULT_DEVICE_SPECIFIER", "ALC_CAPTURE_DEVICE_SPECIFIER",
        "ALC_CAPTURE_SAMPLES", "ALC_CONNECTED", "ALC_CONVERT_DATA_UPON_LOADING",
        "ALC_DEFAULT_ALL_DEVICES_SPECIFIER", "ALC_DEFAULT_DEVICE_SPECIFIER", "ALC_DEVICE_SPECIFIER",
        "ALC_EFX_MAJOR_VERSION", "ALC_EFX_MINOR_VERSION", "ALC_ENUMERATION_EXT", "ALC_EXTENSIONS",
        "ALC_EXT_ASA", "ALC_EXT_ASA_DISTORTION", "ALC_EXT_ASA_ROGER_BEEP", "ALC_EXT_CAPTURE",
        "ALC_EXT_MAC_OSX", "ALC_FALSE", "ALC_FREQUENCY", "ALC_HRTF_SOFT", "ALC_INVALID",
        "ALC_INVALID_CONTEXT", "ALC_INVALID_DEVICE", "ALC_INVALID_ENUM", "ALC_INVALID_VALUE",
        "ALC_IPHONE_RENDER_CHANNEL_COUNT_MULTICHANNEL", "ALC_IPHONE_RENDER_CHANNEL_COUNT_STEREO",
        "ALC_IPHONE_SPATIAL_RENDERING_QUALITY_HEADPHONES", "ALC_IPHONE_SPATIAL_RENDERING_QUALITY_HIGH",
        "ALC_IPHONE_SPATIAL_RENDERING_QUALITY_LOW", "ALC_MAC_OSX_CONVERT_DATA_UPON_LOADING",
        "ALC_MAC_OSX_MIXER_MAXIMUM_BUSSES", "ALC_MAC_OSX_MIXER_OUTPUT_RATE",
        "ALC_MAC_OSX_RENDER_CHANNEL_COUNT", "ALC_MAC_OSX_RENDER_CHANNEL_COUNT_MULTICHANNEL",
        "ALC_MAC_OSX_RENDER_CHANNEL_COUNT_STEREO", "ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY",
        "ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_HEADPHONES", "ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_HIGH",
        "ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_LOW", "ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_MEDIUM",
        "ALC_MAJOR_VERSION", "ALC_MAX_AUXILIARY_SENDS", "ALC_MINOR_VERSION", "ALC_MIXER_MAXIMUM_BUSSES",
        "ALC_MIXER_OUTPUT_RATE", "ALC_MONO_SOURCES", "ALC_NO_ERROR", "ALC_OUT_OF_MEMORY", "ALC_REFRESH",
        "ALC_RENDER_CHANNEL_COUNT", "ALC_RENDER_CHANNEL_COUNT_HEADPHONES",
        "ALC_RENDER_CHANNEL_COUNT_MULTICHANNEL", "ALC_RENDER_CHANNEL_COUNT_STEREO",
        "ALC_SPATIAL_RENDERING_QUALITY", "ALC_SPATIAL_RENDERING_QUALITY_HEADPHONES",
        "ALC_SPATIAL_RENDERING_QUALITY_HIGH", "ALC_SPATIAL_RENDERING_QUALITY_LOW",
        "ALC_SPATIAL_RENDERING_QUALITY_MEDIUM", "ALC_STEREO_SOURCES", "ALC_SYNC", "ALC_TRUE", "AL_ASA",
        "AL_ATTENUATION", "AL_AUXILIARY_SEND_FILTER", "AL_BITS", "AL_BUFFER", "AL_BUFFERS_PROCESSED",
        "AL_BUFFERS_PROCESSED_CHANGE", "AL_BUFFERS_PROCESSED_EXT", "AL_BUFFERS_QUEUED", "AL_BYTE_LOKI",
        "AL_BYTE_OFFSET", "AL_BYTE_RW_OFFSETS_EXT", "AL_CHANNELS", "AL_CHANNEL_MASK", "AL_CONE_INNER",
        "AL_CONE_INNER_ANGLE", "AL_CONE_OUTER", "AL_CONE_OUTER_ANGLE", "AL_CONE_OUTER_GAIN", "AL_DATA",
        "AL_DIRECTION", "AL_DIRECT_FILTER", "AL_DISTANCE_MODEL", "AL_DISTANCE_MODEL_EXT",
        "AL_DISTANCE_SCALE", "AL_DOPPLER_FACTOR", "AL_DOPPLER_VELOCITY", "AL_ENVIRONMENT_IASIG",
        "AL_ENV_ROOM_IASIG", "AL_EXPONENT_DISTANCE", "AL_EXPONENT_DISTANCE_CLAMPED", "AL_EXTENSIONS",
        "AL_EXT_EXPONENT_DISTANCE", "AL_EXT_LINEAR_DISTANCE", "AL_EXT_OFFSET",
        "AL_EXT_SOURCE_NOTIFICATIONS", "AL_EXT_SOURCE_SPATIALIZATION", "AL_EXT_STATIC_BUFFER",
        "AL_EXT_float32", "AL_FALSE", "AL_FORMAT_51CHN16", "AL_FORMAT_51CHN32", "AL_FORMAT_51CHN8",
        "AL_FORMAT_61CHN16", "AL_FORMAT_61CHN32", "AL_FORMAT_61CHN8", "AL_FORMAT_71CHN16",
        "AL_FORMAT_71CHN32", "AL_FORMAT_71CHN8", "AL_FORMAT_IMA_ADPCM_MONO16_EXT",
        "AL_FORMAT_IMA_ADPCM_STEREO16_EXT", "AL_FORMAT_MONO16", "AL_FORMAT_MONO8", "AL_FORMAT_MONO8_EXT",
        "AL_FORMAT_MONO_ALAW_EXT", "AL_FORMAT_MONO_DOUBLE_EXT", "AL_FORMAT_MONO_FLOAT32",
        "AL_FORMAT_MONO_FLOAT32_EXT", "AL_FORMAT_MONO_IMA4", "AL_FORMAT_MONO_MULAW", "AL_FORMAT_QUAD16",
        "AL_FORMAT_QUAD16_LOKI", "AL_FORMAT_QUAD32", "AL_FORMAT_QUAD8", "AL_FORMAT_QUAD8_LOKI",
        "AL_FORMAT_REAR16", "AL_FORMAT_REAR32", "AL_FORMAT_REAR8", "AL_FORMAT_STEREO16",
        "AL_FORMAT_STEREO8", "AL_FORMAT_STEREO_ALAW_EXT", "AL_FORMAT_STEREO_DOUBLE_EXT",
        "AL_FORMAT_STEREO_FLOAT32", "AL_FORMAT_STEREO_IMA4", "AL_FORMAT_STEREO_MULAW",
        "AL_FORMAT_VORBIS_EXT", "AL_FORMAT_WAVE_EXT", "AL_FREQUENCY", "AL_GAIN", "AL_GAIN_LINEAR_LOKI",
        "AL_ILLEGAL", "AL_ILLEGAL_COMMAND", "AL_ILLEGAL_ENUM", "AL_INITIAL", "AL_INVALID",
        "AL_INVALID_ENUM", "AL_INVALID_FORMAT", "AL_INVALID_NAME", "AL_INVALID_OPERATION",
        "AL_INVALID_VALUE", "AL_INVERSE_DISTANCE", "AL_INVERSE_DISTANCE_CLAMPED", "AL_LINEAR_DISTANCE",
        "AL_LINEAR_DISTANCE_CLAMPED", "AL_LOOPING", "AL_LOOP_POINTS_SOFT", "AL_MAX_AUXILIARY_SENDS",
        "AL_MAX_DISTANCE", "AL_MAX_GAIN", "AL_METERS_PER_UNIT", "AL_MIN_GAIN", "AL_NONE", "AL_NO_ERROR",
        "AL_OBSTRUCTION", "AL_OCCLUSION", "AL_ORIENTATION", "AL_OUT_OF_MEMORY", "AL_PAUSED", "AL_PENDING",
        "AL_PITCH", "AL_PLAYING", "AL_PLAYING_EXT", "AL_POSITION", "AL_PRIORITY", "AL_PROCESSED",
        "AL_QUEUE_HAS_LOOPED", "AL_QUEUE_HAS_LOOPED_EXT", "AL_REFERENCE", "AL_REFERENCE_DISTANCE",
        "AL_RENDERER", "AL_REVERB", "AL_ROGER_BEEP", "AL_ROLLOFF", "AL_ROLLOFF_FACTOR", "AL_ROOM",
        "AL_SAMPLE_OFFSET", "AL_SAMPLE_RW_OFFSETS_EXT", "AL_SEC_OFFSET", "AL_SIZE",
        "AL_SOURCE_DISTANCE_MODEL", "AL_SOURCE_NOTIFICATIONS", "AL_SOURCE_RADIUS", "AL_SOURCE_RELATIVE",
        "AL_SOURCE_RENDERING_QUALITY", "AL_SOURCE_SPATIALIZATION", "AL_SOURCE_SPATIALIZATION_ON",
        "AL_SOURCE_STATE", "AL_SOURCE_STATE_CHANGE", "AL_SOURCE_STATE_EXT", "AL_SOURCE_TYPE",
        "AL_SPEED_OF_SOUND", "AL_STATIC", "AL_STEREO_ANGLES", "AL_STOPPED", "AL_STREAMING", "AL_TRUE",
        "AL_UNDETERMINED", "AL_UNUSED", "AL_VELOCITY", "AL_VENDOR", "AL_VERSION",
    };
    const size_t total = sizeof kNames / sizeof kNames[0];
    for (size_t from = 0; from < total; from += 30) {
        std::string got;
        for (size_t i = from; i < std::min(total, from + 30); ++i) {
            const std::string a = ask("_alGetEnumValue", false, 0, kNames[i]);
            const std::string b = ask("_alcGetEnumValue", true, r.dev, kNames[i]);
            const std::string c = ask("_alcGetEnumValue", true, 0, kNames[i]);
            got += std::string(got.empty() ? "" : " ") + kNames[i] + "=" + a;
            if (b != a || c != a) got += "/" + b + "/" + c;
        }
        r.step(k + "alGetEnumValue and alcGetEnumValue, names " + std::to_string(from + 1) + " to " +
                   std::to_string(std::min(total, from + 30)),
               got + " " + r.errors());
    }
    for (const char* n : {"AL_GAIN", "al_gain", "AL_GAIN ", ""}) {
        r.step(k + "alGetEnumValue(\"" + n + "\")", ask("_alGetEnumValue", false, 0, n));
    }
    // And with no context current: the same answers.
    r.call("_alcMakeContextCurrent", {0});
    r.step(k + "with no context: AL_EXT_OFFSET, AL_GAIN, ALC_EXT_CAPTURE, the version",
           ask("_alIsExtensionPresent", false, 0, "AL_EXT_OFFSET") + " " + ask("_alGetEnumValue", false, 0, "AL_GAIN") +
               " " + ask("_alcIsExtensionPresent", true, r.dev, "ALC_EXT_CAPTURE") + " " +
               geti(r.dev, kAlcMajor, 1));
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.quiet();
}

inline void errors(Run& r) {
    const std::string k = "errors/";
    const uint32_t s = r.genSource();
    r.quiet();
    r.call("_alSourcef", {kNoSuchName, kGain, bitsOf(1.0f)});
    r.call("_alSourcef", {s, kUnknownEnum, bitsOf(1.0f)});
    r.step(k + "two raised, the first kept", "");
    r.step(k + "...and then none", "");
    r.call("_alSourcef", {kNoSuchName, kGain, bitsOf(1.0f)});
    const uint32_t ce = r.call("_alcGetError", {r.dev});
    r.step(k + "an AL error is not alcGetError's", "alc first " + hex(ce));
    r.step(k + "alcGetError of no device", "got " + hex(r.call("_alcGetError", {0})));
    r.call("_alcMakeContextCurrent", {0xC0FFEEu});
    r.step(k + "an ALC error is not alGetError's", "");
    // With no context current. What is raised there is nobody's: the bridge
    // drops it as a context becomes current.
    r.call("_alcMakeContextCurrent", {0});
    r.step(k + "no context: current", hex(r.call("_alcGetCurrentContext")));
    r.step(k + "no context: alGetError of nothing", "");
    r.memory_.write<uint32_t>(kNames, 0);
    r.call("_alGenSources", {1, kNames});
    const uint32_t orphan = r.memory_.read<uint32_t>(kNames);
    r.step(k + "no context: alGenSources", "made " + std::to_string(orphan != 0));
    r.call("_alSourcePlay", {s});
    r.step(k + "no context: alSourcePlay", "");
    r.canary();
    r.call("_alGetSourcei", {s, kSourceState, kOut});
    r.step(k + "no context: alGetSourcei", r.out('x'));
    r.call("_alSourcePlay", {s});
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.step(k + "no context: current again", std::to_string(r.call("_alcGetCurrentContext") == r.ctx) +
                                                 " " + r.state(s));
    if (orphan) {
        r.memory_.write<uint32_t>(kArgs, orphan);
        r.call("_alDeleteSources", {1, kArgs});
        r.quiet();
    }
    r.drop(s);
}

inline void manySources(Run& r) {
    const std::string k = "sources/";
    std::vector<uint32_t> made;
    int refused = 0;
    for (int i = 0; i < 256; ++i) {
        r.memory_.write<uint32_t>(kNames, 0);
        r.call("_alGenSources", {1, kNames});
        const uint32_t e = r.call("_alGetError");
        const uint32_t n = r.memory_.read<uint32_t>(kNames);
        if (e || !n) ++refused;
        else made.push_back(n);
    }
    std::set<uint32_t> distinct(made.begin(), made.end());
    r.step(k + "256 made one at a time", std::to_string(made.size()) + " made, " +
                                              std::to_string(refused) + " refused, " +
                                              std::to_string(distinct.size()) + " distinct");
    for (uint32_t n : made) {
        r.memory_.write<uint32_t>(kArgs, n);
        r.call("_alDeleteSources", {1, kArgs});
    }
    r.step(k + "...all deleted", "");
    for (int i = 0; i < 64; ++i) r.memory_.write<uint32_t>(kNames + 4 * i, 0);
    r.call("_alGenSources", {64, kNames});
    const std::string e = r.errors();
    std::set<uint32_t> at_once;
    for (int i = 0; i < 64; ++i) at_once.insert(r.memory_.read<uint32_t>(kNames + 4 * i));
    at_once.erase(0);
    r.step(k + "64 made at once", e + " | " + std::to_string(at_once.size()) + " distinct");
    r.call("_alDeleteSources", {64, kNames});
    r.step(k + "...all deleted", "");
    r.memory_.write<uint32_t>(kNames, 0);
    r.call("_alGenSources", {0, kNames});
    r.step(k + "none made", "");
    r.call("_alGenBuffers", {0, kNames});
    r.step(k + "no buffers made", "");
}

// The framework's limit on the voices a context plays at once -- 64 on macOS,
// mono and stereo alike; on iOS 31 mono and 32 in all, its mixer's buses
// (measured for the engine's mixer of stage 5b) -- which the engine keeps by the
// law in force (al_engine.mm's mayPlay): a play past it answers -1 and leaves
// the source as it was, a paused source holds its voice, and a stopped one
// gives it back.
inline void voices(Run& r) {
    const std::string k = "limit/";
    const uint32_t b = r.buffer("VL", kMono16, 1.0, 22050);
    std::vector<uint32_t> s;
    for (int i = 0; i < 70; ++i) {
        s.push_back(r.genSource());
        r.call("_alSourcei", {s.back(), kBuffer, b});
    }
    r.quiet();
    int first = -1, refused = 0;
    for (int i = 0; i < 70; ++i) {
        r.call("_alSourcePlay", {s[i]});
        if (r.call("_alGetError")) {
            ++refused;
            if (first < 0) first = i;
        }
        r.call("_alcGetError", {r.dev});
    }
    int playing = 0, initial = 0;
    for (uint32_t v : s) {
        const uint32_t st = r.geti(v, kSourceState);
        playing += st == kPlaying;
        initial += st == kInitial;
    }
    r.step(k + "70 mono sources played one at a time",
           "refused from the " + std::to_string(first + 1) + "th, " + std::to_string(refused) + " refused; " +
               std::to_string(playing) + " PLAYING, " + std::to_string(initial) + " INITIAL");
    r.call("_alSourcePause", {s[0]});
    r.call("_alSourcePlay", {s[69]});
    r.step(k + "...one paused, one not heard played", "e=" + hex(r.call("_alGetError")) + " " + stateName(r.geti(s[69], kSourceState)));
    // The framework gives a stopped source's voice back as its mixer takes the
    // stop up: asked well clear of that, as the harness asks every such thing.
    r.call("_alSourceStop", {s[1]});
    sleepMs(50);
    r.call("_alSourcePlay", {s[69]});
    r.step(k + "...one stopped, and 50 ms later the one not heard played again", "e=" + hex(r.call("_alGetError")) + " " + stateName(r.geti(s[69], kSourceState)));
    for (uint32_t v : s) r.drop(v);
    r.dropBuffer(b);
}

inline void alc(Run& r) {
    const std::string k = "alc/";
    // A second device while this one is open: macOS's framework opens
    // another, iOS's answers none and leaves no error (Rules::one_device in
    // al_engine.mm). Only whether there is one is printed: the engine, which
    // has one device, answers macOS's question with the one it has, which is
    // not closed here.
    const uint32_t dev2 = r.call("_alcOpenDevice", {0});
    r.step(k + "a second device while one is open", "a device " + std::to_string(dev2 != 0));
    if (dev2 && dev2 != r.dev) r.call("_alcCloseDevice", {dev2});
    r.quiet();
    const uint32_t ctx2 = r.call("_alcCreateContext", {r.dev, 0});
    r.step(k + "a second context on the device", std::to_string(ctx2 != 0) + " " +
                                                     std::to_string(ctx2 != r.ctx));
    const uint32_t made = ctx2 ? r.call("_alcMakeContextCurrent", {ctx2}) & 0xFF : 0;
    const uint32_t src = r.genSource();
    r.step(k + "...made current, a source made in it", std::to_string(made) + " " + std::to_string(src != 0));
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.step(k + "...back in the first, that source asked", std::to_string(r.call("_alIsSource", {src}) & 0xFF));
    // A source is a name in the context that made it and in no other.
    r.call("_alSourcePlay", {src});
    r.step(k + "...played from the first", "");
    r.call("_alSourcei", {src, kBuffer, r.S});
    r.step(k + "...given a buffer from the first", "");
    r.step(k + "...its state asked from the first", stateName(r.geti(src, kSourceState)));
    memory_write_name(r, src);
    r.call("_alDeleteSources", {1, kArgs});
    r.step(k + "...deleted from the first", "");
    const uint32_t mine = r.genSource();
    r.call("_alcMakeContextCurrent", {ctx2});
    r.step(k + "in the second, a source of the first asked", std::to_string(r.call("_alIsSource", {mine}) & 0xFF));
    r.step(k + "in the second, its own still a source", std::to_string(r.call("_alIsSource", {src}) & 0xFF));
    memory_write_name(r, mine);
    r.call("_alDeleteSources", {1, kArgs});
    r.step(k + "in the second, a source of the first deleted", "");
    // A buffer is the device's: one a source of the second holds is in use
    // from the first too, and free once the second is gone.
    const uint32_t held = r.buffer("HELD", kMono16, 0.1, 22050);
    r.call("_alSourcei", {src, kBuffer, held});
    r.call("_alSourcePlay", {src});
    r.call("_alcMakeContextCurrent", {r.ctx});
    memory_write_name(r, held);
    r.call("_alDeleteBuffers", {1, kArgs});
    r.step(k + "a buffer a source of the second holds, deleted from the first",
           "is " + std::to_string(r.call("_alIsBuffer", {held}) & 0xFF));
    // The listener and the global state are each context's own.
    r.call("_alcMakeContextCurrent", {ctx2});
    r.call("_alListenerf", {kGain, bitsOf(0.25f)});
    r.call("_alListener3f", {kPosition, bitsOf(9.0f), 0, 0});
    r.call("_alDistanceModel", {kLinearDistance});
    r.call("_alDopplerFactor", {bitsOf(2.0f)});
    r.call("_alcMakeContextCurrent", {r.ctx});
    {
        r.canary();
        r.call("_alGetListenerf", {kGain, kOut});
        std::string got = "gain " + r.out('f');
        r.canary();
        r.call("_alGetListener3f", {kPosition, kOut, kOut + 4, kOut + 8});
        got += ", position " + r.out('f');
        got += ", distance model " + hex(r.call("_alGetInteger", {kDistanceModel}));
        char b[32];
        snprintf(b, sizeof b, "%g", floatOf(r.call("_alGetFloat", {kDopplerFactor})));
        got += std::string(", doppler factor ") + b;
        r.step(k + "the second's listener and globals, read in the first", got);
    }
    r.call("_alcMakeContextCurrent", {ctx2});
    {
        r.canary();
        r.call("_alGetListenerf", {kGain, kOut});
        std::string got = "gain " + r.out('f');
        got += ", distance model " + hex(r.call("_alGetInteger", {kDistanceModel}));
        r.step(k + "...and in the second", got);
    }
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    // Only the current context is heard: a source of the second stands still
    // while the first is current, or none is, and goes on when the second is
    // current again.
    {
        using Clock = std::chrono::steady_clock;
        auto ms = [](Clock::time_point since) {
            return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - since).count() / 1000.0;
        };
        const uint32_t played = r.genSource();
        r.call("_alSourcei", {played, kBuffer, r.L});
        r.call("_alSourcePlay", {played});
        sleepMs(150);
        float was = secOf(r, played);
        r.call("_alcMakeContextCurrent", {r.ctx});
        sleepMs(300);
        r.call("_alcMakeContextCurrent", {ctx2});
        Clock::time_point back = Clock::now();
        sleepMs(50);
        r.step(k + "a source of the second, the first current for 0.3 s", clockOf3(r, played, was * 1000.0 + ms(back)) +
                                                                            ", " + stateName(r.geti(played, kSourceState)));
        was = secOf(r, played);
        r.call("_alcMakeContextCurrent", {0});
        sleepMs(300);
        r.call("_alcMakeContextCurrent", {ctx2});
        back = Clock::now();
        sleepMs(50);
        r.step(k + "...no context current for 0.3 s", clockOf3(r, played, was * 1000.0 + ms(back)) + ", " +
                                                         stateName(r.geti(played, kSourceState)));
        r.drop(played);
    }
    r.call("_alcMakeContextCurrent", {r.ctx});
    // A source playing in the current context plays on, without a gap,
    // across the destroy of another context that was never current.
    {
        using Clock = std::chrono::steady_clock;
        auto ms = [](Clock::time_point since) {
            return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - since).count() / 1000.0;
        };
        const uint32_t other = r.call("_alcCreateContext", {r.dev, 0});
        const uint32_t on = r.genSource();
        r.call("_alSourcei", {on, kBuffer, r.L});
        r.call("_alSourcePlay", {on});
        sleepMs(100);
        // The offset moves only in whole periods of the mixer, so each of the
        // two readings is up to a period behind the moment it is read, and a
        // render late by a few milliseconds puts one a second period behind:
        // the margin is two of the periods this backend's offset was seen to
        // move by (10.7 ms on a Mac; on a phone, 21.3), and a few ms more. A gap
        // in what is played -- the context made current around the destroy --
        // is at least a period of silence on top of that.
        double period = 25.0;
        {
            const Clock::time_point since = Clock::now();
            float last = secOf(r, on);
            for (int seen = 0; seen < 3 && ms(since) < 300;) {
                sleepMs(1);
                const float now = secOf(r, on);
                if (now == last) continue;
                if (now > last && seen > 0) period = std::min(period, (now - last) * 1000.0);
                last = now;
                ++seen;
            }
        }
        const Clock::time_point t0 = Clock::now();
        const float p0 = secOf(r, on);
        r.call("_alcDestroyContext", {other});
        sleepMs(150);
        const double gone = ms(t0);
        const float p1 = secOf(r, on);
        const double d = (p1 - p0) * 1000.0 - gone;
        r.step(k + "a source of the current context across the destroy of another",
               std::string(std::fabs(d) <= 2 * period + 4.0 ? "went on with the clock"
                           : d < 0                          ? "fell behind the clock"
                                                            : "ran ahead of the clock") +
                   ", " + stateName(r.geti(on, kSourceState)));
        r.drop(on);
    }
    // Whose an error is: raised in one context, asked in the other, and then
    // in the first again.
    r.call("_alSourcef", {kNoSuchName, kGain, bitsOf(1.0f)});
    r.call("_alcMakeContextCurrent", {ctx2});
    r.step(k + "an error raised in the first, asked in the second", "");
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.step(k + "...and in the first", "");
    if (ctx2) r.call("_alcDestroyContext", {ctx2});
    r.step(k + "...destroyed, its source playing", "");
    memory_write_name(r, held);
    r.call("_alDeleteBuffers", {1, kArgs});
    r.step(k + "the buffer its source held, deleted", "is " + std::to_string(r.call("_alIsBuffer", {held}) & 0xFF));
    memory_write_name(r, mine);
    r.call("_alDeleteSources", {1, kArgs});
    r.quiet();
}

// ---- alcSuspendContext and alcProcessContext
//
// The specification has a suspended context's updates held back and applied
// at once by process. Asked here what the framework does through the bridge:
// a source playing across a suspend of its context, a seek and a change of
// looping made while suspended, a sound and a stream played while suspended,
// a context suspended twice and processed once, a context suspended while it
// is not current and then made current, the era's interruption pattern --
// no context current and the context suspended, then current again and
// processed -- with nothing interrupted, and the bridge's answer to a word
// that is no context. On macOS 26.7 the framework does none of what the
// specification says: every one of these plays on as if the calls were not
// made.
inline void suspension(Run& r) {
    const std::string k = "suspend/";
    using Clock = std::chrono::steady_clock;
    auto ms = [](Clock::time_point since) {
        return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - since).count() / 1000.0;
    };
    auto bucket = [](double at, double from, double to) {
        return at < 0 ? std::string("never") : at < from ? "early" : at <= to ? "on time" : "late";
    };
    auto untilStopped = [&](uint32_t s, Clock::time_point since, double limit_ms) {
        while (ms(since) < limit_ms) {
            if (r.geti(s, kSourceState) != kPlaying) return ms(since);
            usleep(2000);
        }
        return -1.0;
    };
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(200);
        r.call("_alcSuspendContext", {r.ctx});
        r.step(k + "a source playing, its context suspended", stateName(r.geti(s, kSourceState)));
        sleepMs(300);
        r.step(k + "...0.3 s later", clockOf3(r, s, ms(t0)) + ", " + stateName(r.geti(s, kSourceState)));
        r.call("_alSourcef", {s, kSecOffset, bitsOf(1.0f)});
        const Clock::time_point t1 = Clock::now();
        sleepMs(100);
        r.step(k + "...set 1.0 while suspended, 0.1 s later", clockOf3(r, s, 1000.0 + ms(t1)));
        r.call("_alcProcessContext", {r.ctx});
        r.step(k + "...processed", clockOf3(r, s, 1000.0 + ms(t1)) + ", " + stateName(r.geti(s, kSourceState)));
        r.drop(s);
    }
    {
        r.call("_alcSuspendContext", {r.ctx});
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        const double ended = untilStopped(s, t0, 1200);
        r.step(k + "a 0.5 s sound played while suspended ends at 0.4 to 0.65 s",
               bucket(ended, 400, 650) + " " + r.state(s));
        r.drop(s);
        const uint32_t t = r.genSource();
        r.queue(t, {r.H, r.H});
        const Clock::time_point t1 = Clock::now();
        r.call("_alSourcePlay", {t});
        double first = -1, drained = -1;
        while (ms(t1) < 1200) {
            if (first < 0 && r.geti(t, kProcessed) >= 1) first = ms(t1);
            if (r.geti(t, kSourceState) != kPlaying) {
                drained = ms(t1);
                break;
            }
            usleep(2000);
        }
        r.step(k + "two 0.25 s buffers played while suspended: the first processed at 0.15 to 0.4 s",
               bucket(first, 150, 400));
        r.step(k + "...the stream ends at 0.4 to 0.65 s", bucket(drained, 400, 650) + " " + r.state(t));
        r.drop(t);
        r.call("_alcProcessContext", {r.ctx});
        r.quiet();
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.M});
        r.call("_alSourcei", {s, kLooping, 1});
        r.call("_alSourcePlay", {s});
        sleepMs(100);
        r.call("_alcSuspendContext", {r.ctx});
        r.call("_alSourcei", {s, kLooping, 0});
        const Clock::time_point t0 = Clock::now();
        const double ended = untilStopped(s, t0, 1500);
        r.step(k + "a 0.5 s loop, its looping turned off 0.1 s in while suspended, ends at 0.25 to 0.6 s",
               bucket(ended, 250, 600) + " " + r.state(s));
        r.call("_alcProcessContext", {r.ctx});
        r.drop(s);
    }
    {
        r.call("_alcSuspendContext", {r.ctx});
        r.call("_alcSuspendContext", {r.ctx});
        r.call("_alcProcessContext", {r.ctx});
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(200);
        r.step(k + "suspended twice and processed once: a source played after it",
               clockOf3(r, s, ms(t0)) + ", " + stateName(r.geti(s, kSourceState)));
        r.drop(s);
    }
    {
        const uint32_t other = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcSuspendContext", {other});
        r.step(k + "a context not current, suspended", "");
        r.call("_alcMakeContextCurrent", {other});
        r.call("_alListenerf", {kGain, bitsOf(0.0f)});
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        const Clock::time_point t0 = Clock::now();
        r.call("_alSourcePlay", {s});
        sleepMs(200);
        r.step(k + "...made current, a source played in it",
               clockOf3(r, s, ms(t0)) + ", " + stateName(r.geti(s, kSourceState)));
        r.drop(s);
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alcDestroyContext", {other});
        r.quiet();
    }
    {
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, r.L});
        r.call("_alSourcePlay", {s});
        sleepMs(150);
        const float was = secOf(r, s);
        r.call("_alcMakeContextCurrent", {0});
        r.call("_alcSuspendContext", {r.ctx});
        sleepMs(300);
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alcProcessContext", {r.ctx});
        const Clock::time_point back = Clock::now();
        sleepMs(50);
        r.step(k + "no context current and the context suspended for 0.3 s, then current and processed",
               clockOf3(r, s, was * 1000.0 + ms(back)) + ", " + stateName(r.geti(s, kSourceState)));
        r.drop(s);
    }
    r.call("_alcSuspendContext", {0});
    r.step(k + "alcSuspendContext(NULL)", "");
    r.call("_alcProcessContext", {0});
    r.step(k + "alcProcessContext(NULL)", "");
    r.call("_alcSuspendContext", {0xC0FFEEu});
    r.step(k + "alcSuspendContext of a word that is no context", "");
    r.call("_alcProcessContext", {0xC0FFEEu});
    r.step(k + "alcProcessContext of a word that is no context", "");
}

// A device closed with everything still on it -- buffers, a context, no
// context current -- and closed again: the framework closes it both times.
// The buffer calls with no context current, and with no device open: the
// framework's buffers are the process's (measured), made, filled, asked about
// and deleted with neither, and still there once the device is closed.
inline void buffersAlone(Run& r, const std::string& k) {
    auto props = [&](uint32_t b) {
        std::string got;
        for (uint32_t p : {kFrequency, kBits, kChannels, kSize}) {
            r.canary();
            r.call("_alGetBufferi", {b, p, kOut});
            got += (got.empty() ? "" : "; ") + r.out('i');
        }
        r.canary();
        r.call("_alGetBufferf", {b, kFrequency, kOut});
        return got + " | f " + r.out('f');
    };
    const uint32_t made = r.genBuffer("W");
    r.step(k + "alGenBuffers", std::string(made ? "a name" : "none"));
    r.step(k + "alIsBuffer of it, of the null buffer, of a name that is none",
           std::to_string(r.call("_alIsBuffer", {made})) + " " + std::to_string(r.call("_alIsBuffer", {0})) + " " +
               std::to_string(r.call("_alIsBuffer", {kNoSuchName})));
    r.call("_alBufferData", {made, kMono16, kPcm, 2000, 8000});
    const std::string filled = r.errors();
    r.step(k + "alBufferData, MONO16 2000 bytes at 8000", filled + " | " + props(made));
    r.step(k + "a name that is none, asked", props(kNoSuchName));
    r.call("_alBufferi", {made, kFrequency, 8000});
    r.step(k + "alBufferi(AL_FREQUENCY)", "");
    r.call("_alBufferData", {0, kMono16, kPcm, 882, 44100});
    const std::string null = r.errors();
    r.step(k + "alBufferData on the null buffer, MONO16 882 bytes at 44100", null + " | " + props(0));
    r.memory_.write<uint32_t>(kArgs, made);
    r.call("_alDeleteBuffers", {1, kArgs});
    const std::string gone = r.errors();
    r.step(k + "alDeleteBuffers", gone + " | is it one " + std::to_string(r.call("_alIsBuffer", {made})));
    r.quiet();
    r.memory_.write<uint32_t>(kArgs, kNoSuchName);
    r.call("_alDeleteBuffers", {1, kArgs});
    r.step(k + "alDeleteBuffers of a name that is none, the error read clean", "");
}

inline void closing(Run& r) {
    const std::string k = "close/";
    r.call("_alcMakeContextCurrent", {0});
    r.quiet();
    r.step(k + "a device holding buffers and a context", hex(r.call("_alcCloseDevice", {r.dev})));
    r.step(k + "...closed again", hex(r.call("_alcCloseDevice", {r.dev})));
    std::string kept;
    for (uint32_t p : {kFrequency, kSize}) {
        r.canary();
        r.call("_alGetBufferi", {r.S, p, kOut});
        kept += r.out('i') + "; ";
    }
    r.step(k + "...a buffer it held, still one, read", std::to_string(r.call("_alIsBuffer", {r.S})) + " " + kept);
    buffersAlone(r, "close/with no device open: ");
}

// ---- Apple's extensions: ALC_EXT_ASA, AL_EXT_SOURCE_NOTIFICATIONS, and the
// source properties there are
//
// The extension lists name these, and a guest finds their calls with
// alcGetProcAddress, whose trap comes back to the bridge under the call's
// name; before the bridge answered them, such a call stopped the guest's
// thread. Through the bridge, on both backends: what ASA reads before it is
// set, sets in and out of range, sizes short and long, a switch that must be
// on first, the names that are none, no context, a second context; and every
// answer to a notification's registration. No notification is delivered on
// either backend (docs/audio.md).
//
// In a context of its own, so that what ASA sets goes with it. The framework
// takes a room type of anything at all and does not survive a negative one:
// -1 leaves its IO thread spinning in the reverb's rendering and the next
// alcMakeContextCurrent waiting for it for ever, -2 kills the process. The
// bridge refuses those before either backend is asked, and the steps below
// that set them are safe only because of that.
inline void apple(Run& r) {
    const std::string k = "apple/";
    const uint32_t own = r.call("_alcCreateContext", {r.dev, 0});
    r.call("_alcMakeContextCurrent", {own});
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    constexpr uint32_t kRoom = kArgs + 0x80;  // the size word a read is handed
    constexpr uint32_t kData = kArgs + 0x90;  // the data a set is handed
    auto get = [&](bool source, uint32_t prop, uint32_t sid, uint32_t room = 16) {
        r.canary(kOut, 4);
        r.memory_.write<uint32_t>(kRoom, room);
        const uint32_t e = source ? r.call("_alcASAGetSource", {prop, sid, kOut, kRoom})
                                  : r.call("_alcASAGetListener", {prop, kOut, kRoom});
        char b[96];
        snprintf(b, sizeof b, "%#x, size %u, %s", e, r.memory_.read<uint32_t>(kRoom), r.out('x').c_str());
        return std::string(b);
    };
    auto set = [&](bool source, uint32_t prop, uint32_t sid, uint32_t word, uint32_t size = 4) {
        r.memory_.write<uint32_t>(kData, word);
        r.memory_.write<uint32_t>(kData + 4, 0);
        const uint32_t e = source ? r.call("_alcASASetSource", {prop, sid, kData, size})
                                  : r.call("_alcASASetListener", {prop, kData, size});
        return hex(e);
    };
    struct P {
        const char* name;
        uint32_t id;
    };
    const P listener[] = {{"ALC_ASA_REVERB_ON", 0x72766f6e}, {"ALC_ASA_REVERB_GLOBAL_LEVEL", 0x7276676c},
                          {"ALC_ASA_REVERB_ROOM_TYPE", 0x72767274}, {"ALC_ASA_REVERB_PRESET", 0x72767073},
                          {"ALC_ASA_REVERB_EQ_GAIN", 0x72766567}, {"ALC_ASA_REVERB_EQ_BANDWITH", 0x72766562},
                          {"ALC_ASA_REVERB_EQ_FREQ", 0x72766566}, {"ALC_ASA_REVERB_QUALITY", 0x72767174}};
    const P sources[] = {{"ALC_ASA_REVERB_SEND_LEVEL", 0x7276736c}, {"ALC_ASA_OCCLUSION", 0x6f63636c},
                         {"ALC_ASA_OBSTRUCTION", 0x6f627374}, {"ALC_ASA_ROGER_BEEP_ENABLE", 0x7262656e},
                         {"ALC_ASA_ROGER_BEEP_ON", 0x72626f6e}, {"ALC_ASA_ROGER_BEEP_GAIN", 0x7262676e},
                         {"ALC_ASA_ROGER_BEEP_SENSITIVITY", 0x7262736e}, {"ALC_ASA_ROGER_BEEP_TYPE", 0x72627470},
                         {"ALC_ASA_ROGER_BEEP_PRESET", 0x72627073}, {"ALC_ASA_DISTORTION_ENABLE", 0x6473656e},
                         {"ALC_ASA_DISTORTION_ON", 0x64736f6e}, {"ALC_ASA_DISTORTION_MIX", 0x64736d78},
                         {"ALC_ASA_DISTORTION_TYPE", 0x64737470}, {"ALC_ASA_DISTORTION_PRESET", 0x64737073}};
    const uint32_t s = r.genSource();
    r.quiet();
    for (const P& p : listener)
        r.step(k + "ASA listener " + p.name + " before it is set", get(false, p.id, 0) + " | of a source " + get(true, p.id, s));
    for (const P& p : sources)
        r.step(k + "ASA source " + p.name + " before it is set", get(true, p.id, s) + " | of the listener " + get(false, p.id, 0));
    r.step(k + "ASA an unknown property", get(false, kUnknownEnum, 0) + " | " + get(true, kUnknownEnum, s) + " | set " +
                                              set(false, kUnknownEnum, 0, 1) + " " + set(true, kUnknownEnum, s, 1));
    struct S {
        const char* what;
        bool source;
        uint32_t id, word, size;
    };
    const S sets[] = {
        {"REVERB_ON 1 (and read: the room type)", false, 0x72766f6e, 1, 4},
        {"REVERB_GLOBAL_LEVEL -10", false, 0x7276676c, bitsOf(-10.0f), 4},
        {"REVERB_GLOBAL_LEVEL 6", false, 0x7276676c, bitsOf(6.0f), 4},
        {"REVERB_ROOM_TYPE 3", false, 0x72767274, 3, 4},
        {"REVERB_ON read after REVERB_ROOM_TYPE 3", false, 0x72766f6e, 0, 0},
        {"REVERB_ROOM_TYPE 12", false, 0x72767274, 12, 4},
        {"REVERB_QUALITY 0x40", false, 0x72767174, 0x40, 4},
        {"REVERB_EQ_GAIN 18", false, 0x72766567, bitsOf(18.0f), 4},
        {"REVERB_EQ_GAIN -18", false, 0x72766567, bitsOf(-18.0f), 4},
        {"REVERB_EQ_GAIN 19.9", false, 0x72766567, bitsOf(19.9f), 4},
        {"REVERB_EQ_BANDWITH 0.5", false, 0x72766562, bitsOf(0.5f), 4},
        {"REVERB_EQ_BANDWITH 0.3", false, 0x72766562, bitsOf(0.3f), 4},
        {"REVERB_EQ_BANDWITH 4", false, 0x72766562, bitsOf(4.0f), 4},
        {"REVERB_EQ_BANDWITH 4.1", false, 0x72766562, bitsOf(4.1f), 4},
        {"REVERB_EQ_FREQ 10", false, 0x72766566, bitsOf(10.0f), 4},
        {"REVERB_EQ_FREQ 9.9", false, 0x72766566, bitsOf(9.9f), 4},
        {"REVERB_EQ_FREQ 20000", false, 0x72766566, bitsOf(20000.0f), 4},
        {"REVERB_EQ_FREQ 20001", false, 0x72766566, bitsOf(20001.0f), 4},
        {"REVERB_QUALITY, two bytes", false, 0x72767174, 1, 2},
        {"REVERB_QUALITY, eight bytes", false, 0x72767174, 0x60, 8},
        {"REVERB_SEND_LEVEL 0.5", true, 0x7276736c, bitsOf(0.5f), 4},
        {"REVERB_SEND_LEVEL 2", true, 0x7276736c, bitsOf(2.0f), 4},
        {"OCCLUSION -100", true, 0x6f63636c, bitsOf(-100.0f), 4},
        {"OCCLUSION -100.5", true, 0x6f63636c, bitsOf(-100.5f), 4},
        {"OCCLUSION 0.5", true, 0x6f63636c, bitsOf(0.5f), 4},
        {"OBSTRUCTION -20", true, 0x6f627374, bitsOf(-20.0f), 4},
        {"OBSTRUCTION -101", true, 0x6f627374, bitsOf(-101.0f), 4},
        {"ROGER_BEEP_GAIN -3, the beep off", true, 0x7262676e, bitsOf(-3.0f), 4},
        {"ROGER_BEEP_GAIN 100, the beep off", true, 0x7262676e, bitsOf(100.0f), 4},
        {"ROGER_BEEP_SENSITIVITY 1, the beep off", true, 0x7262736e, 1, 4},
        {"ROGER_BEEP_ENABLE 1 (and the gain then)", true, 0x7262656e, 1, 4},
        {"ROGER_BEEP_GAIN, read once the beep is on", true, 0x7262676e, 0, 0},
        {"ROGER_BEEP_GAIN 20", true, 0x7262676e, bitsOf(20.0f), 4},
        {"ROGER_BEEP_GAIN 20.01", true, 0x7262676e, bitsOf(20.01f), 4},
        {"ROGER_BEEP_GAIN -100", true, 0x7262676e, bitsOf(-100.0f), 4},
        {"ROGER_BEEP_SENSITIVITY 2", true, 0x7262736e, 2, 4},
        {"ROGER_BEEP_SENSITIVITY 3", true, 0x7262736e, 3, 4},
        {"ROGER_BEEP_TYPE 3", true, 0x72627470, 3, 4},
        {"ROGER_BEEP_TYPE 4", true, 0x72627470, 4, 4},
        {"ROGER_BEEP_TYPE, two bytes", true, 0x72627470, 1, 2},
        {"ROGER_BEEP_ON 0", true, 0x72626f6e, 0, 4},
        {"ROGER_BEEP_ENABLE 0x01020304, one byte of it", true, 0x7262656e, 0x01020304, 4},
        {"ROGER_BEEP_ENABLE 0, one byte", true, 0x7262656e, 0, 1},
        {"DISTORTION_MIX 50, the distortion off", true, 0x64736d78, bitsOf(50.0f), 4},
        {"DISTORTION_TYPE 3, the distortion off", true, 0x64737470, 3, 4},
        {"DISTORTION_ENABLE 1", true, 0x6473656e, 1, 4},
        {"DISTORTION_MIX 50", true, 0x64736d78, bitsOf(50.0f), 4},
        {"DISTORTION_MIX -1", true, 0x64736d78, bitsOf(-1.0f), 4},
        {"DISTORTION_TYPE 21", true, 0x64737470, 21, 4},
        {"DISTORTION_ON 0", true, 0x64736f6e, 0, 4},
        {"REVERB_PRESET", false, 0x72767073, 1, 4},
        {"ROGER_BEEP_PRESET", true, 0x72627073, 1, 4},
        {"DISTORTION_PRESET", true, 0x64737073, 1, 4},
    };
    for (const S& x : sets) {
        // A size of 0 is a read alone.
        const std::string e = x.size ? set(x.source, x.id, s, x.word, x.size) : std::string("-");
        r.step(k + "ASA set " + x.what, "set " + e + " | read " + get(x.source, x.id, s));
    }
    // Every property set with two bytes and with none, both switches on and
    // each word what the property reads at first.
    {
        set(true, 0x7262656e, s, 1);
        set(true, 0x6473656e, s, 1);
        r.quiet();
        struct D {
            const P& p;
            bool source;
            uint32_t word;
        };
        const uint32_t initial[] = {0, 0, 0, 0, 0, bitsOf(3.0f), bitsOf(800.0f), 0x20};
        for (size_t i = 0; i < sizeof listener / sizeof listener[0]; ++i)
            r.step(k + "ASA set " + listener[i].name + " with two bytes, and none",
                   set(false, listener[i].id, 0, initial[i], 2) + " " + set(false, listener[i].id, 0, initial[i], 0));
        const uint32_t first[] = {0, 0, 0, 1, 1, bitsOf(-3.0f), 0, 0, 0, 1, 1, 0, 0, 0};
        for (size_t i = 0; i < sizeof sources / sizeof sources[0]; ++i)
            r.step(k + "ASA set " + sources[i].name + " with two bytes, and none",
                   set(true, sources[i].id, s, first[i], 2) + " " + set(true, sources[i].id, s, first[i], 0));
    }
    // A room type that names no room, which the framework takes and does not
    // survive -- -1 hangs it and -2 kills it -- refused before it is asked, on
    // both backends (asaValueHangs in al_bridge.mm); past the named ones too.
    // Safe to ask here only because they are refused. And the values that
    // were thought to hang it and do not: a level of 1000 dB, distortion types
    // of -1 and 22; a level that is no number is the framework's own -66743.
    for (const S& x : {S{"REVERB_ROOM_TYPE -1", false, 0x72767274, 0xFFFFFFFFu, 4},
                       S{"REVERB_ROOM_TYPE -2", false, 0x72767274, 0xFFFFFFFEu, 4},
                       S{"REVERB_ROOM_TYPE 13", false, 0x72767274, 13, 4}})
        r.step(k + "ASA set " + x.what + ", which names no room",
               "set " + set(x.source, x.id, s, x.word, x.size) + " | read " + get(x.source, x.id, s));
    for (const S& x : {S{"REVERB_GLOBAL_LEVEL 1000", false, 0x7276676c, bitsOf(1000.0f), 4},
                       S{"REVERB_GLOBAL_LEVEL NaN", false, 0x7276676c, bitsOf(NAN), 4},
                       S{"REVERB_GLOBAL_LEVEL infinity", false, 0x7276676c, bitsOf(INFINITY), 4},
                       S{"DISTORTION_TYPE -1", true, 0x64737470, 0xFFFFFFFFu, 4},
                       S{"DISTORTION_TYPE 22", true, 0x64737470, 22, 4}})
        r.step(k + "ASA set " + x.what + ", which the framework survives",
               "set " + set(x.source, x.id, s, x.word, x.size) + " | read " + get(x.source, x.id, s));
    // Data or a size word with under a word of its region left, or in memory
    // the guest may not write: refused before either backend is asked, since
    // the framework writes a word whatever room it is told of.
    {
        const uint32_t end = kBase + kSpan;
        r.memory_.write<uint32_t>(kRoom, 16);
        const uint32_t a = r.call("_alcASAGetListener", {0x7276676c, end - 2, kRoom});
        r.memory_.write<uint16_t>(end - 2, 0);
        const uint32_t b = r.call("_alcASAGetListener", {0x7276676c, kOut, end - 2});
        const uint32_t c = r.call("_alcASASetListener", {0x7276676c, end - 2, 4});
        uint32_t ro = 0;
        for (uint32_t at = 0x1000; at < kBase && !ro; at += 0x1000)
            if (r.memory_.isMapped(at) && !r.memory_.isWritable(at)) ro = at;
        const uint32_t d = ro ? r.call("_alcASAGetListener", {0x7276676c, ro, kRoom}) : 0;
        const uint32_t e = ro ? r.call("_alcASAGetSource", {0x7276736c, s, kOut, ro}) : 0;
        r.step(k + "ASA data or size at the end of its region, or read-only",
               "data with two bytes left " + hex(a) + ", size with two " + hex(b) + ", a set's data with two " + hex(c) +
                   (ro ? ", data read-only " + hex(d) + ", size read-only " + hex(e) : ", no read-only page"));
    }
    r.step(k + "ASA a read with room for two bytes", get(false, 0x7276676c, 0, 2) + " | for one " + get(true, 0x7262676e, s, 1) +
                                                         " | for none " + get(false, 0x7276676c, 0, 0));
    r.step(k + "ASA no data, no size", hex(r.call("_alcASASetListener", {0x7276676c, 0, 4})) + " " +
                                           hex(r.call("_alcASASetSource", {0x7276736c, s, 0, 4})) + " " +
                                           hex(r.call("_alcASAGetListener", {0x7276676c, kOut, 0})) + " " +
                                           hex(r.call("_alcASAGetSource", {0x7276736c, s, 0, kRoom})));
    r.step(k + "ASA a name that is no source", get(true, 0x7276736c, kNoSuchName) + " | set " +
                                                   set(true, 0x7276736c, kNoSuchName, bitsOf(0.5f)));
    r.call("_alcMakeContextCurrent", {0});
    r.step(k + "ASA with no context", get(false, 0x7276676c, 0) + " | " + get(true, 0x7276736c, s));
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.quiet();
    r.step(k + "ASA another context's listener", get(false, 0x7276676c, 0) + " | " + get(false, 0x72767274, 0));
    r.call("_alcMakeContextCurrent", {own});
    r.quiet();
    // Notifications: a procedure of the guest's, which is never called, and
    // its data. Each answer is the call's own value; alGetError is read after
    // it too.
    constexpr uint32_t kProc = kBase + 0x2000, kProc2 = kBase + 0x2040;
    auto add = [&](uint32_t sid, uint32_t id, uint32_t proc, uint32_t user) {
        return hex(r.call("_alSourceAddNotification", {sid, id, proc, user}));
    };
    auto remove = [&](uint32_t sid, uint32_t id, uint32_t proc, uint32_t user) {
        r.call("_alSourceRemoveNotification", {sid, id, proc, user});
    };
    r.step(k + "notification: AL_SOURCE_STATE", add(s, kSourceState, kProc, 1));
    r.step(k + "notification: the same again", add(s, kSourceState, kProc, 1));
    r.step(k + "notification: other data", add(s, kSourceState, kProc, 2));
    r.step(k + "notification: another procedure", add(s, kSourceState, kProc2, 1));
    r.step(k + "notification: AL_BUFFERS_PROCESSED", add(s, kProcessed, kProc, 1));
    r.step(k + "notification: an event that is no event", add(s, 0x9999, kProc, 1));
    r.step(k + "notification: no procedure", add(s, kSourceState, 0, 1));
    r.step(k + "notification: a name that is no source", add(kNoSuchName, kSourceState, kProc, 1));
    r.step(k + "notification: ...and again", add(kNoSuchName, kSourceState, kProc, 1));
    remove(s, kSourceState, kProc, 1);
    r.step(k + "notification: removed", "");
    r.step(k + "notification: ...and added again", add(s, kSourceState, kProc, 1));
    remove(s, kSourceState, kProc, 77);
    remove(kNoSuchName, kSourceState, kProc, 1);
    r.step(k + "notification: removing what is not there", "");
    r.call("_alcMakeContextCurrent", {0});
    r.step(k + "notification: with no context", add(s, kSourceState, kProc, 3));
    r.call("_alcMakeContextCurrent", {own});
    r.quiet();
    {
        const uint32_t t = r.genSource();
        r.step(k + "notification: on a source of its own", add(t, kSourceState, kProc, 1));
        memory_write_name(r, t);
        r.call("_alDeleteSources", {1, kArgs});
        r.quiet();
        r.step(k + "notification: ...the same, once the source is deleted", add(t, kSourceState, kProc, 1));
    }
    {
        const uint32_t at = kArgs + 0x200;
        for (const char* n : {"alSourceAddNotification", "alcASASetListener", "alcASAGetSource"}) {
            memset(r.memory_.host(at), 0, 64);
            memcpy(r.memory_.host(at), n, strlen(n));
            const uint32_t trap = r.call("_alcGetProcAddress", {r.dev, at});
            r.step(k + "alcGetProcAddress(" + n + ")", trap ? "an address" : "none");
        }
    }
    r.drop(s);
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.call("_alcDestroyContext", {own});
    r.quiet();
    // Every property the source calls take, of every number up to 0x3000 and
    // in the ranges Apple's own enums are in: AL_EXT_SOURCE_SPATIALIZATION
    // names one, and it is not among them -- nor among the 4-character codes
    // of lowercase letters or anything up to 0x40000, which were searched
    // once, on the framework, and are too many to search at every run.
    {
        const uint32_t t = r.genSource();
        r.quiet();
        std::string got;
        auto sweep = [&](uint32_t from, uint32_t to) {
            for (uint32_t p = from; p < to; ++p) {
                r.memory_.write<uint32_t>(kOut, kCanary);
                r.call("_alGetSourcei", {t, p, kOut});
                const uint32_t ge = r.call("_alGetError");
                r.call("_alGetSourcef", {t, p, kOut + 4});
                const uint32_t gfe = r.call("_alGetError");
                r.call("_alSourcei", {t, p, 0});
                const uint32_t se = r.call("_alGetError");
                r.call("_alSourcef", {t, p, 0});
                const uint32_t sfe = r.call("_alGetError");
                if (ge != 0xA002 || gfe != 0xA002 || se != 0xA002 || sfe != 0xA004) {
                    char b[80];
                    snprintf(b, sizeof b, " %#x[%#x %#x %#x %#x]", p, ge, gfe, se, sfe);
                    got += b;
                }
            }
        };
        sweep(0, 0x3000);
        sweep(0x9000, 0x9100);
        sweep(0xC000, 0xD100);
        sweep(0xF000, 0xF100);
        sweep(0x10000, 0x10100);
        sweep(0x20000, 0x20100);
        r.step(k + "the source properties taken, by alGetSourcei, alGetSourcef, alSourcei and alSourcef", got);
        r.drop(t);
    }
}

// ---- what iOS's framework ends the process on
//
// The app's run of this script (core/host/guest_runtime/aldiff_in_app.mm)
// found iOS's framework ending the process on calls macOS's answers, and the
// bridge answers those itself on iOS (iosGuards() in al_bridge.mm). The
// script asked some of them already; these are the rest of what was measured
// to end it, and on a Mac the bridge is held to answer them as macOS's
// framework does (IOS32_AL_IOS_GUARDS=1, tests/checks/audio.py). And the null
// buffer, which alIsBuffer says is a buffer, so that the guard on
// alGetBufferf lets it through to iOS's framework, which answers it: with what
// "buffer data/the null buffer" put into it, which the framework keeps.
inline void guardedOnIOS(Run& r) {
    const std::string k = "ios guards/";
    {
        std::string got;
        auto ask = [&](const char* what, const char* sym, std::initializer_list<uint32_t> regs, char kind) {
            r.canary();
            r.call(sym, regs);
            got += std::string(got.empty() ? "" : " | ") + what + " " + r.out(kind) + " " + r.errors();
        };
        ask("f", "_alGetBufferf", {0, kFrequency, kOut}, 'f');
        ask("i", "_alGetBufferi", {0, kFrequency, kOut}, 'i');
        ask("iv", "_alGetBufferiv", {0, kSize, kOut}, 'i');
        r.step(k + "alGetBufferf, alGetBufferi and alGetBufferiv of the null buffer", got);
        got.clear();
        ask("fv", "_alGetBufferfv", {0, kFrequency, kOut}, 'f');
        ask("3f", "_alGetBuffer3f", {0, kFrequency, kOut, kOut + 8, kOut + 16}, 'f');
        ask("3i", "_alGetBuffer3i", {0, kFrequency, kOut, kOut + 8, kOut + 16}, 'i');
        ask("alBufferi", "_alBufferi", {0, kFrequency, 8000}, 'i');
        ask("alBufferf", "_alBufferf", {0, kFrequency, bitsOf(1.0f)}, 'i');
        r.step(k + "the other buffer calls of the null buffer", got);
    }
    {
        const uint32_t b = r.buffer("N", kMono16, 1.5, 22050);
        std::string got;
        // 0 initial, 1 playing, 2 paused, 3 stopped, 4 holding no buffer.
        auto negative = [&](const char* what, const char* sym, uint32_t p, uint32_t v, int as) {
            const uint32_t s = r.genSource();
            if (as != 4) r.call("_alSourcei", {s, kBuffer, b});
            if (as == 1 || as == 2 || as == 3) {
                r.call("_alSourcePlay", {s});
                sleepMs(50);
                if (as == 2) r.call("_alSourcePause", {s});
                if (as == 3) r.call("_alSourceStop", {s});
            }
            r.quiet();
            r.memory_.write<uint32_t>(kArgs, v);
            r.call(sym, {s, p, strcmp(sym, "_alSourceiv") ? v : kArgs});
            const std::string e = r.errors();
            got += std::string(got.empty() ? "" : " | ") + what + " " + e + " " + stateName(r.geti(s, kSourceState));
            r.drop(s);
        };
        negative("AL_SEC_OFFSET -1", "_alSourcei", kSecOffset, 0xFFFFFFFFu, 0);
        negative("AL_BYTE_OFFSET -1", "_alSourcei", kByteOffset, 0xFFFFFFFFu, 0);
        negative("AL_SEC_OFFSET the least int", "_alSourcei", kSecOffset, 0x80000000u, 0);
        negative("AL_SAMPLE_OFFSET -1 while playing", "_alSourcei", kSampleOffset, 0xFFFFFFFFu, 1);
        negative("AL_SAMPLE_OFFSET -1 paused", "_alSourcei", kSampleOffset, 0xFFFFFFFFu, 2);
        negative("AL_SAMPLE_OFFSET -1 stopped", "_alSourcei", kSampleOffset, 0xFFFFFFFFu, 3);
        negative("AL_SAMPLE_OFFSET -1 by alSourceiv", "_alSourceiv", kSampleOffset, 0xFFFFFFFFu, 0);
        r.step(k + "a negative offset by an integer, a source initial, playing, paused or stopped", got);
        got.clear();
        negative("by alSourcei", "_alSourcei", kSampleOffset, 0xFFFFFFFFu, 4);
        negative("by alSourceiv", "_alSourceiv", kSampleOffset, 0xFFFFFFFFu, 4);
        r.step(k + "AL_SAMPLE_OFFSET -1 on a source holding no buffer", got);
        // And by alSourcefv, which ended the process at each of these, every
        // offset, in every state (alSourcef refuses them): one source a state,
        // left as it was by each refusal.
        const char* const states[] = {"initial", "playing", "paused", "stopped", "holding no buffer"};
        const std::pair<const char*, uint32_t> props[] = {
            {"SEC", kSecOffset}, {"SAMPLE", kSampleOffset}, {"BYTE", kByteOffset}};
        const std::pair<const char*, uint32_t> values[] = {
            {"-1", bitsOf(-1.0f)}, {"-0.5", bitsOf(-0.5f)}, {"the least float", 0xFF7FFFFFu}, {"-infinity", 0xFF800000u}};
        for (int as = 0; as < 5; ++as) {
            const uint32_t s = r.genSource();
            if (as != 4) r.call("_alSourcei", {s, kBuffer, b});
            if (as == 1 || as == 2 || as == 3) {
                r.call("_alSourcePlay", {s});
                sleepMs(50);
                if (as == 2) r.call("_alSourcePause", {s});
                if (as == 3) r.call("_alSourceStop", {s});
            }
            r.quiet();
            got.clear();
            for (const auto& [prop, p] : props)
                for (const auto& [value, v] : values) {
                    r.memory_.write<uint32_t>(kArgs, v);
                    r.call("_alSourcefv", {s, p, kArgs});
                    got += std::string(got.empty() ? "" : " | ") + prop + " " + value + " " + r.errors();
                }
            r.step(k + "a negative offset by alSourcefv, a source " + states[as],
                   got + " " + stateName(r.geti(s, kSourceState)));
            r.drop(s);
        }
        r.dropBuffer(b);
    }
    {
        const uint32_t s = r.genSource();
        const uint32_t data = kArgs + 0x90;
        r.memory_.write<uint32_t>(data, bitsOf(0.5f));
        r.quiet();
        r.call("_alcMakeContextCurrent", {0});
        const uint32_t listener = r.call("_alcASASetListener", {0x7276676c, data, 4});
        const uint32_t source = r.call("_alcASASetSource", {0x7276736c, s, data, 4});
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.step(k + "ASA sets with no context, of the listener and of a source", hex(listener) + " " + hex(source));
        r.drop(s);
    }
}

// ---- what an iPhone 5 answered
//
// The calls tools/devprobe asked an iPhone 5 on iOS 9.0.2 (fw.openal.*, the
// cases of 2026-12-19) that the steps above did not ask, each as the case
// asked it: how sources and buffers are named -- in turn, in runs, four at a
// time, a deleted name made again, the first names in a context made after
// one is destroyed -- a buffer's name given to the source calls, a NaN and an
// infinity given to the listener's position, velocity and orientation and to
// a source's, a context of no device, alGetString of an enum it has no string
// for, the current context destroyed, the attribute list of a context made
// with one, and a buffer a source holds filled from no data. macOS's framework answers each as well (measured with
// programs of its own on macOS 26.7 first), and the engine by macOS's rules is
// held to it here; iOS's answers are the iPhone 5's (tests/data/
// aldiff-ios-27.2.txt, class d). A name is said by how far it is from the
// one before or from the highest made before it, never as itself: the
// framework's names are the process's, and go on from the runs before.
inline std::string nameSteps(const std::vector<uint32_t>& names) {
    std::string s = "steps";
    for (size_t i = 1; i < names.size(); ++i)
        s += " " + std::to_string(static_cast<int64_t>(names[i]) - static_cast<int64_t>(names[i - 1]));
    return s;
}

inline void iphone5(Run& r) {
    const std::string k = "iphone 5/";
    std::vector<uint32_t> sources, buffers;
    auto highest = [&] {
        uint32_t h = 0;
        for (uint32_t n : sources) h = std::max(h, n);
        for (uint32_t n : buffers) h = std::max(h, n);
        return h;
    };
    auto from = [&](uint32_t n, uint32_t top) { return std::to_string(static_cast<int64_t>(n) - top); };
    // fw.openal.names.alternating, .runs and .four.
    std::vector<uint32_t> turn, runs, four;
    for (int i = 0; i < 6; ++i) {
        const uint32_t n = i % 2 ? r.genBuffer("N") : r.genSource();
        (i % 2 ? buffers : sources).push_back(n);
        turn.push_back(n);
    }
    r.step(k + "names: a source and a buffer made in turn, three times", nameSteps(turn));
    for (int i = 0; i < 6; ++i) {
        const uint32_t n = i < 3 ? r.genSource() : r.genBuffer("N");
        (i < 3 ? sources : buffers).push_back(n);
        runs.push_back(n);
    }
    r.step(k + "names: three sources, then three buffers", nameSteps(runs));
    for (int i = 0; i < 8; ++i) r.memory_.write<uint32_t>(kNames + 4 * i, 0);
    r.call("_alGenSources", {4, kNames});
    r.call("_alGenBuffers", {4, kNames + 16});
    for (int i = 0; i < 8; ++i) four.push_back(r.memory_.read<uint32_t>(kNames + 4 * i));
    sources.insert(sources.end(), four.begin(), four.begin() + 4);
    buffers.insert(buffers.end(), four.begin() + 4, four.end());
    r.step(k + "names: four sources and four buffers at once", nameSteps(four));
    // fw.openal.names.alIsSource:aBuffersName, .alIsBuffer:aSourcesName and
    // .aBuffersNameAsASource.
    {
        const uint32_t b = runs[3], s = turn[0];
        const uint32_t isSource = r.call("_alIsSource", {b}) & 0xFF;
        const uint32_t isE = r.call("_alGetError");
        r.call("_alSourceStop", {b});
        const uint32_t stopE = r.call("_alGetError");
        r.memory_.write<uint32_t>(kArgs, b);
        r.call("_alDeleteSources", {1, kArgs});
        const uint32_t deleteE = r.call("_alGetError");
        const uint32_t still = r.call("_alIsBuffer", {b}) & 0xFF;
        const uint32_t isBuffer = r.call("_alIsBuffer", {s}) & 0xFF;
        r.step(k + "names: a buffer's name asked of alIsSource, alSourceStop and alDeleteSources, a source's of alIsBuffer",
               "alIsSource " + std::to_string(isSource) + " e=" + hex(isE) + ", alSourceStop e=" + hex(stopE) +
                   ", alDeleteSources e=" + hex(deleteE) + ", still a buffer " + std::to_string(still) +
                   ", alIsBuffer " + std::to_string(isBuffer));
    }
    // fw.openal.names.reuse.sources and .reuse.buffers: the first and the
    // last of each kind deleted, and two made.
    for (int kind = 0; kind < 2; ++kind) {
        std::vector<uint32_t>& list = kind ? buffers : sources;
        const uint32_t gone[2] = {list.front(), list.back()};
        const uint32_t top = highest();
        r.memory_.write<uint32_t>(kArgs, gone[0]);
        r.memory_.write<uint32_t>(kArgs + 4, gone[1]);
        r.call(kind ? "_alDeleteBuffers" : "_alDeleteSources", {2, kArgs});
        const uint32_t deleteE = r.call("_alGetError");
        list.erase(list.end() - 1);
        list.erase(list.begin());
        r.memory_.write<uint32_t>(kNames, 0);
        r.memory_.write<uint32_t>(kNames + 4, 0);
        r.call(kind ? "_alGenBuffers" : "_alGenSources", {2, kNames});
        const uint32_t made[2] = {r.memory_.read<uint32_t>(kNames), r.memory_.read<uint32_t>(kNames + 4)};
        list.push_back(made[0]);
        list.push_back(made[1]);
        const bool reused = made[0] == gone[0] || made[0] == gone[1] || made[1] == gone[0] || made[1] == gone[1];
        r.step(k + (kind ? "names: two buffers deleted and two made" : "names: two sources deleted and two made"),
               "deleted e=" + hex(deleteE) + ", reused " + std::to_string(reused) + ", from the highest " +
                   from(made[0], top) + " " + from(made[1], top));
    }
    // fw.openal.listenerNaN: each value given after one that is taken, and
    // read back the same way, by the bits.
    {
        const uint32_t s = r.genSource();
        sources.push_back(s);
        const uint32_t kNaN = 0x7FC00000u, kInf = 0x7F800000u, kNegInf = 0xFF800000u;
        const uint32_t kOne = 0x3F800000u, kNegOne = 0xBF800000u;
        const std::pair<const char*, std::vector<uint32_t>> vectors[] = {
            {"nanX", {kNaN, 0, 0}}, {"nanAll", {kNaN, kNaN, kNaN}}, {"inf", {kInf, 0, 0}}, {"-inf", {kNegInf, 0, 0}}};
        const std::pair<const char*, std::vector<uint32_t>> orientations[] = {
            {"nanAt", {kNaN, 0, kNegOne, 0, kOne, 0}},
            {"nanUp", {0, 0, kNegOne, 0, kNaN, 0}},
            {"nanAll", {kNaN, kNaN, kNaN, kNaN, kNaN, kNaN}},
            {"inf", {kInf, 0, kNegOne, 0, kOne, 0}},
            {"-inf", {kNegInf, 0, kNegOne, 0, kOne, 0}}};
        const uint32_t taken[6] = {0, 0, kNegOne, 0, kOne, 0};
        enum How { Listener3f, Listenerfv, Source3f, Sourcefv };
        const struct {
            const char* label;
            How how;
            uint32_t param;
        } lines[] = {
            {"alListener3f AL_POSITION", Listener3f, kPosition},   {"alListener3f AL_VELOCITY", Listener3f, kVelocity},
            {"alListenerfv AL_POSITION", Listenerfv, kPosition},   {"alListenerfv AL_VELOCITY", Listenerfv, kVelocity},
            {"alListenerfv AL_ORIENTATION", Listenerfv, kOrientation},
            {"alSource3f AL_POSITION", Source3f, kPosition},       {"alSource3f AL_VELOCITY", Source3f, kVelocity},
            {"alSource3f AL_DIRECTION", Source3f, kDirection},     {"alSourcefv AL_POSITION", Sourcefv, kPosition},
            {"alSourcefv AL_VELOCITY", Sourcefv, kVelocity},       {"alSourcefv AL_DIRECTION", Sourcefv, kDirection},
        };
        r.quiet();
        for (const auto& line : lines) {
            const bool orientation = line.param == kOrientation;
            const int width = orientation ? 6 : 3;
            std::string got;
            auto given = [&](const char* what, const std::vector<uint32_t>& v) {
                if (orientation) {
                    for (int i = 0; i < 6; ++i) r.memory_.write<uint32_t>(kArgs + 4 * i, taken[i]);
                    r.call("_alListenerfv", {kOrientation, kArgs});
                } else if (line.how == Listener3f || line.how == Listenerfv) {
                    r.call("_alListener3f", {line.param, kOne, 0x40000000u, 0x40400000u});
                } else {
                    r.call("_alSource3f", {s, line.param, kOne, 0x40000000u, 0x40400000u});
                }
                const uint32_t takenE = r.call("_alGetError");
                for (int i = 0; i < width; ++i) r.memory_.write<uint32_t>(kArgs + 4 * i, v[i]);
                switch (line.how) {
                    case Listener3f: r.call("_alListener3f", {line.param, v[0], v[1], v[2]}); break;
                    case Listenerfv: r.call("_alListenerfv", {line.param, kArgs}); break;
                    case Source3f: r.call("_alSource3f", {s, line.param, v[0], v[1], v[2]}); break;
                    case Sourcefv: r.call("_alSourcefv", {s, line.param, kArgs}); break;
                }
                const uint32_t e = r.call("_alGetError");
                r.canary();
                switch (line.how) {
                    case Listener3f: r.call("_alGetListener3f", {line.param, kOut, kOut + 4, kOut + 8}); break;
                    case Listenerfv: r.call("_alGetListenerfv", {line.param, kOut}); break;
                    case Source3f: r.call("_alGetSource3f", {s, line.param, kOut, kOut + 4, kOut + 8}); break;
                    case Sourcefv: r.call("_alGetSourcefv", {s, line.param, kOut}); break;
                }
                const uint32_t readE = r.call("_alGetError");
                std::string read;
                for (int i = 0; i < width; ++i) read += " " + hex(r.memory_.read<uint32_t>(kOut + 4 * i));
                got += std::string(got.empty() ? "" : " | ") + what + " e=" + hex(e) + " read" + read +
                       (readE || takenE ? " readE=" + hex(readE) + " takenE=" + hex(takenE) : "");
            };
            if (orientation)
                for (const auto& [what, v] : orientations) given(what, v);
            else
                for (const auto& [what, v] : vectors) given(what, v);
            r.step(k + "NaN and infinity: " + line.label, got);
            // The listener as OpenAL begins it.
            for (int i = 0; i < 6; ++i) r.memory_.write<uint32_t>(kArgs + 4 * i, taken[i]);
            r.call("_alListenerfv", {kOrientation, kArgs});
            r.call("_alListener3f", {kPosition, 0, 0, 0});
            r.call("_alListener3f", {kVelocity, 0, 0, 0});
            r.quiet();
        }
    }
    // fw.openal.alcCreateContext:noDevice, and fw.openal.alGetString's
    // 0x1234 (the strings themselves are the libc bridge's, and not asked
    // here: the AL bridge answers this one alone).
    r.step(k + "alcCreateContext of no device", "context " + std::to_string(r.call("_alcCreateContext", {0, 0}) != 0));
    r.step(k + "alGetString of an enum there is no string for", r.call("_alGetString", {0x1234}) ? "a string" : "null");
    // fw.openal.alcDestroyContext.current, of the one context there is: it
    // stays, current, and the steps after go on in it.
    r.call("_alcDestroyContext", {r.ctx});
    const std::string after = r.errors();
    r.step(k + "alcDestroyContext of the current context",
           after + " | current " + std::to_string(r.call("_alcGetCurrentContext") == r.ctx) + ", a source still " +
               std::to_string(r.call("_alIsSource", {sources.back()}) & 0xFF));
    for (uint32_t s : sources) {
        r.memory_.write<uint32_t>(kArgs, s);
        r.call("_alDeleteSources", {1, kArgs});
    }
    for (uint32_t b : buffers) {
        r.memory_.write<uint32_t>(kArgs, b);
        r.call("_alDeleteBuffers", {1, kArgs});
    }
    r.quiet();
    // fw.openal.names.newContext and fw.openal.alcCreateContext:frequency22050:
    // the context destroyed with none current, and one made with an attribute
    // list and made current -- the run's context from here on.
    const uint32_t top = highest();
    r.call("_alcMakeContextCurrent", {0});
    r.call("_alcDestroyContext", {r.ctx});
    const std::string destroyed = r.errors();
    r.memory_.write<uint32_t>(kArgs, kAlcFrequency);
    r.memory_.write<uint32_t>(kArgs + 4, 22050);
    r.memory_.write<uint32_t>(kArgs + 8, 0);
    r.ctx = r.call("_alcCreateContext", {r.dev, kArgs});
    const uint32_t made = r.ctx ? r.call("_alcMakeContextCurrent", {r.ctx}) & 0xFF : 0;
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    r.quiet();
    r.canary();
    r.call("_alcGetIntegerv", {r.dev, kAlcAttributesSize, 1, kOut});
    const std::string size = r.out('i');
    r.canary();
    r.call("_alcGetIntegerv", {r.dev, kAlcAllAttributes, 4, kOut});
    r.step(k + "a context destroyed with none current, one made with ALC_FREQUENCY 22050 and made current: "
               "its attributes",
           destroyed + " | made " + std::to_string(r.ctx != 0) + " current " + std::to_string(made) + ", size " +
               size + ", all " + r.out('i'));
    const uint32_t s = r.genSource();
    const uint32_t b = r.genBuffer("N");
    r.step(k + "...its first names, a source and a buffer", "from the highest " + from(s, top) + " " + from(b, top));
    r.drop(s);
    r.dropBuffer(b);
    // fw.openal.emptyFill.attached: a buffer of 100 bytes a source holds,
    // filled from no data with no bytes, from data with no bytes, and from no
    // data with 100 bytes. Last: macOS's framework takes a name from the count
    // when a buffer is attached to a source by AL_BUFFER (measured with a
    // program of its own: a queue takes none; not copied, and not asked of the
    // phone), and the names above are counted from the highest made.
    {
        const uint32_t b = r.genBuffer("E");
        r.call("_alBufferData", {b, kMono16, kPcm, 100, 22050});
        const uint32_t s = r.genSource();
        r.call("_alSourcei", {s, kBuffer, b});
        r.quiet();
        std::string got;
        const struct {
            const char* what;
            uint32_t data;
            uint32_t size;
        } fills[] = {{"null 0", 0, 0}, {"data 0", kPcm, 0}, {"null 100", 0, 100}};
        for (const auto& f : fills) {
            r.call("_alBufferData", {b, kMono16, f.data, f.size, 22050});
            const uint32_t e = r.call("_alGetError");
            r.canary();
            r.call("_alGetBufferi", {b, kSize, kOut});
            got += std::string(got.empty() ? "" : " | ") + f.what + ": e=" + hex(e) + " size " + r.out('i');
        }
        r.step(k + "a buffer of 100 bytes a source holds, filled with nothing", got);
        r.drop(s);
        r.dropBuffer(b);
    }
}

inline std::vector<Step> script(Interpreter& cpu, GuestMemory& memory, bool engine,
                                std::string* declined) {
    void* pool = objc_autoreleasePoolPush();
    std::vector<Step> steps;
    {
        Run r(cpu, memory, engine);
        basics(r);
        stateTable(r, false);
        stateTable(r, true);
        staticUnqueue(r);
        streaming(r);
        deletes(r);
        bufferData(r);
        sourceParams(r);
        listener(r);
        globals(r);
        looping(r);
        timing(r);
        offsets(r);
        offsetsKept(r);
        rulesKept(r);
        queries(r);
        errors(r);
        manySources(r);
        voices(r);
        alc(r);
        suspension(r);
        apple(r);
        guardedOnIOS(r);
        iphone5(r);
        closing(r);
        steps = r.steps;
        *declined = r.declined_;
    }
    objc_autoreleasePoolPop(pool);
    return steps;
}

// ---- the pan the engine gives a source
//
// Engine only: the framework hears a position through its own mixer and has
// no question that answers a pan. Printed as `pan/LABEL: eng=P`, where the
// equal-power pan places the source (alengine::SourcePan), and held by
// tests/checks/audio.py to the left and right of the source as the listener
// hears it. What the framework makes heard of a position, the engine's beside
// it, is m32run --alsound's.
// The null buffer filled by one guest, and the next guest's (each Run ends
// with alengine::Reset, as a session does): on a device every app is a
// process of its own, so the next finds it as a new launch does -- not a
// buffer yet, and empty once it is. The engine alone: the framework's is the
// process's, and nothing here can make a new process of it.
inline void nullAcrossGuests(Interpreter& cpu, GuestMemory& memory) {
    auto frequency = [](Run& r) {
        r.canary();
        r.call("_alGetBufferi", {0, kFrequency, kOut});
        return r.out('i') + " " + r.errors();
    };
    printf("\n== OpenAL: the null buffer across guests\n");
    for (int guest = 0; guest < 2; ++guest) {
        void* pool = objc_autoreleasePoolPush();
        {
            Run r(cpu, memory, true);
            r.dev = r.call("_alcOpenDevice", {0});
            r.ctx = r.call("_alcCreateContext", {r.dev, 0});
            r.call("_alcMakeContextCurrent", {r.ctx});
            r.call("_alListenerf", {kGain, bitsOf(0.0f)});
            printf("  null/guest %d, before it makes a buffer: eng=%s\n", guest + 1, frequency(r).c_str());
            const uint32_t b = r.genBuffer("N");
            r.quiet();
            printf("  null/guest %d, once it has: eng=%s\n", guest + 1, frequency(r).c_str());
            if (guest == 0) {
                r.call("_alBufferData", {0, kMono16, kPcm, 4410, 22050});
                r.quiet();
                printf("  null/guest 1, filled: eng=%s\n", frequency(r).c_str());
            }
            r.dropBuffer(b);
        }
        objc_autoreleasePoolPop(pool);
    }
}

// What a session begins with, by the engine alone: the first source's and
// buffer's names -- 2400 and 2401, an iPhone 5's first (iOS 9.0.2,
// tools/devprobe's fw.openal.names), and the next guest's the same, each Run
// ending with alengine::Reset as a session does, as each app on a device is a
// process of its own -- and the attributes of a device opened before any
// context is made, by each law. The framework's names are the process's, and
// nothing here can make a new process of it.
inline void sessionBegins(Interpreter& cpu, GuestMemory& memory) {
    printf("\n== OpenAL: what a session begins with\n");
    for (int guest = 0; guest < 2; ++guest) {
        void* pool = objc_autoreleasePoolPush();
        {
            Run r(cpu, memory, true);
            r.dev = r.call("_alcOpenDevice", {0});
            r.ctx = r.call("_alcCreateContext", {r.dev, 0});
            r.call("_alcMakeContextCurrent", {r.ctx});
            r.call("_alListenerf", {kGain, bitsOf(0.0f)});
            const uint32_t s = r.genSource();
            const uint32_t b = r.genBuffer("N");
            printf("  session/guest %d, its first source and buffer: eng=%s %s\n", guest + 1, hex(s).c_str(),
                   hex(b).c_str());
            r.drop(s);
            r.dropBuffer(b);
        }
        objc_autoreleasePoolPop(pool);
    }
    for (int ios = 1; ios >= 0; --ios) {
        void* pool = objc_autoreleasePoolPush();
        {
            Run r(cpu, memory, true);
            alengine::SetIOSLawForTesting(ios);
            r.dev = r.call("_alcOpenDevice", {0});
            r.canary();
            r.call("_alcGetIntegerv", {r.dev, kAlcAttributesSize, 1, kOut});
            const std::string size = r.out('i');
            const uint32_t ce = r.call("_alcGetError", {r.dev});
            printf("  session/a device's attributes before any context, by %s's rules: eng=size %s ce=%s\n",
                   ios ? "iOS" : "macOS", size.c_str(), hex(ce).c_str());
        }
        objc_autoreleasePoolPop(pool);
    }
}

inline void pans(Interpreter& cpu, GuestMemory& memory) {
    void* pool = objc_autoreleasePoolPush();
    {
        Run r(cpu, memory, true);
        r.dev = r.call("_alcOpenDevice", {0});
        r.ctx = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alListenerf", {kGain, bitsOf(0.0f)});
        const uint32_t s = r.genSource();
        auto source = [&](float x, float y, float z) {
            r.call("_alSource3f", {s, kPosition, bitsOf(x), bitsOf(y), bitsOf(z)});
        };
        auto listener = [&](float x, float y, float z) {
            r.call("_alListener3f", {kPosition, bitsOf(x), bitsOf(y), bitsOf(z)});
        };
        auto facing = [&](float ax, float ay, float az) {
            const float o[6] = {ax, ay, az, 0.0f, 1.0f, 0.0f};
            for (int i = 0; i < 6; ++i) r.memory_.write<uint32_t>(kArgs + 4 * i, bitsOf(o[i]));
            r.call("_alListenerfv", {kOrientation, kArgs});
        };
        auto pan = [&](const char* label) {
            float p = alengine::SourcePan(s);
            if (std::fabs(p) < 0.005f) p = 0.0f;
            printf("  pan/%s: eng=%.2f\n", label, p);
        };
        printf("\n== OpenAL: the pan the engine gives a source\n");
        source(5, 0, 0);
        pan("listener at the origin, source at x 5");
        source(-5, 0, 0);
        pan("...source at x -5");
        source(0, 0, -5);
        pan("...source straight ahead");
        source(3, 0, -3);
        pan("...source ahead and to the right");
        source(300, 200, 0);
        pan("...source at screen point (300, 200)");
        listener(1000, 0, 500);
        source(1002, 0, 500);
        pan("listener at (1000, 0, 500), source two to its right");
        source(1000, 0, 498);
        pan("...source two ahead of it");
        source(998, 0, 500);
        pan("...source two to its left");
        source(5, 0, 0);
        pan("...source at x 5, far to its left and ahead");
        listener(0, 0, 0);
        pan("listener moved back to the origin, source still at x 5");
        listener(1000, 0, 500);
        r.call("_alSourcei", {s, kSourceRelative, 1});
        source(0, 0, -1);
        pan("relative, listener at (1000, 0, 500), source at (0, 0, -1)");
        source(3, 0, 0);
        pan("...source at (3, 0, 0)");
        r.call("_alSourcei", {s, kSourceRelative, 0});
        pan("...made absolute again: (3, 0, 0) is far to the listener's left");
        listener(0, 0, 0);
        facing(1, 0, 0);
        source(0, 0, 5);
        pan("listener at the origin facing +x, source at z 5");
        source(5, 0, 0);
        pan("...source straight ahead at x 5");
        source(0, 0, -5);
        pan("...source at z -5");
        facing(0, 0, -1);
        source(0, 0, 5);
        pan("listener facing -z again, source behind it at z 5");
        r.drop(s);
        // What the engine's mixer renders (al_engine.mm, ios32-almix): a voice
        // for a source only while it plays -- not for a pool of idle sources,
        // whatever their Doppler shift, nor for a source paused, stopped or
        // played out, asked about or not, across a media services reset too --
        // and the rate of a source past what a float's square holds, and of a
        // pitch of 0 closing faster than sound.
        printf("\n== OpenAL: what the engine's mixer renders, and the rate's edges\n");
        r.call("_alListener3f", {kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-34.33f)});
        const uint32_t pcm = r.buffer("V", kMono16, 0.5, 22050);
        std::vector<uint32_t> idle;
        for (int i = 0; i < 32; ++i) {
            const uint32_t v = r.genSource();
            r.call("_alSourcei", {v, kBuffer, pcm});
            r.call("_alSource3f", {v, kPosition, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-10.0f - i)});
            idle.push_back(v);
        }
        auto voices = [&](const char* label) {
            sleepMs(60);
            printf("  voices/%s: eng=%d rendered\n", label, alengine::VoicesRendering());
        };
        voices("32 idle sources heard at 1.1 for the listener's velocity");
        r.call("_alSourcef", {idle[1], kPitch, bitsOf(1.5f)});
        r.call("_alSourcePlay", {idle[1]});
        voices("one of them played at a pitch of 1.5");
        r.call("_alSourcePause", {idle[1]});
        voices("...paused");
        r.call("_alSourcePlay", {idle[1]});
        voices("...played on");
        r.call("_alSourceStop", {idle[1]});
        voices("...stopped");
        alengine::Notify(alengine::SystemEvent::kMediaServicesReset);
        alengine::SystemEventsDrain();
        voices("after a media services reset, the pool idle");
        r.call("_alSourcePlay", {idle[1]});
        voices("...the pitched one played");
        // Its 0.5 s at 1.65 is over by 0.35 s.
        sleepMs(700);
        const std::string state = stateName(r.geti(idle[1], kSourceState));
        voices(("...played out, its state asked (" + state + ")").c_str());
        r.call("_alListener3f", {kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(0.0f)});
        // Played once at a pitch of its own and never asked about again, only
        // moved every frame: rendered no more once it has played out, as no
        // question of the guest's finds it so.
        r.call("_alSourcef", {idle[6], kPitch, bitsOf(1.1f)});
        r.call("_alSourcePlay", {idle[6]});
        for (int i = 0; i < 75; ++i) {  // 1.5 s; the sound is 0.45 s at 1.1
            r.call("_alSource3f", {idle[6], kPosition, bitsOf(0.02f * i), bitsOf(0.0f), bitsOf(-10.0f)});
            sleepMs(20);
        }
        voices("played once at 1.1, moved every 20 ms and never asked, 1.5 s on");
        float left = 0, right = 0, rate = 0;
        r.call("_alSource3f", {idle[2], kPosition, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-1e20f)});
        r.call("_alSource3f", {idle[2], kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(1e20f)});
        alengine::HeardForTesting(idle[2], &left, &right, &rate);
        printf("  speed/a source at z -1e20 closing at 1e20: eng=%.2f\n", rate);
        r.call("_alSource3f", {idle[3], kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(400.0f)});
        r.call("_alSourcef", {idle[3], kPitch, bitsOf(0.0f)});
        alengine::HeardForTesting(idle[3], &left, &right, &rate);
        printf("  speed/a pitch of 0 closing faster than sound: eng=%.3f\n", rate);
        r.call("_alSourcef", {idle[4], kPitch, bitsOf(NAN)});
        alengine::HeardForTesting(idle[4], &left, &right, &rate);
        printf("  speed/a pitch of NaN, heard as the framework hears it: eng=%.2f\n", rate);
        // The sides as heard at a listener's gain of one (HeardForTesting
        // includes it; every buffer here is silence, and nothing plays).
        r.call("_alListenerf", {kGain, bitsOf(1.0f)});
        r.call("_alSourcef", {idle[5], kGain, bitsOf(NAN)});
        alengine::HeardForTesting(idle[5], &left, &right, &rate);
        printf("  speed/a gain of NaN, each side: eng=%.2f\n", std::max(left, right));
        // A pitch that is no number is the source's own rate, closing faster
        // than sound too; the shift is held to 16, so 0.1 closing at 0.99 of
        // the speed of sound is 1.6; a linear model's NaN rolloff is nothing
        // quieter, as the framework hears it (the centre's -3 dB alone).
        r.call("_alSource3f", {idle[7], kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(400.0f)});
        r.call("_alSource3f", {idle[7], kPosition, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-10.0f)});
        r.call("_alSourcef", {idle[7], kPitch, bitsOf(NAN)});
        alengine::HeardForTesting(idle[7], &left, &right, &rate);
        printf("  speed/a pitch of NaN closing faster than sound: eng=%.2f\n", rate);
        r.call("_alSourcef", {idle[7], kPitch, bitsOf(0.1f)});
        r.call("_alSource3f", {idle[7], kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(0.99f * 343.3f)});
        alengine::HeardForTesting(idle[7], &left, &right, &rate);
        printf("  speed/a pitch of 0.1 closing at 0.99 of the speed of sound: eng=%.2f\n", rate);
        r.call("_alDistanceModel", {kLinearDistance});
        r.call("_alSourcef", {idle[8], kRefDistance, bitsOf(2.0f)});
        r.call("_alSourcef", {idle[8], kMaxDistance, bitsOf(10.0f)});
        r.call("_alSourcef", {idle[8], kRolloff, bitsOf(NAN)});
        r.call("_alSource3f", {idle[8], kPosition, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-4.0f)});
        alengine::HeardForTesting(idle[8], &left, &right, &rate);
        printf("  speed/a linear model's NaN rolloff, at 4 of ref 2 and max 10, each side: eng=%.2f\n", std::max(left, right));
        // A listener's velocity of NaN, which both frameworks take: no Doppler
        // shift, and every number the mixer is told a number (-1 if not).
        r.call("_alListener3f", {kVelocity, bitsOf(NAN), bitsOf(0.0f), bitsOf(0.0f)});
        r.call("_alSource3f", {idle[9], kPosition, bitsOf(0.0f), bitsOf(0.0f), bitsOf(-10.0f)});
        r.call("_alSource3f", {idle[9], kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(34.33f)});
        alengine::HeardForTesting(idle[9], &left, &right, &rate);
        printf("  speed/a listener's velocity of NaN, a source closing at a tenth of the speed of sound: eng=%.2f\n",
               std::isfinite(left) && std::isfinite(right) && std::isfinite(rate) ? rate : -1.0f);
        r.call("_alListener3f", {kVelocity, bitsOf(0.0f), bitsOf(0.0f), bitsOf(0.0f)});
        r.call("_alDistanceModel", {0xD002});
        r.call("_alListenerf", {kGain, bitsOf(0.0f)});
        for (uint32_t v : idle) r.drop(v);
        r.dropBuffer(pcm);
    }
    objc_autoreleasePoolPop(pool);
}

// ---- memory

inline double footprintMB() {
    task_vm_info_data_t info;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &n) !=
        KERN_SUCCESS)
        return -1.0;
    return info.phys_footprint / 1048576.0;
}

// A screen's worth: a device and a context, 69 sources and 69 buffers, forty
// of them given a second of sound and attached, four played and stopped (two
// at a pitch of 1.5),
// every one taken back the way a sound object of the era takes it back, and
// everything deleted, destroyed and closed.
inline void screen(Run& r) {
    r.dev = r.call("_alcOpenDevice", {0});
    r.ctx = r.call("_alcCreateContext", {r.dev, 0});
    r.call("_alcMakeContextCurrent", {r.ctx});
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    const uint32_t src = kNames, buf = kNames + 69 * 4;
    r.call("_alGenSources", {69, src});
    r.call("_alGenBuffers", {69, buf});
    auto at = [&](uint32_t base, int i) { return r.memory_.read<uint32_t>(base + 4 * i); };
    for (int i = 0; i < 40; ++i) {
        r.call("_alBufferData", {at(buf, i), kMono16, kPcm, 44100, 22050});
        r.call("_alSourcei", {at(src, i), kBuffer, at(buf, i)});
    }
    // Two of the four at a pitch of their own: on the engine each is a
    // varispeed made and let go with the screen, held to the framework's
    // footprint as the rest is.
    for (int i = 0; i < 4; ++i) {
        if (i < 2) r.call("_alSourcef", {at(src, i), kPitch, bitsOf(1.5f)});
        r.call("_alSourcePlay", {at(src, i)});
        r.call("_alSourceStop", {at(src, i)});
    }
    for (int i = 0; i < 40; ++i) {
        r.call("_alSourceUnqueueBuffers", {at(src, i), 1, kOut});
        r.call("_alSourcei", {at(src, i), kBuffer, 0});
        r.call("_alSourceRewind", {at(src, i)});
    }
    r.call("_alDeleteSources", {69, src});
    r.call("_alDeleteBuffers", {69, buf});
    r.call("_alcMakeContextCurrent", {0});
    r.call("_alcDestroyContext", {r.ctx});
    r.call("_alcCloseDevice", {r.dev});
    r.quiet();
}

inline void memoryOf(Interpreter& cpu, GuestMemory& memory, bool engine, int cycles) {
    std::vector<double> after;
    const double start = footprintMB();
    {
        Run r(cpu, memory, engine);
        for (int c = 0; c < cycles; ++c) {
            void* pool = objc_autoreleasePoolPush();
            screen(r);
            objc_autoreleasePoolPop(pool);
            after.push_back(footprintMB());
        }
    }
    printf("  memory %s: start %.1f MB, after each cycle", engine ? "eng" : "fw", start);
    for (double m : after) printf(" %.1f", m);
    // From the end of the first cycle, which pays for what is made once.
    const double growth = (after.back() - after.front()) / (cycles - 1);
    printf("; growth per cycle after the first %.2f MB\n", growth);
}

// A thousand seeks six times over on one playing source -- a static one that
// loops, and a stream of four buffers -- and the footprint after each
// thousand: a guest that seeks every frame must not grow by it. Every target
// is in the first buffer, so that the stream's every seek is taken. On the
// engine, what it holds for its mixer's render side while the source plays,
// and once the source is gone.
inline void seeksMemory(Interpreter& cpu, GuestMemory& memory, bool engine, bool stream) {
    std::vector<double> after;
    int held = 0;
    {
        Run r(cpu, memory, engine);
        r.dev = r.call("_alcOpenDevice", {0});
        r.ctx = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alListenerf", {kGain, bitsOf(0.0f)});
        const uint32_t b = r.buffer("L", kMono16, 1.5, 22050);
        const uint32_t s = r.genSource();
        if (stream) {
            r.queue(s, {b, b, b, b});
        } else {
            r.call("_alSourcei", {s, kBuffer, b});
            r.call("_alSourcei", {s, kLooping, 1});
        }
        r.call("_alSourcePlay", {s});
        sleepMs(50);
        for (int batch = 0; batch < 6; ++batch) {
            void* pool = objc_autoreleasePoolPush();
            for (int i = 0; i < 1000; ++i)
                r.call("_alSourcef", {s, kSampleOffset, bitsOf(static_cast<float>((i * 997) % 30000))});
            objc_autoreleasePoolPop(pool);
            sleepMs(50);
            after.push_back(footprintMB());
        }
        if (engine) held = static_cast<int>(alengine::HandoverHeld());
        r.drop(s);
        r.dropBuffer(b);
        // The voice let go falls silent over the mixer's ramp before what it
        // read can be freed.
        if (engine) sleepMs(50);
    }
    printf("  seeks%s %s: after each thousand", stream ? " on a stream" : "", engine ? "eng" : "fw");
    for (double m : after) printf(" %.2f", m);
    // From the third thousand: the first two pay for what the allocator
    // keeps once.
    printf("; growth per thousand after the second %.3f MB", (after.back() - after[1]) / (after.size() - 2));
    if (engine) printf("; held while it plays %d; held once it is gone %zu", held, alengine::HandoverHeld());
    printf("\n");
}

// How many steps the last run() compared, and how many of them differed: the
// app's run (core/host/guest_runtime/aldiff_in_app.mm) says them again at its
// end, after the memory cycles.
inline size_t g_steps = 0, g_diffs = 0;

// m32run's --aldiff and the app's IOS32_ALDIFF both come here, with the image
// each has loaded, none of whose code runs.
inline int run(const Image& img, GuestMemory& memory, Loader& loader, int cycles) {
    g_only_silence = true;
    // On a Mac the process is made inaudible before anything is asked, and
    // read back, and a run that cannot make it so is refused: every buffer is
    // silence and the listeners' gain zero already, and this is the third
    // fence, as m32run --alsound has it. The app has no such property and
    // keeps its session Ambient (aldiff_in_app.mm).
#if !TARGET_OS_IPHONE
    if (!madeInaudible()) {
        printf("  refused: this process is not inaudible\n");
        return 2;
    }
#endif
    // IOS32_ALDIFF_LOUD=1, the guard's own test (tests/checks/audio.py): the
    // run is to end at the first buffer. On a Mac, the process inaudible
    // (above), so that a guard that let the byte through would still be heard
    // by no one; refused in the app, which cannot make itself so.
    if (const char* v = getenv("IOS32_ALDIFF_LOUD"); v && !strcmp(v, "1")) {
#if TARGET_OS_IPHONE
        printf("  refused: IOS32_ALDIFF_LOUD, and this process is not inaudible\n");
        return 2;
#else
        g_loud_once = true;
#endif
    }
    // IOS32_ALDIFF_LAW=ios or =macos: the engine answers by that framework's
    // rules (see g_engine_law), whatever the platform's.
    if (const char* v = getenv("IOS32_ALDIFF_LAW"); v && *v) {
        if (!strcmp(v, "ios")) g_engine_law = 1;
        else if (!strcmp(v, "macos")) g_engine_law = 0;
        else {
            printf("  refused: IOS32_ALDIFF_LAW=%s, which is neither ios nor macos\n", v);
            return 2;
        }
        printf("  the engine answers by %s's rules (IOS32_ALDIFF_LAW=%s)\n", g_engine_law ? "iOS" : "macOS", v);
    } else {
        printf("  the engine answers by %s's rules (the platform's)\n", TARGET_OS_IPHONE ? "iOS" : "macOS");
    }
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        printf("  error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter cpu(img, memory, loader);
    std::string fw_declined, eng_declined;
    const std::vector<Step> fw = script(cpu, memory, false, &fw_declined);
    const std::vector<Step> eng = script(cpu, memory, true, &eng_declined);
    printf("\n== OpenAL: the framework and the engine backend, asked the same\n");
    if (!fw_declined.empty() || !eng_declined.empty())
        printf("  declined: fw%s | eng%s\n", fw_declined.c_str(), eng_declined.c_str());
    if (fw.size() != eng.size()) {
        printf("  the two runs made %zu and %zu steps\n", fw.size(), eng.size());
        return 1;
    }
    size_t diffs = 0;
    for (size_t i = 0; i < fw.size(); ++i) {
        const bool same = fw[i].value == eng[i].value && fw[i].label == eng[i].label;
        if (!same) ++diffs;
        printf("  %s: fw=%s | eng=%s%s\n", fw[i].label.c_str(), fw[i].value.c_str(),
               eng[i].value.c_str(), same ? "" : "  DIFF");
    }
    printf("== %zu steps, %zu DIFF\n", fw.size(), diffs);
    g_steps = fw.size();
    g_diffs = diffs;
    fflush(stdout);
    printf("  held/a long stream: eng=%d\n", g_long_stream_held);
    pans(cpu, memory);
    nullAcrossGuests(cpu, memory);
    sessionBegins(cpu, memory);
    fflush(stdout);
    if (cycles > 1) {
        printf("\n== OpenAL memory over %d screens\n", cycles);
        memoryOf(cpu, memory, false, cycles);
        memoryOf(cpu, memory, true, cycles);
        seeksMemory(cpu, memory, false, false);
        seeksMemory(cpu, memory, true, false);
        seeksMemory(cpu, memory, false, true);
        seeksMemory(cpu, memory, true, true);
    }
    return 0;
}

}  // namespace aldiff

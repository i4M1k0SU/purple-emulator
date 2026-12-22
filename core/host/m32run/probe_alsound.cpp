// Part of core/host/m32run.cpp: `m32run IMAGE --classes 0 --alsound`, what
// Apple's OpenAL and the AVAudioEngine backend (core/src/al_engine.mm) make
// heard of the same calls, side by side.
//
// --aldiff holds the two backends' answers to each other and cannot hear
// anything: its buffers are silence. This plays sound. One script of scenes is
// run twice in one process, once on each backend, each through an AlBridge of
// its own (aldiff::Run) -- the guest's door, with everything the bridge
// corrects about the framework, the listener gain of zero among it. Each scene
// makes a source, sets it up, plays a sine of known frequency and hears it:
// the framework through its output capturer (ALC_EXT_OUTPUT_CAPTURER), which
// hands back frames at its mixer's rate whatever it is prepared at, and the
// engine through a tap on its mixer's output (alengine::TapStart), both after
// the listener's gain and both rendering as they do for a guest, in real time.
// Each scene prints `label: fw=... | eng=...` -- the left and right RMS in
// dBFS over the middle of what is heard, the dominant frequency, the onset
// after the play, the length heard and the longest silence inside it -- and
// DIFF where the two are further apart than the tolerances below.
//
// Silence. The process is made inaudible before anything is played:
// kAudioHardwarePropertyProcessIsAudible set to 0 on the system object, which
// is this process's own setting, and read back -- if it does not read 0,
// nothing is played and the probe fails -- and read again before each scene,
// the probe ending there if it does not read 0. The capturer and the tap hear
// the mix all the same, and the first scene says so. Nothing else is touched:
// not the output device, not the system's volume, not any other process.
//
// A scene the capturer overflowed in (it keeps 85 ms, and the probe's thread
// may be kept from draining it) is heard again at once; a scene that differs
// is heard again on both backends once the script is through, and the second
// hearing is the one printed.
//
// After the script, two comparisons with Apple's 3D mixers rendered offline
// (no device at all): the old 3D mixer, which macOS's framework renders
// through, against what the framework was heard to do, and the spatial mixer,
// which is iOS's, against the engine with its iOS pan law
// (alengine::SetIOSLawForTesting) -- the iOS framework cannot be heard here.
//
// tests/checks/audio.py's check_the_engine_makes_heard_what_openal_makes_heard
// runs it and holds every DIFF to a written list.
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/AudioHardware.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <OpenAL/al.h>
#include <OpenAL/alc.h>
#pragma clang diagnostic pop

#include <chrono>
#include <complex>
#include <functional>
#include <map>
#include <set>

#include "ios32/audio_mute.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace alsound {

using aldiff::bitsOf;
using aldiff::kArgs;
using aldiff::kPcm;
using aldiff::kPcmSpan;
using aldiff::Run;
using aldiff::sleepMs;

enum : uint32_t {
    kSourceRelative = 0x202, kConeInner = 0x1001, kConeOuter = 0x1002, kPitch = 0x1003,
    kPosition = 0x1004, kDirection = 0x1005, kVelocity = 0x1006, kBuffer = 0x1009, kGain = 0x100A,
    kMinGain = 0x100D, kMaxGain = 0x100E, kOrientation = 0x100F, kRefDistance = 0x1020,
    kRolloff = 0x1021, kConeOuterGain = 0x1022, kMaxDistance = 0x1023,
    kMono8 = 0x1100, kMono16 = 0x1101, kStereo8 = 0x1102, kStereo16 = 0x1103, kMonoFloat32 = 0x10010,
    kNoDistance = 0, kInverse = 0xD001, kInverseClamped = 0xD002, kLinear = 0xD003,
    kLinearClamped = 0xD004, kExponent = 0xD005, kExponentClamped = 0xD006,
};

// ---- silence

inline UInt32 audible() {
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyProcessIsAudible, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    UInt32 v = 0xFFFFFFFFu, size = sizeof v;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size, &v) != noErr) return 0xFFFFFFFEu;
    return v;
}

// This process inaudible, read back. False -- and nothing is to be played --
// unless it reads 0.
inline bool inaudible() {
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyProcessIsAudible, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    UInt32 zero = 0;
    const OSStatus st = AudioObjectSetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, sizeof zero, &zero);
    const UInt32 back = audible();
    printf("  silence: ProcessIsAudible set to 0 (status %d), reads %u\n", static_cast<int>(st), back);
    return st == noErr && back == 0;
}

// ---- what was heard

// Over this, a frame is heard: -70 dBFS.
constexpr float kHeard = 3e-4f;

struct Heard {
    double l = -999, r = -999, freq = 0, onset = -1, length = 0, gap = 0;
    bool any = false;
};

// The dominant frequency, by an FFT with a Hann window and a parabola through
// the peak's log magnitude.
inline double dominant(const std::vector<float>& x, double rate) {
    if (x.size() < 256) return 0;
    size_t n = 1;
    while (n * 2 <= x.size() && n < (1u << 16)) n *= 2;
    std::vector<std::complex<double>> a(n);
    for (size_t i = 0; i < n; ++i) a[i] = x[i] * (0.5 - 0.5 * std::cos(2 * M_PI * i / (n - 1)));
    for (size_t i = 1, j = 0; i < n; ++i) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std::swap(a[i], a[j]);
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        const std::complex<double> wl(std::cos(-2 * M_PI / len), std::sin(-2 * M_PI / len));
        for (size_t i = 0; i < n; i += len) {
            std::complex<double> w(1);
            for (size_t j = 0; j < len / 2; ++j) {
                const auto u = a[i + j], v = a[i + j + len / 2] * w;
                a[i + j] = u + v;
                a[i + j + len / 2] = u - v;
                w *= wl;
            }
        }
    }
    size_t best = 1;
    for (size_t k = 1; k < n / 2 - 1; ++k)
        if (std::abs(a[k]) > std::abs(a[best])) best = k;
    const double l = std::log(std::abs(a[best - 1]) + 1e-12), c = std::log(std::abs(a[best]) + 1e-12),
                 r = std::log(std::abs(a[best + 1]) + 1e-12);
    double d = 0.5 * (l - r) / (l - 2 * c + r);
    if (!std::isfinite(d)) d = 0;
    return (best + d) * rate / n;
}

inline double dbOf(double sum, size_t n) { return sum > 0 && n ? 20 * std::log10(std::sqrt(sum / n)) : -999; }

// Interleaved left and right at `rate`, the first `lead` frames from before
// the play and not looked at (a negative lead: frames after it missed).
inline Heard analyse(const std::vector<float>& lr, double rate, int64_t lead) {
    Heard h;
    const size_t frames = lr.size() / 2;
    long first = -1, last = -1;
    for (size_t i = lead > 0 ? static_cast<size_t>(lead) : 0; i < frames; ++i)
        if (std::fabs(lr[2 * i]) > kHeard || std::fabs(lr[2 * i + 1]) > kHeard) {
            if (first < 0) first = static_cast<long>(i);
            last = static_cast<long>(i);
        }
    if (first < 0 || rate <= 0) return h;
    h.any = true;
    h.onset = (first - lead) * 1000.0 / rate;
    h.length = (last - first + 1) * 1000.0 / rate;
    // The longest silence inside what is heard: a node started again.
    long run = 0, longest = 0;
    for (long i = first; i <= last; ++i) {
        if (std::fabs(lr[2 * i]) <= kHeard && std::fabs(lr[2 * i + 1]) <= kHeard) longest = std::max(longest, ++run);
        else run = 0;
    }
    h.gap = longest * 1000.0 / rate;
    // The middle of what is heard, a tenth in from each end: away from the
    // ramps and a move's first period.
    size_t a = first + (last - first) / 10, b = last - (last - first) / 10;
    if (b <= a) {
        a = first;
        b = last + 1;
    }
    double sl = 0, sr = 0;
    std::vector<float> mono;
    mono.reserve(b - a);
    for (size_t i = a; i < b; ++i) {
        sl += lr[2 * i] * static_cast<double>(lr[2 * i]);
        sr += lr[2 * i + 1] * static_cast<double>(lr[2 * i + 1]);
        mono.push_back(0.5f * (lr[2 * i] + lr[2 * i + 1]));
    }
    h.l = dbOf(sl, b - a);
    h.r = dbOf(sr, b - a);
    h.freq = dominant(mono, rate);
    return h;
}

inline std::string show(const Heard& h) {
    if (!h.any) return "silent";
    char b[128];
    snprintf(b, sizeof b, "L %.2f R %.2f f %.1f at %.0f for %.0f gap %.0f", h.l, h.r, h.freq, h.onset, h.length,
             h.gap);
    return b;
}

// The tolerances. A level within 0.6 dB, a side under -60 dBFS taken for
// silence on both; the frequency within 1%; the longest silence inside what is
// heard within 5 ms; the length within 25 ms or 3%; the
// onset within 25 ms: both start a source in the first render after its play,
// so each is a fraction of a render period after it, as the play falls -- up
// to one period, 10.7 ms here -- and the two differ by up to one period either
// way, and a render late, or the probe's thread kept between its reading of the
// mixer's time and the play, adds whole periods: two periods and a margin.
// (The engine's player nodes started 25 to 45 ms after a play, and the
// tolerance was 60.) The real requirement is the median of the onsets over
// every scene heard on both, held to within 3 ms of the framework's
// (tests/checks/audio.py).
inline std::string differs(const Heard& f, const Heard& e) {
    if (f.any != e.any) return "heard";
    if (!f.any) return "";
    std::string why;
    auto level = [&](double a, double b) {
        if (a < -60 && b < -60) return false;
        return std::fabs(a - b) > 0.6;
    };
    if (level(f.l, e.l) || level(f.r, e.r)) why += " level";
    if (std::fabs(f.freq - e.freq) > 0.01 * std::max(f.freq, 20.0)) why += " frequency";
    if (std::fabs(f.length - e.length) > std::max(25.0, 0.03 * f.length)) why += " length";
    if (std::fabs(f.onset - e.onset) > 25.0) why += " onset";
    if (std::fabs(f.gap - e.gap) > 5.0) why += " gap";
    return why;
}

// ---- the ears

typedef void (*CapPrepare)(ALCuint, ALCenum, ALCsizei);
typedef void (*CapVoid)();
typedef ALint (*CapAvailable)();
typedef void (*CapSamples)(ALCvoid*, ALCsizei);

// How many frames the framework's capturer keeps: 4096, 85 ms at 48 kHz
// (measured: it reads 4096 from 100 ms on, however long it is left).
constexpr ALint kCapturerKeeps = 4096;

// What one backend makes heard: the framework's output capturer, started once
// for the run and drained as each scene goes, or the engine's tap.
struct Ear {
    bool engine = false;
    CapPrepare prepare = nullptr;
    CapVoid start = nullptr, stop = nullptr;
    CapAvailable available = nullptr;
    CapSamples samples = nullptr;
    double rate = 0;
    int64_t at_play = -1;
    std::vector<float> heard;
    // The capturer found full at a poll: what came before is lost, and the
    // scene is heard again.
    bool overflowed = false;
    std::string label;

    // The framework's are its own functions, asked of it directly: the bridge
    // answers alcMacOSXGetMixerOutputRate itself (a guest's opinion of the
    // rate was only advisory), and the capturer hands back frames at the rate
    // the mixer really runs at whatever it is prepared at -- measured: 47.9
    // thousand a second prepared at 22050, 44100 or 48000.
    bool init(bool on_engine) {
        engine = on_engine;
        if (engine) {
            alengine::TapStart();
            return true;
        }
        prepare = reinterpret_cast<CapPrepare>(alcGetProcAddress(nullptr, "alcOutputCapturerPrepare"));
        start = reinterpret_cast<CapVoid>(alcGetProcAddress(nullptr, "alcOutputCapturerStart"));
        stop = reinterpret_cast<CapVoid>(alcGetProcAddress(nullptr, "alcOutputCapturerStop"));
        available = reinterpret_cast<CapAvailable>(alcGetProcAddress(nullptr, "alcOutputCapturerAvailableSamples"));
        samples = reinterpret_cast<CapSamples>(alcGetProcAddress(nullptr, "alcOutputCapturerSamples"));
        auto mixer = reinterpret_cast<ALdouble (*)()>(alcGetProcAddress(nullptr, "alcMacOSXGetMixerOutputRate"));
        rate = mixer ? mixer() : 0;
        if (!(prepare && start && stop && available && samples && rate > 0)) return false;
        prepare(static_cast<ALCuint>(rate), AL_FORMAT_STEREO16, static_cast<ALCsizei>(rate * 4));
        start();
        return true;
    }
    void finish() {
        if (engine) alengine::TapStop();
        else if (stop) stop();
    }
    void drain(std::vector<float>* into) {
        int16_t frames[4096 * 2];
        for (ALint n = available(); n > 0; n = available()) {
            const ALint k = std::min<ALint>(n, 4096);
            samples(frames, k);
            if (into)
                for (ALint i = 0; i < k * 2; ++i) into->push_back(frames[i] / 32768.0f);
        }
    }
    void poll() {
        if (engine) return;
        if (available() >= kCapturerKeeps - 256) overflowed = true;
        drain(&heard);
    }
    void before() {
        heard.clear();
        overflowed = false;
        if (engine) {
            std::vector<float> gone;
            int64_t first = 0;
            double r = 0;
            alengine::TapTake(&gone, &r, &first);
            at_play = alengine::MixerTimeNow();
            return;
        }
        drain(nullptr);
    }
    // IOS32_ALSOUND_DUMP=DIR writes each scene's capture there, as raw
    // interleaved floats: for looking at one by hand.
    void dump(const std::vector<float>& lr, int64_t lead) {
        static const char* dir = getenv("IOS32_ALSOUND_DUMP");
        if (!dir) return;
        std::string name = label;
        for (char& c : name)
            if (!isalnum(static_cast<unsigned char>(c))) c = '_';
        const std::string path = std::string(dir) + "/" + (engine ? "eng_" : "fw_") + name + ".f32";
        if (FILE* f = fopen(path.c_str(), "wb")) {
            fwrite(lr.data(), sizeof(float), lr.size(), f);
            fclose(f);
            printf("  dumped %s (lead %lld frames at %g Hz)\n", path.c_str(), static_cast<long long>(lead), rate);
        }
    }
    Heard after() {
        if (engine) {
            std::vector<float> lr;
            int64_t first = -1;
            double r = 0;
            alengine::TapTake(&lr, &r, &first);
            rate = r;
            const int64_t lead = at_play >= 0 && first >= 0 ? at_play - first : 0;
            dump(lr, lead);
            return analyse(lr, r, lead);
        }
        poll();
        dump(heard, 0);
        return analyse(heard, rate, 0);
    }
};

// ---- the script

struct Line {
    std::string label;
    Heard heard;
};

// A sine in the format asked, `secs` long at `freq` Hz, the right side of a
// stereo one at `right` Hz and 0.7 of the left's amplitude (so that the
// dominant frequency of the two is the left's, not a toss-up): the left at half
// of full scale, -9.03 dBFS RMS as it is, the right -12.13.
inline uint32_t sine(Run& r, const std::string& label, uint32_t fmt, double secs, uint32_t rate, double freq,
                     double right = 0) {
    const uint32_t b = r.genBuffer(label);
    const int channels = fmt == kStereo8 || fmt == kStereo16 ? 2 : 1;
    const int bytes = fmt == kMono8 || fmt == kStereo8 ? 1 : fmt == kMonoFloat32 ? 4 : 2;
    const size_t frames = static_cast<size_t>(secs * rate);
    uint32_t size = static_cast<uint32_t>(frames * channels * bytes);
    if (size > kPcmSpan) size = kPcmSpan;
    uint8_t* out = static_cast<uint8_t*>(r.memory_.host(kPcm));
    for (size_t i = 0; i < size / (channels * bytes); ++i)
        for (int c = 0; c < channels; ++c) {
            const double f = c == 1 && right > 0 ? right : freq;
            const double v = (c == 1 && right > 0 ? 0.35 : 0.5) * std::sin(2 * M_PI * f * i / rate);
            uint8_t* at = out + (i * channels + c) * bytes;
            if (bytes == 1) *at = static_cast<uint8_t>(std::lrint(v * 127.0) + 128);
            else if (bytes == 2) {
                const int16_t s = static_cast<int16_t>(std::lrint(v * 32767.0));
                memcpy(at, &s, 2);
            } else {
                const float s = static_cast<float>(v);
                memcpy(at, &s, 4);
            }
        }
    r.call("_alBufferData", {b, fmt, kPcm, size, rate});
    memset(r.memory_.host(kPcm), 0, size);
    r.quiet();
    return b;
}

// After a scene, silence longer than the tap's lag, so that what it has yet to
// deliver of one is not taken for the next one's onset; and the margin each
// scene is heard for past its expected end, for the engine's later start and
// that lag.
constexpr int kGapMs = 70, kMarginMs = 140;

class Script {
public:
    Script(Run& r, Ear& ear, const std::set<std::string>* only) : r_(r), ear_(ear), only_(only) {}

    void f(uint32_t s, uint32_t p, float v) { r_.call("_alSourcef", {s, p, bitsOf(v)}); }
    void v3(uint32_t s, uint32_t p, float x, float y, float z) {
        r_.call("_alSource3f", {s, p, bitsOf(x), bitsOf(y), bitsOf(z)});
    }
    void listener3(uint32_t p, float x, float y, float z) {
        r_.call("_alListener3f", {p, bitsOf(x), bitsOf(y), bitsOf(z)});
    }
    void facing(float ax, float ay, float az, float ux, float uy, float uz) {
        const float o[6] = {ax, ay, az, ux, uy, uz};
        for (int i = 0; i < 6; ++i) r_.memory_.write<uint32_t>(kArgs + 4 * i, bitsOf(o[i]));
        r_.call("_alListenerfv", {kOrientation, kArgs});
    }
    // Explicit distance properties of the source's own, so that the
    // framework's mixer is told them (see "distance" below).
    void own(uint32_t s, float ref, float rolloff, float max) {
        f(s, kRefDistance, ref);
        f(s, kRolloff, rolloff);
        f(s, kMaxDistance, max);
    }
    // The listener and the context's globals as a new context has them, the
    // listener's gain at one.
    void reset() {
        r_.call("_alListenerf", {kGain, bitsOf(1.0f)});
        listener3(kPosition, 0, 0, 0);
        listener3(kVelocity, 0, 0, 0);
        facing(0, 0, -1, 0, 1, 0);
        r_.call("_alDopplerFactor", {bitsOf(1.0f)});
        r_.call("_alSpeedOfSound", {bitsOf(343.3f)});
        r_.quiet();
    }

    // The source's state asked, as a guest asks it every frame: what finds a
    // sound played out.
    void askState(uint32_t s) { (void)r_.geti(s, aldiff::kSourceState); }

    // A second source, played with the scene's and gone with it: set up in the
    // scene's own setup, so that it is made again if the scene is heard again.
    void alongside(uint32_t buf, const std::function<void(uint32_t)>& setup) {
        const uint32_t c = r_.genSource();
        r_.call("_alSourcei", {c, kBuffer, buf});
        if (setup) setup(c);
        companions_.push_back(c);
    }

    // One source with `buf`, set up, played, heard for `heard_ms` and the
    // margin, and gone; `during` is told the milliseconds since the play every
    // 5 ms or so, and changes what it changes once, by a latch of its own (a
    // window of the clock would be skipped by a late turn on one backend
    // only). The process is asked before each scene whether it is still
    // inaudible, and nothing more is played if it is not. A scene the
    // capturer overflowed in is heard once more.
    void scene(const std::string& label, uint32_t buf, int heard_ms, std::function<void(uint32_t)> setup,
               std::function<void(uint32_t, double)> during = nullptr) {
        if (only_ && !only_->count(label)) return;
        for (int attempt = 0; attempt < 2; ++attempt) {
            if (const UInt32 a = audible(); a != 0) {
                printf("  refused: ProcessIsAudible reads %u before \"%s\"; nothing more is played\n", a, label.c_str());
                fflush(stdout);
                _exit(3);
            }
            auto changes = during;  // a fresh latch each time
            const uint32_t s = r_.genSource();
            r_.call("_alSourcei", {s, kBuffer, buf});
            if (setup) setup(s);
            r_.quiet();
            ear_.label = label;
            ear_.before();
            r_.call("_alSourcePlay", {s});
            for (uint32_t c : companions_) r_.call("_alSourcePlay", {c});
            const auto t0 = std::chrono::steady_clock::now();
            for (;;) {
                const double el = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
                if (el >= heard_ms + kMarginMs) break;
                if (changes) changes(s, el);
                ear_.poll();
                sleepMs(5);
            }
            const Heard h = ear_.after();
            r_.drop(s);
            for (uint32_t c : companions_) r_.drop(c);
            companions_.clear();
            sleepMs(kGapMs);
            if (ear_.overflowed && attempt == 0) {
                ++overflows;
                continue;
            }
            // Full again: what it heard is printed, and the scene named, which
            // the check takes for a failure.
            if (ear_.overflowed) overflowed_twice.push_back(label);
            lines.push_back({label, h});
            return;
        }
    }

    std::vector<Line> lines;
    int overflows = 0;
    std::vector<std::string> overflowed_twice;

private:
    Run& r_;
    Ear& ear_;
    const std::set<std::string>* only_;
    std::vector<uint32_t> companions_;
};

constexpr float kSos = 343.3f;

// Every scene, on one backend; or those named in `only`.
inline void script(Run& r, Ear& ear, std::vector<Line>* out, bool* usable, int* overflows, std::vector<std::string>* twice,
                   const std::set<std::string>* only) {
    r.dev = r.call("_alcOpenDevice", {0});
    r.ctx = r.dev ? r.call("_alcCreateContext", {r.dev, 0}) : 0;
    if (r.ctx) r.call("_alcMakeContextCurrent", {r.ctx});
    Script k(r, ear, only);
    k.reset();
    const uint32_t A = sine(r, "A", kMono16, 0.2, 44100, 1000);
    const uint32_t A4 = sine(r, "A4", kMono16, 0.4, 44100, 1000);
    const uint32_t As = sine(r, "As", kMono16, 0.05, 44100, 1000);
    const uint32_t At = sine(r, "At", kMono16, 0.02, 44100, 1000);
    const uint32_t Au = sine(r, "Au", kMono16, 0.01, 44100, 1000);
    const uint32_t B = sine(r, "B", kMono16, 0.4, 22050, 1000);
    const uint32_t B8 = sine(r, "B8", kMono16, 0.8, 22050, 1000);
    // Another frequency, for a source heard beside the scene's: two sines of
    // one frequency started together sum by their phase, which differs.
    const uint32_t K = sine(r, "K", kMono16, 0.2, 44100, 1500);
    const uint32_t C = sine(r, "C", kMono8, 0.2, 11025, 500);
    const uint32_t D = sine(r, "D", kStereo16, 0.2, 44100, 1000, 1500);
    const uint32_t G = sine(r, "G", kMonoFloat32, 0.2, 32000, 700);
    *usable = ear.init(ear.engine);
    if (!*usable) return;
    using S = uint32_t;

    // First, before any source has distance properties of its own and the
    // model has changed: one whose distance properties are the defaults.
    // macOS's framework leaves its old 3D mixer's own curve in place for it
    // -- in this order, in a new process, the mixer's power law; after other
    // sources and models, something else again -- a known difference (see
    // tests/checks/audio.py).
    k.scene("distance/the default properties, at 4", A, 200, [&](S s) { k.v3(s, kPosition, 0, 0, -4); });
    // Gain and panning: a mono source at a radius of one, inside the
    // reference distance, so nothing is quieter for distance.
    k.scene("pan/centre: a mono source at the listener", A, 200, nullptr);
    for (int az : {30, 90, 135}) {
        const float a = az * static_cast<float>(M_PI) / 180;
        k.scene("pan/azimuth " + std::to_string(az), A, 200, [&, a](S s) { k.v3(s, kPosition, std::sin(a), 0, -std::cos(a)); });
    }
    k.scene("pan/elevation 60, at the right", A, 200, [&](S s) { k.v3(s, kPosition, 0.5f, 0.866f, 0); });
    k.facing(1, 0, 0, 0, 1, 0);
    k.scene("pan/relative (1, 0, 0), the listener facing +x: ahead", A, 200, [&](S s) {
        r.call("_alSourcei", {s, kSourceRelative, 1});
        k.v3(s, kPosition, 1, 0, 0);
    });
    k.facing(0, 0, -1, 1, 0, 0);
    k.scene("pan/listener with +x up: a source at y 1, its left", A, 200, [&](S s) { k.v3(s, kPosition, 0, 1, 0); });
    k.reset();
    // Moved while it plays, from 20 degrees left to 20 right 0.15 s into 0.4 s:
    // both sides heard throughout, so that the engine's later start moves the
    // level little.
    k.scene("pan/moved from 20 degrees left to 20 right 0.15 s in", A4, 400,
            [&](S s) { k.v3(s, kPosition, -0.342f, 0, -0.940f); },
            [&, done = false](S s, double ms) mutable {
                if (done || ms < 150) return;
                done = true;
                k.v3(s, kPosition, 0.342f, 0, -0.940f);
            });
    // Placed and at a rate other than one.
    k.scene("pan/pitch 2 at azimuth 45", A4, 200, [&](S s) {
        k.f(s, kPitch, 2.0f);
        k.v3(s, kPosition, 0.7071f, 0, -0.7071f);
    });
    // Stereo: not placed, no distance, no cone, no Doppler shift.
    k.scene("stereo/at x 10 with distance properties of its own, turned away in a cone", D, 200, [&](S s) {
        k.own(s, 2, 0.5f, 100);
        k.v3(s, kPosition, 10, 0, 0);
        k.v3(s, kDirection, 1, 0, 0);
        k.f(s, kConeInner, 30);
        k.f(s, kConeOuter, 60);
        k.f(s, kConeOuterGain, 0.1f);
    });
    k.scene("stereo/closing at a tenth of the speed of sound, pitch 2", D, 100, [&](S s) {
        k.v3(s, kPosition, 0, 0, -10);
        k.v3(s, kVelocity, 0, 0, 34.33f);
        k.f(s, kPitch, 2.0f);
    });
    // Formats and rates.
    k.scene("format/mono 8-bit at 11025 Hz", C, 200, nullptr);
    k.scene("format/mono float32 at 32000 Hz", G, 200, nullptr);
    // Gains.
    k.scene("gain/0.5", A, 200, [&](S s) { k.f(s, kGain, 0.5f); });
    k.scene("gain/2 at an inverse distance of 2 (0.5)", A, 200, [&](S s) {
        k.own(s, 1, 1, 999);
        k.f(s, kGain, 2.0f);
        k.v3(s, kPosition, 0, 0, -2);
    });
    k.scene("gain/0.1 with AL_MIN_GAIN 0.5", A, 200, [&](S s) {
        k.f(s, kMinGain, 0.5f);
        k.f(s, kGain, 0.1f);
    });
    k.scene("gain/1 with AL_MAX_GAIN 0.25", A, 200, [&](S s) { k.f(s, kMaxGain, 0.25f); });
    r.call("_alListenerf", {kGain, bitsOf(2.0f)});
    k.scene("gain/the listener's 2", A, 200, nullptr);
    r.call("_alListenerf", {kGain, bitsOf(0.0f)});
    k.scene("gain/the listener's 0", A, 200, nullptr);
    k.reset();

    // NaN, which the framework takes for most properties without a word
    // (m32run --aldiff): what it makes heard of a source's own, and that it
    // silences nothing else -- a NaN volume on a mixer input would.
    auto atTheRight = [&](S c) { k.v3(c, kPosition, 1, 0, 0); };
    k.scene("gain/NaN, with another source at the right", A, 200, [&](S s) {
        k.f(s, kGain, NAN);
        k.alongside(K, atTheRight);
    });
    k.scene("cone/outer gain 0.25 and then NaN, turned 180, with another source at the right", A, 200, [&](S s) {
        k.own(s, 1, 1, 999);
        k.v3(s, kPosition, 0, 0, -2);
        k.v3(s, kDirection, 0, 0, -1);
        k.f(s, kConeInner, 60.0f);
        k.f(s, kConeOuter, 120.0f);
        k.f(s, kConeOuterGain, 0.25f);
        k.f(s, kConeOuterGain, NAN);
        k.alongside(K, atTheRight);
    });
    k.scene("cone/outer angle NaN, turned 180", A, 200, [&](S s) {
        k.own(s, 1, 1, 999);
        k.v3(s, kPosition, 0, 0, -2);
        k.v3(s, kDirection, 0, 0, -1);
        k.f(s, kConeInner, 60.0f);
        k.f(s, kConeOuter, NAN);
        k.f(s, kConeOuterGain, 0.25f);
    });
    k.scene("distance/a reference distance of NaN, at 4", A, 200, [&](S s) {
        k.own(s, NAN, 1, 999);
        k.v3(s, kPosition, 0, 0, -4);
    });
    r.call("_alListenerf", {kGain, bitsOf(0.5f)});
    r.call("_alListenerf", {kGain, bitsOf(NAN)});
    k.scene("gain/the listener's NaN, after 0.5", A, 200, nullptr);
    k.reset();
    r.call("_alDopplerFactor", {bitsOf(NAN)});
    k.scene("doppler/a Doppler factor of NaN, closing at a tenth", A, 200, [&](S s) {
        k.own(s, 1, 1, 999);
        k.v3(s, kPosition, 0, 0, -10);
        k.v3(s, kVelocity, 0, 0, kSos / 10);
    });
    k.reset();

    // Distance, with properties of the source's own: each rule once -- the
    // distance held below the reference and beyond the maximum whatever the
    // model, the linear ones taking no rolloff, the degenerate ones.
    struct Far {
        const char* label;
        uint32_t model;
        float ref, rolloff, max, d;
    };
    const Far far[] = {
        {"distance/AL_NONE, ref 2 rolloff 0.5 max 10, at 15", kNoDistance, 2, 0.5f, 10, 15},
        {"distance/AL_INVERSE_DISTANCE, ref 2 rolloff 0.5 max 10, at 15", kInverse, 2, 0.5f, 10, 15},
        {"distance/AL_INVERSE_DISTANCE_CLAMPED, ref 2 rolloff 0.5 max 10, at 4", kInverseClamped, 2, 0.5f, 10, 4},
        {"distance/AL_INVERSE_DISTANCE, ref 1 rolloff 2 max 20, at 4", kInverse, 1, 2, 20, 4},
        {"distance/AL_LINEAR_DISTANCE, ref 2 rolloff 0.5 max 10, at 4", kLinear, 2, 0.5f, 10, 4},
        {"distance/AL_LINEAR_DISTANCE, ref 2 rolloff 0.5 max 10, at 15", kLinear, 2, 0.5f, 10, 15},
        {"distance/AL_EXPONENT_DISTANCE, ref 2 rolloff 0.5 max 10, at 15", kExponent, 2, 0.5f, 10, 15},
        {"distance/AL_EXPONENT_DISTANCE_CLAMPED, ref 2 rolloff 0.5 max 10, at 4", kExponentClamped, 2, 0.5f, 10, 4},
        {"distance/AL_INVERSE_DISTANCE_CLAMPED, ref 0 rolloff 1 max 10, at 4", kInverseClamped, 0, 1, 10, 4},
        {"distance/AL_LINEAR_DISTANCE_CLAMPED, ref 1 rolloff 0 max 10, at 4", kLinearClamped, 1, 0, 10, 4},
    };
    for (const Far& x : far) {
        r.call("_alDistanceModel", {x.model});
        k.scene(x.label, A, 200, [&, x](S s) {
            k.own(s, x.ref, x.rolloff, x.max);
            k.v3(s, kPosition, 0, 0, -x.d);
        });
    }
    r.call("_alDistanceModel", {kInverseClamped});

    // Cones: a source two ahead, inner 60, outer 120, outer gain 0.25.
    auto cone = [&](S s, float gain_outside) {
        k.own(s, 1, 1, 999);
        k.f(s, kConeInner, 60);
        k.f(s, kConeOuter, 120);
        k.f(s, kConeOuterGain, gain_outside);
    };
    k.scene("cone/turned 45", A, 200, [&](S s) {
        cone(s, 0.25f);
        k.v3(s, kPosition, 0, 0, -2);
        k.v3(s, kDirection, 0.7071f, 0, 0.7071f);
    });
    k.scene("cone/turned 180", A, 200, [&](S s) {
        cone(s, 0.25f);
        k.v3(s, kPosition, 0, 0, -2);
        k.v3(s, kDirection, 0, 0, -1);
    });
    k.scene("cone/turned 180, outer gain 0", A, 200, [&](S s) {
        cone(s, 0.0f);
        k.v3(s, kPosition, 0, 0, -2);
        k.v3(s, kDirection, 0, 0, -1);
    });
    k.scene("cone/at x 2 facing away, gain 0.5", A, 200, [&](S s) {
        cone(s, 0.25f);
        k.f(s, kGain, 0.5f);
        k.v3(s, kPosition, 2, 0, 0);
        k.v3(s, kDirection, 1, 0, 0);
    });
    // A relative source's direction is in the world's axes, as its position
    // is: pointed at a listener turned to face +x, it is heard whole.
    k.facing(1, 0, 0, 0, 1, 0);
    k.scene("cone/relative at (2, 0, 0), the listener facing +x, pointed at it in the world's axes", A, 200, [&](S s) {
        r.call("_alSourcei", {s, kSourceRelative, 1});
        cone(s, 0.25f);
        k.v3(s, kPosition, 2, 0, 0);
        k.v3(s, kDirection, -1, 0, 0);
    });
    k.reset();

    // Pitch.
    k.scene("pitch/2", A4, 200, [&](S s) { k.f(s, kPitch, 2.0f); });
    // A low pitch played out while the guest asks the source's state every 5
    // ms, heard to its end: a varispeed held the sound's end once its player
    // had handed it the last frame -- some 64 frames of the input, 48 ms at
    // 1/32 -- and a bypass when the source was found played out cut it off.
    auto polled = [&](S s, double) { k.askState(s); };
    k.scene("pitch/0.5, of 0.05 s, its state asked every 5 ms", As, 100, [&](S s) { k.f(s, kPitch, 0.5f); }, polled);
    k.scene("pitch/0.25, of 0.05 s, its state asked every 5 ms", As, 200, [&](S s) { k.f(s, kPitch, 0.25f); }, polled);
    k.scene("pitch/0.1, of 0.02 s, its state asked every 5 ms", At, 200, [&](S s) { k.f(s, kPitch, 0.1f); }, polled);
    // Heard for longer than the sound lasts: the engine's start came 50 to 75
    // ms late through a varispeed at 1/32, and its end is what is compared.
    k.scene("pitch/1/32, of 0.01 s, its state asked every 5 ms", Au, 420, [&](S s) { k.f(s, kPitch, 1.0f / 32); }, polled);
    k.scene("pitch/10, of a 44.1 kHz sound", A4, 46, [&](S s) { k.f(s, kPitch, 10.0f); });
    k.scene("pitch/0, of 0.05 s, heard for 0.6 s", As, 460, [&](S s) { k.f(s, kPitch, 0.0f); });
    k.scene("pitch/20, of a 22050 Hz sound", B8, 46, [&](S s) { k.f(s, kPitch, 20.0f); });
    // A pitch changed while it plays, set before the play: 2, then 1 from
    // 0.05 s and 2 again from 0.25 s (0.1 s of the sound in 0.05, 0.2 in 0.2,
    // the last 0.1 in 0.05: heard 0.3 s, mostly at 1000 Hz).
    k.scene("pitch/2, then 1 from 0.05 s and 2 again from 0.25 s", A4, 300, [&](S s) { k.f(s, kPitch, 2.0f); },
            [&, step = 0](S s, double ms) mutable {
                if (step == 0 && ms >= 50) {
                    step = 1;
                    k.f(s, kPitch, 1.0f);
                } else if (step == 1 && ms >= 250) {
                    step = 2;
                    k.f(s, kPitch, 2.0f);
                }
            });
    // And a first pitch other than one while it plays: the engine's player node
    // was connected to a varispeed then, and handed back from where it stood,
    // a gap of 25 to 45 ms.
    k.scene("pitch/first set to 2 while it plays, 0.1 s in", A4, 250, nullptr, [&, done = false](S s, double ms) mutable {
        if (done || ms < 100) return;
        done = true;
        k.f(s, kPitch, 2.0f);
    });

    // Doppler: a 0.2 s sound ten ahead.
    struct Moving {
        const char* name;
        float source_v, listener_v, factor;
        bool relative = false;
        float x = 0, z = -10, pitch = 1, vx = 0;
        bool longer = false;  // the 0.4 s sound, for one heard in a few ms
    };
    const Moving moving[] = {
        {"the source closing at a tenth of the speed of sound", 34.33f, 0, 1},
        {"the source going away at a tenth", -34.33f, 0, 1},
        {"the listener closing at a tenth", 0, -34.33f, 1},
        {"closing at a tenth, factor 2", 34.33f, 0, 2},
        {"closing faster than sound", 400, 0, 1, false, 0, -10, 1, 0, true},
        {"relative and still, the listener closing at a tenth", 0, -34.33f, 1, true},
        {"closing at a tenth, pitch 1.5", 34.33f, 0, 1, false, 0, -10, 1.5f},
        {"from the right, closing at a tenth", 0, 0, 1, false, 10, 0, 1, -34.33f},
        {"at x 10 moving across", 34.33f, 0, 1, false, 10, 0},
        // Whether macOS's framework holds the shift to 16, as iOS's does: a
        // shift of 100 times a pitch of 0.1.
        {"pitch 0.1, closing at 0.99 of the speed of sound", 0.99f * kSos, 0, 1, false, 0, -10, 0.1f},
    };
    for (const Moving& m : moving) {
        r.call("_alDopplerFactor", {bitsOf(m.factor)});
        k.listener3(kVelocity, 0, 0, m.listener_v);
        k.scene(std::string("doppler/") + m.name, m.longer ? A4 : A, m.longer ? 46 : 200, [&](S s) {
            if (m.relative) r.call("_alSourcei", {s, kSourceRelative, 1});
            k.own(s, 1, 1, 999);
            k.v3(s, kPosition, m.x, 0, m.z);
            k.v3(s, kVelocity, m.vx, 0, m.source_v);
            if (m.pitch != 1) k.f(s, kPitch, m.pitch);
        });
        k.reset();
    }
    r.call("_alDopplerVelocity", {bitsOf(2.0f)});
    k.scene("doppler/closing at a tenth, Doppler velocity 2", A, 200, [&](S s) {
        k.own(s, 1, 1, 999);
        k.v3(s, kPosition, 0, 0, -10);
        k.v3(s, kVelocity, 0, 0, 34.33f);
    });
    r.call("_alDopplerVelocity", {bitsOf(1.0f)});
    k.reset();
    *out = k.lines;
    *overflows = k.overflows;
    twice->insert(twice->end(), k.overflowed_twice.begin(), k.overflowed_twice.end());
    ear.finish();
}

// ---- Apple's 3D mixers rendered offline
//
// No device: the unit is rendered by hand, a mono 1 kHz sine at half of full
// scale in, stereo out, equal-power panning. The old 3D mixer
// (kAudioUnitSubType_3DMixer, '3dmx', macOS only) is what macOS's framework
// renders through -- its pan law and default distance curve are the
// framework's as measured; the spatial mixer (kAudioUnitSubType_SpatialMixer,
// '3dem', iOS's 3D mixer embedded renamed) is the one iOS has.
inline double g_phase = 0;
inline OSStatus offlineInput(void*, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32 frames,
                             AudioBufferList* io) {
    const double step = 2 * M_PI * 1000 / 44100.0;
    for (UInt32 b = 0; b < io->mNumberBuffers; ++b) {
        float* p = static_cast<float*>(io->mBuffers[b].mData);
        for (UInt32 i = 0; i < frames; ++i) p[i] = 0.5f * static_cast<float>(std::sin(g_phase + i * step));
    }
    g_phase += frames * step;
    return noErr;
}

// L and R in dBFS at an azimuth and a distance, or false if the unit is not
// there.
inline bool offline(OSType subtype, float azimuth, float distance, double* l, double* r) {
    AudioComponentDescription d = {kAudioUnitType_Mixer, subtype, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent c = AudioComponentFindNext(nullptr, &d);
    AudioUnit u = nullptr;
    if (!c || AudioComponentInstanceNew(c, &u) != noErr) return false;
    UInt32 one = 1, algorithm = kSpatializationAlgorithm_EqualPowerPanning;
    AudioUnitSetProperty(u, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 0, &one, sizeof one);
    AudioStreamBasicDescription in = {44100, kAudioFormatLinearPCM,
                                      kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                      4, 1, 4, 1, 32, 0};
    AudioStreamBasicDescription outf = in;
    outf.mChannelsPerFrame = 2;
    AURenderCallbackStruct cb = {offlineInput, nullptr};
    bool ok = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &in, sizeof in) == noErr &&
              AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &outf, sizeof outf) == noErr &&
              AudioUnitSetProperty(u, kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, 0, &algorithm,
                                   sizeof algorithm) == noErr &&
              AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) == noErr &&
              AudioUnitInitialize(u) == noErr;
    if (ok) {
        AudioUnitSetParameter(u, 0, kAudioUnitScope_Input, 0, azimuth, 0);  // azimuth
        AudioUnitSetParameter(u, 2, kAudioUnitScope_Input, 0, distance, 0);  // distance
        std::vector<float> L(512), R(512);
        double sl = 0, sr = 0;
        size_t n = 0;
        AudioTimeStamp ts = {};
        ts.mFlags = kAudioTimeStampSampleTimeValid;
        for (int k = 0; k < 60 && ok; ++k) {
            struct {
                AudioBufferList list;
                AudioBuffer second;
            } abl;
            abl.list.mNumberBuffers = 2;
            abl.list.mBuffers[0] = {1, 512 * 4, L.data()};
            abl.list.mBuffers[1] = {1, 512 * 4, R.data()};
            AudioUnitRenderActionFlags flags = 0;
            ts.mSampleTime = k * 512.0;
            ok = AudioUnitRender(u, &flags, &ts, 0, 512, &abl.list) == noErr;
            if (k < 20) continue;  // past the parameters' ramps
            for (int i = 0; i < 512; ++i) {
                sl += L[i] * static_cast<double>(L[i]);
                sr += R[i] * static_cast<double>(R[i]);
                ++n;
            }
        }
        *l = dbOf(sl, n);
        *r = dbOf(sr, n);
        AudioUnitUninitialize(u);
    }
    AudioComponentInstanceDispose(u);
    return ok;
}

inline std::string sides(double l, double r) {
    char b[64];
    snprintf(b, sizeof b, "L %.2f R %.2f", l < -60 ? -999.0 : l, r < -60 ? -999.0 : r);
    return b;
}
inline bool sidesDiffer(double l1, double r1, double l2, double r2) {
    auto one = [](double a, double b) { return !(a < -60 && b < -60) && std::fabs(a - b) > 0.6; };
    return one(l1, l2) || one(r1, r2);
}

// The engine with the iOS pan law, heard at the spatial mixer's test
// azimuths, a source at a radius of one.
// ---- iOS's framework, as its spatial mixer is told
//
// What iOS's OpenAL hands the spatial mixer, as logged in the iOS 27.2
// simulator (every AudioUnit call the framework made, by an interposer, with
// all-zero buffers; docs/audio.md, "What iOS's framework makes heard"): 32
// input buses, bus 0 stereo with stereo pass-through and the rest mono with
// equal-power panning, each 16-bit at the buffer's own rate, the output 44.1
// kHz; per source the azimuth and elevation in the listener's frame in true
// degrees (behind not folded; exactly 90 when the horizontal part is under a
// millionth of the vertical), the distance (the reference distance under
// AL_NONE), the gain in dB (the source's held to one, times the cone),
// AL_MIN_GAIN, AL_MAX_GAIN held to one, the pitch times the specification's
// Doppler shift as the rate (16 closing at or past the speed of sound, 1 for
// stereo), DistanceParams {ref, max, A} with A the inverse formula's
// attenuation at the maximum distance, the model's attenuation curve; and the
// listener's gain as the output's gain in dB. The same unit on a Mac,
// configured so and rendered offline, against the engine's iOS arithmetic.
struct IosScene {
    std::string label;
    bool stereo = false;
    uint32_t rate = 44100;
    float pos[3] = {0, 0, -1};
    bool relative = false;
    float at[3] = {0, 0, -1}, up[3] = {0, 1, 0};
    uint32_t model = kInverseClamped;
    bool own = false;  // distance properties set, to these
    float ref = 1, rolloff = 1, max = 1000;
    float gain = 1, min_gain = 0, max_gain = 1;
    float dir[3] = {0, 0, 0}, inner = 360, outer = 360, outer_gain = 0;
    float pitch = 1, vel[3] = {0, 0, 0}, lvel[3] = {0, 0, 0}, factor = 1;
    float listener = 1;
    // Then set to NaN, which the framework drops (the cone's outer gain) or
    // the mixer refuses (the listener's gain, as the output's): what was set
    // before stays.
    bool outer_gain_then_nan = false, listener_then_nan = false;
    // The azimuth and elevation the simulator's log has the framework hand the
    // mixer, where they are what is compared rather than what the model makes
    // of the listener (NaN: the model's).
    float logged_az = NAN, logged_el = NAN;
};

inline double iosPhase = 0, iosInRate = 44100;
inline OSStatus iosInput(void*, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32 frames,
                         AudioBufferList* io) {
    const double step = 2 * M_PI * 1000 / iosInRate;
    for (UInt32 b = 0; b < io->mNumberBuffers; ++b) {
        int16_t* p = static_cast<int16_t*>(io->mBuffers[b].mData);
        const UInt32 chs = io->mBuffers[b].mNumberChannels;
        for (UInt32 i = 0; i < frames; ++i) {
            const int16_t v = static_cast<int16_t>(std::lrint(0.5 * 32767.0 * std::sin(iosPhase + i * step)));
            for (UInt32 c = 0; c < chs; ++c) p[i * chs + c] = v;
        }
    }
    iosPhase = std::fmod(iosPhase + frames * step, 2 * M_PI);
    return noErr;
}

inline float iosDot(const float* a, const float* b) { return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; }

// The spatial mixer told what iOS's framework tells it for the scene, rendered
// offline: each side in dB against the input, and the rate heard. False if the
// unit would not be set up.
inline bool iosFramework(const IosScene& s, double* l, double* r, double* rate) {
    // What the framework works out.
    float at[3], up[3], right[3] = {s.at[1] * s.up[2] - s.at[2] * s.up[1], s.at[2] * s.up[0] - s.at[0] * s.up[2],
                                    s.at[0] * s.up[1] - s.at[1] * s.up[0]};
    const float al = std::sqrt(iosDot(s.at, s.at)), ul = std::sqrt(iosDot(s.up, s.up)),
                rl = std::sqrt(iosDot(right, right));
    for (int i = 0; i < 3; ++i) {
        at[i] = s.at[i] / al;
        up[i] = s.up[i] / ul;
        right[i] /= rl;
    }
    const float* d = s.pos;  // the listener stands at the origin in every scene
    const float x = iosDot(d, right), y = iosDot(d, up), z = iosDot(d, at);
    float azimuth = x == 0 && z == 0 ? 0.0f : std::atan2(x, z) * 180.0f / static_cast<float>(M_PI);
    // The elevation from the sine of it, its height over its length, in
    // floats: straight up is exactly 90 wherever the length rounds to the
    // height -- a horizontal part up to some 3.5e-4 of it -- and straight down
    // never -90 but -89.9999847 (logged).
    const float len = std::sqrt(x * x + y * y + z * z), sine = len > 0 ? y / len : 0.0f;
    float elevation = sine >= 1.0f    ? 90.0f
                      : sine <= -1.0f ? -89.9999847f
                                      : std::asin(sine) * 180.0f / static_cast<float>(M_PI);
    if (!std::isnan(s.logged_el)) {
        azimuth = s.logged_az;
        elevation = s.logged_el;
    }
    const float distance = s.model == kNoDistance ? s.ref : std::sqrt(iosDot(d, d));
    float cone = 1;
    const float dl = std::sqrt(iosDot(s.dir, s.dir)), tl = std::sqrt(iosDot(d, d));
    if (dl > 0 && tl > 0) {
        const float c = std::max(-1.0f, std::min(1.0f, -iosDot(s.dir, d) / (dl * tl)));
        const float angle = std::acos(c) * 180.0f / static_cast<float>(M_PI);
        cone = angle <= s.inner / 2 ? 1.0f
               : angle >= s.outer / 2 ? s.outer_gain
                                      : 1.0f + (s.outer_gain - 1.0f) * (angle - s.inner / 2) / (s.outer / 2 - s.inner / 2);
    }
    const float g = std::min(1.0f, s.gain) * cone;
    const float gain_db = g > 0 ? std::max(-120.0f, 20.0f * std::log10(g)) : -120.0f;
    // The attenuation at the maximum: 0 where the formula is no number (a NaN
    // reference, rolloff or maximum, logged so), infinity for an infinite
    // maximum.
    Float32 atten = s.max > s.ref ? static_cast<Float32>(20.0 * std::log10((s.ref + s.rolloff * (s.max - s.ref)) / s.ref)) : 0.0f;
    if (std::isnan(atten)) atten = 0.0f;
    MixerDistanceParams dp = {s.ref, s.max, atten};
    const UInt32 curve = s.model == kLinear || s.model == kLinearClamped     ? 3u
                         : s.model == kExponent || s.model == kExponentClamped ? 1u
                                                                                : 2u;
    float shift = 1;
    if (!s.stereo && tl > 0 && s.factor > 0) {
        const float top = 343.3f / s.factor;
        const float vls = std::min(-iosDot(s.lvel, d) / tl, top), vss = std::min(-iosDot(s.vel, d) / tl, top);
        // Held to 16, closing at or past the speed of sound or not (logged).
        shift = vss >= top ? 16.0f : std::min(16.0f, (343.3f - s.factor * vls) / (343.3f - s.factor * vss));
    }
    const float playback = s.pitch * shift;
    // The unit, as the framework sets it up.
    AudioComponentDescription desc = {kAudioUnitType_Mixer, kAudioUnitSubType_SpatialMixer, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    AudioUnit u = nullptr;
    if (!comp || AudioComponentInstanceNew(comp, &u) != noErr) return false;
    const UInt32 bus = s.stereo ? 0 : 1, count = 32;
    bool ok = AudioUnitSetProperty(u, kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 0, &count, sizeof count) == noErr;
    const UInt32 chs = s.stereo ? 2 : 1;
    AudioStreamBasicDescription in = {static_cast<Float64>(s.rate), kAudioFormatLinearPCM,
                                      kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 2 * chs, 1, 2 * chs, chs, 16, 0};
    AudioStreamBasicDescription out = {44100, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                       4, 1, 4, 2, 32, 0};
    ok = ok && AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &out, sizeof out) == noErr;
    ok = ok && AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, bus, &in, sizeof in) == noErr;
    const UInt32 algorithm = s.stereo ? kSpatializationAlgorithm_StereoPassThrough : kSpatializationAlgorithm_EqualPowerPanning;
    ok = ok && AudioUnitSetProperty(u, kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, bus, &algorithm,
                                    sizeof algorithm) == noErr;
    ok = ok && AudioUnitSetProperty(u, kAudioUnitProperty_SpatialMixerAttenuationCurve, kAudioUnitScope_Input, bus, &curve,
                                    sizeof curve) == noErr;
    ok = ok && AudioUnitSetProperty(u, kAudioUnitProperty_SpatialMixerDistanceParams, kAudioUnitScope_Input, bus, &dp,
                                    sizeof dp) == noErr;
    AURenderCallbackStruct cb = {iosInput, nullptr};
    ok = ok && AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, bus, &cb, sizeof cb) == noErr;
    UInt32 most = 4096;
    AudioUnitSetProperty(u, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    ok = ok && AudioUnitInitialize(u) == noErr;
    if (ok) {
        for (UInt32 e = 0; e < count; ++e) AudioUnitSetParameter(u, kSpatialMixerParam_Enable, kAudioUnitScope_Input, e, e == bus ? 1 : 0, 0);
        const std::pair<AudioUnitParameterID, float> params[] = {
            {kSpatialMixerParam_Azimuth, azimuth}, {kSpatialMixerParam_Elevation, elevation},
            {kSpatialMixerParam_Distance, std::min(distance, 10000.0f)}, {kSpatialMixerParam_Gain, gain_db},
            {kSpatialMixerParam_MinGain, s.min_gain}, {kSpatialMixerParam_MaxGain, std::min(1.0f, s.max_gain)},
            {kSpatialMixerParam_PlaybackRate, playback}};
        for (const auto& [id, v] : params) AudioUnitSetParameter(u, id, kAudioUnitScope_Input, bus, v, 0);
        AudioUnitSetParameter(u, kSpatialMixerParam_Gain, kAudioUnitScope_Output, 0, 20.0f * std::log10(s.listener), 0);
        if (s.listener_then_nan) AudioUnitSetParameter(u, kSpatialMixerParam_Gain, kAudioUnitScope_Output, 0, NAN, 0);
        iosPhase = 0;
        iosInRate = s.rate;
        const UInt32 slice = 512;
        std::vector<float> L(slice), R(slice), mono;
        double sl = 0, sr = 0;
        size_t n = 0;
        AudioTimeStamp ts = {};
        ts.mFlags = kAudioTimeStampSampleTimeValid;
        for (int k = 0; k < 64 && ok; ++k) {
            struct {
                AudioBufferList list;
                AudioBuffer second;
            } abl;
            abl.list.mNumberBuffers = 2;
            abl.list.mBuffers[0] = {1, slice * 4, L.data()};
            abl.list.mBuffers[1] = {1, slice * 4, R.data()};
            AudioUnitRenderActionFlags flags = 0;
            ts.mSampleTime = k * static_cast<double>(slice);
            ok = AudioUnitRender(u, &flags, &ts, 0, slice, &abl.list) == noErr;
            if (k < 22) continue;  // past the parameters' ramps
            for (UInt32 i = 0; i < slice; ++i) {
                sl += L[i] * static_cast<double>(L[i]);
                sr += R[i] * static_cast<double>(R[i]);
                mono.push_back(0.5f * (L[i] + R[i]));
                ++n;
            }
        }
        const double ref = 0.5 / std::sqrt(2.0);
        *l = sl > 0 && n ? 20 * std::log10(std::sqrt(sl / n) / ref) : -999;
        *r = sr > 0 && n ? 20 * std::log10(std::sqrt(sr / n) / ref) : -999;
        *rate = dominant(mono, 44100) / 1000.0;
        AudioUnitUninitialize(u);
    }
    AudioComponentInstanceDispose(u);
    return ok;
}

// The scenes: the pan, inside the reference distance, straight up and down,
// each model, AL_MIN_GAIN and AL_MAX_GAIN, the cone, the rate's ends, and the
// listener's gain.
inline std::vector<IosScene> iosScenes() {
    std::vector<IosScene> all;
    auto add = [&](const std::string& label, const std::function<void(IosScene&)>& f) {
        IosScene s;
        s.label = label;
        f(s);
        all.push_back(s);
    };
    auto around = [](IosScene& s, float az, float radius) {
        const float a = az * static_cast<float>(M_PI) / 180;
        s.pos[0] = radius * std::sin(a);
        s.pos[1] = 0;
        s.pos[2] = -radius * std::cos(a);
    };
    for (int az : {0, 15, 30, 45, 90, 135, 180, -30, -120})
        add("pan, azimuth " + std::to_string(az), [&](IosScene& s) { around(s, az, 1); });
    add("pan, azimuth 30 at an elevation of 60", [](IosScene& s) {
        s.pos[0] = 0.25f;
        s.pos[1] = 0.866f;
        s.pos[2] = -0.433f;
    });
    add("pan, relative (1, 0, 0), the listener facing +x", [](IosScene& s) {
        s.relative = true;
        s.pos[0] = 1, s.pos[1] = 0, s.pos[2] = 0;
        s.at[0] = 1, s.at[1] = 0, s.at[2] = 0;
    });
    add("near, azimuth 90 at 0.5 (ref 1)", [&](IosScene& s) { around(s, 90, 0.5f); });
    add("near, azimuth 90 at 0.1 (ref 1)", [&](IosScene& s) { around(s, 90, 0.1f); });
    add("near, azimuth 30 at 0.5 (ref 1)", [&](IosScene& s) { around(s, 30, 0.5f); });
    add("near, azimuth 90 at 1, ref 2", [&](IosScene& s) {
        around(s, 90, 1);
        s.own = true, s.ref = 2, s.rolloff = 1, s.max = 1000;
    });
    add("near, azimuth 90 at 0.5 under AL_NONE", [&](IosScene& s) {
        around(s, 90, 0.5f);
        s.model = kNoDistance;
    });
    add("straight up", [](IosScene& s) { s.pos[0] = 0, s.pos[1] = 2, s.pos[2] = 0; });
    add("straight down", [](IosScene& s) { s.pos[0] = 0, s.pos[1] = -2, s.pos[2] = 0; });
    add("straight up, the horizontal part 4e-4 of the height", [](IosScene& s) {
        s.pos[0] = 0, s.pos[1] = 1, s.pos[2] = -4e-4f;
    });
    add("nearly straight up, the horizontal part 5e-4 of the height", [](IosScene& s) {
        s.pos[0] = 0, s.pos[1] = 1, s.pos[2] = -5e-4f;
    });
    add("straight down, a millionth to the right", [](IosScene& s) {
        s.pos[0] = 1e-6f, s.pos[1] = -1, s.pos[2] = 0;
    });
    // Tilted listeners, a source along their up vector, as logged in the
    // simulator (m13_edges.txt): hard left wherever the framework handed the
    // mixer 90, the azimuth's where it handed it 89.97.
    struct Tilt {
        const char* label;
        float pitch, turn, roll, k, ahead, az, el;  // degrees; the source at k up and k * ahead ahead
    };
    const Tilt tilts[] = {
        {"listener pitched up 30, the source at 3 times its up", 30, 0, 0, 3, 0, 0, 90},
        {"listener pitched up 30, the source at 3 up and 3e-4 of that ahead", 30, 0, 0, 3, 3e-4f, 0, 89.972023f},
        {"listener rolled 20, the source along its up", 0, 0, 20, 1, 0, 0, 90},
        {"listener pitched 30 and turned 40, the source at 3 times its up", 30, 40, 0, 3, 0, -163.293854f, 90},
        {"listener pitched -50, the source along its up", -50, 0, 0, 1, 0, 0, 90},
    };
    // Turned as the simulator's program turned it (m13/edges.cpp): about x by
    // the pitch, then about y by the turn, in floats.
    auto rotate = [](float v[3], float ax, float ay) {
        const float y1 = v[1] * std::cos(ax) - v[2] * std::sin(ax), z1 = v[1] * std::sin(ax) + v[2] * std::cos(ax);
        const float x2 = v[0] * std::cos(ay) + z1 * std::sin(ay), z2 = -v[0] * std::sin(ay) + z1 * std::cos(ay);
        v[0] = x2, v[1] = y1, v[2] = z2;
    };
    for (const Tilt& t : tilts)
        add(t.label, [&t, &rotate](IosScene& s) {
            float at[3] = {0, 0, -1}, up[3] = {0, 1, 0};
            if (t.roll) {
                const float r = t.roll * static_cast<float>(M_PI) / 180;
                up[0] = std::sin(r), up[1] = std::cos(r);
            } else {
                rotate(at, t.pitch * static_cast<float>(M_PI) / 180, t.turn * static_cast<float>(M_PI) / 180);
                rotate(up, t.pitch * static_cast<float>(M_PI) / 180, t.turn * static_cast<float>(M_PI) / 180);
            }
            for (int i = 0; i < 3; ++i) {
                s.at[i] = at[i], s.up[i] = up[i];
                s.pos[i] = t.k * up[i] + t.ahead * t.k * at[i];
            }
            s.logged_az = t.az, s.logged_el = t.el;
        });
    add("straight up of a listener facing +x", [](IosScene& s) {
        s.pos[0] = 0, s.pos[1] = 3, s.pos[2] = 0;
        s.at[0] = 1, s.at[1] = 0, s.at[2] = 0;
    });
    struct M {
        const char* name;
        uint32_t model;
    };
    const M models[] = {{"AL_INVERSE_DISTANCE", kInverse}, {"AL_INVERSE_DISTANCE_CLAMPED", kInverseClamped},
                        {"AL_LINEAR_DISTANCE", kLinear},   {"AL_LINEAR_DISTANCE_CLAMPED", kLinearClamped},
                        {"AL_EXPONENT_DISTANCE", kExponent}, {"AL_EXPONENT_DISTANCE_CLAMPED", kExponentClamped}};
    for (const M& m : models)
        for (float d : {4.0f, 15.0f})
            add(std::string(m.name) + ", ref 2 rolloff 0.5 max 10, at " + (d == 4 ? "4" : "15"), [&, d](IosScene& s) {
                s.model = m.model;
                s.own = true, s.ref = 2, s.rolloff = 0.5f, s.max = 10;
                s.pos[2] = -d;
            });
    add("AL_EXPONENT_DISTANCE, ref 1 rolloff 2 max 20, at 4", [](IosScene& s) {
        s.model = kExponent;
        s.own = true, s.ref = 1, s.rolloff = 2, s.max = 20;
        s.pos[2] = -4;
    });
    add("AL_LINEAR_DISTANCE, ref 1 rolloff 2 max 20, at 15", [](IosScene& s) {
        s.model = kLinear;
        s.own = true, s.ref = 1, s.rolloff = 2, s.max = 20;
        s.pos[2] = -15;
    });
    add("AL_NONE at 15", [](IosScene& s) {
        s.model = kNoDistance;
        s.pos[2] = -15;
    });
    add("the default distance properties, at 4", [](IosScene& s) { s.pos[2] = -4; });
    // A distance past what a float holds: the mixer holds its distance to
    // 10000, and so to the maximum.
    add("ref 1 rolloff 1 max 10, at z -1e20 (a length past a float)", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 10;
        s.pos[2] = -1e20f;
    });
    add("AL_INVERSE_DISTANCE_CLAMPED, a maximum of FLT_MAX, at 10", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 3.4e38f;
        s.pos[2] = -10;
    });
    add("gain 0.1 with AL_MIN_GAIN 0.5", [](IosScene& s) { s.gain = 0.1f, s.min_gain = 0.5f; });
    add("gain 1 with AL_MAX_GAIN 0.25", [](IosScene& s) { s.max_gain = 0.25f; });
    add("AL_MIN_GAIN 0.8 and AL_MAX_GAIN 0.2", [](IosScene& s) { s.min_gain = 0.8f, s.max_gain = 0.2f; });
    add("at an inverse distance of 4 (0.25) with AL_MIN_GAIN 0.5", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.min_gain = 0.5f;
        s.pos[2] = -4;
    });
    add("stereo, gain 0.1 with AL_MIN_GAIN 0.5", [](IosScene& s) {
        s.stereo = true;
        s.gain = 0.1f, s.min_gain = 0.5f;
    });
    add("stereo at x 10, AL_MAX_GAIN 0.25", [](IosScene& s) {
        s.stereo = true;
        s.pos[0] = 10, s.pos[2] = 0;
        s.max_gain = 0.25f;
    });
    auto coned = [](IosScene& s, float turned) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.pos[2] = -2;
        const float a = turned * static_cast<float>(M_PI) / 180;
        s.dir[0] = std::sin(a), s.dir[1] = 0, s.dir[2] = std::cos(a);
        s.inner = 60, s.outer = 120, s.outer_gain = 0.25f;
    };
    add("cone turned 45", [&](IosScene& s) { coned(s, 45); });
    add("cone turned 180", [&](IosScene& s) { coned(s, 180); });
    add("pitch 0", [](IosScene& s) { s.pitch = 0; });
    add("pitch 0.05", [](IosScene& s) { s.pitch = 0.05f; });
    add("pitch 2", [](IosScene& s) { s.pitch = 2; });
    add("pitch 20", [](IosScene& s) { s.pitch = 20; });
    add("pitch 15, of a 22050 Hz sound", [](IosScene& s) {
        s.rate = 22050;
        s.pitch = 15;
    });
    add("closing at a tenth of the speed of sound", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.pos[2] = -10;
        s.vel[2] = 34.33f;
    });
    add("closing faster than sound", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.pos[2] = -10;
        s.vel[2] = 400;
    });
    // At the speed of sound over a Doppler factor of 5.1 exactly, where the
    // speed less the factor times that is 3e-5 in floats, not 0: the
    // framework's 16, times the pitch.
    add("pitch 0.5, closing at the speed of sound over a Doppler factor of 5.1", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.pos[2] = -1;
        s.factor = 5.1f;
        s.vel[2] = 343.3f / 5.1f;
        s.pitch = 0.5f;
    });
    // The shift held to 16 short of the speed of sound too (logged: 0.9 of it
    // is handed on at 10 times the pitch, 0.99 at 16 times).
    for (float fraction : {0.9f, 0.99f})
        for (float pitch : {0.5f, 0.1f}) {
            char label[96];
            snprintf(label, sizeof label, "pitch %g, closing at %g of the speed of sound", pitch, fraction);
            add(label, [fraction, pitch](IosScene& s) {
                s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
                s.pos[2] = -10;
                s.vel[2] = fraction * 343.3f;
                s.pitch = pitch;
            });
        }
    // The listener closing too: the shift held to 16, not the source's speed
    // held short of the speed of sound (logged: 0.9 and 0.9 is 4 at a pitch
    // of 0.25, as 0.5 and 0.95 is, where the source held to 15/16 of it would
    // be shifts of 19 and 24, 4.75 and 6).
    for (const auto& [listener, source] : {std::pair{0.9f, 0.9f}, std::pair{0.5f, 0.95f}}) {
        char label[96];
        snprintf(label, sizeof label, "pitch 0.25, the listener closing at %g of the speed of sound, the source at %g",
                 listener, source);
        add(label, [listener = listener, source = source](IosScene& s) {
            s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
            s.pos[2] = -10;
            s.vel[2] = source * 343.3f;
            s.lvel[2] = -listener * 343.3f;
            s.pitch = 0.25f;
        });
    }
    add("pitch 0.5, going away faster than sound", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.pos[2] = -10;
        s.vel[2] = -400;
        s.pitch = 0.5f;
    });
    add("stereo, pitch 20", [](IosScene& s) {
        s.stereo = true;
        s.pitch = 20;
    });
    add("stereo, closing at a tenth", [](IosScene& s) {
        s.stereo = true;
        s.pos[2] = -10;
        s.vel[2] = 34.33f;
    });
    add("the listener's gain 0.5", [](IosScene& s) { s.listener = 0.5f; });
    // NaN and infinity, as the simulator's log has the framework hand them
    // on: a NaN rate, AL_MIN_GAIN or AL_MAX_GAIN, and a NaN or infinite
    // listener's gain, refused by the mixer, what was there before staying; a
    // NaN cone outer gain dropped by the framework; a NaN reference, rolloff
    // or maximum handed on with an attenuation of 0, an infinite maximum with
    // an infinite one. (A NaN gain, or a NaN cone angle outside the cone, is
    // no gain set at all, as a gain of 0 is: not copied, see docs/audio.md.)
    auto at4 = [](IosScene& s) {
        s.own = true;
        s.pos[2] = -4;
    };
    add("a reference distance of NaN, at 4", [&](IosScene& s) { at4(s); s.ref = NAN; });
    add("a rolloff of NaN, at 4", [&](IosScene& s) { at4(s); s.rolloff = NAN; });
    add("a maximum distance of NaN, at 4", [&](IosScene& s) { at4(s); s.max = NAN; });
    add("a maximum distance of infinity, at 4", [&](IosScene& s) { at4(s); s.max = INFINITY; });
    add("AL_LINEAR_DISTANCE, a maximum distance of NaN, at 4", [&](IosScene& s) { at4(s); s.model = kLinear; s.max = NAN; });
    add("AL_EXPONENT_DISTANCE, a reference distance of NaN, at 4", [&](IosScene& s) { at4(s); s.model = kExponent; s.ref = NAN; });
    add("pitch NaN", [](IosScene& s) { s.pitch = NAN; });
    add("pitch infinity", [](IosScene& s) { s.pitch = INFINITY; });
    add("pitch 1e38", [](IosScene& s) { s.pitch = 1e38f; });
    add("AL_MIN_GAIN NaN, gain 0.1", [](IosScene& s) { s.min_gain = NAN; s.gain = 0.1f; });
    add("AL_MAX_GAIN NaN", [](IosScene& s) { s.max_gain = NAN; });
    add("cone outer gain 0.25 and then NaN, turned 180", [&](IosScene& s) {
        coned(s, 180);
        s.outer_gain_then_nan = true;
    });
    add("the listener's gain 0.5 and then NaN", [](IosScene& s) {
        s.listener = 0.5f;
        s.listener_then_nan = true;
    });
    add("a Doppler factor of NaN, closing at a tenth", [](IosScene& s) {
        s.own = true, s.ref = 1, s.rolloff = 1, s.max = 999;
        s.pos[2] = -10;
        s.vel[2] = 34.33f;
        s.factor = NAN;
    });
    return all;
}

// The engine's iOS arithmetic for each scene: set up through the bridge as a
// guest sets it up, nothing played, and asked what it would be heard as.
struct IosLine {
    std::string label;
    double fl, fr, frate, el, er, erate;
    bool ok;
};
inline std::vector<IosLine> iosArithmetic(Interpreter& cpu, GuestMemory& memory) {
    std::vector<IosLine> lines;
    void* pool = objc_autoreleasePoolPush();
    {
        Run r(cpu, memory, true);
        r.dev = r.call("_alcOpenDevice", {0});
        r.ctx = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcMakeContextCurrent", {r.ctx});
        alengine::SetIOSLawForTesting(1);
        const uint32_t mono44 = sine(r, "m44", kMono16, 0.05, 44100, 1000);
        const uint32_t mono22 = sine(r, "m22", kMono16, 0.05, 22050, 1000);
        const uint32_t st44 = sine(r, "s44", kStereo16, 0.05, 44100, 1000, 1000);
        auto f = [&](uint32_t s, uint32_t p, float v) { r.call("_alSourcef", {s, p, bitsOf(v)}); };
        auto v3 = [&](uint32_t s, uint32_t p, const float* v) {
            r.call("_alSource3f", {s, p, bitsOf(v[0]), bitsOf(v[1]), bitsOf(v[2])});
        };
        for (const IosScene& sc : iosScenes()) {
            const float o[6] = {sc.at[0], sc.at[1], sc.at[2], sc.up[0], sc.up[1], sc.up[2]};
            for (int i = 0; i < 6; ++i) r.memory_.write<uint32_t>(kArgs + 4 * i, bitsOf(o[i]));
            r.call("_alListenerfv", {kOrientation, kArgs});
            r.call("_alListener3f", {kVelocity, bitsOf(sc.lvel[0]), bitsOf(sc.lvel[1]), bitsOf(sc.lvel[2])});
            r.call("_alListenerf", {kGain, bitsOf(sc.listener)});
            if (sc.listener_then_nan) r.call("_alListenerf", {kGain, bitsOf(NAN)});
            r.call("_alDistanceModel", {sc.model});
            r.call("_alDopplerFactor", {bitsOf(sc.factor)});
            const uint32_t s = r.genSource();
            r.call("_alSourcei", {s, kBuffer, sc.stereo ? st44 : sc.rate == 22050 ? mono22 : mono44});
            if (sc.relative) r.call("_alSourcei", {s, kSourceRelative, 1});
            if (sc.own) {
                f(s, kRefDistance, sc.ref);
                f(s, kRolloff, sc.rolloff);
                f(s, kMaxDistance, sc.max);
            }
            v3(s, kPosition, sc.pos);
            v3(s, kVelocity, sc.vel);
            v3(s, kDirection, sc.dir);
            f(s, kConeInner, sc.inner);
            f(s, kConeOuter, sc.outer);
            f(s, kConeOuterGain, sc.outer_gain);
            if (sc.outer_gain_then_nan) f(s, kConeOuterGain, NAN);
            f(s, kMinGain, sc.min_gain);
            f(s, kMaxGain, sc.max_gain);
            f(s, kGain, sc.gain);
            f(s, kPitch, sc.pitch);
            r.quiet();
            float el = 0, er = 0, erate = 0;
            alengine::HeardForTesting(s, &el, &er, &erate);
            IosLine line{sc.label, 0, 0, 0, el > 0 ? 20 * std::log10(el) : -999.0, er > 0 ? 20 * std::log10(er) : -999.0, erate, false};
            line.ok = iosFramework(sc, &line.fl, &line.fr, &line.frate);
            lines.push_back(line);
            r.drop(s);
        }
        alengine::SetIOSLawForTesting(-1);
    }
    objc_autoreleasePoolPop(pool);
    return lines;
}

inline std::vector<Line> iosLaw(Interpreter& cpu, GuestMemory& memory, const std::vector<int>& azimuths) {
    std::vector<Line> lines;
    void* pool = objc_autoreleasePoolPush();
    {
        Run r(cpu, memory, true);
        Ear ear;
        r.dev = r.call("_alcOpenDevice", {0});
        r.ctx = r.call("_alcCreateContext", {r.dev, 0});
        r.call("_alcMakeContextCurrent", {r.ctx});
        r.call("_alListenerf", {kGain, bitsOf(1.0f)});
        const uint32_t a = sine(r, "A", kMono16, 0.2, 44100, 1000);
        ear.init(true);
        alengine::SetIOSLawForTesting(1);
        Script k(r, ear, nullptr);
        for (int az : azimuths) {
            const float x = az * static_cast<float>(M_PI) / 180;
            k.scene(std::to_string(az), a, 200, [&, x](uint32_t s) { k.v3(s, kPosition, std::sin(x), 0, -std::cos(x)); });
        }
        alengine::SetIOSLawForTesting(-1);
        ear.finish();
        lines = k.lines;
    }
    objc_autoreleasePoolPop(pool);
    return lines;
}

// The script on both backends, each through an AlBridge of its own, the
// framework first; or only the scenes named.
struct Both {
    std::vector<Line> fw, eng;
    bool usable = false;
    int overflows = 0;
    std::vector<std::string> twice;  // scenes the capturer overflowed in when heard again too
    double mixer_rate = 0;
    unsigned quality = 0;
};
inline Both runBoth(Interpreter& cpu, GuestMemory& memory, const std::set<std::string>* only) {
    Both both;
    bool ok[2] = {false, false};
    for (int engine = 0; engine < 2; ++engine) {
        void* pool = objc_autoreleasePoolPush();
        {
            Run r(cpu, memory, engine != 0);
            Ear ear;
            ear.engine = engine != 0;
            int overflows = 0;
            script(r, ear, engine ? &both.eng : &both.fw, &ok[engine], &overflows, &both.twice, only);
            both.overflows += overflows;
            if (!engine) {
                auto quality = reinterpret_cast<ALint (*)()>(alcGetProcAddress(nullptr, "alcMacOSXGetRenderingQuality"));
                both.mixer_rate = ear.rate;
                both.quality = quality ? static_cast<unsigned>(quality()) : 0u;
            }
        }
        objc_autoreleasePoolPop(pool);
    }
    both.usable = ok[0] && ok[1];
    return both;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader) {
    printf("\n== OpenAL: what the framework and the engine backend make heard\n");
    if (ios32::guestAudioMuted()) {
        printf("  refused: the guest's audio is muted here (IOS32_MUTE or IOS32_CRAWL), and nothing would be heard\n");
        return 2;
    }
    if (!inaudible()) {
        printf("  refused: this process could not be made inaudible, so nothing is played\n");
        return 3;
    }
    std::string err;
    if (!memory.mapRange(aldiff::kBase, aldiff::kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(aldiff::kBase), 0, aldiff::kSpan);
    Interpreter cpu(img, memory, loader);
    Both both = runBoth(cpu, memory, nullptr);
    printf("  the framework: mixer rate %g, rendering quality %#x (iOS's default is the same, the\n"
           "  equal-power one; see docs/audio.md)\n",
           both.mixer_rate, both.quality);
    if (!both.usable) {
        printf("  the framework's capturer or the engine's tap is not there\n");
        return 1;
    }
    if (both.fw.size() != both.eng.size()) {
        printf("  the two runs heard %zu and %zu scenes\n", both.fw.size(), both.eng.size());
        return 1;
    }
    // A scene that differs is heard once more on both, and the second hearing
    // is the one shown: a machine busy at the wrong moment is not a
    // difference, and one that is differs twice.
    std::set<std::string> again;
    for (size_t i = 0; i < both.fw.size(); ++i)
        if (!differs(both.fw[i].heard, both.eng[i].heard).empty()) again.insert(both.fw[i].label);
    int overflows = both.overflows;
    std::vector<std::string> twice = both.twice;
    if (!again.empty()) {
        const Both second = runBoth(cpu, memory, &again);
        overflows += second.overflows;
        twice.insert(twice.end(), second.twice.begin(), second.twice.end());
        for (size_t j = 0; j < second.fw.size() && j < second.eng.size(); ++j)
            for (size_t i = 0; i < both.fw.size(); ++i)
                if (both.fw[i].label == second.fw[j].label) {
                    both.fw[i] = second.fw[j];
                    both.eng[i] = second.eng[j];
                }
    }
    printf("  silence: ProcessIsAudible reads %u after both\n", audible());
    printf("  heard again: %zu scenes that differed the first time; the capturer overflowed %d times\n", again.size(),
           overflows);
    for (const std::string& label : twice) printf("  overflowed twice: %s\n", label.c_str());
    // The first scene, heard while the process is inaudible: the capturer and
    // the tap hear the mix all the same.
    printf("  silence: while inaudible the framework's capturer heard %s and the engine's tap %s\n",
           both.fw[0].heard.any ? "the sound" : "NOTHING", both.eng[0].heard.any ? "the sound" : "NOTHING");
    size_t diffs = 0;
    for (size_t i = 0; i < both.fw.size(); ++i) {
        const std::string why = differs(both.fw[i].heard, both.eng[i].heard);
        if (!why.empty()) ++diffs;
        printf("  %s: fw=%s | eng=%s%s\n", both.fw[i].label.c_str(), show(both.fw[i].heard).c_str(),
               show(both.eng[i].heard).c_str(), why.empty() ? "" : ("  DIFF(" + why.substr(1) + ")").c_str());
    }
    printf("== %zu scenes, %zu DIFF\n", both.fw.size(), diffs);
    // Where each backend starts a source, over every scene heard on both: the
    // median onset after the play, in ms.
    std::vector<double> fo, eo;
    for (size_t i = 0; i < both.fw.size(); ++i)
        if (both.fw[i].heard.any && both.eng[i].heard.any) {
            fo.push_back(both.fw[i].heard.onset);
            eo.push_back(both.eng[i].heard.onset);
        }
    auto median = [](std::vector<double> v) {
        if (v.empty()) return -1.0;
        std::sort(v.begin(), v.end());
        return v[v.size() / 2];
    };
    printf("== the onset after the play, the median of %zu scenes: fw %.1f ms, eng %.1f ms\n", fo.size(), median(fo),
           median(eo));

    // The framework against the old 3D mixer rendered offline: the same pan
    // law and the same default distance curve, so that is what it renders
    // through on macOS.
    printf("\n== Apple's 3D mixers rendered offline\n");
    std::map<std::string, const Heard*> by;
    for (const Line& l : both.fw) by[l.label] = &l.heard;
    size_t mixer_diffs = 0;
    for (int az : {30, 90, 135}) {
        double l = 0, r = 0;
        const auto it = by.find("pan/azimuth " + std::to_string(az));
        if (it == by.end() || !offline(0x33646d78, static_cast<float>(az), 1, &l, &r)) continue;
        const bool d = sidesDiffer(l, r, it->second->l, it->second->r);
        mixer_diffs += d;
        printf("  mixer/azimuth %d: 3dmx=%s | fw=%s%s\n", az, sides(l, r).c_str(), sides(it->second->l, it->second->r).c_str(),
               d ? "  DIFF" : "");
    }
    {
        double l = 0, r = 0;
        const auto it = by.find("distance/the default properties, at 4");
        if (it != by.end() && offline(0x33646d78, 0, 4, &l, &r)) {
            const bool d = sidesDiffer(l, r, it->second->l, it->second->r);
            mixer_diffs += d;
            printf("  mixer/the default distance properties, at 4: 3dmx=%s | fw=%s%s\n", sides(l, r).c_str(),
                   sides(it->second->l, it->second->r).c_str(), d ? "  DIFF" : "");
        }
    }
    // The engine's iOS law, heard through its tap, against the spatial mixer
    // at those azimuths: the iOS framework is not here to hear, so its mixer
    // is.
    const std::vector<int> azimuths = {15, 45, 150};
    const std::vector<Line> ios = iosLaw(cpu, memory, azimuths);
    for (const Line& line : ios) {
        double l = 0, r = 0;
        if (!offline(0x3364656d, static_cast<float>(atoi(line.label.c_str())), 1, &l, &r)) continue;
        const bool d = sidesDiffer(l, r, line.heard.l, line.heard.r);
        mixer_diffs += d;
        printf("  ios law/azimuth %s: 3dem=%s | eng=%s%s\n", line.label.c_str(), sides(l, r).c_str(),
               sides(line.heard.l, line.heard.r).c_str(), d ? "  DIFF" : "");
    }
    printf("== %zu mixer DIFF\n", mixer_diffs);

    // And the engine's iOS arithmetic, scene by scene, against the spatial
    // mixer told what iOS's framework tells it.
    printf("\n== iOS's framework, as its spatial mixer is told, against the engine's iOS law\n");
    size_t ios_diffs = 0;
    for (const IosLine& x : iosArithmetic(cpu, memory)) {
        const bool d = !x.ok || sidesDiffer(x.fl, x.fr, x.el, x.er) ||
                       std::fabs(x.frate - x.erate) > 0.01 * std::max(x.frate, 0.1);
        ios_diffs += d;
        printf("  ios/%s: 3dem=%s rate %.3f | eng=%s rate %.3f%s\n", x.label.c_str(), sides(x.fl, x.fr).c_str(), x.frate,
               sides(x.el, x.er).c_str(), x.erate, d ? "  DIFF" : "");
    }
    printf("== %zu ios DIFF\n", ios_diffs);
    printf("  silence: ProcessIsAudible reads %u at the end\n", audible());
    fflush(stdout);
    return 0;
}

}  // namespace alsound

#pragma clang diagnostic pop

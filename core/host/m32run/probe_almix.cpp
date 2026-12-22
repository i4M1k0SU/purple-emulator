// Part of core/host/m32run.cpp: `m32run IMAGE --classes 0 --almix`, the
// AVAudioEngine OpenAL backend's host path rendered offline and read sample for
// sample.
//
// The engine mixes every playing source in a mixer of its own
// (rust/crates/ios32-almix), rendered by one AVAudioSourceNode connected
// straight to the engine's output. Here the engine is made in AVAudioEngine's
// offline manual rendering mode (alengine::SetManualRenderingForTesting), so
// nothing reaches a device -- every frame is rendered on this thread, when the
// probe asks, through the engine's own graph -- and what the guest's calls make
// of it, through the bridge, can be held to the frame: a sound at the output's
// rate is its own samples from the first frame of the render after its play; an
// offset is where the mixer is, a render's frames on each time; a loop wraps on
// its sample; a queue counts each buffer processed the render its end is
// passed in, and a looping queue goes round whole; a queue of mixed formats
// plays every buffer at the first's rate, each in its own channels; a play is
// not ramped in; a stop, a pause, a resume, a delete, a restart, a seek told
// with a stop or a pause, and the engine stopped and started again by a change
// of configuration leave no step larger than the sound's own; a play with no
// voice free leaves the source as it was. All at 512, 1024 and 2048 frames a
// render: a phone's IO period
// is 1024 frames at 48 kHz (21.3 ms, measured on one), and the onset and the
// offsets are to hold there too.
//
// Each line is `almix/FRAMES/LABEL: ANSWER`. tests/checks/audio.py's
// check_the_engine_renders_offline_sample_for_sample holds every answer.
namespace almix {

using namespace aldiff;

constexpr double kRate = 48000.0;

struct Offline {
    Run& r;
    unsigned block;
    std::vector<float> l, rr;
    bool ok = true;
    // `renders` renders of `block` frames, appended.
    void render(int renders = 1) {
        for (int k = 0; k < renders; ++k) {
            std::vector<float> a(block), b(block);
            if (!alengine::RenderForTesting(block, a.data(), b.data())) ok = false;
            l.insert(l.end(), a.begin(), a.end());
            rr.insert(rr.end(), b.begin(), b.end());
        }
    }
    void clear() {
        l.clear();
        rr.clear();
    }
};

// A sound filled from `samples` (interleaved for stereo), 16-bit, at `rate`.
inline uint32_t sound16(Run& r, const std::vector<int16_t>& samples, int channels, uint32_t rate) {
    const uint32_t b = r.genBuffer("S");
    memcpy(r.memory_.host(kPcm), samples.data(), samples.size() * 2);
    r.call("_alBufferData", {b, channels == 2 ? kStereo16 : kMono16, kPcm, uint32_t(samples.size() * 2), rate});
    memset(r.memory_.host(kPcm), 0, samples.size() * 2);
    r.quiet();
    return b;
}

// Distinct values, so that a frame says which it is.
inline std::vector<int16_t> marked(size_t frames, int channels, int seed) {
    std::vector<int16_t> v(frames * channels);
    for (size_t i = 0; i < v.size(); ++i) v[i] = int16_t(((i * 37 + seed * 1009) % 30000) + 100);
    return v;
}

inline std::vector<int16_t> sine(size_t frames, double freq, double phase = 0) {
    std::vector<int16_t> v(frames * 2);
    for (size_t i = 0; i < frames; ++i)
        v[2 * i] = v[2 * i + 1] = int16_t(std::lrint(16383.0 * std::sin(2 * M_PI * freq * i / kRate + phase)));
    return v;
}

// Whether `lr` from frame `at` is `want` (stereo, interleaved) scaled by
// `gain` -- exactly -- and how far it is.
inline std::string compare(const Offline& o, size_t at, const std::vector<int16_t>& want, size_t frames,
                           size_t from = 0, float gain = 1.0f) {
    for (size_t j = 0; j < frames; ++j) {
        const float l = gain * (want[2 * (from + j)] / 32768.0f), r = gain * (want[2 * (from + j) + 1] / 32768.0f);
        if (at + j >= o.l.size()) return "short at frame " + std::to_string(j);
        if (o.l[at + j] != l || o.rr[at + j] != r) {
            char b[120];
            snprintf(b, sizeof b, "differs at frame %zu: %.6f %.6f for %.6f %.6f", j, o.l[at + j], o.rr[at + j], l, r);
            return b;
        }
    }
    return "exact";
}

inline long firstHeard(const std::vector<float>& x, size_t from = 0) {
    for (size_t i = from; i < x.size(); ++i)
        if (x[i] != 0.0f) return static_cast<long>(i - from);
    return -1;
}

inline float largestStep(const std::vector<float>& x, size_t from, size_t to) {
    float m = 0;
    for (size_t i = from + 1; i < to && i < x.size(); ++i) m = std::max(m, std::fabs(x[i] - x[i - 1]));
    return m;
}

inline uint32_t sampleOffset(Run& r, uint32_t s) { return r.geti(s, 0x1025); }

// The largest step from `from` on, counting the silence before `from` as a
// frame: what a sound coming back after nothing was rendered starts from.
inline float stepFromSilence(const std::vector<float>& x, size_t from) {
    return from < x.size() ? std::max(std::fabs(x[from]), largestStep(x, from, x.size())) : 0.0f;
}

inline void scenes(Interpreter& cpu, GuestMemory& memory, unsigned block) {
    const std::string k = "  almix/" + std::to_string(block) + "/";
    Run r(cpu, memory, true);
    if (!alengine::SetManualRenderingForTesting(kRate, block)) {
        printf("%sthe engine would not render offline\n", k.c_str());
        return;
    }
    r.dev = r.call("_alcOpenDevice", {0});
    r.ctx = r.call("_alcCreateContext", {r.dev, 0});
    r.call("_alcMakeContextCurrent", {r.ctx});
    Offline o{r, block, {}, {}};
    const uint32_t s = r.genSource();
    o.render(2);
    printf("%sthe engine renders offline: %s\n", k.c_str(), o.ok ? "yes" : "no");

    // A stereo sound at the output's rate, its gain one: its own samples, from
    // the first frame of the render after its play.
    {
        const std::vector<int16_t> x = marked(5000, 2, 1);
        const uint32_t b = sound16(r, x, 2, 48000);
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcePlay", {s});
        o.clear();
        o.render(1);
        printf("%sthe onset, the first frame heard of the render after the play: %ld\n", k.c_str(), firstHeard(o.l));
        o.render((int)(5000 / block) + 2);
        printf("%sa stereo 16-bit sound at the output's rate: %s, then %s\n", k.c_str(),
               compare(o, 0, x, 5000).c_str(), firstHeard(o.l, 5000) < 0 ? "silence" : "more");
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        r.dropBuffer(b);
    }
    // The offsets: where the mixer is, a render's frames on each render -- at
    // the output's rate and at half of it.
    for (uint32_t rate : {48000u, 24000u}) {
        const uint32_t b = sound16(r, marked(24000, 2, 2), 2, rate);
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcePlay", {s});
        std::string got;
        const uint32_t before = sampleOffset(r, s);
        bool exact = before == 0;
        for (int n = 1; n <= 8; ++n) {
            o.render(1);
            const uint32_t at = sampleOffset(r, s);
            if (at != n * block * rate / 48000) exact = false;
        }
        printf("%sAL_SAMPLE_OFFSET after each render, a sound at %u: %s\n", k.c_str(), rate,
               exact ? "a render's frames on each time, exactly" : "not exact");
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        r.dropBuffer(b);
    }
    // A looping sound wraps on its sample, and its offset goes round with it.
    {
        const std::vector<int16_t> x = marked(1000, 2, 3);
        const uint32_t b = sound16(r, x, 2, 48000);
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcei", {s, 0x1007, 1});
        r.call("_alSourcePlay", {s});
        o.clear();
        std::string wrap = "exact";
        bool offsets = true;
        for (int n = 1; n <= 6; ++n) {
            o.render(1);
            if (sampleOffset(r, s) != (n * block) % 1000) offsets = false;
        }
        for (size_t j = 0; j < o.l.size() && wrap == "exact"; ++j)
            if (o.l[j] != x[2 * (j % 1000)] / 32768.0f || o.rr[j] != x[2 * (j % 1000) + 1] / 32768.0f)
                wrap = "differs at frame " + std::to_string(j);
        printf("%sa looping sound: %s; its offset %s\n", k.c_str(), wrap.c_str(),
               offsets ? "goes round with it, exactly" : "does not");
        r.call("_alSourcei", {s, 0x1007, 0});
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        r.dropBuffer(b);
    }
    // A stream: each buffer processed in the render its end is passed in --
    // 2048 frames each, so that at every size of render an end falls on a
    // render's last frame too -- and the stream stopped once the last is.
    {
        std::vector<uint32_t> bufs;
        std::vector<std::vector<int16_t>> xs;
        for (int i = 0; i < 4; ++i) {
            xs.push_back(marked(2048, 2, 10 + i));
            bufs.push_back(sound16(r, xs.back(), 2, 48000));
        }
        r.queue(s, {bufs[0], bufs[1], bufs[2], bufs[3]});
        r.call("_alSourcePlay", {s});
        o.clear();
        bool processed = true;
        size_t rendered = 0;
        while (rendered < 4 * 2048 + block) {
            o.render(1);
            rendered += block;
            const uint32_t p = r.geti(s, kProcessed);
            if (p != std::min<size_t>(4, rendered / 2048)) processed = false;
        }
        std::string sound = "exact";
        for (int i = 0; i < 4 && sound == "exact"; ++i) sound = compare(o, 2048 * i, xs[i], 2048);
        printf("%sa stream of four: %s; each processed the render its end is passed in: %s; then %s\n", k.c_str(),
               sound.c_str(), processed ? "yes" : "no", stateName(r.geti(s, kSourceState)).c_str());
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        // A looping queue goes round whole, its processed count back to 0 at
        // each lap's head, its offset within the lap.
        const uint32_t a = sound16(r, marked(300, 2, 20), 2, 48000), c = sound16(r, marked(500, 2, 21), 2, 48000),
                       d = sound16(r, marked(700, 2, 22), 2, 48000);
        r.queue(s, {a, c, d});
        r.call("_alSourcei", {s, 0x1007, 1});
        r.call("_alSourcePlay", {s});
        bool laps = true;
        for (int n = 1; n <= 7; ++n) {
            o.render(1);
            const size_t at = (n * block) % 1500;
            const uint32_t p = r.geti(s, kProcessed), off = sampleOffset(r, s);
            const uint32_t want = at >= 800 ? 2 : at >= 300 ? 1 : 0;
            if (p != want || off != at) laps = false;
        }
        printf("%sa looping queue: goes round whole, processed and offset within the lap: %s\n", k.c_str(),
               laps ? "yes" : "no");
        r.call("_alSourcei", {s, 0x1007, 0});
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        for (uint32_t b : bufs) r.dropBuffer(b);
        for (uint32_t b : {a, c, d}) r.dropBuffer(b);
    }
    // A queue of mixed formats: every buffer at the first's rate (both
    // frameworks do so), each in its own channels; a mono source's gains,
    // centred, the first buffer being mono.
    {
        const std::vector<int16_t> m = marked(400, 1, 30), st = marked(300, 2, 31);
        const uint32_t a = sound16(r, m, 1, 48000), b = sound16(r, st, 2, 24000);
        const uint32_t e = r.genBuffer("E");
        uint8_t* p = r.memory_.host(kPcm);
        for (int i = 0; i < 200; ++i) p[i] = uint8_t(64 + i % 128);
        r.call("_alBufferData", {e, kMono8, kPcm, 200, 12000});
        memset(p, 0, 200);
        r.queue(s, {a, b, e});
        r.call("_alSourcePlay", {s});
        o.clear();
        o.render((int)(900 / block) + 2);
        const float g = std::cos((0.0f + 1.0f) * (float)M_PI / 4.0f);
        std::string got = "exact";
        for (size_t j = 0; j < 900 && got == "exact"; ++j) {
            float l, rr;
            if (j < 400) l = rr = g * (m[j] / 32768.0f);
            else if (j < 700) l = g * (st[2 * (j - 400)] / 32768.0f), rr = g * (st[2 * (j - 400) + 1] / 32768.0f);
            else l = rr = g * ((float(64 + (j - 700) % 128) - 128.0f) / 128.0f);
            if (std::fabs(o.l[j] - l) > 1e-6f || std::fabs(o.rr[j] - rr) > 1e-6f) got = "differs at frame " + std::to_string(j);
        }
        printf("%sa queue of mono 16-bit at 48000, stereo 16-bit at 24000 and mono 8-bit at 12000: %s; then %s\n",
               k.c_str(), got.c_str(), firstHeard(o.l, 900) < 0 ? "silence" : "more");
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        for (uint32_t x : {a, b, e}) r.dropBuffer(x);
    }
    // No click: a sine's largest step against what a stop, a pause, a resume,
    // a restart and a delete leave.
    {
        const std::vector<int16_t> x = sine(48000, 1000);
        const uint32_t b = sound16(r, x, 2, 48000);
        std::vector<float> own(x.size() / 2);
        for (size_t i = 0; i < own.size(); ++i) own[i] = x[2 * i] / 32768.0f;
        const float step = largestStep(own, 0, own.size());
        auto around = [&](const char* what, auto&& act) {
            r.call("_alSourcei", {s, kBuffer, b});
            r.call("_alSourcePlay", {s});
            o.clear();
            o.render(2);
            const size_t at = o.l.size();
            act();
            o.render(2);
            const float got = largestStep(o.l, at - 8, o.l.size());
            r.call("_alSourceStop", {s});
            o.render(1);
            printf("%s%s: %s\n", k.c_str(), what,
                   got <= step * 1.02f ? "no step larger than the sine's own" : ("a step of " + std::to_string(got)).c_str());
        };
        // A play is not ramped in: its first frame is the sound's own, at full
        // level, as the framework's is -- shown with a cosine, which starts at
        // its peak.
        {
            const std::vector<int16_t> c = sine(4800, 1000, M_PI / 2);
            const uint32_t cb = sound16(r, c, 2, 48000);
            r.call("_alSourcei", {s, kBuffer, cb});
            r.call("_alSourcePlay", {s});
            o.clear();
            o.render(1);
            printf("%sthe start of a cosine: %s\n", k.c_str(),
                   o.l[0] == c[0] / 32768.0f ? "its first frame at full level, not ramped" : "ramped");
            r.call("_alSourceStop", {s});
            o.render(1);
            r.call("_alSourcei", {s, kBuffer, 0});
            r.dropBuffer(cb);
        }
        around("a stop mid-sine", [&] { r.call("_alSourceStop", {s}); });
        around("a pause mid-sine", [&] { r.call("_alSourcePause", {s}); });
        // A resume: played, paused -- fallen silent over the fade -- and
        // played again, on from where it paused.
        {
            r.call("_alSourcei", {s, kBuffer, b});
            r.call("_alSourcePlay", {s});
            o.clear();
            o.render(2);
            r.call("_alSourcePause", {s});
            o.render(2);
            const uint32_t paused = sampleOffset(r, s);
            const size_t at = o.l.size();
            r.call("_alSourcePlay", {s});
            o.render(2);
            const float got = largestStep(o.l, at - 8, o.l.size());
            printf("%sa resume mid-sine: %s, %s\n", k.c_str(),
                   sampleOffset(r, s) == paused + 2 * block && paused > 0 ? "on from where it paused" : "not where it paused",
                   got <= step * 1.02f ? "no step larger than the sine's own" : ("a step of " + std::to_string(got)).c_str());
            r.call("_alSourceStop", {s});
            o.render(1);
        }
        // A seek and a stop -- or a pause -- told before one render: the seek
        // lands, the voice having been heard, and falls silent over the fade
        // from there. The seek is to where the sine stands, a hundred periods
        // on, so that only the stop could leave a step.
        for (const char* then : {"_alSourceStop", "_alSourcePause"}) {
            r.call("_alSourcei", {s, kBuffer, b});
            r.call("_alSourcePlay", {s});
            o.clear();
            o.render(2);
            const size_t at = o.l.size();
            r.call("_alSourcei", {s, 0x1025, uint32_t(2 * block + 4800)});
            r.call(then, {s});
            o.render(2);
            const float got = largestStep(o.l, at - 8, o.l.size());
            printf("%sa seek and a %s in one render: %s, %s\n", k.c_str(),
                   then[9] == 'S' ? "stop" : "pause", o.l[at] != 0.0f ? "heard falling" : "cut",
                   got <= step * 1.02f ? "no step larger than the sine's own" : ("a step of " + std::to_string(got)).c_str());
            r.call("_alSourceStop", {s});
            o.render(1);
        }
        // The engine stopped under a playing source by a change of
        // configuration -- the format kept, and a new one -- and started again:
        // the source comes back in from silence over the ramp, not at full
        // level mid-wave.
        for (bool format : {false, true}) {
            r.call("_alSourcei", {s, kBuffer, b});
            r.call("_alSourcePlay", {s});
            o.clear();
            o.render(2);
            alengine::StopEngineAsTheSystemWould(true);
            if (format) alengine::Notify(alengine::SystemEvent::kConfigurationChangedNewFormat);
            else alengine::PostConfigurationChange();
            alengine::SystemEventsDrain();
            const size_t at = o.l.size();
            o.render(2);
            const float got = stepFromSilence(o.l, at);
            printf("%safter a change of %s mid-sine: %s, %s\n", k.c_str(), format ? "format" : "configuration",
                   alengine::EngineRunning() && o.ok ? "rendering again" : "not rendering",
                   got <= step * 1.02f ? "in from silence, no step larger than the sine's own"
                                       : ("a step of " + std::to_string(got)).c_str());
            r.call("_alSourceStop", {s});
            o.render(1);
        }
        // A restart: the sound from its start, the old one falling silent beside
        // it -- two continuous sounds, each no steeper than the sine.
        {
            r.call("_alSourcei", {s, kBuffer, b});
            r.call("_alSourcePlay", {s});
            o.clear();
            o.render(2);
            const size_t at = o.l.size();
            r.call("_alSourcePlay", {s});
            o.render(2);
            const float got = largestStep(o.l, at - 8, o.l.size());
            printf("%sa play again mid-sine (a restart): %s\n", k.c_str(),
                   got <= 2 * step * 1.02f ? "no step larger than two sines' own" : ("a step of " + std::to_string(got)).c_str());
        }
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        const uint32_t t = r.genSource();
        r.call("_alSourcei", {t, kBuffer, b});
        r.call("_alSourcePlay", {t});
        o.clear();
        o.render(2);
        const size_t before = o.l.size();
        r.memory_.write<uint32_t>(kArgs, t);
        r.call("_alDeleteSources", {1, kArgs});
        o.render(2);
        printf("%sa delete mid-sine: %s\n", k.c_str(),
               largestStep(o.l, before - 8, o.l.size()) <= step * 1.02f ? "no step larger than the sine's own" : "a step");
        r.quiet();
        r.dropBuffer(b);
    }
    // A play again while it plays with no voice free -- every one of the
    // mixer's taken by the plays before it within one render, each letting the
    // last fall silent -- fails as a play past the limit does: -1, and the
    // source as it was, playing on its own voice, heard, and stopped once it
    // has played out.
    {
        const uint32_t b = sound16(r, marked(3000, 2, 50), 2, 48000);
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcePlay", {s});
        o.clear();
        o.render(1);
        r.quiet();
        for (int i = 0; i < 300; ++i) r.call("_alSourcePlay", {s});
        const int32_t error = int32_t(r.call("_alGetError", {}));
        const uint32_t during = r.geti(s, kSourceState);
        o.clear();
        o.render(1);
        const bool heard = firstHeard(o.l) >= 0;
        o.render(int(6000 / block) + 2);
        printf("%sa play with no voice free: %d, %s, %s, then %s\n", k.c_str(), error, stateName(during).c_str(),
               heard ? "heard" : "silent", stateName(r.geti(s, kSourceState)).c_str());
        r.call("_alSourceStop", {s});
        o.render(1);
        r.call("_alSourcei", {s, kBuffer, 0});
        r.dropBuffer(b);
    }
    // A seek lands on its frame at the next render.
    {
        const std::vector<int16_t> x = marked(20000, 2, 40);
        const uint32_t b = sound16(r, x, 2, 48000);
        r.call("_alSourcei", {s, kBuffer, b});
        r.call("_alSourcePlay", {s});
        o.render(1);
        r.call("_alSourcei", {s, 0x1025, 12345});
        const uint32_t stale = sampleOffset(r, s);
        o.clear();
        o.render(1);
        printf("%sa seek to frame 12345: the offset before the next render %s; that render %s; then %u\n", k.c_str(),
               stale == block ? "the old one" : "moved", compare(o, 0, x, block, 12345).c_str(), sampleOffset(r, s));
        r.call("_alSourceStop", {s});
        o.render(1);  // the stop's fade over before the next sound
        r.call("_alSourcei", {s, kBuffer, 0});
        r.dropBuffer(b);
    }
    r.drop(s);
    printf("%severy render made: %s\n", k.c_str(), o.ok ? "yes" : "no");
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter cpu(img, memory, loader);
    printf("\n== OpenAL on the engine, rendered offline through AVAudioEngine's manual rendering mode\n");
    void* pool = objc_autoreleasePoolPush();
    for (unsigned block : {512u, 1024u, 2048u}) {
        scenes(cpu, memory, block);
        fflush(stdout);
    }
    objc_autoreleasePoolPop(pool);
    printf("== almix done\n");
    return 0;
}

}  // namespace almix

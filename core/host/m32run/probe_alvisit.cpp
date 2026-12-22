// Part of core/host/m32run.cpp: `m32run IMAGE --classes 0 --alvisit [ROUNDS]`,
// a context destroyed after another was made current in its place, through
// the bridge, on Apple's OpenAL.
//
// The framework puts a context's render notification on its device when the
// context is made current and takes it off only when the context is followed
// by no context. A second context made current, the first made current again
// and the second destroyed leaves the second's notification on the device, and
// the device's IO thread writes into the freed context the next time it
// renders. AlBridge's alcDestroyContext makes such a context current and then
// none before it goes (see _alcDestroyContext); IOS32_AL_DESTROY_DETACH=0 goes
// the old way. Run under libgmalloc the old way faults on the IO thread, and
// the process dies by the signal; the bridge's way prints "survived".
//
// Each round also leaves an AL error and an ALC error pending across the
// destroy, and the first round prints what the guest reads afterwards: the
// current context, alGetError and alcGetError, which the switch must not
// change. It makes no sound: no source is played and the listener's gain is
// zero. tests/checks/audio.py runs it both ways.
namespace alvisit {

inline int run(const Image& img, GuestMemory& memory, Loader& loader, int rounds) {
    using namespace aldiff;
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter cpu(img, memory, loader);
    const char* v = getenv("IOS32_AL_DESTROY_DETACH");
    printf("\n== OpenAL: a context destroyed after another was made current, %d rounds%s\n",
           rounds, v && v[0] == '0' && !v[1] ? ", the old way (IOS32_AL_DESTROY_DETACH=0)" : "");
    fflush(stdout);
    void* pool = objc_autoreleasePoolPush();
    {
        Run r(cpu, memory, false);
        for (int i = 0; i < rounds; ++i) {
            r.dev = r.call("_alcOpenDevice", {0});
            const uint32_t first = r.call("_alcCreateContext", {r.dev, 0});
            r.call("_alcMakeContextCurrent", {first});
            r.call("_alListenerf", {kGain, bitsOf(0.0f)});
            sleepMs(30);
            const uint32_t second = r.call("_alcCreateContext", {r.dev, 0});
            r.call("_alcMakeContextCurrent", {second});
            sleepMs(30);
            r.call("_alcMakeContextCurrent", {first});
            // Pending across the destroy: an AL error (a source that is none)
            // and an ALC one (a word that is no context, refused here).
            r.call("_alSourcef", {kNoSuchName, kGain, bitsOf(1.0f)});
            r.call("_alcMakeContextCurrent", {0xC0FFEEu});
            r.call("_alcDestroyContext", {second});
            const uint32_t current = r.call("_alcGetCurrentContext");
            const uint32_t e = r.call("_alGetError");
            const uint32_t ce = r.call("_alcGetError", {r.dev});
            if (i == 0) {
                printf("  the first context is current after the destroy: %d\n", current == first);
                printf("  alGetError after it: %#x\n", e);
                printf("  alcGetError after it: %#x\n", ce);
                fflush(stdout);
            }
            // The device renders with the first context current. A
            // notification left for the second writes into it here.
            sleepMs(60);
            r.call("_alcMakeContextCurrent", {0});
            r.call("_alcDestroyContext", {first});
            r.call("_alcCloseDevice", {r.dev});
        }
        printf("  survived\n");
        fflush(stdout);
    }
    objc_autoreleasePoolPop(pool);
    return 0;
}

// `m32run IMAGE --classes 0 --alclose [ROUNDS]`: a device closed through the
// bridge while its context is current and a source of it plays, ROUNDS times
// on each backend. The framework closes such a device and answers ALC_TRUE;
// run under libgmalloc, a write into the context or the device the close freed
// -- from the IO thread or from the AL calls the guest makes afterwards with
// that context still current -- dies by the signal. The first round of each
// backend prints what the guest reads after the close: the close's answer,
// the current context, alGetError and alcGetError of the closed device, and a
// destroy of the context that went with it. It makes no sound: the buffer is
// silence and the listener's gain is zero. tests/checks/audio.py runs it.
inline int closeCurrent(const Image& img, GuestMemory& memory, Loader& loader, int rounds) {
    using namespace aldiff;
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    Interpreter cpu(img, memory, loader);
    printf("\n== OpenAL: a device closed with its context current, %d rounds a backend\n", rounds);
    fflush(stdout);
    for (const bool engine : {false, true}) {
        void* pool = objc_autoreleasePoolPush();
        {
            Run r(cpu, memory, engine);
            const char* who = engine ? "eng" : "fw";
            for (int i = 0; i < rounds; ++i) {
                r.dev = r.call("_alcOpenDevice", {0});
                r.ctx = r.call("_alcCreateContext", {r.dev, 0});
                r.call("_alcMakeContextCurrent", {r.ctx});
                r.call("_alListenerf", {kGain, bitsOf(0.0f)});
                const uint32_t b = r.buffer("C", kMono16, 0.5, 22050);
                const uint32_t s = r.genSource();
                r.call("_alSourcei", {s, kBuffer, b});
                r.call("_alSourcePlay", {s});
                sleepMs(30);
                const uint32_t closed = r.call("_alcCloseDevice", {r.dev});
                const uint32_t current = r.call("_alcGetCurrentContext");
                const uint32_t e = r.call("_alGetError");
                const uint32_t ce = r.call("_alcGetError", {r.dev});
                // What a guest of the era does next: its own teardown, in the
                // wrong order, and a call or two with the context it thinks
                // it still has.
                r.call("_alSourceStop", {s});
                const uint32_t e2 = r.call("_alGetError");
                r.call("_alcMakeContextCurrent", {0});
                r.call("_alcDestroyContext", {r.ctx});
                const uint32_t ce2 = r.call("_alcGetError", {r.dev});
                if (i == 0) {
                    printf("  %s: closed %#x, current afterwards %s, alGetError %#x, alcGetError %#x; "
                           "alSourceStop then %#x; the context destroyed then %#x\n",
                           who, closed, current == r.ctx ? "the closed one's" : current ? "another" : "none",
                           e, ce, e2, ce2);
                    fflush(stdout);
                }
                // The IO thread renders: a context or device left on it is
                // written to here.
                sleepMs(60);
            }
        }
        objc_autoreleasePoolPop(pool);
    }
    printf("  survived\n");
    fflush(stdout);
    return 0;
}

}  // namespace alvisit

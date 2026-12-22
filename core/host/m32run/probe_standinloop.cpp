// Part of core/host/m32run.cpp: `m32run-jit IMAGE --standin-loop [N]`, what a
// call of a stand-in costs when the guest makes it from a loop.
//
// The differentials (--haar-diff, --resample-diff) ask the stand-in directly
// and price only its arithmetic. A real call comes from the guest: the Rust
// loop arrives at the function's entry, and the question is who answers it
// there. The loop answers the cascade and the row resample itself
// (rust/crates/ios32-interpreter/src/standin.rs); the inflating one, which
// needs the guest's heap, is the C++'s, and an arrival there is a crossing
// into it (rustArrive). So this writes a routine that calls one function N
// times through a register, runs it on an interpreter and on a JIT, and says
// how long each took, how many calls the stand-in answered, and how many
// arrivals were asked of the C++ -- which is the crossing this is about.
//
// The image has to carry both stand-ins (a staged app's can); the inputs are one
// representative call of each, made once and asked N times. Neither function
// writes anything a later call reads. Arrivals are counted by m32run-jit only
// (Ios32Tally::host_arrivals is the JIT's count), so the flag is there alone.
namespace standinloop {

constexpr uint32_t kBase = 0x50060000u, kSpan = 0x20000u;
constexpr uint32_t kRoutine = kBase + 0x10000u;
constexpr uint32_t kTable = kBase + 0x10100u;
constexpr uint32_t kStack = kBase + 0x1F000u;

// The table is the count, the three arguments, the function. The routine:
//     push {r4-r7, lr}; mov r4, r0; ldr r5, [r4]
//   1: ldr r0, [r4, #4]; ldr r1, [r4, #8]; ldr r2, [r4, #12]; ldr r6, [r4, #16]
//     blx r6; subs r5, r5, #1; bne 1b; pop {r4-r7, pc}
const uint32_t kRoutineWords[] = {
    0xe92d40f0, 0xe1a04000, 0xe5945000, 0xe5940004, 0xe5941008, 0xe594200c,
    0xe5946010, 0xe12fff36, 0xe2555001, 0x1afffff8, 0xe8bd80f0,
};

struct Took {
    StopReason stop = StopReason::Running;
    double ms = 0;
    uint64_t answered = 0, arrivals = 0;
};

inline Took once(const Image& img, GuestMemory& memory, Loader& loader, StandinId id, uint32_t n, bool jit) {
    memory.write<uint32_t>(kTable + 0, n);
    Interpreter probe(img, memory, loader);
    probe.setUseRecompiler(false);
    probe.setRecompilerInner(false);
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().sp() = kStack;
    std::unique_ptr<Jit> j;
    if (jit) j = std::make_unique<Jit>(probe);
    const Ios32Interpreter* core = reinterpret_cast<const Ios32Interpreter*>(&probe);
    const uint64_t arrivals = core->tally.host_arrivals;
    const uint64_t answered = ios32_standin_calls(static_cast<uint32_t>(id));
    Took t;
    const auto t0 = std::chrono::steady_clock::now();
    t.stop = probe.callPointer(kRoutine, {kTable}, 1ull << 40);
    t.ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    t.answered = ios32_standin_calls(static_cast<uint32_t>(id)) - answered;
    t.arrivals = j ? j->stats().host_arrivals : core->tally.host_arrivals - arrivals;
    return t;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, uint32_t n) {
    uint32_t haar = 0, resample = 0;
    for (uint32_t k = 0; k < img.substitutionCount(); ++k) {
        const StandinEntry& e = img.substitutions()[k];
        if (e.id == uint32_t(StandinId::IcvEvalHidHaarClassifier)) haar = e.addr;
        if (e.id == uint32_t(StandinId::BilinearRowResample)) resample = e.addr;
    }
    if (!haar || !resample) {
        fprintf(stderr, "m32run-jit: --standin-loop wants an image with the cascade and the row resample\n");
        return 2;
    }
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    GuestHeap heap;
    heap.init(&memory, kBase + 0x18000u, 0x4000u);
    ios32_standins_set_heap(&heap);
    for (size_t i = 0; i < sizeof kRoutineWords / 4; ++i)
        memory.write<uint32_t>(kRoutine + uint32_t(i) * 4, kRoutineWords[i]);
    noteCodeCopiedOutOfAnImage(kRoutine, sizeof kRoutineWords);

    uint64_t seed = 0x243F6A8885A308D3ull;
    auto next = [&]() -> uint32_t {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        return static_cast<uint32_t>(seed >> 32);
    };
    auto putf = [&](uint32_t at, float f) {
        uint32_t bits;
        memcpy(&bits, &f, sizeof bits);
        memory.write<uint32_t>(at, bits);
    };
    // A row of 200 RGBA8888 pixels, half a pixel in and half a row down.
    constexpr uint32_t kFmt = kBase, kPar = kBase + 0x100u, kRow0 = kBase + 0x1000u,
                       kRow1 = kBase + 0x2000u, kDst = kBase + 0x3000u;
    const uint32_t fmt[12] = {0, 8, 0xff00, 0, 0, 0xff, 0, 24, 0xff000000u, 0, 16, 0xff0000};
    for (uint32_t i = 0; i < 12; ++i) memory.write<uint32_t>(kFmt + i * 4, fmt[i]);
    for (uint32_t i = 0; i < 1024; ++i) {
        memory.write<uint32_t>(kRow0 + i * 4, next());
        memory.write<uint32_t>(kRow1 + i * 4, next());
    }
    const uint32_t par[7] = {kDst, kRow0, kRow1, 200, (16u << 16) | 0x8000u, 0x10000u, 0x8000u};
    for (uint32_t i = 0; i < 7; ++i) memory.write<uint32_t>(kPar + i * 4, par[i]);
    // A cascade of three nodes, each with all three rectangles, which walks
    // all three before its leaf.
    constexpr uint32_t kIntegral = kBase + 0x4000u, kNodes = kBase + 0x6000u, kAlpha = kBase + 0x7000u,
                       kClassifier = kBase + 0x7100u;
    for (uint32_t i = 0; i < 2048; ++i) memory.write<uint32_t>(kIntegral + i * 4, next() % 4096);
    for (uint32_t k = 0; k < 3; ++k) {
        const uint32_t node = kNodes + k * 76;
        for (uint32_t r = 0; r < 3; ++r) {
            for (uint32_t c = 0; c < 4; ++c)
                memory.write<uint32_t>(node + r * 20 + c * 4, kIntegral + (next() % 1024) * 4);
            putf(node + r * 20 + 16, r == 1 ? -2.0f : 1.0f);
        }
        putf(node + 64, -1.0e30f);
        memory.write<uint32_t>(node + 68, k + 1 < 3 ? k + 1 : 0);
        memory.write<uint32_t>(node + 72, k + 1 < 3 ? k + 1 : uint32_t(-1));
    }
    putf(kAlpha, 0.25f);
    putf(kAlpha + 4, -0.5f);
    memory.write<uint32_t>(kClassifier + 0, 3);
    memory.write<uint32_t>(kClassifier + 4, kNodes);
    memory.write<uint32_t>(kClassifier + 8, kAlpha);

    struct Fn {
        const char* name;
        StandinId id;
        uint32_t entry, r0, r1, r2, n;
    };
    const Fn fns[] = {
        {"row resample", StandinId::BilinearRowResample, resample, kFmt, kPar, 0, n / 10},
        {"cascade", StandinId::IcvEvalHidHaarClassifier, haar, kClassifier, 0x3f800000u, 7, n},
    };
    bool good = true;
    for (const Fn& f : fns) {
        memory.write<uint32_t>(kTable + 4, f.r0);
        memory.write<uint32_t>(kTable + 8, f.r1);
        memory.write<uint32_t>(kTable + 12, f.r2);
        memory.write<uint32_t>(kTable + 16, f.entry);
        for (bool jit : {false, true}) {
            const Took t = once(img, memory, loader, f.id, f.n, jit);
            printf("  %s by the %s: %s, %u calls, %llu answered by the stand-in, %llu arrivals asked of the "
                   "C++, %.2f ms\n",
                   f.name, jit ? "JIT" : "interpreter", stopReasonName(t.stop), f.n,
                   (unsigned long long)t.answered, (unsigned long long)t.arrivals, t.ms);
            good &= t.stop == StopReason::Returned && t.answered == f.n;
        }
    }
    ios32_standins_set_heap(nullptr);
    return good ? 0 : 1;
}

}  // namespace standinloop

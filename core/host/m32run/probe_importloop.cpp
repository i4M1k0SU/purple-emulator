// Part of core/host/m32run.cpp: `m32run-jit IMAGE --import-loop [N]`, what a
// call of an import costs when the guest makes it from a loop.
//
// --bench-import asks the bridge's door directly, or steps the loop from trap
// to trap; neither is the call a guest makes, from a block of its own code to
// the import and back. So this writes a routine that calls one import N times
// through a register, with its arguments loaded afresh each time, runs it on
// an interpreter and on a JIT, and says for each import how long a call took,
// how many of the calls stopped at the import -- the stop, the bridge's
// dispatch and the loop re-entered -- and how many arrivals the loop asked of
// the C++ (Interpreter::rustArrive). An import the library answers
// (rust/crates/ios32-interpreter/src/imports.rs) is answered where the loop
// arrives at it, with neither; one the bridge answers by its own body from the
// C++ loop (Interpreter::fastImport) is an arrival asked of the C++ and no
// stop; and the rest stop.
//
// The imports are asked of the loader by name (Loader::trapForSymbol), so an
// image need import none of them: a trap handed out so is classified at its
// first call, as dlsym's answer is, and the first call of each therefore
// stops. Arrivals are counted by m32run-jit only (Ios32Tally::host_arrivals
// is the JIT's count), so the flag is there alone.
namespace importloop {

constexpr uint32_t kBase = 0xB3100000u, kSpan = 0x10000u;
constexpr uint32_t kRoutine = kBase + 0x8000u;
constexpr uint32_t kTable = kBase + 0x8100u;
constexpr uint32_t kStack = kBase + 0xF000u;

// The table is the count, r0-r3, the function. The routine:
//     push {r4-r7, lr}; mov r4, r0; ldr r5, [r4]
//   1: ldr r0, [r4, #4]; ldr r1, [r4, #8]; ldr r2, [r4, #12]; ldr r3, [r4, #16]
//     ldr r6, [r4, #20]; blx r6; subs r5, r5, #1; bne 1b; pop {r4-r7, pc}
const uint32_t kRoutineWords[] = {
    0xe92d40f0, 0xe1a04000, 0xe5945000, 0xe5940004, 0xe5941008, 0xe594200c,
    0xe5943010, 0xe5946014, 0xe12fff36, 0xe2555001, 0x1afffff7, 0xe8bd80f0,
};

struct Took {
    StopReason stop = StopReason::Running;
    double ms = 0;
    uint64_t stops = 0, arrivals = 0;
    bool refused = false;
};

inline Took once(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge, uint32_t n,
                 bool jit) {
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
    Took t;
    const auto t0 = std::chrono::steady_clock::now();
    t.stop = probe.callPointer(kRoutine, {kTable}, 1ull << 40);
    while (t.stop == StopReason::ImportTrap) {
        ++t.stops;
        if (!bridge.dispatch(probe, probe.stopImport()).handled) {
            t.refused = true;
            break;
        }
        t.stop = probe.run(1ull << 40);
    }
    t.ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
    t.arrivals = j ? j->stats().host_arrivals : core->tally.host_arrivals - arrivals;
    return t;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge, uint32_t n) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    for (size_t i = 0; i < sizeof kRoutineWords / 4; ++i)
        memory.write<uint32_t>(kRoutine + uint32_t(i) * 4, kRoutineWords[i]);
    noteCodeCopiedOutOfAnImage(kRoutine, sizeof kRoutineWords);
    // What the calls read and write: strings, a destination, two cells, two
    // std::strings, a pattern and a timeval.
    const uint32_t hay = kBase + 0x100, needle = kBase + 0x140, src = kBase + 0x180, dst = kBase + 0x200,
                   cell = kBase + 0x400, zero = kBase + 0x404, pattern = kBase + 0x500, tv = kBase + 0x600,
                   reps = kBase + 0x700, objs = kBase + 0x800, fill = kBase + 0x1000;
    memcpy(memory.host(hay), "Hello, World! hello", 20);
    memcpy(memory.host(needle), "hello", 6);
    memcpy(memory.host(src), "libSystem/CoreFoundation/32", 28);
    memcpy(memory.host(dst), "abc", 4);
    for (uint32_t i = 0; i < 16; ++i) memory.write<uint8_t>(pattern + i, uint8_t(i));
    const char* const words[2] = {"apples", "applet"};
    for (uint32_t k = 0; k < 2; ++k) {
        const uint32_t rep = reps + k * 0x40;
        memory.write<uint32_t>(rep, 6);
        memory.write<uint32_t>(rep + 4, 6);
        memory.write<uint32_t>(rep + 8, 0);
        memcpy(memory.host(rep + 12), words[k], 7);
        memory.write<uint32_t>(objs + k * 4, rep + 12);
    }
    auto bits = [](double d) {
        uint64_t b;
        memcpy(&b, &d, 8);
        return b;
    };
    auto fbits = [](float f) {
        uint32_t b;
        memcpy(&b, &f, 4);
        return b;
    };
    struct Call {
        const char* sym;
        uint32_t r[4];
    };
    const uint64_t p1 = bits(1.0001), p2 = bits(2.5), q = bits(-3.7), two = bits(2.0);
    const Call calls[] = {
        {"_pow", {uint32_t(p1), uint32_t(p1 >> 32), uint32_t(p2), uint32_t(p2 >> 32)}},
        {"_sqrt", {uint32_t(two), uint32_t(two >> 32), 0, 0}},
        {"_floorf", {fbits(2.75f), 0, 0, 0}},
        {"_sinf", {fbits(0.5f), 0, 0, 0}},
        {"___fixdfdi", {uint32_t(q), uint32_t(q >> 32), 0, 0}},
        {"___floatundisf", {0x89abcdefu, 0x01234567u, 0, 0}},
        {"___cmpdi2", {5, 0, 7, 0}},
        {"_OSAtomicAdd32Barrier", {1, cell, 0, 0}},
        {"_OSAtomicCompareAndSwap32Barrier", {0, 0, zero, 0}},
        {"__ZNKSs7compareERKSs", {objs, objs + 4, 0, 0}},
        {"_strcpy", {dst + 0x40, src, 0, 0}},
        {"___strcat_chk", {dst, kBase + 0x1ff, 64, 0}},
        {"_strstr", {hay, needle, 0, 0}},
        {"_strchr", {hay, 'W', 0, 0}},
        {"_memchr", {hay, 'd', 20, 0}},
        {"_memset_pattern16", {fill, pattern, 64, 0}},
        {"_gettimeofday", {tv, 0, 0, 0}},
        // The answers that read the bridge's own state.
        {"_pthread_self", {0, 0, 0, 0}},
        {"_pthread_getspecific", {3, 0, 0, 0}},
        {"_pthread_setspecific", {3, 7, 0, 0}},
        {"___error", {0, 0, 0, 0}},
        // And for comparison: one the C++ loop answers by its own copy.
        {"_strlen", {src, 0, 0, 0}},
    };
    memory.write<uint8_t>(kBase + 0x1ff, 0);  // an empty string, for strcat to append
    bool good = true;
    printf("  %-34s %-12s %9s %8s %10s %9s\n", "import", "engine", "calls", "stops", "arrivals", "ns/call");
    for (const Call& c : calls) {
        const uint32_t trap = loader.trapForSymbol(c.sym);
        if (!trap) {
            printf("  %-34s no trap to be had\n", c.sym);
            good = false;
            continue;
        }
        for (uint32_t k = 0; k < 4; ++k) memory.write<uint32_t>(kTable + 4 + k * 4, c.r[k]);
        memory.write<uint32_t>(kTable + 20, trap);
        for (bool jit : {false, true}) {
            const Took t = once(img, memory, loader, bridge, n, jit);
            printf("  %-34s %-12s %9u %8llu %10llu %9.1f%s\n", c.sym, jit ? "JIT" : "interpreter", n,
                   (unsigned long long)t.stops, (unsigned long long)t.arrivals, t.ms * 1e6 / n,
                   t.refused ? "  refused" : t.stop == StopReason::Returned ? "" : "  did not return");
            good &= t.stop == StopReason::Returned && !t.refused;
        }
    }
    return good ? 0 : 1;
}

}  // namespace importloop

// Part of core/host/m32run.cpp: `m32run IMAGE --import-fault`, a write into a
// page that will not take it, through each import the loop answers itself that
// writes, by every way to its one body.
//
// GuestMemory::regionEnd says whether a page is mapped, not whether it may be
// written: the null page of an image whose __TEXT starts at 0x1000 is mapped
// read and execute, and a strcpy, an OSAtomicIncrement32Barrier or a modf whose
// pointer is a member of a null object lands in it. Before the library's bodies
// made every access a listed one (rust/crates/ios32-interpreter/src/memory.rs),
// the same call came to three ends by the way it came: the bridge, which runs
// without the fault pad, took the host down; the loop, which runs with it,
// jumped to it over the Rust frames and stopped the guest with a memory fault;
// and a word written through a listed store was a refusal. Now every way is
// the refusal, in one sentence: `NAME: a guest access faulted`.
//
// So each import is called with its pointer into a read-only page: by the
// bridge's door (LibcBridge::call by name), and from a routine of the guest's
// on the interpreter and, in m32run-jit, on a JIT -- after two calls into a
// page that takes the write, the first of which classifies the trap and stops,
// as a trap Loader::trapForSymbol hands out does, and the second of which the
// loop answers with no stop, so that the third is the loop's to try. It tries,
// declines, and the stop is the bridge's, which refuses.
namespace importfault {

constexpr uint32_t kBase = 0xB3020000u, kSpan = 0x4000u;
constexpr uint32_t kLocked = 0xB3040000u, kLockedSpan = 0x4000u;
constexpr uint32_t kRoutine = kBase, kTable = kBase + 0x100u, kStr = kBase + 0x200u,
                   kPattern = kBase + 0x300u, kOpen = kBase + 0x1000u, kStack = kBase + 0x3F00u;

// The routine of probe_importloop.cpp: the table is the count, r0-r3, the
// function; the import called that many times with its arguments loaded
// afresh each time.
const uint32_t kRoutineWords[] = {
    0xe92d40f0, 0xe1a04000, 0xe5945000, 0xe5940004, 0xe5941008, 0xe594200c,
    0xe5943010, 0xe5946014, 0xe12fff36, 0xe2555001, 0x1afffff7, 0xe8bd80f0,
};

// An import and its arguments, `kDst` standing for the pointer it writes
// through.
constexpr uint32_t kDst = 0xD57D57D5u;
struct Call {
    const char* sym;
    uint32_t r[4];
};

struct Ended {
    uint64_t stops = 0;
    bool returned = false;
    std::string refused;  // the bridge's words, where it refused
};

// The routine once, on `probe`. The same interpreter makes all three calls of
// an import: the loop has the bridge's tables only once the bridge has met the
// interpreter, at its first stop.
inline Ended once(Interpreter& probe, ObjCBridge& bridge) {
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().sp() = kStack;
    Ended e;
    StopReason stop = probe.callPointer(kRoutine, {kTable}, 1ull << 32);
    while (stop == StopReason::ImportTrap) {
        ++e.stops;
        const BridgeResult r = bridge.dispatch(probe, probe.stopImport());
        if (!r.handled) {
            e.refused = r.error;
            return e;
        }
        stop = probe.run(1ull << 32);
    }
    e.returned = stop == StopReason::Returned;
    if (!e.returned) e.refused = std::string("stopped: ") + stopReasonName(stop);
    return e;
}

inline bool faulted(const std::string& words, const char* sym) {
    return words.find(": a guest access faulted (called from ") != std::string::npos &&
           words.find(sym + 1) != std::string::npos;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) ||
        !memory.mapRange(kLocked, kLockedSpan, kProtRead, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    if (memory.regionEnd(kLocked) != kLocked + kLockedSpan) {
        fprintf(stderr, "m32run: --import-fault wants %#x..%#x mapped\n", kLocked, kLocked + kLockedSpan);
        return 1;
    }
    for (size_t i = 0; i < sizeof kRoutineWords / 4; ++i)
        memory.write<uint32_t>(kRoutine + uint32_t(i) * 4, kRoutineWords[i]);
    noteCodeCopiedOutOfAnImage(kRoutine, sizeof kRoutineWords);
    memcpy(memory.host(kStr), "libSystem", 10);
    for (uint32_t i = 0; i < 16; ++i) memory.write<uint8_t>(kPattern + i, uint8_t(0x10 + i));
    const uint64_t half = 0x4004000000000000ull;  // 2.5
    const Call calls[] = {
        {"_strcpy", {kDst, kStr, 0, 0}},
        {"___strcpy_chk", {kDst, kStr, 64, 0}},
        {"_strncpy", {kDst, kStr, 16, 0}},
        {"_strcat", {kDst, kStr, 0, 0}},
        {"_strncat", {kDst, kStr, 4, 0}},
        {"_memset_pattern4", {kDst, kPattern, 32, 0}},
        {"_memset_pattern8", {kDst, kPattern, 32, 0}},
        {"_memset_pattern16", {kDst, kPattern, 32, 0}},
        {"_modf", {uint32_t(half), uint32_t(half >> 32), kDst, 0}},
        {"_modff", {0x40200000u, kDst, 0, 0}},
        {"_div", {kDst, 7, 2, 0}},
        {"___divmodsi4", {7, 2, kDst, 0}},
        {"_gettimeofday", {kDst, 0, 0, 0}},
        {"_OSAtomicAdd32", {1, kDst, 0, 0}},
        {"_OSAtomicIncrement32Barrier", {kDst, 0, 0, 0}},
        {"_OSAtomicCompareAndSwap32Barrier", {0, 1, kDst, 0}},
        {"_OSAtomicTestAndSet", {0, kDst, 0, 0}},
        {"_OSAtomicAdd64Barrier", {1, 0, kDst, 0}},
    };
    auto table = [&](const Call& c, uint32_t dst, uint32_t trap) {
        memory.write<uint32_t>(kTable, 1);
        for (uint32_t k = 0; k < 4; ++k) memory.write<uint32_t>(kTable + 4 + k * 4, c.r[k] == kDst ? dst : c.r[k]);
        memory.write<uint32_t>(kTable + 20, trap);
        memset(memory.host(kOpen), 0, 0x100);
    };
    bool good = true;
    size_t n = 0;
    for (const Call& c : calls) {
        // By the bridge's door.
        table(c, kLocked + 0x10, 0);
        Interpreter direct(img, memory, loader);
        for (uint32_t k = 0; k < 4; ++k) direct.cpu().r[k] = memory.read<uint32_t>(kTable + 4 + k * 4);
        direct.cpu().sp() = kStack;
        direct.cpu().lr() = kReturnSentinel;
        std::string why;
        const bool answered = bridge.libc().call(c.sym, direct, bridge, &why);
        const bool by_door = !answered && faulted(why, c.sym);
        printf("  %-34s %-12s %s\n", c.sym, "bridge", answered ? "answered" : ("refused: " + why).c_str());
        good &= by_door;
        // And from a guest's routine, by each engine.
        const uint32_t trap = loader.trapForSymbol(c.sym);
        if (!trap) {
            printf("  %-34s no trap to be had\n", c.sym);
            good = false;
            continue;
        }
        for (bool jit : {false, true}) {
            if (jit && !IOS32_JIT) continue;
            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
#if IOS32_JIT
            std::unique_ptr<Jit> j;
            if (jit) j = std::make_unique<Jit>(probe);
#endif
            table(c, kOpen, trap);
            const Ended first = once(probe, bridge);
            table(c, kOpen, trap);
            const Ended open = once(probe, bridge);
            table(c, kLocked + 0x10, trap);
            const Ended locked = once(probe, bridge);
            const bool fine = first.returned && open.returned && open.stops == 0 && !locked.returned &&
                              locked.stops == 1 && faulted(locked.refused, c.sym);
            printf("  %-34s %-12s writable: %llu stop(s), %s; read-only: %llu stop(s), %s\n", c.sym,
                   jit ? "JIT" : "interpreter", (unsigned long long)open.stops,
                   open.returned ? "returned" : open.refused.c_str(), (unsigned long long)locked.stops,
                   locked.returned ? "returned" : ("refused: " + locked.refused).c_str());
            good &= fine;
        }
        ++n;
    }
    printf("  %zu imports into a read-only page: %s\n", n,
           good ? "refused alike by every path, and the host still here" : "NOT refused alike");
    return good ? 0 : 1;
}

}  // namespace importfault

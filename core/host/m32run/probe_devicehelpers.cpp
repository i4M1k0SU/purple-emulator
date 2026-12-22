// Part of core/host/m32run.cpp: `m32run IMAGE --device-helpers`, the
// compiler's helpers as a guest calls them, under FPSCR as the guest sets it,
// for tests/checks/libc.py to hold to what an iPhone 5 on iOS 9.0.2 answered
// (tools/devprobe/cases/libc_helpers.m, libc.helper.*).
//
// A routine of the guest's sets FPSCR -- a mode, every cumulative flag clear
// -- calls one helper through a register with its operands in r0-r3, and
// reads FPSCR back:
//
//     push {r4-r7, lr}; mov r4, r0; ldr r5, [r4]; vmsr fpscr, r5
//     ldr r0, [r4, #4]; ldr r1, [r4, #8]; ldr r2, [r4, #12]; ldr r3, [r4, #16]
//     ldr r6, [r4, #20]; blx r6
//     str r0, [r4, #24]; str r1, [r4, #28]; vmrs r5, fpscr; str r5, [r4, #32]
//     pop {r4-r7, pc}
//
// on an interpreter of the probe's, each stop at a trap answered by the
// bridge's dispatch as a run answers one. The helpers are asked of the loader
// by name, so the first call of each is the bridge's and the rest the loop's
// (Interpreter::fastImport and the library's, imports.rs); IOS32_ARITH_FAST=0
// sends every one to the bridge. A line a call:
//
//     <helper> <operands> <mode> -> <r0> [<r1>] <flags>
//
// in hex, the operands as the device's case names them in bits, a double's as
// sixteen digits, the flags FPSCR's cumulative ones (IOC DZC OFC UFC IXC IDC)
// and its NZCV, which a comparison leaves. The fourteen comparisons and the
// divides by nought are the device's run of traps' cases; a divide's
// remainder through a pointer is a line of its own, `<helper>.rest`.
namespace devicehelpers {

constexpr uint32_t kBase = 0xB3300000u, kSpan = 0x10000u;
constexpr uint32_t kRoutine = kBase + 0x8000u;
constexpr uint32_t kTable = kBase + 0x8100u;
constexpr uint32_t kRemainder = kBase + 0x8200u;
constexpr uint32_t kStack = kBase + 0xF000u;

const uint32_t kRoutineWords[] = {
    0xe92d40f0, 0xe1a04000, 0xe5945000, 0xeee15a10, 0xe5940004, 0xe5941008,
    0xe594200c, 0xe5943010, 0xe5946014, 0xe12fff36, 0xe5840018, 0xe584101c,
    0xeef15a10, 0xe5845020, 0xe8bd80f0,
};

// The two modes the device's case set: FZ and DN clear, and both set, which
// is also what every thread starts with.
constexpr uint32_t kModes[] = {0x00000000u, 0x03000000u};

struct Called {
    bool ok = false;
    uint32_t r0 = 0, r1 = 0, flags = 0;
};

// One interpreter for every call: the bridge hands an interpreter the loop's
// table at its first trap, and an interpreter of its own a call would take
// every call to the bridge.
inline Called call(Interpreter& probe, GuestMemory& memory, ObjCBridge& bridge, uint32_t fn, uint32_t mode,
                   std::initializer_list<uint32_t> args) {
    memory.write<uint32_t>(kTable + 0, mode);
    uint32_t at = 4;
    for (uint32_t i = 0; i < 4; ++i) memory.write<uint32_t>(kTable + 4 + 4 * i, 0);
    for (uint32_t v : args) {
        memory.write<uint32_t>(kTable + at, v);
        at += 4;
    }
    memory.write<uint32_t>(kTable + 20, fn);
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().sp() = kStack;
    StopReason stop = probe.callPointer(kRoutine, {kTable}, 1u << 20);
    while (stop == StopReason::ImportTrap) {
        if (!bridge.dispatch(probe, probe.stopImport()).handled) return {};
        stop = probe.run(1u << 20);
    }
    Called c;
    c.ok = stop == StopReason::Returned;
    c.r0 = memory.read<uint32_t>(kTable + 24);
    c.r1 = memory.read<uint32_t>(kTable + 28);
    // The cumulative flags and NZCV, which a comparison leaves.
    c.flags = memory.read<uint32_t>(kTable + 32) & (kFpscrFlags | 0xF0000000u);
    return c;
}

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    for (size_t i = 0; i < sizeof kRoutineWords / 4; ++i)
        memory.write<uint32_t>(kRoutine + uint32_t(i) * 4, kRoutineWords[i]);
    noteCodeCopiedOutOfAnImage(kRoutine, sizeof kRoutineWords);
    Interpreter probe(img, memory, loader);
    probe.setUseRecompiler(false);
    probe.setRecompilerInner(false);
    printf("the compiler's helpers as a guest calls them\n");
    unsigned failed = 0;
    auto line = [&](const char* name, const std::string& operands, uint32_t mode, const Called& c,
                    bool wide) {
        if (!c.ok) {
            ++failed;
            printf("  %s %s %08x -> not answered\n", name, operands.c_str(), mode);
            return;
        }
        if (wide)
            printf("  %s %s %08x -> %08x%08x %08x\n", name, operands.c_str(), mode, c.r1, c.r0, c.flags);
        else
            printf("  %s %s %08x -> %08x %08x\n", name, operands.c_str(), mode, c.r0, c.flags);
    };
    auto hex32 = [](uint32_t v) {
        char b[16];
        snprintf(b, sizeof b, "%08x", v);
        return std::string(b);
    };
    auto hex64 = [](uint64_t v) {
        char b[24];
        snprintf(b, sizeof b, "%016llx", static_cast<unsigned long long>(v));
        return std::string(b);
    };
    auto fn = [&](const char* name) { return loader.trapForSymbol(name); };

    // The two-operand helpers on the device's case's pairs.
    static const uint32_t kSingles[][2] = {
        {0x3f800000, 0x33800000}, {0x00000001, 0x00000000}, {0x00800000, 0x80000001},
        {0x00800000, 0x3f000000}, {0x7fc00123, 0x3f800000}, {0x7f800001, 0x3f800000},
        {0x7f800000, 0xff800000}, {0x3f800000, 0x00000000}, {0x00000000, 0x00000000},
        {0x7f7fffff, 0x40000000}, {0x3dcccccd, 0x3e4ccccd},
    };
    static const uint64_t kDoubles[][2] = {
        {0x3ff0000000000000ULL, 0x3ca0000000000000ULL}, {0x0000000000000001ULL, 0x0000000000000000ULL},
        {0x0010000000000000ULL, 0x8000000000000001ULL}, {0x0010000000000000ULL, 0x3fe0000000000000ULL},
        {0x7ff8000000000123ULL, 0x3ff0000000000000ULL}, {0x7ff0000000000001ULL, 0x3ff0000000000000ULL},
        {0x7ff0000000000000ULL, 0xfff0000000000000ULL}, {0x3ff0000000000000ULL, 0x0000000000000000ULL},
        {0x0000000000000000ULL, 0x0000000000000000ULL}, {0x7fefffffffffffffULL, 0x4000000000000000ULL},
        {0x3fb999999999999aULL, 0x3fc999999999999aULL},
    };
    for (const char* name : {"___addsf3vfp", "___subsf3vfp", "___mulsf3vfp", "___divsf3vfp"})
        for (const auto& p : kSingles)
            for (uint32_t mode : kModes)
                line(name + 1, hex32(p[0]) + "," + hex32(p[1]), mode,
                     call(probe, memory, bridge, fn(name), mode, {p[0], p[1]}), false);
    for (const char* name : {"___adddf3vfp", "___subdf3vfp", "___muldf3vfp", "___divdf3vfp"})
        for (const auto& p : kDoubles)
            for (uint32_t mode : kModes)
                line(name + 1, hex64(p[0]) + "," + hex64(p[1]), mode,
                     call(probe, memory, bridge, fn(name), mode,
                          {uint32_t(p[0]), uint32_t(p[0] >> 32), uint32_t(p[1]), uint32_t(p[1] >> 32)}),
                     true);

    // The one-operand ones on the device's case's values.
    static const uint32_t kOneSingles[] = {0x00000001, 0x807fffff, 0x7fc00123, 0x7f800001,
                                           0xff800000, 0x4f000000, 0xcf000001, 0x4f800000,
                                           0xbf000000, 0xbf800000, 0x3fc00000, 0x4b800001};
    static const uint64_t kOneDoubles[] = {0x0000000000000001ULL, 0x36a0000000000000ULL, 0x7ff8000000000123ULL,
                                           0x7ff0000000000001ULL, 0x41e0000000000000ULL, 0xc1e0000000200000ULL,
                                           0x41f0000000000000ULL, 0xbfe0000000000000ULL, 0x3ff8000000000000ULL,
                                           0x3ff0000010000000ULL, 0x47efffffe0000000ULL, 0x47efffffffffffffULL};
    static const uint32_t kInts[] = {0, 1, 0x7fffffff, 0x80000000, 0x01000001, 0x01000003, 0xffffffff, 0x80000001};
    for (uint32_t v : kOneSingles)
        for (uint32_t mode : kModes) {
            line("__extendsfdf2vfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___extendsfdf2vfp"), mode, {v}), true);
            line("__fixsfsivfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___fixsfsivfp"), mode, {v}), false);
            line("__fixunssfsivfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___fixunssfsivfp"), mode, {v}), false);
        }
    for (uint64_t v : kOneDoubles)
        for (uint32_t mode : kModes) {
            const std::initializer_list<uint32_t> two = {uint32_t(v), uint32_t(v >> 32)};
            line("__truncdfsf2vfp", hex64(v), mode,
                 call(probe, memory, bridge, fn("___truncdfsf2vfp"), mode, two), false);
            line("__fixdfsivfp", hex64(v), mode,
                 call(probe, memory, bridge, fn("___fixdfsivfp"), mode, two), false);
            line("__fixunsdfsivfp", hex64(v), mode,
                 call(probe, memory, bridge, fn("___fixunsdfsivfp"), mode, two), false);
        }
    for (uint32_t v : kInts)
        for (uint32_t mode : kModes) {
            line("__floatsisfvfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___floatsisfvfp"), mode, {v}), false);
            line("__floatsidfvfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___floatsidfvfp"), mode, {v}), true);
            line("__floatunssisfvfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___floatunssisfvfp"), mode, {v}), false);
            line("__floatunssidfvfp", hex32(v), mode,
                 call(probe, memory, bridge, fn("___floatunssidfvfp"), mode, {v}), true);
        }

    // A double or a float to 64 bits, the device's case's values; the flags
    // are not the case's question.
    static const uint64_t kWide[] = {0x7ff8000000000000ULL, 0xfff8000000000000ULL, 0x7ff0000000000001ULL,
                                     0x7ff0000000000000ULL, 0xfff0000000000000ULL, 0x43e0000000000000ULL,
                                     0xc3e0000000000000ULL, 0x43f0000000000000ULL, 0x43dfffffffffffffULL,
                                     0x43efffffffffffffULL, 0xbfe0000000000000ULL, 0xbff0000000000000ULL,
                                     0x3ff8000000000000ULL, 0xbff8000000000000ULL, 0x41f0000000080000ULL,
                                     0x0000000000000001ULL, 0x8000000000000000ULL};
    static const uint32_t kNarrow[] = {0x7fc00000, 0xffc00000, 0x7f800001, 0x7f800000, 0xff800000,
                                       0x5f000000, 0xdf000000, 0x5f800000, 0x5effffff, 0x5f7fffff,
                                       0xbf000000, 0xbf800000, 0x3fc00000, 0x00000001};
    for (uint64_t v : kWide) {
        const std::initializer_list<uint32_t> two = {uint32_t(v), uint32_t(v >> 32)};
        line("__fixdfdi", hex64(v), 0x03000000u,
             call(probe, memory, bridge, fn("___fixdfdi"), 0x03000000u, two), true);
        line("__fixunsdfdi", hex64(v), 0x03000000u,
             call(probe, memory, bridge, fn("___fixunsdfdi"), 0x03000000u, two), true);
    }
    for (uint32_t v : kNarrow) {
        line("__fixsfdi", hex32(v), 0x03000000u,
             call(probe, memory, bridge, fn("___fixsfdi"), 0x03000000u, {v}), true);
        line("__fixunssfdi", hex32(v), 0x03000000u,
             call(probe, memory, bridge, fn("___fixunssfdi"), 0x03000000u, {v}), true);
    }

    // The fourteen comparisons, on the device's case's pairs.
    static const uint32_t kCompareSingles[][2] = {
        {0x3f800000, 0x40000000}, {0x40000000, 0x3f800000}, {0x3f800000, 0x3f800000}, {0x00000000, 0x80000000},
        {0x7fc00000, 0x3f800000}, {0x3f800000, 0x7fc00000}, {0x7f800001, 0x7f800001}, {0x00000001, 0x00000000},
        {0x80000001, 0x00000001}, {0x7f800000, 0x7f800000},
    };
    static const uint64_t kCompareDoubles[][2] = {
        {0x3ff0000000000000ULL, 0x4000000000000000ULL}, {0x4000000000000000ULL, 0x3ff0000000000000ULL},
        {0x3ff0000000000000ULL, 0x3ff0000000000000ULL}, {0x0000000000000000ULL, 0x8000000000000000ULL},
        {0x7ff8000000000000ULL, 0x3ff0000000000000ULL}, {0x3ff0000000000000ULL, 0x7ff8000000000000ULL},
        {0x7ff0000000000001ULL, 0x7ff0000000000001ULL}, {0x0000000000000001ULL, 0x0000000000000000ULL},
        {0x8000000000000001ULL, 0x0000000000000001ULL}, {0x7ff0000000000000ULL, 0x7ff0000000000000ULL},
    };
    for (const char* name : {"___eqsf2vfp", "___nesf2vfp", "___ltsf2vfp", "___lesf2vfp", "___gtsf2vfp",
                             "___gesf2vfp", "___unordsf2vfp"})
        for (const auto& p : kCompareSingles)
            for (uint32_t mode : kModes)
                line(name + 1, hex32(p[0]) + "," + hex32(p[1]), mode,
                     call(probe, memory, bridge, fn(name), mode, {p[0], p[1]}), false);
    for (const char* name : {"___eqdf2vfp", "___nedf2vfp", "___ltdf2vfp", "___ledf2vfp", "___gtdf2vfp",
                             "___gedf2vfp", "___unorddf2vfp"})
        for (const auto& p : kCompareDoubles)
            for (uint32_t mode : kModes)
                line(name + 1, hex64(p[0]) + "," + hex64(p[1]), mode,
                     call(probe, memory, bridge, fn(name), mode,
                          {uint32_t(p[0]), uint32_t(p[0] >> 32), uint32_t(p[1]), uint32_t(p[1] >> 32)}),
                     false);

    // A divide by nought, of 7 and of -7.
    for (uint32_t a : {7u, 0xfffffff9u}) {
        for (const char* name : {"___divsi3", "___modsi3", "___udivsi3", "___umodsi3"})
            line(name + 1, hex32(a) + "," + hex32(0), 0x03000000u,
                 call(probe, memory, bridge, fn(name), 0x03000000u, {a, 0}), false);
        const uint64_t wide = a == 7 ? 7ull : 0xfffffffffffffff9ull;
        for (const char* name : {"___divdi3", "___moddi3", "___udivdi3", "___umoddi3"})
            line(name + 1, hex64(wide) + "," + hex64(0), 0x03000000u,
                 call(probe, memory, bridge, fn(name), 0x03000000u, {uint32_t(wide), uint32_t(wide >> 32), 0, 0}),
                 true);
        for (const char* name : {"___divmodsi4", "___udivmodsi4"}) {
            memory.write<uint32_t>(kRemainder, 0x5a5a5a5au);
            Called c = call(probe, memory, bridge, fn(name), 0x03000000u, {a, 0, kRemainder});
            line(name + 1, hex32(a) + "," + hex32(0), 0x03000000u, c, false);
            c.r0 = memory.read<uint32_t>(kRemainder);
            line((std::string(name + 1) + ".rest").c_str(), hex32(a) + "," + hex32(0), 0x03000000u, c, false);
        }
    }

    // INT_MIN over -1, the remainder through r2 into the table's last word.
    memory.write<uint32_t>(kRemainder, 0x5a5a5a5au);
    const Called q = call(probe, memory, bridge, fn("___divmodsi4"), 0x03000000u,
                          {0x80000000u, 0xffffffffu, kRemainder});
    printf("  __divmodsi4 80000000,ffffffff -> %08x remainder %08x\n", q.r0,
           memory.read<uint32_t>(kRemainder));
    printf("  calls not answered  %u\n", failed);
    return failed ? 1 : 0;
}

}  // namespace devicehelpers

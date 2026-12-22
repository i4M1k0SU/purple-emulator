// Part of core/host/m32run.cpp: `m32run IMAGE --fpcr-boundary`, and the same in
// m32run-jit: FPSCR's mode where control crosses between the guest and the
// host (core/include/ios32/fp_mode.h).
//
// While guest code runs the host's FPCR carries the guest's rounding mode, FZ,
// DN and AHP; wherever control leaves the guest for the host's code it is the
// host's own again. This runs a guest routine that sets its mode and then
// leaves for the host every way there is, and asks on each side.
//
// The main thread is given a host FPCR of its own with FZ set, as the audio
// mixer has it, and the guest sets DN and toward zero with FZ clear
// (kGuestMode), so that the two differ in all three: a product of a denormal
// and one keeps the denormal under the guest's mode and is nought under the
// host's, and 1 + 3*2^-25 is 1 toward zero and 1 + 2^-23 to nearest. NEON
// answers both under ARMv7's standard value, to nearest and flushed,
// whatever the guest's mode.
//
// The routine, on the probe's own interpreter and in m32run-jit through a JIT:
//
//   vmsr fpscr <- kGuestMode
//   VFP              -- the product and the sum, with no trap since the VMSR
//   svc #0x80 getpid -- an SVC the C++ answers inside the run (hostRecord)
//   VFP              -- the product again
//   getpid           -- a trap the bridge answers (ObjCBridge::dispatch)
//   VFP and NEON     -- a product of a denormal, and a sum that rounds
//   callback trap    -- the probe calls the guest back on this thread
//   thread trap      -- the bridge starts a pthread of the guest's at it
//   queue trap       -- a block on a global queue's worker calls it
//   bsearch          -- the bridge calls the guest's comparator back from
//                       inside the trap, on the guest's own thread
//   1/0 in VFP, VMRS -- the divide by nought it raised, read by the guest;
//   feclearexcept, fetestexcept, 1/0 again, fetestexcept -- the same flag
//                       through the <fenv.h> bridges
//   VFP, ldr from a page nobody mapped -- the fault's landing pad, with the
//                       guest's mode in FPCR where the fault is taken, where a
//                       hook of the probe's moves the pc past the load
//   VFP again
//
// and the callback, which each of the four runs: it reads FPSCR as it starts,
// makes the product in VFP and in NEON, calls getpid and returns FPSCR. What
// the host has is read where the host's code runs: at each stop of the
// routine, in a hook ObjCBridge::dispatch and an SVC the C++ answers call
// with FPCR as they found it (setFpcrAtDispatch), in the fault hook, around
// the callback and around the queue's block. A line a place, and the last
// says how many were not as they should be; the exit status is 1 if any was
// not.
//
// The mode is put in FPCR where a run first needs it, so before the routine
// the probe calls back a function that is integers alone -- a trap the bridge
// answers and a VMRS -- and FPCR is to be the host's before it, at its trap
// and after it, written at neither end: which --fp-mutate exit shows, failing
// every exit of a run that made floats and not this one.
//
// --fp-mutate KIND has the mode make one of its mistakes (FpMutation): exit,
// pad, start, svc, vmsr, inherit and live show here, and so do bracket and,
// through a JIT, question and enter.

#include <dispatch/dispatch.h>

namespace fpcrboundary {

constexpr uint32_t kBase = 0xB3400000u, kSpan = 0x10000u;
constexpr uint32_t kRoutine = kBase, kCallback = kBase + 0x400u, kIntegers = kBase + 0x600u;
constexpr uint32_t kR = kBase + 0x800u;
constexpr uint32_t kStack = kBase + 0xF000u;
// DN, toward zero, FZ clear.
constexpr uint32_t kGuestMode = 0x02C00000u;
constexpr uint64_t kHostFz = 1ull << 24;

// The routine's words, from kR.
enum : uint32_t {
    kMode = 0x00, kGetpid = 0x04, kCbTrap = 0x08, kThrTrap = 0x0C, kQueueTrap = 0x10, kBad = 0x14,
    kAfterTrap = 0x18, kAfterCb = 0x1C, kAfterThr = 0x20, kAfterQueue = 0x24, kAfterFault = 0x28,
    kVfpAfterFault = 0x2C, kNeonFlush = 0x30, kNeonRound = 0x34, kVfpRound = 0x38, kVfpFlush = 0x3C,
    // A denormal and three ones; and one, one, 3*2^-25 twice.
    kFlushing = 0x40, kRounding = 0x50,
    // bsearch's trap, the comparator, its key and the address of its one
    // element, the element; and what the routine left after the SVC, after
    // its VMSR and after bsearch.
    kBsearchTrap = 0x60, kCompar = 0x64, kBsKey = 0x68, kBsBase = 0x6C, kBsElem = 0x70,
    kAfterSvc = 0x74, kVfpAfterSvc = 0x78, kVfpFlushVmsr = 0x7C, kVfpRoundVmsr = 0x80, kAfterBsearch = 0x84,
    // The two <fenv.h> traps, a nought, and what the guest read of the
    // cumulative flags: by VMRS after a divide by nought, by fetestexcept
    // after feclearexcept and after a second divide.
    kFeclearTrap = 0x88, kFetestTrap = 0x8C, kNought = 0x90, kFlagsByVmrs = 0x94, kFlagsCleared = 0x98,
    kFlagsTested = 0x9C,
    // The callback's four slots, a slot each of the four ways in, and one
    // more for the function that is integers alone.
    kSlots = 0x100, kSlotSize = 0x40, kSlotCount = 5,
};
// Who is under way, for the hooks: the routine, the callback on this thread,
// the pthread, the queue's worker, bsearch's comparator, the function that is
// integers alone.
enum : int { kByRoutine, kByCallback, kByThread, kByQueue, kByBsearch, kByIntegers, kWays };
// A slot's words.
enum : uint32_t { kStart = 0, kVfp = 4, kNeon = 8, kSlotGetpid = 12, kSlotFlushing = 16, kAfter = 32 };

namespace a32 {
inline uint32_t ldr(uint32_t rt, uint32_t rn, uint32_t imm) { return 0xE5900000u | (rn << 16) | (rt << 12) | imm; }
inline uint32_t str(uint32_t rt, uint32_t rn, uint32_t imm) { return 0xE5800000u | (rn << 16) | (rt << 12) | imm; }
constexpr uint32_t kBlxR12 = 0xE12FFF3Cu;
}  // namespace a32

std::vector<uint32_t> routine() {
    using namespace guestasm::vfpasm;
    using interpreter_diff::neonasm::same3;
    std::vector<uint32_t> w;
    auto call = [&](uint32_t trap, uint32_t after) {
        w.push_back(a32::ldr(12, 4, trap));
        w.push_back(a32::kBlxR12);
        w.push_back(mrs(14, 1));
        w.push_back(a32::str(1, 4, after));
    };
    // The product of the denormal and one, in VFP, to `at`.
    auto vfpProduct = [&](uint32_t at) {
        w.push_back(loadStore(14, true, false, true, 0, 4, kFlushing / 4));
        w.push_back(loadStore(14, true, false, true, 1, 4, kFlushing / 4 + 1));
        w.push_back(arith(14, MUL, false, 2, 0, 1));
        w.push_back(loadStore(14, false, false, true, 2, 4, at / 4));
    };
    // 1 + 3*2^-25 in VFP, to `at`.
    auto vfpSum = [&](uint32_t at) {
        w.push_back(loadStore(14, true, false, true, 0, 4, kRounding / 4));
        w.push_back(loadStore(14, true, false, true, 1, 4, kRounding / 4 + 2));
        w.push_back(arith(14, ADD, false, 2, 0, 1));
        w.push_back(loadStore(14, false, false, true, 2, 4, at / 4));
    };
    w.push_back(0xE92D4070u);  // push {r4-r6, lr}
    w.push_back(0xE1A04000u);  // mov r4, r0
    w.push_back(a32::ldr(1, 4, kMode));
    w.push_back(msr(14, 1));
    // Under the mode the VMSR wrote, in the same run: nothing but the VMSR
    // has put it in FPCR.
    vfpProduct(kVfpFlushVmsr);
    vfpSum(kVfpRoundVmsr);
    // getpid by the kernel's own trap, which the C++ answers without ending
    // the run; and the product after it, in the same run.
    w.push_back(0xE3A0C014u);  // mov r12, #20 (SYS_getpid)
    w.push_back(0xEF000080u);  // svc #0x80
    w.push_back(mrs(14, 1));
    w.push_back(a32::str(1, 4, kAfterSvc));
    vfpProduct(kVfpAfterSvc);
    call(kGetpid, kAfterTrap);
    vfpProduct(kVfpFlush);
    vfpSum(kVfpRound);
    // And both in NEON: d2 = d0 * d1, d2 = d0 + d1, lane 0 of each.
    w.push_back(loadStore(14, true, true, true, 0, 4, kFlushing / 4));
    w.push_back(loadStore(14, true, true, true, 1, 4, kFlushing / 4 + 2));
    w.push_back(same3(1, 0, 13, 1, false, 2, 0, 1));
    w.push_back(loadStore(14, false, false, true, 4, 4, kNeonFlush / 4));
    w.push_back(loadStore(14, true, true, true, 0, 4, kRounding / 4));
    w.push_back(loadStore(14, true, true, true, 1, 4, kRounding / 4 + 2));
    w.push_back(same3(0, 0, 13, 0, false, 2, 0, 1));
    w.push_back(loadStore(14, false, false, true, 4, 4, kNeonRound / 4));
    call(kCbTrap, kAfterCb);
    call(kThrTrap, kAfterThr);
    call(kQueueTrap, kAfterQueue);
    // bsearch(key, base, 1, 4, comparator): the comparator, the callback, is
    // handed the key, slot 3, as its first argument.
    w.push_back(a32::ldr(0, 4, kBsKey));
    w.push_back(a32::ldr(1, 4, kBsBase));
    w.push_back(0xE3A02001u);  // mov r2, #1
    w.push_back(0xE3A03004u);  // mov r3, #4
    w.push_back(a32::ldr(12, 4, kCompar));
    w.push_back(0xE52DC008u);  // str r12, [sp, #-8]!
    w.push_back(a32::ldr(12, 4, kBsearchTrap));
    w.push_back(a32::kBlxR12);
    w.push_back(0xE28DD008u);  // add sp, sp, #8
    w.push_back(mrs(14, 1));
    w.push_back(a32::str(1, 4, kAfterBsearch));
    // The cumulative flags: DZC, which nothing of the host's raises on the
    // way, from 1/0 in VFP.
    auto divide = [&] {
        w.push_back(loadStore(14, true, false, true, 0, 4, kRounding / 4));
        w.push_back(loadStore(14, true, false, true, 1, 4, kNought / 4));
        w.push_back(arith(14, DIV, false, 2, 0, 1));
    };
    auto fenv = [&](uint32_t trap) {
        w.push_back(0xE3A0009Fu);  // mov r0, #0x9F (FE_ALL_EXCEPT)
        w.push_back(a32::ldr(12, 4, trap));
        w.push_back(a32::kBlxR12);
    };
    divide();
    w.push_back(mrs(14, 1));
    w.push_back(a32::str(1, 4, kFlagsByVmrs));
    fenv(kFeclearTrap);
    fenv(kFetestTrap);
    w.push_back(a32::str(0, 4, kFlagsCleared));
    divide();
    fenv(kFetestTrap);
    w.push_back(a32::str(0, 4, kFlagsTested));
    // A product before the load that faults, in the same run: the guest's
    // mode is in FPCR where the fault is taken, and the pad's to put back.
    vfpProduct(kVfpAfterFault);
    w.push_back(a32::ldr(0, 4, kBad));
    w.push_back(a32::ldr(0, 0, 0));
    w.push_back(mrs(14, 1));
    w.push_back(a32::str(1, 4, kAfterFault));
    vfpProduct(kVfpAfterFault);
    w.push_back(0xE8BD8070u);  // pop {r4-r6, pc}
    return w;
}

std::vector<uint32_t> callback() {
    using namespace guestasm::vfpasm;
    using interpreter_diff::neonasm::same3;
    return {
        0xE92D4010u,  // push {r4, lr}
        0xE1A04000u,  // mov r4, r0
        mrs(14, 1), a32::str(1, 4, kStart),
        loadStore(14, true, false, true, 0, 4, kSlotFlushing / 4),
        loadStore(14, true, false, true, 1, 4, kSlotFlushing / 4 + 1),
        arith(14, MUL, false, 2, 0, 1),
        loadStore(14, false, false, true, 2, 4, kVfp / 4),
        loadStore(14, true, true, true, 0, 4, kSlotFlushing / 4),
        loadStore(14, true, true, true, 1, 4, kSlotFlushing / 4 + 2),
        same3(1, 0, 13, 1, false, 2, 0, 1),
        loadStore(14, false, false, true, 4, 4, kNeon / 4),
        a32::ldr(12, 4, kSlotGetpid), a32::kBlxR12,
        mrs(14, 1), a32::str(1, 4, kAfter),
        0xE1A00001u,  // mov r0, r1
        0xE8BD8010u,  // pop {r4, pc}
    };
}

// A function with no float instruction in it: a trap the bridge answers, and
// FPSCR read, which is no arithmetic.
std::vector<uint32_t> integers() {
    using namespace guestasm::vfpasm;
    return {
        0xE92D4010u,  // push {r4, lr}
        0xE1A04000u,  // mov r4, r0
        a32::ldr(12, 4, kSlotGetpid), a32::kBlxR12,
        mrs(14, 1), a32::str(1, 4, kAfter),
        0xE1A00001u,  // mov r0, r1
        0xE8BD8010u,  // pop {r4, pc}
    };
}

// What the hooks saw.
struct Seen {
    std::atomic<uint32_t> getpid{UINT32_MAX};
    // The FPCR the bridge found at a getpid, and the guest's FPSCR then, by
    // whose (kByRoutine and the rest).
    std::atomic<uint64_t> at_bridge[kWays] = {};
    std::atomic<uint32_t> fpscr_at_bridge[kWays] = {};
    std::atomic<bool> bridged[kWays] = {};
    // The FPCR the C++ found at the routine's SVC.
    std::atomic<uint64_t> at_svc{0};
    std::atomic<bool> svced{false};
    std::atomic<uint64_t> at_pad{0};
    std::atomic<bool> padded{false};
    // Which is under way.
    std::atomic<int> who{kByRoutine};
};
Seen g_seen;

inline int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge) {
    std::string err;
    if (!memory.mapRange(kBase, kSpan, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    memset(memory.host(kBase), 0, kSpan);
    const std::vector<uint32_t> words = routine(), back = callback(), whole = integers();
    for (size_t i = 0; i < words.size(); ++i) memory.write<uint32_t>(kRoutine + uint32_t(i) * 4, words[i]);
    for (size_t i = 0; i < back.size(); ++i) memory.write<uint32_t>(kCallback + uint32_t(i) * 4, back[i]);
    for (size_t i = 0; i < whole.size(); ++i) memory.write<uint32_t>(kIntegers + uint32_t(i) * 4, whole[i]);
    noteCodeCopiedOutOfAnImage(kRoutine, 0x800);
    // A page nobody mapped, for the fault.
    uint32_t bad = kBase + kSpan;
    while (memory.isMapped(bad) && bad < kBase + 0x100000u) bad += 0x10000u;
    const uint32_t getpid = loader.trapForSymbol("_getpid");
    const uint32_t cb_trap = loader.trapForSymbol("_ios32_fpcr_boundary_callback");
    const uint32_t thr_trap = loader.trapForSymbol("_ios32_fpcr_boundary_thread");
    const uint32_t queue_trap = loader.trapForSymbol("_ios32_fpcr_boundary_queue");
    const uint32_t bsearch_trap = loader.trapForSymbol("_bsearch");
    const uint32_t feclear_trap = loader.trapForSymbol("_feclearexcept");
    const uint32_t fetest_trap = loader.trapForSymbol("_fetestexcept");
    if (!getpid || !cb_trap || !thr_trap || !queue_trap || !bsearch_trap || !feclear_trap || !fetest_trap ||
        memory.isMapped(bad)) {
        printf("  no room for the traps or the unmapped page this needs\n");
        return 1;
    }
    memory.write<uint32_t>(kR + kMode, kGuestMode);
    memory.write<uint32_t>(kR + kGetpid, getpid);
    memory.write<uint32_t>(kR + kCbTrap, cb_trap);
    memory.write<uint32_t>(kR + kThrTrap, thr_trap);
    memory.write<uint32_t>(kR + kQueueTrap, queue_trap);
    memory.write<uint32_t>(kR + kBsearchTrap, bsearch_trap);
    memory.write<uint32_t>(kR + kCompar, kCallback);
    memory.write<uint32_t>(kR + kBsKey, kR + kSlots + (kByBsearch - 1) * kSlotSize);
    memory.write<uint32_t>(kR + kBsBase, kR + kBsElem);
    memory.write<uint32_t>(kR + kFeclearTrap, feclear_trap);
    memory.write<uint32_t>(kR + kFetestTrap, fetest_trap);
    memory.write<uint32_t>(kR + kBad, bad);
    const uint32_t flushing[4] = {0x00000010u, 0x3F800000u, 0x3F800000u, 0x3F800000u};
    const uint32_t rounding[4] = {0x3F800000u, 0x3F800000u, 0x33C00000u, 0x33C00000u};
    for (int i = 0; i < 4; ++i) {
        memory.write<uint32_t>(kR + kFlushing + uint32_t(i) * 4, flushing[i]);
        memory.write<uint32_t>(kR + kRounding + uint32_t(i) * 4, rounding[i]);
    }
    for (uint32_t s = 0; s < kSlotCount; ++s) {
        const uint32_t slot = kR + kSlots + s * kSlotSize;
        memory.write<uint32_t>(slot + kSlotGetpid, getpid);
        for (int i = 0; i < 4; ++i) memory.write<uint32_t>(slot + kSlotFlushing + uint32_t(i) * 4, flushing[i]);
    }
    const uint32_t getpid_idx = loader.importIndexForTrap(getpid);
    const uint32_t cb_idx = loader.importIndexForTrap(cb_trap);
    const uint32_t thr_idx = loader.importIndexForTrap(thr_trap);
    const uint32_t queue_idx = loader.importIndexForTrap(queue_trap);
    const uint32_t bsearch_idx = loader.importIndexForTrap(bsearch_trap);
    g_seen.getpid.store(getpid_idx);
    setFpcrAtDispatch([](uint64_t fpcr, const Interpreter& in, uint32_t import_index) {
        if (import_index == kFpcrAtSupervisorCall) {
            g_seen.at_svc.store(fpcr);
            g_seen.svced.store(true);
            return;
        }
        if (import_index != g_seen.getpid.load()) return;
        const int who = g_seen.who.load();
        g_seen.at_bridge[who].store(fpcr);
        g_seen.fpscr_at_bridge[who].store(in.cpu().fpscr);
        g_seen.bridged[who].store(true);
    });
    setGuardFaultHook([](Interpreter&, GuardFault* fault) {
        g_seen.at_pad.store(fpcrRead());
        g_seen.padded.store(true);
        fault->pc += 4;
        return true;
    });

    int wrong = 0;
    auto say = [&](bool ok, const char* where, const std::string& what) {
        if (!ok) ++wrong;
        printf("  %s: %s%s\n", where, what.c_str(), ok ? "" : " -- NOT as it should be");
    };
    auto hex = [](uint64_t v) {
        char b[24];
        snprintf(b, sizeof b, "%#010llx", (unsigned long long)v);
        return std::string(b);
    };
    // The guest's FPSCR less its flags, cumulative and compared: what a mode is.
    auto mode = [](uint32_t fpscr) { return fpscr & ~(kFpscrFlags | 0xF0000000u); };
    auto mirrored = [](uint64_t fpcr) { return static_cast<uint32_t>(fpcr) & kFpscrMirrored; };

    const uint64_t original = fpcrRead();
    const uint64_t host = original | kHostFz;
    fpcrWrite(host);
    // The session has run guest code from here, which callGuest asks.
    {
        Interpreter warm(img, memory, loader);
        warm.cpu().lr() = 0;
        bridge.dispatch(warm, getpid_idx);
    }
    // Integers alone, before anything else has run: FPCR is written at
    // neither end of it.
    uint64_t int_before = 0, int_after = 0, int_result = 0;
    bool int_ok = false;
    std::string int_why;
    {
        g_seen.who.store(kByIntegers);
        int_before = fpcrRead();
        int_ok = bridge.callGuestPointer(kIntegers, {kR + kSlots + (kSlotCount - 1) * kSlotSize}, {}, &int_result,
                                         &int_why);
        int_after = fpcrRead();
        g_seen.who.store(kByRoutine);
        // What the routine and its callbacks leave is theirs to answer for.
        fpcrWrite(host);
    }
    Interpreter probe(img, memory, loader);
    probe.setUseRecompiler(false);
    probe.setRecompilerInner(false);
    probe.cpu().sp() = kStack;
#if IOS32_JIT
    std::unique_ptr<Jit> jit = std::make_unique<Jit>(probe);
#endif
    std::vector<uint64_t> at_stops;
    uint64_t cb_before = 0, cb_after = 0, thr_exit = 0, queue_before = 0, queue_after = 0;
    bool cb_ok = false, thr_ok = false, queue_ok = false;
    std::string why;
    StopReason st = probe.callPointer(kRoutine, {kR}, 1ull << 32);
    while (st == StopReason::ImportTrap) {
        const uint32_t imp = probe.stopImport();
        at_stops.push_back(fpcrRead());
        if (imp == cb_idx || imp == thr_idx || imp == queue_idx) {
            if (imp == cb_idx) {
                g_seen.who.store(kByCallback);
                cb_before = fpcrRead();
                uint64_t result = 0;
                cb_ok = bridge.callGuestPointer(kCallback, {kR + kSlots}, {}, &result, &why);
                cb_after = fpcrRead();
            } else if (imp == thr_idx) {
                g_seen.who.store(kByThread);
                const uint32_t id = bridge.createThread(kCallback, kR + kSlots + kSlotSize);
                const auto t0 = std::chrono::steady_clock::now();
                while (id && !bridge.threadFinished(id) && std::chrono::steady_clock::now() - t0 < std::chrono::seconds(10))
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                thr_ok = id && bridge.threadFinished(id);
                if (thr_ok) thr_exit = bridge.threadExitValue(id);
            } else {
                g_seen.who.store(kByQueue);
                struct Queued {
                    ObjCBridge* bridge = nullptr;
                    uint64_t before = 0, after = 0;
                    bool ok = false;
                    std::string why;
                    dispatch_semaphore_t done = nullptr;
                } q;
                q.bridge = &bridge;
                q.done = dispatch_semaphore_create(0);
                dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), &q, [](void* p) {
                    Queued& q = *static_cast<Queued*>(p);
                    q.before = fpcrRead();
                    uint64_t result = 0;
                    q.ok = q.bridge->callGuestPointer(kCallback, {kR + kSlots + 2 * kSlotSize}, {}, &result,
                                                      &q.why);
                    q.after = fpcrRead();
                    dispatch_semaphore_signal(q.done);
                });
                queue_ok = dispatch_semaphore_wait(q.done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0 &&
                           q.ok;
                queue_before = q.before;
                queue_after = q.after;
                if (!q.ok) why = q.why;
            }
            g_seen.who.store(kByRoutine);
            probe.cpu().pc() = probe.cpu().lr() & ~1u;
        } else {
            // bsearch's comparator is called back from inside the trap.
            if (imp == bsearch_idx) g_seen.who.store(kByBsearch);
            const bool handled = bridge.dispatch(probe, imp).handled;
            g_seen.who.store(kByRoutine);
            if (!handled) break;
        }
        st = probe.run(1ull << 32);
    }
    const uint64_t after_run = fpcrRead();
    fpcrWrite(original);
    setFpcrAtDispatch(nullptr);
    setGuardFaultHook(nullptr);

    const bool on = fpMode();
    printf("  the mode is %s; the host's FPCR on this thread %s, the guest's FPSCR %s\n",
           on ? "the host's FPCR's while guest code runs" : "not emulated (IOS32_FP_MODE=0)", hex(host).c_str(),
           hex(kGuestMode).c_str());
    const auto rd = [&](uint32_t at) { return memory.read<uint32_t>(kR + at); };
    say(int_ok && int_before == host && int_after == host && g_seen.bridged[kByIntegers] &&
            g_seen.at_bridge[kByIntegers] == host &&
            mode(static_cast<uint32_t>(int_result)) == (on ? kFpscrStandard : 0u),
        "a callback that is integers alone",
        std::string(int_ok ? "" : "did not return: " + int_why + "; ") + "the host has " + hex(int_before) +
            " before it, " + hex(g_seen.at_bridge[kByIntegers]) + " at its trap and " + hex(int_after) +
            " after, and its FPSCR is " + hex(static_cast<uint32_t>(int_result)));
    say(st == StopReason::Returned, "the routine", std::string("ran to its end: ") + stopReasonName(st));
    bool stops_host = !at_stops.empty();
    for (uint64_t v : at_stops) stops_host = stops_host && v == host;
    say(stops_host, "at each of its stops",
        std::to_string(at_stops.size()) + " stops, the host's FPCR at each" + (stops_host ? "" : " not the host's"));
    // Under the guest's mode where the mode is the host's FPCR's, and the
    // host's own where it is not.
    const bool vfp_guest = on;
    say(rd(kVfpFlushVmsr) == (vfp_guest ? 0x10u : 0u) && rd(kVfpRoundVmsr) == (vfp_guest ? 0x3F800000u : 0x3F800001u),
        "VFP after the guest's VMSR", "with no trap between: a denormal times one " + hex(rd(kVfpFlushVmsr)) +
                                          ", 1 + 3*2^-25 " + hex(rd(kVfpRoundVmsr)));
    say(g_seen.svced && g_seen.at_svc == host, "an SVC the C++ answers",
        std::string(g_seen.svced ? "" : "the hook was not asked; ") + "the C++ found " + hex(g_seen.at_svc));
    say(mode(rd(kAfterSvc)) == kGuestMode && rd(kVfpAfterSvc) == (vfp_guest ? 0x10u : 0u), "...and back in the guest",
        "in the same run: FPSCR " + hex(rd(kAfterSvc)) + ", VFP " + hex(rd(kVfpAfterSvc)));
    say(g_seen.bridged[kByRoutine] && g_seen.at_bridge[kByRoutine] == host,
        "a trap the bridge answers", "the bridge found " + hex(g_seen.at_bridge[kByRoutine]) + " with the guest at " +
                                         hex(g_seen.fpscr_at_bridge[kByRoutine]));
    say(mode(rd(kAfterTrap)) == kGuestMode, "...and back in the guest", "FPSCR " + hex(rd(kAfterTrap)));
    say(rd(kVfpFlush) == (vfp_guest ? 0x10u : 0u) && rd(kVfpRound) == (vfp_guest ? 0x3F800000u : 0x3F800001u),
        "VFP in the guest", "a denormal times one " + hex(rd(kVfpFlush)) + ", 1 + 3*2^-25 " + hex(rd(kVfpRound)));
    say(rd(kNeonFlush) == 0 && rd(kNeonRound) == 0x3F800001u, "NEON in the guest",
        "a denormal times one " + hex(rd(kNeonFlush)) + ", 1 + 3*2^-25 " + hex(rd(kNeonRound)));

    auto slot = [&](uint32_t s, uint32_t at) { return memory.read<uint32_t>(kR + kSlots + s * kSlotSize + at); };
    // What a slot's VFP product is under the FPSCR it started with.
    auto product = [&](uint32_t s) { return (slot(s, kStart) & (1u << 24)) ? 0u : 0x10u; };
    say(cb_ok && cb_before == host && cb_after == host, "a callback on this thread",
        std::string(cb_ok ? "" : "did not return: " + why + "; ") + "the host has " + hex(cb_before) + " before it and " +
            hex(cb_after) + " after");
    // A callback on a thread the guest is on has that thread's FPSCR, as the
    // device's framework called back under the caller's.
    say(!on || mode(slot(0, kStart)) == kGuestMode || mode(slot(0, kStart)) == kFpscrStandard,
        "...the guest", "starts at " + hex(slot(0, kStart)) + ", VFP " + hex(slot(0, kVfp)) + " NEON " +
                            hex(slot(0, kNeon)));
    say(slot(0, kVfp) == (on ? product(0) : 0u) && slot(0, kNeon) == 0, "...its arithmetic",
        "under the FPSCR it started with");
    say(g_seen.bridged[kByCallback] && g_seen.at_bridge[kByCallback] == host, "...a trap the bridge answers there",
        "the bridge found " + hex(g_seen.at_bridge[kByCallback]));
    say(mode(rd(kAfterCb)) == kGuestMode, "...and back in the routine", "FPSCR " + hex(rd(kAfterCb)));

    // A thread of the host's own runs with its FPCR at the default, which
    // flushes nothing: there the guest's products are flushed under its own
    // mode alone.
    const uint32_t fresh = on ? 0u : 0x10u;
    say(thr_ok && slot(1, kStart) == (on ? kFpscrStandard : 0u), "a pthread",
        std::string(thr_ok ? "" : "did not finish; ") + "starts at " + hex(slot(1, kStart)) +
            " whatever its maker's, no flag raised, VFP " + hex(slot(1, kVfp)) + " NEON " + hex(slot(1, kNeon)));
    say(slot(1, kVfp) == fresh && slot(1, kNeon) == fresh &&
            mode(static_cast<uint32_t>(thr_exit)) == mode(slot(1, kStart)),
        "...its arithmetic", "under the FPSCR it started with, and FPSCR as it left " + hex(thr_exit));
    say(g_seen.bridged[kByThread] && mirrored(g_seen.at_bridge[kByThread]) == 0, "...a trap the bridge answers there",
        "the bridge found " + hex(g_seen.at_bridge[kByThread]) + " on a host thread that has the host's default");
    say(mode(rd(kAfterThr)) == kGuestMode, "...and back in the routine", "FPSCR " + hex(rd(kAfterThr)));

    say(queue_ok && queue_before == queue_after && mirrored(queue_before) == 0, "a global queue's worker",
        std::string(queue_ok ? "" : "did not call the guest: " + why + "; ") + "the host has " + hex(queue_before) +
            " before the block and " + hex(queue_after) + " after");
    say(slot(2, kStart) == (on ? kFpscrStandard : 0u) && slot(2, kVfp) == fresh && slot(2, kNeon) == fresh,
        "...the guest", "starts at " + hex(slot(2, kStart)) + ", VFP " + hex(slot(2, kVfp)) + " NEON " +
                            hex(slot(2, kNeon)));
    say(g_seen.bridged[kByQueue] && g_seen.at_bridge[kByQueue] == queue_before, "...a trap the bridge answers there",
        "the bridge found " + hex(g_seen.at_bridge[kByQueue]));
    say(mode(rd(kAfterQueue)) == kGuestMode, "...and back in the routine", "FPSCR " + hex(rd(kAfterQueue)));

    // A callback the bridge makes from inside a trap of the guest's, on the
    // guest's own thread, starts with the FPSCR the guest had at the trap, as
    // the device's framework called back under the caller's: the mode the
    // routine's VMSR wrote.
    const uint32_t bs = kByBsearch - 1;
    say(mode(slot(bs, kStart)) == (on ? kGuestMode : 0u),
        "bsearch's comparator, called back inside the trap",
        "starts at " + hex(slot(bs, kStart)) + ", VFP " + hex(slot(bs, kVfp)) + " NEON " + hex(slot(bs, kNeon)));
    say(slot(bs, kVfp) == (on ? 0x10u : 0u) && slot(bs, kNeon) == 0, "...its arithmetic",
        "under the FPSCR it started with");
    say(g_seen.bridged[kByBsearch] && g_seen.at_bridge[kByBsearch] == host, "...a trap the bridge answers there",
        "the bridge found " + hex(g_seen.at_bridge[kByBsearch]));
    say(mode(rd(kAfterBsearch)) == kGuestMode, "...and back in the routine", "FPSCR " + hex(rd(kAfterBsearch)));

    // DZC is the guest's where the mode is the host's FPCR's, and nothing
    // raised it where it is not.
    const uint32_t dzc = on ? 0x02u : 0u;
    say((rd(kFlagsByVmrs) & 0x02u) == dzc, "the cumulative flags: VMRS after 1/0 in VFP",
        "FPSCR " + hex(rd(kFlagsByVmrs)));
    say((rd(kFlagsCleared) & 0x02u) == 0 && (rd(kFlagsTested) & 0x02u) == dzc,
        "...and fetestexcept, after feclearexcept and after 1/0 again",
        hex(rd(kFlagsCleared)) + " and " + hex(rd(kFlagsTested)));

    say(g_seen.padded && g_seen.at_pad == host, "a fault's landing pad",
        std::string(g_seen.padded ? "" : "the hook was not asked; ") + "the host has " + hex(g_seen.at_pad));
    say(mode(rd(kAfterFault)) == kGuestMode && rd(kVfpAfterFault) == (on ? 0x10u : 0u), "...and back in the routine",
        "FPSCR " + hex(rd(kAfterFault)) + ", VFP " + hex(rd(kVfpAfterFault)));
    say(after_run == host, "when the routine has returned", "the host has " + hex(after_run));
    printf("fpcr-boundary: %d %s\n", wrong, wrong == 1 ? "place not as it should be" : "places not as they should be");
    return wrong ? 1 : 0;
}

}  // namespace fpcrboundary

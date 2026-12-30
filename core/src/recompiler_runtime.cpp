// Runtime services for recompiled guest code.
//
// Recompiled functions and the interpreter share one CpuState: the generated C
// takes a RecompilerCpu*, which is the same object. That is what lets an
// untranslated instruction be interpreted in the middle of a compiled function
// and have the result be visible to the code around it.
#include <cstddef>
#include <unordered_map>

#include "ios32/recompiler_runtime.h"

#include <algorithm>
#include <unordered_set>
#include <cstdio>
#include <pthread.h>
#include <string>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/objc_bridge.h"

namespace ios32 {
namespace {

// The interpreter whose state the generated code is operating on. Thread-local
// because a guest callback can re-enter with its own.
thread_local Interpreter* g_interpreter = nullptr;
thread_local ObjCBridge* g_bridge = nullptr;
// The interpreter that last ran an instruction on this thread under a memory
// watch. g_interpreter is only set across a hand-off to compiled code, and a thread
// that runs interpreted throughout -- TiCore's KrollContext, which freed the
// bytecode a guest then branched through -- left a report with no caller.
thread_local Interpreter* g_watch_interpreter = nullptr;

// Sorted view over the generated table, for binary search.
uint64_t g_entries = 0;



}  // namespace

std::vector<std::pair<uint32_t, Ios32Fn>>* g_fns = nullptr;
std::unordered_set<uint32_t>* g_leafsafe = nullptr;

void recompilerSetBridge(ObjCBridge* bridge) { g_bridge = bridge; }

Interpreter* recompilerSetInterpreter(Interpreter* interpreter) {
    Interpreter* prev = g_interpreter;
    g_interpreter = interpreter;
    return prev;
}

Interpreter* recompilerInterpreter() { return g_interpreter; }

void recompilerNoteWatchInterpreter(Interpreter* interpreter) { g_watch_interpreter = interpreter; }

void recompilerForgetWatchInterpreter(const Interpreter* interpreter) {
    if (g_watch_interpreter == interpreter) g_watch_interpreter = nullptr;
}

std::string recompilerDescribeWriter() {
    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);
    char buf[256];
    int at = snprintf(buf, sizeof buf, " on thread %llu", (unsigned long long)tid);
    Interpreter* in = g_interpreter ? g_interpreter : g_watch_interpreter;
    if (!in) return buf;
    // The registers are current: the generated code keeps them in the shared
    // CpuState, and the call out to the reporter makes it store them first.
    const CpuState& c = in->cpu();
    GuestMemory& memory = in->memoryRef();
    at += snprintf(buf + at, sizeof buf - at, ", lr %#x, called from", c.r[14]);
    uint32_t fp = c.r[7];
    for (int i = 0; i < 8 && at > 0 && at < static_cast<int>(sizeof buf) - 12; ++i) {
        if (!fp || !memory.isMapped(fp) || !memory.isMapped(fp + 7)) break;
        at += snprintf(buf + at, sizeof buf - at, " %#x", memory.read<uint32_t>(fp + 4));
        const uint32_t next = memory.read<uint32_t>(fp);
        if (next <= fp) break;
        fp = next;
    }
    static const bool registers = getenv("IOS32_MWATCH_REGS") != nullptr;
    if (!registers) return buf;
    std::string said = buf;
    said += "; r0-r12";
    for (int k = 0; k < 13; ++k) {
        snprintf(buf, sizeof buf, " %#x", c.r[k]);
        said += buf;
    }
    return said;
}

bool recompilerWriterIsUnder(uint32_t pc, uint32_t lo, uint32_t hi) {
    Interpreter* in = g_interpreter ? g_interpreter : g_watch_interpreter;
    if (!in) return false;
    const auto within = [&](uint32_t at) { return (at & ~1u) >= lo && (at & ~1u) < hi; };
    const CpuState& c = in->cpu();
    if (within(pc) || within(c.r[14])) return true;
    GuestMemory& memory = in->memoryRef();
    uint32_t fp = c.r[7];
    // Deeper than the eight a line names: what is asked about may be far up.
    for (int i = 0; i < 64; ++i) {
        if (!fp || !memory.isMapped(fp) || !memory.isMapped(fp + 7)) return false;
        if (within(memory.read<uint32_t>(fp + 4))) return true;
        const uint32_t next = memory.read<uint32_t>(fp);
        if (next <= fp) return false;
        fp = next;
    }
    return false;
}

void recompilerInit() {
    // Registration comes from the generated table -- its constructor, or the
    // per-app entry point the launcher calls -- so there is nothing to do here
    // beyond making the empty case well defined.
    if (!g_fns) g_fns = new std::vector<std::pair<uint32_t, Ios32Fn>>();
    if (!g_leafsafe) g_leafsafe = new std::unordered_set<uint32_t>();
}

void recompilerDisableRange(uint32_t lo, uint32_t hi) {
    ios32_no_recompiler_lo = lo;
    ios32_no_recompiler_hi = hi;
}

bool recompilerLeafSafe(uint32_t addr) {
    return g_leafsafe && g_leafsafe->count(addr) != 0;
}

Ios32Fn recompilerLookup(uint32_t addr) {
    if (!g_fns) return nullptr;
    if (addr >= ios32_no_recompiler_lo && addr < ios32_no_recompiler_hi) return nullptr;
    auto it = std::lower_bound(g_fns->begin(), g_fns->end(),
                               std::make_pair(addr, (Ios32Fn) nullptr));
    if (it != g_fns->end() && it->first == addr) return it->second;
    return nullptr;
}

// The translated function whose body contains `addr`, if any. Containment is
// judged against the next function's start, which over-counts by whatever
// padding sits between them -- harmless, because the caller hands the address
// to the function's own label switch, and padding is never a label.
std::vector<std::pair<uint32_t, Ios32Fn>>* g_loops = nullptr;

// The compiled body to re-enter for a loop-head pc, or null if that pc is not
// a recorded loop head. Authoritative -- the table holds exactly the entry
// switch cases the emitter wrote -- so unlike a containing-function guess it
// can never land in a body that does not host the pc.
Ios32Fn recompilerLoopEntry(uint32_t addr) {
    if (!g_loops) return nullptr;
    if (addr >= ios32_no_recompiler_lo && addr < ios32_no_recompiler_hi) return nullptr;
    auto it = std::lower_bound(g_loops->begin(), g_loops->end(),
                               std::make_pair(addr, (Ios32Fn) nullptr));
    if (it != g_loops->end() && it->first == addr) return it->second;
    return nullptr;
}

unsigned recompilerFunctionCount() { return g_fns ? (unsigned)g_fns->size() : 0; }

uint64_t recompilerEntries() { return g_entries; }
void recompilerCountEntry() { ++g_entries; }

}  // namespace ios32

extern "C" {
// The memory watch's bounds and reporter, reachable from the generated C.
// Compiled stores check these directly; see g_watch in recompiler_runtime.h for why the
// interpreter's copy was not enough.
uint32_t ios32_mwatch_lo = 0, ios32_mwatch_hi = 0;

void ios32_mwatch_note(uint32_t addr, unsigned size, uint64_t value) {
    ios32::detail::reportWrite(addr, size, value);
}


// The generated code is compiled against RecompilerCpu and run against CpuState
// through a cast; these are the fields it touches, pinned so a drifted layout
// is a compile error here rather than corruption at run time.
static_assert(offsetof(ios32::CpuState, r) == offsetof(RecompilerCpu, r), "r");
static_assert(offsetof(ios32::CpuState, d) == offsetof(RecompilerCpu, d), "d");
static_assert(offsetof(ios32::CpuState, halted) == offsetof(RecompilerCpu, halted),
              "halted");
static_assert(offsetof(ios32::CpuState, fuel) == offsetof(RecompilerCpu, fuel),
              "fuel");
static_assert(offsetof(ios32::CpuState, resume_pc) ==
              offsetof(RecompilerCpu, resume_pc), "resume_pc");
static_assert(offsetof(ios32::CpuState, entry_pc) ==
              offsetof(RecompilerCpu, entry_pc), "entry_pc");

uint8_t* ios32_guest_base = nullptr;
unsigned long long ios32_fuel_outs = 0;

// A range of guest addresses to run interpreted even though translated code
// exists for them. The interpreter is the reference implementation, so
// disabling a range and watching a difference disappear bisects a
// miscompilation down to one function in a handful of runs.
uint32_t ios32_no_recompiler_lo = 0, ios32_no_recompiler_hi = 0;

void ios32_register_loop_entries(const uint32_t* pcs,
                                 void (*const* impls)(RecompilerCpu*),
                                 unsigned count) {
    using namespace ios32;
    if (!g_loops) g_loops = new std::vector<std::pair<uint32_t, Ios32Fn>>();
    g_loops->reserve(g_loops->size() + count);
    for (unsigned i = 0; i < count; ++i)
        g_loops->emplace_back(pcs[i], impls[i]);
    std::sort(g_loops->begin(), g_loops->end());
}

void ios32_register_functions(const uint32_t* addrs, const Ios32Fn* impls,
                              const unsigned char* leafsafe, unsigned count) {
    using namespace ios32;
    recompilerInit();
    g_fns->reserve(g_fns->size() + count);
    for (unsigned i = 0; i < count; ++i) {
        g_fns->emplace_back(addrs[i], impls[i]);
        if (leafsafe && leafsafe[i]) g_leafsafe->insert(addrs[i]);
    }
    std::sort(g_fns->begin(), g_fns->end());
}

void recompilerReset(void) {
    using namespace ios32;
    // Cleared rather than freed: recompilerInit's allocation is the thing that
    // makes an unregistered lookup well defined, and a session that has ended
    // can still be dispatched into by a UIKit callback the guest scheduled.
    if (g_fns) g_fns->clear();
    if (g_leafsafe) g_leafsafe->clear();
    if (g_loops) g_loops->clear();
}

void ios32_dispatch(RecompilerCpu* c, uint32_t target) {
    using namespace ios32;
    if (c->halted) return;
    if (Ios32Fn fn = recompilerLookup(target)) {
        Interpreter* in0 = g_interpreter;
        if (in0) in0->enterCompiled();
        fn(c);
        if (in0) in0->leaveCompiled();
        return;
    }
    // Not a translated entry point -- a symbol stub, or code the map never
    // reached. This used to interpret in place, one instruction at a time,
    // servicing import traps in a loop of its own; that loop was where a
    // thread could neither park (nowhere to leave a pc under the C stack) nor
    // run at speed (a full run-loop entry per instruction). Both problems are
    // the same problem: the interpreter was being run from underneath the
    // compiled frames instead of above them.
    //
    // So: unwind instead. resume_pc carries the destination, halted folds the
    // compiled stack, and whoever entered the outermost body -- the thread
    // gate, or the main context's call root -- continues interpreting there
    // at full speed, with traps, parks and slices all handled by the one loop
    // that already knows how. The compiled frames are abandoned, and nothing
    // is lost with them: at every instruction boundary the registers and the
    // guest stack are the guest's own, and the code the frames were compiled
    // from is still right there to interpret.
    //
    // With one narrow exception. Compiled decode loops call memcpy and the
    // libgcc division helpers per block, and unwinding the whole stack for
    // each of those is what held the music at forty per cent of real time. An
    // import whose handler provably completes -- sets the registers, puts the
    // pc back on the return address, touches no scheduling -- can be serviced
    // right here and the caller carries on. The list is a whitelist, not a
    // classification: everything that waits, yields, or can hand control to
    // other guest code (msgSend above all) still unwinds.
    Interpreter* in = g_interpreter;
    if (in && g_bridge) {
        struct Stub { uint32_t idx, trap; bool fastpath; };
        static std::unordered_map<uint32_t, Stub>* stubs =
            new std::unordered_map<uint32_t, Stub>();
        auto it = stubs->find(target);
        if (it == stubs->end()) {
            Stub st{UINT32_MAX, 0, false};
            GuestMemory& memory = in->memoryRef();
            // `ldr pc, [pc, #imm]`: a stub's one instruction, whose literal
            // the loader pointed at the import's trap.
            uint32_t instruction = memory.read<uint32_t>(target);
            if ((instruction & 0xFFFFF000u) == 0xE59FF000u) {
                st.trap = memory.read<uint32_t>(target + 8 + (instruction & 0xFFFu));
                st.idx = in->loaderRef().importIndexForTrap(st.trap);
                if (st.idx != UINT32_MAX) {
                    static const char* const kInPlace[] = {
                        "_memcpy", "___memcpy_chk", "_memmove", "_memset",
                        "___memset_chk", "_memcmp", "_strlen", "_malloc",
                        "_free", "_calloc", "_realloc", "___udivsi3",
                        "___umodsi3", "___divsi3", "___modsi3",
                    };
                    const std::string& sym =
                        in->loaderRef().imports()[st.idx].symbol;
                    for (const char* w : kInPlace) {
                        if (sym == w) { st.fastpath = true; break; }
                    }
                }
            }
            it = stubs->emplace(target, st).first;
        }
        if (it->second.fastpath) {
            // The pc sits on the trap, exactly as if the interpreter had
            // stepped through the stub; the handler's returnToGuest puts it
            // on the return address, which is the completion test.
            in->cpu().pc() = it->second.trap;
            uint32_t back = c->r[14] & ~1u;
            BridgeResult br = g_bridge->dispatch(*in, it->second.idx);
            if (br.handled && (in->cpu().pc() & ~1u) == back) return;
            fprintf(stderr, "ios32: in-place import did not complete\n");
            c->halted = 1;
            return;
        }
    }
    c->resume_pc = target ? target : 0xFFFFFFFFu;
    c->halted = 1;
}

uint32_t ios32_interpreter_one(RecompilerCpu* c, uint32_t pc) {
    using namespace ios32;
    if (c->halted) return pc;
    Interpreter* in = g_interpreter;
    if (!in) return pc;
    uint32_t next = in->stepOne(pc);
    // stepOne returns the same pc when it could not execute; that is a stop.
    if (next == pc) c->halted = 1;
    return next;
}

void ios32_import(RecompilerCpu* c, uint32_t trap_addr) {
    ios32_dispatch(c, trap_addr);
}

}  // extern "C"

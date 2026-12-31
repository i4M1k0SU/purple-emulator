// ARMv7-A user-mode CPU state and the IR interpreter.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "ios32/guest_memory.h"
#include "ios32/image.h"
#include "ios32/ir.h"
#include "ios32/recompiler_runtime.h"
#include "ios32/rust/interpreter.h"

namespace ios32 {

// Whose answers the processor gives where ARMv7 leaves them to it: an iPhone
// 5's, or those of the deleted C++ interpreter the records are of
// (rust/crates/ios32-ir/src/answers.rs). IOS32_DEVICE_ANSWERS, read once a
// process (=0 is the records'), and setDeviceAnswers for a probe that holds
// such a record.
namespace detail {
extern bool g_device_answers;
}
void setDeviceAnswers(bool iphone);

struct CpuState {
    // 32 wide, of which 16 are the guest's, and r[16] TPIDRURW, the thread's
    // word user code reads and writes with MRC and MCR; see RecompilerCpu.
    uint32_t r[32] = {};
    bool n = false, z = false, c = false, v = false;
    // VFPv3-D32: d0-d31, with s0-s31 aliased onto the halves of d0-d15.
    uint64_t d[32] = {};
    // FPSCR condition flags, moved into APSR by vmrs.
    bool fn = false, fz = false, fc = false, fv = false;

    float s(uint8_t i) const {
        uint32_t bits = static_cast<uint32_t>(d[i >> 1] >> ((i & 1) * 32));
        float f;
        __builtin_memcpy(&f, &bits, 4);
        return f;
    }
    void setS(uint8_t i, float f) {
        uint32_t bits;
        __builtin_memcpy(&bits, &f, 4);
        uint64_t& slot = d[i >> 1];
        if (i & 1) slot = (slot & 0xFFFFFFFFull) | (static_cast<uint64_t>(bits) << 32);
        else slot = (slot & ~0xFFFFFFFFull) | bits;
    }
    uint32_t sBits(uint8_t i) const {
        return static_cast<uint32_t>(d[i >> 1] >> ((i & 1) * 32));
    }
    void setSBits(uint8_t i, uint32_t bits) {
        uint64_t& slot = d[i >> 1];
        if (i & 1) slot = (slot & 0xFFFFFFFFull) | (static_cast<uint64_t>(bits) << 32);
        else slot = (slot & ~0xFFFFFFFFull) | bits;
    }
    double dbl(uint8_t i) const {
        double v;
        __builtin_memcpy(&v, &d[i], 8);
        return v;
    }
    void setDbl(uint8_t i, double v) { __builtin_memcpy(&d[i], &v, 8); }
    // The local half of the exclusive monitor, one per guest thread exactly as
    // ARM's own local monitor is one per processor. LDREX records the address,
    // the access width and -- the part hardware does not need -- the value it
    // read; STREX compares all three and then swaps the word atomically, so the
    // store only lands if nothing changed it in between. See
    // GuestMemory::compareExchange for why the value is what is tagged.
    uint32_t excl_addr = 0;
    uint32_t excl_val = 0;
    bool excl_valid = false;
    // 1, 2, 4 or 8. A STREXH against an LDREX reservation must fail, so the
    // width is part of what is compared.
    uint8_t excl_size = 0;
    // Mirrors RecompilerCpu::halted; see recompiler_runtime.h.
    bool halted = false;
    // Fuel for compiled execution, decremented at every backward branch a
    // compiled body takes. Zero is "keep running for ever", which is what the
    // main context wants; a guest thread's gate sets it to the slice that
    // remains, so a spin-wait compiled into a tight loop runs out and hands
    // the processor back instead of hanging the scheduler. When it runs out,
    // the body stores the loop target here, raises halted, and unwinds; the
    // registers are already exactly the guest's own at that boundary, so the
    // interpreter resumes at resume_pc as if nothing had ever been compiled.
    uint32_t fuel = 0;
    uint32_t resume_pc = 0;
    uint32_t entry_pc = 0;
    // FPSCR, less its four condition flags, which live in fn/fz/fc/fv above
    // so that VCMP can write them without a read-modify-write. Zero is the
    // reset value and means length 1, stride 1 -- every VFP instruction
    // scalar, which is what every compiler since 2005 emits.
    //
    // The fields that matter here are LEN (18:16) and STRIDE (21:20). A guest
    // that sets LEN is asking for VFP's short vectors, where one
    // data-processing instruction steps through up to eight registers; see
    // Interpreter::fpOp. Unity's armv6 matrix code is written that way, and
    // reads the register back, ors the length in, writes it, and clears it
    // again before it returns.
    uint32_t fpscr = 0;
    // The upper word of what LDREXD read, beside excl_val's lower; excl_size
    // is 8 for that reservation. Last, so that the shared layout before it is
    // unchanged; see RecompilerCpu.
    uint32_t excl_val_hi = 0;
    // APSR.GE, bits 0-3, one a byte: set by the parallel adds and subtracts,
    // read by SEL, and the 19:16 of what MRS reads and APSR_g writes. Last, for
    // the reason excl_val_hi is; compiled code defers every instruction that
    // touches it to the interpreter.
    uint32_t ge = 0;

    // The whole register as the guest sees it: the stored fields with the
    // condition flags put back on top.
    uint32_t fpscrValue() const {
        return (fpscr & 0x0FFFFFFFu) | (static_cast<uint32_t>(fn) << 31) |
               (static_cast<uint32_t>(fz) << 30) |
               (static_cast<uint32_t>(fc) << 29) |
               (static_cast<uint32_t>(fv) << 28);
    }
    // The bits of FPSCR a write keeps, as an iPhone 5 keeps them: 0xffffffff
    // written reads back 0xfff7009f. The trap enables (8-12, 15) and the
    // reserved bits (5, 6, 13, 14, 19) read as nought, as on a VFP that does
    // not trap. The Rust's FPSCR_WRITABLE.
    static constexpr uint32_t kFpscrWritable = 0xFFF7009Fu;
    void setFpscr(uint32_t v) {
        // Bit 28 of the field is kept: kFpscrPending (ios32/fp_mode.h), which
        // is none of the register's.
        fpscr = (v & (detail::g_device_answers ? kFpscrWritable : 0xFFFFFFFFu) & 0x0FFFFFFFu) |
                (fpscr & 0x10000000u);
        fn = (v >> 31) & 1;
        fz = (v >> 30) & 1;
        fc = (v >> 29) & 1;
        fv = (v >> 28) & 1;
    }
    // Elements per VFP data-processing instruction, 1-8.
    uint32_t fpLen() const { return ((fpscr >> 16) & 7) + 1; }
    // Registers stepped between elements. The field only has two defined
    // values: 0b00 is one and 0b11 is two.
    uint32_t fpStride() const { return ((fpscr >> 20) & 3) == 3 ? 2u : 1u; }

    uint32_t& sp() { return r[13]; }
    uint32_t& lr() { return r[14]; }
    uint32_t& pc() { return r[15]; }
};

enum class StopReason {
    Running,
    ImportTrap,       // branched into the import trap page
    Undefined,        // hit a UDF
    UnsupportedOp,    // IR op not implemented in the interpreter yet
    SimdNotLowered,   // VFP/NEON, deliberately deferred
    NoCode,           // pc has no IR record
    UnverifiedCode,   // reached a record from the linear sweep, IOS32_STRICTCODE
    Supervisor,       // svc
    MemoryFault,      // touched an unmapped guest page
    StepLimit,
    Returned,         // returned to the sentinel address
};

const char* stopReasonName(StopReason r);

class Interpreter;
class FpGuestScope;
enum class StandinId : uint32_t;

// A fault at an instruction the interpreter can take up again, offered to
// whoever might answer it before it becomes StopReason::MemoryFault: the
// address touched, the instruction that touched it and which set that is in,
// and whether the access was a store. The register file is the interpreter's
// own, as it stood before that instruction, with the pc on the instruction.
//
// A hook that answers true has put the registers the thread is to go on with
// into that file, and the pc and the instruction set into the record; the run
// goes on from there. One that answers false has changed nothing, and the
// fault is what it always was.
//
// This is how a guest's own Mach exception handler gets to answer a fault in a
// page the guest closed -- see ObjCBridge::raiseGuardFault -- and it is asked
// only once the fault has happened, on the landing pad, so a run that never
// faults never hears of it.
struct GuardFault {
    uint32_t addr = 0;
    uint32_t pc = 0;
    bool thumb = false;
    bool write = false;
};
using GuardFaultHook = bool (*)(Interpreter& interpreter, GuardFault* fault);
// One for the process. Null, which is how it starts, offers nothing.
void setGuardFaultHook(GuardFaultHook hook);

// Turns host SIGSEGV/SIGBUS raised inside the guest window into a
// StopReason::MemoryFault instead of killing the process. Unmapped guest
// memory is left PROT_NONE precisely so wild guest pointers fault, which is
// only useful if the fault is reportable. Call once before running anything.
void installFaultHandler(const GuestMemory& memory);
// The alternate signal stack that handler needs, for the calling thread. Split
// out of the above because the disposition is process-wide and the stack is
// not: sigaltstack is a property of the thread that calls it, so every host
// thread that is about to run guest code arms its own, or a stack overflow on
// that thread kills the process with nothing said. Idempotent, and one
// thread_local test after the first call.
void armFaultStack();
// Hands this thread's alternate stack back for the next thread to use, and
// tells the kernel not to signal onto it here any more. Half a megabyte each,
// so a host thread that is about to end and will run no more guest code calls
// this; a thread that lives as long as the session need not. After it, guest
// code must not run on this thread again without arming one afresh.
void releaseFaultStack();
// How many alternate stacks this process has allocated, ever. The pool exists
// to keep that number near the number of threads that run guest code at once
// rather than the number that have ever done so; see m32run --faultstacks.
uint64_t faultStacksMade();

// What TPIDRURO reads for the context running on this host thread: the base of
// its pthread TSD array, the one pthread_getspecific and pthread_setspecific
// keep their values in, so a key read inline and a key read through the call
// are the same word. Set by the bridge that owns the contexts; null, and the
// register reads zero, when there is none.
extern Ios32TlsBase ios32_guest_tls_base;

class LibcBridge;

// Which imports the interpreter answers inside its own loop, without stopping.
//
// Everything else stops exactly as it always did: the loop returns
// StopReason::ImportTrap, the caller runs ObjCBridge::dispatch, and the loop is
// re-entered. That round trip is 33 ns on this Mac (--bench, "host call
// re-entry") and it is charged per trap however small the trap is -- so for a
// pair of guest words it is the entire price. An il2cpp guest is what
// made it matter: an always-on heartbeat over one 48-second launch counted
// 29,246,341 traps in five seconds over eleven symbols, of which
// __Unwind_SjLj_Register and __Unwind_SjLj_Unregister are 50% each. il2cpp
// emits the pair around every C# method with a try block, so Unity's Mono class
// walk is made of nothing else.
//
// The classification is a byte per import, made once by
// ObjCBridge::classifyImports and read-only afterwards. It is deliberately
// *not* the same array as ObjCBridge::unlocked_: that one says "no bridge lock
// is needed", which is a weaker claim than "the interpreter can do the whole of
// this itself", and the two lists must be able to disagree without either
// silently following the other.
enum class FastImport : uint8_t {
    No = 0, SjljPush, SjljPop,
    // The compiler's integer helpers: armv7 has no divide instruction, so
    // every / and % on a guest int is one of these. Registers in, registers
    // out, nothing else touched. See Interpreter::fastImport.
    UDivSi, UModSi, DivSi, ModSi, UDivDi, UModDi, DivDi, ModDi, MulDi,
    // And its floating-point ones, the soft-float spellings and the `vfp`
    // ones Apple's runtime calls with the operands in core registers: a double
    // in a register pair, a float in one register, the result back in r0 (and
    // r1). One Cmp each answers all six ordered comparisons, which return the
    // same three-way value. LibcBridge's arm is the specification.
    AddDf, SubDf, MulDf, DivDf, NegDf, AddSf, SubSf, MulSf, DivSf, NegSf,
    // The comparisons, seven to a block in FloatCmp's order -- eq, ne, lt, le,
    // gt, ge, unord -- one block per spelling and precision, because the two
    // spellings do not answer the same thing; see floatCompare.
    CmpDf, CmpDfLast = CmpDf + 6, CmpSf, CmpSfLast = CmpSf + 6,
    VfpCmpDf, VfpCmpDfLast = VfpCmpDf + 6, VfpCmpSf, VfpCmpSfLast = VfpCmpSf + 6,
    ExtendSfDf, TruncDfSf,
    FloatSiDf, FloatSiSf, FloatUnsSiDf, FloatUnsSiSf,
    FixDfSi, FixSfSi, FixUnsDfSi, FixUnsSfSi,
    FixUnsDfDi, FloatUnDiDf, FloatDiDf,
    // And the bulk memory calls, which touch guest memory and nothing else:
    // memcpy and memmove are one op, memset and bzero the other two. A range
    // that is not all mapped goes the long way, where LibcBridge says why.
    Memmove, Memset, Bzero,
    // And the reads: string lengths and comparisons, the C locale's case
    // mapping and the clock. Each answers from guest memory or the host alone,
    // and anything not plainly in bounds goes the long way.
    Strlen, Strcmp, Strncmp, Memcmp, ToLower, ToUpper, MachAbsoluteTime,
    // And one step along a libstdc++ red-black tree, which is what iterating
    // a std::map or std::set is: std::_Rb_tree_increment and _decrement.
    // Reads of guest memory through LibcBridge::rbStep, the bridge's own
    // walk; a link that is not mapped goes the long way, where it is reported.
    RbNext, RbPrev,
    // And the answers whose one body is the bridge's own, because they read
    // what only the bridge knows -- the running context's identity, its TSD
    // array and the map past it, errno's cell: pthread_self, the two pthread
    // key calls and ___error. The loop calls that body without a stop
    // (FastImportTable::answer, ObjCBridge::answerInLoop), which declines
    // what needs the bridge's section. Last, so that `op >= PthreadSelf` says
    // which they are.
    PthreadSelf, GetSpecific, SetSpecific, Errno,
};

// Which comparison a helper makes, in the order the blocks above use.
enum class FloatCmp : uint8_t { Eq, Ne, Lt, Le, Gt, Ge, Unord };

// What the compiler's comparison helpers answer, which depends on the
// spelling as well as the question.
//
// libgcc's __gedf2 and its kin answer three ways -- negative, zero, positive --
// and the caller tests the sign; for a NaN on either side each answers the
// value that fails its own test, which is +1 for eq, ne, lt and le and -1 for
// gt and ge. The `vfp` spellings Apple's runtime adds are not that: each is a
// predicate. compiler-rt's __gedf2vfp is vcmp, then movge r0,#1 / movlt r0,#0,
// and the caller tests r0 against zero. Answered three ways, __gedf2vfp(1, 2)
// came back -1 -- non-zero, so "1 >= 2" was true -- and __eqdf2vfp(1, 1) came
// back 0, so no two equal doubles were ever equal. A float widens to a double
// exactly, so one function serves both precisions.
inline int32_t floatCompare(FloatCmp k, bool vfp, double x, double y) {
    const bool unordered = (x != x) || (y != y);
    if (k == FloatCmp::Unord) return unordered ? 1 : 0;
    if (vfp) {
        switch (k) {
        case FloatCmp::Eq: return !unordered && x == y;
        case FloatCmp::Ne: return unordered || x != y;
        case FloatCmp::Lt: return !unordered && x < y;
        case FloatCmp::Le: return !unordered && x <= y;
        case FloatCmp::Gt: return !unordered && x > y;
        case FloatCmp::Ge: return !unordered && x >= y;
        case FloatCmp::Unord: break;
        }
        return 0;
    }
    if (unordered) return (k == FloatCmp::Gt || k == FloatCmp::Ge) ? -1 : 1;
    return x < y ? -1 : (x > y ? 1 : 0);
}

// The question a helper's name asks -- "___gtdf2vfp" is Gt -- or false for a
// name that is not one of the fourteen comparisons. `vfp` and `single` say
// which spelling and precision.
inline bool floatCompareFor(const char* sym, FloatCmp* kind, bool* vfp, bool* single) {
    static const char* const kNames[] = {"eq", "ne", "lt", "le", "gt", "ge", "unord"};
    if (!sym || sym[0] != '_' || sym[1] != '_' || sym[2] != '_') return false;
    const char* at = sym + 3;
    for (int i = 0; i < 7; ++i) {
        const size_t n = i == 6 ? 5 : 2;
        if (strncmp(at, kNames[i], n) != 0) continue;
        const char* rest = at + n;
        const bool d = strncmp(rest, "df2", 3) == 0, f = strncmp(rest, "sf2", 3) == 0;
        if (!d && !f) return false;
        rest += 3;
        if (*rest && strcmp(rest, "vfp") != 0) return false;
        *kind = static_cast<FloatCmp>(i);
        *vfp = *rest != 0;
        *single = f;
        return true;
    }
    return false;
}

// What the interpreter is handed so it can answer them. All of it belongs to
// the ObjCBridge of the running session, which hands it over the first time
// that interpreter takes a trap through its door; an interpreter with none of
// it stops on every trap, which is the old behaviour and the safe direction.
struct FastImportTable {
    // Which bridge built it. Compared rather than tested for null, so that an
    // interpreter which somehow outlived the session that installed its table
    // is given the new session's rather than keeping the old one's freed
    // arrays. One process runs app after app here, and every table in this
    // struct belongs to a particular ObjCBridge.
    const void* owner = nullptr;
    const FastImport* op = nullptr;
    uint32_t count = 0;
    // The SjLj chain lives here, in a thread_local of the *session's* bridge.
    // Reaching the same storage rather than keeping a second copy is the whole
    // contract: see LibcBridge::sjljOp, which is the one body both this side
    // and ObjCBridge::dispatchUnlocked call.
    LibcBridge* libc = nullptr;
    // IOS32_SYMHIST, and the stall watch's heartbeat that armed it on the
    // device. A trap answered without leaving the loop is still a trap the
    // guest took, and the instrument that found this pair would report none of
    // them if the counting moved with the answer. One relaxed load and a
    // predicted branch.
    const std::atomic<bool>* counting = nullptr;
    std::atomic<uint64_t>* hits = nullptr;
    // The imports the library answers (Ios32ImportTable): the same bridge's,
    // handed on to the Rust loop as Ios32Interpreter::imports.
    const Ios32ImportTable* rust = nullptr;
    // The bridge's own bodies, for PthreadSelf and after: called with the
    // bridge, the kind and the registers, r0 the answer and true, or false
    // with nothing changed where the bridge has to make the answer by the
    // stop -- a key past the TSD array, a cell not made yet, an exception a
    // nested run left waiting to land.
    bool (*answer)(void* bridge, FastImport op, CpuState& cpu) = nullptr;
    void* bridge = nullptr;
};

// How many traps in a row the loop may answer before it stops anyway.
//
// The stop is not for the answer -- it has already been given -- it is so that
// the bridge is entered often enough to keep doing the things it does *per
// trap* rather than per call: pumping the other guest threads, and stamping
// which import the main context was last inside for the stall watch. Equal to
// ObjCBridge::kDispatchPump, which is the cadence it is protecting; the bridge
// static_asserts that the two have not drifted apart.
constexpr uint32_t kFastTrapRun = IOS32_FAST_TRAP_RUN;

// The blocks a guest's code gave back since it last made a call that could have
// had one of them, newest last: what malloc hands straight back to it. See
// GuestHeap::again.
struct FreedJustNow {
    static constexpr unsigned kKept = 8;
    struct Block {
        uint32_t addr, size;
    };
    Block blocks[kKept];
    unsigned count = 0;
    // How many there were at the call that is being answered.
    unsigned before = 0;

    // At a call, and where it turns out to have made nothing.
    void forget() {
        before = count;
        count = 0;
    }
    void recall() { count = before; }
    void add(uint32_t addr, uint32_t size) {
        if (count == kKept) drop(0);
        blocks[count++] = Block{addr, size};
    }
    void drop(unsigned i) {
        --count;
        for (; i < count; ++i) blocks[i] = blocks[i + 1];
    }
};

class Interpreter {
    // ---- the state the loop runs on: an Ios32Interpreter, field for field ------
    //
    // First in the object and in the order core/include/ios32/rust/interpreter.h
    // gives, so that a pointer to an Interpreter is a pointer to the
    // Ios32Interpreter the Rust loop is handed, and nothing is copied or converted
    // on the way in or out. interpreter.cpp holds each offset to that header's, and
    // m32run --interpreter-format holds the header to the library. Nothing but
    // these members may be declared before the line that ends the block.
    CpuState cpu_;
    // The guest window's base: host = base + address. Put here when the
    // interpreter is made -- the window is reserved before any image is
    // loaded, and does not move -- so that a record can be stepped with
    // nothing set up for it.
    uint8_t* base_ = nullptr;
    // The image the last fetch landed in. Mutable because a fetch is const and
    // guest code stays in one image for long runs: a call into a library moves
    // this once and every fetch after it is the ordinary two loads again.
    mutable const Record* code_ = nullptr;
    mutable const uint32_t* pcmap_ = nullptr;
    // Which records are followed by the instruction after them, for whichever
    // image that is. Indexed by record number, so it has to travel with the
    // code array rather than being hoisted once per run.
    mutable const uint8_t* linear_ = nullptr;
    mutable uint32_t pcmap_base_ = 0;
    mutable uint32_t pcmap_count_ = 0;
    mutable uint32_t code_count_ = 0;
    // How far the image the cache is on was moved. Every absolute address the
    // lowering baked in -- branch targets, the pc-relative loads it resolved
    // offline -- was computed with the image at zero, so this is what makes
    // them addresses again.
    mutable uint32_t slide_ = 0;
    // The range that covers every stub section; see StubTables.
    uint32_t stub_lo_ = 0xFFFFFFFFu, stub_span_ = 0;
    uint64_t steps_ = 0;
    // Compare-and-branch pairs answered as one. See the fusion in runLoop:
    // an optimisation that cannot say how often it fired reads exactly like
    // one that works.
    uint64_t fused_pairs_ = 0;
    uint32_t stop_pc_ = 0;
    uint32_t stop_import_ = UINT32_MAX;
    uint32_t fault_addr_ = 0;
    StopReason stop_ = StopReason::Running;
    // The instruction set the last branch said its target is in: 1 for ARM,
    // 2 for Thumb, 0 when nothing said -- the pc a host call set, a fall
    // through. Consumed by the next fetch that is not a straight-line one,
    // which checks it against the record it finds; see lowerOnDemand.
    uint8_t want_mode_ = 0;
    // Whether the last executed instruction was a taken call; the compiled
    // entry gate in run() only fires on a genuine call arrival.
    bool last_was_call_ = false;
    // Whether it was a taken backward branch -- a loop head, the mid-function
    // re-entry point for compiled code.
    bool took_backward_ = false;
    // IOS32_INTERPRETER_*: what runInner settled for the run under way.
    uint8_t run_flags_ = 0;
    // The functions this interpreter's images have stand-ins for, as the
    // Rust loop is told of them: how many, the span of their addresses for
    // one compare, and the table -- standin_entries_'s own, in the order of
    // their addresses. The loop asks the host about an arrival at one of
    // them and takes every other itself. See settleStandins.
    uint32_t standin_count_ = 0;
    uint64_t standin_range_ = 0;
    const Ios32Standin* standins_ = nullptr;
    // The process's memory watch and null-page switch, where guest_memory.cpp
    // keeps them.
    const uint32_t* mwatch_lo_ = &detail::g_mwatch_lo;
    const uint32_t* mwatch_hi_ = &detail::g_mwatch_hi;
    const bool* null_page_faults_ = &detail::g_null_page_faults;
    // What TPIDRURO reads, where the bridge that owns the contexts put it.
    const Ios32TlsBase* tls_base_ = &ios32_guest_tls_base;
    // What the Rust side calls back into; see Ios32InterpreterHost. One table for
    // every interpreter, and here from the start.
    const Ios32InterpreterHost* host_ = &kRustHost;
    const Record* stop_record_ = nullptr;
    // Null but in m32run --interpreter-diff.
    Ios32InterpreterCheck* check_ = nullptr;
    // What was left of the slice when a block of the JIT's that goes round
    // inside itself was entered: the block's own to write and read, and the
    // landing's of a fault inside it. See Ios32Interpreter::turns_from.
    uint64_t turns_from_ = 0;
    // What the slices a JIT ran over this interpreter came to, counted here
    // by the one thread that runs it: see Ios32Tally, and handInTally. Nought
    // throughout where the interpreter has no JIT.
    Ios32Tally tally_ = {};
    // The JIT that has noted what kind of interpreter this is, by its mark, or
    // nought: see Ios32Interpreter::jit_seen. Made nought here where what it
    // says may no longer hold -- another JIT (setJit), stand-ins settled again
    // (settleStandins).
    uint64_t jit_seen_ = 0;
    // The imports the Rust loop answers itself, as the session's bridge handed
    // them over with the rest of fastImport's table (setFastImports): null
    // until then. See Ios32Interpreter::imports.
    const Ios32ImportTable* imports_ = nullptr;
    // The stub sections again, as the loop takes a stub: stubs_->flat.
    const Ios32StubSection* stub_sections_ = nullptr;
    uint32_t stub_section_count_ = 0;
    // Traps either loop answered since the bridge last saw one, and all of
    // them for as long as the interpreter lives. See takeFastTraps.
    uint32_t fast_traps_ = 0;
    uint64_t fast_answered_ = 0;
    // The memory and its question, for the library's bounds of a guest
    // pointer: GuestMemory::regionEnd, through rustRegionEnd.
    const void* region_memory_ = nullptr;
    Ios32RegionEnd region_end_ = &Interpreter::rustRegionEnd;
    // This side's own arrival, which the library's (kRustHost's) hands on to
    // for everything but an import of its own. See Ios32Interpreter::arrive_host.
    Ios32Arrive arrive_host_ = &Interpreter::rustArrive;
    // ---- the end of the shared state --------------------------------------

    FreedJustNow freed_just_now_;

public:
    Interpreter(const Image& img, GuestMemory& memory, const Loader& loader);
    // The memory watch says who wrote by the interpreter that last ran an
    // instruction on the thread (recompilerNoteWatchInterpreter), and a store the
    // host makes after that interpreter is gone -- callGuest's when a callback
    // has returned, or one m32run made for a single call -- was described from
    // it all the same: its registers read out of a frame that had been given
    // back, and its r7 followed as a chain of frames wherever that led. With
    // IOS32_MWATCH set that was a wrong line at best and a fault outside the
    // guest at worst. An interpreter takes itself out as it goes.
    ~Interpreter();
    // Not copied: the table of stand-ins the loop is told of is this object's
    // own (standins_), and so is what a run in flight has in it.
    Interpreter(const Interpreter&) = delete;
    Interpreter& operator=(const Interpreter&) = delete;

    CpuState& cpu() { return cpu_; }
    const CpuState& cpu() const { return cpu_; }
    // The stretch of guest code this interpreter is in on its thread, where
    // the host's FPCR has the guest's mode (ios32/fp_mode.h); null between.
    FpGuestScope*& fpScope() { return fp_scope_; }
    // The state the library is handed, as the bridge hands it over to have an
    // import answered by the library's body (ios32_import_answer).
    Ios32Interpreter* sharedState() { return reinterpret_cast<Ios32Interpreter*>(this); }

    // One record, executed against the registers as they stand, for the
    // surveys that pin an op's arithmetic without an image that contains it.
    // False where the record is one the interpreter stops at.
    bool runRecord(const Record& in) {
        const uint32_t at = cpu_.pc();
        uint32_t next = 0;
        const bool ran = stepRecord(in, at, &next);
        // r15 read as the record's own while it ran; it stands as it stood.
        cpu_.pc() = at;
        return ran;
    }

    // One record run as the loop would run it at `pc`, whether or not any
    // image holds it there: r15 reads as that instruction's, `*next_pc` is
    // where control goes after it, and the instruction set a branch named is
    // left for takeWantMode. False where the record stops, with lastStop()
    // saying why. A fault is the caller's to catch (runGuarded); with no pad
    // armed it is a stop. The record is run by the Rust side, and the three
    // that are the host's -- SVC, BKPT, UDF -- here.
    bool stepRecord(const Record& in, uint32_t pc, uint32_t* next_pc);
    // The instruction set the last branch named, taken and cleared: zero for
    // none, else kWantArm or kWantThumb, with kWantByValue for a set read off
    // bit 0 of an address. See want_mode_.
    uint8_t takeWantMode() {
        const uint8_t mode = want_mode_;
        want_mode_ = 0;
        return mode;
    }
    // Has the next fetch arrive at `target` as a call through a pointer
    // does: the pc, and the instruction set bit 0 of the pointer names, which
    // a record the image's map only guessed and code lowered where the guest
    // arrives (lowerOnDemand) are taken in. Where a guest's signal handler is
    // entered (ObjCBridge::deliverGuestSignal): a function reached only
    // through the pointer sigaction was handed.
    void enterByPointer(uint32_t target);
    // Has the next fetch arrive at an address a frame of the guest's wrote
    // down as its own way back in: the landing-pad dispatch in a frame's jump
    // buffer (an SjLj unwind), the return address longjmp goes to. No branch
    // of the image's leads to the first, so the image's map may hold it as
    // the sweep's guess or as the other set's reading of it, and the frame's
    // own word decides over both: bit 0 set is Thumb. An even one leaves the
    // map its say, since a compiler that jumps by `mov pc` keeps the bit out.
    void enterWhereAFrameSaid(uint32_t target);
    // What the image's map has at `pc`, for a diagnostic: "Thumb", "ARM", with
    // ", a guess" for the sweep's, or "nothing".
    const char* mapSays(uint32_t pc) const;

    // A slice no debug facility is armed for runs in the Rust loop
    // (rust/crates/ios32-interpreter), and one that has a facility armed in the
    // C++ loop beside it (runLoop<true>), which runs each record through the
    // Rust side too: there is no third, and no C++ that runs a record. So the
    // library has to be of this object's layout. See layoutRefusal in
    // interpreter.cpp: what the library says of its layout beside what this
    // program was compiled with, a row a size or a field, and the sentence a
    // process that finds them apart ends with as it starts.
    struct LayoutRow {
        const char* name;
        uint32_t library, program;
    };
    static std::vector<LayoutRow> layoutRows(const Ios32InterpreterFormat& library);
    static std::string layoutRefusal(const Ios32InterpreterFormat& library);
    // One record through the Rust side and no further, for m32run
    // --interpreter-diff, by the instantiation that notes its stores:
    // IOS32_STEP_DONE; IOS32_STEP_FAULT or IOS32_STEP_NULL_FAULT with
    // faultAddr() the address; IOS32_STEP_HOST for a record that side leaves
    // to this one; IOS32_STEP_STOP for one it stops at, with lastStop() the
    // reason; or IOS32_STEP_UNMADE for one no lowering makes. But for the
    // first two, nothing is changed.
    uint32_t stepRecordRust(const Record& in, uint32_t pc, uint32_t* next_pc);
    // m32run --interpreter-diff: where the Rust side writes down its stores, and
    // the sabotage it is to commit. While one is set the Rust loop that runs
    // is the checked one, which is the same source.
    void setCheck(Ios32InterpreterCheck* check) { check_ = check; }
#if IOS32_JIT
    // Which of the process's JITs this interpreter runs in, for one that is
    // not its session's: a harness's, made for the one interpreter. See jit_.
    // What a JIT noted of the interpreter's kind is that JIT's (jit_seen_).
    void setJit(uint32_t jit) {
        jit_ = jit;
        jit_seen_ = 0;
    }
    // What this interpreter has counted of the slices its JIT ran
    // (Ios32Tally), added to what the JIT says of itself (Jit::Stats) and
    // begun again from nought. Its destructor does this for a session's
    // JIT, and the JIT's own loop at the end of a slice of an interpreter
    // that has counted 65,536 instructions; a harness that reads the counts
    // while its interpreter lives asks here first (Jit::stats does, of a JIT
    // that is one interpreter's). On the interpreter's own thread, between
    // two runs.
    void handInTally();
    // The same forgotten instead: a harness's, between the call that
    // compiles and the calls it measures.
    void forgetTally() { tally_ = {}; }
#endif

    // Runs until something stops it. `pc` must already be set.
    StopReason run(uint64_t max_steps);

    uint64_t steps() const { return steps_; }
    // For armFrameProfile, which sizes the shared count array against the
    // image this interpreter is running.
    uint32_t codeCount() const { return code_count_; }
    // The ten busiest records of whatever the count array holds, printed the
    // way the self-armed profile prints them. Here because the map that turns
    // a record back into an address is this interpreter's.
    void reportOwnHotRecords() const;
    // The same counts rolled up by the image's own function starts, which is
    // what a flat list of records cannot say. See the note on the definition.
    void reportHotFunctions(const uint64_t* counts) const;
    // Import-stub hops taken directly. See addStubs.
    uint64_t stubsTaken() const { return stubs_taken_; }
    uint64_t stubInstructionsSaved() const { return stub_instructions_saved_; }
    uint32_t stopPc() const { return stop_pc_; }
    // Import index when the stop reason is ImportTrap, else UINT32_MAX.
    uint32_t stopImport() const { return stop_import_; }
    // Guest address that faulted, when the reason is MemoryFault.
    uint32_t faultAddr() const { return fault_addr_; }
    const Record* stopRecord() const { return stop_record_; }
    const std::string& stopDetail() const { return stop_detail_; }

    // Calls `addr` with the given arguments, returning when it branches back to
    // the sentinel planted in lr.
    // Compiled code runs a whole function to completion: it has no step
    // budget and no way to be suspended, because its position lives on the C
    // stack rather than in a pc. That is fine for a call the scheduler is
    // waiting on anyway, and wrong for a guest thread, whose entry point is an
    // endless service loop that has to be stopped between slices -- for a
    // Mach suspend, for the stop -- and resumed. Such contexts run
    // interpreted, where a slice ends and a half-finished loop can simply be
    // resumed.
    void setUseRecompiler(bool on) { use_recompiler_ = on; }

    // Whether a *call made from inside the loop* may run its compiled body.
    //
    // Off for guest threads, and it has to be. A thread blocks by leaving its
    // pc on the import trap and being re-entered next slice, which only works
    // while the interpreter loop owns its position. Reached from inside a
    // compiled body there is nowhere to leave the pc: ios32_dispatch sees a
    // call that made no progress and stops the thread. Interpreting the whole
    // decoder is why the guest's movie plays a frame at a time, and this is not
    // the way out of it.
    void setRecompilerInner(bool on) { recompiler_inner_ = on; }
    bool inCompiled() const { return compiled_depth_ != 0; }
    void enterCompiled() { ++compiled_depth_; }
    void leaveCompiled() { if (compiled_depth_) --compiled_depth_; }
    // A park requested from inside compiled frames. The bridge sets it along
    // with cpu().halted: halted is the only thing that unwinds the compiled C
    // stack (every call site checks it), and this flag tells the unwind's
    // destination that the thread is parked, not dead. Guest state needs no
    // repair -- at every call boundary the registers and the guest stack are
    // exactly what the guest machine would hold, so re-entering the trap from
    // the interpreter next slice resumes as if the compiled frames had never
    // existed.
    bool parkUnwind() const { return park_unwind_; }
    void requestParkUnwind() { park_unwind_ = true; cpu_.halted = true; }
    void clearParkUnwind() { park_unwind_ = false; cpu_.halted = false; }

    StopReason call(uint32_t addr, const std::vector<uint32_t>& args,
                    uint64_t max_steps);
    // The same, for a function pointer the guest handed over as it held it:
    // bit 0 is the instruction set, as a `blx` through it would have read it.
    StopReason callPointer(uint32_t ptr, const std::vector<uint32_t>& args,
                           uint64_t max_steps);
    // Ready for another call after one that returned, as a new interpreter
    // is: the registers, the flags and the stop as one is made with, and what
    // a run leaves behind for its next instruction -- the instruction set a
    // branch named, an arrival, a block's slice, a compiled frame -- cleared.
    // What stays is what an interpreter keeps for its life: its images and
    // stand-ins, its JIT and what it has counted of the JIT's slices (handed
    // in when it is destroyed), its step and trap counts. For
    // ObjCBridge::GuestCalls, which makes the calls of a sort on one.
    void readyForAnotherCall();

    void setTrace(bool on) { trace_ = on; }

    // Executes exactly one instruction at `pc` and returns the next pc. Used by
    // recompiled code for the instructions the emitter declined to translate.
    uint32_t stepOne(uint32_t pc);
    // Why the last stepOne made no progress. run() says so in its return
    // value; stepOne has only the pc to say it with, and whatever drives
    // stepOne itself -- compiled C falling back, a probe -- needs the reason.
    // Running means it did execute and the pc simply did not move, which is
    // what `b .` does.
    StopReason lastStop() const { return stop_; }

    // The imports this loop may answer itself. Installed by ObjCBridge the
    // first time this interpreter takes a trap through its door, because that
    // is the one door every interpreter goes through -- guest threads',
    // callGuest's nested ones and a harness probe's alike -- and one
    // predictable compare there is cheaper than finding every place an
    // Interpreter is constructed.
    void setFastImports(const FastImportTable& t) {
        fast_ = t;
        imports_ = t.rust;
    }
    // Which bridge's table this loop is holding, or null for none.
    const void* fastImportsOwner() const { return fast_.owner; }

    // Traps this loop answered itself since the bridge last saw one, taken and
    // cleared.
    //
    // They are real traps and the bridge has to count them, because the pump's
    // cadence is measured in traps: it runs other guest threads every
    // kDispatchPump-th one. With the SjLj pair answered here that is 100% of
    // what a Unity guest takes, so a cadence counting only what reaches the
    // bridge's door would pump fifty times less often during exactly the phase
    // that needs it -- which is not a slow app, it is a starved audio thread.
    // See ObjCBridge::dispatch, and kFastTrapRun for the cap that stops this
    // running away.
    uint32_t takeFastTraps() {
        const uint32_t n = fast_traps_;
        fast_traps_ = 0;
        return n;
    }

    // What this interpreter's guest freed and may be given straight back.
    // Emptied by ObjCBridge as the guest calls out of the C library, and as a
    // call into the guest begins.
    FreedJustNow& freedJustNow() { return freed_just_now_; }

    // Every trap this loop has answered itself, counted for as long as the
    // interpreter lives and never taken. A run that calls nothing but what
    // the loop answers reaches the bridge once in kFastTrapRun traps, and to
    // whoever is watching it from outside it looks like one that calls
    // nothing at all; this says it is going somewhere. See the callback
    // budget in ObjCBridge::callGuest.
    uint64_t fastTrapsAnswered() const { return fast_answered_; }

    // Runs `body` with the guest fault landing pad armed, turning a touch of
    // an unmapped guest page inside it into StopReason::MemoryFault. Compiled
    // code of any kind reads guest memory with no bounds check -- the 4 GiB
    // window is the check -- so a wild guest pointer there is a real SIGBUS.
    // call() already does this around a recompiled body; this is the same deal
    // for an engine whose body is not a C function this class can name.
    StopReason runGuarded(StopReason (*body)(void*), void* ctx);
    // Runs from `pc` until control returns to `until`. Used when recompiled
    // code branches somewhere that was never translated.
    StopReason runUntil(uint32_t pc, uint32_t until, uint64_t max_steps);

    const Record* recordAt(uint32_t addr) const;

    // Per-opcode execution counts, for finding what to implement next. Off
    // unless asked for: counting is a read-modify-write into 1.6 KB on every
    // instruction, and the loop that would pay it is the product. One
    // iteration of a benchmark that repeats the same call is the whole mix, so
    // the facility costs nothing to keep.
    // The counts' array is made the first time they are asked for, not with
    // the interpreter: callGuest makes one for every call into the guest, and
    // 2.3 KB allocated and zeroed for a histogram nobody reads was the
    // largest part of making one.
    void setOpCounts(bool on);
    const std::vector<uint64_t>& opCounts() const { return op_counts_; }
    // IOS32_PAIRS=1: the same histogram one dimension up -- which opcode
    // followed which, in the order they ran. Fusing a pair into one record
    // trades two dispatches for one, and which pairs are worth a record of
    // their own is a question about what a guest *runs*: a static count over
    // the corpus puts CMP->B at 2.91% of the instructions a binary contains
    // and says nothing about how often either is executed.
    const std::vector<uint64_t>& pairCounts() const { return pair_counts_; }
    uint64_t fusedPairs() const { return fused_pairs_; }

private:
    // Register file access that tolerates kNoReg in unused operand fields.
    // kNoReg is 0xFF and a real register is 0-15, so five bits separate them:
    // masking lands every unused field on r[31], the scratch slot, and costs
    // one AND where the bound test cost a compare, a select and a reload of
    // the scratch address.
    uint32_t& reg(uint8_t i) { return cpu_.r[i & 31]; }
    uint32_t reg(uint8_t i) const { return cpu_.r[i & 31]; }

    // The step count at which the self-arming profiler next has something to
    // say. Set at every host->guest call, so a call that returns promptly --
    // which is all of them, in an app that is behaving -- moves it out of
    // reach again before anything is counted. See kSelfProfileArm.
    uint64_t self_profile_next_ = ~0ull;
    // See fpScope.
    FpGuestScope* fp_scope_ = nullptr;
    // FPSR's cumulative flags as the last run left them where it stopped at
    // its step limit, for the run that goes on from there to begin with: a
    // slice's end is no stop of the guest's. See run(). Two words, eight
    // bytes after a pointer, so that every member after them keeps where it
    // falls in eight (settled_ and jit_ are held to it).
    uint32_t slice_flags_ = 0;
    uint32_t slice_flags_kept_ = 0;
    // Between slices: arms the self-profiler on a call that will not end, and
    // reports what it has counted. Defined beside the counters it reads.
    void noteSelfProfile();
    StopReason runInner(uint64_t max_steps);
    // The fault runInner has just landed from, offered to the guard hook.
    // True when the run is to go on from where the hook said. See GuardFault.
    bool answerGuardFault();
    // The loop itself, instantiated twice: once for a slice with a debug
    // facility armed and once for one without. See runInner for why.
    //
    // And a third time for the Rust loop, which has no arrival of its own:
    // with kArrive the loop runs until the pc is on a record it would execute
    // and returns Running with that record in arrived_, having executed
    // nothing. Every stub, trap, import answered here, stand-in, compiled
    // body, probe and run lowered on demand is then this source and no other.
    //
    // Aligned, so that where the loop's blocks fall in a cache line does not
    // depend on the size of whatever function the linker puts before it:
    // runRust, which the linker puts before it, grew by 284 bytes, this loop
    // began 40 past a 64-byte boundary where it had begun 12 past one, and it
    // was 3% slower on a function of scalar doubles with one instruction of
    // its own changed. See docs/architecture.md.
    template <bool kInstr, bool kArrive = false>
    __attribute__((aligned(64)))
    StopReason runLoop(uint64_t max_steps, bool gate_open, bool probing,
                       bool have_cntfns, bool have_skipfns);
    // A slice of a frame that is being profiled: runLoop<true> for the parts
    // of it that are counted, runRust for the rest.
    StopReason runFrameSampled(uint64_t max_steps, bool other_facility, bool gate_open, bool probing,
                               bool have_cntfns, bool have_skipfns);
    // A slice in the Rust loop, and what that loop calls back into: see
    // Ios32InterpreterHost in ios32/rust/interpreter.h.
    StopReason runRust(uint64_t max_steps, bool gate_open, bool probing,
                       bool have_cntfns, bool have_skipfns);
    static uint32_t rustArrive(Ios32Interpreter* core, uint64_t left, uint64_t* charged,
                               const Ios32Record** rec, uint32_t* index) noexcept;
    static uint32_t rustHostOp(Ios32Interpreter* core, const Ios32Record* rec, uint32_t pc,
                               uint32_t* next_pc) noexcept;
    static uint32_t rustUnverified(Ios32Interpreter* core, const Ios32Record* rec,
                                   uint32_t pc) noexcept;
    static void rustStored(uint32_t addr, uint32_t size, uint64_t value) noexcept;
    static uint32_t rustRegionEnd(const void* memory, uint32_t addr) noexcept;
    // One record of a guest through the Rust side, and what is done with
    // every answer of a step but "it ran": see run.cpp.
    bool stepGuest(const Record& in, uint32_t pc, uint32_t* next_pc);
    bool stepLeft(uint32_t answer, const Record& in, uint32_t pc, uint32_t* next_pc);
    // The records that are the host's: UDF and BKPT, the stops, and SVC.
    bool hostRecord(const Record& in, uint32_t pc);
    bool supervisorCall(const Record& in, uint32_t pc);
    static const Ios32InterpreterHost kRustHost;
    Ios32Interpreter* core() { return reinterpret_cast<Ios32Interpreter*>(this); }
    // What runInner settled for the slice under way, for rustArrive to hand
    // the arrival it runs.
    struct {
        bool gate_open, probing, have_cntfns, have_skipfns;
    } settled_ = {};
#if IOS32_JIT
    // Which of the process's JITs this interpreter's plain slices run in, by
    // its number among them (see ios32/jit.h), or nought for none: the
    // session's, taken when the interpreter is made, so that every
    // interpreter of a session -- a callback's, a guest thread's -- runs in
    // the one JIT. Compiled only into a build that has a JIT.
    //
    // Here, because these four bytes are padding without it: no other member
    // is anywhere else for it and the object is no longer, which the
    // constructor holds. That is what lets m32run-jit link the one
    // interpreter.o that has the member with objects compiled without it.
    uint32_t jit_ = 0;
#endif
    // What an arrival run for the Rust loop found: the record, its number in
    // code_, and how much of the slice finding it spent.
    const Record* arrived_ = nullptr;
    uint32_t arrived_idx_ = 0;
    uint64_t arrive_charged_ = 0;
    // One trap answered without leaving the loop. True when it was; false
    // means "not mine", and the loop then stops exactly as it always did.
    bool fastImport(uint32_t import_index);
#if IOS32_JIT
    // A slice of the JIT's that this interpreter has open, ended and counted
    // as the JIT's loop ends one: for a slice a fault left that was no
    // block's. See handInTally.
    void endTallySlice();
#endif
    // The two arrivals an import's call is made of, each as runLoop takes it
    // and as rustArrive takes it for the Rust loop -- one piece of code, put
    // in line in both. takeStub: `pc` is in a stub section; true when the
    // stub's pointer has become the pc. takeTrap: `pc` is an import's trap;
    // true when the loop answered it, false when the stop is set and the
    // caller is to return StopReason::ImportTrap.
    bool takeStub(uint32_t pc);
    bool takeTrap(uint32_t pc);
    // The arrival an import's call makes, for the Rust loop and without
    // runLoop's frame: see run.cpp.
    StopReason arriveAtImport(uint64_t left, uint64_t* taken);
    FastImportTable fast_;
    // Guest functions this host has a stand-in for, taken from each image's
    // own table as it is added -- addresses, never names. Sorted, and short:
    // one entry is what the app that motivated it has, and two what another
    // has. See ios32/standins.h.
    //
    // The check sits with the recompiler's, on the arrival of a call and
    // nowhere else, because that is what a function entry is reached by and a
    // loop head passes through its own entry every iteration. Nothing is paid
    // for it by an image with no table, which is nearly every image.
    std::vector<Ios32Standin> standin_entries_;
    bool have_standins_ = false;
    // Which stand-in stands for the function entered at `pc`, or zero.
    uint32_t standinFor(uint32_t pc) const;
    // Runs stand-in `id` against this interpreter's registers: answered, with
    // r0 the answer and the return still to make; declined, with nothing
    // written, so the guest's own function runs; or a guest access of it
    // faulted, noted by the handler. See core/src/interpreter/run.cpp.
    enum class StandinRan { Declined, Answered, Faulted };
    StandinRan runStandin(uint32_t id);
    // Whether an arrival at `pc`, bit 0 set or not, is a stand-in's: the Rust
    // loop's own question (at_standin), asked the same way -- the span first.
    bool atStandin(uint32_t pc) const {
        if (uint64_t(pc - uint32_t(standin_range_)) >= (standin_range_ >> 32)) return false;
        for (uint32_t k = 0; k < standin_count_; ++k)
            if (standins_[k].addr == (pc & ~1u)) return true;
        return false;
    }
    // One entry of an image's table, taken or -- where the function does not
    // begin by pushing -- said and passed over; and the table put in order
    // and told to the Rust loop, after the entries of an image are in.
    void takeStandin(uint32_t addr, uint32_t id);
    void settleStandins();

    // An import is called through a stub: four words that load a pointer the
    // loader has already filled with the import's trap address and branch
    // through it. The three that execute are interpreted on the way into
    // every import call, and a guest's profile can have them at 1.2% each
    // -- 7.2% of the call, six records, two stubs, for a hop that is decided
    // before the app starts.
    //
    // So each stub's pointer is worked out once, at load, and arriving at one
    // reads that pointer and goes. The pointer and not the value it held:
    // a guest may rebind a symbol by writing the lazy pointer -- that is how
    // fishhook works -- and a cached target would then be one the guest had
    // already replaced.
    //
    // Only the exact four-word PIC form is taken, and only at a stub's first
    // word. Anything else runs as it always did.
    struct StubSection {
        uint32_t lo = 0, hi = 0;      // guest addresses, slid
        uint32_t stride = 0;          // 4, 12 or 16, from the section's name
        // One per stub, 0 for one not taken. Shared, not owned: see
        // addStubs. Decoding these is a function of the image's own bytes and
        // its slide, and callGuest builds an Interpreter for *every* callback
        // into the guest -- so doing it per interpreter charged a framework
        // callback 1,225 decodes and an allocation before it ran a single
        // guest instruction. The share harness put the cost at four fifths of
        // what a guest thread beside such a callback used to keep.
        std::shared_ptr<const std::vector<uint32_t>> ptr;
    };
    // Every stub section of every image in the session, and the range that
    // covers them. Shared: one loader's answer serves every interpreter made
    // from it, and callGuest makes one per callback. See cachedStubTables.
    struct StubTables {
        std::vector<StubSection> sec;
        uint32_t lo = 0xFFFFFFFFu, span = 0;
        // The same sections as the Rust loop reads them, made with `sec` and
        // pointing into its pointers. See Ios32StubSection.
        std::vector<Ios32StubSection> flat;
    };
    // A raw pointer, and the tables outlive it: the cache below owns them for
    // the life of the process. A session's are five kilobytes and a process
    // runs app after app, so what is kept is a few hundred kilobytes against a
    // reference count touched on the way into every callback. The range that
    // covers them is stub_lo_ and stub_span_, in the shared state above.
    const StubTables* stubs_ = nullptr;
    // How many hops this saved, and how many guest instructions those hops
    // did not run -- one for a four-byte stub, two for a twelve and three for
    // a sixteen. Counted rather than multiplied: the first version of this
    // printed hops x 3 for every form, which is the right number for one of
    // the three and a false one for the other two.
    uint64_t stubs_taken_ = 0;
    uint64_t stub_instructions_saved_ = 0;
    // The pointer for the stub whose first word is at `pc`, or zero.
    uint32_t stubPointerFor(uint32_t pc) const;
    uint32_t stubInstructionsAt(uint32_t pc) const;
    void addStubs(const Image& img, uint32_t slide, StubTables& into) const;
    // One loader's tables, built once, by `maker` over `img` and the
    // loader's other images. A member because StubTables is one.
    static const StubTables* cachedStubTables(const Loader& loader, const Interpreter& maker,
                                              const Image& img);
    bool use_recompiler_ = true;
    // On for every context, so the main context and nested callbacks can
    // re-enter compiled code after an unwind instead of interpreting to the
    // end of the callback. Soundness depends on last_was_call_ being cleared
    // at every run() boundary; see runInner.
    bool recompiler_inner_ = true;
public:
    uint64_t fuel_fills_ = 0;
    // Whether this interpreter is the one the per-record profile is counting.
    // Settled once per slice beside `instrumented`; see self_profile_owner in
    // interpreter.cpp for why the self-armed profile has an owner at all.
    bool pc_profile_mine_ = false;
    // And which array it is counted into while it is: the frame profile's or
    // the one a call's own profile and IOS32_PC_PROFILE have. Settled with it.
    uint64_t* pc_profile_into_ = nullptr;
    // And how many instructions one count there stands for: see FrameSample in
    // interpreter.cpp.
    uint32_t pc_profile_stands_for_ = 1;
private:
    // How many compiled frames are on the host C stack for this context.
    // Non-zero means "there is nowhere to leave a pc": a parking import
    // reached from here must return something survivable instead of parking.
    uint32_t compiled_depth_ = 0;
    bool park_unwind_ = false;
    bool condHolds(uint8_t cond) const;

    const Image& img_;
    GuestMemory& memory_;
    const Loader& loader_;

public:
    // A library loaded beside the executable, at the base the loader gave it.
    // Its code is reachable from this interpreter from then on.
    void addImage(const Image& img, uint32_t slide);
    // A stand-in at `addr` (bit 0 says Thumb), as an entry of an image's own
    // table is taken: for a harness, whose image has not the table it asks
    // about. Before the interpreter runs, like an image.
    void addStandin(uint32_t addr, StandinId id);
    // Whether this interpreter's images and stand-ins are the session's (see
    // SessionCode), and how many stand-ins its loop is told of: for m32run
    // --bench-callback, which holds the sharing to what it says.
    bool sharesSessionCode() const { return shared_code_ != nullptr; }
    uint32_t standinCount() const { return standin_count_; }

    const Loader& loaderRef() const { return loader_; }
    GuestMemory& memoryRef() { return memory_; }

private:

    // Every image this interpreter may be asked for code from: the executable,
    // then the libraries loaded beside it, each at the base it was slid to.
    struct ImageCode {
        uint32_t slide = 0;
        uint32_t pcmap_base = 0, pcmap_count = 0, code_count = 0;
        const uint32_t* pcmap = nullptr;
        const Record* code = nullptr;
        const uint8_t* linear = nullptr;
    };
    std::vector<ImageCode> images_;

    // What every interpreter of one loader is given of its images: their code
    // as images_ holds it, and the stand-in table as settleStandins leaves it.
    // A function of the loader's images, at their slides, and of their bytes,
    // none of which changes in a session -- and callGuest makes an interpreter
    // for every call into the guest, each of which added every image again: a
    // vector grown an image at a time, each image's table of stand-ins read
    // out of guest memory, sorted and told to the loop. A guest that calls
    // back into itself every frame spent a tenth of its busy main thread
    // making and dropping them. So the first
    // interpreter of a loader makes them as it always did and leaves a copy
    // here, and every later one points at that copy (shareCode) -- until a
    // harness adds an image or a stand-in to one, which takes a copy of its
    // own first (ownCode). Kept by the loader's serial, never by its address;
    // see sessionCode.
    struct SessionCode {
        std::vector<ImageCode> images;
        std::vector<Ios32Standin> standins;
        uint64_t standin_range = 0;
        bool have_standins = false;
    };
    const SessionCode* shared_code_ = nullptr;
    const std::vector<ImageCode>& imageList() const {
        return shared_code_ ? shared_code_->images : images_;
    }
    const std::vector<Ios32Standin>& standinList() const {
        return shared_code_ ? shared_code_->standins : standin_entries_;
    }
    void shareCode(const SessionCode* code);
    void ownCode();
    // The loader's, or null where none has been left yet; and, given `made`,
    // that left as the loader's unless another interpreter got there first.
    static const SessionCode* sessionCode(const Loader& loader,
                                          std::shared_ptr<const SessionCode> made = nullptr);

    // How sure an arrival is of its instruction set: suggested by the
    // registers, read off an address's bit 0, or the branch's own encoding.
    enum class OnDemandTrust : uint8_t { kWitness, kValue, kEncoding };
    // Code the image had in the other instruction set, or none of, lowered at
    // the moment the guest arrived there in this one. See interpreter.cpp.
    const Record* lowerOnDemand(uint32_t pc, bool thumb, OnDemandTrust trust);
    // The instruction set the registers say, for an arrival nothing named:
    // compiled code masks bit 0 off before it hands the interpreter a pc.
    uint8_t modeWitness(uint32_t pc) const;
    std::string stop_detail_;
    bool trace_ = false;
    bool count_ops_ = false;
    std::vector<uint64_t> op_counts_;
    // See pairCounts(). Only allocated when IOS32_PAIRS asks for it -- it is
    // OP_COUNT squared, a few hundred kilobytes -- so the straight line tests
    // one empty vector.
    std::vector<uint64_t> pair_counts_;
    uint16_t prev_op_ = 0xFFFF;
};

static_assert(sizeof(CpuState) == sizeof(RecompilerCpu),
              "CpuState and RecompilerCpu must be the same object");
static_assert(offsetof(CpuState, d) == offsetof(RecompilerCpu, d),
              "the FP register file must line up");
// And the Rust loop's, which is declared in C: every field where Ios32Cpu has
// it.
static_assert(sizeof(CpuState) == sizeof(Ios32Cpu) && alignof(CpuState) == alignof(Ios32Cpu),
              "CpuState and Ios32Cpu must be the same object");
static_assert(offsetof(CpuState, n) == offsetof(Ios32Cpu, n) &&
                  offsetof(CpuState, v) == offsetof(Ios32Cpu, v) &&
                  offsetof(CpuState, d) == offsetof(Ios32Cpu, d) &&
                  offsetof(CpuState, fn) == offsetof(Ios32Cpu, fn) &&
                  offsetof(CpuState, fv) == offsetof(Ios32Cpu, fv) &&
                  offsetof(CpuState, excl_addr) == offsetof(Ios32Cpu, excl_addr) &&
                  offsetof(CpuState, excl_val) == offsetof(Ios32Cpu, excl_val) &&
                  offsetof(CpuState, excl_valid) == offsetof(Ios32Cpu, excl_valid) &&
                  offsetof(CpuState, excl_size) == offsetof(Ios32Cpu, excl_size) &&
                  offsetof(CpuState, halted) == offsetof(Ios32Cpu, halted) &&
                  offsetof(CpuState, fuel) == offsetof(Ios32Cpu, fuel) &&
                  offsetof(CpuState, resume_pc) == offsetof(Ios32Cpu, resume_pc) &&
                  offsetof(CpuState, entry_pc) == offsetof(Ios32Cpu, entry_pc) &&
                  offsetof(CpuState, fpscr) == offsetof(Ios32Cpu, fpscr) &&
                  offsetof(CpuState, excl_val_hi) == offsetof(Ios32Cpu, excl_val_hi) &&
                  offsetof(CpuState, ge) == offsetof(Ios32Cpu, ge),
              "CpuState and Ios32Cpu must keep every field in the same place");

static_assert(sizeof(CpuState) == sizeof(RecompilerCpu),
              "CpuState and RecompilerCpu must be the same object");

// Address planted in lr by call(); branching to it means the call returned.
constexpr uint32_t kReturnSentinel = 0xFFFF0000u;

// Instruction-level tracing over one address range, with the register delta
// after each step. Set globally because a guest call creates a fresh
// Interpreter for every level of re-entry, and the range has to survive that.
// `budget` caps how many lines it will print.
void setInstructionWatch(uint32_t lo, uint32_t hi, uint64_t budget);

// Write the IOS32_PC_PROFILE profile now, whatever the countdown says, and do
// nothing when no profile is being kept. The counts are cumulative and the
// snapshots are periodic, so a guest that stops between two of them takes the
// interesting part with it -- and the interesting part of a guest that stops
// is always the end. The case is a guest whose tracking engine fails
// and the app exits within a few milliseconds of the SDK's first call, which
// is thousands of times finer than the snapshot interval.
void dumpProfileNow();

// Takes the code lowered while the last app ran out of the reach of the next
// one, whose guest addresses mean something else. Called as a session starts;
// see lowerOnDemand.
void forgetCodeLoweredOnDemand();

// A range outside every image that now holds a copy of an image's own text --
// vm_remap's, for a guest that runs code out of it -- and so may be lowered
// where the guest arrives in it, the way a hole in an image's map is. Forgotten
// with the rest by forgetCodeLoweredOnDemand.
void noteCodeCopiedOutOfAnImage(uint32_t lo, uint32_t size);

// Gives back the profile's count array -- one uint64_t per IR record of the
// image it was sized for -- at the end of the session it belongs to, rather
// than at the next app's first slice. Called when nothing can be running the
// guest. A long loading screen arms the self-armed profile, and an image of
// six million records makes that 48 MB of host heap which used to stay
// allocated across the stop and into the next launch: still there when the
// next image, on a phone with little address space to spare, was being
// mapped. A file IOS32_PC_PROFILE asked for is written first.
//
// Only when the array was sized for `code_count` records, which is the image
// of the session being given up: a session held back at its stop can still be
// running guest code, and the array may be that one's.
void releaseProfileCounts(uint32_t code_count);

// Count where one interpreter's instructions go, for a caller that knows which
// question it is asking.
//
// The self-armed profile fires on a call that runs two hundred million
// instructions, which is a stall. A frame is not a stall: a guest's repaint
// callback can be eighty-eight million and return, once a second, and that is
// the number that sets the frame rate -- so the one call the profile never
// looked at was the only one that mattered.
//
// armFrameProfile makes `who` the owner and starts the count from zero;
// reportFrameProfile prints the ten busiest records of what it has and stops.
// A short frame is counted whole and a long one by samples, so that it takes
// about as long as it would have; see kFrameProfileWhole in interpreter.cpp.
// Whoever calls the first must call the second, because until it is called
// the arming thread is running parts of what it runs in the loop of the
// facilities; called on another
// thread it reports nothing and ends the count all the same. No other thread
// counts, before the report or after it: the count is the thread's that
// armed it, and the report gives up that claim and nothing else. A
// thread that has armed a profile of its own call (below) keeps it across a
// frame's, on its own thread or on another, with its window where it was:
// the two count into an array each.
void armFrameProfile(Interpreter* who);
void reportFrameProfile(Interpreter* who);

// The self-armed profile counts a window of each of its report periods and
// runs the plain loop for the rest; see kSelfProfileWindow in interpreter.cpp.
// These are the period and the window in guest instructions, and how many
// instructions the instrumented loop has run on that profile's account in
// this process -- which m32run --hotwindow holds to the window.
uint64_t selfProfilePeriod();
uint64_t selfProfileWindow();
uint64_t selfProfileCounted();
// And how many the calling thread has run there on any profile's account --
// its own call's, a frame's, IOS32_PC_PROFILE's. m32run --hotthreads reads it
// on two threads to say which of them a profile was counting.
uint64_t profileCountedHere();


class ObjCBridge;

// Recompiled-code runtime. Generated functions and the interpreter share one
// CpuState, so an instruction the emitter declined to translate is interpreted
// in place and the result is visible to the compiled code around it.
void recompilerInit();
void recompilerSetBridge(ObjCBridge* bridge);
Interpreter* recompilerSetInterpreter(Interpreter* interpreter);
// Who is writing, for the memory watch: the host thread, as NSLog numbers it,
// and the guest's lr and the return addresses up its r7 chain. Empty when the
// thread is not running guest code through the recompiler's hand-off.
std::string recompilerDescribeWriter();
// Whether that writer is at an address of [lo, hi) or was called from one: the
// pc handed in, lr, and the return addresses up the r7 chain. False where no
// interpreter is running.
bool recompilerWriterIsUnder(uint32_t pc, uint32_t lo, uint32_t hi);
// The interpreter running on this thread, published per instruction while a
// watch is armed, for a thread that never hands off to compiled code.
void recompilerNoteWatchInterpreter(Interpreter* interpreter);
// That interpreter is going: its thread's watch stops naming it. Asked by
// ~Interpreter, on the thread that ran it.
void recompilerForgetWatchInterpreter(const Interpreter* interpreter);
Ios32Fn recompilerLookup(uint32_t addr);
Ios32Fn recompilerLoopEntry(uint32_t addr);
// True when that body, and everything it calls, can never reach the bridge --
// so entering it cannot leave a guest thread with nowhere to park. See
// Interpreter::setRecompilerInner.
bool recompilerLeafSafe(uint32_t addr);
void recompilerCountEntry();
// Run a range interpreted even though translated code exists for it; see
// IOS32_NO_RECOMPILER. lo == hi disables the override.
void recompilerDisableRange(uint32_t lo, uint32_t hi);
unsigned recompilerFunctionCount();
// Guest calls that started in recompiled code rather than the interpreter --
// the measurement that says whether any of this is actually being used.
uint64_t recompilerEntries();

// One guest call from its first instruction to its end, for the launch: `serve`
// answers each import trap, and a false from it ends the call there.
//
// The budget is what the guest may run between two calls out of it, and every
// one starts a fresh one -- so a loop that calls the bridge as it goes is never
// stopped by it. A trap the interpreter answers inside its loop is a call out
// like any other and does not stop the run, so a budget that ends is looked at:
// where one was answered meanwhile the guest is computing and not stuck. A
// runtime that starts up inside main() can go two thousand million
// instructions, two seconds of its own device, on nothing but such calls.
//
// A hundred budgets is the bound on the whole call: far past anything an
// initialiser or a +load has needed, and short of a boot that never ends. A
// +load that walks a class chain that does not end (see bindClasses), calling
// strcmp at every step, would otherwise leave the launch at "registering guest
// classes" for as long as anyone waited.
template <typename Serve>
StopReason runServingTraps(Interpreter& guest, uint32_t addr, const std::vector<uint32_t>& args,
                           uint64_t budget, Serve&& serve) {
    const uint64_t began = guest.steps();
    const uint64_t whole = budget > UINT64_MAX / 100 ? UINT64_MAX : budget * 100;
    uint64_t answered = guest.fastTrapsAnswered();
    StopReason r = guest.call(addr, args, budget);
    for (;;) {
        if (r == StopReason::ImportTrap) {
            if (!serve(guest.stopImport())) return r;
        } else if (r != StopReason::StepLimit || guest.fastTrapsAnswered() == answered) {
            return r;
        }
        if (guest.steps() - began >= whole) return StopReason::StepLimit;
        answered = guest.fastTrapsAnswered();
        r = guest.run(budget);
    }
}

}  // namespace ios32

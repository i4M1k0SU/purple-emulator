// A block JIT over the offline IR, as a measurement rather than a product.
//
// The project already knows what its two engines cost: over MSID_JRevDctDense
// the interpreter runs 835 guest instructions in 9.2 us and the recompiled C
// does the same work in 0.45 us. What was unknown is where a runtime code
// generator lands between them, because that number -- not any argument about
// how JITs work -- decides whether it is worth building one for the apps a
// phone can only add at runtime and therefore can only interpret.
//
// The shape is the one the feasibility study measured as the cheapest thing
// worth building:
//
//   * a basic block at a time, compiled the first time control reaches it.
//     Emission measured at 25.6 ns per IR record and a whole guest's image
//     is 5.5 ms, so there is no case for a hot threshold and none is here.
//   * a returning loop: a block hands the next guest pc back and the loop
//     looks up the next one. Direct block linking is four times cheaper per
//     transition and is the next increment, not a precondition. (Its first
//     half is here: a block counts itself -- it is handed what is left of
//     the slice and hands it back less what it ran -- and one whose last
//     instruction branches to its own first goes round inside itself.)
//   * the interpreter for everything the emitter declines, and for
//     everything that is not a straight line: the loop is the interpreter's
//     own, entered a part at a time, with a block as one more way to run the
//     records between two arrivals. The two engines share the interpreter's
//     state, so what one runs the other finds done.
//
// Two properties of this IR are what make the emitter small. Guest memory is
// one 4 GiB window at a fixed host base, so a guest load is `ldr w, [base, w,
// uxtw]` with no bounds check, no shift and no add. And ARM32 and ARM64 define
// N, Z, C and V identically for add and subtract, so the guest's flags are the
// host's own for the length of a block -- which is where a JIT beats the
// generated C, because that has to round-trip them through four bytes of
// CpuState on the 17.3% of executed instructions that write them.
//
// In the app only where it is built for it: IOS32_JIT is a build setting of
// the project, 0 there, and `xcodebuild ... IOS32_JIT=1` is a build with the
// JIT, in which IOS32_ENGINE=jit gives a session one. Whether a phone will
// permit any of this is a separate question that core/host/jit_probe.c
// exists to answer.
//
// The emitter and the loop are Rust (rust/crates/ios32-jit, behind the Cargo
// feature `jit`: in build/m32run-jit and in the app built with IOS32_JIT=1,
// and in nothing else). This class is what is
// the host's: the code buffer (ios32/jit_host.h), which the Rust JIT asks for
// through Ios32JitHost, and the word to the interpreter that its slices have
// a JIT. The JIT is not called from here: it runs under Interpreter::run, and
// the landing pad a fault in compiled code comes back to is that run's, which
// has the JIT put the guest's state back as the record that faulted began
// with it and the interpreter run that record (ios32_jit_recover). The
// C++ emitter and loop the Rust was written from stood here beside it while
// the part moved and are deleted; what they emitted is on record
// (tests/frozen/jit.txt).
#pragma once

#include <atomic>
#include <cstdint>
#include <string>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/jit_host.h"
#include "ios32/rust/interpreter.h"

struct Ios32Jit;

namespace ios32 {

class Loader;

// The mistakes `m32run-jit --jit-diff --mutate KIND` has the JIT make, one at
// a time, so that its record is shown to notice each: every one is a bug the
// emitter had or one its shape invites. The Rust JIT commits them, in the
// checked instantiation of its emitter and of its loop only -- the
// JIT that is measured has none of the tests -- and takes a mutation by its
// number here, which `--jit-diff` holds to the crate's own list by name.
// X(name in C++, name on the command line).
#define IOS32_JIT_MUTATIONS(X)                                                 \
    X(NzOnly, "nz-only")                    /* a logical op's N and Z without C and V put back */ \
    X(RotatedImm, "rotated-imm")            /* a rotated constant's carry forgotten */ \
    X(FallthroughTerm, "fallthrough-term")  /* a terminator's destination overwritten */ \
    X(CondBranchDropped, "cond-branch-dropped") /* b<cc> as a fall-through */ \
    X(SkippedPc, "skipped-pc")              /* a predicated write of the pc taken as always */ \
    X(BlxLr, "blx-lr")                      /* lr written before blx's target is captured */ \
    X(LsrZero, "lsr-zero")                  /* LSR #0 as no shift, not thirty-two */ \
    X(AsrZero, "asr-zero")                  /* ASR #0 likewise */ \
    X(LdmDbStart, "ldm-db-start")           /* decrement-before begun where decrement-after is */ \
    X(LdmOrder, "ldm-order")                /* the highest register at the lowest address */ \
    X(Bit0, "bit0")                         /* a register destination handed back as an address is */ \
    X(ThumbLr, "thumb-lr")                  /* a Thumb return address without its bit */ \
    X(ParkOrder, "park-order")              /* the destination register not parked */ \
    X(PairOrder, "pair-order")              /* a callee-saved pair popped the other way round */ \
    X(CsetInvert, "cset-invert")            /* cset of the opposite condition */ \
    X(ImmShifted, "imm-shifted")            /* an immediate of 0x1000s without its shift */ \
    X(AddconstSign, "addconst-sign")        /* a negative displacement added */ \
    X(MaxRecords, "max-records")            /* a block one record longer than the limit */ \
    X(ThumbPc, "thumb-pc")                  /* the pc a Thumb record reads taken eight ahead */ \
    X(VaddOrder, "vadd-order")              /* a sum of two floats with its operands the other way round */ \
    X(VmlaFused, "vmla-fused")              /* a product and a sum of floats rounded once */ \
    X(VcmpUnordered, "vcmp-unordered")      /* an unordered compare of floats without its V */ \
    X(VnLaneKind, "vn-lane-kind")           /* a sum of single lanes made as a sum of words */ \
    X(VnMlaFused, "vn-mla-fused")           /* a product and a sum of single lanes rounded once */ \
    X(VnMaxNan, "vn-max-nan")               /* a maximum of single lanes that answers its first operand's NaN */ \
    X(TurnLeft, "turn-left")                /* a turn taken with one instruction less left than it runs */ \
    X(LinkLeft, "link-left")                /* a block entered by a link with one instruction less left than it runs */ \
    X(ShiftWraps, "shift-32")               /* a shift by a register with its amount taken by thirty-two */ \
    X(PairBase, "ldrd-base")                /* a load of two's first word put straight in the base */ \
    X(PairSecond, "ldrd-second")            /* a doubleword's second access with the next record's line */ \
    X(CallLinks, "call-links")              /* lr written by a call under a condition that is not made */ \
    X(LongHigh, "long-high")                /* a long multiply's second register given the low word */ \
    X(ShiftCarry, "shift-carry")            /* a shift with the flags that leaves C as it was */ \
    X(LogicCarry, "logic-carry")            /* a logical op with the flags that leaves C, its operand shifted */ \
    X(SumRotation, "sum-ror")               /* a sum of a rotated register made of it unrotated */ \
    X(TableEntry, "table-entry")            /* a table branch that goes by its entry, not twice it */ \
    X(VnRhaddSign, "vn-rhadd-sign")         /* a rounding halving add of lanes read with the other sign */ \
    X(VnPermuteHalves, "vn-permute-halves") /* a permute's two registers each given the other's lanes */ \
    X(VnWidenSign, "vn-widen-sign")         /* a widening add or multiply's lanes widened with the other sign */ \
    X(VnNarrowRound, "vn-narrow-round")     /* a rounding shift or narrow that adds no half */ \
    X(VnStructureMembers, "vn-structure-members") /* a structure's two members each to the other's register */ \
    X(FloatBehind, "float-behind")          /* the float cache kept past a record that writes floats behind it */ \
    X(FloatSkipped, "float-skipped")        /* the float cache kept past a record under a condition */ \
    X(EntryFlags, "entry-flags")            /* the loop's entry with the host's flags as the loop left them */ \
    X(LeaveOrder, "leave-order")            /* the registers stored after the way back pops the loop's */ \
    X(BarrierDropped, "barrier-dropped")    /* a guest's DMB, DSB or ISB made no word, as a NOP */ \
    X(CacheTag, "cache-tag")                /* the block cache answered without its record compared */ \
    X(Entries, "entries")                   /* a block entry not counted */ \
    X(TurnFault, "turn-fault")              /* a fault in a later turn put back as one in the first, the turns before uncounted */ \
    X(LinkStandin, "link-standin")          /* a link made where the host answered the arrival */ \
    X(LinkKept, "link-kept")                /* the links left where what was compiled is forgotten */ \
    X(TurnStandin, "turn-standin")          /* whether a block goes round asked of the one interpreter it is made for */ \
    X(ProbeStandin, "probe-standin")        /* an arrival answered from the table where a stand-in is */ \
    X(ProbeKept, "probe-kept")              /* the table of arrivals left as it is by the two switches */ \
    X(CacheKept, "cache-kept")              /* the block cache left showing what it showed where it is forgotten */

enum class JitMutation : uint32_t {
    None,
#define X(name, text) name,
    IOS32_JIT_MUTATIONS(X)
#undef X
    Count
};

// Why a slice of an interpreter that has a JIT was run by the interpreter and
// not handed to the JIT. A session with a JIT counts its slices by these, and
// says them when it ends: a session set to the JIT that compiled nothing, or
// little, is then one that says why. R(name in C++, the reason in words, as
// it ends "N slices were interpreted because ...").
#define IOS32_JIT_SLICE_REASONS(R)                                             \
    R(Facility, "a debug facility was armed (a trace, a count of opcodes, a watch or the self-armed profile)") \
    R(Probe, "a probe was set")                                                \
    R(Gate, "the compiled-entry gate was open")                                \
    R(Check, "a check hung on the interpreter")                                \
    R(NoFuse, "a compare and its branch were not to be run as one (IOS32_NOFUSE)") \
    R(FpWatch, "the floats made were watched (IOS32_FPWATCH)")

enum class JitSliceReason : uint32_t {
#define R(name, text) name,
    IOS32_JIT_SLICE_REASONS(R)
#undef R
    Count
};

// A JIT: for as long as the object lives and is available(), the slices of
// its interpreters that their plain loop would have run -- no debug facility
// armed, no probe, no compiled-entry gate -- run in the JIT instead, and end
// as they would have: the same stop at the same pc after the same count of
// instructions. There is nothing to call here for that: Interpreter::run,
// call and callPointer are the ways in, as for any slice. A slice the
// interpreter would have run in the loop of the facilities is that loop's as
// before.
//
// Whose interpreters is said when it is made, and there are two answers.
//
// A session's. Every Interpreter made over the session's Loader while the
// object lives runs in it: the main context's, the one made for each
// callback from the host into the guest, each guest thread's. They run in it
// at once, on whatever threads they are on, and share what any of them
// compiled: the JIT's table is read with no lock and written under one (see
// rust/crates/ios32-jit). What a block is of is a record of the session's
// image, by its address, so the object is destroyed before the image is
// unmapped and not while any interpreter of the session may run again --
// which are one moment: the one a session's image is given back at.
//
// One interpreter's, for a harness: that interpreter and no other, whatever
// it was made over, until the object is destroyed.
class Jit {
public:
    // A session's, by its loader. It counts what it compiled and nothing of
    // what runs, unless a harness asks: a count of entries is a write on the
    // way into every block, to memory every thread of the session shares.
    // What its slices ran it says all the same (Stats, from in_blocks on):
    // each of its interpreters counts that in its own state, and hands it
    // in.
    explicit Jit(const Loader& session, bool counted = false);
    // One interpreter's, which counts what runs in it too. `mutation` is a
    // JitMutation the JIT is to commit, for its record's check; none, and
    // the emitter and the loop are the plain ones.
    explicit Jit(Interpreter& interpreter, JitMutation mutation = JitMutation::None);
    ~Jit();
    Jit(const Jit&) = delete;
    Jit& operator=(const Jit&) = delete;

    // False when this host will not give out executable memory, with whyNot()
    // naming which step refused. Nothing else here is safe to call then.
    bool available() const { return code_.available() && !*why_not_; }
    const char* whyNot() const { return *why_not_ ? why_not_ : code_.whyNot(); }
    // Which way the code buffer is backed, for the record: a MAP_JIT region
    // written under the thread's toggle, or two views of the same pages.
    const char* mapping() const { return code_.mapping(); }
    // Whether a JIT links its blocks to each other, which is the process's
    // to say once: IOS32_JIT_LINKS=0 has every JIT made link none, so that
    // what links do can be seen against what is there without them.
    static bool links();
    // Its number among the process's JITs: what Interpreter::setJit takes, for
    // a harness that has a second interpreter run its slices in this JIT --
    // two interpreters of one session, with a JIT that is one interpreter's.
    // The harness takes it back (setJit(0)) before the JIT ends.
    uint32_t number() const { return number_; }

    struct Stats {
        uint64_t blocks = 0;       // basic blocks compiled
        uint64_t rounds = 0;       // of them, those that go round inside themselves
        uint64_t records = 0;      // guest instructions compiled into them
        uint64_t words = 0;        // arm64 instructions emitted
        uint64_t loads = 0;        // of those, the loop's entry's loads of the guest's registers
        uint64_t stores = 0;       // of those, the way back's stores of them
        uint64_t emit_ns = 0;      // time spent emitting
        uint64_t entries = 0;      // block entries at run time
        uint64_t interpreted = 0;  // guest instructions the interpreter ran between blocks
        uint64_t faults = 0;       // faults inside a block, put back to the record they were in
        // The same three weighted by how often each block actually ran, which
        // is the only form in which they say where the time went: an entry by
        // the loop runs the loop's entry and the way back too, and makes the
        // loads and stores; an entry by a link runs the way in by a link.
        uint64_t run_words = 0, run_loads = 0, run_stores = 0, run_records = 0;
        // Which opcodes were declined -- the list that says what the next
        // increment should implement.
        uint64_t refused[OP_COUNT] = {};
        uint64_t code_bytes = 0;   // of the code buffer, this JIT's blocks
        // What every JIT says of what its slices ran, a session's too: the
        // sum of what its interpreters counted, each in its own state
        // (Ios32Tally), and handed in -- when an interpreter ends, at the
        // end of a slice of one that has counted 65,536 instructions, and
        // for a JIT that is one interpreter's whenever stats() is asked. See
        // Ios32JitStats.
        //
        // The guest instructions that ran inside blocks, and those the
        // interpreter's loop walked between blocks: the two are the whole.
        uint64_t in_blocks = 0, walked = 0;
        // The slices; the blocks entered, and of them those the line went
        // on into from the instruction before and those that were a turn a
        // block took inside itself, its last instruction having branched to
        // its first (the others were arrived at); the walks, and of them
        // those begun where the pc arrived.
        uint64_t slices = 0, entered = 0, fallen_into = 0, turns = 0, walks = 0, walks_arrived = 0;
        // How often a block that goes round left for its own first
        // instruction because less of the slice was left than a turn runs.
        uint64_t turns_cut = 0;
        // Of the blocks entered, those entered by a link: from another
        // block's way out, with no arrival between. The links made since the
        // JIT was, and of them those undone since.
        uint64_t linked = 0, links = 0, unlinked = 0;
        // Of the blocks arrived at, those whose arrival the JIT's table of
        // arrivals answered, with no arrival made; how often an answer was
        // put into that table; and how many slots it has.
        uint64_t tabled = 0, doors = 0, door_slots = 0;
        // Of the blocks entered, those entered from another block's way out
        // by a register's value, which found the block in that table; and
        // how often such a way out asked the table and came back to the
        // loop. The first are not among `linked`.
        uint64_t probed = 0, probes_missed = 0;
        // How often the loop's lookup of the cache in front of the blocks
        // missed -- the record's slot showed another record or nothing --
        // and asked behind it, under the JIT's lock; of those, how often it
        // found something made of the record there (its slot had been given
        // to another record since, or another thread had just made it); and
        // how many slots the cache has.
        uint64_t missed = 0, found_behind = 0, cache_slots = 0;
        // `walked` by why: at walkedCause's number.
        uint64_t walked_by[IOS32_TALLY_WALKED] = {};
        // Arrivals the loop asked the host about, imports answered without
        // leaving the loop, and arrivals that were the stop at an import.
        uint64_t host_arrivals = 0, imports_answered = 0, import_stops = 0;
        // The slices of this JIT's interpreters that were not handed to it,
        // by why: at JitSliceReason's number.
        uint64_t slices_elsewhere[size_t(JitSliceReason::Count)] = {};
    };
    // A reason in words.
    static const char* sliceReason(JitSliceReason why);
    // Why an instruction was walked, in words, by its number in
    // Stats::walked_by: the Rust JIT's own list. The first
    // IOS32_JIT_WALKED_OF_A_RECORD are of the record walked, by what would
    // have to be built for the emitter to take it; the rest are of the walk.
    static std::string walkedCause(size_t number);
    // What the JIT of a number says of what ran, for whoever has the number
    // and not the object: an interpreter, of its session's. What the
    // session's interpreters have handed in is taken into the JIT first.
    // Nothing of the code buffer is in it.
    static Stats statsOf(uint32_t number);
    // What a JIT says of itself when it ends, after what it compiled: how
    // much of what its slices ran was inside blocks, and which slices were
    // never its own. Begins with "; " where there is anything to say, and is
    // empty where there is not.
    static std::string ranSaid(const Stats& st);
    Stats stats() const;
    void resetRunStats();

    // What the JIT holds of the process's memory beside its code, by part,
    // in bytes: Ios32JitHolding, worked out from its structures under its
    // lock where it is asked, and counted nowhere on the way from block to
    // block. The two tables of slots are their pages written, which is what
    // the system charges for them; the rest is what the allocator gave.
    struct Holding {
        uint64_t cache_written = 0, cache_span = 0;
        uint64_t arrivals_written = 0, arrivals_asked = 0;
        uint64_t made = 0, made_each = 0, tails = 0, tail_each = 0;
        uint64_t by_key = 0, installed = 0, lines = 0, links = 0, lists = 0;
        // The whole as the system charges it: the pages written of the two
        // tables, and every other part.
        uint64_t charged() const;
        // And as the allocator counts it in use (the host heap of the
        // launcher's line): the tables of arrivals whole, written or not, and
        // every part but the cache, whose pages are the system's.
        uint64_t allocated() const;
    };
    Holding holding() const;
    // What a JIT says it holds when it ends, after what it compiled: begins
    // with "; " and is empty where it holds nothing.
    static std::string heldSaid(const Holding& held);

    // Every opcode the emitter can translate, for the coverage report: the
    // Rust emitter's own answer.
    static bool implemented(uint16_t op);

    // A mutation's name on the command line, and the mutation a name is; None
    // for a name that is no mutation's.
    static const char* mutationName(JitMutation m);
    static JitMutation mutationNamed(const char* name);

private:
    void make(const Loader* session, JitMutation mutation, bool counted);

    // The one interpreter, of a JIT that is one interpreter's.
    Interpreter* interpreter_ = nullptr;
    // The code buffer, which is the process's: this JIT holds it from its
    // making to its end.
    JitCode& code_;
    // How many bytes of it are this JIT's blocks. Added to under the JIT's
    // own lock, by whichever thread compiled, and read by whoever asks.
    std::atomic<uint64_t> code_bytes_{0};
    const char* why_not_ = "";
    // The JIT: null when the host gives out no executable memory, or the
    // library was built for another CpuState.
    Ios32Jit* rust_ = nullptr;
    // Its number among the process's JITs, which is what an interpreter
    // keeps of it: see addJit.
    uint32_t number_ = 0;
};

// The process's JITs by number, which is how an interpreter says which it
// runs in (Interpreter::jit_): one for each session that has one, and a
// session that is over and held back at its stop has its own yet beside the
// next one's. `session` is the loader every interpreter of the session is
// made over -- an Interpreter made over it from here on takes the number --
// or null for a JIT that one interpreter is handed by Interpreter::setJit.
// Nought when the process has as many as it keeps. removeJit, when no
// interpreter that has the number can run again.
//
// And where blocks run, which the fault handler tells a guest access a block
// made by: one range, the process's code buffer.
//
// In core/src/interpreter.cpp and interpreter/run.cpp, and only in a build
// of them with IOS32_JIT: the interpreter of m32run and of the app built
// without it has no JIT to ask after, and no test for one.
uint32_t addJit(Ios32Jit* jit, const Loader* session);
void removeJit(uint32_t number);
void noteJitCode(const void* code, size_t size);
// A slice of an interpreter whose JIT is `number` that the interpreter ran
// and the JIT did not, counted by why; and the counts, copied out.
void noteSliceElsewhere(uint32_t number, JitSliceReason why);
void slicesElsewhere(uint32_t number, uint64_t* out);
// The JIT of a number, or null; what its interpreters have handed in since
// this was last asked (Interpreter::handInTally), taken into it, where its
// counts are read; and the same forgotten.
Ios32Jit* jitNumbered(uint32_t number);
void takeHandedIn(uint32_t number);
void forgetHandedIn(uint32_t number);
// One of the process's two switches was thrown -- a memory watch armed, the
// null page's fault asked for or no longer -- and every JIT there is is told
// how both stand (ios32_jit_switched), so that a thread inside a chain of
// linked blocks comes back to its loop. What setMemoryWatch, setStoreLog and
// setNullPageFaults call, through a pointer core/src/guest_memory.cpp keeps
// and addJit sets: that file is in the build with no JIT too.
void tellJitsOfSwitches();
// An image's map has given up the `span` bytes of addresses from `lo`, where
// it had records somebody had verified: lowerOnDemand has lowered the code
// there again, in the instruction set a branch named, and an arrival there
// is the host's to answer from now on. Every JIT there is is told
// (ios32_jit_given_up): a link to a block there and a block that goes round
// there stood for an arrival the Rust loop took by itself, and are undone.
void tellJitsOfAddressesGivenUp(uint32_t lo, uint32_t span);

}  // namespace ios32

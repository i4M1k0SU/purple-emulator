// The Rust core's C ABI: the interpreter's state and its loop
// (rust/crates/ios32-interpreter).
//
// Not called from where guest code is run: ios32/cpu.h is what that includes,
// and ios32::Interpreter comes here for every record a guest runs -- a whole
// slice where no debug facility is armed, and a record at a time where one
// is, from stepRecord and from stepOne. The
// state is one object both sides read and write in place -- nothing is copied
// or converted at the boundary, which traps, imports, callbacks and lent
// turns cross all the time.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The register file: ios32::CpuState and RecompilerCpu, field for field. 432
// bytes. r[16] is TPIDRURW, the thread's word MRC_TPIDRURW reads and
// MCR_TPIDRURW writes, r[17..30] are nobody's, and r[31] is where a record's
// unused operand fields land (kNoReg masked with 31).
typedef struct Ios32Cpu {
    uint32_t r[32];
    uint8_t n, z, c, v;
    uint64_t d[32];
    uint8_t fn, fz, fc, fv;
    uint32_t excl_addr;
    uint32_t excl_val;
    uint8_t excl_valid;
    uint8_t excl_size;
    uint8_t halted;
    uint32_t fuel;
    uint32_t resume_pc;
    uint32_t entry_pc;
    uint32_t fpscr;
    uint32_t excl_val_hi;
    uint32_t ge;
} Ios32Cpu;

// One lowered record: ios32::Record of ios32/ir.h, sixteen bytes with no
// alignment of its own. Only ever pointed at from here; the library has the
// fields (ios32_ir::Record) and ios32_interpreter_format() its size.
typedef struct Ios32Record Ios32Record;

// What TPIDRURO asks: where the running context's TSD array is.
typedef uint32_t (*Ios32TlsBase)(void);

// GuestMemory::regionEnd, asked of the memory handed with it: the end of the
// run of regions `addr` is in, or `addr` where it is in none.
typedef uint32_t (*Ios32RegionEnd)(const void* memory, uint32_t addr);

struct Ios32Interpreter;

// An arrival the loop does not land on by itself, answered: see
// Ios32InterpreterHost::arrive.
typedef uint32_t (*Ios32Arrive)(struct Ios32Interpreter* in, uint64_t left, uint64_t* charged,
                                const Ios32Record** rec, uint32_t* index);

struct Ios32Interpreter;
struct Ios32InterpreterHost;
struct Ios32InterpreterCheck;

// A guest function the host answers for itself, as an interpreter keeps it:
// the function's address, even, and which stand-in (ios32::StandinId).
typedef struct Ios32Standin {
    uint32_t addr;
    uint32_t id;
} Ios32Standin;

// One section of an image's import stubs, as the loop takes a stub: the
// addresses [lo, hi), `stride` bytes a stub, and the pointer each stub loads,
// `count` of them -- nought where that entry is no stub. The C++'s own table
// (Interpreter::StubTables), said once more for the loop.
typedef struct Ios32StubSection {
    uint32_t lo;
    uint32_t hi;
    uint32_t stride;
    uint32_t count;
    const uint32_t* ptrs;
} Ios32StubSection;

// The imports a session's bridge lets the loop answer itself, which it hands
// each interpreter at its first trap: a byte an import, the kind the library
// gave the name (ios32_import_kind) or nought, `count` of them; and the
// histogram IOS32_SYMHIST keeps of every import's calls, its switch
// (std::atomic<bool>) and its counts (std::atomic<uint64_t>, `count` of them).
// The bridge's, for as long as its session.
typedef struct Ios32ImportTable {
    const uint8_t* kind;
    uint32_t count;
    uint32_t reserved;
    const bool* counting;
    uint64_t* hits;
} Ios32ImportTable;

// How many traps in a row the loop may answer before it stops anyway, so that
// the bridge's pump keeps its cadence: ios32::kFastTrapRun, and the library's
// FAST_TRAP_RUN (rust/crates/ios32-interpreter/src/imports.rs).
enum { IOS32_FAST_TRAP_RUN = 4096, };

// What the slices a JIT ran over an interpreter's state came to, counted in
// the state itself by the one thread that runs it: a JIT is a session's, every
// thread of the session is in it at once, and a count kept in the JIT is a
// write to memory they share on the way from block to block. The JIT's loop
// and its blocks (rust/crates/ios32-jit) write the first eleven and the last
// six, and Interpreter the three between, where it answers an arrival; they
// are added to the JIT's own when the interpreter ends and now and then while
// it lives (Interpreter::handInTally), and what each is of is said where it is
// read (ios32::Jit::Stats). An interpreter with no JIT leaves them at nought,
// in every build: the state is one layout whether or not a JIT is built in.
#define IOS32_TALLY_WALKED 14
typedef struct Ios32Tally {
    // Not nought while a slice is in the JIT; `from` is then `steps` as that
    // slice began.
    uint64_t open;
    uint64_t from;
    // The slices that have ended, and the instructions they ran.
    uint64_t slices;
    uint64_t steps;
    // Arrivals that answered a record a block was entered at or a walk begun
    // from, and records the line went on to from a block or a walk, likewise.
    uint64_t arrived;
    uint64_t fell;
    // Walks of the interpreter's between blocks, and those of them begun
    // where the pc arrived.
    uint64_t walks;
    uint64_t walks_arrived;
    // The instructions walked, by why: at ios32_jit_walked's number.
    uint64_t walked[IOS32_TALLY_WALKED];
    // Turns a block took inside itself after its first -- its last record
    // branched to its own first, and it went round without leaving -- and how
    // often a block that had gone round left for its own start because less
    // of the slice was left than a turn runs.
    uint64_t turns;
    uint64_t turns_cut;
    // Arrivals the host was asked about, imports it answered without leaving
    // the loop, and arrivals that were the stop at an import.
    uint64_t host_arrivals;
    uint64_t imports_answered;
    uint64_t import_stops;
    // Blocks entered from another block's way out, by a link, with no arrival
    // of the loop's between: counted by the block entered, in its own words.
    uint64_t linked;
    // Of the arrivals, those the JIT's table of arrivals answered with no
    // arrival made: counted by the JIT's loop.
    uint64_t tabled;
    // Blocks entered from another block's way out by a register's value, which
    // found the block in the JIT's table of arrivals: counted by the way out,
    // in the block's own words, and taken back by the JIT's loop where the
    // block found was not to be entered. They are among linked.
    uint64_t probed;
    // Ways out by a register's value that asked the JIT's table of arrivals and
    // came back to the loop: counted by the JIT's loop.
    uint64_t probes_missed;
    // Lookups of the JIT's cache in front of its blocks that found the
    // record's slot showing another record or nothing, and asked behind it,
    // under the JIT's lock; and of them those that found something made of the
    // record there -- its slot had been given to another record since, or
    // another thread had made it a moment before. Counted by the JIT's loop.
    uint64_t missed;
    uint64_t found_behind;
} Ios32Tally;

// What one interpreter is, as far as the loop is concerned: the register file
// first, then the image the last fetch landed in, the counters, and where and
// why it last stopped. ios32::Interpreter begins with exactly these fields in
// exactly this order -- its cpu_, base_, code_ ... tally_ -- so a pointer to
// one is a pointer to the other, and static_asserts on both sides and
// ios32_interpreter_format() hold the two layouts to each other.
//
// Everything in it is the C++'s to write between runs and the loop's to write
// during one; the C++ called back from inside a run (see Ios32InterpreterHost)
// writes it too, and the loop holds nothing of it across such a call.
typedef struct Ios32Interpreter {
    Ios32Cpu cpu;
    // The guest window's base, put here when the interpreter is made: host =
    // base + address.
    uint8_t* base;
    // The image the last fetch landed in: its records, the map from
    // (pc - pcmap_base) / 2 to a record number, and a bit a record saying the
    // next record is the next instruction. See Interpreter::recordAt.
    const Ios32Record* code;
    const uint32_t* pcmap;
    const uint8_t* linear;
    uint32_t pcmap_base;
    uint32_t pcmap_count;
    uint32_t code_count;
    // How far that image was moved from where it was lowered for.
    uint32_t slide;
    // The range that covers every import stub section, for one compare.
    uint32_t stub_lo;
    uint32_t stub_span;
    uint64_t steps;
    uint64_t fused_pairs;
    uint32_t stop_pc;
    uint32_t stop_import;
    uint32_t fault_addr;
    // ios32::StopReason, as the last stop left it.
    uint32_t stop;
    // The instruction set the last branch named: IOS32_WANT_*.
    uint8_t want_mode;
    uint8_t last_was_call;
    uint8_t took_backward;
    // IOS32_INTERPRETER_*: what was settled for the run that is under way.
    uint8_t run_flags;
    // The addresses whose arrival is the host's to answer whatever is there:
    // the functions this interpreter's images have stand-ins for, however
    // many. `standins` is `standin_count` of them in the order of their
    // addresses, and `standin_range` is what one compare asks before anything
    // is looked up: the first address in its low word and, in its high word,
    // how far past it the last one's odd spelling is plus one -- so that
    // (pc - first) < span holds of every address of the table, with bit 0
    // set or not, and of none below the first or above the last. Nought with
    // no stand-in, which no pc is within. The table is the interpreter's own,
    // whole before its first run and never written after: see
    // Interpreter::settleStandins.
    uint32_t standin_count;
    uint64_t standin_range;
    const Ios32Standin* standins;
    // The process's memory watch and null-page switch, where the C++ keeps
    // them: read at every store and at a load below 0x1000.
    const uint32_t* mwatch_lo;
    const uint32_t* mwatch_hi;
    const uint8_t* null_page_faults;
    // What TPIDRURO reads: the host's own pointer to the function that says
    // where the running context's TSD array is. The pointer it points at is
    // null until a bridge has said, and the register then reads nought.
    const Ios32TlsBase* tls_base;
    // The C++ a run calls back into; never null during one.
    const struct Ios32InterpreterHost* host;
    const Ios32Record* stop_record;
    // Null but in m32run --interpreter-diff. See Ios32InterpreterCheck.
    struct Ios32InterpreterCheck* check;
    // What was left of the slice when the block now going round inside itself
    // was entered: written by such a block before its first turn, in its own
    // words, and read by it on its way out and by whoever puts back a fault
    // inside it (rust/crates/ios32-jit). A block's own word, and no other
    // block's while it runs: so a block that leaves by a register's value
    // says here, as the last thing it does, which of its ways out that was,
    // where the JIT's loop has to know (IOS32_JIT_SEE_WAY). Nothing else
    // reads or writes it.
    uint64_t turns_from;
    // What the slices a JIT ran over this state came to. See Ios32Tally.
    Ios32Tally tally;
    // The JIT that has noted what kind of interpreter this is -- where its
    // import stubs are, what its stand-ins span and how many they are -- by
    // that JIT's mark, or nought: a slice that begins in the JIT it names asks
    // nothing more of it (rust/crates/ios32-jit, Seen). The JIT's loop writes
    // it, on the thread that runs the interpreter; the host makes it nought
    // where what it says may no longer hold (Interpreter::setJit,
    // settleStandins). After the counts, so that nothing a block reads by its
    // offset moves.
    uint64_t jit_seen;
    // The imports the loop answers itself, where the bridge has handed its
    // table over (Interpreter::setFastImports); null until then, and every
    // import is the host's. See rust/crates/ios32-interpreter/src/imports.rs.
    const Ios32ImportTable* imports;
    // This interpreter's import stubs, section by section (StubTables::flat),
    // which the loop takes as the C++ takes them (Interpreter::takeStub).
    const Ios32StubSection* stub_sections;
    uint32_t stub_section_count;
    // Traps the loop answered since the bridge last saw one, which the bridge
    // takes (Interpreter::takeFastTraps), and all it has answered, never taken
    // (Interpreter::fastTrapsAnswered): both loops count into these.
    uint32_t fast_traps;
    uint64_t fast_answered;
    // The interpreter's GuestMemory, and the C++'s question of it: the end of
    // the run of regions an address is in, or the address where it is in none
    // (GuestMemory::regionEnd). How the library bounds a guest string as the
    // bridge bounded it.
    const void* region_memory;
    Ios32RegionEnd region_end;
    // The C++'s own arrival (Interpreter::rustArrive), which the host's table
    // does not name: it names the library's (ios32_interpreter_arrive), which
    // answers an import's stub or trap whose import is the library's and
    // hands every other arrival on to this one.
    Ios32Arrive arrive_host;
} Ios32Interpreter;

// Ios32Interpreter::want_mode.
enum {
    IOS32_WANT_ARM = 1,
    IOS32_WANT_THUMB = 2,
    IOS32_WANT_BY_VALUE = 4,
};

// Ios32Interpreter::run_flags.
enum {
    // A compare and the conditional branch after it run as one.
    IOS32_INTERPRETER_FUSE = 1 << 0,
    // The compiled-entry gate can open, so each instruction says whether it
    // was a call taken or a branch taken backward.
    IOS32_INTERPRETER_GATE = 1 << 1,
    // No probe or gate has anything to say about an arrival, so one that
    // lands on a record of the cached image, in the set it named, at an
    // address that is no stand-in's (`standins`), is taken without asking
    // the host.
    IOS32_INTERPRETER_PLAIN_ARRIVAL = 1 << 2,
    // IOS32_FPWATCH is set: each arithmetic instruction on singles looks at
    // what it made, and says a float that has left any sane range.
    IOS32_INTERPRETER_FPWATCH = 1 << 3,
};

// What a run calls back into. Each is the C++'s own code for the thing --
// nothing here is a second implementation -- and each may write the whole of
// the Ios32Interpreter it is handed.
typedef struct Ios32InterpreterHost {
    // The pc arrived somewhere the loop does not take by itself: a stub, a
    // trap, a function with a stand-in or a compiled body, an address with no
    // record or one in the other instruction set. Runs the C++ loop's own
    // arrival until there is a record to execute or a reason to stop.
    // `left` is what remains of the slice and `*charged` what the arrival
    // spent of it. Answers ios32::StopReason: Running with `*rec` the record
    // at cpu.r[15] and `*index` its number in `code`, or the stop.
    uint32_t (*arrive)(struct Ios32Interpreter* in, uint64_t left, uint64_t* charged,
                       const Ios32Record** rec, uint32_t* index);
    // One record the loop does not run itself, run by the host against the
    // same state: SVC, BKPT and UDF, and for the plain loop a store that
    // finds a memory watch armed. Nonzero when it ran; zero when it stopped,
    // with the reason in `stop`.
    uint32_t (*host_op)(struct Ios32Interpreter* in, const Ios32Record* rec, uint32_t pc,
                        uint32_t* next_pc);
    // A record only the linear sweep vouched for, fallen into. Nought to go
    // on and run it, or the ios32::StopReason to stop with.
    uint32_t (*unverified)(struct Ios32Interpreter* in, const Ios32Record* rec, uint32_t pc);
    // A store the memory watch covers, told by the checked entries before
    // they make it: where, how many bytes, and the value. The watch's report
    // (ios32::detail::reportWrite) and nothing else; it is handed no state.
    void (*stored)(uint32_t addr, uint32_t size, uint64_t value);
} Ios32InterpreterHost;

// What m32run --interpreter-diff hangs on an interpreter: the stores the last
// step or run made, and a sabotage to commit. Read only by the checked
// entries below, which are the same source as the plain ones and are also
// the ones that report a store to a memory watch (Ios32InterpreterHost::stored).
#define IOS32_INTERPRETER_CHECK_STORES 40
typedef struct Ios32InterpreterCheck {
    // IOS32_MUTATE_*, or nought.
    uint32_t mutate;
    // How many stores there were; the first IOS32_INTERPRETER_CHECK_STORES are kept.
    uint32_t stores;
    struct {
        uint32_t addr;
        uint32_t size;
    } store[IOS32_INTERPRETER_CHECK_STORES];
} Ios32InterpreterCheck;

// The layout in numbers: ios32/rust/interpreter_layout.def, a line a struct's size
// and a line a field's offset and size, which the Rust library is compiled
// against as this header is (rust/crates/ios32-interpreter/src/layout.rs). Each
// line is a static_assert here. A struct changed in this header alone does
// not compile, and neither does the list changed to match while the Rust's
// structs have not been: a program and a library built from one tree have
// one layout, and nothing has to ask at run time whether they do.
#ifdef __cplusplus
#define IOS32_LAYOUT_SIZE(S, BYTES) \
    static_assert(sizeof(S) == BYTES, #S " is not the size ios32/rust/interpreter_layout.def gives it");
#define IOS32_LAYOUT_FIELD(S, F, OFFSET, BYTES)                              \
    static_assert(offsetof(S, F) == OFFSET && sizeof(S::F) == BYTES,         \
                  #S "::" #F " is not where ios32/rust/interpreter_layout.def puts it");
#include "ios32/rust/interpreter_layout.def"
#undef IOS32_LAYOUT_SIZE
#undef IOS32_LAYOUT_FIELD
#endif

// The sabotages: each makes the Rust side wrong in one way a checker has to
// notice. See core/host/m32run/probe_interpreter_diff.cpp.
enum {
    IOS32_MUTATE_NONE = 0,
    IOS32_MUTATE_ASR_CARRY,       // ASR by 32 or more leaves the carry alone
    IOS32_MUTATE_THUMB_PATTERN,   // a Thumb byte-pattern constant is a rotated one
    IOS32_MUTATE_COND_HI,         // HI holds on C alone
    IOS32_MUTATE_RSC_CARRY,       // RSC borrows nothing
    IOS32_MUTATE_LDM_DB,          // a decrement-before block starts a word high
    IOS32_MUTATE_THUMB_LR,        // a Thumb call leaves an even return address
    IOS32_MUTATE_STREX_WIDTH,     // STREXB succeeds on a word reservation
    IOS32_MUTATE_UMLAL_HIGH,      // UMLAL forgets the accumulator's high word
    IOS32_MUTATE_EXTEND_ROTATE,   // SXTAH and its kin ignore the rotation
    IOS32_MUTATE_THUMB_PC,        // r15 reads eight ahead in Thumb
    IOS32_MUTATE_FUSED_FALL,      // a fused branch not taken skips a record
    IOS32_MUTATE_STRB_WIDE,       // STRB stores the whole register
    IOS32_MUTATE_WRITEBACK,       // a post-indexed load forgets its writeback
    IOS32_MUTATE_VADD_ORDER,      // VADD takes its operands the other way round
    IOS32_MUTATE_VMLA_ORDER,      // VMLA sums the other way round from the answers'
    IOS32_MUTATE_VMLA_FUSED,      // VMLA rounds once, as VFMA does
    IOS32_MUTATE_VNMLA_SIGN,      // VNMLA is -(d + p): an exact cancellation is -0
    IOS32_MUTATE_VCMP_UNORDERED,  // an unordered compare leaves V clear
    IOS32_MUTATE_VCVTR_MODE,      // VCVTR rounds to nearest whatever FPSCR says
    IOS32_MUTATE_VCVT_NAN,        // a NaN converts to the most negative integer
    IOS32_MUTATE_VMOV_QUIET,      // a single moved between registers is quieted
    IOS32_MUTATE_FLDMX_WORD,      // the deprecated block moves forget their extra word
    IOS32_MUTATE_VECTOR_WRAP,     // a short vector runs on into the next bank
    IOS32_MUTATE_FIX_EXTEND,      // a double's signed fixed-point result is not sign-extended
    IOS32_MUTATE_VN_ADD_ORDER,    // a float lane's sum takes its operands the other way round
    IOS32_MUTATE_VN_MLA_FUSED,    // a vector VMLA rounds once, as VFMA does
    IOS32_MUTATE_VN_QADD_WRAP,    // a saturating add or subtract wraps
    IOS32_MUTATE_VN_RSHR_TRUNCATES,  // a rounding shift right adds no half
    IOS32_MUTATE_VN_RECPE_TABLE,  // VRECPE answers the next entry of its table
    IOS32_MUTATE_VN_NARROW_HALF,  // VMOVN keeps the high half of each lane
    IOS32_MUTATE_VN_SCALAR_LANE,  // a by-scalar operand is the lane beside the one named
    IOS32_MUTATE_VN_LOAD_WRITEBACK,  // a vector load or store moves its base a register too far
    IOS32_MUTATE_VN_RHADD_SIGNED,    // a rounding halving add reads its lanes with the other sign
    IOS32_MUTATE_VN_ZIP_HALVES,      // VZIP and VUZP write each register the other's lanes
    IOS32_MUTATE_VN_WIDEN_SIGN,      // VADDL and VADDW widen their lanes with the other sign
    IOS32_MUTATE_VN_RSHRN_AMOUNT,    // VRSHRN forgets its amount
    IOS32_MUTATE_COUNT,
};

// The layout this library was built with, for the C++ to hold against its own
// as a process starts (Interpreter::layoutRefusal) -- which is how a library
// built from another tree is found, since nothing compiled the two together:
// sizes, then the offset of each field of Ios32Interpreter after the register file,
// in order.
typedef struct Ios32InterpreterFormat {
    uint32_t cpu_size;
    uint32_t record_size;
    uint32_t interpreter_size;
    uint32_t check_size;
    uint32_t op_count;
    uint32_t cpu_d;
    uint32_t cpu_fpscr;
    uint32_t cpu_ge;
    uint32_t field[41];
} Ios32InterpreterFormat;
const Ios32InterpreterFormat* ios32_interpreter_format(void);

// Runs until something stops it or `max_steps` instructions have run, from
// cpu.r[15]. Answers ios32::StopReason, or IOS32_RUN_FAULT when a guest access
// of the loop's own faulted: the registers are then as the fault left them,
// stop_pc is the instruction, and the caller lands it as it lands a fault
// taken in C++. IOS32_RUN_NULL_FAULT is the fault a guest asked for of a load
// from the null page: nothing was read, fault_addr is the address, and it is
// landed the same way. `in` is the calling thread's alone for the call; the
// loop calls in->host, and holds nothing of *in across such a call.
uint32_t ios32_interpreter_run(Ios32Interpreter* in, uint64_t max_steps);
enum { IOS32_RUN_FAULT = 0x100, IOS32_RUN_NULL_FAULT = 0x101 };
// The ios32::StopReason the loop gives by itself, by their numbers: the rest
// it hands back as a callback gave them. The first two are a record it stops
// at -- what the lowering could not name, and floating point it put off --
// with stop, stop_pc and stop_record set. core/src/interpreter.cpp holds these to
// the enum.
enum {
    IOS32_RUN_UNSUPPORTED = 3,
    IOS32_RUN_SIMD_NOT_LOWERED = 4,
    IOS32_RUN_STEP_LIMIT = 9,
    IOS32_RUN_RETURNED = 10,
};

// The same loop as m32run --interpreter-diff runs it: the same source, noting each
// store in in->check and committing the sabotage it names.
uint32_t ios32_interpreter_run_checked(Ios32Interpreter* in, uint64_t max_steps);

// One record run against the state at `pc`, which is how
// Interpreter::stepRecord, stepOne and the loop the debug facilities have run
// one: r15 reads as that instruction's and `*next_pc` is where control goes.
// `in->base` is the window's base and `in->host` the callbacks, or null where
// no store is to be reported; the tables are not read.
uint32_t ios32_interpreter_step(Ios32Interpreter* in, const Ios32Record* rec, uint32_t pc, uint32_t* next_pc);
// The same step by the instantiation that observes: each store noted in
// in->check and told to a memory watch that covers it, and the sabotage
// in->check names committed. What runs a record while a watch is armed.
uint32_t ios32_interpreter_step_checked(Ios32Interpreter* in, const Ios32Record* rec, uint32_t pc,
                                   uint32_t* next_pc);
enum {
    IOS32_STEP_DONE = 0,
    IOS32_STEP_FAULT = 1,   // a guest access faulted; registers as the fault left them
    IOS32_STEP_HOST = 2,    // the host's record (SVC, BKPT, UDF); nothing changed but r15
    IOS32_STEP_STOP = 3,    // a record to stop at, the reason in `stop`; nothing changed but r15
    IOS32_STEP_NULL_FAULT = 4,  // the null-page fault a guest asked for, at fault_addr
    IOS32_STEP_UNMADE = 5,  // a record no lowering makes: a stop, as an unsupported one
};

// Every guest access the loop makes is one host instruction whose address is
// in a table (the section __DATA,__i32_ext). A fault at such an address is not
// jumped away from: the handler sets x17 to one, moves the pc past the
// instruction and returns, and the loop answers the fault by returning. This
// says whether `pc` is in the table; it reads the table and calls nothing, so
// a signal handler may ask it.
uint32_t ios32_interpreter_ext_has(uint64_t pc);
size_t ios32_interpreter_ext_count(void);

// The signal an iPhone 5 raises at a record the interpreter stops at -- 4
// (SIGILL) at UDF, at CP15, at a floating-point register user code may not
// read, at what ARMv8 added and at what no decoder names; 5 (SIGTRAP) at BKPT
// and at the UDF a debugger traps with -- or nought where the stop is one of
// this side's own (rust/crates/ios32-interpreter/src/signal.rs). `op` and
// `named` are the record's opcode and imm, `word` the instruction: ARM's
// word, Thumb's first halfword above its second, or its one halfword.
uint32_t ios32_interpreter_signal_of(uint16_t op, uint32_t named, uint32_t word, bool thumb, uint8_t size);

// The imports the loop answers itself (rust/crates/ios32-interpreter/src/imports.rs).
//
// libm, the OSAtomic family, the C string functions that write, the libgcc
// helpers the C++ loop's table lacks, std::string::compare and the time of
// day: their one body is the library's, and LibcBridge::call has no arm for
// them. The loop answers one where it arrives at its stub or trap, and asks
// the host nothing; what is here is for the C++ that reaches one otherwise.
//
// The kind of the import `name`, as the image spells it, or nought for one
// the library does not answer: asked once an import, as the bridge classifies
// an image's imports.
uint8_t ios32_import_kind(const char* name);
// The trap at `pc`, taken as the loop takes one, for the C++ loop of the debug
// facilities (Interpreter::fastImport): IOS32_IMPORT_ANSWERED with the import
// answered and counted and its return made, IOS32_IMPORT_DECLINED for one of
// the library's that is the bridge's to answer -- the kFastTrapRun-th, one
// refused, one that writes under a memory watch -- and IOS32_IMPORT_NOT_OURS
// for every other.
enum {
    IOS32_IMPORT_NOT_OURS = 0,
    IOS32_IMPORT_ANSWERED = 1,
    IOS32_IMPORT_DECLINED = 2,
};
uint32_t ios32_import_take(Ios32Interpreter* in, uint32_t pc);
// The arrival the host's table names (Ios32InterpreterHost::arrive): an
// import's stub or trap whose import is the library's answered, and the next
// arrival landed, with no call into the C++; every other arrival handed on to
// `in`'s arrive_host, as the loop would have handed it.
uint32_t ios32_interpreter_arrive(Ios32Interpreter* in, uint64_t left, uint64_t* charged,
                                  const Ios32Record** rec, uint32_t* index);
// The import `name` answered for the bridge, over `in`'s registers and window:
// true with the registers the answer and the return still the caller's to
// make, false where it is refused -- nothing written, and the bridge's words
// for why in `why` (`cap` bytes, terminated).
bool ios32_import_answer(const char* name, Ios32Interpreter* in, char* why, size_t cap);

// The stand-ins (ios32/standins.h, rust/crates/ios32-interpreter/src/standin.rs).
//
// The loop answers the cascade (IcvEvalHidHaarClassifier), the row
// resample (BilinearRowResample), the plane test (IntersectAabbPlaneBounds)
// and the hash lookup (DenseHashFindInt) itself, where it arrives at one of
// them in a
// slice it takes its own arrivals in, and asks the host nothing. This runs
// one for the C++ that arrives at it otherwise -- in a slice with a probe or
// a gate, in a call into the guest the host makes, in a differential -- over
// `cpu` and the window at `base`, telling a write the memory watch
// [*watch_lo, *watch_hi) covers to `stored` first. The inflating one
// (StbiZlibDecodeMallocGuesssize) returns a block of the guest's heap, which is
// the C++'s, and is declined here, as every stand-in is while no session heap
// is published. Answers IOS32_STANDIN_*.
enum {
    IOS32_STANDIN_DECLINED = 0,  // nothing written: the guest's own function runs
    IOS32_STANDIN_ANSWERED = 1,  // r0 is the answer and the pc where the function
                                 // returns to (lr as it was found; lr is the
                                 // function's to leave); the caller makes the return
    IOS32_STANDIN_FAULT = 2,     // a guest access faulted, registers untouched;
                                 // the handler has noted where
};
uint32_t ios32_standin_run(uint32_t id, Ios32Cpu* cpu, uint8_t* base, const uint32_t* watch_lo,
                           const uint32_t* watch_hi,
                           void (*stored)(uint32_t addr, uint32_t size, uint64_t value));
// One call of stand-in `id` the C++ answered, which made `bytes`; and the
// counts of each, the calls either side answered and what they made, which
// the session prints when it ends.
void ios32_standin_counted(uint32_t id, uint64_t bytes);
uint64_t ios32_standin_calls(uint32_t id);
uint64_t ios32_standin_bytes(uint32_t id);
// How many stand-ins interpreters took from their images: told by each one
// that takes some, and printed with the counts, zero included, because zero
// is the answer that matters.
void ios32_standins_note_registered(uint32_t n);
uint32_t ios32_standins_registered(void);
// IOS32_NO_STANDINS set to anything but 0 turns them all off, so that one
// binary runs both ways: read once, at the first question.
bool ios32_standins_enabled(void);
// The heap a stand-in allocates from, which has to be the one the guest's own
// malloc uses: a GuestHeap*, published by the bridge for its session and
// cleared with it (rather than reached through the interpreter, which learns
// its bridge at its first trap). Null while there is none.
void ios32_standins_set_heap(void* heap);
void* ios32_standins_heap(void);

// FPSCR's mode on the host's FPCR (rust/crates/ios32-interpreter/src/fp_mode.rs,
// core/include/ios32/fp_mode.h). Whether it is: IOS32_FP_MODE, which the C++
// reads once a process and says here before any guest code runs.
void ios32_fp_mode_set(bool on);
// Whose answers the processor gives where ARMv7 leaves them to it: an iPhone
// 5's, or execute()'s (rust/crates/ios32-ir/src/answers.rs). IOS32_DEVICE_ANSWERS,
// which the C++ reads once a process, and the probes that hold a record of
// execute()'s (ios32::setDeviceAnswers).
void ios32_device_answers_set(bool on);
// The mistake m32run --fp-mutate asks the mode to make, so that a check can
// be seen to catch it. None in the app.
enum {
    IOS32_FP_MUTATE_NONE = 0,
    IOS32_FP_MUTATE_EXIT,      // a run ends with the guest's mode left in FPCR
    IOS32_FP_MUTATE_PAD,       // a fault's landing pad leaves FPCR as it found it
    IOS32_FP_MUTATE_BRACKET,   // NEON's float arithmetic runs under the guest's mode
    IOS32_FP_MUTATE_QUESTION,  // a block with NEON float arithmetic asks FPSCR's length and stride alone
    IOS32_FP_MUTATE_START,     // a thread starts at FPSCR 0
    IOS32_FP_MUTATE_SVC,       // an SVC the C++ answers runs under the guest's mode
    IOS32_FP_MUTATE_VMSR,      // VMSR leaves FPCR as it was
    IOS32_FP_MUTATE_INHERIT,   // a callback inside a trap starts as a thread does, not at its caller's FPSCR
    IOS32_FP_MUTATE_LIVE,      // a run's first float instruction leaves the host's FPCR as the host has it
    IOS32_FP_MUTATE_ENTER,     // a block with float arithmetic does not ask whether the mode is in FPCR
};
void ios32_fp_mutate(uint32_t kind);

#ifdef __cplusplus
}  // extern "C"
#endif

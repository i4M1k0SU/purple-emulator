//! What the interpreter's two sides share: `core/include/ios32/rust/interpreter.h`, type for type.
//!
//! One [`Interpreter`] is the first thing in one `ios32::Interpreter`, and both sides read and write it in
//! place. The layouts are held to the header's where both are compiled, by the list of numbers the
//! `layout` module reads, and a library from another tree is told from this one by [`FORMAT`]. A record, the header's `Ios32Record`, is `ios32-ir`'s [`Record`].

use core::ffi::c_void;
use core::mem::{offset_of, size_of};
use core::sync::atomic::{AtomicBool, AtomicU64};

use ios32_ir::{Record, opcodes};

/// `Ios32Cpu`: `ios32::CpuState` and `RecompilerCpu`, field for field.
#[repr(C)]
pub struct Cpu {
    /// Thirty-two wide, of which sixteen are the guest's core registers and `r[16]` its TPIDRURW
    /// (`registers::TPIDRURW`); a record's unused operand fields hold 0xFF and land on `r[31]`.
    pub r: [u32; 32],
    pub n: u8,
    pub z: u8,
    pub c: u8,
    pub v: u8,
    pub d: [u64; 32],
    /// FPSCR's four condition flags, the header's `fn`, `fz`, `fc` and `fv`.
    pub fp_n: u8,
    pub fp_z: u8,
    pub fp_c: u8,
    pub fp_v: u8,
    pub excl_addr: u32,
    pub excl_val: u32,
    pub excl_valid: u8,
    pub excl_size: u8,
    pub halted: u8,
    pub fuel: u32,
    pub resume_pc: u32,
    pub entry_pc: u32,
    pub fpscr: u32,
    pub excl_val_hi: u32,
    /// APSR's GE bits in bits 0-3, and its Q in bit 27, where APSR has it ([`Q`]): what MRS reads
    /// beside the four flags, and what MSR writes.
    pub ge: u32,
}

/// APSR.Q, the sticky flag a saturation sets, as [`Cpu::ge`] keeps it.
pub const Q: u32 = 1 << 27;

/// The mode MRS reads in APSR's low five bits: user, the only one a guest runs in.
pub const USER_MODE: u32 = 0x10;

/// `Ios32InterpreterHost`: the C++ a run calls back into.
#[repr(C)]
pub struct Host {
    pub arrive: unsafe extern "C" fn(
        cx: *mut Interpreter,
        left: u64,
        charged: *mut u64,
        rec: *mut *const Record,
        index: *mut u32,
    ) -> u32,
    pub host_op: unsafe extern "C" fn(cx: *mut Interpreter, rec: *const Record, pc: u32, next_pc: *mut u32) -> u32,
    pub unverified: unsafe extern "C" fn(cx: *mut Interpreter, rec: *const Record, pc: u32) -> u32,
    /// A store the memory watch covers, told before it is made: where, how many bytes, and the
    /// value. It is handed no state and touches none.
    pub stored: unsafe extern "C" fn(addr: u32, size: u32, value: u64),
}

/// What `Interpreter::tls_base` points at: the host's answer to "where is this thread's TSD array", or
/// nothing where no bridge has said.
pub type TlsBase = Option<unsafe extern "C" fn() -> u32>;

/// `Ios32StubSection`: one section of import stubs, `[lo, hi)`, `stride` bytes a stub, and the
/// pointer each stub loads -- `count` of them, nought where that entry is no stub.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct StubSection {
    pub lo: u32,
    pub hi: u32,
    pub stride: u32,
    pub count: u32,
    pub ptrs: *const u32,
}

/// `Ios32ImportTable`: the imports a session's bridge lets the loop answer itself, a byte an import
/// (the `imports` module's kinds), and the counts `IOS32_SYMHIST` keeps of every import -- the
/// bridge's switch and its array.
#[repr(C)]
#[derive(Debug)]
pub struct ImportTable {
    pub kind: *const u8,
    pub count: u32,
    pub reserved: u32,
    pub counting: *const AtomicBool,
    pub hits: *const AtomicU64,
}

/// An arrival answered, as the host answers one: `Host::arrive`'s type, and what
/// `Interpreter::arrive_host` names.
pub type Arrive = unsafe extern "C" fn(
    cx: *mut Interpreter,
    left: u64,
    charged: *mut u64,
    rec: *mut *const Record,
    index: *mut u32,
) -> u32;

/// What `Interpreter::region_end` points at: `GuestMemory::regionEnd`, asked of the memory handed
/// with it.
pub type RegionEnd = Option<unsafe extern "C" fn(memory: *const c_void, addr: u32) -> u32>;

/// How many stores an [`Check`] keeps: `IOS32_INTERPRETER_CHECK_STORES`.
pub const CHECK_STORES: usize = 40;

/// `Ios32InterpreterCheck`: what `m32run --interpreter-diff` hangs on an interpreter.
#[repr(C)]
pub struct Check {
    pub mutate: u32,
    pub stores: u32,
    pub store: [[u32; 2]; CHECK_STORES],
}

/// `Ios32Standin`: a guest function the host answers for itself, by its address, even.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Standin {
    pub addr: u32,
    /// Which stand-in: the host's own number, which nothing here reads.
    pub id: u32,
}

/// How many ways [`Tally::walked`] counts an instruction the interpreter walked for a JIT:
/// `IOS32_TALLY_WALKED`.
pub const TALLY_WALKED: usize = 14;

/// `Ios32Tally`: what the slices a JIT ran over this state came to, counted here, in the
/// interpreter's own memory, by the one thread that runs it. A JIT is a session's and every
/// thread of the session is in it at once, so a count kept in the JIT is a write to memory they
/// share on the way from block to block; these are added to the JIT's own when the interpreter
/// ends, and now and then while it lives. An interpreter that has no JIT leaves them at nought.
///
/// The JIT's loop and its blocks write the first eleven and the last six, and the host the
/// three between, where it answers an arrival; what each count is of is said where it is read
/// (`ios32-jit`'s `Stats`).
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Tally {
    /// Not nought while a slice is in the JIT, and then `from` is the state's count of
    /// instructions as that slice began.
    pub open: u64,
    pub from: u64,
    /// The slices that have ended, and the instructions they ran.
    pub slices: u64,
    pub steps: u64,
    /// Arrivals that answered a record a block was entered at or a walk begun from, and records
    /// the line went on to from a block or a walk, likewise.
    pub arrived: u64,
    pub fell: u64,
    /// Walks of the interpreter's between blocks, and those of them begun where the pc arrived.
    pub walks: u64,
    pub walks_arrived: u64,
    /// The instructions walked, by why they were.
    pub walked: [u64; TALLY_WALKED],
    /// Turns a block took inside itself after its first: its last record branched to its own
    /// first, and it went round without leaving. And how often a block that had gone round
    /// left for its own start because less of the slice was left than a turn runs.
    pub turns: u64,
    pub turns_cut: u64,
    /// Arrivals the host was asked about, imports it answered without leaving the loop, and
    /// arrivals that were the stop at an import.
    pub host_arrivals: u64,
    pub imports_answered: u64,
    pub import_stops: u64,
    /// Blocks entered from another block's way out, by a link, with no arrival of the loop's
    /// between: counted by the block entered, in its own words.
    pub linked: u64,
    /// Of the arrivals, those the JIT's table of arrivals answered, with no arrival made: counted
    /// by the loop.
    pub tabled: u64,
    /// Blocks entered from another block's way out by a register's value, which found the block in
    /// the JIT's table of arrivals: counted by the way out, in the block's own words, and taken
    /// back by the loop where the block found was not to be entered. They are among the linked.
    pub probed: u64,
    /// Ways out by a register's value that asked the table of arrivals and came back to the loop:
    /// nothing was shown there for this interpreter, or the block shown was not to be entered.
    /// Counted by the loop.
    pub probes_missed: u64,
    /// Lookups of the JIT's cache in front of its blocks that found the record's slot showing
    /// another record or nothing, and asked behind it, under the JIT's lock; and of them those
    /// that found something made of the record there -- its slot had been given to another
    /// record since, or another thread had made it a moment before. Counted by the loop.
    pub missed: u64,
    pub found_behind: u64,
}

/// `Ios32Interpreter`: one interpreter, as far as the loop is concerned.
#[repr(C)]
pub struct Interpreter {
    pub cpu: Cpu,
    pub base: *mut u8,
    pub code: *const Record,
    pub pcmap: *const u32,
    pub linear: *const u8,
    pub pcmap_base: u32,
    pub pcmap_count: u32,
    pub code_count: u32,
    pub slide: u32,
    pub stub_lo: u32,
    pub stub_span: u32,
    pub steps: u64,
    pub fused_pairs: u64,
    pub stop_pc: u32,
    pub stop_import: u32,
    pub fault_addr: u32,
    pub stop: u32,
    pub want_mode: u8,
    pub last_was_call: u8,
    pub took_backward: u8,
    pub run_flags: u8,
    pub standin_count: u32,
    /// The first stand-in's address in the low word and the table's span in the high one: see
    /// the header.
    pub standin_range: u64,
    pub standins: *const Standin,
    pub mwatch_lo: *const u32,
    pub mwatch_hi: *const u32,
    pub null_page_faults: *const u8,
    pub tls_base: *const TlsBase,
    pub host: *const Host,
    pub stop_record: *const Record,
    pub check: *mut Check,
    /// What was left of the slice when the block now going round inside itself was entered:
    /// written by such a block before its first turn, in its own words, and read by it on its
    /// way out and by whoever puts back a fault inside it -- how many turns it took is that,
    /// less what is left, by its length. Nothing else reads it, and no other block writes it.
    pub turns_from: u64,
    /// What the slices a JIT ran over this state came to: see [`Tally`].
    pub tally: Tally,
    /// The JIT that has noted what kind of interpreter this is -- where its import stubs are,
    /// what its table of stand-ins spans and how many they are (`ios32-jit`'s `Seen`) -- by that
    /// JIT's mark, or nought. A slice that begins in the JIT this names asks nothing more of it.
    /// Written by the JIT's loop, on the thread that runs this interpreter, where a slice finds
    /// it another's; and made nought by the host where what it says may no longer hold: the
    /// interpreter handed another JIT, its stand-ins settled again (`Interpreter::setJit`,
    /// `settleStandins`). Last, after the counts, so that nothing a block reads by its offset
    /// moves.
    pub jit_seen: u64,
    /// The imports the loop answers itself (the `imports` module), where a bridge has handed its
    /// table over; null until then, and every import is the host's.
    pub imports: *const ImportTable,
    /// The interpreter's import stubs, section by section, which the loop takes as the C++ takes
    /// them (`Interpreter::takeStub`).
    pub stub_sections: *const StubSection,
    pub stub_section_count: u32,
    /// Traps the loop answered since the bridge last saw one, which the bridge takes
    /// (`Interpreter::takeFastTraps`); and every trap it has answered, never taken.
    pub fast_traps: u32,
    pub fast_answered: u64,
    /// The interpreter's `GuestMemory`, and the C++'s question of it: where the run of regions an
    /// address is in ends.
    pub region_memory: *const c_void,
    pub region_end: RegionEnd,
    /// The C++'s own arrival, which the host's table does not name: it names
    /// `run::arrive_answering_imports`, which hands on here what is not an import this side answers.
    pub arrive_host: Option<Arrive>,
}

/// `Ios32InterpreterFormat`: the layout this library was built with.
#[repr(C)]
pub struct Format {
    pub cpu_size: u32,
    pub record_size: u32,
    pub interpreter_size: u32,
    pub check_size: u32,
    pub op_count: u32,
    pub cpu_d: u32,
    pub cpu_fpscr: u32,
    pub cpu_ge: u32,
    pub field: [u32; 41],
}

/// What `ios32_interpreter_format` answers.
pub static FORMAT: Format = Format {
    cpu_size: size_of::<Cpu>() as u32,
    record_size: size_of::<Record>() as u32,
    interpreter_size: size_of::<Interpreter>() as u32,
    check_size: size_of::<Check>() as u32,
    op_count: opcodes::COUNT as u32,
    cpu_d: offset_of!(Cpu, d) as u32,
    cpu_fpscr: offset_of!(Cpu, fpscr) as u32,
    cpu_ge: offset_of!(Cpu, ge) as u32,
    field: [
        offset_of!(Interpreter, base) as u32,
        offset_of!(Interpreter, code) as u32,
        offset_of!(Interpreter, pcmap) as u32,
        offset_of!(Interpreter, linear) as u32,
        offset_of!(Interpreter, pcmap_base) as u32,
        offset_of!(Interpreter, pcmap_count) as u32,
        offset_of!(Interpreter, code_count) as u32,
        offset_of!(Interpreter, slide) as u32,
        offset_of!(Interpreter, stub_lo) as u32,
        offset_of!(Interpreter, stub_span) as u32,
        offset_of!(Interpreter, steps) as u32,
        offset_of!(Interpreter, fused_pairs) as u32,
        offset_of!(Interpreter, stop_pc) as u32,
        offset_of!(Interpreter, stop_import) as u32,
        offset_of!(Interpreter, fault_addr) as u32,
        offset_of!(Interpreter, stop) as u32,
        offset_of!(Interpreter, want_mode) as u32,
        offset_of!(Interpreter, last_was_call) as u32,
        offset_of!(Interpreter, took_backward) as u32,
        offset_of!(Interpreter, run_flags) as u32,
        offset_of!(Interpreter, standin_count) as u32,
        offset_of!(Interpreter, standin_range) as u32,
        offset_of!(Interpreter, standins) as u32,
        offset_of!(Interpreter, mwatch_lo) as u32,
        offset_of!(Interpreter, mwatch_hi) as u32,
        offset_of!(Interpreter, null_page_faults) as u32,
        offset_of!(Interpreter, tls_base) as u32,
        offset_of!(Interpreter, host) as u32,
        offset_of!(Interpreter, stop_record) as u32,
        offset_of!(Interpreter, check) as u32,
        offset_of!(Interpreter, turns_from) as u32,
        offset_of!(Interpreter, tally) as u32,
        offset_of!(Interpreter, jit_seen) as u32,
        offset_of!(Interpreter, imports) as u32,
        offset_of!(Interpreter, stub_sections) as u32,
        offset_of!(Interpreter, stub_section_count) as u32,
        offset_of!(Interpreter, fast_traps) as u32,
        offset_of!(Interpreter, fast_answered) as u32,
        offset_of!(Interpreter, region_memory) as u32,
        offset_of!(Interpreter, region_end) as u32,
        offset_of!(Interpreter, arrive_host) as u32,
    ],
};

// A record's layout is `ios32-ir`'s, and the header's `Ios32Record` is only ever pointed at: its size
// and the two fields read by offset are said here. The structs of this file are held to
// `interpreter_layout.def`, every field of them, by the `layout` module.
const _: () = assert!(size_of::<Record>() == 16);
const _: () = assert!(offset_of!(Record, imm) == 8);
const _: () = assert!(offset_of!(Record, extra) == 15);
const _: () = assert!(size_of::<Check>() == 8 + 8 * CHECK_STORES);

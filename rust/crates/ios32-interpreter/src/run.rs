//! The loop: what `Interpreter::runLoop<false>` of `core/src/interpreter/run.cpp` was, and the only
//! one a slice with no debug facility armed runs in.
//!
//! The same fetch -- a pointer that walks the records while `Image::linearNext` says the next
//! record is the next instruction, and the pc map only when the pc arrived from somewhere else --
//! the same fusion of a compare with the conditional branch after it, and the same stores to the
//! state in the same order, but for the count of instructions and r15, which a stretch of the line
//! writes at its end and before anything it calls (see [`walk`]). What an arrival can need beyond a record of the cached image -- an
//! import stub, a trap and the imports answered in the loop, a stand-in the C++ answers, a compiled
//! body, a probe, code lowered where the guest arrived -- is the C++ loop's own arrival, called
//! through [`Host::arrive`](crate::Host); a stand-in that is this side's is answered here (the
//! `standin` module), and an import that is, by the arrival the host's table names first
//! ([`arrive_answering_imports`]); the three records that are the host's, the stops, go through
//! `host_op`. [`step`] is one record and nothing of the loop, for the C++ that fetches for itself:
//! the loop the debug facilities have, `stepRecord` and `stepOne`.
//!
//! The state is handed in as a pointer and the loop makes a reference of it for the stretch
//! between two calls out and no longer: the C++ called back writes the same object, and may run
//! guest code on another interpreter before it returns. Nothing here owns anything, so a C++ fault
//! pad that is jumped to from under a callback skips frames with nothing to drop.

use core::ptr;

use ios32_ir::{NO_RECORD, Op, Record};

use crate::branch::{WANT_ARM, WANT_BY_VALUE, WANT_THUMB};
use crate::check::{Mutation, mutated};
use crate::condition::{Cond, cond_holds, unverified};
use crate::execute::{Leave, Ran, Refusal, execute};
use crate::state::{Host, Interpreter};

/// The number of `ios32::StopReason::StepLimit`, which core/src/interpreter.cpp holds to the enum.
pub const SLICE_SPENT: u32 = 9;

/// A reason the C++ gave for stopping: an `ios32::StopReason`, which the loop hands back as it
/// was given and never reads.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct HostStop(u32);

impl HostStop {
    /// What a callback answered, if it is a stop: nought is `StopReason::Running`.
    #[inline(always)]
    const fn of(answer: u32) -> Option<HostStop> {
        if answer != 0 { Some(HostStop(answer)) } else { None }
    }

    /// The `ios32::StopReason` as its number.
    #[inline(always)]
    pub const fn reason(self) -> u32 {
        self.0
    }

    /// Whether what stopped is the slice alone: [`Stop::StepLimit`] as the C++ says it, of an
    /// arrival of its own that took the last of the slice -- an import's stub, say, before the
    /// trap it leads to.
    #[inline(always)]
    pub const fn slice_spent(self) -> bool {
        self.0 == SLICE_SPENT
    }
}

/// Why a run ended.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Stop {
    /// The slice is spent: `max_steps` instructions have run.
    StepLimit,
    /// The pc came to the address a call into the guest returns to.
    Returned,
    /// A guest access of the loop's own faulted. The registers are as the fault left them,
    /// `stop_pc` is the instruction, and the fault is to be landed as the C++ lands one.
    Fault,
    /// A load from the null page where the guest asked for the fault a device takes: landed as
    /// [`Stop::Fault`] is, at the address in `fault_addr`.
    NullPage,
    /// The record at `stop_pc` is one the interpreter stops at: `stop` is the reason and
    /// `stop_record` the record.
    Refused(Refusal),
    /// The C++ stopped it, at an arrival or in a record that is its to run.
    Host(HostStop),
}

/// Why a single step did not run its record.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Unstepped {
    /// A guest access faulted, with the registers as the fault left them.
    Fault,
    /// The null-page fault a guest asked for, at the address in `fault_addr`; nothing changed
    /// but r15.
    NullPage,
    /// The host's record: nothing is changed but r15, and the host is to run it.
    Host,
    /// A record the interpreter stops at, with `stop` the reason; nothing changed but r15.
    Refused(Refusal),
    /// A record no lowering makes, which a run stops at as at an unsupported one; nothing
    /// changed but r15.
    Unmade,
}

impl Refusal {
    /// The `ios32::StopReason` as its number: `IOS32_RUN_UNSUPPORTED`, `IOS32_RUN_SIMD_NOT_LOWERED`.
    #[inline(always)]
    pub const fn reason(self) -> u32 {
        match self {
            Refusal::Unsupported => 3,
            Refusal::SimdNotLowered => 4,
        }
    }
}

/// Where the loop stops at a record of its own: `stop_pc` is the record's address and, for a record
/// it refuses, `stop` the reason and `stop_record` the record. Out of the loop's way, since none of
/// it is on the path a run takes.
#[cold]
#[inline(never)]
fn stopped(cx: &mut Interpreter, pc: u32, stop: Stop, refused: Option<*const Record>) -> Stop {
    cx.stop_pc = pc;
    if let (Stop::Refused(why), Some(rec)) = (stop, refused) {
        cx.stop = why.reason();
        cx.stop_record = rec;
    }
    stop
}

/// A record whose opcode's number names no opcode: nothing where its condition fails, as for
/// any record, and otherwise the stop an unsupported one is.
#[inline(always)]
fn unnamed<const CHECK: bool>(cx: &Interpreter, rec: &Record) -> Ran {
    let cond = Cond::of(rec.cond);
    if !cond.always() && !cond_holds::<CHECK>(cx, cond) { Ok(()) } else { Err(Leave::Refused(Refusal::Unsupported)) }
}

// `Interpreter::run_flags`: `IOS32_INTERPRETER_*`.
const RUN_FUSE: u8 = 1 << 0;
const RUN_GATE: u8 = 1 << 1;
const RUN_PLAIN_ARRIVAL: u8 = 1 << 2;

const RETURN_SENTINEL: u32 = 0xFFFF_0000;
pub(crate) const TRAP_BASE: u32 = 0xF000_0000;
pub(crate) const TRAP_SPAN: u32 = 1 << 20;

/// How far the straight line from record `idx` may be walked with nothing asked: the number of a
/// record such that each record from `idx` up to it, it excluded, falls into the next by the
/// image's table and the next can run within the `left` instructions the slice has room for.
/// The bits are read eight bytes at a time, so the answer is at most 56 records on; it is `idx`
/// itself where the table ends within those eight bytes, and the loop then asks a record at a
/// time, as it always did.
///
/// # Safety
///
/// `idx` is the number of a record of the image whose table `cx.linear` is: a bit a record of
/// `cx.code_count`, in `(cx.code_count + 7) / 8` bytes. `left` is not nought.
#[inline(always)]
unsafe fn line_ahead(cx: &Interpreter, idx: u32, left: u64) -> u32 {
    let byte = idx >> 3;
    if u64::from(byte) + 8 > (u64::from(cx.code_count) + 7) >> 3 {
        return idx;
    }
    // SAFETY: the eight bytes from `byte` are the table's, as just asked.
    let word = u64::from_le_bytes(unsafe { cx.linear.add(byte as usize).cast::<[u8; 8]>().read_unaligned() });
    // At least 57 of the bits read are this record's and the ones after it.
    let ones = (word >> (idx & 7)).trailing_ones().min(56);
    let room = left.wrapping_sub(1).min(56) as u32;
    idx.wrapping_add(ones.min(room))
}

/// Whether record `idx` of the image `linear` belongs to is followed by the next instruction.
///
/// # Safety
///
/// `idx` is the number of a record of that image.
#[inline(always)]
unsafe fn linear_bit(linear: *const u8, idx: u32) -> bool {
    // SAFETY: the table has a bit a record, so byte idx / 8 of it exists.
    unsafe { (linear.add((idx >> 3) as usize).read() >> (idx & 7)) & 1 != 0 }
}

/// What r15 reads as inside the instruction at `pc`: its own address, even, plus eight in ARM and
/// four in Thumb.
#[inline(always)]
fn pc_operand<const CHECK: bool>(cx: &Interpreter, pc: u32, thumb: bool) -> u32 {
    let ahead = if thumb && !mutated::<CHECK>(cx, Mutation::ThumbPc) { 4 } else { 8 };
    (pc & !1).wrapping_add(ahead)
}

/// Whether `pc` is the address of a function the host has a stand-in for, with bit 0 set or not:
/// one of `cx.standins`, however many there are.
///
/// What an arrival anywhere else pays is the first line: one load and one compare, which say
/// whether the pc is between the table's first address and its last. No pc is, of a table with
/// nothing in it, and of a table of one only that one. The table is read only for a pc inside
/// that span, and is short: an image has a stand-in for a function or two of the libraries it
/// carries.
///
/// # Safety
///
/// `cx.standins` has `cx.standin_count` entries, in the order of their addresses, and
/// `cx.standin_range` is the first of those addresses in its low word and, in its high word, two
/// more than the last is past the first; or all three are nought.
#[inline(always)]
unsafe fn at_standin(cx: &Interpreter, pc: u32) -> bool {
    let range = cx.standin_range;
    if u64::from(pc.wrapping_sub(low_word(range))) >= range >> 32 {
        return false;
    }
    let even = pc & !1;
    let mut k = 0;
    while k < cx.standin_count {
        // SAFETY: k < standin_count.
        let addr = unsafe { (*cx.standins.add(k as usize)).addr };
        if addr >= even {
            return addr == even;
        }
        k = k.wrapping_add(1);
    }
    false
}

/// The host's arrival as the C++ names it in its table (`Ios32InterpreterHost::arrive`): an import
/// this side answers taken here, and everything else the C++'s own (`Interpreter::rustArrive`,
/// which the state names as `arrive_host`).
///
/// An import's stub or its trap, where the import is one this side answers (the `imports` module):
/// the stub's pointer read, the import answered and its return made, and the next arrival -- the
/// return address, a record of the image -- landed as the loop lands one ([`plain_arrival`]), all
/// with no call into the C++. For a trap this side does not answer, or one it declines, the stub
/// alone is taken here and the trap is the C++'s; and what follows an import, where it is no record
/// the loop lands on by itself, is the C++'s too. The C++ loop's arrival takes the same turns in the
/// same order (`Interpreter::arriveAtImport`), and takes every other.
///
/// Here, at the door the loop already calls for every arrival it does not land on, and not as a
/// question in the loop's own words: the loop is inlined in the JIT's, and a second call in its
/// arrival -- cold, and never made on the way through it -- was nine host instructions more on
/// every block a JIT arrives at (`what_the_loop_costs_between_blocks_is_held`). As a door, it
/// costs an arrival the C++ answers one call of this, and the loop's words are what they were.
///
/// # Safety
///
/// As [`Host::arrive`](crate::Host): `cx` is the interpreter whose run is calling, with its tables,
/// its window and the bridge's table as the loop and the `imports` module need them, and the
/// pointers are the caller's to write.
pub unsafe extern "C" fn arrive_answering_imports(
    cxp: *mut Interpreter,
    left: u64,
    charged: *mut u64,
    rec: *mut *const Record,
    index: *mut u32,
) -> u32 {
    // The state as a reference for as long as this side answers, and no longer: the C++ is handed
    // the pointer, and has it to itself.
    let (host, taken) = {
        // SAFETY: the caller's state; nothing else holds a reference to it during the call.
        let cx = unsafe { &mut *cxp };
        let Some(host) = cx.arrive_host else { return HOST_GONE };
        let pc = cx.cpu.r[15];
        let mut taken = 0;
        if cx.run_flags & RUN_PLAIN_ARRIVAL != 0
            && (pc.wrapping_sub(cx.stub_lo) < cx.stub_span || pc.wrapping_sub(TRAP_BASE) < TRAP_SPAN)
            // SAFETY: by the contract above.
            && let Some(steps) = unsafe { crate::imports::in_loop(cx, pc, left) }
        {
            let pc = cx.cpu.r[15];
            // SAFETY: the tables are the cached image's, by the contract above.
            if let Some((at, idx)) = unsafe { plain_arrival(cx, pc) } {
                // SAFETY: the caller's to write.
                unsafe { (charged.write(steps), rec.write(at.cast()), index.write(idx)) };
                return 0;
            }
            taken = steps;
        }
        (host, taken)
    };
    // SAFETY: the C++'s arrival, with what is left of the slice; it writes `charged`.
    let answer = unsafe { host(cxp, left.wrapping_sub(taken), charged, rec, index) };
    if taken != 0 {
        // SAFETY: the caller's, written by the host.
        unsafe { charged.write(charged.read().wrapping_add(taken)) };
    }
    answer
}

/// What [`arrive_answering_imports`] answers where the state names no arrival of the host's to go
/// on to: `StopReason::NoCode`'s number, which no arrival the host makes answers for a pc it lands.
const HOST_GONE: u32 = 5;

/// The low word of the two a `u64` holds.
#[inline(always)]
const fn low_word(two: u64) -> u32 {
    two as u32
}

/// The record at `pc`, if the pc simply landed on one: a verified record of the cached image, in
/// the instruction set the arriving branch named, at an address that is no stub, trap or sentinel
/// and not one the host has a stand-in at.
/// Anything else is `None`, with nothing changed, and is the host's to answer.
///
/// # Safety
///
/// `cx.pcmap` has `cx.pcmap_count` entries and `cx.code` has `cx.code_count` records; and
/// [`at_standin`]'s, of the table of stand-ins.
#[inline(always)]
unsafe fn plain_arrival(cx: &mut Interpreter, pc: u32) -> Option<(*const Record, u32)> {
    if pc.wrapping_sub(cx.stub_lo) < cx.stub_span
        || pc.wrapping_sub(TRAP_BASE) < TRAP_SPAN
        || pc < cx.pcmap_base
        // SAFETY: the table is the interpreter's, by the contract above.
        || unsafe { at_standin(cx, pc) }
    {
        return None;
    }
    let slot = pc.wrapping_sub(cx.pcmap_base) / 2;
    if slot >= cx.pcmap_count {
        return None;
    }
    // SAFETY: slot < pcmap_count.
    let idx = unsafe { cx.pcmap.add(slot as usize).read() };
    if idx == NO_RECORD || idx >= cx.code_count {
        return None;
    }
    // SAFETY: idx < code_count.
    let at = unsafe { cx.code.add(idx as usize) };
    // SAFETY: `at` is a record of the image; a record has no alignment.
    let (cond, flags) = unsafe { ((*at).cond, (*at).flags) };
    if unverified(cond) {
        return None;
    }
    // A pc with bit 0 set names Thumb by itself.
    let want = if cx.want_mode != 0 {
        cx.want_mode
    } else if pc & 1 != 0 {
        WANT_THUMB | WANT_BY_VALUE
    } else {
        0
    };
    if want != 0 && flags.thumb() != ((want & 3) == WANT_THUMB) {
        return None;
    }
    cx.want_mode = 0;
    Some((at, idx))
}

/// Whether `want_mode` is nought or names the instruction set a record is in: what has to hold
/// of it wherever the loop steps to the next record without a fetch.
#[inline(always)]
const fn names_no_other_set(want_mode: u8, thumb: bool) -> bool {
    want_mode == 0 || ((want_mode & 3) == WANT_THUMB) == thumb
}

/// A record the pc stands on: which record of the cached image, its number there, and its address.
/// A straight line is walked from one of these, and an arrival answers one.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Place {
    pub at: *const Record,
    pub index: u32,
    pub pc: u32,
}

impl Place {
    const NOWHERE: Place = Place { at: ptr::null(), index: 0, pc: 0 };

    /// The records of the straight line from here: this one, and after each the record after it
    /// for as long as the image's table says that is the next instruction. What the loop would
    /// fall through, read without running any of it.
    ///
    /// # Safety
    ///
    /// The place is a record of `cx`'s cached image, and the image's records and its table stay
    /// where they are for as long as the line is read.
    pub unsafe fn line(self, cx: &Interpreter) -> Line {
        Line { at: self.at, index: self.index, linear: cx.linear }
    }

    /// The place `records` further along the line, at `pc`.
    ///
    /// # Safety
    ///
    /// The line from here is at least that long: each of the records passed over has its bit in
    /// the image's table.
    #[inline(always)]
    pub unsafe fn along(self, records: u32, pc: u32) -> Place {
        // SAFETY: by the contract above the record that far on exists.
        Place { at: unsafe { self.at.add(records as usize) }, index: self.index.wrapping_add(records), pc }
    }
}

impl Place {
    /// Whether a branch to this record's own address from a record of its instruction set is
    /// an arrival the loop takes itself and answers with this record: the address is no
    /// stub's, trap's or stand-in's, the cached image's map has this record there, and
    /// somebody has verified it. What an engine asks before it lets a line that branches to
    /// its own first record go round without the arrival: an image's map and a record once
    /// verified do not change, and an interpreter's table of stand-ins is whole before its
    /// first run.
    ///
    /// It is [`plain_arrival`]'s question, of a state it does not change and with the set
    /// the branch names known: asked apart, so that the loop's own arrival is the words it
    /// was, and held to it by a test (`an_arrival_a_place_says_is_its_own_is_one_the_loop_takes`).
    ///
    /// # Safety
    ///
    /// The place is a record of `cx`'s cached image; and [`plain_arrival`]'s.
    pub unsafe fn is_its_own_arrival(self, cx: &Interpreter) -> bool {
        let pc = self.pc;
        if pc.wrapping_sub(cx.stub_lo) < cx.stub_span
            || pc.wrapping_sub(TRAP_BASE) < TRAP_SPAN
            || pc < cx.pcmap_base
            // SAFETY: the table is the interpreter's, by the contract above.
            || unsafe { at_standin(cx, pc) }
        {
            return false;
        }
        let slot = pc.wrapping_sub(cx.pcmap_base) / 2;
        if slot >= cx.pcmap_count {
            return false;
        }
        // SAFETY: slot < pcmap_count.
        let idx = unsafe { cx.pcmap.add(slot as usize).read() };
        if idx != self.index || idx >= cx.code_count {
            return false;
        }
        // SAFETY: idx < code_count.
        let at = unsafe { cx.code.add(idx as usize) };
        // SAFETY: `at` is a record of the image; a record has no alignment.
        let cond = unsafe { (*at).cond };
        // The branch is a record of the block's own set, which is this record's: the set it
        // names is the set the record is in. An address with bit 0 set would name Thumb by
        // itself, and a branch by an address has none.
        core::ptr::eq(at, self.at) && !unverified(cond) && pc & 1 == 0
    }
}

/// The records of a straight line: see [`Place::line`].
#[derive(Clone)]
pub struct Line {
    /// The next record, or null past the line's end.
    at: *const Record,
    index: u32,
    linear: *const u8,
}

impl Iterator for Line {
    type Item = Record;

    fn next(&mut self) -> Option<Record> {
        if self.at.is_null() {
            return None;
        }
        // SAFETY: by `Place::line`'s contract `at` is record `index` of an image whose table
        // `linear` is, and a set bit says the record after it exists. A record has no alignment.
        unsafe {
            let rec = self.at.read_unaligned();
            self.at = if linear_bit(self.linear, self.index) { self.at.add(1) } else { ptr::null() };
            self.index = self.index.wrapping_add(1);
            Some(rec)
        }
    }
}

/// Runs until something stops it, or `max_steps` instructions have run.
///
/// Answers why it stopped. For [`Stop::Fault`], a guest access of its own that faulted, the
/// registers are as the fault left them, `stop_pc` is the instruction, and the C++ that called
/// lands it as it lands a fault of its own.
///
/// # Safety
///
/// `cxp` is the `Ios32Interpreter` at the head of a live `ios32::Interpreter`, the calling thread's alone
/// for the call, with `base` the base of its guest window, the cached image's tables as that
/// interpreter's `recordAt` left them, and `host` its callbacks. The process's fault handler is the
/// one that knows [`crate::ext_has`].
#[inline(always)]
pub unsafe fn run_loop<const CHECK: bool>(cxp: *mut Interpreter, max_steps: u64) -> Stop {
    let mut never = Short::NOT;
    // SAFETY: the contract above is the loop's own.
    unsafe { walk::<CHECK, WHOLE>(cxp, max_steps, Place::NOWHERE, &mut never) }
}

/// One arrival and no record: where the pc has landed, with everything an arrival can do done
/// -- an import's stub taken, a trap answered, a stand-in run, code lowered where the guest
/// arrived -- and what that charged the slice, which is less than `left`; or the stop it came
/// to. What [`run_loop`] does wherever the pc did not simply move on, and the same code.
///
/// An arrival runs no instruction, by either side: the count of instructions is as it was.
///
/// # Safety
///
/// As [`run_loop`]; and `left` is not nought.
#[inline(always)]
pub unsafe fn arrive<const CHECK: bool>(cxp: *mut Interpreter, left: u64) -> Result<(Place, u64), Stop> {
    let mut short = Short::NOT;
    // SAFETY: the contract above is the loop's own.
    let stop = unsafe { walk::<CHECK, ARRIVAL>(cxp, left, Place::NOWHERE, &mut short) };
    match short {
        Short { on: Some(place), steps } => Ok((place, steps)),
        Short { on: None, .. } => Err(stop),
    }
}

/// The straight line from `from`, a record fallen into, for `limit` instructions or until the pc
/// leaves the line: what [`run_loop`] does between two arrivals, and the same code. A compare
/// answered with the branch after it is two instructions and one step of the walk, as it is of a
/// run, so the count answered may be one past `limit`.
///
/// # Safety
///
/// As [`run_loop`]; and `from` is a record of the cached image that the instruction before it
/// falls into, or that an arrival answered, with nothing run since.
#[inline(always)]
pub unsafe fn walk_line<const CHECK: bool>(cxp: *mut Interpreter, from: Place, limit: u64) -> Walked {
    let mut short = Short { on: None, steps: NOT_SHORT };
    // SAFETY: the contract above is the loop's own.
    let stop = unsafe { walk::<CHECK, LINE>(cxp, limit, from, &mut short) };
    match short {
        Short { steps: NOT_SHORT, .. } => Walked::Stopped(stop),
        Short { on: Some(place), steps } => Walked::On(place, steps),
        Short { on: None, steps } => Walked::Left(steps),
    }
}

/// How a walk of the line ended, with the instructions it charged the slice.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Walked {
    /// On a record that has not run: the budget is spent and the pc is still on the line.
    On(Place, u64),
    /// The pc went somewhere the line does not: what runs next is an arrival's to say.
    Left(u64),
    /// As a run stops.
    Stopped(Stop),
}

/// What an entry that is less than a run answers where it ends short of a stop: the record the
/// pc is on, if it is on one, and the instructions charged. A run is handed one and writes
/// nothing to it, so that its own code is what it was before there were parts.
struct Short {
    on: Option<Place>,
    steps: u64,
}

/// No count of instructions: the mark of a walk of the line that stopped as a run stops.
const NOT_SHORT: u64 = u64::MAX;

impl Short {
    const NOT: Short = Short { on: None, steps: NOT_SHORT };
}

// Which part of the loop an entry is. A number and not an enum, because a const parameter of
// stable Rust is one; every use is a comparison with one of these three.
const WHOLE: u8 = 0;
const ARRIVAL: u8 = 1;
const LINE: u8 = 2;

/// The loop, and the two parts of it that are entries of their own: see [`run_loop`], [`arrive`]
/// and [`walk_line`]. `PART` is settled where each is compiled, so a run carries no test for
/// it. A part that ends short of a stop says so in `short`, and what it returns is not read.
///
/// # Safety
///
/// As the entry it is compiled for.
#[inline(always)]
unsafe fn walk<const CHECK: bool, const PART: u8>(
    cxp: *mut Interpreter,
    max_steps: u64,
    from: Place,
    short: &mut Short,
) -> Stop {
    // SAFETY: the caller's state; nothing else holds a reference to it now.
    let (host, flags): (*const Host, u8) = unsafe { ((*cxp).host, (*cxp).run_flags) };
    let fuse_on = flags & RUN_FUSE != 0;
    let gate = flags & RUN_GATE != 0;
    let plain = flags & RUN_PLAIN_ARRIVAL != 0;

    // The record the previous instruction fell into, or null when the pc moved anywhere else; its
    // number; and its address, so the straight line never reads r15 back.
    let mut inp: *const Record = if PART == LINE { from.at } else { ptr::null() };
    let mut in_idx: u32 = if PART == LINE { from.index } else { 0 };
    let mut pc: u32 = if PART == LINE { from.pc } else { 0 };
    // The instructions charged to the slice, as they stand wherever the loop is not on a stretch
    // of the line (below).
    let mut i: u64 = 0;
    'line: while i < max_steps {
        // SAFETY: no call out is under way, so the state is this loop's alone until the next one.
        let cx = unsafe { &mut *cxp };
        if inp.is_null() {
            if PART == LINE {
                *short = Short { on: None, steps: i };
                return Stop::StepLimit;
            }
            pc = cx.cpu.r[15];
            // So that a fault knows which instruction was running.
            cx.stop_pc = pc;
            let mut landed = None;
            if plain {
                if pc == RETURN_SENTINEL && pc.wrapping_sub(cx.stub_lo) >= cx.stub_span {
                    cx.want_mode = 0;
                    return Stop::Returned;
                }
                // SAFETY: the tables are the cached image's, by the caller's contract.
                landed = unsafe { plain_arrival(cx, pc) };
            }
            match landed {
                Some((at, idx)) => {
                    inp = at;
                    in_idx = idx;
                }
                None => {
                    // A stand-in this side answers, at the function's entry: answered here, and the
                    // function's return made, with no call out. The C++ loop's arrival does the
                    // same things in the same order -- the set the branch named forgotten, neither
                    // classification true, the answer charged as a compiled body is -- for a
                    // stand-in that is its own or one that declined here, and in a slice with a
                    // probe or a gate, which asks every arrival of it.
                    if plain && !CHECK {
                        // SAFETY: the table and the window are the interpreter's, by the caller's
                        // contract.
                        match unsafe { crate::standin::in_loop(cx, pc) } {
                            Some(Ok(())) => {
                                // The stand-in left the pc where the function returns to: lr is
                                // the function's to leave, and one leaves a pointer in it.
                                cx.cpu.r[15] &= !1;
                                cx.want_mode = 0;
                                cx.last_was_call = 0;
                                cx.took_backward = 0;
                                i = i.wrapping_add(crate::standin::charge()).wrapping_add(1);
                                continue;
                            }
                            Some(Err(_)) => return stopped(cx, pc, Stop::Fault, None),
                            None => {}
                        }
                    }
                    let mut charged = 0u64;
                    let mut at: *const Record = ptr::null();
                    let mut idx = 0u32;
                    // SAFETY: `host` is the interpreter's callbacks, by the caller's contract; the
                    // reference `cx` is not used again, so the C++ has the state to itself.
                    let answer =
                        unsafe { ((*host).arrive)(cxp, max_steps.wrapping_sub(i), &mut charged, &mut at, &mut idx) };
                    if let Some(stop) = HostStop::of(answer) {
                        return Stop::Host(stop);
                    }
                    i = i.wrapping_add(charged);
                    inp = at;
                    in_idx = idx;
                    // SAFETY: the callback has returned.
                    pc = unsafe { (*cxp).cpu.r[15] };
                }
            }
            if PART == ARRIVAL {
                *short = Short { on: Some(Place { at: inp, index: in_idx, pc }), steps: i };
                return Stop::StepLimit;
            }
        } else {
            cx.stop_pc = pc;
        }
        // A stretch of the line begins at record `in_idx`, with `i` and `steps` as they stand. On
        // it the two counts are not kept a record at a time: each is its base plus the number of
        // the record the pc is on, and is settled -- written where it is kept -- where the stretch
        // ends and before anything is called that could read it. A stretch ends where the pc
        // leaves the line, at the first record the image's table does not say falls into the
        // next (asked of the table a record at a time from there, as before), and at the record
        // past which the slice would be spent. Records below `fast_below` fall into the next
        // with neither question asked, nothing counted and r15 not written (by measurement, a
        // fifth to a third faster on the functions measured: see `docs/architecture.md`, "The
        // straight line, counted at its ends").
        //
        // A walk of the line for an engine (`walk_line`) has no such records: it is a record at
        // a time, as the loop was, so that the JIT's loop, which has it in its words, costs what
        // it did (`what_the_loop_costs_between_blocks_is_held` in `ios32-jit`).
        let start = in_idx;
        // SAFETY: no call out is under way, and `in_idx` is a record of the cached image, whose
        // table `cx.linear` is; `left` is not nought, since `i` is below `max_steps`.
        let (i_base, mut steps_base, fast_below) = unsafe {
            let cx = &*cxp;
            let left = max_steps.wrapping_sub(i);
            let ahead = if PART == LINE { in_idx } else { line_ahead(cx, in_idx, left) };
            (i.wrapping_sub(u64::from(in_idx)), cx.steps.wrapping_sub(u64::from(in_idx)), ahead)
        };
        loop {
            // A record only the linear sweep vouched for, fallen into: the C++ names it and clears
            // the marker, or refuses it. An arrival has already been through this.
            // SAFETY: `inp` is a record of the image, set from a checked index or by the host, or
            // advanced only where the linear table says the next record exists.
            if unverified(unsafe { (*inp).cond }) {
                // The state as the loop left it a record at a time: the count, and r15 at the
                // address the instruction before fell to.
                // SAFETY: no call out is under way.
                unsafe {
                    (*cxp).steps = steps_base.wrapping_add(u64::from(in_idx));
                    if in_idx != start {
                        (*cxp).cpu.r[15] = pc;
                    }
                }
                // SAFETY: as the arrival: the callbacks are the interpreter's, and no reference to
                // the state is live across the call.
                if let Some(stop) = HostStop::of(unsafe { ((*host).unverified)(cxp, inp, pc) }) {
                    return Stop::Host(stop);
                }
                // SAFETY: the callback has returned.
                steps_base = unsafe { (*cxp).steps }.wrapping_sub(u64::from(in_idx));
            }
            // SAFETY: no call out is under way.
            let cx = unsafe { &mut *cxp };
            // The record is read where it lies, a field at a time, and not copied out first: a
            // copy is sixteen bytes stored on the stack and read back a byte at a time, each read
            // waiting on that store, on the way to the dispatch of every instruction (by
            // measurement: see `docs/architecture.md`).
            // SAFETY: `inp` is a record, as above, and a record has no alignment. What writes one
            // is the clearing of the sweep's mark, which for this record was done above; nothing
            // this side calls writes one while the reference is used, and it is not used after
            // `host_op`.
            let rec: &Record = unsafe { &*inp };
            let thumb = rec.flags.thumb();
            cx.cpu.r[15] = pc_operand::<CHECK>(cx, pc, thumb);
            let size = u32::from(rec.size);
            let mut next_pc = pc.wrapping_add(size);
            // The one place this record's opcode is read: a number that names none is a stop.
            let opcode = rec.opcode();
            let unconditional = Cond::of(rec.cond).always();
            // SAFETY: the state is the caller's, with the window's base and the process's switches.
            let ran = match opcode {
                // SAFETY: the state is the caller's, with the window's base and the process's
                // switches.
                Some(o) => unsafe { execute::<CHECK>(cx, rec, o, pc, &mut next_pc) },
                None => unnamed::<CHECK>(cx, rec),
            };
            match ran {
                Ok(()) => {}
                Err(leave) => {
                    // The count with this record under way, as whatever is called or returned to
                    // reads it.
                    cx.steps = steps_base.wrapping_add(u64::from(in_idx)).wrapping_add(1);
                    match leave {
                        Leave::Fault => return stopped(cx, pc, Stop::Fault, None),
                        Leave::NullPage => return stopped(cx, pc, Stop::NullPage, None),
                        Leave::Refused(why) => return stopped(cx, pc, Stop::Refused(why), Some(inp)),
                        Leave::Unmade => return stopped(cx, pc, Stop::Refused(Refusal::Unsupported), Some(inp)),
                        Leave::Host => {
                            // SAFETY: as the arrival; `cx` is not used again before it is made anew.
                            if unsafe { ((*host).host_op)(cxp, inp, pc, &mut next_pc) } == 0 {
                                // SAFETY: the callback has returned.
                                return Stop::Host(HostStop(unsafe { (*cxp).stop }));
                            }
                            // SAFETY: the callback has returned.
                            steps_base = unsafe { (*cxp).steps }.wrapping_sub(u64::from(in_idx)).wrapping_sub(1);
                        }
                    }
                }
            }
            // SAFETY: no call out is under way.
            let cx = unsafe { &mut *cxp };
            // A compare whose flags the very next instruction is a conditional branch on. Asked
            // here, after the compare has run, and not before the dispatch: the compiler knows the
            // opcode at the end of each arm, so no other instruction asks at all (by measurement,
            // with the record's reading: see `docs/architecture.md`). What it reads is the
            // image's, which running a compare does not change.
            let fuse_branch = fuse_on
                && matches!(opcode, Some(Op::Cmp))
                && unconditional
                // SAFETY: in_idx is this record's number, and a set bit says record in_idx + 1
                // exists.
                && unsafe {
                    linear_bit(cx.linear, in_idx) && {
                        let b = inp.add(1);
                        let next = b.read_unaligned().opcode();
                        matches!(next, Some(Op::B)) && !Cond::of((*b).cond).always()
                    }
                };
            if fuse_branch {
                // SAFETY: fuse_branch says record in_idx + 1 exists.
                let b: Record = unsafe { inp.add(1).read_unaligned() };
                let bpc = pc.wrapping_add(size);
                let fall = bpc.wrapping_add(u32::from(b.size));
                cx.fused_pairs = cx.fused_pairs.wrapping_add(1);
                next_pc =
                    if cond_holds::<CHECK>(cx, Cond::of(b.cond)) { b.imm.wrapping_add(cx.slide) & !1 } else { fall };
                if gate {
                    cx.last_was_call = 0;
                    cx.took_backward = u8::from((next_pc & !1) < bpc && next_pc != fall);
                }
                // Two instructions, so two against the slice, and the stretch goes on past both
                // where the branch's own record falls into the next and the slice has room.
                if PART != LINE
                    && next_pc == fall
                    && in_idx.wrapping_add(1) < fast_below
                    && !mutated::<CHECK>(cx, Mutation::FusedFall)
                {
                    // SAFETY: below `fast_below` the table says so of both records.
                    inp = unsafe { inp.add(2) };
                    in_idx = in_idx.wrapping_add(2);
                    pc = next_pc;
                    cx.stop_pc = pc;
                    continue;
                }
                // The stretch ends here, with both instructions counted.
                i = i_base.wrapping_add(u64::from(in_idx)).wrapping_add(2);
                cx.steps = steps_base.wrapping_add(u64::from(in_idx)).wrapping_add(2);
                // SAFETY: record in_idx + 1 exists, so its bit does; and a set bit says in_idx + 2
                // does.
                if next_pc == fall && unsafe { linear_bit(cx.linear, in_idx.wrapping_add(1)) } {
                    let skip = if mutated::<CHECK>(cx, Mutation::FusedFall) { 3 } else { 2 };
                    // SAFETY: the bit says the record two on exists (the sabotage goes one further,
                    // and is only ever asked for by a harness that compares the result).
                    inp = unsafe { inp.add(skip) };
                    in_idx = in_idx.wrapping_add(skip as u32);
                } else {
                    cx.want_mode = if b.flags.thumb() { WANT_THUMB } else { WANT_ARM };
                    inp = ptr::null();
                }
                pc = next_pc;
                cx.cpu.r[15] = next_pc;
                continue 'line;
            }
            let fall = pc.wrapping_add(size);
            // For the compiled-entry gate, and skipped when it is shut: whether this instruction
            // was a call that was taken, or a branch taken backward.
            if gate {
                let call = matches!(opcode, Some(Op::Bl | Op::BlxImm | Op::BlxReg)) && next_pc != fall;
                cx.last_was_call = u8::from(call);
                cx.took_backward = u8::from(!call && (next_pc & !1) < pc && next_pc != fall);
            }
            // The next fetch, when the pc simply moved on and the stretch goes on: the record
            // after this one, with nothing counted and r15 left for the next record to write.
            if PART != LINE && next_pc == fall && in_idx < fast_below {
                if CHECK {
                    debug_assert!(
                        names_no_other_set(cx.want_mode, thumb),
                        "the straight line was walked into another set"
                    );
                }
                // SAFETY: below `fast_below` the table says the next record exists.
                inp = unsafe { inp.add(1) };
                in_idx = in_idx.wrapping_add(1);
                pc = next_pc;
                cx.stop_pc = pc;
                continue;
            }
            // The stretch ends here, with this instruction counted.
            i = i_base.wrapping_add(u64::from(in_idx)).wrapping_add(1);
            cx.steps = steps_base.wrapping_add(u64::from(in_idx)).wrapping_add(1);
            // The next fetch, when the pc simply moved on: the record after this one.
            // SAFETY: in_idx is this record's number; a set bit says the next record exists.
            if next_pc == fall && unsafe { linear_bit(cx.linear, in_idx) } {
                // The line is walked inside one instruction set and no further: a record that may
                // name the other one has no bit (`Record::interworks`), so whatever set a branch
                // has named by here is the one this record is in. A Thumb load of the pc walked on
                // with ARM named, until its bit was taken away.
                if CHECK {
                    debug_assert!(
                        names_no_other_set(cx.want_mode, thumb),
                        "the straight line was walked into another set"
                    );
                }
                // SAFETY: the bit says so.
                inp = unsafe { inp.add(1) };
                in_idx = in_idx.wrapping_add(1);
            } else {
                // Off the straight line: the next fetch is an arrival, and may need to know which
                // instruction set the processor is now in.
                if cx.want_mode == 0 {
                    cx.want_mode = if thumb { WANT_THUMB } else { WANT_ARM };
                }
                inp = ptr::null();
            }
            pc = next_pc;
            cx.cpu.r[15] = next_pc;
            continue 'line;
        }
    }
    if PART == LINE {
        // The budget is spent with the pc still on the line, or it left with the last instruction.
        let on = if inp.is_null() { None } else { Some(Place { at: inp, index: in_idx, pc }) };
        *short = Short { on, steps: i };
        return Stop::StepLimit;
    }
    // SAFETY: no call out is under way.
    let cx = unsafe { &mut *cxp };
    cx.stop_pc = cx.cpu.r[15];
    Stop::StepLimit
}

/// One record run against the state as it stands at `pc`, as `Interpreter::stepRecord` runs one:
/// r15 reads as that instruction's, and the answer is where control goes after it -- or that an
/// access of it faulted, that it is the host's, or that it is a record to stop at.
///
/// # Safety
///
/// As [`run_loop`], without the tables or the callbacks: `cx.base` is the window's base.
#[inline(always)]
pub unsafe fn step<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, pc: u32) -> Result<u32, Unstepped> {
    cx.cpu.r[15] = pc_operand::<CHECK>(cx, pc, rec.flags.thumb());
    let mut next_pc = pc.wrapping_add(u32::from(rec.size));
    let ran = match rec.opcode() {
        // SAFETY: the caller's contract, handed on.
        Some(o) => unsafe { execute::<CHECK>(cx, rec, o, pc, &mut next_pc) },
        None => unnamed::<CHECK>(cx, rec),
    };
    match ran {
        Ok(()) => Ok(next_pc),
        Err(Leave::Fault) => Err(Unstepped::Fault),
        Err(Leave::NullPage) => Err(Unstepped::NullPage),
        Err(Leave::Host) => Err(Unstepped::Host),
        Err(Leave::Refused(why)) => {
            cx.stop = why.reason();
            cx.stop_pc = pc;
            Err(Unstepped::Refused(why))
        }
        Err(Leave::Unmade) => {
            cx.stop = Refusal::Unsupported.reason();
            cx.stop_pc = pc;
            Err(Unstepped::Unmade)
        }
    }
}

#[cfg(test)]
mod tests {
    use core::mem::zeroed;

    use ios32_ir::Flags;

    use super::*;
    use crate::branch::Set;
    use crate::state::Standin;

    // What the loop calls back into, for a state with no interpreter behind it: an arrival it does
    // not take by itself is "no code here" (`ios32::StopReason::NoCode`), and nothing is the host's.
    const NO_CODE: u32 = 5;
    unsafe extern "C" fn arrive(_: *mut Interpreter, _: u64, _: *mut u64, _: *mut *const Record, _: *mut u32) -> u32 {
        NO_CODE
    }
    unsafe extern "C" fn host_op(_: *mut Interpreter, _: *const Record, _: u32, _: *mut u32) -> u32 {
        0
    }
    unsafe extern "C" fn unverified(_: *mut Interpreter, _: *const Record, _: u32) -> u32 {
        0
    }
    // The watch's report, kept: one thread's, since a test is one.
    thread_local! {
        static REPORTED: core::cell::RefCell<Vec<(u32, u32, u64)>> = const { core::cell::RefCell::new(Vec::new()) };
    }
    unsafe extern "C" fn stored(addr: u32, size: u32, value: u64) {
        REPORTED.with(|r| r.borrow_mut().push((addr, size, value)));
    }
    static HOST: Host = Host { arrive, host_op, unverified, stored };
    static NO_WATCH: u32 = 0;
    static NO_NULL_PAGE: u8 = 0;

    const BASE: u32 = 0x1000;

    fn record(op: Op, flags: Flags, rd: u8, rm: u8, imm: u32) -> Record {
        Record {
            op: op as u16,
            cond: 14,
            flags,
            rd,
            rn: 0xFF,
            rm,
            rs: 0xFF,
            imm,
            shift_type: 0xFF,
            shift_amt: 0,
            size: 4,
            extra: 0,
        }
    }

    /// A state over `code`, four bytes an instruction from [`BASE`], whose arrivals are plain and
    /// whose straight line is `linear`, a bit a record.
    fn state(code: &[Record], pcmap: &mut Vec<u32>, linear: &[u8]) -> Interpreter {
        pcmap.clear();
        for i in 0..code.len() as u32 {
            pcmap.extend([i, NO_RECORD]);
        }
        // SAFETY: every field of an `Interpreter` is an integer or a pointer, and nought is one of each.
        let mut cx: Interpreter = unsafe { zeroed() };
        cx.code = code.as_ptr();
        cx.code_count = code.len() as u32;
        cx.pcmap = pcmap.as_ptr();
        cx.pcmap_base = BASE;
        cx.pcmap_count = pcmap.len() as u32;
        cx.linear = linear.as_ptr();
        cx.run_flags = RUN_PLAIN_ARRIVAL;
        cx.host = &raw const HOST;
        cx.mwatch_hi = &raw const NO_WATCH;
        cx.mwatch_lo = &raw const NO_WATCH;
        cx.null_page_faults = &raw const NO_NULL_PAGE;
        cx.cpu.r[15] = BASE;
        cx
    }

    #[test]
    fn a_straight_line_is_walked_to_the_end_of_the_slice() {
        let code = [
            record(Op::Movw, Flags::default(), 0, 0xFF, 1),
            record(Op::Movw, Flags::default(), 1, 0xFF, 2),
            record(Op::Movw, Flags::default(), 2, 0xFF, 3),
            record(Op::Movw, Flags::default(), 3, 0xFF, 4),
        ];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b0111]);
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let stop = unsafe { run_loop::<true>(&raw mut cx, 3) };
        assert_eq!(stop, Stop::StepLimit);
        assert_eq!((cx.cpu.r[0], cx.cpu.r[1], cx.cpu.r[2], cx.cpu.r[3]), (1, 2, 3, 0));
        assert_eq!((cx.steps, cx.cpu.r[15], cx.stop_pc), (3, BASE + 12, BASE + 12));
    }

    #[test]
    fn a_branch_off_the_line_is_an_arrival_and_the_hosts_stop_is_handed_back() {
        let code =
            [record(Op::Movw, Flags::default(), 0, 0xFF, 7), record(Op::B, Flags::default(), 0xFF, 0xFF, 0x8000)];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b01]);
        // SAFETY: as above.
        let stop = unsafe { run_loop::<true>(&raw mut cx, 100) };
        assert_eq!(stop, Stop::Host(HostStop(NO_CODE)));
        assert_eq!(stop_reason(stop), NO_CODE);
        assert_eq!((cx.cpu.r[0], cx.cpu.r[15], cx.steps, cx.want_mode), (7, 0x8000, 2, WANT_ARM));
    }

    /// Tells `cx` of the stand-ins at `table`'s addresses, as `Interpreter::settleStandins` does:
    /// the table in the order of its addresses, and the span one compare asks.
    fn tell_standins(cx: &mut Interpreter, table: &[Standin]) {
        assert!(table.windows(2).all(|w| w[0].addr < w[1].addr), "in the order of their addresses");
        cx.standins = table.as_ptr();
        cx.standin_count = table.len() as u32;
        cx.standin_range = match (table.first(), table.last()) {
            (Some(first), Some(last)) => (u64::from(last.addr - first.addr + 2) << 32) | u64::from(first.addr),
            _ => 0,
        };
    }

    /// Whether an arrival at `pc` is the loop's own: it answers the record there. The other
    /// answer here is the host's, which has no code anywhere.
    fn lands(cx: &mut Interpreter, pc: u32) -> bool {
        cx.cpu.r[15] = pc;
        cx.want_mode = 0;
        // SAFETY: the tables are the test's own, the callbacks are above, and nothing is run.
        match unsafe { super::arrive::<true>(&raw mut *cx, 5) } {
            Ok((place, 0)) => {
                assert_eq!(place.pc, pc);
                true
            }
            Err(Stop::Host(HostStop(NO_CODE))) => false,
            other => panic!("an arrival at {pc:#x} answered {other:?}"),
        }
    }

    #[test]
    fn an_arrival_a_place_says_is_its_own_is_one_the_loop_takes() {
        // Six records: plain ones, one nobody has verified, one of Thumb, one a stand-in is
        // at, one inside the range of the stubs. Of each: whether a branch to it from a
        // record of its own set would be an arrival the loop takes itself and answers with
        // that record -- which is what the arrival itself answers, with that set named.
        let mut code = [record(Op::Movw, Flags::default(), 0, 0xFF, 1); 6];
        code[1].cond |= 0x80;
        code[2].flags = Flags::THUMB;
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0]);
        let table = [Standin { addr: BASE + 12, id: 1 }];
        tell_standins(&mut cx, &table);
        cx.stub_lo = BASE + 16;
        cx.stub_span = 4;
        let place = |index: u32| Place { at: &raw const code[index as usize], index, pc: BASE + 4 * index };
        for (index, wanted) in [(0, true), (1, false), (2, true), (3, false), (4, false), (5, true)] {
            // SAFETY: the tables are the test's own, and nothing is run.
            assert_eq!(unsafe { place(index).is_its_own_arrival(&cx) }, wanted, "record {index}");
            cx.cpu.r[15] = BASE + 4 * index;
            cx.want_mode = if code[index as usize].flags.thumb() { WANT_THUMB } else { WANT_ARM };
            // SAFETY: as above.
            let arrival = unsafe { super::arrive::<true>(&raw mut cx, 5) };
            assert_eq!(matches!(arrival, Ok((landed, 0)) if landed == place(index)), wanted, "record {index}");
        }
        // A record the map has another in the place of -- the same address lowered again, in
        // the other set -- is not one its own address arrives at; nor is one at an address
        // with bit 0 set, which names Thumb by itself.
        let elsewhere = Place { at: &raw const code[5], index: 5, pc: BASE };
        let odd = Place { pc: BASE + 1, ..place(0) };
        // SAFETY: as above.
        assert!(unsafe { !elsewhere.is_its_own_arrival(&cx) && !odd.is_its_own_arrival(&cx) });
        // And an address outside the map is nobody's.
        let outside = Place { pc: BASE - 4, ..place(0) };
        // SAFETY: as above.
        assert!(unsafe { !outside.is_its_own_arrival(&cx) });
    }

    #[test]
    fn an_arrival_at_a_stand_in_is_the_hosts_however_many_there_are() {
        // Eight Thumb records, four bytes each from BASE: an arrival names Thumb with bit 0.
        let code = [record(Op::Movw, Flags::THUMB, 0, 0xFF, 1); 8];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0]);
        let every: Vec<u32> = (0..8).map(|i| BASE + 4 * i).collect();
        let landing = |cx: &mut Interpreter| -> Vec<u32> {
            let even: Vec<u32> = every.iter().copied().filter(|&pc| lands(cx, pc)).collect();
            let odd: Vec<u32> = every.iter().copied().filter(|&pc| lands(cx, pc | 1)).collect();
            assert_eq!(even, odd, "bit 0 of an arrival names the set and no other address");
            even
        };
        // None: every record is landed on.
        assert_eq!(landing(&mut cx), every);
        let at = |addr: u32| Standin { addr, id: 1 };
        // One, as a session with one always had it.
        let one = [at(BASE + 8)];
        tell_standins(&mut cx, &one);
        assert_eq!(landing(&mut cx), [BASE, BASE + 4, BASE + 12, BASE + 16, BASE + 20, BASE + 24, BASE + 28]);
        // Two that are not neighbours: what lies between them is landed on, and so is what lies
        // before the first and after the last.
        let two = [at(BASE + 4), at(BASE + 20)];
        tell_standins(&mut cx, &two);
        assert_eq!(landing(&mut cx), [BASE, BASE + 8, BASE + 12, BASE + 16, BASE + 24, BASE + 28]);
        // Three, the first and the last of them the first and the last record there is.
        let three = [at(BASE), at(BASE + 12), at(BASE + 28)];
        tell_standins(&mut cx, &three);
        assert_eq!(landing(&mut cx), [BASE + 4, BASE + 8, BASE + 16, BASE + 20, BASE + 24]);
        // One far above the image and one far below: the span has every record in it and the
        // table none of them.
        let around = [at(0x100), at(0x4000_0000)];
        tell_standins(&mut cx, &around);
        assert_eq!(landing(&mut cx), every);
        // The last address there is, whose odd spelling is the last number there is.
        let top = [at(BASE + 8), at(0xFFFF_FFFE)];
        tell_standins(&mut cx, &top);
        assert_eq!(landing(&mut cx), [BASE, BASE + 4, BASE + 12, BASE + 16, BASE + 20, BASE + 24, BASE + 28]);
        // And none again.
        tell_standins(&mut cx, &[]);
        assert_eq!(landing(&mut cx), every);
    }

    #[test]
    fn the_span_of_the_stand_ins_is_what_the_table_is_read_within() {
        let table = [Standin { addr: 0x2000, id: 1 }, Standin { addr: 0x2010, id: 2 }, Standin { addr: 0x9000, id: 3 }];
        let code = [record(Op::Movw, Flags::default(), 0, 0xFF, 1)];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0]);
        tell_standins(&mut cx, &table);
        // SAFETY: the table is the one just told.
        let at = |pc: u32| unsafe { at_standin(&cx, pc) };
        for entry in table {
            assert!(at(entry.addr) && at(entry.addr | 1), "{:#x}", entry.addr);
            assert!(!at(entry.addr.wrapping_sub(2)) && !at(entry.addr.wrapping_sub(1)), "below {:#x}", entry.addr);
            assert!(!at(entry.addr + 2) && !at(entry.addr + 3), "above {:#x}", entry.addr);
        }
        assert!(!at(0) && !at(0x1FFF) && !at(0x5000) && !at(0x9002) && !at(0xFFFF_FFFF));
        // A table of nothing has no address, nought least of all.
        tell_standins(&mut cx, &[]);
        // SAFETY: as above.
        assert!(!unsafe { at_standin(&cx, 0) } && !unsafe { at_standin(&cx, 0x2000) });
    }

    #[test]
    fn a_stand_ins_address_fallen_into_is_run_and_one_arrived_at_is_the_hosts() {
        // Three moves and a branch back to the second: the second is where a stand-in is.
        let code = [
            record(Op::Movw, Flags::default(), 0, 0xFF, 1),
            record(Op::Movw, Flags::default(), 1, 0xFF, 2),
            record(Op::Movw, Flags::default(), 2, 0xFF, 3),
            record(Op::B, Flags::default(), 0xFF, 0xFF, BASE + 4),
        ];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b0111]);
        let table = [Standin { addr: BASE + 4, id: 1 }, Standin { addr: 0x9000, id: 2 }];
        tell_standins(&mut cx, &table);
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let stop = unsafe { run_loop::<true>(&raw mut cx, 100) };
        // The line from BASE runs through the stand-in's address, which nothing arrived at; the
        // branch back to it is an arrival, and the host's.
        assert_eq!(stop, Stop::Host(HostStop(NO_CODE)));
        assert_eq!((cx.cpu.r[0], cx.cpu.r[1], cx.cpu.r[2], cx.steps, cx.cpu.r[15]), (1, 2, 3, 4, BASE + 4));
    }

    fn stop_reason(stop: Stop) -> u32 {
        match stop {
            Stop::Host(stop) => stop.reason(),
            Stop::Refused(why) => why.reason(),
            Stop::StepLimit | Stop::Returned | Stop::Fault | Stop::NullPage => 0,
        }
    }

    #[test]
    fn an_arrival_answers_the_record_the_pc_is_on_and_runs_none() {
        let code = [record(Op::Movw, Flags::default(), 0, 0xFF, 7), record(Op::Movw, Flags::default(), 1, 0xFF, 8)];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b01]);
        cx.cpu.r[15] = BASE + 4;
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let arrived = unsafe { super::arrive::<true>(&raw mut cx, 5) };
        assert_eq!(arrived, Ok((Place { at: &raw const code[1], index: 1, pc: BASE + 4 }, 0)));
        assert_eq!((cx.steps, cx.cpu.r[1], cx.cpu.r[15], cx.stop_pc), (0, 0, BASE + 4, BASE + 4));
        // What a run stops at where it arrives, an arrival stops at: the address a call returns
        // to, and an address the host has nothing at.
        cx.cpu.r[15] = RETURN_SENTINEL;
        // SAFETY: as above.
        assert_eq!(unsafe { super::arrive::<true>(&raw mut cx, 5) }, Err(Stop::Returned));
        cx.cpu.r[15] = 0x8000;
        // SAFETY: as above.
        assert_eq!(unsafe { super::arrive::<true>(&raw mut cx, 5) }, Err(Stop::Host(HostStop(NO_CODE))));
    }

    #[test]
    fn a_line_is_walked_for_its_limit_or_until_the_pc_leaves_it_as_a_run_walks_it() {
        let code = [
            record(Op::Movw, Flags::default(), 0, 0xFF, 1),
            record(Op::Movw, Flags::default(), 1, 0xFF, 2),
            record(Op::Movw, Flags::default(), 2, 0xFF, 3),
            record(Op::Movw, Flags::default(), 3, 0xFF, 4),
            record(Op::B, Flags::default(), 0xFF, 0xFF, 0x8000),
        ];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b01111]);
        let start = Place { at: code.as_ptr(), index: 0, pc: BASE };
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let walked = unsafe { walk_line::<true>(&raw mut cx, start, 3) };
        let on = Place { at: &raw const code[3], index: 3, pc: BASE + 12 };
        assert_eq!(walked, Walked::On(on, 3), "the limit is spent with the pc still on the line");
        assert_eq!((cx.cpu.r[0], cx.cpu.r[1], cx.cpu.r[2], cx.cpu.r[3]), (1, 2, 3, 0));
        assert_eq!((cx.steps, cx.cpu.r[15]), (3, BASE + 12));
        // On from there, with more to spend than the line has: the branch leaves it.
        // SAFETY: as above.
        let walked = unsafe { walk_line::<true>(&raw mut cx, on, 100) };
        assert_eq!(walked, Walked::Left(2));
        assert_eq!((cx.cpu.r[3], cx.steps, cx.cpu.r[15], cx.want_mode), (4, 5, 0x8000, WANT_ARM));
        // And a limit that ends on the instruction that leaves is a line left, not one stood on.
        let mut again = state(&code, &mut pcmap, &[0b01111]);
        // SAFETY: as above.
        assert_eq!(unsafe { walk_line::<true>(&raw mut again, on, 2) }, Walked::Left(2));

        // The two walks together are what one run does: the same registers after the same count.
        let mut whole = state(&code, &mut pcmap, &[0b01111]);
        // SAFETY: as above.
        let stop = unsafe { run_loop::<true>(&raw mut whole, 5) };
        assert_eq!(stop, Stop::StepLimit);
        assert_eq!((whole.cpu.r, whole.steps, whole.want_mode), (cx.cpu.r, cx.steps, cx.want_mode));
    }

    #[test]
    fn a_compare_and_the_branch_after_it_are_one_step_of_a_walk_past_its_limit() {
        // cmp r0, #0; bne; movw: the branch does not go, and the two are answered together.
        let code = [
            Record { rn: 0, ..record(Op::Cmp, Flags::default(), 0xFF, 0xFF, 0) },
            Record { cond: 1, ..record(Op::B, Flags::default(), 0xFF, 0xFF, 0x8000) },
            record(Op::Movw, Flags::default(), 1, 0xFF, 9),
        ];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b011]);
        cx.run_flags |= RUN_FUSE;
        let start = Place { at: code.as_ptr(), index: 0, pc: BASE };
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let walked = unsafe { walk_line::<true>(&raw mut cx, start, 1) };
        assert_eq!(walked, Walked::On(Place { at: &raw const code[2], index: 2, pc: BASE + 8 }, 2));
        assert_eq!((cx.steps, cx.fused_pairs, cx.cpu.r[1]), (2, 1, 0));
    }

    #[test]
    fn a_places_line_is_the_records_the_loop_would_fall_through() {
        let code = [
            record(Op::Movw, Flags::default(), 0, 0xFF, 1),
            record(Op::Movw, Flags::default(), 1, 0xFF, 2),
            record(Op::Bx, Flags::default(), 0xFF, 14, 0),
            record(Op::Movw, Flags::default(), 3, 0xFF, 4),
        ];
        let mut pcmap = Vec::new();
        // The return falls into nothing; the record after it begins a line of its own.
        let cx = state(&code, &mut pcmap, &[0b0011]);
        let start = Place { at: code.as_ptr(), index: 0, pc: BASE };
        // SAFETY: the places are records of `code`, which the table is of.
        unsafe {
            assert_eq!(start.line(&cx).collect::<Vec<_>>(), code[..3]);
            let further = start.along(2, BASE + 8);
            assert_eq!(further, Place { at: &raw const code[2], index: 2, pc: BASE + 8 });
            assert_eq!(further.line(&cx).collect::<Vec<_>>(), code[2..3]);
            assert_eq!(start.along(3, BASE + 12).line(&cx).collect::<Vec<_>>(), code[3..]);
        }
    }

    #[test]
    fn a_set_is_named_three_ways_for_the_arrival_after_a_line() {
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        let arm = record(Op::Movw, Flags::default(), 0, 0xFF, 0);
        let thumb = record(Op::Movw, Flags::THUMB, 0, 0xFF, 0);
        assert_eq!(
            (Set::of(&arm), Set::of(&thumb), Set::Arm.other(), Set::Thumb.other()),
            (Set::Arm, Set::Thumb, Set::Thumb, Set::Arm)
        );
        // Where nothing on the line named one, the line's own; and not over one that was named.
        cx.names_if_none_did(Set::Thumb);
        assert_eq!(cx.want_mode, WANT_THUMB);
        cx.names_if_none_did(Set::Arm);
        assert_eq!(cx.want_mode, WANT_THUMB);
        // By its encoding, whatever went before; and by a register's bit 0, which says it was.
        cx.names(Set::Arm);
        assert_eq!(cx.want_mode, WANT_ARM);
        cx.names_by_value(0x8001);
        assert_eq!(cx.want_mode, WANT_THUMB | WANT_BY_VALUE);
        cx.names_by_value(0x8000);
        assert_eq!(cx.want_mode, WANT_ARM | WANT_BY_VALUE);
    }

    #[test]
    fn one_step_answers_where_control_goes() {
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        cx.cpu.r[4] = BASE + 0x101;
        // SAFETY: neither record touches memory.
        let (next, branched, stopped) = unsafe {
            (
                step::<true>(&mut cx, &record(Op::Movw, Flags::default(), 0, 0xFF, 9), BASE),
                step::<true>(&mut cx, &record(Op::Bx, Flags::default(), 0xFF, 4, 0), BASE),
                step::<true>(&mut cx, &record(Op::Svc, Flags::default(), 0xFF, 0xFF, 0), BASE),
            )
        };
        assert_eq!((next, branched, stopped), (Ok(BASE + 4), Ok(BASE + 0x100), Err(Unstepped::Host)));
        assert_eq!(cx.want_mode, WANT_THUMB | WANT_BY_VALUE);
    }

    /// The table says the record after a BX is the next instruction, which no table an image is
    /// opened with says; the BX goes there in Thumb, and the checked loop will not walk an ARM
    /// line into it.
    #[cfg(debug_assertions)]
    #[test]
    #[should_panic(expected = "the straight line was walked into another set")]
    fn the_checked_loop_refuses_to_walk_the_line_into_another_set() {
        let code = [record(Op::Bx, Flags::default(), 0xFF, 4, 0), record(Op::Movw, Flags::default(), 0, 0xFF, 1)];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b01]);
        cx.cpu.r[4] = (BASE + 4) | 1;
        // SAFETY: as above.
        let _ = unsafe { run_loop::<true>(&raw mut cx, 2) };
    }

    /// A Thumb `mov pc, #next` is a data-processing write of the pc, which stays in Thumb and says
    /// so, and its record may be followed on the line: the walk goes on with Thumb named. "No set
    /// is named" is not what the line rests on.
    #[test]
    fn a_thumb_write_of_the_pc_that_lands_on_the_next_record_walks_on_with_thumb_named() {
        let code = [record(Op::Mov, Flags::THUMB, 15, 0xFF, BASE + 4), record(Op::Movw, Flags::THUMB, 0, 0xFF, 3)];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b01]);
        // SAFETY: as above.
        let stop = unsafe { run_loop::<true>(&raw mut cx, 2) };
        assert_eq!((stop, cx.cpu.r[0], cx.steps, cx.want_mode), (Stop::StepLimit, 3, 2, WANT_THUMB));
    }

    /// A window of the guest's that is a kilobyte of the test's own, and a state whose stores go
    /// there: no record below reaches outside it, so nothing faults.
    fn window(cx: &mut Interpreter, bytes: &mut [u8; 1024]) {
        cx.base = bytes.as_mut_ptr();
    }

    fn store(op: Op, rd: u8, rn: u8, imm: u32) -> Record {
        Record { rn, ..record(op, Flags::PREINDEX, rd, 0xFF, imm) }
    }

    fn reported() -> Vec<(u32, u32, u64)> {
        REPORTED.with(|r| core::mem::take(&mut *r.borrow_mut()))
    }

    #[test]
    fn what_the_lowering_could_not_name_is_a_stop_with_its_reason_and_nothing_changed() {
        let code = [
            record(Op::Movw, Flags::default(), 0, 0xFF, 7),
            record(Op::NeonTodo, Flags::default(), 0, 0xFF, 0),
            record(Op::Movw, Flags::default(), 0, 0xFF, 9),
        ];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b011]);
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let stop = unsafe { run_loop::<false>(&raw mut cx, 10) };
        assert_eq!(stop, Stop::Refused(Refusal::SimdNotLowered));
        assert_eq!((cx.stop, cx.stop_pc, cx.stop_record, cx.steps), (4, BASE + 4, &raw const code[1], 2));
        assert_eq!((cx.cpu.r[0], cx.cpu.r[15]), (7, BASE + 12), "r15 is left as the instruction reads it");

        // One record: the same reasons, an opcode that is none among them, and a condition that
        // fails runs nothing and stops nothing.
        cx.cpu.z = 0;
        let unnamed = Record { op: 0x7FFF, ..record(Op::Nop, Flags::default(), 0xFF, 0xFF, 0) };
        // SAFETY: none of these touches memory.
        let (unsupported, todo, none, skipped) = unsafe {
            (
                step::<true>(&mut cx, &record(Op::Unsupported, Flags::default(), 0xFF, 0xFF, 0), BASE),
                step::<true>(&mut cx, &record(Op::VfpTodo, Flags::default(), 0xFF, 0xFF, 0), BASE),
                step::<true>(&mut cx, &unnamed, BASE),
                step::<true>(&mut cx, &Record { cond: 0, ..unnamed }, BASE),
            )
        };
        assert_eq!(unsupported, Err(Unstepped::Refused(Refusal::Unsupported)));
        assert_eq!(todo, Err(Unstepped::Refused(Refusal::SimdNotLowered)));
        assert_eq!((none, skipped), (Err(Unstepped::Refused(Refusal::Unsupported)), Ok(BASE + 4)));
        assert_eq!((Refusal::Unsupported.reason(), Refusal::SimdNotLowered.reason()), (3, 4));
    }

    #[test]
    fn the_three_stops_are_the_hosts_and_no_other_opcode_is() {
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        let mut bytes = [0u8; 1024];
        window(&mut cx, &mut bytes);
        let hosts: Vec<_> = (0..ios32_ir::opcodes::COUNT as u16)
            .filter_map(Op::from_u16)
            .filter(|op| {
                let rec = Record { rn: 0, ..record(*op, Flags::default(), 0, 0, 0) };
                cx.cpu.r = [0x100; 32];
                cx.cpu.fpscr = 0;
                // SAFETY: every address a record forms of these registers is inside the window, or
                // faults nowhere: the base is 0x100 and no offset is past a few words.
                unsafe { step::<true>(&mut cx, &rec, 0x200) == Err(Unstepped::Host) }
            })
            .collect();
        assert_eq!(hosts.len(), 3);
        assert!(hosts.contains(&Op::Svc) && hosts.contains(&Op::Bkpt) && hosts.contains(&Op::Udf));
    }

    #[test]
    fn tpidruro_is_what_the_host_says_and_nought_where_nobody_has() {
        unsafe extern "C" fn tsd() -> u32 {
            0x4000_1230
        }
        let mrc = record(Op::MrcTpidruro, Flags::default(), 3, 0xFF, 0);
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        let (said, unsaid): (crate::TlsBase, crate::TlsBase) = (Some(tsd), None);
        cx.cpu.r[3] = 5;
        // SAFETY: the record touches no memory, and the pointers are to the two locals above.
        let answers = unsafe {
            let handed_nothing = (step::<true>(&mut cx, &mrc, BASE), cx.cpu.r[3]);
            cx.tls_base = &raw const unsaid;
            cx.cpu.r[3] = 5;
            let nobody_said = (step::<true>(&mut cx, &mrc, BASE), cx.cpu.r[3]);
            cx.tls_base = &raw const said;
            (handed_nothing, nobody_said, (step::<true>(&mut cx, &mrc, BASE), cx.cpu.r[3]))
        };
        assert_eq!(answers, ((Ok(BASE + 4), 0), (Ok(BASE + 4), 0), (Ok(BASE + 4), 0x4000_1230)));
    }

    #[test]
    fn a_store_under_a_watch_is_told_first_by_the_observed_side_and_is_the_hosts_for_the_plain_one() {
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        let mut bytes = [0u8; 1024];
        window(&mut cx, &mut bytes);
        let (lo, hi) = (0x104u32, 0x10Cu32);
        cx.mwatch_lo = &raw const lo;
        cx.mwatch_hi = &raw const hi;
        cx.cpu.r[1] = 0x100;
        cx.cpu.r[2] = 0xAABB_CCDD;
        cx.cpu.r[3] = 0x1122_3344;
        let strd = Record { rs: 3, ..store(Op::Strd, 2, 1, 4) };
        // SAFETY: every address is inside `bytes`.
        unsafe {
            // Below the watch, the last address inside it, and the first past it: a store is asked
            // of the address it begins at.
            assert_eq!(step::<true>(&mut cx, &store(Op::Str, 2, 1, 0), BASE), Ok(BASE + 4));
            assert_eq!(reported(), []);
            assert_eq!(step::<true>(&mut cx, &store(Op::Strb, 2, 1, 0xB), BASE), Ok(BASE + 4));
            assert_eq!(step::<true>(&mut cx, &store(Op::Strh, 2, 1, 0xC), BASE), Ok(BASE + 4));
            assert_eq!(reported(), [(0x10B, 1, 0xDD)]);
            // Two words: each is told of as it is made, in the order they are made.
            assert_eq!(step::<true>(&mut cx, &strd, BASE), Ok(BASE + 4));
            assert_eq!(reported(), [(0x104, 4, 0xAABB_CCDD), (0x108, 4, 0x1122_3344)]);
            // The plain side compiles no report: with a watch armed anywhere, a store is the host's
            // and nothing is stored.
            assert_eq!(step::<false>(&mut cx, &store(Op::Str, 2, 1, 0x10), BASE), Err(Unstepped::Host));
            assert_eq!((reported(), bytes_at(&cx, 0x110)), (vec![], 0));
        }
        let unarmed = 0u32;
        cx.mwatch_hi = &raw const unarmed;
        // SAFETY: as above.
        unsafe {
            assert_eq!(step::<false>(&mut cx, &store(Op::Str, 2, 1, 0x10), BASE), Ok(BASE + 4));
            assert_eq!((reported(), bytes_at(&cx, 0x110)), (vec![], 0xAABB_CCDD));
        }
    }

    /// Every form of load asks the null page's question, of the lowest address it reads, before
    /// it reads anything -- not the ten loads of one or two registers alone: a block load, the
    /// exclusives, VLDR and VLDM, NEON's of whole registers, of a lane, of one element to every
    /// lane and of structures, and a table branch's entry. A device faults at each.
    #[test]
    fn every_form_of_load_from_the_null_page_is_the_fault_and_reads_nothing() {
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        let mut bytes = [0x5Au8; 1024];
        window(&mut cx, &mut bytes);
        let none = Flags::from_bits(0);
        // (the record, the address it faults at with r1 at 0x10)
        let loads = [
            (Record { rn: 1, ..record(Op::Ldm, none, 0xFF, 0xFF, 0b1100) }, 0x10),
            // Decrement-before: the lowest word is eight below the base.
            (Record { rn: 1, extra: 3, ..record(Op::Ldm, none, 0xFF, 0xFF, 0b1100) }, 0x08),
            (Record { rn: 1, ..record(Op::Ldrex, none, 2, 0xFF, 0) }, 0x10),
            (Record { rn: 1, ..record(Op::Ldrexb, none, 2, 0xFF, 0) }, 0x10),
            (Record { rn: 1, rs: 3, ..record(Op::Ldrexd, none, 2, 0xFF, 0) }, 0x10),
            (Record { rn: 1, extra: 1, ..record(Op::Vldr, none, 0, 0xFF, 8) }, 0x18),
            (Record { rn: 1, ..record(Op::Vldr, none, 1, 0xFF, 4) }, 0x14),
            (Record { rn: 1, shift_amt: 2, extra: 1, ..record(Op::Vldm, none, 0xFF, 0xFF, 0) }, 0x10),
            (Record { rn: 1, shift_amt: 2, ..record(Op::VnLd1, none, 0xFF, 0xFF, 0) }, 0x10),
            (Record { rn: 1, extra: 2 << 1, ..record(Op::VnLd1Lane, none, 0, 0xFF, 1) }, 0x10),
            (Record { rn: 1, shift_amt: 1, extra: 2 << 1, ..record(Op::VnLd1Dup, none, 0xFF, 0xFF, 0) }, 0x10),
            (Record { rn: 1, rs: 1, shift_type: 2, shift_amt: 2, ..record(Op::VnLdn, none, 0xFF, 0xFF, 0) }, 0x10),
            (Record { rn: 1, ..record(Op::Tbb, none, 0xFF, 4, 0) }, 0x10),
            (Record { rn: 1, ..record(Op::Tbh, none, 0xFF, 4, 0) }, 0x10),
        ];
        let asked = 1u8;
        for (load, at) in loads {
            cx.cpu.r[1] = 0x10;
            cx.cpu.r[4] = 0;
            cx.null_page_faults = &raw const NO_NULL_PAGE;
            // SAFETY: every address is inside `bytes`.
            let read = unsafe { step::<false>(&mut cx, &load, BASE) };
            assert!(read.is_ok(), "{:?} reads the page with the switch off: {read:?}", load.opcode());
            cx.cpu.r[1] = 0x10;
            cx.null_page_faults = &raw const asked;
            let (r, d) = (cx.cpu.r, cx.cpu.d);
            // SAFETY: as above.
            let faulted = unsafe { step::<false>(&mut cx, &load, BASE) };
            assert_eq!((faulted, cx.fault_addr), (Err(Unstepped::NullPage), at), "{:?}", load.opcode());
            assert!(cx.cpu.r[..15] == r[..15] && cx.cpu.d == d, "{:?} changed nothing", load.opcode());
        }
        // A store there is no such fault: it is the page's own protection that refuses one.
        cx.cpu.r[1] = 0x10;
        // SAFETY: as above.
        assert_eq!(unsafe { step::<false>(&mut cx, &store(Op::Str, 2, 1, 8), BASE) }, Ok(BASE + 4));
    }

    /// The word of the window at `addr`.
    unsafe fn bytes_at(cx: &Interpreter, addr: usize) -> u32 {
        // SAFETY: the caller's address is inside the window the test made.
        unsafe { cx.base.add(addr).cast::<u32>().read_unaligned() }
    }

    #[test]
    fn a_null_page_load_is_the_fault_a_guest_asked_for_and_reads_nothing() {
        let mut pcmap = Vec::new();
        let mut cx = state(&[], &mut pcmap, &[]);
        let mut bytes = [0x5Au8; 1024];
        window(&mut cx, &mut bytes);
        let asked = 1u8;
        cx.cpu.r[1] = 0x10;
        cx.cpu.r[2] = 77;
        let load = store(Op::Ldr, 2, 1, 8);
        // SAFETY: every address is inside `bytes`.
        unsafe {
            assert_eq!(step::<false>(&mut cx, &load, BASE), Ok(BASE + 4));
            assert_eq!(cx.cpu.r[2], 0x5A5A_5A5A);
            cx.null_page_faults = &raw const asked;
            cx.cpu.r[2] = 77;
            assert_eq!(step::<false>(&mut cx, &load, BASE), Err(Unstepped::NullPage));
            assert_eq!((cx.cpu.r[2], cx.fault_addr), (77, 0x18));
            // A store there is no such fault: it is the page's own protection that refuses one.
            assert_eq!(step::<false>(&mut cx, &store(Op::Str, 2, 1, 8), BASE), Ok(BASE + 4));
        }
    }

    #[test]
    fn the_line_ahead_is_the_tables_ones_within_the_slices_room_and_eight_bytes() {
        // 128 records, each said to fall into the next but 20 and 100.
        let mut bits = [0xFFu8; 16];
        bits[2] &= !(1 << 4);
        bits[12] &= !(1 << 4);
        // SAFETY: every field of an `Interpreter` is an integer or a pointer, and nought is one of each.
        let mut cx: Interpreter = unsafe { zeroed() };
        cx.linear = bits.as_ptr();
        cx.code_count = 128;
        // SAFETY: the table is `bits`, a bit a record of 128, and every room asked is one or more.
        unsafe {
            assert_eq!(line_ahead(&cx, 0, u64::MAX), 20);
            assert_eq!(line_ahead(&cx, 13, u64::MAX), 20);
            assert_eq!(line_ahead(&cx, 20, u64::MAX), 20);
            // Seventy-nine records said to fall into the next, of which the first 56 are answered.
            assert_eq!(line_ahead(&cx, 21, u64::MAX), 21 + 56);
            // Room for five instructions: the first four fall into the next with nothing asked.
            assert_eq!(line_ahead(&cx, 0, 5), 4);
            assert_eq!(line_ahead(&cx, 0, 1), 0);
            assert_eq!(line_ahead(&cx, 64, u64::MAX), 100);
            // Eight bytes from record 72 are past the table's end: a record at a time from there.
            assert_eq!(line_ahead(&cx, 72, u64::MAX), 72);
        }
    }

    /// A loop of 141 records: sixty moves, a compare and a branch on its flags that is not taken,
    /// seventy-eight additions, and a branch back to the first.
    fn long_loop() -> Vec<Record> {
        let mut code = Vec::new();
        for k in 0..60u32 {
            code.push(record(Op::Movw, Flags::default(), (k % 4) as u8, 0xFF, k));
        }
        let mut cmp = record(Op::Cmp, Flags::default(), 0xFF, 0xFF, 5);
        cmp.rn = 1;
        code.push(cmp);
        let mut beq = record(Op::B, Flags::default(), 0xFF, 0xFF, 0x8000);
        beq.cond = 0;
        code.push(beq);
        for _ in 0..78 {
            let mut add = record(Op::Add, Flags::default(), 5, 0xFF, 1);
            add.rn = 5;
            code.push(add);
        }
        code.push(record(Op::B, Flags::default(), 0xFF, 0xFF, BASE));
        code
    }

    fn after(cx: &Interpreter) -> ([u32; 32], [u8; 4], u64, u64, u32, u8) {
        (cx.cpu.r, [cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v], cx.steps, cx.fused_pairs, cx.stop_pc, cx.want_mode)
    }

    #[test]
    fn a_long_line_is_walked_as_a_record_at_a_time_walks_it_for_every_budget() {
        let code = long_loop();
        let mut bits = vec![0xFFu8; code.len().div_ceil(8)];
        let last = code.len() - 1;
        bits[last / 8] &= !(1 << (last % 8));
        for fuse in [false, true] {
            for budget in 1..=400u64 {
                let mut pcmap = Vec::new();
                let mut whole = state(&code, &mut pcmap, &bits);
                let mut pcmap1 = Vec::new();
                let mut one = state(&code, &mut pcmap1, &bits);
                if fuse {
                    whole.run_flags |= RUN_FUSE;
                    one.run_flags |= RUN_FUSE;
                }
                // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches
                // memory.
                unsafe {
                    assert_eq!(run_loop::<false>(&raw mut whole, budget), Stop::StepLimit);
                    // The same, a slice of one at a time: each an arrival and a record, or a
                    // compare and its branch.
                    while one.steps < budget {
                        assert_eq!(run_loop::<false>(&raw mut one, 1), Stop::StepLimit);
                    }
                    let mut checked = state(&code, &mut pcmap1, &bits);
                    checked.run_flags = whole.run_flags;
                    assert_eq!(run_loop::<true>(&raw mut checked, budget), Stop::StepLimit);
                    assert_eq!(after(&checked), after(&whole), "{budget}, checked");
                }
                assert_eq!(after(&one), after(&whole), "{budget}");
                assert_eq!(whole.steps, budget + u64::from(fuse && whole.steps > budget));
            }
        }
    }

    /// The forms a family decodes and answers first -- a move, an addition or a subtraction of a
    /// register or a constant with no flags set and no write of the pc, a load or store of a word
    /// at a constant offset -- and every form beside them: twenty thousand records of the opcodes
    /// that have them, in either instruction set, each stepped with the forms decoded and with
    /// none decoded, in both instantiations, over the same state, and held to be the same in
    /// every register, the flags, the window, where control goes and what stopped it.
    #[test]
    fn a_form_decoded_first_is_what_the_record_answers_undecoded() {
        use crate::integer::{Operand, decode};
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let data = [Op::Mov, Op::Mvn, Op::Add, Op::Sub, Op::Adc, Op::Rsb, Op::Cmp];
        let memory =
            [Op::Ldr, Op::Ldrb, Op::Ldrh, Op::Ldrsb, Op::Ldrsh, Op::Ldrd, Op::Str, Op::Strb, Op::Strh, Op::Strd];
        let (s, wb, pre, sub, reg, sbr, abs) = (
            Flags::SETFLAGS,
            Flags::WRITEBACK,
            Flags::PREINDEX,
            Flags::SUBTRACT,
            Flags::REG_OPERAND,
            Flags::SHIFT_BY_REG,
            Flags::ABSOLUTE,
        );
        let none = Flags::default();
        let forms =
            [none, none, reg, reg, s, reg | s, pre, pre, pre | wb, pre | sub, wb, reg | pre, reg | sbr, abs, abs | pre];
        // How many were in one of the forms: a register, a constant, an offset.
        let mut seen = [0u32; 3];
        for _ in 0..20_000 {
            let in_memory = next() % 2 == 0;
            let op = if in_memory {
                memory[(next() % memory.len() as u64) as usize]
            } else {
                data[(next() % data.len() as u64) as usize]
            };
            let mut flags = forms[(next() % forms.len() as u64) as usize];
            if next() % 2 == 0 {
                flags = flags | Flags::THUMB;
            }
            let rn = (next() % 16) as u8;
            let mut rm = (next() % 15) as u8;
            if in_memory && rm == rn {
                rm = (rm + 1) % 15;
            }
            let shift_type = [0xFF, 0xFF, 0xFF, 0, 1, 2, 3, 4][(next() % 8) as usize];
            let rec = Record {
                op: op as u16,
                cond: 14,
                flags,
                rd: [0, 3, 7, 12, 14, 15][(next() % 6) as usize],
                rn,
                rm,
                rs: (next() % 15) as u8,
                imm: if in_memory { (next() % 1024) as u32 } else { next() as u32 },
                shift_type: if in_memory && shift_type != 0xFF { 0 } else { shift_type },
                shift_amt: if in_memory { (next() % 3) as u8 } else { (next() % 32) as u8 },
                size: if flags.thumb() { 2 } else { 4 },
                extra: 0,
            };
            let pc = BASE + 8 * (next() % 64) as u32;
            let mut regs = [0u32; 32];
            for r in regs.iter_mut() {
                // A load's or a store's base is inside the window, far enough up that an offset
                // taken away stays inside it, and its offset register is small.
                *r = if in_memory { 0x1000 + (next() % 1024) as u32 * 4 } else { next() as u32 };
            }
            if in_memory {
                regs[usize::from(rm)] = (next() % 256) as u32 * 4;
            }
            let nzcv: [u8; 4] = core::array::from_fn(|_| (next() % 2) as u8);
            let fill = next();
            let window: Vec<u8> = (0..0x4000usize).map(|i| (fill >> (i % 8 * 8)) as u8 ^ i as u8).collect();
            let mut answers = Vec::new();
            for (checked, decoded) in [(false, false), (false, true), (true, false), (true, true)] {
                decode(decoded);
                let mut pcmap = Vec::new();
                let mut cx = state(&[], &mut pcmap, &[]);
                let mut window = window.clone();
                cx.base = window.as_mut_ptr();
                cx.cpu.r = regs;
                [cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v] = nzcv;
                // SAFETY: every address the records make is inside the window.
                let ran =
                    unsafe { if checked { step::<true>(&mut cx, &rec, pc) } else { step::<false>(&mut cx, &rec, pc) } };
                answers.push((ran, after(&cx), cx.fault_addr, cx.stop_pc, window));
            }
            decode(true);
            for answer in &answers[1..] {
                assert!(*answer == answers[0], "{rec:?}");
            }
            if matches!(op, Op::Ldr | Op::Str) {
                seen[2] += u32::from(crate::transfer::word_offset(&rec, crate::transfer::Access::Ldr).is_some());
            } else if matches!(op, Op::Mov | Op::Mvn | Op::Add | Op::Sub) {
                match Operand::of(&rec) {
                    Some(Operand::Register(_)) => seen[0] += 1,
                    Some(Operand::Constant(_)) => seen[1] += 1,
                    None => {}
                }
            }
        }
        assert!(seen.iter().all(|&n| n > 200), "{seen:?}");
    }

    #[test]
    fn the_line_may_be_walked_with_its_own_set_named() {
        assert!(names_no_other_set(0, false) && names_no_other_set(0, true));
        assert!(names_no_other_set(WANT_THUMB, true) && names_no_other_set(WANT_ARM | WANT_BY_VALUE, false));
        assert!(!names_no_other_set(WANT_THUMB | WANT_BY_VALUE, false) && !names_no_other_set(WANT_ARM, true));
    }

    #[test]
    fn neons_float_lanes_answer_the_standard_value_whatever_fpscr_says_and_vmsr_puts_the_mode_in_fpcr() {
        use crate::fp_mode;
        // vmul.f32 d0, d1, d2 of a denormal and one, lane by lane; then vmul.f32 s8, s2, s4, the
        // same in VFP; vmsr fpscr, r0; the VFP product again; vmrs r1, fpscr.
        let neon = Record { rn: 1, extra: (2 << 1) | (3 << 3), ..record(Op::VnMul, Flags::default(), 0, 2, 0) };
        let vfp = Record { rn: 2, ..record(Op::Vmul, Flags::default(), 8, 4, 0) };
        let vmsr = record(Op::Vmsr, Flags::default(), 0xFF, 0, 0);
        let vmrs = record(Op::VmrsCore, Flags::default(), 1, 0xFF, 0);
        let code = [neon, vfp, vmsr, Record { rd: 9, ..vfp }, vmrs];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b1_1111]);
        let host = fp_mode::fpcr();
        // FZ and DN clear and toward zero, as a guest that writes its own FPSCR has it: the host's
        // FPCR as this thread has it, which flushes nothing.
        cx.cpu.fpscr = 0x00C0_0000;
        cx.cpu.d[1] = 0x3F80_0000_0000_0010;
        cx.cpu.d[2] = 0x3F80_0000_3F80_0000;
        cx.cpu.r[0] = fp_mode::STANDARD;
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let stop = unsafe { run_loop::<false>(&raw mut cx, 5) };
        let (left, raised) = (fp_mode::fpcr(), cx.cpu.r[1]);
        fp_mode::set_fpcr(host);
        assert_eq!(stop, Stop::StepLimit);
        // NEON flushed the denormal under the standard value, and put FPCR back as it found it;
        // VFP kept it under FPSCR's mode, and after VMSR flushed it.
        assert_eq!(cx.cpu.d[0], 0x3F80_0000_0000_0000);
        assert_eq!((cx.cpu.s(8), cx.cpu.s(9)), (0x10, 0));
        assert_eq!(left & 0x07C0_0000, u64::from(fp_mode::STANDARD));
        // VMRS reads the mode and the flags raised since VMSR cleared them: the input flushed.
        assert_eq!(raised, fp_mode::STANDARD | 0x80);
    }

    #[test]
    fn a_pending_mode_is_put_in_fpcr_by_the_first_record_that_answers_under_it_and_by_none_before() {
        use crate::fp_mode;
        // vmrs r1, fpscr; vmul.f32 s8, s2, s4 of a denormal and one; vmrs r3, fpscr.
        let vfp = Record { rn: 2, ..record(Op::Vmul, Flags::default(), 8, 4, 0) };
        let vmrs = |rd| record(Op::VmrsCore, Flags::default(), rd, 0xFF, 0);
        let code = [vmrs(1), vfp, vmrs(3)];
        let mut pcmap = Vec::new();
        let host = fp_mode::fpcr();
        assert_eq!(host & u64::from(fp_mode::MIRRORED), 0, "a test's thread has the host's default");
        // A run that stops before the product: FPSCR as iOS starts a thread with it and marked
        // pending, as the C++'s scope leaves it where a run begins. Nothing writes FPCR, the mark
        // stays, and the guest reads its FPSCR without it.
        let mut cx = state(&code, &mut pcmap, &[0b111]);
        cx.cpu.fpscr = fp_mode::STANDARD | fp_mode::PENDING;
        cx.cpu.d[1] = 0x3F80_0000_0000_0010;
        cx.cpu.d[2] = 0x3F80_0000_3F80_0000;
        // SAFETY: the tables are `code`'s, the callbacks are above, and no record touches memory.
        let stop = unsafe { run_loop::<false>(&raw mut cx, 1) };
        assert_eq!((stop, fp_mode::fpcr(), cx.cpu.r[1]), (Stop::StepLimit, host, fp_mode::STANDARD));
        assert!(fp_mode::pending(cx.cpu.fpscr));
        // And the whole of it: the product puts the mode in, is flushed under it, and the mark
        // is gone.
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b111]);
        cx.cpu.fpscr = fp_mode::STANDARD | fp_mode::PENDING;
        cx.cpu.d[1] = 0x3F80_0000_0000_0010;
        cx.cpu.d[2] = 0x3F80_0000_3F80_0000;
        // SAFETY: as above.
        let stop = unsafe { run_loop::<false>(&raw mut cx, 3) };
        let left = fp_mode::fpcr();
        fp_mode::set_fpcr(host);
        assert_eq!(stop, Stop::StepLimit);
        assert_eq!((left, cx.cpu.s(8)), (fp_mode::mirrored(host, fp_mode::STANDARD), 0));
        assert_eq!((cx.cpu.fpscr, cx.cpu.r[3] & !0x9F), (fp_mode::STANDARD, fp_mode::STANDARD));
        // A VMSR under the mark keeps it out of the register and puts the mode it wrote in.
        let vmsr = record(Op::Vmsr, Flags::default(), 0xFF, 0, 0);
        let code = [vmsr, vfp];
        let mut pcmap = Vec::new();
        let mut cx = state(&code, &mut pcmap, &[0b11]);
        cx.cpu.fpscr = fp_mode::STANDARD | fp_mode::PENDING;
        cx.cpu.r[0] = 0x00C0_0000;
        cx.cpu.d[1] = 0x3F80_0000_0000_0010;
        cx.cpu.d[2] = 0x3F80_0000_3F80_0000;
        // SAFETY: as above.
        let stop = unsafe { run_loop::<false>(&raw mut cx, 2) };
        let left = fp_mode::fpcr();
        fp_mode::set_fpcr(host);
        assert_eq!(stop, Stop::StepLimit);
        assert_eq!((left, cx.cpu.fpscr, cx.cpu.s(8)), (fp_mode::mirrored(host, 0x00C0_0000), 0x00C0_0000, 0x10));
    }
}

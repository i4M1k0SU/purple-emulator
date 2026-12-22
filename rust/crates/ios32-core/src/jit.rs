//! The C ABI of the JIT, compiled only with the `jit` feature: `core/include/ios32/rust/jit.h`.
//!
//! Neither the app as the project builds it nor the default m32run is built with it -- m32run-jit is,
//! and the app built with `IOS32_JIT=1` -- and `make rust-check` reads the library's symbols both
//! ways: none with `jit` in its name without the feature, these with it. The JIT is
//! `ios32-jit`. Here its emitter is a function a C++ caller can hand records to and take words
//! from, which is what `m32run-jit --jit-diff` holds to the record of its words; and the JIT
//! that runs is an object the C++ `ios32::Jit` owns and hands the code buffer to
//! (`Ios32JitHost`). It runs a slice of an interpreter, over that interpreter's own state in
//! place, where `ios32_interpreter_run` would have: `ios32_jit_run` answers as that does. A guest
//! fault inside a block leaves that call by the host's jump, and `ios32_jit_recover` is what the
//! host then asks: the guest's state as the record that faulted began with it, and that record
//! run by the interpreter.
//!
//! A JIT is a session's, and every thread of the session is in it at once: each function here
//! but the two that make and free one takes it shared. This library keeps no JIT of its own and
//! no other global: the object is the host's, handed to each call.

use core::ffi::c_void;
use core::mem::offset_of;
use core::ptr::NonNull;

use ios32_interpreter::{Cpu, Interpreter, TALLY_WALKED, Tally};
use ios32_ir::Record;
use ios32_ir::opcodes::COUNT;
use ios32_jit::a64::FLAGS_OFFSET;
use ios32_jit::{
    Cause, Emitted, Emitter, Entry, Frame, Holding, Host, Jit, MAX_RECORDS, MAX_WORDS, Mutation, Recovered, Refused,
    Stats, Turns,
};

use crate::interpreter::stop_code;

// The emitter writes the guest's registers and flags by their place in the state: the register
// file first, a word a register, and the four flags one word; and the state a block is handed
// is the interpreter's, which begins with them.
const _: () = assert!(
    offset_of!(Interpreter, cpu) == 0
        && offset_of!(Cpu, r) == 0
        && offset_of!(Cpu, n) == FLAGS_OFFSET as usize
        && offset_of!(Cpu, z) == FLAGS_OFFSET as usize + 1
        && offset_of!(Cpu, c) == FLAGS_OFFSET as usize + 2
        && offset_of!(Cpu, v) == FLAGS_OFFSET as usize + 3
);

/// The version of the JIT's part of the C ABI.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_jit_abi_version() -> u32 {
    15
}

/// `Ios32JitFetch`: the record at a guest address, or null, and in `*follows` whether the
/// instruction after it is fallen into from it: whether the straight line goes on. The record is
/// read before the next call and not kept.
pub type Ios32JitFetch = unsafe extern "C" fn(ctx: *mut c_void, pc: u32, follows: *mut u32) -> *const Record;

/// `Ios32JitWords`: a block's words, lent for the length of the call.
pub type Ios32JitWords = unsafe extern "C" fn(ctx: *mut c_void, words: *const u32, count: usize);

/// The straight line from an address of the host's code map, as the emitter reads one: a record,
/// and the one after it for as long as the host says the line goes on.
#[derive(Clone)]
struct Fetched {
    fetch: Ios32JitFetch,
    ctx: *mut c_void,
    /// Where the next record is, if the line goes on.
    next: Option<u32>,
}

impl Iterator for Fetched {
    type Item = Record;

    fn next(&mut self) -> Option<Record> {
        let pc = self.next.take()?;
        let mut follows = 0u32;
        // SAFETY: by the contract of the function that made this, `fetch` may be called with `ctx`
        // for the length of that call, and answers null or a record readable until the next call.
        // A record has no alignment.
        let rec = unsafe { (self.fetch)(self.ctx, pc, &mut follows).as_ref().copied() }?;
        if follows != 0 {
            self.next = Some(pc.wrapping_add(u32::from(rec.size)));
        }
        Some(rec)
    }
}

/// `Ios32JitBlock`: what a block came to.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ios32JitBlock {
    /// Records in the block. Nought is no block, and no words.
    pub records: u32,
    /// Of its words, the loads of the guest's registers on the loop's entry.
    pub loads: u32,
    /// And their stores on the way back to the loop.
    pub stores: u32,
    /// The opcode's number in the record that ended the block because the emitter would not take
    /// it, or `IOS32_JIT_NOTHING_DECLINED`.
    pub declined: u16,
    /// Why, as `ios32_jit_refusal` names it; `IOS32_JIT_NOTHING_DECLINED` with no such record.
    pub reason: u16,
    /// Where the block goes round inside itself, if it does: which of its words a turn begins
    /// at, and which is the branch back to it. Both nought where it does not.
    pub round_top: u16,
    pub round_back: u16,
    /// Which of its words the block is entered at by whoever has asked that what is left of
    /// the slice is enough for its records, and which by a link, which asks that itself.
    pub entry: u16,
    pub linked: u16,
    /// How many ways out it has that a link may be written over.
    pub links: u16,
}

// `IOS32_JIT_BY_VALUE`, `IOS32_JIT_NOT_ENTERED` and `IOS32_JIT_SEE_WAY`, which the header says
// in numbers.
const _: () =
    assert!(ios32_jit::BY_VALUE == 1 << 32 && ios32_jit::NOT_ENTERED == 1 << 33 && ios32_jit::SEE_WAY == 1 << 34);
// And the two a block of a JIT's answers under beside the first, where it asked the JIT's
// table of arrivals: `IOS32_JIT_PROBED` and `IOS32_JIT_PROBE_HIT`.
const _: () = assert!(ios32_jit::PROBED == 1 << 35 && ios32_jit::PROBE_HIT == 1 << 36);

/// `IOS32_JIT_NOTHING_DECLINED`: no opcode's number and no reason's.
pub const NOTHING_DECLINED: u16 = 0xFFFF;

const _: () = assert!(COUNT < NOTHING_DECLINED as usize && Refused::ALL.len() < NOTHING_DECLINED as usize);

impl From<Emitted> for Ios32JitBlock {
    fn from(emitted: Emitted) -> Ios32JitBlock {
        let (declined, reason) = match emitted.declined {
            Some((op, why)) => (op, why as u16),
            None => (NOTHING_DECLINED, NOTHING_DECLINED),
        };
        let (round_top, round_back) = emitted.round.map_or((0, 0), |round| (round.top, round.back));
        let links = emitted.layout.leaves.iter().flatten().filter(|leave| leave.branch.is_some()).count();
        Ios32JitBlock {
            records: emitted.records,
            loads: emitted.loads,
            stores: emitted.stores,
            declined,
            reason,
            round_top,
            round_back,
            entry: emitted.layout.entry,
            linked: emitted.layout.linked,
            links: u16::try_from(links).unwrap_or(u16::MAX),
        }
    }
}

/// The block that begins at `pc`: its words handed to `words` once, if there is a block, and what
/// it came to. `mutation` is nought, or the number of a mistake of `ios32_jit_mutation`'s list for
/// the emitter to commit.
///
/// # Safety
///
/// `fetch` and `words` may be called with their contexts for the length of this call. `fetch`
/// answers null or a pointer to sixteen readable bytes that stay as they are until it is called
/// again, and writes a word through `follows`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_emit(
    fetch: Ios32JitFetch,
    fetch_ctx: *mut c_void,
    pc: u32,
    mutation: u32,
    words: Ios32JitWords,
    words_ctx: *mut c_void,
) -> Ios32JitBlock {
    let line = Fetched { fetch, ctx: fetch_ctx, next: Some(pc) };
    let hand_over = |emitted: Emitted, made: &[u32]| {
        if emitted.records != 0 {
            // SAFETY: the contract above; the slice is this call's own.
            unsafe { words(words_ctx, made.as_ptr(), made.len()) };
        }
        Ios32JitBlock::from(emitted)
    };
    match Mutation::from_number(mutation) {
        None => {
            let mut emitter = Emitter::new();
            let emitted = emitter.block(line, pc, 0, Turns::Inside);
            hand_over(emitted, emitter.words())
        }
        mutation @ Some(_) => {
            let mut emitter = Emitter::mutated_by(mutation);
            let emitted = emitter.block(line, pc, 0, Turns::Inside);
            hand_over(emitted, emitter.words())
        }
    }
}

/// Whether the emitter takes an opcode at all, by its number: what the coverage reports count.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_jit_implemented(op: u16) -> u32 {
    u32::from(ios32_ir::Op::from_u16(op).is_some_and(ios32_jit::implemented))
}

/// Copies as much of `text` as there is room for and says how long it is.
///
/// # Safety
///
/// `out` is null or names `cap` writable bytes.
unsafe fn say(text: &str, out: *mut u8, cap: usize) -> usize {
    if !out.is_null() {
        // SAFETY: `out` is not null, so by the contract above it names `cap` writable bytes, of
        // which no more are written; `text` is this library's and cannot overlap the caller's.
        unsafe { core::ptr::copy_nonoverlapping(text.as_ptr(), out, text.len().min(cap)) };
    }
    text.len()
}

/// The name `--mutate` takes for the mistake of a number, from one; nought for a number past the
/// list, which is how the list's end is found.
///
/// # Safety
///
/// `out` is null or names `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_mutation(number: u32, out: *mut u8, cap: usize) -> usize {
    // SAFETY: the contract above is `say`'s.
    Mutation::from_number(number).map_or(0, |mutation| unsafe { say(mutation.name(), out, cap) })
}

/// Why a record was refused, in words, by `Ios32JitBlock::reason`; nought for a number that is no
/// reason's.
///
/// # Safety
///
/// `out` is null or names `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_refusal(reason: u16, out: *mut u8, cap: usize) -> usize {
    // SAFETY: the contract above is `say`'s.
    Refused::ALL.get(usize::from(reason)).map_or(0, |why| unsafe { say(why.text(), out, cap) })
}

/// Why an instruction of a JIT's slice was walked by the interpreter, in words, by its number in
/// `Ios32JitStats::walked_by`; nought for a number that is no cause's. The first
/// `IOS32_JIT_WALKED_OF_A_RECORD` are of the record walked, and the rest of the walk.
///
/// # Safety
///
/// `out` is null or names `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_walked(cause: u32, out: *mut u8, cap: usize) -> usize {
    let cause = usize::try_from(cause).ok().and_then(|number| Cause::ALL.get(number));
    // SAFETY: the contract above is `say`'s.
    cause.map_or(0, |cause| unsafe { say(cause.text(), out, cap) })
}

// `IOS32_JIT_WALKED_OF_A_RECORD`, which the header says in a number.
const _: () = assert!(ios32_jit::OF_A_RECORD == 8);

/// `Ios32JitFormat`: what the emitter assumes of the state it writes and what limits it keeps, for
/// the C++ to hold against its own.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ios32JitFormat {
    /// Where the four flag bytes are in the state, N first.
    pub flags_offset: u32,
    /// The most records a block takes.
    pub max_records: u32,
    /// A block takes no further record once its body is this many words.
    pub max_words: u32,
    /// How many opcodes there are, and how many of them the emitter takes.
    pub opcodes: u32,
    pub implemented: u32,
}

/// The emitter's assumptions and limits.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_jit_format() -> Ios32JitFormat {
    let implemented = (0..=u16::MAX).filter(|&op| ios32_jit_implemented(op) != 0).count();
    Ios32JitFormat {
        flags_offset: FLAGS_OFFSET,
        max_records: MAX_RECORDS,
        max_words: u32::try_from(MAX_WORDS).unwrap_or(u32::MAX),
        opcodes: u32::try_from(COUNT).unwrap_or(u32::MAX),
        implemented: u32::try_from(implemented).unwrap_or(u32::MAX),
    }
}

// ---- the JIT that runs

/// `Ios32JitHost`: what the JIT asks of the C++ that owns it.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Ios32JitHost {
    pub ctx: *mut c_void,
    /// Copies a block's words into executable memory and answers where, or null with no room.
    /// The copy is the host's to make: this library never writes what it runs.
    pub install: unsafe extern "C" fn(ctx: *mut c_void, words: *const u32, count: usize) -> *const c_void,
    /// Writes `word` over the word at `at`, which is a word of a block this host installed,
    /// the way it writes a block, and answers whether it did: nought where it would not.
    /// Both words are a `b`.
    pub patch: unsafe extern "C" fn(ctx: *mut c_void, at: *const c_void, word: u32) -> u32,
}

// SAFETY: the two are a callback and what it is called with, and by `ios32_jit_new`'s contract
// the callback may be called from any thread that calls into the JIT, one call at a time.
unsafe impl Send for Ios32JitHost {}

impl Host for Ios32JitHost {
    fn install(&mut self, words: &[u32], entry: usize) -> Option<(usize, Entry)> {
        if entry >= words.len() {
            return None;
        }
        // SAFETY: by `ios32_jit_new`'s contract the callback may be called with `ctx` for as long
        // as the JIT lives; the slice is this library's and is lent for the call.
        let address = unsafe { (self.install)(self.ctx, words.as_ptr(), words.len()) };
        let start = NonNull::new(address.cast_mut())?;
        // SAFETY: by the same contract a non-null answer is where the host put these words, in
        // memory that stays executable and unmoved while the JIT lives; and the entry is one
        // of them.
        let entry = unsafe { Entry::at(start.cast::<u32>().add(entry).cast()) };
        Some((start.addr().get(), entry))
    }

    fn patch(&mut self, at: usize, word: u32) -> bool {
        // SAFETY: by `ios32_jit_new`'s contract the callback may be called with `ctx` for as long
        // as the JIT lives; the address is one this library was answered by `install`, and
        // is handed back as the number it is.
        unsafe { (self.patch)(self.ctx, core::ptr::without_provenance(at), word) != 0 }
    }
}

/// `Ios32Jit`: a JIT, made by `ios32_jit_new`. The plain one, or the one a mistake was asked of.
pub enum Ios32Jit {
    Plain(Jit<Ios32JitHost, false>),
    Checked(Jit<Ios32JitHost, true>),
}

// What the host is promised: one JIT, handed to every thread of its session.
const _: () = {
    const fn shared<T: Send + Sync>() {}
    shared::<Ios32Jit>();
};

/// `IOS32_JIT_COUNTED`, of `ios32_jit_new`'s flags: the JIT counts what runs in it -- entries,
/// and what the interpreter ran between blocks -- which is what a harness measures by. A
/// session's JIT is made without it: the count of entries is a write on the way into every
/// block, to memory every thread of the session shares.
pub const COUNTED: u32 = 1;

/// `IOS32_JIT_NO_LINKS`, of the same: the JIT links no block to another -- every way out of
/// every block goes back to the loop, as it is made to. What a JIT that links is compared with.
pub const NO_LINKS: u32 = 2;

/// A JIT over `host`, which is copied. `mutation` is as `ios32_jit_emit` takes it, and `flags`
/// is nought or `IOS32_JIT_COUNTED`; a mutated JIT is always a counted one. Freed with
/// `ios32_jit_free`.
///
/// # Safety
///
/// `host` is a live `Ios32JitHost` whose callback may be called with its `ctx`, from any thread
/// that calls into the JIT and by one of them at a time, until the JIT is freed; `install`
/// answers null or the address of the words it was handed, copied into memory that is
/// executable, for every thread, and stays where it is that long.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_new(host: *const Ios32JitHost, mutation: u32, flags: u32) -> *mut Ios32Jit {
    // SAFETY: the contract above.
    let Some(&host) = (unsafe { host.as_ref() }) else { return core::ptr::null_mut() };
    let links = flags & NO_LINKS == 0;
    Box::into_raw(Box::new(match (Mutation::from_number(mutation), flags & COUNTED != 0, links) {
        (None, true, true) => Ios32Jit::Plain(Jit::new(host)),
        (None, true, false) => Ios32Jit::Plain(Jit::new(host).without_links()),
        (None, false, true) => Ios32Jit::Plain(Jit::new(host).uncounted()),
        (None, false, false) => Ios32Jit::Plain(Jit::new(host).uncounted().without_links()),
        (mutation @ Some(_), _, true) => Ios32Jit::Checked(Jit::mutated_by(host, mutation)),
        (mutation @ Some(_), _, false) => Ios32Jit::Checked(Jit::mutated_by(host, mutation).without_links()),
    }))
}

/// Frees a JIT. The code it had installed is the host's to unmap.
///
/// # Safety
///
/// `jit` is null or came from `ios32_jit_new`, no thread is in a call that was handed it, and it
/// is not used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_free(jit: *mut Ios32Jit) {
    if !jit.is_null() {
        // SAFETY: the contract above: it is the box `ios32_jit_new` leaked.
        drop(unsafe { Box::from_raw(jit) });
    }
}

/// A slice of an interpreter, run where `ios32_interpreter_run` would have run it, with compiled
/// blocks for the straight lines the emitter takes: until something stops it or `max_steps`
/// instructions have run. Answers what `ios32_interpreter_run` answers, an `ios32::StopReason`
/// or `IOS32_RUN_FAULT` for a guest access of the interpreter's own that faulted, at the pc and
/// after the count of instructions that would have answered it.
///
/// A guest fault inside a block does not come back here: the host's handler jumps out over this
/// frame, which owns nothing, and the host asks `ios32_jit_recover` what the state was.
///
/// # Safety
///
/// `jit` is a live JIT, which any number of threads may be in at once; `cx` is as
/// `ios32_interpreter_run` takes it, the calling thread's alone, with no check hung on it, and
/// every block of the JIT was and will be emitted for its layout, from tables of records that
/// stay where they are until the JIT is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_run(jit: *const Ios32Jit, cx: *mut Interpreter, max_steps: u64) -> u32 {
    // SAFETY: the contract above.
    stop_code(match unsafe { jit.as_ref() } {
        // SAFETY: the contract above is `Jit::run`'s.
        Some(Ios32Jit::Plain(jit)) => unsafe { jit.run(cx, max_steps) },
        // SAFETY: likewise.
        Some(Ios32Jit::Checked(jit)) => unsafe { jit.run(cx, max_steps) },
        // SAFETY: with no JIT the slice is the interpreter's, by its own contract.
        None => unsafe { ios32_interpreter::run_loop::<false>(cx, max_steps) },
    })
}

/// The process's two switches as they stand, said to a JIT by whoever threw one: `watch_armed`
/// not nought where a memory watch is armed, `null_page` not nought where the guest asked for
/// the fault of a load from its null page. The JIT undoes its links and the turns of its
/// blocks that go round where a watch is armed, and forgets what it compiled where the null
/// page's switch is not as its blocks were made for: so that a thread going from block to
/// block, or round inside one, comes back to the loop, which asks both on its way to a block.
///
/// # Safety
///
/// `jit` is null or a live JIT.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_switched(jit: *const Ios32Jit, watch_armed: u32, null_page: u32) {
    // SAFETY: the contract above.
    match unsafe { jit.as_ref() } {
        Some(Ios32Jit::Plain(jit)) => jit.switched(watch_armed != 0, null_page != 0),
        Some(Ios32Jit::Checked(jit)) => jit.switched(watch_armed != 0, null_page != 0),
        None => {}
    }
}

/// An image's map has given up the `span` bytes of addresses from `lo`, where it had verified
/// records: an arrival there is the host's to answer from now on. The JIT undoes what stood
/// for an arrival there, and makes none there again.
///
/// # Safety
///
/// `jit` is null or a live JIT.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_given_up(jit: *const Ios32Jit, lo: u32, span: u32) {
    // SAFETY: the contract above.
    match unsafe { jit.as_ref() } {
        Some(Ios32Jit::Plain(jit)) => jit.given_up(lo, span),
        Some(Ios32Jit::Checked(jit)) => jit.given_up(lo, span),
        None => {}
    }
}

/// `Ios32JitFault`: the host's registers where a guest access of a block faulted, as its fault
/// handler found them in the thread's state.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Ios32JitFault {
    /// The address of the instruction that faulted.
    pub pc: u64,
    /// x0 to x28.
    pub x: [u64; 29],
    /// The processor's state word, of which bits 31 to 28 are N, Z, C and V.
    pub cpsr: u32,
}

impl From<&Ios32JitFault> for Frame {
    fn from(fault: &Ios32JitFault) -> Frame {
        let flag = |bit: u32| fault.cpsr & (1 << bit) != 0;
        Frame {
            pc: usize::try_from(fault.pc).unwrap_or(usize::MAX),
            x: fault.x,
            nzcv: [flag(31), flag(30), flag(29), flag(28)],
        }
    }
}

/// `IOS32_JIT_RECOVERED_RAN`: the record that faulted in a block ran when the interpreter ran
/// it, and the pc is past it.
pub const RECOVERED_RAN: u32 = 0x200;
/// `IOS32_JIT_NOT_RECOVERED`: no block makes a guest access at the address; nothing was changed.
pub const NOT_RECOVERED: u32 = 0x201;

/// A fault inside a block, landed: the guest's registers, flags and pc put back as the record
/// that faulted began with them, the records of the block before it counted, and that one record
/// run by the interpreter -- which faults again, as the interpreter faults. Answers what
/// `ios32_jit_run` answers for the stop that came to, which is `IOS32_RUN_FAULT` unless the fault
/// has gone; `IOS32_JIT_RECOVERED_RAN` if the record ran this time; or `IOS32_JIT_NOT_RECOVERED`
/// for an address that is no guest access of a block's, with nothing changed.
///
/// # Safety
///
/// `jit` and `cx` are as `ios32_jit_run` takes them, and that call is the one the fault left;
/// `fault` is what the handler kept of it, and nothing has run on `cx` since.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_recover(
    jit: *const Ios32Jit,
    cx: *mut Interpreter,
    fault: *const Ios32JitFault,
) -> u32 {
    // SAFETY: the contract above.
    let Some(frame) = (unsafe { fault.as_ref() }).map(Frame::from) else { return NOT_RECOVERED };
    // SAFETY: the contract above.
    let recovered = match unsafe { jit.as_ref() } {
        // SAFETY: the contract above is `Jit::recover`'s.
        Some(Ios32Jit::Plain(jit)) => unsafe { jit.recover(cx, &frame) },
        // SAFETY: likewise.
        Some(Ios32Jit::Checked(jit)) => unsafe { jit.recover(cx, &frame) },
        None => Recovered::NotABlocks,
    };
    match recovered {
        Recovered::Stopped(stop) => stop_code(stop),
        Recovered::Ran => RECOVERED_RAN,
        Recovered::NotABlocks => NOT_RECOVERED,
    }
}

/// `Ios32JitStats`: what a JIT counts. The first five are of what was compiled, `entries` and
/// `interpreted` of what ran, the `ran_*` four are the compiled counts weighted by how often
/// each block was entered, and `recovered` is the faults inside a block that were put back.
/// From `in_blocks` on is what every JIT says of what its slices ran: the sum of what its
/// interpreters counted, each in its own state, and handed in (`ios32_jit_take`, and the loop
/// itself at the end of a slice of an interpreter that has counted enough).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Ios32JitStats {
    pub blocks: u64,
    pub rounds: u64,
    pub records: u64,
    pub words: u64,
    pub loads: u64,
    pub stores: u64,
    pub emit_ns: u64,
    pub entries: u64,
    pub interpreted: u64,
    pub ran_words: u64,
    pub ran_loads: u64,
    pub ran_stores: u64,
    pub ran_records: u64,
    pub recovered: u64,
    pub in_blocks: u64,
    pub walked: u64,
    pub slices: u64,
    pub entered: u64,
    pub fallen_into: u64,
    pub turns: u64,
    pub turns_cut: u64,
    pub walks: u64,
    pub walks_arrived: u64,
    pub walked_by: [u64; TALLY_WALKED],
    pub host_arrivals: u64,
    pub imports_answered: u64,
    pub import_stops: u64,
    /// Of the blocks entered, those entered by a link; the links made since the JIT was; and
    /// of those, the ones undone since.
    pub linked: u64,
    pub links: u64,
    pub unlinked: u64,
    /// Of the blocks arrived at, those whose arrival the table of arrivals answered: the loop read
    /// a door there and made no arrival.
    pub tabled: u64,
    /// How often a door was shown in the table of arrivals since the JIT was, and how many
    /// slots that table has.
    pub doors: u64,
    pub door_slots: u64,
    /// Of the blocks entered, those entered from another block's way out by a register's value,
    /// which found the block in the table of arrivals: they are not among the linked here.
    pub probed: u64,
    /// How often a way out by a register's value asked the table of arrivals and came back to the
    /// loop: nothing was shown there for that interpreter, or the block shown was not to be
    /// entered.
    pub probes_missed: u64,
    /// How often the loop's lookup of the cache in front of the blocks missed and asked behind it,
    /// under the JIT's lock; of those, how often it found something made of the record there; and
    /// how many slots the cache has.
    pub missed: u64,
    pub found_behind: u64,
    pub cache_slots: u64,
}

impl Ios32Jit {
    fn stats(&self) -> Stats {
        match self {
            Ios32Jit::Plain(jit) => jit.stats(),
            Ios32Jit::Checked(jit) => jit.stats(),
        }
    }

    fn holding(&self) -> Holding {
        match self {
            Ios32Jit::Plain(jit) => jit.holding(),
            Ios32Jit::Checked(jit) => jit.holding(),
        }
    }

    fn declined(&self) -> Box<[u64]> {
        match self {
            Ios32Jit::Plain(jit) => jit.declined(),
            Ios32Jit::Checked(jit) => jit.declined(),
        }
    }

    fn reasons(&self) -> Box<[u64]> {
        match self {
            Ios32Jit::Plain(jit) => jit.reasons(),
            Ios32Jit::Checked(jit) => jit.reasons(),
        }
    }
}

/// The counts.
///
/// # Safety
///
/// `jit` is null or a live JIT.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_stats(jit: *const Ios32Jit) -> Ios32JitStats {
    // SAFETY: the contract above.
    let Some(jit) = (unsafe { jit.as_ref() }) else { return Ios32JitStats::default() };
    let Stats {
        blocks,
        rounds,
        records,
        words,
        loads,
        stores,
        emit_ns,
        entries,
        interpreted,
        ran_words,
        ran_loads,
        ran_stores,
        ran_records,
        recovered,
        in_blocks,
        walked,
        slices,
        entered,
        fallen_into,
        turns,
        turns_cut,
        walks,
        walks_arrived,
        walked_by,
        host_arrivals,
        imports_answered,
        import_stops,
        linked,
        links,
        unlinked,
        tabled,
        doors,
        door_slots,
        probed,
        probes_missed,
        missed,
        found_behind,
        cache_slots,
    } = jit.stats();
    Ios32JitStats {
        blocks,
        rounds,
        records,
        words,
        loads,
        stores,
        emit_ns,
        entries,
        interpreted,
        ran_words,
        ran_loads,
        ran_stores,
        ran_records,
        recovered,
        in_blocks,
        walked,
        slices,
        entered,
        fallen_into,
        turns,
        turns_cut,
        walks,
        walks_arrived,
        walked_by,
        host_arrivals,
        imports_answered,
        import_stops,
        linked,
        links,
        unlinked,
        tabled,
        doors,
        door_slots,
        probed,
        probes_missed,
        missed,
        found_behind,
        cache_slots,
    }
}

/// `Ios32JitHolding`: what a JIT holds of the process's memory beside its code, by part, in bytes
/// (`ios32_jit::Holding`): the two tables of slots by their pages written and what they span or
/// asked of the allocator, the boxes by their count and the bytes of one, the rest by capacity.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Ios32JitHolding {
    pub cache_written: u64,
    pub cache_span: u64,
    pub arrivals_written: u64,
    pub arrivals_asked: u64,
    pub made: u64,
    pub made_each: u64,
    pub tails: u64,
    pub tail_each: u64,
    pub by_key: u64,
    pub installed: u64,
    pub lines: u64,
    pub links: u64,
    pub lists: u64,
}

/// What the JIT holds of the process's memory beside its code, by part: worked out from its
/// structures under its lock, from any thread, and counted nowhere on the way from block to block.
///
/// # Safety
///
/// `jit` is null or a live JIT.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_holding(jit: *const Ios32Jit) -> Ios32JitHolding {
    // SAFETY: the contract above.
    let Some(jit) = (unsafe { jit.as_ref() }) else { return Ios32JitHolding::default() };
    let Holding {
        cache_written,
        cache_span,
        arrivals_written,
        arrivals_asked,
        made,
        made_each,
        tails,
        tail_each,
        by_key,
        installed,
        lines,
        links,
        lists,
    } = jit.holding();
    Ios32JitHolding {
        cache_written,
        cache_span,
        arrivals_written,
        arrivals_asked,
        made,
        made_each,
        tails,
        tail_each,
        by_key,
        installed,
        lines,
        links,
        lists,
    }
}

/// Adds what `tally` has of this JIT's slices -- what one interpreter counted, or several
/// summed -- to what the JIT says of itself, and clears it but for a slice it has open.
///
/// # Safety
///
/// `jit` is null or a live JIT, and `tally` null or a tally nothing else is writing.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_take(jit: *const Ios32Jit, tally: *mut Tally) {
    // SAFETY: the contract above.
    let Some(tally) = (unsafe { tally.as_mut() }) else { return };
    // SAFETY: the contract above.
    match unsafe { jit.as_ref() } {
        Some(Ios32Jit::Plain(jit)) => jit.take(tally),
        Some(Ios32Jit::Checked(jit)) => jit.take(tally),
        None => {}
    }
}

/// Copies `counts` out as far as there is room and says how many there are.
///
/// # Safety
///
/// `out` is null or names room for `cap` counts.
unsafe fn give(counts: &[u64], out: *mut u64, cap: usize) -> usize {
    if !out.is_null() {
        // SAFETY: `out` is not null, so by the contract above it has room for `cap` counts, and no
        // more are copied; it is the caller's buffer, which this library's memory cannot overlap.
        unsafe { core::ptr::copy_nonoverlapping(counts.as_ptr(), out, counts.len().min(cap)) };
    }
    counts.len()
}

/// How many blocks each opcode ended by being declined, at the opcode's number: copied as far as
/// there is room, and how many opcodes there are.
///
/// # Safety
///
/// `jit` is null or a live JIT; `out` is null or names room for `cap` counts.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_declined(jit: *const Ios32Jit, out: *mut u64, cap: usize) -> usize {
    // SAFETY: the contract above, which is also `give`'s.
    unsafe { jit.as_ref() }.map_or(0, |jit| unsafe { give(&jit.declined(), out, cap) })
}

/// The same by the reason, at `ios32_jit_refusal`'s number.
///
/// # Safety
///
/// `jit` is null or a live JIT; `out` is null or names room for `cap` counts.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_reasons(jit: *const Ios32Jit, out: *mut u64, cap: usize) -> usize {
    // SAFETY: the contract above, which is also `give`'s.
    unsafe { jit.as_ref() }.map_or(0, |jit| unsafe { give(&jit.reasons(), out, cap) })
}

/// Forgets what ran -- the entries, what was interpreted and what the interpreters handed in --
/// and keeps what was compiled. What an interpreter has counted and not handed in is its own.
///
/// # Safety
///
/// `jit` is null or a live JIT.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_jit_reset_run_stats(jit: *const Ios32Jit) {
    // SAFETY: the contract above.
    match unsafe { jit.as_ref() } {
        Some(Ios32Jit::Plain(jit)) => jit.reset_run_stats(),
        Some(Ios32Jit::Checked(jit)) => jit.reset_run_stats(),
        None => {}
    }
}

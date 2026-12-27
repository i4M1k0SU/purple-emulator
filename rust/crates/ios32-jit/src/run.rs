//! The JIT that runs: the interpreter's loop with one more way to run a straight line.
//!
//! A slice the interpreter would run in its plain loop may run here instead, and ends as that
//! one would: the same stop, at the same pc, after the same count of instructions, with the
//! same registers. What makes that so is that nothing of the interpreter is written again.
//! Wherever the pc arrives from anywhere but the record before it, the arrival is the
//! interpreter's own (`ios32_interpreter::arrive`): the sentinel, an import's stub, a trap and
//! the imports answered in the loop, a stand-in, code lowered where the guest arrived, a record
//! nobody has verified, an address with no code. What comes back is a record, and from a record
//! there is a straight line. If a block was made of the line from there and what is left of the
//! slice is enough for all of it, the block runs -- every record of it, counted as the
//! interpreter counts them. Otherwise the interpreter's own loop walks the line from that record
//! (`ios32_interpreter::walk_line`), to the end of what the emitter declines or of the slice,
//! and every stop and every fault in there is its own.
//!
//! A block is never entered with less of the slice left than it runs, so a slice ends between
//! two instructions the interpreter's would end between, and a block ends nowhere a slice of
//! the interpreter's cannot (see `emit`). After a block the loop does what the interpreter does
//! after the record that ended it: the set a branch named is noted for the next arrival, and the
//! address after the block is fallen into, not arrived at, where the line goes on.
//!
//! A block counts itself. The loop hands it what is left of the slice and is handed that back
//! less what the block ran, beside where the guest goes next ([`Answer`]); the state's count
//! of instructions and of the compares answered with their branch the block has added to in
//! its own words. So the loop asks one thing of a block before it enters it -- that what is
//! left is enough for its records -- and nothing after.
//!
//! Blocks go to each other. A block's way out to an address is a branch of one word, which
//! as made goes to the words after it and back here. Where the loop goes on from such a way
//! out to a block, it has the host write a branch to that block over the word
//! ([`Jit::link`], [`Host::patch`]), and the next thread to leave by it goes to the block
//! with no loop between. So the block that comes back is not the one the loop entered, and
//! what the loop does after a block it reads off what the block answers: where the JIT keeps
//! the way out it left by ([`Way`]), with the address, the set the branch names and whether
//! the line goes on there. A link stands for what the loop would have done, every time and
//! for every thread of the session, or it is not made:
//!
//! - the line going on from the block to the record after it, which is no arrival and asks
//!   nothing; or an arrival that is the loop's own, at the address the branch names, in the
//!   set it names, on a verified record of the image the block itself is of, which no
//!   interpreter that has run a slice here has a stub or a stand-in at ([`Jit::seen_anew`]);
//! - what the loop asks before it enters a block, which the block asks itself where a link
//!   enters it: that what is left is enough for its records, and of a block that asks FPSCR
//!   that too. Where it is not to be entered it has changed nothing, and answers the way out
//!   the block before left by, as if that had not been linked: the loop arrives or falls
//!   as it always did, and the slice ends where it ended;
//! - and what the loop asks of the process on its way to every block, the memory watch and
//!   the null page's switch, which a thread among linked blocks does not come to ask. So
//!   whoever throws either has every link undone ([`Jit::switched`], and the loop itself
//!   where it finds a watch armed): each word is written back as it was made, and each
//!   thread comes back to the loop at the end of the block it is in.
//!
//! A link is one word, a `b` written over a `b`, which is what may be written while another
//! thread is executing it: see `core/include/ios32/jit_host.h`. Nothing else of a block is
//! ever changed, and no link is undone for code's sake: nothing compiled is freed.
//!
//! A way out by what a register holds -- a return, a call through a pointer -- has no address
//! a link could be made to. What it comes to is kept another way: the JIT has a table of the
//! arrivals it has an answer for, by the address and the instruction set
//! ([`crate::arrivals`]). An answer is put there by the loop, when an arrival it made the long
//! way has answered a record a block is made of and the arrival there is the loop's own for
//! every interpreter that has run a slice here ([`Jit::arrived`]): the same question a link
//! asks ([`loops_own`]). The loop asks the table before it makes an arrival
//! ([`Jit::tabled`]), and where it answers makes none; and a block asks it in its own words
//! at such a way out (`emit`), and where it answers goes on into the block found, entered
//! as a link enters it, with no loop between. Either follows an answer only where its record
//! is of the image the interpreter has cached, since the arrival reads that image's map and
//! no other. What a link is to the two switches, the table is: whoever throws one has it
//! emptied, or has its one cell name a table with nothing in it, so that a thread going
//! from block to block by what it finds there comes back to the loop at the end of the
//! block it is in ([`Jit::switched`]). And an interpreter of a kind not seen, or an image's
//! map that gives an address up, has every answer taken out, to be put back where the
//! question still says yes.
//!
//! A block whose last record branches to its own first goes round inside itself, where the
//! arrival that branch would make is one this loop would take itself and answer with the same
//! record: asked when the block is made, of the state it is made for
//! (`ios32_interpreter::Place::is_its_own_arrival`), since an image's map and a record once
//! verified do not change and an interpreter's table of stand-ins is whole before its first
//! run. Before each turn the block asks what the loop would have asked, in the same words:
//! whether what is left is enough for its records. Where it is not it leaves for its own
//! first record, and the loop arrives there, finds the block too long and has the
//! interpreter run the slice out, as it always did. What a turn does not ask is what the
//! loop asks on its way to a block of the process's two switches. (Nothing a block runs
//! arms a watch or throws the null page's switch: it is another thread's doing.) So the
//! turn's branch back is one word of the block, a `b` like a link, and the undoing of the
//! links undoes it: written over with a branch to where the block leaves
//! (`Ledger::turn_each`), the block leaves for its own first record at the end of the turn
//! it is in, and at the end of every turn until it is written back.
//!
//! What the host is asked for is in [`Host`]: somewhere executable to put a block's words, and
//! one word of them written over. This side never maps memory, never writes into what it
//! runs, and never sees the code buffer but as the address of a block it may call and of a
//! word it asks the host to write.
//!
//! A block that holds floating-point arithmetic may answer that it was not entered: FPSCR had
//! a length or a stride set, under which one such record is several instructions, or a mode
//! that is not the one NEON's float arithmetic runs under, and the block asked before it changed
//! anything (see `emit`). Its records are then walked, as those
//! of a block longer than what is left of the slice are, and counted under a cause of their
//! own. The answer is read where a block's answer is already known to be no address, so a
//! block that leaves for an address pays nothing for it.
//!
//! A guest fault inside a block is a real fault -- compiled code touches guest memory with no
//! bounds check, the window is the check -- and the host lands it by jumping out, over this
//! loop's frame. So [`Jit::run`] owns nothing: every `Vec`, the map and the emitter are the
//! `Jit`'s, which the host holds, and no local with a destructor is alive across the call of a
//! block or of the interpreter -- the JIT's lock least of all, which is held where a block is
//! compiled or looked up behind the cache and let go before anything of the guest's runs.
//!
//! One JIT is a session's: every guest thread and every callback into guest code runs its
//! slices here, at once, each over an interpreter's state of its own. So [`Jit::run`] takes the
//! JIT shared. On the way from block to block a thread reads the cache in front, which is
//! atomic words and what they name ([`crate::blocks`]); what it did not find there it compiles
//! under the lock, or finds that another thread has while it waited. A block's words are where
//! they run, and the instruction cache told, before the host answers their address, and the
//! slot names the block after that: no thread can come to a block that is not whole, by the
//! loop or by a link, which is made to a block that is in the table. Nothing compiled is
//! moved or freed while the JIT lives, so a thread that read a slot a moment before it was
//! given to another record still has a block it may run.
//!
//! Where it lands the guest's registers are still the host's, and the host has kept those
//! ([`Frame`]). [`Jit::recover`] puts the fault back to the start of the record it was in --
//! the registers the block had written by then, the flags, the pc, the count of the records
//! before it -- and has the interpreter run that one record, which faults again and this time
//! as the interpreter faults: the registers, the pc of the stop, the address, and whatever the
//! guest's own handler makes of it are the interpreter's, with nothing of them written here.
//!
//! A memory watch armed in the middle of a slice is the interpreter's too. Its loop asks at
//! every store whether one has been armed since the slice began, and a block asks nothing; so
//! the loop asks before it enters a block, and with a watch armed the rest of the slice is not
//! run in blocks. Whoever armed it: something an arrival of this slice ran, or another thread.
//!
//! The fault a guest asked for of a load from its null page is the emitter's: a block made
//! while the switch is on has a guard in front of each such load (see `emit`), and one made
//! while it is off has none. So the JIT's blocks are all of one kind, and the loop asks on its
//! way to every block whether the switch is as it was when they were made. Where it is not,
//! what the table has is dropped -- every record is asked about again, and compiled the other
//! way -- before another block is entered, and the links between the blocks dropped are
//! undone. The blocks dropped stay where they are: a thread in one runs it out and comes
//! back to the loop, and a fault in it is put back as before. A guarded block is right either
//! way, since a guard that fires for nothing is put back to its record and the interpreter
//! runs the load; it is an unguarded one that must not run with the switch on.

#![allow(unsafe_code)]

use core::ffi::c_void;
use core::ptr::NonNull;
use core::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use ios32_interpreter::{Interpreter, Place, Set, Stop, Tally, Walked, arrive, fp_mode, run_loop, walk_line};
use ios32_ir::Record;

use crate::a64::{A64, X};
use crate::arrivals::{Arrivals, Door};
use crate::blocks::{
    Blocks, CACHE_MASK, CHECKED_MASK, Faulted, Holding, Info, Key, Ledger, Made, Placed, Recovery, Stats, Turn,
};
use crate::cache::Guest;
use crate::check::Mutation;
use crate::emit::{A_WAY, Emitted, Emitter, Flags, Leaves, NOT_ENTERED, PROBE_HIT, PROBED, SEE_WAY, Turns};
use crate::form::{ends_a_reservation, implemented, reserves};
use crate::record::unverified;
use crate::tally::{Cause, HAND_IN, OF_A_RECORD, Why};
use crate::ways::{Held, Way};

/// What a block answers: where the guest goes on -- under [`A_WAY`] where the JIT keeps the
/// way out to an address that the block left by, or under [`BY_VALUE`] what a register held --
/// and what is left of the slice, which is what it was handed less the instructions it and
/// every block it went on to by a link ran. Two words, which the host's calling convention
/// hands back in the two registers a block leaves them in.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Answer {
    pub next: u64,
    pub left: u64,
}

/// A compiled block: the address the host installed its words at, as the function it is. It
/// takes the shared state, what is left of the slice and the guest window's base, and
/// answers where the guest goes on and what is left then.
#[derive(Clone, Copy, Debug)]
pub struct Entry(unsafe extern "C" fn(state: *mut Interpreter, left: u64, base: *mut u8) -> Answer);

impl Entry {
    /// The entry at an address the host answered from [`Host::install`].
    ///
    /// # Safety
    ///
    /// `address` is where the host put the words it was just handed, in memory that is executable
    /// and stays so, unmoved, for as long as the entry may be called.
    pub unsafe fn at(address: NonNull<c_void>) -> Entry {
        // SAFETY: a function pointer and a data pointer are the same size and bits on the one
        // host this runs on, and by the contract above the address is a block's first word.
        Entry(unsafe {
            core::mem::transmute::<*mut c_void, unsafe extern "C" fn(*mut Interpreter, u64, *mut u8) -> Answer>(
                address.as_ptr(),
            )
        })
    }

    /// Runs the block.
    ///
    /// # Safety
    ///
    /// `state` is the state the block was emitted for -- the register file is the first thing in
    /// it -- and `base` the guest window's, both the caller's to have written through for the
    /// length of the call; and `left` is no less than the block's records.
    #[inline(always)]
    unsafe fn call(self, state: *mut Interpreter, left: u64, base: *mut u8) -> Answer {
        // SAFETY: the contract above, and `Entry::at`'s.
        unsafe { (self.0)(state, left, base) }
    }
}

/// The record a block begins at, kept with the block for a fault in it.
#[derive(Clone, Copy)]
pub(crate) struct Begun(pub(crate) Place);

// SAFETY: a place is the address of a record in its image's table, and two numbers. The table
// is the session's, which outlives its JIT, and nothing reads it through this but
// `Jit::recover`, under that function's own contract; which thread that is makes no difference.
unsafe impl Send for Begun {}

/// What the loop asks of the host.
pub trait Host {
    /// Puts a block's words where they can be run and answers where they begin and, as the
    /// function the loop calls, the word `entry` of them; or `None` when there is no room
    /// left. The words are where the address says, for every thread, before it is answered,
    /// and none of them is changed afterwards but by [`Host::patch`]. Called with the JIT's
    /// lock held, by whichever thread came to a record nothing was made of yet.
    fn install(&mut self, words: &[u32], entry: usize) -> Option<(usize, Entry)>;

    /// Writes one word over a word of a block it installed, at the host's address `at`, and
    /// answers whether it did. Both words are a `b`: a thread that is running the block
    /// meanwhile runs the one or the other. The host writes it the way it writes a block,
    /// and has told the instruction cache before it answers. Called with the JIT's lock held.
    fn patch(&mut self, at: usize, word: u32) -> bool;
}

/// The host's registers where a guest access of a block faulted, as the host's fault handler
/// found them: what [`Jit::recover`] reads the guest's out of.
#[derive(Clone, Copy, Debug)]
pub struct Frame {
    /// The address of the word that faulted.
    pub pc: usize,
    /// x0 to x28. A block keeps the guest's registers in some of x6 to x28, and what is left
    /// of the slice in x1.
    pub x: [u64; 29],
    /// The four flags: N, Z, C and V.
    pub nzcv: [bool; 4],
}

/// What became of a fault inside a block.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Recovered {
    /// The state was put back to the start of the record that faulted, and the interpreter ran
    /// the record and stopped as a run stops: at the fault, in its own way.
    Stopped(Stop),
    /// The state was put back, and this time the record ran: the pc is past it.
    Ran,
    /// No block makes a guest access at that address. Nothing was changed.
    NotABlocks,
}

/// What the loop keeps in the frame of [`Jit::run`], read and written where it lies: the loop
/// has the whole of the interpreter's in it, and a value held in a register across that is a
/// register the interpreter's straight line no longer has.
///
/// Of a walk, across it: the record it began at and why it is the interpreter's -- where that
/// is kept -- for the count of what it walked. And of the last arrival: what was left of the
/// slice when it answered. Nothing is left of a slice twice, and a block or a walk takes some
/// of it, so a walk begun with exactly that much left is one the loop arrived at, and any
/// other is one it fell into: which says how the loop came to a walk with no register held
/// for it from the arrival to the walk.
///
/// And of the block before: the way out it left by, if that was to an address and by a branch
/// a link may be written over -- for the block or the walk the loop comes to next, which is
/// where a link is made. Any other time it is the JIT's own way out that is none
/// (`Jit::no_way`).
///
/// And of an arrival the loop makes, across it: the address it asked the table of arrivals
/// about and was not answered. An arrival that answers a record at that address is one
/// whose door the table may show; one that came back somewhere else -- a stub taken, an
/// import answered, a stand-in -- is not.
struct Kept {
    at: *const Record,
    why: *const Why,
    left_at_arrival: u64,
    from: *const Way,
    asked: u32,
}

/// How many kinds of interpreter a JIT keeps apart, by where their arrivals are the host's to
/// answer: with more than these it makes no link.
const KINDS: usize = 4;

/// The kinds of interpreter that have run a slice in a JIT, as a slice asks on its way in
/// whether its own is one of them: with no lock, each kind three words written once, before
/// the count that says they are there.
struct Seen {
    kinds: AtomicUsize,
    of: [[AtomicU64; 3]; KINDS],
}

impl Seen {
    const fn new() -> Seen {
        Seen { kinds: AtomicUsize::new(0), of: [const { [const { AtomicU64::new(0) }; 3] }; KINDS] }
    }

    /// Whether `kind` is one of them. With more kinds than are kept apart every kind is: no
    /// link is made any more, and there is nothing to ask for.
    ///
    /// Asked as every slice begins, by every JIT, so the first kind is asked first and in
    /// so many words: a session's interpreters are nearly always of one kind, and a slice of
    /// a guest that lives in its imports is a few dozen instructions long.
    #[inline(always)]
    fn has(&self, kind: [u64; 3]) -> bool {
        let [first, ..] = &self.of;
        let [a, b, c] = kind;
        let [x, y, z] = first;
        if self.kinds.load(Ordering::Acquire) != 0
            && x.load(Ordering::Relaxed) == a
            && y.load(Ordering::Relaxed) == b
            && z.load(Ordering::Relaxed) == c
        {
            return true;
        }
        self.has_another(kind)
    }

    /// The same of the kinds after the first.
    #[cold]
    #[inline(never)]
    fn has_another(&self, kind: [u64; 3]) -> bool {
        let kinds = self.kinds.load(Ordering::Acquire);
        kinds > KINDS
            || self
                .of
                .iter()
                .take(kinds)
                .any(|of| of.iter().zip(kind).all(|(word, mine)| word.load(Ordering::Relaxed) == mine))
    }
}

/// What kind of interpreter a state is of, for [`Seen`]: where its import stubs are, and what
/// its table of stand-ins spans and how many they are. Two interpreters of one session differ
/// in these where a library was loaded between their making.
#[inline(always)]
fn kind_of(cx: &Interpreter) -> [u64; 3] {
    [u64::from(cx.stub_lo) | (u64::from(cx.stub_span) << 32), cx.standin_range, u64::from(cx.standin_count)]
}

/// `Interpreter::run_flags`: an arrival on a verified record of the cached image is the
/// loop's own to take (`IOS32_INTERPRETER_PLAIN_ARRIVAL`).
const RUN_PLAIN_ARRIVAL: u8 = 1 << 2;
/// Where an import's trap is: `ios32_interpreter`'s own bounds.
const TRAP_BASE: u32 = 0xF000_0000;
const TRAP_SPAN: u32 = 1 << 20;

/// Whether an arrival at `place`'s address, by a branch that names the instruction set its
/// record is in, is the loop's own to take and answers that record -- for the interpreter
/// `cx` is, and for every interpreter that has run a slice in the JIT `ledger` is of. The
/// one question behind everything that stands for an arrival and is not one: a link from a
/// way out to the block there, and a block that goes round inside itself at its own first
/// record. What they stand for is `ios32_interpreter`'s `plain_arrival`, which the loop
/// asks of the state it runs; so each of them asks this, and nothing else of where an
/// arrival is the host's:
///
/// - of `cx`, `Place::is_its_own_arrival`: the address is no stub's, trap's or stand-in's of
///   its, its cached image's map has this record there, and somebody has verified it -- with
///   an arrival being the loop's own at all, for it (`RUN_PLAIN_ARRIVAL`);
/// - of every interpreter the JIT has seen, `Ledger::host_answers`: none has a stub or a
///   stand-in there, and no image's map has given the address up ([`Jit::seen_anew`],
///   [`Jit::given_up`]);
/// - and that the JIT still keeps its kinds of interpreter apart (`Ledger::no_links`).
///
/// An interpreter is seen before it runs a block, and what was answered yes before it came
/// is undone where it has more to say; so a yes holds for every thread that can be in a
/// block.
///
/// # Safety
///
/// `place` is a record of `cx`'s cached image, and `cx` a live interpreter's state with its
/// table of stand-ins.
unsafe fn loops_own(ledger: &Ledger, cx: &Interpreter, place: Place) -> bool {
    !ledger.no_links
        && cx.run_flags & RUN_PLAIN_ARRIVAL != 0
        // SAFETY: the contract above is the question's.
        && unsafe { place.is_its_own_arrival(cx) }
        && !ledger.host_answers(place.pc)
}

/// How the loop goes on from the walk of a block that was not entered: the record the pc is on,
/// where the line went on, and what is left of the slice.
struct Unentered {
    on: Option<Place>,
    left: u64,
}

/// Why a walk is the interpreter's where no record's own reason is: the end of a slice inside
/// a block, and a record nobody has verified.
const SLICE_END: &Why = &Why::All(Cause::SliceEnd);
const UNVERIFIED: &Why = &Why::All(Cause::Unverified);
/// And of a block that answered it was not entered.
const LENGTH_SET: &Why = &Why::All(Cause::NotEntered);

/// Notes in the frame what a walk about to begin is counted by.
///
/// # Safety
///
/// `kept` is a live `Kept` that no reference is held to.
#[inline(always)]
unsafe fn kept_for_walk(kept: *mut Kept, at: *const Record, why: *const Why) {
    // SAFETY: the contract above.
    unsafe {
        (&raw mut (*kept).at).write_volatile(at);
        (&raw mut (*kept).why).write_volatile(why);
    }
}

/// Adds one to a count of a state's tally, where it lies.
///
/// # Safety
///
/// `count` is a count of the tally of a live state that no reference is held to.
#[inline(always)]
unsafe fn one_more(count: *mut u64) {
    // SAFETY: the contract above.
    unsafe { count.write(count.read().wrapping_add(1)) }
}

/// Takes one off, where the loop counted on its way what did not come to be.
///
/// # Safety
///
/// As [`one_more`].
#[inline(always)]
unsafe fn one_fewer(count: *mut u64) {
    // SAFETY: the contract above.
    unsafe { count.write(count.read().wrapping_sub(1)) }
}

/// Counts the `stepped` instructions of a walk from the record at `at`, by why they were the
/// interpreter's. A walk with one cause adds to that one's count. A walk of a whole stretch
/// with several adds the stretch's counts in one go; one that ended short of such a stretch
/// asks record by record.
///
/// # Safety
///
/// `tally` is the tally of a live state that no reference is held to, and `at` the record a
/// walk of `stepped` instructions along the line just began at.
#[inline(always)]
unsafe fn count_walk(tally: *mut Tally, at: *const Record, why: &Why, stepped: u64) {
    // SAFETY: the contract above; the tally is this thread's alone.
    let walked = unsafe { &mut (*tally).walked };
    match *why {
        Why::All(cause) => {
            if let Some(count) = walked.get_mut(cause.number()) {
                *count = count.wrapping_add(stepped);
            }
        }
        Why::Mixed { records, ref by_cause, .. } if u64::from(records) == stepped => {
            if let Some(counts) = walked.first_chunk_mut() {
                add_each(counts, by_cause);
            }
        }
        Why::Mixed { first, .. } => {
            // SAFETY: the contract above.
            unsafe { count_records(walked, at, first, stepped) }
        }
    }
}

/// Adds each of `more` to the count it is of.
///
/// Two at a time, said outright: left to the compiler it was a load, a load, a sum and a store
/// eight times over, on the way out of every walk of a stretch of floating point.
#[cfg(target_arch = "aarch64")]
#[inline(always)]
fn add_each(counts: &mut [u64; OF_A_RECORD], more: &[u64; OF_A_RECORD]) {
    use core::arch::aarch64::{vaddq_u64, vld1q_u64, vst1q_u64};
    for (pair, more) in counts.as_chunks_mut::<2>().0.iter_mut().zip(more.as_chunks::<2>().0) {
        // SAFETY: each is two words, read and written whole; and the two-word registers are
        // every processor's this is compiled for.
        unsafe { vst1q_u64(pair.as_mut_ptr(), vaddq_u64(vld1q_u64(pair.as_ptr()), vld1q_u64(more.as_ptr()))) };
    }
}

#[cfg(not(target_arch = "aarch64"))]
#[inline(always)]
fn add_each(counts: &mut [u64; OF_A_RECORD], more: &[u64; OF_A_RECORD]) {
    for (count, more) in counts.iter_mut().zip(more) {
        *count = count.wrapping_add(*more);
    }
}

/// A walk of the loop's own, counted when it has ended: that there was one, how the loop came
/// to it, and what it walked by why. A function of its own and not the loop's words: what it
/// reads is in memory -- the frame's note of the walk, the state's count -- so that the loop,
/// which has the whole of the interpreter's in it, holds nothing more in a register for it.
///
/// # Safety
///
/// `cxp` is a live interpreter's state with no call out under way, `from` its count of
/// instructions as the walk began and `left` what was left of the slice then; and `kept` is
/// what the loop wrote before the walk: the record it began at, and why -- one of the loop's
/// own two, or what a JIT keeps of a record, which stays where it is while the JIT lives.
#[inline(never)]
unsafe fn walked(cxp: *mut Interpreter, kept: *const Kept, from: u64, left: u64) -> u64 {
    // SAFETY: the contract above.
    unsafe {
        let Kept { at, why, left_at_arrival, from: _, asked: _ } = kept.read();
        let stepped = (*cxp).steps.wrapping_sub(from);
        let tally = &raw mut (*cxp).tally;
        one_more(&raw mut (*tally).walks);
        if left == left_at_arrival {
            one_more(&raw mut (*tally).walks_arrived);
        }
        count_walk(tally, at, &*why, stepped);
        stepped
    }
}

/// The same, record by record: the first for `first`, and each after it by its opcode.
///
/// # Safety
///
/// `at` is the record a walk of `stepped` instructions along the line began at: there are that
/// many records from it, one after the other.
#[cold]
#[inline(never)]
unsafe fn count_records(walked: &mut [u64], at: *const Record, first: Cause, stepped: u64) {
    let mut add = |cause: Cause| {
        if let Some(count) = walked.get_mut(cause.number()) {
            *count = count.wrapping_add(1);
        }
    };
    if stepped != 0 {
        add(first);
    }
    for further in 1..usize::try_from(stepped).unwrap_or(usize::MAX) {
        // SAFETY: by the contract above the record that far along exists; a record has no
        // alignment.
        let rec = unsafe { at.add(further).read_unaligned() };
        add(Cause::of_walked(&rec));
    }
}

/// How many records the interpreter is handed at most before the emitter is asked again.
const MAX_STRETCH: usize = 4096;

/// What compiling a block takes, which one thread does at a time.
struct Making<H: Host, const CHECK: bool> {
    emitter: Emitter<CHECK>,
    host: H,
    ledger: Ledger,
}

/// The JIT: what it has compiled, for every thread of a session to run, and behind a lock the
/// emitter, the host it compiles for and the books.
///
/// `CHECK` is the instantiation `--mutate` runs, of the emitter and of the loop alike.
pub struct Jit<H: Host, const CHECK: bool = false> {
    blocks: Blocks,
    making: Mutex<Making<H, CHECK>>,
    mutation: Option<Mutation>,
    /// Whether what runs is counted: see [`Stats`].
    counted: bool,
    /// Whether the blocks the table has were made with a null-page guard in front of their
    /// loads: the emitter's own word, written under the lock and read on the way to a block.
    guarded: AtomicBool,
    /// Whether a way out to an address is linked to the block there: off, every block
    /// leaves for the loop as it was made to.
    links: bool,
    /// The kinds of interpreter that have run a slice here, which a link is made for.
    seen: Seen,
    /// Whether the turns of the blocks that go round are undone, for a memory watch that
    /// was armed: read as a slice begins, which has them go round again.
    turns_undone: AtomicBool,
    /// No way out to make a link from: what the loop has in hand where the block before
    /// left by none, or there was none before. The JIT's own, and no global: the library
    /// keeps nothing of its own.
    no_way: Way,
    /// The arrivals this JIT has an answer for, as the loop reads them in front of an
    /// arrival: at one address while the JIT lives, wherever the JIT itself is moved.
    arrivals: Box<Arrivals>,
}

impl<H: Host> Jit<H, false> {
    /// A JIT that counts what runs in it, which is what a harness measures with.
    pub fn new(host: H) -> Self {
        let arrivals = Arrivals::new();
        let mut emitter = Emitter::new();
        emitter.count_what_runs(true);
        emitter.probe_arrivals(Some(arrivals.cell()));
        Jit {
            blocks: Blocks::new(),
            making: Mutex::new(Making { emitter, host, ledger: Ledger::new() }),
            mutation: None,
            counted: true,
            guarded: AtomicBool::new(false),
            links: true,
            seen: Seen::new(),
            turns_undone: AtomicBool::new(false),
            no_way: Way::none(),
            arrivals,
        }
    }

    /// The same JIT counting nothing of what runs: a session's. A count of entries is a write
    /// on the way into every block, to memory all the session's threads share.
    pub fn uncounted(mut self) -> Self {
        // Nothing is made yet: the lock is the JIT's own, and nobody else has it.
        self.making.get_mut().unwrap_or_else(PoisonError::into_inner).emitter.count_what_runs(false);
        Jit { counted: false, ..self }
    }
}

impl<H: Host> Jit<H, true> {
    /// A JIT that commits `mutation`.
    pub fn mutated_by(host: H, mutation: Option<Mutation>) -> Self {
        let arrivals = Arrivals::new();
        let mut emitter = Emitter::mutated_by(mutation);
        emitter.count_what_runs(true);
        emitter.probe_arrivals(Some(arrivals.cell()));
        Jit {
            blocks: Blocks::new(),
            making: Mutex::new(Making { emitter, host, ledger: Ledger::new() }),
            mutation,
            counted: true,
            guarded: AtomicBool::new(false),
            links: true,
            seen: Seen::new(),
            turns_undone: AtomicBool::new(false),
            no_way: Way::none(),
            arrivals,
        }
    }
}

impl<H: Host, const CHECK: bool> Jit<H, CHECK> {
    #[inline(always)]
    fn mutated(&self, mutation: Mutation) -> bool {
        CHECK && self.mutation == Some(mutation)
    }

    /// The slots of the cache in front of the blocks this JIT uses: every one, a slot to a record
    /// of an image of up to eight million; the instantiation `--mutate` runs uses the 16,384 the
    /// cache had, so that two records of one image share a slot there (`CHECKED_MASK`). A
    /// constant either way, as the mask of a lookup was.
    const MASK: usize = if CHECK { CHECKED_MASK } else { CACHE_MASK };

    /// The same JIT making no link: every way out of every block goes back to the loop, as
    /// it is made to, and the loop makes every arrival -- no door is shown in the table of
    /// arrivals, and no block asks it at a way out by a register's value. What a user
    /// compares a JIT that links with.
    pub fn without_links(mut self) -> Self {
        // Nothing is made yet: the lock is the JIT's own, and nobody else has it.
        self.making.get_mut().unwrap_or_else(PoisonError::into_inner).emitter.probe_arrivals(None);
        Jit { links: false, ..self }
    }

    /// Where the way out that is none is: see `Kept`.
    #[inline(always)]
    fn no_way(&self) -> *const Way {
        &raw const self.no_way
    }

    /// The lock compiling is under. Never held across a call of a block or of the interpreter:
    /// a fault in either leaves by the host's jump, which unlocks nothing.
    fn making(&self) -> MutexGuard<'_, Making<H, CHECK>> {
        // Nothing done under the lock can leave what it guards half made: a panic is an abort.
        self.making.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// What the host has to say for itself, read under the lock.
    pub fn host<T>(&self, read: impl FnOnce(&H) -> T) -> T {
        read(&self.making().host)
    }

    pub fn stats(&self) -> Stats {
        self.blocks.stats(&self.making().ledger, Self::MASK)
    }

    /// What the JIT holds of the process's memory beside its code, by part: see [`Holding`].
    /// Under the lock, and nothing of it counted on the way from block to block.
    pub fn holding(&self) -> Holding {
        self.blocks.holding(&self.making().ledger)
    }

    /// How many blocks each opcode ended by being declined, at the opcode's number.
    pub fn declined(&self) -> Box<[u64]> {
        self.making().ledger.declined().into()
    }

    /// The same by the reason, at [`crate::Refused`]'s number.
    pub fn reasons(&self) -> Box<[u64]> {
        self.making().ledger.reasons().into()
    }

    pub fn reset_run_stats(&self) {
        // Under the lock, so that no block is being added to what is cleared.
        let _making = self.making();
        self.blocks.reset_run_stats();
    }

    /// Compiles the block at `place`, which nothing has asked for before, and answers whether
    /// there is anything to remember of it. There is not where its first record is one nobody
    /// has verified: the interpreter verifies it on its way past, or stops there, and what the
    /// emitter makes of it is asked again the next time.
    ///
    /// # Safety
    ///
    /// `place` is a record of `cx`'s cached image, whose tables stay where they are.
    unsafe fn compile(&self, making: &mut Making<H, CHECK>, cx: &Interpreter, place: Place) -> bool {
        let Making { emitter, host, ledger } = making;
        // SAFETY: the contract above is `Place::line`'s.
        let line = || unsafe { place.line(cx) };
        if line().next().is_none_or(|first| unverified(&first)) {
            return false;
        }
        let began = Instant::now();
        // The table of arrivals is as large as the image a block is made of asks.
        if self.links {
            self.arrivals.fit(&mut ledger.tables, cx.pcmap_count);
        }
        // Whether a branch to the block's own first record is an arrival the loop takes
        // itself and answers with that record, whichever interpreter is in the block: then
        // the block may go round inside itself. The mistake is to ask it of the interpreter
        // the block is made for and of no other.
        let own = match self.mutated(Mutation::TurnStandin) {
            // SAFETY: the contract above is the question's.
            false => unsafe { loops_own(ledger, cx, place) },
            // SAFETY: as above.
            true => unsafe { place.is_its_own_arrival(cx) },
        };
        let turns = if own { Turns::Inside } else { Turns::Asked };
        let emitted = emitter.block(line(), place.pc, cx.slide, turns);
        // SAFETY: the contract above; the block is of the line from `place`.
        let placed = if emitted.records == 0 { None } else { unsafe { self.place(emitter, host, place, &emitted) } };
        let words = emitter.words();
        let recovery = Recovery { words: words.len(), accesses: emitter.accesses(), homes: emitter.homes() };
        // With no block, the interpreter has this record and with it the ones after it that the
        // emitter takes no form of: a stretch of floating point is one walk and not a walk a
        // record.
        let declined = |rec: &ios32_ir::Record| rec.opcode().is_none_or(|op| !implemented(op));
        // Why they are the interpreter's goes with them: the first for the reason the emitter
        // gave, each after it by its opcode. A block the host had no room for is its own reason.
        let stretch = match (placed.is_some().then_some(()), emitted.declined) {
            (Some(_), _) => (0, Why::All(Cause::NoRoom)),
            (None, Some((_, reason))) if emitted.records == 0 => {
                let opcode = line().next().and_then(|first| first.opcode());
                let first = Why::declined(Cause::of(opcode, reason));
                // An exclusive load's reservation is the interpreter's to keep, and a store this
                // thread makes to its granule ends it as an iPhone 5's does
                // (`ios32_interpreter`'s `stored_over_reservation`), which a block's store does
                // not do: what follows the load up to the STREX or CLREX that ends the
                // reservation is walked with it, whatever the emitter takes.
                let reserved = opcode.is_some_and(reserves) && ios32_ir::answers::iphone();
                let mut ended = false;
                let after = line().skip(1).take(MAX_STRETCH).take_while(|rec| {
                    if !reserved {
                        return declined(rec);
                    }
                    let go = !ended;
                    ended = ended || rec.opcode().is_some_and(ends_a_reservation);
                    go
                });
                after.fold((1u32, first), |(records, why), rec| {
                    (records.saturating_add(1), why.and(records, Cause::of_walked(&rec)))
                })
            }
            (None, Some(_) | None) => {
                let records = line().skip(1).take(MAX_STRETCH).take_while(declined).count().saturating_add(1);
                (u32::try_from(records).unwrap_or(u32::MAX), Why::All(Cause::NoRoom))
            }
        };
        self.blocks.add(ledger, place, emitted, recovery, placed, stretch, (cx.code, self.links), Self::MASK);
        // A block that goes round, made while the turns are undone, is undone with them.
        if ledger.turns_undone && emitted.round.is_some() {
            ledger.turn_each(false, |at, word| host.patch(at, word));
        }
        let took = u64::try_from(began.elapsed().as_nanos()).unwrap_or(u64::MAX);
        ledger.compiled.emit_ns = ledger.compiled.emit_ns.saturating_add(took);
        true
    }

    /// Has the host put the block the emitter just made where it runs, with what the block
    /// keeps outside its words made first and its address written into them: each way out
    /// answers where its [`Way`] is, and a block that counts itself adds to its own counts.
    /// `None` where the host has no room, and nothing is kept.
    ///
    /// # Safety
    ///
    /// As [`Jit::compile`]; `emitted` is what `emitter` made of the line from `place`, and its
    /// words are the emitter's still.
    unsafe fn place(
        &self,
        emitter: &mut Emitter<CHECK>,
        host: &mut H,
        place: Place,
        emitted: &Emitted,
    ) -> Option<Placed> {
        // SAFETY: the contract above.
        let mut tail = unsafe { Held::of(place, emitted, self.links) };
        for (leave, way) in emitted.layout.leaves.iter().zip(&tail.ways) {
            let Some(leave) = leave else { continue };
            // Its address goes into the block's words, and comes back as what the block
            // answers: `way_of`.
            let at = (&raw const *way).expose_provenance() as u64;
            emitter.keep(
                leave.literal,
                match leave.how {
                    Leaves::To { .. } => at | A_WAY,
                    Leaves::Value { .. } => at,
                },
            );
        }
        let (entries, turns) = tail.counts();
        if let Some(word) = emitted.layout.entries {
            emitter.keep(word, entries.expose_provenance() as u64);
        }
        if let Some(word) = emitted.layout.turns {
            emitter.keep(word, turns.expose_provenance() as u64);
        }
        // With no room the tail goes with this: the words that hold its address are nowhere
        // they can be run.
        let (start, entry) = host.install(emitter.words(), usize::from(emitted.layout.entry))?;
        // Where each way out's branch is, now that the words are somewhere.
        for (leave, number) in emitted.layout.leaves.iter().zip(0usize..) {
            if let Some(branch) = leave.and_then(|leave| leave.branch) {
                tail.branch_at(number, start.wrapping_add(usize::from(branch).wrapping_mul(4)));
            }
        }
        Some(Placed { start, entry, tail })
    }

    /// What is compiled at `place`, the cache in front not having it: found behind the cache --
    /// evicted from its slot, or compiled by another thread while this one waited for the lock
    /// -- or compiled now. The slot is the place's when this returns, if there is anything to
    /// keep. The lock is held from the question to the answer, so a record is compiled once,
    /// and is let go here: nothing of the guest's runs under it.
    ///
    /// The loop reads the slot again for what was made; it may show another record's by
    /// then -- one of the same slot, asked for by another thread between the two -- and
    /// the loop then walks one instruction: see where it finds nothing made.
    ///
    /// Counted in the state's tally, which is this thread's: that the cache missed, and
    /// whether something made of the record was found behind it -- a slot another record
    /// had taken since, which is what the cache's size is for, or a record another thread
    /// had just made.
    ///
    /// # Safety
    ///
    /// As [`Jit::compile`], of the state `cxp` is, with no call out under way.
    #[inline(never)]
    unsafe fn miss(&self, cxp: *mut Interpreter, place: Place) {
        // SAFETY: the contract above; the tally is this thread's alone.
        unsafe { one_more(&raw mut (*cxp).tally.missed) };
        let mut making = self.making();
        if !self.blocks.known(&making.ledger, Key::of(place), Self::MASK) {
            // SAFETY: the contract above.
            unsafe { self.compile(&mut making, &*cxp, place) };
        } else {
            // SAFETY: as above.
            unsafe { one_more(&raw mut (*cxp).tally.found_behind) };
        }
    }

    /// Has the blocks from here on made with a null-page guard, or without: what the table has
    /// was made the other way and is dropped, unless another thread has done so since this one
    /// looked. Answers the lock let go, like [`Jit::miss`].
    #[cold]
    #[inline(never)]
    fn regard_null_page(&self, on: bool) {
        let mut making = self.making();
        if making.emitter.guards_null_page() == on {
            return;
        }
        let Making { emitter, ledger, host } = &mut *making;
        // No thread is to go on from one of the blocks forgotten to another by a link, or
        // round inside one: each leaves for the loop where its words next say to, and the
        // loop asks. The mistake is to leave the links as they are.
        if !self.mutated(Mutation::LinkKept) {
            ledger.undo_links(|at, word| host.patch(at, word));
            ledger.turn_each(false, |at, word| host.patch(at, word));
            // Those are done with: the turns of what is made from here on are as made.
            ledger.turns_undone = false;
        }
        // And no arrival is answered with one of them: every door is taken out of the
        // table, and those of the blocks made from here on are shown as the loop comes
        // to them. The mistake is to leave them: a thread going from block to block by
        // what it finds in the table goes on among the blocks forgotten.
        if !self.mutated(Mutation::ProbeKept) {
            self.arrivals.empty(&mut ledger.tables);
        }
        // And the cache in front of them shows nothing. The mistake is to leave it showing what
        // it showed: the next lookup of a record finds the block made the other way.
        self.blocks.forget(ledger, self.mutated(Mutation::CacheKept));
        emitter.guard_null_page(on);
        self.guarded.store(on, Ordering::Release);
    }

    /// A memory watch is armed: every link is undone, and every turn, so that a thread that
    /// is going from block to block, or round inside one, comes back to the loop where its
    /// block's words next say to -- and the loop, which asks on its way to every block,
    /// hands what is left of its slice to the interpreter. The links are made again by the
    /// loop as it comes to them once no watch is armed, and the turns by the first slice
    /// that begins then ([`Jit::turn_again`]).
    #[cold]
    #[inline(never)]
    fn watched(&self) {
        let mut making = self.making();
        let Making { ledger, host, .. } = &mut *making;
        if ledger.has_links() {
            ledger.undo_links(|at, word| host.patch(at, word));
        }
        if !ledger.turns_undone {
            ledger.turn_each(false, |at, word| host.patch(at, word));
        }
        // And no arrival is answered from the table: whoever reads it finds nothing -- the
        // loop, which arrives, and a block at a way out by a register's value, which
        // comes back to the loop. The same word says that this is to be put back.
        if !self.mutated(Mutation::ProbeKept) {
            self.arrivals.read(&mut ledger.tables, false);
        }
        self.turns_undone.store(true, Ordering::Release);
    }

    /// The process's two switches as they stand, said by whoever threw one: a memory watch
    /// armed or not, and the null page's fault asked for or not. What the loop does when it
    /// finds either changed on its way to a block is done here at once, for the threads that
    /// are not on their way to one: those inside a chain of linked blocks, or going round
    /// inside one, which ask nothing.
    pub fn switched(&self, watch_armed: bool, null_page: bool) {
        if null_page != self.guarded.load(Ordering::Acquire) {
            self.regard_null_page(null_page);
        }
        if watch_armed {
            self.watched();
        }
    }

    /// Has the blocks that go round do so again, a memory watch having undone their turns
    /// and no watch being armed now.
    ///
    /// # Safety
    ///
    /// `cxp` is a live interpreter's state.
    #[cold]
    #[inline(never)]
    unsafe fn turn_again(&self, cxp: *const Interpreter) {
        let mut making = self.making();
        // SAFETY: the pointer is the state's own to the process's watch.
        if unsafe { watch_armed((*cxp).mwatch_hi) } {
            return;
        }
        let Making { ledger, host, .. } = &mut *making;
        // None to make where what was compiled has been forgotten since: those blocks' turns
        // stay as they are, and what was made after them was made going round.
        if ledger.turns_undone {
            ledger.turn_each(true, |at, word| host.patch(at, word));
        }
        self.arrivals.read(&mut ledger.tables, true);
        self.turns_undone.store(false, Ordering::Release);
    }

    /// What a state's word says of a JIT that has noted the state's kind
    /// (`Interpreter::jit_seen`): where this JIT's table of the kinds it has seen is, which no
    /// other JIT's is while this one lives. A state handed to another JIT has the word made
    /// nought by whoever hands it (`Interpreter::setJit`), as one whose stand-ins are settled
    /// again does.
    #[inline(always)]
    fn mark(&self) -> u64 {
        (&raw const self.seen).addr() as u64
    }

    /// An interpreter of a kind this JIT has not seen runs a slice: where its arrivals are
    /// the host's to answer -- its import stubs, its stand-ins -- is noted, and what was
    /// made without knowing it is undone: every link, to be made again where it may be, and
    /// for good the turn of every block that goes round at an address that is now the
    /// host's. A link stands for an arrival, and so does a turn inside a block; each is
    /// right for a thread only if that thread's arrival would have been the loop's own
    /// ([`loops_own`]): so it is made only at an address no interpreter seen has a stub or
    /// a stand-in at, and an interpreter is seen before it runs a block. (Two interpreters
    /// of a session differ so where a library was loaded between their making.) More kinds
    /// than are kept apart, and nothing stands for an arrival again: no link is made, and
    /// no block goes round.
    ///
    /// The mistake is to leave the turns as they are: a block made going round for an
    /// interpreter with no stand-in at its first record, entered by one that has -- fallen
    /// into, which is no arrival -- goes round past the stand-in.
    ///
    /// # Safety
    ///
    /// `cxp` is a live interpreter's state, with its table of stand-ins.
    #[cold]
    #[inline(never)]
    unsafe fn seen_anew(&self, cxp: *const Interpreter) {
        let mut making = self.making();
        // SAFETY: the contract above.
        let cx = unsafe { &*cxp };
        let kind = kind_of(cx);
        if self.seen.has(kind) {
            return;
        }
        let Making { ledger, host, .. } = &mut *making;
        // SAFETY: the table has `standin_count` entries, by the interpreter's own contract.
        let standins = (0..cx.standin_count as usize).map(|k| unsafe { (*cx.standins.add(k)).addr });
        ledger.host_answers_at((cx.stub_lo, cx.stub_span), standins);
        ledger.undo_links(|at, word| host.patch(at, word));
        let kinds = self.seen.kinds.load(Ordering::Relaxed);
        match self.seen.of.get(kinds) {
            Some(of) => {
                for (word, mine) in of.iter().zip(kind) {
                    word.store(mine, Ordering::Relaxed);
                }
            }
            None => ledger.no_links = true,
        }
        if !self.mutated(Mutation::TurnStandin) {
            ledger.unturn(|at, word| host.patch(at, word));
        }
        // And every door is taken out of the table of arrivals, to be shown again where
        // the one question still says yes. The mistake is to leave them.
        if !self.mutated(Mutation::ProbeStandin) {
            self.arrivals.empty(&mut ledger.tables);
        }
        self.seen.kinds.store(kinds.saturating_add(1), Ordering::Release);
    }

    /// An image's map has given up the `span` bytes of addresses from `lo`, where it had
    /// records somebody had verified: the code there was lowered again where a guest
    /// arrived in the other instruction set, and an arrival there is the host's to answer
    /// from now on, for every interpreter. Said by the host when it has done so. What
    /// stood for an arrival there is undone as for an interpreter of a new kind: every
    /// link, to be made again where it may be, and for good the turn of a block that goes
    /// round there.
    pub fn given_up(&self, lo: u32, span: u32) {
        let mut making = self.making();
        let Making { ledger, host, .. } = &mut *making;
        ledger.given_up(lo, span);
        ledger.undo_links(|at, word| host.patch(at, word));
        ledger.unturn(|at, word| host.patch(at, word));
        self.arrivals.empty(&mut ledger.tables);
    }

    /// The loop has arrived, the long way, at a record a block is made of whose door is
    /// not the one the table of arrivals shows for its address: the door is shown, if an
    /// arrival there is the loop's own for every interpreter that has run a slice here
    /// ([`loops_own`]) -- so that the next arrival there, by any thread whose cached image
    /// is this one, is answered from the table as this one was answered by the arrival.
    /// Where it is not, the door is never shown. Not while one of the process's two
    /// switches stands in the way, which is asked under the lock whoever empties the table
    /// holds; that may pass, and the door is asked about again.
    ///
    /// The mistake is a door shown where the host answers the arrival for an interpreter
    /// the JIT has seen: a stand-in is at the address, and whoever has it is answered with
    /// the function's own block.
    ///
    /// The place is handed over as the three things it is, like [`Jit::link`]'s.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`]; the record is the one the loop is on, by an arrival that has just
    /// answered it, and `found` what was made of it.
    #[cold]
    #[inline(never)]
    unsafe fn arrived(&self, cxp: *const Interpreter, at: *const Record, index: u32, pc: u32, found: *const Info) {
        let mut making = self.making();
        // SAFETY: the contract above; what was made stays while the JIT lives.
        let (cx, found) = unsafe { (&*cxp, &*found) };
        if !found.door.open() {
            return;
        }
        let Making { emitter, ledger, .. } = &mut *making;
        // SAFETY: the pointers are the state's own to the process's switches.
        let (watch, null_page) = unsafe { (watch_armed(cx.mwatch_hi), null_page_asked(cx.null_page_faults)) };
        if watch || null_page != emitter.guards_null_page() {
            return;
        }
        let place = Place { at, index, pc };
        let live = match (found.made, found.tail()) {
            (Made::Block { .. }, Some(tail)) => !tail.dropped(),
            (Made::Block { .. } | Made::Interpreted { .. }, _) => false,
        };
        let own = match self.mutated(Mutation::ProbeStandin) {
            // SAFETY: the place is a record of the cached image, by the contract above.
            false => unsafe { loops_own(ledger, cx, place) },
            // SAFETY: as above.
            true => unsafe { place.is_its_own_arrival(cx) },
        };
        // The door is of this record, at this address, in the image this interpreter has
        // cached: it was made so, and is asked again.
        let this =
            core::ptr::eq(found.door.at, at) && found.door.pc() == pc && core::ptr::eq(found.door.image, cx.code);
        if live && own && this {
            self.arrivals.show(&mut ledger.tables, found);
        } else {
            found.door.never();
        }
    }

    /// What the table of arrivals answers for the arrival `cxp` is about to make, if it
    /// answers: the door of the record the pc would land on. It answers where the pc is an
    /// address as a record's is, a door for that address is shown, its record is in the
    /// instruction set the branch before named -- or no branch named one, and the arrival
    /// takes the record the map has in whichever set it is -- and the image the door's
    /// record is of is the one this interpreter has cached: which is where `plain_arrival`
    /// would answer that record, since a door is shown only for an arrival that is the
    /// loop's own for every interpreter seen. Anywhere else the table is not asked, and the
    /// arrival is made.
    ///
    /// The address asked about is noted in the loop's frame for the arrival that is made
    /// where the table does not answer: see `Kept`.
    ///
    /// # Safety
    ///
    /// `cxp` is a live interpreter's state with no call out under way, and `kept` the loop's.
    #[inline(always)]
    unsafe fn tabled(&self, cxp: *const Interpreter, kept: *mut Kept) -> Option<&Door> {
        // SAFETY: the contract above.
        let cx = unsafe { &*cxp };
        let pc = cx.cpu.r[15];
        // SAFETY: the contract above.
        unsafe { (&raw mut (*kept).asked).write_volatile(pc) };
        // A pc with bit 0 set names Thumb by itself, to the arrival: which is made.
        if pc & 1 != 0 {
            return None;
        }
        let door = &self.arrivals.find(pc)?.door;
        let in_the_set = match cx.named() {
            Some(set) => (set == Set::Thumb) == door.thumb(),
            None => true,
        };
        (in_the_set && core::ptr::eq(door.image, cx.code)).then_some(door)
    }

    /// Links the way out `from`, which the block before left by, to the block the loop has
    /// come to since, if every thread that leaves by it would come to that block so: the
    /// one word of its branch is written over with a branch to the block's entry for
    /// links, by the host. Otherwise the way out is never linked, unless what forbids it
    /// may pass -- one of the process's two switches, thrown since the loop asked.
    ///
    /// A way out the line falls from goes to the record after the block's last, which is
    /// where the loop is. A way out by a branch stands for an arrival: at the address the
    /// branch names, in the set it names, with nothing else asked. So the loop must have
    /// come to that address; the arrival there must be the loop's own for this interpreter
    /// and every interpreter that has run a slice here ([`loops_own`]: a verified record of
    /// the cached image, no stub's, trap's or stand-in's of any of them), in the set the
    /// branch names, on a record of the image the block itself is of. A record once
    /// verified stays so, and an interpreter's stubs and stand-ins are whole before its
    /// first slice; where an image's map gives an address up, the host says so and the
    /// links are undone ([`Jit::given_up`]).
    ///
    /// The mistake is a link made where the host answered the arrival and the loop came to
    /// some other address: a stand-in ran, and the next thread by this way out skips it.
    ///
    /// The place is handed over as the three things it is, like
    /// [`Jit::interpreted_from`]'s and for its reason.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`]; `from` is a way out of a block of this JIT's; the record is the one
    /// the loop is on, which `found` is what was made of.
    #[cold]
    #[inline(never)]
    unsafe fn link(
        &self,
        cxp: *const Interpreter,
        from: *const Way,
        at: *const Record,
        index: u32,
        pc: u32,
        found: *const Info,
    ) {
        let mut making = self.making();
        // SAFETY: the contract above; ways and what was made stay while the JIT lives.
        let (cx, way, found) = unsafe { (&*cxp, &*from, &*found) };
        if !way.unlinked() {
            return;
        }
        let Making { emitter, ledger, host } = &mut *making;
        // The two switches, asked again under the lock whoever undoes the links holds: a
        // link made after its undoing would stay.
        // SAFETY: the pointers are the state's own to the process's switches.
        let (watch, null_page) = unsafe { (watch_armed(cx.mwatch_hi), null_page_asked(cx.null_page_faults)) };
        if watch || null_page != emitter.guards_null_page() {
            return;
        }
        let target = match (found.made, found.tail()) {
            (Made::Block { .. }, Some(tail)) if !tail.dropped() => found.door.linked,
            (Made::Block { .. } | Made::Interpreted { .. }, _) => return way.never(),
        };
        let place = Place { at, index, pc };
        let settled = if way.falls {
            core::ptr::eq(way.after.at, at)
        } else {
            let named = way.names.unwrap_or(way.set);
            // SAFETY: `at` is a record of the cached image; a record has no alignment.
            let record = unsafe { at.read_unaligned() };
            let set = Set::of(&record);
            let first = cx.code.cast::<u8>().addr();
            let image = first..first.wrapping_add((cx.code_count as usize).wrapping_mul(size_of::<Record>()));
            let own = pc == way.next
                && set == named
                && image.contains(&way.begun.addr())
                // SAFETY: the place is a record of the cached image, by the contract above.
                && unsafe { loops_own(ledger, cx, place) };
            own || (self.mutated(Mutation::LinkStandin)
                && pc != way.next
                && way.next.wrapping_sub(cx.stub_lo) >= cx.stub_span
                && way.next.wrapping_sub(TRAP_BASE) >= TRAP_SPAN)
        };
        // A branch reaches a hundred and twenty-eight megabytes either way, which is every
        // word of the code buffer from every other.
        let words = (target.wrapping_sub(way.branch) as isize) / 4;
        let reaches = i32::try_from(words).ok().filter(|words| (-(1 << 25)..1 << 25).contains(words));
        match reaches {
            Some(words) if settled && way.branch != 0 && host.patch(way.branch, A64::B { words }.encode()) => {
                ledger.linked(way.branch, way);
            }
            Some(_) | None => way.never(),
        }
    }

    /// Runs from the state's pc until something stops it or `max_steps` instructions have run,
    /// and answers why, as `ios32_interpreter::run_loop` does and where it would.
    ///
    /// The JIT is shared: any number of threads may be in here at once, each with a state of
    /// its own.
    ///
    /// # Safety
    ///
    /// As `ios32_interpreter::run_loop`, of the plain instantiation: `cxp` is a live interpreter's
    /// state, the calling thread's alone, with its window's base, its cached image's tables and
    /// its callbacks. Every block here was and will be emitted for that layout of state, from
    /// tables that stay where they are for as long as the JIT is run. The host's fault pad is
    /// armed around the call, if a fault in a block is to be landed.
    #[inline(always)]
    pub unsafe fn run(&self, cxp: *mut Interpreter, max_steps: u64) -> Stop {
        // The loop is made twice, a function each: for a JIT that links, which asks its
        // table of arrivals on the way to an arrival, and for one that links nothing, which
        // shows no door and has nothing in its loop that asks. A slice is one or the other
        // from its first word to its last, and pays one branch for it.
        match self.links {
            // SAFETY: the caller's contract is the slice's.
            true => unsafe { self.run_as::<true>(cxp, max_steps) },
            // SAFETY: as above.
            false => unsafe { self.run_as::<false>(cxp, max_steps) },
        }
    }

    /// [`Jit::run`], of a JIT that asks its table of arrivals (`TABLE`) or of one that has
    /// none to ask.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`].
    #[inline(never)]
    unsafe fn run_as<const TABLE: bool>(&self, cxp: *mut Interpreter, max_steps: u64) -> Stop {
        // What the slice does is counted for the JIT to say of itself, and counted in the
        // state the slice runs over (`Tally`): that is this thread's alone, where a count of
        // the JIT's is every thread's of the session. In memory, each where it lies: the loop
        // below has the whole of the interpreter's in it, and a count held in a register across
        // that is a register the interpreter's straight line no longer has. (Counted so, in two
        // words of the loop's own, one of them added to on the way out of every block: a hot
        // function of a staged image ran 1.6 million host instructions a call more, of 34 million.)
        //
        // What a block entry pays is one count, where the loop already knows how it came
        // there: an arrival that answered a record, or the line going on from the block or
        // the walk before. The blocks entered are those two less the walks, and what they ran
        // is what the slices ran less what was walked -- an arrival runs no instruction. A
        // slice a fault inside a block ends does not come back here: `recover` ends it.
        //
        // SAFETY: no call out is under way, so the state is this loop's alone.
        unsafe {
            (*cxp).tally.from = (*cxp).steps;
            (*cxp).tally.open = 1;
        }
        // A slice of an interpreter of a kind not seen before is said before a block is
        // entered for it, and the turns a memory watch undid are made again: two loads. The
        // first is of the state's own word, which says this JIT has noted the interpreter's
        // kind. Where it does not, the kind is asked -- with no lock where it has been seen,
        // as by another interpreter of the session, a callback's or a guest thread's -- and
        // noted where it has not; then the word says so, and the interpreter's next slice asks
        // nothing. (Asked out of these words, in a function of its own, the loop below was five
        // host instructions a block arrived at the dearer: its registers are the compiler's.)
        // SAFETY: no call out is under way.
        unsafe {
            if (*cxp).jit_seen != self.mark() {
                if !self.seen.has(kind_of(&*cxp)) {
                    self.seen_anew(cxp);
                }
                (*cxp).jit_seen = self.mark();
            }
            if self.turns_undone.load(Ordering::Relaxed) {
                self.turn_again(cxp);
            }
        }
        // No arrival has answered yet: more is left of no slice than this.
        let mut kept =
            Kept { at: core::ptr::null(), why: SLICE_END, left_at_arrival: u64::MAX, from: self.no_way(), asked: 0 };
        // A slice begun inside an exclusive load's reservation is the interpreter's until the
        // reservation is ended (`reserved`): one load and a branch a slice, out of the loop below.
        // SAFETY: no call out is under way, so the state is this loop's alone.
        let max_steps = if unsafe { (*cxp).cpu.excl_valid } != 0 && ios32_ir::answers::iphone() {
            // SAFETY: as above; the caller's contract is the interpreter's.
            match unsafe { self.reserved(cxp, max_steps) } {
                Ok(left) => left,
                Err(stop) => {
                    // SAFETY: the interpreter has returned.
                    unsafe { self.ended(cxp) };
                    return stop;
                }
            }
        } else {
            max_steps
        };
        // SAFETY: the caller's contract is the slice's, and `kept` is this frame's.
        let stop = unsafe { self.slice::<TABLE>(cxp, max_steps, &raw mut kept) };
        // SAFETY: the slice has returned, and so has everything it called.
        unsafe { self.ended(cxp) };
        stop
    }

    /// The end of a slice that is open, as the state stands: what it ran is counted, and what
    /// the state has counted is handed in if it has come to enough. Nothing where none is open.
    ///
    /// # Safety
    ///
    /// `cxp` is a live interpreter's state, with nothing running on it.
    #[inline(always)]
    unsafe fn ended(&self, cxp: *mut Interpreter) {
        // SAFETY: the contract above.
        let cx = unsafe { &mut *cxp };
        if cx.tally.open == 0 {
            return;
        }
        cx.tally.open = 0;
        cx.tally.slices = cx.tally.slices.wrapping_add(1);
        cx.tally.steps = cx.tally.steps.wrapping_add(cx.steps.wrapping_sub(cx.tally.from));
        if cx.tally.steps >= HAND_IN {
            self.blocks.take(&mut cx.tally);
        }
    }

    /// Adds what a tally has of this JIT's slices to what the JIT says of itself ([`Stats`]),
    /// and clears it but for a slice it has open: for whoever ends an interpreter, or reads
    /// the counts while one lives.
    pub fn take(&self, tally: &mut Tally) {
        self.blocks.take(tally);
    }

    /// [`Jit::run`], between the slice's being opened and its end. `TABLE` is whether the
    /// table of arrivals is asked on the way to an arrival, which is whether the JIT links.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`]; and `kept` is the caller's to have written.
    #[inline(always)]
    unsafe fn slice<const TABLE: bool>(&self, cxp: *mut Interpreter, max_steps: u64, kept: *mut Kept) -> Stop {
        let any_tag = self.mutated(Mutation::CacheTag);
        let counted = self.counted && !self.mutated(Mutation::Entries);
        // Where the process keeps its memory watch's bound, which is asked on the way to every
        // block: read out of the state once, since nothing moves it while an interpreter lives.
        // SAFETY: no call out is under way, so the state is this loop's alone.
        let watch = unsafe { (*cxp).mwatch_hi };
        // And its null-page switch, the same way.
        // SAFETY: as above.
        let null_page = unsafe { (*cxp).null_page_faults };
        let mut left = max_steps;
        // The record the pc is on, where it fell there; `None` where it arrived.
        let mut on: Option<Place> = None;
        loop {
            if left == 0 {
                // SAFETY: no call out is under way, so the state is this loop's alone.
                let cx = unsafe { &mut *cxp };
                cx.stop_pc = cx.cpu.r[15];
                // The line went on to a record nothing was begun at.
                if on.is_some() {
                    cx.tally.fell = cx.tally.fell.wrapping_sub(1);
                }
                return Stop::StepLimit;
            }
            let place = match on {
                Some(place) => place,
                // SAFETY: no call out is under way; `kept` is the caller's frame's.
                None => match if TABLE { unsafe { self.tabled(cxp, kept) } } else { None } {
                    // The table of arrivals has the answer: the record the arrival would
                    // have landed on. The state is left as the arrival would have left it --
                    // the pc noted for a fault, the set taken -- and it is counted as an
                    // arrival, and as one the table answered. It charges nothing. What was
                    // made of the record is asked below, of the cache in front of the
                    // blocks, as after any arrival.
                    Some(door) => {
                        // SAFETY: no call out is under way, so the state is this loop's
                        // alone; `kept` is the caller's frame's.
                        unsafe {
                            let cx = &mut *cxp;
                            let pc = cx.cpu.r[15];
                            cx.stop_pc = pc;
                            cx.taken();
                            one_more(&raw mut cx.tally.arrived);
                            one_more(&raw mut cx.tally.tabled);
                            (&raw mut (*kept).left_at_arrival).write_volatile(left);
                            Place { at: door.at, index: door.index, pc }
                        }
                    }
                    // SAFETY: the caller's contract is the interpreter's, and `left` is not
                    // nought.
                    None => match unsafe { arrive::<false>(cxp, left) } {
                        // An arrival charges less than it was given.
                        Ok((place, charged)) => {
                            left = left.saturating_sub(charged);
                            // Counted, and what is left noted for a walk begun here: see
                            // `Kept`.
                            // SAFETY: the arrival has returned, and the state is this loop's
                            // alone; `kept` is the caller's frame's.
                            unsafe {
                                one_more(&raw mut (*cxp).tally.arrived);
                                (&raw mut (*kept).left_at_arrival).write_volatile(left);
                            }
                            // An arrival made the long way that answered a record at the
                            // address the table was asked about, and a block is made of the
                            // record whose door the table does not show: where it is shown,
                            // if it may be. Asked here, where the arrival is already the
                            // cost; an arrival the host answered somewhere else -- an
                            // import's call, which comes back after it -- asks nothing.
                            if TABLE {
                                // SAFETY: `kept` is the caller's frame's.
                                let asked = unsafe { (&raw const (*kept).asked).read_volatile() };
                                if asked == place.pc
                                    && let Some(info) = self.blocks.find(Key::of(place), false, Self::MASK)
                                    && info.door.open()
                                    && !self.arrivals.shows(info)
                                {
                                    let Place { at, index, pc } = place;
                                    // SAFETY: the arrival has just answered the place, and
                                    // `info` is what was made of it.
                                    unsafe { self.arrived(cxp, at, index, pc, info) };
                                }
                            }
                            place
                        }
                        Err(stop) => return stop,
                    },
                },
            };
            // If a memory watch is armed now, what is left of the slice is the interpreter's:
            // it tells the watch of a store, and a block does not. Asked on the way to every
            // block and not once a slice, since a slice that begins with one armed never comes
            // here: this is the watch armed since, by something an arrival of this slice ran --
            // an import answered in the loop, a stand-in -- or by another thread.
            // SAFETY: the pointer is the state's own to the process's watch.
            if unsafe { watch_armed(watch) } {
                let Place { at, index, pc } = place;
                // No thread is to go on from block to block, or round inside one, past a
                // watch: whoever armed it has said so if it could (`Jit::switched`), and
                // this is for a watch armed by a hand that could not.
                self.watched();
                // SAFETY: the caller's contract is the interpreter's, and the place is the
                // record the pc is on, which nothing has run since it came there.
                return unsafe {
                    let arrived = (&raw const (*kept).left_at_arrival).read_volatile() == left;
                    self.interpreted_from(cxp, at, index, pc, left, arrived)
                };
            }
            // If the guest has asked for the null page's fault, or no longer does, since the
            // blocks here were made, they are the wrong ones: dropped, and what comes next is
            // made the other way. Asked on the way to every block like the watch, since the
            // switch is the process's and is thrown inside an import a slice calls -- this
            // thread's, where the next block is the first to run after it, or another's.
            // SAFETY: the pointer is the state's own to the process's switch.
            let asked = unsafe { null_page_asked(null_page) };
            if asked != self.guarded.load(Ordering::Relaxed) {
                self.regard_null_page(asked);
            }
            let key = Key::of(place);
            let found = match self.blocks.find(key, any_tag, Self::MASK) {
                Some(found) => Some(found),
                None => {
                    // SAFETY: the place is one an arrival or a walk just answered, or the record
                    // a block of this image's line fell into: a record of the cached image.
                    unsafe { self.miss(cxp, place) };
                    self.blocks.find(key, any_tag, Self::MASK)
                }
            };
            // A way out of the block before that may be linked, and the loop has come from it
            // to something made: where the link is made, or the way out is found to be one
            // that never is. Either way it is not asked about again.
            // SAFETY: `kept` is the caller's frame's, and what it has is a way out of a block
            // of this JIT's or the JIT's own that is none, either of which stays where it is.
            unsafe {
                let from = (&raw const (*kept).from).read_volatile();
                if let Some(info) = found
                    && (*from).unlinked()
                {
                    let Place { at, index, pc } = place;
                    self.link(cxp, from, at, index, pc, info);
                }
            }
            // What the loop does there, by what was made of the record and by how much of the
            // slice is left: asked once, here.
            let limit = match found.map(|info| (info, &info.made)) {
                // A block that what is left of the slice is enough for: it is entered, and
                // counted where the JIT counts what runs.
                Some((info, &Made::Block { entry, records, .. })) if u64::from(records) <= left => {
                    if counted {
                        info.entered();
                    }
                    // SAFETY: no call out is under way.
                    let base = unsafe { (*cxp).base };
                    // A fault in there does not come back: the host jumps out over this frame
                    // and asks `recover` what the guest's state was, by the word that faulted.
                    // SAFETY: the entry is of a block this JIT had installed for this state, the
                    // caller's contract is the block's, and what is left is enough for it.
                    let Answer { next: answer, left: after } = unsafe { entry.call(cxp, left, base) };
                    // The block has counted itself, and so has every block it went on to by
                    // a link: the instructions they ran are in the state's count, and out
                    // of what is left. Which of them answers is in what is answered: the
                    // loop knows nothing of the block it entered that it needs from here.
                    left = after;
                    // SAFETY: the block has returned.
                    let cx = unsafe { &mut *cxp };
                    if answer & A_WAY != 0 {
                        // A way out to an address, kept where the block says.
                        // SAFETY: what a block of this JIT's answers with no mark of a value
                        // is where one of its ways out is kept, under its own mark; a way
                        // out stays where it is while the JIT lives.
                        let way = unsafe { &*way_of(answer) };
                        // For the link, where the loop next comes to something made.
                        // SAFETY: `kept` is the caller's frame's.
                        unsafe { (&raw mut (*kept).from).write_volatile(way) };
                        if let Some(set) = way.names {
                            cx.names(set);
                        }
                        cx.cpu.r[15] = way.next;
                        on = if way.falls {
                            cx.tally.fell = cx.tally.fell.wrapping_add(1);
                            Some(way.after)
                        } else {
                            cx.names_if_none_did(way.set);
                            None
                        };
                        continue;
                    }
                    // SAFETY: `kept` is the caller's frame's.
                    unsafe { (&raw mut (*kept).from).write_volatile(self.no_way()) };
                    let target = low_word(answer);
                    if answer & (NOT_ENTERED | SEE_WAY) == 0 {
                        // The block that answers asked the table of arrivals and went on
                        // into no block: counted, and with it a block it found and counted
                        // itself into that was not to be entered.
                        if answer & PROBED != 0 {
                            cx.tally.probes_missed = cx.tally.probes_missed.wrapping_add(1);
                            cx.tally.probed = cx.tally.probed.wrapping_sub((answer & PROBE_HIT != 0) as u64);
                        }
                        // What a register held, and nothing more to know: bit 0 of it is
                        // the set, which is named, so the block's own set is not asked.
                        cx.names_by_value(target);
                        cx.cpu.r[15] = target & !1;
                        on = None;
                        continue;
                    }
                    // Under the mark of a register's value, and one mark more: the block
                    // was not entered. Asked here, where the answer is already known to
                    // be no address, so that a block that leaves for one is not asked. It
                    // is the block the loop entered: a block a link came to that asks, and
                    // finds what it asks set, answers as the block before it.
                    if answer & NOT_ENTERED != 0 {
                        let Place { at, index, pc } = place;
                        // SAFETY: the caller's contract is the interpreter's; the place
                        // is the record the pc is on, and the block changed nothing --
                        // what is left least of all.
                        match unsafe { self.unentered(cxp, kept, at, index, pc, records, left) } {
                            Ok(Unentered { on: next, left: rest }) => {
                                on = next;
                                left = rest;
                                continue;
                            }
                            Err(stop) => return stop,
                        }
                    }
                    // SAFETY: the block has returned, and said which way out it left by.
                    on = unsafe { by_a_way(cxp, target) };
                    continue;
                }
                // A walk, from here on: what the count of it is made from -- the record it
                // begins at and why it is the interpreter's -- is kept in the frame across it,
                // written in the arm that knows why, so that nothing of it is worked out on
                // the way to a block.
                //
                // A block longer than what is left of the slice: the interpreter runs the slice
                // out, and stops where it stops.
                Some((_, Made::Block { .. })) => {
                    // SAFETY: `kept` is the caller's frame's, by the contract above.
                    unsafe { kept_for_walk(kept, place.at, SLICE_END) };
                    left
                }
                // Nothing compiled: the interpreter's, for so many records before the next is
                // asked about.
                Some((_, Made::Interpreted { stretch, why })) => {
                    // SAFETY: as above.
                    unsafe { kept_for_walk(kept, place.at, &raw const *why) };
                    left.min(u64::from(*stretch))
                }
                // A record nobody has verified, which is the interpreter's to verify or to stop
                // at, and nothing is kept of.
                //
                // Or, with two threads here at once, a record something is kept of, whose
                // slot of the cache another record's took between the miss and the second
                // reading above: one of the same slot, asked for by another thread. It is
                // walked for one instruction all the same, which is right, and counted
                // under this cause; the thread enters one block the fewer than it would
                // have alone. (Asked again instead -- by a turn of the loop from here, by a
                // walk of nothing, by what was made handed back from under the lock -- it
                // was two to six host instructions more on the way to every block: the
                // loop's words are the compiler's, and this arm is in them.)
                None => {
                    // SAFETY: as above.
                    unsafe { kept_for_walk(kept, place.at, UNVERIFIED) };
                    1
                }
            };
            // SAFETY: no call out is under way.
            let before = unsafe { (*cxp).steps };
            // SAFETY: the caller's contract, and the place is a record of the cached image that
            // nothing has run since the pc came to it.
            let line = unsafe { walk_line::<false>(cxp, place, limit) };
            // SAFETY: the walk has returned; `kept` was written before it, which ran along the
            // line from the record it names; and why is one of the two said here or what the
            // JIT keeps of a record.
            let stepped = unsafe { walked(cxp, kept, before, left) };
            let walked = line;
            if self.counted {
                self.blocks.interpreted.fetch_add(stepped, Ordering::Relaxed);
            }
            // What comes next is come to from a walk, and no block's way out.
            // SAFETY: `kept` is the caller's frame's.
            unsafe { (&raw mut (*kept).from).write_volatile(self.no_way()) };
            on = match walked {
                Walked::On(place, charged) => {
                    left = left.saturating_sub(charged);
                    // SAFETY: the walk has returned.
                    unsafe { one_more(&raw mut (*cxp).tally.fell) };
                    Some(place)
                }
                Walked::Left(charged) => {
                    left = left.saturating_sub(charged);
                    None
                }
                Walked::Stopped(stop) => return stop,
            };
        }
    }

    /// The records of a block that answered it was not entered, walked: FPSCR has a length or
    /// a stride set, and each of the block's arithmetic records is several instructions on a
    /// run of registers, which is the interpreter's to make of them; or its mode is not ARMv7's
    /// standard value, under which the interpreter runs each of the block's NEON float records. The block counted nothing
    /// of itself and handed back what it was handed; the walk is counted as any is, under its
    /// own cause, and goes no further than the block would have -- the record after it is
    /// asked about as it would have been.
    ///
    /// Out of the loop's own words, like [`Jit::interpreted_from`] and for its reason, with the
    /// place as the three things it is.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`]; the record is the first of a block of `records` records that was just
    /// called and answered [`NOT_ENTERED`], with `left` what is left of the slice; and `kept`
    /// is the loop's.
    #[cold]
    #[inline(never)]
    #[allow(clippy::too_many_arguments)]
    unsafe fn unentered(
        &self,
        cxp: *mut Interpreter,
        kept: *mut Kept,
        at: *const Record,
        index: u32,
        pc: u32,
        records: u32,
        left: u64,
    ) -> Result<Unentered, Stop> {
        let place = Place { at, index, pc };
        if self.counted
            && !self.mutated(Mutation::Entries)
            && let Some(info) = self.blocks.find(Key::of(place), self.mutated(Mutation::CacheTag), Self::MASK)
        {
            info.not_entered();
        }
        // Not entered because FPSCR's mode is still to be put in the host's FPCR
        // (`fp_mode::PENDING`): the block holds a record FPCR answers, the first this run has
        // come to. The mode is put in and the loop enters the block again from the same record,
        // with nothing walked: it had changed nothing, and its count of the entry is taken back
        // above. What it answers then is of the length, the stride and the mode alone. Here, out
        // of the loop's own words, so that a block that asks nothing costs the loop nothing.
        // SAFETY: no call out is under way, and nothing else has the state.
        if unsafe { fp_mode::pending((*cxp).cpu.fpscr) } {
            // SAFETY: as above.
            unsafe { fp_mode::live(&mut (*cxp).cpu.fpscr) };
            return Ok(Unentered { on: Some(place), left });
        }
        // SAFETY: `kept` is the loop's frame's, by the contract above.
        unsafe { kept_for_walk(kept, at, LENGTH_SET) };
        // SAFETY: no call out is under way.
        let before = unsafe { (*cxp).steps };
        // SAFETY: the caller's contract, and the place is a record of the cached image that
        // nothing has run since the pc came to it.
        let line = unsafe { walk_line::<false>(cxp, place, u64::from(records)) };
        // SAFETY: the walk has returned, from the record `kept` names and for the reason it has.
        let stepped = unsafe { walked(cxp, kept, before, left) };
        if self.counted {
            self.blocks.interpreted.fetch_add(stepped, Ordering::Relaxed);
        }
        match line {
            Walked::On(place, charged) => {
                // SAFETY: the walk has returned.
                unsafe { one_more(&raw mut (*cxp).tally.fell) };
                Ok(Unentered { on: Some(place), left: left.saturating_sub(charged) })
            }
            Walked::Left(charged) => Ok(Unentered { on: None, left: left.saturating_sub(charged) }),
            Walked::Stopped(stop) => Err(stop),
        }
    }

    /// What is left of a slice, from the record the pc is on, with no block entered: the
    /// interpreter's own loop to the slice's end.
    ///
    /// The place is handed over as the three things it is and not as a `Place`: a place is passed
    /// by its address, and the loop then keeps every place it has in memory on the way to a call
    /// it all but never makes. By measurement: a hot function of a staged image ran 1.2 million
    /// host instructions a call more that way, of 33 million.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`]; the record is the one the pc is on, with nothing run since it came
    /// there, and `arrived` whether the loop came to it by an arrival.
    #[cold]
    #[inline(never)]
    unsafe fn interpreted_from(
        &self,
        cxp: *mut Interpreter,
        at: *const Record,
        index: u32,
        pc: u32,
        left: u64,
        arrived: bool,
    ) -> Stop {
        let place = Place { at, index, pc };
        // Neither a block nor a walk was begun at the record, which the loop had counted as
        // come to.
        // SAFETY: no call out is under way.
        unsafe { one_fewer(if arrived { &raw mut (*cxp).tally.arrived } else { &raw mut (*cxp).tally.fell }) };
        // SAFETY: no call out is under way.
        let before = unsafe { (*cxp).steps };
        // SAFETY: the contract above is the walk's.
        let stop = match unsafe { walk_line::<false>(cxp, place, left) } {
            Walked::Stopped(stop) => stop,
            // The pc is on a record or has left the line: a run from there is an arrival, or
            // -- with nothing left -- the end of the slice, said as a run says it.
            Walked::On(_, charged) | Walked::Left(charged) => {
                // SAFETY: the contract above is the run's, and the walk has returned.
                unsafe { run_loop::<false>(cxp, left.saturating_sub(charged)) }
            }
        };
        // SAFETY: the interpreter has returned.
        let stepped = unsafe { (*cxp).steps }.wrapping_sub(before);
        // The rest of the slice.
        // SAFETY: the interpreter has returned, and the tally is this thread's alone.
        unsafe { count_walk(&raw mut (*cxp).tally, at, &Why::All(Cause::Watch), stepped) };
        if self.counted {
            self.blocks.interpreted.fetch_add(stepped, Ordering::Relaxed);
        }
        stop
    }

    /// The start of a slice that begins with an exclusive load's reservation standing: the
    /// interpreter runs on, a record at a time, until the reservation is ended, and answers what
    /// is left of the slice then, or the stop it came to first.
    ///
    /// The reservation is the interpreter's to keep: a store this thread makes to its granule ends
    /// it, as an iPhone 5's does, and a block's store does not, so the line after an LDREX is
    /// walked to the STREX or CLREX that ends it (`compile`). A slice that begins with one
    /// standing begins between the two -- the slice before ended there at its step limit, or at a
    /// trap the bridge answered -- where no walk of the LDREX's line is under way. Entered there, a
    /// block stored over the reservation and the STREX after it went through (cpu_replay.py's run
    /// in slices, `cpu.excl.a_store_same_value`). What it ran is counted as the walk of the
    /// LDREX's line it is the rest of is: the emitter's leaving the exclusive load to the
    /// interpreter. Out of line and cold, so that the loop a slice runs is compiled as it was.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`]: `cxp` is a live interpreter's state, with nothing running on it.
    #[cold]
    #[inline(never)]
    unsafe fn reserved(&self, cxp: *mut Interpreter, max_steps: u64) -> Result<u64, Stop> {
        // SAFETY: the contract above.
        let before = unsafe { (*cxp).steps };
        let mut answer = Ok(max_steps);
        while let Ok(left) = answer
            && left != 0
            // SAFETY: the contract above, between the interpreter's returns.
            && unsafe { (*cxp).cpu.excl_valid } != 0
        {
            // SAFETY: the contract above, and what is left is not nought.
            let stop = unsafe { run_loop::<false>(cxp, 1) };
            // SAFETY: the interpreter has returned.
            let ran = unsafe { (*cxp).steps }.wrapping_sub(before);
            // The slice of one is spent, which is no end of this one -- also where the host is
            // who says so: a slice of one that arrives at an import's stub is spent there, short
            // of the trap. Handed on as a stop, a guest's launch that called an import with a
            // reservation standing was given up on as one that had run its whole budget.
            let spent = match stop {
                Stop::StepLimit => true,
                Stop::Host(why) => why.slice_spent(),
                Stop::Returned | Stop::Fault | Stop::NullPage | Stop::Refused(_) => false,
            };
            answer = if spent { Ok(max_steps.saturating_sub(ran)) } else { Err(stop) };
        }
        // SAFETY: the interpreter has returned.
        let stepped = unsafe { (*cxp).steps }.wrapping_sub(before);
        // SAFETY: the contract above; the tally is this thread's alone, and a walk counted for
        // one cause reads no record.
        unsafe { count_walk(&raw mut (*cxp).tally, core::ptr::null(), &Why::All(Cause::Rest), stepped) };
        if self.counted {
            self.blocks.interpreted.fetch_add(stepped, Ordering::Relaxed);
        }
        answer
    }

    /// Puts a fault inside a block back to the start of the record it was in, and has the
    /// interpreter run that record: see the top of the file. `frame` is the host's registers
    /// where the access faulted.
    ///
    /// What is put back is what the record began with, by the line the emitter wrote for the
    /// access: every guest register out of its home, where it is whatever block wrote it last
    /// and whoever came to this block (`crate::cache`); the flags, out of the host's NZCV; the
    /// pc on the record; and the records of the block before it in the count of instructions,
    /// as the block would have counted them had it returned. (A compare answered with its
    /// branch is counted apart, and is not among them: the branch ends its block.) A register
    /// the record itself had loaded before the fault is loaded again.
    ///
    /// A block that goes round inside itself may have taken turns before the one the fault is
    /// in. How many is read off what is left: the block put what it was entered with in the
    /// state, and its register holds what would be left after the turn under way. Those
    /// turns are counted as the block would have counted them on its way out -- their
    /// instructions, their compares answered with a branch, and the turns. The mistake is
    /// the fault put back as one in the first turn, with the turns before it not counted.
    ///
    /// # Safety
    ///
    /// As [`Jit::run`], whose call of a block the fault left; `frame` is of that fault, and
    /// nothing has run on `cxp` since.
    pub unsafe fn recover(&self, cxp: *mut Interpreter, frame: &Frame) -> Recovered {
        // The lock is let go before anything of the guest's is run: the record faults again.
        let faulted = self.making().ledger.faulted(frame.pc);
        let Some(Faulted { place, line, homes, turn }) = faulted else { return Recovered::NotABlocks };
        // SAFETY: nothing is running on the state, by the contract above.
        let cx = unsafe { &mut *cxp };
        // The turns the block took before this one, if it goes round.
        let turns = turn.filter(|_| !self.mutated(Mutation::TurnFault)).map_or(0, |Turn { records, pairs }| {
            let after = frame.x.get(usize::from(X::LEFT.number())).copied().unwrap_or(0);
            let ran = cx.turns_from.wrapping_sub(after).wrapping_sub(u64::from(records));
            let turns = ran.checked_div(u64::from(records)).unwrap_or(0);
            cx.steps = cx.steps.wrapping_add(turns.wrapping_mul(u64::from(records)));
            cx.fused_pairs = cx.fused_pairs.wrapping_add(turns.wrapping_mul(u64::from(pairs)));
            cx.tally.turns = cx.tally.turns.wrapping_add(turns);
            turns
        });
        if turns != 0
            && self.counted
            && !self.mutated(Mutation::Entries)
            && let Some(info) = self.blocks.find(Key::of(place), false, Self::MASK)
        {
            info.turned(turns);
        }
        for guest in Guest::all().filter(|guest| line.written & (1u16 << guest.number()) != 0) {
            let held = frame.x.get(usize::from(homes.home(guest).number()));
            if let (Some(&held), Some(register)) = (held, cx.cpu.r.get_mut(usize::from(guest.number()))) {
                *register = low_word(held);
            }
        }
        match line.flags {
            Flags::InState => {}
            Flags::InHost => {
                let [n, z, c, v] = frame.nzcv;
                (cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v) = (u8::from(n), u8::from(z), u8::from(c), u8::from(v));
            }
        }
        cx.steps = cx.steps.wrapping_add(u64::from(line.before));
        let pc = place.pc.wrapping_add(u32::from(line.bytes));
        cx.cpu.r[15] = pc;
        // SAFETY: the block ran the records before this one, each fallen into from the one
        // before it, so the line from the block's first record is at least that long.
        let record = unsafe { place.along(u32::from(line.before), pc) };
        let before = cx.steps;
        // SAFETY: the caller's contract; the record is one the block's line fell into, and the
        // state is as it was when it did.
        let walked = unsafe { walk_line::<false>(cxp, record, 1) };
        // SAFETY: the walk has returned.
        let stepped = unsafe { (*cxp).steps }.wrapping_sub(before);
        // The record is counted as walked, and the slice the fault left ends here: what it
        // ran, the records of the block before the fault among them, is what the state's count
        // of instructions says.
        // SAFETY: the walk has returned, and nothing is running on the state.
        unsafe {
            count_walk(&raw mut (*cxp).tally, record.at, &Why::All(Cause::Fault), stepped);
            self.ended(cxp);
        }
        if self.counted {
            self.blocks.interpreted.fetch_add(stepped, Ordering::Relaxed);
        }
        self.blocks.recovered.fetch_add(1, Ordering::Relaxed);
        match walked {
            Walked::Stopped(stop) => Recovered::Stopped(stop),
            Walked::On(..) | Walked::Left(_) => Recovered::Ran,
        }
    }
}

/// Whether a memory watch is armed: the process's bound, as the interpreter's own stores ask.
///
/// # Safety
///
/// `watch` is a live interpreter's `mwatch_hi`.
#[inline(always)]
unsafe fn watch_armed(watch: *const u32) -> bool {
    // SAFETY: the pointer is to the process's watch bound, set when the interpreter was made
    // and alive for the process; a racing write of it by the thread that arms a watch is a word.
    unsafe { watch.read_volatile() != 0 }
}

/// Whether the guest asked for the fault of a load from its null page: the process's switch,
/// as the interpreter's own loads ask.
///
/// # Safety
///
/// `switch` is a live interpreter's `null_page_faults`.
#[inline(always)]
unsafe fn null_page_asked(switch: *const u8) -> bool {
    // SAFETY: the pointer is to the process's switch, set when the interpreter was made and
    // alive for the process; a racing write of it by the thread that throws it is a byte.
    unsafe { switch.read_volatile() != 0 }
}

/// The low word of what a block answered.
const fn low_word(answer: u64) -> u32 {
    answer as u32
}

/// Where the way out a block answered is kept: the answer with its mark off.
#[inline(always)]
fn way_of(answer: u64) -> *const Way {
    core::ptr::with_exposed_provenance((answer & !A_WAY) as usize)
}

/// What the loop does after a block that left by a register's value and said which way out
/// that was ([`SEE_WAY`]): the way out is in the block's own word of the state. Answers the
/// record the line goes on to, if it does.
///
/// Where bit 0 of the value is the instruction set, the value names it and the guest goes
/// to the address without the bit; where it is not -- a Thumb write of the pc -- the value is
/// an address as a record's is, and the set is what the block's last record names. Either
/// way a value that is the address after the block's last record, where the line goes on,
/// is fallen into, as the interpreter falls into it, and is no arrival.
///
/// # Safety
///
/// `cxp` is a live interpreter's state that a block of a JIT just left under that mark.
#[cold]
#[inline(never)]
unsafe fn by_a_way(cxp: *mut Interpreter, target: u32) -> Option<Place> {
    // SAFETY: the contract above.
    let cx = unsafe { &mut *cxp };
    // SAFETY: by the same contract the word is where the block's way out is kept, which
    // stays where it is while the JIT lives.
    let way = unsafe { &*core::ptr::with_exposed_provenance::<Way>(cx.turns_from as usize) };
    let next = if way.interworks {
        cx.names_by_value(target);
        target & !1
    } else {
        if let Some(set) = way.names {
            cx.names(set);
        }
        target
    };
    cx.cpu.r[15] = next;
    if way.falls && next == way.after.pc {
        cx.tally.fell = cx.tally.fell.wrapping_add(1);
        Some(way.after)
    } else {
        cx.names_if_none_did(way.set);
        None
    }
}

#[cfg(test)]
mod tests {
    //! The loop over a state and a host made here. A "block" the host installs is a function of
    //! this file, so the loop runs whole -- arrive, look up, compile, enter, count, fall back --
    //! without a word of arm64 being run: what the words do is `m32run-jit`'s to say
    //! (`--jit-diff`, `--jit-slices`). The interpreter beside it is the real one. A block counts
    //! itself, and so does what stands in for one: [`counts_itself`] asks the emitter how long
    //! the block at the pc is, as the JIT did when it made it.
    //!
    //! The last tests are the exception: a block that goes round inside itself is words, and
    //! what a turn costs and leaves is what the words do. Those run the words, from pages this
    //! file maps for them ([`Mapped`]).

    use core::mem::zeroed;
    use core::sync::atomic::AtomicU8;

    use ios32_interpreter::{Host as InterpreterHost, run_loop};
    use ios32_ir::{Flags, NO_RECORD, Op, Record};

    use super::*;
    use crate::Refused;
    use crate::blocks::CACHE_SLOTS;
    use crate::cache::Guest;
    use crate::emit::BY_VALUE;
    use crate::emit::Flags as Flags2;

    const SENTINEL: u32 = 0xFFFF_0000;
    const BASE: u32 = 0x1000;
    const NO_CODE: u32 = 5;
    const STEP_LIMIT: Stop = Stop::StepLimit;
    // `Interpreter::run_flags`: an arrival on a verified record is the loop's own, and a compare
    // is answered with its branch.
    const RUN_FUSE: u8 = 1 << 0;
    const RUN_PLAIN_ARRIVAL: u8 = 1 << 2;
    const COND_UNVERIFIED: u8 = 0x80;

    fn record(op: Op) -> Record {
        Record {
            op: op as u16,
            cond: 14,
            flags: Flags::from_bits(0),
            // r0 and r1 are the stand-in block's own: no record here writes them.
            rd: 2,
            rn: 3,
            rm: 14,
            rs: 4,
            imm: 1,
            shift_type: 0xFF,
            shift_amt: 0,
            size: 4,
            extra: 0,
        }
    }

    // The interpreter's callbacks, for a state with no C++ behind it: an arrival that is not a
    // plain one is "no code here", a record nobody verified is verified where it lies, as
    // `verifyOnDemand` does it, and nothing is the host's.
    unsafe extern "C" fn no_arrival(
        _: *mut Interpreter,
        _: u64,
        _: *mut u64,
        _: *mut *const Record,
        _: *mut u32,
    ) -> u32 {
        NO_CODE
    }
    unsafe extern "C" fn no_host_op(_: *mut Interpreter, _: *const Record, _: u32, _: *mut u32) -> u32 {
        0
    }
    unsafe extern "C" fn verify(_: *mut Interpreter, rec: *const Record, _: u32) -> u32 {
        // SAFETY: the record is one of the test's own array, which it made mutable.
        unsafe { (*rec.cast_mut()).cond &= !COND_UNVERIFIED };
        0
    }
    unsafe extern "C" fn stored(_: u32, _: u32, _: u64) {}
    static CALLBACKS: InterpreterHost =
        InterpreterHost { arrive: no_arrival, host_op: no_host_op, unverified: verify, stored };
    static NO_WATCH: u32 = 0;
    static NO_NULL_PAGE: u8 = 0;

    /// A program, four bytes an instruction from [`BASE`], and the tables an interpreter reads
    /// it by: every record but the last falls into the next unless `breaks` names it.
    struct Program {
        code: Vec<Record>,
        pcmap: Vec<u32>,
        linear: Vec<u8>,
        /// For [`next_block`]: a word a record, where the way out of the block there is kept.
        ways: Vec<AtomicU64>,
    }

    impl Program {
        fn new(code: &[Record], breaks: &[usize]) -> Program {
            let mut linear = vec![0u8; code.len() / 8 + 1];
            for i in 0..code.len().saturating_sub(1) {
                if !breaks.contains(&i) {
                    linear[i / 8] |= 1 << (i % 8);
                }
            }
            let pcmap = (0..code.len() as u32).flat_map(|i| [i, NO_RECORD]).collect();
            // What the stand-ins keep of a program is by where its records are, and a program
            // made after another may be where that one was.
            MADE.with(|made| made.borrow_mut().clear());
            WAYS.with(|ways| ways.borrow_mut().clear());
            Program { code: code.to_vec(), pcmap, linear, ways: (0..code.len()).map(|_| AtomicU64::new(0)).collect() }
        }

        fn ops(ops: &[Op]) -> Program {
            Program::new(&ops.iter().map(|&op| record(op)).collect::<Vec<_>>(), &[])
        }

        /// A program of `len` records, each a line of its own, of which only those `at` names
        /// are anything and only theirs can be come to: the rest are noughts nobody has written,
        /// pages the system has not handed over, so that a program as long as the cache in front
        /// of the blocks costs the pages of the records it has.
        fn sparse(len: usize, at: &[(usize, Record)]) -> Program {
            MADE.with(|made| made.borrow_mut().clear());
            WAYS.with(|ways| ways.borrow_mut().clear());
            // SAFETY: a record, a word of the map and a way's word are integers, and nought is
            // one of each.
            let (mut code, ways) = unsafe {
                (
                    Box::<[Record]>::new_zeroed_slice(len).assume_init().into_vec(),
                    Box::<[AtomicU64]>::new_zeroed_slice(len).assume_init().into_vec(),
                )
            };
            let mut pcmap = vec![0u32; 2 * len];
            for &(index, rec) in at {
                code[index] = rec;
                (pcmap[2 * index], pcmap[2 * index + 1]) = (index as u32, NO_RECORD);
            }
            Program { code, pcmap, linear: vec![0u8; len / 8 + 1], ways }
        }

        /// A state over the program, at its first record.
        fn state(&mut self) -> Interpreter {
            let mut cx = self.shared_state();
            cx.code = self.code.as_mut_ptr();
            cx
        }

        /// The same over a program other states are over too: its records are read and never
        /// written, so none of them may be one nobody has verified.
        fn shared_state(&self) -> Interpreter {
            // SAFETY: every field of an `Interpreter` is an integer or a pointer, and nought is
            // one of each.
            let mut cx: Interpreter = unsafe { zeroed() };
            cx.code = self.code.as_ptr().cast_mut();
            cx.code_count = self.code.len() as u32;
            cx.pcmap = self.pcmap.as_ptr();
            cx.pcmap_base = BASE;
            cx.pcmap_count = self.pcmap.len() as u32;
            cx.linear = self.linear.as_ptr();
            cx.run_flags = RUN_PLAIN_ARRIVAL | RUN_FUSE;
            cx.host = &raw const CALLBACKS;
            cx.mwatch_hi = &raw const NO_WATCH;
            cx.mwatch_lo = &raw const NO_WATCH;
            cx.null_page_faults = &raw const NO_NULL_PAGE;
            // No check hangs on a state of these tests, and the plain loop reads none: the
            // word is the table's.
            cx.check = self.ways.as_ptr().cast_mut().cast();
            cx.cpu.r[15] = BASE;
            // FPSCR as an iPhone starts a thread with it, under which a block with NEON's float
            // arithmetic in it is entered (`ios32_interpreter::fp_mode`).
            cx.cpu.fpscr = ios32_interpreter::fp_mode::STANDARD;
            cx
        }
    }

    thread_local! {
        /// What the emitter makes of the line from each record -- how long the block is, how
        /// many of its records are a compare answered with its branch, how the line goes on
        /// -- asked of it once a record.
        static MADE: core::cell::RefCell<std::collections::HashMap<usize, Emitted>> =
            core::cell::RefCell::new(std::collections::HashMap::new());
        /// The ways out what stands in for a block has answered, by the block's first record
        /// and the address: each made once and kept, as a JIT keeps a block's.
        static WAYS: core::cell::RefCell<std::collections::HashMap<(usize, u32), &'static Way>> =
            core::cell::RefCell::new(std::collections::HashMap::new());
    }

    /// The record the state's pc is on, and what the emitter makes of the line from it.
    ///
    /// # Safety
    ///
    /// `state` is a test's own state, with its pc on a record of its program.
    unsafe fn block_at_pc(state: *mut Interpreter) -> (Place, Emitted) {
        // SAFETY: the contract above.
        let cx = unsafe { &*state };
        let pc = cx.cpu.r[15];
        // SAFETY: the pc is on a record of the program's, whose map has it.
        let index = unsafe { cx.pcmap.add(((pc - cx.pcmap_base) / 2) as usize).read() };
        // SAFETY: the map's number is a record's.
        let place = Place { at: unsafe { cx.code.add(index as usize) }, index, pc };
        let emitted = MADE.with(|made| {
            *made.borrow_mut().entry(place.at.addr()).or_insert_with(|| {
                // SAFETY: the place is a record of the state's tables.
                Emitter::new().block(unsafe { place.line(cx) }, pc, cx.slide, Turns::Asked)
            })
        });
        (place, emitted)
    }

    /// What a block answers that leaves for the address `next`: where its way out there is
    /// kept, under the mark of one. What stands in for a block makes the way out the block
    /// at the pc would have, of what the emitter says of the line there.
    ///
    /// # Safety
    ///
    /// As [`block_at_pc`]: asked before the stand-in moves the pc.
    unsafe fn leaves_for(state: *mut Interpreter, next: u32) -> u64 {
        // SAFETY: the contract above.
        let (place, emitted) = unsafe { block_at_pc(state) };
        let way: &'static Way = WAYS.with(|ways| {
            *ways.borrow_mut().entry((place.at.addr(), next)).or_insert_with(|| {
                // SAFETY: the shape is the emitter's of the line from the place.
                Box::leak(Box::new(unsafe { Way::to(place, emitted.records, emitted.shape, next) }))
            })
        });
        (&raw const *way).expose_provenance() as u64 | A_WAY
    }

    /// What a block does of its own counting, for what stands in for one: the records of the
    /// block at the pc added to the state's count of instructions, its pairs to theirs, and
    /// what is left of the slice less the records answered.
    ///
    /// # Safety
    ///
    /// `state` is a test's own state, with its pc on the record the loop just entered a block at.
    unsafe fn counts_itself(state: *mut Interpreter, left: u64) -> u64 {
        // SAFETY: the contract above.
        let (_, emitted) = unsafe { block_at_pc(state) };
        // SAFETY: the contract above.
        let cx = unsafe { &mut *state };
        let (records, pairs) = (u64::from(emitted.records), u64::from(emitted.shape.pairs));
        cx.steps += records;
        cx.fused_pairs += pairs;
        left - records
    }

    /// What stands in for a block: it counts itself in r0 and goes where r1 says, as an address
    /// a record named.
    unsafe extern "C" fn stand_in(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {
        // SAFETY: the tests hand the loop a state of their own.
        let left = unsafe { counts_itself(state, left) };
        // SAFETY: as above.
        let next = unsafe { leaves_for(state, (*state).cpu.r[1]) };
        // SAFETY: as above.
        let cx = unsafe { &mut *state };
        cx.cpu.r[0] += 1;
        Answer { next, left }
    }

    /// And one that goes where r1 says as a register's value would say it.
    unsafe extern "C" fn stand_in_by_value(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {
        // SAFETY: as above.
        let left = unsafe { counts_itself(state, left) };
        // SAFETY: as above.
        let cx = unsafe { &mut *state };
        cx.cpu.r[0] += 1;
        Answer { next: u64::from(cx.cpu.r[1]) | BY_VALUE, left }
    }

    struct TestHost {
        /// How many blocks there is room for.
        room: usize,
        installed: Vec<usize>,
        block: unsafe extern "C" fn(*mut Interpreter, u64, *mut u8) -> Answer,
    }

    impl TestHost {
        fn new() -> TestHost {
            TestHost { room: usize::MAX, installed: Vec::new(), block: stand_in }
        }
    }

    impl Host for TestHost {
        fn install(&mut self, words: &[u32], _entry: usize) -> Option<(usize, Entry)> {
            if self.installed.len() >= self.room {
                return None;
            }
            self.installed.push(words.len());
            let address = NonNull::new(self.block as *mut c_void)?;
            // SAFETY: the address is a function of the signature an entry has.
            Some((address.addr().get(), unsafe { Entry::at(address) }))
        }

        // What stands in for a block has no word to write over: nothing is linked.
        fn patch(&mut self, _at: usize, _word: u32) -> bool {
            false
        }
    }

    /// Runs `jit` over `cx` with r1 -- where the stand-in block goes next -- as given.
    fn run<const CHECK: bool>(jit: &Jit<TestHost, CHECK>, cx: &mut Interpreter, r1: u32, max_steps: u64) -> Stop {
        cx.cpu.r[1] = r1;
        // SAFETY: the state is the test's own, over tables that outlive the call, and the
        // stand-in blocks touch no memory.
        unsafe { jit.run(&raw mut *cx, max_steps) }
    }

    /// What `jit` says of itself once `cx` has handed in what it counted.
    fn stats<H: Host, const CHECK: bool>(jit: &Jit<H, CHECK>, cx: &mut Interpreter) -> Stats {
        jit.take(&mut cx.tally);
        jit.stats()
    }

    /// How many instructions `st` says were walked for `cause`.
    fn walked_for(st: &Stats, cause: Cause) -> u64 {
        st.walked_by[cause.number()]
    }

    // BASE: two adds and then UMAAL, a long multiply the emitter declines; BASE + 12: a return.
    const CODE: [Op; 4] = [Op::Add, Op::Add, Op::Umaal, Op::Bx];

    #[test]
    fn a_block_is_compiled_once_entered_and_counted_and_what_is_declined_is_the_interpreters() {
        let mut program = Program::ops(&CODE);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new());
        // The block of two adds leaves for the address after it, which is fallen into: the long
        // multiply is the interpreter's, and the return after it a block again, which goes back
        // to BASE as an arrival.
        let stop = run(&jit, &mut cx, BASE + 8, 4);
        assert_eq!((stop, cx.cpu.r[0], cx.steps), (STEP_LIMIT, 2, 4), "two blocks, and four instructions in all");
        assert_eq!(jit.host(|host| host.installed.len()), 2, "each block was installed once");
        assert_eq!(jit.stats().in_blocks + jit.stats().walked, 0, "the state has what it counted until it hands it in");
        let st = stats(&jit, &mut cx);
        assert_eq!((st.blocks, st.records, st.entries, st.interpreted), (2, 3, 2, 1));
        assert_eq!((st.in_blocks, st.walked), (3, 1), "of the slice's four, three in blocks and one walked");
        // The first block was arrived at and the second fallen into, from the walk between
        // them; the walk was fallen into, and what it walked is a long multiply.
        assert_eq!((st.slices, st.entered, st.fallen_into, st.walks, st.walks_arrived), (1, 2, 1, 1, 0));
        assert_eq!((walked_for(&st, Cause::Rest), st.walked_by.iter().sum::<u64>()), (1, 1));
        assert_eq!(st.words, jit.host(|host| host.installed.iter().sum::<usize>()) as u64);
        // The block of two records ran once and the block of one once.
        assert_eq!(st.ran_records, 2 + 1);
        assert_eq!(
            jit.declined()[Op::Umaal as usize],
            2,
            "BASE's block ended at it, and the record itself was asked about"
        );
        assert_eq!(jit.reasons()[Refused::NotMine as usize], 2);
        // What ran is forgotten when asked, and what was compiled is kept.
        jit.reset_run_stats();
        let st = jit.stats();
        assert_eq!((st.blocks, st.records, st.entries, st.interpreted, st.ran_records), (2, 3, 0, 0, 0));
        assert_eq!((st.in_blocks, st.walked, st.entered, st.walks, st.slices), (0, 0, 0, 0, 0));
    }

    #[test]
    fn what_a_jit_holds_is_said_by_part_from_what_it_made() {
        use crate::blocks::Info;
        use crate::shelf::{ALLOCATED, PAGE, given_as_measured, malloc_size};
        use crate::ways::Tail;
        let mut program = Program::ops(&CODE);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new());
        let none = jit.holding();
        assert_eq!(
            (none.charged(), none.cache_written, none.arrivals_asked),
            (none.lists, 0, 0),
            "nothing made, nothing held but the lists: no slot of the cache written, and no table of arrivals"
        );
        run(&jit, &mut cx, BASE + 8, 4);
        let held = jit.holding();
        // Three things made -- two blocks and the long multiply the emitter declined -- and two
        // blocks' tails, each a box the allocator rounded up as it rounds (`shelf::ALLOCATED`).
        // SAFETY: questions of the allocator's, of allocations of the sizes the JIT's are.
        let (info, tail) = unsafe {
            let info = std::alloc::alloc(std::alloc::Layout::new::<Info>());
            let tail = std::alloc::alloc(std::alloc::Layout::new::<Tail>());
            let sizes = (malloc_size(info.cast()) as u64, malloc_size(tail.cast()) as u64);
            std::alloc::dealloc(info, std::alloc::Layout::new::<Info>());
            std::alloc::dealloc(tail, std::alloc::Layout::new::<Tail>());
            sizes
        };
        assert!(
            (held.made, held.tails) == (3, 2)
                && given_as_measured(held.made_each, info)
                && given_as_measured(held.tail_each, tail),
            "{held:?}, against {info} and {tail} asked for alone"
        );
        assert!(info >= size_of::<Info>() as u64 && info % 16 == ALLOCATED.1, "{held:?}");
        // The cache's slots of the three records are on a page or two of its sixty-four
        // megabytes; the table of arrivals is the least there is, its mask's page written.
        assert_eq!((held.cache_span, held.arrivals_asked), (64 << 20, 4097 * 8));
        assert!([PAGE, 2 * PAGE].contains(&(held.cache_written as usize)), "{held:?}");
        assert!(held.arrivals_written >= PAGE as u64 && held.arrivals_written.is_multiple_of(PAGE as u64), "{held:?}");
        // The map behind the cache has three, in four buckets of an entry and a control byte
        // each and a group of control bytes; the two blocks are by where their words are.
        assert_eq!(held.by_key, 4 * 17 + 8);
        assert!(held.installed >= 2 * 80 && held.lines == 0 && held.links == 0, "{held:?}");
        // The whole is its parts, and the allocator counts the table whole and the cache not.
        let parts = held.cache_written
            + held.arrivals_written
            + 3 * held.made_each
            + 2 * held.tail_each
            + held.by_key
            + held.installed
            + held.lists;
        assert_eq!(held.charged(), parts);
        assert!(held.lists >= 8 * 285, "the blocks declined by opcode are among the lists: {held:?}");
        // Asked again, the same: nothing of it moves by being asked.
        assert_eq!(jit.holding(), held);
    }

    #[test]
    fn a_jit_that_counts_nothing_on_the_way_to_a_block_says_what_its_slices_ran() {
        // A session's JIT: no count of entries, and none of what a walk ran as it ran. What its
        // slices ran in blocks and what the interpreter walked of them is said all the same,
        // slice by slice, and is the whole of what they ran.
        let mut program = Program::ops(&CODE);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new()).uncounted();
        // Twice from BASE: the adds, the multiply walked, and the return.
        for round in 1..=2u64 {
            cx.cpu.r[15] = BASE;
            assert_eq!(run(&jit, &mut cx, BASE + 8, 4), STEP_LIMIT);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.entries, st.interpreted, st.ran_records), (0, 0, 0), "nothing is counted on the way");
            assert_eq!((st.in_blocks, st.walked), (3 * round, round));
            assert_eq!(st.in_blocks + st.walked, cx.steps, "the two are every instruction the slices ran");
            assert_eq!((st.slices, st.entered, st.fallen_into, st.walks), (round, 2 * round, round, round));
        }
        // A slice too short for the block it begins in is walked, all of it, and for that.
        cx.cpu.r[15] = BASE;
        assert_eq!(run(&jit, &mut cx, BASE + 8, 1), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!((st.in_blocks, st.walked, cx.steps), (6, 3, 9));
        assert_eq!((st.entered, st.walks, st.walks_arrived), (4, 3, 1), "arrived at, and walked");
        assert_eq!((walked_for(&st, Cause::Rest), walked_for(&st, Cause::SliceEnd)), (2, 1));
        // And a slice of nothing adds nothing but itself.
        assert_eq!(run(&jit, &mut cx, BASE + 8, 0), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!((st.in_blocks, st.walked, st.entered, st.walks, st.slices), (6, 3, 4, 3, 4));
    }

    #[test]
    fn a_walk_is_counted_by_why_its_records_are_the_interpreters() {
        // FPSCR read into a core register, a long multiply and FPSCR read again between two
        // adds: a stretch of three the emitter takes no form of, walked in one go and counted
        // by what each is. Then an operand rotated through the carry, which is a form of an
        // opcode it takes.
        let through_the_carry = Record { flags: Flags::REG_OPERAND, shift_type: 4, ..record(Op::And) };
        let code = [
            record(Op::Add),
            record(Op::VmrsCore),
            Record { rd: 5, rs: 6, ..record(Op::Umaal) },
            record(Op::VmrsCore),
            record(Op::Add),
            through_the_carry,
            record(Op::Add),
        ];
        /// A block of one record, which goes on to the record after it.
        unsafe extern "C" fn one_record(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {
            // SAFETY: the tests hand the loop a state of their own.
            let next = unsafe { leaves_for(state, (*state).cpu.r[15].wrapping_add(4)) };
            // SAFETY: as above.
            Answer { next, left: unsafe { counts_itself(state, left) } }
        }
        let mut memory = [0u8; 64];
        let mut program = Program::new(&code, &[]);
        let mut cx = program.state();
        cx.base = memory.as_mut_ptr();
        cx.cpu.r[3] = 8;
        let mut host = TestHost::new();
        host.block = one_record;
        let jit = Jit::new(host).uncounted();
        // The first add's block falls into the stretch, the block after it into the shift,
        // and the last add's block is fallen into from that walk.
        let stop = run(&jit, &mut cx, 0, 7);
        assert_eq!((stop, cx.steps), (STEP_LIMIT, 7));
        let st = stats(&jit, &mut cx);
        assert_eq!(
            (st.in_blocks, st.walked, st.entered, st.fallen_into, st.walks, st.walks_arrived),
            (3, 4, 3, 2, 2, 0)
        );
        assert_eq!(
            (walked_for(&st, Cause::VfpArithmetic), walked_for(&st, Cause::Rest), walked_for(&st, Cause::Form)),
            (2, 1, 1)
        );
        assert_eq!(st.walked_by.iter().sum::<u64>(), st.walked);
        // A slice that ends inside the stretch walks the first two of the three: counted
        // record by record, and the same by cause.
        jit.reset_run_stats();
        cx.cpu.r[15] = BASE + 4;
        assert_eq!(run(&jit, &mut cx, SENTINEL, 2), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!((st.walked, st.entered, st.walks, st.walks_arrived), (2, 0, 1, 1));
        assert_eq!((walked_for(&st, Cause::VfpArithmetic), walked_for(&st, Cause::Rest)), (1, 1));
    }

    #[test]
    fn a_block_that_answers_it_was_not_entered_is_walked_and_counted_for_that() {
        // Two adds of doubles and a return: one block, which asks FPSCR. What stands in for
        // it answers as the block does: not entered while FPSCR has a length, and otherwise
        // the address after it, as a block of its two records that ran.
        const LENGTH: u32 = 3 << 16;
        unsafe extern "C" fn asks(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {
            // SAFETY: the tests hand the loop a state of their own.
            if unsafe { (*state).cpu.fpscr } & 0x0037_0000 != 0 {
                // Nothing counted, and what is left as it was handed.
                return Answer { next: BY_VALUE | NOT_ENTERED, left };
            }
            // SAFETY: as above.
            let left = unsafe { counts_itself(state, left) };
            // SAFETY: as above.
            let next = unsafe { leaves_for(state, (*state).cpu.r[1]) };
            // SAFETY: as above.
            let cx = unsafe { &mut *state };
            cx.cpu.r[0] += 1;
            Answer { next, left }
        }
        let double = |op| Record { rd: 8, rn: 9, rm: 10, extra: 1, ..record(op) };
        let code = [double(Op::Vadd), double(Op::Vadd), record(Op::Umaal), record(Op::Add)];
        let mut program = Program::new(&code, &[]);
        let mut cx = program.state();
        let mut host = TestHost::new();
        host.block = asks;
        let jit = Jit::new(host);
        // Entered: the block's two records, counted as a block's.
        assert_eq!(run(&jit, &mut cx, BASE + 8, 2), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!((cx.cpu.r[0], cx.steps, cx.cpu.r[15]), (1, 2, BASE + 8));
        assert_eq!((st.in_blocks, st.walked, st.entered, st.entries, st.walks), (2, 0, 1, 1, 0));
        // With a length set it answers that it was not entered: the interpreter walks its two
        // records -- each of them four adds now, on a run of registers -- and they are counted
        // as walked for that and as no block's; the count of entries is taken back.
        jit.reset_run_stats();
        cx.cpu.fpscr = LENGTH;
        cx.cpu.r[15] = BASE;
        let before = cx.steps;
        assert_eq!(run(&jit, &mut cx, BASE + 8, 2), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!(
            (cx.cpu.r[0], cx.steps - before, cx.cpu.r[15]),
            (1, 2, BASE + 8),
            "no block ran, and two records did"
        );
        assert_eq!((st.in_blocks, st.walked, st.entered, st.entries, st.interpreted), (0, 2, 0, 0, 2));
        assert_eq!((st.walks, st.walks_arrived, walked_for(&st, Cause::NotEntered)), (1, 1, 2));
        assert_eq!(st.walked_by.iter().sum::<u64>(), st.walked);
        // The walk goes no further than the block would have: the long multiply after it is
        // asked about by itself, and is walked for what it is.
        jit.reset_run_stats();
        cx.cpu.r[15] = BASE;
        assert_eq!(run(&jit, &mut cx, BASE + 8, 3), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!((st.walks, walked_for(&st, Cause::NotEntered), walked_for(&st, Cause::Rest)), (2, 2, 1));
        // And with the length gone the same block is entered again.
        jit.reset_run_stats();
        cx.cpu.fpscr = 0;
        cx.cpu.r[15] = BASE;
        assert_eq!(run(&jit, &mut cx, BASE + 8, 2), STEP_LIMIT);
        let st = stats(&jit, &mut cx);
        assert_eq!((cx.cpu.r[0], st.in_blocks, st.walked, st.entered), (2, 2, 0, 1));
        assert_eq!(jit.host(|host| host.installed.len()), 1, "one block, made once");
    }

    #[test]
    fn an_interpreter_that_runs_long_hands_in_what_it_counted_by_itself() {
        // Blocks of 192 adds, one falling into the next: a slice of one more instruction than
        // the threshold has handed everything in at its end, and a short one after it has not.
        let code = vec![record(Op::Add); 192 * 400];
        let mut program = Program::new(&code, &[]);
        let mut cx = program.state();
        cx.cpu.r[5] = 192 * 4;
        let mut host = TestHost::new();
        host.block = next_block::<192>;
        let jit = Jit::new(host).uncounted();
        let slice = (HAND_IN / 192 + 1) * 192;
        assert_eq!(run(&jit, &mut cx, BASE, slice), STEP_LIMIT);
        let st = jit.stats();
        assert_eq!((st.in_blocks, st.walked, st.entered, st.slices), (slice, 0, slice / 192, 1));
        assert_eq!(st.fallen_into, slice / 192 - 1, "all but the first, which was arrived at");
        // A miss a block, its first time: no two records of the program share a slot of the cache,
        // as the 342 blocks of 192 records did when the cache had 16,384 slots.
        assert_eq!((st.missed, st.found_behind), (slice / 192, 0));
        (cx.cpu.r[15], cx.cpu.r[10]) = (BASE, 0);
        assert_eq!(run(&jit, &mut cx, BASE, 192), STEP_LIMIT);
        // What the JIT keeps itself it keeps at once: the arrival at BASE, made the long way,
        // found its block in the cache and showed its door in the table of arrivals.
        assert_eq!(jit.stats(), Stats { doors: 1, ..st }, "the state has it yet");
        assert_eq!((cx.tally.steps, cx.tally.slices, cx.tally.arrived, cx.tally.fell), (192, 1, 1, 0));
    }

    /// A block of `RECORDS` records that goes on by r5 from where r1 says it is, and says so as
    /// a block's words do: by where its way out to that address is kept. A block's words load
    /// that from behind themselves; this reads it from a table the state has in the word of
    /// a check it has none of ([`Program::state`]), a way out a block in the order a slice
    /// comes to them, with r10 saying which is next -- made the first time the block
    /// leaves. It counts itself as a block's words do: its records added to the state's
    /// count, and taken from what is left.
    unsafe extern "C" fn next_block<const RECORDS: u64>(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {
        // SAFETY: the tests hand the loop a state of their own, with its pc on the block.
        let cx = unsafe { &mut *state };
        // SAFETY: the table has a word a record of the program, and a slice comes to no more
        // blocks than that.
        let kept = unsafe { &*cx.check.cast::<AtomicU64>().add(cx.cpu.r[10] as usize) };
        let mut way = kept.load(Ordering::Relaxed);
        if way == 0 {
            // SAFETY: the pc is where the loop entered the block, and nothing has moved it.
            way = unsafe { made_way(state, kept) };
        }
        // The next block's is the next, where there is a next block.
        cx.cpu.r[10] += u32::from(cx.cpu.r[5] != 0);
        cx.cpu.r[1] = cx.cpu.r[1].wrapping_add(cx.cpu.r[5]);
        cx.steps = cx.steps.wrapping_add(RECORDS);
        Answer { next: way, left: left.wrapping_sub(RECORDS) }
    }

    /// The way out [`next_block`] found nothing kept of: made, and kept.
    ///
    /// # Safety
    ///
    /// As [`leaves_for`].
    #[cold]
    #[inline(never)]
    unsafe fn made_way(state: *mut Interpreter, kept: &AtomicU64) -> u64 {
        // SAFETY: the contract above.
        let way = unsafe { leaves_for(state, (*state).cpu.r[1].wrapping_add((*state).cpu.r[5])) };
        kept.store(way, Ordering::Relaxed);
        way
    }

    // What the loop costs is counted on a Mac alone: the count is the instructions the process
    // retired as Darwin's `proc_pid_rusage` says them, and the bounds are of the Apple build's words.
    #[cfg(target_os = "macos")]
    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, buffer: *mut u64) -> i32;
        fn getpid() -> i32;
    }

    /// The host instructions this process has retired: `ri_instructions` of the fourth
    /// `rusage_info`.
    #[cfg(target_os = "macos")]
    fn retired() -> u64 {
        let mut info = [0u64; 64];
        // SAFETY: the fourth flavour is thirty-six words, and the buffer is longer.
        assert_eq!(unsafe { proc_pid_rusage(getpid(), 4, info.as_mut_ptr()) }, 0);
        info[31]
    }

    /// The host instructions a session's JIT runs for `slices` slices of `steps` over `code`,
    /// each from BASE with r1 and r5 as given, in blocks that are `block` -- a [`next_block`]
    /// of the length the blocks are: the least of seven turns, after a slice that compiles.
    /// And what the JIT counted of a turn. Many slices a turn, because reading the count is a
    /// system call of some thousands itself.
    #[cfg(target_os = "macos")]
    fn slices_cost(
        code: &[Record],
        block: unsafe extern "C" fn(*mut Interpreter, u64, *mut u8) -> Answer,
        r1: u32,
        r5: u32,
        steps: u64,
        slices: u64,
    ) -> (u64, Stats) {
        slices_cost_of(code, block, r1, r5, steps, slices, true)
    }

    /// The same of a JIT that links, or of one that does not: which shows no door in its
    /// table of arrivals either, and makes every arrival.
    #[cfg(target_os = "macos")]
    fn slices_cost_of(
        code: &[Record],
        block: unsafe extern "C" fn(*mut Interpreter, u64, *mut u8) -> Answer,
        r1: u32,
        r5: u32,
        steps: u64,
        slices: u64,
        links: bool,
    ) -> (u64, Stats) {
        let mut program = Program::new(code, &[]);
        let mut cx = program.state();
        let mut host = TestHost::new();
        host.block = block;
        let jit = Jit::new(host).uncounted();
        let jit = if links { jit } else { jit.without_links() };
        cx.cpu.r[5] = r5;
        assert_eq!(run(&jit, &mut cx, r1, steps), STEP_LIMIT);
        let mut least = u64::MAX;
        for _ in 0..7 {
            stats(&jit, &mut cx);
            jit.reset_run_stats();
            let before = retired();
            for _ in 0..slices {
                (cx.cpu.r[15], cx.cpu.r[10]) = (BASE, 0);
                assert_eq!(run(&jit, &mut cx, r1, steps), STEP_LIMIT);
            }
            least = least.min(retired() - before);
        }
        (least, stats(&jit, &mut cx))
    }

    /// What the loop costs between two blocks, in host instructions: what a block costs before
    /// its first word and after its last, which is what a session pays for a block of three
    /// records as for one of thirty. Held here because it is the JIT's whole cost wherever the
    /// blocks are short, and because what a session's JIT counts of itself is counted on this
    /// path: one count a block, in the state. The numbers are with the instructions of the
    /// block that stands in, which counts itself as a block's words do: its records added to
    /// the state's count, three words, and taken from what is left, one.
    ///
    /// Measured by this test at the tree before anything was counted there, and with the
    /// counts: a block arrived at 121.03 and 121.03, a block fallen into 74.54 and 75.79; a walk
    /// 61.54 beside its records and 85.30, a record walked 74.00 and 74.00. And at the tree
    /// before a block counted itself, and with it, on one host: a block arrived at 120.03 and
    /// 118.03, a block fallen into 72.81 and 70.83 -- the block's four words of counting and
    /// the loop's way to it are two less together than the loop's way was alone; a walk 82.27
    /// and 84.26 beside its records, which is a block of one and the walk after it at what
    /// they were, 227.1; a record walked 72.00 and 72.00.
    ///
    /// And at the tree before a block's way out was a branch a link is written over, and with
    /// it: a block arrived at 118.03 and 131.03, a block fallen into 70.83 and 85.01, a walk
    /// 84.26 and 90.09. Eleven or twelve of the thirteen are the stand-in's and not the
    /// loop's: a block's words load where their way out is kept from behind themselves, in
    /// one word, and what stands in for them here finds it in a table, by a count it keeps.
    /// The loop itself is two more a block -- the way out noted for a link, and asked about
    /// on the way to whatever comes next -- which is what two blocks of real words that
    /// branch to each other cost with no link made, 119.03 for 117.03 (`a_turn_costs`). A
    /// block is held to two over what it is now, and a walk and its record likewise.
    ///
    /// And at the tree before the loop had a table of arrivals in front of its arrival, and
    /// with it: a block arrived at 131.03 and 131.03 where the arrival is made -- of a JIT
    /// that links nothing, whose loop is made apart (`Jit::run_as`, a function for each)
    /// and has nothing in it that asks -- and 115.03 where the table answers it, sixteen
    /// fewer: the arrival's own fifty or so -- the sentinel, the stub range, the trap range,
    /// the stand-ins' span, the map's bounds and its load, the record's bounds, verified,
    /// the set named, the set cleared -- for some thirty-five of the table's: the pc noted,
    /// the set named, the cell, the mask, the slot, the address, the set and the image
    /// compared, the state left as the arrival leaves it, and the count of it. What was
    /// made of the record is asked of the cache in front of the blocks after it, as after
    /// any arrival. A block fallen into is 85.02 for 85.01, a walk 89.08 for 90.09 and a
    /// record walked 72.00 for 72.04; two blocks of real words that branch to each other
    /// with no link made, 117.03 for 119.03.
    ///
    /// What the table answers is the head of what was made of the record, and carried to the
    /// block's entry it would spare that lookup -- eight host instructions (the slot's number,
    /// where the slots are, the slot's address, the slot, whether it shows anything, its
    /// record, the compare, the branch), not the fifteen the plan put on it. It is not
    /// carried: no form of it was found that costs a block fallen into nothing, which is the
    /// path that has to stay what it is. At the tree whose cache has a slot to a record (a
    /// block arrived at 131.03, by the table 115.03, fallen into 85.04): the answer held
    /// beside the place and asked where the cache is, 111.03 and 88.00; the arm the table
    /// answers entering the block itself and the answer seen to after either way's call,
    /// 111.03 and 88.01, and with the two questions read again from the state 112.03 and
    /// 88.02; one call of the block, after the two ways' join, 111.03 and 88.01; the arm
    /// a whole copy of the entry and of what follows it, joining nothing but at the loop's
    /// head, 112.03 and 89.01; and out of the loop's words, a function of its own, 140.03
    /// by the table. The disassembly says why: the loop is one function of some 7,250
    /// instructions with the interpreter's walk in it, every value it keeps from one block
    /// to the next is in a callee-saved register or the frame already, and a second way
    /// into a block's call has the compiler keep one more of them in the frame on every
    /// way through the loop -- the null page's switch's address, the address of the
    /// register file's doubles -- the fall too. (7f tried it held beside the place: eleven
    /// more on the way to a block fallen into.)
    ///
    /// Where the gain is, is where no loop is come to at all (`a_turn_costs`): two blocks
    /// of real words that go to each other by what a register holds -- a count and a `bx`
    /// each -- are 115.03 a block arrived at and 38.03 where each way out asks the table
    /// itself and goes on into the block it finds.
    ///
    /// And at the tree before the guest's registers and flags went from block to block in the
    /// host's (`crate::cache`), and with it, by the words: two blocks linked to each other
    /// 36.53 and 18.53 a block, the eighteen the stores and loads of the registers and the
    /// flags on either side of the link; by the table, 38.03 and 35.03 (blocks of a count and a
    /// `bx` touch little). The loop's way into a block and back is the dearer for it: the two
    /// with no link made 117.03 and 136.03, and the two of a count and a `bx` arrived at 115.03
    /// and 150.03 -- every register loaded and stored, the flags brought and written, and the
    /// last three homes pushed and popped, where a block of a few registers had loaded and
    /// stored those. The numbers of this test's own blocks, which stand in for words, do not
    /// move.
    ///
    /// And at the tree before the interpreter's own run walked the line in stretches, counted at
    /// their ends (`ios32_interpreter::run_loop`), and with it: a block arrived at 131.03 and
    /// 131.03, by the table 115.03 and 116.03, fallen into 84.98 and 86.00, a walk 89.11 and
    /// 92.10 beside its records, a record walked 65.00 and 65.00 -- with every block a branch
    /// goes to begun on sixteen bytes (`.cargo/config.toml`) and `Op::from_u16` one comparison,
    /// which came with it. The JIT's walk is not walked in stretches: it is the loop a record at
    /// a time, as it was, and only its counts are kept the stretch's way, because walked so it
    /// was 140.78 a walk and 53.09 a record and a block arrived at or fallen into four more; a
    /// walk here is a record or a few the emitter declined.
    ///
    /// The process's count is every thread's, so it is run alone:
    /// `cargo test --release -p ios32-jit what_the_loop_costs`, which `make rust-check` and
    /// `make rust-check-apple` do, on a Mac.
    #[test]
    #[cfg(target_os = "macos")]
    #[cfg_attr(debug_assertions, ignore = "host instructions are a release build's to count")]
    fn what_the_loop_costs_between_blocks_is_held() {
        const BLOCKS: u64 = 200_000;
        // Every block arrived at: four adds and a return, and the block answers BASE again.
        // By an arrival made, of a JIT that shows no door; and by the table of arrivals.
        let arrived = [record(Op::Add), record(Op::Add), record(Op::Add), record(Op::Add), record(Op::Bx)];
        let (cost, st) = slices_cost_of(&arrived, next_block::<5>, BASE, 0, 5 * BLOCKS, 1, false);
        let a_block = cost as f64 / BLOCKS as f64;
        println!("a block arrived at: {a_block:.2} host instructions");
        assert_eq!((st.entered, st.fallen_into, st.walks, st.slices, st.tabled), (BLOCKS, 0, 0, 1, 0));
        assert!(a_block <= ARRIVED_AT, "a block arrived at costs {a_block:.2} host instructions, over {ARRIVED_AT}");
        let (cost, st) = slices_cost(&arrived, next_block::<5>, BASE, 0, 5 * BLOCKS, 1);
        let a_block = cost as f64 / BLOCKS as f64;
        println!("a block arrived at by the table of arrivals: {a_block:.2} host instructions");
        assert_eq!((st.entered, st.fallen_into, st.walks, st.slices, st.tabled), (BLOCKS, 0, 0, 1, BLOCKS));
        assert!(a_block <= TABLED, "an arrival the table answers costs {a_block:.2} host instructions, over {TABLED}");
        // Every block fallen into: a line of adds, cut where a block is as long as one may be. Two
        // hundred of them, which no two share a slot of the cache in front.
        let line = vec![record(Op::Add); 192 * 200];
        let (cost, st) = slices_cost(&line, next_block::<192>, BASE, 192 * 4, 192 * 199, 1_000);
        let a_block = cost as f64 / 199_000.0;
        println!("a block fallen into: {a_block:.2} host instructions");
        assert_eq!((st.entered, st.fallen_into, st.walks, st.slices), (199_000, 198_000, 0, 1_000));
        assert!(a_block <= FALLEN_INTO, "a block fallen into costs {a_block:.2} host instructions, over {FALLEN_INTO}");
        // A block of one add fallen into and a walk of k REVSH after it (a byte reversal the emitter
        // declines, as cheap to the interpreter as an add), two thousand times over: what a walk costs
        // beside its records, and what a record does.
        const UNITS: u64 = 2_000;
        let unit_costs = |k: usize| {
            let unit = core::iter::once(record(Op::Add))
                .chain(core::iter::repeat_n(Record { rd: 6, rm: 9, ..record(Op::Revsh) }, k));
            let code: Vec<Record> = (0..UNITS).flat_map(|_| unit.clone()).collect();
            let bytes = 4 * (1 + k as u32);
            let steps = (UNITS - 1) * (1 + k as u64);
            let (cost, st) = slices_cost(&code, next_block::<1>, (BASE + 4).wrapping_sub(bytes), bytes, steps, 100);
            assert_eq!(
                (st.entered, st.walks, st.walked),
                (100 * (UNITS - 1), 100 * (UNITS - 1), 100 * (UNITS - 1) * k as u64)
            );
            assert_eq!(st.walked_by[Cause::Rest.number()], st.walked);
            cost as f64 / (100 * (UNITS - 1)) as f64
        };
        let (one, nine) = (unit_costs(1), unit_costs(9));
        let (a_record, a_walk) = ((nine - one) / 8.0, one - (nine - one) / 8.0 - a_block);
        println!("a walk: {a_walk:.2} host instructions and {a_record:.2} a record");
        assert!(
            a_record <= A_RECORD_WALKED,
            "a record walked costs {a_record:.2} host instructions, over {A_RECORD_WALKED}"
        );
        assert!(a_walk <= A_WALK, "a walk costs {a_walk:.2} host instructions beside its records, over {A_WALK}");
        // And a turn a block takes inside itself, by the words: see `a_turn_costs`.
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        words::a_turn_costs();
        // And what the null page's guard costs a load: see `a_guard_costs`.
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        words::a_guard_costs();
    }

    /// The most a block may cost the loop, its own count of itself and the finding of its way
    /// out together: two host instructions over what they are.
    #[cfg(target_os = "macos")]
    const ARRIVED_AT: f64 = 133.1;
    #[cfg(target_os = "macos")]
    const FALLEN_INTO: f64 = 87.1;
    /// And a block arrived at where the table of arrivals answered the arrival.
    #[cfg(target_os = "macos")]
    const TABLED: f64 = 117.1;
    /// The most a turn inside a block may cost over the words of its records: the branch's
    /// condition, what is left, whether that is enough, and the branch back.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    const A_TURN: f64 = 6.0;
    /// And the most a block entered by a link may: what is in front of its first record and
    /// behind its last where the loop is not -- the count, the condition made a value, the
    /// way out, the test of what is left and the count of the entry. Nothing of the guest's
    /// registers or flags: those stay in the host's.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    const A_LINK: f64 = 15.6;
    /// And the most a block of a count and a `bx` may, entered from the way out by a
    /// register's value of another like it: its own count, the asking of the table of
    /// arrivals on the way out, and on the way in what a link's entry asks.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    const A_PROBE: f64 = 40.0;
    /// And the most the null page's guard may cost a load in a block, over the same block made
    /// without guards: its two words, the shift and the branch not taken.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    const A_GUARD: f64 = 2.05;
    /// And a walk: what the interpreter's own loop costs a record, and what the way into and
    /// out of a walk does, where every record of it has one cause.
    #[cfg(target_os = "macos")]
    const A_RECORD_WALKED: f64 = 75.0;
    #[cfg(target_os = "macos")]
    const A_WALK: f64 = 94.1;

    #[test]
    fn an_arrival_at_a_stand_in_is_the_hosts_through_the_jit_however_many_there_are() {
        use ios32_interpreter::Standin;
        // Two blocks of an add and a return each, the second eight bytes after the first, and a
        // third after that. The stand-in block goes where r1 says, so every block is left by
        // an arrival.
        let code = [Op::Add, Op::Bx, Op::Add, Op::Bx, Op::Add, Op::Bx];
        let mut program = Program::new(&code.map(record), &[1, 3]);
        let tell = |cx: &mut Interpreter, table: &[Standin]| {
            cx.standins = table.as_ptr();
            cx.standin_count = table.len() as u32;
            cx.standin_range = match (table.first(), table.last()) {
                (Some(first), Some(last)) => (u64::from(last.addr - first.addr + 2) << 32) | u64::from(first.addr),
                _ => 0,
            };
        };
        let jit = Jit::new(TestHost::new());
        // No stand-in: BASE's block goes to BASE + 8, whose block goes there again, to the
        // slice's end.
        let mut cx = program.state();
        assert_eq!(run(&jit, &mut cx, BASE + 8, 6), STEP_LIMIT);
        assert_eq!((cx.cpu.r[0], cx.steps, cx.cpu.r[15]), (3, 6, BASE + 8));
        // Stand-ins at BASE + 8 and far above: the arrival at BASE + 8 is asked of the host,
        // which here has nothing at any address, and the block there is not entered.
        let two = [Standin { addr: BASE + 8, id: 1 }, Standin { addr: 0x9000, id: 2 }];
        let mut cx = program.state();
        tell(&mut cx, &two);
        let stop = run(&jit, &mut cx, BASE + 8, 6);
        assert!(matches!(stop, Stop::Host(reason) if reason.reason() == NO_CODE), "{stop:?}");
        assert_eq!((cx.cpu.r[0], cx.steps, cx.cpu.r[15]), (1, 2, BASE + 8), "BASE's block ran, and no other");
        // Three, none of them at BASE + 8, which lies between two of them: it is landed on as
        // with none, and its block runs.
        let three =
            [Standin { addr: BASE + 4, id: 1 }, Standin { addr: BASE + 16, id: 2 }, Standin { addr: 0x9000, id: 3 }];
        let mut cx = program.state();
        tell(&mut cx, &three);
        assert_eq!(run(&jit, &mut cx, BASE + 8, 6), STEP_LIMIT);
        assert_eq!((cx.cpu.r[0], cx.steps, cx.cpu.r[15]), (3, 6, BASE + 8));
        // ...and an arrival at the one of them that begins a block is the host's: BASE + 16.
        let mut cx = program.state();
        tell(&mut cx, &three);
        let stop = run(&jit, &mut cx, BASE + 16, 6);
        assert!(matches!(stop, Stop::Host(reason) if reason.reason() == NO_CODE), "{stop:?}");
        assert_eq!((cx.cpu.r[0], cx.steps, cx.cpu.r[15]), (1, 2, BASE + 16));
    }

    #[test]
    fn a_slice_ends_where_the_interpreters_would_and_a_block_longer_than_what_is_left_is_not_entered() {
        // Four adds and a return: one block of five records.
        let code = [Op::Add, Op::Add, Op::Add, Op::Add, Op::Bx];
        for budget in 0..=7 {
            let mut program = Program::ops(&code);
            let (mut jitted, mut interpreted) = (program.state(), program.state());
            interpreted.cpu.r[14] = BASE;
            let jit = Jit::new(TestHost::new());
            let stop = run(&jit, &mut jitted, BASE, budget);
            // SAFETY: the state is the test's own, and no record touches memory.
            let wanted = unsafe { run_loop::<false>(&raw mut interpreted, budget) };
            assert_eq!(stop, wanted, "{budget}");
            assert_eq!((jitted.steps, jitted.stop_pc), (interpreted.steps, interpreted.stop_pc), "{budget}");
            assert_eq!(jitted.cpu.r[15], interpreted.cpu.r[15], "{budget}");
            // With less than five left the interpreter ran every instruction of the slice, and
            // with five or more the block ran once -- and what was left over after it, short
            // of five again, was the interpreter's.
            let st = jit.stats();
            assert_eq!((st.entries, st.interpreted), (budget / 5, budget % 5), "{budget}");
        }
    }

    #[test]
    fn the_loop_ends_at_the_sentinel_and_where_the_interpreter_stops() {
        let mut program = Program::ops(&CODE);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new());
        assert_eq!(run(&jit, &mut cx, SENTINEL, 100), Stop::Returned);
        assert_eq!((cx.cpu.r[0], cx.cpu.r[15], cx.steps), (1, SENTINEL, 2));
        // An address with no record: no block, and the interpreter's arrival says why it stopped.
        cx.cpu.r[15] = BASE;
        let stop = run(&jit, &mut cx, 0x8000, 100);
        assert!(matches!(stop, Stop::Host(reason) if reason.reason() == NO_CODE), "{stop:?}");
        assert_eq!((cx.cpu.r[15], cx.stop_pc), (0x8000, 0x8000));
        // Nothing to do: a budget of nought is spent at once, with the pc where it was.
        cx.cpu.r[15] = BASE;
        assert_eq!(run(&jit, &mut cx, SENTINEL, 0), STEP_LIMIT);
        assert_eq!((cx.cpu.r[0], cx.cpu.r[15], cx.stop_pc), (2, BASE, BASE));
    }

    #[test]
    fn what_was_compiled_is_dropped_and_made_again_when_the_null_page_switch_changes() {
        // An add, a load and a return: one block, which has a guard's three words more when it
        // is made with the null page's fault asked for.
        let load = Record { rd: 2, rn: 3, flags: Flags::from_bits(1 << 2), ..record(Op::Ldr) };
        let mut program = Program::new(&[record(Op::Add), load, record(Op::Bx)], &[]);
        let mut cx = program.state();
        let switch = core::cell::Cell::new(0u8);
        cx.null_page_faults = switch.as_ptr();
        let jit = Jit::new(TestHost::new());
        let words = |jit: &Jit<TestHost>| jit.host(|host| host.installed.clone());
        assert_eq!(run(&jit, &mut cx, BASE, 6), STEP_LIMIT);
        let plain = words(&jit);
        assert_eq!((plain.len(), jit.stats().entries), (1, 2), "made once, entered twice");
        // The switch thrown: the next block entered is one made since, with its guard.
        switch.set(1);
        assert_eq!(run(&jit, &mut cx, BASE, 6), STEP_LIMIT);
        let guarded = words(&jit);
        assert_eq!(guarded.len(), 2, "made again, once");
        assert_eq!(guarded[1], plain[0] + 3, "with the guard's two words and the word behind the return");
        assert_eq!(run(&jit, &mut cx, BASE, 6), STEP_LIMIT);
        assert_eq!(words(&jit).len(), 2, "and not a third time while the switch stays");
        // Thrown back: made again without one. What was compiled stays counted.
        switch.set(0);
        assert_eq!(run(&jit, &mut cx, BASE, 3), STEP_LIMIT);
        assert_eq!(words(&jit), [plain[0], plain[0] + 3, plain[0]]);
        let st = jit.stats();
        assert_eq!((st.blocks, st.records, cx.steps), (3, 9, 21));
        assert_eq!(st.entries, 7, "the blocks that were dropped keep the count of their entries");
        // The mistake of leaving the cache in front of the blocks as it is where they are
        // forgotten: the switch thrown, the block made without a guard is found and entered.
        let mut program = Program::new(&[record(Op::Add), load, record(Op::Bx)], &[]);
        let mut cx = program.state();
        cx.null_page_faults = switch.as_ptr();
        let kept = Jit::mutated_by(TestHost::new(), Some(Mutation::CacheKept));
        assert_eq!(run(&kept, &mut cx, BASE, 6), STEP_LIMIT);
        switch.set(1);
        assert_eq!(run(&kept, &mut cx, BASE, 6), STEP_LIMIT);
        assert_eq!(kept.host(|host| host.installed.clone()), [plain[0]], "nothing made again: the old block ran");
        assert_eq!(kept.stats().entries, 4);
    }

    #[test]
    fn a_block_the_host_has_no_room_for_is_interpreted_and_not_asked_for_again() {
        let mut program = Program::ops(&[Op::Add, Op::Add, Op::Add]);
        let mut cx = program.state();
        let mut host = TestHost::new();
        host.room = 0;
        let jit = Jit::new(host);
        assert_eq!(run(&jit, &mut cx, 0, 2), STEP_LIMIT);
        assert_eq!((cx.cpu.r[15], cx.steps), (BASE + 8, 2));
        let st = stats(&jit, &mut cx);
        assert_eq!((st.blocks, st.records, st.words, st.entries, st.interpreted), (0, 0, 0, 0, 2));
        assert_eq!((st.walks, st.walks_arrived, walked_for(&st, Cause::NoRoom), st.walked), (2, 1, 2, 2));
        // The same two again: nothing is emitted a second time.
        let emitted = jit.stats().emit_ns;
        cx.cpu.r[15] = BASE;
        run(&jit, &mut cx, 0, 1);
        assert_eq!((jit.stats().emit_ns, jit.stats().interpreted), (emitted, 3));
    }

    #[test]
    fn what_the_emitter_takes_no_form_of_is_one_walk_of_the_interpreters_and_not_one_a_record() {
        // Three long multiplies between two adds.
        let mut program = Program::ops(&[Op::Add, Op::Umaal, Op::Umaal, Op::Umaal, Op::Add, Op::Bx]);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new());
        // The first add's block falls into the three, which are one walk; the block after them
        // goes back to the first of the three, as an arrival, and round again.
        assert_eq!(run(&jit, &mut cx, BASE + 4, 1 + 4 * 5), STEP_LIMIT);
        let st = jit.stats();
        assert_eq!((st.blocks, st.entries, st.interpreted, cx.steps), (2, 1 + 4, 4 * 3, 21));
        // The first add's block ended at the first of the three, which was asked about once
        // itself; the two after it never were.
        assert_eq!(jit.declined()[Op::Umaal as usize], 2);
    }

    #[test]
    fn a_record_nobody_has_verified_is_verified_by_the_interpreter_and_compiled_after_it() {
        let mut code = [record(Op::Add), record(Op::Add), record(Op::Add), record(Op::Bx)];
        code[1].cond |= COND_UNVERIFIED;
        let mut program = Program::new(&code, &[]);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new());
        // The first block is the one add before the unverified record. That record is walked by
        // the interpreter, which verifies it; nothing is remembered of it.
        assert_eq!(run(&jit, &mut cx, BASE + 4, 2), STEP_LIMIT);
        assert_eq!((jit.stats().blocks, jit.stats().interpreted, cx.steps), (1, 1, 2));
        assert_eq!(walked_for(&stats(&jit, &mut cx), Cause::Unverified), 1);
        assert_eq!(program.code[1].cond & COND_UNVERIFIED, 0, "the interpreter's callback verified it");
        // Come to again, it is a block: it was not put down as one to interpret for good.
        cx.cpu.r[15] = BASE;
        assert_eq!(run(&jit, &mut cx, BASE + 4, 4), STEP_LIMIT);
        let st = jit.stats();
        assert_eq!((st.blocks, st.interpreted, cx.steps), (2, 1, 2 + 4), "the second block is the three from there");
    }

    #[test]
    fn a_block_leaves_the_set_its_exit_names_for_the_arrival_after_it() {
        const WANT_ARM: u8 = 1;
        const WANT_THUMB: u8 = 2;
        const WANT_BY_VALUE: u8 = 4;
        // A return by register: the value's bit 0 is the set, and comes off the address.
        let mut program = Program::ops(&[Op::Bx]);
        let mut cx = program.state();
        let mut host = TestHost::new();
        host.block = stand_in_by_value;
        let jit = Jit::new(host);
        assert_eq!(run(&jit, &mut cx, 0x8001, 1), STEP_LIMIT);
        assert_eq!((cx.cpu.r[15], cx.want_mode), (0x8000, WANT_THUMB | WANT_BY_VALUE));
        cx.cpu.r[15] = BASE;
        cx.want_mode = 0;
        assert_eq!(run(&jit, &mut cx, 0x8000, 1), STEP_LIMIT);
        assert_eq!((cx.cpu.r[15], cx.want_mode), (0x8000, WANT_ARM | WANT_BY_VALUE));

        // A branch to an address: the set the line is in, and for `blx` the other.
        for (op, flags, wanted) in [
            (Op::B, Flags::from_bits(0), WANT_ARM),
            (Op::B, Flags::THUMB, WANT_THUMB),
            (Op::BlxImm, Flags::from_bits(0), WANT_THUMB),
            (Op::BlxImm, Flags::THUMB, WANT_ARM),
        ] {
            let mut program = Program::new(&[Record { flags, ..record(op) }], &[]);
            let mut cx = program.state();
            let jit = Jit::new(TestHost::new());
            assert_eq!(run(&jit, &mut cx, 0x8000, 1), STEP_LIMIT);
            assert_eq!((cx.cpu.r[15], cx.want_mode), (0x8000, wanted), "{op:?} {flags:?}");
        }
    }

    #[test]
    fn the_address_after_a_block_is_fallen_into_where_the_line_goes_on_and_arrived_at_where_it_does_not() {
        // An add, a long multiply the block ends before, an add: with the line whole the second
        // record is fallen into; with the line broken after the first it is an arrival, and no
        // set is named for a fall.
        for (breaks, wanted) in [(&[][..], 0u8), (&[0][..], 1u8)] {
            let mut program = Program::new(&[record(Op::Add), record(Op::Umaal), record(Op::Add)], breaks);
            let mut cx = program.state();
            let jit = Jit::new(TestHost::new());
            assert_eq!(run(&jit, &mut cx, BASE + 4, 1), STEP_LIMIT);
            assert_eq!((cx.cpu.r[15], cx.want_mode), (BASE + 4, wanted), "{breaks:?}");
        }
    }

    /// The word of an installed "block" -- the stand-in's address stands for its first -- that
    /// the emitter's first line is for.
    fn first_access<const CHECK: bool>(jit: &Jit<TestHost, CHECK>) -> usize {
        let start = stand_in as *const () as usize;
        (0..256).map(|word| start + 4 * word).find(|&pc| jit.making().ledger.faulted(pc).is_some()).expect("an access")
    }

    #[test]
    fn a_fault_in_a_block_is_put_back_to_the_start_of_its_record_and_the_interpreter_runs_the_record() {
        // add r2, r3, #1 ; cmp r3, #1 ; ldr r6, [r3] ; bx lr -- one block, whose third record
        // is the one access. The stand-in "ran" the block; what a fault at that access would
        // have left is made up here: the host's registers, with every guest register in its
        // home -- r2 as the add left it, r3 as the block before left it -- and the flags of
        // the compare.
        let code = [
            record(Op::Add),
            Record { rd: 0, ..record(Op::Cmp) },
            Record { rd: 6, flags: Flags::PREINDEX, imm: 0, ..record(Op::Ldr) },
            record(Op::Bx),
        ];
        let mut memory = [0u8; 64];
        memory[8..12].copy_from_slice(&0x600D_F00Du32.to_le_bytes());
        let mut program = Program::new(&code, &[]);
        let mut cx = program.state();
        cx.base = memory.as_mut_ptr();
        let jit = Jit::new(TestHost::new());
        assert_eq!(run(&jit, &mut cx, SENTINEL, 100), Stop::Returned);
        // As a fault finds the state: nothing of the block counted, and the registers as the
        // last way back to the loop left them, which a block linked to since may have written.
        cx.steps = 100;
        cx.cpu.r[2] = 0xDEAD;
        cx.cpu.r[3] = 0xDEAD;
        cx.cpu.r[6] = 0xDEAD;
        (cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v) = (0, 0, 0, 0);
        let pc = first_access(&jit);
        let faulted = jit.making().ledger.faulted(pc).expect("the access's line");
        assert_eq!((faulted.place.pc, faulted.line.before, faulted.line.bytes), (BASE, 2, 8));
        let home = |number: u8| usize::from(faulted.homes.home(Guest::new(number).expect("a register")).number());
        let mut frame = Frame { pc, x: [0x5555_5555_5555_5555; 29], nzcv: [true, false, true, false] };
        frame.x[home(2)] = 0xFFFF_FFFF_0000_0009;
        frame.x[home(3)] = 8;
        // SAFETY: the state is the test's own, over tables and memory that outlive the call.
        let recovered = unsafe { jit.recover(&raw mut cx, &frame) };
        // The record ran this time: the word was there. What it ran from is what was put
        // back: r2 and r3 out of their homes, the low word of each; every other register
        // likewise; the flags; and two instructions counted before the one it ran.
        assert_eq!(recovered, Recovered::Ran);
        assert_eq!((cx.cpu.r[2], cx.cpu.r[3], cx.cpu.r[6], cx.cpu.r[0]), (9, 8, 0x600D_F00D, 0x5555_5555));
        assert_eq!((cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v), (1, 0, 1, 0));
        assert_eq!((cx.steps, cx.cpu.r[15], cx.stop_pc), (103, BASE + 12, BASE + 8));
        // The slice the fault left is ended by its landing: the two records of the block
        // before the fault ran in it, and the one put back was walked, for the fault.
        cx.tally = Tally { open: 1, from: 100, arrived: 1, ..Tally::default() };
        cx.steps = 100;
        cx.cpu.r[15] = BASE;
        // SAFETY: as above.
        assert_eq!(unsafe { jit.recover(&raw mut cx, &frame) }, Recovered::Ran);
        assert_eq!((cx.tally.open, cx.tally.slices, cx.tally.steps), (0, 1, 3));
        let st = stats(&jit, &mut cx);
        assert_eq!((st.recovered, st.interpreted), (2, 2));
        assert_eq!((st.in_blocks, st.walked, walked_for(&st, Cause::Fault), st.entered), (2, 1, 1, 1));

        // An address that is no access of a block's changes nothing.
        let was = (cx.steps, cx.cpu.r[2], cx.cpu.r[15]);
        for not_an_access in [pc + 4, pc - 4, pc + 2, 16] {
            let frame = Frame { pc: not_an_access, ..frame };
            // SAFETY: as above.
            assert_eq!(unsafe { jit.recover(&raw mut cx, &frame) }, Recovered::NotABlocks);
        }
        assert_eq!((cx.steps, cx.cpu.r[2], cx.cpu.r[15]), was);
        assert_eq!(jit.stats().recovered, 2);
    }

    #[test]
    fn a_fault_in_a_later_turn_puts_back_every_register_from_its_home_and_counts_the_turns_before() {
        // ldr r3, [r1], #4 ; add r4, r4, r3 ; mov r5, r4 ; sub r2, r2, #1 ; cmp r2, #0 ;
        // bne <the load>: a block of six records that goes round, whose one access is its
        // first record's. Every register is in its home at that record in any turn: the
        // first's are what the loop's entry or the block before left there, a later turn's
        // what the turn before did.
        let reg = Flags::REG_OPERAND;
        let code = [
            Record { rd: 3, rn: 1, imm: 4, flags: Flags::WRITEBACK, ..record(Op::Ldr) },
            Record { rd: 4, rn: 4, rm: 3, flags: reg, ..record(Op::Add) },
            Record { rd: 5, rm: 4, flags: reg, ..record(Op::Mov) },
            Record { rd: 2, rn: 2, imm: 1, ..record(Op::Sub) },
            Record { rn: 2, imm: 0, ..record(Op::Cmp) },
            Record { cond: 1, imm: BASE, ..record(Op::B) },
        ];
        let mut memory = [0u8; 64];
        memory[16..20].copy_from_slice(&0x600D_F00Du32.to_le_bytes());
        memory[32..36].copy_from_slice(&0x0BAD_CAFEu32.to_le_bytes());
        let put_back = |mutation: Option<Mutation>, turns_before: u64| {
            let mut program = Program::new(&code, &[]);
            let mut cx = program.state();
            cx.base = memory.as_ptr().cast_mut();
            let jit = Jit::mutated_by(TestHost::new(), mutation);
            // Compiled by a slice the stand-in runs one turn of.
            assert_eq!(run(&jit, &mut cx, SENTINEL, 100), Stop::Returned);
            let pc = first_access(&jit);
            let faulted = jit.making().ledger.faulted(pc).expect("the access's line");
            assert_eq!(faulted.turn, Some(Turn { records: 6, pairs: 1 }), "the block goes round");
            assert_eq!((faulted.line.before, faulted.line.written, faulted.line.flags), (0, 0x7FFF, Flags2::InHost));
            // As a fault in a turn finds the state: nothing of the block counted, the
            // registers as they were when it was entered with a hundred left; what would be
            // left after the turn under way is in the block's register, and the guest's
            // registers are the host's.
            cx.steps = 1000;
            cx.fused_pairs = 10;
            cx.turns_from = 100;
            cx.tally = Tally { open: 1, from: 1000, arrived: 1, ..Tally::default() };
            cx.cpu.r[..6].copy_from_slice(&[0, 32, 0xDEAD_0002, 0xDEAD_0003, 0xDEAD_0004, 0xDEAD_0005]);
            cx.cpu.r[15] = BASE;
            (cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v) = (1, 1, 1, 1);
            let mut frame = Frame { pc, x: [0x5555_5555_5555_5555; 29], nzcv: [false, false, true, false] };
            frame.x[usize::from(X::LEFT.number())] = 100 - 6 - 6 * turns_before;
            for (number, value) in [(1u8, 16u64), (2, 7), (3, 0x33), (4, 0x44), (5, 0x55)] {
                let home = faulted.homes.home(Guest::new(number).expect("a register"));
                frame.x[usize::from(home.number())] = value;
            }
            // SAFETY: the state is the test's own, over tables and memory that outlive the call.
            let recovered = unsafe { jit.recover(&raw mut cx, &frame) };
            assert_eq!(recovered, Recovered::Ran, "the word is there this time");
            let registers: [u32; 5] = [cx.cpu.r[1], cx.cpu.r[2], cx.cpu.r[3], cx.cpu.r[4], cx.cpu.r[5]];
            let flags = (cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v);
            (registers, flags, cx.steps, cx.fused_pairs, cx.tally.turns, stats(&jit, &mut cx))
        };
        // In its third turn: the two before are counted -- twelve instructions, two pairs, two
        // turns -- and the load ran from what they left: r1 to r5 out of the host's
        // registers, the load then moving r1 on and reading r3. The flags are the host's in
        // every turn.
        let (registers, flags, steps, pairs, turns, st) = put_back(None, 2);
        assert_eq!(registers, [20, 7, 0x600D_F00D, 0x44, 0x55]);
        assert_eq!((flags, steps, pairs, turns), ((0, 0, 1, 0), 1000 + 12 + 1, 10 + 2, 2));
        // The slice is ended by the landing: thirteen instructions, of which twelve in blocks
        // -- three entered, two of them turns -- and the one put back walked.
        assert_eq!((st.in_blocks, st.walked, st.entered, st.turns, st.recovered), (12, 1, 3, 2, 1));
        // Three runs of the block's six records where the JIT counts what runs: the one it
        // was entered for, the stand-in's, and the two turns before the fault.
        assert_eq!(st.entries, 1 + 2);
        // In its first turn the registers are put back from their homes just the same, and no
        // turn is counted before it.
        let (registers, flags, steps, pairs, turns, _) = put_back(None, 0);
        assert_eq!(registers, [20, 7, 0x600D_F00D, 0x44, 0x55]);
        assert_eq!((flags, steps, pairs, turns), ((0, 0, 1, 0), 1000 + 1, 10, 0));
        // The mistake: the third turn's fault put back as the first's. The registers are the
        // same, and the two turns before it are not counted.
        let (registers, _, steps, pairs, turns, _) = put_back(Some(Mutation::TurnFault), 2);
        assert_eq!(registers, [20, 7, 0x600D_F00D, 0x44, 0x55]);
        assert_eq!((steps, pairs, turns), (1001, 10, 0));
    }

    /// What the words of a block do, where this file can run them -- on a Mac and on arm64 Linux:
    /// what a block that goes round leaves beside the interpreter, and on a Mac a turn's cost.
    #[cfg(all(any(target_os = "macos", target_os = "linux"), target_arch = "aarch64"))]
    mod words {
        use super::*;

        unsafe extern "C" {
            fn mmap(addr: *mut c_void, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut c_void;
            fn munmap(addr: *mut c_void, len: usize) -> i32;
        }
        #[cfg(target_os = "macos")]
        unsafe extern "C" {
            fn pthread_jit_write_protect_np(enabled: i32);
            fn sys_icache_invalidate(start: *mut c_void, len: usize);
        }
        #[cfg(target_os = "linux")]
        unsafe extern "C" {
            /// libgcc's: the data cache cleaned and the instruction cache invalidated over the
            /// bytes from `start` to `end`, as `sys_icache_invalidate` does on a Mac.
            fn __clear_cache(start: *mut c_void, end: *mut c_void);
        }

        /// PROT_READ | PROT_WRITE | PROT_EXEC; MAP_PRIVATE | MAP_ANON | MAP_JIT on a Mac, whose
        /// pages of a JIT a thread writes only with its write protection off, and MAP_PRIVATE |
        /// MAP_ANONYMOUS on Linux, whose pages are written and run as they are mapped.
        const RUNNABLE: i32 = 7;
        #[cfg(target_os = "macos")]
        const PRIVATE_JIT: i32 = 0x0002 | 0x1000 | 0x0800;
        #[cfg(target_os = "linux")]
        const PRIVATE_JIT: i32 = 0x02 | 0x20;

        /// This thread's writes to the pages let through (`false`) or kept out again (`true`).
        ///
        /// # Safety
        ///
        /// As `pthread_jit_write_protect_np`: nothing of the pages runs on this thread between.
        #[cfg(target_os = "macos")]
        unsafe fn write_protect(on: bool) {
            // SAFETY: the contract above.
            unsafe { pthread_jit_write_protect_np(i32::from(on)) };
        }

        /// Nothing on Linux, whose pages are written and run as they are mapped.
        #[cfg(target_os = "linux")]
        fn write_protect(_: bool) {}

        /// The instruction cache told that the `words` words from `at` were written.
        ///
        /// # Safety
        ///
        /// The words are of the pages this file mapped.
        unsafe fn written(at: *mut u32, words: usize) {
            #[cfg(target_os = "macos")]
            // SAFETY: the contract above.
            unsafe {
                sys_icache_invalidate(at.cast(), words * 4);
            };
            #[cfg(target_os = "linux")]
            // SAFETY: the contract above; the end is the byte after the last word.
            unsafe {
                __clear_cache(at.cast(), at.add(words).cast());
            };
        }

        const ROOM: usize = 1 << 16;

        /// A host that puts a block's words where they run: pages mapped for it, written with
        /// the thread's write protection off and told to the instruction cache.
        pub(super) struct Mapped {
            at: *mut u32,
            used: usize,
            /// How many words were written over since.
            pub(super) patched: usize,
        }

        impl Mapped {
            pub(super) fn new() -> Mapped {
                // SAFETY: a mapping of the test's own, of no file.
                let at = unsafe { mmap(core::ptr::null_mut(), ROOM, RUNNABLE, PRIVATE_JIT, -1, 0) };
                assert!(at.addr() != usize::MAX, "no pages a block's words could run from");
                Mapped { at: at.cast(), used: 0, patched: 0 }
            }
        }

        impl Drop for Mapped {
            fn drop(&mut self) {
                // SAFETY: the mapping is this host's, and no block of it runs any more.
                unsafe { munmap(self.at.cast(), ROOM) };
            }
        }

        impl Host for Mapped {
            fn install(&mut self, words: &[u32], entry: usize) -> Option<(usize, Entry)> {
                if self.used + words.len() > ROOM / 4 {
                    return None;
                }
                // SAFETY: the words fit the mapping, which this thread may write while its
                // write protection is off and run once it is on again.
                unsafe {
                    let to = self.at.add(self.used);
                    write_protect(false);
                    core::ptr::copy_nonoverlapping(words.as_ptr(), to, words.len());
                    write_protect(true);
                    written(to, words.len());
                    self.used += words.len();
                    Some((to.addr(), Entry::at(NonNull::new(to.add(entry).cast())?)))
                }
            }

            fn patch(&mut self, at: usize, word: u32) -> bool {
                let first = self.at.addr();
                let is_b = |word: u32| word & 0xFC00_0000 == 0x1400_0000;
                if at < first || at >= first + self.used * 4 || !at.is_multiple_of(4) || !is_b(word) {
                    return false;
                }
                // SAFETY: the word is one of a block this host installed; written whole, as
                // the block was, and a `b` over a `b`.
                unsafe {
                    let to = self.at.add((at - first) / 4);
                    if !is_b(to.read()) {
                        return false;
                    }
                    write_protect(false);
                    to.write_volatile(word);
                    write_protect(true);
                    written(to, 1);
                }
                self.patched += 1;
                true
            }
        }

        fn add(rd: u8, rn: u8, imm: u32) -> Record {
            Record { rd, rn, imm, ..record(Op::Add) }
        }
        fn add_reg(rd: u8, rn: u8, rm: u8) -> Record {
            Record { rd, rn, rm, flags: Flags::REG_OPERAND, ..record(Op::Add) }
        }
        fn subs(rd: u8, imm: u32) -> Record {
            Record { rd, rn: rd, imm, flags: Flags::SETFLAGS, ..record(Op::Sub) }
        }
        fn bne(to: u32) -> Record {
            Record { cond: 1, imm: to, ..record(Op::B) }
        }

        /// Six records that branch to their first: four that compute and a count that runs down.
        fn six(first: u32) -> [Record; 6] {
            let eor = Record { rd: 6, rn: 6, rm: 5, flags: Flags::REG_OPERAND, ..record(Op::Eor) };
            [add(4, 4, 1), add_reg(5, 5, 4), eor, add_reg(7, 7, 6), subs(2, 1), bne(first)]
        }

        /// The host instructions a session's JIT runs for a slice of `steps` over `code` from
        /// BASE with r2 the count: the least of seven, after one that compiles.
        #[cfg(target_os = "macos")]
        fn slice_cost(code: &[Record], count: u32, steps: u64, links: bool) -> (u64, Stats) {
            let mut program = Program::new(code, &[]);
            let mut cx = program.state();
            let jit = Jit::new(Mapped::new()).uncounted();
            let jit = if links { jit } else { jit.without_links() };
            let go = |cx: &mut Interpreter| {
                cx.cpu.r[15] = BASE;
                cx.cpu.r[2] = count;
                cx.want_mode = 0;
                // SAFETY: the state is the test's own, over tables that outlive the call, and
                // the blocks touch no memory.
                unsafe { jit.run(&raw mut *cx, steps) }
            };
            assert_eq!(go(&mut cx), STEP_LIMIT);
            let mut least = u64::MAX;
            for _ in 0..7 {
                stats(&jit, &mut cx);
                jit.reset_run_stats();
                let before = retired();
                assert_eq!(go(&mut cx), STEP_LIMIT);
                least = least.min(retired() - before);
            }
            (least, stats(&jit, &mut cx))
        }

        /// What a turn inside a block costs over the words of its records: held to
        /// [`A_TURN`]. A block of six records that branches to its own first, run two hundred
        /// thousand times round in one slice; and beside it the same six twice over, each
        /// branching to the other's first, which is what a block that branches to its own
        /// start was while it left at every turn -- an arrival a turn.
        ///
        /// Measured: 9.03 a turn, 4.03 over the 5 words of its records -- the branch's own
        /// condition, what is left, whether that is enough, and the branch back, which is a
        /// `b` so that it may be written over. The two blocks that go to each other cost
        /// 136.03 a block with no link made, 131.03 over theirs -- the loop, and its way into
        /// a block and back, which loads and stores every register -- and 18.53 linked, 13.53
        /// over: the link's own -- the note of the set, the answer and the branch on the way
        /// out, and on the way in the test of what is left and the count of the entry -- the
        /// branch's condition made a value and asked, and the block's count of itself. The
        /// registers and the flags stay in the host's from one block to the next. (Before they
        /// did, 119.03 and 36.53: eighteen more a block, the stores and the loads.)
        #[cfg(target_os = "macos")]
        pub(super) fn a_turn_costs() {
            const TURNS: u64 = 200_000;
            let round =
                Emitter::new().block(six(BASE).into_iter(), BASE, 0, Turns::Inside).round.expect("it goes round");
            let turn_words = u64::from(round.back - round.top) + 1;
            let (cost, st) = slice_cost(&six(BASE), u32::MAX, 6 * TURNS, true);
            assert_eq!(
                (st.in_blocks, st.entered, st.turns, st.turns_cut, st.walks),
                (6 * TURNS, TURNS, TURNS - 1, 1, 0)
            );
            let a_turn = cost as f64 / TURNS as f64;
            let over = a_turn - (turn_words - 4) as f64;
            println!(
                "a turn inside a block of six records: {a_turn:.2} host instructions, {over:.2} over the {} words of \
                 its records",
                turn_words - 4
            );
            assert!(over <= A_TURN, "a turn costs {over:.2} host instructions over its records' words, over {A_TURN}");
            // The same records in two blocks that go to each other.
            let pair: Vec<Record> = six(BASE + 24).into_iter().chain(six(BASE)).collect();
            let alone = Emitter::new().block(six(BASE + 24).into_iter(), BASE, 0, Turns::Inside);
            assert_eq!(alone.round, None);
            let (cost, st) = slice_cost(&pair, u32::MAX, 6 * TURNS, false);
            assert_eq!((st.in_blocks, st.entered, st.turns, st.linked), (6 * TURNS, TURNS, 0, 0));
            let a_block = cost as f64 / TURNS as f64;
            println!(
                "the same six in two blocks that branch to each other, with no link made: {a_block:.2} host \
                 instructions a block, {:.2} over the {} words of its records",
                a_block - (turn_words - 4) as f64,
                turn_words - 4
            );
            // And linked: the loop comes to each of the two once, and to nothing after.
            let (cost, st) = slice_cost(&pair, u32::MAX, 6 * TURNS, true);
            assert_eq!((st.in_blocks, st.entered, st.turns, st.linked), (6 * TURNS, TURNS, 0, TURNS - 1));
            let a_block = cost as f64 / TURNS as f64;
            let over = a_block - (turn_words - 4) as f64;
            println!(
                "and linked to each other: {a_block:.2} host instructions a block, {over:.2} over the {} words of \
                 its records",
                turn_words - 4
            );
            assert!(over <= A_LINK, "a block entered by a link costs {over:.2} over its records' words, over {A_LINK}");
            // And two blocks that go to each other by what a register holds, as a call
            // through a pointer and its return do: a count and a `bx`, twice over. With no
            // table asked every block is arrived at; with one, each way out finds the
            // other block there and goes on into it.
            let bx = |rm: u8| Record { rm, ..record(Op::Bx) };
            let by_registers = [add(4, 4, 1), bx(8), add(5, 5, 1), bx(9)];
            let cost_of = |links: bool| {
                let mut program = Program::new(&by_registers, &[1, 3]);
                let mut cx = program.state();
                let jit = Jit::new(Mapped::new()).uncounted();
                let jit = if links { jit } else { jit.without_links() };
                let go = |cx: &mut Interpreter| {
                    (cx.cpu.r[15], cx.cpu.r[8], cx.cpu.r[9], cx.want_mode) = (BASE, BASE + 8, BASE, 0);
                    // SAFETY: the state is the test's own, over tables that outlive the
                    // call, and the blocks touch no memory.
                    unsafe { jit.run(&raw mut *cx, 2 * TURNS) }
                };
                assert_eq!(go(&mut cx), STEP_LIMIT);
                let mut least = u64::MAX;
                for _ in 0..7 {
                    stats(&jit, &mut cx);
                    jit.reset_run_stats();
                    let before = retired();
                    assert_eq!(go(&mut cx), STEP_LIMIT);
                    least = least.min(retired() - before);
                }
                (least as f64 / TURNS as f64, stats(&jit, &mut cx))
            };
            let (arrived, st) = cost_of(false);
            assert_eq!((st.entered, st.probed, st.tabled), (TURNS, 0, 0));
            let (probed, st) = cost_of(true);
            assert_eq!((st.entered, st.probed, st.tabled, st.probes_missed), (TURNS, TURNS - 1, 1, 1));
            println!(
                "two blocks that go to each other by a register, each a count and a `bx`: {arrived:.2} host \
                 instructions a block arrived at, and {probed:.2} entered from the other's way out by the table of \
                 arrivals"
            );
            assert!(
                probed <= A_PROBE,
                "a block entered by the table costs {probed:.2} host instructions, over {A_PROBE}"
            );
        }

        /// What the null page's guard costs a load: held to [`A_GUARD`]. A block of four loads of
        /// each form a block guards -- a word, a pair, a block load and a double of the floating
        /// point's -- and a count, which branches to its own first and goes round two hundred
        /// thousand times in one slice: made by a JIT whose switch is off, which has no guard, and
        /// by one whose switch is on, as every guest's is. The loads read a page of the test's own
        /// above the null page, so that no guard is taken.
        ///
        /// Measured: 17.03 host instructions a turn without the guards and 25.03 with them, 2.00 a
        /// load -- the shift of the address and the branch not taken -- and three words a load in
        /// the block: the two, and the load from the host's nought behind the return.
        #[cfg(target_os = "macos")]
        pub(super) fn a_guard_costs() {
            const TURNS: u64 = 200_000;
            let ldr = Record { rd: 4, rn: 8, imm: 0, flags: Flags::PREINDEX, ..record(Op::Ldr) };
            let ldrd = Record { rd: 6, rs: 7, rn: 8, imm: 8, flags: Flags::PREINDEX, ..record(Op::Ldrd) };
            let ldm = Record { rn: 8, imm: 0b0110_0000_0000, ..record(Op::Ldm) };
            let vldr = Record { rd: 0, rn: 8, imm: 16, extra: 1, flags: Flags::from_bits(0), ..record(Op::Vldr) };
            let code = [ldr, ldrd, ldm, vldr, subs(2, 1), bne(BASE)];
            let cost = |guarded: bool| {
                let mut program = Program::new(&code, &[]);
                let mut cx = program.state();
                // A page of the guest's at 0x8000, four words of which are read.
                let memory = vec![0u64; 0x2000];
                cx.base = memory.as_ptr().cast_mut().cast::<u8>().wrapping_sub(0x8000);
                let switch = AtomicU8::new(u8::from(guarded));
                cx.null_page_faults = switch.as_ptr();
                let jit = Jit::new(Mapped::new()).uncounted();
                let go = |cx: &mut Interpreter| {
                    (cx.cpu.r[15], cx.cpu.r[2], cx.cpu.r[8], cx.want_mode) = (BASE, u32::MAX, 0x8000, 0);
                    // SAFETY: the state is the test's own, over tables that outlive the call, and
                    // every load is of the page above.
                    unsafe { jit.run(&raw mut *cx, 6 * TURNS) }
                };
                assert_eq!(go(&mut cx), STEP_LIMIT);
                let mut least = u64::MAX;
                for _ in 0..7 {
                    stats(&jit, &mut cx);
                    jit.reset_run_stats();
                    let before = retired();
                    assert_eq!(go(&mut cx), STEP_LIMIT);
                    least = least.min(retired() - before);
                }
                let st = stats(&jit, &mut cx);
                assert_eq!((st.in_blocks, st.walks), (6 * TURNS, 0), "guarded {guarded}");
                least as f64 / TURNS as f64
            };
            let (plain, guarded) = (cost(false), cost(true));
            let a_load = (guarded - plain) / 4.0;
            println!(
                "a turn of four loads and a count: {plain:.2} host instructions without the null page's guard and \
                 {guarded:.2} with it, {a_load:.2} a load"
            );
            assert!(
                a_load <= A_GUARD,
                "the null page's guard costs {a_load:.2} host instructions a load, over {A_GUARD}"
            );
            // And the words: two in front of each load, and one behind the return.
            let made = |guarded: bool| {
                let mut emitter = Emitter::new();
                emitter.guard_null_page(guarded);
                emitter.block(code.iter().copied(), BASE, 0, Turns::Inside);
                emitter.words().len()
            };
            assert_eq!(made(true) - made(false), 4 * 3);
        }

        /// What a state is left as, for two engines to be compared by: the stop, r0 to r15, the
        /// flags, the two counts, the pc of the stop and the set the last branch named.
        type Left = (Stop, [u32; 16], (u8, u8, u8, u8), u64, u64, u32, u8);

        fn left(cx: &Interpreter, stop: Stop) -> Left {
            let mut r = [0; 16];
            r.copy_from_slice(&cx.cpu.r[..16]);
            (stop, r, (cx.cpu.n, cx.cpu.z, cx.cpu.c, cx.cpu.v), cx.steps, cx.fused_pairs, cx.stop_pc, cx.want_mode)
        }

        /// Runs `code` from BASE in slices of `budget` until `rounds` slices have run, by the
        /// interpreter and by a JIT that commits `mutation`, and answers what each left after
        /// every slice.
        fn both(code: &[Record], seed: [u32; 3], budget: u64, rounds: usize, mutation: Option<Mutation>) -> bool {
            both_of(Program::new(code, &[]), seed, budget, rounds, mutation)
        }

        /// The same of a program whose line is broken somewhere.
        fn both_of(
            mut program: Program,
            seed: [u32; 3],
            budget: u64,
            rounds: usize,
            mutation: Option<Mutation>,
        ) -> bool {
            let (mut jitted, mut interpreted) = (program.state(), program.state());
            let jit = Jit::mutated_by(Mapped::new(), mutation);
            for cx in [&mut jitted, &mut interpreted] {
                cx.cpu.r[..3].copy_from_slice(&seed);
                cx.cpu.r[14] = SENTINEL;
            }
            (0..rounds).all(|_| {
                // SAFETY: the states are the test's own, over tables that outlive the calls,
                // and no record touches memory.
                let (a, b) =
                    unsafe { (jit.run(&raw mut jitted, budget), run_loop::<false>(&raw mut interpreted, budget)) };
                left(&jitted, a) == left(&interpreted, b)
            })
        }

        #[test]
        fn a_clear_of_the_reservation_in_a_block_leaves_what_the_interpreters_leaves() {
            // add r0, r0, #1 ; clrex ; add r0, r0, #1 ; bx lr: one block, run by a JIT and by the
            // interpreter, the reservation's address, value and size those an LDREX leaves.
            let code = [add(0, 0, 1), record(Op::Clrex), add(0, 0, 1), Record { rm: 14, ..record(Op::Bx) }];
            for standing in [0, 1] {
                let mut program = Program::new(&code, &[]);
                let (mut jitted, mut interpreted) = (program.state(), program.state());
                let jit = Jit::new(Mapped::new());
                for cx in [&mut jitted, &mut interpreted] {
                    cx.cpu.r[14] = SENTINEL;
                    (cx.cpu.excl_valid, cx.cpu.excl_addr, cx.cpu.excl_val, cx.cpu.excl_size) = (standing, 0x2000, 7, 4);
                }
                // SAFETY: the states are the test's own, over tables that outlive the calls, and
                // no record touches memory.
                let (a, b) = unsafe { (jit.run(&raw mut jitted, 100), run_loop::<false>(&raw mut interpreted, 100)) };
                assert_eq!(left(&jitted, a), left(&interpreted, b));
                assert_eq!((jitted.cpu.excl_valid, interpreted.cpu.excl_valid), (0, 0), "the reservation is gone");
                assert_eq!((jitted.cpu.excl_addr, jitted.cpu.excl_val, jitted.cpu.excl_size), (0x2000, 7, 4));
                let st = stats(&jit, &mut jitted);
                if standing == 0 {
                    // The block's own CLREX: the four records in one, none walked.
                    assert_eq!((st.blocks, st.records, st.in_blocks, st.walked), (1, 4, 4, 0), "{st:?}");
                } else {
                    // A slice begun with the reservation standing is the interpreter's up to the
                    // CLREX that ends it, and the line goes on in a block from there.
                    assert_eq!((st.blocks, st.records, st.in_blocks, st.walked), (1, 2, 2, 2), "{st:?}");
                    assert_eq!(st.walked_by[Cause::Rest.number()], 2, "{st:?}");
                }
            }
        }

        /// An import as the C++ arrives at one: its stub and its trap are a step each, and a
        /// slice that is spent on either ends there, in the C++'s words.
        unsafe extern "C" fn stub_and_trap(
            cx: *mut Interpreter,
            left: u64,
            charged: *mut u64,
            rec: *mut *const Record,
            index: *mut u32,
        ) -> u32 {
            // SAFETY: the loop hands its own state and room for the three answers.
            unsafe {
                for taken in 1..=2 {
                    let at_the_stub = (*cx).cpu.r[15] == 0x9000;
                    (*cx).cpu.r[15] = if at_the_stub { 0x9004 } else { BASE + 8 };
                    if taken == left {
                        return ios32_interpreter::SLICE_SPENT;
                    }
                    if !at_the_stub {
                        (*cx).want_mode = 0;
                        *charged = taken;
                        *rec = (*cx).code.add(2);
                        *index = 2;
                        return 0;
                    }
                }
            }
            NO_CODE
        }

        #[test]
        fn an_import_called_with_a_reservation_standing_does_not_end_the_slice() {
            // add r0, r0, #1 ; bx r3 to an import's stub ; add r0, r0, #1 ; clrex ; bx lr, as a
            // guest calls out between its LDREX and what ends the reservation.
            static WITH_A_STUB: InterpreterHost =
                InterpreterHost { arrive: stub_and_trap, host_op: no_host_op, unverified: verify, stored };
            let code = [
                add(0, 0, 1),
                Record { rm: 3, ..record(Op::Bx) },
                add(0, 0, 1),
                record(Op::Clrex),
                Record { rm: 14, ..record(Op::Bx) },
            ];
            for standing in [0, 1] {
                let mut program = Program::new(&code, &[1]);
                let (mut jitted, mut interpreted) = (program.state(), program.state());
                let jit = Jit::new(Mapped::new());
                for cx in [&mut jitted, &mut interpreted] {
                    cx.host = &raw const WITH_A_STUB;
                    (cx.cpu.r[3], cx.cpu.r[14]) = (0x9000, SENTINEL);
                    (cx.cpu.excl_valid, cx.cpu.excl_addr, cx.cpu.excl_val, cx.cpu.excl_size) = (standing, 0x2000, 7, 4);
                }
                // SAFETY: the states are the test's own, over tables that outlive the calls, and
                // no record touches memory.
                let (a, b) = unsafe { (jit.run(&raw mut jitted, 100), run_loop::<false>(&raw mut interpreted, 100)) };
                assert_eq!(left(&jitted, a), left(&interpreted, b), "a reservation standing: {standing}");
                assert_eq!((a, jitted.cpu.r[0], jitted.steps), (Stop::Returned, 2, 5));
            }
        }

        #[test]
        fn a_block_that_goes_round_leaves_what_the_interpreter_leaves_wherever_a_slice_ends() {
            // The six, with a return after them: the count runs out and the line goes on.
            let ret = Record { rm: 14, ..record(Op::Bx) };
            let counted: Vec<Record> = six(BASE).into_iter().chain([ret]).collect();
            // adcs r0, r0, r1 ; sub r2, r2, #1 ; tst r2, r2 ; bne <the adcs> ; bx lr: the
            // carry of one turn is what the next adds, and the test leaves it alone.
            let through_the_carry = [
                Record { rd: 0, rn: 0, rm: 1, flags: Flags::REG_OPERAND | Flags::SETFLAGS, ..record(Op::Adc) },
                Record { rd: 2, rn: 2, imm: 1, ..record(Op::Sub) },
                Record { rn: 2, rm: 2, flags: Flags::REG_OPERAND, ..record(Op::Tst) },
                bne(BASE),
                ret,
            ];
            // cmp r2, #0 ; bne <the compare> with a count that never runs down is a loop of
            // one pair, which a slice of one instruction less than two still runs whole.
            let spins = [Record { rn: 2, imm: 0, ..record(Op::Cmp) }, bne(BASE), ret];
            for budget in 0..=45 {
                for (code, seed) in [
                    (&counted[..], [0, 0, 5]),
                    (&through_the_carry[..], [0xFFFF_FFF0, 0x7FFF_FFF9, 9]),
                    (&spins[..], [0, 0, 1]),
                ] {
                    assert!(both(code, seed, budget, 12, None), "slices of {budget}: {code:?}");
                }
            }
            // A slice that ends inside a loop: the turns taken inside, and the one cut.
            let mut program = Program::new(&counted, &[]);
            let mut cx = program.state();
            cx.cpu.r[2] = 100;
            let jit = Jit::new(Mapped::new());
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut cx, 6 * 7 + 2) }, STEP_LIMIT);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.in_blocks, st.walked, st.entered, st.turns, st.turns_cut), (42, 2, 7, 6, 1));
            assert_eq!(
                (st.rounds, st.entries, st.ran_records),
                (1, 7, 42),
                "a turn is an entry where entries are counted"
            );
            assert_eq!((cx.steps, cx.cpu.r[2], cx.cpu.r[4]), (44, 93, 8), "seven turns, and two records of the eighth");
        }

        #[test]
        fn the_mistake_of_the_turn_and_the_entrys_show_beside_the_interpreter() {
            let ret = Record { rm: 14, ..record(Op::Bx) };
            let counted: Vec<Record> = six(BASE).into_iter().chain([ret]).collect();
            let through_the_carry = [
                Record { rd: 0, rn: 0, rm: 1, flags: Flags::REG_OPERAND | Flags::SETFLAGS, ..record(Op::Adc) },
                Record { rd: 2, rn: 2, imm: 1, ..record(Op::Sub) },
                Record { rn: 2, rm: 2, flags: Flags::REG_OPERAND, ..record(Op::Tst) },
                bne(BASE),
                ret,
            ];
            let carry = [0xFFFF_FFF0, 0x7FFF_FFF9, 9];
            // A turn taken with one instruction less left than it runs: a slice of eleven
            // runs twelve.
            assert!(both(&counted, [0, 0, 5], 11, 3, None));
            assert!(!both(&counted, [0, 0, 5], 11, 3, Some(Mutation::TurnLeft)));
            // A block entered by the loop with the host's flags as the loop left them: the first
            // turn adds a carry that is not the guest's.
            assert!(both(&through_the_carry, carry, 100, 1, None));
            assert!(!both(&through_the_carry, carry, 100, 1, Some(Mutation::EntryFlags)));
            // And neither is seen by a block that does not go round and sets every flag before
            // it reads one.
            let straight = [add(4, 4, 1), subs(2, 1), ret];
            assert!(both(&straight, [0, 0, 5], 11, 1, Some(Mutation::TurnLeft)));
            assert!(both(&straight, [0, 0, 5], 11, 1, Some(Mutation::EntryFlags)));
        }

        /// A record of the scalar floating point: of doubles where `double`.
        fn vfp(op: Op, rd: u8, rn: u8, rm: u8, double: bool) -> Record {
            Record { rd, rn, rm, extra: u8::from(double), ..record(op) }
        }

        /// One of NEON on D registers, or on the Q registers they begin: `kind` as
        /// `ios32::IrNeonKind` has it, singles where it is 3.
        fn lanes(op: Op, rd: u8, rn: u8, rm: u8, quad: bool, size: u8, kind: u8) -> Record {
            Record { rd, rn, rm, extra: u8::from(quad) | (size << 1) | (kind << 3), ..record(op) }
        }

        /// Runs `code` from BASE once, by the interpreter and by a JIT that commits `mutation`,
        /// over d0 to d31 seeded alike with singles and r2 to r8 with small numbers, and answers
        /// whether the two left the same: what [`left`] compares, and every float register.
        fn floats_both(code: &[Record], mutation: Option<Mutation>) -> bool {
            let mut program = Program::new(code, &[]);
            let (mut jitted, mut interpreted) = (program.state(), program.state());
            let jit = Jit::mutated_by(Mapped::new(), mutation);
            for cx in [&mut jitted, &mut interpreted] {
                for (i, d) in (0u32..).zip(cx.cpu.d.iter_mut()) {
                    let (low, high) = ((1.5 + i as f32).to_bits(), (-0.75 * i as f32 - 2.0).to_bits());
                    *d = u64::from(low) | u64::from(high) << 32;
                }
                for (r, value) in (2..9).zip([0u32, 7, 0x4040_0000, 0xC0A0_0000, 3, 11, 0x3F00_0000]) {
                    cx.cpu.r[r] = value;
                }
                cx.cpu.r[14] = SENTINEL;
            }
            // SAFETY: the states are the test's own, over tables that outlive the calls, and no
            // record touches memory.
            let (a, b) = unsafe { (jit.run(&raw mut jitted, 1000), run_loop::<false>(&raw mut interpreted, 1000)) };
            (left(&jitted, a), jitted.cpu.d) == (left(&interpreted, b), interpreted.cpu.d)
        }

        #[test]
        fn what_the_float_cache_keeps_leaves_what_the_interpreter_leaves() {
            const FLOAT: u8 = 3;
            let ret = Record { rm: 14, ..record(Op::Bx) };
            // What a compiler writes for scalars, and the cache's every way of putting a
            // value where the next record reads it: a single into a double that has no
            // register, two singles put together, a single into a double that has one, the
            // high single of one, a double and a Q register through core registers and back,
            // and a Q register's second half, which the cache leaves to the state.
            let code = [
                vfp(Op::Vadd, 0, 2, 4, false),
                lanes(Op::VnMul, 16, 0, 4, false, 2, FLOAT),
                lanes(Op::VnAdd, 16, 20, 16, false, 2, FLOAT),
                vfp(Op::Vmul, 1, 0, 5, false),
                lanes(Op::VnAdd, 0, 16, 20, false, 2, FLOAT),
                Record { rd: 2, rm: 0, ..record(Op::VmovSToCore) },
                Record { rd: 3, rm: 1, ..record(Op::VmovSToCore) },
                vfp(Op::Vneg, 3, 0, 0, false),
                lanes(Op::VnMul, 1, 1, 0, false, 2, FLOAT),
                vfp(Op::Vadd, 9, 1, 0, true),
                Record { rd: 5, rn: 2, rm: 3, ..record(Op::VmovCoresToD) },
                Record { rd: 4, rs: 5, rm: 9, ..record(Op::VmovDToCores) },
                lanes(Op::VnAdd, 8, 0, 16, true, 2, FLOAT),
                lanes(Op::VnMul, 10, 9, 8, false, 2, FLOAT),
                Record { rd: 6, rm: 10, extra: 2 << 4, ..record(Op::Vcvt) },
                vfp(Op::VmovReg, 11, 10, 0, true),
                lanes(Op::VnSub, 12, 11, 5, false, 2, FLOAT),
                ret,
            ];
            assert!(floats_both(&code, None));
            // A permute writes d4 behind the cache: the sum after it reads the state.
            let behind = [
                lanes(Op::VnAdd, 4, 0, 1, false, 2, FLOAT),
                lanes(Op::VnZip, 4, 4, 6, false, 0, 0),
                lanes(Op::VnAdd, 5, 4, 4, false, 2, FLOAT),
                ret,
            ];
            assert!(floats_both(&behind, None));
            assert!(!floats_both(&behind, Some(Mutation::FloatBehind)), "the permute's d4 read from the cache");
            // A sum under a condition that does not hold: the sum after it reads what d4 was.
            let skipped = [
                Record { rn: 2, imm: 0, ..record(Op::Cmp) },
                Record { cond: 1, ..lanes(Op::VnAdd, 4, 0, 1, false, 2, FLOAT) },
                lanes(Op::VnAdd, 5, 4, 4, false, 2, FLOAT),
                ret,
            ];
            assert!(floats_both(&skipped, None));
            assert!(!floats_both(&skipped, Some(Mutation::FloatSkipped)), "the skipped sum read from the cache");
        }

        // SAFETY: the mapping is the host's own, and a host is used by one thread at a time:
        // the JIT's, under its lock.
        unsafe impl Send for Mapped {}

        /// Seven records in three blocks: two that branch to each other until a count runs
        /// down, and the return the second falls into.
        ///
        ///   BASE       add r4, r4, #1 ; add r5, r5, r4 ; b BASE + 12
        ///   BASE + 12  eor r6, r6, r5 ; subs r2, r2, #1 ; bne BASE
        ///   BASE + 24  bx lr
        ///
        /// The line ends at the first block's branch, as an image's does at a branch that is
        /// under no condition: the second block is arrived at from it, and not fallen into.
        fn two() -> Program {
            let eor = Record { rd: 6, rn: 6, rm: 5, flags: Flags::REG_OPERAND, ..record(Op::Eor) };
            let ret = Record { rm: 14, ..record(Op::Bx) };
            let code = [
                add(4, 4, 1),
                add_reg(5, 5, 4),
                Record { imm: BASE + 12, ..record(Op::B) },
                eor,
                subs(2, 1),
                bne(BASE),
                ret,
            ];
            Program::new(&code, &[2])
        }

        #[test]
        fn blocks_that_go_to_each_other_by_links_leave_what_the_interpreter_leaves_wherever_a_slice_ends() {
            let ret = Record { rm: 14, ..record(Op::Bx) };
            // A branch under a condition that is taken some turns and fallen from the others,
            // over one record, into a line that branches back: both ways of it are linked,
            // one to a block the other's block is the end of.
            //
            //   BASE       subs r2, r2, #1 ; tst r2, #1 ; bne BASE + 16
            //   BASE + 12  add r4, r4, #1
            //   BASE + 16  add r5, r5, r2 ; cmp r2, #0 ; bne BASE ; bx lr
            let either_way = [
                subs(2, 1),
                Record { rn: 2, imm: 1, ..record(Op::Tst) },
                bne(BASE + 16),
                add(4, 4, 1),
                add_reg(5, 5, 2),
                Record { rn: 2, imm: 0, ..record(Op::Cmp) },
                bne(BASE),
                ret,
            ];
            for budget in 0..=45 {
                assert!(both_of(two(), [0, 0, 7], budget, 16, None), "slices of {budget}");
                assert!(both(&either_way, [0, 0, 9], budget, 16, None), "slices of {budget}: either way");
            }
            // What was linked, and how the blocks were come to: seven turns of the two, and
            // the return. The loop arrives at the first, goes from it to the second -- which
            // is where that way out is linked -- and from the second back to the first, and
            // links that. From there the two go to each other with no loop between, until the
            // count runs out and the second falls into the return: back in the loop, which
            // links the fall as well.
            let mut program = two();
            let mut cx = program.state();
            (cx.cpu.r[2], cx.cpu.r[14]) = (7, SENTINEL);
            let jit = Jit::new(Mapped::new());
            // SAFETY: the state is the test's own, over tables that outlive the call, and no
            // record touches memory.
            assert_eq!(unsafe { jit.run(&raw mut cx, 1000) }, Stop::Returned);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.blocks, st.links, st.unlinked, jit.host(|host| host.patched)), (3, 3, 0, 3));
            assert_eq!((st.in_blocks, st.walked, st.entered, st.linked, st.fallen_into), (43, 0, 15, 11, 1));
            // Where the JIT counts what runs, a block counts its entries by a link itself.
            assert_eq!((st.entries, st.ran_records), (15, 43));
            // A second call is linked from its second block on: the loop arrives once.
            jit.reset_run_stats();
            (cx.cpu.r[2], cx.cpu.r[15]) = (7, BASE);
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut cx, 1000) }, Stop::Returned);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.entered, st.linked, st.links, st.entries), (15, 14, 3, 15));

            // And with links refused the same blocks leave for the loop every time.
            let mut cx = program.state();
            (cx.cpu.r[2], cx.cpu.r[14]) = (7, SENTINEL);
            let jit = Jit::new(Mapped::new()).without_links();
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut cx, 1000) }, Stop::Returned);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.blocks, st.links, st.linked, st.entered, jit.host(|host| host.patched)), (3, 0, 0, 15, 0));
        }

        /// Two blocks the guest's flags and registers go between in the host's, by a link and
        /// by a way out that finds the other in the table of arrivals: the first sets the flags
        /// and the second reads the carry before it sets any, and each reads what the other
        /// wrote. `by_value` has the two leave by `bx` through r8 and r9, and not by `b`.
        ///
        ///   BASE       adds r0, r0, r1 ; b BASE + 12      (bx r8)
        ///   BASE + 8   bx lr
        ///   BASE + 12  adc r3, r3, r0 ; movcs r4, r0 ; subs r2, r2, #1 ; bne BASE ; bx lr
        ///                                                  (... subs r2, r2, #1 ; bx r9)
        fn carried(by_value: bool) -> Program {
            let reg = Flags::REG_OPERAND;
            let adds = Record { rd: 0, rn: 0, rm: 1, flags: reg | Flags::SETFLAGS, ..record(Op::Add) };
            let adc = Record { rd: 3, rn: 3, rm: 0, flags: reg, ..record(Op::Adc) };
            let movcs = Record { cond: 2, rd: 4, rm: 0, flags: reg, ..record(Op::Mov) };
            let bx = |rm: u8| Record { rm, ..record(Op::Bx) };
            match by_value {
                false => Program::new(
                    &[
                        adds,
                        Record { imm: BASE + 12, ..record(Op::B) },
                        bx(14),
                        adc,
                        movcs,
                        subs(2, 1),
                        bne(BASE),
                        bx(14),
                    ],
                    &[1, 2],
                ),
                true => Program::new(&[adds, bx(8), bx(14), adc, movcs, subs(2, 1), bx(9)], &[1, 2, 6]),
            }
        }

        /// Runs [`carried`] in slices of `budget` by the interpreter and by a JIT that commits
        /// `mutation`, `rounds` slices, from r0 and r1 that carry out of every other sum; and
        /// says whether every slice left the same.
        fn carried_both(by_value: bool, budget: u64, rounds: usize, mutation: Option<Mutation>) -> bool {
            let program = carried(by_value);
            let state = || {
                let mut cx = program.shared_state();
                cx.cpu.r[..3].copy_from_slice(&[0x9000_0000, 0x7000_0001, 40]);
                (cx.cpu.r[8], cx.cpu.r[9], cx.cpu.r[14]) = (BASE + 12, BASE, SENTINEL);
                cx
            };
            let jit = Jit::mutated_by(Mapped::new(), mutation);
            let (mut jitted, mut interpreted) = (state(), state());
            (0..rounds).all(|_| {
                // SAFETY: the states are the test's own, over tables that outlive the calls,
                // and no record touches memory.
                let (a, b) =
                    unsafe { (jit.run(&raw mut jitted, budget), run_loop::<false>(&raw mut interpreted, budget)) };
                left(&jitted, a) == left(&interpreted, b) && jitted.cpu.r[3..5] == interpreted.cpu.r[3..5]
            })
        }

        #[test]
        fn registers_and_flags_go_from_block_to_block_in_the_hosts_and_leave_what_the_interpreter_leaves() {
            for by_value in [false, true] {
                for budget in 0..=45 {
                    assert!(carried_both(by_value, budget, 16, None), "slices of {budget}, by value {by_value}");
                }
            }
            // The blocks went to each other with no loop between: by the links, and by the
            // table. Of forty turns of the two and the return, the loop came to four blocks --
            // the first, the second, the first again, where the second's way out is linked,
            // and the return -- and the state was the guest's only there.
            let program = carried(false);
            let mut cx = program.shared_state();
            cx.cpu.r[..3].copy_from_slice(&[0x9000_0000, 0x7000_0001, 40]);
            cx.cpu.r[14] = SENTINEL;
            let jit = Jit::new(Mapped::new());
            // SAFETY: as in `carried_both`.
            assert_eq!(unsafe { jit.run(&raw mut cx, 10_000) }, Stop::Returned);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.links, st.linked, st.entered), (3, 77, 81));
            let program = carried(true);
            let mut cx = program.shared_state();
            cx.cpu.r[..3].copy_from_slice(&[0x9000_0000, 0x7000_0001, 1000]);
            (cx.cpu.r[8], cx.cpu.r[9], cx.cpu.r[14]) = (BASE + 12, BASE, SENTINEL);
            let jit = Jit::new(Mapped::new());
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut cx, 500) }, STEP_LIMIT);
            let st = stats(&jit, &mut cx);
            assert!(st.probed > 100 && st.linked == 0, "{st:?}");
        }

        #[test]
        fn the_two_mistakes_of_the_loops_entry_and_way_back_show_beside_the_interpreter() {
            // The flags as the loop left them, for a block entered by the loop that reads the
            // carry first: slices short enough have the loop enter it.
            assert!((0..=45).any(|budget| !carried_both(false, budget, 16, Some(Mutation::EntryFlags))));
            // r12, sp and lr stored after the pops: lr is what the loop had in x21.
            assert!(!carried_both(false, 1000, 4, Some(Mutation::LeaveOrder)));
            assert!(!carried_both(true, 7, 4, Some(Mutation::LeaveOrder)));
        }

        #[test]
        fn a_block_entered_by_a_link_with_less_left_than_it_runs_shows_beside_the_interpreter() {
            // A slice of four instructions over the two: the first block's three, and one of
            // the second's -- which the link's own test turns away, the block being three.
            // The mistake enters it with two left of the three.
            for budget in 2..=12 {
                assert!(both_of(two(), [0, 0, 7], budget, 16, None), "slices of {budget}");
            }
            assert!((2..=12).any(|budget| !both_of(two(), [0, 0, 7], budget, 16, Some(Mutation::LinkLeft))));
            // With enough left for every block the mistake changes nothing.
            assert!(both_of(two(), [0, 0, 7], 1000, 1, Some(Mutation::LinkLeft)));
        }

        #[test]
        fn a_call_to_the_other_set_under_a_condition_names_it_where_it_is_made_and_nowhere_else() {
            // A count that runs down, and while it has not, a call to two records of the
            // other instruction set, which come back:
            //
            //   BASE       add r4, r4, #1 ; subs r2, r2, #1 ; blxne BASE + 28
            //   BASE + 12  add r5, r5, #1 ; cmp r2, #0 ; bne BASE ; bx lr
            //   BASE + 28  add r6, r6, r4 ; bx lr                          (Thumb)
            //
            // Made, the call writes lr and arrives in Thumb; not made, the record after it is
            // fallen into -- or arrived at, where the line is broken there -- in ARM, with lr
            // as it was. The block has both ways out and they are linked.
            let thumb = |rec: Record| Record { flags: rec.flags | Flags::THUMB, ..rec };
            let ret = Record { rm: 14, ..record(Op::Bx) };
            let code = [
                add(4, 4, 1),
                subs(2, 1),
                Record { cond: 1, imm: BASE + 28, ..record(Op::BlxImm) },
                add(5, 5, 1),
                Record { rn: 2, imm: 0, ..record(Op::Cmp) },
                bne(BASE),
                ret,
                thumb(add_reg(6, 6, 4)),
                thumb(ret),
            ];
            for breaks in [&[][..], &[2][..]] {
                for budget in 0..=30 {
                    for count in [1, 5] {
                        let program = Program::new(&code, breaks);
                        assert!(both_of(program, [0, 0, count], budget, 14, None), "slices of {budget}, {breaks:?}");
                    }
                }
            }
            let mut program = Program::new(&code, &[]);
            let mut cx = program.state();
            cx.cpu.r[2] = 5;
            cx.cpu.r[14] = SENTINEL;
            let jit = Jit::new(Mapped::new());
            // SAFETY: the state is the test's own, over tables that outlive the call, and no
            // record touches memory.
            assert_eq!(unsafe { jit.run(&raw mut cx, 40) }, STEP_LIMIT);
            let st = stats(&jit, &mut cx);
            assert_eq!((cx.cpu.r[4], cx.cpu.r[6]), (5, 1 + 2 + 3 + 4), "four calls of five turns");
            assert_eq!(
                (st.walked <= 2, cx.want_mode),
                (true, 0),
                "in blocks but for the slice's end, and the set taken"
            );
            assert!(st.links >= 3 && st.linked >= st.links, "{} entered by {} links", st.linked, st.links);
            // The mistake: lr written by a call that is not made, which the return then goes by.
            assert!(!both(&code, [0, 0, 1], 30, 2, Some(Mutation::CallLinks)));
        }

        #[test]
        fn what_was_compiled_being_forgotten_undoes_the_links() {
            // The null page's switch thrown between two calls: the blocks made before it are
            // not entered again, their links are written back, and what is made after is
            // linked anew. The mistake leaves the links of the blocks forgotten as they were.
            for (mutation, undone) in [(None, 3u64), (Some(Mutation::LinkKept), 0)] {
                let mut program = two();
                let mut cx = program.state();
                let switch = core::cell::Cell::new(0u8);
                cx.null_page_faults = switch.as_ptr();
                let jit = Jit::mutated_by(Mapped::new(), mutation);
                let call = |cx: &mut Interpreter| {
                    (cx.cpu.r[2], cx.cpu.r[14], cx.cpu.r[15]) = (7, SENTINEL, BASE);
                    // SAFETY: the state is the test's own, over tables that outlive the call,
                    // and no record touches memory.
                    assert_eq!(unsafe { jit.run(&raw mut *cx, 1000) }, Stop::Returned);
                    stats(&jit, cx)
                };
                let st = call(&mut cx);
                assert_eq!((st.blocks, st.links, st.unlinked), (3, 3, 0));
                switch.set(1);
                let st = call(&mut cx);
                assert_eq!((st.blocks, st.links, st.unlinked), (6, 6, undone), "{mutation:?}");
                // Said by whoever threw it, it is done at once and not when the loop finds out.
                switch.set(0);
                jit.switched(false, false);
                assert_eq!(jit.stats().unlinked, 2 * undone, "{mutation:?}");
                let st = call(&mut cx);
                assert_eq!((st.blocks, st.links), (9, 9));
            }
        }

        /// The store of a slice with a memory watch armed, handed to the host: the run stops
        /// there, which is how a test of two threads has the one that was told come back.
        unsafe extern "C" fn stops_at_a_store(cx: *mut Interpreter, _: *const Record, _: u32, _: *mut u32) -> u32 {
            // SAFETY: the loop hands its own state.
            unsafe { (*cx).stop = TOLD };
            0
        }
        const TOLD: u32 = 77;
        static STOPS_AT_A_STORE: InterpreterHost =
            InterpreterHost { arrive: no_arrival, host_op: stops_at_a_store, unverified: verify, stored };

        #[test]
        fn a_memory_watch_armed_by_another_thread_brings_a_thread_out_of_a_chain_and_out_of_a_turn() {
            let str = Record { rd: 5, rn: 8, imm: 0, flags: Flags::PREINDEX, ..record(Op::Str) };
            // Two blocks that branch to each other for ever, the first storing a count:
            //   BASE       str r5, [r8] ; add r5, r5, #1 ; b BASE + 12
            //   BASE + 12  add r6, r6, #1 ; b BASE
            let chain = [
                str,
                add(5, 5, 1),
                Record { imm: BASE + 12, ..record(Op::B) },
                add(6, 6, 1),
                Record { imm: BASE, ..record(Op::B) },
            ];
            // And one block that branches to its own first for ever: it goes round inside.
            let turn = [str, add(5, 5, 1), Record { imm: BASE, ..record(Op::B) }];
            for (code, links, rounds) in [(&chain[..], 2u64, 0u64), (&turn[..], 0, 1)] {
                let program = Program::new(code, &[]);
                // The guest's memory, which the block stores its count to and the other thread
                // reads; and the process's watch, which the other thread arms.
                let memory: Vec<AtomicU64> = (0..8).map(|_| AtomicU64::new(0)).collect();
                let watch = core::sync::atomic::AtomicU32::new(0);
                let jit = Jit::new(Mapped::new());
                let state = || {
                    let mut cx = program.shared_state();
                    cx.base = memory.as_ptr().cast_mut().cast();
                    cx.mwatch_hi = watch.as_ptr();
                    cx.host = &raw const STOPS_AT_A_STORE;
                    cx.cpu.r[8] = 16;
                    cx
                };
                const INSIDE: u64 = 200_000;
                let (stop, steps, count, st) = std::thread::scope(|scope| {
                    let running = scope.spawn(|| {
                        let mut cx = state();
                        // A slice with no end to speak of: only the watch brings it back.
                        // SAFETY: the state is this thread's own, over tables that outlive
                        // the call, and the one store is into the memory above.
                        let stop = unsafe { jit.run(&raw mut cx, u64::MAX >> 1) };
                        (stop, cx.steps, cx.cpu.r[5], stats(&jit, &mut cx))
                    });
                    // Once the count is well past anything the loop does on the way to its
                    // links, the thread is inside: going from block to block, or round.
                    while memory[2].load(Ordering::Relaxed) & 0xFFFF_FFFF < INSIDE {
                        std::thread::yield_now();
                    }
                    watch.store(u32::MAX, Ordering::Relaxed);
                    jit.switched(true, false);
                    running.join().expect("the thread came back")
                });
                // It came back, to the loop and through it to the interpreter, which found the
                // watch at its first store and handed that to the host.
                assert!(matches!(stop, Stop::Host(host) if host.reason() == TOLD), "{stop:?}: {code:?}");
                assert!(u64::from(count) >= INSIDE && steps > INSIDE, "{count} stores, {steps} instructions");
                assert_eq!((st.links, st.unlinked, st.rounds), (links, links, rounds), "{code:?}");
                assert!(walked_for(&st, Cause::Watch) >= 1 && st.walked <= code.len() as u64, "{st:?}");
                let turns = st.turns;
                assert_eq!(turns != 0, rounds != 0);
                // With the watch gone the links are made again by the loop as it comes to
                // them, and the first slice has the block go round again.
                watch.store(0, Ordering::Relaxed);
                let mut cx = state();
                // SAFETY: as above.
                assert_eq!(unsafe { jit.run(&raw mut cx, 3000) }, STEP_LIMIT);
                let st = stats(&jit, &mut cx);
                assert_eq!((st.links, st.unlinked), (2 * links, links), "{code:?}");
                assert_eq!(st.turns - turns, if rounds != 0 { 999 } else { 0 }, "{code:?}");
                assert_eq!(st.in_blocks + st.walked, steps + 3000);
            }
        }

        #[test]
        fn the_two_switches_bring_a_thread_back_that_goes_from_block_to_block_by_the_table() {
            // Two blocks that go to each other for ever by what a register holds, the first
            // storing a count:
            //   BASE       str r5, [r8] ; add r5, r5, #1 ; bx r10
            //   BASE + 12  add r6, r6, #1 ; bx r11
            // No way out of either is to an address: nothing is linked, and what takes a
            // thread from one to the other is what the way out finds in the table.
            let str = Record { rd: 5, rn: 8, imm: 0, flags: Flags::PREINDEX, ..record(Op::Str) };
            let bx = |rm: u8| Record { rm, ..record(Op::Bx) };
            let code = [str, add(5, 5, 1), bx(10), add(6, 6, 1), bx(11)];
            const INSIDE: u64 = 200_000;
            // A slice long enough that only a switch ends it while the test waits, and
            // short enough to end by itself where the mistake has the thread stay.
            const SLICE: u64 = 400_000_000;
            for (null_page, mutation) in [(false, None), (true, None), (false, Some(Mutation::ProbeKept))] {
                let program = Program::new(&code, &[2, 4]);
                let memory: Vec<AtomicU64> = (0..8).map(|_| AtomicU64::new(0)).collect();
                let watch = core::sync::atomic::AtomicU32::new(0);
                let asked = AtomicU8::new(0);
                let jit = Jit::mutated_by(Mapped::new(), mutation);
                let state = || {
                    let mut cx = program.shared_state();
                    cx.base = memory.as_ptr().cast_mut().cast();
                    (cx.mwatch_hi, cx.null_page_faults) = (watch.as_ptr(), asked.as_ptr());
                    cx.host = &raw const STOPS_AT_A_STORE;
                    (cx.cpu.r[8], cx.cpu.r[10], cx.cpu.r[11]) = (16, BASE + 12, BASE);
                    cx
                };
                let (stop, steps, st) = std::thread::scope(|scope| {
                    let running = scope.spawn(|| {
                        let mut cx = state();
                        // SAFETY: the state is this thread's own, over tables that outlive
                        // the call, and the one store is into the memory above.
                        let stop = unsafe { jit.run(&raw mut cx, SLICE) };
                        (stop, cx.steps, stats(&jit, &mut cx))
                    });
                    while memory[2].load(Ordering::Relaxed) & 0xFFFF_FFFF < INSIDE {
                        std::thread::yield_now();
                    }
                    if null_page {
                        asked.store(1, Ordering::Relaxed);
                        jit.switched(false, true);
                        // The thread is to make its blocks again, which only the loop
                        // does: then a watch ends its slice.
                        while jit.stats().blocks < 4 {
                            std::thread::yield_now();
                        }
                    }
                    watch.store(u32::MAX, Ordering::Relaxed);
                    jit.switched(true, false);
                    running.join().expect("the thread came back")
                });
                assert_eq!((st.links, st.linked, st.rounds), (0, 0, 0));
                assert!(st.probed >= INSIDE, "{st:?}");
                match mutation {
                    // It came back: to the loop, and through it to the interpreter, which
                    // found the watch at its first store and handed that to the host.
                    None => {
                        assert!(matches!(stop, Stop::Host(host) if host.reason() == TOLD), "{stop:?}");
                        assert!(steps < SLICE && walked_for(&st, Cause::Watch) >= 1 && st.walked <= 5, "{st:?}");
                        assert_eq!(st.blocks, if null_page { 4 } else { 2 });
                    }
                    // The mistake: the table as it was, the thread stayed among its blocks
                    // to the end of its slice.
                    Some(_) => assert_eq!((stop, steps, st.walked), (STEP_LIMIT, SLICE, 0)),
                }
            }
        }

        #[test]
        fn a_link_is_made_only_where_every_interpreter_seen_would_arrive_by_itself() {
            use ios32_interpreter::Standin;
            // Two interpreters of one session, the second made after a library was loaded:
            // it has a stand-in where the first has none. Here it is at the second block of
            // the two, so that its arrival there is the host's and the first one's the
            // loop's own.
            let program = two();
            let jit = Jit::new(Mapped::new());
            let call = |cx: &mut Interpreter| {
                (cx.cpu.r[2], cx.cpu.r[14], cx.cpu.r[15]) = (7, SENTINEL, BASE);
                // SAFETY: the state is the test's own, over tables that outlive the call, and
                // no record touches memory.
                let stop = unsafe { jit.run(&raw mut *cx, 1000) };
                (stop, stats(&jit, cx))
            };
            let mut first = program.shared_state();
            let (stop, st) = call(&mut first);
            assert_eq!((stop, st.links, st.unlinked), (Stop::Returned, 3, 0));
            // The second: the links made without knowing of it are undone before it runs a
            // block, and its way from the first block to the second is the host's -- which
            // here has no code to answer with.
            let standins = [Standin { addr: BASE + 12, id: 1 }];
            let mut second = program.shared_state();
            second.standins = standins.as_ptr();
            second.standin_count = 1;
            second.standin_range = u64::from(BASE + 12) | (2 << 32);
            let (stop, st) = call(&mut second);
            assert!(matches!(stop, Stop::Host(host) if host.reason() == NO_CODE), "{stop:?}");
            assert_eq!((st.links, st.unlinked), (3, 3));
            // The first again: the way to the second block is never linked now, for either
            // of them; the two others are, as they were.
            jit.reset_run_stats();
            let (stop, st) = call(&mut first);
            assert_eq!((stop, st.links, st.unlinked), (Stop::Returned, 5, 3));
            // Seven arrivals at the second block, the first block twice and the return once
            // by the loop; and the first block five times from the second, by the link.
            assert_eq!((st.entered, st.linked), (15, 5));
        }

        /// A long multiply, which the emitter declines and the interpreter walks, and after
        /// it the six that branch to their own first: so that the block of the six is
        /// fallen into, which is no arrival, and only its turns are.
        fn fallen_into_and_round() -> Program {
            let walked = Record { rd: 9, rn: 10, rm: 11, rs: 12, ..record(Op::Umaal) };
            let code: Vec<Record> = [walked].into_iter().chain(six(BASE + 4)).collect();
            Program::new(&code, &[])
        }

        /// What `jit` and the interpreter leave of the six fallen into, each over a state
        /// with a stand-in at the six's first record, slice by slice.
        fn with_a_stand_in_at_the_turn<const CHECK: bool>(
            program: &Program,
            jit: &Jit<Mapped, CHECK>,
            budget: u64,
        ) -> (Left, Left, Stats) {
            use ios32_interpreter::Standin;
            let standins = [Standin { addr: BASE + 4, id: 1 }];
            let state = || {
                let mut cx = program.shared_state();
                cx.standins = standins.as_ptr();
                cx.standin_count = 1;
                cx.standin_range = u64::from(BASE + 4) | (2 << 32);
                cx.cpu.r[2] = 100;
                cx
            };
            let (mut jitted, mut interpreted) = (state(), state());
            // SAFETY: the states are the test's own, over tables that outlive the calls, and
            // no record touches memory.
            let (a, b) = unsafe { (jit.run(&raw mut jitted, budget), run_loop::<false>(&raw mut interpreted, budget)) };
            (left(&jitted, a), left(&interpreted, b), stats(jit, &mut jitted))
        }

        #[test]
        fn a_block_goes_round_only_where_every_interpreter_seen_would_arrive_by_itself() {
            // Two interpreters of one session, as above: the second has a stand-in at the
            // first record of a block that goes round. It falls into the block -- no
            // arrival, and no stand-in -- and at the end of the first turn the branch to
            // that record is an arrival, which is the host's: here it has no code to answer
            // with, and the slice stops there after the multiply and one turn.
            for budget in [8, 13, 400] {
                let program = fallen_into_and_round();
                let jit = Jit::new(Mapped::new());
                // The first, with no stand-in: the block is made going round, and goes round.
                let mut first = program.shared_state();
                first.cpu.r[2] = 100;
                // SAFETY: as in `with_a_stand_in_at_the_turn`.
                assert_eq!(unsafe { jit.run(&raw mut first, 61) }, STEP_LIMIT);
                let st = stats(&jit, &mut first);
                assert_eq!((st.rounds, st.turns, st.in_blocks, st.walked), (1, 9, 60, 1));
                let (jitted, interpreted, st) = with_a_stand_in_at_the_turn(&program, &jit, budget);
                assert_eq!(jitted, interpreted, "a slice of {budget}");
                assert!(matches!(jitted.0, Stop::Host(host) if host.reason() == NO_CODE), "{:?}", jitted.0);
                assert_eq!((jitted.3, st.turns), (7, 9), "the second took no turn inside");
                // And the first goes round no more: each of its turns is an arrival now.
                first.cpu.r[15] = BASE;
                // SAFETY: as above.
                assert_eq!(unsafe { jit.run(&raw mut first, 61) }, STEP_LIMIT);
                let st = stats(&jit, &mut first);
                assert_eq!((st.rounds, st.turns), (1, 9));
            }
            // The second first: the block is made for it, and leaves at every turn for
            // whoever runs it.
            let program = fallen_into_and_round();
            let jit = Jit::new(Mapped::new());
            let (jitted, interpreted, st) = with_a_stand_in_at_the_turn(&program, &jit, 400);
            assert_eq!((jitted, st.rounds), (interpreted, 0));
            // The first after it, in a JIT that has seen the second: no turn inside either.
            let mut first = program.shared_state();
            first.cpu.r[2] = 100;
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut first, 61) }, STEP_LIMIT);
            assert_eq!(stats(&jit, &mut first).turns, 0);
        }

        #[test]
        fn a_turn_asked_of_the_one_interpreter_a_block_is_made_for_shows_beside_the_interpreter() {
            let program = fallen_into_and_round();
            let jit = Jit::mutated_by(Mapped::new(), Some(Mutation::TurnStandin));
            let mut first = program.shared_state();
            first.cpu.r[2] = 100;
            // SAFETY: as in `with_a_stand_in_at_the_turn`.
            assert_eq!(unsafe { jit.run(&raw mut first, 61) }, STEP_LIMIT);
            let (jitted, interpreted, st) = with_a_stand_in_at_the_turn(&program, &jit, 400);
            // The interpreter stops at the stand-in after the multiply and one turn; the
            // block went round past it sixty-five times more, until less of the slice was
            // left than a turn, and only then left for the arrival.
            assert!(matches!(interpreted.0, Stop::Host(host) if host.reason() == NO_CODE));
            assert_eq!((jitted.0, interpreted.3, jitted.3, st.rounds), (interpreted.0, 7, 397, 1));
        }

        #[test]
        fn an_address_an_images_map_gave_up_is_linked_to_and_gone_round_at_no_more() {
            // The two that branch to each other, linked both ways, with a record between
            // them so that neither is where the line goes on from the other: one of them
            // at an address the map then gives up.
            let ret = Record { rm: 14, ..record(Op::Bx) };
            let pair: Vec<Record> = six(BASE + 28).into_iter().chain([ret]).chain(six(BASE)).collect();
            let program = Program::new(&pair, &[]);
            let jit = Jit::new(Mapped::new());
            let mut cx = program.shared_state();
            let go = |cx: &mut Interpreter, steps: u64| {
                (cx.cpu.r[2], cx.cpu.r[15], cx.want_mode) = (u32::MAX, BASE, 0);
                // SAFETY: the state is the test's own, over tables that outlive the call, and
                // no record touches memory.
                assert_eq!(unsafe { jit.run(&raw mut *cx, steps) }, STEP_LIMIT);
                stats(&jit, cx)
            };
            let st = go(&mut cx, 600);
            assert_eq!((st.links, st.unlinked, st.linked), (2, 0, 97));
            jit.given_up(BASE + 28, 4);
            // Both links are undone, and the one to the block at the address is not made
            // again: every second block is arrived at.
            let st = go(&mut cx, 600);
            assert_eq!((st.links, st.unlinked, st.linked), (3, 2, 97 + 48));
            // And a block that goes round at such an address leaves at every turn.
            let program = Program::new(&six(BASE), &[]);
            let jit = Jit::new(Mapped::new());
            let mut cx = program.shared_state();
            let go = |cx: &mut Interpreter, steps: u64| {
                (cx.cpu.r[2], cx.cpu.r[15], cx.want_mode) = (u32::MAX, BASE, 0);
                // SAFETY: as above.
                assert_eq!(unsafe { jit.run(&raw mut *cx, steps) }, STEP_LIMIT);
                stats(&jit, cx)
            };
            assert_eq!(go(&mut cx, 600).turns, 99);
            jit.given_up(BASE, 24);
            let st = go(&mut cx, 600);
            assert_eq!((st.turns, st.rounds, st.entered), (99, 1, 200));
            // One made after is made leaving.
            let program = Program::new(&six(BASE), &[]);
            let jit = Jit::new(Mapped::new());
            jit.given_up(BASE, 2);
            let mut cx = program.shared_state();
            (cx.cpu.r[2], cx.cpu.r[15]) = (u32::MAX, BASE);
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut cx, 600) }, STEP_LIMIT);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.turns, st.rounds, st.entered), (0, 0, 100));
        }

        /// Two blocks that go to each other by what a register holds, as a call through a
        /// pointer and its return do, with a record between them that neither comes to:
        ///   BASE       add r4, r4, #1 ; bx r8
        ///   BASE + 8   bx lr
        ///   BASE + 12  add r5, r5, r4 ; subs r2, r2, #1 ; bx r9
        /// A `bx` is where a line ends: the records after the two are arrived at.
        fn by_registers() -> Program {
            let bx = |rm: u8| Record { rm, ..record(Op::Bx) };
            Program::new(&[add(4, 4, 1), bx(8), bx(14), add_reg(5, 5, 4), subs(2, 1), bx(9)], &[1, 2, 5])
        }

        /// A state over `program` with r8 and r9 where the two blocks of [`by_registers`] go.
        fn going_by(program: &Program, r8: u32, r9: u32) -> Interpreter {
            let mut cx = program.shared_state();
            (cx.cpu.r[2], cx.cpu.r[8], cx.cpu.r[9], cx.cpu.r[14]) = (1000, r8, r9, SENTINEL);
            cx
        }

        #[test]
        fn an_arrival_the_table_answers_is_the_arrival_the_loop_would_have_made_wherever_a_slice_ends() {
            // To each other for ever; then with the second going to the first as Thumb, which
            // the record there is not -- the arrival is the host's, which has no code to
            // answer with -- and with the first going to the sentinel.
            for (r8, r9) in [(BASE + 12, BASE), (BASE + 12, BASE | 1), (SENTINEL, BASE)] {
                for budget in 0..=14 {
                    let program = by_registers();
                    let jit = Jit::new(Mapped::new());
                    let (mut jitted, mut interpreted) = (going_by(&program, r8, r9), going_by(&program, r8, r9));
                    for slice in 0..12 {
                        // SAFETY: the states are the test's own, over tables that outlive the
                        // calls, and no record touches memory.
                        let (a, b) = unsafe {
                            (jit.run(&raw mut jitted, budget), run_loop::<false>(&raw mut interpreted, budget))
                        };
                        assert_eq!(left(&jitted, a), left(&interpreted, b), "slice {slice} of {budget}, to {r9:#x}");
                    }
                    let st = stats(&jit, &mut jitted);
                    // Where both go round and a slice is long enough for a block: a block's
                    // door is shown by the arrival that comes to it when it is made
                    // already, and the arrivals after that are the table's. (A slice that
                    // ends inside a block has the next begin at a record in the middle of
                    // it, which is a block of its own with a door of its own.)
                    if (r8, r9) == (BASE + 12, BASE) && budget >= 5 {
                        assert!(
                            st.doors >= 2 && st.door_slots == 4096 && st.tabled != 0,
                            "a slice of {budget}: {st:?}"
                        );
                    }
                    if (r8, r9) == (BASE + 12, BASE) && budget == 10 {
                        // Four blocks a slice, twelve slices: the four arrivals before each
                        // door is shown, and forty-four the table answers -- the first of
                        // a slice for the loop, and the three after it for the block
                        // before, which goes on into the block it finds. A slice ends with
                        // a way out finding a block that nothing is left for: the block
                        // answers as the way out would have, and the count is taken back.
                        assert_eq!((st.doors, st.tabled, st.probed, st.entered), (2, 11, 33, 48));
                        assert_eq!((st.probes_missed, st.linked, st.links), (4 + 11, 0, 0));
                    }
                }
            }
            // A JIT that links nothing shows no door.
            let program = by_registers();
            let jit = Jit::new(Mapped::new()).without_links();
            let mut cx = going_by(&program, BASE + 12, BASE);
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut cx, 500) }, STEP_LIMIT);
            let st = stats(&jit, &mut cx);
            assert_eq!((st.tabled, st.doors, st.door_slots, st.entered), (0, 0, 0, 200));
            assert_eq!((st.probed, st.probes_missed), (0, 0));
        }

        /// What `jit` and the interpreter leave of [`by_registers`], each over a state that
        /// has a stand-in at the second block, after one slice.
        fn with_a_stand_in_at_a_door<const CHECK: bool>(program: &Program, jit: &Jit<Mapped, CHECK>) -> (Left, Left) {
            use ios32_interpreter::Standin;
            let standins = [Standin { addr: BASE + 12, id: 1 }];
            let state = || {
                let mut cx = going_by(program, BASE + 12, BASE);
                cx.standins = standins.as_ptr();
                cx.standin_count = 1;
                cx.standin_range = u64::from(BASE + 12) | (2 << 32);
                cx
            };
            let (mut jitted, mut interpreted) = (state(), state());
            // SAFETY: the states are the test's own, over tables that outlive the calls, and
            // no record touches memory.
            let (a, b) = unsafe { (jit.run(&raw mut jitted, 500), run_loop::<false>(&raw mut interpreted, 500)) };
            (left(&jitted, a), left(&interpreted, b))
        }

        #[test]
        fn the_table_answers_only_where_every_interpreter_seen_would_arrive_by_itself() {
            let program = by_registers();
            let jit = Jit::new(Mapped::new());
            let mut first = going_by(&program, BASE + 12, BASE);
            // SAFETY: the state is the test's own, over tables that outlive the call.
            assert_eq!(unsafe { jit.run(&raw mut first, 500) }, STEP_LIMIT);
            let st = stats(&jit, &mut first);
            // Two arrivals at each block before its door is shown; every block after that
            // is entered from the block before, which finds it in the table.
            assert_eq!((st.doors, st.tabled, st.probed, st.probes_missed), (2, 0, 196, 4));
            // The second has a stand-in where the first's `bx r8` goes: the doors shown
            // without knowing of it are taken out before it runs a block, and its arrival
            // there is the host's -- which here has no code to answer with.
            let (jitted, interpreted) = with_a_stand_in_at_a_door(&program, &jit);
            assert_eq!(jitted, interpreted);
            assert!(matches!(jitted.0, Stop::Host(host) if host.reason() == NO_CODE), "{:?}", jitted.0);
            assert_eq!(jitted.3, 2, "the first block, and the arrival");
            // The first again: the door of the block with no stand-in was shown again by
            // the second's own arrival there, and the one where the second has a stand-in
            // never is -- every second arrival is made.
            first.cpu.r[15] = BASE;
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut first, 500) }, STEP_LIMIT);
            let st = stats(&jit, &mut first);
            assert_eq!((st.doors, st.tabled, st.probed - 196, st.entered), (3, 1, 99, 400));
            // The mistake: the doors left, the second is answered with the function's own
            // block and runs on to the end of its slice.
            let jit = Jit::mutated_by(Mapped::new(), Some(Mutation::ProbeStandin));
            let mut first = going_by(&program, BASE + 12, BASE);
            // SAFETY: as above.
            assert_eq!(unsafe { jit.run(&raw mut first, 500) }, STEP_LIMIT);
            let (jitted, interpreted) = with_a_stand_in_at_a_door(&program, &jit);
            assert!(matches!(interpreted.0, Stop::Host(host) if host.reason() == NO_CODE));
            assert_eq!((jitted.0, jitted.3, interpreted.3), (STEP_LIMIT, 500, 2));
        }

        #[test]
        fn the_two_switches_and_a_map_that_gives_an_address_up_take_the_doors_out_of_the_table() {
            let program = by_registers();
            let jit = Jit::new(Mapped::new());
            let watch = core::sync::atomic::AtomicU32::new(0);
            let null_page = AtomicU8::new(0);
            let mut cx = going_by(&program, BASE + 12, BASE);
            (cx.mwatch_hi, cx.null_page_faults) = (watch.as_ptr(), null_page.as_ptr());
            let mut interpreted = going_by(&program, BASE + 12, BASE);
            let mut go = |cx: &mut Interpreter| {
                // SAFETY: the states are the test's own, over tables that outlive the calls,
                // and no record touches memory.
                let (a, b) = unsafe { (jit.run(&raw mut *cx, 500), run_loop::<false>(&raw mut interpreted, 500)) };
                assert_eq!(left(cx, a), left(&interpreted, b));
                let st = stats(&jit, cx);
                (st.doors, st.tabled + st.probed, st.blocks)
            };
            assert_eq!(go(&mut cx), (2, 196, 2));
            // An address the map gives up: every door is taken out, and the one there is
            // never shown again.
            jit.given_up(BASE + 12, 4);
            assert_eq!(go(&mut cx), (3, 196 + 99, 2));
            // A memory watch armed: nothing is read from the table, by a slice that begins
            // with one or after one, until a slice begins with none.
            watch.store(u32::MAX, Ordering::Relaxed);
            jit.switched(true, false);
            watch.store(0, Ordering::Relaxed);
            assert_eq!(go(&mut cx), (3, 295 + 100, 2));
            // The null page's switch: what was compiled is forgotten, and the doors with it;
            // the blocks made again have theirs shown as the loop comes to them.
            null_page.store(1, Ordering::Relaxed);
            jit.switched(false, true);
            assert_eq!(go(&mut cx), (4, 395 + 98, 4));
        }

        #[test]
        fn a_block_a_link_comes_to_and_is_not_to_enter_answers_as_the_block_before_it_would_have() {
            // Two blocks that go to each other, the second with arithmetic on doubles in it:
            //   BASE       add r4, r4, #1 ; subs r2, r2, #1 ; bne BASE + 16
            //   BASE + 12  bx lr
            //   BASE + 16  vadd d0, d1, d2 ; add r5, r5, #1 ; b BASE
            // Under a length of FPSCR's the second is not entered, by the loop or by the link
            // from the first: its way in by a link asks what its way in from the loop asks,
            // before it counts anything, and hands back the first block's way out as that
            // block would have answered it -- so the loop arrives, finds the block, is told it
            // was not entered and has the interpreter walk its three records, every time.
            let vadd = Record { rd: 0, rn: 1, rm: 2, extra: 1, ..record(Op::Vadd) };
            let ret = Record { rm: 14, ..record(Op::Bx) };
            let code = [
                add(4, 4, 1),
                subs(2, 1),
                bne(BASE + 16),
                ret,
                vadd,
                add(5, 5, 1),
                Record { imm: BASE, ..record(Op::B) },
            ];
            const LENGTH: u32 = 3 << 16;
            for (fpscr, links, linked, walked) in [(LENGTH, 2u64, 0u64, 15u64), (0, 3, 8, 0)] {
                let mut program = Program::new(&code, &[]);
                let (mut jitted, mut interpreted) = (program.state(), program.state());
                let jit = Jit::new(Mapped::new());
                for cx in [&mut jitted, &mut interpreted] {
                    (cx.cpu.r[2], cx.cpu.r[14], cx.cpu.fpscr) = (6, SENTINEL, fpscr);
                    for (number, d) in cx.cpu.d.iter_mut().enumerate() {
                        *d = (1.5 + number as f64).to_bits();
                    }
                }
                // SAFETY: the states are the test's own, over tables that outlive the calls,
                // and no record touches memory.
                let (a, b) = unsafe { (jit.run(&raw mut jitted, 1000), run_loop::<false>(&raw mut interpreted, 1000)) };
                assert_eq!(left(&jitted, a), left(&interpreted, b), "FPSCR {fpscr:#x}");
                assert_eq!((a, jitted.cpu.d), (Stop::Returned, interpreted.cpu.d), "FPSCR {fpscr:#x}");
                let st = stats(&jit, &mut jitted);
                // The way to the second block is linked either way, and the fall into the
                // return; the way back from the second only where it runs. It is entered five
                // times then, the first of them by the loop, and the first block five times
                // after it, the first of those by the loop too.
                assert_eq!((st.links, st.linked, walked_for(&st, Cause::NotEntered)), (links, linked, walked));
                assert_eq!(st.in_blocks + st.walked, jitted.steps);
            }
        }
    }

    thread_local! {
        /// The records the interpreter handed to the host, by their address: what tells a watch.
        static HANDED: core::cell::RefCell<Vec<u32>> = const { core::cell::RefCell::new(Vec::new()) };
    }

    /// An import answered in the loop: it charges an instruction and leaves the pc on the first
    /// record -- and, where r4 asks for it, arms a memory watch on the way.
    unsafe extern "C" fn import(
        cx: *mut Interpreter,
        _: u64,
        charged: *mut u64,
        rec: *mut *const Record,
        index: *mut u32,
    ) -> u32 {
        // SAFETY: the loop hands its own state and room for the three answers; the watch's
        // word is the test's, made writable.
        unsafe {
            if (*cx).cpu.r[4] != 0 {
                (*cx).mwatch_hi.cast_mut().write(u32::MAX);
            }
            (*cx).cpu.r[15] = BASE;
            *charged = 1;
            *rec = (*cx).code;
            *index = 0;
        }
        0
    }
    /// A record that is the host's to run: noted, and run as nothing.
    unsafe extern "C" fn handed(_: *mut Interpreter, _: *const Record, pc: u32, _: *mut u32) -> u32 {
        HANDED.with(|handed| handed.borrow_mut().push(pc));
        1
    }
    static WITH_AN_IMPORT: InterpreterHost =
        InterpreterHost { arrive: import, host_op: handed, unverified: verify, stored };

    #[test]
    fn a_memory_watch_armed_by_an_arrival_has_the_rest_of_the_slice_interpreted() {
        // add ; str ; add ; bx lr, come to through an import. With no watch the four are one
        // block. With one armed by the import, the block is not entered: the interpreter walks
        // the line, and at the store finds the watch and hands the record to the host, which
        // is what tells the watch of it.
        let code =
            [record(Op::Add), Record { flags: Flags::PREINDEX, ..record(Op::Str) }, record(Op::Add), record(Op::Bx)];
        for (arms, entries, interpreted, told) in [(0u32, 1u64, 0u64, vec![]), (1, 0, 4, vec![BASE + 4])] {
            let mut program = Program::new(&code, &[]);
            let mut cx = program.state();
            let watch = core::cell::Cell::new(0u32);
            cx.mwatch_hi = watch.as_ptr();
            cx.host = &raw const WITH_AN_IMPORT;
            cx.cpu.r[4] = arms;
            // Where the stand-in block goes, and where the interpreted return does.
            cx.cpu.r[1] = SENTINEL;
            cx.cpu.r[14] = SENTINEL;
            // Somewhere that is no record's: the arrival is the host's.
            cx.cpu.r[15] = 0x8000;
            HANDED.with(|handed| handed.borrow_mut().clear());
            let jit = Jit::new(TestHost::new());
            // SAFETY: the state is the test's own, over tables that outlive the call; the
            // store is the host's and touches no memory.
            let stop = unsafe { jit.run(&raw mut cx, 100) };
            let st = stats(&jit, &mut cx);
            assert_eq!((st.entries, st.interpreted), (entries, interpreted), "watch armed: {arms}");
            assert_eq!(
                (st.entered, st.walks, st.in_blocks, walked_for(&st, Cause::Watch)),
                (entries, 0, 4 - interpreted, interpreted),
                "watch armed: {arms}"
            );
            assert_eq!(HANDED.with(|handed| handed.borrow().clone()), told, "watch armed: {arms}");
            assert_eq!((stop, cx.steps), (Stop::Returned, 4), "watch armed: {arms}");
        }
    }

    /// A block during which a memory watch is armed, as another thread arms one: it counts
    /// itself in r0 and goes where r1 says, and where r4 asks for it the watch is armed when it
    /// comes back.
    unsafe extern "C" fn armed_meanwhile(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {
        // SAFETY: the tests hand the loop a state of their own, whose watch word is the test's,
        // made writable.
        let left = unsafe { counts_itself(state, left) };
        // SAFETY: as above.
        let next = unsafe { leaves_for(state, (*state).cpu.r[1]) };
        // SAFETY: as above.
        let cx = unsafe { &mut *state };
        cx.cpu.r[0] += 1;
        if cx.cpu.r[4] != 0 {
            // SAFETY: as above.
            unsafe { cx.mwatch_hi.cast_mut().write(u32::MAX) };
        }
        Answer { next, left }
    }
    static WITH_A_STORE: InterpreterHost =
        InterpreterHost { arrive: no_arrival, host_op: handed, unverified: verify, stored };

    #[test]
    fn a_memory_watch_armed_while_a_block_runs_is_seen_before_the_next_block_is_entered() {
        // Two lines: a return at BASE, and at BASE + 4 add ; str ; add ; bx lr. The first is a
        // block that goes on to the second, with no import and no stand-in between them: an
        // arrival the loop takes itself, which charges nothing. With no watch the second line
        // is a block too. With one armed while the first block ran -- by nothing this slice
        // called: by another thread -- the second is not entered, and the interpreter walks it
        // and hands the store to the host, which is what tells the watch of it.
        let code = [
            record(Op::Bx),
            record(Op::Add),
            Record { flags: Flags::PREINDEX, ..record(Op::Str) },
            record(Op::Add),
            record(Op::Bx),
        ];
        for (arms, entries, interpreted, told) in [(0u32, 2u64, 0u64, vec![]), (1, 1, 4, vec![BASE + 8])] {
            let mut program = Program::new(&code, &[]);
            let mut cx = program.state();
            let watch = core::cell::Cell::new(0u32);
            cx.mwatch_hi = watch.as_ptr();
            cx.host = &raw const WITH_A_STORE;
            cx.cpu.r[4] = arms;
            // Where the interpreted return of the second line goes.
            cx.cpu.r[14] = SENTINEL;
            HANDED.with(|handed| handed.borrow_mut().clear());
            let mut host = TestHost::new();
            host.block = armed_meanwhile;
            let jit = Jit::new(host);
            // The first block goes to the second line; a second block, entered, would go there
            // again and again until the slice ended, so the slice is the five instructions.
            let stop = run(&jit, &mut cx, BASE + 4, 5);
            let st = jit.stats();
            assert_eq!((st.entries, st.interpreted), (entries, interpreted), "watch armed: {arms}");
            assert_eq!(HANDED.with(|handed| handed.borrow().clone()), told, "watch armed: {arms}");
            // The slice ends after the second line either way: on its way round again, or at
            // where its return went.
            let ended = if arms == 0 { BASE + 4 } else { SENTINEL };
            assert_eq!((stop, cx.steps, cx.cpu.r[15]), (STEP_LIMIT, 5, ended), "watch armed: {arms}");
        }
    }

    #[test]
    fn a_state_says_which_jit_has_seen_its_kind_and_a_slice_of_it_asks_no_more() {
        let mut program = Program::ops(&[Op::Add, Op::Bx]);
        let mut cx = program.state();
        assert_eq!(cx.jit_seen, 0, "a state is made with no JIT having seen it");
        let jit = Jit::new(TestHost::new());
        run(&jit, &mut cx, BASE, 1);
        let mark = cx.jit_seen;
        assert_eq!((mark, jit.seen.kinds.load(Ordering::Relaxed)), (jit.mark(), 1), "seen, and noted once");
        // Another slice asks nothing more: a kind it had not would be noted again, and is not.
        (cx.stub_lo, cx.stub_span) = (0x10, 0x10);
        cx.cpu.r[15] = BASE;
        run(&jit, &mut cx, BASE, 1);
        assert_eq!((cx.jit_seen, jit.seen.kinds.load(Ordering::Relaxed)), (mark, 1));
        // Made nought, as the host makes it where it settles the stand-ins again: the kind is asked,
        // and it is a new one.
        cx.jit_seen = 0;
        cx.cpu.r[15] = BASE;
        run(&jit, &mut cx, BASE, 1);
        assert_eq!((cx.jit_seen, jit.seen.kinds.load(Ordering::Relaxed)), (mark, 2));
        // Another JIT: the word is the first's, which is not this one's, and the kind is noted here too.
        let other = Jit::new(TestHost::new());
        cx.cpu.r[15] = BASE;
        run(&other, &mut cx, BASE, 1);
        assert_eq!((cx.jit_seen, other.seen.kinds.load(Ordering::Relaxed)), (other.mark(), 1));
        assert_ne!(other.mark(), mark);
    }

    #[test]
    fn a_session_counts_what_it_compiled_and_nothing_of_what_ran() {
        let mut program = Program::ops(&CODE);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new()).uncounted();
        let stop = run(&jit, &mut cx, BASE + 8, 4);
        // What ran is what a counted one runs.
        assert_eq!((stop, cx.cpu.r[0], cx.steps), (STEP_LIMIT, 2, 4));
        let st = jit.stats();
        assert_eq!((st.blocks, st.records), (2, 3));
        assert_eq!((st.entries, st.interpreted, st.ran_records), (0, 0, 0));
        // What its slices came to is in the state that ran them, until that is handed in.
        assert_eq!((st.slices, st.entered, st.in_blocks), (0, 0, 0));
        assert_eq!((cx.tally.slices, cx.tally.steps, cx.tally.open), (1, 4, 0));
        let st = stats(&jit, &mut cx);
        assert_eq!((st.slices, st.entered, st.in_blocks, st.walked), (1, 2, 3, 1));
        assert_eq!(cx.tally, Tally::default());
    }

    #[test]
    fn four_threads_in_one_jit_compile_each_block_once_and_each_ends_where_the_interpreter_does() {
        // Sixty-four lines of two adds and a return, each a block of three records. Every
        // thread comes to every line, many times over and in an order of its own, so each
        // line is first come to by several threads at once: one of them compiles it and the
        // others find it made. A block is the stand-in, which counts itself in the thread's
        // own r0.
        const LINES: u32 = 64;
        const ROUNDS: u32 = 200;
        const THREADS: u32 = 4;
        let code: Vec<Record> = (0..LINES).flat_map(|_| [record(Op::Add), record(Op::Add), record(Op::Bx)]).collect();
        let program = Program::new(&code, &[]);
        let jit = Jit::new(TestHost::new());
        let (program, jit) = (&program, &jit);
        std::thread::scope(|scope| {
            for thread in 0..THREADS {
                scope.spawn(move || {
                    let mut cx = program.shared_state();
                    let mut interpreted = program.shared_state();
                    for round in 0..ROUNDS {
                        for n in 0..LINES {
                            // A stride that is odd is every line once, begun somewhere else
                            // each round and by each thread.
                            let line = (n * (2 * thread + 1) + round + 17 * thread) % LINES;
                            cx.cpu.r[15] = BASE + 12 * line;
                            assert_eq!(run(jit, &mut cx, SENTINEL, 100), Stop::Returned);
                            interpreted.cpu.r[15] = BASE + 12 * line;
                            interpreted.cpu.r[14] = SENTINEL;
                            // SAFETY: the state is the thread's own, over tables every thread
                            // only reads, and no record touches memory.
                            let stop = unsafe { run_loop::<false>(&raw mut interpreted, 100) };
                            assert_eq!(stop, Stop::Returned);
                            assert_eq!((cx.steps, cx.cpu.r[15]), (interpreted.steps, interpreted.cpu.r[15]));
                        }
                    }
                    assert_eq!(cx.cpu.r[0], ROUNDS * LINES, "every block the thread entered ran on its own state");
                });
            }
        });
        // Each line was compiled once, however many threads came to it first, and every entry
        // of every thread was counted.
        let st = jit.stats();
        assert_eq!(jit.host(|host| host.installed.len()), LINES as usize);
        assert_eq!((st.blocks, st.records), (u64::from(LINES), u64::from(3 * LINES)));
        assert_eq!(st.entries, u64::from(THREADS * ROUNDS * LINES));
        assert_eq!((st.ran_records, st.interpreted), (3 * st.entries, 0));
    }

    #[test]
    fn two_records_that_share_a_slot_of_the_cache_keep_their_blocks_and_their_counts() {
        // Records as many apart as the cache has slots are one slot's: a return at each end of
        // a run of them as long as the cache, which no image here is.
        let far = CACHE_SLOTS;
        let mut program = Program::sparse(far + 1, &[(0, record(Op::Bx)), (far, record(Op::Bx))]);
        let mut cx = program.state();
        let jit = Jit::new(TestHost::new());
        let there = BASE + 4 * far as u32;
        for _ in 0..3 {
            cx.cpu.r[15] = BASE;
            assert_eq!(run(&jit, &mut cx, there, 2), STEP_LIMIT);
        }
        let st = stats(&jit, &mut cx);
        assert_eq!(jit.host(|host| host.installed.len()), 2, "evicted, and found again behind the cache");
        assert_eq!((st.blocks, st.entries, st.ran_records), (2, 6, 6));
        // Each lookup missed, and all but the first two found behind the cache what was made.
        assert_eq!((st.missed, st.found_behind, st.cache_slots), (6, 4, CACHE_SLOTS as u64));
    }

    #[test]
    fn the_two_mistakes_of_the_loop_show_in_what_it_counts_and_where_it_goes() {
        // The instantiation that commits a mistake uses 16,384 slots of the cache, and records
        // that many apart are one slot's there; the plain JIT has a slot for each.
        let far = CHECKED_MASK + 1;
        let mut code = vec![record(Op::Umaal); far + 1];
        code[0] = record(Op::Bx);
        code[far] = record(Op::Bx);
        let there = BASE + 4 * far as u32;
        let stats = |mutation: Option<Mutation>| {
            let mut program = Program::new(&code, &[]);
            let mut cx = program.state();
            let jit = Jit::mutated_by(TestHost::new(), mutation);
            run(&jit, &mut cx, there, 2);
            jit.stats()
        };
        let mut program = Program::new(&code, &[]);
        let mut cx = program.state();
        let plain = Jit::new(TestHost::new());
        run(&plain, &mut cx, there, 2);
        let (plain, unmutated) = (plain.stats(), stats(None));
        assert_eq!(unmutated.entries, plain.entries);
        assert_eq!((plain.entries, stats(Some(Mutation::Entries)).entries), (2, 0));
        // Without the tag compared, the far record is answered with BASE's block and is never
        // compiled.
        assert_eq!((plain.blocks, stats(Some(Mutation::CacheTag)).blocks), (2, 1));
        // And the two JITs say how many slots they use.
        assert_eq!((plain.cache_slots, unmutated.cache_slots), (CACHE_SLOTS as u64, far as u64));
    }
}

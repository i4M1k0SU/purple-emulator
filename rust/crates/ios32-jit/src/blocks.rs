//! What has been compiled, and where: the blocks, and the two ways one is found by its record.
//!
//! A block is compiled the first time control reaches the record it begins at and is never
//! freed, moved or compiled again; a record the emitter would not take is remembered as one to
//! interpret from, with how far, so that the question is asked once. What a block is of is the
//! record and not its address: two images, and code lowered a second time in the other
//! instruction set, have records of their own at one pc, and a record stays where it is for as
//! long as its image does. On the way from one block to the next the lookup is a load and a
//! compare: a direct-mapped cache with the whole key as its tag, and behind it a map of
//! everything ever compiled. The study measured a hash lookup at 3.82 ns per block transition
//! against 3.03 for a one-entry pc cache, which is what the cache in front is for.
//!
//! The cache has a slot for every record of an image of up to eight million records -- the
//! most the table of arrivals has, and more than the largest image here has -- since an image's
//! records lie one after the other and a slot is a record's by where it lies: two records of
//! one image never share a slot, and a miss is a record's first time, an image's record whose
//! slot one of another image's has, or a race. Its pages are the system's until a slot on one
//! is given something, so the slots cost what the records that ran cost, at half their bytes.
//! It was 16,384 slots, which a phone's session that compiled 16,817 blocks shared out; a miss
//! is the JIT's lock and its map, some 350 host instructions.
//!
//! One JIT is a session's, and every thread of the session runs in it at once. So what is here
//! is in two parts. [`Blocks`] is what a thread reads on the way from block to block, with no
//! lock: what was made of each record, each written once and whole and kept where it is
//! ([`crate::shelf`]), and a cache of atomic slots in front that each name one of them -- the
//! entry to call is in what the slot names, beside the tag, with what the loop needs to go on
//! from the block. A slot given to another record since is a miss; nothing a slot ever named is
//! freed while the JIT lives. [`Ledger`] is what only compiling, a fault's landing and the
//! counting touch, under the JIT's lock: the map behind the cache, the blocks by where their
//! words are, the counts of what was compiled.
//!
//! A block that was installed is kept in the ledger by where its words are, with the lines of
//! its guest accesses: a fault at one of those words is asked about there ([`Ledger::faulted`]),
//! by the host's address of the word, and answered with what the record it is part of began
//! with.
//!
//! The ledger has the links too: the list of the words written over with a branch to another
//! block ([`crate::ways`]), by which they are undone; where each block that goes round has
//! its turn's branch, for the same undoing; and where the interpreters that have run a
//! slice here have a stub or a stand-in, and what an image's map has given up, which no
//! link is made to and no block goes round at.

use core::sync::atomic::{AtomicU64, Ordering};
use std::collections::HashMap;

use ios32_interpreter::{Place, TALLY_WALKED, Tally};
use ios32_ir::opcodes::COUNT;

use crate::a64::A64;
use crate::arrivals::{Door, Tables};
use crate::cache::Homes;
use crate::emit::{AccessLine, Emitted, Refused, Round, Shape};
use crate::run::{Begun, Entry};
use crate::shelf::Shelf;
use crate::tally::{Sums, Why};
use crate::ways::{Held, Links, Tail, Way};

/// What a block is of: the record it begins at, by where that record lies.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct Key(usize);

impl Key {
    pub fn of(place: Place) -> Key {
        Key(place.at.addr())
    }

    /// Which slot of the cache is the key's, of a JIT that uses the slots `mask` says
    /// (`Jit::MASK`: all of them, [`CACHE_MASK`], but for the instantiation `--mutate` runs). A
    /// record is sixteen bytes, so the bits below those say nothing of which record it is.
    #[inline(always)]
    const fn slot(self, mask: usize) -> usize {
        (self.0 >> 4) & mask
    }
}

/// What was made of a record the loop came to.
#[derive(Clone, Copy, Debug)]
pub enum Made {
    /// A block: where to enter it, how many records it runs -- every one of them, each time it
    /// is entered and each turn it takes inside itself -- and how the loop goes on from it.
    Block { entry: Entry, records: u32, shape: Shape },
    /// Nothing, because the emitter declined the record or the host had no room: the
    /// interpreter's from here, for this many records before the next is asked about, and why
    /// they are its.
    Interpreted { stretch: u32, why: Why },
}

/// What was made of one record, as every thread reads it: a compiled block, or a record the
/// emitter declined at. Written once, before any thread can find it; only the counts of a
/// block's tail move after that. It stays where it is while the JIT lives, so the loop keeps
/// what it found of one -- why a stretch is the interpreter's -- by where it is.
///
/// Its first words are its door, laid out as written: what an arrival at the record's
/// address is answered with, by whoever reads the table of arrivals ([`crate::arrivals`]).
#[repr(C)]
pub(crate) struct Info {
    /// Of a block: the address and the set an arrival comes to it by, the image it is of,
    /// and the host's address of the word a link enters it at.
    pub(crate) door: Door,
    key: Key,
    pub(crate) made: Made,
    /// Of a block: the words every entry runs, from where its two entries come together to
    /// its way back to the loop; those only an entry by the loop runs -- its entry, and the
    /// way back that that run of blocks ends in -- and of them the loads and the stores of
    /// the guest's registers; and the way in by a link.
    words: u32,
    from_the_loop: u32,
    loads: u32,
    stores: u32,
    by_a_link: u32,
    /// Of a block that goes round inside itself: how many of its words a turn is.
    turn_words: u32,
    /// Of a block: what it keeps outside its words.
    tail: Option<Held>,
}

/// A block as the host installed it: where its words begin, the entry the loop calls, and
/// what it keeps outside its words.
pub(crate) struct Placed {
    pub(crate) start: usize,
    pub(crate) entry: Entry,
    pub(crate) tail: Held,
}

/// How many words a block is, and what the emitter made beside them for a fault in it.
#[derive(Clone, Copy)]
pub struct Recovery<'a> {
    pub words: usize,
    /// The block's guest accesses, in the order of its words.
    pub accesses: &'a [AccessLine],
    /// Where each guest register lives: its home, which is every block's.
    pub homes: Homes,
}

/// A block where its words are: what a fault inside it is looked up by.
#[derive(Clone, Copy)]
struct Installed {
    /// The host's address of its first word, and how many bytes of words there are.
    start: usize,
    bytes: usize,
    /// The record it begins at.
    begun: Begun,
    homes: Homes,
    /// Its lines, in [`Ledger::lines`]: where they begin and how many.
    first_line: usize,
    lines: usize,
    /// What a turn of it is, if it goes round inside itself.
    turn: Option<Turn>,
    /// Where it goes round, among its words.
    round: Option<Round>,
    /// Whether its turn is undone for good: an arrival at its first record is the host's to
    /// answer for some interpreter, or may be, and each turn leaves for the loop to ask.
    unturned: bool,
}

/// One turn of a block that goes round inside itself: the instructions it runs, and of them the
/// compares answered with their branch.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Turn {
    pub records: u32,
    pub pairs: u32,
}

/// A fault at a guest access of a block: the block's first record, the access's line, where
/// the block keeps the guest's registers, and what a turn of it is if it goes round.
#[derive(Clone, Copy)]
pub struct Faulted {
    pub place: Place,
    pub line: AccessLine,
    pub homes: Homes,
    pub turn: Option<Turn>,
}

/// log2 of how many slots the cache has: a slot to a record of an image of up to 8,388,608
/// records (the table of arrivals' most, `arrivals::MOST`), on pages nobody writes until a slot
/// on one is given something (`shelf::Front`). The lookup is what it was with 16,384: the mask
/// is a constant.
const CACHE_BITS: u32 = 23;
pub(crate) const CACHE_SLOTS: usize = 1 << CACHE_BITS;
pub(crate) const CACHE_MASK: usize = CACHE_SLOTS.wrapping_sub(1);
/// The slots the instantiation `--mutate` runs uses: the 16,384 the cache had, among which the
/// staged image's records share slots, so that what is to show where two records share one --
/// a cache answered without its record compared -- shows in the record's runs of that image.
/// Its answers are the same: what a miss costs is nothing the record holds.
pub(crate) const CHECKED_MASK: usize = (1 << 14) - 1;

/// What the JIT counts. The first five are of what was compiled, the next two of what ran, and
/// the `ran_*` four are the first four weighted by how often each block was entered -- the only
/// form in which they say where the time went. A block that faulted was entered and is weighted
/// whole, though the records after the fault did not run: `recovered` says how often. A turn a
/// block took inside itself is an entry in `entries` and its records are in `ran_records`; of
/// the block's words it is weighted by the turn's, and by no load and no write-back.
///
/// What ran is counted so only by a JIT that was asked to count it ([`crate::Jit::new`]): the
/// one a harness measures with. A session's counts what it compiled and nothing on the way from
/// block to block, where a count is a write to memory every thread of the session shares.
///
/// What every JIT says of what ran is from `in_blocks` on: the sum of what its interpreters
/// counted, each in its own state, and handed in ([`Ran`]). What an interpreter has not handed
/// in yet is not in it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stats {
    pub blocks: u64,
    /// Of the blocks, those that go round inside themselves.
    pub rounds: u64,
    pub records: u64,
    pub words: u64,
    pub loads: u64,
    pub stores: u64,
    /// Nanoseconds spent emitting and installing.
    pub emit_ns: u64,
    pub entries: u64,
    /// Guest instructions the interpreter ran between blocks: what the emitter declined, and the
    /// end of a slice too short for the block it ended in.
    pub interpreted: u64,
    pub ran_words: u64,
    pub ran_loads: u64,
    pub ran_stores: u64,
    pub ran_records: u64,
    /// Faults inside a block that were put back to the record they were in.
    pub recovered: u64,
    /// Guest instructions of this JIT's slices that ran inside blocks, and those of them the
    /// interpreter walked between blocks: see [`Ran`]. Counted by every JIT, a session's too.
    pub in_blocks: u64,
    pub walked: u64,
    /// The slices that ended.
    pub slices: u64,
    /// Blocks entered -- one that faulted is among them -- and of them those fallen into from
    /// the record before, where the line went on, and those that were a turn a block took
    /// inside itself, its last record having branched to its first; the others were arrived
    /// at. A turn inside is a block entered: it is one where the block leaves and the loop
    /// arrives, and the counts of two JITs, one of which goes round, are the same.
    pub entered: u64,
    pub fallen_into: u64,
    pub turns: u64,
    /// How often a block left for its own first record because less of the slice was left
    /// than a turn of it runs: a slice that ended inside a loop of one block.
    pub turns_cut: u64,
    /// Of the blocks entered, those entered by a link: from another block's way out, with no
    /// arrival of the loop's between. They are among neither the fallen into nor the turns.
    pub linked: u64,
    /// Links made since the JIT was, and of them those undone since: for the null page's
    /// switch, a memory watch armed, or an interpreter whose arrivals are answered another
    /// way than those seen before it.
    pub links: u64,
    pub unlinked: u64,
    /// Walks of the interpreter's between blocks, and of them those begun where the pc arrived;
    /// the others were fallen into.
    pub walks: u64,
    pub walks_arrived: u64,
    /// `walked` by why, at [`crate::Cause`]'s number.
    pub walked_by: [u64; TALLY_WALKED],
    /// Arrivals the host was asked about; imports it answered without leaving the loop; and
    /// arrivals that were the stop at an import.
    pub host_arrivals: u64,
    pub imports_answered: u64,
    pub import_stops: u64,
    /// Of the blocks arrived at, those whose arrival the table of arrivals answered: the loop read
    /// a door there and made no arrival.
    pub tabled: u64,
    /// How often a door was shown in that table since the JIT was, and how many slots the
    /// table has: nought before a block is made, and of a JIT that links nothing.
    pub doors: u64,
    pub door_slots: u64,
    /// Of the blocks entered, those entered from another block's way out by a register's value,
    /// which found the block in the table of arrivals: they are not among the linked here.
    pub probed: u64,
    /// How often a way out by a register's value asked the table of arrivals and came back to the
    /// loop: nothing was shown there for that interpreter, or the block shown was not to be
    /// entered.
    pub probes_missed: u64,
    /// How often the loop's lookup of the cache in front of the blocks missed -- the record's slot
    /// showed another record or nothing -- and asked behind it, under the JIT's lock; of those, how
    /// often something made of the record was found there, its slot having been given to another
    /// record since or another thread having made it a moment before; and how many slots the
    /// cache has.
    pub missed: u64,
    pub found_behind: u64,
    pub cache_slots: u64,
}

/// What a JIT holds of the process's memory beside its code, by part, in bytes: what the system
/// or the allocator charges for each, worked out from the structures where it is asked
/// ([`crate::Jit::holding`]) and counted nowhere on the way from block to block.
///
/// The two tables of slots are pages the system hands over as noughts, which cost nothing until
/// a slot on one is written: what each costs is its pages written, sixteen kilobytes each, which
/// the JIT notes as it gives a slot something, under its lock. The cache's are asked of the
/// system and are no part of the allocator's count; the tables of arrivals are asked of the
/// allocator, which counts them whole as in use, written or not (`arrivals_asked`). What was
/// made of each record and each block's tail are a box each, of one size, which the allocator
/// rounds up: their count times what `malloc_size` says of one. The ledger's vectors are their
/// capacity times their element, and its map its buckets, each an element and a control byte.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Holding {
    /// The cache in front of the blocks: the bytes of its slots' pages ever given something, and
    /// of the addresses its slots span.
    pub cache_written: u64,
    pub cache_span: u64,
    /// The tables of arrivals, the live one and those it outgrew: the bytes of their pages ever
    /// written, and those asked of the allocator for them.
    pub arrivals_written: u64,
    pub arrivals_asked: u64,
    /// What was made of each record the loop came to, a box each: how many, and the bytes the
    /// allocator gave one.
    pub made: u64,
    pub made_each: u64,
    /// What each block keeps outside its words, its ways out and its counts, a box each: how
    /// many, and the bytes of one.
    pub tails: u64,
    pub tail_each: u64,
    /// The ledger's map from a record to what was made of it, by its buckets.
    pub by_key: u64,
    /// The blocks by where their words are, and the lines of their guest accesses, by capacity.
    pub installed: u64,
    pub lines: u64,
    /// The links made, by capacity.
    pub links: u64,
    /// The rest it keeps a list of: the shelf's list of its entries and of the slots shown, the
    /// table of arrivals' of its doors, the records of the pages written, where the host answers
    /// arrivals, and the blocks declined by opcode.
    pub lists: u64,
}

impl Holding {
    /// The boxes of what was made and of the tails.
    pub fn made_bytes(&self) -> u64 {
        self.made.saturating_mul(self.made_each)
    }

    pub fn tail_bytes(&self) -> u64 {
        self.tails.saturating_mul(self.tail_each)
    }

    /// The whole, as the system charges it: the pages written of the two tables of slots, and
    /// everything else.
    pub fn charged(&self) -> u64 {
        [
            self.cache_written,
            self.arrivals_written,
            self.made_bytes(),
            self.tail_bytes(),
            self.by_key,
            self.installed,
            self.lines,
            self.links,
            self.lists,
        ]
        .into_iter()
        .fold(0u64, u64::saturating_add)
    }
}

/// The bytes of a map of `capacity` entries of `entry` bytes, as the standard library's map lays
/// them out: a power of two of buckets of which seven in eight are filled at most (all but one of
/// fewer than eight), an entry and a control byte each, and a group of control bytes more.
fn map_bytes(capacity: usize, entry: usize) -> u64 {
    if capacity == 0 {
        return 0;
    }
    let buckets = match capacity < 8 {
        true => capacity.saturating_add(1).next_power_of_two(),
        false => (capacity.saturating_mul(8) / 7).next_power_of_two(),
    };
    (buckets.saturating_mul(entry.saturating_add(1)).saturating_add(8)) as u64
}

/// The bytes of a vector, by its capacity.
fn vec_bytes<T>(list: &Vec<T>) -> u64 {
    (list.capacity() as u64).saturating_mul(size_of::<T>() as u64)
}

/// What a JIT's slices ran, as it says it when it ends: read off the sum of what its
/// interpreters counted (`ios32_interpreter::Tally`).
///
/// `walked` is what the interpreter's loop ran from a record the JIT had no block to enter at,
/// each instruction under one cause: the records the emitter declines, by what would have to be
/// built to take them; the end of a slice too short for the block it ended in; a record nobody
/// had verified; the rest of a slice with a memory watch armed; the record a fault inside a
/// block was put back to; a block the code buffer had no room for. `in_blocks` is every record
/// of every block entered, less those of a block that faulted from the fault on: the rest of
/// what the slices ran. The two are the whole: an arrival -- an import's stub taken, an import
/// answered in the loop, a stand-in -- runs no instruction, by either engine; it is charged to
/// the slice and counted in neither.
///
/// The blocks entered are counted by how the loop came to each. An arrival that answered a
/// record is counted where it answers, and a record the line went on to where the block or the
/// walk before it ended; a walk is counted, and whether its record was arrived at; so the
/// blocks the loop entered are the arrivals and the falls less the walks, with no count on the
/// way into a block that is the block's own. See `Jit::run`. A turn a block takes inside
/// itself is a block entered too, which the block counts on its way out, once for all its
/// turns (`emit`); and so is a block entered by a link, which that block counts on its way in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Ran {
    pub in_blocks: u64,
    pub walked: u64,
    pub entered: u64,
    pub fallen_into: u64,
    pub turns: u64,
    /// Entered from another block's way out with no arrival between: by a link, and by
    /// what a way out by a register's value found in the table of arrivals. The block
    /// entered counts both the same way; the way out that found it counts the second.
    pub linked: u64,
    pub probed: u64,
}

impl Ran {
    /// What a tally comes to.
    pub fn of(tally: &Tally) -> Ran {
        let walked = tally.walked.iter().fold(0u64, |sum, &n| sum.wrapping_add(n));
        let walks_fallen = tally.walks.wrapping_sub(tally.walks_arrived);
        let by_the_loop = tally.arrived.wrapping_add(tally.fell).wrapping_sub(tally.walks);
        Ran {
            in_blocks: tally.steps.saturating_sub(walked),
            walked,
            entered: by_the_loop.wrapping_add(tally.turns).wrapping_add(tally.linked),
            fallen_into: tally.fell.wrapping_sub(walks_fallen),
            turns: tally.turns,
            linked: tally.linked.wrapping_sub(tally.probed),
            probed: tally.probed,
        }
    }
}

/// What the threads of a session share of the JIT without a lock: everything made, and the
/// cache in front of it.
pub struct Blocks {
    /// What was made of each record, and the slots that name them.
    made: Shelf<Info, CACHE_SLOTS>,
    /// Guest instructions the interpreter ran between blocks, where the JIT counts what runs,
    /// and faults put back: see [`Stats`].
    pub(crate) interpreted: AtomicU64,
    pub(crate) recovered: AtomicU64,
    /// What the interpreters have handed in of what their slices ran, whether or not the JIT
    /// counts what runs.
    sums: Sums,
}

/// What only compiling, a fault's landing and the counting touch, under the JIT's lock.
pub struct Ledger {
    /// record -> what was made of it, by its number on the shelf: for the misses of the cache.
    by_key: HashMap<Key, usize>,
    /// The blocks that were installed, in the order of their addresses.
    installed: Vec<Installed>,
    /// Their guest accesses, a block's together and in the order of its words.
    lines: Vec<AccessLine>,
    pub(crate) compiled: Stats,
    /// How many blocks each opcode ended by being declined, by the opcode's number.
    declined: Box<[u64]>,
    /// And by the reason.
    reasons: [u64; Refused::ALL.len()],
    /// The links that are made: the list by which they are undone.
    links: Links,
    /// Blocks whose words begin below this were made before what was compiled was last
    /// forgotten: they are not entered again, and their turns stay undone.
    live_from: usize,
    /// Whether the turns of the blocks that are entered are undone.
    pub(crate) turns_undone: bool,
    /// Where an arrival is the host's to answer, by every interpreter that has run a slice
    /// here: the ranges their import stubs are in, and the addresses they have stand-ins at,
    /// in their order.
    stubs: Vec<(u32, u32)>,
    standins: Vec<u32>,
    /// And the addresses an image's map has given up since its records there were verified,
    /// each a first address and a span: the code there was lowered again where a guest
    /// arrived in the other instruction set, and an arrival there is the host's from then on.
    gone: Vec<(u32, u32)>,
    /// Whether anything stands for an arrival at all -- a link, a turn inside a block, a
    /// door in the table of arrivals: not once more kinds of interpreter have come than
    /// the JIT keeps apart.
    pub(crate) no_links: bool,
    /// The tables of arrivals: see [`crate::arrivals`].
    pub(crate) tables: Tables,
}

impl Default for Blocks {
    fn default() -> Self {
        Blocks::new()
    }
}

impl Blocks {
    pub fn new() -> Blocks {
        Blocks {
            made: Shelf::new(),
            interpreted: AtomicU64::new(0),
            recovered: AtomicU64::new(0),
            sums: Sums::default(),
        }
    }

    /// Adds what an interpreter has counted of this JIT's slices to what the JIT says of
    /// itself, and clears it: when the interpreter ends, and now and then while it lives.
    #[cold]
    #[inline(never)]
    pub(crate) fn take(&self, tally: &mut Tally) {
        self.sums.take(tally);
    }

    /// What the cache has for `key`: what was made of the record, or `None` on a miss. With
    /// `any_tag` a slot that is another record's answers too, which is the mistake of not
    /// comparing.
    ///
    /// What comes back is where it is kept and nothing read of it: the loop reads what was made
    /// once, there -- whether a block fits what is left of the slice among it -- and a miss
    /// that is found again after compiling is the same one pointer, not a second answer for
    /// the loop to tell from the first.
    ///
    /// No lock is taken: the slot is one atomic word, and what it names is whole and stays.
    #[inline(always)]
    pub(crate) fn find(&self, key: Key, any_tag: bool, mask: usize) -> Option<&Info> {
        // The mask keeps the index inside the array, which is as long as the widest mask, and a
        // constant where this is called.
        let info = self.made.shown(key.slot(mask))?;
        if info.key != key && !any_tag {
            return None;
        }
        Some(info)
    }

    /// Whether anything was made of `key`, the cache having missed: if not, the caller
    /// compiles. Found, the slot is `key`'s from here on -- until another record that
    /// shares it is asked for by another thread, which may be before the caller looks: a
    /// caller that finds the slot another's asks again.
    pub(crate) fn known(&self, ledger: &Ledger, key: Key, mask: usize) -> bool {
        let Some(&number) = ledger.by_key.get(&key) else { return false };
        self.made.show(key.slot(mask), number);
        true
    }

    /// Records what the emitter made of the record at `place`: a block the host installed at
    /// `entry`, with what a fault in it is put back by, or -- with no entry -- a record to
    /// interpret from for `stretch` records, because it was declined or the host had no room
    /// for the words, which `why` says.
    ///
    /// `image` is where the records of the image the record is of begin, and `doors` whether
    /// a block is given a door an arrival at its address may be answered by.
    ///
    /// The slot is the record's when this returns, and not before everything a thread that
    /// finds it there reads is written: the block's words where they run, which the host did
    /// before it answered `entry`; its lines; and what was made.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn add(
        &self,
        ledger: &mut Ledger,
        place: Place,
        emitted: Emitted,
        recovery: Recovery<'_>,
        placed: Option<Placed>,
        (stretch, why): (u32, Why),
        (image, doors): (*const ios32_ir::Record, bool),
        mask: usize,
    ) {
        let key = Key::of(place);
        let words = recovery.words;
        if let Some(Placed { start, .. }) = &placed {
            let start = *start;
            let block = Installed {
                start,
                bytes: words.saturating_mul(4),
                begun: Begun(place),
                homes: recovery.homes,
                first_line: ledger.lines.len(),
                lines: recovery.accesses.len(),
                turn: emitted.round.map(|_| Turn { records: emitted.records, pairs: emitted.shape.pairs }),
                round: emitted.round,
                unturned: false,
            };
            if emitted.round.is_some() {
                ledger.compiled.rounds = ledger.compiled.rounds.saturating_add(1);
            }
            ledger.lines.extend_from_slice(recovery.accesses);
            // The host hands out addresses in their order, so this is the end of the list.
            let at = ledger.installed.partition_point(|other| other.start <= start);
            ledger.installed.insert(at, block);
        }
        let words = u32::try_from(words).unwrap_or(u32::MAX);
        let nothing = Info {
            door: Door::none(),
            key,
            made: Made::Interpreted { stretch, why },
            words: 0,
            from_the_loop: 0,
            loads: 0,
            stores: 0,
            by_a_link: 0,
            turn_words: 0,
            tail: None,
        };
        let info = match placed {
            Some(Placed { start, entry, tail }) => {
                let st = &mut ledger.compiled;
                st.blocks = st.blocks.saturating_add(1);
                st.records = st.records.saturating_add(u64::from(emitted.records));
                st.words = st.words.saturating_add(u64::from(words));
                st.loads = st.loads.saturating_add(u64::from(emitted.loads));
                st.stores = st.stores.saturating_add(u64::from(emitted.stores));
                let linked = start.wrapping_add(usize::from(emitted.layout.linked).wrapping_mul(4));
                let thumb = emitted.shape.set == ios32_interpreter::Set::Thumb;
                let door = Door::of(place.at, place.index, place.pc, thumb, image, linked);
                if !doors {
                    door.never();
                }
                let layout = emitted.layout;
                let apart = |from: u16, to: u16| u32::from(to.saturating_sub(from));
                Info {
                    door,
                    made: Made::Block { entry, records: emitted.records, shape: emitted.shape },
                    words: apart(layout.joined, layout.back),
                    from_the_loop: apart(layout.entry, layout.linked)
                        .saturating_add(apart(layout.back, layout.back_end)),
                    loads: emitted.loads,
                    stores: emitted.stores,
                    by_a_link: apart(layout.linked, layout.joined),
                    turn_words: emitted.round.map_or(0, |round| {
                        u32::from(round.back).saturating_sub(u32::from(round.top)).saturating_add(1)
                    }),
                    tail: Some(tail),
                    ..nothing
                }
            }
            None => nothing,
        };
        if let Some((op, why)) = emitted.declined {
            if let Some(count) = ledger.declined.get_mut(usize::from(op)) {
                *count = count.saturating_add(1);
            }
            if let Some(count) = ledger.reasons.get_mut(why as usize) {
                *count = count.saturating_add(1);
            }
        }
        let number = self.made.keep(info);
        ledger.by_key.insert(key, number);
        self.made.show(key.slot(mask), number);
    }

    /// Forgets which record each thing made is of, so that every record is asked about again:
    /// the blocks made so far are not to be entered any more. They stay where they are, with
    /// their lines -- a thread may be in one, and a fault in it is still put back -- and they
    /// stay in the counts of what was compiled. No link is made from one or to one again:
    /// each is marked, and every way out of each is never to be linked. (The links there are
    /// the caller undoes: [`Ledger::undo_links`].)
    ///
    /// The cache in front shows nothing from here on -- but where `cache_kept`, which is the
    /// mistake of leaving it as it is: a lookup finds a block made the other way.
    pub(crate) fn forget(&self, ledger: &mut Ledger, cache_kept: bool) {
        ledger.by_key.clear();
        if !cache_kept {
            self.made.show_nothing();
        }
        self.made.each(|info| {
            if let Some(tail) = info.tail() {
                tail.forgotten();
            }
        });
        ledger.live_from = ledger.installed.last().map_or(0, |block| block.start.wrapping_add(block.bytes));
    }

    /// The counts, with what ran summed over the blocks, of a JIT that uses the slots of the
    /// cache `mask` says.
    pub fn stats(&self, ledger: &Ledger, mask: usize) -> Stats {
        let mut st = ledger.compiled;
        st.interpreted = self.interpreted.load(Ordering::Relaxed);
        st.recovered = self.recovered.load(Ordering::Relaxed);
        let tally = self.sums.sum();
        let Ran { in_blocks, walked, entered, fallen_into, turns, linked, probed } = Ran::of(&tally);
        (st.in_blocks, st.walked, st.entered, st.fallen_into) = (in_blocks, walked, entered, fallen_into);
        (st.turns, st.turns_cut, st.linked) = (turns, tally.turns_cut, linked);
        (st.probed, st.probes_missed) = (probed, tally.probes_missed);
        (st.slices, st.walks, st.walks_arrived, st.walked_by) =
            (tally.slices, tally.walks, tally.walks_arrived, tally.walked);
        (st.host_arrivals, st.imports_answered, st.import_stops) =
            (tally.host_arrivals, tally.imports_answered, tally.import_stops);
        (st.tabled, st.missed, st.found_behind) = (tally.tabled, tally.missed, tally.found_behind);
        st.cache_slots = mask.wrapping_add(1) as u64;
        st.doors = ledger.tables.doors;
        st.door_slots = ledger.tables.slots() as u64;
        self.made.each(|info| {
            let (Made::Block { records, .. }, Some(tail)) = (info.made, info.tail()) else { return };
            let (n, turns) = tail.counted();
            // A turn inside is a run of the block's records as an entry is, and is counted
            // with them; what it ran of the block's words is the turn's, and it loaded and
            // stored nothing. An entry by the loop runs the loop's entry, and the run of blocks
            // it begins ends in a way back to the loop, which is counted with it; an entry by a
            // link runs neither, and loads and stores nothing.
            let runs = n.saturating_add(turns);
            let (by_the_loop, by_a_link) = (tail.by_the_loop(), n.saturating_sub(tail.by_the_loop()));
            st.entries = st.entries.saturating_add(runs);
            st.ran_records = st.ran_records.saturating_add(runs.saturating_mul(u64::from(records)));
            st.ran_words = st.ran_words.saturating_add(n.saturating_mul(u64::from(info.words)));
            st.ran_words = st.ran_words.saturating_add(by_the_loop.saturating_mul(u64::from(info.from_the_loop)));
            st.ran_words = st.ran_words.saturating_add(by_a_link.saturating_mul(u64::from(info.by_a_link)));
            st.ran_words = st.ran_words.saturating_add(turns.saturating_mul(u64::from(info.turn_words)));
            st.ran_loads = st.ran_loads.saturating_add(by_the_loop.saturating_mul(u64::from(info.loads)));
            st.ran_stores = st.ran_stores.saturating_add(by_the_loop.saturating_mul(u64::from(info.stores)));
        });
        st
    }

    /// What the JIT holds of the process's memory beside its code: see [`Holding`]. Under the
    /// JIT's lock, which the caller holds for `ledger`.
    pub fn holding(&self, ledger: &Ledger) -> Holding {
        let shelved = self.made.holding();
        let (mut tails, mut tail_each) = (0u64, 0u64);
        self.made.each(|info| {
            if let Some(tail) = &info.tail {
                tails = tails.saturating_add(1);
                tail_each = tail.bytes();
            }
        });
        let (arrivals_written, arrivals_asked, arrival_lists) = ledger.tables.holding();
        let lists = [
            shelved.lists,
            arrival_lists,
            vec_bytes(&ledger.stubs),
            vec_bytes(&ledger.standins),
            vec_bytes(&ledger.gone),
            (ledger.declined.len() as u64).saturating_mul(size_of::<u64>() as u64),
        ]
        .into_iter()
        .fold(0u64, u64::saturating_add);
        Holding {
            cache_written: shelved.written,
            cache_span: shelved.span,
            arrivals_written,
            arrivals_asked,
            made: shelved.entries,
            made_each: shelved.each,
            tails,
            tail_each,
            by_key: map_bytes(ledger.by_key.capacity(), size_of::<(Key, usize)>()),
            installed: vec_bytes(&ledger.installed),
            lines: vec_bytes(&ledger.lines),
            links: ledger.links.bytes(),
            lists,
        }
    }

    /// Forgets what ran, and keeps what was compiled.
    pub fn reset_run_stats(&self) {
        self.interpreted.store(0, Ordering::Relaxed);
        self.recovered.store(0, Ordering::Relaxed);
        self.sums.clear();
        self.made.each(|info| {
            if let Some(tail) = info.tail() {
                tail.count_from_nought();
            }
        });
    }
}

impl Info {
    /// What the block keeps outside its words, if this is of a block.
    #[inline(always)]
    pub(crate) fn tail(&self) -> Option<&Tail> {
        self.tail.as_deref()
    }

    /// Counts an entry of the block: where the JIT counts what runs, on the way in from the
    /// loop. An entry by a link the block counts itself.
    #[inline(always)]
    pub(crate) fn entered(&self) {
        if let Some(tail) = self.tail() {
            tail.entered();
        }
    }

    /// Takes the count back: the block answered that it was not entered.
    #[cold]
    pub(crate) fn not_entered(&self) {
        if let Some(tail) = self.tail() {
            tail.not_entered();
        }
    }

    /// Counts the turns the block took inside itself after the one it was entered for, where
    /// the JIT counts what runs and the block did not come to count them itself -- a fault
    /// in a later turn: each ran every record of it, as an entry does.
    #[cold]
    #[inline(never)]
    pub(crate) fn turned(&self, turns: u64) {
        if let Some(tail) = self.tail() {
            tail.turned(turns);
        }
    }
}

impl Default for Ledger {
    fn default() -> Self {
        Ledger::new()
    }
}

impl Ledger {
    pub fn new() -> Ledger {
        Ledger {
            by_key: HashMap::new(),
            installed: Vec::new(),
            lines: Vec::new(),
            compiled: Stats::default(),
            declined: vec![0; COUNT].into_boxed_slice(),
            reasons: [0; Refused::ALL.len()],
            links: Links::new(),
            live_from: 0,
            turns_undone: false,
            stubs: Vec::new(),
            standins: Vec::new(),
            gone: Vec::new(),
            no_links: false,
            tables: Tables::new(),
        }
    }

    /// Notes a link that was made: the word written over, and the way out it is of.
    pub(crate) fn linked(&mut self, branch: usize, way: &Way) {
        self.links.made(branch, way);
        self.compiled.links = self.compiled.links.saturating_add(1);
    }

    /// Undoes every link there is: each word is written back as it was made, a branch to
    /// the word after it, by `patch` -- the host's, which answers whether it wrote -- and
    /// each way out may be linked again, unless it is one of a block forgotten.
    pub(crate) fn undo_links(&mut self, mut patch: impl FnMut(usize, u32) -> bool) {
        let as_made = A64::B { words: 1 }.encode();
        // What the host would not write stays as it is; it wrote the link itself.
        let undone = self.links.undo(|branch| {
            patch(branch, as_made);
        });
        self.compiled.unlinked = self.compiled.unlinked.saturating_add(undone);
    }

    /// Has every block that goes round and is still entered go round (`round`), or leave at
    /// the end of each turn: the one word of each written by `patch`. Not a block whose
    /// turn is undone for good ([`Ledger::unturn`]), which leaves at the end of each turn
    /// whatever is asked here.
    pub(crate) fn turn_each(&mut self, round: bool, mut patch: impl FnMut(usize, u32) -> bool) {
        for block in self.installed.iter().filter(|block| block.start >= self.live_from && !block.unturned) {
            let Some(Round { top, back, undone }) = block.round else { continue };
            let to = if round { top } else { undone };
            let words = i32::from(to).wrapping_sub(i32::from(back));
            patch(block.start.wrapping_add(usize::from(back).wrapping_mul(4)), A64::B { words }.encode());
        }
        self.turns_undone = !round;
    }

    /// Undoes for good the turn of every block that goes round whose own first record is
    /// somewhere an arrival is the host's to answer ([`Ledger::host_answers`]) -- or of
    /// every block that goes round, where no arrival is stood for any more: each leaves
    /// for its first record at the end of every turn, where the loop arrives and asks. The
    /// one word of each is written by `patch`. Answers how many there were.
    pub(crate) fn unturn(&mut self, mut patch: impl FnMut(usize, u32) -> bool) -> u64 {
        let mut undone_now = 0u64;
        for at in 0..self.installed.len() {
            let Some(&Installed { start, begun, round: Some(Round { back, undone, .. }), unturned: false, .. }) =
                self.installed.get(at)
            else {
                continue;
            };
            if !self.no_links && !self.host_answers(begun.0.pc) {
                continue;
            }
            // A block forgotten is not entered again: its word is left as it is.
            if start >= self.live_from {
                let words = i32::from(undone).wrapping_sub(i32::from(back));
                patch(start.wrapping_add(usize::from(back).wrapping_mul(4)), A64::B { words }.encode());
            }
            if let Some(block) = self.installed.get_mut(at) {
                block.unturned = true;
            }
            undone_now = undone_now.saturating_add(1);
        }
        undone_now
    }

    /// Whether there is a link to undo.
    pub(crate) fn has_links(&self) -> bool {
        !self.links.is_empty()
    }

    /// Notes where an interpreter's arrivals are the host's to answer: the range its import
    /// stubs are in, and the addresses it has stand-ins at.
    pub(crate) fn host_answers_at(&mut self, stubs: (u32, u32), standins: impl Iterator<Item = u32>) {
        if stubs.1 != 0 && !self.stubs.contains(&stubs) {
            self.stubs.push(stubs);
        }
        for addr in standins {
            if let Err(at) = self.standins.binary_search(&addr) {
                self.standins.insert(at, addr);
            }
        }
    }

    /// Notes that an image's map has given up the `span` bytes of addresses from `lo`,
    /// where it had verified records: see [`Ledger::gone`].
    pub(crate) fn given_up(&mut self, lo: u32, span: u32) {
        if span != 0 && !self.gone.contains(&(lo, span)) {
            self.gone.push((lo, span));
        }
    }

    /// Whether an arrival at `pc` is the host's to answer for any interpreter that has run a
    /// slice here: an address in a range of import stubs, one with a stand-in, or one an
    /// image's map has given up.
    pub(crate) fn host_answers(&self, pc: u32) -> bool {
        self.stubs.iter().chain(&self.gone).any(|&(lo, span)| pc.wrapping_sub(lo) < span)
            || self.standins.binary_search(&(pc & !1)).is_ok()
    }

    /// The guest access a block makes at `host_pc`, the host's address of one of its words:
    /// `None` where no block has an access there.
    pub(crate) fn faulted(&self, host_pc: usize) -> Option<Faulted> {
        let after = self.installed.partition_point(|block| block.start <= host_pc);
        let block = self.installed.get(after.checked_sub(1)?)?;
        let offset = host_pc.checked_sub(block.start).filter(|&offset| offset < block.bytes && offset % 4 == 0)?;
        let word = u16::try_from(offset / 4).ok()?;
        let lines = self.lines.get(block.first_line..block.first_line.checked_add(block.lines)?)?;
        let line = *lines.get(lines.binary_search_by_key(&word, |line| line.word).ok()?)?;
        Some(Faulted { place: block.begun.0, line, homes: block.homes, turn: block.turn })
    }

    /// How many blocks each opcode ended by being declined, at the opcode's number.
    pub fn declined(&self) -> &[u64] {
        &self.declined
    }

    /// The same by the reason, at [`Refused`]'s number.
    pub fn reasons(&self) -> &[u64] {
        &self.reasons
    }
}

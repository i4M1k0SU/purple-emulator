//! The arrivals a JIT has an answer for, by address and instruction set: a table in front of
//! the loop's arrival.
//!
//! Where the pc comes from anywhere but the record before it, the loop arrives: the
//! interpreter's own arrival (`ios32_interpreter::arrive`), which asks whether the address is
//! a stub's, a trap's or a stand-in's, reads the cached image's map, asks whether the record
//! there is verified and in the set the branch named -- and then the block made of that record
//! is looked up by where the record lies. A block that leaves by what a register held -- a
//! return, a call through a pointer -- comes to the same few addresses again and again, and
//! each time the answer is the same record and the same block. So that answer is kept here,
//! by what was asked: the address and the set ([`Door::key`]). A door is shown in the table
//! only where the arrival it stands for is the loop's own for every interpreter that has run
//! a slice in the JIT (`run`'s `loops_own`, the one question a link and a turn ask too), and
//! is followed only by an interpreter whose cached image is the one its record is of
//! ([`Door::image`]): then what it answers is exactly what the arrival would have answered,
//! and anywhere else the table is not consulted and the arrival is made.
//!
//! What reads the table is the loop, on its way to an arrival, and a block at a way out by a
//! register's value, in its own words (`emit`), which goes on into the block it finds with no
//! loop between. Neither takes a lock. What they read is a cell that names the table, the
//! table's first word, which is its mask, and one slot, each one aligned word written once
//! or written whole; and what a slot names is what was made of a record
//! ([`crate::blocks::Info`]), whole before the slot named it and kept where it is while the
//! JIT lives. So a reader sees a door that was right when it was shown, or nothing. What
//! can change is whether a door is still to be followed -- one of the process's two switches
//! was thrown, an interpreter of another kind came, an image's map gave an address up -- and
//! whoever finds that out, under the JIT's lock, takes every door out of the table or has
//! the cell name a table with nothing in it. A reader that had its door in hand by then
//! follows that one door, as a thread that had executed a link's branch before the link was
//! undone runs the one block the branch went to: it comes back to the loop at that block's
//! end.
//!
//! The table is sized from the image: a slot to four bytes of the largest image a block has
//! been made of, a power of two, indexed by the address itself. So two addresses of one image
//! share a slot only where the image is longer than the table and they are a whole table
//! apart, and neighbours never do; and the pages of a table that are ever written are those
//! of the code that ran. A slot shows the door that came to it last.
//!
//! This file's `unsafe` is the reading of a table through the cell, by the promise that a
//! table is kept, where it is, for as long as the JIT is; and the making of one out of
//! memory the allocator hands over as noughts.

#![allow(unsafe_code)]

use core::sync::atomic::{AtomicPtr, AtomicU8, AtomicUsize, Ordering};

use ios32_ir::Record;

use crate::blocks::Info;
use crate::shelf::Pages;

/// What an arrival at an address in an instruction set is answered with, as the loop and a
/// block's own words read it: the first thing in what was made of a record, three words at
/// offsets the emitter knows ([`Door::KEY`], [`Door::IMAGE`], [`Door::LINKED`]).
#[repr(C)]
pub(crate) struct Door {
    /// The address, with bit 0 set where the record is Thumb: what a register holds that a
    /// `bx` goes by. Nought of a record nothing was compiled at, which no arrival asks for.
    pub(crate) key: u64,
    /// The image the record is of, by where its records begin (`Interpreter::code`): an
    /// interpreter whose cached image is another is not answered by this door.
    pub(crate) image: *const Record,
    /// The host's address of the word a block is entered at by whoever has not asked whether
    /// what is left of the slice is enough for it: a link, and a block that found this door.
    pub(crate) linked: usize,
    /// The record itself, and its number in its image.
    pub(crate) at: *const Record,
    pub(crate) index: u32,
    /// Whether the door may be shown: not once the question has been answered no for good.
    shut: AtomicU8,
}

// SAFETY: a door is numbers, two addresses of the session's image -- which outlives its JIT
// and is read through them under `Jit::run`'s contract -- and an atomic byte.
unsafe impl Send for Door {}
// SAFETY: as above; nothing of it is written after it can be found but the byte.
unsafe impl Sync for Door {}

impl Door {
    /// Where in what a slot names the three words a block reads are.
    pub(crate) const KEY: u32 = core::mem::offset_of!(Door, key) as u32;
    pub(crate) const IMAGE: u32 = core::mem::offset_of!(Door, image) as u32;
    pub(crate) const LINKED: u32 = core::mem::offset_of!(Door, linked) as u32;

    /// No door: of a record nothing was compiled at.
    pub(crate) const fn none() -> Door {
        Door { key: 0, image: core::ptr::null(), linked: 0, at: core::ptr::null(), index: 0, shut: AtomicU8::new(1) }
    }

    /// The door of the block made of record `index` of the image whose records begin at
    /// `image`, which lies at `at` and runs at `pc` in Thumb or not, entered at `linked`.
    pub(crate) fn of(at: *const Record, index: u32, pc: u32, thumb: bool, image: *const Record, linked: usize) -> Door {
        Door { key: key(pc, thumb), image, linked, at, index, shut: AtomicU8::new(0) }
    }

    /// Whether it may still be shown.
    #[inline(always)]
    pub(crate) fn open(&self) -> bool {
        self.shut.load(Ordering::Relaxed) == 0
    }

    /// It is never to be shown: an arrival there is not the loop's own for every interpreter.
    pub(crate) fn never(&self) {
        self.shut.store(1, Ordering::Relaxed);
    }

    /// The address it is at.
    #[inline(always)]
    pub(crate) fn pc(&self) -> u32 {
        (self.key & !1) as u32
    }

    /// Whether its record is Thumb.
    #[inline(always)]
    pub(crate) fn thumb(&self) -> bool {
        self.key & 1 != 0
    }
}

const _: () = assert!(Door::KEY == 0 && Door::IMAGE == 8 && Door::LINKED == 16, "a block reads a door as three words");

/// What a door is kept by: the address, even, and the set.
#[inline(always)]
const fn key(pc: u32, thumb: bool) -> u64 {
    ((pc & !1) | thumb as u32) as u64
}

/// The fewest slots a table has, and the most: a slot is eight bytes.
const FEWEST: usize = 1 << 12;
const MOST: usize = 1 << 23;

/// What the readers go by: the cell, which names the table to read, and the table that has
/// nothing in it. At one address while the JIT lives: a block's words hold the cell's.
pub(crate) struct Arrivals {
    /// The table to read: its first word the mask a slot's number is taken by, its slots
    /// after that, each nought or where what was made of a record is kept.
    cell: AtomicPtr<AtomicUsize>,
    /// A table of one slot that is never shown anything: what the cell names until a table
    /// is made, and while the table is not to be read.
    nothing: Box<[AtomicUsize]>,
}

/// The tables themselves, which only whoever holds the JIT's lock touches: the one doors are
/// shown in, those it grew out of, and which of its slots show a door.
pub(crate) struct Tables {
    live: Option<Box<[AtomicUsize]>>,
    /// Tables a larger one took the place of: a reader may have one in hand, so they are
    /// kept until the JIT ends.
    outgrown: Vec<Box<[AtomicUsize]>>,
    /// The slots of the live table that show a door, each once.
    shown: Vec<usize>,
    /// The pages of the live table ever written, its mask's and its doors', and the bytes of
    /// those of the tables outgrown: what the system has charged for them, a table being
    /// noughts nobody has touched where it is not written.
    written: Option<Pages>,
    outgrown_written: u64,
    /// Whether the cell names the table that has nothing: a memory watch is armed.
    off: bool,
    /// How often a door was shown, and how often the table was emptied: for the tests.
    pub(crate) doors: u64,
    pub(crate) emptied: u64,
}

impl Tables {
    pub(crate) const fn new() -> Tables {
        Tables {
            live: None,
            outgrown: Vec::new(),
            shown: Vec::new(),
            written: None,
            outgrown_written: 0,
            off: false,
            doors: 0,
            emptied: 0,
        }
    }

    /// What the tables hold of the process's memory: the bytes of their pages ever written,
    /// the bytes asked of the allocator for them -- the live one and those outgrown, which
    /// the allocator counts whole, written or not --, and the lists kept of them, by their
    /// capacity.
    pub(crate) fn holding(&self) -> (u64, u64, u64) {
        let words = |table: &[AtomicUsize]| (table.len() as u64).saturating_mul(size_of::<usize>() as u64);
        let asked = self.live.iter().chain(&self.outgrown).map(|table| words(table)).fold(0u64, u64::saturating_add);
        let written = self.written.as_ref().map_or(0, Pages::bytes).saturating_add(self.outgrown_written);
        let lists = (self.shown.capacity() as u64)
            .saturating_mul(size_of::<usize>() as u64)
            .saturating_add((self.outgrown.capacity() as u64).saturating_mul(size_of::<Box<[AtomicUsize]>>() as u64))
            .saturating_add(self.written.as_ref().map_or(0, Pages::own_bytes));
        (written, asked, lists)
    }

    /// How many slots the table doors are shown in has; nought before there is one.
    pub(crate) fn slots(&self) -> usize {
        self.live.as_ref().map_or(0, |table| table.len().saturating_sub(1))
    }
}

/// A table of `slots` slots with nothing in any: its mask, and noughts. The memory is asked
/// for as noughts, which for a table of any size is pages nobody has touched: what a table
/// costs is the pages its doors are on.
fn table_of(slots: usize) -> Box<[AtomicUsize]> {
    let words: Box<[usize]> = vec![0usize; slots.saturating_add(1)].into_boxed_slice();
    // SAFETY: an `AtomicUsize` has the size, the alignment and the bits of a `usize`, so a
    // box of the one is a box of the other: the allocation is handed over as it is.
    let table: Box<[AtomicUsize]> = unsafe { Box::from_raw(Box::into_raw(words) as *mut [AtomicUsize]) };
    if let Some(mask) = table.first() {
        mask.store(slots.saturating_sub(1), Ordering::Relaxed);
    }
    table
}

impl Arrivals {
    pub(crate) fn new() -> Box<Arrivals> {
        let nothing = table_of(1);
        let cell = AtomicPtr::new(nothing.as_ptr().cast_mut());
        Box::new(Arrivals { cell, nothing })
    }

    /// The host's address of the cell: what a block's words are told, to read the table by.
    pub(crate) fn cell(&self) -> u64 {
        (&raw const self.cell).expose_provenance() as u64
    }

    /// What the table has for the address `pc`, which is even: what was made of the record
    /// an arrival there lands on, if a door for it is shown -- in which set that record is,
    /// the door says ([`Door::thumb`]), and whoever asks holds it to the set the branch
    /// named, if one did. No lock: three loads, of words that are each whole.
    #[inline(always)]
    pub(crate) fn find(&self, pc: u32) -> Option<&Info> {
        let key = u64::from(pc);
        let table = self.cell.load(Ordering::Acquire);
        // SAFETY: the cell names a table of this JIT's -- the one with nothing, the live one
        // or one it grew out of -- each kept where it is while the JIT lives, with its mask
        // in its first word from before the cell named it and that many slots and one after
        // it. A slot holds nought or the address of what was made of a record, exposed when
        // it was stored, which the shelf keeps where it is for as long; the reference
        // borrows this, which the JIT drops before its shelf.
        let info = unsafe {
            let mask = (*table).load(Ordering::Relaxed);
            let slot = table.add(1).add((key >> 1) as usize & mask);
            core::ptr::with_exposed_provenance::<Info>((*slot).load(Ordering::Acquire)).as_ref()
        }?;
        (info.door.key & !1 == key).then_some(info)
    }

    /// Has the cell name what is to be read.
    fn name(&self, tables: &Tables) {
        let table = match (&tables.live, tables.off) {
            (Some(live), false) => live.as_ptr(),
            (Some(_) | None, true) | (None, false) => self.nothing.as_ptr(),
        };
        self.cell.store(table.cast_mut(), Ordering::Release);
    }

    /// Makes the table large enough for an image whose map has `pcmap_count` entries, two
    /// bytes of code each: a slot to four bytes, a power of two. A table that is too small
    /// is left for a new one, with nothing in it yet; what the old one showed is shown again
    /// as the loop comes to it.
    pub(crate) fn fit(&self, tables: &mut Tables, pcmap_count: u32) {
        let wanted = (pcmap_count as usize / 2).clamp(FEWEST, MOST).next_power_of_two();
        if tables.slots() >= wanted {
            return;
        }
        let table = table_of(wanted);
        let mut written = Pages::of(table.as_ptr().addr(), table.len().saturating_mul(size_of::<usize>()));
        written.wrote(table.as_ptr().addr());
        if let Some(old) = tables.live.replace(table) {
            tables.outgrown.push(old);
        }
        if let Some(old) = tables.written.replace(written) {
            tables.outgrown_written = tables.outgrown_written.saturating_add(old.bytes());
        }
        tables.shown.clear();
        self.name(tables);
    }

    /// Shows `info`'s door in its slot of the live table, whatever the slot showed before.
    /// `info` is whole and on its shelf, and the store is a release: whoever loads the slot
    /// reads all of it.
    pub(crate) fn show(&self, tables: &mut Tables, info: &Info) {
        let Some(live) = &tables.live else { return };
        let slot = ((info.door.key >> 1) as usize & tables.slots().saturating_sub(1)).saturating_add(1);
        let Some(word) = live.get(slot) else { return };
        if word.swap((&raw const *info).expose_provenance(), Ordering::AcqRel) == 0 {
            tables.shown.push(slot);
            if let Some(written) = &mut tables.written {
                written.wrote(core::ptr::from_ref(word).addr());
            }
        }
        tables.doors = tables.doors.saturating_add(1);
    }

    /// Whether `info`'s door is the one its slot shows.
    #[inline(always)]
    pub(crate) fn shows(&self, info: &Info) -> bool {
        self.find(info.door.pc()).is_some_and(|found| core::ptr::eq(found, info))
    }

    /// Takes every door out of the table: each slot that shows one is nought again. For
    /// whoever has found that what the doors stood for may no longer hold.
    pub(crate) fn empty(&self, tables: &mut Tables) {
        if let Some(live) = &tables.live {
            for slot in tables.shown.drain(..) {
                if let Some(word) = live.get(slot) {
                    word.store(0, Ordering::Release);
                }
            }
            tables.emptied = tables.emptied.saturating_add(1);
        }
    }

    /// Has no reader find a door, or has them find the doors again: the cell names the table
    /// with nothing in it while a memory watch is armed.
    pub(crate) fn read(&self, tables: &mut Tables, on: bool) {
        tables.off = !on;
        self.name(tables);
    }
}

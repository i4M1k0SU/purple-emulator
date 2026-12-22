//! The ways out of a block, and what a block keeps outside its words.
//!
//! A block that leaves for an address does not answer the address: it answers where the JIT
//! keeps that way out ([`Way`]), which says the address and with it everything the loop does
//! after a block -- the set the branch names, whether the line goes on there and to which
//! record. The loop used to read those off the block it had entered. A block now goes on to
//! the next by a link, with no loop between, so the block that comes back is not the one that
//! was entered, and what the loop needs comes back with it.
//!
//! A way out is also what a link is made from: its branch is one word of the block, a `b` to
//! the word after it as made, and the host writes a `b` to another block's entry over it
//! ([`crate::run`]). Whether that has been done, is still to do or is never to be done is the
//! one thing of a way out that changes, an atomic byte the loop reads on its way to a block.
//! The links that are made are a list ([`Links`]), which is how they are undone.
//!
//! The words of a block hold the address of its ways out, and of its counts where the JIT
//! counts what runs, so those are made first and stay where they are ([`Tail`], [`Held`]):
//! for as long as the JIT lives, like the words.
//!
//! This file's `unsafe` is that promise -- a tail is a box leaked when its block is made and
//! freed where what holds it is dropped, and a link keeps a way out by its address -- and the
//! reading of the image's table for the record after a block.

#![allow(unsafe_code)]

use core::ops::Deref;
use core::ptr::{self, NonNull};
use core::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};

use ios32_interpreter::{Place, Set};
use ios32_ir::Record;

use crate::emit::{Emitted, Leave, Leaves, Shape};

/// Whether a way out is linked: not, and to be when the loop next goes from it to a block; to
/// the block at its address; or never to be.
const UNLINKED: u8 = 0;
const LINKED: u8 = 1;
const NEVER: u8 = 2;

/// One way out of a block, kept where the block's words say ([`crate::emit::Leave::literal`]):
/// what the loop does when a block answers it, which is what it did with a block's answer
/// and what it knew of the block it had entered, and cannot know of the block a link went on
/// to. It stays where it is while the JIT lives, and nothing of it changes once its block
/// can be found but whether it is linked.
pub struct Way {
    /// Where the guest goes on: the address a record named. Not read of a way out by a
    /// register's value, which is what the block answered.
    pub(crate) next: u32,
    /// The set the block's last record names outright, whatever went before.
    pub(crate) names: Option<Set>,
    /// The set the block's records are in.
    pub(crate) set: Set,
    /// Whether the line goes on from the block to `after`, which is then fallen into: of a
    /// way out to an address, that the address is that record's; of one by a value, that it
    /// may be.
    pub(crate) falls: bool,
    /// Of a way out by a value: whether bit 0 of the value is the instruction set.
    pub(crate) interworks: bool,
    state: AtomicU8,
    /// The record after the block's last, where the line goes on.
    pub(crate) after: Place,
    /// The host's address of the one word a link is written over, or nought.
    pub(crate) branch: usize,
    /// The block's first record: a link is made inside one image.
    pub(crate) begun: *const Record,
}

// SAFETY: a way is numbers, two addresses of records of the session's image -- which outlives
// its JIT and is read through them under `Jit::run`'s contract -- and one atomic byte.
unsafe impl Send for Way {}
// SAFETY: as above; nothing of it is written after its block can be found but the byte.
unsafe impl Sync for Way {}

impl Way {
    /// No way out: what the loop has in hand where the block before left by none it could be
    /// linked from, or there was no block before.
    pub(crate) const fn none() -> Way {
        Way {
            next: 0,
            names: None,
            set: Set::Arm,
            falls: false,
            interworks: false,
            state: AtomicU8::new(NEVER),
            after: Place { at: ptr::null(), index: 0, pc: 0 },
            branch: 0,
            begun: ptr::null(),
        }
    }

    /// Whether the loop is to ask for a link from it: one load, on the way to every block.
    #[inline(always)]
    pub(crate) fn unlinked(&self) -> bool {
        self.state.load(Ordering::Relaxed) == UNLINKED
    }

    /// It is never to be linked: what the loop went on to from it is not a block, or is one
    /// by an arrival that is not always the loop's own.
    pub(crate) fn never(&self) {
        self.state.store(NEVER, Ordering::Relaxed);
    }

    /// A way out of the block of `records` records at `place` that the emitter made as
    /// `leave`, to be linked or never.
    ///
    /// # Safety
    ///
    /// Where `shape.falls`, the line goes on past the block's last record: the image's table
    /// says there is a record after it.
    unsafe fn of(place: Place, records: u32, shape: Shape, leave: Leave, links: bool) -> Way {
        let end = place.pc.wrapping_add(shape.bytes);
        // SAFETY: the contract above is `Place::along`'s.
        let after = if shape.falls { unsafe { place.along(records, end) } } else { Way::none().after };
        let (next, falls, interworks) = match leave.how {
            Leaves::To { next, falls } => (next, falls, false),
            Leaves::Value { interworks } => (0, shape.falls, interworks),
        };
        let state = if links && leave.branch.is_some() { UNLINKED } else { NEVER };
        Way {
            next,
            names: shape.names,
            set: shape.set,
            falls,
            interworks,
            state: AtomicU8::new(state),
            after,
            branch: 0,
            begun: place.at,
        }
    }

    /// A way out to `next` of a block of `shape` at `place`, for what stands in for a
    /// block's words in a test of the loop: never to be linked.
    ///
    /// # Safety
    ///
    /// As [`Way::of`].
    #[cfg(test)]
    pub(crate) unsafe fn to(place: Place, records: u32, shape: Shape, next: u32) -> Way {
        let falls = shape.falls && next == place.pc.wrapping_add(shape.bytes);
        let leave = Leave { how: Leaves::To { next, falls }, literal: 0, branch: None };
        // SAFETY: the contract above.
        unsafe { Way::of(place, records, shape, leave, false) }
    }
}

/// What a block keeps outside its words and its words know the address of: its ways out, and
/// its counts of itself where the JIT counts what runs. Made before the block's words are
/// where they run -- they hold its address -- and kept while the JIT lives.
pub(crate) struct Tail {
    /// How often the block has been entered since the counts were last cleared, where the JIT
    /// counts what runs: by the loop, which counts here, and by a link or by what a way out
    /// found in the table of arrivals, which the block counts itself, in the second.
    entries: AtomicU64,
    links: AtomicU64,
    /// Of a block that goes round inside itself: how many turns it has taken after the one
    /// it was entered for, counted likewise, by the block.
    turns: AtomicU64,
    /// Whether what was compiled has been forgotten since: the block is not entered again,
    /// by the loop or by a link.
    dropped: AtomicBool,
    pub(crate) ways: [Way; 2],
}

impl Tail {
    /// Where the block's count of its entries by a link is, and of its turns: what its words
    /// are told.
    pub(crate) fn counts(&self) -> (*const AtomicU64, *const AtomicU64) {
        (&raw const self.links, &raw const self.turns)
    }

    /// The counts: the entries, by the loop and by a link together, and the turns.
    pub(crate) fn counted(&self) -> (u64, u64) {
        let (entries, links) = (self.entries.load(Ordering::Relaxed), self.links.load(Ordering::Relaxed));
        (entries.wrapping_add(links), self.turns.load(Ordering::Relaxed))
    }

    /// Of the entries, the loop's.
    pub(crate) fn by_the_loop(&self) -> u64 {
        self.entries.load(Ordering::Relaxed)
    }

    pub(crate) fn count_from_nought(&self) {
        self.entries.store(0, Ordering::Relaxed);
        self.links.store(0, Ordering::Relaxed);
        self.turns.store(0, Ordering::Relaxed);
    }

    #[inline(always)]
    pub(crate) fn entered(&self) {
        self.entries.fetch_add(1, Ordering::Relaxed);
    }

    pub(crate) fn not_entered(&self) {
        self.entries.fetch_sub(1, Ordering::Relaxed);
    }

    pub(crate) fn turned(&self, turns: u64) {
        self.turns.fetch_add(turns, Ordering::Relaxed);
    }

    /// Whether the block is one of those forgotten.
    pub(crate) fn dropped(&self) -> bool {
        self.dropped.load(Ordering::Relaxed)
    }

    /// The block is forgotten: no link is made to it, and none from it.
    pub(crate) fn forgotten(&self) {
        self.dropped.store(true, Ordering::Relaxed);
        for way in &self.ways {
            way.never();
        }
    }
}

/// A block's tail, held: at one address from before the block's words are where they run
/// until whoever holds it is dropped, which is when the JIT is.
pub(crate) struct Held(NonNull<Tail>);

// SAFETY: a tail is atomics and ways, which are `Send` and `Sync`, and this owns it.
unsafe impl Send for Held {}
// SAFETY: as above.
unsafe impl Sync for Held {}

impl Held {
    /// The tail of the block the emitter made at `place`.
    ///
    /// # Safety
    ///
    /// `place` is the record `emitted` was made from, of an image whose tables stay.
    pub(crate) unsafe fn of(place: Place, emitted: &Emitted, links: bool) -> Held {
        let way = |leave: Option<Leave>| match leave {
            // SAFETY: the contract above; the shape is the emitter's of this line.
            Some(leave) => unsafe { Way::of(place, emitted.records, emitted.shape, leave, links) },
            None => Way::none(),
        };
        let [first, second] = emitted.layout.leaves;
        let mut ways = [way(first), way(second)];
        // A call to the other instruction set under a condition names that set where it is made,
        // which is its second way out; its first is the address after it, in the block's own set.
        if emitted.shape.named_where_taken
            && let [not_taken, _] = &mut ways
        {
            not_taken.names = None;
        }
        Held(NonNull::from(Box::leak(Box::new(Tail {
            entries: AtomicU64::new(0),
            links: AtomicU64::new(0),
            turns: AtomicU64::new(0),
            dropped: AtomicBool::new(false),
            ways,
        }))))
    }

    /// Says where the branch of way out `number` is, once the block's words are somewhere:
    /// before the block can be found, which is before any thread reads the way out.
    pub(crate) fn branch_at(&mut self, number: usize, at: usize) {
        // SAFETY: the tail is this handle's, and nothing reads it yet: its address is in
        // words no thread has been told of. The write is through the pointer it was made by.
        if let Some(way) = unsafe { (*self.0.as_ptr()).ways.get_mut(number) } {
            way.branch = at;
        }
    }
}

impl Held {
    /// The bytes the allocator gave the tail: every tail is one box of one size, so this of
    /// one is that of each.
    pub(crate) fn bytes(&self) -> u64 {
        // SAFETY: a question of the allocator's of the box `Held::of` leaked, which is freed
        // where this is dropped and nowhere else.
        unsafe { crate::shelf::malloc_size(self.0.as_ptr().cast_const().cast()) as u64 }
    }
}

impl Deref for Held {
    type Target = Tail;

    fn deref(&self) -> &Tail {
        // SAFETY: the tail is the box `Held::of` leaked, freed where this is dropped and
        // nowhere else; the reference borrows this.
        unsafe { self.0.as_ref() }
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        // SAFETY: the tail is the box `Held::of` leaked, freed here once. Whoever drops
        // this has said no thread is in the block: the host had no room for its words, or
        // the JIT is ending.
        drop(unsafe { Box::from_raw(self.0.as_ptr()) });
    }
}

/// A link that was made: the word it was written over, and the way out that word is of.
struct Link {
    branch: usize,
    way: NonNull<Way>,
}

/// The links there are, in the order they were made: the list they are undone by.
pub(crate) struct Links(Vec<Link>);

// SAFETY: each way is one of a block's tail, which stays where it is while the JIT lives --
// the list is the JIT's, and dropped with it before the tails are -- and a way is `Sync`.
unsafe impl Send for Links {}

impl Links {
    pub(crate) const fn new() -> Links {
        Links(Vec::new())
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    /// The bytes of the list, by its capacity.
    pub(crate) fn bytes(&self) -> u64 {
        (self.0.capacity() as u64).saturating_mul(size_of::<Link>() as u64)
    }

    /// Notes that the branch at `branch`, which is `way`'s, was written over with a link.
    pub(crate) fn made(&mut self, branch: usize, way: &Way) {
        way.state.store(LINKED, Ordering::Relaxed);
        self.0.push(Link { branch, way: NonNull::from(way) });
    }

    /// Empties the list: `unwrite` is handed each branch, to write it back as it was made,
    /// and each way out may be linked again unless it has been said never to be since.
    /// Answers how many there were.
    pub(crate) fn undo(&mut self, mut unwrite: impl FnMut(usize)) -> u64 {
        let mut undone = 0u64;
        for Link { branch, way } in self.0.drain(..) {
            unwrite(branch);
            // SAFETY: the way is one of a block's tail, which stays while the JIT lives.
            let way = unsafe { way.as_ref() };
            // Only what was linked: a way out that is never to be stays so.
            let _ = way.state.compare_exchange(LINKED, UNLINKED, Ordering::Relaxed, Ordering::Relaxed);
            undone = undone.saturating_add(1);
        }
        undone
    }
}

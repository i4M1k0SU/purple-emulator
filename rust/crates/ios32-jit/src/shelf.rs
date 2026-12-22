//! What has been made, where any thread reads it without a lock: a shelf, and the slots in front.
//!
//! A session has one JIT and many threads in it: every guest thread, and every callback from the
//! host into guest code, on whichever thread it comes. What they share is what was compiled, and
//! the way from one block to the next has to stay a load and a compare for each of them. So what
//! is made of a record is written down once, whole, and put on a shelf where it stays -- never
//! changed, moved or taken off for as long as the shelf lives -- and a slot of the cache in front
//! is one atomic word: nothing, or where on the shelf an entry is. A reader loads the word and
//! reads the entry it names. A slot that was given to another record since is a miss, and one
//! that is about to be is still an entry that is whole: there is no moment at which a reader can
//! see half of anything.
//!
//! The slots are as many as the shelf is made with, all of them there from the first: pages the
//! system hands over as noughts ([`Front`]), none of which is written until a slot on it is given
//! an entry. So a shelf of millions of slots costs the pages its entries are shown on and no
//! more, and it is never made again larger: no reader ever has one set of slots in hand while
//! the shelf has another. Nothing walks the slots from end to end either: the shelf keeps which
//! of them it has given an entry, and has those show nothing again where every one is to.
//!
//! Putting something on the shelf is under a lock of the shelf's own, and so is reading the
//! shelf from end to end and giving a slot an entry; the JIT does all three with its own lock
//! held, where it compiles and where it counts. Only [`Shelf::shown`] is on the way from block to block, and it
//! takes none.
//!
//! This file's `unsafe` is the shelf's one promise, that an entry outlives every reference to
//! it: entries are freed where the shelf is dropped and nowhere else, and every reference handed
//! out borrows the shelf; and the slots' pages, asked of the system where the shelf is made and
//! given back where it is dropped.

#![allow(unsafe_code)]

use core::alloc::Layout;
use core::ffi::c_void;
use core::ops::Deref;
use core::ptr::{self, NonNull};
use core::sync::atomic::{AtomicPtr, Ordering};
use std::sync::{Mutex, PoisonError};

/// Entries that stay where they are, by the order they were kept in, with `SLOTS` atomic slots
/// in front that each show one of them or nothing.
pub struct Shelf<T, const SLOTS: usize> {
    front: Front<T, SLOTS>,
    /// Every entry, each a box this shelf leaked and frees when it is dropped; and the slots that
    /// have been given one since they last showed nothing, each once.
    kept: Mutex<Kept<T>>,
}

struct Kept<T> {
    entries: Vec<NonNull<T>>,
    shown: Vec<usize>,
    /// The pages of the slots ever given an entry, a bit a page: what the system has charged
    /// for the slots, which a slot shown nothing again does not give back.
    written: Pages,
}

/// The bytes of a page as the system charges memory: 16 KiB on a phone and a Mac (Linux's below).
#[cfg(target_vendor = "apple")]
pub(crate) const PAGE: usize = 16 << 10;

/// Which pages of a span of memory have been written, a bit a page, counted where it is
/// asked: what a span the system hands over as noughts costs, which is the pages written.
pub(crate) struct Pages {
    /// The page the span begins in, by its number in the address space, and how many it is on.
    first: usize,
    pages: usize,
    bits: Vec<u64>,
}

impl Pages {
    /// None written of the `bytes` from `at`.
    pub(crate) fn of(at: usize, bytes: usize) -> Pages {
        let first = at / PAGE;
        let last = at.saturating_add(bytes.max(1)).saturating_sub(1) / PAGE;
        let pages = last.saturating_sub(first).saturating_add(1);
        Pages { first, pages, bits: vec![0; pages.div_ceil(64)] }
    }

    /// The byte at `at` was written: its page is.
    pub(crate) fn wrote(&mut self, at: usize) {
        let page = (at / PAGE).wrapping_sub(self.first);
        if page >= self.pages {
            return;
        }
        if let Some(word) = self.bits.get_mut(page / 64) {
            *word |= 1 << (page % 64);
        }
    }

    /// The bytes of the pages written.
    pub(crate) fn bytes(&self) -> u64 {
        let pages = self.bits.iter().map(|word| u64::from(word.count_ones())).fold(0u64, u64::saturating_add);
        pages.saturating_mul(PAGE as u64)
    }

    /// What this keeps to say so.
    pub(crate) fn own_bytes(&self) -> u64 {
        (self.bits.capacity() as u64).saturating_mul(8)
    }
}

/// What a shelf holds of the process's memory: see [`Shelf::holding`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Shelved {
    /// How many entries it keeps, and the bytes the allocator gave each: one entry's.
    pub entries: u64,
    pub each: u64,
    /// The bytes of its slots' pages ever given an entry, and of the addresses they span.
    pub written: u64,
    pub span: u64,
    /// Its two lists, by their capacity, and the record of the pages written.
    pub lists: u64,
}

// SAFETY: the shelf owns its entries, which are dropped on whichever thread drops the shelf
// (`T: Send`), and hands out `&T` to every thread that has the shelf (`T: Sync`). The pointers it
// keeps are to those entries and to its slots' pages, and to nothing else.
unsafe impl<T: Send + Sync, const SLOTS: usize> Send for Shelf<T, SLOTS> {}
// SAFETY: as above; the slots are atomics and the list is under a lock.
unsafe impl<T: Send + Sync, const SLOTS: usize> Sync for Shelf<T, SLOTS> {}

impl<T, const SLOTS: usize> Default for Shelf<T, SLOTS> {
    fn default() -> Self {
        Shelf::new()
    }
}

impl<T, const SLOTS: usize> Shelf<T, SLOTS> {
    pub fn new() -> Self {
        let front = Front::new();
        let written = Pages::of(front.slots.as_ptr().addr(), Front::<T, SLOTS>::LAYOUT.size());
        Shelf { front, kept: Mutex::new(Kept { entries: Vec::new(), shown: Vec::new(), written }) }
    }

    fn kept(&self) -> std::sync::MutexGuard<'_, Kept<T>> {
        // Nothing is done under the lock that can leave the list half made.
        self.kept.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps `entry` for as long as the shelf lives, and answers its number: the order it was
    /// kept in.
    pub fn keep(&self, entry: T) -> usize {
        let mut kept = self.kept();
        kept.entries.push(NonNull::from(Box::leak(Box::new(entry))));
        kept.entries.len().wrapping_sub(1)
    }

    /// Every entry, in the order they were kept.
    pub fn each(&self, mut see: impl FnMut(&T)) {
        for entry in self.kept().entries.iter() {
            // SAFETY: the pointer is to a box `keep` leaked, which nothing frees before the
            // shelf is dropped, and the reference does not outlive this call. Nothing ever
            // writes to an entry but through what `T` itself shares.
            see(unsafe { entry.as_ref() });
        }
    }

    /// Has `slot` show the entry of `number`, whatever it showed before. The entry was whole
    /// before this was called, and the store is a release: a thread that loads the slot and
    /// finds it reads all of it. Nothing happens for a slot or a number there is none of.
    pub fn show(&self, slot: usize, number: usize) {
        let mut kept = self.kept();
        let (Some(front), Some(&entry)) = (self.front.get(slot), kept.entries.get(number)) else { return };
        if front.swap(entry.as_ptr(), Ordering::Release).is_null() {
            kept.shown.push(slot);
            kept.written.wrote(ptr::from_ref(front).addr());
        }
    }

    /// Has every slot show nothing: each that shows an entry, which is a slot given one since
    /// this was last done. What was kept is kept, and a thread that loaded a slot a moment
    /// before still has a whole entry.
    pub fn show_nothing(&self) {
        let mut kept = self.kept();
        for slot in kept.shown.drain(..) {
            if let Some(front) = self.front.get(slot) {
                front.store(ptr::null_mut(), Ordering::Release);
            }
        }
    }

    /// What the shelf holds of the process's memory: its entries, by how many and what the
    /// allocator gave one -- `malloc_size` of the first, every entry being one `T` boxed --,
    /// the pages of its slots ever given one, and its lists by their capacity. Under the lock,
    /// and nothing of it on the way from block to block: the pages are counted as a slot is
    /// given an entry, which is under the lock already.
    pub fn holding(&self) -> Shelved {
        let kept = self.kept();
        let each = kept.entries.first().map_or(0, |entry| {
            // SAFETY: a question of the allocator's of a pointer it handed out, which `keep`
            // leaked and nothing frees before the shelf is dropped.
            unsafe { malloc_size(entry.as_ptr().cast_const().cast()) }
        });
        let pointers = (kept.entries.capacity() as u64).saturating_mul(size_of::<NonNull<T>>() as u64);
        let slots = (kept.shown.capacity() as u64).saturating_mul(size_of::<usize>() as u64);
        Shelved {
            entries: kept.entries.len() as u64,
            each: each as u64,
            written: kept.written.bytes(),
            span: Front::<T, SLOTS>::LAYOUT.size() as u64,
            lists: pointers.saturating_add(slots).saturating_add(kept.written.own_bytes()),
        }
    }

    /// What `slot` shows, if anything: one load, and no lock.
    #[inline(always)]
    pub fn shown(&self, slot: usize) -> Option<&T> {
        let entry = self.front.get(slot)?.load(Ordering::Acquire);
        // SAFETY: a slot holds null or a pointer `show` stored, which is to an entry `keep`
        // leaked and nothing frees before the shelf is dropped; the reference borrows the
        // shelf. The load is an acquire of `show`'s release, so the entry it finds is whole.
        unsafe { entry.as_ref() }
    }
}

impl<T, const SLOTS: usize> Drop for Shelf<T, SLOTS> {
    fn drop(&mut self) {
        let kept = self.kept.get_mut().unwrap_or_else(PoisonError::into_inner);
        for entry in kept.entries.drain(..) {
            // SAFETY: each pointer is a box `keep` leaked, freed here once and nowhere else;
            // the shelf is being dropped, so no reference into it is left.
            drop(unsafe { Box::from_raw(entry.as_ptr()) });
        }
    }
}

/// `SLOTS` atomic slots on pages of their own, which the system hands over as noughts: a slot
/// that shows nothing. A page is the system's until a slot on it is written, so the slots nobody
/// gives an entry cost the addresses and nothing more.
///
/// Asked of the system and not of the allocator, which may hand back pages it was given back
/// before and write every byte of them to nought: eight million slots are sixty-four megabytes,
/// and a session's JIT is made where the last one went.
struct Front<T, const SLOTS: usize> {
    slots: NonNull<[AtomicPtr<T>; SLOTS]>,
}

unsafe extern "C" {
    fn mmap(addr: *mut c_void, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut c_void;
    fn munmap(addr: *mut c_void, len: usize) -> i32;
    /// The bytes the allocator gave the allocation at a pointer it handed out: Apple's, or glibc's.
    #[cfg_attr(target_os = "linux", link_name = "malloc_usable_size")]
    pub(crate) fn malloc_size(ptr: *const c_void) -> usize;
}

/// The system's numbers for pages that are read and written, private and of no file (Linux's below).
const READ_WRITE: i32 = 0x1 | 0x2;
#[cfg(target_vendor = "apple")]
const PRIVATE_ANONYMOUS: i32 = 0x0002 | 0x1000;

impl<T, const SLOTS: usize> Front<T, SLOTS> {
    const LAYOUT: Layout = Layout::new::<[AtomicPtr<T>; SLOTS]>();

    fn new() -> Front<T, SLOTS> {
        // SAFETY: fresh pages nothing else knows of, at an address the system picks; what it
        // answers is asked before anything is read through it.
        let pages = unsafe { mmap(ptr::null_mut(), Self::LAYOUT.size(), READ_WRITE, PRIVATE_ANONYMOUS, -1, 0) };
        match NonNull::new(pages.cast::<[AtomicPtr<T>; SLOTS]>()) {
            Some(slots) if pages.addr() != usize::MAX => Front { slots },
            // No pages to be had: what the allocator does where it has no memory.
            Some(_) | None => std::alloc::handle_alloc_error(Self::LAYOUT),
        }
    }
}

impl<T, const SLOTS: usize> Deref for Front<T, SLOTS> {
    type Target = [AtomicPtr<T>; SLOTS];

    #[inline(always)]
    fn deref(&self) -> &[AtomicPtr<T>; SLOTS] {
        // SAFETY: the slots are pages of noughts, which are null pointers, mapped for as long as
        // the front is, page-aligned, and read and written only as atomics.
        unsafe { self.slots.as_ref() }
    }
}

impl<T, const SLOTS: usize> Drop for Front<T, SLOTS> {
    fn drop(&mut self) {
        // SAFETY: the pages `new` mapped, given back once; every reference into them borrows
        // the shelf, which is being dropped.
        unsafe { munmap(self.slots.as_ptr().cast(), Self::LAYOUT.size()) };
    }
}

// The library is built for Apple's systems; on Linux it is built for its checks, which run on
// arm64 Linux. Its numbers there: the page of Ubuntu's kernel for arm64, four kilobytes -- which
// `pages_written` and the shelf's own count are held to below, by the system's answer -- and
// MAP_PRIVATE | MAP_ANONYMOUS, which are other numbers than Apple's.
#[cfg(target_os = "linux")]
pub(crate) const PAGE: usize = 4 << 10;
#[cfg(target_os = "linux")]
const PRIVATE_ANONYMOUS: i32 = 0x02 | 0x20;

/// What the allocator gives an allocation of a few bytes, and where in sixteen a larger one's size
/// falls, for the checks that hold what a JIT says it holds to the allocator's answers: Apple's gives
/// sixteen bytes and multiples of sixteen; glibc's twenty-four, and eight past a multiple -- a chunk
/// of a multiple of sixteen, less the word that says its size.
#[cfg(all(test, target_vendor = "apple"))]
pub(crate) const ALLOCATED: (u64, u64) = (16, 0);
#[cfg(all(test, target_os = "linux"))]
pub(crate) const ALLOCATED: (u64, u64) = (24, 8);

/// Whether `got`, what the allocator says it gave an allocation, is what it gives an allocation of
/// the same size asked for alone, `measured`. Apple's answers by the size's class, the one always.
/// glibc's hands a free chunk out whole where what would be left of it is less than its least
/// chunk, thirty-two bytes, so either of the two may have sixteen more than the other, as other
/// threads have freed: 184 and 168 both ways round in runs of the checks on Linux, two at a time.
#[cfg(test)]
pub(crate) fn given_as_measured(got: u64, measured: u64) -> bool {
    got == measured || (cfg!(target_os = "linux") && got.abs_diff(measured) == 16)
}

#[cfg(test)]
mod tests {
    use core::sync::atomic::AtomicU64;
    use std::sync::Arc;

    use super::*;

    #[test]
    fn an_entry_is_kept_by_its_number_and_shown_by_a_slot_until_another_is() {
        let shelf: Shelf<u32, 4> = Shelf::new();
        assert_eq!(shelf.shown(0), None);
        assert_eq!((shelf.keep(10), shelf.keep(11)), (0, 1));
        // Kept is not shown.
        assert_eq!(shelf.shown(3), None);
        shelf.show(3, 0);
        let first = shelf.shown(3).expect("shown");
        shelf.show(3, 1);
        // The slot is the other's, and the entry it showed is where it was.
        assert_eq!((shelf.shown(3), *first, shelf.shown(2)), (Some(&11), 10, None));
        // A slot and a number there is none of: nothing.
        shelf.show(4, 0);
        shelf.show(3, 2);
        assert_eq!((shelf.shown(4), shelf.shown(3)), (None, Some(&11)));
        let mut seen = Vec::new();
        shelf.each(|&entry| seen.push(entry));
        assert_eq!(seen, [10, 11]);
        // Nothing shown is nothing forgotten: the entries are where they were.
        shelf.show_nothing();
        assert_eq!((shelf.shown(3), *first), (None, 10));
        shelf.show(3, 0);
        assert_eq!(shelf.shown(3), Some(&10));
    }

    unsafe extern "C" {
        fn mincore(addr: *const c_void, len: usize, vec: *mut u8) -> i32;
        fn getpagesize() -> i32;
    }

    /// How many of the pages of `shelf`'s slots the system has given it: those written.
    fn pages_written<T, const SLOTS: usize>(shelf: &Shelf<T, SLOTS>) -> usize {
        let bytes = Front::<T, SLOTS>::LAYOUT.size();
        // SAFETY: a question of the system's, of nothing.
        let page = usize::try_from(unsafe { getpagesize() }).expect("a page size");
        let mut resident = vec![0u8; bytes.div_ceil(page)];
        // SAFETY: the pages are the shelf's and mapped, and the vector has a byte for each.
        let asked = unsafe { mincore(shelf.front.slots.as_ptr().cast(), bytes, resident.as_mut_ptr()) };
        assert_eq!(asked, 0);
        resident.iter().filter(|&&byte| byte & 1 != 0).count()
    }

    #[test]
    fn eight_million_slots_cost_the_pages_of_those_shown_and_show_nothing_again_by_those_alone() {
        const SLOTS: usize = 1 << 23;
        let shelf: Shelf<u32, SLOTS> = Shelf::new();
        assert_eq!(pages_written(&shelf), 0);
        let (first, second) = (shelf.keep(1), shelf.keep(2));
        shelf.show(0, first);
        shelf.show(SLOTS - 1, second);
        // Shown again, and listed once.
        shelf.show(SLOTS - 1, first);
        assert_eq!((shelf.shown(0), shelf.shown(SLOTS - 1), shelf.shown(1)), (Some(&1), Some(&1), None));
        assert_eq!((shelf.kept().shown.clone(), pages_written(&shelf)), (vec![0, SLOTS - 1], 2));
        shelf.show_nothing();
        assert_eq!((shelf.shown(0), shelf.shown(SLOTS - 1), shelf.kept().shown.len()), (None, None, 0));
        // Nothing else was written on the way.
        assert_eq!(pages_written(&shelf), 2);
        // And the shelf says so of itself, from what it noted as it showed the two: the pages
        // the system has, a page showing nothing again being the system's all the same.
        // SAFETY: a question of the system's, of nothing.
        let page = usize::try_from(unsafe { getpagesize() }).expect("a page size");
        let held = shelf.holding();
        assert_eq!((page, held.written, held.span), (PAGE, 2 * PAGE as u64, (SLOTS * 8) as u64));
        // Two entries of four bytes, each the allocator's least.
        assert!(held.entries == 2 && given_as_measured(held.each, ALLOCATED.0), "{held:?}");
    }

    #[test]
    fn the_pages_written_are_counted_once_each_wherever_the_span_begins() {
        // A span that begins half a page in: its first and last bytes are two pages, and a
        // byte twice is one.
        let mut pages = Pages::of(PAGE / 2, PAGE);
        assert_eq!(pages.bytes(), 0);
        pages.wrote(PAGE / 2);
        pages.wrote(PAGE - 1);
        assert_eq!(pages.bytes(), PAGE as u64);
        pages.wrote(PAGE + PAGE / 2 - 1);
        assert_eq!(pages.bytes(), 2 * PAGE as u64);
        // Outside it, nothing; and the rest of the first page is that page.
        pages.wrote(4 * PAGE);
        pages.wrote(2 * PAGE);
        pages.wrote(0);
        assert_eq!(pages.bytes(), 2 * PAGE as u64);
        // Sixty-four megabytes are four thousand and ninety-six pages of sixteen kilobytes -- and
        // four times as many of Linux's -- a bit each.
        let mut pages = Pages::of(0, 64 << 20);
        (0..64 << 20).step_by(PAGE / 2).for_each(|at| pages.wrote(at));
        assert_eq!((pages.bytes(), pages.own_bytes()), (64 << 20, ((64 << 20) / PAGE / 8) as u64));
    }

    #[test]
    fn every_entry_is_dropped_with_the_shelf_once() {
        struct Counted(Arc<AtomicU64>);
        impl Drop for Counted {
            fn drop(&mut self) {
                self.0.fetch_add(1, Ordering::Relaxed);
            }
        }
        let dropped = Arc::new(AtomicU64::new(0));
        let shelf: Shelf<Counted, 2> = Shelf::new();
        for _ in 0..5 {
            let number = shelf.keep(Counted(dropped.clone()));
            shelf.show(number % 2, number);
        }
        assert_eq!(dropped.load(Ordering::Relaxed), 0);
        drop(shelf);
        assert_eq!(dropped.load(Ordering::Relaxed), 5);
    }

    #[test]
    fn readers_find_whole_entries_while_a_writer_keeps_and_shows_more() {
        // An entry says its own number twice over: a reader that found half of one would see
        // the two apart.
        let shelf: Arc<Shelf<(usize, usize), 8>> = Arc::new(Shelf::new());
        let made = 20_000;
        std::thread::scope(|scope| {
            for _ in 0..3 {
                let shelf = shelf.clone();
                scope.spawn(move || {
                    let mut most = 0;
                    while most + 1 < made {
                        for slot in 0..8 {
                            if let Some(&(number, twice)) = shelf.shown(slot) {
                                assert_eq!(twice, number * 2);
                                assert_eq!(number % 8, slot);
                                most = most.max(number);
                            }
                        }
                    }
                });
            }
            for number in 0..made {
                assert_eq!(shelf.keep((number, number * 2)), number);
                shelf.show(number % 8, number);
            }
        });
    }
}

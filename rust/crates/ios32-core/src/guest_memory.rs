//! The C ABI of the guest window's ledger: `core/include/ios32/rust/guest_memory.h`.
//!
//! `ios32::GuestMemory` embeds an `Ios32GuestWindow` -- [`GuestWindow`] -- as its first member and
//! holds an `Ios32GuestMemoryBook` beside it. The questions take the window alone and are asked from any
//! thread; everything that takes the book is called with the C++ object's lock held, which is what
//! makes the `&mut` here true. Nothing here calls the system: the C++ maps and protects, and asks
//! here what to.

use std::ptr;

use ios32_guest_memory::{Book, GuestAddr, GuestWindow, MapOutcome, PageRun, Prot, Region};

/// `Ios32GuestMemoryBook`: one window's ledger, made by `ios32_guest_memory_book_new`.
pub struct Ios32GuestMemoryBook(Book);

/// What `ios32_guest_memory_map_range` answers: `IOS32_GUEST_MEMORY_MAPPED` and the three after it, by their numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32GuestMemoryMapped {
    /// Listed: open the pages it names.
    Mapped = 0,
    /// No space is reserved.
    NotReserved = 1,
    /// The range runs past the top of the space.
    Escapes = 2,
    /// A size of nought: a success that does nothing.
    Nothing = 3,
}

// The numbers core/include/ios32/rust/guest_memory.h gives the names, each held here; core/src/guest_memory.cpp
// holds the header's side.
const _: () = assert!(
    Ios32GuestMemoryMapped::Mapped as u32 == 0
        && Ios32GuestMemoryMapped::NotReserved as u32 == 1
        && Ios32GuestMemoryMapped::Escapes as u32 == 2
        && Ios32GuestMemoryMapped::Nothing as u32 == 3
);

/// Copies `items` out if there is room for all of them, and says how many there are: a caller with
/// too little room is told how much to come back with, and gets nothing.
///
/// # Safety
///
/// `out` is null or names room for `cap` items that nothing else reads or writes during the call.
unsafe fn give<T: Copy>(items: &[T], out: *mut T, cap: usize) -> usize {
    if !out.is_null() && items.len() <= cap {
        // SAFETY: `out` is not null, so by the contract above it has room for `cap` items, which is
        // at least as many as are copied; and it is the caller's buffer, which `items` -- memory this
        // library owns -- cannot overlap.
        unsafe { ptr::copy_nonoverlapping(items.as_ptr(), out, items.len()) };
    }
    items.len()
}

/// The ledger of a window whose `base` and `page_size` the caller has just set, with everything else
/// in it nought. Null for a null window, a window with no base, or a page size no host has: the
/// caller keeps the ledger itself then.
///
/// # Safety
///
/// `win` is null or names a window that nothing else reads or writes during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_book_new(win: *mut GuestWindow) -> *mut Ios32GuestMemoryBook {
    // SAFETY: by the contract above a window that is not null is valid and this call's alone.
    let Some(w) = (unsafe { win.as_mut() }) else { return ptr::null_mut() };
    match Book::open(w) {
        Some(book) => Box::into_raw(Box::new(Ios32GuestMemoryBook(book))),
        None => ptr::null_mut(),
    }
}

/// Withdraws every table from the window and frees them with the book. For when the space has been
/// given up and no thread is asking the window anything.
///
/// # Safety
///
/// `book` is null or came from `ios32_guest_memory_book_new` and is not used again; `win` is null or the
/// window it was made for; and no other thread is inside any function of this header with either.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_book_free(book: *mut Ios32GuestMemoryBook, win: *const GuestWindow) {
    if book.is_null() {
        return;
    }
    // SAFETY: not null, so by the contract above it is the box `ios32_guest_memory_book_new` leaked, taken
    // back once.
    let mut book = unsafe { Box::from_raw(book) };
    // SAFETY: by the contract above a window that is not null is the book's, and valid.
    if let Some(w) = unsafe { win.as_ref() } {
        book.0.release(w);
    }
}

/// Lists `[addr, addr + size)` with `prot`, and on `IOS32_GUEST_MEMORY_MAPPED` says in `first_page` and
/// `end_page` which host pages the caller is to open read-write.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held; `first_page` and
/// `end_page` are each null or a place to write one number.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_map_range(
    book: *mut Ios32GuestMemoryBook,
    win: *const GuestWindow,
    addr: u32,
    size: u32,
    prot: i32,
    first_page: *mut u64,
    end_page: *mut u64,
) -> Ios32GuestMemoryMapped {
    // SAFETY: by the contract above both are live and, under the caller's lock, this call's alone.
    let (Some(book), Some(w)) = (unsafe { book.as_mut() }, unsafe { win.as_ref() }) else {
        return Ios32GuestMemoryMapped::NotReserved;
    };
    match book.0.map_range(w, GuestAddr::new(addr), size, Prot::from_bits(prot)) {
        MapOutcome::Mapped { first, end } => {
            // SAFETY: by the contract above each is null or a place for one number.
            if let Some(out) = unsafe { first_page.as_mut() } {
                *out = first;
            }
            // SAFETY: as above.
            if let Some(out) = unsafe { end_page.as_mut() } {
                *out = end;
            }
            Ios32GuestMemoryMapped::Mapped
        }
        MapOutcome::NotReserved => Ios32GuestMemoryMapped::NotReserved,
        MapOutcome::Escapes => Ios32GuestMemoryMapped::Escapes,
        MapOutcome::Nothing => Ios32GuestMemoryMapped::Nothing,
    }
}

/// What a commit applies: the runs of host pages the regions touch, each with the union of what was
/// asked for it, lowest first. Written to `out` if `cap` has room for all of them; the answer is how
/// many there are either way.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held; `out` is null or
/// names room for `cap` runs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_commit_runs(
    book: *const Ios32GuestMemoryBook,
    win: *const GuestWindow,
    out: *mut PageRun,
    cap: usize,
) -> usize {
    // SAFETY: by the contract above both are live, and nothing changes either under the lock.
    let (Some(book), Some(w)) = (unsafe { book.as_ref() }, unsafe { win.as_ref() }) else { return 0 };
    // SAFETY: `out` and `cap` are as `give` asks, by the contract above.
    unsafe { give(&book.0.commit_runs(w), out, cap) }
}

/// The closed pages, in runs with a protection of nought: what a commit closes again after it has
/// applied the runs above. Written and counted as those are.
///
/// # Safety
///
/// As `ios32_guest_memory_commit_runs`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_closed_runs(
    book: *const Ios32GuestMemoryBook,
    win: *const GuestWindow,
    out: *mut PageRun,
    cap: usize,
) -> usize {
    // SAFETY: by the contract above both are live, and nothing changes either under the lock.
    let (Some(book), Some(w)) = (unsafe { book.as_ref() }, unsafe { win.as_ref() }) else { return 0 };
    // SAFETY: `out` and `cap` are as `give` asks, by the contract above.
    unsafe { give(&book.0.closed_runs(w), out, cap) }
}

/// The regions as they were listed, in the order they were. Written and counted as the runs are.
///
/// # Safety
///
/// `book` is a live book, with the caller's lock held; `out` is null or names room for `cap` regions.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_regions(
    book: *const Ios32GuestMemoryBook,
    out: *mut Region,
    cap: usize,
) -> usize {
    // SAFETY: by the contract above the book is live, and nothing changes it under the lock.
    let Some(book) = (unsafe { book.as_ref() }) else { return 0 };
    // SAFETY: `out` and `cap` are as `give` asks, by the contract above.
    unsafe { give(book.0.regions(), out, cap) }
}

/// The bytes of host pages the regions touch.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_committed_bytes(
    book: *const Ios32GuestMemoryBook,
    win: *const GuestWindow,
) -> u64 {
    // SAFETY: by the contract above both are live, and nothing changes either under the lock.
    let (Some(book), Some(w)) = (unsafe { book.as_ref() }, unsafe { win.as_ref() }) else { return 0 };
    book.0.committed_bytes(w)
}

/// Makes the bitmap of closed pages if there is none yet. False if there is no memory for it.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_closed_prepare(
    book: *mut Ios32GuestMemoryBook,
    win: *const GuestWindow,
) -> bool {
    // SAFETY: by the contract above both are live and, under the caller's lock, this call's alone.
    let (Some(book), Some(w)) = (unsafe { book.as_mut() }, unsafe { win.as_ref() }) else { return false };
    book.0.closed_prepare(w).is_ok()
}

/// Marks `[addr, addr + size)` closed, once the host has been told. Whole host pages inside the
/// space, which the caller has checked; anything else changes nothing.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_closed_set(
    book: *mut Ios32GuestMemoryBook,
    win: *const GuestWindow,
    addr: u32,
    size: u32,
) {
    // SAFETY: by the contract above both are live and, under the caller's lock, this call's alone.
    if let (Some(book), Some(w)) = (unsafe { book.as_mut() }, unsafe { win.as_ref() }) {
        book.0.closed_set(w, GuestAddr::new(addr), size);
    }
}

/// Marks `[addr, addr + size)` open again, once the host has been told.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_closed_clear(
    book: *mut Ios32GuestMemoryBook,
    win: *const GuestWindow,
    addr: u32,
    size: u32,
) {
    // SAFETY: by the contract above both are live and, under the caller's lock, this call's alone.
    if let (Some(book), Some(w)) = (unsafe { book.as_mut() }, unsafe { win.as_ref() }) {
        book.0.closed_clear(w, GuestAddr::new(addr), size);
    }
}

/// The start of a reset, and of giving the space up: nothing is readable from here on.
///
/// # Safety
///
/// `win` is null or a live window.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_reset_begin(win: *const GuestWindow) {
    // SAFETY: by the contract above a window that is not null is live.
    if let Some(w) = unsafe { win.as_ref() } {
        Book::reset_begin(w);
    }
}

/// The end of a reset, once everything outside `[keep_addr, keep_addr + keep_size)` has been blanked:
/// that range is the one region, read-write, and no page is closed.
///
/// # Safety
///
/// `book` and `win` are a live book and its window, with the caller's lock held.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_reset_end(
    book: *mut Ios32GuestMemoryBook,
    win: *const GuestWindow,
    keep_addr: u32,
    keep_size: u32,
) {
    // SAFETY: by the contract above both are live and, under the caller's lock, this call's alone.
    if let (Some(book), Some(w)) = (unsafe { book.as_mut() }, unsafe { win.as_ref() }) {
        book.0.reset_end(w, GuestAddr::new(keep_addr), keep_size);
    }
}

/// Whether `addr` is in a region and in no closed page.
///
/// # Safety
///
/// `win` is a live window: `ios32::GuestMemory` passes its own, which is never null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_is_mapped(win: *const GuestWindow, addr: u32) -> bool {
    // SAFETY: by the contract above the window is live and not null.
    unsafe { &*win }.is_mapped(GuestAddr::new(addr))
}

/// Whether a write to `addr` would land where the guest may write.
///
/// # Safety
///
/// As `ios32_guest_memory_is_mapped`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_is_writable(win: *const GuestWindow, addr: u32) -> bool {
    // SAFETY: by the contract above the window is live and not null.
    unsafe { &*win }.is_writable(GuestAddr::new(addr))
}

/// The end of the run of regions `addr` is in, or `addr` if it is in none. A run that reaches the top
/// of the space ends at the last address there is, the top being no address.
///
/// # Safety
///
/// As `ios32_guest_memory_is_mapped`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_region_end(win: *const GuestWindow, addr: u32) -> u32 {
    // SAFETY: by the contract above the window is live and not null.
    let end = unsafe { &*win }.region_end(GuestAddr::new(addr));
    end.map_or(addr, |end| u32::try_from(end).unwrap_or(u32::MAX))
}

/// Whether `[offset, offset + n)` lies in one run of readable regions with no closed page in it.
///
/// # Safety
///
/// As `ios32_guest_memory_is_mapped`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_readable(win: *const GuestWindow, offset: u64, n: usize) -> bool {
    // SAFETY: by the contract above the window is live and not null.
    unsafe { &*win }.readable(offset, n)
}

/// Whether `addr` is in a page the guest has closed.
///
/// # Safety
///
/// As `ios32_guest_memory_is_mapped`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_is_closed(win: *const GuestWindow, addr: u32) -> bool {
    // SAFETY: by the contract above the window is live and not null.
    unsafe { &*win }.is_closed(GuestAddr::new(addr))
}

/// Host pages closed and not opened since.
///
/// # Safety
///
/// As `ios32_guest_memory_is_mapped`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_guest_memory_closed_pages(win: *const GuestWindow) -> u32 {
    // SAFETY: by the contract above the window is live and not null.
    unsafe { &*win }.closed_pages()
}

#[cfg(test)]
mod tests {
    use super::*;

    const RW: i32 = 3;

    fn run(first: u64, end: u64, prot: i32) -> PageRun {
        PageRun { first, end, prot: Prot::from_bits(prot) }
    }

    fn region(addr: u32, size: u32, prot: i32) -> Region {
        Region { addr: GuestAddr::new(addr), size, prot: Prot::from_bits(prot) }
    }

    /// A window as the C++ leaves one for `ios32_guest_memory_book_new`: a base that is not null, a page size,
    /// and nought.
    fn window() -> GuestWindow {
        GuestWindow::reserved(ptr::without_provenance_mut(0x7_0000_0000), 0x4000)
    }

    #[test]
    fn a_window_is_mapped_closed_reset_and_freed_through_the_abi() {
        let mut w = window();
        // SAFETY: every call below passes this test's own window and the book made for it, from one
        // thread, and buffers that are live Vecs with their own lengths.
        unsafe {
            let book = ios32_guest_memory_book_new(&mut w);
            assert!(!book.is_null());
            let (mut first, mut end) = (0u64, 0u64);
            assert_eq!(
                ios32_guest_memory_map_range(book, &w, 0x1000, 0x6000, 5, &mut first, &mut end),
                Ios32GuestMemoryMapped::Mapped
            );
            assert_eq!((first, end), (0, 2));
            assert_eq!(
                ios32_guest_memory_map_range(book, &w, 0x7000, 0x9000, RW, ptr::null_mut(), ptr::null_mut()),
                Ios32GuestMemoryMapped::Mapped
            );
            assert_eq!(
                ios32_guest_memory_map_range(book, &w, 0x8000, 0, RW, &mut first, &mut end),
                Ios32GuestMemoryMapped::Nothing
            );
            assert_eq!(
                ios32_guest_memory_map_range(book, &w, 0xFFFF_F000, 0x2000, RW, &mut first, &mut end),
                Ios32GuestMemoryMapped::Escapes
            );
            assert_eq!((first, end), (0, 2));
            assert!(ios32_guest_memory_is_mapped(&w, 0x1000) && !ios32_guest_memory_is_mapped(&w, 0xFFF));
            assert!(ios32_guest_memory_is_writable(&w, 0x7000) && !ios32_guest_memory_is_writable(&w, 0x6FFF));
            assert_eq!(ios32_guest_memory_region_end(&w, 0x1000), 0x1_0000);
            assert!(
                ios32_guest_memory_readable(&w, 0x1000, 0xF000) && !ios32_guest_memory_readable(&w, 0x1000, 0xF001)
            );

            // Too little room is told how much there is and given nothing.
            let mut runs = vec![run(9, 9, 9); 4];
            assert_eq!(ios32_guest_memory_commit_runs(book, &w, runs.as_mut_ptr(), 1), 3);
            assert_eq!(ios32_guest_memory_commit_runs(book, &w, ptr::null_mut(), 9), 3);
            assert_eq!(runs.first().map(|r| r.prot.bits()), Some(9));
            let n = ios32_guest_memory_commit_runs(book, &w, runs.as_mut_ptr(), runs.len());
            assert_eq!(runs[..n], [run(0, 1, 5), run(1, 2, 7), run(2, 4, RW)]);
            assert_eq!(ios32_guest_memory_committed_bytes(book, &w), 0x1_0000);
            let mut regions = vec![region(0, 0, 0); 2];
            assert_eq!(ios32_guest_memory_regions(book, regions.as_mut_ptr(), regions.len()), 2);
            assert_eq!(regions.last(), Some(&region(0x7000, 0x9000, RW)));

            assert!(ios32_guest_memory_closed_prepare(book, &w));
            ios32_guest_memory_closed_set(book, &w, 0xC000, 0x4000);
            assert!(ios32_guest_memory_is_closed(&w, 0xC000) && !ios32_guest_memory_is_mapped(&w, 0xC000));
            assert_eq!((ios32_guest_memory_closed_pages(&w), ios32_guest_memory_region_end(&w, 0x1000)), (1, 0xC000));
            let n = ios32_guest_memory_closed_runs(book, &w, runs.as_mut_ptr(), runs.len());
            assert_eq!(runs[..n], [run(3, 4, 0)]);
            ios32_guest_memory_closed_clear(book, &w, 0xC000, 0x4000);
            assert_eq!((ios32_guest_memory_closed_pages(&w), ios32_guest_memory_region_end(&w, 0x1000)), (0, 0x1_0000));

            ios32_guest_memory_reset_begin(&w);
            assert!(!ios32_guest_memory_readable(&w, 0x1000, 4) && ios32_guest_memory_is_mapped(&w, 0x1000));
            ios32_guest_memory_reset_end(book, &w, 0x8000, 0x4000);
            assert!(!ios32_guest_memory_is_mapped(&w, 0x1000) && ios32_guest_memory_readable(&w, 0x8000, 0x4000));
            assert_eq!(ios32_guest_memory_regions(book, ptr::null_mut(), 0), 1);

            ios32_guest_memory_book_free(book, &w);
            assert!(!ios32_guest_memory_is_mapped(&w, 0x8000) && !ios32_guest_memory_readable(&w, 0x8000, 1));
        }
    }

    #[test]
    fn a_null_or_a_window_with_nothing_reserved_is_answered_without_a_ledger() {
        let mut unreserved = GuestWindow::unreserved();
        let w = window();
        // SAFETY: nulls are allowed by each contract here, and the windows are this test's own.
        unsafe {
            assert!(ios32_guest_memory_book_new(ptr::null_mut()).is_null());
            assert!(ios32_guest_memory_book_new(&mut unreserved).is_null());
            ios32_guest_memory_book_free(ptr::null_mut(), &w);
            let (mut first, mut end) = (7u64, 7u64);
            assert_eq!(
                ios32_guest_memory_map_range(ptr::null_mut(), &w, 0, 1, RW, &mut first, &mut end),
                Ios32GuestMemoryMapped::NotReserved
            );
            assert_eq!((first, end), (7, 7));
            assert_eq!(ios32_guest_memory_commit_runs(ptr::null(), &w, ptr::null_mut(), 0), 0);
            assert_eq!(ios32_guest_memory_closed_runs(ptr::null(), &w, ptr::null_mut(), 0), 0);
            assert_eq!(ios32_guest_memory_regions(ptr::null(), ptr::null_mut(), 0), 0);
            assert_eq!(ios32_guest_memory_committed_bytes(ptr::null(), &w), 0);
            assert!(!ios32_guest_memory_closed_prepare(ptr::null_mut(), &w));
            ios32_guest_memory_closed_set(ptr::null_mut(), &w, 0, 0x4000);
            ios32_guest_memory_closed_clear(ptr::null_mut(), &w, 0, 0x4000);
            ios32_guest_memory_reset_begin(ptr::null());
            ios32_guest_memory_reset_end(ptr::null_mut(), &w, 0, 0);
            assert!(
                !ios32_guest_memory_is_mapped(&w, 0)
                    && !ios32_guest_memory_is_writable(&w, 0)
                    && !ios32_guest_memory_is_closed(&w, 0)
            );
            assert!(
                !ios32_guest_memory_readable(&w, 0, 0)
                    && ios32_guest_memory_region_end(&w, 5) == 5
                    && ios32_guest_memory_closed_pages(&w) == 0
            );
        }
    }
}

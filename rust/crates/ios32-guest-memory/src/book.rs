//! The window as whoever changes it sees it: the regions, and everything made from them.

use std::iter;
use std::ops::Range;
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};

use crate::window::{ClosedBits, GuestWindow, Span, SpanTable};
use crate::{ADDRESS_SPACE, GuestAddr, Prot};

/// What `mapRange` was asked for: `[addr, addr + size)` with `prot`. Kept as asked, in the order
/// asked; two may overlap, and a page both touch ends up with what either asked for.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Region {
    pub addr: GuestAddr,
    pub size: u32,
    pub prot: Prot,
}

impl Region {
    fn span(&self) -> Span {
        Span { lo: self.addr.offset(), hi: self.addr.offset() + u64::from(self.size) }
    }
}

/// Host pages `[first, end)`, and for a commit the protection they are to have.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PageRun {
    pub first: u64,
    pub end: u64,
    pub prot: Prot,
}

/// Why there is no bitmap of closed pages.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoClosedBits {
    /// The window was not opened by a book, and has no page to count by.
    NotOpened,
    /// There is no memory for a bit a page.
    NoMemory,
}

/// How many of the regions over a page asked for each bit of a protection.
#[derive(Default)]
struct Asked([u32; Prot::BITS as usize]);

impl Asked {
    /// A region that asked for `prot` begins over the page, or ends.
    fn count(&mut self, prot: Prot, enters: bool) {
        for (bit, n) in iter::zip(0.., &mut self.0) {
            if prot.contains(Prot::bit(bit)) {
                *n = if enters { n.wrapping_add(1) } else { n.wrapping_sub(1) };
            }
        }
    }

    /// What any of them asked for.
    fn union(&self) -> Prot {
        iter::zip(0.., &self.0).filter(|(_, n)| **n != 0).fold(Prot::NONE, |prot, (bit, _)| prot | Prot::bit(bit))
    }
}

/// What [`Book::map_range`] did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MapOutcome {
    /// The region is listed; these host pages are the caller's to open.
    Mapped { first: u64, end: u64 },
    /// No space is reserved.
    NotReserved,
    /// The range runs past the top of the space.
    Escapes,
    /// A size of nought: a success that does nothing.
    Nothing,
}

/// The window's ledger. One for a window, and behind a lock of the caller's: the questions are the
/// window's and need none, but nothing here may run beside itself.
///
/// Dropping one frees nothing a reader may hold; [`Book::release`] does, and is for when none is left.
#[derive(Default)]
pub struct Book {
    regions: Vec<Region>,
    /// Every table ever published, the current ones among them. Kept rather than freed: a reader may
    /// have loaded a table's address a moment before the next one was published, and regions are only
    /// ever added while a session runs, so an older table gives a shorter span and never a wrong one.
    /// Raw, and not boxes: a box moved into this list would claim to be the only way to its table
    /// while the window's slot is another.
    tables: Vec<NonNull<SpanTable>>,
    closed: Option<NonNull<ClosedBits>>,
}

/// The regions `keep` lets through, merged into the maximal runs of overlapping-or-abutting ones.
fn merged(regions: &[Region], keep: impl Fn(Prot) -> bool) -> Vec<Span> {
    let mut all: Vec<Span> = regions.iter().filter(|r| keep(r.prot)).map(Region::span).collect();
    all.sort_by_key(|s| s.lo);
    let mut runs: Vec<Span> = Vec::with_capacity(all.len());
    for s in all {
        match runs.last_mut() {
            // `<=`, not `<`: a region that starts exactly where the run so far ends abuts it, and that
            // is the case the extension is for.
            Some(run) if s.lo <= run.hi => run.hi = run.hi.max(s.hi),
            _ => runs.push(s),
        }
    }
    runs
}

impl Book {
    /// The ledger of a window the C++ has just reserved a space for: `base` and `page_size` are set
    /// and nothing else is. `None` for a window with no space, or a page that is not a power of two
    /// between 4 KiB and 16 MiB -- which no host has, and the C++ ledger is what a caller falls back
    /// to.
    pub fn open(w: &mut GuestWindow) -> Option<Self> {
        if !w.is_reserved() || !w.page_size.is_power_of_two() || !(0x1000..=0x100_0000).contains(&w.page_size) {
            return None;
        }
        w.page_shift = w.page_size.trailing_zeros();
        Some(Self::default())
    }

    pub fn regions(&self) -> &[Region] {
        &self.regions
    }

    fn publish(&mut self, slot: &AtomicPtr<SpanTable>, spans: &[Span]) {
        let table = NonNull::from(Box::leak(Box::new(SpanTable::new(spans))));
        self.tables.push(table);
        // Release, paired with the acquire in `GuestWindow::table`.
        slot.store(table.as_ptr(), Ordering::Release);
    }

    /// The three tables again, built to one side and published whole.
    fn rebuild(&mut self, w: &GuestWindow) {
        self.publish(&w.spans, &merged(&self.regions, |_| true));
        self.publish(&w.readable, &merged(&self.regions, |p| p.contains(Prot::READ)));
        self.publish(&w.writable, &merged(&self.regions, |p| p.contains(Prot::WRITE)));
    }

    /// Lists `[addr, addr + size)` with `prot` and says which host pages that is, rounded outward: the
    /// caller opens them read-write, for a loader to fill, and [`Book::commit_runs`] says what they
    /// are tightened to afterwards.
    pub fn map_range(&mut self, w: &GuestWindow, addr: GuestAddr, size: u32, prot: Prot) -> MapOutcome {
        if !w.is_reserved() {
            return MapOutcome::NotReserved;
        }
        if size == 0 {
            return MapOutcome::Nothing;
        }
        let end = addr.offset() + u64::from(size);
        if end > ADDRESS_SPACE {
            return MapOutcome::Escapes;
        }
        self.regions.push(Region { addr, size, prot });
        self.rebuild(w);
        MapOutcome::Mapped { first: addr.offset() >> w.page_shift, end: (end + w.page_size - 1) >> w.page_shift }
    }

    /// What a commit applies: every page a region touches, in runs of one protection, lowest first.
    ///
    /// The protection of a page is the union of what every region touching it asked for. Guest
    /// segments are 4 KiB-aligned and a host page may be 16 KiB, so one page can be shared by text and
    /// data; the permissive union is right because these protections are a debugging aid and not a
    /// security boundary. Made from the regions' edges alone, where the C++ keeps an entry for every
    /// page of every region and sorts them: the same runs, without the quarter of a million entries a
    /// session's arenas come to.
    pub fn commit_runs(&self, w: &GuestWindow) -> Vec<PageRun> {
        struct Edge {
            page: u64,
            prot: Prot,
            enters: bool,
        }
        let mut edges: Vec<Edge> = Vec::with_capacity(self.regions.len() * 2);
        for r in &self.regions {
            let span = r.span();
            let first = span.lo >> w.page_shift;
            let end = (span.hi + w.page_size - 1) >> w.page_shift;
            edges.push(Edge { page: first, prot: r.prot, enters: true });
            edges.push(Edge { page: end, prot: r.prot, enters: false });
        }
        edges.sort_by_key(|e| e.page);
        // How many of the regions over the page being looked at asked for each bit, and how many
        // regions are over it at all: a region that asked for nothing still has its pages.
        let mut asked = Asked::default();
        let mut over = 0u32;
        let mut at = 0u64;
        let mut runs: Vec<PageRun> = Vec::new();
        let mut edges = edges.iter().peekable();
        while let Some(page) = edges.peek().map(|e| e.page) {
            if over != 0 && page > at {
                let prot = asked.union();
                match runs.last_mut() {
                    Some(run) if run.end == at && run.prot == prot => run.end = page,
                    _ => runs.push(PageRun { first: at, end: page, prot }),
                }
            }
            while let Some(e) = edges.next_if(|e| e.page == page) {
                asked.count(e.prot, e.enters);
                over = if e.enters { over.wrapping_add(1) } else { over.wrapping_sub(1) };
            }
            at = page;
        }
        runs
    }

    /// The bytes of host pages the regions touch.
    pub fn committed_bytes(&self, w: &GuestWindow) -> u64 {
        self.commit_runs(w).iter().map(|r| r.end - r.first).sum::<u64>() << w.page_shift
    }

    /// The closed pages, in runs: what a commit closes again once it has put every page back to what
    /// its region asked for, which is not what the guest has asked for since.
    pub fn closed_runs(&self, w: &GuestWindow) -> Vec<PageRun> {
        let mut runs: Vec<PageRun> = Vec::new();
        if w.closed_count.load(Ordering::Acquire) == 0 {
            return runs;
        }
        let lo = u64::from(w.closed_lo.load(Ordering::Relaxed));
        let hi = u64::from(w.closed_hi.load(Ordering::Relaxed));
        for page in lo..=hi {
            if !w.page_closed(page) {
                continue;
            }
            match runs.last_mut() {
                Some(run) if run.end == page => run.end = page + 1,
                _ => runs.push(PageRun { first: page, end: page + 1, prot: Prot::NONE }),
            }
        }
        runs
    }

    /// Makes the bitmap, the first time a page is to be closed: a bit for each host page of the window,
    /// kept until [`Book::release`].
    pub fn closed_prepare(&mut self, w: &GuestWindow) -> Result<(), NoClosedBits> {
        if self.closed.is_some() {
            return Ok(());
        }
        if w.page_shift == 0 {
            return Err(NoClosedBits::NotOpened);
        }
        let count =
            usize::try_from((ADDRESS_SPACE >> w.page_shift).div_ceil(64)).map_err(|_| NoClosedBits::NoMemory)?;
        let mut words: Vec<AtomicU64> = Vec::new();
        words.try_reserve_exact(count).map_err(|_| NoClosedBits::NoMemory)?;
        words.resize_with(count, || AtomicU64::new(0));
        let bits = NonNull::from(Box::leak(Box::new(ClosedBits { words: words.into_boxed_slice() })));
        self.closed = Some(bits);
        w.closed.store(bits.as_ptr(), Ordering::Release);
        Ok(())
    }

    /// The pages of `[addr, addr + size)` -- whole host pages, inside the space, and not empty, which
    /// is the caller's to have checked.
    fn pages_of(w: &GuestWindow, addr: GuestAddr, size: u32) -> Option<Range<u64>> {
        let (lo, hi) = (addr.offset(), addr.offset() + u64::from(size));
        let whole = w.page_size.checked_sub(1).is_some_and(|mask| lo & mask == 0 && hi & mask == 0);
        (whole && size != 0 && hi <= ADDRESS_SPACE && w.page_shift != 0).then(|| lo >> w.page_shift..hi >> w.page_shift)
    }

    /// Marks `[addr, addr + size)` closed, after the host has been told: from here on the four
    /// questions say the pages are not there.
    pub fn closed_set(&mut self, w: &GuestWindow, addr: GuestAddr, size: u32) {
        let Some(bits) = self.closed else { return };
        let Some(pages) = Self::pages_of(w, addr, size) else { return };
        // SAFETY: made by `closed_prepare` from a leaked box and freed only by `release`, which takes
        // `&mut self` as this does.
        let bits = unsafe { bits.as_ref() };
        let (Ok(first32), Ok(last32)) = (u32::try_from(pages.start), u32::try_from(pages.end - 1)) else { return };
        // The bounds before the bits and the bits before the count, so that a reader who sees the
        // count sees everything it has to look at.
        if w.closed_count.load(Ordering::Relaxed) == 0 {
            w.closed_lo.store(first32, Ordering::Release);
            w.closed_hi.store(last32, Ordering::Release);
        } else {
            if first32 < w.closed_lo.load(Ordering::Relaxed) {
                w.closed_lo.store(first32, Ordering::Release);
            }
            if last32 > w.closed_hi.load(Ordering::Relaxed) {
                w.closed_hi.store(last32, Ordering::Release);
            }
        }
        let mut added = 0u32;
        for page in pages {
            let bit = 1u64 << (page & 63);
            let word = usize::try_from(page >> 6).ok().and_then(|i| bits.words.get(i));
            if word.is_some_and(|word| word.fetch_or(bit, Ordering::AcqRel) & bit == 0) {
                added += 1;
            }
        }
        w.closed_count.fetch_add(added, Ordering::AcqRel);
    }

    /// Marks `[addr, addr + size)` open again, after the host has been told.
    pub fn closed_clear(&mut self, w: &GuestWindow, addr: GuestAddr, size: u32) {
        let Some(bits) = self.closed else { return };
        let Some(pages) = Self::pages_of(w, addr, size) else { return };
        // SAFETY: as in `closed_set`.
        let bits = unsafe { bits.as_ref() };
        let mut removed = 0u32;
        for page in pages {
            let bit = 1u64 << (page & 63);
            let word = usize::try_from(page >> 6).ok().and_then(|i| bits.words.get(i));
            if word.is_some_and(|word| word.fetch_and(!bit, Ordering::AcqRel) & bit != 0) {
                removed += 1;
            }
        }
        w.closed_count.fetch_sub(removed, Ordering::AcqRel);
    }

    /// Every page open, as far as the bitmap goes: for a reset, which has blanked them with the rest.
    fn closed_forget(&mut self, w: &GuestWindow) {
        if let Some(bits) = self.closed
            && w.closed_count.load(Ordering::Acquire) != 0
        {
            // SAFETY: as in `closed_set`.
            let bits = unsafe { bits.as_ref() };
            let lo = w.closed_lo.load(Ordering::Relaxed) >> 6;
            let hi = w.closed_hi.load(Ordering::Relaxed) >> 6;
            for word in (lo..=hi).filter_map(|i| bits.words.get(usize::try_from(i).ok()?)) {
                word.store(0, Ordering::Release);
            }
        }
        w.closed_count.store(0, Ordering::Release);
    }

    /// The start of a reset: nothing is readable from here until [`Book::reset_end`], so that a reader
    /// who copies out of the window on `readable`'s word is not told yes about a page that is about to
    /// be blanked. The window's, and not a book's: it is one store.
    pub fn reset_begin(w: &GuestWindow) {
        w.readable.store(ptr::null_mut(), Ordering::SeqCst);
    }

    /// The end of a reset, once the caller has blanked everything outside the kept range: no region
    /// but `[keep_addr, keep_addr + keep_size)`, which is still committed and so still mapped as far
    /// as anything asking is concerned, and no page closed.
    pub fn reset_end(&mut self, w: &GuestWindow, keep_addr: GuestAddr, keep_size: u32) {
        self.regions.clear();
        self.closed_forget(w);
        if keep_size != 0 {
            self.regions.push(Region { addr: keep_addr, size: keep_size, prot: Prot::READ | Prot::WRITE });
        }
        self.rebuild(w);
    }

    /// Withdraws every table and frees it, and the bitmap with them.
    ///
    /// For when the space is given up and no reader is left anywhere, which is what the caller answers
    /// for: a reader that loaded a table's address before this and reads it after reads freed memory.
    pub fn release(&mut self, w: &GuestWindow) {
        w.readable.store(ptr::null_mut(), Ordering::SeqCst);
        self.regions.clear();
        self.closed_forget(w);
        w.closed.store(ptr::null_mut(), Ordering::Release);
        w.spans.store(ptr::null_mut(), Ordering::Release);
        w.writable.store(ptr::null_mut(), Ordering::Release);
        if let Some(bits) = self.closed.take() {
            // SAFETY: leaked from a box by `closed_prepare`, taken out of `self.closed` here so that it
            // is freed once, and withdrawn from the window above.
            drop(unsafe { Box::from_raw(bits.as_ptr()) });
        }
        for table in self.tables.drain(..) {
            // SAFETY: leaked from a box by `publish`, drained out of the list here so that it is freed
            // once, and no slot of the window names it any longer.
            drop(unsafe { Box::from_raw(table.as_ptr()) });
        }
    }
}

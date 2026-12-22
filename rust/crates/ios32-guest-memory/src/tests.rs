//! The ledger against a model that answers the way the definitions read: every question by a walk of
//! every region, every page's protection by a map of pages.

use std::collections::{BTreeMap, BTreeSet};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use super::*;

const RW: Prot = Prot::READ.union(Prot::WRITE);
const RX: Prot = Prot::READ.union(Prot::EXEC);

/// A window over no memory at all: nothing here follows a host pointer, so the base only has to be
/// something that is not null.
fn window(page_size: u64) -> (GuestWindow, Book) {
    let mut w = GuestWindow::reserved(ptr::without_provenance_mut(0x7_0000_0000), page_size);
    let book = Book::open(&mut w).expect("a page size a host has");
    (w, book)
}

fn at(addr: u64) -> GuestAddr {
    GuestAddr::new(u32::try_from(addr).expect("an address"))
}

/// The end of a run as the C ABI says it, for the tests that name one end.
trait End32 {
    fn end32(&self, a: u64) -> u32;
}

impl End32 for GuestWindow {
    fn end32(&self, a: u64) -> u32 {
        u32::try_from(end_of(self, a)).expect("an address")
    }
}

#[derive(Default)]
struct Model {
    regions: Vec<Region>,
    closed: BTreeSet<u64>,
    page: u64,
    /// Between the start of a reset and its end, when nothing is readable.
    resetting: bool,
}

impl Model {
    fn new(page: u64) -> Self {
        Self { page, ..Self::default() }
    }

    fn holds(r: &Region, a: u64) -> bool {
        a >= r.addr.offset() && a < r.addr.offset() + u64::from(r.size)
    }

    fn is_closed(&self, a: u64) -> bool {
        self.closed.contains(&(a / self.page))
    }

    fn is_mapped(&self, a: u64) -> bool {
        self.regions.iter().any(|r| Self::holds(r, a)) && !self.is_closed(a)
    }

    fn is_writable(&self, a: u64) -> bool {
        let prot = self.regions.iter().filter(|r| Self::holds(r, a)).fold(Prot::NONE, |p, r| p | r.prot);
        prot.contains(Prot::WRITE) && !self.is_closed(a)
    }

    /// The end of the run of regions `keep` lets through that `a` is in: rescanned until a pass stops
    /// extending it, which is what regionEnd was before it was a search.
    fn run_end(&self, a: u64, keep: impl Fn(Prot) -> bool) -> Option<u64> {
        let mut regions = self.regions.iter().filter(|r| keep(r.prot));
        let mut end = regions.find(|r| Self::holds(r, a)).map(|r| r.addr.offset() + u64::from(r.size))?;
        loop {
            let further = self
                .regions
                .iter()
                .filter(|r| keep(r.prot) && r.addr.offset() <= end)
                .map(|r| r.addr.offset() + u64::from(r.size))
                .max()
                .unwrap_or(end);
            if further <= end {
                return Some(end);
            }
            end = further;
        }
    }

    /// The start of that run, found the same way downwards.
    fn run_start(&self, a: u64, keep: impl Fn(Prot) -> bool) -> Option<u64> {
        let mut regions = self.regions.iter().filter(|r| keep(r.prot));
        let mut start = regions.find(|r| Self::holds(r, a)).map(|r| r.addr.offset())?;
        loop {
            let further = self
                .regions
                .iter()
                .filter(|r| keep(r.prot) && r.addr.offset() + u64::from(r.size) >= start)
                .map(|r| r.addr.offset())
                .min()
                .unwrap_or(start);
            if further >= start {
                return Some(start);
            }
            start = further;
        }
    }

    fn first_closed(&self, lo: u64, hi: u64) -> u64 {
        match self.closed.range(lo / self.page..).next() {
            Some(page) if page * self.page < hi => lo.max(page * self.page),
            _ => hi,
        }
    }

    fn region_end(&self, a: u64) -> u64 {
        let Some(end) = self.run_end(a, |_| true) else { return a };
        let stop = self.first_closed(a, end);
        if stop < end { stop } else { end.min(0xFFFF_FFFF) }
    }

    /// The runs of the regions `keep` lets through, each found from a region's own start.
    fn runs(&self, keep: impl Fn(Prot) -> bool + Copy) -> BTreeMap<u64, u64> {
        let kept = self.regions.iter().filter(|r| keep(r.prot));
        kept.filter_map(|r| Some((self.run_start(r.addr.offset(), keep)?, self.run_end(r.addr.offset(), keep)?)))
            .collect()
    }

    fn readable(&self, runs: &BTreeMap<u64, u64>, offset: u64, n: usize) -> bool {
        if self.resetting || offset >= ADDRESS_SPACE {
            return false;
        }
        // The last readable run that starts at or before the offset, whether or not the offset is in
        // it: the C++ asks only that the end of what is read is not past the run's.
        let Some((_, run_end)) = runs.range(..=offset).next_back() else { return false };
        let end = offset.wrapping_add(n as u64);
        if end > *run_end {
            return false;
        }
        end <= offset || self.first_closed(offset, end) >= end
    }

    fn pages(&self) -> BTreeMap<u64, Prot> {
        let mut pages = BTreeMap::new();
        for r in &self.regions {
            let end = r.addr.offset() + u64::from(r.size);
            for page in r.addr.offset() / self.page..end.div_ceil(self.page) {
                *pages.entry(page).or_insert(Prot::NONE) |= r.prot;
            }
        }
        pages
    }

    /// As commit walks its map: runs of consecutive pages with one protection.
    fn commit_runs(&self) -> Vec<PageRun> {
        let mut runs: Vec<PageRun> = Vec::new();
        for (page, prot) in self.pages() {
            match runs.last_mut() {
                Some(run) if run.end == page && run.prot == prot => run.end = page + 1,
                _ => runs.push(PageRun { first: page, end: page + 1, prot }),
            }
        }
        runs
    }
}

/// Every address worth asking about: each region's edges and each closed page's, a byte and a page
/// either side, and the ends of the space.
fn probes(m: &Model) -> Vec<u64> {
    let mut out = BTreeSet::from([0, 1, ADDRESS_SPACE - 1, ADDRESS_SPACE - m.page]);
    let mut around = |edge: u64| {
        for d in [0, 1, m.page - 1, m.page] {
            out.extend([edge.checked_sub(d), edge.checked_add(d)].into_iter().flatten().filter(|a| *a < ADDRESS_SPACE));
        }
    };
    for r in &m.regions {
        around(r.addr.offset());
        around(r.addr.offset() + u64::from(r.size));
    }
    for page in &m.closed {
        around(page * m.page);
        around((page + 1) * m.page);
    }
    out.into_iter().collect()
}

fn agree(w: &GuestWindow, book: &Book, m: &Model, extra: &[u64]) {
    let mut asked = probes(m);
    asked.extend_from_slice(extra);
    let readable = m.runs(|p| p.contains(Prot::READ));
    for a in asked {
        assert_eq!(w.is_mapped(at(a)), m.is_mapped(a), "is_mapped {a:#x}");
        assert_eq!(w.is_writable(at(a)), m.is_writable(a), "is_writable {a:#x}");
        assert_eq!(end_of(w, a), m.region_end(a), "region_end {a:#x}");
        // What the number the C ABI answers cannot say of the last address there is: in a run that
        // reaches the top, its end is that address too.
        let in_a_run = m.run_end(a, |_| true).is_some_and(|end| m.first_closed(a, end) > a);
        assert_eq!(w.region_end(at(a)).is_some(), in_a_run, "in a run {a:#x}");
        assert_eq!(w.is_closed(at(a)), m.is_closed(a), "is_closed {a:#x}");
        for n in [0usize, 1, 4, 8, m.page as usize, 1 << 20] {
            assert_eq!(w.readable(a, n), m.readable(&readable, a, n), "readable {a:#x} + {n:#x}");
        }
    }
    assert_eq!(book.commit_runs(w), m.commit_runs(), "commit runs");
    assert_eq!(book.committed_bytes(w), m.pages().len() as u64 * m.page, "committed bytes");
    assert_eq!(book.regions(), m.regions, "regions");
    assert_eq!(u64::from(w.closed_pages()), m.closed.len() as u64, "closed pages");
    let closed: Vec<u64> = book.closed_runs(w).iter().flat_map(|r| r.first..r.end).collect();
    assert_eq!(closed, m.closed.iter().copied().collect::<Vec<_>>(), "closed runs");
}

/// The end of the run `a` is in as the C ABI says it: `a` itself for no run, and the last address
/// there is for a run that reaches the top of the space.
fn end_of(w: &GuestWindow, a: u64) -> u64 {
    w.region_end(at(a)).map_or(a, |end| end.min(0xFFFF_FFFF))
}

fn map(w: &GuestWindow, book: &mut Book, m: &mut Model, addr: u32, size: u32, prot: Prot) -> MapOutcome {
    let outcome = book.map_range(w, GuestAddr::new(addr), size, prot);
    if let MapOutcome::Mapped { first, end } = outcome {
        m.regions.push(Region { addr: GuestAddr::new(addr), size, prot });
        assert_eq!(first, u64::from(addr) / m.page);
        assert_eq!(end, (u64::from(addr) + u64::from(size)).div_ceil(m.page));
    }
    outcome
}

fn close(w: &GuestWindow, book: &mut Book, m: &mut Model, addr: u32, size: u32) {
    assert_eq!(book.closed_prepare(w), Ok(()));
    book.closed_set(w, GuestAddr::new(addr), size);
    m.closed.extend(u64::from(addr) / m.page..(u64::from(addr) + u64::from(size)) / m.page);
}

fn open(w: &GuestWindow, book: &mut Book, m: &mut Model, addr: u32, size: u32) {
    book.closed_clear(w, GuestAddr::new(addr), size);
    for page in u64::from(addr) / m.page..(u64::from(addr) + u64::from(size)) / m.page {
        m.closed.remove(&page);
    }
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

#[test]
fn a_window_nothing_was_mapped_in_answers_no() {
    let unreserved = GuestWindow::unreserved();
    assert!(!unreserved.is_reserved());
    for w in [&unreserved, &window(0x4000).0] {
        for a in [0u32, 0x1000, 0x4000_0000, u32::MAX] {
            let a = GuestAddr::new(a);
            assert!(!w.is_mapped(a) && !w.is_writable(a) && !w.is_closed(a));
            assert_eq!(w.region_end(a), None);
            assert!(!w.readable(a.offset(), 0) && !w.readable(a.offset(), 4));
        }
        assert_eq!(w.closed_pages(), 0);
    }
}

#[test]
fn a_ledger_is_refused_for_a_page_no_host_has() {
    for (base, page) in [(0x7_0000_0000usize, 0u64), (0x7_0000_0000, 0x3000), (0x7_0000_0000, 0x800), (0, 0x4000)] {
        let mut w = GuestWindow::reserved(ptr::without_provenance_mut(base), page);
        assert!(Book::open(&mut w).is_none(), "{base:#x} {page:#x}");
    }
    let mut unreserved = GuestWindow::unreserved();
    let mut book = Book::default();
    assert_eq!(book.map_range(&unreserved, GuestAddr::new(0x1000), 0x1000, RW), MapOutcome::NotReserved);
    assert_eq!(book.closed_prepare(&unreserved), Err(NoClosedBits::NotOpened));
    assert!(Book::open(&mut unreserved).is_none());
}

#[test]
fn a_range_of_no_size_or_past_the_top_is_not_listed() {
    let (w, mut book) = window(0x4000);
    assert_eq!(book.map_range(&w, GuestAddr::new(0x1000), 0, RW), MapOutcome::Nothing);
    // Nought is checked before the top, as the C++ checks it.
    assert_eq!(book.map_range(&w, GuestAddr::new(u32::MAX), 0, RW), MapOutcome::Nothing);
    assert_eq!(book.map_range(&w, GuestAddr::new(0xFFFF_F000), 0x1001, RW), MapOutcome::Escapes);
    assert_eq!(book.map_range(&w, GuestAddr::new(1), u32::MAX, RW), MapOutcome::Mapped { first: 0, end: 0x4_0000 });
    assert!(book.regions().len() == 1 && !w.is_mapped(at(0)) && w.is_mapped(at(1)));
    book.release(&w);
}

#[test]
fn a_run_to_the_top_of_the_space_ends_at_the_last_address() {
    let (w, mut book) = window(0x4000);
    let mut m = Model::new(0x4000);
    map(&w, &mut book, &mut m, 0xFFFF_0000, 0x1_0000, RW);
    assert_eq!(w.end32(0xFFFF_0000), u32::MAX);
    assert_eq!(w.end32(0xFFFF_FFFF), u32::MAX);
    assert!(w.is_mapped(at(0xFFFF_FFFF)));
    // The whole of the last page can be read; one byte more cannot, and neither can anything at an
    // offset that is not in the space.
    assert!(w.readable(0xFFFF_C000, 0x4000) && !w.readable(0xFFFF_C000, 0x4001));
    assert!(!w.readable(ADDRESS_SPACE, 0) && !w.readable(u64::MAX, 1));
    agree(&w, &book, &m, &[]);
    book.release(&w);
}

#[test]
fn regions_that_overlap_touch_or_nest_are_one_run() {
    for page in [0x1000u64, 0x4000] {
        let (w, mut book) = window(page);
        let mut m = Model::new(page);
        // Text and data abutting inside one 16 KiB page; a region wholly inside another; two that
        // overlap; one a byte short of the next, which is a hole; and one of no access at all.
        map(&w, &mut book, &mut m, 0x0000, 0x1000, Prot::NONE);
        map(&w, &mut book, &mut m, 0x1000, 0x2800, RX);
        map(&w, &mut book, &mut m, 0x3800, 0x1800, RW);
        map(&w, &mut book, &mut m, 0x10_0000, 0x8_0000, RW);
        map(&w, &mut book, &mut m, 0x12_0000, 0x1000, Prot::READ);
        map(&w, &mut book, &mut m, 0x17_0000, 0x2_0000, Prot::READ);
        map(&w, &mut book, &mut m, 0x20_0000, 0x0FFF, RW);
        map(&w, &mut book, &mut m, 0x20_1000, 0x1000, RW);
        assert_eq!(w.end32(0), 0x5000);
        assert_eq!(w.end32(0x10_0000), 0x19_0000);
        assert_eq!(w.end32(0x20_0000), 0x20_0FFF);
        assert_eq!(w.end32(0x20_0FFF), 0x20_0FFF);
        // The null page is mapped and cannot be read; what abuts it can, from its own start.
        assert!(w.is_mapped(at(0)) && !w.readable(0, 1) && w.readable(0x1000, 0x4000));
        assert!(!w.readable(0xFFF, 2));
        // Read-only inside read-write is still writable: a page has what either asked for.
        assert!(w.is_writable(at(0x12_0000)) && !w.is_writable(at(0x18_0000)) && !w.is_writable(at(0x1000)));
        agree(&w, &book, &m, &[]);
        book.release(&w);
    }
}

#[test]
fn a_page_two_regions_share_is_committed_with_what_either_asked_for() {
    let (w, mut book) = window(0x4000);
    let mut m = Model::new(0x4000);
    map(&w, &mut book, &mut m, 0x1000, 0x6000, RX);
    map(&w, &mut book, &mut m, 0x7000, 0x9000, RW);
    map(&w, &mut book, &mut m, 0x4_0000, 0x4000, Prot::NONE);
    map(&w, &mut book, &mut m, 0x4_4000, 0x4000, Prot::NONE);
    map(&w, &mut book, &mut m, 0x8_0000, 1, Prot::from_bits(0x48));
    assert_eq!(
        book.commit_runs(&w),
        [
            PageRun { first: 0, end: 1, prot: RX },
            PageRun { first: 1, end: 2, prot: RX | RW },
            PageRun { first: 2, end: 4, prot: RW },
            PageRun { first: 0x10, end: 0x12, prot: Prot::NONE },
            PageRun { first: 0x20, end: 0x21, prot: Prot::from_bits(0x48) },
        ]
    );
    assert_eq!(book.committed_bytes(&w), 7 * 0x4000);
    agree(&w, &book, &m, &[]);
    book.release(&w);
}

#[test]
fn a_closed_page_is_not_there_and_ends_the_run_before_it() {
    let (w, mut book) = window(0x4000);
    let mut m = Model::new(0x4000);
    map(&w, &mut book, &mut m, 0x10_0000, 0x10_0000, RW);
    map(&w, &mut book, &mut m, 0x9000_0000, 0x2000_0000, RW);
    assert_eq!(book.closed_runs(&w), []);
    close(&w, &mut book, &mut m, 0x9010_0000, 0x4000);
    assert_eq!(w.closed_pages(), 1);
    assert!(w.is_closed(at(0x9010_0000)) && w.is_closed(at(0x9010_3FFF)) && !w.is_closed(at(0x9010_4000)));
    assert!(!w.is_mapped(at(0x9010_0000)) && !w.is_writable(at(0x9010_2000)));
    assert_eq!(w.end32(0x9010_0000), 0x9010_0000);
    assert_eq!(w.end32(0x9000_0000), 0x9010_0000);
    assert_eq!(w.end32(0x9010_4000), 0xB000_0000);
    assert!(w.readable(0x900F_FFFC, 4) && !w.readable(0x900F_FFFD, 4) && w.readable(0x9010_4000, 4));
    // A read of nothing is allowed even at a closed page's first byte, as the C++ allows it.
    assert!(w.readable(0x9010_0000, 0));
    // A region far below every closed page is asked nothing about them.
    assert_eq!(w.end32(0x10_0000), 0x20_0000);
    // Closed twice is closed once; a second range above and a third below move the bounds.
    close(&w, &mut book, &mut m, 0x9010_0000, 0x4000);
    assert_eq!(w.closed_pages(), 1);
    close(&w, &mut book, &mut m, 0xA000_0000, 0xC000);
    close(&w, &mut book, &mut m, 0x9000_0000, 0x4000);
    assert_eq!(w.closed_pages(), 5);
    assert!(!w.is_mapped(at(0x9000_0000)) && w.end32(0x9000_4000) == 0x9010_0000);
    assert_eq!(
        book.closed_runs(&w),
        [
            PageRun { first: 0x2_4000, end: 0x2_4001, prot: Prot::NONE },
            PageRun { first: 0x2_4040, end: 0x2_4041, prot: Prot::NONE },
            PageRun { first: 0x2_8000, end: 0x2_8003, prot: Prot::NONE },
        ]
    );
    agree(&w, &book, &m, &[]);
    // Opened in part, opened where nothing was closed, and opened whole.
    open(&w, &mut book, &mut m, 0xA000_4000, 0x4000);
    open(&w, &mut book, &mut m, 0x9100_0000, 0x8000);
    assert_eq!(w.closed_pages(), 4);
    assert!(w.is_mapped(at(0xA000_4000)) && w.end32(0xA000_4000) == 0xA000_8000);
    agree(&w, &book, &m, &[]);
    for (addr, size) in [(0x9000_0000u32, 0x4000u32), (0x9010_0000, 0x4000), (0xA000_0000, 0xC000)] {
        open(&w, &mut book, &mut m, addr, size);
    }
    assert_eq!(w.closed_pages(), 0);
    assert_eq!(w.end32(0x9000_0000), 0xB000_0000);
    agree(&w, &book, &m, &[]);
    book.release(&w);
}

#[test]
fn a_page_is_closed_at_the_edges_of_the_space_and_outside_every_region() {
    for page in [0x1000u32, 0x4000] {
        let (w, mut book) = window(u64::from(page));
        let mut m = Model::new(u64::from(page));
        map(&w, &mut book, &mut m, 0, page * 3, RW);
        map(&w, &mut book, &mut m, 0u32.wrapping_sub(page * 3), page * 3, RW);
        close(&w, &mut book, &mut m, 0, page);
        close(&w, &mut book, &mut m, 0u32.wrapping_sub(page), page);
        close(&w, &mut book, &mut m, 0x4000_0000, page * 2);
        assert_eq!(w.closed_pages(), 4);
        assert!(!w.is_mapped(at(0)) && w.is_mapped(at(u64::from(page))) && !w.is_mapped(at(0xFFFF_FFFF)));
        assert_eq!(w.end32(u64::from(page)), page * 3);
        assert_eq!(w.end32(u64::from(0u32.wrapping_sub(page * 3))), 0u32.wrapping_sub(page));
        agree(&w, &book, &m, &[0x4000_0000, 0x4000_0000 + u64::from(page)]);
        // What is not whole pages, is empty or runs past the top is the caller's to refuse, and
        // changes nothing here.
        book.closed_set(&w, GuestAddr::new(page / 2), page);
        book.closed_set(&w, GuestAddr::new(page), page / 2);
        book.closed_set(&w, GuestAddr::new(page), 0);
        book.closed_set(&w, GuestAddr::new(0u32.wrapping_sub(page)), page.wrapping_mul(2));
        book.closed_clear(&w, GuestAddr::new(page / 2), page);
        book.closed_clear(&w, GuestAddr::new(0u32.wrapping_sub(page)), page.wrapping_mul(2));
        assert_eq!(w.closed_pages(), 4);
        agree(&w, &book, &m, &[]);
        book.release(&w);
    }
}

#[test]
fn a_bitmap_that_was_never_made_closes_nothing() {
    let (w, mut book) = window(0x4000);
    book.map_range(&w, GuestAddr::new(0), 0x10_0000, RW);
    book.closed_set(&w, GuestAddr::new(0x4000), 0x4000);
    book.closed_clear(&w, GuestAddr::new(0x4000), 0x4000);
    assert!(w.closed_pages() == 0 && w.is_mapped(at(0x4000)) && book.closed_runs(&w).is_empty());
    book.release(&w);
}

#[test]
fn a_reset_leaves_the_kept_range_and_nothing_else() {
    let (w, mut book) = window(0x4000);
    let mut m = Model::new(0x4000);
    map(&w, &mut book, &mut m, 0x1000, 0x10_0000, RX);
    map(&w, &mut book, &mut m, 0x4000_0000, 0x100_0000, RW);
    close(&w, &mut book, &mut m, 0x4000_8000, 0x4000);
    // Between the two halves nothing is readable, and everything else answers as it did: only the
    // readable table is withdrawn first.
    Book::reset_begin(&w);
    m.resetting = true;
    assert!(!w.readable(0x1000, 4) && w.is_mapped(at(0x1000)) && w.is_writable(at(0x4000_0000)));
    assert_eq!(w.end32(0x1000), 0x10_1000);
    agree(&w, &book, &m, &[]);
    book.reset_end(&w, GuestAddr::new(0x4000_2000), 0x5000);
    m = Model::new(0x4000);
    m.regions.push(Region { addr: GuestAddr::new(0x4000_2000), size: 0x5000, prot: RW });
    assert_eq!(book.regions(), [Region { addr: GuestAddr::new(0x4000_2000), size: 0x5000, prot: RW }]);
    assert_eq!(book.commit_runs(&w), [PageRun { first: 0x1_0000, end: 0x1_0002, prot: RW }]);
    assert!(w.closed_pages() == 0 && !w.is_closed(at(0x4000_8000)));
    assert!(!w.is_mapped(at(0x1000)) && !w.is_mapped(at(0x4000_1FFF)) && w.is_mapped(at(0x4000_2000)));
    assert!(w.readable(0x4000_2000, 0x5000) && !w.readable(0x4000_2000, 0x5001));
    agree(&w, &book, &m, &[0x1000, 0x4000_8000]);
    // The bitmap is still the book's and still works, and a reset that keeps nothing leaves nothing.
    close(&w, &mut book, &mut m, 0x4000_4000, 0x4000);
    assert_eq!(w.end32(0x4000_2000), 0x4000_4000);
    agree(&w, &book, &m, &[]);
    Book::reset_begin(&w);
    book.reset_end(&w, GuestAddr::new(0x4000_2000), 0);
    m = Model::new(0x4000);
    assert!(book.regions().is_empty() && book.commit_runs(&w).is_empty() && w.closed_pages() == 0);
    assert!(!w.is_mapped(at(0x4000_2000)) && !w.readable(0x4000_2000, 0));
    agree(&w, &book, &m, &[0x4000_2000, 0x4000_4000]);
    // And the window is mapped in again afterwards.
    map(&w, &mut book, &mut m, 0x2000, 0x2000, RW);
    agree(&w, &book, &m, &[]);
    book.release(&w);
}

#[test]
fn a_kept_range_that_runs_past_the_top_is_kept_as_asked() {
    // Nothing checks what reset is asked to keep, here as in the C++: the run ends past the space, and
    // the end of it reads as the last address there is.
    let (w, mut book) = window(0x4000);
    Book::reset_begin(&w);
    book.reset_end(&w, GuestAddr::new(0xFFFF_8000), 0x1_0000);
    assert_eq!(w.end32(0xFFFF_8000), u32::MAX);
    assert!(w.readable(0xFFFF_FFFC, 8));
    assert_eq!(book.commit_runs(&w), [PageRun { first: 0x3_FFFE, end: 0x4_0002, prot: RW }]);
    book.release(&w);
}

#[test]
fn a_length_that_wraps_the_sum_is_answered_as_the_cxx_answers_it() {
    let (w, mut book) = window(0x4000);
    book.map_range(&w, GuestAddr::new(0x10_0000), 0x10_0000, RW);
    // offset + n wraps to below the run's end, and is taken for a read that fits.
    assert!(w.readable(0x10_0000, usize::MAX));
    assert!(w.readable(0x10_0000, 0usize.wrapping_sub(0x10_0000)));
    assert!(!w.readable(0x10_0000, usize::MAX / 2));
    // And an offset past its run with nothing asked for is inside it by the same test.
    assert!(w.readable(0x20_0000, 0) && !w.readable(0x20_0001, 0));
    assert_eq!(book.closed_prepare(&w), Ok(()));
    book.closed_set(&w, GuestAddr::new(0x10_4000), 0x4000);
    assert!(w.readable(0x10_0000, usize::MAX) && !w.readable(0x10_0000, 0x4001));
    book.release(&w);
}

#[test]
fn a_released_window_answers_no_and_is_opened_again() {
    let (mut w, mut book) = window(0x4000);
    book.map_range(&w, GuestAddr::new(0x1000), 0x1000, RW);
    assert_eq!(book.closed_prepare(&w), Ok(()));
    book.closed_set(&w, GuestAddr::new(0x4000), 0x4000);
    book.release(&w);
    assert!(!w.is_mapped(at(0x1000)) && !w.is_writable(at(0x1000)) && !w.readable(0x1000, 1));
    assert!(w.closed_pages() == 0 && !w.is_closed(at(0x4000)) && book.regions().is_empty());
    // Released twice is released once.
    book.release(&w);
    let mut book = Book::open(&mut w).expect("the same window");
    book.map_range(&w, GuestAddr::new(0x4000), 0x4000, RW);
    assert!(w.is_mapped(at(0x4000)) && !w.is_closed(at(0x4000)));
    book.release(&w);
}

#[test]
fn a_long_table_is_searched_as_a_short_one_is_counted() {
    // More spans than are counted through, so that the halving runs: every other page of a few
    // hundred, asked at every edge.
    for count in [1u32, 2, 15, 16, 17, 31, 32, 33, 64, 65, 300] {
        let (w, mut book) = window(0x1000);
        let mut m = Model::new(0x1000);
        for i in 0..count {
            map(&w, &mut book, &mut m, 0x10_0000 + i * 0x2000, 0x1000, if i % 3 == 0 { Prot::READ } else { RW });
        }
        agree(&w, &book, &m, &[]);
        book.release(&w);
    }
}

#[test]
fn layouts_made_at_random_agree_with_the_model() {
    let mut rng = Rng(0x9E37_79B9_7F4A_7C15);
    for round in 0..400 {
        let page = if round % 2 == 0 { 0x4000u64 } else { 0x1000 };
        let (w, mut book) = window(page);
        let mut m = Model::new(page);
        // Regions on a grid a quarter of a page wide, so that they share pages, touch and nest often.
        let grid = page / 4;
        let slots = 96;
        let base = match round % 4 {
            0 => 0,
            1 => ADDRESS_SPACE - slots * grid,
            _ => 0x4000_0000,
        };
        for _ in 0..1 + rng.below(40) {
            match rng.below(10) {
                0..=5 => {
                    let lo = rng.below(slots);
                    let len = 1 + rng.below((slots - lo).min(24));
                    let (addr, size) = (base + lo * grid, len * grid - rng.below(2) * rng.below(grid));
                    let prot = [Prot::NONE, Prot::READ, RW, RX, Prot::WRITE][rng.below(5) as usize];
                    map(&w, &mut book, &mut m, at(addr).get(), size as u32, prot);
                }
                6 | 7 => {
                    let lo = rng.below(slots / 4);
                    let len = 1 + rng.below((slots / 4 - lo).min(3));
                    close(&w, &mut book, &mut m, at(base + lo * page).get(), (len * page) as u32);
                }
                8 => {
                    let lo = rng.below(slots / 4);
                    let len = 1 + rng.below((slots / 4 - lo).min(6));
                    open(&w, &mut book, &mut m, at(base + lo * page).get(), (len * page) as u32);
                }
                _ => {
                    Book::reset_begin(&w);
                    let keep = rng.below(3) != 0;
                    let lo = rng.below(slots - 8);
                    let (addr, size) = if keep { (at(base + lo * grid).get(), (8 * grid) as u32) } else { (0, 0) };
                    book.reset_end(&w, GuestAddr::new(addr), size);
                    m = Model::new(page);
                    if keep {
                        m.regions.push(Region { addr: GuestAddr::new(addr), size, prot: RW });
                    }
                }
            }
        }
        let extra: Vec<u64> = (0..64).map(|_| (base + rng.below(slots * grid + page)).min(ADDRESS_SPACE - 1)).collect();
        agree(&w, &book, &m, &extra);
        book.release(&w);
    }
}

/// A window shared with threads that only ask.
struct Shared(GuestWindow);

// SAFETY: the base pointer is the one thing in a window that is not already an atomic, and nothing in
// this test follows it or writes it while the readers run.
unsafe impl Sync for Shared {}

impl Shared {
    fn window(&self) -> &GuestWindow {
        &self.0
    }
}

#[test]
fn a_reader_beside_a_writer_sees_one_table_or_the_next() {
    let (w, mut book) = window(0x4000);
    let shared = Shared(w);
    let done = AtomicBool::new(false);
    book.map_range(&shared.0, GuestAddr::new(0x10_0000), 0x1_0000, RW);
    thread::scope(|s| {
        for _ in 0..3 {
            s.spawn(|| {
                let w = shared.window();
                let mut last = 0;
                while !done.load(Ordering::Relaxed) {
                    // Regions are only added, each abutting the last: the run only ever grows, and
                    // every address below an end once seen stays mapped.
                    let end = w.end32(0x10_0000);
                    assert!(end >= last && end >= 0x11_0000, "{end:#x} after {last:#x}");
                    assert!(w.is_mapped(at(u64::from(end) - 1)) && w.is_writable(at(0x10_0000)));
                    assert!(w.readable(0x10_0000, 0x1_0000));
                    last = end;
                }
            });
        }
        for i in 1..400u32 {
            book.map_range(&shared.0, GuestAddr::new(0x10_0000 + i * 0x1_0000), 0x1_0000, RW);
        }
        done.store(true, Ordering::Relaxed);
    });
    assert_eq!(shared.0.end32(0x10_0000), 0x10_0000 + 400 * 0x1_0000);
    book.release(&shared.0);
}

#[test]
fn a_host_pointer_is_the_base_moved_and_keeps_its_provenance() {
    // A window over real bytes, small: the pointer `host` makes is good for a load because it was
    // derived from the base, which is the whole of what it may touch.
    let mut bytes = vec![0u8; 64];
    bytes[40] = 0xA5;
    let w = GuestWindow::reserved(bytes.as_mut_ptr(), 0x4000);
    let p = w.host(GuestAddr::new(40));
    assert_eq!(p.addr(), bytes.as_ptr().addr() + 40);
    // SAFETY: `p` is `bytes`' own pointer moved forty bytes into its sixty-four, and nothing else
    // reads or writes the vector here.
    assert_eq!(unsafe { p.read() }, 0xA5);
    assert_eq!(GuestAddr::new(u32::MAX).wrapping_add(2).get(), 1);
    assert_eq!(GuestAddr::from(7).offset(), 7);
}

#[test]
fn the_window_is_laid_out_as_the_header_says() {
    assert_eq!(std::mem::offset_of!(GuestWindow, base), 0);
    assert_eq!(std::mem::offset_of!(GuestWindow, page_size), 8);
    assert_eq!(std::mem::offset_of!(GuestWindow, page_shift), 16);
    assert_eq!(std::mem::offset_of!(GuestWindow, closed_count), 20);
    assert_eq!(std::mem::offset_of!(GuestWindow, closed_lo), 24);
    assert_eq!(std::mem::offset_of!(GuestWindow, closed_hi), 28);
    assert_eq!(std::mem::offset_of!(GuestWindow, spans), 32);
    assert_eq!(std::mem::offset_of!(GuestWindow, readable), 40);
    assert_eq!(std::mem::offset_of!(GuestWindow, writable), 48);
    assert_eq!(std::mem::offset_of!(GuestWindow, closed), 56);
    assert_eq!(size_of::<GuestWindow>(), 64);
    assert_eq!((size_of::<Region>(), size_of::<PageRun>(), size_of::<Span>()), (12, 24, 16));
}

#[test]
fn a_protection_keeps_every_bit_it_was_asked_for() {
    assert_eq!((Prot::NONE.bits(), Prot::READ.bits(), Prot::WRITE.bits(), Prot::EXEC.bits()), (0, 1, 2, 4));
    assert_eq!((RW.bits(), RX.bits(), (RW | RX).bits()), (3, 5, 7));
    assert!(RW.contains(Prot::READ) && RW.contains(Prot::WRITE) && !RW.contains(Prot::EXEC));
    assert!(RW.contains(Prot::NONE) && !Prot::READ.contains(RW) && Prot::default() == Prot::NONE);
    // A bit that is none of the three is kept, the sign bit too, and a bit there is not is none.
    let odd = Prot::from_bits(0x48 | i32::MIN);
    assert_eq!(odd.bits(), 0x48 | i32::MIN);
    let bits: Vec<u32> =
        (0..Prot::BITS + 8).filter(|n| odd.contains(Prot::bit(*n)) && Prot::bit(*n) != Prot::NONE).collect();
    assert_eq!(bits, [3, 6, 31]);
    assert_eq!((Prot::bit(31).bits(), Prot::bit(32), Prot::bit(u32::MAX)), (i32::MIN, Prot::NONE, Prot::NONE));
    let mut all = Prot::NONE;
    all |= odd;
    all |= RX;
    assert_eq!(format!("{all:?}"), format!("Prot({:#x})", 0x4d | i32::MIN));
}

//! The window as its readers see it: what the C++ embeds, and the questions asked of it with no lock.

use std::ptr;
use std::sync::atomic::{AtomicPtr, AtomicU32, AtomicU64, Ordering};

use crate::{ADDRESS_SPACE, GuestAddr};

/// A run of regions with no hole in it: `[lo, hi)`, as offsets into the window. `hi` is a 64-bit
/// number because a region may end at the top of the space, which no 32-bit one can say.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Span {
    pub lo: u64,
    pub hi: u64,
}

/// One published table: the spans of some of the regions, sorted, disjoint and never abutting.
///
/// Made whole and never changed afterwards. A reader that loaded the pointer a moment before the next
/// table was published goes on reading this one, which the [`Book`](crate::Book) keeps until it is
/// released.
///
/// The starts and the ends are kept apart, because a question compares its address with every start
/// near it and reads one end: the starts lie side by side, to be compared several at a time, and are
/// followed by `u64::MAX` -- which no address is at or after -- up to a multiple of [`LANES`], so that
/// the comparing never has an odd one left over.
pub(crate) struct SpanTable {
    starts: Box<[u64]>,
    ends: Box<[u64]>,
}

/// How many starts are compared at a time, as the compiler turns the count below into vector code.
const LANES: usize = 4;

impl SpanTable {
    /// A table of `spans`, which are sorted, disjoint and never abutting.
    pub(crate) fn new(spans: &[Span]) -> Self {
        let mut starts: Vec<u64> = spans.iter().map(|s| s.lo).collect();
        starts.resize(spans.len().next_multiple_of(LANES), u64::MAX);
        Self { starts: starts.into_boxed_slice(), ends: spans.iter().map(|s| s.hi).collect() }
    }
}

/// A bit for each host page of the window: set while the guest has the page closed.
pub(crate) struct ClosedBits {
    pub(crate) words: Box<[AtomicU64]>,
}

/// The window, as `ios32::GuestMemory` embeds it: `Ios32GuestWindow` in `core/include/ios32/rust/guest_memory.h`.
///
/// `base` is first, so that it is at offset nought of the C++ object and a guest load compiled there is
/// one add to a word loaded from the object's own address. `base` and `page_size` are the C++'s: it
/// writes them when it reserves the space and when it gives it up, with no reader anywhere. Everything
/// after them is written here, by a [`Book`](crate::Book), and read here.
#[repr(C)]
pub struct GuestWindow {
    pub(crate) base: *mut u8,
    pub(crate) page_size: u64,
    pub(crate) page_shift: u32,
    /// How many pages are closed. The questions ask this one word first, and it is nought for every
    /// guest that closed nothing.
    pub(crate) closed_count: AtomicU32,
    /// The lowest and the highest page a set bit can be at, so that a reader looking for the first
    /// closed page of a long span looks at a word or two.
    pub(crate) closed_lo: AtomicU32,
    pub(crate) closed_hi: AtomicU32,
    /// Every region; the readable ones; the writable ones.
    pub(crate) spans: AtomicPtr<SpanTable>,
    pub(crate) readable: AtomicPtr<SpanTable>,
    pub(crate) writable: AtomicPtr<SpanTable>,
    pub(crate) closed: AtomicPtr<ClosedBits>,
}

/// Tables this long or shorter are counted through rather than halved: a session's window has about a
/// dozen spans, and a count with no branch in it is cheaper there than a search whose every step is a
/// guess the processor gets wrong half the time.
const COUNTED: usize = 16;

/// The last span that starts at or before `a`, which is the only one that can hold it: the spans are
/// disjoint and separated by real holes. `std::upper_bound` and a step back, in the C++.
#[inline]
fn last_at_or_before(spans: &SpanTable, a: u64) -> Option<Span> {
    let mut rest = &*spans.starts;
    let mut before = 0usize;
    while rest.len() > COUNTED {
        let (left, right) = rest.split_at(rest.len() / 2);
        // Once a right half has been taken its first span starts at or before `a`, and every half
        // taken after it begins with that span or with a later one that does.
        if right.first().is_some_and(|lo| *lo <= a) {
            before += left.len();
            rest = right;
        } else {
            rest = left;
        }
    }
    // The starts are sorted, so those at or before `a` are a prefix and this is its length.
    let n = before + rest.iter().filter(|lo| **lo <= a).count();
    let i = n.checked_sub(1)?;
    Some(Span { lo: *spans.starts.get(i)?, hi: *spans.ends.get(i)? })
}

impl GuestWindow {
    /// A window nothing is reserved for: every question answers no.
    pub const fn unreserved() -> Self {
        Self {
            base: ptr::null_mut(),
            page_size: 0,
            page_shift: 0,
            closed_count: AtomicU32::new(0),
            closed_lo: AtomicU32::new(0),
            closed_hi: AtomicU32::new(0),
            spans: AtomicPtr::new(ptr::null_mut()),
            readable: AtomicPtr::new(ptr::null_mut()),
            writable: AtomicPtr::new(ptr::null_mut()),
            closed: AtomicPtr::new(ptr::null_mut()),
        }
    }

    /// A window over the reservation at `base`, whose host pages are `page_size` bytes. The C++ fills
    /// the two fields in itself; this is for whoever makes a window on this side.
    pub const fn reserved(base: *mut u8, page_size: u64) -> Self {
        let mut w = Self::unreserved();
        w.base = base;
        w.page_size = page_size;
        w
    }

    /// Whether a space is reserved for the window.
    pub fn is_reserved(&self) -> bool {
        !self.base.is_null()
    }

    /// The host's page: what two guest ranges can share in, and what is closed and opened.
    pub fn page_size(&self) -> u64 {
        self.page_size
    }

    /// The host's address of a guest's, by the window's own pointer moved to it.
    ///
    /// The pointer made has the provenance of `base` -- the whole reservation -- and no integer is
    /// turned into a pointer to make it. It is not dereferenced here: whether a load through it faults
    /// is the question the rest of this type answers.
    #[inline]
    pub fn host(&self, addr: GuestAddr) -> *mut u8 {
        self.base.with_addr(self.base.addr().wrapping_add(addr.get() as usize))
    }

    #[inline]
    fn table(slot: &AtomicPtr<SpanTable>) -> Option<&SpanTable> {
        // Acquire, paired with the release in `Book::publish`: the spans have to be visible to a
        // reader that has just seen the pointer.
        let table = slot.load(Ordering::Acquire);
        // SAFETY: a pointer that is not null was published by `Book::publish` after the table was
        // whole, and the table is neither changed nor freed until `Book::release`, which is called
        // when no reader is left -- the contract `GuestMemory::release` has always had. Null is the
        // slot's other value, and `as_ref` answers `None` for it.
        unsafe { table.as_ref() }
    }

    #[inline]
    fn bits(&self) -> Option<&ClosedBits> {
        let bits = self.closed.load(Ordering::Acquire);
        // SAFETY: a pointer that is not null was published by `Book::closed_prepare` after every word
        // was zeroed, and is freed only by `Book::release`, when no reader is left.
        unsafe { bits.as_ref() }
    }

    #[inline]
    fn any_closed(&self) -> bool {
        self.closed_count.load(Ordering::Relaxed) != 0
    }

    #[inline]
    pub(crate) fn page_closed(&self, page: u64) -> bool {
        let Some(bits) = self.bits() else { return false };
        let Some(word) = usize::try_from(page >> 6).ok().and_then(|i| bits.words.get(i)) else { return false };
        (word.load(Ordering::Acquire) >> (page & 63)) & 1 != 0
    }

    /// The first closed address in `[lo, hi)`, or `hi`.
    fn first_closed(&self, lo: u64, hi: u64) -> u64 {
        let Some(bits) = self.bits() else { return hi };
        if lo >= hi {
            return hi;
        }
        let shift = self.page_shift;
        let mut page = (lo >> shift).max(u64::from(self.closed_lo.load(Ordering::Acquire)));
        // Wrapping, as the C++'s unsigned sum does: `readable` passes on an end that has itself wrapped.
        let last = hi.wrapping_add(self.page_size.wrapping_sub(1)) >> shift;
        let end = last.min(u64::from(self.closed_hi.load(Ordering::Acquire)) + 1);
        while page < end {
            let Some(word) = usize::try_from(page >> 6).ok().and_then(|i| bits.words.get(i)) else { break };
            let word = word.load(Ordering::Acquire) >> (page & 63);
            if word != 0 {
                page += u64::from(word.trailing_zeros());
                if page >= end {
                    break;
                }
                return lo.max(page << shift);
            }
            page = (page | 63) + 1;
        }
        hi
    }

    /// Whether `addr` is in a region, and in no page the guest has closed.
    ///
    /// Every guest-to-guest send asks this of its receiver, two or three times.
    #[inline]
    pub fn is_mapped(&self, addr: GuestAddr) -> bool {
        let a = addr.offset();
        let Some(spans) = Self::table(&self.spans) else { return false };
        let Some(span) = last_at_or_before(spans, a) else { return false };
        if a >= span.hi {
            return false;
        }
        if self.any_closed() {
            return !self.page_closed(a >> self.page_shift);
        }
        true
    }

    /// Whether a write to `addr` would land somewhere the guest may write: in a region that asked for
    /// it, the way the protections themselves are unioned, and in no closed page.
    #[inline]
    pub fn is_writable(&self, addr: GuestAddr) -> bool {
        let a = addr.offset();
        let Some(spans) = Self::table(&self.writable) else { return false };
        let Some(span) = last_at_or_before(spans, a) else { return false };
        if a >= span.hi {
            return false;
        }
        if self.any_closed() {
            return !self.page_closed(a >> self.page_shift);
        }
        true
    }

    /// The end of the run of regions `addr` is in, as an offset into the window, or None if it is in
    /// none. Regions that abut count as one; a page the guest has closed ends the run before it, and
    /// an address inside one is in no run at all. A run that reaches the top of the space ends there,
    /// at 2^32, which is why the end is an offset and not an address.
    #[inline]
    pub fn region_end(&self, addr: GuestAddr) -> Option<u64> {
        let a = addr.offset();
        let span = last_at_or_before(Self::table(&self.spans)?, a)?;
        if a >= span.hi {
            return None;
        }
        if self.any_closed() {
            let stop = self.first_closed(a, span.hi);
            return (stop > a).then_some(stop);
        }
        Some(span.hi)
    }

    /// Whether `[offset, offset + n)` of the window lies inside one run of regions the guest may read,
    /// with no closed page in it -- and so can be copied out with a plain load.
    ///
    /// No for what was opened unlisted, and for everything while a reset is taking the window apart.
    /// The sum wraps as the C++'s does.
    #[inline]
    pub fn readable(&self, offset: u64, n: usize) -> bool {
        let Some(spans) = Self::table(&self.readable) else { return false };
        if offset >= ADDRESS_SPACE {
            return false;
        }
        let Some(span) = last_at_or_before(spans, offset) else { return false };
        let end = offset.wrapping_add(n as u64);
        if end > span.hi {
            return false;
        }
        if self.any_closed() {
            return self.first_closed(offset, end) >= end;
        }
        true
    }

    /// Whether `addr` is in a page the guest has closed.
    #[inline]
    pub fn is_closed(&self, addr: GuestAddr) -> bool {
        self.closed_count.load(Ordering::Acquire) != 0 && self.page_closed(addr.offset() >> self.page_shift)
    }

    /// Host pages closed and not opened since.
    pub fn closed_pages(&self) -> u32 {
        self.closed_count.load(Ordering::Acquire)
    }
}

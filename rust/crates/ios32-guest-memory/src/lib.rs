//! The guest's 32-bit address space: what is mapped in it, and the questions asked of that.
//!
//! The space is one 4 GiB reservation of the host's, made and protected by the C++ that embeds a
//! [`GuestWindow`] as the first thing in `ios32::GuestMemory`; nothing here calls the system. What is
//! here is the bookkeeping of `core/src/guest_memory.cpp` moved: the list of regions ([`Book`]), the
//! tables of spans made from it and published whole, the bitmap of pages a guest has closed, the
//! protections a commit applies, and the four questions bridge code asks before it follows a guest
//! pointer -- [`GuestWindow::is_mapped`], [`GuestWindow::is_writable`], [`GuestWindow::region_end`] and
//! [`GuestWindow::readable`] -- which are answered from any thread with no lock.
//!
//! It answers what that code answers, address for address, where the C++ is wrong as well as where it
//! is right; `m32run --guest-memory-diff` holds the two to each other. What is known to be wrong is listed in
//! `docs/architecture.md` and is put right in changes of its own.
//!
//! A guest address is a [`GuestAddr`] and never a pointer. The one way from an address to a host
//! pointer is [`GuestWindow::host`], which derives it from the reservation's base, so that every
//! pointer into the window has the provenance of the window and no integer is ever turned into one.
//!
//! No dependency. `unsafe` is the reading of a published table, the freeing of one, and nothing else.

#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]

mod book;
mod window;

#[cfg(test)]
mod tests;

pub use book::{Book, MapOutcome, NoClosedBits, PageRun, Region};
pub use window::{GuestWindow, Span};

/// The size of the guest's address space, which is the size of the reservation.
pub const ADDRESS_SPACE: u64 = 1 << 32;

/// A region's protection, as `ios32::GuestProt` has it: any of [`Prot::READ`], [`Prot::WRITE`] and
/// [`Prot::EXEC`], or none.
///
/// All thirty-two bits are kept as they were asked. A bit that is none of the three means nothing
/// here, and is unioned over a page with the rest and handed back for the page as the C++ ledger
/// hands it back: what the host makes of it is the caller's.
#[repr(transparent)]
#[derive(Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct Prot(i32);

impl Prot {
    pub const NONE: Prot = Prot(0);
    pub const READ: Prot = Prot(1);
    pub const WRITE: Prot = Prot(2);
    pub const EXEC: Prot = Prot(4);

    /// How many bits a protection has, asked for or not.
    pub const BITS: u32 = i32::BITS;

    pub const fn from_bits(bits: i32) -> Self {
        Self(bits)
    }

    pub const fn bits(self) -> i32 {
        self.0
    }

    /// The protection that is bit `n` and nothing else; none for a bit there is not.
    pub const fn bit(n: u32) -> Self {
        if n < Self::BITS { Self(1 << n) } else { Self::NONE }
    }

    /// Whether everything `other` asks for is asked for here.
    pub const fn contains(self, other: Prot) -> bool {
        self.0 & other.0 == other.0
    }

    #[must_use]
    pub const fn union(self, other: Prot) -> Prot {
        Prot(self.0 | other.0)
    }
}

impl std::ops::BitOr for Prot {
    type Output = Prot;

    fn bitor(self, other: Prot) -> Prot {
        self.union(other)
    }
}

impl std::ops::BitOrAssign for Prot {
    fn bitor_assign(&mut self, other: Prot) {
        *self = self.union(other);
    }
}

impl std::fmt::Debug for Prot {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Prot({:#x})", self.0)
    }
}

/// An address in the guest's space.
///
/// Thirty-two bits, and an integer through and through: it has no provenance, it cannot be
/// dereferenced, and arithmetic on it wraps the way the guest's own does. [`GuestWindow::host`] is what
/// makes a pointer of one.
#[repr(transparent)]
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug, Default)]
pub struct GuestAddr(u32);

impl GuestAddr {
    pub const fn new(addr: u32) -> Self {
        Self(addr)
    }

    pub const fn get(self) -> u32 {
        self.0
    }

    /// The address as an offset into the window, where the sum of an address and a size does not wrap.
    pub const fn offset(self) -> u64 {
        self.0 as u64
    }

    /// `n` bytes on, wrapping at the top of the space as a guest's pointer arithmetic does.
    #[must_use]
    pub const fn wrapping_add(self, n: u32) -> Self {
        Self(self.0.wrapping_add(n))
    }
}

impl From<u32> for GuestAddr {
    fn from(addr: u32) -> Self {
        Self(addr)
    }
}

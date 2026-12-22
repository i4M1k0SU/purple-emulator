//! Where the guest's core registers live while blocks run: each in a host register of its own,
//! the same one in every block ([`HOMES`]).
//!
//! A block used to load a guest register the first time it read it and write it back at its
//! end if it had changed it, into whichever host register came next. That kept a block to
//! what it touched, and made the two ends of every block a store and a load of what the next
//! block would read again -- most of what a block entered by a link from another cost beside
//! its records. So the whole register file is carried from block to block instead: the loop's
//! entry into a block loads all fifteen into their homes, a block goes on into the next with
//! them there, and the way back to the loop stores all fifteen (`crate::emit`). In between, the
//! state's registers are whatever the last way back to the loop left, and the host's are the
//! guest's: what a fault in a block is put back from is every home, whatever block it is in
//! and whoever came there.
//!
//! Fifteen homes are more than the twelve registers the host gives a function for nothing, so
//! the last three are callee-saved ones, which the loop's entry pushes and the way back pops:
//! once a run of blocks and not once a block.

use crate::a64::X;
use crate::emit::Refused;

/// A guest core register a block keeps in a host register: r0 to r14. The pc is not one -- by
/// the time a record is emitted it is a branch or a constant -- and cannot be made into one.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Guest(u8);

impl Guest {
    pub const SP: Guest = Guest(13);
    pub const LR: Guest = Guest(14);
    /// How many there are.
    pub const COUNT: usize = 15;

    /// The register a record names by `number`, or `None` for the pc and for a number that is no
    /// register's.
    pub const fn new(number: u8) -> Option<Guest> {
        if (number as usize) < Guest::COUNT { Some(Guest(number)) } else { None }
    }

    pub const fn number(self) -> u8 {
        self.0
    }

    /// All fifteen, in order.
    pub fn all() -> impl Iterator<Item = Guest> {
        (0..Guest::COUNT as u8).map(Guest)
    }
}

/// The host register each guest register lives in, by its number. x6 to x17 are caller-saved and
/// free; x19 to x21 are callee-saved, pushed and popped with x22 (see [`SAVED`]). x0 to x5 are
/// the state, what is left of the slice, the guest window's base and the three a block computes
/// in; x18 is the platform's, x29 the frame pointer and x30 the return address to the loop, which
/// no block changes.
///
/// In pairs of two neighbours, as the state has them: the loop's entry loads them and the way
/// back stores them a pair to a word ([`crate::a64::A64::LoadRegPair`]), and r14 alone.
pub const HOMES: [X; Guest::COUNT] = {
    const fn x(n: u8) -> X {
        X::pool(n)
    }
    [x(6), x(7), x(8), x(9), x(10), x(11), x(12), x(13), x(14), x(15), x(16), x(17), x(19), x(20), x(21)]
};

/// The callee-saved registers a run of blocks uses, as the loop's entry pushes them, a pair at a
/// time: the last three homes, and x22, which a way out by a register's value computes in where
/// it asks the table of arrivals ([`X::P0`]).
pub const SAVED: [X; 4] = [X::pool(19), X::pool(20), X::pool(21), X::P0];

/// Every guest register, a bit a register, as [`crate::AccessLine::written`] has them: what a
/// fault anywhere in a block puts back from the host's registers.
pub const ALL: u16 = (1 << Guest::COUNT) - 1;

/// Where each guest register is for a block: its home. A value with nothing in it, `Copy`, which
/// a JIT keeps beside a block for a fault in it, as it kept which host register each guest
/// register had been handed while that differed from block to block.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Homes;

impl Homes {
    /// The host register a record's register lives in: an error for the pc, which is no
    /// register's.
    pub fn of(number: u8) -> Result<X, Refused> {
        let guest = Guest::new(number).ok_or(Refused::Pc)?;
        Ok(Homes.home(guest))
    }

    /// The host register `guest` lives in. (A guest register is one of the fifteen, so the zero
    /// register is never answered.)
    pub fn home(self, guest: Guest) -> X {
        HOMES.get(usize::from(guest.0)).copied().unwrap_or(X::ZR)
    }

    /// The registers that are in their homes and nowhere else, a bit a register: all of them.
    pub const fn written(self) -> u16 {
        ALL
    }
}

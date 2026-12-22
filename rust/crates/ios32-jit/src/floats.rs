//! The float cache: which host vector register holds the value of a guest float register for
//! the length of a block, so that a record reads what the record before it wrote without going
//! through the state.
//!
//! The guest's float registers stay in the state: every record that writes one stores it
//! there, as it did before there was a cache. What the cache adds is that the register the
//! value was in is kept, and named: the next record that reads it takes the register and no
//! load. So the state holds every float register's value wherever a block is -- at a fault, at
//! a way out, at the end of a turn -- and nothing a block leaves by has a float to write back:
//! the cache is a copy that may be dropped at any time, which is what is done wherever it may
//! be wrong.
//!
//! What it spares is a store and a load of the same bytes back to back, which the host does
//! not do as fast as a register: a load of a value just stored waits for the store, and a
//! load of eight bytes after a store of four of them -- a compiler's `vldr s0` and the
//! `vmul.f32 d16, d0, d4` after it, the NEON it writes for scalars -- waits until the store
//! has reached the cache, a dozen cycles and more. The cache has a double's value where only a
//! single of it was written by putting the single into the double's register, or by putting
//! the two singles of a double together once, with the half the block did not write read from
//! the state where it was not just stored.
//!
//! What it knows, a guest register at a time:
//!
//! - a D register's value in the low sixty-four bits of a host register of its own;
//! - or, where its D register has none, a single's value in the low thirty-two of one.
//!
//! The bits above are whatever the host's instruction left there: a block's NEON on a D
//! register is the host's instruction on four lanes, of which it stores two, and every
//! record that takes a value from the cache reads it a lane at a time and the lanes it
//! names. A Q register is the two D registers, put together where it is read.
//!
//! A record the emitter writes no cache for that writes a float register empties it
//! ([`Floats::clear`]), and so does a record under a condition, after its skip: what the
//! skip jumped over was not run, and the registers it would have named are not known. Neither
//! writes anything: the state already holds what is so. The cache is part of the emitter's
//! state, `Copy` like the rest of it, and is put back with it where a record is refused. A
//! block begins with it empty, and so does every turn of one that goes round: unlike the core
//! registers, which are in their homes from block to block (`crate::cache`), nothing of it
//! goes across a link.

use crate::a64::V;

/// A slot that names no host register.
const NONE: u8 = 0xFF;

/// The host registers the cache hands out, in that order: `v16` to `v31`, and `v4` to `v7`.
/// None of them is the caller's (the low halves of `v8` to `v15` are), and none is one of
/// the four a record the cache does not follow computes in.
pub const POOL: [u8; 20] = [16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 4, 5, 6, 7];

/// Which register a host register holds the value of: a D register's number, or a single's
/// number past [`SINGLES`].
const SINGLES: u8 = 32;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Floats {
    /// For each D register, the host register whose low sixty-four bits are its value.
    d: [u8; 32],
    /// For each single whose D register has none, the host register whose low thirty-two bits
    /// are its value.
    s: [u8; 32],
    /// What each host register holds, by its number: a D register, a single past [`SINGLES`],
    /// or nothing.
    whose: [u8; 32],
    /// The host registers the record being emitted has been given: none of them is handed out
    /// again, or taken from what it holds, until the next record.
    pins: u32,
    /// Where in [`POOL`] the next search for a register to hand out begins.
    clock: u8,
}

impl Floats {
    pub const EMPTY: Floats = Floats { d: [NONE; 32], s: [NONE; 32], whose: [NONE; 32], pins: 0, clock: 0 };

    /// A record begins: what the record before was given is anybody's again.
    pub fn begin(&mut self) {
        self.pins = 0;
    }

    /// The host register a D register's value is in, if the cache has one.
    pub fn d(&self, number: u8) -> Option<V> {
        Self::named(*self.d.get(usize::from(number & 31))?)
    }

    /// The host register a single's value is in, where its D register has none.
    pub fn s(&self, number: u8) -> Option<V> {
        Self::named(*self.s.get(usize::from(number & 31))?)
    }

    fn named(host: u8) -> Option<V> {
        if host == NONE { None } else { Some(V::pool(host)) }
    }

    /// Keeps `host` for the record being emitted.
    pub fn pin(&mut self, host: V) {
        self.pins |= Self::bit(host);
    }

    /// Lets it go before the record ends: a register written that the record has no more use
    /// of, so that a record of many registers does not run out of them.
    pub fn unpin(&mut self, host: V) {
        self.pins &= !Self::bit(host);
    }

    fn bit(host: V) -> u32 {
        1u32.checked_shl(u32::from(host.number())).unwrap_or(0)
    }

    /// A register for the record being emitted, holding nothing the cache knows of: one that
    /// holds nothing if there is one, or else the next in turn whatever it holds, which the
    /// cache then forgets -- the state has it. `None` only where every one is the record's.
    pub fn hand_out(&mut self) -> Option<V> {
        let start = usize::from(self.clock);
        let turn = || {
            (0..POOL.len()).filter_map(move |i| {
                POOL.get(start.wrapping_add(i).checked_rem(POOL.len()).unwrap_or(0)).map(|&h| (i, h))
            })
        };
        let free = |&(_, host): &(usize, u8)| self.whose.get(usize::from(host)).is_some_and(|&w| w == NONE);
        let unpinned = |&(_, host): &(usize, u8)| self.pins & Self::bit(V::pool(host)) == 0;
        let (i, host) = turn().filter(unpinned).find(free).or_else(|| turn().find(unpinned))?;
        self.clock =
            u8::try_from(start.wrapping_add(i).wrapping_add(1).checked_rem(POOL.len()).unwrap_or(0)).unwrap_or(0);
        self.release(host);
        let v = V::pool(host);
        self.pin(v);
        Some(v)
    }

    /// Forgets what `host` holds, if anything.
    fn release(&mut self, host: u8) {
        let Some(&held) = self.whose.get(usize::from(host)) else { return };
        if held == NONE {
            return;
        }
        let slot = if held < SINGLES {
            self.d.get_mut(usize::from(held))
        } else {
            self.s.get_mut(usize::from(held.wrapping_sub(SINGLES)))
        };
        if let Some(slot) = slot {
            *slot = NONE;
        }
        if let Some(w) = self.whose.get_mut(usize::from(host)) {
            *w = NONE;
        }
    }

    /// Forgets a D register and its two singles: the state has them.
    pub fn drop_d(&mut self, number: u8) {
        let number = number & 31;
        for host in [self.d.get(usize::from(number)).copied(), self.single_host(number, 0), self.single_host(number, 1)]
            .into_iter()
            .flatten()
        {
            self.release(host);
        }
    }

    fn single_host(&self, d: u8, lane: u8) -> Option<u8> {
        let single = d.wrapping_mul(2).wrapping_add(lane);
        self.s.get(usize::from(single)).copied().filter(|&h| h != NONE && single < 32)
    }

    /// `host` holds a D register's value from now on, and nothing else does.
    pub fn set_d(&mut self, number: u8, host: V) {
        let number = number & 31;
        self.release(host.number());
        self.drop_d(number);
        if let Some(slot) = self.d.get_mut(usize::from(number)) {
            *slot = host.number();
        }
        if let Some(w) = self.whose.get_mut(usize::from(host.number())) {
            *w = number;
        }
    }

    /// `host` holds a single's value from now on, where its D register has no register: it is
    /// the caller's to see that it has none.
    pub fn set_s(&mut self, number: u8, host: V) {
        let number = number & 31;
        self.release(host.number());
        if let Some(&old) = self.s.get(usize::from(number)) {
            self.release(old);
        }
        if let Some(slot) = self.s.get_mut(usize::from(number)) {
            *slot = host.number();
        }
        if let Some(w) = self.whose.get_mut(usize::from(host.number())) {
            *w = number.wrapping_add(SINGLES);
        }
    }

    /// Forgets everything: the state has it all.
    pub fn clear(&mut self) {
        *self = Floats { pins: self.pins, clock: self.clock, ..Floats::EMPTY };
    }

    /// How many registers it holds a value in.
    #[cfg(test)]
    pub fn held(&self) -> usize {
        self.whose.iter().filter(|&&w| w != NONE).count()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_register_is_handed_out_free_first_and_never_while_a_record_has_it() {
        let mut f = Floats::EMPTY;
        let a = f.hand_out().expect("one");
        let b = f.hand_out().expect("two");
        assert_eq!((a.number(), b.number()), (16, 17));
        f.set_d(0, a);
        f.set_s(5, b);
        assert_eq!((f.d(0), f.s(5), f.held()), (Some(a), Some(b), 2));
        // Every register given to one record: none is left for it.
        f.begin();
        let all: Vec<V> = (0..POOL.len()).map(|_| f.hand_out().expect("a register")).collect();
        assert_eq!(f.hand_out(), None);
        assert!(all.contains(&a) && all.contains(&b));
        // What the two held is forgotten where they were handed out again.
        assert_eq!((f.d(0), f.s(5), f.held()), (None, None, 0));
    }

    #[test]
    fn a_double_and_its_singles_are_one_or_the_other() {
        let mut f = Floats::EMPTY;
        let (low, high, double) = (f.hand_out().unwrap(), f.hand_out().unwrap(), f.hand_out().unwrap());
        f.set_s(2, low);
        f.set_s(3, high);
        assert_eq!((f.s(2), f.s(3), f.held()), (Some(low), Some(high), 2));
        f.set_d(1, double);
        assert_eq!((f.d(1), f.s(2), f.s(3), f.held()), (Some(double), None, None, 1));
        f.drop_d(1);
        assert_eq!((f.d(1), f.held()), (None, 0));
        // A register that held one value and is given another holds that alone.
        f.set_d(4, low);
        f.set_d(5, low);
        assert_eq!((f.d(4), f.d(5), f.held()), (None, Some(low), 1));
        f.clear();
        assert_eq!((f.d(5), f.held()), (None, 0));
    }
}

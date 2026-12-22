//! A bit per address of a window: what the code map knows of an address it is not decoding.
//!
//! The walk needs a dozen of these, and the largest window here is fourteen megabytes -- a
//! megabyte and three quarters as a bitmap, against a hundred times that as a set of addresses,
//! which is the difference between running on a phone and not.

use std::collections::TryReserveError;

/// One bitmap over `[base, base + len)`. An address outside reads as absent and is not written,
/// which is what every caller wants: the walk checks a range once, and the bitmaps are the second
/// line and not the first.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bits {
    base: u32,
    len: u64,
    words: Vec<u64>,
}

impl Bits {
    /// A window of `len` addresses from `base`, none of them set: allowed to fail, since a
    /// binary's own numbers say how long it is.
    pub fn new(base: u32, len: u64) -> Result<Bits, TryReserveError> {
        let count = usize::try_from(len.div_ceil(64)).unwrap_or(usize::MAX);
        let mut words = Vec::new();
        words.try_reserve_exact(count)?;
        words.resize(count, 0);
        Ok(Bits { base, len, words })
    }

    /// Which word and which bit of it an address is, if it is in the window.
    #[inline]
    fn place(&self, addr: u32) -> Option<(usize, u32)> {
        let i = u64::from(addr).wrapping_sub(u64::from(self.base));
        if i >= self.len {
            return None;
        }
        Some((usize::try_from(i >> 6).ok()?, (i & 63) as u32))
    }

    #[inline]
    pub fn test(&self, addr: u32) -> bool {
        self.place(addr).and_then(|(word, bit)| self.words.get(word).map(|w| (w >> bit) & 1 != 0)).unwrap_or(false)
    }

    #[inline]
    pub fn set(&mut self, addr: u32) {
        if let Some((word, bit)) = self.place(addr)
            && let Some(w) = self.words.get_mut(word)
        {
            *w |= 1 << bit;
        }
    }

    #[inline]
    pub fn clear(&mut self, addr: u32) {
        if let Some((word, bit)) = self.place(addr)
            && let Some(w) = self.words.get_mut(word)
        {
            *w &= !(1 << bit);
        }
    }

    /// `len` addresses from `addr`, as many as fall in the window. The addresses are 32 bits and
    /// wrap, as a guest's do.
    pub fn set_range(&mut self, addr: u32, len: u32) {
        for i in 0..len {
            self.set(addr.wrapping_add(i));
        }
    }

    /// Whether the window holds `addr` at all.
    pub fn holds(&self, addr: u32) -> bool {
        self.place(addr).is_some()
    }

    /// The first address past the window, as a 32-bit address.
    pub fn end(&self) -> u32 {
        self.base.wrapping_add(self.len as u32)
    }

    /// The lowest address at or above `addr` whose bit is set, or [`Bits::end`] when none is.
    pub fn next(&self, addr: u32) -> u32 {
        let start = u64::from(addr).saturating_sub(u64::from(self.base));
        if start >= self.len {
            return self.end();
        }
        let first = usize::try_from(start >> 6).unwrap_or(usize::MAX);
        let mut mask = u64::MAX << (start & 63);
        for (at, &word) in self.words.iter().enumerate().skip(first) {
            let found = word & mask;
            mask = u64::MAX;
            if found != 0 {
                let bit = (at as u64).wrapping_mul(64).wrapping_add(u64::from(found.trailing_zeros()));
                return if bit < self.len { self.base.wrapping_add(bit as u32) } else { self.end() };
            }
        }
        self.end()
    }

    /// Every address whose bit is set, lowest first.
    pub fn iter(&self) -> impl Iterator<Item = u32> + '_ {
        let mut at = self.next(self.base);
        let end = self.end();
        core::iter::from_fn(move || {
            (at < end).then(|| {
                let here = at;
                at = self.next(here.wrapping_add(1));
                here
            })
        })
    }

    pub const fn base(&self) -> u32 {
        self.base
    }

    pub const fn len(&self) -> u64 {
        self.len
    }

    pub const fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// The bits, sixty-four a word from [`Bits::base`].
    pub fn words(&self) -> &[u64] {
        &self.words
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bit_is_an_address_of_the_window_and_nothing_outside_it() {
        let mut bits = Bits::new(0x1000, 0x100).expect("room");
        for addr in [0x1000, 0x1041, 0x10FF, 0x0FFF, 0x1100, 0xFFFF_FFFF] {
            bits.set(addr);
        }
        assert_eq!(bits.iter().collect::<Vec<_>>(), [0x1000, 0x1041, 0x10FF]);
        assert!(!bits.test(0x0FFF) && !bits.test(0x1100));
        assert_eq!((bits.next(0), bits.next(0x1001), bits.next(0x1100), bits.end()), (0x1000, 0x1041, 0x1100, 0x1100));
        bits.clear(0x1041);
        assert_eq!(bits.next(0x1001), 0x10FF);
        assert_eq!(bits.words().len(), 4);
    }

    #[test]
    fn a_range_wraps_as_an_address_does() {
        let mut bits = Bits::new(0, 8).expect("room");
        bits.set_range(0xFFFF_FFFE, 4);
        assert_eq!(bits.iter().collect::<Vec<_>>(), [0, 1]);
    }

    #[test]
    fn no_set_bit_is_the_end() {
        let bits = Bits::new(0x2000, 0).expect("room");
        assert_eq!((bits.next(0), bits.end(), bits.iter().count()), (0x2000, 0x2000, 0));
    }
}

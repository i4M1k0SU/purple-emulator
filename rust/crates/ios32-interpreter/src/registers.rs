//! The register file as an instruction reads and writes it: the sixteen core registers by the
//! number a record gives, and the scalar floating point's S and D registers as bits and as numbers.
//! The flags are the `condition` module's.

use crate::state::Cpu;

pub(crate) const REG_LR: usize = 14;

/// TPIDRURW, the user read-write thread ID register, where the register file keeps it: `r[16]`,
/// which no record names as a core register (`Ios32Cpu`). A word of the thread's, as an iPhone 5
/// keeps one for each, read and written by MRC and MCR and by nothing else -- nought where the
/// register file began, as a thread's is.
pub(crate) const TPIDRURW: u8 = 16;

impl Cpu {
    /// A register by the number a record gives: an unused field holds 0xFF and lands on `r[31]`.
    #[inline(always)]
    pub(crate) fn reg(&self, i: u8) -> u32 {
        // The mask keeps the index inside the thirty-two.
        self.r.get(usize::from(i & 31)).copied().unwrap_or(0)
    }

    #[inline(always)]
    pub(crate) fn set_reg(&mut self, i: u8, v: u32) {
        if let Some(slot) = self.r.get_mut(usize::from(i & 31)) {
            *slot = v;
        }
    }
}

#[inline(always)]
pub(crate) fn low16(v: u32) -> i32 {
    i32::from(v as u16 as i16)
}

#[inline(always)]
pub(crate) fn high16(v: u32) -> i32 {
    i32::from((v >> 16) as u16 as i16)
}

impl Cpu {
    /// An S register as bits: half of the D register it lies in.
    #[inline(always)]
    pub(crate) fn s(&self, i: u8) -> u32 {
        let whole = self.d.get(usize::from((i & 31) >> 1)).copied().unwrap_or(0);
        (whole >> (u32::from(i & 1) << 5)) as u32
    }

    #[inline(always)]
    pub(crate) fn set_s(&mut self, i: u8, bits: u32) {
        if let Some(slot) = self.d.get_mut(usize::from((i & 31) >> 1)) {
            *slot = if i & 1 != 0 {
                (*slot & 0xFFFF_FFFF) | (u64::from(bits) << 32)
            } else {
                (*slot & !0xFFFF_FFFF) | u64::from(bits)
            };
        }
    }

    #[inline(always)]
    pub(crate) fn single(&self, i: u8) -> f32 {
        f32::from_bits(self.s(i))
    }

    #[inline(always)]
    pub(crate) fn double(&self, i: u8) -> f64 {
        f64::from_bits(self.d(i))
    }
}

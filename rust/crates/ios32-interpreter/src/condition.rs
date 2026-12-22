//! The condition a record runs under, and the four flags it is asked of.
//!
//! `Record::cond` is a byte: the architecture's four-bit condition in its low half, and above it
//! the mark of a record only the linear sweep vouched for. [`Cond::of`] reads the first and
//! [`unverified`] the second, and nothing else in the crate looks at the byte.

use ios32_ir::answers;

use crate::check::{Mutation, mutated};
use crate::state::{Cpu, Interpreter};

/// The mark, in `Record::cond`, of a record nobody has arrived at: `ios32::kCondUnverified`.
const UNVERIFIED: u8 = 0x80;

/// Whether a record's `cond` carries the mark of the linear sweep.
#[inline(always)]
pub(crate) const fn unverified(cond: u8) -> bool {
    cond & UNVERIFIED != 0
}

/// A condition code, in the architecture's order.
#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum Cond {
    Eq,
    Ne,
    Cs,
    Cc,
    Mi,
    Pl,
    Vs,
    Vc,
    Hi,
    Ls,
    Ge,
    Lt,
    Gt,
    Le,
    Al,
    /// The sixteenth encoding, which runs as AL does.
    Nv,
}

impl Cond {
    /// The sixteen, by their number.
    const ALL: [Cond; 16] = [
        Cond::Eq,
        Cond::Ne,
        Cond::Cs,
        Cond::Cc,
        Cond::Mi,
        Cond::Pl,
        Cond::Vs,
        Cond::Vc,
        Cond::Hi,
        Cond::Ls,
        Cond::Ge,
        Cond::Lt,
        Cond::Gt,
        Cond::Le,
        Cond::Al,
        Cond::Nv,
    ];

    /// The condition in the low four bits of a record's `cond`.
    ///
    /// A match and not a table so that it is no load: the sixteen numbers are the sixteen
    /// variants' own, and what is compiled of this is the mask.
    #[inline(always)]
    pub(crate) const fn of(cond: u8) -> Cond {
        match cond & 0x0F {
            0 => Cond::Eq,
            1 => Cond::Ne,
            2 => Cond::Cs,
            3 => Cond::Cc,
            4 => Cond::Mi,
            5 => Cond::Pl,
            6 => Cond::Vs,
            7 => Cond::Vc,
            8 => Cond::Hi,
            9 => Cond::Ls,
            10 => Cond::Ge,
            11 => Cond::Lt,
            12 => Cond::Gt,
            13 => Cond::Le,
            14 => Cond::Al,
            // Fifteen, which is all that four bits can be past fourteen.
            15.. => Cond::Nv,
        }
    }

    /// Whether the instruction runs whatever the flags: AL, and NV with it.
    #[inline(always)]
    pub(crate) const fn always(self) -> bool {
        matches!(self, Cond::Al | Cond::Nv)
    }

    /// The architecture's rule for one condition.
    const fn rule(self, n: bool, z: bool, c: bool, v: bool) -> bool {
        match self {
            Cond::Eq => z,
            Cond::Ne => !z,
            Cond::Cs => c,
            Cond::Cc => !c,
            Cond::Mi => n,
            Cond::Pl => !n,
            Cond::Vs => v,
            Cond::Vc => !v,
            Cond::Hi => c && !z,
            Cond::Ls => !c || z,
            Cond::Ge => n == v,
            Cond::Lt => n != v,
            Cond::Gt => !z && (n == v),
            Cond::Le => z || (n != v),
            Cond::Al | Cond::Nv => true,
        }
    }

    /// Whether the condition holds for the flags `nzcv`, N in bit 3 and V in bit 0: one bit of
    /// a table the compiler fills from the rule, as `kCondTable` is filled.
    #[inline(always)]
    pub(crate) fn holds(self, nzcv: u32) -> bool {
        // A row a condition, and a condition's number is below sixteen.
        let row = TABLE.get(self as usize).copied().unwrap_or(0xFFFF);
        (row >> (nzcv & 0xF)) & 1 != 0
    }
}

/// Whether `cond` holds for the flags as they stand.
#[inline(always)]
pub(crate) fn cond_holds<const CHECK: bool>(cx: &Interpreter, cond: Cond) -> bool {
    if mutated::<CHECK>(cx, Mutation::CondHi) && cond == Cond::Hi {
        return cx.cpu.carry();
    }
    cond.holds(cx.cpu.nzcv())
}

/// Every condition against every NZCV, one bit each. Filled by the compiler alone.
#[allow(clippy::indexing_slicing, clippy::arithmetic_side_effects)]
const fn table() -> [u16; 16] {
    let mut table = [0u16; 16];
    let mut cond = 0;
    while cond < 16 {
        let mut nzcv = 0;
        while nzcv < 16 {
            if Cond::ALL[cond].rule(nzcv & 8 != 0, nzcv & 4 != 0, nzcv & 2 != 0, nzcv & 1 != 0) {
                table[cond] |= 1 << nzcv;
            }
            nzcv += 1;
        }
        cond += 1;
    }
    table
}
static TABLE: [u16; 16] = table();

/// The bits of FPSCR a write keeps, as an iPhone 5 keeps them (0xffffffff written reads back
/// 0xfff7009f): the four flags, QC, AHP, DN, FZ, the rounding mode, STRIDE, LEN and the six
/// cumulative flags. The trap enables (bits 8-12 and 15) and the reserved bits (5, 6, 13, 14, 19)
/// read as nought whatever is written: VFPv3 and v4 without trapping, as the A6's is.
pub(crate) const FPSCR_WRITABLE: u32 = 0xFFF7_009F;

impl Cpu {
    /// The four flags as a status word's top nibble holds them: N in bit 3, Z, C, and V in bit 0.
    #[inline(always)]
    pub(crate) fn nzcv(&self) -> u32 {
        (u32::from(self.n != 0) << 3)
            | (u32::from(self.z != 0) << 2)
            | (u32::from(self.c != 0) << 1)
            | u32::from(self.v != 0)
    }

    /// The four flags, each said.
    #[inline(always)]
    pub(crate) fn set_flags(&mut self, n: bool, z: bool, c: bool, v: bool) {
        self.n = u8::from(n);
        self.z = u8::from(z);
        self.c = u8::from(c);
        self.v = u8::from(v);
    }

    #[inline(always)]
    pub(crate) fn carry(&self) -> bool {
        self.c != 0
    }

    #[inline(always)]
    pub(crate) fn set_carry(&mut self, carry: bool) {
        self.c = u8::from(carry);
    }

    #[inline(always)]
    pub(crate) fn set_overflow(&mut self, overflow: bool) {
        self.v = u8::from(overflow);
    }

    /// N and Z, of a result.
    #[inline(always)]
    pub(crate) fn set_nz(&mut self, result: u32) {
        self.n = (result >> 31) as u8;
        self.z = u8::from(result == 0);
    }

    /// N and Z, of a 64-bit result.
    #[inline(always)]
    pub(crate) fn set_nz_long(&mut self, result: u64) {
        self.n = (result >> 63) as u8;
        self.z = u8::from(result == 0);
    }

    /// FPSCR's four flags, each said.
    #[inline(always)]
    pub(crate) fn set_fp_flags(&mut self, n: bool, z: bool, c: bool, v: bool) {
        self.fp_n = u8::from(n);
        self.fp_z = u8::from(z);
        self.fp_c = u8::from(c);
        self.fp_v = u8::from(v);
    }

    /// `CpuState::fpscrValue`: FPSCR as a word, the stored fields with the four flags put back on top.
    #[inline(always)]
    pub(crate) fn fpscr_value(&self) -> u32 {
        (self.fpscr & 0x0FFF_FFFF)
            | (u32::from(self.fp_n != 0) << 31)
            | (u32::from(self.fp_z != 0) << 30)
            | (u32::from(self.fp_c != 0) << 29)
            | (u32::from(self.fp_v != 0) << 28)
    }

    /// And the other way: a word written to FPSCR, its top four bits to the flags and of the rest
    /// what the register keeps ([`FPSCR_WRITABLE`]).
    #[inline(always)]
    pub(crate) fn set_fpscr(&mut self, v: u32) {
        // What is kept of the field is `fp_mode::PENDING`, which is none of the register's.
        let writable = if answers::iphone() { FPSCR_WRITABLE } else { u32::MAX };
        self.fpscr = (v & writable & 0x0FFF_FFFF) | (self.fpscr & crate::fp_mode::PENDING);
        self.set_fp_flags((v >> 31) & 1 != 0, (v >> 30) & 1 != 0, (v >> 29) & 1 != 0, (v >> 28) & 1 != 0);
    }

    /// The status word MRS reads: the four flags on top, Q, GE, and the mode the processor is in,
    /// which is user's (an iPhone 5 reads 0x90000010 after an ADDS that overflowed). The masks,
    /// the instruction set and the endianness read as nought, as in user mode they do.
    #[inline(always)]
    pub(crate) fn apsr(&self) -> u32 {
        let flags = (u32::from(self.n != 0) << 31)
            | (u32::from(self.z != 0) << 30)
            | (u32::from(self.c != 0) << 29)
            | (u32::from(self.v != 0) << 28)
            | ((self.ge & 0xF) << 16);
        // execute()'s read the four flags and GE alone (`ios32_ir::answers`).
        if answers::iphone() { flags | (self.ge & crate::state::Q) | crate::state::USER_MODE } else { flags }
    }

    /// APSR.Q set, as a saturation sets it: it stays set until MSR clears it.
    #[inline(always)]
    pub(crate) fn set_q(&mut self) {
        if answers::iphone() {
            self.ge |= crate::state::Q;
        }
    }

    /// GE, four bits, written and Q kept.
    #[inline(always)]
    pub(crate) fn set_ge(&mut self, ge: u32) {
        self.ge = (self.ge & !0xF) | (ge & 0xF);
    }

    /// VMRS APSR_nzcv, FPSCR: the floating point's four flags become the integer ones, a byte
    /// each as it stands.
    #[inline(always)]
    pub(crate) fn take_fp_flags(&mut self) {
        (self.n, self.z, self.c, self.v) = (self.fp_n, self.fp_z, self.fp_c, self.fp_v);
    }
}

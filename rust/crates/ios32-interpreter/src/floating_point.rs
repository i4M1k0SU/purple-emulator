//! The host's floating-point instructions, one at a time and in the order written.
//!
//! What a guest's `vadd` answers for two NaNs is what the host's `fadd` answers for them, and that
//! depends on which is the first operand: the host returns the first operand's NaN before the
//! second's, and a signalling one before a quiet one. A compiler is free to write `a + b` either
//! way round -- the sum is the same number -- and so `a + b` in a language says nothing about which
//! NaN comes out. The C++ this loop replaced was compiled once, its choices are what guests had
//! been running on, and `tests/vfp_oracle.txt` is the record of them. So nothing here is left to a
//! compiler: each operation is the instruction, with its operands where that C++ was compiled to
//! put them, and [`crate::execute`] says which goes where.
//!
//! The host's FPCR is the guest's FPSCR's mode while guest code runs -- its rounding mode, flush to
//! zero, default NaN and alternative half precision -- and ARMv7's standard value of them while a
//! NEON instruction runs under another (the `fp_mode` module): each instruction here answers under
//! it as the guest's own did under FPSCR. With `IOS32_FP_MODE=0` FPCR is the host's own, to nearest
//! with denormals kept and NaNs propagated, which is what the C++ ran under. The instructions set
//! the cumulative exception bits of FPSR, which are the guest's FPSCR's flags (`fp_mode`); none of
//! them claims to preserve flags, which says nothing of FPSR -- the compiler knows nothing of it --
//! but of NZCV.

use core::arch::asm;

macro_rules! one {
    ($name:ident, $from:ty, $to:ty, $instruction:literal) => {
        #[inline(always)]
        pub(crate) fn $name(a: $from) -> $to {
            let r: $to;
            // SAFETY: one floating-point instruction between registers. It touches no memory and
            // cannot trap, no exception being enabled; the status bits it sets are declared by not
            // claiming `preserves_flags`.
            unsafe {
                asm!($instruction, a = in(vreg) a, r = lateout(vreg) r, options(pure, nomem, nostack));
            }
            r
        }
    };
}

macro_rules! two {
    ($name:ident, $t:ty, $instruction:literal) => {
        /// `a` is the instruction's first operand and `b` its second.
        #[inline(always)]
        pub(crate) fn $name(a: $t, b: $t) -> $t {
            let r: $t;
            // SAFETY: as `one!`.
            unsafe {
                asm!($instruction, a = in(vreg) a, b = in(vreg) b, r = lateout(vreg) r, options(pure, nomem, nostack));
            }
            r
        }
    };
}

macro_rules! three {
    ($name:ident, $t:ty, $instruction:literal) => {
        /// `a` and `b` are multiplied, in that order, and `c` is what the product is added to or
        /// taken from, unrounded.
        #[inline(always)]
        pub(crate) fn $name(a: $t, b: $t, c: $t) -> $t {
            let r: $t;
            // SAFETY: as `one!`.
            unsafe {
                asm!(
                    $instruction,
                    a = in(vreg) a,
                    b = in(vreg) b,
                    c = in(vreg) c,
                    r = lateout(vreg) r,
                    options(pure, nomem, nostack),
                );
            }
            r
        }
    };
}

two!(add32, f32, "fadd {r:s}, {a:s}, {b:s}");
two!(sub32, f32, "fsub {r:s}, {a:s}, {b:s}");
two!(mul32, f32, "fmul {r:s}, {a:s}, {b:s}");
two!(nmul32, f32, "fnmul {r:s}, {a:s}, {b:s}");
two!(div32, f32, "fdiv {r:s}, {a:s}, {b:s}");
two!(max32, f32, "fmax {r:s}, {a:s}, {b:s}");
two!(abd32, f32, "fabd {r:s}, {a:s}, {b:s}");
two!(min32, f32, "fmin {r:s}, {a:s}, {b:s}");
two!(add64, f64, "fadd {r:d}, {a:d}, {b:d}");
two!(sub64, f64, "fsub {r:d}, {a:d}, {b:d}");
two!(mul64, f64, "fmul {r:d}, {a:d}, {b:d}");
two!(nmul64, f64, "fnmul {r:d}, {a:d}, {b:d}");
two!(div64, f64, "fdiv {r:d}, {a:d}, {b:d}");

// c + a * b, c - a * b, -c - a * b and a * b - c, each rounded once.
three!(madd32, f32, "fmadd {r:s}, {a:s}, {b:s}, {c:s}");
three!(msub32, f32, "fmsub {r:s}, {a:s}, {b:s}, {c:s}");
three!(nmadd32, f32, "fnmadd {r:s}, {a:s}, {b:s}, {c:s}");
three!(nmsub32, f32, "fnmsub {r:s}, {a:s}, {b:s}, {c:s}");
three!(madd64, f64, "fmadd {r:d}, {a:d}, {b:d}, {c:d}");
three!(msub64, f64, "fmsub {r:d}, {a:d}, {b:d}, {c:d}");
three!(nmadd64, f64, "fnmadd {r:d}, {a:d}, {b:d}, {c:d}");
three!(nmsub64, f64, "fnmsub {r:d}, {a:d}, {b:d}, {c:d}");

/// A signalling compare of two doubles for its flag alone: `fcmpe` raises IOC for a NaN of
/// either kind, as VCMPE does, where `fcmp` raises it for a signalling one only. NZCV, which the
/// compare writes, is not the guest's here.
#[inline(always)]
pub(crate) fn compare_signalling64(a: f64, b: f64) {
    // SAFETY: one floating-point compare between registers. It touches no memory and cannot
    // trap, no exception being enabled; the host's NZCV it writes is declared by not claiming
    // `preserves_flags`, and FPSR's bits by not being `pure`.
    unsafe {
        asm!("fcmpe {a:d}, {b:d}", a = in(vreg) a, b = in(vreg) b, options(nomem, nostack));
    }
}

one!(sqrt32, f32, f32, "fsqrt {r:s}, {a:s}");
one!(sqrt64, f64, f64, "fsqrt {r:d}, {a:d}");
// Between the precisions: a signalling NaN comes out quiet, with as much payload as fits.
one!(widen, f32, f64, "fcvt {r:d}, {a:s}");
one!(narrow, f64, f32, "fcvt {r:s}, {a:d}");
// A half, as its bits, and a single: to nearest, a signalling NaN quieted either way.
one!(half_to_single, u16, f32, "fcvt {r:s}, {a:h}");
one!(single_to_half, f32, u16, "fcvt {r:h}, {a:s}");
// To an integral value: to nearest with ties to even, up, down and toward nought, each whatever
// FPCR's mode is.
one!(round_nearest, f64, f64, "frintn {r:d}, {a:d}");
one!(round_up, f64, f64, "frintp {r:d}, {a:d}");
one!(round_down, f64, f64, "frintm {r:d}, {a:d}");
one!(round_to_zero, f64, f64, "frintz {r:d}, {a:d}");

macro_rules! convert {
    ($name:ident, $to:ty, $instruction:literal) => {
        #[inline(always)]
        pub(crate) fn $name(a: f64) -> $to {
            let r: $to;
            // SAFETY: as `one!`.
            unsafe {
                asm!($instruction, a = in(vreg) a, r = lateout(reg) r, options(pure, nomem, nostack));
            }
            r
        }
    };
}

// A double to a 32-bit integer by each rounding, as ARM converts: saturated, a NaN nought, and the
// inexact flag raised where the value was not whole -- which rounding to an integral value first and
// converting it after does not raise. VCVTR's.
convert!(to_s32_nearest, i32, "fcvtns {r:w}, {a:d}");
convert!(to_s32_up, i32, "fcvtps {r:w}, {a:d}");
convert!(to_s32_down, i32, "fcvtms {r:w}, {a:d}");
convert!(to_s32_zero, i32, "fcvtzs {r:w}, {a:d}");
convert!(to_u32_nearest, u32, "fcvtnu {r:w}, {a:d}");
convert!(to_u32_up, u32, "fcvtpu {r:w}, {a:d}");
convert!(to_u32_down, u32, "fcvtmu {r:w}, {a:d}");
convert!(to_u32_zero, u32, "fcvtzu {r:w}, {a:d}");
// The same to 64 bits, and to 32 with a half away from nought: libm's `llrint` and `lround` as
// the device's answer them (`imports`).
convert!(to_s64_nearest, i64, "fcvtns {r:x}, {a:d}");
convert!(to_s64_up, i64, "fcvtps {r:x}, {a:d}");
convert!(to_s64_down, i64, "fcvtms {r:x}, {a:d}");
convert!(to_s64_zero, i64, "fcvtzs {r:x}, {a:d}");
convert!(to_s32_away, i32, "fcvtas {r:w}, {a:d}");

macro_rules! compare {
    ($name:ident, $instruction:literal) => {
        /// Whether it holds of `a` and `b`, in that order: never of a NaN, and of a denormal as of
        /// nought where FPCR flushes them.
        #[inline(always)]
        pub(crate) fn $name(a: f32, b: f32) -> bool {
            let r: u32;
            // SAFETY: as `one!`.
            unsafe {
                asm!(
                    $instruction,
                    "fmov {r:w}, {t:s}",
                    a = in(vreg) a,
                    b = in(vreg) b,
                    t = out(vreg) _,
                    r = lateout(reg) r,
                    options(pure, nomem, nostack),
                );
            }
            r != 0
        }
    };
}

// NEON's compares of singles, by the host's: equal, at least, greater. A compare a language writes
// is the host's `fcmp` too, and the same answer, but nothing makes a compiler write that and not a
// comparison of bits it can prove is the same where FPCR flushes nothing.
compare!(equal32, "fcmeq {t:s}, {a:s}, {b:s}");
compare!(at_least32, "fcmge {t:s}, {a:s}, {b:s}");
compare!(greater32, "fcmgt {t:s}, {a:s}, {b:s}");
// VACGE's and VACGT's, of the two magnitudes: the host's absolute compares, which take them as
// ARM's FPAbs does and raise IOC for a NaN of either kind as ARM's FPCompareGE and FPCompareGT.
compare!(absolute_at_least32, "facge {t:s}, {a:s}, {b:s}");
compare!(absolute_greater32, "facgt {t:s}, {a:s}, {b:s}");

macro_rules! raise {
    ($name:ident, $instruction:literal) => {
        /// The instruction for what it raises and not what it answers: kept where nothing reads
        /// its answer, as it is not `pure`.
        #[inline(always)]
        pub(crate) fn $name(a: f32) {
            // SAFETY: as `one!`.
            unsafe {
                asm!($instruction, a = in(vreg) a, t = out(vreg) _, options(nomem, nostack));
            }
        }
    };
}

// VRECPE's and VRSQRTE's estimates are the architecture's integer recurrence (`neon`), and these are
// the flags the host's estimate raises of the same single under the same FPCR: a nought or a
// flushed denormal divides by nought, a signalling NaN is invalid, a negative root is.
raise!(raise_reciprocal_estimate, "frecpe {t:s}, {a:s}");
raise!(raise_root_estimate, "frsqrte {t:s}, {a:s}");
raise!(raise_conversion, "fcvtzs {t:s}, {a:s}");

/// IOC alone, as a conversion to an integer that cannot hold the value raises it: an infinity
/// converted, which no FPCR makes anything but invalid.
#[inline(always)]
pub(crate) fn raise_invalid_conversion() {
    raise_conversion(f32::INFINITY);
}

#[cfg(test)]
mod tests {
    use super::*;

    const QUIET_A: u32 = 0x7FC0_0001;
    const QUIET_B: u32 = 0x7FD2_3456;
    const SIGNALLING: u32 = 0x7FA5_4321;

    #[test]
    fn a_sum_answers_its_first_operands_nan() {
        let (a, b) = (f32::from_bits(QUIET_A), f32::from_bits(QUIET_B));
        assert_eq!(add32(a, b).to_bits(), QUIET_A);
        assert_eq!(add32(b, a).to_bits(), QUIET_B);
        // A signalling one before a quiet one wherever it stands, and quieted.
        assert_eq!(add32(a, f32::from_bits(SIGNALLING)).to_bits(), SIGNALLING | 0x0040_0000);
    }

    #[test]
    fn a_negated_product_turns_the_sign_of_its_nan() {
        let (a, b) = (f32::from_bits(QUIET_A), f32::from_bits(QUIET_B));
        assert_eq!(nmul32(b, a).to_bits(), QUIET_B | 0x8000_0000);
    }

    #[test]
    fn a_fused_sum_keeps_what_rounding_the_product_drops() {
        let a = f32::from_bits(0x3F80_0001);
        let c = f32::from_bits(0xBF80_0002);
        assert_eq!(add32(mul32(a, a), c).to_bits(), 0);
        assert_eq!(madd32(a, a, c).to_bits(), 0x2880_0000);
    }

    #[test]
    fn a_tie_rounds_to_even_and_the_others_as_named() {
        assert_eq!(round_nearest(2.5), 2.0);
        assert_eq!(round_nearest(3.5), 4.0);
        assert_eq!(round_up(2.5), 3.0);
        assert_eq!(round_down(-2.5), -3.0);
        assert_eq!(round_to_zero(-2.5), -2.0);
    }

    #[test]
    fn a_conversion_by_a_rounding_is_the_rounding_and_then_the_conversion() {
        for v in [2.5, -2.5, 1.5, -0.5, 3.5, -0.0, 2_147_483_647.5, -2_147_483_648.5, 4_294_967_295.5, f64::NAN, -1.5] {
            assert_eq!(to_s32_nearest(v), round_nearest(v) as i32, "{v}");
            assert_eq!(to_s32_up(v), round_up(v) as i32, "{v}");
            assert_eq!(to_s32_down(v), round_down(v) as i32, "{v}");
            assert_eq!(to_s32_zero(v), v as i32, "{v}");
            assert_eq!(to_u32_nearest(v), round_nearest(v) as u32, "{v}");
            assert_eq!(to_u32_up(v), round_up(v) as u32, "{v}");
            assert_eq!(to_u32_down(v), round_down(v) as u32, "{v}");
            assert_eq!(to_u32_zero(v), v as u32, "{v}");
        }
    }

    #[test]
    fn a_compare_never_holds_of_a_nan_and_holds_of_the_two_zeros() {
        let nan = f32::from_bits(QUIET_A);
        assert!(!equal32(nan, nan) && !at_least32(nan, 1.0) && !greater32(1.0, nan));
        assert!(equal32(0.0, -0.0) && at_least32(-0.0, 0.0) && !greater32(0.0, -0.0));
        assert!(greater32(2.0, 1.0) && !greater32(1.0, 2.0) && at_least32(1.0, 1.0));
    }

    #[test]
    fn a_widening_quiets_a_signalling_nan() {
        assert_eq!(widen(f32::from_bits(SIGNALLING)).to_bits(), 0x7FFC_A864_2000_0000);
        assert_eq!(narrow(f64::from_bits(0x7FF0_0000_FFFF_FFFF)).to_bits(), 0x7FC0_0007);
    }
}

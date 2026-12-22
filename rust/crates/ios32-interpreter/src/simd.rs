//! The host's vector instructions, one at a time and in the order written.
//!
//! A guest Q register is sixteen bytes of the register file, and the host this runs on has an
//! instruction for most of what a guest does with one. For the float lanes that instruction is
//! also the only way to say which NaN comes out: `fadd` answers its first operand's, and whether
//! `a + b` puts `a` first is a compiler's to choose (the `floating_point` module tells that story for the
//! scalars). For the integer lanes it is the difference between three instructions and a loop.
//! So each function here is one instruction inside `asm!`, with its operands where the caller put
//! them, and nothing in this crate reaches the host's vectors any other way.
//!
//! [`V`] is a host vector register's worth of bits. It is made from the register file and put
//! back there by the loads and stores below, which are instructions too: a Q register is one
//! `ldr`, and a D register one that leaves the upper half nought, so an instruction on a D
//! operand is the Q instruction with nothing in its upper lanes -- nought plus nought, a
//! shift of nought -- and its low half stored.
//!
//! The lane's width is the arrangement the instruction is spelled with. Where the host has no
//! such instruction for a width, the function answers `None`.

use core::arch::aarch64::uint8x16_t;
use core::arch::asm;

use crate::vector::{Lane, Width};

/// A host vector register's worth of bits.
#[derive(Clone, Copy)]
pub(crate) struct V(uint8x16_t);

/// The Q register that is these two D registers.
#[inline(always)]
pub(crate) fn load_q(pair: &[u64; 2]) -> V {
    let v: uint8x16_t;
    // SAFETY: one load of the sixteen bytes the reference is to, which stay borrowed for it.
    unsafe {
        asm!("ldr {v:q}, [{p}]", p = in(reg) pair.as_ptr(), v = lateout(vreg) v, options(pure, readonly, nostack, preserves_flags));
    }
    V(v)
}

/// One D register, with nought above it.
#[inline(always)]
pub(crate) fn load_d(d: &u64) -> V {
    let v: uint8x16_t;
    // SAFETY: one load of the eight bytes the reference is to; the instruction clears the rest of
    // the register.
    unsafe {
        asm!("ldr {v:d}, [{p}]", p = in(reg) core::ptr::from_ref(d), v = lateout(vreg) v, options(pure, readonly, nostack, preserves_flags));
    }
    V(v)
}

#[inline(always)]
pub(crate) fn store_q(pair: &mut [u64; 2], v: V) {
    // SAFETY: one store to the sixteen bytes the reference is to, which nothing else holds.
    unsafe {
        asm!("str {v:q}, [{p}]", p = in(reg) pair.as_mut_ptr(), v = in(vreg) v.0, options(nostack, preserves_flags));
    }
}

/// Lane 0 of a register of singles.
#[inline(always)]
pub(crate) fn first_single(v: V) -> f32 {
    let mut low = 0u64;
    store_d(&mut low, v);
    f32::from_bits(low as u32)
}

/// The low half of `v` into one D register.
#[inline(always)]
pub(crate) fn store_d(d: &mut u64, v: V) {
    // SAFETY: one store to the eight bytes the reference is to, which nothing else holds.
    unsafe {
        asm!("str {v:d}, [{p}]", p = in(reg) core::ptr::from_mut(d), v = in(vreg) v.0, options(nostack, preserves_flags));
    }
}

/// Every lane the low bits of `x`.
#[inline(always)]
pub(crate) fn splat(lane: Lane, x: u64) -> V {
    let r: uint8x16_t;
    // SAFETY: one instruction from a general register to a vector one. It touches no memory.
    unsafe {
        match lane {
            Lane::B => {
                asm!("dup {r:v}.16b, {x:w}", x = in(reg) x, r = lateout(vreg) r, options(pure, nomem, nostack, preserves_flags))
            }
            Lane::H => {
                asm!("dup {r:v}.8h, {x:w}", x = in(reg) x, r = lateout(vreg) r, options(pure, nomem, nostack, preserves_flags))
            }
            Lane::W => {
                asm!("dup {r:v}.4s, {x:w}", x = in(reg) x, r = lateout(vreg) r, options(pure, nomem, nostack, preserves_flags))
            }
            Lane::X => {
                asm!("dup {r:v}.2d, {x}", x = in(reg) x, r = lateout(vreg) r, options(pure, nomem, nostack, preserves_flags))
            }
        }
    }
    V(r)
}

/// One instruction of two operands on lanes of each width it has: `name, mnemonic, [lanes it has
/// with their arrangement], [lanes it has not]`.
macro_rules! binary {
    ($(#[$doc:meta])* $name:ident, $instruction:literal, [$($lane:ident $arr:literal),+], [$($none:ident),*]) => {
        $(#[$doc])*
        ///
        /// `a` is the instruction's first operand and `b` its second.
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, a: V, b: V) -> Option<V> {
            let r: uint8x16_t;
            match lane {
                $(Lane::$lane => {
                    // SAFETY: one vector instruction between registers. It touches no memory and
                    // cannot trap; the status bits a saturating one sets are declared by not
                    // claiming `preserves_flags`.
                    unsafe {
                        asm!(
                            concat!($instruction, " {r:v}.", $arr, ", {a:v}.", $arr, ", {b:v}.", $arr),
                            a = in(vreg) a.0,
                            b = in(vreg) b.0,
                            r = lateout(vreg) r,
                            options(pure, nomem, nostack),
                        );
                    }
                })+
                $(Lane::$none => return None,)*
            }
            Some(V(r))
        }
    };
}

/// One instruction that adds to or takes from its own destination: `acc` is that destination.
macro_rules! accumulating {
    ($(#[$doc:meta])* $name:ident, $instruction:literal, [$($lane:ident $to:literal $from:literal),+], [$($none:ident),*]) => {
        $(#[$doc])*
        ///
        /// `acc` is what the instruction accumulates into, `a` its first operand and `b` its second.
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, acc: V, a: V, b: V) -> Option<V> {
            let mut r = acc.0;
            match lane {
                $(Lane::$lane => {
                    // SAFETY: as `binary!`.
                    unsafe {
                        asm!(
                            concat!($instruction, " {r:v}.", $to, ", {a:v}.", $from, ", {b:v}.", $from),
                            a = in(vreg) a.0,
                            b = in(vreg) b.0,
                            r = inout(vreg) r,
                            options(pure, nomem, nostack),
                        );
                    }
                })+
                $(Lane::$none => return None,)*
            }
            Some(V(r))
        }
    };
}

/// One instruction of two operands whose result lanes are twice as wide as theirs: `$to` and
/// `$from` are the two arrangements, and `lane` the narrower.
macro_rules! widening {
    ($(#[$doc:meta])* $name:ident, $instruction:literal, [$($lane:ident $to:literal $from:literal),+], [$($none:ident),*]) => {
        $(#[$doc])*
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, a: V, b: V) -> Option<V> {
            let r: uint8x16_t;
            match lane {
                $(Lane::$lane => {
                    // SAFETY: as `binary!`.
                    unsafe {
                        asm!(
                            concat!($instruction, " {r:v}.", $to, ", {a:v}.", $from, ", {b:v}.", $from),
                            a = in(vreg) a.0,
                            b = in(vreg) b.0,
                            r = lateout(vreg) r,
                            options(pure, nomem, nostack),
                        );
                    }
                })+
                $(Lane::$none => return None,)*
            }
            Some(V(r))
        }
    };
}

/// One instruction of one operand whose result lanes are half as wide as its own, in the low
/// half. `lane` is the result's.
macro_rules! narrowing {
    ($(#[$doc:meta])* $name:ident, $instruction:literal, [$($lane:ident $to:literal $from:literal),+], [$($none:ident),*]) => {
        $(#[$doc])*
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, a: V) -> Option<V> {
            let r: uint8x16_t;
            match lane {
                $(Lane::$lane => {
                    // SAFETY: as `binary!`.
                    unsafe {
                        asm!(
                            concat!($instruction, " {r:v}.", $to, ", {a:v}.", $from),
                            a = in(vreg) a.0,
                            r = lateout(vreg) r,
                            options(pure, nomem, nostack),
                        );
                    }
                })+
                $(Lane::$none => return None,)*
            }
            Some(V(r))
        }
    };
}

binary!(
    /// Each lane the sum, cut to the lane.
    add, "add", [B "16b", H "8h", W "4s", X "2d"], []
);
binary!(
    /// Each lane the difference, cut to the lane.
    sub, "sub", [B "16b", H "8h", W "4s", X "2d"], []
);
binary!(
    /// Each lane the product's low half. The host has none for 64-bit lanes, and nor has the guest.
    mul, "mul", [B "16b", H "8h", W "4s"], [X]
);
accumulating!(
    /// `acc` plus the product, each lane cut to the lane.
    mla, "mla", [B "16b" "16b", H "8h" "8h", W "4s" "4s"], [X]
);
accumulating!(
    /// `acc` less the product.
    mls, "mls", [B "16b" "16b", H "8h" "8h", W "4s" "4s"], [X]
);
binary!(
    /// Each unsigned lane of `a` shifted by the signed count in the same lane of `b` -- left, or
    /// right when the count is negative -- and what is shifted out to the right rounded in.
    urshl, "urshl", [B "16b", H "8h", W "4s", X "2d"], []
);
binary!(
    /// The same for signed lanes.
    srshl, "srshl", [B "16b", H "8h", W "4s", X "2d"], []
);
binary!(
    /// The even lanes of `a` and of `b`, interleaved.
    trn1, "trn1", [B "16b", H "8h", W "4s"], [X]
);
binary!(
    /// The odd lanes of `a` and of `b`, interleaved.
    trn2, "trn2", [B "16b", H "8h", W "4s"], [X]
);

widening!(
    /// The low half's signed lanes, each multiplied into a lane twice as wide.
    smull, "smull", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
widening!(
    /// The same for unsigned lanes.
    umull, "umull", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
accumulating!(
    /// `acc`'s wide lanes plus the signed products of the low halves' narrow ones.
    smlal, "smlal", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
accumulating!(
    /// The same for unsigned lanes.
    umlal, "umlal", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
accumulating!(
    /// `acc`'s wide lanes less the signed products.
    smlsl, "smlsl", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
accumulating!(
    /// The same for unsigned lanes.
    umlsl, "umlsl", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
narrowing!(
    /// Signed lanes twice as wide as `lane`, each clamped to a signed lane, in the low half.
    sqxtn, "sqxtn", [B "8b" "8h", H "4h" "4s", W "2s" "2d"], [X]
);
narrowing!(
    /// Unsigned wide lanes clamped to unsigned ones.
    uqxtn, "uqxtn", [B "8b" "8h", H "4h" "4s", W "2s" "2d"], [X]
);
narrowing!(
    /// Signed wide lanes clamped to unsigned ones.
    sqxtun, "sqxtun", [B "8b" "8h", H "4h" "4s", W "2s" "2d"], [X]
);

binary!(
    /// Each unsigned lane the sum of the two halved, a half rounded up: taken a bit wider than the
    /// lane, so that it never overflows.
    urhadd, "urhadd", [B "16b", H "8h", W "4s"], [X]
);
binary!(
    /// The same for signed lanes.
    srhadd, "srhadd", [B "16b", H "8h", W "4s"], [X]
);
widening!(
    /// The low half's unsigned lanes, each widened, added into a lane twice as wide.
    uaddl, "uaddl", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
widening!(
    /// The same for signed lanes.
    saddl, "saddl", [B "8h" "8b", H "4s" "4h", W "2d" "2s"], [X]
);
narrowing!(
    /// Wide lanes, each cut to its low half, in the low half.
    xtn, "xtn", [B "8b" "8h", H "4h" "4s", W "2s" "2d"], [X]
);

/// One instruction of a wide operand and a narrow one: `$to` the wide arrangement, `$from` the
/// narrow one of the low half of `b`, and `lane` the wide lane.
macro_rules! wide {
    ($(#[$doc:meta])* $name:ident, $instruction:literal, [$($lane:ident $to:literal $from:literal),+], [$($none:ident),*]) => {
        $(#[$doc])*
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, a: V, b: V) -> Option<V> {
            let r: uint8x16_t;
            match lane {
                $(Lane::$lane => {
                    // SAFETY: as `binary!`.
                    unsafe {
                        asm!(
                            concat!($instruction, " {r:v}.", $to, ", {a:v}.", $to, ", {b:v}.", $from),
                            a = in(vreg) a.0,
                            b = in(vreg) b.0,
                            r = lateout(vreg) r,
                            options(pure, nomem, nostack),
                        );
                    }
                })+
                $(Lane::$none => return None,)*
            }
            Some(V(r))
        }
    };
}

wide!(
    /// Each wide lane of `a` plus the unsigned narrow lane of `b`'s low half beside it, widened.
    uaddw, "uaddw", [H "8h" "8b", W "4s" "4h", X "2d" "2s"], [B]
);
wide!(
    /// The same with the narrow lanes signed.
    saddw, "saddw", [H "8h" "8b", W "4s" "4h", X "2d" "2s"], [B]
);

/// The two halves of a permute of two registers: the one instruction that makes the first
/// register's lanes and the one that makes the second's, on a D register's arrangement or a Q
/// register's -- which for a permute are not the same thing, the halves of a D pair being the
/// low halves of the host's registers.
macro_rules! permute {
    ($(#[$doc:meta])* $name:ident, $instruction:literal) => {
        $(#[$doc])*
        ///
        /// `None` where the host has no such arrangement: lanes of sixty-four bits in a D
        /// register, one lane, which no permute moves.
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, width: Width, a: V, b: V) -> Option<V> {
            permute!(@arms $instruction, width, lane, a, b, [
                D B "8b", D H "4h", D W "2s", Q B "16b", Q H "8h", Q W "4s", Q X "2d"
            ], [D X])
        }
    };
    (@arms $instruction:literal, $width:ident, $lane:ident, $a:ident, $b:ident,
     [$($w:ident $l:ident $arr:literal),+], [$($nw:ident $nl:ident),*]) => {{
        let r: uint8x16_t;
        match ($width, $lane) {
            $((Width::$w, Lane::$l) => {
                // SAFETY: as `binary!`.
                unsafe {
                    asm!(
                        concat!($instruction, " {r:v}.", $arr, ", {a:v}.", $arr, ", {b:v}.", $arr),
                        a = in(vreg) $a.0,
                        b = in(vreg) $b.0,
                        r = lateout(vreg) r,
                        options(pure, nomem, nostack, preserves_flags),
                    );
                }
            })+
            $((Width::$nw, Lane::$nl) => return None,)*
        }
        Some(V(r))
    }};
}

permute!(
    /// The even lanes of `a` and then of `b`, read as one run: the first register of VUZP.
    uzp1,
    "uzp1"
);
permute!(
    /// The odd lanes: VUZP's second register.
    uzp2,
    "uzp2"
);
permute!(
    /// The low halves of `a` and `b`, a lane of each by turns: the first register of VZIP.
    zip1,
    "zip1"
);
permute!(
    /// The high halves: VZIP's second register.
    zip2,
    "zip2"
);

/// One instruction of one operand on lanes of each width it has.
macro_rules! unary {
    ($(#[$doc:meta])* $name:ident, $instruction:literal, [$($lane:ident $arr:literal),+], [$($none:ident),*]) => {
        $(#[$doc])*
        #[inline(always)]
        pub(crate) fn $name(lane: Lane, a: V) -> Option<V> {
            let r: uint8x16_t;
            match lane {
                $(Lane::$lane => {
                    // SAFETY: as `binary!`.
                    unsafe {
                        asm!(
                            concat!($instruction, " {r:v}.", $arr, ", {a:v}.", $arr),
                            a = in(vreg) a.0,
                            r = lateout(vreg) r,
                            options(pure, nomem, nostack, preserves_flags),
                        );
                    }
                })+
                $(Lane::$none => return None,)*
            }
            Some(V(r))
        }
    };
}

unary!(
    /// The lanes of each sixty-four bits in the opposite order. A D register's are the low
    /// sixty-four, and the nought above them stays nought.
    rev64, "rev64", [B "16b", H "8h", W "4s"], [X]
);
unary!(
    /// The lanes of each thirty-two bits in the opposite order.
    rev32, "rev32", [B "16b", H "8h"], [W, X]
);
unary!(
    /// The two bytes of each halfword exchanged.
    rev16, "rev16", [B "16b"], [H, W, X]
);

/// One instruction on four singles.
macro_rules! singles {
    ($(#[$doc:meta])* $name:ident($($arg:ident),+), $template:literal) => {
        $(#[$doc])*
        #[inline(always)]
        pub(crate) fn $name($($arg: V),+) -> V {
            let r: uint8x16_t;
            // SAFETY: one floating-point instruction between registers. It touches no memory and
            // cannot trap, no exception being enabled; the status bits it sets are declared by
            // not claiming `preserves_flags`.
            unsafe {
                asm!($template, $($arg = in(vreg) $arg.0,)+ r = lateout(vreg) r, options(pure, nomem, nostack));
            }
            V(r)
        }
    };
}

singles!(
    /// `a` plus `b`: of two NaNs, `a`'s.
    fadd(a, b),
    "fadd {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
singles!(
    /// `a` less `b`.
    fsub(a, b),
    "fsub {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
singles!(
    /// `a` times `b`: of two NaNs, `a`'s.
    fmul(a, b),
    "fmul {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
singles!(
    /// The greater of `a` and `b`, as ARM's FPMax: a NaN either side the NaN (the default one
    /// under DN), +0 of the two zeros, a denormal flushed under FZ first.
    fmax(a, b),
    "fmax {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
singles!(
    /// The lesser, as ARM's FPMin: -0 of the two zeros.
    fmin(a, b),
    "fmin {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
singles!(
    /// All ones where `a` is greater than `b`, and nought where it is not or either is a NaN.
    fcmgt(a, b),
    "fcmgt {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
singles!(
    /// Each single to a signed word: toward nought, saturated, a NaN nought.
    fcvtzs(a),
    "fcvtzs {r:v}.4s, {a:v}.4s"
);
singles!(
    /// Each single to an unsigned word.
    fcvtzu(a),
    "fcvtzu {r:v}.4s, {a:v}.4s"
);
singles!(
    /// Each signed word to the nearest single.
    scvtf(a),
    "scvtf {r:v}.4s, {a:v}.4s"
);
singles!(
    /// Each unsigned word to the nearest single.
    ucvtf(a),
    "ucvtf {r:v}.4s, {a:v}.4s"
);

/// One instruction that changes its first operand in place.
macro_rules! in_place {
    ($(#[$doc:meta])* $name:ident($acc:ident, $a:ident, $b:ident), $template:literal) => {
        $(#[$doc])*
        #[inline(always)]
        pub(crate) fn $name($acc: V, $a: V, $b: V) -> V {
            let mut r = $acc.0;
            // SAFETY: as `singles!`.
            unsafe {
                asm!($template, a = in(vreg) $a.0, b = in(vreg) $b.0, r = inout(vreg) r, options(pure, nomem, nostack));
            }
            V(r)
        }
    };
}

in_place!(
    /// `acc` plus `a` times `b`, rounded once. Of NaNs: a signalling one first, then `acc`'s,
    /// then `a`'s.
    fmla(acc, a, b),
    "fmla {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
in_place!(
    /// `acc` less `a` times `b`, rounded once.
    fmls(acc, a, b),
    "fmls {r:v}.4s, {a:v}.4s, {b:v}.4s"
);
in_place!(
    /// Each bit `a`'s where `mask` has it set and `b`'s where it has not.
    select(mask, a, b),
    "bsl {r:v}.16b, {a:v}.16b, {b:v}.16b"
);

#[cfg(test)]
mod tests {
    use super::*;

    fn q(v: V) -> [u64; 2] {
        let mut out = [0; 2];
        store_q(&mut out, v);
        out
    }

    const QUIET_A: u64 = 0x7FC0_0001;
    const QUIET_B: u64 = 0x7FD2_3456;
    const QUIET_C: u64 = 0x7FE0_BEEF;

    #[test]
    fn a_d_register_is_loaded_with_nought_above_it() {
        assert_eq!(q(load_d(&0x1122_3344_5566_7788)), [0x1122_3344_5566_7788, 0]);
        let mut d = 7;
        store_d(&mut d, load_q(&[1, 2]));
        assert_eq!(d, 1);
    }

    #[test]
    fn a_sum_of_lanes_answers_its_first_operands_nan() {
        let (a, b) = (load_d(&QUIET_A), load_d(&QUIET_B));
        assert_eq!(q(fadd(a, b))[0], QUIET_A);
        assert_eq!(q(fadd(b, a))[0], QUIET_B);
        assert_eq!(q(fmul(b, a))[0], QUIET_B);
    }

    #[test]
    fn a_fused_accumulate_answers_the_accumulators_nan_and_then_its_first_factors() {
        let (a, b, c) = (load_d(&QUIET_A), load_d(&QUIET_B), load_d(&QUIET_C));
        assert_eq!(q(fmla(c, b, a))[0], QUIET_C);
        assert_eq!(q(fmla(load_d(&0x3F80_0000), b, a))[0], QUIET_B);
    }

    #[test]
    fn a_rounding_shift_adds_its_half_where_the_lane_cannot_hold_the_sum() {
        let by = |n: i64| splat(Lane::X, n as u64);
        assert_eq!(q(srshl(Lane::X, load_d(&0x7FFF_FFFF_FFFF_FFFF), by(-1)).unwrap())[0], 0x4000_0000_0000_0000);
        assert_eq!(q(urshl(Lane::X, load_d(&u64::MAX), by(-64)).unwrap())[0], 1);
        assert_eq!(q(urshl(Lane::B, load_d(&0xFF80_7F01), splat(Lane::B, 0xF8)).unwrap())[0], 0x0101_0000);
    }

    #[test]
    fn a_narrowing_clamps_each_way() {
        let wide = load_q(&[0x8000_7FFF_0100_00FF, 0xFFFF_0080_FF7F_FF80]);
        assert_eq!(q(sqxtn(Lane::B, wide).unwrap()), [0xFF7F_8080_807F_7F7F, 0]);
        assert_eq!(q(uqxtn(Lane::B, wide).unwrap()), [0xFF80_FFFF_FFFF_FFFF, 0]);
        assert_eq!(q(sqxtun(Lane::B, wide).unwrap()), [0x0080_0000_00FF_FFFF, 0]);
    }

    #[test]
    fn a_permute_of_d_registers_is_of_their_low_halves_and_of_q_registers_of_the_whole() {
        let (a, b) = (load_d(&0x0706_0504_0302_0100), load_d(&0x1716_1514_1312_1110));
        assert_eq!(q(zip1(Lane::B, Width::D, a, b).unwrap())[0], 0x1303_1202_1101_1000);
        assert_eq!(q(zip2(Lane::B, Width::D, a, b).unwrap())[0], 0x1707_1606_1505_1404);
        assert_eq!(q(uzp1(Lane::H, Width::D, a, b).unwrap())[0], 0x1514_1110_0504_0100);
        assert_eq!(q(uzp2(Lane::H, Width::D, a, b).unwrap())[0], 0x1716_1312_0706_0302);
        let (a, b) = (load_q(&[1, 2]), load_q(&[3, 4]));
        assert_eq!(q(zip1(Lane::X, Width::Q, a, b).unwrap()), [1, 3]);
        assert_eq!(q(uzp2(Lane::X, Width::Q, a, b).unwrap()), [2, 4]);
        assert!(zip1(Lane::X, Width::D, a, b).is_none());
    }

    #[test]
    fn a_reversal_keeps_inside_each_container() {
        let a = load_d(&0x0706_0504_0302_0100);
        assert_eq!(q(rev64(Lane::H, a).unwrap()), [0x0100_0302_0504_0706, 0]);
        assert_eq!(q(rev32(Lane::B, a).unwrap()), [0x0405_0607_0001_0203, 0]);
        assert_eq!(q(rev16(Lane::B, a).unwrap()), [0x0607_0405_0203_0001, 0]);
        assert!(rev32(Lane::W, a).is_none());
    }

    #[test]
    fn a_rounding_halving_add_and_the_widening_and_narrowing_adds_have_the_lanes_sign() {
        let (a, b) = (load_d(&0x00FF), load_d(&0x00FF));
        assert_eq!(q(urhadd(Lane::B, a, b).unwrap())[0], 0xFF);
        assert_eq!(q(srhadd(Lane::B, a, load_d(&0x0000)).unwrap())[0], 0x00);
        assert_eq!(q(uaddl(Lane::B, a, b).unwrap())[0], 0x01FE);
        assert_eq!(q(saddl(Lane::B, a, b).unwrap())[0], 0xFFFE);
        assert_eq!(q(uaddw(Lane::H, load_q(&[0xFFFF, 0]), a).unwrap())[0], 0x00FE);
        assert_eq!(q(saddw(Lane::H, load_q(&[0x0001, 0]), a).unwrap())[0], 0x0000);
        assert_eq!(q(xtn(Lane::B, load_q(&[0x0102_0304_0506_0708, 0])).unwrap()), [0x0204_0608, 0]);
    }

    #[test]
    fn a_widening_multiply_reads_the_low_half() {
        let a = load_q(&[0x0000_0002_FFFF_FFFF, 0x1111_1111_1111_1111]);
        assert_eq!(q(umull(Lane::W, a, a).unwrap()), [0xFFFF_FFFE_0000_0001, 4]);
        assert_eq!(q(smull(Lane::W, a, a).unwrap()), [1, 4]);
        assert!(mul(Lane::X, a, a).is_none());
    }
}

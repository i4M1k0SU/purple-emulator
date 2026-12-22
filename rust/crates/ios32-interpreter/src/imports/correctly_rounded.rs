//! `sin`, `cos`, `tan` and `atan` of a double, correctly rounded to nearest: as an iPhone 5 on iOS
//! 9.0.2 answered them on every input of `tools/devprobe/cases/libc_math.m` but one of sin's, where
//! the host's libm is a unit or two in the last place out on some (tan on 35 of 84).
//!
//! Each is evaluated in double-double arithmetic and rounded, twice if it has to be, as CRlibm
//! does it: first quickly, the leading terms of the series in double-doubles and the rest in
//! doubles, to within some 2^-66 of the answer; and where that lies so near the midpoint between two
//! doubles that the bound on its error, taken as 2^-62 of the answer, cannot say which side it is on
//! -- about one input in 2^8 -- again, every term that matters in double-doubles, to within some
//! 2^-103, under a bound taken as 2^-88 ([`QUICK`], [`ACCURATE`]). Where even that cannot say, about
//! one input in 2^34, nothing is answered and the caller keeps the host's; none of the device's
//! inputs is one, nor any of three million random ones held to MPFR's answers. The argument of
//! `sin`, `cos` and `tan` is reduced by a multiple of π/2 as Payne and Hanek reduce it -- its 53 bits
//! times the bits of 2/π its exponent needs, in integers, so that the remainder is good to 2^-190
//! whatever the argument -- and `atan`'s is halved, after 1/x where |x| > 1. Then Taylor's series,
//! whose coefficients are worked out the first time they are needed. Nothing is a table but
//! [`TWO_OVER_PI`].
//!
//! Every answer here is to nearest and assumes FPCR rounds to nearest, which the caller asks of
//! FPSCR; FZ in FPCR flushes nothing these make but terms some 2^900 below the answer.

use std::sync::OnceLock;

const SIGN: u64 = 0x8000_0000_0000_0000;
const FRACTION: u64 = 0x000F_FFFF_FFFF_FFFF;

/// Under 2^-27 the answer is the argument's own rounding: sin, tan and atan the argument, cos one.
const TINY: f64 = f64::from_bits(0x3E40_0000_0000_0000);
/// How an evaluation is made, and the bound taken on its error as a part of the answer: how many of
/// each series' leading terms are double-doubles (the rest are doubles), and how many times atan's
/// argument is halved.
struct Phase {
    bound: f64,
    sin: usize,
    cos: usize,
    atan: usize,
    halvings: u32,
}

/// To within some 2^-66, the bound 2^-62: the terms of sin to r^5, of cos to r^6 and of atan to u^5,
/// atan's argument halved twice, to under tan(π/16).
const QUICK: Phase = Phase { bound: f64::from_bits(0x3C10_0000_0000_0000), sin: 2, cos: 3, atan: 2, halvings: 2 };
/// To within some 2^-103, the bound 2^-88: every term over 2^-52 of the answer -- sin's to r^15,
/// cos's to r^16, atan's to u^15 -- and atan's argument halved three times, to under tan(π/32).
const ACCURATE: Phase = Phase { bound: f64::from_bits(0x3A70_0000_0000_0000), sin: 7, cos: 8, atan: 7, halvings: 3 };
/// π/4 rounded, under which an argument is its own remainder.
const PI_4: f64 = f64::from_bits(0x3FE9_21FB_5444_2D18);

/// The bits of 2/π after the point, 64 a word: floor(2^1280 · 2/π), worked out by Machin's formula in
/// integers and again by MPFR, which agreed. 1280 bits are what the largest double's reduction asks.
const TWO_OVER_PI: [u64; 20] = [
    0xA2F9_836E_4E44_1529,
    0xFC27_57D1_F534_DDC0,
    0xDB62_9599_3C43_9041,
    0xFE51_63AB_DEBB_C561,
    0xB724_6E3A_424D_D2E0,
    0x0649_2EEA_09D1_921C,
    0xFE1D_EB1C_B129_A73E,
    0xE882_35F5_2EBB_4484,
    0xE99C_7026_B45F_7E41,
    0x3991_D639_8353_39F4,
    0x9C84_5F8B_BDF9_283B,
    0x1FF8_97FF_DE05_980F,
    0xEF2F_118B_5A0A_6D1F,
    0x6D36_7ECF_27CB_09B7,
    0x4F46_3F66_9E5F_EA2D,
    0x7527_BAC7_EBE5_F17B,
    0x3D07_39F7_8A52_92EA,
    0x6BFB_5FB1_1F8D_5D08,
    0x5603_3046_FC7B_6BAB,
    0xF0CF_BC20_9AF4_361D,
];

/// π/2 as two doubles, within 2^-110 of it.
const FRAC_PI_2: Dd = Dd { hi: f64::from_bits(0x3FF9_21FB_5444_2D18), lo: f64::from_bits(0x3C91_A626_3314_5C07) };

/// A number as the unevaluated sum of two doubles, the second under half a unit in the last place of
/// the first.
#[derive(Clone, Copy, Debug)]
struct Dd {
    hi: f64,
    lo: f64,
}

fn two_sum(a: f64, b: f64) -> Dd {
    let s = a + b;
    let bb = s - a;
    Dd { hi: s, lo: (a - (s - bb)) + (b - bb) }
}

/// The same where |a| ≥ |b|.
fn fast_two_sum(a: f64, b: f64) -> Dd {
    let s = a + b;
    Dd { hi: s, lo: b - (s - a) }
}

fn two_prod(a: f64, b: f64) -> Dd {
    let p = a * b;
    Dd { hi: p, lo: a.mul_add(b, -p) }
}

impl Dd {
    const fn of(x: f64) -> Self {
        Self { hi: x, lo: 0.0 }
    }

    fn neg(self) -> Self {
        Self { hi: -self.hi, lo: -self.lo }
    }

    fn add(self, o: Self) -> Self {
        let s = two_sum(self.hi, o.hi);
        let t = two_sum(self.lo, o.lo);
        let s = fast_two_sum(s.hi, s.lo + t.hi);
        fast_two_sum(s.hi, s.lo + t.lo)
    }

    fn add_f(self, d: f64) -> Self {
        let s = two_sum(self.hi, d);
        fast_two_sum(s.hi, s.lo + self.lo)
    }

    fn mul(self, o: Self) -> Self {
        let p = two_prod(self.hi, o.hi);
        fast_two_sum(p.hi, p.lo + self.hi.mul_add(o.lo, self.lo * o.hi))
    }

    fn mul_f(self, d: f64) -> Self {
        let p = two_prod(self.hi, d);
        fast_two_sum(p.hi, self.lo.mul_add(d, p.lo))
    }

    fn div(self, o: Self) -> Self {
        let q1 = self.hi / o.hi;
        let r = self.add(o.mul_f(-q1));
        let q2 = r.hi / o.hi;
        let r = r.add(o.mul_f(-q2));
        let q3 = r.hi / o.hi;
        fast_two_sum(q1, q2).add_f(q3)
    }

    fn sqrt(self) -> Self {
        let s = self.hi.sqrt();
        let r = self.add(two_prod(s, s).neg());
        fast_two_sum(s, r.hi / (2.0 * s))
    }
}

/// The double nearest `y`, whose error is under `bound` of it, or nothing where a double each side
/// of a midpoint is within that.
fn nearest(y: Dd, bound: f64) -> Option<f64> {
    let e = y.hi.abs() * bound;
    let up = y.hi + (y.lo + e);
    let down = y.hi + (y.lo - e);
    (up == down).then_some(up)
}

/// The Taylor coefficients, each positive: 1/3!, 1/5!, ... 1/27! for sin; 1/2!, 1/4!, ... 1/28! for
/// cos; 1/3, 1/5, ... 1/33 for atan.
struct Coefficients {
    sin: [Dd; 13],
    cos: [Dd; 14],
    atan: [Dd; 16],
}

fn coefficients() -> &'static Coefficients {
    static MADE: OnceLock<Coefficients> = OnceLock::new();
    MADE.get_or_init(|| {
        let mut factorial = [Dd::of(1.0); 29];
        let mut f = Dd::of(1.0);
        for (n, slot) in factorial.iter_mut().enumerate().skip(1) {
            f = f.div(Dd::of(n as f64));
            *slot = f;
        }
        let mut odd = factorial.iter().copied().skip(3).step_by(2);
        let mut even = factorial.iter().copied().skip(2).step_by(2);
        let mut divisor = 1.0;
        Coefficients {
            sin: core::array::from_fn(|_| odd.next().unwrap_or(Dd::of(0.0))),
            cos: core::array::from_fn(|_| even.next().unwrap_or(Dd::of(0.0))),
            atan: core::array::from_fn(|_| {
                divisor += 2.0;
                Dd::of(1.0).div(Dd::of(divisor))
            }),
        }
    })
}

/// c[0] - u·(c[1] - u·(c[2] - ...)), each c positive: the first `exact` terms in double-doubles,
/// the rest in doubles.
fn alternating(c: &[Dd], u: Dd, exact: usize) -> Dd {
    let (lead, tail) = c.split_at(exact.min(c.len()));
    let mut tail = tail.iter().rev();
    let mut t = tail.next().map_or(0.0, |k| k.hi);
    for k in tail {
        t = (-u.hi).mul_add(t, k.hi);
    }
    let mut d = Dd::of(t);
    for &k in lead.iter().rev() {
        d = k.add(u.mul(d).neg());
    }
    d
}

/// sin r for |r| up to π/4 and a little over: r - r·r²·(1/3! - r²·(1/5! - ...)), to r^27.
fn sin_near(r: Dd, p: &Phase) -> Dd {
    let r2 = r.mul(r);
    r.add(r.mul(r2).mul(alternating(&coefficients().sin, r2, p.sin)).neg())
}

/// cos r the same: 1 - r²·(1/2! - r²·(1/4! - ...)), to r^28.
fn cos_near(r: Dd, p: &Phase) -> Dd {
    let r2 = r.mul(r);
    Dd::of(1.0).add(r2.mul(alternating(&coefficients().cos, r2, p.cos)).neg())
}

/// The 64 bits of `p` from bit `at` up.
fn bits_at(p: &[u64; 6], at: usize) -> u64 {
    let (i, s) = (at / 64, at % 64);
    let lo = p.get(i).copied().unwrap_or(0) >> s;
    let hi = if s == 0 { 0 } else { p.get(i.wrapping_add(1)).copied().unwrap_or(0) << 64usize.wrapping_sub(s) };
    lo | hi
}

/// 2^-k, for 0 ≤ k < 1023.
fn half_to(k: u64) -> f64 {
    f64::from_bits(1023u64.wrapping_sub(k) << 52)
}

/// |x| = (q + f)·π/2, q whole and |f| ≤ 1/2: q's last two bits and f·π/2, for a finite |x| over π/4.
///
/// |x| is m·2^e with m 53 bits. A bit of 2/π of weight 2^-j makes m·2^(e-j) of |x|·2/π, a multiple of
/// four wherever j ≤ e - 2, which leaves q's last two bits as they are: so the product starts at the
/// word holding bit e - 1 and takes five words, 320 bits. What the bits past them would add is under
/// 2^(53+e-j) for the last j taken, which is 2^-200 at most; the fraction is read to 2^-192 past the
/// point, which leaves it good to 2^-128 of itself where it is smallest, some 2^-62.
fn reduce(x: f64) -> (u32, Dd) {
    let b = x.to_bits() & !SIGN;
    let m = (b & FRACTION) | (1 << 52);
    let e = ((b >> 52) as i32).wrapping_sub(1075);
    let first = e.wrapping_sub(2).max(0) / 64;
    // The five words from `first`, the least significant into the lowest limb.
    let mut p = [0u64; 6];
    let mut carry = 0u128;
    for (limb, &word) in p.iter_mut().zip(TWO_OVER_PI.iter().skip(first as usize).take(5).rev()) {
        let t = u128::from(m).wrapping_mul(u128::from(word)).wrapping_add(carry);
        *limb = t as u64;
        carry = t >> 64;
    }
    p[5] = carry as u64;
    // p·2^-point is |x|·2/π less a multiple of four: point is 255 to 373.
    let point = first.wrapping_add(5).wrapping_mul(64).wrapping_sub(e) as usize;
    let mut q = (bits_at(&p, point) & 3) as u32;
    let (mut f2, mut f1, mut f0) = (
        bits_at(&p, point.wrapping_sub(64)),
        bits_at(&p, point.wrapping_sub(128)),
        bits_at(&p, point.wrapping_sub(192)),
    );
    // Past a half, the next q and a fraction below nought: 2^192 less the 192 bits.
    let below = f2 >> 63 != 0;
    if below {
        q = q.wrapping_add(1);
        let (n0, borrow0) = 0u64.overflowing_sub(f0);
        let (n1, borrow1) = 0u64.overflowing_sub(f1);
        let (n1, borrow1b) = n1.overflowing_sub(u64::from(borrow0));
        f2 = 0u64.wrapping_sub(f2).wrapping_sub(u64::from(borrow1 || borrow1b));
        f1 = n1;
        f0 = n0;
    }
    // The fraction as a double-double: six exact pieces of 32 bits, the least first.
    let mut f = Dd::of(0.0);
    for (word, k) in [(f0, 192), (f1, 128), (f2, 64)] {
        f = f.add_f((word & 0xFFFF_FFFF) as f64 * half_to(k));
        f = f.add_f((word >> 32) as f64 * half_to(k.wrapping_sub(32)));
    }
    let r = f.mul(FRAC_PI_2);
    (q & 3, if below { r.neg() } else { r })
}

/// |x|'s quadrant and remainder: itself where it is π/4 or under.
fn quadrant(a: f64) -> (u32, Dd) {
    if a <= PI_4 { (0, Dd::of(a)) } else { reduce(a) }
}

fn signed(v: f64, negative: bool) -> f64 {
    if negative { -v } else { v }
}

/// The quick evaluation rounded, or where that cannot say, the accurate one.
fn rounded(evaluate: impl Fn(&Phase) -> Dd) -> Option<f64> {
    nearest(evaluate(&QUICK), QUICK.bound).or_else(|| nearest(evaluate(&ACCURATE), ACCURATE.bound))
}

/// sin x, or nothing where it is not a finite argument or cannot be said here.
pub fn sin(x: f64) -> Option<f64> {
    let a = x.abs();
    if !a.is_finite() {
        return None;
    }
    if a < TINY {
        return Some(x);
    }
    let (q, r) = quadrant(a);
    rounded(|p| sin_in(q, r, p)).map(|v| signed(v, x.is_sign_negative()))
}

/// cos x, the same.
pub fn cos(x: f64) -> Option<f64> {
    let a = x.abs();
    if !a.is_finite() {
        return None;
    }
    if a < TINY {
        return Some(1.0);
    }
    let (q, r) = quadrant(a);
    rounded(|p| cos_in(q, r, p))
}

/// tan x, the same.
pub fn tan(x: f64) -> Option<f64> {
    let a = x.abs();
    if !a.is_finite() {
        return None;
    }
    if a < TINY {
        return Some(x);
    }
    let (q, r) = quadrant(a);
    rounded(|p| tan_in(q, r, p)).map(|v| signed(v, x.is_sign_negative()))
}

/// atan x, the same.
pub fn atan(x: f64) -> Option<f64> {
    let a = x.abs();
    if !a.is_finite() {
        return None;
    }
    if a < TINY {
        return Some(x);
    }
    rounded(|p| atan_of(a, p)).map(|v| signed(v, x.is_sign_negative()))
}

/// sin of (q + f)·π/2, r being f·π/2.
fn sin_in(q: u32, r: Dd, p: &Phase) -> Dd {
    match q {
        0 => sin_near(r, p),
        1 => cos_near(r, p),
        2 => sin_near(r, p).neg(),
        _ => cos_near(r, p).neg(),
    }
}

fn cos_in(q: u32, r: Dd, p: &Phase) -> Dd {
    match q {
        0 => cos_near(r, p),
        1 => sin_near(r, p).neg(),
        2 => cos_near(r, p).neg(),
        _ => sin_near(r, p),
    }
}

/// sin over cos, or minus cos over sin in the odd quadrants.
fn tan_in(q: u32, r: Dd, p: &Phase) -> Dd {
    let (s, c) = (sin_near(r, p), cos_near(r, p));
    if q & 1 == 0 { s.div(c) } else { c.div(s).neg() }
}

/// atan a, for a finite a of 2^-27 or more: of 1/a taken from π/2 where a > 1, halved
/// (atan t = 2·atan(t / (1 + sqrt(1 + t²)))), then u - u³/3 + u⁵/5 - ... to u^33.
fn atan_of(a: f64, p: &Phase) -> Dd {
    let mut t = if a > 1.0 { Dd::of(1.0).div(Dd::of(a)) } else { Dd::of(a) };
    for _ in 0..p.halvings {
        t = t.div(t.mul(t).add_f(1.0).sqrt().add_f(1.0));
    }
    let u2 = t.mul(t);
    let y =
        t.add(t.mul(u2).mul(alternating(&coefficients().atan, u2, p.atan)).neg()).mul_f(f64::from(1u32 << p.halvings));
    if a > 1.0 { FRAC_PI_2.add(y.neg()) } else { y }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_double_double_near_a_midpoint_is_not_rounded() {
        // Half a unit above 1, and a quarter below, where the next double down is half as far.
        let half = f64::from_bits(0x3CA0_0000_0000_0000);
        let quarter = half / 2.0;
        const E: f64 = ACCURATE.bound;
        // Within the bound of either: nothing.
        for lo in [half, half - E / 2.0, half + E / 2.0, -quarter + E / 2.0] {
            assert_eq!(nearest(Dd { hi: 1.0, lo }, ACCURATE.bound), None, "{lo:e}");
        }
        // Clear of them by more than the bound: the nearer.
        assert_eq!(nearest(Dd { hi: 1.0, lo: half - 2.0 * E }, ACCURATE.bound), Some(1.0));
        assert_eq!(nearest(Dd { hi: 1.0, lo: -quarter + 2.0 * E }, ACCURATE.bound), Some(1.0));
        assert_eq!(
            nearest(Dd { hi: 1.0, lo: -quarter - 2.0 * E }, ACCURATE.bound),
            Some(f64::from_bits(0x3FEF_FFFF_FFFF_FFFF))
        );
    }

    #[test]
    fn the_bits_of_two_over_pi_make_pi() {
        // 4 / (2/π)·2 is π: the first 106 bits of the table, as a double-double, inverted.
        let w = TWO_OVER_PI[0];
        let v = TWO_OVER_PI[1];
        let t = Dd::of((w >> 11) as f64 * half_to(53)).add_f((((w & 0x7FF) << 42) | (v >> 22)) as f64 * half_to(106));
        let pi = Dd::of(2.0).div(t);
        assert_eq!(
            (pi.hi.to_bits(), (pi.lo - f64::from_bits(0x3CA1_A626_3314_5C07)).abs() < 1e-30),
            (0x4009_21FB_5444_2D18, true)
        );
    }

    #[test]
    fn a_reduction_keeps_the_quadrant_and_the_remainder() {
        // 3π/4 + a little and minus a little; 1e22, whose remainder is known.
        let (q, r) = reduce(2.5);
        assert_eq!((q, (r.hi - (2.5 - core::f64::consts::FRAC_PI_2 * 2.0)).abs() < 1e-15), (2, true));
        let (q, r) = reduce(2.0);
        assert_eq!((q, (r.hi - (2.0 - core::f64::consts::FRAC_PI_2)).abs() < 1e-15), (1, true));
        // sin(1e22) is -0.8522008497671888, correctly rounded.
        assert_eq!(sin(1e22), Some(-0.852_200_849_767_188_8));
    }
}

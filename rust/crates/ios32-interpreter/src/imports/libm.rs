//! libm where the device's library answers otherwise than the host's: what an iPhone 5 on iOS 9.0.2
//! answered (`tools/devprobe/cases/libc_math.m`, the lines `libc.math.*`), each rule one the
//! device's answers showed under both of the FPSCRs the case asks under -- the one a process starts
//! with, flush to zero and the default NaN, and FZ and DN clear.
//!
//! Everything else is the host's function, called by name under the caller's mode as before; these
//! are the edges around it. Three kinds of them:
//!
//! - A denormal operand read as nought whatever FPSCR says: the device's `sin`, `tan`, `atan`,
//!   `atan2`, `pow` (the base), `ceil`, `atanf`, `cbrtf`, `logf`, `log2f`, `log10f`, `frexp`,
//!   `frexpf` and `tanhf` answer a denormal as they answer a nought of its sign ([`flush64`],
//!   [`flush32`]). And the other way, a denormal kept where FZ would flush it: `asinf`, `modf` and
//!   `modff` answer it as it is, `fmin` and `fmax` answer the operand they chose and not a flushed
//!   copy, and `ldexp` scales one as a number and flushes only what comes out.
//! - Its own constants: `sin`, `cos` and `tan` of an infinity are a quiet NaN of the infinity's
//!   sign; `fmod` that is invalid is 0x7FFC000000000000; `powf` of a negative base to a power that
//!   is not whole is 0x7F8000FF; `lgamma(-0)` is minus infinity; `tanhf` of a nought of either sign
//!   is plus nought.
//! - The integers: `lrint` and `llrint` round as FPSCR says, and `lrint` and `lround` saturate to
//!   32 bits, a NaN the most negative for `lrint` and nought for `lround`, where the host's 64-bit
//!   answer was cut to its low word.
//!
//! And where the device's single was the double's rounded on more of the case's inputs than the
//! host's single was -- `atanf` on all but two, `exp2f` on all, `coshf` on all but one, and π and
//! π/2, which the host's singles round toward nought, for `asinf` and `acosf` too -- the single is
//! the host's double rounded. `atan2f` keeps the host's single but where an operand is a nought, a
//! denormal or an infinity, whose answers are those constants. The other singles stay the host's,
//! which were as near the device's as the double's rounded or nearer (`sinf`, `tanf`, `expm1f`).

use core::ffi::c_int;

use crate::floating_point;

const SIGN64: u64 = 0x8000_0000_0000_0000;
const EXPONENT64: u64 = 0x7FF0_0000_0000_0000;
const FRACTION64: u64 = 0x000F_FFFF_FFFF_FFFF;
const QUIET64: u64 = 0x0008_0000_0000_0000;
const SIGN32: u32 = 0x8000_0000;
const EXPONENT32: u32 = 0x7F80_0000;
const FRACTION32: u32 = 0x007F_FFFF;

/// What the device's `fmod` answers where it is invalid: a divisor of nought, or an infinity divided.
pub const FMOD_INVALID: u64 = 0x7FFC_0000_0000_0000;
/// What the device's `powf` answers for a negative base and a power that is not whole: a
/// signalling NaN.
pub const POWF_INVALID: u32 = 0x7F80_00FF;

/// FPSCR's rounding mode, bits 22 and 23: to nearest, up, down, toward nought.
const RMODE_SHIFT: u32 = 22;

unsafe extern "C" {
    fn atan(x: f64) -> f64;
    fn asin(x: f64) -> f64;
    fn acos(x: f64) -> f64;
    fn exp2(x: f64) -> f64;
    fn cosh(x: f64) -> f64;
    fn ldexp(x: f64, e: c_int) -> f64;
}

pub fn denormal64(x: f64) -> bool {
    let b = x.to_bits();
    b & EXPONENT64 == 0 && b & FRACTION64 != 0
}

pub fn denormal32(x: f32) -> bool {
    let b = x.to_bits();
    b & EXPONENT32 == 0 && b & FRACTION32 != 0
}

/// A denormal as a nought of its sign, and anything else as it is: what FZ makes of an operand,
/// made here whatever FPCR says.
pub fn flush64(x: f64) -> f64 {
    if denormal64(x) { f64::from_bits(x.to_bits() & SIGN64) } else { x }
}

pub fn flush32(x: f32) -> f32 {
    if denormal32(x) { f32::from_bits(x.to_bits() & SIGN32) } else { x }
}

/// `sin`, `cos` and `tan`: an infinity a quiet NaN of its own sign, a denormal a nought, and the
/// rest correctly rounded where FPSCR rounds to nearest, as the device's were
/// ([`super::correctly_rounded`]), and the host's where it does not or where that cannot say.
pub fn trigonometric(
    x: f64,
    fpscr: u32,
    rounded: fn(f64) -> Option<f64>,
    host: unsafe extern "C" fn(f64) -> f64,
) -> f64 {
    if x.is_infinite() {
        return f64::from_bits(x.to_bits() | QUIET64);
    }
    let x = flush64(x);
    if (fpscr >> RMODE_SHIFT) & 3 == 0
        && let Some(y) = rounded(x)
    {
        return y;
    }
    // SAFETY: the host's libm, which reads its argument and nothing else.
    unsafe { host(x) }
}

/// `atan`: a denormal a nought, and the rest as `sin` is.
pub fn atan_rounded(x: f64, fpscr: u32) -> f64 {
    let x = flush64(x);
    if (fpscr >> RMODE_SHIFT) & 3 == 0
        && let Some(y) = super::correctly_rounded::atan(x)
    {
        return y;
    }
    // SAFETY: the host's libm, which reads its argument and nothing else.
    unsafe { atan(x) }
}

/// `fmod` where the host's would make a NaN of two operands that are not: the device's own.
pub fn fmod_invalid(x: f64, y: f64) -> bool {
    !x.is_nan() && !y.is_nan() && (x.is_infinite() || y.to_bits() & !SIGN64 == 0)
}

/// `powf` where the device's answers [`POWF_INVALID`]: a finite base below nought and a finite
/// power that is not whole. A denormal base is nought where FZ reads it so, as the compare does.
pub fn powf_invalid(x: f32, y: f32) -> bool {
    x < 0.0 && x.is_finite() && y.is_finite() && y.trunc() != y
}

/// `fmin` and `fmax` where an operand is a denormal: the device's compares and answers the operand
/// it chose as it is -- the compare reading a denormal as nought where FZ is set, as VFP's does --
/// and the host's answer otherwise, which under FZ is the flushed operand.
pub fn chosen(x: f64, y: f64, least: bool, host: f64) -> f64 {
    if !(denormal64(x) || denormal64(y)) || x.is_nan() || y.is_nan() {
        return host;
    }
    let (lo, hi) = if x < y {
        (x, y)
    } else if y < x {
        (y, x)
    } else {
        return host;
    };
    if least { lo } else { hi }
}

/// `ldexp`: a denormal operand made a number first, as the device's does under FZ too, and a
/// denormal answer nought of its sign, as the device's is under FZ clear too.
pub fn scaled(x: f64, e: i32) -> f64 {
    let b = x.to_bits();
    let (x, e) = if denormal64(x) {
        // The fraction moved up to the hidden bit's place, and the exponent moved down as far.
        let fraction = b & FRACTION64;
        let shift = fraction.leading_zeros().saturating_sub(11);
        let normal = (b & SIGN64) | (1023u64 << 52) | (fraction.wrapping_shl(shift) & FRACTION64);
        // 2^-1022 is the exponent a denormal is scaled by, and each place of the shift one more.
        let by = (-1022i32).saturating_sub(shift as i32);
        (f64::from_bits(normal), e.saturating_add(by))
    } else {
        (x, e)
    };
    // SAFETY: the host's libm, which reads its arguments and nothing else.
    flush64(unsafe { ldexp(x, e) })
}

/// `modf` and `modff` of a denormal: itself, and a whole part of nought of its sign.
pub fn modf_denormal(x: f64) -> Option<(f64, f64)> {
    denormal64(x).then(|| (x, f64::from_bits(x.to_bits() & SIGN64)))
}

pub fn modff_denormal(x: f32) -> Option<(f32, f32)> {
    denormal32(x).then(|| (x, f32::from_bits(x.to_bits() & SIGN32)))
}

/// A single answered as the host's double of it, rounded: where its answer is not a number, the
/// host's single's, whose NaN that is.
fn through_double(x: f32, double: unsafe extern "C" fn(f64) -> f64, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    // SAFETY: the host's libm, which reads its argument and nothing else.
    let r = floating_point::narrow(unsafe { double(floating_point::widen(x)) });
    // SAFETY: as above.
    if r.is_nan() { unsafe { single(x) } } else { r }
}

/// `atanf`: a denormal a nought, and the double's rounded.
pub fn atanf(x: f32, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    through_double(flush32(x), atan, single)
}

/// `asinf`: a denormal itself, and the double's rounded.
pub fn asinf(x: f32, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    if denormal32(x) { x } else { through_double(x, asin, single) }
}

pub fn acosf(x: f32, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    through_double(x, acos, single)
}

pub fn exp2f(x: f32, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    through_double(x, exp2, single)
}

pub fn coshf(x: f32, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    through_double(x, cosh, single)
}

/// `atan2f`: where an operand is a nought or an infinity the answer is nought or a multiple of π/4,
/// rounded to nearest as the device's are, which is the double's rounded; the host's otherwise.
pub fn atan2f(
    y: f32,
    x: f32,
    double: unsafe extern "C" fn(f64, f64) -> f64,
    single: unsafe extern "C" fn(f32, f32) -> f32,
) -> f32 {
    // A denormal is one too: under FZ the host's single reads it as nought, and under FZ clear the
    // answer is the constant's all the same, rounded.
    let special = |v: f32| v.is_infinite() || flush32(v).to_bits() & !SIGN32 == 0;
    if (special(y) || special(x)) && !y.is_nan() && !x.is_nan() {
        // SAFETY: the host's libm, which reads its arguments and nothing else.
        return floating_point::narrow(unsafe { double(floating_point::widen(y), floating_point::widen(x)) });
    }
    // SAFETY: as above.
    unsafe { single(y, x) }
}

/// `tanhf`: a nought or a denormal of either sign plus nought.
pub fn tanhf(x: f32, single: unsafe extern "C" fn(f32) -> f32) -> f32 {
    if flush32(x).to_bits() & !SIGN32 == 0 {
        return 0.0;
    }
    // SAFETY: the host's libm, which reads its argument and nothing else.
    unsafe { single(x) }
}

/// `lrint`: the double to a 32-bit integer rounded as FPSCR says, saturated, by the conversion that
/// raises the flags ARM's does -- invalid alone where it saturates, inexact where it was not whole
/// -- and a NaN the most negative.
pub fn lrint(x: f64, fpscr: u32) -> i32 {
    let r = match (fpscr >> RMODE_SHIFT) & 3 {
        0 => floating_point::to_s32_nearest(x),
        1 => floating_point::to_s32_up(x),
        2 => floating_point::to_s32_down(x),
        _ => floating_point::to_s32_zero(x),
    };
    if x.is_nan() { i32::MIN } else { r }
}

/// `llrint`: the same to 64 bits.
pub fn llrint(x: f64, fpscr: u32) -> i64 {
    let r = match (fpscr >> RMODE_SHIFT) & 3 {
        0 => floating_point::to_s64_nearest(x),
        1 => floating_point::to_s64_up(x),
        2 => floating_point::to_s64_down(x),
        _ => floating_point::to_s64_zero(x),
    };
    if x.is_nan() { i64::MIN } else { r }
}

/// `lround`: to the nearest with a half away from nought, saturated to 32 bits and a NaN nought --
/// the conversion that does that, and its flags -- but nought for plus infinity and the largest
/// doubles: the device answered nought for both, and the most positive for 1e300.
pub fn lround(x: f64) -> i32 {
    let r = floating_point::to_s32_away(x);
    if x >= f64::from_bits(0x7FE0_0000_0000_0000) { 0 } else { r }
}

/// `lgamma` of minus nought: minus infinity, which the device answers where the host's is plus.
pub fn lgamma_minus_zero(x: f64) -> bool {
    x.to_bits() == SIGN64
}

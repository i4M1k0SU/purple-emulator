//! `IOS32_FPWATCH`: the first floats that leave any sane range, each named by the pc that made it.
//!
//! A guest's audio that turns to noise has, somewhere, a float that grew out of anything a sample
//! can be, and what is wanted is the instruction that made the first of them out of operands that
//! were still sane. So an arithmetic instruction on singles whose result is past a thousand
//! million in size, from two operands that were not, is a birth, and the first forty of each kind
//! are a line on stderr -- one kind for the scalar instructions and one for NEON, of which lane 0
//! alone is looked at: scalar code written on D registers leaves the other lane holding whatever
//! was there, and what is made of that nobody reads.
//!
//! The lines are the ones the C++ interpreter printed, to the byte: a user of the switch reads
//! them with the same eyes and the same scripts. That is why a number is printed here as C's
//! `%g` prints one, by [`General`].
//!
//! The switch is asked by the host, once a process, and handed to a run as a flag
//! ([`watching`]); a run without it tests one bit where it makes a single, and nothing else.

use core::fmt;
use core::sync::atomic::{AtomicU32, Ordering};
use std::io::Write;

use crate::state::Interpreter;

/// `Interpreter::run_flags`: `IOS32_INTERPRETER_FPWATCH`.
const RUN_FPWATCH: u8 = 1 << 3;

/// How many births of a kind are said.
const SAID: u32 = 40;

/// Past this in size a single is no sample, no coordinate and no colour.
const SANE: f32 = 1.0e9;

static SCALAR_BIRTHS: AtomicU32 = AtomicU32::new(0);
static VECTOR_BIRTHS: AtomicU32 = AtomicU32::new(0);

/// Whether this run reports births.
#[inline(always)]
pub(crate) fn watching(cx: &Interpreter) -> bool {
    cx.run_flags & RUN_FPWATCH != 0
}

/// Whether `result` is a birth: out of range, from operands that were in it. A NaN is neither
/// past the range nor inside it, so a NaN made is no birth and one consumed makes none.
fn born(result: f32, a: f32, b: f32) -> bool {
    result.abs() > SANE && a.abs() <= SANE && b.abs() <= SANE
}

/// The number of this birth among its kind, while it is one of those that are said.
fn count(births: &AtomicU32) -> Option<u32> {
    // Counted past the last one said and no further, so that a guest that makes them for an hour
    // does not wrap the count back into the said ones.
    let seen = births.load(Ordering::Relaxed);
    if seen > SAID {
        return None;
    }
    let number = births.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
    (number <= SAID).then_some(number)
}

fn say(line: fmt::Arguments) {
    // One write a line, as an unbuffered stream makes of one printf. A stderr that cannot be
    // written to has nobody reading it.
    let _ = std::io::stderr().write_all(line.to_string().as_bytes());
}

/// A scalar arithmetic instruction on singles made `result` of `a` and `b`. `acc` is what the
/// destination held, for the forms that accumulate.
#[cold]
#[inline(never)]
pub(crate) fn scalar(cx: &Interpreter, op: u16, a: f32, b: f32, acc: Option<f32>, result: f32) {
    if !born(result, a, b) {
        return;
    }
    if let Some(number) = count(&SCALAR_BIRTHS) {
        say(format_args!(
            "ios32: fpwatch birth {number} at {} op={op} a={} b={} acc={} -> {}\n",
            Hex(cx.stop_pc),
            General(a),
            General(b),
            General(acc.unwrap_or(0.0)),
            General(result),
        ));
    }
}

/// A NEON arithmetic instruction on singles made `z` of `x` and `y` in lane 0.
#[cold]
#[inline(never)]
pub(crate) fn vector(cx: &Interpreter, op: u16, x: f32, y: f32, z: f32) {
    if !born(z, x, y) {
        return;
    }
    if let Some(number) = count(&VECTOR_BIRTHS) {
        say(format_args!(
            "ios32: fpwatch neon-birth {number} at {} op={op} lane=0 x={} y={} -> {}\n",
            Hex(cx.stop_pc),
            General(x),
            General(y),
            General(z),
        ));
    }
}

/// C's `%#x`: nought is `0`, and anything else has its `0x`.
struct Hex(u32);

impl fmt::Display for Hex {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.0 == 0 { f.write_str("0") } else { write!(f, "{:#x}", self.0) }
    }
}

/// C's `%g` of a single passed to `printf`, which is the single widened: six significant digits,
/// correctly rounded; the exponent form where the exponent is below -4 or six and up; and no
/// trailing noughts in either.
struct General(f32);

impl fmt::Display for General {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let v = f64::from(self.0);
        if v.is_nan() {
            // The C library this was printed by says no sign of a NaN.
            return f.write_str("nan");
        }
        if v.is_infinite() {
            return f.write_str(if v < 0.0 { "-inf" } else { "inf" });
        }
        if v == 0.0 {
            return f.write_str(if v.is_sign_negative() { "-0" } else { "0" });
        }
        // The six digits and the exponent they are rounded to, which is the one `%g` chooses by.
        let scientific = format!("{v:.5e}");
        let Some((digits, exponent)) = scientific.split_once('e') else {
            return f.write_str(&scientific);
        };
        let exponent: i32 = exponent.parse().unwrap_or(0);
        let trimmed = |digits: &str| -> String {
            if digits.contains('.') {
                digits.trim_end_matches('0').trim_end_matches('.').to_owned()
            } else {
                digits.to_owned()
            }
        };
        if !(-4..6).contains(&exponent) {
            let sign = if exponent < 0 { '-' } else { '+' };
            return write!(f, "{}e{sign}{:02}", trimmed(digits), exponent.unsigned_abs());
        }
        let places = usize::try_from(5i32.saturating_sub(exponent)).unwrap_or(0);
        f.write_str(&trimmed(&format!("{v:.places$}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What `printf("%g", (double)x)` prints on the host this is built for, for values of every
    /// shape the two forms have: each pair was printed by the C library.
    #[test]
    fn a_number_is_printed_as_percent_g_prints_it() {
        let cases: &[(f32, &str)] = &[
            (0.0, "0"),
            (-0.0, "-0"),
            (1.0, "1"),
            (-1.5, "-1.5"),
            (100000.0, "100000"),
            (999999.0, "999999"),
            (999999.5, "1e+06"),
            (1000000.0, "1e+06"),
            (1234567.0, "1.23457e+06"),
            (1.0e9, "1e+09"),
            (1.5e9, "1.5e+09"),
            (-2.5e10, "-2.5e+10"),
            (3.4028235e38, "3.40282e+38"),
            (0.0001, "0.0001"),
            (0.00012345678, "0.000123457"),
            (0.00009999999, "0.0001"),
            (1.0e-5, "1e-05"),
            (f32::MIN_POSITIVE, "1.17549e-38"),
            (1.0e-45, "1.4013e-45"),
            (0.1, "0.1"),
            (123.456, "123.456"),
            (123456.7, "123457"),
            (2.0f32.powi(30), "1.07374e+09"),
            (f32::INFINITY, "inf"),
            (f32::NEG_INFINITY, "-inf"),
            (f32::NAN, "nan"),
            (-f32::NAN, "nan"),
        ];
        for (value, printed) in cases {
            assert_eq!(General(*value).to_string(), *printed, "{value:e}");
        }
    }

    #[test]
    fn an_address_is_printed_as_percent_hash_x_prints_it() {
        assert_eq!(
            (Hex(0).to_string(), Hex(0x1234).to_string(), Hex(u32::MAX).to_string()),
            ("0".into(), "0x1234".into(), "0xffffffff".into())
        );
    }

    #[test]
    fn a_birth_is_a_result_out_of_range_from_operands_in_it() {
        assert!(born(2.0e9, 5.0e4, 4.0e4) && born(f32::NEG_INFINITY, 1.0, 0.0));
        assert!(!born(2.0e9, 2.0e9, 1.0) && !born(1.0e9, 1.0, 1.0) && !born(f32::NAN, 1.0, 1.0));
        assert!(!born(f32::INFINITY, f32::NAN, 1.0));
    }

    #[test]
    fn forty_of_a_kind_are_numbered_and_the_rest_are_not() {
        let births = AtomicU32::new(0);
        let numbers: Vec<_> = (0..45).filter_map(|_| count(&births)).collect();
        assert_eq!(numbers, (1..=40).collect::<Vec<_>>());
        assert_eq!(births.load(Ordering::Relaxed), 41);
    }
}

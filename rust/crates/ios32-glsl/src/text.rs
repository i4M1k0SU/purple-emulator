//! Bytes as the translator handles them: a shader is whatever the guest passed to glShaderSource, and
//! nothing says it is UTF-8. Everything here answers as the C library did in the "C" locale, where
//! only ASCII has a class, and as `std::string` did for the same call.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// A translation that stopped, with what it says. The text is the link log a guest reads.
#[derive(Debug)]
pub(crate) struct GlslError(pub(crate) Vec<u8>);

/// The link log for a Rust caller's log: a shader's bytes are not always UTF-8, and a run of them that
/// is not is written as one replacement character. Nothing the translation decides reads it.
impl fmt::Display for GlslError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for chunk in self.0.utf8_chunks() {
            f.write_str(chunk.valid())?;
            if !chunk.invalid().is_empty() {
                f.write_str("\u{FFFD}")?;
            }
        }
        Ok(())
    }
}

impl std::error::Error for GlslError {}

pub(crate) type R<T> = Result<T, GlslError>;

pub(crate) fn fail<T>(message: Vec<u8>) -> R<T> {
    Err(GlslError(message))
}

/// How deep a source may nest: statements in statements, brackets in brackets, one operator's
/// operand in another's, a macro's expansion in a macro's, the parentheses of an `#if`.
///
/// Everything that reads a shader here calls itself for what is nested, and a level is a few
/// hundred bytes of the stack to a few thousand; a thread that is not the first has half a megabyte
/// in all, and a guest may link from any of its threads. Running out of stack is no panic and no
/// refusal: it ends the process. With no limit fifty thousand '(' in a row -- a hundred kilobytes
/// of source -- did, in the parser, in the emitter or in the drop of the tree, whichever ran out
/// first. So a source nested deeper than this is refused in words. docs/graphics.md (How deep a
/// shader may nest) has what a level costs, measured, and what shaders that shipped come to: seven
/// brackets deep and eleven operators in a row at the most, in the ones read when this was chosen.
/// It was 64 while the parser handed a node up its calls by value; handed a pointer, a level of
/// it costs half as much, and 128 deep costs what 64 did.
pub(crate) const NEST_LIMIT: u32 = 128;

pub(crate) type Names = BTreeSet<Vec<u8>>;
pub(crate) type Map<V> = BTreeMap<Vec<u8>, V>;

/// One piece of a text put together from several: bytes as they are, a number in decimal.
pub(crate) trait Piece {
    fn put(&self, out: &mut Vec<u8>);
}

impl Piece for [u8] {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(self);
    }
}

impl<const N: usize> Piece for [u8; N] {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(self);
    }
}

impl Piece for Vec<u8> {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(self);
    }
}

impl Piece for str {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(self.as_bytes());
    }
}

impl<T: Piece + ?Sized> Piece for &T {
    fn put(&self, out: &mut Vec<u8>) {
        (**self).put(out);
    }
}

macro_rules! decimal_piece {
    ($($t:ty),*) => {$(
        impl Piece for $t {
            fn put(&self, out: &mut Vec<u8>) {
                out.extend_from_slice(self.to_string().as_bytes());
            }
        }
    )*};
}
decimal_piece!(i32, i64, u32, usize);

/// The pieces end to end, each evaluated in the order written.
macro_rules! cat {
    ($($piece:expr),* $(,)?) => {{
        let mut out: Vec<u8> = Vec::new();
        $( $crate::text::Piece::put(&$piece, &mut out); )*
        out
    }};
}
pub(crate) use cat;

pub(crate) fn is_alpha(c: u8) -> bool {
    c.is_ascii_alphabetic()
}

pub(crate) fn is_digit(c: u8) -> bool {
    c.is_ascii_digit()
}

pub(crate) fn is_alnum(c: u8) -> bool {
    c.is_ascii_alphanumeric()
}

/// C's isspace: the vertical tab is one, which `u8::is_ascii_whitespace` leaves out.
pub(crate) fn is_space(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | 0x0b | 0x0c | b'\r')
}

pub(crate) fn id_start(c: u8) -> bool {
    is_alpha(c) || c == b'_'
}

pub(crate) fn id_cont(c: u8) -> bool {
    is_alnum(c) || c == b'_'
}

/// The byte at `i`, or NUL past the end, which is what a C string has there.
pub(crate) fn at(s: &[u8], i: usize) -> u8 {
    s.get(i).copied().unwrap_or(0)
}

/// `s` from `from` on; empty when `from` is past the end.
pub(crate) fn tail(s: &[u8], from: usize) -> &[u8] {
    s.get(from..).unwrap_or(&[])
}

/// `s[from..to]`, with both ends held inside `s`.
pub(crate) fn span(s: &[u8], from: usize, to: usize) -> &[u8] {
    let to = to.min(s.len());
    s.get(from.min(to)..to).unwrap_or(&[])
}

/// Whether `pattern` stands at `i` in `s`.
pub(crate) fn stands_at(s: &[u8], i: usize, pattern: &[u8]) -> bool {
    tail(s, i).starts_with(pattern)
}

/// Where `needle` first stands in `s` at or after `from`.
pub(crate) fn find(s: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    if needle.is_empty() {
        return (from <= s.len()).then_some(from);
    }
    tail(s, from).windows(needle.len()).position(|w| w == needle).map(|p| p + from)
}

pub(crate) fn find_byte(s: &[u8], needle: u8, from: usize) -> Option<usize> {
    tail(s, from).iter().position(|&c| c == needle).map(|p| p + from)
}

/// Without the spaces, tabs and carriage returns at either end -- and no other white space.
pub(crate) fn trim(s: &[u8]) -> &[u8] {
    let blank = |c: &u8| matches!(*c, b' ' | b'\t' | b'\r');
    let Some(a) = s.iter().position(|c| !blank(c)) else { return &[] };
    let b = s.iter().rposition(|c| !blank(c)).unwrap_or(a);
    span(s, a, b + 1)
}

/// The words of `s` as `operator>>` reads them: split at C's white space.
pub(crate) fn words(s: &[u8]) -> impl Iterator<Item = &[u8]> {
    s.split(|&c| is_space(c)).filter(|w| !w.is_empty())
}

/// C's strtol in base ten, as atoi and atoll use it: white space, a sign, digits, and the long's
/// nearest end for a number past it.
fn strtol10(s: &[u8]) -> i64 {
    let mut i = 0;
    while is_space(at(s, i)) {
        i += 1;
    }
    let negative = at(s, i) == b'-';
    if negative || at(s, i) == b'+' {
        i += 1;
    }
    // Gathered below zero, where there is room for the most negative long.
    let mut v: i64 = 0;
    let mut over = false;
    while is_digit(at(s, i)) {
        let d = i64::from(at(s, i) - b'0');
        match v.checked_mul(10).and_then(|x| x.checked_sub(d)) {
            Some(x) => v = x,
            None => over = true,
        }
        i += 1;
    }
    if over {
        return if negative { i64::MIN } else { i64::MAX };
    }
    if negative { v } else { v.checked_neg().unwrap_or(i64::MAX) }
}

/// C's atoi: strtol, and the low half of what it answers.
pub(crate) fn atoi(s: &[u8]) -> i32 {
    strtol10(s) as i32
}

/// C's atoll.
pub(crate) fn atoll(s: &[u8]) -> i64 {
    strtol10(s)
}

/// C's strtoll over digits that are letters and numbers only, for the three bases the #if evaluator
/// asks in; `None` unless every byte was part of the number. A number past the long long's end is
/// its end.
pub(crate) fn strtoll_whole(digits: &[u8], base: u32) -> Option<i64> {
    let mut i = 0;
    // In base sixteen a second "0x" is the number's own prefix, when a digit follows it.
    if base == 16 && at(digits, 0) == b'0' && matches!(at(digits, 1), b'x' | b'X') && at(digits, 2).is_ascii_hexdigit()
    {
        i = 2;
    }
    let start = i;
    let mut v: i64 = 0;
    let mut over = false;
    while let Some(d) = char::from(at(digits, i)).to_digit(base) {
        match v.checked_mul(i64::from(base)).and_then(|x| x.checked_add(i64::from(d))) {
            Some(x) => v = x,
            None => over = true,
        }
        i += 1;
    }
    if i == start || i != digits.len() {
        return None;
    }
    Some(if over { i64::MAX } else { v })
}

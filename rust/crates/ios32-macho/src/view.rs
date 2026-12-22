//! A bounds-checked window on the file, and a cursor that reads it in order: a field at a time, a
//! name, and the two variable-length integers a dyld stream is made of.

use std::collections::TryReserveError;
use std::fmt;

use crate::FileRange;

/// Why a binary was refused, or one of its tables could not be read, in the sentence the importer
/// shows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
    /// A refusal the C++ reader makes too: the same bytes it throws in a `LowerError`.
    Refused(String),
    /// A refusal that reader does not make: an input it would answer by running out of memory or of
    /// stack, which is refused here with a sentence instead. Nothing well-formed meets one.
    Guarded(String),
}

impl Error {
    pub fn text(&self) -> &str {
        match self {
            Error::Refused(text) | Error::Guarded(text) => text,
        }
    }

    pub fn into_text(self) -> String {
        match self {
            Error::Refused(text) | Error::Guarded(text) => text,
        }
    }
}

/// The sentence, whichever kind of refusal it is: the importer shows the one and tells the kinds
/// apart by the variant.
impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.text())
    }
}

impl std::error::Error for Error {}

pub type Res<T> = Result<T, Error>;

/// A refusal the C++ reader makes too, in its words.
pub fn fail<T>(text: impl Into<String>) -> Res<T> {
    Err(Error::Refused(text.into()))
}

/// A refusal of this reader alone. See `Error::Guarded`.
pub fn guard<T>(text: impl Into<String>) -> Res<T> {
    Err(Error::Guarded(text.into()))
}

impl From<TryReserveError> for Error {
    fn from(_: TryReserveError) -> Self {
        Error::Guarded("out of memory reading the binary".into())
    }
}

/// One more element on a list whose length the file decides: the allocation is allowed to fail.
pub fn push<T>(list: &mut Vec<T>, item: T) -> Res<()> {
    list.try_reserve(1)?;
    list.push(item);
    Ok(())
}

/// `%#llx`: no prefix on a zero, which is how printf writes it.
pub fn hex(v: u64) -> String {
    if v == 0 { "0".into() } else { format!("{v:#x}") }
}

/// The refusal of a read past the end, made out of line: every byte of a stream is a read, and the
/// sentence is made for one of them at most. Inline, its formatting kept each read a call.
#[cold]
#[inline(never)]
fn past_end<T>(off: usize) -> Res<T> {
    fail(format!("read past end of file at {}", hex(off as u64)))
}

/// The window. Offsets are `usize` as the C++ reader's are `size_t`; a field's own arithmetic is done
/// by the caller in the width that reader does it in, and where a sum of two 32-bit fields wraps there
/// it is made with `wrapping_add` here.
#[derive(Clone, Copy, Debug, Default)]
pub struct View<'a>(pub &'a [u8]);

impl<'a> View<'a> {
    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    fn bytes<const N: usize>(&self, off: usize) -> Res<[u8; N]> {
        let got = off.checked_add(N).and_then(|end| self.0.get(off..end)).and_then(|s| <[u8; N]>::try_from(s).ok());
        match got {
            Some(b) => Ok(b),
            None => past_end(off),
        }
    }

    pub fn u8(&self, off: usize) -> Res<u8> {
        Ok(u8::from_le_bytes(self.bytes(off)?))
    }

    pub fn u16(&self, off: usize) -> Res<u16> {
        Ok(u16::from_le_bytes(self.bytes(off)?))
    }

    pub fn u32(&self, off: usize) -> Res<u32> {
        Ok(u32::from_le_bytes(self.bytes(off)?))
    }

    /// The low word is read first, so a field that straddles the end names the half that is missing.
    pub fn u64(&self, off: usize) -> Res<u64> {
        let lo = self.u32(off)?;
        let hi = self.u32(off.wrapping_add(4))?;
        Ok(u64::from(lo) | (u64::from(hi) << 32))
    }

    /// Fat headers are the one big-endian structure in the file.
    pub fn be32(&self, off: usize) -> Res<u32> {
        Ok(u32::from_be_bytes(self.bytes(off)?))
    }

    /// Clamps rather than refusing, which is what a Mach-O needs: a segment may legitimately claim
    /// more file than a stripped-down copy still holds.
    pub fn slice(&self, off: usize, len: usize) -> View<'a> {
        let all = self.0;
        let Some(rest) = all.get(off..) else { return View(all.get(all.len()..).unwrap_or(&[])) };
        View(rest.get(..len).unwrap_or(rest))
    }

    /// A NUL-terminated string, without its NUL; refused when the terminator is not in the window.
    pub fn cstr(&self, off: usize) -> Res<&'a [u8]> {
        let all = self.0;
        let Some(rest) = all.get(off..) else {
            return fail(format!("string offset {} past end of file", hex(off as u64)));
        };
        match rest.iter().position(|&b| b == 0) {
            Some(n) => Ok(rest.get(..n).unwrap_or(rest)),
            None => fail(format!("unterminated string at {}", hex(off as u64))),
        }
    }

    /// A fixed-width NUL-padded field, as segment and section names are stored: a name that fills
    /// the field has no terminator at all.
    pub fn fixed(&self, off: usize, len: usize) -> Res<&'a [u8]> {
        let all = self.0;
        let Some(field) = off.checked_add(len).and_then(|end| all.get(off..end)) else {
            return fail("name field past end of file");
        };
        let kept = field.iter().rposition(|&b| b != 0).map_or(0, |last| last + 1);
        Ok(field.get(..kept).unwrap_or(field))
    }

    /// The part of the file a range names, clamped as `slice` clamps.
    pub fn range(&self, r: FileRange) -> View<'a> {
        self.slice(r.offset as usize, r.size as usize)
    }
}

/// A place in a window that moves on past what it reads: how a dyld stream, an export trie node,
/// a load command's words and a symbol's record are read. A refusal names the place the read was
/// made at, counted from the window's start, as the C++ reader's offsets are.
#[derive(Clone, Copy, Debug)]
pub struct Cursor<'a> {
    view: View<'a>,
    pos: usize,
}

impl<'a> Cursor<'a> {
    pub fn new(view: View<'a>) -> Self {
        Self::at(view, 0)
    }

    pub fn at(view: View<'a>, pos: usize) -> Self {
        Cursor { view, pos }
    }

    pub fn pos(&self) -> usize {
        self.pos
    }

    /// Whether the place is at or past the window's end, where a stream stops.
    pub fn at_end(&self) -> bool {
        self.pos >= self.view.len()
    }

    /// On by `n` bytes, unread. The sum wraps as the C++'s `size_t` does; a place past the end is
    /// found by the next read or by `at_end`.
    pub fn skip(&mut self, n: usize) {
        self.pos = self.pos.wrapping_add(n);
    }

    pub fn u8(&mut self) -> Res<u8> {
        let b = self.view.u8(self.pos)?;
        self.pos = self.pos.wrapping_add(1);
        Ok(b)
    }

    pub fn u16(&mut self) -> Res<u16> {
        let v = self.view.u16(self.pos)?;
        self.pos = self.pos.wrapping_add(2);
        Ok(v)
    }

    pub fn u32(&mut self) -> Res<u32> {
        let v = self.view.u32(self.pos)?;
        self.pos = self.pos.wrapping_add(4);
        Ok(v)
    }

    /// A NUL-terminated string, refused as `View::cstr` refuses one, and the place left after its
    /// NUL.
    pub fn cstr(&mut self) -> Res<&'a [u8]> {
        let s = self.view.cstr(self.pos)?;
        self.pos += s.len() + 1;
        Ok(s)
    }

    /// The bytes up to a NUL or to the window's end, whichever comes first, and the place left after
    /// the NUL if there was one: a label of the export trie, which no reader refuses for running to
    /// the end.
    pub fn to_nul(&mut self) -> &'a [u8] {
        let rest = self.view.0.get(self.pos..).unwrap_or(&[]);
        match rest.iter().position(|&b| b == 0) {
            Some(n) => {
                self.pos += n + 1;
                rest.get(..n).unwrap_or(rest)
            }
            None => {
                self.pos += rest.len();
                rest
            }
        }
    }

    /// An unsigned LEB128.
    pub fn uleb128(&mut self) -> Res<u64> {
        let mut result = 0u64;
        let mut shift = 0u32;
        loop {
            let b = self.u8()?;
            if shift >= 64 {
                return fail("oversized ULEB128");
            }
            result |= u64::from(b & 0x7F) << shift;
            if b & 0x80 == 0 {
                return Ok(result);
            }
            shift += 7;
        }
    }

    /// A signed LEB128.
    pub fn sleb128(&mut self) -> Res<i64> {
        let mut result = 0u64;
        let mut shift = 0u32;
        loop {
            let b = self.u8()?;
            if shift >= 64 {
                return fail("oversized SLEB128");
            }
            result |= u64::from(b & 0x7F) << shift;
            shift += 7;
            if b & 0x80 == 0 {
                if b & 0x40 != 0 && shift < 64 {
                    result |= !0u64 << shift;
                }
                return Ok(result as i64);
            }
        }
    }
}

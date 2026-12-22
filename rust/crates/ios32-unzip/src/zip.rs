//! The container: the end-of-central-directory record, the directory's records, and the file they are
//! read from. Zip is little-endian on every field, on every platform that writes one.

use std::fs::File;
use std::io;
use std::os::unix::fs::FileExt;

use crate::names::starts_with_ignoring_case;

const SIG_LOCAL: u32 = 0x0403_4b50;
const SIG_CENTRAL: u32 = 0x0201_4b50;
const SIG_EOCD: u32 = 0x0605_4b50;
const SIG_ZIP64_EOCD: u32 = 0x0606_4b50;
const SIG_ZIP64_LOCATOR: u32 = 0x0706_4b50;

const CENTRAL_HEADER: usize = 46;
const LOCAL_HEADER: usize = 30;
const EOCD: usize = 22;
const ZIP64_LOCATOR: usize = 20;
const ZIP64_EOCD: usize = 56;

/// A zip's comment is a 16-bit length, so the record cannot start further back than this even in the
/// worst case.
const EOCD_SEARCH: usize = 0xFFFF + EOCD;

/// How much central directory to believe. Even a Unity game's .ipa keeps this under a megabyte; the
/// cap is here because the file came from somewhere else and the whole record is read into memory at
/// once.
const MAX_CENTRAL_DIRECTORY: u64 = 64 << 20;

/// The field of `N` bytes at `at`, or None where what was read does not reach that far: a field that
/// is not there is never a nought that could pass for one that is.
fn field<const N: usize>(b: &[u8], at: usize) -> Option<[u8; N]> {
    b.get(at..)?.first_chunk().copied()
}
fn le16(b: &[u8], at: usize) -> Option<u16> {
    field(b, at).map(u16::from_le_bytes)
}
fn le32(b: &[u8], at: usize) -> Option<u32> {
    field(b, at).map(u32::from_le_bytes)
}
fn le64(b: &[u8], at: usize) -> Option<u64> {
    field(b, at).map(u64::from_le_bytes)
}

/// The .ipa, open for reading, and how long it is.
pub(crate) struct Archive {
    pub file: File,
    pub size: u64,
}

impl Archive {
    /// Fills `dst` from `off`, or says why the file does not hold that much there. Nothing is asked of
    /// the file for no bytes.
    pub fn read_at(&self, off: u64, dst: &mut [u8]) -> io::Result<()> {
        if dst.is_empty() { Ok(()) } else { self.file.read_exact_at(dst, off) }
    }

    /// Where an entry's data starts, read from its local header: that repeats the name and the extra
    /// field at its own lengths, which need not be the central directory's. Its sizes are ignored on
    /// purpose: an entry written with a data descriptor carries zeroes in them, and the central
    /// directory is the authoritative copy either way. None where the header is not there or the data
    /// would run past the end of the file.
    ///
    /// The sums wrap, as the C++'s did: an offset that wraps back under the file's length is found out
    /// by the read that follows, after the member's file is made -- and the tree that leaves is in
    /// the record of what both readers left.
    pub fn data_start(&self, e: &Entry<'_>) -> Option<u64> {
        let mut local = [0u8; LOCAL_HEADER];
        self.read_at(e.offset, &mut local).ok()?;
        if le32(&local, 0)? != SIG_LOCAL {
            return None;
        }
        let at = e
            .offset
            .wrapping_add(LOCAL_HEADER as u64)
            .wrapping_add(u64::from(le16(&local, 26)?))
            .wrapping_add(u64::from(le16(&local, 28)?));
        (at.wrapping_add(e.compressed) <= self.size).then_some(at)
    }
}

/// How a member's bytes lie in the archive.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Method {
    Stored,
    Deflated,
    /// Anything else, by its number: nothing this can open.
    Other(u16),
}

impl From<u16> for Method {
    fn from(number: u16) -> Method {
        match number {
            0 => Method::Stored,
            8 => Method::Deflated,
            other => Method::Other(other),
        }
    }
}

/// One record of the central directory, its name still in the buffer it was read from: the names are
/// walked three times and there can be tens of thousands.
pub(crate) struct Entry<'a> {
    pub name: &'a [u8],
    /// The bytes the member takes in the archive, and the bytes it decodes to.
    pub compressed: u64,
    pub size: u64,
    pub offset: u64,
    pub crc: u32,
    pub external: u32,
    pub method: Method,
    pub flags: u16,
    pub made_by: u16,
}

impl<'a> Entry<'a> {
    pub fn is_directory(&self) -> bool {
        self.name.last() == Some(&b'/') || self.external & 0x10 != 0
    }

    /// The unix mode is only there when a unix tool wrote the archive; the high byte of "version made
    /// by" is what says so.
    pub fn is_symlink(&self) -> bool {
        (self.made_by >> 8) == 3 && (self.external >> 16) & 0o170000 == 0o120000
    }

    /// Bit 0 is the old password, bit 6 the strong encryption that replaced it. Neither is anything
    /// this can open.
    pub fn is_encrypted(&self) -> bool {
        self.flags & 0x41 != 0
    }

    /// Stored or deflated: the two ways of lying in an archive this reads.
    pub fn is_supported(&self) -> bool {
        match self.method {
            Method::Stored | Method::Deflated => true,
            Method::Other(_) => false,
        }
    }

    /// Where this entry goes inside the bundle whose members begin with `prefix`, or None for an
    /// entry of something else. Empty for the bundle's own directory entry, which is the destination
    /// itself and already exists.
    pub fn inside(&self, prefix: &[u8]) -> Option<&'a [u8]> {
        if !starts_with_ignoring_case(self.name, prefix) {
            return None;
        }
        let rel = self.name.get(prefix.len()..)?;
        Some(rel.strip_suffix(b"/").unwrap_or(rel))
    }

    /// The record at the start of `p`, and what follows it. None for one that does not begin where it
    /// should or does not fit.
    fn read(p: &'a [u8]) -> Option<(Entry<'a>, &'a [u8])> {
        if le32(p, 0)? != SIG_CENTRAL {
            return None;
        }
        let name_len = usize::from(le16(p, 28)?);
        let extra_len = usize::from(le16(p, 30)?);
        let comment_len = usize::from(le16(p, 32)?);
        let (record, rest) = p.split_at_checked(CENTRAL_HEADER + name_len + extra_len + comment_len)?;
        let (name, after) = record.get(CENTRAL_HEADER..)?.split_at_checked(name_len)?;
        let mut e = Entry {
            name,
            made_by: le16(p, 4)?,
            flags: le16(p, 8)?,
            method: Method::from(le16(p, 10)?),
            crc: le32(p, 16)?,
            compressed: u64::from(le32(p, 20)?),
            size: u64::from(le32(p, 24)?),
            external: le32(p, 38)?,
            offset: u64::from(le32(p, 42)?),
        };
        // Zip64 widens exactly the fields that were saturated, in a fixed order and with no field for
        // the ones that were not. Files this large are not the reason it turns up -- an archive with
        // more than 65535 entries carries it too, and so does anything written by a tool that simply
        // always does.
        if let Some(mut wide) = zip64_extra(after.get(..extra_len)?) {
            for narrow in [&mut e.size, &mut e.compressed, &mut e.offset] {
                if *narrow == 0xFFFF_FFFF
                    && let Some((value, rest)) = wide.split_first_chunk()
                {
                    *narrow = u64::from_le_bytes(*value);
                    wide = rest;
                }
            }
        }
        Some((e, rest))
    }
}

/// The body of the first zip64 field among a record's extra fields, each an id, a length and that
/// many bytes. None where there is none before the fields end or stop fitting.
fn zip64_extra(mut extra: &[u8]) -> Option<&[u8]> {
    loop {
        let id = le16(extra, 0)?;
        let (body, rest) = extra.get(4..)?.split_at_checked(usize::from(le16(extra, 2)?))?;
        if id == 0x0001 {
            return Some(body);
        }
        extra = rest;
    }
}

/// A record of the central directory that does not fit or does not begin where it should.
#[derive(Debug)]
pub(crate) struct Malformed;

/// The records of a central directory, in place. Ends at the end, where what is left is shorter than
/// a record, and after the first record that is [`Malformed`].
pub(crate) struct Entries<'a> {
    rest: &'a [u8],
}

impl<'a> Entries<'a> {
    pub fn new(central: &'a [u8]) -> Self {
        Entries { rest: central }
    }
}

impl<'a> Iterator for Entries<'a> {
    type Item = Result<Entry<'a>, Malformed>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.rest.len() < CENTRAL_HEADER {
            return None;
        }
        let Some((e, rest)) = Entry::read(self.rest) else {
            self.rest = &[];
            return Some(Err(Malformed));
        };
        self.rest = rest;
        Some(Ok(e))
    }
}

/// Where the central directory is.
pub(crate) struct Directory {
    pub offset: u64,
    pub size: u64,
}

/// The directory a zip64 locator leads to: the record it names, where that is in the file and is
/// what it should be.
fn zip64_directory(archive: &Archive, locator: &[u8]) -> Option<Directory> {
    if le32(locator, 0)? != SIG_ZIP64_LOCATOR {
        return None;
    }
    let at = le64(locator, 8)?;
    let mut record = [0u8; ZIP64_EOCD];
    if at.wrapping_add(ZIP64_EOCD as u64) > archive.size {
        return None;
    }
    archive.read_at(at, &mut record).ok()?;
    if le32(&record, 0)? != SIG_ZIP64_EOCD {
        return None;
    }
    Some(Directory { size: le64(&record, 40)?, offset: le64(&record, 48)? })
}

/// The central directory's place, from the end of the file backwards. None for a file with no
/// end-of-central-directory record whose comment reaches exactly the end of the file, and for a
/// directory that is past belief or past the end.
pub(crate) fn find_central_directory(archive: &Archive) -> Option<Directory> {
    let file_size = archive.size;
    if file_size < EOCD as u64 {
        return None;
    }
    let tail = usize::try_from(file_size).map_or(EOCD_SEARCH, |n| n.min(EOCD_SEARCH));
    let mut buf = Vec::new();
    buf.try_reserve_exact(tail).ok()?;
    buf.resize(tail, 0u8);
    archive.read_at(file_size - tail as u64, &mut buf).ok()?;

    // From the end, and only a record whose comment length reaches exactly the end of the file: the
    // four bytes of the signature turn up inside ordinary compressed data often enough to matter.
    let reaches_the_end = |at: usize, record: &[u8]| {
        le32(record, 0) == Some(SIG_EOCD)
            && le16(record, 20).is_some_and(|comment| at + EOCD + usize::from(comment) == tail)
    };
    let (at, record) = buf.windows(EOCD).enumerate().rev().find(|(at, record)| reaches_the_end(*at, record))?;

    let mut dir = Directory { size: u64::from(le32(record, 12)?), offset: u64::from(le32(record, 16)?) };
    let saturated = dir.size == 0xFFFF_FFFF || dir.offset == 0xFFFF_FFFF || le16(record, 10)? == 0xFFFF;
    // The locator sits immediately before the record it points at, which is the only way to find the
    // zip64 directory: the classic record holds the sentinel and nothing else.
    if saturated
        && let Some(locator) = at.checked_sub(ZIP64_LOCATOR).and_then(|from| buf.get(from..at))
        && let Some(wide) = zip64_directory(archive, locator)
    {
        dir = wide;
    }
    // The sum wraps, as the C++'s does: a directory that wraps back under the file's length is a zip
    // whose directory then cannot be read, and is refused as that.
    (dir.size <= MAX_CENTRAL_DIRECTORY && dir.offset.wrapping_add(dir.size) <= file_size).then_some(dir)
}

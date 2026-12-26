//! What an image is asked before anything reads it, and the bit a record that is worked out as it
//! is opened.

use ios32_ir::{NO_RECORD, Record};

use crate::{BIND_SIZE, EXPORT_SIZE, HEADER_SIZE, IMAGE_VERSION, MAGIC, SECTION_SIZE, SEGMENT_SIZE};

/// The header's words after the magic, by their place: `ImageHeader` is the magic and thirty 32-bit
/// words, packed.
#[derive(Clone, Copy)]
pub(crate) enum Word {
    Version = 0,
    NSeg = 5,
    OffSeg = 6,
    NSect = 7,
    OffSect = 8,
    NBind = 9,
    OffBind = 10,
    NFunc = 11,
    OffFunc = 12,
    NInit = 13,
    OffInit = 14,
    OffStr = 15,
    SzStr = 16,
    NCode = 17,
    OffCode = 18,
    NPcmap = 20,
    OffPcmap = 21,
    NExport = 22,
    OffExport = 23,
    NRebase = 24,
    OffRebase = 25,
    OffStandin = 29,
}

pub(crate) fn le32(bytes: &[u8], at: usize) -> u32 {
    bytes.get(at..).and_then(|b| b.first_chunk::<4>()).map_or(0, |w| u32::from_le_bytes(*w))
}

/// A word of the header `image` begins with.
pub(crate) fn header_word(image: &[u8], word: Word) -> u32 {
    le32(image, 8 + word as usize * 4)
}

/// Whether a file is an image this host can read, with every table inside it. The refusal is the
/// sentence the loader gives.
///
/// The first four refusals are `Image::open`'s, in its order and its words. The rest it did not make,
/// and each is of an image that open let through to be read past its end: the export and rebase
/// tables, whose bounds it never looked at; a segment whose payload is not all in the file, which the
/// loader copies from; and a string table whose last string has no end, which every name is read out
/// of as a C string. The builder writes none of these, so they are met only by a file that was cut
/// short or damaged after it was written.
pub fn check(file: &[u8]) -> Result<(), String> {
    if file.len() < HEADER_SIZE {
        return Err("image truncated".into());
    }
    if file.get(..8) != Some(&MAGIC[..]) {
        return Err("bad magic (not an .i32 image)".into());
    }
    let word = |w: Word| header_word(file, w);
    let version = word(Word::Version);
    if version != IMAGE_VERSION {
        return Err(format!("image version {version}, expected {IMAGE_VERSION}"));
    }
    // Every table must lie inside the file, otherwise a malformed image would read out of bounds on
    // the first access.
    let size = file.len() as u64;
    let in_bounds =
        |off: Word, count: Word, elem: usize| u64::from(word(off)) + u64::from(word(count)) * elem as u64 <= size;
    if !in_bounds(Word::OffSeg, Word::NSeg, SEGMENT_SIZE)
        || !in_bounds(Word::OffSect, Word::NSect, SECTION_SIZE)
        || !in_bounds(Word::OffBind, Word::NBind, BIND_SIZE)
        || !in_bounds(Word::OffFunc, Word::NFunc, 4)
        || !in_bounds(Word::OffInit, Word::NInit, 4)
        || !in_bounds(Word::OffStr, Word::SzStr, 1)
        || !in_bounds(Word::OffCode, Word::NCode, Record::SIZE)
        || !in_bounds(Word::OffPcmap, Word::NPcmap, 4)
    {
        return Err("image tables out of bounds".into());
    }
    if !in_bounds(Word::OffExport, Word::NExport, EXPORT_SIZE) || !in_bounds(Word::OffRebase, Word::NRebase, 4) {
        return Err("image tables out of bounds".into());
    }
    // Inside the file, as was just asked.
    let first = word(Word::OffSeg) as usize;
    let Some(segments) = file.get(first..first + word(Word::NSeg) as usize * SEGMENT_SIZE) else {
        return Err("image tables out of bounds".into());
    };
    for record in segments.as_chunks::<SEGMENT_SIZE>().0 {
        // data_off and data_size, the third and fourth words of an ImageSegment.
        if u64::from(le32(record, 8)) + u64::from(le32(record, 12)) > size {
            return Err("image segment payload out of bounds".into());
        }
    }
    let (strings, sz_str) = (word(Word::OffStr) as usize, word(Word::SzStr) as usize);
    if sz_str != 0 && file.get(strings + sz_str - 1) != Some(&0) {
        return Err("image string table is not terminated".into());
    }
    Ok(())
}

/// Where each record's fall-through successor is: a bit a record in `bits`, set when the record after
/// it in the array is the instruction that follows it in the guest's address space.
///
/// `code` is the image's records, sixteen bytes each, and `pcmap` its pc map, a little-endian word a
/// halfword of guest address from `pcmap_base`. `bits` is left alone where a bit is not set: the
/// caller hands it in zeroed, and with room for a bit a record.
///
/// The IR is emitted in ascending address order, so the instruction after a record is nearly always
/// the record after it in the array. The exceptions are the holes, where __text carries data or an
/// alignment pad between two functions. Built by walking the map rather than by inverting it: the
/// indices come out in ascending order because the addresses do, so a record is linear exactly when
/// the next occupied slot holds the next index and sits at this record's end.
pub fn linear_next(code: &[u8], pcmap: &[u8], pcmap_base: u32, bits: &mut [u8]) {
    // The records are read out of the image's bytes, a record a chunk: an image is a file, and
    // nothing says a damaged one keeps its records where a word can be loaded from.
    let (records, _) = code.as_chunks::<{ Record::SIZE }>();
    let mut prev: Option<(u32, Record)> = None;
    let mut prev_end = 0u32;
    for (slot, entry) in pcmap.as_chunks::<4>().0.iter().enumerate() {
        let idx = u32::from_le_bytes(*entry);
        if idx == NO_RECORD {
            continue;
        }
        // A slot that names a record the image does not have is passed over.
        let Some(here) = records.get(idx as usize).map(Record::from_bytes) else { continue };
        let addr = pcmap_base.wrapping_add((slot as u32).wrapping_mul(2));
        // Not after an instruction that can change the instruction set, whose next address may be in
        // the other one. And never into a record of the other set: falling through cannot change it,
        // so such a neighbour is the sweep's guess at the next address, and a guess the cold fetch has
        // to look at.
        if let Some((before, was)) = prev
            && idx == before.wrapping_add(1)
            && addr == prev_end
            && !was.interworks()
            && here.flags.thumb() == was.flags.thumb()
            && let Some(byte) = bits.get_mut((before >> 3) as usize)
        {
            *byte |= 1 << (before & 7);
        }
        prev = Some((idx, here));
        prev_end = addr.wrapping_add(u32::from(here.size));
    }
}

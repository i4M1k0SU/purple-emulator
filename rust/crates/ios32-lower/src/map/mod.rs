//! The code map: which addresses of a binary's __TEXT are instructions, and in which set.
//!
//! A linear sweep cannot say: a compiler parks constant pools after a function's last
//! instruction, and those decode as convincing nonsense. Following control flow separates code
//! from data -- seeds come from the function starts and the symbol stubs, the targets of jump
//! tables from LC_DATA_IN_CODE and the bounds check in front of each table -- and a sweep after
//! it gives every address inside a function a record all the same, marked as the sweep's.
//!
//! `tools/m32/disassembler.py` is the reference, and the two must make the same map, bit for bit; the
//! C++ this was written from made it too, and what it built is on record
//! (`m32run --lower-diff frozen-image`, `tests/frozen/lower.txt`). Each heuristic below is a
//! function of the reference's, named where it is.
//!
//! Memory is what shapes it. capstone keeps 2,112 bytes for each instruction it decodes with its
//! detail, and a large app has millions of them, so no decode outlives the step
//! that asked for it: the map is bitmaps over the executable range, and the few neighbours the
//! walk looks back at are decoded again (see `reader`).

mod bits;
mod reader;
mod seeds;
mod sweep;
mod tables;
mod walk;

#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, TryReserveError};
use std::fmt;
use std::ops::Range;

use ios32_macho::{MachO, hex};

pub use bits::Bits;
pub use reader::{Decoders, Reader};
pub use seeds::code_ranges;

use ios32_ir::Record;

use crate::Mutation;
use crate::capstone::{Held, Mode, OpenError};

/// What the walk counted. Everything else it knows is a bitmap.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stats {
    /// Addresses recorded as code.
    pub instructions: u32,
    /// Of those, the ones reached by following control flow.
    pub verified: u32,
    /// Bytes covered before the sweep.
    pub code_bytes: u32,
    /// Addresses reached only by the sweep.
    pub unverified: u32,
    /// Addresses reached that are no encoding.
    pub undefined: u32,
    pub it_blocks: u32,
    pub mode_conflicts: u32,
    pub jump_tables: u32,
    pub unresolved_tables: u32,
    pub absent_tables: u32,
    pub literal_words: u32,
}

/// The stages a build reports its progress in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    /// The walk: the fraction of __text it has covered, which is the one measure of it that only
    /// ever grows.
    Disassembling,
    /// The second pass, which decodes each address again and lowers it.
    Lowering,
}

impl Stage {
    /// The label the importer shows, as the C++ build reports it.
    pub const fn name(self) -> &'static str {
        match self {
            Stage::Disassembling => "disassembling",
            Stage::Lowering => "lowering",
        }
    }
}

/// Whoever wants to know how far a build has got. Called every few thousand records: the walk is
/// minutes long on a large app, and an importer that shows nothing for that is broken.
pub trait Progress {
    fn update(&mut self, stage: Stage, done: f32);
}

/// Why a map, or a build, was not made.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// No decoder would open.
    Decoder(OpenError),
    /// A table the binary's numbers ask for could not be had.
    OutOfMemory,
    /// An address the map recorded does not decode when the records are made: the map and the
    /// decode disagreeing, and never anything about the app.
    WillNotDecode(u32),
}

impl From<TryReserveError> for Refusal {
    fn from(_: TryReserveError) -> Refusal {
        Refusal::OutOfMemory
    }
}

impl fmt::Display for Refusal {
    /// In the words the C++ build fails with.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            // A version the binding will not read has words of its own; the C++ has no such check.
            Refusal::Decoder(why @ OpenError::Version { .. }) => write!(f, "{why}"),
            Refusal::Decoder(OpenError::Open(_) | OpenError::Option { .. }) => {
                f.write_str("could not open the disassembler")
            }
            Refusal::OutOfMemory => f.write_str("out of memory building image"),
            Refusal::WillNotDecode(addr) => write!(f, "instruction at {} will not decode", hex(u64::from(*addr))),
        }
    }
}

impl std::error::Error for Refusal {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Refusal::Decoder(why) => Some(why),
            Refusal::OutOfMemory | Refusal::WillNotDecode(_) => None,
        }
    }
}

/// Instruction covered by an IT block -> the `it` that set its condition. Decoding it alone would
/// lose the condition and read `popne` as a plain `pop`, which ends the function right there.
///
/// In address order, which is the order the C++ goes through its own when it gives blocks up.
#[derive(Default)]
struct ItCover(BTreeMap<u32, u32>);

impl ItCover {
    fn start_of(&self, addr: u32) -> Option<u32> {
        self.0.get(&addr).copied()
    }

    fn covers(&self, addr: u32) -> bool {
        self.0.contains_key(&addr)
    }

    /// The first `it` to cover an address keeps it.
    fn cover(&mut self, addr: u32, start: u32) {
        self.0.entry(addr).or_insert(start);
    }
}

/// The map: the span the pc map covers, and a bit an address for "is an instruction", "is
/// Thumb", "is four bytes long" and "was found by the sweep alone" -- with what it takes to decode
/// an address again as it was recorded.
pub struct CodeMap {
    lo: u32,
    hi: u32,
    code: Bits,
    thumb: Bits,
    size4: Bits,
    unverified: Bits,
    /// Addresses already covered by an IT block when they were recorded, and so the only ones read
    /// back through one. The reference keeps the instruction it decoded at that moment; this is
    /// the one bit of that decision worth keeping, and taking it later would answer a different
    /// question.
    it_decode: Bits,
    it_cover: ItCover,
    stats: Stats,
}

impl CodeMap {
    fn new(lo: u32, hi: u32) -> Result<CodeMap, TryReserveError> {
        let span = u64::from(hi.wrapping_sub(lo));
        Ok(CodeMap {
            lo,
            hi,
            code: Bits::new(lo, span)?,
            thumb: Bits::new(lo, span)?,
            size4: Bits::new(lo, span)?,
            unverified: Bits::new(lo, span)?,
            it_decode: Bits::new(lo, span)?,
            it_cover: ItCover::default(),
            stats: Stats::default(),
        })
    }

    pub const fn lo(&self) -> u32 {
        self.lo
    }

    pub const fn hi(&self) -> u32 {
        self.hi
    }

    pub const fn stats(&self) -> &Stats {
        &self.stats
    }

    pub const fn code_bits(&self) -> &Bits {
        &self.code
    }

    pub const fn thumb_bits(&self) -> &Bits {
        &self.thumb
    }

    pub const fn size4_bits(&self) -> &Bits {
        &self.size4
    }

    pub const fn unverified_bits(&self) -> &Bits {
        &self.unverified
    }

    pub fn is_code(&self, addr: u32) -> bool {
        self.code.test(addr)
    }

    pub fn is_unverified(&self, addr: u32) -> bool {
        self.unverified.test(addr)
    }

    /// The set an address was recorded in.
    pub fn set_at(&self, addr: u32) -> Mode {
        Mode::of(self.thumb.test(addr))
    }

    pub fn record_size(&self, addr: u32) -> u32 {
        if self.size4.test(addr) { 4 } else { 2 }
    }

    /// The lowest recorded address at or above `addr`; [`CodeMap::hi`] when none is left.
    pub fn next_code(&self, addr: u32) -> u32 {
        self.code.next(addr)
    }

    /// Every recorded address, lowest first.
    pub fn addresses(&self) -> impl Iterator<Item = u32> + '_ {
        self.code.iter()
    }

    /// The recorded addresses of `span`, lowest first.
    pub fn addresses_in(&self, span: Range<u32>) -> impl Iterator<Item = u32> + '_ {
        core::iter::successors(Some(self.next_code(span.start)), |at| Some(self.next_code(at.wrapping_add(1))))
            .take_while(move |&at| at < span.end)
    }

    /// The map cut into `shares` spans with as many recorded addresses each, near enough: a cut is
    /// a multiple of sixty-four from the map's start, so no halfword is in two of them.
    pub fn cut(&self, shares: usize) -> Vec<Range<u32>> {
        let words = self.code.words();
        let total: u64 = words.iter().map(|word| u64::from(word.count_ones())).sum();
        let each = total.div_ceil(shares.max(1) as u64).max(1);
        let mut spans = Vec::new();
        let (mut start, mut held) = (self.lo, 0u64);
        for (at, word) in words.iter().enumerate() {
            if held >= each {
                let here = self.lo.wrapping_add((at as u32).wrapping_mul(64));
                spans.push(start..here);
                (start, held) = (here, 0);
            }
            held = held.saturating_add(u64::from(word.count_ones()));
        }
        spans.push(start..self.hi);
        spans
    }

    /// The decode `addr` was recorded with, or nothing where nothing is recorded: what a second
    /// pass over the map gets in place of the walk's own decodes, which are freed as it goes. It
    /// answers with the reading the reference's instruction cache would: an address the walk
    /// reached on its own before it met the IT that covers it keeps its reading alone forever,
    /// condition and S bit both -- `movs r2, #7` and not `movlo r2, #7` -- because that is what
    /// the reference's dictionary holds. Compilers never branch into an IT block, so the two only
    /// ever part on code no compiler wrote.
    pub fn recorded<'d>(&self, reader: &Reader<'_, 'd>, addr: u32) -> Option<Held<'d>> {
        if !self.code.test(addr) {
            return None;
        }
        let set = self.set_at(addr);
        if set == Mode::Thumb && !self.it_decode.test(addr) {
            return reader.session(addr, Mode::Thumb, 4)?.hold(0);
        }
        reader.decode_one(&self.it_cover, addr, set, true)
    }

    /// The record of a recorded address: its decode, lowered in the set it was recorded in.
    /// Nothing where the address will not decode.
    pub fn lowered(&self, reader: &Reader<'_, '_>, addr: u32, mutation: Mutation) -> Option<Record> {
        let held = self.recorded(reader, addr)?;
        Some(crate::lower_instruction(&held.instruction(), self.set_at(addr), mutation))
    }

    /// Records an address as code. Whether it was covered by an IT block is taken now and kept:
    /// the cover only grows, and an `it` met later must not change what an address already
    /// recorded decodes to.
    fn record(&mut self, addr: u32, set: Mode, size: u32, over_sweep: bool) {
        self.code.set(addr);
        if set == Mode::Thumb {
            self.thumb.set(addr);
        }
        if size == 4 {
            self.size4.set(addr);
        }
        if over_sweep {
            self.mark_unverified(addr);
        }
        if self.it_cover.covers(addr) {
            self.it_decode.set(addr);
        }
        self.stats.instructions = self.stats.instructions.wrapping_add(1);
        self.stats.code_bytes = self.stats.code_bytes.wrapping_add(size);
    }

    fn mark_unverified(&mut self, addr: u32) {
        self.unverified.set(addr);
        self.stats.unverified = self.stats.unverified.wrapping_add(1);
    }

    /// What the sweep recorded at `addr`, taken back. See `Walk::arm_entries_from_sweep`.
    fn unrecord(&mut self, addr: u32) {
        let size = self.record_size(addr);
        self.code.clear(addr);
        self.thumb.clear(addr);
        self.size4.clear(addr);
        self.it_decode.clear(addr);
        if self.unverified.test(addr) {
            self.unverified.clear(addr);
            self.stats.unverified = self.stats.unverified.wrapping_sub(1);
        }
        self.stats.instructions = self.stats.instructions.wrapping_sub(1);
        self.stats.code_bytes = self.stats.code_bytes.wrapping_sub(size);
    }
}

/// Builds the code map of `mo` with `decoders`: the descent from every seed, then a sweep of what
/// it could not reach. `mutation` is a fault the walk commits, for `m32run --lower-diff --mutate`.
pub fn build<'m>(
    mo: &'m MachO<'m>,
    decoders: &Decoders,
    progress: Option<&mut dyn Progress>,
    mutation: Mutation,
) -> Result<CodeMap, Refusal> {
    let reader = Reader::new(mo, decoders);
    let mut walk = walk::Walk::new(reader, progress, mutation)?;
    walk.build()?;
    Ok(walk.into_map())
}

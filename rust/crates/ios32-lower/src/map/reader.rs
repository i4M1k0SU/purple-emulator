//! How the map decodes: a session of capstone's for every question, over a few bytes read out of
//! the binary.
//!
//! capstone clears its IT state at the head of a session and nowhere else, so a walk that decoded
//! through one long session would carry a half-finished IT block into the next address it looked
//! at, and the `it` there would be refused as an IT inside an IT. Every decode is therefore a
//! session of its own, which owns its instructions and frees them when the question is answered.

use ios32_macho::MachO;

use super::ItCover;
use crate::capstone::{Decoder, Held, Instruction, InstructionId, Mode, OpenError, Run, Unnamed};

/// A decoder for each set, both with detail, and both handing back capstone's filler for an
/// encoding with no name: an address the walk reached is still an address, and the guest's report
/// has to say "undefined instruction" there rather than stop.
pub struct Decoders {
    arm: Decoder,
    thumb: Decoder,
}

impl Decoders {
    pub fn open() -> Result<Decoders, OpenError> {
        Ok(Decoders {
            arm: Decoder::open(Mode::Arm, Unnamed::IsFiller)?,
            thumb: Decoder::open(Mode::Thumb, Unnamed::IsFiller)?,
        })
    }

    pub const fn of(&self, set: Mode) -> &Decoder {
        match set {
            Mode::Arm => &self.arm,
            Mode::Thumb => &self.thumb,
        }
    }
}

/// The longest session: an `it` and at most four conditional instructions, the widest of them four
/// bytes.
const IT_BLOCK_BYTES: usize = 24;

/// A binary and the decoders to read its code with.
#[derive(Clone, Copy)]
pub struct Reader<'m, 'd> {
    pub(super) mo: &'m MachO<'m>,
    decoders: &'d Decoders,
}

impl<'m, 'd> Reader<'m, 'd> {
    pub const fn new(mo: &'m MachO<'m>, decoders: &'d Decoders) -> Reader<'m, 'd> {
        Reader { mo, decoders }
    }

    /// capstone's name for a register, `d8`.
    pub(super) fn reg_name(&self, reg: crate::capstone::Reg) -> Option<&[u8]> {
        self.decoders.arm.reg_name(reg)
    }

    /// `len` bytes at `addr`, of the binary's, read as a word, or nothing where nothing maps them.
    pub(super) fn word(&self, addr: u32) -> Option<u32> {
        self.mo.read_u32(addr).ok()
    }

    /// `len` bytes at `addr` decoded as one session in `set`: every instruction there is in them.
    /// Nothing where they cannot be read, or decode to nothing.
    pub(super) fn session(&self, addr: u32, set: Mode, len: usize) -> Option<Run<'d>> {
        let mut buf = [0u8; IT_BLOCK_BYTES];
        let bytes = buf.get_mut(..len)?;
        self.mo.read(addr, bytes).ok()?;
        let run = self.decoders.of(set).decode(bytes, u64::from(addr), 0);
        (!run.is_empty()).then_some(run)
    }

    /// An `it` at `addr` and what it covers, decoded as one session, with how many of its
    /// instructions are the block: the `it` and up to four more, to the first with no name.
    /// `_decode_it_block` of the reference.
    pub(super) fn it_block(&self, addr: u32) -> Option<(Run<'d>, usize)> {
        let run = self.session(addr, Mode::Thumb, IT_BLOCK_BYTES)?;
        let n = run.iter().take(5).take_while(|instruction| instruction.id != InstructionId::UNNAMED).count();
        Some((run, n))
    }

    /// The instruction at `addr` in `set`, as `_decode_one` of the reference reads it: an address
    /// an IT block covers is read in the session that saw the `it`, which is the only faithful
    /// reading of it; any other alone. An encoding with no name is an answer only where
    /// `undefined` asks for one.
    pub(super) fn decode_one(&self, cover: &ItCover, addr: u32, set: Mode, undefined: bool) -> Option<Held<'d>> {
        if set == Mode::Thumb
            && let Some(start) = cover.start_of(addr)
            && let Some((block, n)) = self.it_block(start)
        {
            let covered =
                |(at, instruction): (usize, Instruction<'_>)| (instruction.address == u64::from(addr)).then_some(at);
            let at = block.iter().enumerate().take(n).skip(1).find_map(covered);
            if let Some(at) = at {
                return block.hold(at);
            }
        }
        let run = self.session(addr, set, 4)?;
        let named = run.get(0)?.id != InstructionId::UNNAMED;
        if named || undefined { run.hold(0) } else { None }
    }
}

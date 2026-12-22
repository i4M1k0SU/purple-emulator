//! The words of the two opcode streams of `LC_DYLD_INFO`: a byte each, its high four bits the opcode
//! and its low four an immediate the opcode may use. What follows an opcode in the stream -- a
//! ULEB128, an SLEB128, a name -- is read by whoever reads the stream, in the order the opcode says.
//!
//! The names are dyld's (`REBASE_OPCODE_*` and `BIND_OPCODE_*` in mach-o/loader.h), so that a
//! stream can be read against its documentation.

use crate::LibraryOrdinal;
use crate::view::{Error, fail, hex};

/// An opcode of the rebase stream.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum RebaseOp {
    Done,
    /// The kind of pointer the rebases that follow are of.
    SetTypeImm(u32),
    /// The segment, by its index, and then a ULEB128 offset into it.
    SetSegmentAndOffsetUleb {
        segment: u32,
    },
    /// A ULEB128 added to the offset, wrapping as a backwards move is written.
    AddAddrUleb,
    /// So many pointers added to the offset.
    AddAddrImmScaled {
        pointers: u32,
    },
    /// So many rebases, one pointer apart.
    DoRebaseImmTimes {
        times: u32,
    },
    /// A ULEB128 count of rebases, one pointer apart.
    DoRebaseUlebTimes,
    /// One rebase, and a ULEB128 skipped after its pointer.
    DoRebaseAddAddrUleb,
    /// A ULEB128 count of rebases, each followed by a ULEB128 skip.
    DoRebaseUlebTimesSkippingUleb,
}

impl TryFrom<u8> for RebaseOp {
    type Error = Error;

    /// The opcode a byte of the stream is, or the C++ reader's refusal of one that is none.
    fn try_from(byte: u8) -> Result<Self, Error> {
        let imm = u32::from(byte & 0x0F);
        Ok(match byte >> 4 {
            0x0 => RebaseOp::Done,
            0x1 => RebaseOp::SetTypeImm(imm),
            0x2 => RebaseOp::SetSegmentAndOffsetUleb { segment: imm },
            0x3 => RebaseOp::AddAddrUleb,
            0x4 => RebaseOp::AddAddrImmScaled { pointers: imm },
            0x5 => RebaseOp::DoRebaseImmTimes { times: imm },
            0x6 => RebaseOp::DoRebaseUlebTimes,
            0x7 => RebaseOp::DoRebaseAddAddrUleb,
            0x8 => RebaseOp::DoRebaseUlebTimesSkippingUleb,
            0x9..=u8::MAX => return fail(format!("bad rebase opcode {}", hex(u64::from(byte & 0xF0)))),
        })
    }
}

/// An opcode of a bind stream: the regular, the weak or the lazy one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum BindOp {
    /// The end of the stream, or in the lazy one the end of an entry.
    Done,
    /// A library by its number, up to fifteen.
    SetDylibOrdinalImm(LibraryOrdinal),
    /// A library by a ULEB128 number.
    SetDylibOrdinalUleb,
    /// The image itself, or one of the negative numbers that name no library.
    SetDylibSpecialImm(LibraryOrdinal),
    /// The symbol, a NUL-terminated name that follows, and its flags.
    SetSymbolTrailingFlagsImm { flags: u32 },
    /// The kind of pointer the binds that follow write.
    SetTypeImm(u32),
    /// An SLEB128 added to what is bound.
    SetAddendSleb,
    /// The segment, by its index, and then a ULEB128 offset into it.
    SetSegmentAndOffsetUleb { segment: u32 },
    /// A ULEB128 added to the offset, wrapping as a backwards move is written.
    AddAddrUleb,
    /// One bind.
    DoBind,
    /// One bind, and a ULEB128 skipped after its pointer.
    DoBindAddAddrUleb,
    /// One bind, and so many pointers skipped after it.
    DoBindAddAddrImmScaled { pointers: u32 },
    /// A ULEB128 count of binds, each followed by a ULEB128 skip.
    DoBindUlebTimesSkippingUleb,
}

impl TryFrom<u8> for BindOp {
    type Error = Error;

    /// The opcode a byte of the stream is, or the C++ reader's refusal of one that is none.
    fn try_from(byte: u8) -> Result<Self, Error> {
        let imm = byte & 0x0F;
        Ok(match byte >> 4 {
            0x0 => BindOp::Done,
            0x1 => BindOp::SetDylibOrdinalImm(LibraryOrdinal::from(i32::from(imm))),
            0x2 => BindOp::SetDylibOrdinalUleb,
            0x3 => BindOp::SetDylibSpecialImm(LibraryOrdinal::special(imm)),
            0x4 => BindOp::SetSymbolTrailingFlagsImm { flags: u32::from(imm) },
            0x5 => BindOp::SetTypeImm(u32::from(imm)),
            0x6 => BindOp::SetAddendSleb,
            0x7 => BindOp::SetSegmentAndOffsetUleb { segment: u32::from(imm) },
            0x8 => BindOp::AddAddrUleb,
            0x9 => BindOp::DoBind,
            0xA => BindOp::DoBindAddAddrUleb,
            0xB => BindOp::DoBindAddAddrImmScaled { pointers: u32::from(imm) },
            0xC => BindOp::DoBindUlebTimesSkippingUleb,
            0xD..=u8::MAX => return fail(format!("bad bind opcode {}", hex(u64::from(byte & 0xF0)))),
        })
    }
}

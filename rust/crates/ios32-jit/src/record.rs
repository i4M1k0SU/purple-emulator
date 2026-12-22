//! A record's fields as the emitter asks about them.
//!
//! A record is sixteen bytes of numbers (`ios32_ir::Record`). What the emitter decides on -- the
//! condition, how operand two is shifted, which way a block move runs -- is read into a type
//! here, once, so that the decision is a match.

use ios32_ir::Record;

use crate::a64::{Cond, Lanes, Precision, Shift};

/// The mark, in a record's `cond`, of a record nobody has arrived at: `ios32::kCondUnverified`.
/// The interpreter names the address and clears the mark on its way past, and that is not
/// something to reproduce in compiled code: a block ends before one.
pub(crate) const fn unverified(rec: &Record) -> bool {
    rec.cond & 0x80 != 0
}

/// Whether a record runs always or under a condition.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Predicate {
    Always,
    If(Cond),
}

impl Predicate {
    /// The condition in the low four bits of a record's `cond`. AL and the sixteenth encoding,
    /// which runs as AL does, are no condition.
    pub(crate) const fn of(rec: &Record) -> Predicate {
        Predicate::If(match rec.cond & 0x0F {
            0 => Cond::Eq,
            1 => Cond::Ne,
            2 => Cond::Cs,
            3 => Cond::Cc,
            4 => Cond::Mi,
            5 => Cond::Pl,
            6 => Cond::Vs,
            7 => Cond::Vc,
            8 => Cond::Hi,
            9 => Cond::Ls,
            10 => Cond::Ge,
            11 => Cond::Lt,
            12 => Cond::Gt,
            13 => Cond::Le,
            _ => return Predicate::Always,
        })
    }
}

/// How a record shifts the register that is its operand two: `ios32::IrShift`, with the amount.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum RegShift {
    None,
    /// By the low byte of a register, the kind of shift it is. ARM32 takes the whole byte where
    /// arm64's variable shifts take five bits of it -- so a shift of 32 gives nought there and
    /// the value back here.
    ByRegister(Shift),
    Lsl(u8),
    Lsr(u8),
    Asr(u8),
    Ror(u8),
    /// A rotate through the carry, or a number that is no shift's.
    Other,
}

impl RegShift {
    pub(crate) const fn of(rec: &Record) -> RegShift {
        match rec.shift_type {
            0xFF => RegShift::None,
            0 if rec.flags.shift_by_reg() => RegShift::ByRegister(Shift::Lsl),
            1 if rec.flags.shift_by_reg() => RegShift::ByRegister(Shift::Lsr),
            2 if rec.flags.shift_by_reg() => RegShift::ByRegister(Shift::Asr),
            3 if rec.flags.shift_by_reg() => RegShift::ByRegister(Shift::Ror),
            _ if rec.flags.shift_by_reg() => RegShift::Other,
            0 => RegShift::Lsl(rec.shift_amt),
            1 => RegShift::Lsr(rec.shift_amt),
            2 => RegShift::Asr(rec.shift_amt),
            3 => RegShift::Ror(rec.shift_amt),
            _ => RegShift::Other,
        }
    }
}

/// How far an extension rotates its operand before it takes the low byte or halfword of it, where
/// the record says it rotates at all. Thirty-two is a rotation by nought, and is still one.
pub(crate) const fn extension_rotation(rec: &Record) -> Option<u8> {
    if rec.shift_type == 3 && rec.shift_amt != 0 { Some(rec.shift_amt & 31) } else { None }
}

/// Which way a block move runs, and whether the pointer moves before each word or after.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum BlockMode {
    IncrementAfter,
    IncrementBefore,
    DecrementAfter,
    DecrementBefore,
}

impl BlockMode {
    /// `Record::extra` of an LDM or STM.
    pub(crate) const fn of(rec: &Record) -> BlockMode {
        match rec.extra {
            1 => BlockMode::IncrementBefore,
            2 => BlockMode::DecrementAfter,
            3 => BlockMode::DecrementBefore,
            _ => BlockMode::IncrementAfter,
        }
    }
}

/// Whether an immediate operand leaves a carry behind: `ios32::immediateIsRotated`.
///
/// An ARM modified immediate is a byte rotated right by an even amount, and a rotation other
/// than nought puts the constant's top bit in C when the instruction sets flags. The record keeps
/// the constant and not the rotation, and a constant above a byte can only have come from one.
/// Thumb's modified immediate has three byte patterns besides, none of which touches the carry.
pub(crate) const fn immediate_is_rotated(imm: u32, thumb: bool) -> bool {
    if imm <= 0xFF {
        return false;
    }
    if !thumb {
        return true;
    }
    let lo = imm & 0xFF;
    let hi = (imm >> 8) & 0xFF;
    imm != (lo | lo << 16) && imm != (hi << 8 | hi << 24) && imm != lo.wrapping_mul(0x0101_0101)
}

// `Record::extra` of a scalar floating-point record: `ios32::IrFpExtra`, as the interpreter
// reads it (`ios32_interpreter`'s `vfp`).

/// Whether a scalar floating-point record is of singles or of doubles.
pub(crate) const fn precision(rec: &Record) -> Precision {
    if rec.extra & 1 != 0 { Precision::Double } else { Precision::Single }
}

/// Whether a compare is with nought, and names no second register.
pub(crate) const fn compares_with_nought(rec: &Record) -> bool {
    rec.extra & 2 != 0
}

/// Whether a compare is VCMPE, which raises IOC for a quiet NaN too.
pub(crate) const fn compares_signalling(rec: &Record) -> bool {
    rec.extra & 4 != 0
}

/// Whether a block move of float registers steps one word further than it transfers: the
/// deprecated FLDMX and FSTMX.
pub(crate) const fn steps_a_word_further(rec: &Record) -> bool {
    rec.extra & 2 != 0
}

/// Whether a conversion rounds by FPSCR's mode before it converts: VCVTR.
pub(crate) const fn rounds_by_fpscr(rec: &Record) -> bool {
    rec.extra & 0x80 != 0
}

/// What one side of a conversion is: `ios32::IrFpKind`, two bits of the record's `extra`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum FloatKind {
    Single,
    Double,
    Signed,
    Unsigned,
}

impl FloatKind {
    const fn of(bits: u8) -> FloatKind {
        match bits & 3 {
            0 => FloatKind::Single,
            1 => FloatKind::Double,
            2 => FloatKind::Signed,
            _ => FloatKind::Unsigned,
        }
    }

    /// What a conversion's record converts from: bits 1-2 of its `extra`.
    pub(crate) const fn source(rec: &Record) -> FloatKind {
        FloatKind::of(rec.extra >> 1)
    }

    /// And what it converts to: bits 4-5.
    pub(crate) const fn result(rec: &Record) -> FloatKind {
        FloatKind::of(rec.extra >> 4)
    }
}

// `Record::extra` of a NEON record: `ios32::neonExtra`, as the interpreter reads it
// (`ios32_interpreter`'s `vector::Form`).

/// How much of the register file a NEON operand is: a D register, or the Q register that is it
/// and the next, named by the first.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Span {
    D,
    Q,
}

impl Span {
    /// Bit 0 of a NEON record's `extra`.
    pub(crate) const fn of(rec: &Record) -> Span {
        if rec.extra & 1 != 0 { Span::Q } else { Span::D }
    }
}

/// What a lane of a NEON record holds, as the assembler's datatype said: `.i`, `.s`, `.u` or
/// `.f`. Bits 3 and 4 of `extra`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum LaneKind {
    Int,
    Signed,
    Unsigned,
    Float,
}

impl LaneKind {
    pub(crate) const fn of(rec: &Record) -> LaneKind {
        match (rec.extra >> 3) & 3 {
            0 => LaneKind::Int,
            1 => LaneKind::Signed,
            2 => LaneKind::Unsigned,
            _ => LaneKind::Float,
        }
    }
}

/// How wide a NEON record's lanes are: bits 1 and 2 of `extra`.
pub(crate) const fn lanes(rec: &Record) -> Lanes {
    match (rec.extra >> 1) & 3 {
        0 => Lanes::B,
        1 => Lanes::H,
        2 => Lanes::S,
        _ => Lanes::D,
    }
}

/// Whether the last operand of a NEON record of arithmetic is one lane, `imm`, of a D
/// register, spread to every lane: bit 5 of `extra`.
pub(crate) const fn by_one_lane(rec: &Record) -> bool {
    rec.extra & (1 << 5) != 0
}

/// A NEON record's field that names no register: the index a load or a store moves its base
/// by, where it moves it by none.
pub(crate) const NO_REGISTER: u8 = 0xFF;

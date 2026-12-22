//! What every lowered record starts from, and the two small types a lowering fills one with.

use ios32_ir::{Flags, Op, Record};

use crate::capstone::{ConditionCode, CoreReg, Instruction, Mode};

/// `kNoReg`: what a register field of a record reads as when no register was written there.
pub const NO_REG: u8 = 0xFF;
/// `SH_NONE`: the shift field of a record whose operand is not shifted.
pub const NO_SHIFT: u8 = 0xFF;

/// The sixteen conditions, as a record's condition byte numbers them: `ios32::IrCond`.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Cond {
    Eq,
    Ne,
    Cs,
    Cc,
    Mi,
    Pl,
    Vs,
    Vc,
    Hi,
    Ls,
    Ge,
    Lt,
    Gt,
    Le,
    Al,
    Nv,
}

impl Cond {
    const ALL: [Cond; 16] = [
        Cond::Eq,
        Cond::Ne,
        Cond::Cs,
        Cond::Cc,
        Cond::Mi,
        Cond::Pl,
        Cond::Vs,
        Cond::Vc,
        Cond::Hi,
        Cond::Ls,
        Cond::Ge,
        Cond::Lt,
        Cond::Gt,
        Cond::Le,
        Cond::Al,
        Cond::Nv,
    ];

    /// The condition capstone's number names. capstone counts the conditions from one and keeps
    /// nought for an instruction that has no condition field, which runs always. The number less
    /// one is kept in a byte, as the C++ keeps it, and a byte past the sixteen is read as always.
    pub fn of(cc: ConditionCode) -> Cond {
        let [byte, ..] = cc.0.wrapping_sub(1).to_le_bytes();
        match cc.0 {
            0 => Cond::Al,
            _ => Cond::ALL.get(usize::from(byte)).copied().unwrap_or(Cond::Al),
        }
    }
}

/// A record as the reference's dataclass makes one before anything is known of the instruction:
/// no opcode, always, no register in any field, no shift, four bytes long. These defaults are
/// part of the format -- an unwritten register reads as [`NO_REG`] and not as r0.
pub const fn blank() -> Record {
    Record {
        op: Op::Unsupported as u16,
        cond: Cond::Al as u8,
        flags: Flags::from_bits(0),
        rd: NO_REG,
        rn: NO_REG,
        rm: NO_REG,
        rs: NO_REG,
        imm: 0,
        shift_type: NO_SHIFT,
        shift_amt: 0,
        size: 4,
        extra: 0,
    }
}

/// The byte a register field of a record holds for a core register, or for none.
pub fn reg_field(reg: Option<CoreReg>) -> u8 {
    reg.map_or(NO_REG, CoreReg::number)
}

/// The low eight bits of a number: what a field of a byte keeps of it.
pub const fn low_byte(n: u32) -> u8 {
    let [low, ..] = n.to_le_bytes();
    low
}

/// The flag a record of an instruction read in `set` carries for it.
pub const fn thumb_flag(set: Mode) -> Flags {
    match set {
        Mode::Arm => Flags::from_bits(0),
        Mode::Thumb => Flags::THUMB,
    }
}

/// Where an instruction is, and in which set: what its pc-relative forms are resolved against.
#[derive(Clone, Copy)]
pub struct Place {
    pub address: u32,
    pub set: Mode,
}

impl Place {
    pub fn of(instruction: &Instruction<'_>, set: Mode) -> Place {
        // Truncated as the C++ truncates it: a guest address is thirty-two bits.
        Place { address: instruction.address as u32, set }
    }

    /// What r15 reads as while the instruction runs: two instructions on.
    pub fn pc(self) -> u32 {
        self.address.wrapping_add(match self.set {
            Mode::Arm => 8,
            Mode::Thumb => 4,
        })
    }

    /// The same, as a literal load and an `adr` read it: `Align(PC, 4)`, which in Thumb is not
    /// the same number two bytes past a word.
    pub fn pc_aligned(self) -> u32 {
        match self.set {
            Mode::Arm => self.pc(),
            Mode::Thumb => self.pc() & !3,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_blank_record_is_the_references_defaults() {
        assert_eq!(blank().to_bytes(), [0, 0, 14, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0xFF, 0, 4, 0]);
    }

    #[test]
    fn a_condition_is_capstones_number_less_one() {
        assert_eq!(Cond::of(ConditionCode::INVALID), Cond::Al);
        assert_eq!(Cond::of(ConditionCode::EQ), Cond::Eq);
        assert_eq!(Cond::of(ConditionCode::AL), Cond::Al);
        assert_eq!(Cond::of(ConditionCode(16)), Cond::Nv);
        assert_eq!(Cond::of(ConditionCode(17)), Cond::Al);
        assert_eq!(Cond::of(ConditionCode(257)), Cond::Eq);
        for (n, cond) in (1u32..).zip(Cond::ALL) {
            assert_eq!(Cond::of(ConditionCode(n)) as u32, n - 1);
            assert_eq!(cond as u32, n - 1);
        }
    }

    #[test]
    fn a_register_field_is_the_number_or_none() {
        assert_eq!(reg_field(CoreReg::new(7)), 7);
        assert_eq!(reg_field(None), NO_REG);
    }
}

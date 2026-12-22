//! Where an instruction that writes the pc goes, and in which instruction set: the calls, the table
//! branches, and what a branch leaves in `Interpreter::want_mode` for the arrival after it.

use ios32_ir::Record;

use crate::check::{Mutation, mutated};
use crate::execute::Ran;
use crate::memory;
use crate::registers::REG_LR;
use crate::state::Interpreter;

// `Interpreter::want_mode`: `IOS32_WANT_*`.
pub(crate) const WANT_ARM: u8 = 1;
pub(crate) const WANT_THUMB: u8 = 2;
pub(crate) const WANT_BY_VALUE: u8 = 4;

/// Interworking: bit 0 of the address is the instruction set.
#[inline(always)]
pub(crate) fn mode_of_target(target: u32) -> u8 {
    (if target & 1 != 0 { WANT_THUMB } else { WANT_ARM }) | WANT_BY_VALUE
}

/// A data-processing write to pc interworks in ARM and does not in Thumb.
#[inline(always)]
pub(crate) fn alu_write_mode(rec: &Record, v: u32) -> u8 {
    if rec.flags.thumb() { WANT_THUMB } else { mode_of_target(v) }
}

/// Whether a call changes the instruction set: BLX with an immediate does, BL does not.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Exchange {
    No,
    Yes,
}

/// BL and BLX with an immediate: the return address in lr, with bit 0 set when the caller is
/// Thumb, and the branch.
#[inline(always)]
pub(crate) fn call<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    pc: u32,
    next_pc: &mut u32,
    exchange: Exchange,
) {
    let ret = pc.wrapping_add(u32::from(rec.size));
    let thumb = rec.flags.thumb();
    let lr = if thumb && !mutated::<CHECK>(cx, Mutation::ThumbLr) { ret | 1 } else { ret };
    if let Some(slot) = cx.cpu.r.get_mut(REG_LR) {
        *slot = lr;
    }
    *next_pc = rec.imm.wrapping_add(cx.slide) & !1;
    if exchange == Exchange::Yes {
        cx.want_mode = if thumb { WANT_ARM } else { WANT_THUMB };
    }
}

/// What a branch table holds: TBB's bytes or TBH's halfwords.
#[derive(Clone, Copy)]
pub(crate) enum Entry {
    Byte,
    Half,
}

/// TBB and TBH: forward by twice the table's entry, which is a load like any other and asks the
/// null page's question first.
///
/// # Safety
///
/// As [`load_exclusive`].
#[inline(always)]
pub(crate) unsafe fn table_branch(cx: &mut Interpreter, rec: &Record, pc: u32, next_pc: &mut u32, entry: Entry) -> Ran {
    let table = if rec.flags.absolute() { rec.imm.wrapping_add(cx.slide) } else { cx.cpu.reg(rec.rn) };
    let index = cx.cpu.reg(rec.rm);
    let at = match entry {
        Entry::Byte => table.wrapping_add(index),
        Entry::Half => table.wrapping_add(index.wrapping_mul(2)),
    };
    crate::transfer::null_page(cx, at)?;
    // SAFETY: `cx.base` is the window's base, by this function's contract.
    let offset = unsafe {
        match entry {
            Entry::Byte => u32::from(memory::ld8(cx.base, at)?),
            Entry::Half => u32::from(memory::ld16(cx.base, at)?),
        }
    };
    *next_pc = pc.wrapping_add(4).wrapping_add(offset.wrapping_mul(2)) & !1;
    Ok(())
}

/// One of the two instruction sets, as a branch names it for the arrival after it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Set {
    Arm,
    Thumb,
}

impl Set {
    /// The set a record is in.
    #[inline(always)]
    pub const fn of(rec: &Record) -> Set {
        if rec.flags.thumb() { Set::Thumb } else { Set::Arm }
    }

    /// The other one: where `blx` to an address goes.
    #[inline(always)]
    pub const fn other(self) -> Set {
        match self {
            Set::Arm => Set::Thumb,
            Set::Thumb => Set::Arm,
        }
    }

    #[inline(always)]
    const fn want(self) -> u8 {
        match self {
            Set::Arm => WANT_ARM,
            Set::Thumb => WANT_THUMB,
        }
    }
}

/// What an engine that runs a straight line some other way than a record at a time owes the
/// arrival after it: the three ways the records and the loop leave `want_mode`, said by what
/// they are and not by its numbers.
impl Interpreter {
    /// A record that names a set by its encoding, whatever went before: `blx` to an address, a
    /// Thumb write of the pc.
    #[inline(always)]
    pub fn names(&mut self, set: Set) {
        self.want_mode = set.want();
    }

    /// A branch to what a register held: bit 0 of it is the set.
    #[inline(always)]
    pub fn names_by_value(&mut self, target: u32) {
        self.want_mode = mode_of_target(target);
    }

    /// The set the branch before named for the arrival that comes next, if one did: what the
    /// loop's own arrival holds the record it lands on to.
    #[inline(always)]
    pub const fn named(&self) -> Option<Set> {
        match self.want_mode & 3 {
            WANT_ARM => Some(Set::Arm),
            WANT_THUMB => Some(Set::Thumb),
            _ => None,
        }
    }

    /// An arrival has taken the set that was named: what the loop's own arrival leaves.
    #[inline(always)]
    pub const fn taken(&mut self) {
        self.want_mode = 0;
    }

    /// The pc left the line and no record on the way named a set: the one the line is in.
    #[inline(always)]
    pub fn names_if_none_did(&mut self, set: Set) {
        if self.want_mode == 0 {
            self.want_mode = set.want();
        }
    }
}

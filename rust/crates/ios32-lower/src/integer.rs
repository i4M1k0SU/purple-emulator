//! The integer instructions, lowered: one decoded instruction to one record.
//!
//! `lowerInsn` of the C++ lowering was what this is now, and `tools/m32/ir.py` is the reference
//! it is held to, a record's sixteen bytes at a time (`m32run --lower-diff`). What a record
//! says is the reference's to decide, and some of what it decides nobody would decide twice: it
//! reads a register out of an operand without asking what the operand is, it checks the registers
//! of some forms and not of others, and where it resolves `mov r0, pc, lsl #2` to a constant it
//! leaves the shift in the record. Each of those is here on purpose, and says so where it is.
//!
//! The floating point and NEON are the `float` module's: their mnemonics are told by their first
//! letter, and handed over before anything here reads them.

use ios32_ir::{Flags, Op, Record, answers};

use crate::Mutation;
use crate::capstone::{
    CoreReg, Detail, Instruction, InstructionId, Mode, Operand, Operands, Reg, Shift, ShiftAmount, ShiftKind, SysReg,
};
use crate::mnemonic::{Access, Barrier, BlockMode, Form, Mnemonic};
use crate::record::{Cond, NO_SHIFT, Place, blank, low_byte, reg_field, thumb_flag};

/// The record of an instruction with a name: what every arm starts from and fills in, with the
/// fields as what they mean. `finish` makes the sixteen bytes of it.
#[derive(Clone, Copy)]
struct Draft {
    op: Op,
    cond: Cond,
    flags: Flags,
    rd: Option<CoreReg>,
    rn: Option<CoreReg>,
    rm: Option<CoreReg>,
    rs: Option<CoreReg>,
    imm: u32,
    shift: Option<ShiftKind>,
    shift_amt: u8,
    size: u8,
    extra: u8,
}

/// The number a shift has in a record: `ios32::IrShift`, which is ARM's encoding of it.
const fn shift_field(kind: Option<ShiftKind>) -> u8 {
    match kind {
        Some(ShiftKind::Lsl) => 0,
        Some(ShiftKind::Lsr) => 1,
        Some(ShiftKind::Asr) => 2,
        Some(ShiftKind::Ror) => 3,
        Some(ShiftKind::Rrx) => 4,
        None => NO_SHIFT,
    }
}

impl Draft {
    fn finish(self) -> Record {
        Record {
            op: self.op as u16,
            cond: self.cond as u8,
            flags: self.flags,
            rd: reg_field(self.rd),
            rn: reg_field(self.rn),
            rm: reg_field(self.rm),
            rs: reg_field(self.rs),
            imm: self.imm,
            shift_type: shift_field(self.shift),
            shift_amt: self.shift_amt,
            size: self.size,
            extra: self.extra,
        }
    }

    fn with(mut self, op: Op) -> Draft {
        self.op = op;
        self
    }

    fn set(&mut self, flag: Flags) {
        self.flags = self.flags | flag;
    }

    fn clear(&mut self, flag: Flags) {
        self.flags = Flags::from_bits(self.flags.bits() & !flag.bits());
    }

    /// Takes an operand's shift into the record: the kind, and the amount or the register that
    /// holds it. A register that is no core register is written as none and not refused.
    fn shifted_by(&mut self, shift: Shift) {
        match shift {
            Shift::None => {}
            Shift::By { kind, amount: ShiftAmount::Immediate(amount) } => {
                self.shift = Some(kind);
                self.shift_amt = low_byte(amount);
            }
            Shift::By { kind, amount: ShiftAmount::Register(reg) } => {
                self.shift = Some(kind);
                self.set(Flags::SHIFT_BY_REG);
                self.rs = reg.core();
            }
            Shift::Unknown { value, .. } => {
                self.shift = None;
                self.shift_amt = low_byte(value);
            }
        }
    }

    /// Operand 2: an immediate, or a register that may be shifted. Nothing for an operand that
    /// is neither, or for a register that is no core register.
    fn operand2(&mut self, op: &Operand) -> Option<()> {
        if let Some(value) = op.as_imm() {
            self.imm = value.cast_unsigned();
            Some(())
        } else if let Some(reg) = op.as_reg() {
            self.set(Flags::REG_OPERAND);
            self.rm = reg.core();
            self.shifted_by(op.shift);
            self.rm.map(|_| ())
        } else {
            None
        }
    }

    /// A constant operand two of a logical instruction with S that is a byte rotated by `rotation`,
    /// which ARMExpandImm_C reads as rotated, so that it clears C (the constant's bit 31) where a
    /// byte with no rotation leaves it: the record says the rotation as a shift of it,
    /// `shift_type` ROR and `shift_amt` the amount. The record of every other constant has no
    /// shift, so only these change. An iPhone 5 clears C for `ands r0, r1, #0x3f, #2`.
    fn byte_rotated(mut self, rotation: u8) -> Draft {
        let logical =
            matches!(self.op, Op::And | Op::Eor | Op::Orr | Op::Bic | Op::Orn | Op::Mov | Op::Mvn | Op::Tst | Op::Teq);
        let said = logical && self.flags.sets_flags() && !self.flags.reg_operand() && !self.flags.absolute();
        if rotation != 0 && said && answers::iphone() {
            self.shift = Some(ShiftKind::Ror);
            self.shift_amt = rotation;
        }
        self
    }

    /// The record becomes `mov rd, #address`: a pc-relative sum resolved here, so that nothing
    /// that runs the record has to know how r15 reads.
    fn is_address(&mut self, address: u32) {
        self.op = Op::Mov;
        self.rn = None;
        self.imm = address;
        self.set(Flags::ABSOLUTE);
    }

    /// `mov rd, pc` and `mvn rd, pc`, as the reference leaves them: the register is taken out and
    /// what r15 reads as is put in as a constant.
    ///
    /// And that is all it does. `mov r0, pc, lsl #2` is the same instruction to it: the shift the
    /// operand carried stays in the record -- its kind, its amount, or its register with the
    /// flag that says there is one -- beside a constant it was never applied to. No compiler
    /// writes that form and code read in the wrong set is full of it, so images hold such
    /// records, and this makes them as they are. A lowering that cleared the shift here would be
    /// the tidier one and would change an image.
    fn keeps_the_pc_as_a_constant(&mut self, pc: u32, mutation: Mutation) {
        self.clear(Flags::REG_OPERAND);
        self.rm = None;
        self.imm = pc;
        self.set(Flags::ABSOLUTE);
        if mutation == Mutation::Leak {
            self.shift = None;
            self.shift_amt = 0;
            self.rs = None;
            self.clear(Flags::SHIFT_BY_REG);
        }
    }
}

/// The core register an operand's first word is the number of, or none.
///
/// Not "the operand's register": the reference asks this of an operand whatever its kind, and for
/// an immediate, a memory operand or a float the answer is whatever register that word happens to
/// number. See [`Operand::word`].
fn loosely(op: &Operand) -> Option<CoreReg> {
    Reg::from_number(op.word()).core()
}

/// The first operands of an instruction, for an arm to match the shape of.
///
/// Seven of them: no form is told by more than six, so a list capstone made longer than that is
/// seven long here and matches none.
struct Shape {
    len: usize,
    list: [Operand; Shape::MOST],
    /// The rotation of a folded constant that is a byte all the same -- `ands r0, r1, #0x3f, #2`,
    /// which no assembler writes for 0xfc -- or nought: see [`Draft::byte_rotated`].
    byte_rotation: u8,
}

impl Shape {
    const MOST: usize = 7;

    fn of(operands: Operands<'_>, fold: bool) -> Shape {
        let mut shape = Shape {
            len: operands.len().min(Shape::MOST),
            list: [Operand::immediate(0); Shape::MOST],
            byte_rotation: 0,
        };
        for (slot, op) in shape.list.iter_mut().zip(operands.iter()) {
            *slot = op;
        }
        if fold && operands.len() <= Shape::MOST {
            shape.fold_rotated_immediate();
        }
        shape
    }

    fn as_slice(&self) -> &[Operand] {
        self.list.get(..self.len).unwrap_or(&self.list)
    }

    /// ARM's twelve-bit immediate, made one number again.
    ///
    /// The encoding is eight bits and a rotation, and capstone hands over both halves, as two
    /// immediates, whenever the pair is not the only way to spell the constant. Every
    /// data-processing arm is written against the operand count of the syntax, so the spare
    /// operand would make each of them refuse `mvn r0, #128, #8` -- the sign mask `fabsf`
    /// builds.
    fn fold_rotated_immediate(&mut self) {
        let Some((head, [value, rotation])) = self.as_slice().split_last_chunk::<2>() else { return };
        let (at, Some(value), Some(rotation)) = (head.len(), value.as_imm(), rotation.as_imm()) else { return };
        let folded = value.cast_unsigned().rotate_right(rotation.cast_unsigned() & 31);
        if let Some(slot) = self.list.get_mut(at) {
            *slot = Operand::immediate(folded.cast_signed());
            self.len = at.saturating_add(1);
            if folded <= 0xFF {
                self.byte_rotation = low_byte(rotation.cast_unsigned() & 31);
            }
        }
    }
}

/// The record of an encoding capstone has no name for: its filler has no detail to read, so the
/// record says how long it is and which set it was read in, and nothing else. It reaches here
/// only from an address control flow says is code, which in practice is a compiler's trap.
fn nameless(size: u8, set: Mode) -> Record {
    Record { size, flags: thumb_flag(set), ..blank() }
}

/// The record of an instruction the lowering does not take. Made from nothing, so that an arm
/// which filled half a record before it gave up leaves none of it behind: the set the instruction
/// was read in is kept, because that is about the address and not the attempt, and capstone's
/// number for the instruction, which is what the coverage report counts by.
pub(crate) fn unsupported(id: InstructionId, size: u8, set: Mode, mutation: Mutation) -> Record {
    Record {
        size,
        imm: if mutation == Mutation::UnsupportedId { 0 } else { id.0 },
        flags: if mutation == Mutation::ThumbFlag { Flags::from_bits(0) } else { thumb_flag(set) },
        ..blank()
    }
}

/// Whether the S bit is set, taking capstone's word for it where its word is good.
///
/// `adc`, `sbc` and `rsc` are where it is not: capstone says `update_flags` of all three
/// whichever way the bit went -- their carry-in is a use of the flags and its detail does not
/// tell a use from a definition -- so for those the mnemonic decides. `adc r0, r0, r0` is the
/// instruction that matters: a divide written as `cmp` / `adc` / `subhs` triples has every
/// `subhs` dead if the `adc` rewrites the carry.
fn sets_flags(form: Form, mnemonic: &Mnemonic<'_>, detail: &Detail<'_>, mutation: Mutation) -> bool {
    if let Form::Arithmetic { reads_carry: true, .. } = form
        && mutation != Mutation::AdcFlags
    {
        mnemonic.has_s_after_three()
    } else {
        detail.update_flags
    }
}

/// Lowers one instruction that was decoded at its own address in the set `set`. Every instruction
/// is a record: of the form it names, or of not being taken.
pub fn lower(instruction: &Instruction<'_>, set: Mode, mutation: Mutation) -> Record {
    let size = low_byte(u32::from(instruction.size));
    if instruction.id == InstructionId::UNNAMED {
        return nameless(size, set);
    }
    let mnemonic = Mnemonic::of(instruction.mnemonic());
    let refused = || unsupported(instruction.id, size, set, mutation);
    if mnemonic.is_float() {
        return instruction
            .detail
            .map_or_else(refused, |detail| crate::float::lower(instruction, &detail, &mnemonic, set, mutation));
    }
    // An instruction with a name has detail: every decoder here is opened with it on.
    let (Some(detail), Some(form)) = (instruction.detail, mnemonic.form()) else { return refused() };

    let mut flags = thumb_flag(set);
    if sets_flags(form, &mnemonic, &detail, mutation) {
        flags = flags | Flags::SETFLAGS;
    }
    let start = Draft {
        op: Op::Unsupported,
        cond: Cond::of(detail.cc),
        flags,
        rd: None,
        rn: None,
        rm: None,
        rs: None,
        imm: 0,
        shift: None,
        shift_amt: 0,
        size,
        extra: 0,
    };
    let at = Place::of(instruction, set);
    // The three families that take an operand 2 are the ones a rotated immediate reaches.
    let takes_operand2 =
        matches!(form, Form::Arithmetic { .. } | Form::Move(_) | Form::Compare(_)) && mutation != Mutation::RotatedImm;
    let shape = Shape::of(detail.operands, takes_operand2);
    let ops = shape.as_slice();

    let made = match form {
        Form::Arithmetic { op, .. } => arithmetic(start.with(op), ops, at, mutation),
        Form::Move(op) => move_register_or_constant(start.with(op), ops, at, mutation),
        Form::Compare(op) => compare(start.with(op), ops),
        Form::MoveHalf(op) => move_half(start.with(op), ops),
        Form::Shift(op) => shift(start.with(op), ops),
        Form::RotateWithCarry => rotate_with_carry(start.with(Op::Rrx), ops),
        Form::Unary(op) => unary(start.with(op), ops),
        Form::Extend(op) => extend(start.with(op), ops),
        Form::Multiply(op) => multiply(start.with(op), ops),
        Form::MultiplyAccumulate(op) => multiply_accumulate(start.with(op), ops),
        Form::MultiplyLong(op) => multiply_long(start.with(op), ops),
        Form::MultiplyHalves(op) => three_registers(start.with(op), ops, false),
        Form::MultiplyHalvesAccumulate(op) => four_registers(start.with(op), ops, false),
        Form::MultiplyHalvesLong(op) => multiply_halves_long(start.with(op), ops),
        Form::Saturate(op) => saturate(start.with(op), ops),
        // ARMv6's halfword saturations, taken where the answers are the iPhone's
        // (`ios32_ir::answers`); execute()'s lowering had no form for them.
        Form::SaturateHalves(op) => answers::iphone().then(|| saturate_halves(start.with(op), ops)).flatten(),
        Form::Pack(op) => pack(start.with(op), ops),
        Form::Parallel(kind) => three_registers(Draft { imm: u32::from(kind), ..start.with(Op::Parallel) }, ops, true),
        Form::ThreeRegisters(op) => three_registers(start.with(op), ops, true),
        Form::SumOfDifferencesAccumulate => four_registers(start.with(Op::Usada8), ops, true),
        Form::SaturatingArithmetic(op) => saturating_arithmetic(start.with(op), ops),
        Form::Undefined => Some(numbered(start.with(Op::Udf), ops)),
        Form::Call(op) => Some(numbered(start.with(op), ops)),
        Form::Address => address(start.with(Op::Mov), ops, at),
        Form::BitfieldExtract(op) => bitfield_of_two(start.with(op), ops),
        Form::BitfieldInsert => bitfield_of_two(start.with(Op::Bfi), ops),
        Form::BitfieldClear => bitfield_clear(start.with(Op::Bfc), ops),
        Form::Memory { op, access, pair } => memory(start.with(op), access, pair, ops, &detail, at, mutation),
        Form::Exclusive { op, access, pair } => exclusive(start.with(op), access, pair, ops),
        Form::ClearExclusive => Some(start.with(Op::Clrex)),
        Form::Swap(op) => swap(start.with(op), ops),
        Form::Push => block(start.with(Op::Stm), BlockMode::DecrementBefore, None, detail.operands, true, mutation),
        Form::Pop => block(start.with(Op::Ldm), BlockMode::IncrementAfter, None, detail.operands, true, mutation),
        Form::Block { access, mode } => {
            let op = match access {
                Access::Load => Op::Ldm,
                Access::Store => Op::Stm,
            };
            let base = detail.operands.get(0);
            match base {
                Some(base) => block(start.with(op), mode, Some(base), detail.operands, detail.writeback, mutation),
                None => None,
            }
        }
        Form::Branch(op) => branch(start.with(op), ops),
        Form::BranchLinkExchange => branch_link_exchange(start, ops),
        Form::BranchExchange => branch_exchange(start.with(Op::Bx), ops),
        Form::CompareBranch(op) => compare_branch(start.with(op), ops),
        Form::TableBranch(op) => table_branch(start.with(op), ops, at),
        // The conditions are already in each instruction the `it` covers.
        Form::IfThen => Some(Draft {
            cond: if mutation == Mutation::ItCond { start.cond } else { Cond::Al },
            ..start.with(Op::Nop)
        }),
        Form::Nothing => Some(start.with(Op::Nop)),
        Form::Barrier(which) => Some(Draft { extra: which as u8, ..start.with(Op::Barrier) }),
        Form::CoprocessorWrite => coprocessor_write(start, ops),
        Form::CoprocessorRead => coprocessor_read(start, ops),
        Form::StatusRead => status_read(start.with(Op::Mrs), ops),
        Form::StatusWrite => status_write(start.with(Op::Msr), ops),
        Form::Preload => Some(start.with(Op::Pld)),
    };
    made.map(|d| d.byte_rotated(shape.byte_rotation)).map_or_else(refused, Draft::finish)
}

// ---------------------------------------------------------------- data processing

/// `rd = rn <op> operand2`, in three operands or, with rd also the first source, in two.
fn arithmetic(mut d: Draft, ops: &[Operand], at: Place, mutation: Mutation) -> Option<Draft> {
    let (rd, rn, second) = match ops {
        [rd, rn, second] => (rd, rn, second),
        [rd, second] => (rd, rd, second),
        _ => return None,
    };
    d.rd = loosely(rd);
    d.rn = loosely(rn);
    d.operand2(second)?;
    d.rd?;
    d.rn?;
    if d.rn == Some(CoreReg::PC) && !d.flags.reg_operand() {
        // `add rd, pc, #imm` makes an address, and so does `subw rd, pc, #imm`, which is how
        // capstone writes the backward form of ADR: an address before the instruction, from the
        // same aligned pc. Left to run as a subtraction it would read r15 unaligned, and an ADR
        // two bytes past a word would point two bytes past its literal.
        let pc = at.pc_aligned();
        if d.op == Op::Add {
            d.is_address(pc.wrapping_add(d.imm));
        } else if d.op == Op::Sub && !d.flags.sets_flags() && mutation != Mutation::BackwardAdr {
            d.is_address(pc.wrapping_sub(d.imm));
        }
    }
    Some(d)
}

/// `mov` and `mvn`: `rd = operand2`.
fn move_register_or_constant(mut d: Draft, ops: &[Operand], at: Place, mutation: Mutation) -> Option<Draft> {
    let [rd, second] = ops else { return None };
    d.rd = Some(loosely(rd)?);
    d.operand2(second)?;
    if d.flags.reg_operand() && d.rm == Some(CoreReg::PC) {
        d.keeps_the_pc_as_a_constant(at.pc(), mutation);
    }
    Some(d)
}

fn compare(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rn, second] = ops else { return None };
    d.rn = Some(loosely(rn)?);
    d.operand2(second)?;
    d.set(Flags::SETFLAGS);
    Some(d)
}

fn move_half(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, value] = ops else { return None };
    let value = value.as_imm()?;
    d.rd = Some(loosely(rd)?);
    d.imm = value.cast_unsigned() & 0xFFFF;
    Some(d)
}

/// `lsl`, `lsr`, `asr`, `ror`: by a constant or by a register, in three shapes.
fn shift(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let amount = match ops {
        [rd, rm, amount] => {
            d.rd = loosely(rd);
            d.rm = loosely(rm);
            amount
        }
        // ARM's `MOV r0, r4, LSL #9`, which capstone renders `lsl r0, r4` with the amount hanging
        // off the source and not as a third operand. Read as the Thumb two-operand form below it
        // would make the destination its own source and the amount a register number.
        [rd, rm] if rm.as_reg().is_some() && rm.shift != Shift::None => {
            d.rd = loosely(rd);
            d.rm = loosely(rm);
            match rm.shift {
                Shift::By { amount: ShiftAmount::Register(reg), .. } => {
                    d.set(Flags::SHIFT_BY_REG);
                    d.rs = Some(reg.core()?);
                }
                Shift::By { amount: ShiftAmount::Immediate(amount), .. } | Shift::Unknown { value: amount, .. } => {
                    d.shift_amt = low_byte(amount);
                }
                Shift::None => {}
            }
            d.rd?;
            d.rm?;
            return Some(d);
        }
        // Thumb's `lsls r4, #18`: the destination is the source.
        [rd, amount] => {
            d.rd = loosely(rd);
            d.rm = d.rd;
            amount
        }
        _ => return None,
    };
    if let Some(amount) = amount.as_imm() {
        d.shift_amt = low_byte(amount.cast_unsigned());
    } else {
        d.rs = amount.as_reg()?.core();
        d.set(Flags::SHIFT_BY_REG);
    }
    d.rd?;
    d.rm?;
    Some(d)
}

/// `rrx rd, rm`. The reference does not ask whether either is a register.
fn rotate_with_carry(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rm] = ops else { return None };
    d.rd = loosely(rd);
    d.rm = loosely(rm);
    Some(d)
}

fn unary(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rm] = ops else { return None };
    d.rd = Some(loosely(rd)?);
    d.rm = Some(loosely(rm)?);
    Some(d)
}

/// The extensions: `uxtb rd, rm, ror #8` and, with an addend, `uxtab rd, rn, rm`. Only rd is asked
/// to be a register.
fn extend(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let rm = match ops {
        [rd, rm] => {
            d.rd = loosely(rd);
            rm
        }
        [rd, rn, rm] => {
            d.rd = loosely(rd);
            d.rn = loosely(rn);
            rm
        }
        _ => return None,
    };
    d.rm = loosely(rm);
    d.shifted_by(rm.shift);
    d.rd?;
    Some(d)
}

// ---------------------------------------------------------------- multiplies

/// `mul`, `sdiv`, `udiv`. None of the three multiplies below asks whether its operands are
/// registers: the reference does not.
fn multiply(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rn, rm] = ops else { return None };
    (d.rd, d.rn, d.rm) = (loosely(rd), loosely(rn), loosely(rm));
    Some(d)
}

fn multiply_accumulate(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rn, rm, addend] = ops else { return None };
    (d.rd, d.rn, d.rm, d.rs) = (loosely(rd), loosely(rn), loosely(rm), loosely(addend));
    Some(d)
}

/// `umull lo, hi, rn, rm`: the low word of the result in rd and the high in rs.
fn multiply_long(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [low, high, rn, rm] = ops else { return None };
    (d.rd, d.rs, d.rn, d.rm) = (loosely(low), loosely(high), loosely(rn), loosely(rm));
    Some(d)
}

/// The same shape for the halfword multiply-accumulates, which do ask.
fn multiply_halves_long(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [low, high, rn, rm] = ops else { return None };
    (d.rd, d.rs, d.rn, d.rm) = (Some(loosely(low)?), Some(loosely(high)?), Some(loosely(rn)?), Some(loosely(rm)?));
    Some(d)
}

/// rd, rn, rm, each a core register; and for the forms that say so, rd not the pc.
fn three_registers(mut d: Draft, ops: &[Operand], rd_is_not_pc: bool) -> Option<Draft> {
    let [rd, rn, rm] = ops else { return None };
    (d.rd, d.rn, d.rm) = (Some(loosely(rd)?), Some(loosely(rn)?), Some(loosely(rm)?));
    (!rd_is_not_pc || d.rd != Some(CoreReg::PC)).then_some(d)
}

/// rd, rn, rm and a fourth in rs: an addend or an accumulator.
fn four_registers(mut d: Draft, ops: &[Operand], rd_is_not_pc: bool) -> Option<Draft> {
    let [rd, rn, rm, fourth] = ops else { return None };
    (d.rd, d.rn, d.rm, d.rs) = (Some(loosely(rd)?), Some(loosely(rn)?), Some(loosely(rm)?), Some(loosely(fourth)?));
    (!rd_is_not_pc || d.rd != Some(CoreReg::PC)).then_some(d)
}

/// `ssat rd, #width, rm, lsl #n`.
fn saturate(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, width, rm] = ops else { return None };
    d.imm = width.as_imm()?.cast_unsigned();
    d.rd = loosely(rd);
    d.rm = loosely(rm);
    d.shifted_by(rm.shift);
    d.rd?;
    d.rm?;
    Some(d)
}

/// `ssat16 rd, #width, rm`: SSAT's record with bit 0 of `extra` saying each halfword is clamped
/// on its own, and no shift, which the encoding has none of.
fn saturate_halves(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, width, rm] = ops else { return None };
    d.imm = width.as_imm()?.cast_unsigned();
    d.extra = 1;
    d.rd = Some(loosely(rd)?);
    d.rm = Some(loosely(rm)?);
    (d.rd != Some(CoreReg::PC)).then_some(d)
}

fn pack(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rn, rm] = ops else { return None };
    (d.rd, d.rn, d.rm) = (loosely(rd), loosely(rn), loosely(rm));
    d.shifted_by(rm.shift);
    d.rd?;
    d.rn?;
    d.rm?;
    Some(d)
}

/// `qadd rd, rm, rn`: rm is the one added to.
fn saturating_arithmetic(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rm, rn] = ops else { return None };
    (d.rd, d.rm, d.rn) = (Some(loosely(rd)?), Some(loosely(rm)?), Some(loosely(rn)?));
    (d.rd != Some(CoreReg::PC)).then_some(d)
}

// ---------------------------------------------------------------- the odd ones

/// `udf #n`, `svc #n`, `bkpt #n`: the number is the first operand's word, if there is an operand.
fn numbered(mut d: Draft, ops: &[Operand]) -> Draft {
    d.imm = ops.first().map_or(0, |op| op.word().cast_unsigned());
    d
}

/// `adr rd, label`, which is `add rd, pc, #offset`: a constant.
fn address(mut d: Draft, ops: &[Operand], at: Place) -> Option<Draft> {
    let [rd, offset] = ops else { return None };
    let offset = offset.as_imm()?;
    d.rd = Some(loosely(rd)?);
    d.imm = at.pc_aligned().wrapping_add(offset.cast_unsigned());
    d.clear(Flags::SETFLAGS);
    d.set(Flags::ABSOLUTE);
    Some(d)
}

/// A bit field as a record keeps it: the low bit, and the width in the next byte.
fn bitfield(lsb: &Operand, width: &Operand) -> u32 {
    (lsb.word().cast_unsigned() & 0xFF) | ((width.word().cast_unsigned() & 0xFF) << 8)
}

/// `ubfx`, `sbfx` and `bfi`: rd, rm and a field. Nothing is asked of the registers.
fn bitfield_of_two(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rm, lsb, width] = ops else { return None };
    (d.rd, d.rm, d.imm) = (loosely(rd), loosely(rm), bitfield(lsb, width));
    Some(d)
}

fn bitfield_clear(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, lsb, width] = ops else { return None };
    (d.rd, d.imm) = (loosely(rd), bitfield(lsb, width));
    Some(d)
}

// ---------------------------------------------------------------- memory

/// A load or a store: `ldr rd, [rn, #imm]`, with an index register, pre- or post-indexed, and for
/// the pairs a second register in rs.
fn memory(
    mut d: Draft,
    access: Access,
    pair: bool,
    ops: &[Operand],
    detail: &Detail<'_>,
    at: Place,
    mutation: Mutation,
) -> Option<Draft> {
    let (rd, second, address, tail) = match (pair, ops) {
        (false, [rd, address, tail @ ..]) => (rd, None, address, tail.first()),
        (true, [rd, second, address, tail @ ..]) => (rd, Some(second), address, tail.first()),
        _ => return None,
    };
    let mem = address.as_mem()?;
    d.rd = loosely(rd);
    if let Some(second) = second {
        d.rs = loosely(second);
    }
    d.rn = mem.base.core();
    d.rd?;
    d.rn?;

    // An operand after the address is what makes an access post-indexed, and post-indexing is a
    // write-back: no encoding with P clear leaves the base alone. capstone's own word for it is
    // a second opinion and a wrong one for the byte forms -- `ldr r2, [r1], r3` is said to write
    // back and `ldrb r2, [r1], r3` is not.
    if tail.is_none() {
        d.set(Flags::PREINDEX);
    }
    if tail.is_some() || detail.writeback {
        d.set(Flags::WRITEBACK);
    }
    // A load into its own base keeps what it loaded: `ldrne r5, [r5], #0` is a conditional
    // dereference in place. Only the write-back goes; the address is formed the same.
    if access == Access::Load && (d.rd == d.rn || (pair && d.rs == d.rn)) {
        d.clear(Flags::WRITEBACK);
    }

    if !mem.index.is_none() {
        d.set(Flags::REG_OPERAND);
        d.rm = Some(mem.index.core()?);
        // `ldrb r2, [r4, -r1]` comes with a scale of one and the sign on the operand, so the
        // scale alone misses it and the address comes out base plus index.
        if mem.scale < 0 || (address.subtracted && mutation != Mutation::IndexSign) {
            d.set(Flags::SUBTRACT);
        }
        d.shifted_by(address.shift);
    } else {
        let mut displacement = i64::from(mem.disp);
        if let Some(tail) = tail {
            if let Some(value) = tail.as_imm() {
                // A displacement inside the brackets carries its sign and a post-index immediate
                // never does: `ldr r1, [r6], #-8` is an eight with the direction on the operand.
                displacement = if tail.subtracted { i64::from(value).wrapping_neg() } else { i64::from(value) };
            } else if let Some(reg) = tail.as_reg() {
                // A post-index register may be shifted and may be subtracted, and both are said
                // of this operand and not of the address.
                d.set(Flags::REG_OPERAND);
                d.rm = Some(reg.core()?);
                if tail.subtracted {
                    d.set(Flags::SUBTRACT);
                }
                d.shifted_by(tail.shift);
                displacement = 0;
            }
        }
        if displacement < 0 {
            d.set(Flags::SUBTRACT);
            displacement = displacement.wrapping_neg();
        }
        d.imm = displacement as u32;
    }

    // A literal load: the pc folded into an address here.
    if d.rn == Some(CoreReg::PC) && !d.flags.reg_operand() {
        let base = if mutation == Mutation::LiteralAlign { at.pc() } else { at.pc_aligned() };
        d.imm = if d.flags.subtract() { base.wrapping_sub(d.imm) } else { base.wrapping_add(d.imm) };
        d.set(Flags::ABSOLUTE);
        d.clear(Flags::SUBTRACT | Flags::WRITEBACK);
    }
    Some(d)
}

/// `ldrex rt, [rn]` and `strex status, rt, [rn]`, and the doubleword pair, which names a second
/// register and keeps it in rs. Thumb-2 allows a displacement, which the record carries; nothing
/// in the encoding of an exclusive access has an index, so a form that claims one is a decode of
/// something else.
fn exclusive(mut d: Draft, access: Access, pair: bool, ops: &[Operand]) -> Option<Draft> {
    let (rd, value, second, address) = match (access, pair, ops) {
        (Access::Load, false, [rt, address]) => (rt, None, None, address),
        (Access::Load, true, [rt, rt2, address]) => (rt, None, Some(rt2), address),
        (Access::Store, false, [status, rt, address]) => (status, Some(rt), None, address),
        (Access::Store, true, [status, rt, rt2, address]) => (status, Some(rt), Some(rt2), address),
        _ => return None,
    };
    let mem = address.as_mem()?;
    d.rd = loosely(rd);
    if let Some(value) = value {
        d.rm = Some(loosely(value)?);
    }
    if let Some(second) = second {
        d.rs = Some(loosely(second)?);
    }
    d.rn = mem.base.core();
    d.rd?;
    d.rn?;
    if !mem.index.is_none() {
        return None;
    }
    d.imm = mem.disp.cast_unsigned();
    Some(d)
}

/// `swp rd, rm, [rn]`: a bare base register and nothing else.
fn swap(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, rm, address] = ops else { return None };
    let mem = address.as_mem()?;
    if !mem.index.is_none() || mem.disp != 0 {
        return None;
    }
    (d.rd, d.rm, d.rn) = (Some(loosely(rd)?), Some(loosely(rm)?), Some(mem.base.core()?));
    Some(d)
}

/// A block move: `push` and `pop`, whose base is the stack pointer and always written back, and
/// `ldm` and `stm`, whose first operand is the base. The registers moved are a mask.
fn block(
    mut d: Draft,
    mode: BlockMode,
    base: Option<Operand>,
    operands: Operands<'_>,
    writeback: bool,
    mutation: Mutation,
) -> Option<Draft> {
    let listed = match base {
        Some(base) => {
            d.rn = Some(loosely(&base)?);
            1
        }
        None => {
            d.rn = Some(CoreReg::SP);
            0
        }
    };
    d.extra = mode as u8;
    if writeback {
        d.set(Flags::WRITEBACK);
    }
    let mut mask = 0u32;
    for (position, op) in operands.iter().skip(listed).enumerate() {
        let reg = loosely(&op)?;
        let bit = if mutation == Mutation::LdmMask { position as u32 } else { u32::from(reg.number()) };
        mask |= 1u32.wrapping_shl(bit);
    }
    if mask == 0 {
        return None;
    }
    d.imm = mask;
    Some(d)
}

// ---------------------------------------------------------------- control flow

fn branch(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [target] = ops else { return None };
    d.imm = target.as_imm()?.cast_unsigned();
    Some(d)
}

fn branch_link_exchange(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [target] = ops else { return None };
    if let Some(address) = target.as_imm() {
        d.op = Op::BlxImm;
        d.imm = address.cast_unsigned();
    } else {
        d.rm = target.as_reg()?.core();
        d.op = Op::BlxReg;
    }
    Some(d)
}

fn branch_exchange(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [target] = ops else { return None };
    d.rm = target.as_reg()?.core();
    Some(d)
}

/// `cbz rn, label`: the test is the opcode, not a condition.
fn compare_branch(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rn, target] = ops else { return None };
    d.rn = loosely(rn);
    d.imm = target.word().cast_unsigned();
    d.cond = Cond::Al;
    Some(d)
}

/// `tbb [rn, rm]`. Off the pc, the table is right after the instruction, and where that is goes
/// into the record.
fn table_branch(mut d: Draft, ops: &[Operand], at: Place) -> Option<Draft> {
    let [table] = ops else { return None };
    let mem = table.as_mem()?;
    d.rn = mem.base.core();
    d.rm = mem.index.core();
    if d.rn == Some(CoreReg::PC) {
        d.set(Flags::ABSOLUTE);
        d.imm = at.pc();
    }
    Some(d)
}

// ---------------------------------------------------------------- system

/// A coprocessor register as an MRC or MCR names it: the coprocessor, opc1, CRn, CRm and opc2.
type CoprocessorRegister = [Option<i32>; 5];

/// The thread registers, `p15, 0, rt, c13, c0, <opc2>`: TPIDRURW is opc2 2, the word user code may
/// read and write, and TPIDRURO 3, the one it may read.
const TPIDRURW: CoprocessorRegister = [Some(15), Some(0), Some(13), Some(0), Some(2)];
const TPIDRURO: CoprocessorRegister = [Some(15), Some(0), Some(13), Some(0), Some(3)];

/// The register the six operands of an MRC or MCR name; none of anything else.
fn coprocessor_register(ops: &[Operand]) -> CoprocessorRegister {
    let [coprocessor, opc1, _rt, crn, crm, opc2] = ops else { return [None; 5] };
    [coprocessor.as_coprocessor(), opc1.as_imm(), crn.as_coprocessor_reg(), crm.as_coprocessor_reg(), opc2.as_imm()]
}

/// The barriers and the cache maintenance as armv6 wrote them: `mcr p15, 0, rt, c7, ...`. DMB is
/// c7, c10, 5; DSB c7, c10, 4; ISB c7, c5, 4; everything else c7 names maintains a cache there is
/// none of. And `mcr p15, 0, rt, c13, c0, 2`, a write of TPIDRURW, rt in `rm`, where the answers
/// are the iPhone's (`ios32_ir::answers`): an iPhone 5 lets user code write it, a word of each
/// thread's. Only p15 and only opc1 nought: any other coprocessor write is a system register a
/// guest would read back, and is refused.
fn coprocessor_write(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [coprocessor, opc1, rt, crn, crm, opc2] = ops else { return None };
    if coprocessor_register(ops) == TPIDRURW && answers::iphone() {
        d.rm = Some(rt.as_reg()?.core()?);
        return (d.rm != Some(CoreReg::PC)).then_some(d.with(Op::McrTpidrurw));
    }
    if (coprocessor.as_coprocessor(), opc1.as_imm(), crn.as_coprocessor_reg()) != (Some(15), Some(0), Some(7)) {
        return None;
    }
    let barrier = match (crm.as_coprocessor_reg()?, opc2.as_imm()?) {
        (10, 5) => Some(Barrier::Dmb),
        (10, 4) => Some(Barrier::Dsb),
        (5, 4) => Some(Barrier::Isb),
        _ => None,
    };
    Some(match barrier {
        Some(which) => Draft { extra: which as u8, ..d.with(Op::Barrier) },
        None => d.with(Op::Nop),
    })
}

/// The coprocessor reads a program here makes: `mrc p15, 0, rt, c13, c0, 3`, the thread register,
/// where iOS keeps the running thread's TSD array; and `mrc p15, 0, rt, c13, c0, 2`, TPIDRURW, the
/// thread's word user code may write, where the answers are the iPhone's (`ios32_ir::answers`).
/// Every other is a register iOS keeps from user code, and refused.
fn coprocessor_read(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [_, _, rt, _, _, _] = ops else { return None };
    let op = match coprocessor_register(ops) {
        TPIDRURO => Op::MrcTpidruro,
        TPIDRURW if answers::iphone() => Op::MrcTpidrurw,
        _ => return None,
    };
    d.rd = Some(rt.as_reg()?.core()?);
    (d.rd != Some(CoreReg::PC)).then_some(d.with(op))
}

/// `mrs rd, apsr`.
fn status_read(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [rd, source] = ops else { return None };
    let rd = rd.as_reg()?;
    if source.as_reg()? != Reg::APSR {
        return None;
    }
    d.rd = Some(rd.core()?);
    (d.rd != Some(CoreReg::PC)).then_some(d)
}

/// `msr apsr_<fields>, rm`. Bit 0 of `extra` says the write reaches NZCV and Q and bit 1 the GE
/// bits; bit 2 that what is written is the constant in `imm` and no register, as ARM's
/// `msr apsr_nzcvq, #0xf8000000` has it.
fn status_write(mut d: Draft, ops: &[Operand]) -> Option<Draft> {
    let [fields, source] = ops else { return None };
    let fields = fields.as_sysreg()?;
    let which = match fields {
        SysReg::APSR_NZCVQ => 1,
        SysReg::APSR_G => 2,
        SysReg::APSR_NZCVQG => 3,
        _ => return None,
    };
    if let Some(value) = source.as_imm().filter(|_| answers::iphone()) {
        d.extra = which | 4;
        d.imm = value.cast_unsigned();
        return Some(d);
    }
    d.extra = which;
    d.rm = Some(source.as_reg()?.core()?);
    (d.rm != Some(CoreReg::PC)).then_some(d)
}

//! The scalar floating point and NEON: what their forms share, and the order they are tried in.
//!
//! `lowerVfp` and `lowerNeon` of the C++ lowering were what this is now. A mnemonic beginning
//! `v` or `f` names a stem -- `vmls`, `vld1`, the deprecated `fldmiax` -- and a stem names forms:
//! the scalar floating point's ([`vfp::Form`]) and NEON's ([`neon::Form`]), each list in the
//! order the reference tries them. The scalar ones go first; what none of them takes goes to the
//! vector ones; and what neither takes is a record that says so, `VFP_TODO` or `NEON_TODO`.
//!
//! That last record is where this part of the reference leaves the most behind. It fills a
//! record a field at a time and does not take back what it wrote when a form gives up part of the
//! way, and the record of an instruction no form takes is made from what is left -- so a `vldr`
//! whose base is no core register comes out `VFP_TODO` with the double-precision bit of the form
//! that refused it. A form here says what it leaves, by name, in the [`Left`] it refuses with,
//! and nothing else of an attempt reaches the record.

use core::cell::OnceCell;

use ios32_ir::{Flags, Op, Record};

use crate::Mutation;
use crate::capstone::{CoreReg, Detail, Instruction, InstructionId, Mode, Operand, Operands, Reg, RegClass};
use crate::mnemonic::{Datatype, Datatypes, Mnemonic, without_condition};
use crate::record::{Cond, NO_REG, NO_SHIFT, Place, low_byte, thumb_flag};
use crate::text::ListSubscripts;
use crate::text::OperandText;
use crate::{neon, vfp};

/// `FP_DOUBLE`: the scalar operation is on D registers.
pub const FP_DOUBLE: u8 = 1 << 0;
/// `FP_EXTRA_WORD`: a deprecated `fldmiax`-style block move, which steps the base one word further.
pub const FP_EXTRA_WORD: u8 = 1 << 1;
/// `FP_CMP_ZERO`: a `vcmp` against the constant nought. The bit `FP_EXTRA_WORD` is, of another op.
pub const FP_CMP_ZERO: u8 = 1 << 1;
/// `FP_CMP_SIGNAL`: `vcmpe`.
pub const FP_CMP_SIGNAL: u8 = 1 << 2;
/// `FP_CVT_FPSCR_ROUND`: `vcvtr`, which rounds by FPSCR and not toward zero.
pub const FP_CVT_FPSCR_ROUND: u8 = 1 << 7;
/// `FP_FIX_HALFWORD`: a `VCVT_FIX` whose fixed point is a halfword, `vcvt.s16.f32 s0, s0, #8` --
/// read from the register's low half, and written there sign- or zero-extended. The bit
/// `FP_CVT_FPSCR_ROUND` is, of another op.
pub const FP_FIX_HALFWORD: u8 = 1 << 7;
/// `VCVT_F16_TOP`: a `VCVT_F16` of the top half, `vcvtt`'s, and not the bottom one.
pub const VCVT_F16_TOP: u8 = 1 << 1;

/// The forms a stem names: the scalar floating point's, tried first, and NEON's, each in the order
/// the reference tries them.
#[derive(Clone, Copy, Debug)]
pub struct Forms {
    pub scalar: &'static [vfp::Form],
    pub vector: &'static [neon::Form],
}

impl Forms {
    /// The forms a stem names, or nothing for bytes that are no stem: which stems there are is the
    /// two tables' together.
    pub fn named(stem: &[u8]) -> Option<Forms> {
        let forms = Forms { scalar: vfp::Form::named(stem), vector: neon::Form::named(stem) };
        (!forms.scalar.is_empty() || !forms.vector.is_empty()).then_some(forms)
    }

    /// The forms a mnemonic's stem names: `vmls` is `vmls`, and `vld1eq.64` is `vld1`.
    ///
    /// A condition comes off only where what is left is a stem -- `vmls` ends in `ls` -- and
    /// nothing else does: no stem of these takes an `s`. A mnemonic that is no stem either way
    /// names no form.
    pub fn of(mnemonic: &Mnemonic<'_>) -> Option<Forms> {
        let head = mnemonic.head();
        Forms::named(head).or_else(|| Forms::named(without_condition(head)?))
    }
}

/// The two precisions of the scalar floating point.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Precision {
    Single,
    Double,
}

impl Precision {
    /// What a record's `extra` says of it.
    pub const fn extra(self) -> u8 {
        match self {
            Precision::Single => 0,
            Precision::Double => FP_DOUBLE,
        }
    }
}

/// One side of a conversion, `ios32::IrFpKind`: a float of either precision, or a word.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FpKind {
    F32,
    F64,
    S32,
    U32,
}

impl FpKind {
    /// The kind a datatype names. The half-precision ones name none: no record of the scalar
    /// conversion has a kind for them.
    pub fn of(datatype: Option<Datatype>) -> Option<FpKind> {
        match datatype? {
            Datatype::F32 => Some(FpKind::F32),
            Datatype::F64 => Some(FpKind::F64),
            Datatype::S32 => Some(FpKind::S32),
            Datatype::U32 => Some(FpKind::U32),
            Datatype::I8
            | Datatype::I16
            | Datatype::I32
            | Datatype::I64
            | Datatype::S8
            | Datatype::S16
            | Datatype::S64
            | Datatype::U8
            | Datatype::U16
            | Datatype::U64
            | Datatype::F16
            | Datatype::Bits8
            | Datatype::Bits16
            | Datatype::Bits32
            | Datatype::Bits64
            | Datatype::Other => None,
        }
    }

    pub const fn is_float(self) -> bool {
        matches!(self, FpKind::F32 | FpKind::F64)
    }

    /// The two kinds of a conversion as a record's `extra` packs them: the destination's above
    /// the source's.
    pub const fn conversion(to: FpKind, from: FpKind) -> u8 {
        ((to as u8) << 4) | ((from as u8) << 1)
    }
}

/// A register as a record's field holds it: its number within its own file, or none.
pub trait Field: Copy {
    fn field(self) -> u8;
}

impl Field for RegClass {
    /// The number of a core register, or of a single, double or quad register within its own
    /// file -- the reference's `regClass` index, which for a quad is the quad's own number -- and
    /// none for anything else.
    fn field(self) -> u8 {
        match self {
            RegClass::Core(core) => core.number(),
            RegClass::Single(n) | RegClass::Double(n) | RegClass::Quad(n) => n,
            RegClass::Other => NO_REG,
        }
    }
}

impl Field for CoreReg {
    fn field(self) -> u8 {
        self.number()
    }
}

/// A record of the floating point or NEON as a form makes it: the opcode and the fields the form
/// fills, and the rest as a blank record has them. What every record of an instruction says
/// besides -- its condition, its set, its S bit, its size -- is [`Start`]'s.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct FormRecord {
    op: Op,
    rd: u8,
    rn: u8,
    rm: u8,
    rs: u8,
    imm: u32,
    shift_type: u8,
    shift_amt: u8,
    extra: u8,
    flags: Flags,
}

impl FormRecord {
    pub const fn new(op: Op) -> FormRecord {
        FormRecord {
            op,
            rd: NO_REG,
            rn: NO_REG,
            rm: NO_REG,
            rs: NO_REG,
            imm: 0,
            shift_type: NO_SHIFT,
            shift_amt: 0,
            extra: 0,
            flags: Flags::from_bits(0),
        }
    }

    pub fn rd(self, reg: impl Field) -> FormRecord {
        FormRecord { rd: reg.field(), ..self }
    }

    pub fn rn(self, reg: impl Field) -> FormRecord {
        FormRecord { rn: reg.field(), ..self }
    }

    pub fn rm(self, reg: impl Field) -> FormRecord {
        FormRecord { rm: reg.field(), ..self }
    }

    pub fn rs(self, reg: impl Field) -> FormRecord {
        FormRecord { rs: reg.field(), ..self }
    }

    pub const fn imm(self, imm: u32) -> FormRecord {
        FormRecord { imm, ..self }
    }

    pub const fn extra(self, extra: u8) -> FormRecord {
        FormRecord { extra, ..self }
    }

    pub const fn shift_amt(self, shift_amt: u8) -> FormRecord {
        FormRecord { shift_amt, ..self }
    }

    /// How many members a NEON structure has, which its record keeps where a shift's kind is.
    pub const fn members(self, members: u8) -> FormRecord {
        FormRecord { shift_type: members, ..self }
    }

    /// The step between the registers of a NEON structure list, which its record keeps in `rs`.
    pub const fn stride(self, stride: u8) -> FormRecord {
        FormRecord { rs: stride, ..self }
    }

    pub fn flag(self, flag: Flags) -> FormRecord {
        FormRecord { flags: self.flags | flag, ..self }
    }
}

/// What a form that gave up part of the way leaves in the record behind it: the fields it wrote
/// before it refused, which the reference does not take back. Only the record of an instruction no
/// form takes shows them -- its opcode, its registers and its immediate are written over -- so
/// only these three are kept.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Left {
    pub extra: Option<u8>,
    pub shift_amt: Option<u8>,
    pub writeback: bool,
}

impl Left {
    /// What a form that refuses before it writes anything leaves.
    pub const NOTHING: Left = Left { extra: None, shift_amt: None, writeback: false };

    /// What a form leaves that wrote `extra` and then refused.
    pub const fn extra(extra: u8) -> Left {
        Left { extra: Some(extra), ..Left::NOTHING }
    }

    /// What is left after this, of a form tried after the one that left `earlier`: each field the
    /// later one wrote is its, and the rest the earlier one's.
    pub fn over(self, earlier: Left) -> Left {
        Left {
            extra: self.extra.or(earlier.extra),
            shift_amt: self.shift_amt.or(earlier.shift_amt),
            writeback: self.writeback || earlier.writeback,
        }
    }
}

/// What a form made: a record, or a refusal and what it left.
pub type Tried = Result<FormRecord, Left>;

/// The class of an operand that is a register; [`RegClass::Other`] for any other operand.
pub fn class(op: &Operand) -> RegClass {
    op.as_reg().map_or(RegClass::Other, Reg::class)
}

/// Which register files an instruction's operands name: whether any is a quad or a double, and
/// whether every register is a double or a core register, or a single or a core register.
#[derive(Clone, Copy)]
struct Files {
    quad: bool,
    double: bool,
    only_doubles: bool,
    only_singles: bool,
}

/// An instruction of the floating point or NEON, read once for its forms.
pub struct Decoded<'r> {
    pub operands: Operands<'r>,
    pub datatypes: Datatypes,
    pub at: Place,
    /// capstone's word for whether the base is written back.
    pub writeback: bool,
    /// capstone's text of the operands, and what it says that the operands do not -- read when a
    /// form first asks, which most never do.
    op_str: &'r [u8],
    text: OnceCell<OperandText<'r>>,
    /// Which register files the operands name, for the scalar forms' shape and the record of what
    /// nothing takes.
    files: OnceCell<Files>,
    /// The fault the lowering commits, for `m32run --lower-diff --mutate`.
    pub mutation: Mutation,
}

impl Decoded<'_> {
    /// The lane subscript on the last operand: `vmul.f32 q8, q9, d0[1]`, `vmov.s16 r0, d0[1]`.
    pub fn last_lane(&self) -> Option<u32> {
        self.text().last_lane().map(|lane| self.lane(lane))
    }

    /// The lane subscript on a double that is the first operand: `vmov.32 d0[1], r4`.
    pub fn first_double_lane(&self) -> Option<u32> {
        self.text().first_double_lane().map(|lane| self.lane(lane))
    }

    /// What the subscripts of a register list say: `{d0[], d1[]}`, `{d16[1]}`.
    pub fn list_subscripts(&self) -> ListSubscripts {
        let said = self.text().list_subscripts();
        ListSubscripts {
            every_lane: said.every_lane && self.mutation != Mutation::Broadcast,
            lane: said.lane.map(|lane| self.lane(lane)),
        }
    }

    fn lane(&self, lane: u32) -> u32 {
        if self.mutation == Mutation::Lane { 0 } else { lane }
    }

    /// How many operands capstone listed.
    pub const fn count(&self) -> usize {
        self.operands.len()
    }

    pub fn operand(&self, at: usize) -> Option<Operand> {
        self.operands.get(at)
    }

    /// The operands, if there are exactly `N` of them.
    pub fn exactly<const N: usize>(&self) -> Option<[Operand; N]> {
        if self.operands.len() != N {
            return None;
        }
        let mut out = [Operand::immediate(0); N];
        for (slot, op) in out.iter_mut().zip(self.operands.iter()) {
            *slot = op;
        }
        Some(out)
    }

    /// The `n`th datatype.
    pub fn datatype(&self, at: usize) -> Option<Datatype> {
        self.datatypes.get(at)
    }

    /// Whether this is NEON's and not the scalar floating point's: any quad register makes it a
    /// vector, and a double does unless the datatype is `f64` or there is none --
    /// `vmul.f32 d0, d1, d2` works on two lanes, and `vmul.f64 d0, d1, d2` on one double.
    pub fn is_vector(&self) -> bool {
        let files = self.files();
        files.quad || (files.double && self.datatypes.count() != 0 && !self.datatypes.has(Datatype::F64))
    }

    /// The precision of a scalar operation: doubles with `f64` and singles with `f32`, every
    /// register operand of the one file or a core register. None for a vector or anything else.
    pub fn scalar_shape(&self) -> Option<Precision> {
        if self.is_vector() {
            return None;
        }
        let files = self.files();
        if self.datatypes.has(Datatype::F64) {
            files.only_doubles.then_some(Precision::Double)
        } else if self.datatypes.has(Datatype::F32) {
            files.only_singles.then_some(Precision::Single)
        } else {
            None
        }
    }

    /// Which register files the operands name, read in one pass.
    fn files(&self) -> Files {
        *self.files.get_or_init(|| {
            let mut files = Files { quad: false, double: false, only_doubles: true, only_singles: true };
            for op in self.operands.iter() {
                let Some(reg) = op.as_reg() else { continue };
                let (double, single) = match reg.class() {
                    RegClass::Quad(_) => {
                        files.quad = true;
                        (false, false)
                    }
                    RegClass::Double(_) => {
                        files.double = true;
                        (true, false)
                    }
                    RegClass::Single(_) => (false, true),
                    RegClass::Core(_) => (true, true),
                    RegClass::Other => (false, false),
                };
                files.only_doubles &= double;
                files.only_singles &= single;
            }
            files
        })
    }

    /// What the operand text says that the operands do not, read the first time a form asks.
    fn text(&self) -> &OperandText<'_> {
        self.text.get_or_init(|| OperandText::read(self.op_str))
    }
}

/// What every record of a named instruction says whichever form made it.
#[derive(Clone, Copy)]
struct Start {
    cond: Cond,
    flags: Flags,
    size: u8,
    mutation: Mutation,
}

impl Start {
    /// The record of an instruction no form takes: `NEON_TODO` for one of NEON's, `VFP_TODO` for
    /// the rest, with capstone's number for it in `imm` and no register -- and, as the reference
    /// makes it, what the forms that refused it left.
    fn not_taken(self, vector: bool, id: InstructionId, left: Left) -> Record {
        let op = if vector { Op::NeonTodo } else { Op::VfpTodo };
        let left = if self.mutation == Mutation::TodoLeak { Left::NOTHING } else { left };
        let op = if self.mutation == Mutation::TodoKind { Op::VfpTodo } else { op };
        let mut record =
            FormRecord::new(op).imm(id.0).extra(left.extra.unwrap_or(0)).shift_amt(left.shift_amt.unwrap_or(0));
        if left.writeback {
            record = record.flag(Flags::WRITEBACK);
        }
        self.finish(record)
    }

    fn finish(self, record: FormRecord) -> Record {
        Record {
            op: record.op as u16,
            cond: self.cond as u8,
            flags: self.flags | record.flags,
            rd: record.rd,
            rn: record.rn,
            rm: record.rm,
            rs: record.rs,
            imm: record.imm,
            shift_type: record.shift_type,
            shift_amt: record.shift_amt,
            size: self.size,
            extra: record.extra,
        }
    }
}

/// Lowers an instruction whose mnemonic begins `v` or `f`.
pub fn lower(
    instruction: &Instruction<'_>,
    detail: &Detail<'_>,
    mnemonic: &Mnemonic<'_>,
    set: Mode,
    mutation: Mutation,
) -> Record {
    let mut flags = thumb_flag(set);
    // No stem of these is one of the three whose S bit capstone misreports.
    if detail.update_flags {
        flags = flags | Flags::SETFLAGS;
    }
    let start = Start { cond: Cond::of(detail.cc), flags, size: low_byte(u32::from(instruction.size)), mutation };
    let decoded = Decoded {
        operands: detail.operands,
        datatypes: mnemonic.datatypes(),
        at: Place::of(instruction, set),
        writeback: detail.writeback,
        op_str: instruction.op_str(),
        text: OnceCell::new(),
        files: OnceCell::new(),
        mutation,
    };
    let (scalar, vector) = Forms::of(mnemonic).map_or((&[][..], &[][..]), |forms| (forms.scalar, forms.vector));
    if vfp::names_a_register_user_code_may_not_read(scalar, &decoded) {
        return crate::integer::unsupported(instruction.id, start.size, set, mutation);
    }
    // A NEON form never meets what a scalar one left: the scalar forms that leave anything are the
    // transfers, the block moves and `vmov`, and of their stems only `vmov` has NEON forms, every
    // record of which writes the `extra` that is all `vmov`'s scalar form leaves.
    let lowered = vfp::lower(scalar, &decoded)
        .or_else(|scalar_left| neon::lower(vector, &decoded).map_err(|vector_left| vector_left.over(scalar_left)));
    match lowered {
        Ok(record) => start.finish(record),
        Err(left) => start.not_taken(decoded.is_vector(), instruction.id, left),
    }
}

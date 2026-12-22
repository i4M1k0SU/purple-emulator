//! NEON, lowered: what `lowerNeon` of the C++ lowering was, and `tools/m32/ir.py`'s is.
//!
//! A stem names the forms below in the order the reference tries them; each form says which
//! operands it admits, and the first that admits them lowers them or refuses. A refusal is the
//! same refusal whichever check made it -- the instruction is one neither the scalar forms nor these
//! take -- except where a form had written part of the record first: three of them write the lanes
//! before they look at a lane subscript, and the structure loads write the lanes, the base and the
//! write-back before they look at the registers' stride. What each leaves is said where it is.
//!
//! What capstone says only in its text -- a lane, the empty brackets of a broadcast -- comes from
//! the text read once ([`OperandText`](crate::text::OperandText)), and nothing here searches bytes.

use ios32_ir::{Flags, Op, answers};

use crate::Mutation;
use crate::capstone::{Operand, OperandKind, RegClass};
use crate::float::{Decoded, Field, FormRecord, FpKind, Left, Tried, class};
use crate::mnemonic::{Access, Datatype};
use crate::text::ListSubscripts;

/// `NEON_QUAD`: two doubles rather than one.
const QUAD: u8 = 1 << 0;
/// `NEON_BYLANE`: the last operand is one lane, broadcast, with its number in `imm`.
const BY_LANE: u8 = 1 << 5;

/// What an operation says of itself in `extra` beside its lanes -- a comparison its predicate, a
/// reversal the size of what its lanes are reversed in -- in bits 5 upward.
const fn own(bits: u8) -> u8 {
    bits << 5
}

/// The size of a lane, as a record's two bits keep it: log2 of its bytes.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub enum LaneSize {
    B8,
    B16,
    B32,
    B64,
}

impl LaneSize {
    /// How many bits a lane is.
    const fn bits(self) -> i32 {
        match self {
            LaneSize::B8 => 8,
            LaneSize::B16 => 16,
            LaneSize::B32 => 32,
            LaneSize::B64 => 64,
        }
    }

    /// Half that: the most a narrowing shift moves by.
    const fn half_bits(self) -> i32 {
        match self {
            LaneSize::B8 => 4,
            LaneSize::B16 => 8,
            LaneSize::B32 => 16,
            LaneSize::B64 => 32,
        }
    }

    /// How many lanes of this size a double has: what a lane subscript is below.
    const fn in_double(self) -> u32 {
        match self {
            LaneSize::B8 => 8,
            LaneSize::B16 => 4,
            LaneSize::B32 => 2,
            LaneSize::B64 => 1,
        }
    }

    /// Half the size: what a narrowing writes. Nothing is narrower than a byte.
    const fn narrower(self) -> Option<LaneSize> {
        match self {
            LaneSize::B8 => None,
            LaneSize::B16 => Some(LaneSize::B8),
            LaneSize::B32 => Some(LaneSize::B16),
            LaneSize::B64 => Some(LaneSize::B32),
        }
    }

    /// Twice the size, as the record's two bits keep it: a widening of 64-bit lanes is written as
    /// 8-bit ones, the reference's `(size + 1) & 3`. Only `vaddw` asks it of every size.
    const fn wider(self) -> LaneSize {
        match self {
            LaneSize::B8 => LaneSize::B16,
            LaneSize::B16 => LaneSize::B32,
            LaneSize::B32 => LaneSize::B64,
            LaneSize::B64 => LaneSize::B8,
        }
    }
}

/// What a lane holds, as a record's two bits keep it: `ios32::IrNeonKind`.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    /// Signedness does not matter to the operation: `.i16`, `.32`.
    Int,
    Signed,
    Unsigned,
    Float,
}

impl Kind {
    /// Whether the datatype says which way the lane is read: what a saturation, a shift right or a
    /// widening needs to know.
    const fn has_sign(self) -> bool {
        matches!(self, Kind::Signed | Kind::Unsigned)
    }
}

/// Lanes of one size and kind: what a datatype names, and what a record's `extra` says of them.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Lanes {
    size: LaneSize,
    kind: Kind,
}

impl Lanes {
    const fn new(size: LaneSize, kind: Kind) -> Lanes {
        Lanes { size, kind }
    }

    /// The lanes a datatype names: none for `f64`, `f16`, `p8` and the rest.
    fn of(datatype: Option<Datatype>) -> Option<Lanes> {
        use {Kind::*, LaneSize::*};
        let (size, kind) = match datatype? {
            Datatype::I8 | Datatype::Bits8 => (B8, Int),
            Datatype::I16 | Datatype::Bits16 => (B16, Int),
            Datatype::I32 | Datatype::Bits32 => (B32, Int),
            Datatype::I64 | Datatype::Bits64 => (B64, Int),
            Datatype::S8 => (B8, Signed),
            Datatype::S16 => (B16, Signed),
            Datatype::S32 => (B32, Signed),
            Datatype::S64 => (B64, Signed),
            Datatype::U8 => (B8, Unsigned),
            Datatype::U16 => (B16, Unsigned),
            Datatype::U32 => (B32, Unsigned),
            Datatype::U64 => (B64, Unsigned),
            Datatype::F32 => (B32, Float),
            Datatype::F16 | Datatype::F64 | Datatype::Other => return None,
        };
        Some(Lanes { size, kind })
    }

    /// `neonExtra`: the width in bit 0, the size in bits 1 and 2, the kind in 3 and 4.
    const fn extra(self, quad: bool) -> u8 {
        (if quad { QUAD } else { 0 }) | ((self.size as u8) << 1) | ((self.kind as u8) << 3)
    }
}

/// A register as NEON names it: a double, or a quad, which is the two doubles from twice its
/// number.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct VecReg {
    /// The first double it covers: what a record's field holds.
    first: u8,
    quad: bool,
}

impl VecReg {
    /// The register an operand is, if it is a double or a quad.
    fn of(op: &Operand) -> Option<VecReg> {
        match class(op) {
            RegClass::Double(d) => Some(VecReg { first: d, quad: false }),
            RegClass::Quad(q) => Some(VecReg { first: q.wrapping_mul(2), quad: true }),
            RegClass::Core(_) | RegClass::Single(_) | RegClass::Other => None,
        }
    }
}

impl Field for VecReg {
    fn field(self) -> u8 {
        self.first
    }
}

/// Whether registers are all the one width.
fn alike(regs: &[VecReg]) -> bool {
    regs.windows(2).all(|pair| matches!(pair, [a, b] if a.quad == b.quad))
}

/// A comparison's predicate, as `extra` keeps it above the lanes.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Predicate {
    Eq,
    Ge,
    Gt,
    Le,
    Lt,
    /// `vacge`: |a| >= |b|.
    AbsoluteGe,
    /// `vacgt`: |a| > |b|.
    AbsoluteGt,
}

/// A way NEON's operands are read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Form {
    /// Three registers lane by lane. `bitwise` for the four that carry no datatype; `by_scalar`
    /// for the three whose last operand may be one lane of a double.
    Elementwise {
        op: Op,
        bitwise: bool,
        by_scalar: bool,
    },
    /// `vorr.i32 q9, #0x3f000000` and `vbic` likewise: a lane's constant, repeated.
    BitwiseImmediate(Op),
    /// `vqadd`, `vqsub`: clamped where the plain forms wrap.
    Saturating(Op),
    /// `vtst`: a lane with any bit in common comes back all ones.
    TestBits,
    /// `vmull`, `vmlal`, `vmlsl`: narrow sources into a wide destination.
    MultiplyLong(Op),
    /// `vneg`, `vabs`, `vclz` and the like, of one register.
    Unary(Op),
    /// `vpadd`, which adds neighbours.
    PairwiseAdd,
    Compare(Predicate),
    /// `vbsl`: the destination holds the mask and leaves with the result.
    Select,
    /// `vrecpe` and `vrsqrte`, and their steps `vrecps` and `vrsqrts`, which take two sources.
    Estimate {
        op: Op,
        two_sources: bool,
    },
    /// `vext`: a window across two registers end to end.
    Extract,
    /// `vrev16`, `vrev32`, `vrev64`: lanes reversed within each container of this size.
    Reverse(LaneSize),
    /// `vmovn`.
    Narrow,
    /// `vmvn`, of a register or of a constant.
    Not,
    /// `vmov.s16 r0, d0[1]`: one lane out to a core register.
    LaneToCore,
    /// `vmov.32 d0[1], r4`: a core register into one lane.
    CoreToLane,
    /// `vmov` of a register or a constant.
    Move,
    /// `vqrshrn`, `vqrshrun`, `vqshrn`, `vqshrun`.
    SaturatingShiftRightNarrow {
        rounding: bool,
        unsigned_out: bool,
    },
    /// `vshr`.
    ShiftRight,
    /// `vrshr`, and `vrshrn` which narrows.
    RoundingShiftRight {
        narrow: bool,
    },
    /// `vswp`.
    Swap,
    /// `vuzp`, `vzip`, `vtrn`: both registers read and both written.
    Permute(Op),
    /// `vaddw`.
    AddWide,
    /// `vqmovn`, `vqmovun`.
    SaturatingNarrow {
        unsigned_out: bool,
    },
    /// `vdup` of a core register or of a lane.
    Duplicate,
    /// `vcvt` between floats and words, lane by lane.
    Convert,
    /// `vshl` by a constant.
    ShiftLeft,
    /// `vshl`, `vrshl`, `vqshl` by the lanes of a register.
    ShiftByRegister(Op),
    /// `vqshl` by a constant, and `vqshlu`.
    SaturatingShiftLeft {
        unsigned_out: bool,
    },
    /// `vsra`, `vrsra`.
    ShiftRightAccumulate(Op),
    /// `vshrn`.
    ShiftRightNarrow,
    /// `vshll`.
    ShiftLeftLong,
    /// `vmovl`.
    MoveLong,
    /// `vsubl`, and `vsubw` whose first source is already wide.
    SubtractLong {
        wide: bool,
    },
    /// `vaddhn`, `vsubhn`, `vraddhn`, `vrsubhn`: the high half of each wide result.
    HighHalf {
        subtract: bool,
        round: bool,
    },
    /// `vcvt` between halves and singles, four lanes at a time.
    ConvertHalf,
    /// `vpaddl`, `vpadal`.
    PairwiseAddLong(Op),
    /// `vpmax`, `vpmin`.
    PairwiseMinMax(Op),
    /// `vabd`.
    AbsoluteDifference,
    /// `vqdmulh`, `vqrdmulh`.
    DoublingMultiplyHigh(Op),
    /// `vqdmull`, `vqdmlal`, `vqdmlsl`.
    DoublingMultiplyLong(Op),
    /// `vabdl`, `vabal`.
    AbsoluteDifferenceLong(Op),
    /// `vaba`.
    AbsoluteDifferenceAccumulate,
    /// `vhadd`, `vhsub`.
    Halving(Op),
    /// `vorn`.
    OrNot,
    /// `vbit`, `vbif`: `vbsl` with the mask moved out of the destination.
    Insert(Op),
    /// `vsli`, `vsri`: the vacated bits keep what the destination held.
    ShiftInsert {
        op: Op,
        left: bool,
    },
    /// `vtbl`, `vtbx`: a table of one to four consecutive doubles.
    Table(Op),
    /// `vcvt` to and from fixed point, lane by lane.
    ConvertFixed,
    /// `vld1` to `vld4` and `vst1` to `vst4`: structures of one to four members.
    Structure {
        access: Access,
        members: u8,
    },
}

impl Form {
    /// The forms a stem names, in the order they are tried. None for a stem that is the scalar
    /// floating point's alone, or no stem.
    pub fn named(stem: &[u8]) -> &'static [Form] {
        use Access::{Load, Store};
        use Form::*;
        match stem {
            b"vadd" => &[Elementwise { op: Op::VnAdd, bitwise: false, by_scalar: false }],
            b"vsub" => &[Elementwise { op: Op::VnSub, bitwise: false, by_scalar: false }],
            b"vmul" => &[Elementwise { op: Op::VnMul, bitwise: false, by_scalar: true }],
            b"vmla" => &[Elementwise { op: Op::VnMla, bitwise: false, by_scalar: true }],
            b"vmls" => &[Elementwise { op: Op::VnMls, bitwise: false, by_scalar: true }],
            b"vand" => &[Elementwise { op: Op::VnAnd, bitwise: true, by_scalar: false }],
            b"vorr" => {
                &[Elementwise { op: Op::VnOrr, bitwise: true, by_scalar: false }, BitwiseImmediate(Op::VnOrrImm)]
            }
            b"veor" => &[Elementwise { op: Op::VnEor, bitwise: true, by_scalar: false }],
            b"vbic" => {
                &[Elementwise { op: Op::VnBic, bitwise: true, by_scalar: false }, BitwiseImmediate(Op::VnBicImm)]
            }
            b"vmin" => &[Elementwise { op: Op::VnMin, bitwise: false, by_scalar: false }],
            b"vmax" => &[Elementwise { op: Op::VnMax, bitwise: false, by_scalar: false }],
            b"vrhadd" => &[Elementwise { op: Op::VnRhadd, bitwise: false, by_scalar: false }],
            b"vaddl" => &[Elementwise { op: Op::VnAddl, bitwise: false, by_scalar: false }],
            // VFPv4's fused pair: the scalar forms take theirs first.
            b"vfma" => &[Elementwise { op: Op::VnFma, bitwise: false, by_scalar: false }],
            b"vfms" => &[Elementwise { op: Op::VnFms, bitwise: false, by_scalar: false }],
            b"vqadd" => &[Saturating(Op::VnQadd)],
            b"vqsub" => &[Saturating(Op::VnQsub)],
            b"vtst" => &[TestBits],
            b"vmull" => &[MultiplyLong(Op::VnMull)],
            b"vmlal" => &[MultiplyLong(Op::VnMlal)],
            b"vmlsl" => &[MultiplyLong(Op::VnMlsl)],
            b"vneg" => &[Unary(Op::VnNeg)],
            b"vabs" => &[Unary(Op::VnAbs)],
            b"vclz" => &[Unary(Op::VnClz)],
            b"vcls" => &[Unary(Op::VnCls)],
            b"vcnt" => &[Unary(Op::VnCnt)],
            b"vqabs" => &[Unary(Op::VnQabs)],
            b"vqneg" => &[Unary(Op::VnQneg)],
            b"vpadd" => &[PairwiseAdd],
            b"vceq" => &[Compare(Predicate::Eq)],
            b"vcge" => &[Compare(Predicate::Ge)],
            b"vcgt" => &[Compare(Predicate::Gt)],
            b"vcle" => &[Compare(Predicate::Le)],
            b"vclt" => &[Compare(Predicate::Lt)],
            b"vacge" => &[Compare(Predicate::AbsoluteGe)],
            b"vacgt" => &[Compare(Predicate::AbsoluteGt)],
            b"vbsl" => &[Select],
            b"vrecpe" => &[Estimate { op: Op::VnRecpe, two_sources: false }],
            b"vrsqrte" => &[Estimate { op: Op::VnRsqrte, two_sources: false }],
            b"vrecps" => &[Estimate { op: Op::VnRecps, two_sources: true }],
            b"vrsqrts" => &[Estimate { op: Op::VnRsqrts, two_sources: true }],
            b"vext" => &[Extract],
            b"vrev16" => &[Reverse(LaneSize::B16)],
            b"vrev32" => &[Reverse(LaneSize::B32)],
            b"vrev64" => &[Reverse(LaneSize::B64)],
            b"vmovn" => &[Narrow],
            b"vmvn" => &[Not],
            b"vmov" => &[LaneToCore, CoreToLane, Move],
            b"vqrshrn" => &[SaturatingShiftRightNarrow { rounding: true, unsigned_out: false }],
            b"vqrshrun" => &[SaturatingShiftRightNarrow { rounding: true, unsigned_out: true }],
            b"vqshrn" => &[SaturatingShiftRightNarrow { rounding: false, unsigned_out: false }],
            b"vqshrun" => &[SaturatingShiftRightNarrow { rounding: false, unsigned_out: true }],
            b"vshr" => &[ShiftRight],
            b"vrshr" => &[RoundingShiftRight { narrow: false }],
            b"vrshrn" => &[RoundingShiftRight { narrow: true }],
            b"vswp" => &[Swap],
            b"vuzp" => &[Permute(Op::VnUzp)],
            b"vzip" => &[Permute(Op::VnZip)],
            b"vtrn" => &[Permute(Op::VnTrn)],
            b"vaddw" => &[AddWide],
            b"vqmovn" => &[SaturatingNarrow { unsigned_out: false }],
            b"vqmovun" => &[SaturatingNarrow { unsigned_out: true }],
            b"vdup" => &[Duplicate],
            b"vcvt" => &[Convert, ConvertHalf, ConvertFixed],
            b"vshl" => &[ShiftLeft, ShiftByRegister(Op::VnShlReg)],
            b"vrshl" => &[ShiftByRegister(Op::VnRshlReg)],
            b"vqshl" => &[ShiftByRegister(Op::VnQshlReg), SaturatingShiftLeft { unsigned_out: false }],
            b"vqrshl" => &[ShiftByRegister(Op::VnQrshlReg)],
            b"vqshlu" => &[SaturatingShiftLeft { unsigned_out: true }],
            b"vsra" => &[ShiftRightAccumulate(Op::VnSra)],
            b"vrsra" => &[ShiftRightAccumulate(Op::VnRsra)],
            b"vshrn" => &[ShiftRightNarrow],
            b"vshll" => &[ShiftLeftLong],
            b"vmovl" => &[MoveLong],
            b"vsubl" => &[SubtractLong { wide: false }],
            b"vsubw" => &[SubtractLong { wide: true }],
            b"vaddhn" => &[HighHalf { subtract: false, round: false }],
            b"vsubhn" => &[HighHalf { subtract: true, round: false }],
            b"vraddhn" => &[HighHalf { subtract: false, round: true }],
            b"vrsubhn" => &[HighHalf { subtract: true, round: true }],
            b"vpaddl" => &[PairwiseAddLong(Op::VnPaddl)],
            b"vpadal" => &[PairwiseAddLong(Op::VnPadal)],
            b"vpmax" => &[PairwiseMinMax(Op::VnPmax)],
            b"vpmin" => &[PairwiseMinMax(Op::VnPmin)],
            b"vabd" => &[AbsoluteDifference],
            b"vqdmulh" => &[DoublingMultiplyHigh(Op::VnQdmulh)],
            b"vqrdmulh" => &[DoublingMultiplyHigh(Op::VnQrdmulh)],
            b"vqdmull" => &[DoublingMultiplyLong(Op::VnQdmull)],
            b"vqdmlal" => &[DoublingMultiplyLong(Op::VnQdmlal)],
            b"vqdmlsl" => &[DoublingMultiplyLong(Op::VnQdmlsl)],
            b"vabdl" => &[AbsoluteDifferenceLong(Op::VnAbdl)],
            b"vabal" => &[AbsoluteDifferenceLong(Op::VnAbal)],
            b"vaba" => &[AbsoluteDifferenceAccumulate],
            b"vhadd" => &[Halving(Op::VnHadd)],
            b"vhsub" => &[Halving(Op::VnHsub)],
            b"vorn" => &[OrNot],
            b"vbit" => &[Insert(Op::VnBit)],
            b"vbif" => &[Insert(Op::VnBif)],
            b"vsli" => &[ShiftInsert { op: Op::VnSli, left: true }],
            b"vsri" => &[ShiftInsert { op: Op::VnSri, left: false }],
            b"vtbl" => &[Table(Op::VnTbl)],
            b"vtbx" => &[Table(Op::VnTbx)],
            b"vld1" => &[Structure { access: Load, members: 1 }],
            b"vld2" => &[Structure { access: Load, members: 2 }],
            b"vld3" => &[Structure { access: Load, members: 3 }],
            b"vld4" => &[Structure { access: Load, members: 4 }],
            b"vst1" => &[Structure { access: Store, members: 1 }],
            b"vst2" => &[Structure { access: Store, members: 2 }],
            b"vst3" => &[Structure { access: Store, members: 3 }],
            b"vst4" => &[Structure { access: Store, members: 4 }],
            _ => &[],
        }
    }

    /// Whether the form is the one tried for these operands. A form that admits them decides: if
    /// it refuses, no later form is asked.
    fn admits(self, v: &Decoded<'_>) -> bool {
        let n = v.count();
        let kind = |at: usize| v.operand(at).map(|op| op.kind);
        let imm = |at: usize| matches!(kind(at), Some(OperandKind::Imm(_)));
        let reg = |at: usize| matches!(kind(at), Some(OperandKind::Reg(_)));
        let core = |at: usize| v.operand(at).is_some_and(|op| matches!(class(&op), RegClass::Core(_)));
        let datatype = |at: usize| v.datatype(at);
        let two_kinds = v.datatypes.count() == 2;
        match self {
            Form::Elementwise { .. }
            | Form::Saturating(_)
            | Form::TestBits
            | Form::MultiplyLong(_)
            | Form::PairwiseAdd
            | Form::Compare(_)
            | Form::Select
            | Form::AddWide
            | Form::SubtractLong { .. }
            | Form::HighHalf { .. }
            | Form::PairwiseMinMax(_)
            | Form::AbsoluteDifference
            | Form::DoublingMultiplyHigh(_)
            | Form::DoublingMultiplyLong(_)
            | Form::AbsoluteDifferenceLong(_)
            | Form::AbsoluteDifferenceAccumulate
            | Form::Halving(_)
            | Form::OrNot
            | Form::Insert(_) => n == 3,
            Form::Unary(_)
            | Form::Reverse(_)
            | Form::Narrow
            | Form::Not
            | Form::Move
            | Form::Swap
            | Form::Permute(_)
            | Form::SaturatingNarrow { .. }
            | Form::Duplicate
            | Form::MoveLong
            | Form::PairwiseAddLong(_) => n == 2,
            Form::BitwiseImmediate(_) => n == 2 && imm(1),
            Form::LaneToCore => n == 2 && core(0),
            Form::CoreToLane => n == 2 && core(1),
            // The two estimates have a form of unsigned words too.
            Form::Estimate { two_sources, .. } => {
                datatype(0) == Some(Datatype::F32) || (!two_sources && datatype(0) == Some(Datatype::U32))
            }
            Form::Extract => n == 4 && imm(3),
            Form::SaturatingShiftRightNarrow { .. }
            | Form::ShiftRight
            | Form::RoundingShiftRight { .. }
            | Form::ShiftLeft
            | Form::SaturatingShiftLeft { .. }
            | Form::ShiftRightAccumulate(_)
            | Form::ShiftRightNarrow
            | Form::ShiftLeftLong
            | Form::ShiftInsert { .. } => n == 3 && imm(2),
            Form::ShiftByRegister(_) => n == 3 && reg(2),
            Form::Convert => {
                two_kinds && n == 2 && datatype(0) != Some(Datatype::F16) && datatype(1) != Some(Datatype::F16)
            }
            Form::ConvertHalf => {
                two_kinds
                    && n == 2
                    && matches!(
                        (datatype(0), datatype(1)),
                        (Some(Datatype::F32), Some(Datatype::F16)) | (Some(Datatype::F16), Some(Datatype::F32))
                    )
            }
            Form::ConvertFixed => two_kinds && n == 3 && imm(2),
            Form::Table(_) => n >= 3 && datatype(0) == Some(Datatype::Bits8),
            Form::Structure { .. } => true,
        }
    }

    fn lower(self, v: &Decoded<'_>) -> Tried {
        let plain = |made: Option<FormRecord>| made.ok_or(Left::NOTHING);
        match self {
            Form::Elementwise { op, bitwise, by_scalar } => elementwise(op, bitwise, by_scalar, v),
            Form::BitwiseImmediate(op) => plain(bitwise_immediate(op, v)),
            Form::Saturating(op) => plain(saturating(op, v)),
            Form::TestBits => plain(test_bits(v)),
            Form::MultiplyLong(op) => multiply_long(op, v),
            Form::Unary(op) => plain(unary(op, v)),
            Form::PairwiseAdd => plain(pairwise_add(v)),
            Form::Compare(predicate) => plain(compare(predicate, v)),
            Form::Select => plain(select(v)),
            Form::Estimate { op, two_sources } => plain(estimate(op, two_sources, v)),
            Form::Extract => plain(extract(v)),
            Form::Reverse(container) => plain(reverse(container, v)),
            Form::Narrow => plain(narrow(v)),
            Form::Not => plain(not(v)),
            Form::LaneToCore => plain(lane_to_core(v)),
            Form::CoreToLane => plain(core_to_lane(v)),
            Form::Move => plain(move_(v)),
            Form::SaturatingShiftRightNarrow { rounding, unsigned_out } => {
                plain(saturating_shift_right_narrow(rounding, unsigned_out, v))
            }
            Form::ShiftRight => plain(shift_right(v)),
            Form::RoundingShiftRight { narrow } => plain(rounding_shift_right(narrow, v)),
            Form::Swap => plain(swap(v)),
            Form::Permute(op) => plain(permute(op, v)),
            Form::AddWide => plain(add_wide(v)),
            Form::SaturatingNarrow { unsigned_out } => plain(saturating_narrow(unsigned_out, v)),
            Form::Duplicate => plain(duplicate(v)),
            Form::Convert => plain(convert(v)),
            Form::ShiftLeft => plain(shift_left(v)),
            Form::ShiftByRegister(op) => plain(shift_by_register(op, v)),
            Form::SaturatingShiftLeft { unsigned_out } => plain(saturating_shift_left(unsigned_out, v)),
            Form::ShiftRightAccumulate(op) => plain(shift_right_accumulate(op, v)),
            Form::ShiftRightNarrow => plain(shift_right_narrow(v)),
            Form::ShiftLeftLong => plain(shift_left_long(v)),
            Form::MoveLong => plain(move_long(v)),
            Form::SubtractLong { wide } => plain(subtract_long(wide, v)),
            Form::HighHalf { subtract, round } => plain(high_half(subtract, round, v)),
            Form::ConvertHalf => plain(convert_half(v)),
            Form::PairwiseAddLong(op) => plain(pairwise_add_long(op, v)),
            Form::PairwiseMinMax(op) => plain(pairwise_min_max(op, v)),
            Form::AbsoluteDifference => plain(absolute_difference(v)),
            Form::DoublingMultiplyHigh(op) => plain(doubling_multiply_high(op, v)),
            Form::DoublingMultiplyLong(op) => doubling_multiply_long(op, v),
            Form::AbsoluteDifferenceLong(op) => plain(absolute_difference_long(op, v)),
            Form::AbsoluteDifferenceAccumulate => plain(accumulating(Op::VnAba, v)),
            Form::Halving(op) => plain(accumulating(op, v)),
            Form::OrNot => plain(bits_of_three(Op::VnOrn, LaneSize::B32, v)),
            Form::Insert(op) => plain(bits_of_three(op, LaneSize::B64, v)),
            Form::ShiftInsert { op, left } => plain(shift_insert(op, left, v)),
            Form::Table(op) => plain(table(op, v)),
            Form::ConvertFixed => plain(convert_fixed(v)),
            Form::Structure { access, members } => structure(access, members, v),
        }
    }
}

/// NEON's forms of a stem, tried in order: the first that admits the operands decides.
pub fn lower(forms: &[Form], v: &Decoded<'_>) -> Tried {
    forms.iter().find(|form| form.admits(v)).map_or(Err(Left::NOTHING), |form| form.lower(v))
}

// ---------------------------------------------------------------- reading operands

/// The register operand `at` is, if a double or a quad.
fn vec(v: &Decoded<'_>, at: usize) -> Option<VecReg> {
    VecReg::of(&v.operand(at)?)
}

/// Three registers, the operands there are.
fn three(v: &Decoded<'_>) -> Option<[VecReg; 3]> {
    let [rd, rn, rm] = v.exactly::<3>()?;
    Some([VecReg::of(&rd)?, VecReg::of(&rn)?, VecReg::of(&rm)?])
}

/// The first two operands, as registers: a destination and a source.
fn two(v: &Decoded<'_>) -> Option<[VecReg; 2]> {
    Some([vec(v, 0)?, vec(v, 1)?])
}

/// The lanes the first datatype names.
fn lanes(v: &Decoded<'_>) -> Option<Lanes> {
    Lanes::of(v.datatype(0))
}

/// The immediate operand `at`, as a number.
fn immediate(v: &Decoded<'_>, at: usize) -> Option<i32> {
    v.operand(at)?.as_imm()
}

/// The immediate operand `at` if it lies in `range`, as a record's `imm` holds it.
fn amount(v: &Decoded<'_>, at: usize, range: impl core::ops::RangeBounds<i32>) -> Option<u32> {
    immediate(v, at).filter(|n| range.contains(n)).map(i32::cast_unsigned)
}

/// A saturation's direction as `shift_amt` or `imm` says it: signed to signed, unsigned to
/// unsigned, or signed to unsigned.
fn direction(unsigned_out: bool, kind: Kind) -> u8 {
    match (unsigned_out, kind) {
        (true, Kind::Int | Kind::Signed | Kind::Unsigned | Kind::Float) => 2,
        (false, Kind::Unsigned) => 1,
        (false, Kind::Int | Kind::Signed | Kind::Float) => 0,
    }
}

// ---------------------------------------------------------------- lane by lane

/// `vadd.i32 q8, q9, q10`, and with `by_scalar` `vmul.f32 q8, q9, d0[1]`.
fn elementwise(op: Op, bitwise: bool, by_scalar: bool, v: &Decoded<'_>) -> Tried {
    let [rd, rn, rm] = three(v).ok_or(Left::NOTHING)?;
    // The logical ones are bits and carry no datatype.
    let lanes = if bitwise { Lanes::new(LaneSize::B32, Kind::Int) } else { lanes(v).ok_or(Left::NOTHING)? };
    let extra = lanes.extra(rd.quad);
    let record = FormRecord::new(op).rd(rd).rn(rn).rm(rm);
    match v.last_lane() {
        None => Ok(record.extra(extra)),
        // A lane on any of the others is a decode of something else. The reference has written the
        // opcode and the lanes before it looks, and leaves them.
        Some(_) if !by_scalar => Err(Left::extra(extra)),
        Some(lane) => Ok(record.extra(extra | BY_LANE).imm(lane)),
    }
}

fn bitwise_immediate(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let rd = vec(v, 0)?;
    let lanes = lanes(v)?;
    // Only the 16- and 32-bit lanes have an immediate encoding.
    if !matches!(lanes.size, LaneSize::B16 | LaneSize::B32) {
        return None;
    }
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).imm(immediate(v, 1)?.cast_unsigned()))
}

fn saturating(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.kind.has_sign())?;
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rn(rn).rm(rm))
}

fn test_bits(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.size != LaneSize::B64)?;
    Some(FormRecord::new(Op::VnTst).extra(lanes.extra(rd.quad)).rd(rd).rn(rn).rm(rm))
}

/// `vmull.s16 q0, d1, d2`, and by a lane `vmlal.s16 q0, d1, d2[3]`: narrow sources, a wide
/// destination, and `extra` the narrow size.
fn multiply_long(op: Op, v: &Decoded<'_>) -> Tried {
    let [rd, rn, rm] = three(v).ok_or(Left::NOTHING)?;
    let lanes = lanes(v)
        .filter(|l| rd.quad && !rn.quad && !rm.quad && l.size != LaneSize::B64 && l.kind.has_sign())
        .ok_or(Left::NOTHING)?;
    by_lane(FormRecord::new(op).rd(rd).rn(rn).rm(rm), lanes.extra(true), lanes.size, v)
}

/// A lane named last, or none: the by-scalar form of a widening multiply. A lane past the end of
/// the double would read the neighbouring register, and the reference has written the opcode and
/// the lanes before it looks, and leaves them.
fn by_lane(record: FormRecord, extra: u8, size: LaneSize, v: &Decoded<'_>) -> Tried {
    match v.last_lane() {
        None => Ok(record.extra(extra)),
        Some(lane) if lane >= size.in_double() => Err(Left::extra(extra)),
        Some(lane) => Ok(record.extra(extra | BY_LANE).imm(lane)),
    }
}

fn unary(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    Some(FormRecord::new(op).extra(lanes(v)?.extra(rd.quad)).rd(rd).rm(rm))
}

/// `vpadd`: doubles only, and lanes narrower than the register.
fn pairwise_add(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| !rd.quad && !rn.quad && !rm.quad && l.size != LaneSize::B64)?;
    Some(FormRecord::new(Op::VnPadd).extra(lanes.extra(false)).rd(rd).rn(rn).rm(rm))
}

/// `vcgt.s32 q0, q1, q2`, `vceq.i8 d0, d1, #0`, and `vacge.f32 q0, q1, q2` -- the absolute two
/// of singles and of two registers alone, taken where the answers are the iPhone's
/// (`ios32_ir::answers`): execute()'s lowering had no form for them.
fn compare(predicate: Predicate, v: &Decoded<'_>) -> Option<FormRecord> {
    let absolute = matches!(predicate, Predicate::AbsoluteGe | Predicate::AbsoluteGt);
    if absolute && !answers::iphone() {
        return None;
    }
    let [rd, rn] = two(v)?;
    let lanes = lanes(v).filter(|_| rd.quad == rn.quad)?;
    if absolute && (lanes.kind != Kind::Float || immediate(v, 2).is_some()) {
        return None;
    }
    // An ordering has to know how to read its operands, and `.i32` does not say.
    if predicate != Predicate::Eq && lanes.kind == Kind::Int {
        return None;
    }
    let extra = lanes.extra(rd.quad) | own(predicate as u8);
    let record = FormRecord::new(Op::VnCmp).extra(extra).rd(rd).rn(rn);
    if let Some(constant) = immediate(v, 2) {
        // Only nought is encodable, and nothing unsigned is ordered against it.
        return (constant == 0 && (predicate == Predicate::Eq || lanes.kind != Kind::Unsigned)).then_some(record);
    }
    let rm = vec(v, 2).filter(|rm| rm.quad == rd.quad)?;
    // `vcle` and `vclt` of two registers are the assembler's swap into `vcge` and `vcgt`: there is
    // no encoding of them. Nor of `vacle` and `vaclt`, which are `vacge` and `vacgt` swapped.
    matches!(predicate, Predicate::Eq | Predicate::Ge | Predicate::Gt | Predicate::AbsoluteGe | Predicate::AbsoluteGt)
        .then_some(record.rm(rm))
}

fn select(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = three(v)?;
    alike(&regs).then(|| {
        FormRecord::new(Op::VnBsl).extra(Lanes::new(LaneSize::B64, Kind::Int).extra(rd.quad)).rd(rd).rn(rn).rm(rm)
    })
}

/// `vrecpe.f32 q0, q1`, and the step `vrecps.f32 q0, q1, q2`; and `vrecpe.u32 q0, q1` of words,
/// fixed point with the point above the top bit, where the answers are the iPhone's
/// (`ios32_ir::answers`): execute()'s lowering had no form for those.
fn estimate(op: Op, two_sources: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let kind = if v.datatype(0) == Some(Datatype::U32) { Kind::Unsigned } else { Kind::Float };
    if kind == Kind::Unsigned && !answers::iphone() {
        return None;
    }
    let record = |rd: VecReg| FormRecord::new(op).extra(Lanes::new(LaneSize::B32, kind).extra(rd.quad)).rd(rd);
    if two_sources {
        let regs @ [rd, rn, rm] = three(v)?;
        alike(&regs).then(|| record(rd).rn(rn).rm(rm))
    } else {
        let [rd, rm] = v.exactly::<2>()?;
        let regs @ [rd, rm] = [VecReg::of(&rd)?, VecReg::of(&rm)?];
        alike(&regs).then(|| record(rd).rm(rm))
    }
}

/// `vext.32 q1, q11, q13, #1`. The immediate counts lanes of the datatype the assembler spelled,
/// and the record counts bytes.
fn extract(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = [vec(v, 0)?, vec(v, 1)?, vec(v, 2)?];
    let lanes = lanes(v).filter(|_| alike(&regs))?;
    let shift = if v.mutation == Mutation::VextBytes { 0 } else { u32::from(lanes.size as u8) };
    let offset = i64::from(immediate(v, 3)?).wrapping_shl(shift);
    let bytes = if rd.quad { 16 } else { 8 };
    let offset = u32::try_from(offset).ok().filter(|&o| o < bytes)?;
    // Byte granular, whatever it said.
    let extra = Lanes::new(LaneSize::B8, Kind::Int).extra(rd.quad);
    Some(FormRecord::new(Op::VnExt).extra(extra).rd(rd).rn(rn).rm(rm).imm(offset))
}

/// `vrev32.16 d0, d1`: the container is the mnemonic's, and it holds more than one lane.
fn reverse(container: LaneSize, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.size < container)?;
    let extra = lanes.extra(rd.quad) | own(container as u8);
    Some(FormRecord::new(Op::VnRev).extra(extra).rd(rd).rm(rm))
}

/// `vmovn.i32 d0, q1`: `extra` the destination's lanes.
fn narrow(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|_| !rd.quad && rm.quad)?;
    let extra = Lanes::new(lanes.size.narrower()?, Kind::Int).extra(false);
    Some(FormRecord::new(Op::VnMovn).extra(extra).rd(rd).rm(rm))
}

/// `vmvn`. Of a constant it is a move of the complement: capstone prints the constant before the
/// encoding inverts it.
fn not(v: &Decoded<'_>) -> Option<FormRecord> {
    let rd = vec(v, 0)?;
    if let Some(constant) = immediate(v, 1) {
        let constant = if v.mutation == Mutation::VmvnConstant { constant } else { !constant };
        return Some(FormRecord::new(Op::VnMovi).extra(lanes(v)?.extra(rd.quad)).rd(rd).imm(constant.cast_unsigned()));
    }
    let rm = vec(v, 1).filter(|rm| rm.quad == rd.quad)?;
    Some(FormRecord::new(Op::VnMvn).extra(Lanes::new(LaneSize::B64, Kind::Int).extra(rd.quad)).rd(rd).rm(rm))
}

// ---------------------------------------------------------------- moves

/// `vmov.s16 r0, d0[1]`: the 8- and 16-bit forms say in the datatype how the lane is extended.
fn lane_to_core(v: &Decoded<'_>) -> Option<FormRecord> {
    let [to, from] = v.exactly()?;
    let (RegClass::Core(core), RegClass::Double(double)) = (class(&to), class(&from)) else { return None };
    let lane = v.last_lane()?;
    let lanes = lanes(v).filter(|l| l.size != LaneSize::B64 && lane < l.size.in_double())?;
    Some(FormRecord::new(Op::VnToCore).extra(lanes.extra(false)).rd(core).rm(RegClass::Double(double)).imm(lane))
}

/// `vmov.32 d0[1], r4`: the lane subscript is on the first operand.
fn core_to_lane(v: &Decoded<'_>) -> Option<FormRecord> {
    let [to, from] = v.exactly()?;
    let (RegClass::Double(double), RegClass::Core(core)) = (class(&to), class(&from)) else { return None };
    let lane = v.first_double_lane()?;
    let lanes = lanes(v).filter(|l| l.size != LaneSize::B64 && lane < l.size.in_double())?;
    Some(FormRecord::new(Op::VnFromCore).extra(lanes.extra(false)).rd(RegClass::Double(double)).rm(core).imm(lane))
}

/// `vmov` of a register, a constant or a float constant into one.
fn move_(v: &Decoded<'_>) -> Option<FormRecord> {
    let rd = vec(v, 0)?;
    let constant = FormRecord::new(Op::VnMovi).rd(rd);
    let from = v.operand(1)?;
    if let OperandKind::Fp(value) = from.kind {
        let lanes = Lanes::new(LaneSize::B32, Kind::Float);
        return (v.datatype(0) == Some(Datatype::F32))
            .then(|| constant.extra(lanes.extra(rd.quad)).imm((value as f32).to_bits()));
    }
    if let Some(value) = from.as_imm() {
        return Some(constant.extra(lanes(v)?.extra(rd.quad)).imm(value.cast_unsigned()));
    }
    // Of either width: the record says the destination's.
    let rm = VecReg::of(&from)?;
    Some(FormRecord::new(Op::VnMov).extra(Lanes::new(LaneSize::B64, Kind::Int).extra(rd.quad)).rd(rd).rm(rm))
}

/// `vdup.32 q8, r0` and `vdup.32 q8, d2[0]`, whose lane capstone does not report.
fn duplicate(v: &Decoded<'_>) -> Option<FormRecord> {
    let rd = vec(v, 0)?;
    let lanes = lanes(v)?;
    let record = |op: Op| FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd);
    match class(&v.operand(1)?) {
        RegClass::Core(core) => Some(record(Op::VnDup).rm(core)),
        double @ RegClass::Double(_) => Some(record(Op::VnDupLane).rm(double).imm(v.last_lane()?)),
        RegClass::Single(_) | RegClass::Quad(_) | RegClass::Other => None,
    }
}

fn swap(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    // Only the width means anything: the lanes are along for the ride.
    alike(&regs)
        .then(|| FormRecord::new(Op::VnSwp).extra(Lanes::new(LaneSize::B64, Kind::Int).extra(rd.quad)).rd(rd).rm(rm))
}

/// `vuzp`, `vzip`, `vtrn`. Two 32-bit lanes of a double unzipped or zipped would be a transpose,
/// and ARM leaves those undefined rather than pick one.
fn permute(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.size != LaneSize::B64)?;
    if !rd.quad && lanes.size == LaneSize::B32 && op != Op::VnTrn {
        return None;
    }
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rm(rm))
}

// ---------------------------------------------------------------- widths change

/// `vaddw.s16 q0, q1, d2`: `extra` the wide size.
fn add_wide(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|_| rd.quad && rn.quad && !rm.quad)?;
    let extra = Lanes::new(lanes.size.wider(), lanes.kind).extra(true);
    Some(FormRecord::new(Op::VnAddw).extra(extra).rd(rd).rn(rn).rm(rm))
}

/// `vqmovun.s16 d16, q8`: `extra` the destination's lanes, and `imm` which way it clamps.
fn saturating_narrow(unsigned_out: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|_| !rd.quad && rm.quad)?;
    let extra = Lanes::new(lanes.size.narrower()?, Kind::Int).extra(false);
    let imm = u32::from(direction(unsigned_out, lanes.kind));
    Some(FormRecord::new(Op::VnQmovn).extra(extra).rd(rd).rm(rm).imm(imm))
}

/// `vmovl.u8 q0, d1`: `extra` the narrow size.
fn move_long(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| rd.quad && !rm.quad && l.size != LaneSize::B64 && l.kind.has_sign())?;
    Some(FormRecord::new(Op::VnMovl).extra(lanes.extra(true)).rd(rd).rm(rm))
}

/// `vsubl.s16 q0, d1, d2` with the narrow size in `extra`, and `vsubw.s16 q0, q1, d2` with the wide.
fn subtract_long(wide: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| l.size != LaneSize::B64 && l.kind.has_sign() && rd.quad && !rm.quad)?;
    if rn.quad != wide {
        return None;
    }
    let (op, size) = if wide { (Op::VnSubw, lanes.size.wider()) } else { (Op::VnSubl, lanes.size) };
    Some(FormRecord::new(op).extra(Lanes::new(size, lanes.kind).extra(true)).rd(rd).rn(rn).rm(rm))
}

/// `vaddhn.i32 d0, q1, q2`: bit 0 of `imm` subtracts and bit 1 rounds.
fn high_half(subtract: bool, round: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|_| !rd.quad && rn.quad && rm.quad)?;
    let extra = Lanes::new(lanes.size.narrower()?, Kind::Int).extra(false);
    let imm = u32::from(subtract) | (u32::from(round) << 1);
    Some(FormRecord::new(Op::VnAddhn).extra(extra).rd(rd).rn(rn).rm(rm).imm(imm))
}

/// `vpaddl.s16 q0, q1`, `vpadal`: `extra` the source's size.
fn pairwise_add_long(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.size != LaneSize::B64 && l.kind.has_sign())?;
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rm(rm))
}

// ---------------------------------------------------------------- shifts

/// `vqrshrn.s32 d0, q1, #8`: `extra` the destination's lanes, the shift at most its width, and
/// the clamp's direction in `shift_amt`.
fn saturating_shift_right_narrow(rounding: bool, unsigned_out: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| !rd.quad && rm.quad && l.kind.has_sign())?;
    let narrower = lanes.size.narrower()?;
    // The whole point of the `u` forms is a signed source.
    if unsigned_out && lanes.kind != Kind::Signed {
        return None;
    }
    let shift = amount(v, 2, 1..=lanes.size.half_bits())?;
    let op = if rounding { Op::VnQrshrn } else { Op::VnQshrn };
    let extra = Lanes::new(narrower, Kind::Int).extra(false);
    Some(FormRecord::new(op).extra(extra).rd(rd).rm(rm).imm(shift).shift_amt(direction(unsigned_out, lanes.kind)))
}

/// `vshr.u32 q0, q1, #3`: which bits fill the top is the datatype's to say.
fn shift_right(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.kind.has_sign())?;
    let shift = amount(v, 2, 1..=lanes.size.bits())?;
    Some(FormRecord::new(Op::VnShr).extra(lanes.extra(rd.quad)).rd(rd).rm(rm).imm(shift))
}

/// `vrshr`, and `vrshrn`, whose `extra` is the destination's lanes and keeps the source's kind.
/// Neither has its amount checked.
fn rounding_shift_right(narrow: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v)?;
    let (op, extra) = if narrow {
        if rd.quad || !rm.quad {
            return None;
        }
        (Op::VnRshrn, Lanes::new(lanes.size.narrower()?, lanes.kind).extra(false))
    } else {
        if rd.quad != rm.quad {
            return None;
        }
        (Op::VnRshr, lanes.extra(rd.quad))
    };
    Some(FormRecord::new(op).extra(extra).rd(rd).rm(rm).imm(immediate(v, 2)?.cast_unsigned()))
}

/// `vshl.i32 q0, q1, #3`: a left shift discards the top bits whatever they meant.
fn shift_left(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|_| alike(&regs))?;
    let shift = amount(v, 2, 0..lanes.size.bits())?;
    Some(FormRecord::new(Op::VnShl).extra(lanes.extra(rd.quad)).rd(rd).rm(rm).imm(shift))
}

/// `vshl.s32 q0, q1, q2`: the value second and the per-lane amounts third, a negative one a shift
/// right. `vqrshl`'s is taken where the answers are the iPhone's (`ios32_ir::answers`): execute()'s
/// lowering had no form for it.
fn shift_by_register(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    if op == Op::VnQrshlReg && !answers::iphone() {
        return None;
    }
    let regs @ [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.kind.has_sign())?;
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rn(rn).rm(rm))
}

/// `vqshl.s32 q0, q1, #3`, and `vqshlu` from signed to unsigned, the direction in `shift_amt`.
fn saturating_shift_left(unsigned_out: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.kind.has_sign())?;
    if unsigned_out && lanes.kind != Kind::Signed {
        return None;
    }
    let shift = amount(v, 2, 0..lanes.size.bits())?;
    let direction = direction(unsigned_out, lanes.kind);
    Some(FormRecord::new(Op::VnQshl).extra(lanes.extra(rd.quad)).rd(rd).rm(rm).imm(shift).shift_amt(direction))
}

/// `vsra`, `vrsra`: the destination is a source.
fn shift_right_accumulate(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.kind.has_sign())?;
    let shift = amount(v, 2, 1..=lanes.size.bits())?;
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rm(rm).imm(shift))
}

/// `vshrn.i32 d0, q1, #8`: `extra` the destination's lanes.
fn shift_right_narrow(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|_| !rd.quad && rm.quad)?;
    let narrower = lanes.size.narrower()?;
    let shift = amount(v, 2, 1..=lanes.size.half_bits())?;
    Some(FormRecord::new(Op::VnShrn).extra(Lanes::new(narrower, Kind::Int).extra(false)).rd(rd).rm(rm).imm(shift))
}

/// `vshll.s16 q0, d1, #3`, and the `.i` spelling, which shifts by the whole width.
fn shift_left_long(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|l| rd.quad && !rm.quad && l.size != LaneSize::B64)?;
    let width = lanes.size.bits();
    let shift = match lanes.kind {
        Kind::Int => amount(v, 2, width..=width),
        Kind::Signed | Kind::Unsigned => amount(v, 2, 1..width),
        Kind::Float => None,
    }?;
    Some(FormRecord::new(Op::VnShll).extra(lanes.extra(true)).rd(rd).rm(rm).imm(shift))
}

/// `vsli`, `vsri`.
fn shift_insert(op: Op, left: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rm] = two(v)?;
    let lanes = lanes(v).filter(|_| alike(&regs))?;
    let width = lanes.size.bits();
    let shift = if left { amount(v, 2, 0..width) } else { amount(v, 2, 1..=width) }?;
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rm(rm).imm(shift))
}

// ---------------------------------------------------------------- the rest of three registers

fn pairwise_min_max(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    // An ordering has to read its operands; there is no quadword form.
    let lanes =
        lanes(v).filter(|l| !rd.quad && !rn.quad && !rm.quad && l.size != LaneSize::B64 && l.kind != Kind::Int)?;
    Some(FormRecord::new(op).extra(lanes.extra(false)).rd(rd).rn(rn).rm(rm))
}

/// `vabd`: a difference has a sign.
fn absolute_difference(v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.kind != Kind::Int)?;
    Some(FormRecord::new(Op::VnAbd).extra(lanes.extra(rd.quad)).rd(rd).rn(rn).rm(rm))
}

/// `vqdmulh.s16 q0, q1, q2` and by a lane `vqdmulh.s16 q0, q1, d2[1]`. Signed halves and words
/// only.
fn doubling_multiply_high(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    let lanes = lanes(v)
        .filter(|l| rd.quad == rn.quad && l.kind == Kind::Signed && matches!(l.size, LaneSize::B16 | LaneSize::B32))?;
    let record = FormRecord::new(op).rd(rd).rn(rn).rm(rm);
    match v.last_lane() {
        // The scalar is one lane of a double.
        Some(lane) => {
            (!rm.quad && lane < lanes.size.in_double()).then(|| record.extra(lanes.extra(rd.quad) | BY_LANE).imm(lane))
        }
        None => (rm.quad == rd.quad).then(|| record.extra(lanes.extra(rd.quad))),
    }
}

/// `vqdmull.s16 q0, d1, d2`, `vqdmlal`, `vqdmlsl`, and by a lane: `extra` the narrow size.
fn doubling_multiply_long(op: Op, v: &Decoded<'_>) -> Tried {
    let [rd, rn, rm] = three(v).ok_or(Left::NOTHING)?;
    let lanes = lanes(v)
        .filter(|l| {
            rd.quad && !rn.quad && !rm.quad && l.kind == Kind::Signed && matches!(l.size, LaneSize::B16 | LaneSize::B32)
        })
        .ok_or(Left::NOTHING)?;
    by_lane(FormRecord::new(op).rd(rd).rn(rn).rm(rm), lanes.extra(true), lanes.size, v)
}

/// `vabdl.u8 q0, d1, d2`, `vabal`: `extra` the narrow size.
fn absolute_difference_long(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| rd.quad && !rn.quad && !rm.quad && l.size <= LaneSize::B32 && l.kind.has_sign())?;
    Some(FormRecord::new(op).extra(lanes.extra(true)).rd(rd).rn(rn).rm(rm))
}

/// `vaba`, `vhadd`, `vhsub`: signed or unsigned, 8, 16 or 32 bits, of three registers of a width.
fn accumulating(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = three(v)?;
    let lanes = lanes(v).filter(|l| alike(&regs) && l.size <= LaneSize::B32 && l.kind.has_sign())?;
    Some(FormRecord::new(op).extra(lanes.extra(rd.quad)).rd(rd).rn(rn).rm(rm))
}

/// `vorn`, `vbit`, `vbif`: bits, with no datatype, and lanes of the size the reference gives each.
fn bits_of_three(op: Op, size: LaneSize, v: &Decoded<'_>) -> Option<FormRecord> {
    let regs @ [rd, rn, rm] = three(v)?;
    alike(&regs).then(|| FormRecord::new(op).extra(Lanes::new(size, Kind::Int).extra(rd.quad)).rd(rd).rn(rn).rm(rm))
}

/// `vtbl.8 d0, {d1, d2}, d3`: the table is the operands between the first and the last, one to
/// four consecutive doubles, the first in `imm` and the count in `shift_amt`.
fn table(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let n = v.count();
    let rd = vec(v, 0)?;
    let rm = vec(v, n.checked_sub(1)?)?;
    if rd.quad || rm.quad {
        return None;
    }
    let len = n.checked_sub(2).filter(|len| (1..=4).contains(len))?;
    let mut members = (1..=len).map(|at| vec(v, at).filter(|r| !r.quad));
    let first = members.next()??.first;
    for (step, member) in (1u8..).zip(members) {
        if member?.first != first.wrapping_add(step) {
            return None;
        }
    }
    let count = u8::try_from(len).ok()?;
    // Inside the file.
    if first.checked_add(count).is_none_or(|end| end > 32) {
        return None;
    }
    let extra = Lanes::new(LaneSize::B8, Kind::Int).extra(false);
    Some(FormRecord::new(op).extra(extra).rd(rd).rm(rm).imm(u32::from(first)).shift_amt(count))
}

// ---------------------------------------------------------------- conversions

/// The two kinds of a lane-by-lane conversion: floats of thirty-two bits and words.
fn single_kinds(v: &Decoded<'_>) -> Option<(FpKind, FpKind)> {
    let (to, from) = (FpKind::of(v.datatype(0))?, FpKind::of(v.datatype(1))?);
    (to != FpKind::F64 && from != FpKind::F64).then_some((to, from))
}

/// `vcvt.f32.s32 q0, q1`: the scalar conversion's packing, with the width beside it.
fn convert(v: &Decoded<'_>) -> Option<FormRecord> {
    let (to, from) = single_kinds(v)?;
    let [rd, rm] = two(v)?;
    let extra = (if rd.quad { QUAD } else { 0 }) | FpKind::conversion(to, from);
    Some(FormRecord::new(Op::VnCvt).extra(extra).rd(rd).rm(rm))
}

/// `vcvt.f32.f16 q0, d1` widens and `vcvt.f16.f32 d0, q1` narrows, four lanes at a time.
fn convert_half(v: &Decoded<'_>) -> Option<FormRecord> {
    let [rd, rm] = two(v)?;
    let widen = v.datatype(0) == Some(Datatype::F32);
    if (rd.quad, rm.quad) != (widen, !widen) {
        return None;
    }
    let extra = Lanes::new(LaneSize::B32, Kind::Float).extra(widen);
    Some(FormRecord::new(Op::VnCvtF16).extra(extra).rd(rd).rm(rm).imm(u32::from(!widen)))
}

/// `vcvt.s32.f32 q0, q1, #16`: exactly one side a float, and the fraction bits third.
fn convert_fixed(v: &Decoded<'_>) -> Option<FormRecord> {
    let (to, from) = single_kinds(v)?;
    if (to == FpKind::F32) == (from == FpKind::F32) {
        return None;
    }
    let regs @ [rd, rm] = two(v)?;
    if !alike(&regs) {
        return None;
    }
    let bits = amount(v, 2, 1..=32)?;
    let bits = if v.mutation == Mutation::VcvtFraction { 0 } else { bits };
    let extra = (if rd.quad { QUAD } else { 0 }) | FpKind::conversion(to, from);
    Some(FormRecord::new(Op::VnCvtFix).extra(extra).rd(rd).rm(rm).imm(bits))
}

// ---------------------------------------------------------------- structures

/// What a load or store of structures moves, once its list is read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Moved {
    /// One lane of a structure in each register, or one structure broadcast to every lane:
    /// `vld2.16 {d0[1], d1[1]}, [r0]`, `vld4.8 {d0[], d1[], d2[], d3[]}, [r0]`.
    LaneOfEach { op: Op, stride: u8, lane: u32 },
    /// One lane of one register: `vst1.32 {d9[1]}, [sp]` touches four bytes, not the register's
    /// eight.
    Lane { op: Op, lane: u32 },
    /// Whole registers, and with two members or more interleaved at a stride:
    /// `vld4.32 {d0, d2, d4, d6}, [r0]`.
    Registers { op: Op, stride: Option<u8> },
}

/// `vld1.32 {d0, d1}, [r0:0x40]!` and every other load or store of structures: the registers
/// listed, the memory operand after them, and a register after that for a post-index.
fn structure(access: Access, members: u8, v: &Decoded<'_>) -> Tried {
    let lanes = lanes(v).ok_or(Left::NOTHING)?;
    let at = v.operands.iter().position(|op| op.as_mem().is_some()).ok_or(Left::NOTHING)?;
    if !(1..=4).contains(&at) {
        return Err(Left::NOTHING);
    }
    // The doubles listed, of either width: a list of quads is read as their first doubles.
    let mut listed = [0u8; 4];
    for (slot, op) in listed.iter_mut().zip(v.operands.iter()).take(at) {
        *slot = VecReg::of(&op).ok_or(Left::NOTHING)?.first;
    }
    let regs = listed.get(..at).ok_or(Left::NOTHING)?;
    let mem = v.operand(at).and_then(|op| op.as_mem()).ok_or(Left::NOTHING)?;
    // `disp` is not an offset: capstone puts the alignment hint there, `[r2:0x20]` as 32.
    let base = mem.base.core().filter(|_| mem.index.is_none()).ok_or(Left::NOTHING)?;
    // `vld1.8 {d16}, [r9], r5` steps the base by a register, which capstone reports as an operand
    // after the address with `writeback` clear.
    let post = match v.operand(at.saturating_add(1)) {
        None => None,
        Some(op) => Some(op.as_reg().and_then(|r| r.core()).ok_or(Left::NOTHING)?),
    };
    let writeback = v.writeback || (post.is_some() && v.mutation != Mutation::PostIndex);
    let extra = lanes.extra(false);
    // By here the reference has written the lanes, the base, the post-index and the write-back, and
    // a list it then refuses leaves the lanes and the write-back behind.
    let left = Left { extra: Some(extra), shift_amt: None, writeback };
    let moved = moved(access, members, lanes, regs, v.list_subscripts(), v.mutation).ok_or(left)?;

    let record = |op: Op| {
        let record = FormRecord::new(op).extra(extra).rn(base);
        let record = post.map_or(record, |post| record.rm(post));
        if writeback { record.flag(Flags::WRITEBACK) } else { record }
    };
    let first = regs.first().copied().ok_or(left)?;
    Ok(match moved {
        Moved::LaneOfEach { op, stride, lane } => {
            record(op).rd(RegClass::Double(first)).imm(lane).members(members).stride(stride)
        }
        Moved::Lane { op, lane } => record(op).rd(RegClass::Double(first)).imm(lane),
        Moved::Registers { op, stride } => {
            let count = u8::try_from(regs.len()).map_err(|_| left)?;
            let record = record(op).imm(u32::from(first)).shift_amt(count);
            stride.map_or(record, |stride| record.members(members).stride(stride))
        }
    })
}

/// What a list of doubles, `regs`, with what its subscripts say, moves -- or nothing, for a list
/// no structure has.
fn moved(
    access: Access,
    members: u8,
    lanes: Lanes,
    regs: &[u8],
    subscripts: ListSubscripts,
    mutation: Mutation,
) -> Option<Moved> {
    let load = access == Access::Load;
    let (&first, n) = (regs.first()?, regs.len());
    let lane_fits = |lane: u32| lanes.size != LaneSize::B64 && lane < lanes.size.in_double();
    let ListSubscripts { every_lane, lane } = subscripts;
    if (every_lane || lane.is_some()) && members > 1 {
        // The registers listed are exactly the structure's, one apart or two.
        if n != usize::from(members) || (every_lane && !load) {
            return None;
        }
        let stride = stride(regs)?;
        if !strided(regs, stride) || lane.is_some_and(|lane| !lane_fits(lane)) {
            return None;
        }
        let op = match (every_lane, access) {
            (true, Access::Load | Access::Store) => Op::VnLdnDup,
            (false, Access::Load) => Op::VnLdnLane,
            (false, Access::Store) => Op::VnStnLane,
        };
        return Some(Moved::LaneOfEach { op, stride, lane: lane.unwrap_or(0) });
    }
    let consecutive = strided(regs, 1);
    if every_lane {
        // One element to every lane of every register listed -- and the record a load's whatever
        // the mnemonic, as the reference writes it.
        return (members == 1 && consecutive).then_some(Moved::Registers { op: Op::VnLd1Dup, stride: None });
    }
    if let Some(lane) = lane {
        let op = if load { Op::VnLd1Lane } else { Op::VnSt1Lane };
        return (members == 1 && n == 1 && lane_fits(lane)).then_some(Moved::Lane { op, lane });
    }
    if members == 1 {
        // VLD1 of several registers has no strided form.
        let op = if load { Op::VnLd1 } else { Op::VnSt1 };
        return consecutive.then_some(Moved::Registers { op, stride: None });
    }
    // De-interleaving: `passes` passes over the members, member k of pass r in double
    // first + k * stride + r. Only VLD2 has two passes, and there the list is consecutive and the
    // stride two -- so its pairs are the first and third and the second and fourth.
    let members = usize::from(members);
    let passes = n.checked_div(members).filter(|&p| p.checked_mul(members) == Some(n))?;
    if passes != 1 && (passes != 2 || members != 2) {
        return None;
    }
    let stride = if passes == 2 { 2 } else { stride(regs)? };
    let stride = if mutation == Mutation::Stride { 1 } else { stride };
    // Every register the walk touches is one the assembler listed, and inside the file.
    let named = regs.iter().fold(0u32, |bits, &r| bits | 1u32.wrapping_shl(u32::from(r)));
    let mut walked = 0u32;
    for pass in 0..passes {
        for k in 0..members {
            let d = k.checked_mul(usize::from(stride))?.checked_add(pass)?.checked_add(usize::from(first))?;
            walked |= 1u32.checked_shl(u32::try_from(d).ok().filter(|&d| d <= 31)?)?;
        }
    }
    let op = if load { Op::VnLdn } else { Op::VnStn };
    (named == walked).then_some(Moved::Registers { op, stride: Some(stride) })
}

/// The step between the first two registers of a list, if it is one or two.
fn stride(regs: &[u8]) -> Option<u8> {
    match regs {
        [a, b, ..] => b.checked_sub(*a).filter(|s| matches!(s, 1 | 2)),
        [_] | [] => None,
    }
}

/// Whether a list steps by `stride` from its first, every register of it inside the file.
fn strided(regs: &[u8], stride: u8) -> bool {
    let first = regs.first().copied().unwrap_or(0);
    regs.iter()
        .zip(0u8..)
        .all(|(&r, k)| k.checked_mul(stride).and_then(|step| first.checked_add(step)) == Some(r) && r <= 31)
}

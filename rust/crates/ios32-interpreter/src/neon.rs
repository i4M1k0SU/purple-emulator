//! One NEON instruction.
//!
//! What a guest reads back is held bit for bit to `tests/neon_oracle.txt`, the record of what the
//! C++ this replaces answered for every form the lowering makes. Two things in it are nobody's
//! arithmetic. A float lane's NaN is the one the host instruction returns for the order its
//! operands were given, so every float operation here is a host instruction with its operands
//! placed (the `simd` module for four lanes at once, `fp` for one). And an integer lane's
//! saturation, rounding or shift past its own width is whatever an intermediate wide enough not to
//! overflow gives, so the integer lanes are read out as numbers that wide (`vector::Num`) and the
//! instruction is the sentence the architecture describes it by.
//!
//! The forms a decoder or a transform spends its time in are host instructions on the whole
//! register: the float arithmetic, integer add, subtract and multiply, the rounding shift, the
//! saturating narrow, the widening multiply, the transpose and the conversions; and what a phone's
//! video decoder and audio transform were counted walking for -- the rounding halving add, the
//! widening adds, the rounding narrow, the reversals and the de-interleaves and interleaves. The
//! rest go a lane at a time, and `tests/neon_edges_oracle.txt` is what the newer host arms
//! answered when they went a lane at a time too.
//!
//! An instruction arrives as a [`Neon`]: its record's opcode sorted, where the opcode is read, into
//! what it does and which of a family it is. A hundred and six opcodes are forty-five things to
//! do, most of them in two or three ways, and a match here is over one of those small lists with
//! none left out.
//!
//! [`run`] is part of the loop itself and answers the handful a compiler's scalar float code is
//! made of -- f32 arithmetic on a whole register, the bit operations and the move -- each compiled
//! for its one opcode; the rest is one function out of line, so that those few pay for no call and
//! no frame. Timed both ways, a loop of such instructions ran a tenth faster with them here than
//! behind a call, and integer code no slower.
//!
//! A record no lowering makes -- a lane size an encoding does not have, a lane index past the end
//! of its register, a Q register named by the last D -- is answered [`Leave::Unmade`] before
//! anything is changed: no guest runs one, and the run stops at it.

use core::cell::Cell;
use core::num::Wrapping;

use ios32_ir::Record;

use crate::check::{Mutation, mutated, note_store};
use crate::execute::{Leave, Ran};
use crate::floating_point;
use crate::fp_mode;
use crate::fpwatch;
use crate::memory::{self, Fault};
use crate::simd::{self, V};
use crate::state::{Cpu, Interpreter};
use crate::transfer::{null_page, stores_are_ours};
use crate::vector::{Bits, Form, Kind, Lane, Num, Read, Width};
use crate::vfp::FpKind;

/// The pairs of kinds that are no conversion NEON has: singles and words are all it converts
/// between, one of each. Every pair that is left, named, so that the two matches on a pair have no
/// arm for the rest.
macro_rules! not_a_vector_conversion {
    () => {
        (FpKind::F32, FpKind::F32 | FpKind::F64)
            | (FpKind::F64, FpKind::F32 | FpKind::F64 | FpKind::S32 | FpKind::U32)
            | (FpKind::S32 | FpKind::U32, FpKind::F64 | FpKind::S32 | FpKind::U32)
    };
}

/// `Record::extra` bit 5 of the arithmetic forms: the last operand is one lane, `imm`, broadcast.
const BY_LANE: u8 = 1 << 5;
/// A register field a record does not use.
const NO_REG: u8 = 0xFF;
/// What NEON answers for any NaN where it answers its own.
const DEFAULT_NAN: u32 = 0x7FC0_0000;
const SIGN: u32 = 0x8000_0000;

/// One NEON instruction, by what it does. The comment on each is the opcodes it is.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Neon {
    /// VN_MOV, VN_MVN, VN_AND, VN_ORR, VN_EOR, VN_BIC, VN_ORN, VN_BSL, VN_BIT, VN_BIF.
    Bitwise(Bitwise),
    /// VN_SWP.
    Swap,
    /// VN_MOVI, VN_DUP, VN_DUP_LANE.
    Broadcast(Broadcast),
    /// VN_ORR_IMM, VN_BIC_IMM.
    ImmediateBits(SetClear),
    /// VN_TO_CORE.
    LaneToCore,
    /// VN_FROM_CORE.
    CoreToLane,
    /// VN_EXT.
    Extract,
    /// VN_REV.
    Reverse,
    /// VN_UZP, VN_ZIP.
    Interleave(Interleave),
    /// VN_TRN.
    Transpose,
    /// VN_TBL, VN_TBX.
    Table(Miss),
    /// VN_ADD, VN_SUB, VN_MUL, VN_MLA, VN_MLS, VN_FMA, VN_FMS, VN_MIN, VN_MAX, VN_RHADD.
    Arith(Arith),
    /// VN_QADD, VN_QSUB.
    Saturating(AddSub),
    /// VN_HADD, VN_HSUB.
    Halving(AddSub),
    /// VN_ABD, VN_ABA.
    Difference(Accumulate),
    /// VN_QDMULH, VN_QRDMULH.
    DoublingHigh(Rounding),
    /// VN_PADD, VN_PMAX, VN_PMIN.
    Pairwise(Pairwise),
    /// VN_CMP.
    Compare,
    /// VN_TST.
    Test,
    /// VN_NEG, VN_ABS.
    Sign(Sign),
    /// VN_QNEG, VN_QABS.
    SaturatingSign(Sign),
    /// VN_CLZ, VN_CLS, VN_CNT.
    Count(Count),
    /// VN_RSHR.
    RoundingShiftRight,
    /// VN_SHR, VN_SHL.
    Shift(Direction),
    /// VN_SRA, VN_RSRA.
    ShiftRightAccumulate(Rounding),
    /// VN_SRI, VN_SLI.
    ShiftInsert(Direction),
    /// VN_QSHL.
    SaturatingShiftLeft,
    /// VN_SHL_REG, VN_RSHL_REG, VN_QSHL_REG, VN_QRSHL_REG.
    ShiftByRegister(ByRegister),
    /// VN_QMOVN, VN_QRSHRN.
    SaturatingNarrow(Shifted),
    /// VN_QSHRN.
    SaturatingShiftNarrow,
    /// VN_MOVN, VN_SHRN, VN_RSHRN.
    Narrow(Narrow),
    /// VN_ADDHN.
    HighHalf,
    /// VN_MULL, VN_MLAL, VN_MLSL.
    MultiplyLong(Into),
    /// VN_ADDL, VN_SUBL, VN_ABDL, VN_ABAL, VN_QDMULL, VN_QDMLAL, VN_QDMLSL.
    Long(Long),
    /// VN_ADDW, VN_SUBW.
    Wide(AddSub),
    /// VN_MOVL, VN_SHLL.
    Lengthen(Shifted),
    /// VN_PADDL, VN_PADAL.
    PairwiseLong(Accumulate),
    /// VN_RECPE, VN_RSQRTE.
    Estimate(Reciprocal),
    /// VN_RECPS, VN_RSQRTS.
    Step(Reciprocal),
    /// VN_CVT.
    Convert,
    /// VN_CVT_FIX.
    ConvertFixed,
    /// VN_CVT_F16.
    ConvertHalf,
    /// VN_LD1, VN_ST1.
    Registers(Transfer),
    /// VN_LD1_LANE, VN_ST1_LANE, VN_LD1_DUP.
    Element(Element),
    /// VN_LDN, VN_STN, VN_LDN_LANE, VN_STN_LANE, VN_LDN_DUP.
    Structures(Structures),
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Bitwise {
    Mov,
    Mvn,
    And,
    Orr,
    Eor,
    Bic,
    Orn,
    /// The mask is the destination.
    Bsl,
    /// The mask is the second operand.
    Bit,
    /// The mask is the second operand's complement.
    Bif,
}

/// What is spread to every lane.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Broadcast {
    Immediate,
    Core,
    Lane,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum SetClear {
    Set,
    Clear,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Interleave {
    Unzip,
    Zip,
}

/// What a table lookup writes for an index past the table.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Miss {
    Zero,
    Keep,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Arith {
    Add,
    Sub,
    Mul,
    Mla,
    Mls,
    Fma,
    Fms,
    Min,
    Max,
    RoundingHalvingAdd,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum AddSub {
    Add,
    Sub,
}

/// Whether the result is added into what the destination holds.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Accumulate {
    No,
    Yes,
}

/// Whether half a unit of the result is added before what is below it is dropped.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Rounding {
    Truncate,
    Round,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Pairwise {
    Add,
    Max,
    Min,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Sign {
    Negate,
    Absolute,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Count {
    LeadingZeros,
    LeadingSigns,
    Ones,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Direction {
    Right,
    Left,
}

/// A shift by the counts in a register: plain, rounding what goes right, clamping what goes left,
/// or both.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum ByRegister {
    Plain,
    Rounding,
    Saturating,
    SaturatingRounding,
}

/// Whether the instruction shifts by its immediate as well.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Shifted {
    No,
    Yes,
}

/// The narrowings that cut instead of clamping.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Narrow {
    Move,
    Shift,
    RoundingShift,
}

/// What a widening multiply does with its product.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Into {
    Fresh,
    Added,
    Subtracted,
}

/// The widening forms that go a lane at a time.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Long {
    Add,
    Sub,
    Difference,
    DifferenceAccumulated,
    DoublingMultiply,
    DoublingMultiplyAdded,
    DoublingMultiplySubtracted,
}

/// A reciprocal, or a reciprocal square root.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Reciprocal {
    Plain,
    Root,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Transfer {
    Load,
    Store,
}

/// One element, to or from one lane, or loaded into every lane.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Element {
    Load,
    Store,
    LoadAndBroadcast,
}

/// Structures of several elements, each element to or from a register of its own: all of each
/// register, one lane of each, or one structure broadcast.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Structures {
    Load,
    Store,
    LoadLane,
    StoreLane,
    LoadAndBroadcast,
}

/// One NEON record.
///
/// # Safety
///
/// As [`crate::execute::execute`]: `cx.base` is the base of a guest window, and `cx.check` is null
/// or a `Check` nothing else is using.
#[inline(always)]
pub(crate) unsafe fn run<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, op: Neon) -> Ran {
    let width = Width::of(rec.extra);
    // Singles on a whole register, with no one lane broadcast: integer lanes and the by-scalar
    // spellings share these opcodes and go on in. One test of the record's own bits, because this
    // is the path a float loop takes for every instruction.
    let singles_whole = rec.extra & (BY_LANE | Form::LANE_AND_KIND) == Form::SINGLES;
    // `op` is a constant where this is called, so what is left of this match is one arm.
    match op {
        Neon::Arith(arith) if singles_whole => {
            // ARMv7's standard value, which the host's FPCR has when the guest's mode is the one
            // iOS starts a thread with: one compare, and the cold way round where it is not.
            if fp_mode::neon_off_standard(cx.cpu.fpscr) {
                // SAFETY: the caller's contract, handed on.
                return unsafe { off_standard::<CHECK>(cx, rec, op) };
            }
            singles::<CHECK>(cx, rec, arith, width, None)
        }
        Neon::Bitwise(bits @ (Bitwise::And | Bitwise::Orr | Bitwise::Eor | Bitwise::Bic | Bitwise::Mov)) => {
            bitwise(cx, rec, bits, width)
        }
        Neon::Arith(_)
        | Neon::Bitwise(Bitwise::Mvn | Bitwise::Orn | Bitwise::Bsl | Bitwise::Bit | Bitwise::Bif)
        | Neon::Swap
        | Neon::Broadcast(_)
        | Neon::ImmediateBits(_)
        | Neon::LaneToCore
        | Neon::CoreToLane
        | Neon::Extract
        | Neon::Reverse
        | Neon::Interleave(_)
        | Neon::Transpose
        | Neon::Table(_)
        | Neon::Saturating(_)
        | Neon::Halving(_)
        | Neon::Difference(_)
        | Neon::DoublingHigh(_)
        | Neon::Pairwise(_)
        | Neon::Compare
        | Neon::Test
        | Neon::Sign(_)
        | Neon::SaturatingSign(_)
        | Neon::Count(_)
        | Neon::RoundingShiftRight
        | Neon::Shift(_)
        | Neon::ShiftRightAccumulate(_)
        | Neon::ShiftInsert(_)
        | Neon::SaturatingShiftLeft
        | Neon::ShiftByRegister(_)
        | Neon::SaturatingNarrow(_)
        | Neon::SaturatingShiftNarrow
        | Neon::Narrow(_)
        | Neon::HighHalf
        | Neon::MultiplyLong(_)
        | Neon::Long(_)
        | Neon::Wide(_)
        | Neon::Lengthen(_)
        | Neon::PairwiseLong(_)
        | Neon::Estimate(_)
        | Neon::Step(_)
        | Neon::Convert
        | Neon::ConvertFixed
        | Neon::ConvertHalf
        | Neon::Registers(_)
        | Neon::Element(_)
        | Neon::Structures(_) => {
            if fp_mode::neon_off_standard(cx.cpu.fpscr) {
                // SAFETY: the caller's contract, handed on.
                return unsafe { off_standard::<CHECK>(cx, rec, op) };
            }
            // SAFETY: the caller's contract, handed on.
            unsafe { rest::<CHECK>(cx, rec, op) }
        }
    }
}

/// One NEON record of those [`run`] would hand on: the same answer, by a call.
///
/// # Safety
///
/// As [`run`].
#[inline(never)]
pub(crate) unsafe fn run_behind<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, op: Neon) -> Ran {
    if fp_mode::neon_off_standard(cx.cpu.fpscr) {
        // SAFETY: the caller's contract, handed on.
        return unsafe { off_standard::<CHECK>(cx, rec, op) };
    }
    // SAFETY: the caller's contract, handed on.
    unsafe { rest::<CHECK>(cx, rec, op) }
}

/// One NEON record while FPSCR's mode is not ARMv7's standard value, which NEON's float
/// arithmetic runs under whatever FPSCR says: such a record between two writes of the host's
/// FPCR, to the standard value and back (`fp_mode`), and any other as it is. A guest that leaves
/// FPSCR as iOS gave it never comes here.
///
/// # Safety
///
/// As [`run`].
#[cold]
#[inline(never)]
unsafe fn off_standard<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, op: Neon) -> Ran {
    // The first NEON record of a run, FPSCR's mode still to be put in the host's FPCR: put in,
    // whatever the record, so that a loop of integer lanes comes here once and not every time
    // round. Under the mode iOS starts a thread with that is all there was to do.
    fp_mode::live_if_pending(&mut cx.cpu.fpscr);
    if cx.cpu.fpscr & fp_mode::NEON_FIXED == fp_mode::STANDARD
        || fp_mode::mutation() == fp_mode::Mutation::Bracket
        || !op.under_the_standard_value(rec)
    {
        // SAFETY: the caller's contract, handed on.
        return unsafe { rest::<CHECK>(cx, rec, op) };
    }
    let fpscr = cx.cpu.fpscr;
    // SAFETY: as above. `rest` is a call, which the writes of FPCR are not moved across.
    fp_mode::under_standard(fpscr, || unsafe { rest::<CHECK>(cx, rec, op) })
}

impl Neon {
    /// Whether the record's answer is the host's float arithmetic, or its compare, under FPCR:
    /// what ARMv7 makes under the standard value. A permute, a load and an integer lane are
    /// FPCR's no more than a sign turned is.
    fn under_the_standard_value(self, rec: &Record) -> bool {
        let float = Form::of(rec.extra).kind == Kind::Float;
        match self {
            Neon::Arith(_) | Neon::Difference(_) | Neon::Pairwise(_) | Neon::Compare => float,
            Neon::Estimate(_) | Neon::Step(_) | Neon::Convert | Neon::ConvertFixed | Neon::ConvertHalf => true,
            Neon::Bitwise(_)
            | Neon::Swap
            | Neon::Broadcast(_)
            | Neon::ImmediateBits(_)
            | Neon::LaneToCore
            | Neon::CoreToLane
            | Neon::Extract
            | Neon::Reverse
            | Neon::Interleave(_)
            | Neon::Transpose
            | Neon::Table(_)
            | Neon::Saturating(_)
            | Neon::Halving(_)
            | Neon::DoublingHigh(_)
            | Neon::Test
            | Neon::Sign(_)
            | Neon::SaturatingSign(_)
            | Neon::Count(_)
            | Neon::RoundingShiftRight
            | Neon::Shift(_)
            | Neon::ShiftRightAccumulate(_)
            | Neon::ShiftInsert(_)
            | Neon::SaturatingShiftLeft
            | Neon::ShiftByRegister(_)
            | Neon::SaturatingNarrow(_)
            | Neon::SaturatingShiftNarrow
            | Neon::Narrow(_)
            | Neon::HighHalf
            | Neon::MultiplyLong(_)
            | Neon::Long(_)
            | Neon::Wide(_)
            | Neon::Lengthen(_)
            | Neon::PairwiseLong(_)
            | Neon::Registers(_)
            | Neon::Element(_)
            | Neon::Structures(_) => false,
        }
    }
}

/// The float arithmetic on a whole register of singles, the second operand being the register
/// the record names or, for the by-scalar forms, one lane broadcast.
///
/// The orders are the C++'s, which wrote them out for the reason the `simd` module gives: a sum
/// and a product take the first operand before the second, a multiply-accumulate adds the
/// product to the accumulator -- so of two NaNs the accumulator's is answered, where the scalar
/// VMLA answers the product's -- and the fused pair take the second factor first. A maximum is
/// the second operand unless the first is greater, which is neither ARM's nor the host's: a NaN on
/// either side answers the second.
#[inline(always)]
fn singles<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    arith: Arith,
    width: Width,
    broadcast: Option<V>,
) -> Ran {
    let n = cx.cpu.vector(rec.rn, width)?;
    let m = match broadcast {
        Some(lane) => lane,
        None => cx.cpu.vector(rec.rm, width)?,
    };
    let r = match arith {
        Arith::Add if mutated::<CHECK>(cx, Mutation::VnAddOrder) => simd::fadd(m, n),
        Arith::Add => simd::fadd(n, m),
        Arith::Sub => simd::fsub(n, m),
        Arith::Mul => simd::fmul(n, m),
        // ARM's FPMax and FPMin, which the host's are, where the answers are the iPhone's: under
        // the standard value a NaN is the default one, +0 is the greater of the zeros, and a
        // denormal is nought on the way in and on the way out. execute()'s (`ios32_ir::answers`)
        // was the second operand unless the first is greater, or less.
        Arith::Max if ios32_ir::answers::iphone() => simd::fmax(n, m),
        Arith::Min if ios32_ir::answers::iphone() => simd::fmin(n, m),
        Arith::Max => simd::select(simd::fcmgt(n, m), n, m),
        Arith::Min => simd::select(simd::fcmgt(m, n), n, m),
        Arith::Mla if mutated::<CHECK>(cx, Mutation::VnMlaFused) => simd::fmla(cx.cpu.vector(rec.rd, width)?, n, m),
        // The product is rounded, and then the sum: two instructions, never one.
        Arith::Mla => simd::fadd(cx.cpu.vector(rec.rd, width)?, simd::fmul(n, m)),
        Arith::Mls => simd::fsub(cx.cpu.vector(rec.rd, width)?, simd::fmul(n, m)),
        Arith::Fma => simd::fmla(cx.cpu.vector(rec.rd, width)?, m, n),
        Arith::Fms => simd::fmls(cx.cpu.vector(rec.rd, width)?, m, n),
        // There is no halving add of singles.
        Arith::RoundingHalvingAdd => return Err(Leave::Unmade),
    };
    // IOS32_FPWATCH: lane 0 of what was made, against lane 0 of what it was made of.
    if fpwatch::watching(cx) {
        fpwatch::vector(cx, rec.opcode_number(), simd::first_single(n), simd::first_single(m), simd::first_single(r));
    }
    cx.cpu.set_vector(rec.rd, width, r)
}

/// One operation on a register's bits, whatever its lanes.
#[inline(always)]
fn bitwise(cx: &mut Interpreter, rec: &Record, bits: Bitwise, width: Width) -> Ran {
    let cpu = &mut cx.cpu;
    let m = cpu.bits(rec.rm, width)?.0;
    let r = match bits {
        Bitwise::Mov => m,
        Bitwise::Mvn => !m,
        Bitwise::And => cpu.bits(rec.rn, width)?.0 & m,
        Bitwise::Orr => cpu.bits(rec.rn, width)?.0 | m,
        Bitwise::Eor => cpu.bits(rec.rn, width)?.0 ^ m,
        Bitwise::Bic => cpu.bits(rec.rn, width)?.0 & !m,
        Bitwise::Orn => cpu.bits(rec.rn, width)?.0 | !m,
        // The three selects: the mask is the destination, or the second operand, or its complement.
        Bitwise::Bsl => {
            let (n, d) = (cpu.bits(rec.rn, width)?.0, cpu.bits(rec.rd, width)?.0);
            (n & d) | (m & !d)
        }
        Bitwise::Bit => {
            let (n, d) = (cpu.bits(rec.rn, width)?.0, cpu.bits(rec.rd, width)?.0);
            (n & m) | (d & !m)
        }
        Bitwise::Bif => {
            let (n, d) = (cpu.bits(rec.rn, width)?.0, cpu.bits(rec.rd, width)?.0);
            (n & !m) | (d & m)
        }
    };
    cpu.set_bits(rec.rd, width, Bits(r))
}

// ---- lanes as numbers -----------------------------------------------------------------------------

fn truth(holds: bool) -> Num {
    Wrapping(if holds { -1 } else { 0 })
}

/// `v` shifted right by any amount: past the end it is all sign.
fn shifted_right(v: Num, by: u32) -> Num {
    Wrapping(v.0.wrapping_shr(by.min(127)))
}

/// `v` shifted right with half a unit of the result added first, in a number wide enough that the
/// sum does not overflow: a 64-bit lane plus its half does not fit in 64 bits.
fn rounded_right(v: Num, by: u32) -> Num {
    match by.checked_sub(1) {
        None => v,
        Some(below) => shifted_right(v + Wrapping(1i128.checked_shl(below).unwrap_or(0)), by),
    }
}

/// `v` shifted left by any amount; what leaves the lane is cut off when the lane is written.
fn shifted_left(v: Num, by: u32) -> Num {
    Wrapping(v.0.checked_shl(by).unwrap_or(0))
}

/// FPSCR.QC set where a lane of the instruction just made was clamped: the stored FPSCR's, which
/// VMRS reads beside the host's FPSR's (`fp_mode::QC`).
#[inline(always)]
fn saturated(cx: &mut Interpreter, clamped: &Cell<bool>) {
    // execute()'s kept no QC (`ios32_ir::answers`).
    if clamped.get() && ios32_ir::answers::iphone() {
        cx.cpu.fpscr |= fp_mode::QC;
    }
}

/// `v` shifted left for a saturating shift: the number itself where it fits, and otherwise one
/// past anything a lane holds, with `v`'s sign.
fn shifted_left_to_clamp(v: Num, by: u32) -> Num {
    const FAR: i128 = 1 << 100;
    let far = Wrapping(if v.0 < 0 { -FAR } else { FAR });
    match (v.0, by) {
        (0, _) => v,
        (_, 64..) => far,
        _ if v.0.unsigned_abs().wrapping_shr(100u32.saturating_sub(by)) != 0 => far,
        _ => shifted_left(v, by),
    }
}

/// A shift by a register's lane: the count is the lane's low byte, signed, and a negative one
/// shifts right.
fn count_of(lane: Num) -> i32 {
    i32::from(lane.0 as u8 as i8)
}

fn single(lane: Num) -> f32 {
    f32::from_bits(lane.0 as u32)
}

fn lane_of(f: f32) -> Num {
    Wrapping(i128::from(f.to_bits()))
}

/// Which pair of ends a saturating narrow has: `VN_QMOVN`'s `imm`, and `shift_amt` elsewhere.
#[derive(Clone, Copy)]
enum Ends {
    Signed,
    Unsigned,
    SignedToUnsigned,
}

impl Ends {
    fn of(code: u32) -> Ran<Ends> {
        match code {
            0 => Ok(Ends::Signed),
            1 => Ok(Ends::Unsigned),
            2 => Ok(Ends::SignedToUnsigned),
            3.. => Err(Leave::Unmade),
        }
    }

    fn source_signed(self) -> bool {
        !matches!(self, Ends::Unsigned)
    }

    fn result_signed(self) -> bool {
        matches!(self, Ends::Signed)
    }
}

/// A comparison's predicate: bits 5-7 of `VN_CMP`'s `extra`.
#[derive(Clone, Copy)]
enum Compare {
    Eq,
    Ge,
    Gt,
    Le,
    Lt,
    /// VACGE: |a| >= |b|, of singles.
    AbsoluteGe,
    /// VACGT: |a| > |b|, of singles.
    AbsoluteGt,
}

impl Compare {
    /// The predicate a record names, or that it names none: three bits hold seven, and a
    /// record with the eighth is no lowering's, and the host's to answer.
    fn of(extra: u8) -> Ran<Compare> {
        match (extra >> 5) & 7 {
            0 => Ok(Compare::Eq),
            1 => Ok(Compare::Ge),
            2 => Ok(Compare::Gt),
            3 => Ok(Compare::Le),
            4 => Ok(Compare::Lt),
            5 => Ok(Compare::AbsoluteGe),
            6 => Ok(Compare::AbsoluteGt),
            7.. => Err(Leave::Unmade),
        }
    }

    /// Of two singles, by the host's compare: false when either side is a NaN, and a denormal
    /// nought where FPCR flushes them, as NEON's compares see one. The absolute ones are the
    /// host's too, which take the magnitudes as ARM's FPAbs does, a NaN's sign cleared and its
    /// payload kept, and raise IOC for a NaN of either kind as ARM's FPCompareGE and FPCompareGT.
    fn holds_of_singles(self, a: f32, b: f32) -> bool {
        match self {
            Compare::Eq => floating_point::equal32(a, b),
            Compare::Ge => floating_point::at_least32(a, b),
            Compare::Gt => floating_point::greater32(a, b),
            Compare::Le => floating_point::at_least32(b, a),
            Compare::Lt => floating_point::greater32(b, a),
            Compare::AbsoluteGe => floating_point::absolute_at_least32(a, b),
            Compare::AbsoluteGt => floating_point::absolute_greater32(a, b),
        }
    }

    /// Whether it is one of the absolute two, which are of singles alone.
    const fn absolute(self) -> bool {
        matches!(self, Compare::AbsoluteGe | Compare::AbsoluteGt)
    }

    /// Every one of these is false when either side is a NaN. Not asked of the absolute two,
    /// which no lowering makes of integers.
    fn holds<T: PartialOrd>(self, a: T, b: T) -> bool {
        match self {
            Compare::Eq => a == b,
            Compare::Ge => a >= b,
            Compare::Gt => a > b,
            Compare::Le => a <= b,
            Compare::Lt => a < b,
            Compare::AbsoluteGe | Compare::AbsoluteGt => false,
        }
    }
}

/// Lane `index` of a D register, where there is one.
fn lane_in_d(index: u32, lane: Lane) -> Ran<u32> {
    if index < lane.lanes_in(64) { Ok(index) } else { Err(Leave::Unmade) }
}

/// The by-scalar operand: one lane of a D register.
fn scalar<const CHECK: bool>(cx: &Interpreter, rec: &Record, lane: Lane) -> Ran<u64> {
    let mut index = lane_in_d(rec.imm, lane)?;
    if mutated::<CHECK>(cx, Mutation::VnScalarLane) {
        index ^= 1;
    }
    Ok(Bits(u128::from(cx.cpu.d(rec.rm))).raw(index, lane))
}

// ---- the estimates and their steps ----------------------------------------------------------------
//
// VRECPE and VRSQRTE are not approximations an implementation may choose: the architecture names
// one result an input, by an integer recurrence, and under the standard FPSCR value -- denormals
// flushed, every NaN the default one.

fn reciprocal_estimate<const CHECK: bool>(cx: &Interpreter, a: u32) -> u32 {
    let sign = a & SIGN;
    let exp = (a >> 23) & 0xFF;
    let frac = a & 0x007F_FFFF;
    match exp {
        0xFF if frac != 0 => DEFAULT_NAN,
        0xFF => sign,
        0 => sign | 0x7F80_0000,
        // The reciprocal underflows.
        253.. => sign,
        _ => {
            // The mantissa, rescaled into [0.5, 1) and kept to nine bits.
            let scaled = 256u32.wrapping_add(frac >> 15);
            let b = (1u32 << 19).checked_div(scaled.wrapping_mul(2).wrapping_add(1)).unwrap_or(0);
            let mut r = b.wrapping_add(1) >> 1;
            if mutated::<CHECK>(cx, Mutation::VnRecpeTable) {
                r = r.wrapping_add(1);
            }
            sign | (253u32.wrapping_sub(exp) << 23) | (r.wrapping_sub(256) << 15)
        }
    }
}

fn reciprocal_root_estimate(a: u32) -> u32 {
    const ONE: u64 = 1 << 28;
    let sign = a & SIGN;
    let exp = (a >> 23) & 0xFF;
    let frac = a & 0x007F_FFFF;
    match (exp, sign != 0) {
        (0xFF, _) if frac != 0 => DEFAULT_NAN,
        (0xFF, true) => DEFAULT_NAN,
        (0xFF, false) => 0,
        (0, _) => sign | 0x7F80_0000,
        (_, true) => DEFAULT_NAN,
        _ => {
            // A root halves the exponent, so the mantissa takes its odd bit: an odd exponent's is
            // in [0.25, 0.5) and an even one's in [0.5, 1).
            let scaled = if exp & 1 != 0 { 128u32.wrapping_add(frac >> 16) } else { 256u32.wrapping_add(frac >> 15) };
            let a = if scaled < 256 {
                scaled.wrapping_mul(2).wrapping_add(1)
            } else {
                (scaled & !1).wrapping_mul(2).wrapping_add(2)
            };
            // The smallest b with a * b * b at least 2^28, from a float seed set right by counting.
            let cube = |b: u32| u64::from(a).wrapping_mul(u64::from(b)).wrapping_mul(u64::from(b));
            // The seed is integers where the answers are the iPhone's: a seed of the host's floats
            // raised IXC, which VRSQRTE does not (`ios32_ir::answers`).
            let mut b = if ios32_ir::answers::iphone() {
                (ONE.checked_div(u64::from(a)).unwrap_or(0).isqrt() as u32).max(4)
            } else {
                (floating_point::sqrt64(floating_point::div64(ONE as f64, f64::from(a))) as u32).max(4)
            };
            while cube(b) >= ONE {
                b = b.wrapping_sub(1);
            }
            while cube(b) < ONE {
                b = b.wrapping_add(1);
            }
            ((380u32.wrapping_sub(exp) >> 1) << 23) | ((b >> 1).wrapping_sub(256) << 15)
        }
    }
}

/// ARM's RecipEstimate of nine bits, a number in [256, 512) read as [0.5, 1): its reciprocal to
/// nine bits, in [256, 512) read as [1, 2).
fn nine_bit_reciprocal(a: u32) -> u32 {
    let b = (1u32 << 19).checked_div(a.wrapping_mul(2).wrapping_add(1)).unwrap_or(0);
    b.wrapping_add(1) >> 1
}

/// ARM's RecipSqrtEstimate of nine bits, a number in [128, 512) read as [0.25, 1): the reciprocal
/// of its root to nine bits, in [256, 512) read as [1, 2). The smallest b with a * b * b at least
/// 2^28, from a seed set right by counting, halved.
fn nine_bit_reciprocal_root(a: u32) -> u32 {
    const ONE: u64 = 1 << 28;
    let a = if a < 256 { a.wrapping_mul(2).wrapping_add(1) } else { (a & !1).wrapping_mul(2).wrapping_add(2) };
    let cube = |b: u32| u64::from(a).wrapping_mul(u64::from(b)).wrapping_mul(u64::from(b));
    let mut b = ONE.checked_div(u64::from(a)).unwrap_or(0).isqrt() as u32;
    while cube(b) >= ONE {
        b = b.wrapping_sub(1);
    }
    while cube(b) < ONE {
        b = b.wrapping_add(1);
    }
    b >> 1
}

/// VRECPE.U32, ARM's UnsignedRecipEstimate: a word read as a fraction with the point above its top
/// bit, below one half all ones, and otherwise the estimate of its top nine bits as the top nine of
/// the answer, read with the point after the first. No flag.
fn unsigned_reciprocal_estimate(a: u32) -> u32 {
    if a & SIGN == 0 { u32::MAX } else { nine_bit_reciprocal(a >> 23) << 23 }
}

/// VRSQRTE.U32, ARM's UnsignedRSqrtEstimate: below one quarter all ones, and otherwise as
/// [`unsigned_reciprocal_estimate`] of the reciprocal of the root.
fn unsigned_reciprocal_root_estimate(a: u32) -> u32 {
    if a >> 30 == 0 { u32::MAX } else { nine_bit_reciprocal_root(a >> 23) << 23 }
}

/// Whether a Newton-Raphson step is nought against infinity, which is what normalising a vector
/// of no length makes; the step then answers its own identity and not the NaN its arithmetic
/// would.
fn nought_by_infinity(x: f32, y: f32) -> bool {
    (floating_point::equal32(x, 0.0) && y.is_infinite()) || (x.is_infinite() && floating_point::equal32(y, 0.0))
}

fn reciprocal_step(x: f32, y: f32) -> f32 {
    if nought_by_infinity(x, y) { 2.0 } else { floating_point::sub32(2.0, floating_point::mul32(x, y)) }
}

fn reciprocal_root_step(x: f32, y: f32) -> f32 {
    if nought_by_infinity(x, y) {
        1.5
    } else {
        floating_point::mul32(floating_point::sub32(3.0, floating_point::mul32(x, y)), 0.5)
    }
}

// ---- guest memory ---------------------------------------------------------------------------------

/// One element of a structure, read from the window.
///
/// # Safety
///
/// `cx.base` is the base of a guest window.
unsafe fn load_element(cx: &Interpreter, addr: u32, lane: Lane) -> Result<u64, Fault> {
    // SAFETY: the window's base, by this function's contract.
    unsafe {
        Ok(match lane {
            Lane::B => u64::from(memory::ld8(cx.base, addr)?),
            Lane::H => u64::from(memory::ld16(cx.base, addr)?),
            Lane::W => u64::from(memory::ld32(cx.base, addr)?),
            Lane::X => memory::ld64(cx.base, addr)?,
        })
    }
}

/// One element of a structure, written to the window.
///
/// # Safety
///
/// As [`load_element`], and `cx.check` is null or a `Check` nothing else is using.
unsafe fn store_element<const CHECK: bool>(cx: &mut Interpreter, addr: u32, lane: Lane, v: u64) -> Result<(), Fault> {
    note_store::<CHECK>(cx, addr, lane.bytes(), v & lane.mask());
    // SAFETY: the window's base, by this function's contract.
    unsafe {
        match lane {
            Lane::B => memory::st8(cx.base, addr, v as u8),
            Lane::H => memory::st16(cx.base, addr, v as u16),
            Lane::W => memory::st32(cx.base, addr, v as u32),
            Lane::X => memory::st64(cx.base, addr, v),
        }
    }
}

/// VTRN of two registers that share a D register, or of one with itself.
///
/// The encoding exists and a compiler never writes it; an assembler does, and the interpreter has
/// always done something definite with it: the lanes are traded a pair at a time, in place, each
/// trade reading the register file as the trade before left it. So the odd lanes of the first
/// operand and the even lanes of the second are swapped in order over the bytes the two share --
/// a lane traded with itself stays, and one that an earlier trade moved is traded on from where
/// it went. `tests/neon_oracle.txt` holds what that comes to.
fn transpose_overlapping(cpu: &mut Cpu, rd: u8, rm: u8, width: Width, lane: Lane) -> Ran {
    let registers = (width.bits() >> 6) as usize;
    let (first, second) = (usize::from(rd & 31), usize::from(rm & 31));
    let low = first.min(second);
    let span = first.abs_diff(second).wrapping_add(registers);
    // An operand that runs off the last register is no lowering's.
    let file = cpu.d.get_mut(low..).and_then(|rest| rest.get_mut(..span)).ok_or(Leave::Unmade)?;
    let mut bytes = [0u8; 24];
    for (chunk, register) in bytes.as_chunks_mut::<8>().0.iter_mut().zip(file.iter()) {
        *chunk = register.to_le_bytes();
    }
    let size = lane.bytes() as usize;
    let at = |register: usize, index: usize| {
        register.wrapping_sub(low).wrapping_mul(8).wrapping_add(index.wrapping_mul(size))
    };
    for even in (0..lane.lanes_in(width.bits()) as usize).step_by(2) {
        let (odd_of_first, even_of_second) = (at(first, even.wrapping_add(1)), at(second, even));
        for byte in 0..size {
            let (a, b) = (odd_of_first.wrapping_add(byte), even_of_second.wrapping_add(byte));
            if a < bytes.len() && b < bytes.len() {
                bytes.swap(a, b);
            }
        }
    }
    for (register, chunk) in file.iter_mut().zip(bytes.as_chunks::<8>().0) {
        *register = u64::from_le_bytes(*chunk);
    }
    Ok(())
}

/// Where the base is left: past what was transferred, or moved by the register named, which is
/// not the same thing.
fn write_back<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, base: u32, end: u32) {
    if !rec.flags.writeback() {
        return;
    }
    let moved = if rec.rm != NO_REG {
        base.wrapping_add(cx.cpu.reg(rec.rm))
    } else if mutated::<CHECK>(cx, Mutation::VnLoadWriteback) {
        end.wrapping_add(8)
    } else {
        end
    };
    cx.cpu.set_reg(rec.rn, moved);
}

/// Every form but the few [`run`] answers.
///
/// # Safety
///
/// As [`run`].
#[inline(never)]
unsafe fn rest<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, op: Neon) -> Ran {
    let form = Form::of(rec.extra);
    let Form { width, lane, kind } = form;
    let (rd, rn, rm, imm) = (rec.rd, rec.rn, rec.rm, rec.imm);
    let read = form.read();
    let lanes = form.lanes();
    // The lanes of a D register, which is what a widening form reads and a narrowing one writes.
    let lanes_in_d = lane.lanes_in(64);
    let signed = kind == Kind::Signed;
    let by_lane = rec.extra & BY_LANE != 0;
    match op {
        // ---- bits, and whole registers ----
        Neon::Bitwise(bits) => bitwise(cx, rec, bits, width),
        Neon::Swap => {
            let (d, m) = (cx.cpu.bits(rd, width)?, cx.cpu.bits(rm, width)?);
            cx.cpu.set_bits(rd, width, m)?;
            cx.cpu.set_bits(rm, width, d)
        }
        // The immediate, a core register, or one lane, in every lane. A 64-bit lane's immediate
        // is a 32-bit pattern twice.
        Neon::Broadcast(from) => {
            let v = match from {
                Broadcast::Immediate => (if lane == Lane::X { Lane::W } else { lane }).spread(u64::from(imm)),
                Broadcast::Core => lane.spread(u64::from(cx.cpu.reg(rm))),
                Broadcast::Lane => lane.spread(Bits(u128::from(cx.cpu.d(rm))).raw(lane_in_d(imm, lane)?, lane)),
            };
            cx.cpu.set_bits(rd, width, Bits::of_halves(v, v))
        }
        Neon::ImmediateBits(set) => {
            let v = Wrapping(i128::from(imm));
            let r = cx.cpu.bits(rd, width)?.map(form, read, |a| match set {
                SetClear::Set => a | v,
                SetClear::Clear => a & !v,
            });
            cx.cpu.set_bits(rd, width, r)
        }
        Neon::LaneToCore => {
            let v = Bits(u128::from(cx.cpu.d(rm))).lane(lane_in_d(imm, lane)?, read);
            cx.cpu.set_reg(rd, v.0 as u32);
            Ok(())
        }
        // One lane only: the rest of the register keeps what it held.
        Neon::CoreToLane => {
            let index = lane_in_d(imm, lane)?;
            let v = Bits(u128::from(cx.cpu.d(rd))).with_lane(index, lane, u64::from(cx.cpu.reg(rm)));
            cx.cpu.set_d(rd, v.low());
            Ok(())
        }
        // A window `imm` bytes into rn:rm read end to end.
        Neon::Extract => {
            let (n, m) = (cx.cpu.bits(rn, width)?.0, cx.cpu.bits(rm, width)?.0);
            let at = imm.checked_mul(8).filter(|at| *at < width.bits()).ok_or(Leave::Unmade)?;
            let r = match (at, width) {
                (0, _) => n,
                (_, Width::D) => (n | m.wrapping_shl(64)).wrapping_shr(at),
                (_, Width::Q) => n.wrapping_shr(at) | m.wrapping_shl(128u32.wrapping_sub(at)),
            };
            cx.cpu.set_bits(rd, width, Bits(r))
        }
        // The lanes of each container, in the opposite order. The container is in `extra`.
        //
        // The host has one instruction for each: REV64, REV32 and REV16 of the lanes, on the whole
        // register -- a D register's lanes are its low sixty-four bits and no container crosses
        // them -- and a container of one lane is the register as it is.
        Neon::Reverse => {
            let container = 8u32.wrapping_shl(u32::from((rec.extra >> 5) & 3));
            let per = container.checked_div(lane.bits()).filter(|per| *per > 0).ok_or(Leave::Unmade)?;
            let m = cx.cpu.vector(rm, width)?;
            let r = match container {
                _ if per == 1 => Some(m),
                64 => simd::rev64(lane, m),
                32 => simd::rev32(lane, m),
                _ => simd::rev16(lane, m),
            };
            cx.cpu.set_vector(rd, width, r.ok_or(Leave::Unmade)?)
        }
        // Two permutations of a pair, each reading and writing both registers. Read as one run
        // of lanes, de-interleaving sends the even ones to the first register and the odd ones to
        // the second, and interleaving is that backwards.
        //
        // Each register is one of the host's: UZP1 and UZP2, ZIP1 and ZIP2, on the arrangement of
        // a D register or of a Q one. Both are made from what the two held before either is
        // written, and the first is written first, so one register named twice ends as the second.
        // One lane of sixty-four bits in a D register, which nothing moves, goes on below.
        Neon::Interleave(how) => {
            let (a, b) = (cx.cpu.vector(rd, width)?, cx.cpu.vector(rm, width)?);
            let swap = mutated::<CHECK>(cx, Mutation::VnZipHalves);
            let made = match how {
                Interleave::Unzip => simd::uzp1(lane, width, a, b).zip(simd::uzp2(lane, width, a, b)),
                Interleave::Zip => simd::zip1(lane, width, a, b).zip(simd::zip2(lane, width, a, b)),
            };
            if let Some((first, second)) = made {
                let (first, second) = if swap { (second, first) } else { (first, second) };
                cx.cpu.set_vector(rd, width, first)?;
                return cx.cpu.set_vector(rm, width, second);
            }
            let (a, b) = (cx.cpu.bits(rd, width)?, cx.cpu.bits(rm, width)?);
            let raw = lane.unsigned();
            let (first, second) = match how {
                Interleave::Unzip => {
                    let run = a.lanes(lanes, raw).chain(b.lanes(lanes, raw));
                    (Bits::collect(lane, run.clone().step_by(2)), Bits::collect(lane, run.skip(1).step_by(2)))
                }
                Interleave::Zip => {
                    let run = a.lanes(lanes, raw).zip(b.lanes(lanes, raw)).flat_map(|(x, y)| [x, y]);
                    (
                        Bits::collect(lane, run.clone().take(lanes as usize)),
                        Bits::collect(lane, run.skip(lanes as usize)),
                    )
                }
            };
            cx.cpu.set_bits(rd, width, first)?;
            cx.cpu.set_bits(rm, width, second)
        }
        // A transpose of two-by-two blocks. Two registers that overlap are UNPREDICTABLE on the
        // guest's hardware, and are answered as the C++ answered them.
        Neon::Transpose => {
            let registers = width.bits() >> 6;
            if u32::from(rd & 31).abs_diff(u32::from(rm & 31)) < registers {
                return transpose_overlapping(&mut cx.cpu, rd, rm, width, lane);
            }
            let (a, b) = (cx.cpu.vector(rd, width)?, cx.cpu.vector(rm, width)?);
            let (even, odd) = (simd::trn1(lane, a, b), simd::trn2(lane, a, b));
            cx.cpu.set_vector(rd, width, even.ok_or(Leave::Unmade)?)?;
            cx.cpu.set_vector(rm, width, odd.ok_or(Leave::Unmade)?)
        }
        // One byte a lane, out of a table of one to four registers.
        Neon::Table(miss) => {
            let count = u32::from(rec.shift_amt);
            if count > 4 {
                return Err(Leave::Unmade);
            }
            let mut table = [0u8; 32];
            for (i, entry) in (0..count).zip(table.as_chunks_mut::<8>().0) {
                *entry = cx.cpu.d(imm.wrapping_add(i) as u8).to_le_bytes();
            }
            let mut out = cx.cpu.d(rd).to_le_bytes();
            for (slot, index) in out.iter_mut().zip(cx.cpu.d(rm).to_le_bytes()) {
                let found = table.get(usize::from(index)).filter(|_| u32::from(index) < count.wrapping_mul(8));
                match (found, miss) {
                    (Some(byte), _) => *slot = *byte,
                    (None, Miss::Zero) => *slot = 0,
                    (None, Miss::Keep) => {}
                }
            }
            cx.cpu.set_d(rd, u64::from_le_bytes(out));
            Ok(())
        }

        // ---- add, subtract, multiply, and what shares their record ----
        Neon::Arith(arith) => {
            if kind == Kind::Float {
                // Only singles are float lanes.
                if !form.is_f32() {
                    return Err(Leave::Unmade);
                }
                let broadcast = if by_lane { Some(simd::splat(lane, scalar::<CHECK>(cx, rec, lane)?)) } else { None };
                return singles::<CHECK>(cx, rec, arith, width, broadcast);
            }
            // Add, subtract and multiply are the same bits however the lanes are read, and the
            // host has them at every width the guest has: one instruction on the whole register,
            // by a register or by one lane.
            let host = match arith {
                Arith::Add | Arith::Sub | Arith::Mul | Arith::Mla | Arith::Mls => true,
                Arith::Fma | Arith::Fms | Arith::Min | Arith::Max | Arith::RoundingHalvingAdd => false,
            };
            if host {
                let n = cx.cpu.vector(rn, width)?;
                let m = if by_lane {
                    simd::splat(lane, scalar::<CHECK>(cx, rec, lane)?)
                } else {
                    cx.cpu.vector(rm, width)?
                };
                let r = match arith {
                    Arith::Add => simd::add(lane, n, m),
                    Arith::Sub => simd::sub(lane, n, m),
                    Arith::Mul => simd::mul(lane, n, m),
                    Arith::Mla => simd::mla(lane, cx.cpu.vector(rd, width)?, n, m),
                    Arith::Mls => simd::mls(lane, cx.cpu.vector(rd, width)?, n, m),
                    Arith::Fma | Arith::Fms | Arith::Min | Arith::Max | Arith::RoundingHalvingAdd => None,
                };
                return cx.cpu.set_vector(rd, width, r.ok_or(Leave::Unmade)?);
            }
            // The rest depend on how a lane is read, have no by-scalar form, and go a lane at a
            // time. A halving add of 64-bit lanes has no encoding and no intermediate that holds
            // it.
            if by_lane || (arith == Arith::RoundingHalvingAdd && lane == Lane::X) {
                return Err(Leave::Unmade);
            }
            // The rounding halving add is the host's own: the sum taken a bit wider than the lane
            // and halved, a half rounded up, with the sign the record reads the lanes with.
            if arith == Arith::RoundingHalvingAdd {
                let (n, m) = (cx.cpu.vector(rn, width)?, cx.cpu.vector(rm, width)?);
                let signed = signed != mutated::<CHECK>(cx, Mutation::VnRhaddSigned);
                let r = if signed { simd::srhadd(lane, n, m) } else { simd::urhadd(lane, n, m) };
                return cx.cpu.set_vector(rd, width, r.ok_or(Leave::Unmade)?);
            }
            let (n, m, d) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?, cx.cpu.bits(rd, width)?);
            let each = n.lanes(lanes, read).zip(m.lanes(lanes, read)).zip(d.lanes(lanes, read));
            let r = each.map(|((a, b), acc)| match arith {
                Arith::Add => a + b,
                Arith::Sub => a - b,
                Arith::Mul => a * b,
                // The fused pair has no integer encoding, and is the plain pair if one arrives.
                Arith::Mla | Arith::Fma => acc + a * b,
                Arith::Mls | Arith::Fms => acc - a * b,
                Arith::Min => a.min(b),
                Arith::Max => a.max(b),
                Arith::RoundingHalvingAdd => shifted_right(a + b + Wrapping(1), 1),
            });
            cx.cpu.set_bits(rd, width, Bits::collect(lane, r))
        }
        Neon::Saturating(add_sub) => {
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            let wraps = mutated::<CHECK>(cx, Mutation::VnQaddWrap);
            let clamped = Cell::new(false);
            let r = n.zip(m, lanes, read, |a, b| {
                let exact = match add_sub {
                    AddSub::Add => a + b,
                    AddSub::Sub => a - b,
                };
                if wraps { exact } else { read.saturate_noting(exact, &clamped) }
            });
            saturated(cx, &clamped);
            cx.cpu.set_bits(rd, width, r)
        }
        // Formed a bit wider than the lanes and halved, which is a shift of the exact result.
        Neon::Halving(add_sub) => {
            if lane == Lane::X {
                return Err(Leave::Unmade);
            }
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            let r = n.zip(m, lanes, read, |a, b| {
                shifted_right(
                    match add_sub {
                        AddSub::Add => a + b,
                        AddSub::Sub => a - b,
                    },
                    1,
                )
            });
            cx.cpu.set_bits(rd, width, r)
        }
        // |a - b|, taken wide: |0 - 255| is 255, which a byte's subtraction cannot hold on the
        // way. Accumulated, it is added into the destination.
        Neon::Difference(accumulate) => {
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            let r = match (kind, accumulate) {
                // Not the absolute value of the difference: nought less nought stays as signed
                // as it came out, and a NaN keeps its sign.
                // ARM's FPAbs of FPSub, which the host's `fabd` is, where the answers are the
                // iPhone's: nought is +0, and no compare raises IOC for a quiet NaN.
                (Kind::Float, Accumulate::No) if form.is_f32() && ios32_ir::answers::iphone() => {
                    n.zip(m, lanes, read, |a, b| lane_of(floating_point::abd32(single(a), single(b))))
                }
                (Kind::Float, Accumulate::No) if form.is_f32() => n.zip(m, lanes, read, |a, b| {
                    let x = floating_point::sub32(single(a), single(b));
                    lane_of(if floating_point::greater32(0.0, x) { f32::from_bits(x.to_bits() ^ SIGN) } else { x })
                }),
                (Kind::Float, Accumulate::No | Accumulate::Yes) => return Err(Leave::Unmade),
                (Kind::Int | Kind::Signed | Kind::Unsigned, Accumulate::No) => {
                    n.zip(m, lanes, read, |a, b| Wrapping((a - b).0.wrapping_abs()))
                }
                (Kind::Int | Kind::Signed | Kind::Unsigned, Accumulate::Yes) => {
                    if lane == Lane::X {
                        return Err(Leave::Unmade);
                    }
                    let apart = n.zip(m, lanes, read, |a, b| Wrapping((a - b).0.wrapping_abs()));
                    cx.cpu.bits(rd, width)?.zip(apart, lanes, lane.unsigned(), |acc, x| acc + x)
                }
            };
            cx.cpu.set_bits(rd, width, r)
        }
        // The high half of twice the product, clamped: only the most negative lane times itself
        // does not fit. Rounded, half a unit is added before the halving.
        Neon::DoublingHigh(rounding) => {
            let read = lane.signed();
            let n = cx.cpu.bits(rn, width)?;
            let m = if by_lane {
                let v = lane.spread(scalar::<CHECK>(cx, rec, lane)?);
                Bits::of_halves(v, v)
            } else {
                cx.cpu.bits(rm, width)?
            };
            let bits = lane.bits();
            let half = match rounding {
                Rounding::Round => Wrapping(1i128.wrapping_shl(bits.wrapping_sub(1))),
                Rounding::Truncate => Wrapping(0),
            };
            let clamped = Cell::new(false);
            let r = n.zip(m, lanes, read, |a, b| {
                read.saturate_noting(shifted_right(Wrapping(2) * a * b + half, bits), &clamped)
            });
            saturated(cx, &clamped);
            cx.cpu.set_bits(rd, width, r)
        }
        // Horizontal: the first operand's adjacent pairs fill the low half of the result and the
        // second's the high half. D registers only.
        Neon::Pairwise(pairwise) => {
            if width == Width::Q || lane == Lane::X || (kind == Kind::Float && !form.is_f32()) {
                return Err(Leave::Unmade);
            }
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            let one = |a: Num, b: Num| match (pairwise, kind) {
                (Pairwise::Add, Kind::Float) => lane_of(floating_point::add32(single(a), single(b))),
                (Pairwise::Add, Kind::Int | Kind::Signed | Kind::Unsigned) => a + b,
                // ARM's FPMax and FPMin of the pair, as VMAX's (`singles`), where the answers are
                // the iPhone's; execute()'s was the second of the pair unless the first is
                // greater, or less, so a NaN either side answered the second.
                (Pairwise::Max, Kind::Float) if ios32_ir::answers::iphone() => {
                    lane_of(floating_point::max32(single(a), single(b)))
                }
                (Pairwise::Min, Kind::Float) if ios32_ir::answers::iphone() => {
                    lane_of(floating_point::min32(single(a), single(b)))
                }
                (Pairwise::Max, Kind::Float) => {
                    if floating_point::greater32(single(a), single(b)) {
                        a
                    } else {
                        b
                    }
                }
                (Pairwise::Min, Kind::Float) => {
                    if floating_point::greater32(single(b), single(a)) {
                        a
                    } else {
                        b
                    }
                }
                (Pairwise::Max, Kind::Int | Kind::Signed | Kind::Unsigned) => a.max(b),
                (Pairwise::Min, Kind::Int | Kind::Signed | Kind::Unsigned) => a.min(b),
            };
            let pairs = |v: Bits| {
                (0..lanes >> 1).map(move |e| (v.lane(e.wrapping_mul(2), read), v.lane(e.wrapping_mul(2) | 1, read)))
            };
            let r = Bits::collect(lane, pairs(n).chain(pairs(m)).map(|(a, b)| one(a, b)));
            cx.cpu.set_bits(rd, width, r)
        }
        // A true lane is every bit set, not one: the result is a mask for the select that almost
        // always follows. With no second register the comparison is with nought.
        Neon::Compare => {
            let n = cx.cpu.bits(rn, width)?;
            let m = if rm == NO_REG { Bits(0) } else { cx.cpu.bits(rm, width)? };
            let predicate = Compare::of(rec.extra)?;
            let r = match kind {
                Kind::Float if form.is_f32() => {
                    n.zip(m, lanes, read, |a, b| truth(predicate.holds_of_singles(single(a), single(b))))
                }
                Kind::Float => return Err(Leave::Unmade),
                Kind::Int | Kind::Signed | Kind::Unsigned if predicate.absolute() => return Err(Leave::Unmade),
                Kind::Int | Kind::Signed | Kind::Unsigned => n.zip(m, lanes, read, |a, b| truth(predicate.holds(a, b))),
            };
            cx.cpu.set_bits(rd, width, r)
        }
        Neon::Test => {
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            cx.cpu.set_bits(rd, width, n.zip(m, lanes, read, |a, b| truth((a & b).0 != 0)))
        }
        Neon::Sign(sign) => {
            let m = cx.cpu.bits(rm, width)?;
            let r = match kind {
                // The sign is a bit, turned or cleared whatever the rest is.
                Kind::Float if form.is_f32() => {
                    let signs = Lane::W.spread(u64::from(SIGN));
                    let signs = Bits::of_halves(signs, signs).0;
                    Bits(match sign {
                        Sign::Negate => m.0 ^ signs,
                        Sign::Absolute => m.0 & !signs,
                    })
                }
                Kind::Float => return Err(Leave::Unmade),
                // The most negative lane is its own negation and its own absolute value: it is
                // the saturating pair that clamp.
                Kind::Int | Kind::Signed | Kind::Unsigned => m.map(form, lane.signed(), |a| {
                    Wrapping(match sign {
                        Sign::Negate => a.0.wrapping_neg(),
                        Sign::Absolute => a.0.wrapping_abs(),
                    })
                }),
            };
            cx.cpu.set_bits(rd, width, r)
        }
        Neon::SaturatingSign(sign) => {
            let read = lane.signed();
            let m = cx.cpu.bits(rm, width)?;
            let clamped = Cell::new(false);
            let r = m.map(form, read, |a| {
                read.saturate_noting(
                    match sign {
                        Sign::Negate => -a,
                        Sign::Absolute if a.0 < 0 => -a,
                        Sign::Absolute => a,
                    },
                    &clamped,
                )
            });
            saturated(cx, &clamped);
            cx.cpu.set_bits(rd, width, r)
        }
        // Leading zeros, leading bits that match the sign, and set bits.
        Neon::Count(count) => {
            let m = cx.cpu.bits(rm, width)?;
            let spare = 64u32.wrapping_sub(lane.bits());
            let r = (0..lanes).map(|i| {
                let raw = m.raw(i, lane);
                Wrapping(i128::from(match count {
                    Count::LeadingZeros => raw.leading_zeros().wrapping_sub(spare),
                    Count::Ones => raw.count_ones(),
                    Count::LeadingSigns => {
                        let v = lane.signed().number(raw).0 as i64;
                        (v ^ (v >> 63u32)).leading_zeros().wrapping_sub(spare).wrapping_sub(1)
                    }
                }))
            });
            cx.cpu.set_bits(rd, width, Bits::collect(lane, r))
        }

        // ---- shifts by an immediate ----
        // Rounding, in place: the host's rounding shift by a count of lanes, negative for right.
        Neon::RoundingShiftRight => {
            if imm == 0 || imm > lane.bits() {
                return Err(Leave::Unmade);
            }
            if mutated::<CHECK>(cx, Mutation::VnRshrTruncates) {
                let r = cx.cpu.bits(rm, width)?.map(form, read, |v| shifted_right(v, imm));
                return cx.cpu.set_bits(rd, width, r);
            }
            let m = cx.cpu.vector(rm, width)?;
            let by = simd::splat(lane, u64::from(imm).wrapping_neg());
            let r = if signed { simd::srshl(lane, m, by) } else { simd::urshl(lane, m, by) };
            cx.cpu.set_vector(rd, width, r.ok_or(Leave::Unmade)?)
        }
        Neon::Shift(direction) => {
            let r = cx.cpu.bits(rm, width)?.map(form, read, |v| match direction {
                Direction::Right => shifted_right(v, imm),
                Direction::Left => shifted_left(v, imm),
            });
            cx.cpu.set_bits(rd, width, r)
        }
        // Shift right and add into what the destination holds.
        Neon::ShiftRightAccumulate(rounding) => {
            if rounding == Rounding::Round && (imm == 0 || imm > 64) {
                return Err(Leave::Unmade);
            }
            let (d, m) = (cx.cpu.bits(rd, width)?, cx.cpu.bits(rm, width)?);
            let each = d.lanes(lanes, lane.unsigned()).zip(m.lanes(lanes, read));
            let r = each.map(|(acc, v)| {
                acc + match rounding {
                    Rounding::Round => rounded_right(v, imm),
                    Rounding::Truncate => shifted_right(v, imm),
                }
            });
            cx.cpu.set_bits(rd, width, Bits::collect(lane, r))
        }
        // Shift and insert: the bits the shift vacates keep what the destination held.
        Neon::ShiftInsert(direction) => {
            let bits = lane.bits();
            if imm > bits || (direction == Direction::Left && imm == bits) {
                return Err(Leave::Unmade);
            }
            let whole = Wrapping(i128::from(lane.mask()));
            let (d, m) = (cx.cpu.bits(rd, width)?, cx.cpu.bits(rm, width)?);
            let r = d.zip(m, lanes, lane.unsigned(), |old, v| {
                let (shifted, moved) = match direction {
                    Direction::Left => (shifted_left(v, imm), shifted_left(whole, imm)),
                    Direction::Right => (shifted_right(v, imm), shifted_right(whole, imm)),
                };
                (shifted & moved) | (old & !moved)
            });
            cx.cpu.set_bits(rd, width, r)
        }
        // A left shift clamped to the destination's range; `shift_amt` says which ends.
        Neon::SaturatingShiftLeft => {
            let ends = Ends::of(u32::from(rec.shift_amt))?;
            let (from, to) = (Read { lane, signed: ends.source_signed() }, Read { lane, signed: ends.result_signed() });
            let clamped = Cell::new(false);
            let r = cx
                .cpu
                .bits(rm, width)?
                .map(form, from, |v| to.saturate_noting(shifted_left_to_clamp(v, imm), &clamped));
            saturated(cx, &clamped);
            cx.cpu.set_bits(rd, width, r)
        }
        // By a register: each lane by the signed low byte of the same lane of the other
        // operand, left, or right when that is negative.
        Neon::ShiftByRegister(how) => {
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            let each = n.lanes(lanes, read).zip(m.lanes(lanes, lane.unsigned()));
            let clamped = Cell::new(false);
            let r = each.map(|(v, count)| {
                let count = count_of(count);
                let by = count.unsigned_abs();
                match (how, count >= 0) {
                    (ByRegister::Saturating | ByRegister::SaturatingRounding, true) => {
                        read.saturate_noting(shifted_left_to_clamp(v, by), &clamped)
                    }
                    (ByRegister::Plain | ByRegister::Rounding, true) => shifted_left(v, by),
                    // Past the lane and its half, a rounded lane is nought whatever its sign.
                    (ByRegister::Rounding | ByRegister::SaturatingRounding, false) if by > 64 => Wrapping(0),
                    // Rounded right, a lane holds what it was shifted to, and is clamped to nothing.
                    (ByRegister::Rounding | ByRegister::SaturatingRounding, false) => rounded_right(v, by),
                    (ByRegister::Plain | ByRegister::Saturating, false) => shifted_right(v, by),
                }
            });
            let r = Bits::collect(lane, r);
            saturated(cx, &clamped);
            cx.cpu.set_bits(rd, width, r)
        }

        // ---- narrowing: a Q register of lanes twice as wide into a D register ----
        // Round, then clamp, in that order: clamping first would pin every value that is merely
        // wide before the shift makes it fit. Unshifted, it is the same by nothing, and its
        // ends are in `imm`.
        Neon::SaturatingNarrow(shifted) => {
            let wide = lane.doubled().ok_or(Leave::Unmade)?;
            let (ends, by) = match (shifted, imm) {
                (Shifted::No, 1) => (Ends::Unsigned, 0),
                (Shifted::No, 2) => (Ends::SignedToUnsigned, 0),
                (Shifted::No, _) => (Ends::Signed, 0),
                (Shifted::Yes, by) if by == 0 || by > wide.bits() => return Err(Leave::Unmade),
                (Shifted::Yes, by) => (Ends::of(u32::from(rec.shift_amt))?, by),
            };
            let m = cx.cpu.vector(rm, Width::Q)?;
            let count = simd::splat(wide, u64::from(by).wrapping_neg());
            let rounded = if ends.source_signed() { simd::srshl(wide, m, count) } else { simd::urshl(wide, m, count) };
            let rounded = rounded.ok_or(Leave::Unmade)?;
            let r = match ends {
                Ends::Signed => simd::sqxtn(lane, rounded),
                Ends::Unsigned => simd::uqxtn(lane, rounded),
                Ends::SignedToUnsigned => simd::sqxtun(lane, rounded),
            };
            cx.cpu.set_vector(rd, Width::D, r.ok_or(Leave::Unmade)?)
        }
        Neon::SaturatingShiftNarrow => {
            let ends = Ends::of(u32::from(rec.shift_amt))?;
            let wide = lane.doubled().ok_or(Leave::Unmade)?;
            if imm > wide.bits() {
                return Err(Leave::Unmade);
            }
            let (from, to) =
                (Read { lane: wide, signed: ends.source_signed() }, Read { lane, signed: ends.result_signed() });
            let m = cx.cpu.bits(rm, Width::Q)?;
            let clamped = Cell::new(false);
            let r = Bits::collect(
                lane,
                m.lanes(lanes_in_d, from).map(|v| to.saturate_noting(shifted_right(v, imm), &clamped)),
            );
            saturated(cx, &clamped);
            cx.cpu.set_d(rd, r.low());
            Ok(())
        }
        // The ones that cut instead of clamping. Only the rounded one reads a sign: a cut keeps
        // the low half whatever is above it.
        Neon::Narrow(narrow) => {
            let wide = lane.doubled().ok_or(Leave::Unmade)?;
            if narrow != Narrow::Move && imm > wide.bits() {
                return Err(Leave::Unmade);
            }
            let from = Read { lane: wide, signed: signed && narrow == Narrow::RoundingShift };
            // The rounded one is the host's rounding shift of the wide lanes, by the amount
            // negated, which rounds with every bit it needs, and the host's narrowing cut: two
            // instructions, signed where the record reads the lanes so.
            if narrow == Narrow::RoundingShift {
                let m = cx.cpu.vector(rm, Width::Q)?;
                let by = if mutated::<CHECK>(cx, Mutation::VnRshrnAmount) { 0 } else { imm };
                let count = simd::splat(wide, u64::from(by).wrapping_neg());
                let rounded = if from.signed { simd::srshl(wide, m, count) } else { simd::urshl(wide, m, count) };
                let r = simd::xtn(lane, rounded.ok_or(Leave::Unmade)?).ok_or(Leave::Unmade)?;
                return cx.cpu.set_vector(rd, Width::D, r);
            }
            let wrong_half = mutated::<CHECK>(cx, Mutation::VnNarrowHalf);
            let m = cx.cpu.bits(rm, Width::Q)?;
            let r = m.lanes(lanes_in_d, from).map(|v| match narrow {
                Narrow::Move if wrong_half => shifted_right(v, lane.bits()),
                Narrow::Move => v,
                Narrow::Shift => shifted_right(v, imm),
                Narrow::RoundingShift => rounded_right(v, imm),
            });
            cx.cpu.set_d(rd, Bits::collect(lane, r).low());
            Ok(())
        }
        // The high half of each wide sum or difference. Bit 0 of `imm` subtracts and bit 1 adds
        // half a unit of the result first.
        Neon::HighHalf => {
            let wide = lane.doubled().ok_or(Leave::Unmade)?;
            let (n, m) = (cx.cpu.bits(rn, Width::Q)?, cx.cpu.bits(rm, Width::Q)?);
            let half =
                if imm & 2 != 0 { Wrapping(1i128.wrapping_shl(lane.bits().wrapping_sub(1))) } else { Wrapping(0) };
            let raw = wide.unsigned();
            let r = n.lanes(lanes_in_d, raw).zip(m.lanes(lanes_in_d, raw)).map(|(a, b)| {
                // Cut to the wide lane before the high half is taken, as the lane itself would be.
                let exact = if imm & 1 != 0 { a - b } else { a + b } + half;
                shifted_right(Wrapping(i128::from(exact.0 as u64 & wide.mask())), lane.bits())
            });
            cx.cpu.set_d(rd, Bits::collect(lane, r).low());
            Ok(())
        }

        // ---- widening: D registers of lanes into a Q register of lanes twice as wide ----
        // The host's widening multiplies, plain and accumulating, by a register or by one lane.
        Neon::MultiplyLong(into) => {
            let n = cx.cpu.vector(rn, Width::D)?;
            let m = if by_lane {
                simd::splat(lane, scalar::<CHECK>(cx, rec, lane)?)
            } else {
                cx.cpu.vector(rm, Width::D)?
            };
            let r = match (into, signed) {
                (Into::Fresh, true) => simd::smull(lane, n, m),
                (Into::Fresh, false) => simd::umull(lane, n, m),
                (Into::Added, true) => simd::smlal(lane, cx.cpu.vector(rd, Width::Q)?, n, m),
                (Into::Added, false) => simd::umlal(lane, cx.cpu.vector(rd, Width::Q)?, n, m),
                (Into::Subtracted, true) => simd::smlsl(lane, cx.cpu.vector(rd, Width::Q)?, n, m),
                (Into::Subtracted, false) => simd::umlsl(lane, cx.cpu.vector(rd, Width::Q)?, n, m),
            };
            cx.cpu.set_vector(rd, Width::Q, r.ok_or(Leave::Unmade)?)
        }
        // Every lane is read before any is written: the destination is the pair its own sources
        // live in whenever a compiler can arrange it.
        Neon::Long(long) => {
            let wide = read.doubled().ok_or(Leave::Unmade)?;
            // The widening add is the host's own: each lane widened with the sign the record
            // reads it with, and the sum, which a lane twice as wide always holds.
            if long == Long::Add {
                let (n, m) = (cx.cpu.vector(rn, Width::D)?, cx.cpu.vector(rm, Width::D)?);
                let signed = read.signed != mutated::<CHECK>(cx, Mutation::VnWidenSign);
                let r = if signed { simd::saddl(lane, n, m) } else { simd::uaddl(lane, n, m) };
                return cx.cpu.set_vector(rd, Width::Q, r.ok_or(Leave::Unmade)?);
            }
            let doubling =
                matches!(long, Long::DoublingMultiply | Long::DoublingMultiplyAdded | Long::DoublingMultiplySubtracted);
            // The saturating doubling multiplies are signed whatever the record says.
            let (read, wide) = if doubling { (lane.signed(), wide.lane.signed()) } else { (read, wide) };
            let n = cx.cpu.bits(rn, Width::D)?;
            let m = if doubling && by_lane {
                Bits(u128::from(lane.spread(scalar::<CHECK>(cx, rec, lane)?)))
            } else {
                cx.cpu.bits(rm, Width::D)?
            };
            let d = cx.cpu.bits(rd, Width::Q)?;
            let each = n.lanes(lanes_in_d, read).zip(m.lanes(lanes_in_d, read)).zip(0u32..);
            let clamped = Cell::new(false);
            let r = each.map(|((a, b), i)| {
                // Twice the product, clamped to the wide lane; the two that accumulate add it to
                // the destination or take it from it with a clamp of its own. Either clamp sets
                // QC, and only a doubling one clamps.
                let twice = if doubling { wide.saturate_noting(Wrapping(2) * a * b, &clamped) } else { Wrapping(0) };
                match long {
                    Long::Add => a + b,
                    Long::Sub => a - b,
                    Long::Difference => Wrapping((a - b).0.wrapping_abs()),
                    Long::DifferenceAccumulated => d.lane(i, wide.lane.unsigned()) + Wrapping((a - b).0.wrapping_abs()),
                    Long::DoublingMultiply => twice,
                    Long::DoublingMultiplyAdded => wide.saturate_noting(d.lane(i, wide) + twice, &clamped),
                    Long::DoublingMultiplySubtracted => wide.saturate_noting(d.lane(i, wide) - twice, &clamped),
                }
            });
            let r = Bits::collect(wide.lane, r);
            saturated(cx, &clamped);
            cx.cpu.set_bits(rd, Width::Q, r)
        }
        // A wide operand and a narrow one widened.
        Neon::Wide(add_sub) => {
            let narrow = Read { lane: lane.halved().ok_or(Leave::Unmade)?, signed };
            // The sum is the host's: the narrow lanes widened with their sign and added, cut to
            // the wide lane as the lane itself would be.
            if add_sub == AddSub::Add {
                let (n, m) = (cx.cpu.vector(rn, width)?, cx.cpu.vector(rm, Width::D)?);
                let signed = signed != mutated::<CHECK>(cx, Mutation::VnWidenSign);
                let r = if signed { simd::saddw(lane, n, m) } else { simd::uaddw(lane, n, m) };
                return cx.cpu.set_vector(rd, width, r.ok_or(Leave::Unmade)?);
            }
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, Width::D)?);
            let each = n.lanes(lanes, lane.unsigned()).zip(m.lanes(lanes, narrow));
            let r = each.map(|(a, b)| match add_sub {
                AddSub::Add => a + b,
                AddSub::Sub => a - b,
            });
            cx.cpu.set_bits(rd, width, Bits::collect(lane, r))
        }
        // A widening move is a widening shift by nothing.
        Neon::Lengthen(shifted) => {
            let wide = lane.doubled().ok_or(Leave::Unmade)?;
            let by = match shifted {
                Shifted::Yes => imm,
                Shifted::No => 0,
            };
            let m = cx.cpu.bits(rm, Width::D)?;
            let r = Bits::collect(wide, m.lanes(lanes_in_d, read).map(|v| shifted_left(v, by)));
            cx.cpu.set_bits(rd, Width::Q, r)
        }
        // Adjacent lanes summed into lanes twice as wide, inside the same register.
        Neon::PairwiseLong(accumulate) => {
            let wide = lane.doubled().ok_or(Leave::Unmade)?;
            let (d, m) = (cx.cpu.bits(rd, width)?, cx.cpu.bits(rm, width)?);
            let r = (0..lanes >> 1).map(|i| {
                let sum = m.lane(i.wrapping_mul(2), read) + m.lane(i.wrapping_mul(2) | 1, read);
                match accumulate {
                    Accumulate::Yes => sum + d.lane(i, wide.unsigned()),
                    Accumulate::No => sum,
                }
            });
            cx.cpu.set_bits(rd, width, Bits::collect(wide, r))
        }

        // ---- singles: estimates, steps and conversions ----
        Neon::Estimate(of) => {
            let m = cx.cpu.bits(rm, width)?;
            // The flags each lane raises are the host's estimate's of the same single, under the
            // standard value as the guest's are: where FPSCR's flags are FPSR's.
            // Words with the point above their top bit, VRECPE.U32 and VRSQRTE.U32, raise none.
            let flags = fp_mode::on() && kind == Kind::Float;
            let words = match kind {
                Kind::Float => false,
                Kind::Unsigned if lane == Lane::W => true,
                Kind::Int | Kind::Signed | Kind::Unsigned => return Err(Leave::Unmade),
            };
            let r = m.map(form, Lane::W.unsigned(), |a| {
                let a = a.0 as u32;
                if flags {
                    match of {
                        Reciprocal::Plain => floating_point::raise_reciprocal_estimate(f32::from_bits(a)),
                        Reciprocal::Root => floating_point::raise_root_estimate(f32::from_bits(a)),
                    }
                }
                Wrapping(i128::from(match (of, words) {
                    (Reciprocal::Plain, false) => reciprocal_estimate::<CHECK>(cx, a),
                    (Reciprocal::Root, false) => reciprocal_root_estimate(a),
                    (Reciprocal::Plain, true) => unsigned_reciprocal_estimate(a),
                    (Reciprocal::Root, true) => unsigned_reciprocal_root_estimate(a),
                }))
            });
            cx.cpu.set_bits(rd, width, r)
        }
        Neon::Step(of) => {
            let (n, m) = (cx.cpu.bits(rn, width)?, cx.cpu.bits(rm, width)?);
            let r = n.zip(m, Lane::W.lanes_in(width.bits()), Lane::W.unsigned(), |a, b| {
                let (x, y) = (single(a), single(b));
                lane_of(match of {
                    Reciprocal::Plain => reciprocal_step(x, y),
                    Reciprocal::Root => reciprocal_root_step(x, y),
                })
            });
            cx.cpu.set_bits(rd, width, r)
        }
        // Between singles and words, which the host converts as ARM does: toward nought,
        // saturated, a NaN nought; and to the nearest single.
        Neon::Convert => {
            let m = cx.cpu.vector(rm, width)?;
            let r = match (FpKind::source(rec.extra), FpKind::result(rec.extra)) {
                (FpKind::F32, FpKind::S32) => simd::fcvtzs(m),
                (FpKind::F32, FpKind::U32) => simd::fcvtzu(m),
                (FpKind::S32, FpKind::F32) => simd::scvtf(m),
                (FpKind::U32, FpKind::F32) => simd::ucvtf(m),
                not_a_vector_conversion!() => return Err(Leave::Unmade),
            };
            cx.cpu.set_vector(rd, width, r)
        }
        // The same with `imm` fraction bits on the integer side: a scale by a power of two,
        // applied in double so that there is one rounding and not two.
        Neon::ConvertFixed => {
            let scale = 1u64.checked_shl(imm).ok_or(Leave::Unmade)? as f64;
            let m = cx.cpu.bits(rm, width)?;
            let singles = Lane::W.unsigned();
            let fixed = |a: Num| floating_point::mul64(floating_point::widen(single(a)), scale);
            let r = match (FpKind::source(rec.extra), FpKind::result(rec.extra)) {
                (FpKind::F32, FpKind::S32) => m.map(form, singles, |a| Wrapping(i128::from(fixed(a) as i32))),
                (FpKind::F32, FpKind::U32) => m.map(form, singles, |a| Wrapping(i128::from(fixed(a) as u32))),
                (FpKind::S32, FpKind::F32) => m.map(form, singles, |a| {
                    lane_of(floating_point::narrow(floating_point::div64(f64::from(a.0 as u32 as i32), scale)))
                }),
                (FpKind::U32, FpKind::F32) => m.map(form, singles, |a| {
                    lane_of(floating_point::narrow(floating_point::div64(f64::from(a.0 as u32), scale)))
                }),
                not_a_vector_conversion!() => return Err(Leave::Unmade),
            };
            cx.cpu.set_bits(rd, width, r)
        }
        // Half precision and single, four lanes either way, by the host's own conversion:
        // `imm` nought widens.
        Neon::ConvertHalf => {
            if imm == 0 {
                let m = Bits(u128::from(cx.cpu.d(rm)));
                let r = m.lanes(4, Lane::H.unsigned()).map(|h| lane_of(floating_point::half_to_single(h.0 as u16)));
                cx.cpu.set_bits(rd, Width::Q, Bits::collect(Lane::W, r))
            } else {
                let m = cx.cpu.bits(rm, Width::Q)?;
                let r = m
                    .lanes(4, Lane::W.unsigned())
                    .map(|s| Wrapping(i128::from(floating_point::single_to_half(single(s)))));
                cx.cpu.set_d(rd, Bits::collect(Lane::H, r).low());
                Ok(())
            }
        }

        // ---- loads and stores ----
        // Whole registers, one after another. A load reads everything before it writes any
        // register, so one that faults has changed nothing.
        Neon::Registers(transfer) => {
            if transfer == Transfer::Store && !stores_are_ours::<CHECK>(cx) {
                return Err(Leave::Host);
            }
            let base = cx.cpu.reg(rn);
            let count = u32::from(rec.shift_amt);
            if imm > 31 {
                return Err(Leave::Unmade);
            }
            // A list that runs off d31 wraps, and so does a transfer past the top of the space;
            // either is moved a register at a time, and the registers a faulting load has
            // already read are then written.
            let together = imm.wrapping_add(count) <= 32 && base <= u32::MAX.wrapping_sub(count.wrapping_mul(8));
            if transfer == Transfer::Load && count != 0 {
                null_page(cx, base)?;
            }
            let registers = (0..count).map(|i| (imm.wrapping_add(i) as u8, base.wrapping_add(i.wrapping_mul(8))));
            match (transfer, together) {
                (Transfer::Load, true) => {
                    let mut held = [0u64; 32];
                    for ((_, addr), slot) in registers.clone().zip(&mut held) {
                        // SAFETY: `cx.base` is the window's base, by this function's contract.
                        *slot = unsafe { memory::ld64(cx.base, addr)? };
                    }
                    for ((r, _), v) in registers.zip(held) {
                        cx.cpu.set_d(r, v);
                    }
                }
                (Transfer::Load, false) => {
                    for (r, addr) in registers {
                        // SAFETY: as above.
                        let v = unsafe { memory::ld64(cx.base, addr)? };
                        cx.cpu.set_d(r, v);
                    }
                }
                (Transfer::Store, _) => {
                    for (r, addr) in registers {
                        let v = cx.cpu.d(r);
                        note_store::<CHECK>(cx, addr, 8, v);
                        // SAFETY: as above.
                        unsafe { memory::st64(cx.base, addr, v)? };
                    }
                }
            }
            write_back::<CHECK>(cx, rec, base, base.wrapping_add(count.wrapping_mul(8)));
            Ok(())
        }
        // One element, to or from one lane, or loaded and broadcast to every lane of every
        // register listed.
        Neon::Element(element) => {
            if element == Element::Store && !stores_are_ours::<CHECK>(cx) {
                return Err(Leave::Host);
            }
            let base = cx.cpu.reg(rn);
            // A 64-bit lane is the whole register, which is another instruction.
            let one_lane = || if lane == Lane::X { Err(Leave::Unmade) } else { lane_in_d(imm, lane) };
            // SAFETY: `cx.base` is the window's base, by this function's contract.
            unsafe {
                match element {
                    Element::LoadAndBroadcast => {
                        null_page(cx, base)?;
                        let v = lane.spread(load_element(cx, base, lane)?);
                        for i in 0..u32::from(rec.shift_amt) {
                            cx.cpu.set_d(imm.wrapping_add(i) as u8, v);
                        }
                    }
                    Element::Load => {
                        let index = one_lane()?;
                        // Asked once the record is known to be one, as a record no lowering
                        // makes is answered before anything is read.
                        null_page(cx, base)?;
                        let v = load_element(cx, base, lane)?;
                        let d = Bits(u128::from(cx.cpu.d(rd)));
                        cx.cpu.set_d(rd, d.with_lane(index, lane, v).low());
                    }
                    Element::Store => {
                        let index = one_lane()?;
                        let v = Bits(u128::from(cx.cpu.d(rd))).raw(index, lane);
                        store_element::<CHECK>(cx, base, lane, v)?;
                    }
                }
            }
            write_back::<CHECK>(cx, rec, base, base.wrapping_add(lane.bytes()));
            Ok(())
        }
        // Memory holds whole structures back to back, so consecutive elements go to different
        // registers.
        Neon::Structures(structures) => {
            let store = matches!(structures, Structures::Store | Structures::StoreLane);
            if store && !stores_are_ours::<CHECK>(cx) {
                return Err(Leave::Host);
            }
            let members = u32::from(rec.shift_type);
            let stride = u32::from(rec.rs);
            // All of each register: `imm` the first, and as many passes as the list has members
            // over. One lane, or one structure for every lane: `rd` the first and `imm` the lane.
            let (first, passes, elements, index) = match structures {
                Structures::Load | Structures::Store => {
                    (imm, u32::from(rec.shift_amt).checked_div(members).ok_or(Leave::Unmade)?, lanes_in_d, None)
                }
                Structures::LoadAndBroadcast => (u32::from(rd), 1, 1, None),
                Structures::LoadLane | Structures::StoreLane if lane == Lane::X => return Err(Leave::Unmade),
                Structures::LoadLane | Structures::StoreLane => (u32::from(rd), 1, 1, Some(lane_in_d(imm, lane)?)),
            };
            let base = cx.cpu.reg(rn);
            if !store && passes != 0 && elements != 0 && members != 0 {
                null_page(cx, base)?;
            }
            let mut addr = base;
            for pass in 0..passes {
                for element in 0..elements {
                    for member in 0..members {
                        let r = first.wrapping_add(member.wrapping_mul(stride)).wrapping_add(pass) as u8;
                        let at = index.unwrap_or(element);
                        let d = Bits(u128::from(cx.cpu.d(r)));
                        // SAFETY: `cx.base` is the window's base, by this function's contract.
                        unsafe {
                            match structures {
                                Structures::Store | Structures::StoreLane => {
                                    store_element::<CHECK>(cx, addr, lane, d.raw(at, lane))?;
                                }
                                Structures::Load | Structures::LoadLane => {
                                    let v = load_element(cx, addr, lane)?;
                                    cx.cpu.set_d(r, d.with_lane(at, lane, v).low());
                                }
                                Structures::LoadAndBroadcast => {
                                    let v = load_element(cx, addr, lane)?;
                                    cx.cpu.set_d(r, lane.spread(v));
                                }
                            }
                        }
                        addr = addr.wrapping_add(lane.bytes());
                    }
                }
            }
            write_back::<CHECK>(cx, rec, base, addr);
            Ok(())
        }
    }
}

// `Record::extra` of a conversion: the kinds in bits 1-2 (from) and 4-5 (to), `ios32::IrFpKind`.

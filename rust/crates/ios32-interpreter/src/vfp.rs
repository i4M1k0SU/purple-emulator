//! The scalar floating point.
//!
//! The loads, stores, moves and compares are answered in `execute`'s own match, as the C++
//! interpreter answered them in its switch and for its reason: a compiler writes scalar float code
//! as loads, stores and moves around the arithmetic, and each is a few host instructions. The
//! arithmetic, the conversions and the block moves are one function out of line ([`fp_scalar`]),
//! behind the test for a short vector.
//!
//! Where a NaN's payload or sign depends on which operand the host instruction was given first, the
//! order is the one the C++ was compiled to -- not the one its source reads as, and not ARM's --
//! because `tests/vfp_oracle.txt` is held to and that is what it records. See the `floating_point` module.

use ios32_ir::{Record, answers};

use crate::check::{Mutation, mutated, note_store};
use crate::execute::{Leave, Ran};
use crate::floating_point;
use crate::fp_mode;
use crate::fpwatch;
use crate::memory;
use crate::state::{Cpu, Interpreter};
use crate::transfer::{null_page, store32, stores_are_ours};

// `Record::extra` of a scalar floating-point record: `ios32::IrFpExtra`, and the kinds a conversion
// names in bits 1-2 (from) and 4-5 (to), `ios32::IrFpKind`.
pub(crate) const FP_DOUBLE: u8 = 1 << 0;
pub(crate) const FP_EXTRA_WORD: u8 = 1 << 1;
pub(crate) const FP_CMP_ZERO: u8 = 1 << 1;
/// `ios32::kFpCmpSignal`: VCMPE, which raises IOC for a quiet NaN too.
pub(crate) const FP_CMP_SIGNAL: u8 = 1 << 2;
pub(crate) const FP_CVT_FPSCR_ROUND: u8 = 1 << 7;
/// `ios32::FP_FIX_HALFWORD`: a VCVT_FIX whose fixed point is a halfword. The bit
/// [`FP_CVT_FPSCR_ROUND`] is, of another op.
pub(crate) const FP_FIX_HALFWORD: u8 = 1 << 7;
/// A VCVT_F16 of the top half of a single, VCVTT's: `ios32::VCVT_F16_TOP`.
pub(crate) const VCVT_F16_TOP: u8 = 1 << 1;

/// FPSCR's rounding mode, bits 22 and 23 of it, which VCVTR reads whatever FPCR says. Every other
/// instruction rounds by FPCR, which has the guest's mode while it runs (`fp_mode`).
#[derive(Clone, Copy)]
pub(crate) enum Rounding {
    Nearest,
    Up,
    Down,
    Zero,
}

impl Rounding {
    pub(crate) const fn of(fpscr: u32) -> Rounding {
        match (fpscr >> 22) & 3 {
            0 => Rounding::Nearest,
            1 => Rounding::Up,
            2 => Rounding::Down,
            3.. => Rounding::Zero,
        }
    }
}

/// What one side of a conversion is: `ios32::IrFpKind`, two bits of the record's `extra`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum FpKind {
    F32,
    F64,
    S32,
    U32,
}

impl FpKind {
    pub(crate) const fn of(bits: u8) -> FpKind {
        match bits & 3 {
            0 => FpKind::F32,
            1 => FpKind::F64,
            2 => FpKind::S32,
            // Three, which is all that two bits can be past two.
            3.. => FpKind::U32,
        }
    }

    /// What a conversion's record converts from: bits 1-2 of its `extra`.
    pub(crate) const fn source(extra: u8) -> FpKind {
        FpKind::of(extra >> 1)
    }

    /// And what it converts to: bits 4-5.
    pub(crate) const fn result(extra: u8) -> FpKind {
        FpKind::of(extra >> 4)
    }
}

/// The thirteen arithmetic instructions of scalar VFP.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum FloatArith {
    Add,
    Sub,
    Mul,
    Nmul,
    Div,
    Mla,
    Mls,
    Nmla,
    Nmls,
    Fma,
    Fms,
    Fnma,
    Fnms,
}

impl FloatArith {
    /// Whether the destination is an operand too: every form but the five of two operands.
    pub(crate) const fn accumulates(self) -> bool {
        match self {
            FloatArith::Add | FloatArith::Sub | FloatArith::Mul | FloatArith::Nmul | FloatArith::Div => false,
            FloatArith::Mla
            | FloatArith::Mls
            | FloatArith::Nmla
            | FloatArith::Nmls
            | FloatArith::Fma
            | FloatArith::Fms
            | FloatArith::Fnma
            | FloatArith::Fnms => true,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum FloatUnary {
    Neg,
    Abs,
    Sqrt,
}

/// A move into a VFP register: from another, or of an immediate.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum FloatMove {
    Register,
    Immediate,
}

/// A scalar VFP instruction of those that are not arms of `execute`'s own match: what its
/// record's opcode says it is, sorted where the opcode is read. One list and not families of
/// families, so that one dispatch reaches code compiled for the one instruction.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Vfp {
    /// VLDM.
    LoadBlock,
    /// VSTM.
    StoreBlock,
    /// VMOV_REG.
    MoveRegister,
    /// VMOV_IMM.
    MoveImmediate,
    /// VMSR.
    WriteFpscr,
    /// VADD and the twelve others, as [`FloatArith`] names them.
    Add,
    Sub,
    Mul,
    Nmul,
    Div,
    Mla,
    Mls,
    Nmla,
    Nmls,
    Fma,
    Fms,
    Fnma,
    Fnms,
    /// VNEG, VABS, VSQRT.
    Neg,
    Abs,
    Sqrt,
    /// VCVT.
    Convert,
    /// VCVT_FIX.
    ConvertFixed,
    /// VCVT_F16.
    ConvertHalf,
}

impl Vfp {
    /// Whether FPSCR's length makes the instruction several: the moves, the unary three and
    /// the arithmetic that is not fused. A conversion, a block move and a write of FPSCR are one
    /// whatever the length.
    pub(crate) const fn steps_under_a_length(self) -> bool {
        match self {
            Vfp::MoveRegister
            | Vfp::MoveImmediate
            | Vfp::Add
            | Vfp::Sub
            | Vfp::Mul
            | Vfp::Nmul
            | Vfp::Div
            | Vfp::Mla
            | Vfp::Mls
            | Vfp::Nmla
            | Vfp::Nmls
            | Vfp::Neg
            | Vfp::Abs
            | Vfp::Sqrt => true,
            Vfp::Fma
            | Vfp::Fms
            | Vfp::Fnma
            | Vfp::Fnms
            | Vfp::LoadBlock
            | Vfp::StoreBlock
            | Vfp::WriteFpscr
            | Vfp::Convert
            | Vfp::ConvertFixed
            | Vfp::ConvertHalf => false,
        }
    }
}

/// Whether FPSCR asks for short vectors: LEN or STRIDE is not nought.
#[inline(always)]
pub(crate) fn fp_vectors(cpu: &Cpu) -> bool {
    cpu.fpscr & 0x0037_0000 != 0
}

/// Whether a VFP instruction is to go the cold way round ([`fp_op_vector`]): FPSCR asks for
/// short vectors, or its mode is still to be put in the host's FPCR (`fp_mode::PENDING`). The
/// one test of FPSCR there was, of one bit more.
#[inline(always)]
pub(crate) fn fp_vectors_or_pending(cpu: &Cpu) -> bool {
    cpu.fpscr & (0x0037_0000 | fp_mode::PENDING) != 0
}

/// VLDR and VSTR.
#[inline(always)]
pub(crate) unsafe fn fp_load_store<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, load: bool) -> Ran {
    if !load && !stores_are_ours::<CHECK>(cx) {
        return Err(Leave::Host);
    }
    let flags = rec.flags;
    let addr = if flags.absolute() {
        rec.imm.wrapping_add(cx.slide)
    } else {
        let base = cx.cpu.reg(rec.rn);
        if flags.subtract() { base.wrapping_sub(rec.imm) } else { base.wrapping_add(rec.imm) }
    };
    let double = rec.extra & FP_DOUBLE != 0;
    if load {
        null_page(cx, addr)?;
    }
    let memory = cx.base;
    // SAFETY: `memory` is the window's base, by the contract of `execute`.
    unsafe {
        match (load, double) {
            (true, true) => {
                let v = memory::ld64(memory, addr)?;
                cx.cpu.set_d(rec.rd, v);
            }
            (true, false) => {
                let v = memory::ld32(memory, addr)?;
                cx.cpu.set_s(rec.rd, v);
            }
            (false, true) => {
                let v = cx.cpu.d(rec.rd);
                note_store::<CHECK>(cx, addr, 8, v);
                memory::st64(memory, addr, v)?;
            }
            (false, false) => {
                let v = cx.cpu.s(rec.rd);
                store32::<CHECK>(cx, addr, v)?;
            }
        }
    }
    Ok(())
}

/// The two moves between VFP registers, which FPSCR's length applies to.
#[inline(always)]
pub(crate) fn fp_move<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, from: FloatMove) {
    if from == FloatMove::Register {
        if rec.extra & FP_DOUBLE != 0 {
            let v = cx.cpu.d(rec.rm);
            cx.cpu.set_d(rec.rd, v);
        } else {
            let mut v = cx.cpu.s(rec.rm);
            // The sabotage: the single moved as a number, which quiets a signalling NaN.
            if mutated::<CHECK>(cx, Mutation::VmovQuiet) && v & 0x7F80_0000 == 0x7F80_0000 && v & 0x007F_FFFF != 0 {
                v |= 0x0040_0000;
            }
            cx.cpu.set_s(rec.rd, v);
        }
    } else if rec.extra & FP_DOUBLE != 0 {
        // The 8-bit VFP immediate only ever sets the top of the value, so the low word of a double
        // literal is nought by construction.
        cx.cpu.set_d(rec.rd, u64::from(rec.imm) << 32);
    } else {
        cx.cpu.set_s(rec.rd, rec.imm);
    }
}

/// VCMP and VCMPE, which differ in which NaNs raise an exception nobody here takes
/// and in nothing else.
#[inline(always)]
pub(crate) fn fp_compare<const CHECK: bool>(cx: &mut Interpreter, rec: &Record) {
    // A compare reads a denormal as nought under FZ and raises its flags: the guest's mode.
    fp_mode::live_if_pending(&mut cx.cpu.fpscr);
    let zero = rec.extra & FP_CMP_ZERO != 0;
    let (a, b) = if rec.extra & FP_DOUBLE != 0 {
        (cx.cpu.double(rec.rn), if zero { 0.0 } else { cx.cpu.double(rec.rm) })
    } else {
        (
            floating_point::widen(cx.cpu.single(rec.rn)),
            if zero { 0.0 } else { floating_point::widen(cx.cpu.single(rec.rm)) },
        )
    };
    // Unordered sets N=0 Z=0 C=1 V=1, which is what makes the "not equal or unordered" conditions
    // come out right.
    let (n, z, c, v) = match a.partial_cmp(&b) {
        None => {
            // VCMPE raises IOC for a quiet NaN too, as an iPhone 5's does; the compare above
            // raised it for a signalling one alone (`ios32_ir::answers`: execute()'s raised none).
            if rec.extra & FP_CMP_SIGNAL != 0 && answers::iphone() {
                floating_point::compare_signalling64(a, b);
            }
            (false, false, true, !mutated::<CHECK>(cx, Mutation::VcmpUnordered))
        }
        Some(core::cmp::Ordering::Equal) => (false, true, true, false),
        Some(core::cmp::Ordering::Less) => (true, false, false, false),
        Some(core::cmp::Ordering::Greater) => (false, false, true, false),
    };
    cx.cpu.set_fp_flags(n, z, c, v);
}

/// s0-s7 and d0-d3, the scalar bank. An instruction whose destination is in it is
/// scalar whatever FPSCR's length, and a second operand in it is one value for every element.
#[inline(always)]
pub(crate) fn fp_bank_zero(r: u8, double: bool) -> bool {
    if double { r < 4 } else { r < 8 }
}

/// The next register of a vector, which wraps inside its bank.
#[inline(always)]
pub(crate) fn fp_step<const CHECK: bool>(cx: &Interpreter, r: u8, stride: u32, double: bool) -> u8 {
    if r >= 32 {
        return r; // an operand this opcode does not use
    }
    if mutated::<CHECK>(cx, Mutation::VectorWrap) {
        return (u32::from(r).wrapping_add(stride) & 31) as u8;
    }
    let wrap: u8 = if double { 3 } else { 7 };
    (r & !wrap) | ((u32::from(r).wrapping_add(stride) as u8) & wrap)
}

/// One VFP data-processing instruction, which is up to eight of them when FPSCR has a
/// length or a stride set. The test is all that is here.
#[inline(always)]
pub(crate) unsafe fn fp_op<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, vfp: Vfp) -> Ran {
    // SAFETY: the caller's contract, handed on.
    unsafe {
        if fp_vectors_or_pending(&cx.cpu) {
            fp_op_vector::<CHECK>(cx, rec, vfp)
        } else {
            fp_scalar::<CHECK>(cx, rec, vfp)
        }
    }
}

/// The short-vector half of [`fp_op`], out of line and cold. Hand-written assembly of the VFP
/// era is all that reaches it -- and the first VFP instruction of a run, which puts the guest's
/// mode in the host's FPCR (`fp_mode::live`) and is then whatever it is. Any of them does, the
/// block moves and VMSR too: which of them answer under the mode is not asked.
#[cold]
#[inline(never)]
pub(crate) unsafe fn fp_op_vector<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, vfp: Vfp) -> Ran {
    fp_mode::live_if_pending(&mut cx.cpu.fpscr);
    let double = rec.extra & FP_DOUBLE != 0;
    if !fp_vectors(&cx.cpu) || !vfp.steps_under_a_length() || fp_bank_zero(rec.rd, double) {
        // SAFETY: the caller's contract, handed on.
        return unsafe { fp_scalar::<CHECK>(cx, rec, vfp) };
    }
    let count = ((cx.cpu.fpscr >> 16) & 7).wrapping_add(1);
    let stride: u32 = if (cx.cpu.fpscr >> 20) & 3 == 3 { 2 } else { 1 };
    // A second operand in the scalar bank does not advance: it is the same number for every
    // element.
    let m_fixed = fp_bank_zero(rec.rm, double);
    let mut e = *rec;
    let mut i = 0;
    while i < count {
        // SAFETY: as above. None of the instructions a length applies to touches memory.
        unsafe { fp_scalar::<CHECK>(cx, &e, vfp) }?;
        e.rd = fp_step::<CHECK>(cx, e.rd, stride, double);
        e.rn = fp_step::<CHECK>(cx, e.rn, stride, double);
        if !m_fixed {
            e.rm = fp_step::<CHECK>(cx, e.rm, stride, double);
        }
        i = i.wrapping_add(1);
    }
    Ok(())
}

/// The thirteen arithmetic instructions on singles. `a` is rn, `b` is rm and `d` what rd holds.
///
/// Each is ARMv7's pseudocode, and the host's instructions answer a NaN as it does -- a
/// signalling one before a quiet one, and the first operand's before the second's -- so the
/// operands are in its order: VNMUL is `-(a * b)`, the product's NaN negated with it; VMLA is
/// `d + p`, d's NaN first; VMLS `d + -p`, VNMLA `-d + -p` and VNMLS `-d + p`, each negation a
/// turn of the sign that a NaN takes too (FPNeg). An iPhone 5 answers so: VNMUL of the quiet NaNs
/// 0x7fc00001 and 0xffc00002 is 0xffc00001, and VMLA of a quiet NaN in d and the NaN of 0 * inf
/// is d's. Until 2026-12-18 they were in the C++'s order, the product's NaN first and unturned.
#[inline(always)]
pub(crate) fn fp_arith32<const CHECK: bool>(cx: &Interpreter, arith: FloatArith, a: f32, b: f32, d: f32) -> f32 {
    match arith {
        FloatArith::Add => {
            if mutated::<CHECK>(cx, Mutation::VaddOrder) {
                floating_point::add32(b, a)
            } else {
                floating_point::add32(a, b)
            }
        }
        FloatArith::Sub => floating_point::sub32(a, b),
        FloatArith::Mul => floating_point::mul32(a, b),
        FloatArith::Nmul if !answers::iphone() => floating_point::nmul32(b, a),
        FloatArith::Nmul => floating_point::nmul32(a, b),
        FloatArith::Div => floating_point::div32(a, b),
        // The product is rounded, and then the sum: two instructions, never one.
        // `d + p` is the iPhone's and `p + d` the records'; the mistake is the other of the two, so
        // that each of them is told it.
        FloatArith::Mla => {
            if mutated::<CHECK>(cx, Mutation::VmlaFused) {
                floating_point::madd32(a, b, d)
            } else if answers::iphone() != mutated::<CHECK>(cx, Mutation::VmlaOrder) {
                floating_point::add32(d, floating_point::mul32(a, b))
            } else {
                floating_point::add32(floating_point::mul32(a, b), d)
            }
        }
        // ARM's FPAdd(-d, -p) and FPAdd(-d, p): an exact cancellation comes out +0, where
        // -(d + p) would be -0.
        FloatArith::Nmla => {
            if mutated::<CHECK>(cx, Mutation::VnmlaSign) {
                f32::from_bits(floating_point::add32(floating_point::mul32(a, b), d).to_bits() ^ 0x8000_0000)
            } else if !answers::iphone() {
                floating_point::sub32(floating_point::nmul32(b, a), d)
            } else {
                floating_point::add32(negated32(d), floating_point::nmul32(a, b))
            }
        }
        FloatArith::Nmls if !answers::iphone() => floating_point::sub32(floating_point::mul32(a, b), d),
        FloatArith::Nmls => floating_point::add32(negated32(d), floating_point::mul32(a, b)),
        // VFPv4 rounds the product together with the sum.
        FloatArith::Fma => floating_point::madd32(a, b, d),
        FloatArith::Fms => floating_point::msub32(a, b, d),
        FloatArith::Fnma => floating_point::nmadd32(a, b, d),
        FloatArith::Fnms => floating_point::nmsub32(a, b, d),
        FloatArith::Mls if !answers::iphone() => floating_point::sub32(d, floating_point::mul32(a, b)),
        FloatArith::Mls => floating_point::add32(d, floating_point::nmul32(a, b)),
    }
}

/// ARM's FPNeg: the sign turned, a NaN's too, and no flag raised.
#[inline(always)]
fn negated32(v: f32) -> f32 {
    f32::from_bits(v.to_bits() ^ 0x8000_0000)
}

/// The same of a double.
#[inline(always)]
fn negated64(v: f64) -> f64 {
    f64::from_bits(v.to_bits() ^ 0x8000_0000_0000_0000)
}

/// The same on doubles, to the same orders.
#[inline(always)]
pub(crate) fn fp_arith64<const CHECK: bool>(cx: &Interpreter, arith: FloatArith, a: f64, b: f64, d: f64) -> f64 {
    match arith {
        FloatArith::Add => {
            if mutated::<CHECK>(cx, Mutation::VaddOrder) {
                floating_point::add64(b, a)
            } else {
                floating_point::add64(a, b)
            }
        }
        FloatArith::Sub => floating_point::sub64(a, b),
        FloatArith::Mul => floating_point::mul64(a, b),
        FloatArith::Nmul if !answers::iphone() => floating_point::nmul64(b, a),
        FloatArith::Nmul => floating_point::nmul64(a, b),
        FloatArith::Div => floating_point::div64(a, b),
        FloatArith::Mla => {
            if mutated::<CHECK>(cx, Mutation::VmlaFused) {
                floating_point::madd64(a, b, d)
            } else if answers::iphone() != mutated::<CHECK>(cx, Mutation::VmlaOrder) {
                floating_point::add64(d, floating_point::mul64(a, b))
            } else {
                floating_point::add64(floating_point::mul64(a, b), d)
            }
        }
        FloatArith::Nmla => {
            if mutated::<CHECK>(cx, Mutation::VnmlaSign) {
                f64::from_bits(floating_point::add64(floating_point::mul64(a, b), d).to_bits() ^ 0x8000_0000_0000_0000)
            } else if !answers::iphone() {
                floating_point::sub64(floating_point::nmul64(b, a), d)
            } else {
                floating_point::add64(negated64(d), floating_point::nmul64(a, b))
            }
        }
        FloatArith::Nmls if !answers::iphone() => floating_point::sub64(floating_point::mul64(a, b), d),
        FloatArith::Nmls => floating_point::add64(negated64(d), floating_point::mul64(a, b)),
        FloatArith::Fma => floating_point::madd64(a, b, d),
        FloatArith::Fms => floating_point::msub64(a, b, d),
        FloatArith::Fnma => floating_point::nmadd64(a, b, d),
        FloatArith::Fnms => floating_point::nmsub64(a, b, d),
        FloatArith::Mls if !answers::iphone() => floating_point::sub64(d, floating_point::mul64(a, b)),
        FloatArith::Mls => floating_point::add64(d, floating_point::nmul64(a, b)),
    }
}

/// A double to a 32-bit integer as ARM converts one: toward nought, saturated, and a NaN nought.
/// `as` is that conversion.
#[inline(always)]
pub(crate) fn fp_to_s32<const CHECK: bool>(cx: &Interpreter, v: f64) -> u32 {
    if mutated::<CHECK>(cx, Mutation::VcvtNan) && v.is_nan() {
        return 0x8000_0000;
    }
    v as i32 as u32
}

#[inline(always)]
pub(crate) fn fp_to_u32(v: f64) -> u32 {
    v as u32
}

/// The same by a rounding of FPSCR's: VCVTR.
#[inline(always)]
fn fp_to_s32_by<const CHECK: bool>(cx: &Interpreter, v: f64, mode: Rounding) -> u32 {
    if mutated::<CHECK>(cx, Mutation::VcvtNan) && v.is_nan() {
        return 0x8000_0000;
    }
    (match mode {
        Rounding::Nearest => floating_point::to_s32_nearest(v),
        Rounding::Up => floating_point::to_s32_up(v),
        Rounding::Down => floating_point::to_s32_down(v),
        Rounding::Zero => floating_point::to_s32_zero(v),
    }) as u32
}

#[inline(always)]
fn fp_to_u32_by(v: f64, mode: Rounding) -> u32 {
    match mode {
        Rounding::Nearest => floating_point::to_u32_nearest(v),
        Rounding::Up => floating_point::to_u32_up(v),
        Rounding::Down => floating_point::to_u32_down(v),
        Rounding::Zero => floating_point::to_u32_zero(v),
    }
}

/// One of the thirteen arithmetic instructions, on the registers a record names.
#[inline(always)]
pub(crate) fn arithmetic<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, arith: FloatArith) {
    let (rd, rn, rm) = (rec.rd, rec.rn, rec.rm);
    if rec.extra & FP_DOUBLE != 0 {
        let r = fp_arith64::<CHECK>(cx, arith, cx.cpu.double(rn), cx.cpu.double(rm), cx.cpu.double(rd));
        cx.cpu.set_d(rd, r.to_bits());
    } else {
        let (a, b, d) = (cx.cpu.single(rn), cx.cpu.single(rm), cx.cpu.single(rd));
        let r = fp_arith32::<CHECK>(cx, arith, a, b, d);
        // IOS32_FPWATCH: a single made out of range from operands in it is said, with the
        // accumulator where the instruction has one. One bit tested where no one is watching.
        if fpwatch::watching(cx) {
            fpwatch::scalar(cx, rec.opcode_number(), a, b, arith.accumulates().then_some(d), r);
        }
        cx.cpu.set_s(rd, r.to_bits());
    }
}

/// Negation, absolute value and the square root. The sign is a bit, turned or cleared whatever
/// the rest is; the root is the host's.
#[inline(always)]
pub(crate) fn unary(cx: &mut Interpreter, rec: &Record, unary: FloatUnary) {
    if rec.extra & FP_DOUBLE != 0 {
        let a = cx.cpu.d(rec.rm);
        let r = match unary {
            FloatUnary::Neg => a ^ 0x8000_0000_0000_0000,
            FloatUnary::Abs => a & !0x8000_0000_0000_0000,
            FloatUnary::Sqrt => floating_point::sqrt64(f64::from_bits(a)).to_bits(),
        };
        cx.cpu.set_d(rec.rd, r);
    } else {
        let a = cx.cpu.s(rec.rm);
        let r = match unary {
            FloatUnary::Neg => a ^ 0x8000_0000,
            FloatUnary::Abs => a & !0x8000_0000,
            FloatUnary::Sqrt => floating_point::sqrt32(f32::from_bits(a)).to_bits(),
        };
        cx.cpu.set_s(rec.rd, r);
    }
}

/// One scalar VFP instruction of those `execute` does not answer in its own match --
/// the block moves, the arithmetic, the conversions and the write of FPSCR -- and the two moves
/// between VFP registers when a length sends them here an element at a time.
#[inline(never)]
pub(crate) unsafe fn fp_scalar<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, vfp: Vfp) -> Ran {
    let double = rec.extra & FP_DOUBLE != 0;
    let (rd, rn, rm) = (rec.rd, rec.rn, rec.rm);
    match vfp {
        Vfp::LoadBlock | Vfp::StoreBlock => {
            let load = vfp == Vfp::LoadBlock;
            if !load && !stores_are_ours::<CHECK>(cx) {
                return Err(Leave::Host);
            }
            let count = u32::from(rec.shift_amt);
            let width: u32 = if double { 8 } else { 4 };
            let base = cx.cpu.reg(rn);
            // The deprecated forms step one word further than they transfer; the registers moved
            // are the same, so only the block's extent and the writeback change.
            let extra_word = rec.extra & FP_EXTRA_WORD != 0 && !mutated::<CHECK>(cx, Mutation::FldmxWord);
            let span = count.wrapping_mul(width).wrapping_add(if extra_word { 4 } else { 0 });
            // Decrement-before is the only descending form VFP has.
            let down = rec.flags.subtract();
            let mut addr = if down { base.wrapping_sub(span) } else { base };
            // The null page's question, of the first register's, which is the lowest.
            if load && count != 0 {
                null_page(cx, addr)?;
            }
            let memory = cx.base;
            let mut i = 0u32;
            while i < count {
                let r = (rec.imm.wrapping_add(i) as u8) & 31;
                // SAFETY: `memory` is the window's base, by the contract of `execute`.
                unsafe {
                    match (load, double) {
                        (true, true) => {
                            let v = memory::ld64(memory, addr)?;
                            cx.cpu.set_d(r, v);
                        }
                        (true, false) => {
                            let v = memory::ld32(memory, addr)?;
                            cx.cpu.set_s(r, v);
                        }
                        (false, true) => {
                            let v = cx.cpu.d(r);
                            note_store::<CHECK>(cx, addr, 8, v);
                            memory::st64(memory, addr, v)?;
                        }
                        (false, false) => {
                            let v = cx.cpu.s(r);
                            store32::<CHECK>(cx, addr, v)?;
                        }
                    }
                }
                addr = addr.wrapping_add(width);
                i = i.wrapping_add(1);
            }
            if rec.flags.writeback() {
                cx.cpu.set_reg(rn, if down { base.wrapping_sub(span) } else { base.wrapping_add(span) });
            }
        }
        Vfp::MoveRegister => fp_move::<CHECK>(cx, rec, FloatMove::Register),
        Vfp::MoveImmediate => fp_move::<CHECK>(cx, rec, FloatMove::Immediate),
        Vfp::WriteFpscr => {
            let v = cx.cpu.reg(rm);
            let old = cx.cpu.fpscr;
            cx.cpu.set_fpscr(v);
            // The mode is the host's FPCR's while the guest runs, from the next instruction on,
            // and the flags the thread's FPSR's.
            if fp_mode::on() {
                fp_mode::written(old, v);
            }
        }
        Vfp::Add => arithmetic::<CHECK>(cx, rec, FloatArith::Add),
        Vfp::Sub => arithmetic::<CHECK>(cx, rec, FloatArith::Sub),
        Vfp::Mul => arithmetic::<CHECK>(cx, rec, FloatArith::Mul),
        Vfp::Nmul => arithmetic::<CHECK>(cx, rec, FloatArith::Nmul),
        Vfp::Div => arithmetic::<CHECK>(cx, rec, FloatArith::Div),
        Vfp::Mla => arithmetic::<CHECK>(cx, rec, FloatArith::Mla),
        Vfp::Mls => arithmetic::<CHECK>(cx, rec, FloatArith::Mls),
        Vfp::Nmla => arithmetic::<CHECK>(cx, rec, FloatArith::Nmla),
        Vfp::Nmls => arithmetic::<CHECK>(cx, rec, FloatArith::Nmls),
        Vfp::Fma => arithmetic::<CHECK>(cx, rec, FloatArith::Fma),
        Vfp::Fms => arithmetic::<CHECK>(cx, rec, FloatArith::Fms),
        Vfp::Fnma => arithmetic::<CHECK>(cx, rec, FloatArith::Fnma),
        Vfp::Fnms => arithmetic::<CHECK>(cx, rec, FloatArith::Fnms),
        Vfp::Neg => unary(cx, rec, FloatUnary::Neg),
        Vfp::Abs => unary(cx, rec, FloatUnary::Abs),
        Vfp::Sqrt => unary(cx, rec, FloatUnary::Sqrt),
        Vfp::Convert => {
            let mut value = match FpKind::source(rec.extra) {
                FpKind::F32 => floating_point::widen(cx.cpu.single(rm)),
                FpKind::F64 => cx.cpu.double(rm),
                FpKind::S32 => f64::from(cx.cpu.s(rm) as i32),
                FpKind::U32 => f64::from(cx.cpu.s(rm)),
            };
            // VCVTR rounds by FPSCR's mode, which it reads whatever FPCR is: to an integer by the
            // host's conversion that rounds so, which raises the inexact flag as the guest's does.
            // A float result rounded by the mode is a record no lowering makes, and is the value
            // rounded first and then the conversion.
            let by_fpscr = rec.extra & FP_CVT_FPSCR_ROUND != 0;
            let mode = |cx: &Interpreter| {
                if mutated::<CHECK>(cx, Mutation::VcvtrMode) { Rounding::Nearest } else { Rounding::of(cx.cpu.fpscr) }
            };
            if by_fpscr && matches!(FpKind::result(rec.extra), FpKind::F32 | FpKind::F64) {
                value = match mode(cx) {
                    Rounding::Nearest => floating_point::round_nearest(value),
                    Rounding::Up => floating_point::round_up(value),
                    Rounding::Down => floating_point::round_down(value),
                    Rounding::Zero => floating_point::round_to_zero(value),
                };
            }
            match FpKind::result(rec.extra) {
                FpKind::F32 => cx.cpu.set_s(rd, floating_point::narrow(value).to_bits()),
                FpKind::F64 => cx.cpu.set_d(rd, value.to_bits()),
                FpKind::S32 => {
                    let v = if by_fpscr {
                        fp_to_s32_by::<CHECK>(cx, value, mode(cx))
                    } else {
                        fp_to_s32::<CHECK>(cx, value)
                    };
                    cx.cpu.set_s(rd, v);
                }
                FpKind::U32 => {
                    let v = if by_fpscr { fp_to_u32_by(value, mode(cx)) } else { fp_to_u32(value) };
                    cx.cpu.set_s(rd, v);
                }
            }
        }
        Vfp::ConvertFixed => {
            // `imm` fraction bits on the fixed side: a scale by a power of two folded into the
            // conversion and applied in double. The fixed side of a double's conversion is the D
            // register's low word, and a result written there is extended into the whole register.
            // A halfword's fixed point is the low half, and a result is extended from there.
            let scale = 1u64.wrapping_shl(rec.imm) as f64;
            let halfword = rec.extra & FP_FIX_HALFWORD != 0;
            // The float side is whichever is one; with a float on neither or on both, as no
            // lowering writes, the source decides.
            let to_fixed = match FpKind::source(rec.extra) {
                FpKind::F32 => Some(floating_point::widen(cx.cpu.single(rm))),
                FpKind::F64 => Some(cx.cpu.double(rm)),
                FpKind::S32 | FpKind::U32 => None,
            };
            let signed_result = FpKind::result(rec.extra) == FpKind::S32;
            let iphone = answers::iphone();
            if let Some(from) = to_fixed {
                // A value past any word's range, scaled, overflowed and raised OFC and IXC where
                // ARM's FPToFixed raises IOC alone, as the conversion does: past 2^40 it is
                // 2^40, which scales exactly and converts to the same saturated word. Read by its
                // bits, an infinity among them and a NaN not.
                const LIMIT: u64 = 0x4270_0000_0000_0000; // 2^40
                const INFINITY: u64 = 0x7FF0_0000_0000_0000;
                const SIGN64: u64 = 0x8000_0000_0000_0000;
                let magnitude = from.to_bits() & !SIGN64;
                let from = if iphone && magnitude > LIMIT && magnitude <= INFINITY {
                    f64::from_bits((from.to_bits() & SIGN64) | LIMIT)
                } else {
                    from
                };
                let x = floating_point::mul64(from, scale);
                let out = if halfword {
                    fp_to_halfword::<CHECK>(cx, x, signed_result)
                } else if signed_result {
                    fp_to_s32::<CHECK>(cx, x)
                } else {
                    fp_to_u32(x)
                };
                if double {
                    let signed = signed_result && !mutated::<CHECK>(cx, Mutation::FixExtend);
                    let wide = if signed { i64::from(out as i32) as u64 } else { u64::from(out) };
                    cx.cpu.set_d(rd, wide);
                } else {
                    cx.cpu.set_s(rd, out);
                }
            } else {
                let raw = if double { cx.cpu.d(rm) as u32 } else { cx.cpu.s(rm) };
                let signed = FpKind::source(rec.extra) == FpKind::S32;
                let whole = match (halfword, signed) {
                    (false, true) => f64::from(raw as i32),
                    (false, false) => f64::from(raw),
                    (true, true) => f64::from(raw as u16 as i16),
                    (true, false) => f64::from(raw as u16),
                };
                let v = floating_point::div64(whole, scale);
                if double {
                    cx.cpu.set_d(rd, v.to_bits());
                } else if iphone {
                    // ARM's FixedToFP rounds to nearest whatever FPSCR's mode is (an iPhone 5's
                    // VCVT.F32.S32 of 0x01000001 by one fraction bit under RP is 0x4b000000).
                    let host = fp_mode::fpcr();
                    let nearest = host & !u64::from(fp_mode::RMODE);
                    if nearest != host {
                        fp_mode::set_fpcr(nearest);
                    }
                    let single = floating_point::narrow(v);
                    if nearest != host {
                        fp_mode::set_fpcr(host);
                    }
                    cx.cpu.set_s(rd, single.to_bits());
                } else {
                    cx.cpu.set_s(rd, floating_point::narrow(v).to_bits());
                }
            }
        }
        // VCVTB and VCVTT: by the host's conversions, under the guest's mode -- its rounding, FZ
        // for a single's denormal, DN, and AHP, which the host's FPCR has where FPSCR has it -- and
        // with its flags. A half narrowed into one half of the single keeps the other.
        Vfp::ConvertHalf => {
            let shift = if rec.extra & VCVT_F16_TOP != 0 { 16 } else { 0 };
            if rec.imm == 0 {
                let half = (cx.cpu.s(rm) >> shift) as u16;
                cx.cpu.set_s(rd, floating_point::half_to_single(half).to_bits());
            } else {
                let half = u32::from(floating_point::single_to_half(cx.cpu.single(rm)));
                let kept = cx.cpu.s(rd) & !(0xFFFF_u32 << shift);
                cx.cpu.set_s(rd, kept | (half << shift));
            }
        }
    }
    Ok(())
}

/// A value already scaled by the fraction bits, to a halfword of fixed point as ARM's FPToFixed
/// makes one, toward nought, and sign- or zero-extended into the word, as VCVT.S16 and VCVT.U16
/// write it. A value whose whole part a halfword holds is the word's conversion of it, which
/// raises IXC where it was not whole; one that a halfword does not hold is the nearest end with
/// IOC alone, as the word's conversion of a value past a word's ends is; and a NaN is nought with
/// IOC, the word's conversion's.
fn fp_to_halfword<const CHECK: bool>(cx: &Interpreter, x: f64, signed: bool) -> u32 {
    let (low, high) = if signed { (-32_769.0, 32_768.0) } else { (-1.0, 65_536.0) };
    if x.is_nan() || (x > low && x < high) {
        return if signed { fp_to_s32::<CHECK>(cx, x) } else { fp_to_u32(x) };
    }
    floating_point::raise_invalid_conversion();
    match (signed, x > 0.0) {
        (true, true) => 0x7FFF,
        (true, false) => 0xFFFF_8000,
        (false, true) => 0xFFFF,
        (false, false) => 0,
    }
}

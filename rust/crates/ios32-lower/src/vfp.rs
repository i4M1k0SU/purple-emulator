//! The scalar floating point, lowered: what `lowerVfp` of the C++ lowering was.
//!
//! A stem names the forms below; each form says what operands it admits, which is all that
//! decides whether it is the one tried, and then reads them. Every refusal is the same refusal --
//! the instruction goes on to NEON's forms -- except where a form had written part of the record
//! first, which [`Left`] says.

use ios32_ir::{Flags, Op, answers};

use crate::Mutation;
use crate::capstone::{CoreReg, OperandKind, Reg, RegClass};
use crate::float::{
    Decoded, FP_CMP_SIGNAL, FP_CMP_ZERO, FP_CVT_FPSCR_ROUND, FP_DOUBLE, FP_EXTRA_WORD, FP_FIX_HALFWORD, FormRecord,
    FpKind, Left, Precision, Tried, VCVT_F16_TOP, class,
};
use crate::mnemonic::{Access, Datatype};
use crate::record::low_byte;

/// Where a block move's base is.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Base {
    /// `vpush` and `vpop`: the stack pointer, always written back.
    Stack,
    /// The first operand, written back when capstone says so.
    Register,
}

/// One of the block moves of the floating point's registers.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct List {
    pub access: Access,
    pub base: Base,
    /// Decrement-before: the base moves down first, so the lowest register lands at the lowest
    /// address of the new block.
    pub decrement: bool,
    /// The deprecated `fldmiax` and its three kin, which step the base one word further.
    pub extra_word: bool,
}

/// A way the scalar floating point's operands are read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Form {
    /// `vldr` and `vstr`: one register to or from `[rn, #imm]`.
    Transfer(Access),
    List(List),
    /// `vmov` between the two register files, within one, or from a constant.
    Move,
    /// `vcmp` and `vcmpe`.
    Compare {
        signalling: bool,
    },
    /// `vmrs`.
    StatusRead,
    /// `vmsr`.
    StatusWrite,
    /// `vcvt` and `vcvtr` between two registers.
    Convert {
        by_fpscr: bool,
    },
    /// `vcvt` to or from fixed point, with the fraction bits third.
    ConvertFixed,
    /// `vcvtb` and `vcvtt`: a single and a half in the bottom or the top half of a single.
    ConvertHalf {
        top: bool,
    },
    /// The arithmetic of three registers, and the multiply-accumulates.
    Arithmetic(Op),
    /// `vneg`, `vabs`, `vsqrt`.
    Unary(Op),
}

impl Form {
    /// The scalar forms a stem names, in the order they are tried. None for a stem that is
    /// NEON's alone, or no stem.
    pub fn named(stem: &[u8]) -> &'static [Form] {
        use Access::{Load, Store};
        const fn list(access: Access, base: Base, decrement: bool, extra_word: bool) -> Form {
            Form::List(List { access, base, decrement, extra_word })
        }
        match stem {
            b"vldr" => &[Form::Transfer(Load)],
            b"vstr" => &[Form::Transfer(Store)],
            b"vpush" => &const { [list(Store, Base::Stack, true, false)] },
            b"vpop" => &const { [list(Load, Base::Stack, false, false)] },
            // The bare `vldm` and `vstm` are the increment-after ones.
            b"vldm" | b"vldmia" => &const { [list(Load, Base::Register, false, false)] },
            b"vldmdb" => &const { [list(Load, Base::Register, true, false)] },
            b"vstm" | b"vstmia" => &const { [list(Store, Base::Register, false, false)] },
            b"vstmdb" => &const { [list(Store, Base::Register, true, false)] },
            // How a compiler of the era wrote a function's VFP prologue and epilogue.
            b"fldmiax" => &const { [list(Load, Base::Register, false, true)] },
            b"fldmdbx" => &const { [list(Load, Base::Register, true, true)] },
            b"fstmiax" => &const { [list(Store, Base::Register, false, true)] },
            b"fstmdbx" => &const { [list(Store, Base::Register, true, true)] },
            b"vmov" => &[Form::Move],
            b"vcmp" => &[Form::Compare { signalling: false }],
            b"vcmpe" => &[Form::Compare { signalling: true }],
            b"vmrs" => &[Form::StatusRead],
            b"vmsr" => &[Form::StatusWrite],
            b"vcvt" => &[Form::Convert { by_fpscr: false }, Form::ConvertFixed],
            b"vcvtr" => &[Form::Convert { by_fpscr: true }],
            b"vcvtb" => &[Form::ConvertHalf { top: false }],
            b"vcvtt" => &[Form::ConvertHalf { top: true }],
            b"vadd" => &[Form::Arithmetic(Op::Vadd)],
            b"vsub" => &[Form::Arithmetic(Op::Vsub)],
            b"vmul" => &[Form::Arithmetic(Op::Vmul)],
            b"vnmul" => &[Form::Arithmetic(Op::Vnmul)],
            b"vdiv" => &[Form::Arithmetic(Op::Vdiv)],
            b"vmla" => &[Form::Arithmetic(Op::Vmla)],
            b"vmls" => &[Form::Arithmetic(Op::Vmls)],
            b"vnmla" => &[Form::Arithmetic(Op::Vnmla)],
            b"vnmls" => &[Form::Arithmetic(Op::Vnmls)],
            b"vfma" => &[Form::Arithmetic(Op::Vfma)],
            b"vfms" => &[Form::Arithmetic(Op::Vfms)],
            b"vfnma" => &[Form::Arithmetic(Op::Vfnma)],
            b"vfnms" => &[Form::Arithmetic(Op::Vfnms)],
            b"vneg" => &[Form::Unary(Op::Vneg)],
            b"vabs" => &[Form::Unary(Op::Vabs)],
            b"vsqrt" => &[Form::Unary(Op::Vsqrt)],
            _ => &[],
        }
    }

    /// Whether the form is the one tried for these operands. A form that admits them decides:
    /// if it refuses, no later scalar form is asked.
    fn admits(self, v: &Decoded<'_>) -> bool {
        let n = v.count();
        let is = |at: usize, kind: fn(&OperandKind) -> bool| v.operand(at).is_some_and(|op| kind(&op.kind));
        match self {
            Form::Transfer(_) => n == 2 && is(1, |k| matches!(k, OperandKind::Mem(_))),
            Form::List(_) | Form::Move | Form::Compare { .. } | Form::StatusRead | Form::StatusWrite => true,
            Form::Convert { .. } => v.datatypes.count() == 2 && n == 2,
            Form::ConvertFixed => v.datatypes.count() == 2 && n == 3 && is(2, |k| matches!(k, OperandKind::Imm(_))),
            Form::ConvertHalf { .. } => v.datatypes.count() == 2 && n == 2,
            Form::Arithmetic(_) => n == 3,
            Form::Unary(_) => n == 2,
        }
    }

    fn lower(self, v: &Decoded<'_>) -> Tried {
        match self {
            Form::Transfer(access) => transfer(access, v),
            Form::List(list) => block(list, v),
            Form::Move => move_(v),
            Form::Compare { signalling } => compare(signalling, v).ok_or(Left::NOTHING),
            Form::StatusRead => Ok(status_read(v)),
            Form::StatusWrite => status_write(v).ok_or(Left::NOTHING),
            Form::Convert { by_fpscr } => convert(by_fpscr, v).ok_or(Left::NOTHING),
            Form::ConvertFixed => convert_fixed(v).ok_or(Left::NOTHING),
            Form::ConvertHalf { top } => convert_half(top, v).ok_or(Left::NOTHING),
            Form::Arithmetic(op) => arithmetic(op, v).ok_or(Left::NOTHING),
            Form::Unary(op) => unary(op, v).ok_or(Left::NOTHING),
        }
    }
}

/// The scalar forms of a stem, tried in order: the first that admits the operands decides.
pub fn lower(forms: &[Form], v: &Decoded<'_>) -> Tried {
    forms.iter().find(|form| form.admits(v)).map_or(Err(Left::NOTHING), |form| form.lower(v))
}

/// A single or a double, as a register of the scalar floating point: its number and precision.
fn scalar(c: RegClass) -> Option<(u8, Precision)> {
    match c {
        RegClass::Single(n) => Some((n, Precision::Single)),
        RegClass::Double(n) => Some((n, Precision::Double)),
        RegClass::Core(_) | RegClass::Quad(_) | RegClass::Other => None,
    }
}

/// `vldr d0, [r1, #-8]`, and off the pc a literal: the address folded in here.
fn transfer(access: Access, v: &Decoded<'_>) -> Tried {
    let [reg, address] = v.exactly().ok_or(Left::NOTHING)?;
    let (_, precision) = scalar(class(&reg)).ok_or(Left::NOTHING)?;
    let extra = precision.extra();
    let mem = address.as_mem().ok_or(Left::NOTHING)?;
    // The reference has written the opcode, the precision and the registers by now; a base that
    // is no core register, or an index, leaves the precision behind.
    let base = mem.base.core().ok_or(Left::extra(extra))?;
    if !mem.index.is_none() {
        return Err(Left::extra(extra));
    }
    let op = match access {
        Access::Load => Op::Vldr,
        Access::Store => Op::Vstr,
    };
    let mut record = FormRecord::new(op).extra(extra).rd(class(&reg)).rn(base).flag(Flags::PREINDEX);
    let (subtract, offset) = (mem.disp < 0, mem.disp.unsigned_abs());
    if base == CoreReg::PC {
        // A literal: the pc as a literal load reads it, aligned.
        let pc = v.at.pc_aligned();
        let address = if subtract { pc.wrapping_sub(offset) } else { pc.wrapping_add(offset) };
        record = record.imm(address).flag(Flags::ABSOLUTE);
    } else {
        record = record.imm(offset);
        if subtract {
            record = record.flag(Flags::SUBTRACT);
        }
    }
    Ok(record)
}

/// `vpush {d8-d15}`, `vldmia r0!, {s0-s3}`: a run of consecutive registers of one precision, the
/// first in `imm` and the count in `shift_amt`.
fn block(list: List, v: &Decoded<'_>) -> Tried {
    let listed = match list.base {
        Base::Stack => 0,
        Base::Register => 1,
    };
    let count = v.count().saturating_sub(listed);
    let mut registers = v.operands.iter().skip(listed).map(|op| scalar(class(&op)));
    let (first, precision) = registers.next().flatten().ok_or(Left::NOTHING)?;
    for (step, register) in (1usize..).zip(registers) {
        // Consecutive, of the same precision.
        let (n, p) = register.ok_or(Left::NOTHING)?;
        if p != precision || usize::from(n) != usize::from(first).saturating_add(step) {
            return Err(Left::NOTHING);
        }
    }
    let op = match list.access {
        Access::Load => Op::Vldm,
        Access::Store => Op::Vstm,
    };
    let word = if list.extra_word && v.mutation != Mutation::FldmxWord { FP_EXTRA_WORD } else { 0 };
    let extra = precision.extra() | word;
    // The count as the byte it is kept in.
    let count = low_byte(u32::try_from(count).unwrap_or(u32::MAX));
    let record = FormRecord::new(op).extra(extra).imm(u32::from(first)).shift_amt(count);
    let base = match list.base {
        Base::Stack => {
            let record = record.rn(CoreReg::SP).flag(Flags::WRITEBACK);
            return Ok(if list.decrement { record.flag(Flags::SUBTRACT) } else { record });
        }
        // Read as the reference reads it, without asking whether the operand is a register.
        Base::Register => v.operand(0).and_then(|op| Reg::from_number(op.word()).core()),
    };
    // By here the reference has written the opcode, the precision, the first and the count; a
    // base that is no core register leaves the last two of those that a refusal's record shows.
    let base = base.ok_or(Left { extra: Some(extra), shift_amt: Some(count), writeback: false })?;
    let mut record = record.rn(base);
    if v.writeback {
        record = record.flag(Flags::WRITEBACK);
    }
    if list.decrement {
        record = record.flag(Flags::SUBTRACT);
    }
    Ok(record)
}

/// `vmov`, in each of the shapes that cross between the files or stay in one. How many operands
/// there are and what the first is say which shape it can be, and the shape says what the others
/// must be; the reference asks the shapes in this order.
fn move_(v: &Decoded<'_>) -> Tried {
    use RegClass::{Core, Double, Other, Quad, Single};
    let class = |at: usize| v.operand(at).map_or(Other, |op| class(&op));
    let [first, second, third, fourth] = [class(0), class(1), class(2), class(3)];
    let record = match (v.count(), first) {
        // Two cores to two consecutive singles and back: how a 64-bit value crosses between the
        // files where the doubles may not be touched.
        (4, Single(s0)) => {
            let (Single(s1), Core(r0), Core(r1)) = (second, third, fourth) else { return Err(Left::NOTHING) };
            if u16::from(s1) != u16::from(s0).saturating_add(1) {
                return Err(Left::NOTHING);
            }
            FormRecord::new(Op::VmovCoresToSs).rd(first).rn(r0).rm(r1)
        }
        (4, Core(r0)) => {
            let (Core(r1), Single(s0), Single(s1)) = (second, third, fourth) else { return Err(Left::NOTHING) };
            if u16::from(s1) != u16::from(s0).saturating_add(1) {
                return Err(Left::NOTHING);
            }
            FormRecord::new(Op::VmovSsToCores).rd(r0).rs(r1).rm(third)
        }
        // Two cores to a double and back.
        (3, Core(r0)) => {
            let (Core(r1), Double(_)) = (second, third) else { return Err(Left::NOTHING) };
            FormRecord::new(Op::VmovDToCores).rd(r0).rs(r1).rm(third)
        }
        (3, Double(_)) => {
            let (Core(r0), Core(r1)) = (second, third) else { return Err(Left::NOTHING) };
            FormRecord::new(Op::VmovCoresToD).rd(first).rn(r0).rm(r1)
        }
        // A single to a core register and back. Any other two are a move within the file or from
        // a constant, which says for itself what it takes.
        (2, Core(r)) => match second {
            Single(_) => FormRecord::new(Op::VmovSToCore).rd(r).rm(second),
            Core(_) | Double(_) | Quad(_) | Other => return within_or_constant(first, second, v),
        },
        (2, Single(_)) => match second {
            Core(r) => FormRecord::new(Op::VmovCoreToS).rd(first).rm(r),
            Single(_) | Double(_) | Quad(_) | Other => return within_or_constant(first, second, v),
        },
        (2, Double(_) | Quad(_) | Other) => return within_or_constant(first, second, v),
        // No shape of three or four begins with any other register.
        (3, Single(_) | Quad(_) | Other) | (4, Double(_) | Quad(_) | Other) => return Err(Left::NOTHING),
        // And no shape has another number of operands, whatever they are.
        (0 | 1 | 5.., _) => return Err(Left::NOTHING),
    };
    Ok(record)
}

/// `vmov` from one register of the file to another of the same precision, or from a constant.
fn within_or_constant(to: RegClass, from: RegClass, v: &Decoded<'_>) -> Tried {
    let (_, precision) = scalar(to).ok_or(Left::NOTHING)?;
    let doubles = v.datatypes.has(Datatype::F64);
    if scalar(from).is_some_and(|(_, p)| p == precision) {
        // `.f32` or `.i32` on doubles is the vector form.
        if precision == Precision::Double && !doubles && v.datatypes.count() != 0 {
            return Err(Left::NOTHING);
        }
        return Ok(FormRecord::new(Op::VmovReg).extra(precision.extra()).rd(to).rm(from));
    }
    let Some(OperandKind::Fp(value)) = v.operand(1).map(|op| op.kind) else { return Err(Left::NOTHING) };
    if precision == Precision::Double && !doubles {
        // A vector immediate.
        return Err(Left::NOTHING);
    }
    let record = FormRecord::new(Op::VmovImm).rd(to);
    if doubles {
        // The eight-bit immediate expands into the top of the double, so its low word is nought
        // and the high word is all a record carries. The reference has written the opcode, the
        // precision and the register before it looks.
        let [low, high] = [value.to_bits() as u32, (value.to_bits() >> 32) as u32];
        if low != 0 {
            return Err(Left::extra(FP_DOUBLE));
        }
        Ok(record.extra(FP_DOUBLE).imm(high))
    } else {
        Ok(record.imm((value as f32).to_bits()))
    }
}

/// `vcmp.f64 d0, d1` and `vcmpe.f32 s0, #0`.
fn compare(signalling: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let precision = v.scalar_shape()?;
    let [first, second] = v.exactly()?;
    let mut extra = precision.extra() | if signalling { FP_CMP_SIGNAL } else { 0 };
    let mut record = FormRecord::new(Op::Vcmp).rn(class(&first));
    match second.as_reg() {
        Some(reg) => record = record.rm(reg.class()),
        None => extra |= FP_CMP_ZERO,
    }
    Some(record.extra(extra))
}

/// Whether a `vmrs` reads a register other than FPSCR -- FPSID, MVFR0, MVFR1, FPEXC -- which user
/// code may not read: an iPhone 5 raises SIGILL for each (tools/devprobe's `cpu.traps.vmrs_*`). No
/// record of the floating point's is that, and the instruction is not taken at all
/// (`float::lower`), as no MRC but the thread registers' is; [`status_read`] moved the four flags
/// for one, and the guest went on with APSR's written over. Where the answers are the iPhone's
/// (`ios32_ir::answers`).
pub fn names_a_register_user_code_may_not_read(forms: &[Form], v: &Decoded<'_>) -> bool {
    forms.contains(&Form::StatusRead)
        && answers::iphone()
        && v.exactly::<2>().is_some_and(|[_, from]| from.as_reg() != Some(Reg::FPSCR))
}

/// `vmrs r0, fpscr` hands over the whole register; `vmrs apsr_nzcv, fpscr` and anything else moves
/// the four flags. The two are spelled alike and are not the same instruction.
fn status_read(v: &Decoded<'_>) -> FormRecord {
    if let Some([to, from]) = v.exactly()
        && let RegClass::Core(core) = class(&to)
        && from.as_reg() == Some(Reg::FPSCR)
        && v.mutation != Mutation::VmrsCore
    {
        return FormRecord::new(Op::VmrsCore).rd(core);
    }
    FormRecord::new(Op::Vmrs)
}

/// `vmsr fpscr, r0`.
fn status_write(v: &Decoded<'_>) -> Option<FormRecord> {
    let [to, from] = v.exactly()?;
    if to.as_reg() != Some(Reg::FPSCR) {
        return None;
    }
    let RegClass::Core(core) = class(&from) else { return None };
    Some(FormRecord::new(Op::Vmsr).rm(core))
}

/// The two kinds of a conversion, destination first.
fn kinds(v: &Decoded<'_>) -> Option<(FpKind, FpKind)> {
    Some((FpKind::of(v.datatype(0))?, FpKind::of(v.datatype(1))?))
}

/// `vcvt.f64.f32 d0, s1`, `vcvt.s32.f32 s0, s1`, `vcvtr.s32.f64 s0, d1`. A scalar conversion
/// names its 32-bit side with a single; the same mnemonic on two doubles is NEON's.
fn convert(by_fpscr: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    let (to, from) = kinds(v)?;
    let [rd, rm] = v.exactly()?;
    let ((_, to_precision), (_, from_precision)) = (scalar(class(&rd))?, scalar(class(&rm))?);
    let double = |kind: FpKind| if kind == FpKind::F64 { Precision::Double } else { Precision::Single };
    if to_precision != double(to) || from_precision != double(from) {
        return None;
    }
    if by_fpscr && (to.is_float() || !from.is_float()) {
        return None;
    }
    let rounding = if by_fpscr { FP_CVT_FPSCR_ROUND } else { 0 };
    Some(FormRecord::new(Op::Vcvt).extra(FpKind::conversion(to, from) | rounding).rd(class(&rd)).rm(class(&rm)))
}

/// The two kinds of a conversion to or from fixed point, destination first, and whether the fixed
/// point is a halfword: `vcvt.s16.f32 s0, s0, #8` is a word's kind with [`FP_FIX_HALFWORD`]. A
/// halfword is taken where the answers are the iPhone's (`ios32_ir::answers`): execute()'s
/// lowering had no form for one.
fn fixed_kinds(v: &Decoded<'_>) -> Option<(FpKind, FpKind, bool)> {
    let halfword = |datatype: Option<Datatype>| match datatype {
        Some(Datatype::S16) => Some(FpKind::S32),
        Some(Datatype::U16) => Some(FpKind::U32),
        _ => None,
    };
    let (to, from) = (v.datatype(0), v.datatype(1));
    match (halfword(to), halfword(from)) {
        (None, None) => kinds(v).map(|(to, from)| (to, from, false)),
        (Some(to), None) if answers::iphone() => Some((to, FpKind::of(from)?, true)),
        (None, Some(from)) if answers::iphone() => Some((FpKind::of(to)?, from, true)),
        _ => None,
    }
}

/// `vcvt.s32.f32 s0, s0, #16`: to or from fixed point on one register, the fraction bits third --
/// a word's 1 to 32 and a halfword's 0 to 16.
fn convert_fixed(v: &Decoded<'_>) -> Option<FormRecord> {
    let (to, from, halfword) = fixed_kinds(v)?;
    if to.is_float() == from.is_float() {
        return None;
    }
    let precision = if to == FpKind::F64 || from == FpKind::F64 { Precision::Double } else { Precision::Single };
    let [rd, rm, fraction] = v.exactly()?;
    let (_, rd_precision) = scalar(class(&rd))?;
    let (_, rm_precision) = scalar(class(&rm))?;
    if rd_precision != precision || rm_precision != precision {
        return None;
    }
    let range = if halfword { 0..=16 } else { 1..=32 };
    let bits = fraction.as_imm().filter(|bits| range.contains(bits))?.cast_unsigned();
    let bits = if v.mutation == Mutation::VcvtFraction { 0 } else { bits };
    let size = if halfword { FP_FIX_HALFWORD } else { 0 };
    Some(
        FormRecord::new(Op::VcvtFix)
            .extra(FpKind::conversion(to, from) | precision.extra() | size)
            .rd(class(&rd))
            .rm(class(&rm))
            .imm(bits),
    )
}

/// `vcvtb.f16.f32 s0, s2` narrows a single into the bottom half of s0 and keeps the top one, and
/// `vcvtt.f32.f16 s0, s2` widens the top half of s2 to a single: VFPv3's half precision, which an
/// iPhone 5 has. `imm` 0 widens and 1 narrows, as VN_CVT_F16's, and [`VCVT_F16_TOP`] says the half
/// is the top one. Taken where the answers are the iPhone's (`ios32_ir::answers`): execute()'s
/// lowering had no form for them.
fn convert_half(top: bool, v: &Decoded<'_>) -> Option<FormRecord> {
    if !answers::iphone() {
        return None;
    }
    let widen = match (v.datatype(0), v.datatype(1)) {
        (Some(Datatype::F32), Some(Datatype::F16)) => true,
        (Some(Datatype::F16), Some(Datatype::F32)) => false,
        _ => return None,
    };
    let [rd, rm] = v.exactly()?;
    let (RegClass::Single(_), RegClass::Single(_)) = (class(&rd), class(&rm)) else { return None };
    Some(
        FormRecord::new(Op::VcvtF16)
            .extra(if top { VCVT_F16_TOP } else { 0 })
            .rd(class(&rd))
            .rm(class(&rm))
            .imm(u32::from(!widen)),
    )
}

/// Three operands: `vadd.f32 s0, s1, s2`, `vmla.f64 d0, d1, d2`. The registers are read as they
/// are, whatever file they are of; the precision is the shape's.
fn arithmetic(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let precision = v.scalar_shape()?;
    let [rd, rn, rm] = v.exactly()?;
    Some(FormRecord::new(op).extra(precision.extra()).rd(class(&rd)).rn(class(&rn)).rm(class(&rm)))
}

/// `vneg`, `vabs`, `vsqrt`.
fn unary(op: Op, v: &Decoded<'_>) -> Option<FormRecord> {
    let precision = v.scalar_shape()?;
    let [rd, rm] = v.exactly()?;
    Some(FormRecord::new(op).extra(precision.extra()).rd(class(&rd)).rm(class(&rm)))
}

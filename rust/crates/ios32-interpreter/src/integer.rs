//! The integer instructions that only compute: the second operand and its shifter, the moves and
//! tests, the eight that are one addition, the logical five, the shifts, the saturations, the bit
//! fields and the extensions. Each is a function `execute` hands the opcode's difference to.

use ios32_ir::{Flags, REG_PC, Record};

use crate::branch::alu_write_mode;
use crate::check::{Mutation, mutated};
use crate::multiply::{Accumulate, AddSub};
use crate::state::Interpreter;

/// `ios32::immediateIsRotated`: whether a data-processing constant was built with a rotation,
/// which is what decides the carry a logical instruction with S leaves.
#[inline(always)]
pub(crate) fn immediate_is_rotated<const CHECK: bool>(cx: &Interpreter, imm: u32, thumb: bool) -> bool {
    if imm <= 0xff {
        return false;
    }
    if !thumb || mutated::<CHECK>(cx, Mutation::ThumbPattern) {
        return true;
    }
    let lo = imm & 0xff;
    let hi = (imm >> 8) & 0xff;
    imm != (lo | lo << 16) && imm != (hi << 8 | hi << 24) && imm != lo.wrapping_mul(0x0101_0101)
}

/// Whether a record's constant operand two is a byte its encoding rotated -- `ands r0, r1, #0x3f,
/// #2` -- which the lowering says as a rotation of it (`Draft::byte_rotated` of ios32-lower).
#[inline(always)]
pub(crate) fn byte_rotated(rec: &Record) -> bool {
    // Where the answers are execute()'s (`ios32_ir::answers`) the lowering says no such thing, and
    // a record made of anything else is read as execute() read it.
    rec.shift_type == 3 && rec.shift_amt != 0 && ios32_ir::answers::iphone()
}

/// A shift: `ios32::IrShift`, which a record names in `shift_type`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Shift {
    Lsl,
    Lsr,
    Asr,
    Ror,
    Rrx,
}

impl Shift {
    /// What `shift_type` holds for an operand that is not shifted at all: `IrShift`'s word for none.
    pub(crate) const NONE: u8 = 0xFF;

    /// The shift a record's `shift_type` names, if it names one. This is the one place the number
    /// is read; what names none -- [`Shift::NONE`], and every other number, which no lowering
    /// writes -- shifts nothing.
    #[inline(always)]
    pub(crate) const fn of(shift_type: u8) -> Option<Shift> {
        match shift_type {
            0 => Some(Shift::Lsl),
            1 => Some(Shift::Lsr),
            2 => Some(Shift::Asr),
            3 => Some(Shift::Ror),
            4 => Some(Shift::Rrx),
            5.. => None,
        }
    }

    /// `value` shifted by `amount`, and the shifter's carry.
    #[inline(always)]
    pub(crate) fn apply<const CHECK: bool>(self, cx: &Interpreter, value: u32, amount: u32) -> (u32, bool) {
        let c_in = cx.cpu.carry();
        let mut amount = amount;
        match self {
            Shift::Lsl => {
                if amount == 0 {
                    (value, c_in)
                } else if amount < 32 {
                    ((value.wrapping_shl(amount)), (value.wrapping_shr(32u32.wrapping_sub(amount))) & 1 != 0)
                } else {
                    (0, amount == 32 && value & 1 != 0)
                }
            }
            Shift::Lsr => {
                // LSR #0 encodes LSR #32.
                if amount == 0 {
                    amount = 32;
                }
                if amount < 32 {
                    (value.wrapping_shr(amount), (value.wrapping_shr(amount.wrapping_sub(1))) & 1 != 0)
                } else {
                    (0, amount == 32 && (value >> 31) != 0)
                }
            }
            Shift::Asr => {
                if amount == 0 {
                    amount = 32;
                }
                let sv = value as i32;
                if amount < 32 {
                    (sv.wrapping_shr(amount) as u32, (value.wrapping_shr(amount.wrapping_sub(1))) & 1 != 0)
                } else {
                    let carry = if mutated::<CHECK>(cx, Mutation::AsrCarry) { c_in } else { (value >> 31) != 0 };
                    ((sv >> 31) as u32, carry)
                }
            }
            Shift::Ror => {
                if amount == 0 {
                    (value, c_in)
                } else {
                    amount &= 31;
                    if amount == 0 {
                        (value, (value >> 31) != 0)
                    } else {
                        (value.rotate_right(amount), (value.wrapping_shr(amount.wrapping_sub(1))) & 1 != 0)
                    }
                }
            }
            Shift::Rrx => ((value >> 1) | if c_in { 0x8000_0000 } else { 0 }, value & 1 != 0),
        }
    }
}

/// `value` shifted as a record's `shift_type` says, by `amount`, and the shifter's carry.
#[inline(always)]
pub(crate) fn shift_value<const CHECK: bool>(cx: &Interpreter, shift_type: u8, value: u32, amount: u32) -> (u32, bool) {
    match Shift::of(shift_type) {
        Some(shift) => shift.apply::<CHECK>(cx, value, amount),
        None => (value, cx.cpu.carry()),
    }
}

/// Operand two of a move, an addition or a subtraction in one of the two forms most a guest runs
/// are in, decoded from the record (`docs/architecture.md`, "An arm's commonest form first"): rm
/// unshifted, or the constant -- where the flags are not set, the constant is not an address the
/// lowering resolved, and rd is not the pc. Nothing is asked of such a record but the registers
/// and the constant, and nothing is written but rd: no shifter, no carry, no flags, no change of
/// instruction set. [`Operand::of`] is the decoding, and [`moved`] and [`summed`] the arms, which
/// read nothing of the record: what they are handed is all there is to it, so that a stretch
/// decoded ahead of time could hold the same and call the same.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Operand {
    Register(u8),
    Constant(u32),
}

impl Operand {
    /// The operand of a data-processing record in one of the two forms, and `None` for any other,
    /// which its family's function answers whole: its flags but the instruction set's are none,
    /// or `REG_OPERAND` with no shift, and its rd is not the pc.
    #[inline(always)]
    pub(crate) fn of(rec: &Record) -> Option<Operand> {
        #[cfg(test)]
        if !decoded() {
            return None;
        }
        let form = rec.flags.bits() & !Flags::THUMB.bits();
        if rec.rd == REG_PC {
            None
        } else if form == 0 {
            Some(Operand::Constant(rec.imm))
        } else if form == Flags::REG_OPERAND.bits() && rec.shift_type == Shift::NONE {
            Some(Operand::Register(rec.rm))
        } else {
            None
        }
    }

    #[inline(always)]
    pub(crate) fn value(self, cx: &Interpreter) -> u32 {
        match self {
            Operand::Register(rm) => cx.cpu.reg(rm),
            Operand::Constant(imm) => imm,
        }
    }
}

/// MOV or MVN of a decoded operand: rd is `map` of it.
#[inline(always)]
pub(crate) fn moved(cx: &mut Interpreter, rd: u8, b: Operand, map: impl FnOnce(u32) -> u32) {
    let v = map(b.value(cx));
    cx.cpu.set_reg(rd, v);
}

/// ADD or SUB of a decoded operand: rd is `sum` of rn and it.
#[inline(always)]
pub(crate) fn summed(cx: &mut Interpreter, rd: u8, rn: u8, b: Operand, sum: fn(u32, u32) -> u32) {
    let v = sum(cx.cpu.reg(rn), b.value(cx));
    cx.cpu.set_reg(rd, v);
}

// What the crate's tests hold the decoded forms to is the record answered with none decoded: a
// test turns the decoding off for its own thread.
#[cfg(test)]
thread_local! {
    static DECODED: core::cell::Cell<bool> = const { core::cell::Cell::new(true) };
}

#[cfg(test)]
pub(crate) fn decoded() -> bool {
    DECODED.with(core::cell::Cell::get)
}

#[cfg(test)]
pub(crate) fn decode(on: bool) {
    DECODED.with(|d| d.set(on));
}

/// The second operand and the carry the shifter leaves.
#[inline(always)]
pub(crate) fn operand2<const CHECK: bool>(cx: &Interpreter, rec: &Record) -> (u32, bool) {
    let c = cx.cpu.carry();
    let flags = rec.flags;
    if !flags.reg_operand() {
        let imm = rec.imm;
        // A rotated constant's bit 31 is the shifter's carry. Not a folded pc-relative address,
        // which no encoding of the instruction ever held. A byte the encoding rotated all the same
        // says so in the record's shift (the lowering's `byte_rotated`).
        let carry = if !flags.absolute() && (immediate_is_rotated::<CHECK>(cx, imm, flags.thumb()) || byte_rotated(rec))
        {
            (imm >> 31) != 0
        } else {
            c
        };
        return (imm, carry);
    }
    let value = cx.cpu.reg(rec.rm);
    if rec.shift_type == Shift::NONE {
        return (value, c);
    }
    let by_reg = flags.shift_by_reg();
    let amount = if by_reg { cx.cpu.reg(rec.rs) & 0xFF } else { u32::from(rec.shift_amt) };
    // A register-specified shift of nought leaves both the value and the carry alone.
    if by_reg && amount == 0 {
        return (value, c);
    }
    shift_value::<CHECK>(cx, rec.shift_type, value, amount)
}

/// ARMv6's parallel add and subtract. The result, and GE where the form writes it.
pub(crate) fn parallel_add_sub(a: u32, b: u32, form: u32) -> (u32, Option<u32>) {
    let kind = form >> 3;
    let operation = form & 7;
    let sign = kind <= 2;
    let sat = kind == 1 || kind == 4;
    let halve = kind == 2 || kind == 5;
    let modular = kind == 0 || kind == 3;
    let bytes = operation >= 4;
    let (lanes, width): (u32, u32) = if bytes { (4, 8) } else { (2, 16) };
    let mask: u32 = if bytes { 0xFF } else { 0xFFFF };
    let lane = |x: u32, i: u32| -> i32 {
        let v = (x.wrapping_shr(width.wrapping_mul(i))) & mask;
        if !sign {
            v as i32
        } else if bytes {
            i32::from(v as u8 as i8)
        } else {
            i32::from(v as u16 as i16)
        }
    };
    let mut out = 0u32;
    let mut flags = 0u32;
    let mut i = 0u32;
    while i < lanes {
        // Which lane of b this lane of a meets, and whether it is added.
        let mut j = i;
        let mut add = operation == 0 || operation == 4;
        if operation == 1 {
            j = i ^ 1;
            add = i == 1;
        }
        if operation == 2 {
            j = i ^ 1;
            add = i == 0;
        }
        let r = if add { lane(a, i).wrapping_add(lane(b, j)) } else { lane(a, i).wrapping_sub(lane(b, j)) };
        let mut v = r;
        if sat {
            let hi: i32 = if sign { if bytes { 127 } else { 32767 } } else { mask as i32 };
            let lo: i32 = if sign { if bytes { -128 } else { -32768 } } else { 0 };
            v = r.clamp(lo, hi);
        } else if halve {
            v = r >> 1;
        }
        out |= ((v as u32) & mask).wrapping_shl(width.wrapping_mul(i));
        if modular {
            let set = if sign || !add { r >= 0 } else { r > mask as i32 };
            if set {
                flags |= if bytes { 1u32.wrapping_shl(i) } else { 3u32.wrapping_shl(i.wrapping_mul(2)) };
            }
        }
        i = i.wrapping_add(1);
    }
    (out, if modular { Some(flags) } else { None })
}

/// AND, ORR, EOR, BIC and ORN: `combine` is which.
#[inline(always)]
pub(crate) fn logical<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    next_pc: &mut u32,
    combine: impl FnOnce(u32, u32) -> u32,
) {
    let (b, carry) = operand2::<CHECK>(cx, rec);
    let v = combine(cx.cpu.reg(rec.rn), b);
    if rec.rd == REG_PC {
        cx.want_mode = alu_write_mode(rec, v);
        *next_pc = v & !1;
        return;
    }
    cx.cpu.set_reg(rec.rd, v);
    if rec.flags.sets_flags() {
        cx.cpu.set_nz(v);
        cx.cpu.set_carry(carry);
    }
}

/// The shifts that are instructions of their own: `shift` is which.
#[inline(always)]
pub(crate) fn shift<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, shift: Shift) {
    let setf = rec.flags.sets_flags();
    let by_reg = rec.flags.shift_by_reg();
    let amount = if by_reg { cx.cpu.reg(rec.rs) & 0xFF } else { u32::from(rec.shift_amt) };
    let v;
    if by_reg && amount == 0 {
        v = cx.cpu.reg(rec.rm);
    } else {
        let (r, carry) = shift.apply::<CHECK>(cx, cx.cpu.reg(rec.rm), amount);
        v = r;
        if setf {
            cx.cpu.set_carry(carry);
        }
    }
    cx.cpu.set_reg(rec.rd, v);
    if setf {
        cx.cpu.set_nz(v);
    }
}

/// What an extension is added to: nothing, or rn.
#[derive(Clone, Copy)]
pub(crate) enum Addend {
    None,
    Rn,
}

/// The byte and halfword extensions, with and without an addend: `extract` takes the field out
/// of rm once it is rotated.
#[inline(always)]
pub(crate) fn extend<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    addend: Addend,
    extract: impl FnOnce(u32) -> u32,
) {
    // The optional rotation happens before the extraction.
    let mut v = cx.cpu.reg(rec.rm);
    if Shift::of(rec.shift_type) == Some(Shift::Ror)
        && rec.shift_amt != 0
        && !mutated::<CHECK>(cx, Mutation::ExtendRotate)
    {
        v = v.rotate_right(u32::from(rec.shift_amt & 31));
    }
    let field = extract(v);
    let out = match addend {
        Addend::None => field,
        Addend::Rn => cx.cpu.reg(rec.rn).wrapping_add(field),
    };
    cx.cpu.set_reg(rec.rd, out);
}

/// MOV and MVN: `map` is what is done to the operand.
#[inline(always)]
pub(crate) fn mov<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    next_pc: &mut u32,
    map: impl FnOnce(u32) -> u32,
) {
    if let Some(b) = Operand::of(rec) {
        return moved(cx, rec.rd, b, map);
    }
    let (v, carry) = operand2::<CHECK>(cx, rec);
    let mut v = map(v);
    // A pc-relative address the lowering folded into a constant, for the address the image
    // was built for.
    if rec.flags.absolute() {
        v = v.wrapping_add(cx.slide);
    }
    if rec.rd == REG_PC {
        cx.want_mode = alu_write_mode(rec, v);
        *next_pc = v & !1;
        return;
    }
    cx.cpu.set_reg(rec.rd, v);
    if rec.flags.sets_flags() {
        cx.cpu.set_nz(v);
        cx.cpu.set_carry(carry);
    }
}

/// TST and TEQ: `combine` is which.
#[inline(always)]
pub(crate) fn test<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, combine: impl FnOnce(u32, u32) -> u32) {
    let (b, carry) = operand2::<CHECK>(cx, rec);
    let a = cx.cpu.reg(rec.rn);
    cx.cpu.set_nz(combine(a, b));
    cx.cpu.set_carry(carry);
}

/// The eight instructions that are one addition: ADD and ADC, the four that subtract by adding
/// the complement, and the two that only set the flags.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Sum {
    Add,
    Adc,
    Sub,
    Sbc,
    Rsb,
    Rsc,
    Cmp,
    Cmn,
}

impl Sum {
    /// Whether the second number is complemented: a subtraction.
    pub(crate) const fn subtracts(self) -> bool {
        match self {
            Sum::Sub | Sum::Sbc | Sum::Rsb | Sum::Rsc | Sum::Cmp => true,
            Sum::Add | Sum::Adc | Sum::Cmn => false,
        }
    }

    /// Whether the operands change places: the reverse subtractions.
    pub(crate) const fn reversed(self) -> bool {
        match self {
            Sum::Rsb | Sum::Rsc => true,
            Sum::Add | Sum::Adc | Sum::Sub | Sum::Sbc | Sum::Cmp | Sum::Cmn => false,
        }
    }

    /// Whether the carry flag is the carry in; else it is nought for a sum and one for a
    /// difference.
    pub(crate) const fn takes_carry(self) -> bool {
        match self {
            Sum::Adc | Sum::Sbc | Sum::Rsc => true,
            Sum::Add | Sum::Sub | Sum::Rsb | Sum::Cmp | Sum::Cmn => false,
        }
    }

    /// Whether there is a result to write; CMP and CMN have none, and always set the flags.
    pub(crate) const fn writes(self) -> bool {
        match self {
            Sum::Cmp | Sum::Cmn => false,
            Sum::Add | Sum::Adc | Sum::Sub | Sum::Sbc | Sum::Rsb | Sum::Rsc => true,
        }
    }
}

#[inline(always)]
pub(crate) fn add_sub<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, next_pc: &mut u32, sum: Sum) {
    // ADD and SUB in the commonest forms; the other six are each too seldom to ask.
    let plain = match sum {
        Sum::Add => Some(u32::wrapping_add as fn(u32, u32) -> u32),
        Sum::Sub => Some(u32::wrapping_sub as fn(u32, u32) -> u32),
        Sum::Adc | Sum::Sbc | Sum::Rsb | Sum::Rsc | Sum::Cmp | Sum::Cmn => None,
    };
    if let (Some(sum), Some(b)) = (plain, Operand::of(rec)) {
        return summed(cx, rec.rd, rec.rn, b, sum);
    }
    let (mut b, _) = operand2::<CHECK>(cx, rec);
    let mut a = cx.cpu.reg(rec.rn);
    let subtract = sum.subtracts();
    if sum.reversed() {
        (a, b) = (b, a);
    }
    let carry_in: u64 = if sum.takes_carry() {
        if sum == Sum::Rsc && mutated::<CHECK>(cx, Mutation::RscCarry) { 1 } else { u64::from(cx.cpu.carry()) }
    } else {
        u64::from(subtract)
    };
    let operand = if subtract { !b } else { b };
    // Three numbers below 2^32: the sum is below 2^34.
    let wide = u64::from(a).wrapping_add(u64::from(operand)).wrapping_add(carry_in);
    let v = wide as u32;
    let carry = (wide >> 32) & 1 != 0;
    let overflow = ((!(a ^ operand) & (a ^ v)) >> 31) != 0;
    let writes = sum.writes();
    if writes && rec.rd == REG_PC {
        cx.want_mode = alu_write_mode(rec, v);
        *next_pc = v & !1;
        return;
    }
    if writes {
        cx.cpu.set_reg(rec.rd, v);
    }
    if rec.flags.sets_flags() || !writes {
        cx.cpu.set_nz(v);
        cx.cpu.set_carry(carry);
        cx.cpu.set_overflow(overflow);
    }
}

/// Whether a field or a range is a signed number's.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Sign {
    Unsigned,
    Signed,
}

/// SSAT and USAT, and Q set where the value was clamped; with bit 0 of `extra` set, SSAT16 and
/// USAT16, each halfword of rm clamped on its own and Q set where either was.
#[inline(never)]
pub(crate) fn saturate<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, sign: Sign) {
    let bits = rec.imm & 63;
    let (lo, hi) = match sign {
        Sign::Signed => {
            let hi = 1i64.wrapping_shl(bits.saturating_sub(1)).wrapping_sub(1);
            (hi.wrapping_neg().wrapping_sub(1), hi)
        }
        Sign::Unsigned => (0, 1i64.wrapping_shl(bits).wrapping_sub(1)),
    };
    let clamp = |v: i64| v.clamp(lo, hi);
    let m = cx.cpu.reg(rec.rm);
    let (v, clamped) = if rec.extra & 1 != 0 {
        let (low, high) = (i64::from(m as u16 as i16), i64::from((m >> 16) as u16 as i16));
        let (a, b) = (clamp(low), clamp(high));
        (((a as u32) & 0xFFFF) | ((b as u32) << 16), a != low || b != high)
    } else {
        let shifted = shift_value::<CHECK>(cx, rec.shift_type, m, u32::from(rec.shift_amt)).0;
        let v = i64::from(shifted as i32);
        let c = clamp(v);
        (c as u32, c != v)
    };
    if clamped {
        cx.cpu.set_q();
    }
    cx.cpu.set_reg(rec.rd, v);
}

/// USAD8 and USADA8: the sum of the four bytes' differences, on top of rs for the second.
#[inline(never)]
pub(crate) fn sum_of_differences(cx: &mut Interpreter, rec: &Record, accumulate: Accumulate) {
    let n = cx.cpu.reg(rec.rn);
    let m = cx.cpu.reg(rec.rm);
    let mut sum = match accumulate {
        Accumulate::No => 0,
        Accumulate::Yes => cx.cpu.reg(rec.rs),
    };
    let mut i = 0u32;
    while i < 32 {
        let a = (n.wrapping_shr(i)) & 0xFF;
        let b = (m.wrapping_shr(i)) & 0xFF;
        sum = sum.wrapping_add(a.abs_diff(b));
        i = i.wrapping_add(8);
    }
    cx.cpu.set_reg(rec.rd, sum);
}

/// Whether rn is doubled first: QDADD and QDSUB.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Doubled {
    No,
    Yes,
}

/// QADD, QSUB, QDADD, QDSUB: 32-bit signed saturating, rm (+/-) rn; the D forms double rn
/// first, saturating that too. Either saturation sets Q.
#[inline(never)]
pub(crate) fn saturating(cx: &mut Interpreter, rec: &Record, add_sub: AddSub, doubled: Doubled) {
    let mut clamped = false;
    let mut sat = |v: i64| {
        let c = v.clamp(i64::from(i32::MIN), i64::from(i32::MAX));
        clamped |= c != v;
        c
    };
    let mut n = i64::from(cx.cpu.reg(rec.rn) as i32);
    if doubled == Doubled::Yes {
        n = sat(n.wrapping_mul(2));
    }
    let m = i64::from(cx.cpu.reg(rec.rm) as i32);
    let v = sat(match add_sub {
        AddSub::Add => m.wrapping_add(n),
        AddSub::Sub => m.wrapping_sub(n),
    });
    if clamped {
        cx.cpu.set_q();
    }
    cx.cpu.set_reg(rec.rd, v as u32);
}

/// UBFX and SBFX: `width` bits of rm from bit `lsb`, as an unsigned or a signed number.
#[inline(always)]
pub(crate) fn bit_field_extract(cx: &mut Interpreter, rec: &Record, sign: Sign) {
    let lsb = rec.imm & 0xFF;
    let width = (rec.imm >> 8) & 0xFF;
    if width == 0 || lsb.wrapping_add(width) > 32 {
        cx.cpu.set_reg(rec.rd, 0);
    } else {
        // 1 <= width <= 32 and lsb <= 31 here.
        let mask = if width == 32 { 0xFFFF_FFFF } else { 1u32.wrapping_shl(width).wrapping_sub(1) };
        let mut field = (cx.cpu.reg(rec.rm).wrapping_shr(lsb)) & mask;
        if sign == Sign::Signed && width < 32 && (field.wrapping_shr(width.wrapping_sub(1))) != 0 {
            field |= !mask;
        }
        cx.cpu.set_reg(rec.rd, field);
    }
}

/// What BFI and BFC put into the field: rm's low bits, or nought.
#[derive(Clone, Copy)]
pub(crate) enum Field {
    Insert,
    Clear,
}

#[inline(always)]
pub(crate) fn bit_field_write(cx: &mut Interpreter, rec: &Record, field: Field) {
    let lsb = rec.imm & 0xFF;
    let width = (rec.imm >> 8) & 0xFF;
    if !(width == 0 || lsb.wrapping_add(width) > 32) {
        let ones = if width == 32 { 0xFFFF_FFFF } else { 1u32.wrapping_shl(width).wrapping_sub(1) };
        let mask = ones.wrapping_shl(lsb);
        let src = match field {
            Field::Insert => cx.cpu.reg(rec.rm).wrapping_shl(lsb),
            Field::Clear => 0,
        };
        let old = cx.cpu.reg(rec.rd);
        cx.cpu.set_reg(rec.rd, (old & !mask) | (src & mask));
    }
}

/// UXTB16, SXTB16, UXTAB16, SXTAB16: two bytes of rm, each made a halfword, and rn's two
/// halfwords added for the second pair.
#[inline(never)]
pub(crate) fn extend_bytes_to_halves(cx: &mut Interpreter, rec: &Record, sign: Sign, addend: Addend) {
    let mut v = cx.cpu.reg(rec.rm);
    if Shift::of(rec.shift_type) == Some(Shift::Ror) && rec.shift_amt != 0 {
        v = v.rotate_right(u32::from(rec.shift_amt & 31));
    }
    let mut lo = v & 0xFF;
    let mut hi = (v >> 16) & 0xFF;
    if sign == Sign::Signed {
        lo = i32::from(lo as u8 as i8) as u32;
        hi = i32::from(hi as u8 as i8) as u32;
    }
    // The two halves accumulate apart: a carry out of the low one belongs to no result.
    match addend {
        Addend::None => {}
        Addend::Rn => {
            let a = cx.cpu.reg(rec.rn);
            lo = lo.wrapping_add(a & 0xFFFF);
            hi = hi.wrapping_add(a >> 16);
        }
    }
    cx.cpu.set_reg(rec.rd, (lo & 0xFFFF) | ((hi & 0xFFFF) << 16));
}

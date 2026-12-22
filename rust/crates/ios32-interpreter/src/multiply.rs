//! The multiplies: the long ones into two registers, the halfword and word-by-halfword ones of
//! ARMv5E, the most-significant-word ones and the dual ones of ARMv6.

use ios32_ir::Record;

use crate::check::{Mutation, mutated};
use crate::registers::{high16, low16};
use crate::state::Interpreter;

/// A signed product of two halfwords, whole.
pub(crate) fn wide(a: i32, b: i32) -> i64 {
    i64::from(a).wrapping_mul(i64::from(b))
}

/// Which halves of rm a dual multiply pairs with rn's: its own, or the other way about.
#[derive(Clone, Copy)]
pub(crate) enum Halves {
    Straight,
    Crossed,
}

#[derive(Clone, Copy)]
pub(crate) enum AddSub {
    Add,
    Sub,
}

/// Both halfword products of two words, added or subtracted.
pub(crate) fn dual(n: u32, m: u32, halves: Halves, add_sub: AddSub) -> i64 {
    let (with_low, with_high) = match halves {
        Halves::Straight => (low16(m), high16(m)),
        Halves::Crossed => (high16(m), low16(m)),
    };
    let (lo, hi) = (wide(low16(n), with_low), wide(high16(n), with_high));
    match add_sub {
        AddSub::Add => lo.wrapping_add(hi),
        AddSub::Sub => lo.wrapping_sub(hi),
    }
}

/// The multiplies that add into a 64-bit accumulator, low word in rd and high in rs: `product`
/// makes what is added, of rn and rm.
#[inline(always)]
pub(crate) fn accumulate_long(cx: &mut Interpreter, rec: &Record, product: impl FnOnce(u32, u32) -> i64) {
    let add = product(cx.cpu.reg(rec.rn), cx.cpu.reg(rec.rm));
    let acc = (u64::from(cx.cpu.reg(rec.rs)) << 32) | u64::from(cx.cpu.reg(rec.rd));
    let v = acc.wrapping_add(add as u64);
    cx.cpu.set_reg(rec.rd, v as u32);
    cx.cpu.set_reg(rec.rs, (v >> 32) as u32);
}

/// Whether a multiply adds what it makes to what is there already.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Accumulate {
    No,
    Yes,
}

/// UMULL and UMLAL: the 64-bit unsigned product, low word in rd and high in rs.
#[inline(always)]
pub(crate) fn multiply_long_unsigned<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, accumulate: Accumulate) {
    let mut p = u64::from(cx.cpu.reg(rec.rn)).wrapping_mul(u64::from(cx.cpu.reg(rec.rm)));
    if accumulate == Accumulate::Yes {
        let high = if mutated::<CHECK>(cx, Mutation::UmlalHigh) { 0 } else { u64::from(cx.cpu.reg(rec.rs)) };
        p = p.wrapping_add((high << 32) | u64::from(cx.cpu.reg(rec.rd)));
    }
    cx.cpu.set_reg(rec.rd, p as u32);
    cx.cpu.set_reg(rec.rs, (p >> 32) as u32);
    if rec.flags.sets_flags() {
        cx.cpu.set_nz_long(p);
    }
}

/// SMULL and SMLAL: the same, signed.
#[inline(always)]
pub(crate) fn multiply_long_signed(cx: &mut Interpreter, rec: &Record, accumulate: Accumulate) {
    let mut p = i64::from(cx.cpu.reg(rec.rn) as i32).wrapping_mul(i64::from(cx.cpu.reg(rec.rm) as i32));
    if accumulate == Accumulate::Yes {
        let acc = (u64::from(cx.cpu.reg(rec.rs)) << 32) | u64::from(cx.cpu.reg(rec.rd));
        p = p.wrapping_add(acc as i64);
    }
    cx.cpu.set_reg(rec.rd, p as u32);
    cx.cpu.set_reg(rec.rs, ((p as u64) >> 32) as u32);
    if rec.flags.sets_flags() {
        cx.cpu.set_nz_long(p as u64);
    }
}

/// Which half of a word a halfword multiply takes, as a signed number.
#[derive(Clone, Copy)]
pub(crate) enum Half {
    Low,
    High,
}

impl Half {
    #[inline(always)]
    pub(crate) fn of(self, v: u32) -> i32 {
        match self {
            Half::Low => low16(v),
            Half::High => high16(v),
        }
    }
}

/// A sum the accumulating multiplies make whole, written as its low word, with Q set where the
/// word is not the sum: what SMLAxy, SMLAWy, SMLAD, SMLSD and SMUAD do with a sum that overflows.
#[inline(always)]
fn accumulated(cx: &mut Interpreter, rd: u8, sum: i64) {
    let v = sum as i32;
    if i64::from(v) != sum {
        cx.cpu.set_q();
    }
    cx.cpu.set_reg(rd, v as u32);
}

/// SMULxy and SMLAxy: a half of rn by a half of rm, and rs added for the second four.
#[inline(never)]
pub(crate) fn multiply_halves(cx: &mut Interpreter, rec: &Record, of_n: Half, of_m: Half, accumulate: Accumulate) {
    let product = i64::from(of_n.of(cx.cpu.reg(rec.rn))).wrapping_mul(i64::from(of_m.of(cx.cpu.reg(rec.rm))));
    let sum = match accumulate {
        Accumulate::No => product,
        Accumulate::Yes => product.wrapping_add(i64::from(cx.cpu.reg(rec.rs) as i32)),
    };
    accumulated(cx, rec.rd, sum);
}

/// What the most-significant-word multiplies do with rs: nothing, add the product to it, or take
/// the product from it.
#[derive(Clone, Copy)]
pub(crate) enum Onto {
    Nothing,
    Added,
    Subtracted,
}

/// Whether a result is rounded to nearest, half up, or cut off.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Round {
    No,
    Yes,
}

/// SMMUL, SMMLA, SMMLS and their rounding forms: the top word of the 64-bit product, with rs
/// above it. In unsigned arithmetic: the accumulator shifted up and the product taken from it
/// can pass either end of an i64, and wrap as the hardware's.
#[inline(never)]
pub(crate) fn multiply_most_significant(cx: &mut Interpreter, rec: &Record, onto: Onto, round: Round) {
    let product = i64::from(cx.cpu.reg(rec.rn) as i32).wrapping_mul(i64::from(cx.cpu.reg(rec.rm) as i32)) as u64;
    let mut v = match onto {
        Onto::Nothing => product,
        Onto::Added => (u64::from(cx.cpu.reg(rec.rs)) << 32).wrapping_add(product),
        Onto::Subtracted => (u64::from(cx.cpu.reg(rec.rs)) << 32).wrapping_sub(product),
    };
    if round == Round::Yes {
        v = v.wrapping_add(0x8000_0000);
    }
    cx.cpu.set_reg(rec.rd, (v >> 32) as u32);
}

/// SMULWy and SMLAWy, the word-by-halfword forms: the top 32 bits of a 48-bit product, and for
/// the second rs added (`(product + (rs << 16)) >> 16`, which is the top bits plus rs).
#[inline(never)]
pub(crate) fn multiply_word_by_half(cx: &mut Interpreter, rec: &Record, of_m: Half, accumulate: Accumulate) {
    let p = i64::from(cx.cpu.reg(rec.rn) as i32).wrapping_mul(i64::from(of_m.of(cx.cpu.reg(rec.rm))));
    let top = p >> 16;
    let sum = match accumulate {
        Accumulate::No => top,
        Accumulate::Yes => top.wrapping_add(i64::from(cx.cpu.reg(rec.rs) as i32)),
    };
    accumulated(cx, rec.rd, sum);
}

/// SMUAD, SMUSD, SMLAD, SMLSD and their X forms, the dual multiplies into a word: what the
/// 64-bit ones add to their accumulator, cut to 32 bits, which is the 32-bit sum that wraps --
/// and sets Q where it did (SMUSD's difference never does).
#[inline(never)]
pub(crate) fn multiply_dual(
    cx: &mut Interpreter,
    rec: &Record,
    halves: Halves,
    add_sub: AddSub,
    accumulate: Accumulate,
) {
    let both = dual(cx.cpu.reg(rec.rn), cx.cpu.reg(rec.rm), halves, add_sub);
    let sum = match accumulate {
        Accumulate::No => both,
        Accumulate::Yes => both.wrapping_add(i64::from(cx.cpu.reg(rec.rs) as i32)),
    };
    accumulated(cx, rec.rd, sum);
}

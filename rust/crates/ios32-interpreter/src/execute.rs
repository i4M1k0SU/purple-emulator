//! One instruction. [`execute`] is the
//! dispatch -- an arm an opcode, in the order the measurements chose -- and what an arm calls is
//! a module an instruction family: `integer` for the instructions that only compute, `multiply`,
//! `transfer` for the loads and stores, `branch`, `vfp` for the scalar floating point, and `neon`.
//! The register file's accessors are `regs` and `cond`.
//!
//! What is there answers what the C++ interpreter's `execute()` answered, which it was written
//! from and held to an instruction at a time until that was deleted: register for register and
//! flag for flag, and in the same order -- a load that faults has written what the C++ wrote
//! before it, and nothing after -- and for the floating point bit for bit, a NaN's payload and sign included
//! (see the `floating_point` module). [`execute`] answers every record. Three it hands to the host, having
//! changed nothing ([`Leave::Host`]): SVC, BKPT and UDF, whose stop, pc and report -- and the
//! kernel's answer to a trap -- belong to the loop that owns the bridge. What the lowering could
//! not name is a stop with its reason ([`Leave::Refused`]), and so is a record no lowering makes
//! ([`Leave::Unmade`]). A load from the null page where the guest asked for the fault is that
//! fault ([`Leave::NullPage`]). A store is made here and, in the observed instantiation, told of
//! first (`check::note_store`). No debugging switch hands the floating point anywhere: the one
//! there is, `IOS32_FPWATCH`, is a report this side makes (`fpwatch`).
//!
//! An opcode arrives as an [`Op`], and [`execute`] names every one: there is no arm for the rest,
//! so an opcode added to `ir_opcodes.def` does not build until it is said here what it does or why it
//! is the host's. Where a family of opcodes is one piece of work done a few ways, the opcode is
//! sorted where it is named -- into a `transfer::Access`, a `vfp::Vfp`, a `neon::Neon`, a small
//! enum of the family's own, or a closure handed to the family's function -- and what is called
//! is compiled for that one, or, for the families a compiler seldom writes, called.
//!
//! `CHECK` is `m32run --interpreter-diff`'s instantiation: the same source, noting each store in the
//! [`Check`](crate::Check) hung on the state and committing the sabotage it names. With `CHECK`
//! false neither is compiled.

use core::sync::atomic::{Ordering, fence};

use ios32_ir::{Op, Record};

use crate::branch::{Entry, Exchange, call, mode_of_target, table_branch};
use crate::check::{Mutation, mutated, note_store};
use crate::condition::{Cond, cond_holds};
use crate::fp_mode;
use crate::integer::{
    Addend, Doubled, Field, Shift, Sign, Sum, add_sub, bit_field_extract, bit_field_write, extend,
    extend_bytes_to_halves, logical, mov, parallel_add_sub, saturate, saturating, shift, shift_value,
    sum_of_differences, test,
};
use crate::memory::{self, Fault};
use crate::multiply::{
    Accumulate, AddSub, Half, Halves, Onto, Round, accumulate_long, dual, multiply_dual, multiply_halves,
    multiply_long_signed, multiply_long_unsigned, multiply_most_significant, multiply_word_by_half, wide,
};
use crate::neon::{self, Bitwise, Neon};
use crate::registers::{REG_LR, TPIDRURW, high16, low16};
use crate::state::Interpreter;
use crate::transfer::{
    Access, Exclusive, Swapped, load_exclusive, memory_op, multi_op, store_exclusive, stores_are_ours, swap,
};
use crate::vfp::{FloatMove, Vfp, fp_compare, fp_load_store, fp_move, fp_op, fp_op_vector, fp_vectors};

/// Why the interpreter stops at a record, having changed nothing: an `ios32::StopReason` each.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Refusal {
    /// What the lowering could not name (`UNSUPPORTED`), or an opcode that is no opcode:
    /// `StopReason::UnsupportedOp`.
    Unsupported,
    /// Floating point or NEON the lowering put off (`VFP_TODO`, `NEON_TODO`):
    /// `StopReason::SimdNotLowered`.
    SimdNotLowered,
}

/// Why an instruction was not run to its end.
pub(crate) enum Leave {
    /// The host's to run, with nothing changed: one of the stops that belong to the loop that
    /// owns the bridge (SVC, BKPT, UDF), or, in the instantiation that observes nothing, a store
    /// while a memory watch is armed.
    Host,
    /// A guest access faulted, with the registers as the fault left them.
    Fault,
    /// A load from the null page where the guest asked for the fault a device takes. Nothing was
    /// read or changed, and `fault_addr` is the address.
    NullPage,
    /// A record the interpreter stops at. Nothing has been changed.
    Refused(Refusal),
    /// A record no lowering makes, so that no guest runs it: an operand an encoding does not
    /// have. Nothing has been changed, and a run stops at it as at an unsupported one.
    Unmade,
}

impl From<Fault> for Leave {
    fn from(_: Fault) -> Self {
        Leave::Fault
    }
}

/// What an instruction answers: done, or why not.
pub(crate) type Ran<T = ()> = Result<T, Leave>;

/// One record, run against the state as it stands at `pc`. `next_pc` comes in as the address after
/// the instruction, and an instruction that branches writes where it goes.
///
/// Through a reference, and not as what this answers, by measurement: answered as `Ran<u32>` the
/// loop ran a function of scalar floating point a twentieth slower, and as an enum of "the next
/// instruction" and "this address" every arm set three registers for it. `docs/architecture.md`
/// has the numbers.
///
/// # Safety
///
/// `cx.base` is the base of a guest window (see [`memory`]), `cx.mwatch_hi` and `cx.null_page_faults`
/// point at the process's own, and `cx.check` is null or a [`Check`](crate::Check) nothing else is
/// using.
#[inline(always)]
pub(crate) unsafe fn execute<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    o: Op,
    pc: u32,
    next_pc: &mut u32,
) -> Ran {
    let cond = Cond::of(rec.cond);
    if !cond.always() && !cond_holds::<CHECK>(cx, cond) {
        return Ok(());
    }
    let flags = rec.flags;
    let setf = flags.sets_flags();
    let rd = rec.rd;
    // A scalar VFP instruction that is not an arm of this match, and a NEON one: each is sorted
    // here, where its opcode is named, and what is called is compiled for that one.
    macro_rules! vfp {
        ($which:expr) => {
            // SAFETY: `cx.base` is the window's base, by this function's contract.
            return unsafe { fp_op::<CHECK>(cx, rec, $which) }
        };
    }
    // And an instruction that reaches guest memory through one of the functions above.
    macro_rules! access {
        ($call:expr) => {
            // SAFETY: `cx.base` is the window's base, by this function's contract, which is the
            // contract of what is called.
            return unsafe { $call }
        };
    }
    macro_rules! vector {
        ($which:expr) => {
            // SAFETY: `cx.base` is the window's base, by this function's contract.
            return unsafe { neon::run::<CHECK>(cx, rec, $which) }
        };
    }
    // And a NEON one of those the loop does not answer itself, which is a call and nothing else.
    macro_rules! behind {
        ($which:expr) => {
            // SAFETY: `cx.base` is the window's base, by this function's contract.
            return unsafe { neon::run_behind::<CHECK>(cx, rec, $which) }
        };
    }
    match o {
        Op::Nop | Op::Pld => {}
        // DMB, DSB, ISB: sequential consistency is stronger than any of the three.
        Op::Barrier => fence(Ordering::SeqCst),
        Op::Mrs => {
            let v = cx.cpu.apsr();
            cx.cpu.set_reg(rd, v);
        }
        Op::Msr => {
            // Bit 2 of `extra`: the value is the constant in `imm`, not a register.
            let f = if rec.extra & 4 != 0 { rec.imm } else { cx.cpu.reg(rec.rm) };
            // APSR_nzcvq: the four flags and Q.
            if rec.extra & 1 != 0 {
                cx.cpu.set_flags((f >> 31) & 1 != 0, (f >> 30) & 1 != 0, (f >> 29) & 1 != 0, (f >> 28) & 1 != 0);
                if ios32_ir::answers::iphone() {
                    cx.cpu.ge = (cx.cpu.ge & !crate::state::Q) | (f & crate::state::Q);
                }
            }
            if rec.extra & 2 != 0 {
                cx.cpu.set_ge(f >> 16);
            }
        }
        Op::Clrex => cx.cpu.excl_valid = 0,

        // ---- moves and logic ----
        Op::Mov => mov::<CHECK>(cx, rec, next_pc, |v| v),
        Op::Mvn => mov::<CHECK>(cx, rec, next_pc, |v| !v),
        Op::Movw => cx.cpu.set_reg(rd, rec.imm & 0xFFFF),
        Op::Movt => {
            let old = cx.cpu.reg(rd);
            cx.cpu.set_reg(rd, (old & 0xFFFF) | ((rec.imm & 0xFFFF) << 16));
        }
        Op::And => logical::<CHECK>(cx, rec, next_pc, |a, b| a & b),
        Op::Orr => logical::<CHECK>(cx, rec, next_pc, |a, b| a | b),
        Op::Eor => logical::<CHECK>(cx, rec, next_pc, |a, b| a ^ b),
        Op::Bic => logical::<CHECK>(cx, rec, next_pc, |a, b| a & !b),
        Op::Orn => logical::<CHECK>(cx, rec, next_pc, |a, b| a | !b),
        Op::Tst => test::<CHECK>(cx, rec, |a, b| a & b),
        Op::Teq => test::<CHECK>(cx, rec, |a, b| a ^ b),

        // ---- add and subtract ----
        Op::Add => add_sub::<CHECK>(cx, rec, next_pc, Sum::Add),
        Op::Adc => add_sub::<CHECK>(cx, rec, next_pc, Sum::Adc),
        Op::Sub => add_sub::<CHECK>(cx, rec, next_pc, Sum::Sub),
        Op::Sbc => add_sub::<CHECK>(cx, rec, next_pc, Sum::Sbc),
        Op::Rsb => add_sub::<CHECK>(cx, rec, next_pc, Sum::Rsb),
        Op::Rsc => add_sub::<CHECK>(cx, rec, next_pc, Sum::Rsc),
        Op::Cmp => add_sub::<CHECK>(cx, rec, next_pc, Sum::Cmp),
        Op::Cmn => add_sub::<CHECK>(cx, rec, next_pc, Sum::Cmn),

        // ---- the shifts that are instructions of their own ----
        Op::Lsl => shift::<CHECK>(cx, rec, Shift::Lsl),
        Op::Lsr => shift::<CHECK>(cx, rec, Shift::Lsr),
        Op::Asr => shift::<CHECK>(cx, rec, Shift::Asr),
        Op::Ror => shift::<CHECK>(cx, rec, Shift::Ror),
        Op::Rrx => shift::<CHECK>(cx, rec, Shift::Rrx),

        // ---- multiplies ----
        Op::Mul => {
            let v = cx.cpu.reg(rec.rn).wrapping_mul(cx.cpu.reg(rec.rm));
            cx.cpu.set_reg(rd, v);
            if setf {
                cx.cpu.set_nz(v);
            }
        }
        Op::Mla => {
            let v = cx.cpu.reg(rec.rn).wrapping_mul(cx.cpu.reg(rec.rm)).wrapping_add(cx.cpu.reg(rec.rs));
            cx.cpu.set_reg(rd, v);
            if setf {
                cx.cpu.set_nz(v);
            }
        }
        Op::Mls => {
            let v = cx.cpu.reg(rec.rs).wrapping_sub(cx.cpu.reg(rec.rn).wrapping_mul(cx.cpu.reg(rec.rm)));
            cx.cpu.set_reg(rd, v);
        }
        Op::Umull => multiply_long_unsigned::<CHECK>(cx, rec, Accumulate::No),
        Op::Umlal => multiply_long_unsigned::<CHECK>(cx, rec, Accumulate::Yes),
        Op::Umaal => {
            // The largest it can be is 2^64 - 1.
            let p = u64::from(cx.cpu.reg(rec.rn))
                .wrapping_mul(u64::from(cx.cpu.reg(rec.rm)))
                .wrapping_add(u64::from(cx.cpu.reg(rd)))
                .wrapping_add(u64::from(cx.cpu.reg(rec.rs)));
            cx.cpu.set_reg(rd, p as u32);
            cx.cpu.set_reg(rec.rs, (p >> 32) as u32);
        }
        Op::Smull => multiply_long_signed(cx, rec, Accumulate::No),
        Op::Smlal => multiply_long_signed(cx, rec, Accumulate::Yes),
        Op::Sdiv => {
            let a = cx.cpu.reg(rec.rn) as i32;
            let b = cx.cpu.reg(rec.rm) as i32;
            // Division by nought is nought, and INT_MIN / -1 wraps.
            let v = match a.checked_div(b) {
                Some(q) => q as u32,
                None if b == 0 => 0,
                None => a as u32,
            };
            cx.cpu.set_reg(rd, v);
        }
        Op::Udiv => {
            let v = cx.cpu.reg(rec.rn).checked_div(cx.cpu.reg(rec.rm)).unwrap_or(0);
            cx.cpu.set_reg(rd, v);
        }
        Op::Smulbb => multiply_halves(cx, rec, Half::Low, Half::Low, Accumulate::No),
        Op::Smulbt => multiply_halves(cx, rec, Half::Low, Half::High, Accumulate::No),
        Op::Smultb => multiply_halves(cx, rec, Half::High, Half::Low, Accumulate::No),
        Op::Smultt => multiply_halves(cx, rec, Half::High, Half::High, Accumulate::No),
        Op::Smmul => multiply_most_significant(cx, rec, Onto::Nothing, Round::No),
        Op::Smmla => multiply_most_significant(cx, rec, Onto::Added, Round::No),
        Op::Smmls => multiply_most_significant(cx, rec, Onto::Subtracted, Round::No),
        Op::Smmulr => multiply_most_significant(cx, rec, Onto::Nothing, Round::Yes),
        Op::Smmlar => multiply_most_significant(cx, rec, Onto::Added, Round::Yes),
        Op::Smmlsr => multiply_most_significant(cx, rec, Onto::Subtracted, Round::Yes),
        Op::Smlabb => multiply_halves(cx, rec, Half::Low, Half::Low, Accumulate::Yes),
        Op::Smlabt => multiply_halves(cx, rec, Half::Low, Half::High, Accumulate::Yes),
        Op::Smlatb => multiply_halves(cx, rec, Half::High, Half::Low, Accumulate::Yes),
        Op::Smlatt => multiply_halves(cx, rec, Half::High, Half::High, Accumulate::Yes),
        Op::Smulwb => multiply_word_by_half(cx, rec, Half::Low, Accumulate::No),
        Op::Smulwt => multiply_word_by_half(cx, rec, Half::High, Accumulate::No),
        Op::Smlawb => multiply_word_by_half(cx, rec, Half::Low, Accumulate::Yes),
        Op::Smlawt => multiply_word_by_half(cx, rec, Half::High, Accumulate::Yes),
        Op::Smuad => multiply_dual(cx, rec, Halves::Straight, AddSub::Add, Accumulate::No),
        Op::Smuadx => multiply_dual(cx, rec, Halves::Crossed, AddSub::Add, Accumulate::No),
        Op::Smusd => multiply_dual(cx, rec, Halves::Straight, AddSub::Sub, Accumulate::No),
        Op::Smusdx => multiply_dual(cx, rec, Halves::Crossed, AddSub::Sub, Accumulate::No),
        Op::Smlad => multiply_dual(cx, rec, Halves::Straight, AddSub::Add, Accumulate::Yes),
        Op::Smladx => multiply_dual(cx, rec, Halves::Crossed, AddSub::Add, Accumulate::Yes),
        Op::Smlsd => multiply_dual(cx, rec, Halves::Straight, AddSub::Sub, Accumulate::Yes),
        Op::Smlsdx => multiply_dual(cx, rec, Halves::Crossed, AddSub::Sub, Accumulate::Yes),
        // And the 64-bit accumulating ones, low word in rd and high in rs.
        Op::Smlalbb => accumulate_long(cx, rec, |n, m| wide(low16(n), low16(m))),
        Op::Smlalbt => accumulate_long(cx, rec, |n, m| wide(low16(n), high16(m))),
        Op::Smlaltb => accumulate_long(cx, rec, |n, m| wide(high16(n), low16(m))),
        Op::Smlaltt => accumulate_long(cx, rec, |n, m| wide(high16(n), high16(m))),
        Op::Smlald => accumulate_long(cx, rec, |n, m| dual(n, m, Halves::Straight, AddSub::Add)),
        Op::Smlaldx => accumulate_long(cx, rec, |n, m| dual(n, m, Halves::Crossed, AddSub::Add)),
        Op::Smlsld => accumulate_long(cx, rec, |n, m| dual(n, m, Halves::Straight, AddSub::Sub)),
        Op::Smlsldx => accumulate_long(cx, rec, |n, m| dual(n, m, Halves::Crossed, AddSub::Sub)),
        Op::Ssat => saturate::<CHECK>(cx, rec, Sign::Signed),
        Op::Usat => saturate::<CHECK>(cx, rec, Sign::Unsigned),
        Op::Pkhbt => {
            let top = shift_value::<CHECK>(cx, rec.shift_type, cx.cpu.reg(rec.rm), u32::from(rec.shift_amt)).0;
            let v = (cx.cpu.reg(rec.rn) & 0xFFFF) | (top & 0xFFFF_0000);
            cx.cpu.set_reg(rd, v);
        }
        Op::Parallel => {
            let (v, ge) = parallel_add_sub(cx.cpu.reg(rec.rn), cx.cpu.reg(rec.rm), rec.imm);
            if let Some(ge) = ge {
                cx.cpu.set_ge(ge);
            }
            cx.cpu.set_reg(rd, v);
        }
        Op::Sel => {
            let n = cx.cpu.reg(rec.rn);
            let m = cx.cpu.reg(rec.rm);
            let ge = cx.cpu.ge;
            let mut out = 0u32;
            let mut i = 0u32;
            while i < 4 {
                let lane = 0xFFu32.wrapping_shl(i.wrapping_mul(8));
                out |= (if (ge.wrapping_shr(i)) & 1 != 0 { n } else { m }) & lane;
                i = i.wrapping_add(1);
            }
            cx.cpu.set_reg(rd, out);
        }
        Op::Usad8 => sum_of_differences(cx, rec, Accumulate::No),
        Op::Usada8 => sum_of_differences(cx, rec, Accumulate::Yes),
        Op::Qadd => saturating(cx, rec, AddSub::Add, Doubled::No),
        Op::Qsub => saturating(cx, rec, AddSub::Sub, Doubled::No),
        Op::Qdadd => saturating(cx, rec, AddSub::Add, Doubled::Yes),
        Op::Qdsub => saturating(cx, rec, AddSub::Sub, Doubled::Yes),
        // The shift is always arithmetic right; a missing one is #32.
        Op::Pkhtb => {
            let amount = if rec.shift_amt == 0 { 31 } else { u32::from(rec.shift_amt).min(31) };
            let bottom = (cx.cpu.reg(rec.rm) as i32).wrapping_shr(amount) as u32;
            let v = (cx.cpu.reg(rec.rn) & 0xFFFF_0000) | (bottom & 0xFFFF);
            cx.cpu.set_reg(rd, v);
        }

        // ---- bit fields and extensions ----
        Op::Clz => {
            let v = cx.cpu.reg(rec.rm).leading_zeros();
            cx.cpu.set_reg(rd, v);
        }
        Op::Rev => {
            let v = cx.cpu.reg(rec.rm).swap_bytes();
            cx.cpu.set_reg(rd, v);
        }
        Op::Rev16 => {
            let v = cx.cpu.reg(rec.rm);
            cx.cpu.set_reg(rd, ((v & 0x00FF_00FF) << 8) | ((v & 0xFF00_FF00) >> 8));
        }
        Op::Revsh => {
            let v = cx.cpu.reg(rec.rm);
            cx.cpu.set_reg(rd, i32::from((v as u16).swap_bytes() as i16) as u32);
        }
        Op::Rbit => {
            let v = cx.cpu.reg(rec.rm).reverse_bits();
            cx.cpu.set_reg(rd, v);
        }
        Op::Ubfx => bit_field_extract(cx, rec, Sign::Unsigned),
        Op::Sbfx => bit_field_extract(cx, rec, Sign::Signed),
        Op::Bfi => bit_field_write(cx, rec, Field::Insert),
        Op::Bfc => bit_field_write(cx, rec, Field::Clear),
        Op::Uxtb => extend::<CHECK>(cx, rec, Addend::None, |v| v & 0xFF),
        Op::Uxth => extend::<CHECK>(cx, rec, Addend::None, |v| v & 0xFFFF),
        Op::Sxtb => extend::<CHECK>(cx, rec, Addend::None, |v| i32::from(v as u8 as i8) as u32),
        Op::Sxth => extend::<CHECK>(cx, rec, Addend::None, |v| i32::from(v as u16 as i16) as u32),
        Op::Uxtab => extend::<CHECK>(cx, rec, Addend::Rn, |v| v & 0xFF),
        Op::Uxtah => extend::<CHECK>(cx, rec, Addend::Rn, |v| v & 0xFFFF),
        Op::Sxtab => extend::<CHECK>(cx, rec, Addend::Rn, |v| i32::from(v as u8 as i8) as u32),
        Op::Sxtah => extend::<CHECK>(cx, rec, Addend::Rn, |v| i32::from(v as u16 as i16) as u32),
        Op::Uxtb16 => extend_bytes_to_halves(cx, rec, Sign::Unsigned, Addend::None),
        Op::Sxtb16 => extend_bytes_to_halves(cx, rec, Sign::Signed, Addend::None),
        Op::Uxtab16 => extend_bytes_to_halves(cx, rec, Sign::Unsigned, Addend::Rn),
        Op::Sxtab16 => extend_bytes_to_halves(cx, rec, Sign::Signed, Addend::Rn),

        // ---- memory ----
        Op::Ldr => access!(memory_op::<CHECK>(cx, rec, Access::Ldr, pc, next_pc)),
        Op::Ldrb => access!(memory_op::<CHECK>(cx, rec, Access::Ldrb, pc, next_pc)),
        Op::Ldrh => access!(memory_op::<CHECK>(cx, rec, Access::Ldrh, pc, next_pc)),
        Op::Ldrsb => access!(memory_op::<CHECK>(cx, rec, Access::Ldrsb, pc, next_pc)),
        Op::Ldrsh => access!(memory_op::<CHECK>(cx, rec, Access::Ldrsh, pc, next_pc)),
        Op::Ldrd => access!(memory_op::<CHECK>(cx, rec, Access::Ldrd, pc, next_pc)),
        Op::Str => access!(memory_op::<CHECK>(cx, rec, Access::Str, pc, next_pc)),
        Op::Strb => access!(memory_op::<CHECK>(cx, rec, Access::Strb, pc, next_pc)),
        Op::Strh => access!(memory_op::<CHECK>(cx, rec, Access::Strh, pc, next_pc)),
        Op::Strd => access!(memory_op::<CHECK>(cx, rec, Access::Strd, pc, next_pc)),
        Op::Ldm => access!(multi_op::<CHECK>(cx, rec, true, next_pc)),
        Op::Stm => access!(multi_op::<CHECK>(cx, rec, false, next_pc)),
        Op::Ldrex => access!(load_exclusive(cx, rec, Exclusive::Word)),
        Op::Ldrexh => access!(load_exclusive(cx, rec, Exclusive::Half)),
        Op::Ldrexb => access!(load_exclusive(cx, rec, Exclusive::Byte)),
        Op::Ldrexd => {
            let addr = cx.cpu.reg(rec.rn).wrapping_add(rec.imm);
            crate::transfer::null_page(cx, addr)?;
            // SAFETY: as above.
            let v = unsafe { memory::ld64(cx.base, addr)? };
            cx.cpu.set_reg(rd, v as u32);
            cx.cpu.set_reg(rec.rs, (v >> 32) as u32);
            cx.cpu.excl_addr = addr;
            cx.cpu.excl_val = v as u32;
            cx.cpu.excl_val_hi = (v >> 32) as u32;
            cx.cpu.excl_size = 8;
            cx.cpu.excl_valid = 1;
        }
        Op::Strexd => {
            if !stores_are_ours::<CHECK>(cx) {
                return Err(Leave::Host);
            }
            let addr = cx.cpu.reg(rec.rn).wrapping_add(rec.imm);
            let v = u64::from(cx.cpu.reg(rec.rm)) | (u64::from(cx.cpu.reg(rec.rs)) << 32);
            // As STREX's (`store_exclusive`): the granule the reservation names, at any width.
            let same = cx.cpu.excl_addr == addr && cx.cpu.excl_size == 8;
            let loose = ios32_ir::answers::iphone() && !mutated::<CHECK>(cx, Mutation::StrexWidth);
            let mut ok = cx.cpu.excl_valid != 0 && crate::transfer::in_reserved_granule(cx, addr) && (same || loose);
            if ok {
                let was = if same {
                    u64::from(cx.cpu.excl_val) | (u64::from(cx.cpu.excl_val_hi) << 32)
                } else {
                    // SAFETY: as above.
                    unsafe { memory::ld64(cx.base, addr)? }
                };
                // SAFETY: as above.
                ok = unsafe { memory::cas64(cx.base, addr, was, v)? };
                if ok {
                    note_store::<CHECK>(cx, addr, 8, v);
                }
            }
            cx.cpu.set_reg(rd, u32::from(!ok));
            cx.cpu.excl_valid = 0;
        }
        Op::Swp => access!(swap::<CHECK>(cx, rec, Swapped::Word)),
        Op::Swpb => access!(swap::<CHECK>(cx, rec, Swapped::Byte)),
        Op::Strex => access!(store_exclusive::<CHECK>(cx, rec, Exclusive::Word)),
        Op::Strexh => access!(store_exclusive::<CHECK>(cx, rec, Exclusive::Half)),
        Op::Strexb => access!(store_exclusive::<CHECK>(cx, rec, Exclusive::Byte)),

        // ---- control flow ----
        Op::B => *next_pc = rec.imm.wrapping_add(cx.slide) & !1,
        Op::Bl => call::<CHECK>(cx, rec, pc, next_pc, Exchange::No),
        Op::BlxImm => call::<CHECK>(cx, rec, pc, next_pc, Exchange::Yes),
        Op::Bx => {
            let t = cx.cpu.reg(rec.rm);
            cx.want_mode = mode_of_target(t);
            *next_pc = t & !1;
        }
        Op::BlxReg => {
            let t = cx.cpu.reg(rec.rm);
            let ret = pc.wrapping_add(u32::from(rec.size));
            let lr = if flags.thumb() { ret | 1 } else { ret };
            if let Some(slot) = cx.cpu.r.get_mut(REG_LR) {
                *slot = lr;
            }
            cx.want_mode = mode_of_target(t);
            *next_pc = t & !1;
        }
        Op::Cbz => {
            if cx.cpu.reg(rec.rn) == 0 {
                *next_pc = rec.imm.wrapping_add(cx.slide) & !1;
            }
        }
        Op::Cbnz => {
            if cx.cpu.reg(rec.rn) != 0 {
                *next_pc = rec.imm.wrapping_add(cx.slide) & !1;
            }
        }
        Op::Tbb => access!(table_branch(cx, rec, pc, next_pc, Entry::Byte)),
        Op::Tbh => access!(table_branch(cx, rec, pc, next_pc, Entry::Half)),

        // ---- scalar floating point: loads, stores, moves and compares ----
        // Answered here rather than through `fp_op`, as the C++ answered them in its switch. None
        // of them is an instruction FPSCR's length applies to but the two moves between VFP
        // registers, which are answered here only while the length and the stride are nought.
        Op::Vldr => {
            // SAFETY: `cx.base` is the window's base, by this function's contract.
            return unsafe { fp_load_store::<CHECK>(cx, rec, true) };
        }
        Op::Vstr => {
            // SAFETY: as above.
            return unsafe { fp_load_store::<CHECK>(cx, rec, false) };
        }
        Op::VmovSToCore => {
            let v = cx.cpu.s(rec.rm);
            cx.cpu.set_reg(rd, v);
        }
        Op::VmovCoreToS => {
            let v = cx.cpu.reg(rec.rm);
            cx.cpu.set_s(rd, v);
        }
        Op::VmovDToCores => {
            let v = cx.cpu.d(rec.rm);
            cx.cpu.set_reg(rd, v as u32);
            cx.cpu.set_reg(rec.rs, (v >> 32) as u32);
        }
        Op::VmovCoresToD => {
            let v = u64::from(cx.cpu.reg(rec.rn)) | (u64::from(cx.cpu.reg(rec.rm)) << 32);
            cx.cpu.set_d(rd, v);
        }
        Op::VmovCoresToSs => {
            let (lo, hi) = (cx.cpu.reg(rec.rn), cx.cpu.reg(rec.rm));
            cx.cpu.set_s(rd, lo);
            cx.cpu.set_s(rd.wrapping_add(1), hi);
        }
        Op::VmovSsToCores => {
            let lo = cx.cpu.s(rec.rm);
            cx.cpu.set_reg(rd, lo);
            let hi = cx.cpu.s(rec.rm.wrapping_add(1));
            cx.cpu.set_reg(rec.rs, hi);
        }
        Op::Vmrs => {
            cx.cpu.take_fp_flags();
        }
        Op::VmrsCore => {
            // With the cumulative flags the thread has raised since they were written: FPSR's.
            let v = cx.cpu.fpscr_value() | if fp_mode::on() { fp_mode::raised() } else { 0 };
            cx.cpu.set_reg(rd, v);
        }
        Op::Vcmp => {
            fp_compare::<CHECK>(cx, rec);
        }
        Op::VmovReg => {
            if fp_vectors(&cx.cpu) {
                // SAFETY: as above.
                return unsafe { fp_op_vector::<CHECK>(cx, rec, Vfp::MoveRegister) };
            }
            fp_move::<CHECK>(cx, rec, FloatMove::Register);
        }
        Op::VmovImm => {
            if fp_vectors(&cx.cpu) {
                // SAFETY: as above.
                return unsafe { fp_op_vector::<CHECK>(cx, rec, Vfp::MoveImmediate) };
            }
            fp_move::<CHECK>(cx, rec, FloatMove::Immediate);
        }
        Op::Vldm => vfp!(Vfp::LoadBlock),
        Op::Vstm => vfp!(Vfp::StoreBlock),
        Op::Vmsr => vfp!(Vfp::WriteFpscr),
        Op::Vcvt => vfp!(Vfp::Convert),
        Op::VcvtFix => vfp!(Vfp::ConvertFixed),
        Op::VcvtF16 => vfp!(Vfp::ConvertHalf),
        Op::Vneg => vfp!(Vfp::Neg),
        Op::Vabs => vfp!(Vfp::Abs),
        Op::Vsqrt => vfp!(Vfp::Sqrt),
        Op::Vadd => vfp!(Vfp::Add),
        Op::Vsub => vfp!(Vfp::Sub),
        Op::Vmul => vfp!(Vfp::Mul),
        Op::Vnmul => vfp!(Vfp::Nmul),
        Op::Vdiv => vfp!(Vfp::Div),
        Op::Vmla => vfp!(Vfp::Mla),
        Op::Vmls => vfp!(Vfp::Mls),
        Op::Vnmla => vfp!(Vfp::Nmla),
        Op::Vnmls => vfp!(Vfp::Nmls),
        Op::Vfma => vfp!(Vfp::Fma),
        Op::Vfms => vfp!(Vfp::Fms),
        Op::Vfnma => vfp!(Vfp::Fnma),
        Op::Vfnms => vfp!(Vfp::Fnms),

        // ---- NEON: one function for the forms a compiler's float code is made of, and behind it
        // another for the rest ----
        Op::VnAdd => vector!(Neon::Arith(neon::Arith::Add)),
        Op::VnSub => vector!(Neon::Arith(neon::Arith::Sub)),
        Op::VnMul => vector!(Neon::Arith(neon::Arith::Mul)),
        Op::VnMla => vector!(Neon::Arith(neon::Arith::Mla)),
        Op::VnMls => vector!(Neon::Arith(neon::Arith::Mls)),
        Op::VnAnd => vector!(Neon::Bitwise(Bitwise::And)),
        Op::VnOrr => vector!(Neon::Bitwise(Bitwise::Orr)),
        Op::VnEor => vector!(Neon::Bitwise(Bitwise::Eor)),
        Op::VnBic => vector!(Neon::Bitwise(Bitwise::Bic)),
        Op::VnMvn => behind!(Neon::Bitwise(Bitwise::Mvn)),
        Op::VnBsl => behind!(Neon::Bitwise(Bitwise::Bsl)),
        Op::VnMin => vector!(Neon::Arith(neon::Arith::Min)),
        Op::VnMax => vector!(Neon::Arith(neon::Arith::Max)),
        Op::VnRhadd => vector!(Neon::Arith(neon::Arith::RoundingHalvingAdd)),
        Op::VnAddl => behind!(Neon::Long(neon::Long::Add)),
        Op::VnPadd => behind!(Neon::Pairwise(neon::Pairwise::Add)),
        Op::VnNeg => behind!(Neon::Sign(neon::Sign::Negate)),
        Op::VnAbs => behind!(Neon::Sign(neon::Sign::Absolute)),
        Op::VnCmp => behind!(Neon::Compare),
        Op::VnMovi => behind!(Neon::Broadcast(neon::Broadcast::Immediate)),
        Op::VnMov => vector!(Neon::Bitwise(Bitwise::Mov)),
        Op::VnDup => behind!(Neon::Broadcast(neon::Broadcast::Core)),
        Op::VnDupLane => behind!(Neon::Broadcast(neon::Broadcast::Lane)),
        Op::VnQmovn => behind!(Neon::SaturatingNarrow(neon::Shifted::No)),
        Op::VnMovn => behind!(Neon::Narrow(neon::Narrow::Move)),
        Op::VnRshr => behind!(Neon::RoundingShiftRight),
        Op::VnRshrn => behind!(Neon::Narrow(neon::Narrow::RoundingShift)),
        Op::VnUzp => behind!(Neon::Interleave(neon::Interleave::Unzip)),
        Op::VnZip => behind!(Neon::Interleave(neon::Interleave::Zip)),
        Op::VnTrn => behind!(Neon::Transpose),
        Op::VnExt => behind!(Neon::Extract),
        Op::VnRev => behind!(Neon::Reverse),
        Op::VnAddw => behind!(Neon::Wide(neon::AddSub::Add)),
        Op::VnRecpe => behind!(Neon::Estimate(neon::Reciprocal::Plain)),
        Op::VnRecps => behind!(Neon::Step(neon::Reciprocal::Plain)),
        Op::VnRsqrte => behind!(Neon::Estimate(neon::Reciprocal::Root)),
        Op::VnRsqrts => behind!(Neon::Step(neon::Reciprocal::Root)),
        Op::VnToCore => behind!(Neon::LaneToCore),
        Op::VnFromCore => behind!(Neon::CoreToLane),
        Op::VnLd1Dup => behind!(Neon::Element(neon::Element::LoadAndBroadcast)),
        Op::VnCvt => behind!(Neon::Convert),
        Op::VnLd1 => behind!(Neon::Registers(neon::Transfer::Load)),
        Op::VnSt1 => behind!(Neon::Registers(neon::Transfer::Store)),
        Op::VnSwp => behind!(Neon::Swap),
        Op::VnLd1Lane => behind!(Neon::Element(neon::Element::Load)),
        Op::VnSt1Lane => behind!(Neon::Element(neon::Element::Store)),
        Op::VnMull => behind!(Neon::MultiplyLong(neon::Into::Fresh)),
        Op::VnMlal => behind!(Neon::MultiplyLong(neon::Into::Added)),
        Op::VnMlsl => behind!(Neon::MultiplyLong(neon::Into::Subtracted)),
        Op::VnOrrImm => behind!(Neon::ImmediateBits(neon::SetClear::Set)),
        Op::VnBicImm => behind!(Neon::ImmediateBits(neon::SetClear::Clear)),
        Op::VnQrshrn => behind!(Neon::SaturatingNarrow(neon::Shifted::Yes)),
        Op::VnQadd => behind!(Neon::Saturating(neon::AddSub::Add)),
        Op::VnQsub => behind!(Neon::Saturating(neon::AddSub::Sub)),
        Op::VnTst => behind!(Neon::Test),
        Op::VnShr => behind!(Neon::Shift(neon::Direction::Right)),
        Op::VnLdn => behind!(Neon::Structures(neon::Structures::Load)),
        Op::VnStn => behind!(Neon::Structures(neon::Structures::Store)),
        Op::VnShl => behind!(Neon::Shift(neon::Direction::Left)),
        Op::VnShlReg => behind!(Neon::ShiftByRegister(neon::ByRegister::Plain)),
        Op::VnSra => behind!(Neon::ShiftRightAccumulate(neon::Rounding::Truncate)),
        Op::VnShrn => behind!(Neon::Narrow(neon::Narrow::Shift)),
        Op::VnShll => behind!(Neon::Lengthen(neon::Shifted::Yes)),
        Op::VnMovl => behind!(Neon::Lengthen(neon::Shifted::No)),
        Op::VnSubl => behind!(Neon::Long(neon::Long::Sub)),
        Op::VnSubw => behind!(Neon::Wide(neon::AddSub::Sub)),
        Op::VnAddhn => behind!(Neon::HighHalf),
        Op::VnPaddl => behind!(Neon::PairwiseLong(neon::Accumulate::No)),
        Op::VnPadal => behind!(Neon::PairwiseLong(neon::Accumulate::Yes)),
        Op::VnPmax => behind!(Neon::Pairwise(neon::Pairwise::Max)),
        Op::VnPmin => behind!(Neon::Pairwise(neon::Pairwise::Min)),
        Op::VnAbd => behind!(Neon::Difference(neon::Accumulate::No)),
        Op::VnOrn => behind!(Neon::Bitwise(Bitwise::Orn)),
        Op::VnBit => behind!(Neon::Bitwise(Bitwise::Bit)),
        Op::VnBif => behind!(Neon::Bitwise(Bitwise::Bif)),
        Op::VnSli => behind!(Neon::ShiftInsert(neon::Direction::Left)),
        Op::VnSri => behind!(Neon::ShiftInsert(neon::Direction::Right)),
        Op::VnTbl => behind!(Neon::Table(neon::Miss::Zero)),
        Op::VnTbx => behind!(Neon::Table(neon::Miss::Keep)),
        Op::VnCvtFix => behind!(Neon::ConvertFixed),
        Op::VnFma => vector!(Neon::Arith(neon::Arith::Fma)),
        Op::VnFms => vector!(Neon::Arith(neon::Arith::Fms)),
        Op::VnHadd => behind!(Neon::Halving(neon::AddSub::Add)),
        Op::VnHsub => behind!(Neon::Halving(neon::AddSub::Sub)),
        Op::VnQshrn => behind!(Neon::SaturatingShiftNarrow),
        Op::VnRsra => behind!(Neon::ShiftRightAccumulate(neon::Rounding::Round)),
        Op::VnRshlReg => behind!(Neon::ShiftByRegister(neon::ByRegister::Rounding)),
        Op::VnQshl => behind!(Neon::SaturatingShiftLeft),
        Op::VnQshlReg => behind!(Neon::ShiftByRegister(neon::ByRegister::Saturating)),
        Op::VnQrshlReg => behind!(Neon::ShiftByRegister(neon::ByRegister::SaturatingRounding)),
        Op::VnQdmulh => behind!(Neon::DoublingHigh(neon::Rounding::Truncate)),
        Op::VnQrdmulh => behind!(Neon::DoublingHigh(neon::Rounding::Round)),
        Op::VnQdmull => behind!(Neon::Long(neon::Long::DoublingMultiply)),
        Op::VnQdmlal => behind!(Neon::Long(neon::Long::DoublingMultiplyAdded)),
        Op::VnQdmlsl => behind!(Neon::Long(neon::Long::DoublingMultiplySubtracted)),
        Op::VnAbdl => behind!(Neon::Long(neon::Long::Difference)),
        Op::VnAbal => behind!(Neon::Long(neon::Long::DifferenceAccumulated)),
        Op::VnAba => behind!(Neon::Difference(neon::Accumulate::Yes)),
        Op::VnClz => behind!(Neon::Count(neon::Count::LeadingZeros)),
        Op::VnCls => behind!(Neon::Count(neon::Count::LeadingSigns)),
        Op::VnCnt => behind!(Neon::Count(neon::Count::Ones)),
        Op::VnQabs => behind!(Neon::SaturatingSign(neon::Sign::Absolute)),
        Op::VnQneg => behind!(Neon::SaturatingSign(neon::Sign::Negate)),
        Op::VnCvtF16 => behind!(Neon::ConvertHalf),
        Op::VnLdnLane => behind!(Neon::Structures(neon::Structures::LoadLane)),
        Op::VnStnLane => behind!(Neon::Structures(neon::Structures::StoreLane)),
        Op::VnLdnDup => behind!(Neon::Structures(neon::Structures::LoadAndBroadcast)),

        // TPIDRURO: the base of the running context's TSD array, which is the host's to say --
        // through the function the state is handed a pointer to -- and nought where no bridge has
        // said. A device keeps the CPU number in the low two bits and every reader masks them
        // off, so none are set.
        Op::MrcTpidruro => {
            // SAFETY: `tls_base` is null or points at the process's own pointer to that function,
            // alive for the process; the function takes nothing and touches no state of this side.
            let base = match unsafe { cx.tls_base.as_ref() } {
                // SAFETY: as above.
                Some(Some(ask)) => unsafe { ask() },
                Some(None) | None => 0,
            };
            cx.cpu.set_reg(rd, base);
        }
        // TPIDRURW: a word of the thread's that user code reads and writes, in the register file
        // (`registers::TPIDRURW`).
        Op::MrcTpidrurw => {
            let v = cx.cpu.reg(TPIDRURW);
            cx.cpu.set_reg(rd, v);
        }
        Op::McrTpidrurw => {
            let v = cx.cpu.reg(rec.rm);
            cx.cpu.set_reg(TPIDRURW, v);
        }

        // ---- what the lowering could not name. The run stops here, with the reason.
        Op::Unsupported => return Err(Leave::Refused(Refusal::Unsupported)),
        Op::VfpTodo | Op::NeonTodo => return Err(Leave::Refused(Refusal::SimdNotLowered)),

        // ---- what is the host's to run. Nothing is here by default: an opcode this match does
        // not name does not build.
        //
        // SVC, BKPT, UDF: the stops. Each ends the run with a reason, a pc and a report that are
        //   the loop's that owns the bridge, and an SVC is first the kernel's question, which the
        //   host answers for a few numbers.
        Op::Svc | Op::Bkpt | Op::Udf => return Err(Leave::Host),
    }
    Ok(())
}

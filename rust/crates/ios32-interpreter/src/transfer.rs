//! The instructions that load and store: the ten of one or two registers, the block moves, the
//! exclusive pairs and SWP. Every access is one of the `memory` module's, and a fault is an answer
//! (`Leave::Fault`) with the registers as the C++ would have left them.

use ios32_ir::{Flags, REG_PC, Record, answers};

use crate::branch::mode_of_target;
use crate::check::{Mutation, mutated, note_store};
use crate::execute::{Leave, Ran};
use crate::integer::{Shift, shift_value};
use crate::memory::{self, Fault};
use crate::state::Interpreter;

/// Which way a block move goes, and whether its base moves before each word or after:
/// `ios32::IrLdmMode`, the `extra` of LDM and STM.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Block {
    IncrementAfter,
    IncrementBefore,
    DecrementAfter,
    DecrementBefore,
}

impl Block {
    /// The order a record names, if it names one. A number past the four is no lowering's.
    #[inline(always)]
    pub(crate) const fn of(extra: u8) -> Option<Block> {
        match extra {
            0 => Some(Block::IncrementAfter),
            1 => Some(Block::IncrementBefore),
            2 => Some(Block::DecrementAfter),
            3 => Some(Block::DecrementBefore),
            4.. => None,
        }
    }
}

/// Whether a store may be made by this instantiation. The observed one makes every store, and
/// reports those a memory watch covers (`check::note_store`). The plain one compiles no report,
/// so it makes none while any watch is armed: a slice begun with one armed is not run in it, and
/// a store that finds one armed since is the host's to run, through the observed instantiation.
#[inline(always)]
pub(crate) fn stores_are_ours<const CHECK: bool>(cx: &Interpreter) -> bool {
    // SAFETY: the pointer is to the process's watch bound, set when the interpreter was made and
    // alive for the process; a racing write of it by the thread that arms a watch is a word.
    CHECK || unsafe { cx.mwatch_hi.read_volatile() == 0 }
}

/// Whether a load at `addr` is the fault a device takes at a read of the null page, which is
/// `__PAGEZERO` there and never the guest's to read. The host's page can be: where an image's first
/// segment starts at 0x1000 on a host page of 16 KB, the page under it maps the null page too (see
/// `kNullPoison`), so every load asks first -- whatever its form, of the lowest address it reads,
/// which is the one a device faults at. Nothing is read; the fault is `Leave::NullPage`, at `addr`,
/// and goes to the guest's SIGSEGV handler where it has one, as any fault does. The switch is on
/// for every guest: a harness that steps a record by itself, or holds the engines to what they read
/// there, turns it off.
#[inline(always)]
pub(crate) fn null_page_fault(cx: &Interpreter, addr: u32) -> bool {
    // SAFETY: as the watch bound: the process's switch, alive for the process.
    addr < 0x1000 && unsafe { cx.null_page_faults.read_volatile() } != 0
}

/// The same as an answer: `Leave::NullPage` at `addr` where it is that fault, with `fault_addr`
/// set, and nothing changed.
#[inline(always)]
pub(crate) fn null_page(cx: &mut Interpreter, addr: u32) -> Ran {
    if null_page_fault(cx, addr) {
        cx.fault_addr = addr;
        return Err(Leave::NullPage);
    }
    Ok(())
}

/// The reservation granule LDREX and STREX keep, in bytes. An iPhone 5 lets an STREX through to
/// the other word of the LDREX's doubleword and not to a word 128 bytes on, and a store between
/// to either word of the doubleword ends the reservation; how far its granule reaches between the
/// two is not asked. The least the answers allow is taken: a store this treats as the
/// reservation's ends it, and one too far ends nothing the device would have kept.
pub(crate) const RESERVATION_GRANULE: u32 = 8;

/// Whether `addr` is in the granule the reservation is of.
#[inline(always)]
pub(crate) fn in_reserved_granule(cx: &Interpreter, addr: u32) -> bool {
    (addr ^ cx.cpu.excl_addr) & !(RESERVATION_GRANULE - 1) == 0
}

/// What a store of this thread's does to its reservation: one of the `size` bytes at `addr` in
/// the granule, and an STREX after it fails. An iPhone 5's does, whether the value stored is the
/// one there already or not -- the compare-and-swap an STREX is here could not tell that store
/// from none.
#[inline(always)]
pub(crate) fn stored_over_reservation(cx: &mut Interpreter, addr: u32, size: u32) {
    if cx.cpu.excl_valid != 0
        && (in_reserved_granule(cx, addr) || in_reserved_granule(cx, addr.wrapping_add(size.wrapping_sub(1))))
        && answers::iphone()
    {
        cx.cpu.excl_valid = 0;
    }
}

#[inline(always)]
pub(crate) unsafe fn store32<const CHECK: bool>(cx: &mut Interpreter, addr: u32, v: u32) -> Result<(), Fault> {
    stored_over_reservation(cx, addr, 4);
    note_store::<CHECK>(cx, addr, 4, u64::from(v));
    // SAFETY: `cx.base` is the window's base, by the contract of `execute`.
    unsafe { memory::st32(cx.base, addr, v) }
}

/// Which of the ten loads and stores of one or two registers a record is.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Access {
    Ldr,
    Ldrb,
    Ldrh,
    Ldrsb,
    Ldrsh,
    Ldrd,
    Str,
    Strb,
    Strh,
    Strd,
}

impl Access {
    pub(crate) const fn loads(self) -> bool {
        match self {
            Access::Ldr | Access::Ldrb | Access::Ldrh | Access::Ldrsb | Access::Ldrsh | Access::Ldrd => true,
            Access::Str | Access::Strb | Access::Strh | Access::Strd => false,
        }
    }
}

/// The offset of a load or store of a word in the form most are in, decoded from the record, and
/// `None` for any other, which [`memory_op`] answers whole: at a constant added to rn,
/// pre-indexed, with nothing written back, and not a load of the pc -- its flags but the
/// instruction set's are `PREINDEX` alone and its rd is not the pc. [`load_word`] and
/// [`store_word`] are the arms, which read nothing of the record.
#[inline(always)]
pub(crate) fn word_offset(rec: &Record, access: Access) -> Option<u32> {
    #[cfg(test)]
    if !crate::integer::decoded() {
        return None;
    }
    (matches!(access, Access::Ldr | Access::Str)
        && rec.rd != REG_PC
        && rec.flags.bits() & !Flags::THUMB.bits() == Flags::PREINDEX.bits())
    .then_some(rec.imm)
}

/// LDR of a word at rn plus `offset` into rd, with what a load asks first: the null page's fault.
///
/// # Safety
///
/// `cx.base` is the window's base, by the contract of `execute`.
#[inline(always)]
pub(crate) unsafe fn load_word(cx: &mut Interpreter, rd: u8, rn: u8, offset: u32) -> Ran {
    let addr = cx.cpu.reg(rn).wrapping_add(offset);
    if null_page_fault(cx, addr) {
        cx.fault_addr = addr;
        return Err(Leave::NullPage);
    }
    // SAFETY: the window's base, by this function's contract.
    let v = unsafe { memory::ld32(cx.base, addr)? };
    cx.cpu.set_reg(rd, v);
    Ok(())
}

/// STR of rd as a word at rn plus `offset`, told of first in the observing instantiation. Whether
/// the store is this side's to make at all is asked before (`stores_are_ours`).
///
/// # Safety
///
/// As [`load_word`].
#[inline(always)]
pub(crate) unsafe fn store_word<const CHECK: bool>(cx: &mut Interpreter, rd: u8, rn: u8, offset: u32) -> Ran {
    let addr = cx.cpu.reg(rn).wrapping_add(offset);
    let v = cx.cpu.reg(rd);
    // SAFETY: as above.
    unsafe { store32::<CHECK>(cx, addr, v)? };
    Ok(())
}

/// The ten loads and stores of one or two registers.
#[inline(always)]
pub(crate) unsafe fn memory_op<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    access: Access,
    pc: u32,
    next_pc: &mut u32,
) -> Ran {
    let flags = rec.flags;
    let is_load = access.loads();
    if !is_load && !stores_are_ours::<CHECK>(cx) {
        return Err(Leave::Host);
    }
    // Which instruction a fault is to be blamed on.
    cx.stop_pc = pc;
    // The form most loads and stores of a word are in, decoded and answered with nothing else
    // asked (`docs/architecture.md`, "An arm's commonest form first").
    if let Some(offset) = word_offset(rec, access) {
        // SAFETY: `cx.base` is the window's base, by the contract of `execute`.
        return unsafe {
            if is_load {
                load_word(cx, rec.rd, rec.rn, offset)
            } else {
                store_word::<CHECK>(cx, rec.rd, rec.rn, offset)
            }
        };
    }
    let base;
    let mut offset = 0u32;
    if flags.absolute() {
        // A pc-relative literal, resolved when the image was lowered, at the address it was built
        // for.
        base = rec.imm.wrapping_add(cx.slide);
    } else {
        base = cx.cpu.reg(rec.rn);
        offset = if flags.reg_operand() {
            let v = cx.cpu.reg(rec.rm);
            if rec.shift_type == Shift::NONE {
                v
            } else {
                shift_value::<CHECK>(cx, rec.shift_type, v, u32::from(rec.shift_amt)).0
            }
        } else {
            rec.imm
        };
    }
    let signed_offset = if flags.subtract() { 0u32.wrapping_sub(offset) } else { offset };
    let addr = if !flags.absolute() && flags.preindex() { base.wrapping_add(signed_offset) } else { base };
    if is_load && null_page_fault(cx, addr) {
        cx.fault_addr = addr;
        return Err(Leave::NullPage);
    }
    let memory = cx.base;
    let rd = rec.rd;
    // SAFETY: `memory` is the window's base, by the contract of `execute`.
    unsafe {
        match access {
            Access::Ldr => {
                let v = memory::ld32(memory, addr)?;
                cx.cpu.set_reg(rd, v);
            }
            Access::Ldrb => {
                let v = memory::ld8(memory, addr)?;
                cx.cpu.set_reg(rd, u32::from(v));
            }
            Access::Ldrh => {
                let v = memory::ld16(memory, addr)?;
                cx.cpu.set_reg(rd, u32::from(v));
            }
            Access::Ldrsb => {
                let v = memory::ld8(memory, addr)?;
                cx.cpu.set_reg(rd, i32::from(v as i8) as u32);
            }
            Access::Ldrsh => {
                let v = memory::ld16(memory, addr)?;
                cx.cpu.set_reg(rd, i32::from(v as i16) as u32);
            }
            Access::Ldrd => {
                let v = memory::ld32(memory, addr)?;
                cx.cpu.set_reg(rd, v);
                let w = memory::ld32(memory, addr.wrapping_add(4))?;
                cx.cpu.set_reg(rec.rs, w);
            }
            Access::Str => {
                let v = cx.cpu.reg(rd);
                store32::<CHECK>(cx, addr, v)?;
            }
            Access::Strb => {
                let v = cx.cpu.reg(rd);
                if mutated::<CHECK>(cx, Mutation::StrbWide) {
                    store32::<CHECK>(cx, addr, v)?;
                } else {
                    stored_over_reservation(cx, addr, 1);
                    note_store::<CHECK>(cx, addr, 1, u64::from(v as u8));
                    memory::st8(memory, addr, v as u8)?;
                }
            }
            Access::Strh => {
                let v = cx.cpu.reg(rd);
                stored_over_reservation(cx, addr, 2);
                note_store::<CHECK>(cx, addr, 2, u64::from(v as u16));
                memory::st16(memory, addr, v as u16)?;
            }
            Access::Strd => {
                let v = cx.cpu.reg(rd);
                store32::<CHECK>(cx, addr, v)?;
                let w = cx.cpu.reg(rec.rs);
                store32::<CHECK>(cx, addr.wrapping_add(4), w)?;
            }
        }
    }
    if flags.writeback() && !flags.absolute() {
        let wb = if flags.preindex() { addr } else { base.wrapping_add(signed_offset) };
        if !(mutated::<CHECK>(cx, Mutation::Writeback) && !flags.preindex()) {
            cx.cpu.set_reg(rec.rn, wb);
        }
    }
    // `ldr pc, [...]` is a return or a computed jump.
    if access == Access::Ldr && rd == REG_PC {
        let t = cx.cpu.reg(REG_PC);
        cx.want_mode = mode_of_target(t);
        *next_pc = t & !1;
    }
    Ok(())
}

/// LDM and STM.
#[inline(always)]
pub(crate) unsafe fn multi_op<const CHECK: bool>(
    cx: &mut Interpreter,
    rec: &Record,
    load: bool,
    next_pc: &mut u32,
) -> Ran {
    if !load && !stores_are_ours::<CHECK>(cx) {
        return Err(Leave::Host);
    }
    let mask = rec.imm;
    let span = mask.count_ones().wrapping_mul(4);
    let base = cx.cpu.reg(rec.rn);
    // An order that is none of the four neither decrements nor goes before: it moves as
    // increment-after does.
    let order = Block::of(rec.extra);
    let decrement = matches!(order, Some(Block::DecrementAfter | Block::DecrementBefore));
    let before = matches!(order, Some(Block::IncrementBefore | Block::DecrementBefore));
    // Registers always transfer in increasing order from the lowest address, whichever way the
    // base moves.
    let mut addr = if !decrement {
        if before { base.wrapping_add(4) } else { base }
    } else if before {
        base.wrapping_sub(span)
    } else {
        base.wrapping_sub(span).wrapping_add(4)
    };
    if mutated::<CHECK>(cx, Mutation::LdmDb) && order == Some(Block::DecrementBefore) {
        addr = addr.wrapping_add(4);
    }
    // The null page's question, of the first word, which is the lowest.
    if load && mask & 0xFFFF != 0 {
        null_page(cx, addr)?;
    }
    let memory = cx.base;
    let mut bits = mask & 0xFFFF;
    while bits != 0 {
        let r = bits.trailing_zeros() as u8;
        // SAFETY: `memory` is the window's base, by the contract of `execute`.
        unsafe {
            if load {
                let v = memory::ld32(memory, addr)?;
                if r == REG_PC {
                    cx.want_mode = mode_of_target(v);
                    *next_pc = v & !1;
                } else {
                    cx.cpu.set_reg(r, v);
                }
            } else {
                let v = cx.cpu.reg(r);
                store32::<CHECK>(cx, addr, v)?;
            }
        }
        addr = addr.wrapping_add(4);
        bits &= bits.wrapping_sub(1);
    }
    // A load into its own base keeps what it loaded: the architecture leaves LDM with a
    // write-back and the base in its list UNPREDICTABLE, and an iPhone 5 leaves the word,
    // whether the base is the lowest of the list, between or the highest (`ldmia r0!, {r0, r1}`
    // leaves r0 the first word). A store of the base stores the base as it was, above.
    if rec.flags.writeback() && !(load && (mask >> (rec.rn & 15)) & 1 != 0 && answers::iphone()) {
        let wb = if decrement { base.wrapping_sub(span) } else { base.wrapping_add(span) };
        cx.cpu.set_reg(rec.rn, wb);
    }
    Ok(())
}

/// What SWP exchanges: a word, or for SWPB a byte.
#[derive(Clone, Copy)]
pub(crate) enum Swapped {
    Word,
    Byte,
}

/// SWP and SWPB, the unconditional swap: read the word, put rm there, answer the old value, in
/// one access.
///
/// # Safety
///
/// As [`load_exclusive`], and `cx.check` is null or a `Check` nothing else is using.
#[inline(never)]
pub(crate) unsafe fn swap<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, swapped: Swapped) -> Ran {
    if !stores_are_ours::<CHECK>(cx) {
        return Err(Leave::Host);
    }
    let addr = cx.cpu.reg(rec.rn);
    let v = cx.cpu.reg(rec.rm);
    // SAFETY: `cx.base` is the window's base, by this function's contract.
    let (old, size, put) = unsafe {
        match swapped {
            Swapped::Word => (memory::xchg32(cx.base, addr, v)?, 4, v),
            Swapped::Byte => (u32::from(memory::xchg8(cx.base, addr, v as u8)?), 1, u32::from(v as u8)),
        }
    };
    // Told of once it is made, as the C++ told of an exchange.
    note_store::<CHECK>(cx, addr, size, u64::from(put));
    cx.cpu.set_reg(rec.rd, old);
    Ok(())
}

/// How much an exclusive pair reads and writes: LDREXB and STREXB a byte, the H forms two, the
/// plain ones a word. The doubleword pair is an arm of its own in `execute`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Exclusive {
    Byte,
    Half,
    Word,
}

impl Exclusive {
    /// The width as `CpuState::excl_size` keeps it, in bytes.
    pub(crate) const fn bytes(self) -> u8 {
        match self {
            Exclusive::Byte => 1,
            Exclusive::Half => 2,
            Exclusive::Word => 4,
        }
    }
}

/// LDREX of one, two or four bytes.
///
/// # Safety
///
/// `cx.base` is the base of a guest window.
#[inline(always)]
pub(crate) unsafe fn load_exclusive(cx: &mut Interpreter, rec: &Record, width: Exclusive) -> Ran {
    let addr = cx.cpu.reg(rec.rn).wrapping_add(rec.imm);
    null_page(cx, addr)?;
    let memory = cx.base;
    // SAFETY: `memory` is the window's base, by this function's contract.
    let v = unsafe {
        match width {
            Exclusive::Word => memory::ld32(memory, addr)?,
            Exclusive::Half => u32::from(memory::ld16(memory, addr)?),
            Exclusive::Byte => u32::from(memory::ld8(memory, addr)?),
        }
    };
    cx.cpu.set_reg(rec.rd, v);
    // Recorded after the load, which is what can fault.
    cx.cpu.excl_addr = addr;
    cx.cpu.excl_val = v;
    cx.cpu.excl_size = width.bytes();
    cx.cpu.excl_valid = 1;
    Ok(())
}

/// STREX of one, two or four bytes, as an iPhone 5's monitor answers: it is made while this
/// thread's reservation holds and names the granule the address is in, at whatever width the
/// LDREX was (a word's LDREX and a byte's STREX, a halfword's LDREX and a word's STREX, both go
/// through) and at either word of the granule. Where the address and the width are the LDREX's,
/// the word still being what the LDREX read is asked in the same compare-and-swap, which is how
/// another thread's store between is seen; elsewhere in the granule the bytes there now are what
/// is compared, and only a store at the same instant is.
///
/// # Safety
///
/// As [`load_exclusive`], and `cx.check` is null or a `Check` nothing else is using.
#[inline(always)]
pub(crate) unsafe fn store_exclusive<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, width: Exclusive) -> Ran {
    if !stores_are_ours::<CHECK>(cx) {
        return Err(Leave::Host);
    }
    let addr = cx.cpu.reg(rec.rn).wrapping_add(rec.imm);
    let v = cx.cpu.reg(rec.rm);
    let same = cx.cpu.excl_addr == addr && cx.cpu.excl_size == width.bytes();
    // Where the answers are execute()'s (`ios32_ir::answers`), the address and the width are the
    // LDREX's or there is no store; the mutation is each monitor's mistake: the iPhone's made
    // execute()'s, and execute()'s letting a byte through on a word's reservation.
    let loose = if answers::iphone() {
        !mutated::<CHECK>(cx, Mutation::StrexWidth)
    } else {
        width == Exclusive::Byte && cx.cpu.excl_addr == addr && mutated::<CHECK>(cx, Mutation::StrexWidth)
    };
    let mut ok = cx.cpu.excl_valid != 0 && in_reserved_granule(cx, addr) && (same || loose);
    if ok {
        let memory = cx.base;
        // SAFETY: `memory` is the window's base, by this function's contract.
        ok = unsafe {
            let was = if same {
                cx.cpu.excl_val
            } else {
                match width {
                    Exclusive::Word => memory::ld32(memory, addr)?,
                    Exclusive::Half => u32::from(memory::ld16(memory, addr)?),
                    Exclusive::Byte => u32::from(memory::ld8(memory, addr)?),
                }
            };
            match width {
                Exclusive::Word => memory::cas32(memory, addr, was, v)?,
                Exclusive::Half => memory::cas16(memory, addr, was as u16, v as u16)?,
                Exclusive::Byte => memory::cas8(memory, addr, was as u8, v as u8)?,
            }
        };
        if ok {
            let put = match width {
                Exclusive::Word => v,
                Exclusive::Half => u32::from(v as u16),
                Exclusive::Byte => u32::from(v as u8),
            };
            note_store::<CHECK>(cx, addr, u32::from(width.bytes()), u64::from(put));
        }
    }
    cx.cpu.set_reg(rec.rd, u32::from(!ok));
    cx.cpu.excl_valid = 0;
    Ok(())
}

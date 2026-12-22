//! FPSCR's mode on the host's FPCR.
//!
//! An armv7 iPhone starts every thread with FPSCR 0x03000000 -- flush to zero, the default NaN,
//! to nearest -- and NEON's arithmetic runs under ARMv7's standard value of those three whatever
//! FPSCR says. The host's FPCR has FPSCR's rounding mode (bits 22-23), FZ (24), DN (25) and AHP
//! (26) at the same places, and the host's scalar and vector instructions answer under them as
//! the guest's did, so while guest code runs the host's FPCR carries the guest's five bits
//! ([`mirrored`]): scalar VFP is then the host's instruction under the guest's own mode, and NEON
//! under the default mode is the host's under that same FPCR. A NEON float instruction under a
//! mode that is not the default runs between two writes of FPCR, to the standard value and back
//! ([`neon_off_standard`], `neon`); a block of the JIT's with one in it is not entered then.
//!
//! The mode is put in where a run first needs it and not where the run begins ([`PENDING`],
//! [`live`]): a run of guest code from the host's call or a stop's return to the next stop is
//! often a few integer instructions -- a getter, a stub and its trap -- and a write that changes
//! FPCR is some thirty cycles, serialising, and another to put the host's back. The C++ marks
//! FPSCR as pending where a run begins and puts the host's FPCR back wherever control leaves the
//! guest for code of the host's, if the run put the guest's in (`ios32::FpGuestScope`,
//! core/include/ios32/fp_mode.h); here are what puts it in -- the first record of VFP's
//! arithmetic, compares or conversions, the first of NEON's, the first import of libm's or
//! libgcc's floats the loop answers, a stand-in -- and VMSR, which changes the mode in the middle
//! of a run, and the NEON bracket. The imports the loop answers itself run under the guest's
//! mode, as the device's ran under the caller's FPSCR.
//!
//! The cumulative flags are the thread's FPSR's while guest code runs, which has IOC, DZC, OFC,
//! UFC, IXC and IDC where FPSCR has them: VMRS reads them there ([`FLAGS`]) and VMSR writes them
//! there. The host's code on the same thread raises its flags into the same register, as a
//! framework did into the caller's FPSCR on the device. QC is one of them too, at the same bit:
//! a saturating NEON instruction the host runs -- the JIT's narrowings, the interpreter's
//! `sqxtn` -- sets it there, and a lane the interpreter saturates as a number sets it in the
//! stored FPSCR (`Cpu::fpscr`, [`QC`]); VMRS reads the two together and VMSR writes both.
//!
//! `IOS32_FP_MODE=0` is the interpreter as it was before any of this: no write of FPCR or FPSR,
//! FPSCR read for VCVTR's rounding and nothing else, and every thread starting at FPSCR 0. The
//! C++ reads the variable once a process and says it here ([`set`]).
//!
//! The writes are `asm!` that is not `nomem`, so that no guest access the compiler has is moved
//! across one: the operands of an instruction under the standard value are loaded after it is
//! written and its result is stored before it is written back.

use core::arch::asm;
use core::sync::atomic::{AtomicBool, AtomicU8, Ordering};

/// FPSCR's bits that are FPCR's at the same places: RMode, FZ, DN and AHP.
pub const MIRRORED: u32 = 0x07C0_0000;
/// Of those, what ARMv7's standard value fixes for NEON: RMode, FZ and DN. AHP is FPSCR's for
/// NEON's half-precision conversions too.
pub const NEON_FIXED: u32 = 0x03C0_0000;
/// The standard value of them, flush to zero and the default NaN, to nearest: and FPSCR as an
/// armv7 iPhone starts every thread with it (iOS 9.0.2, an iPhone 5: the main thread, a pthread
/// whatever its maker's FPSCR, a queue's worker).
pub const STANDARD: u32 = 0x0300_0000;
/// AHP: alternative half precision.
pub const AHP: u32 = 0x0400_0000;
/// RMode, FPSCR's and FPCR's: the rounding mode, to nearest where nought.
pub const RMODE: u32 = 0x00C0_0000;
/// A bit of the stored FPSCR that is none of the register's -- bits 28 to 31 of the field are
/// nought, the four flags being kept apart -- set while a run of guest code is under way and the
/// host's FPCR is still the host's own: the guest's mode is put in by [`live`] where the run's
/// first instruction that answers under it is about to run. Set and cleared by the C++'s
/// `FpGuestScope` around a run, and clear outside one, so that nothing that reads the field
/// between runs sees it. It is where it is so that the questions already asked of FPSCR ask it
/// too, in the same instructions: VFP's of the length and stride ([`crate::vfp::fp_vectors`]),
/// NEON's of the standard value ([`neon_off_standard`]), and a block's of the JIT's.
pub const PENDING: u32 = 0x1000_0000;
/// The cumulative flags FPSR has where FPSCR has them: IOC, DZC, OFC, UFC, IXC and IDC, and QC.
pub const FLAGS: u32 = 0x0800_009F;
/// FPSCR.QC, which NEON's saturating integers set: FPSR's at the same bit.
pub const QC: u32 = 0x0800_0000;

static ON: AtomicBool = AtomicBool::new(true);
static MUTATION: AtomicU8 = AtomicU8::new(0);

/// A mistake the mode makes when told to, so that a check can be seen to catch it: m32run's
/// `--fp-mutate KIND`, by the numbers `IOS32_FP_MUTATE_*` of core/include/ios32/rust/interpreter.h
/// give. Never set in the app.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum Mutation {
    None = 0,
    /// A run ends with the guest's mode left in FPCR (the C++'s).
    Exit = 1,
    /// A fault's landing pad leaves FPCR as the fault found it (the C++'s).
    Pad = 2,
    /// NEON's float arithmetic runs under the guest's mode.
    Bracket = 3,
    /// A block of the JIT's with NEON float arithmetic in it asks FPSCR's length and stride alone.
    Question = 4,
    /// A thread starts with FPSCR 0 (the C++'s).
    Start = 5,
    /// An SVC the C++ answers runs under the guest's mode (the C++'s).
    Svc = 6,
    /// VMSR leaves FPCR as it was, so that the mode it wrote is not FPCR's until the next run.
    Vmsr = 7,
    /// A callback inside a trap starts as a thread does and not at its caller's FPSCR (the C++'s).
    Inherit = 8,
    /// The first float instruction of a run leaves the host's FPCR as the host has it: the mode
    /// is said to be in and is not.
    Live = 9,
    /// A block of the JIT's with float arithmetic in it does not ask whether the mode is in.
    Enter = 10,
}

/// Whether FPSCR's mode is the host's FPCR's while guest code runs: `IOS32_FP_MODE`, not 0.
#[inline(always)]
pub fn on() -> bool {
    ON.load(Ordering::Relaxed)
}

/// Says whether it is. Before any guest code runs: the C++ says it as a process starts, and
/// m32run where a record of the interpreter before FPSCR's mode is held.
pub fn set(on: bool) {
    ON.store(on, Ordering::Relaxed);
}

/// The mistake asked for, if any.
#[inline(always)]
pub fn mutation() -> Mutation {
    match MUTATION.load(Ordering::Relaxed) {
        1 => Mutation::Exit,
        2 => Mutation::Pad,
        3 => Mutation::Bracket,
        4 => Mutation::Question,
        5 => Mutation::Start,
        6 => Mutation::Svc,
        7 => Mutation::Vmsr,
        8 => Mutation::Inherit,
        9 => Mutation::Live,
        10 => Mutation::Enter,
        _ => Mutation::None,
    }
}

pub fn mutate(kind: Mutation) {
    MUTATION.store(kind as u8, Ordering::Relaxed);
}

/// The host's FPCR.
#[inline(always)]
pub fn fpcr() -> u64 {
    let v: u64;
    // SAFETY: reads a register of the thread's and touches nothing else.
    unsafe { asm!("mrs {v}, fpcr", v = out(reg) v, options(nomem, nostack, preserves_flags)) };
    v
}

/// Writes it. Not `nomem`: nothing the compiler holds of memory is carried across it.
#[inline(always)]
pub fn set_fpcr(v: u64) {
    // SAFETY: the thread's own control register; every value written is the host's own with
    // bits 22 to 26 replaced, none of which enables a trap.
    unsafe { asm!("msr fpcr, {v}", v = in(reg) v, options(nostack, preserves_flags)) };
}

/// The host's FPSR.
#[inline(always)]
pub fn fpsr() -> u64 {
    let v: u64;
    // SAFETY: as `fpcr`.
    unsafe { asm!("mrs {v}, fpsr", v = out(reg) v, options(nostack, preserves_flags)) };
    v
}

#[inline(always)]
pub fn set_fpsr(v: u64) {
    // SAFETY: the thread's own status register: sticky flags, nothing that traps.
    unsafe { asm!("msr fpsr, {v}", v = in(reg) v, options(nostack, preserves_flags)) };
}

/// The host's FPCR with the guest's mode in it.
#[inline(always)]
pub const fn mirrored(host: u64, fpscr: u32) -> u64 {
    (host & !(MIRRORED as u64)) | (fpscr & MIRRORED) as u64
}

/// The host's FPCR with ARMv7's standard value in it, and the guest's AHP.
#[inline(always)]
pub const fn standard(host: u64, fpscr: u32) -> u64 {
    (host & !(MIRRORED as u64)) | (STANDARD | (fpscr & AHP)) as u64
}

/// Whether a NEON instruction under `fpscr` goes the cold way round (`neon::off_standard`): a
/// float one has to be run under the standard value it is not under, the mode not being the
/// default one, or the mode is still to be put in the host's FPCR ([`PENDING`]). One compare
/// where neither, which is every instruction but a run's first of every guest that leaves FPSCR
/// as iOS gave it.
#[inline(always)]
pub fn neon_off_standard(fpscr: u32) -> bool {
    fpscr & (NEON_FIXED | PENDING) != STANDARD && on()
}

/// Whether the guest's mode is still to be put in the host's FPCR: [`PENDING`].
#[inline(always)]
pub const fn pending(fpscr: u32) -> bool {
    fpscr & PENDING != 0
}

/// The guest's mode into the host's FPCR, where the run's first instruction that answers under
/// it is about to run, and FPSCR no longer pending. FPCR is the host's own until here, so what
/// is read is what the mode is mirrored into; the C++ kept the same value where the run began
/// and puts it back where the run leaves the guest. Cold: once a run, and a run that is integers
/// alone never.
#[cold]
#[inline(never)]
pub fn live(fpscr: &mut u32) {
    let host = fpcr();
    let want = mirrored(host, *fpscr);
    if want != host && mutation() != Mutation::Live {
        set_fpcr(want);
    }
    *fpscr &= !PENDING;
}

/// [`live`], where FPSCR is pending: one test of a bit where it is not.
#[inline(always)]
pub fn live_if_pending(fpscr: &mut u32) {
    if pending(*fpscr) {
        live(fpscr);
    }
}

/// The flags the thread has raised since they were last written, as FPSCR has them.
#[inline(always)]
pub fn raised() -> u32 {
    (fpsr() as u32) & flags()
}

/// [`FLAGS`], or without QC where the answers are execute()'s, which read none
/// (`ios32_ir::answers`).
#[inline(always)]
fn flags() -> u32 {
    if ios32_ir::answers::iphone() { FLAGS } else { FLAGS & !QC }
}

/// After VMSR wrote `new` over `old`: FPCR's five bits where they changed, and the flags, QC
/// among them. FPSR is written whole: reading it first waits for every float instruction in
/// flight.
#[inline(always)]
pub fn written(old: u32, new: u32) {
    // A mode written while FPSCR is pending is FPCR's where `live` puts it in.
    if (old ^ new) & MIRRORED != 0 && !pending(old) && mutation() != Mutation::Vmsr {
        set_fpcr(mirrored(fpcr(), new));
    }
    set_fpsr(u64::from(new & flags()));
}

/// An instruction run under ARMv7's standard value, FPCR put back as it was after it.
#[inline(always)]
pub fn under_standard<T>(fpscr: u32, run: impl FnOnce() -> T) -> T {
    let host = fpcr();
    set_fpcr(standard(host, fpscr));
    let r = run();
    set_fpcr(host);
    r
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_five_bits_are_put_in_and_nothing_else() {
        let host = 0x0000_0000_0800_0000u64 | (1 << 19);
        assert_eq!(mirrored(host, 0xF3C0_009F), host | 0x03C0_0000);
        assert_eq!(mirrored(host | 0x07C0_0000, 0), host);
        assert_eq!(standard(host | 0x00C0_0000, 0x0400_0000), host | 0x0700_0000);
    }

    #[test]
    fn a_product_that_underflows_is_flushed_under_the_standard_value_only() {
        // 2^-64 squared is 2^-128, a denormal single exactly. The operands are read and the
        // product kept through `black_box`, as an instruction's are read from the state after FPCR
        // is written and its result stored before it is written back.
        use core::hint::black_box;
        let a = f32::from_bits(0x1F80_0000);
        let kept = crate::floating_point::mul32(black_box(a), black_box(a));
        let flushed = under_standard(0, || black_box(crate::floating_point::mul32(black_box(a), black_box(a))));
        assert_eq!((kept.to_bits(), flushed.to_bits()), (0x0020_0000, 0));
        // And FPCR is as it was.
        assert_eq!(crate::floating_point::mul32(black_box(a), black_box(a)).to_bits(), 0x0020_0000);
    }
}

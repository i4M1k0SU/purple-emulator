//! Whose answers the processor gives where ARMv7 leaves them to it, or where Purple Emulator
//! answered otherwise until 2026-12-18: an iPhone 5's (an A6 on iOS 9.0.2, as tools/devprobe
//! asked it), or execute()'s -- the C++ interpreter the Rust was written from, whose answers the
//! records of `m32run --interpreter-diff`, `--lower-diff` and `--jit-diff` are.
//!
//! The iPhone's: MRS reads the user mode's 0x10 and Q, the saturations and the accumulating
//! halfword multiplies set Q and MSR writes it; a write of FPSCR keeps what the A6's keeps; VNMUL,
//! VMLA, VMLS, VNMLA and VNMLS answer a NaN in ARMv7's order and sign; a saturating NEON lane
//! sets QC; the exclusive monitor is the A6's (a granule, any width, a store between ending it);
//! an LDM that loads its own base keeps the word; and the lowering takes SSAT16, USAT16, MSR of
//! a constant and a byte rotated as ARMExpandImm_C reads one. execute()'s: none of that.
//!
//! One switch a process, on unless `IOS32_DEVICE_ANSWERS=0` (the C++ reads it once and says it
//! here) or a probe that holds a record of execute()'s turns it off before anything runs.

use core::sync::atomic::{AtomicBool, Ordering};

static IPHONE: AtomicBool = AtomicBool::new(true);

/// Whether the answers are the iPhone's.
#[inline(always)]
pub fn iphone() -> bool {
    IPHONE.load(Ordering::Relaxed)
}

/// Says whose they are.
pub fn set(iphone: bool) {
    IPHONE.store(iphone, Ordering::Relaxed);
}

//! The C ABI of the stand-ins: the part of `core/include/ios32/rust/interpreter.h` after
//! `ios32_standin_run`.
//!
//! The loop answers the stand-ins it can by itself (`ios32_interpreter::standin`); what is here is
//! for the C++ that runs one where the loop did not -- an arrival in a slice with a probe or a gate,
//! a call into the guest made by the host (`Interpreter::call`), the differentials of m32run -- and
//! the process's state of them, which the session and its report read and write.

use core::ffi::c_void;

use ios32_interpreter::Cpu;
use ios32_interpreter::standin::{self, Watch};

/// What `ios32_standin_run` answers: `IOS32_STANDIN_*`, by their numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32StandinRun {
    /// Not answered, and nothing written: the guest's own function is to run.
    Declined = 0,
    /// Answered: r0 is the answer and the pc the address the function returns to -- lr as the call
    /// found it, lr being the function's to leave -- and the caller makes the function's return.
    Answered = 1,
    /// A guest access of the stand-in's faulted, with the registers untouched; the handler has
    /// noted the address, as for a fault of the loop's own.
    Fault = 2,
}

const _: () = assert!(
    Ios32StandinRun::Declined as u32 == 0
        && Ios32StandinRun::Answered as u32 == 1
        && Ios32StandinRun::Fault as u32 == 2
);

/// Runs stand-in `id` against `cpu` over the window at `base`, reporting a write the memory watch
/// `[*watch_lo, *watch_hi)` covers to `stored` first. Declines a stand-in this side does not answer
/// -- the inflating one, which is the C++'s -- and every stand-in while no session heap is
/// published.
///
/// # Safety
///
/// `cpu` is a live register file the calling thread alone is using, `base` the base of a guest
/// window, `watch_lo` and `watch_hi` the process's watch bounds; and the process's fault handler asks
/// `ios32_interpreter_ext_has`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_standin_run(
    id: u32,
    cpu: *mut Cpu,
    base: *mut u8,
    watch_lo: *const u32,
    watch_hi: *const u32,
    stored: Option<unsafe extern "C" fn(addr: u32, size: u32, value: u64)>,
) -> Ios32StandinRun {
    let watch = Watch { lo: watch_lo, hi: watch_hi, stored };
    // SAFETY: by the contract above; the register file is the caller's and nobody else's.
    match unsafe { standin::answer(id, &mut *cpu, base, &watch) } {
        Ok(true) => Ios32StandinRun::Answered,
        Ok(false) => Ios32StandinRun::Declined,
        Err(_) => Ios32StandinRun::Fault,
    }
}

/// One call of stand-in `id` answered by the C++, which made `bytes`.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standin_counted(id: u32, bytes: u64) {
    standin::counted(id, bytes);
}

/// How many calls stand-in `id` has answered, by either side.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standin_calls(id: u32) -> u64 {
    standin::calls(id)
}

/// How many bytes, nodes or rows stand-in `id` has made.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standin_bytes(id: u32) -> u64 {
    standin::bytes(id)
}

/// `n` more stand-ins an interpreter took from its images.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standins_note_registered(n: u32) {
    standin::note_registered(n);
}

/// How many stand-ins interpreters have taken.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standins_registered() -> u32 {
    standin::registered()
}

/// Whether stand-ins are on: `IOS32_NO_STANDINS`, read once.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standins_enabled() -> bool {
    standin::enabled()
}

/// Publishes the session's guest heap (a `GuestHeap*`), or takes it away with null.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standins_set_heap(heap: *mut c_void) {
    standin::set_heap(heap);
}

/// The heap the session published, or null.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_standins_heap() -> *mut c_void {
    standin::heap()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_cascades_hash_is_the_image_builders() {
        let bytes: Vec<u8> = (0..=255u8).cycle().take(0x14c).collect();
        assert_eq!(standin::code_hash(&bytes), ios32_image::writer::code_hash(&bytes));
    }

    #[test]
    fn a_stand_in_this_side_has_none_of_is_declined() {
        // SAFETY: a zeroed register file is a value; nothing is read for a stand-in declined by its
        // number.
        let mut cpu: Cpu = unsafe { core::mem::zeroed() };
        let none = 0u32;
        // SAFETY: as above; the window is never touched.
        let r = unsafe { ios32_standin_run(1, &mut cpu, core::ptr::null_mut(), &none, &none, None) };
        assert_eq!(r, Ios32StandinRun::Declined);
    }
}

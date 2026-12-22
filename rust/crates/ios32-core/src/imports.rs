//! The C ABI of the imports the loop answers itself: the part of
//! `core/include/ios32/rust/interpreter.h` after `ios32_import_kind`.
//!
//! The loop answers them where it arrives at one (`ios32_interpreter::imports`). What is here is for
//! the C++ that reaches one otherwise: the bridge, which asks which names are this side's when it
//! classifies an image's imports and answers a call the loop left it through the same body; and the
//! C++ loop of the debug facilities, which takes a trap of one as the Rust loop takes it.

use core::ffi::{CStr, c_char};

use ios32_interpreter::Interpreter;
use ios32_interpreter::imports::{self, Answer, Asker, Env, Taken};

/// What `ios32_import_take` answers: `IOS32_IMPORT_*`, by their numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32ImportTaken {
    /// No import this side answers: the C++ table's, or the stop.
    NotOurs = 0,
    /// Answered, counted, and the return made.
    Answered = 1,
    /// This side's, and declined: the bridge's, by the stop.
    Declined = 2,
}

const _: () = assert!(
    Ios32ImportTaken::NotOurs as u32 == 0
        && Ios32ImportTaken::Answered as u32 == 1
        && Ios32ImportTaken::Declined as u32 == 2
);

/// The kind of the import `name` -- as the image spells it -- or nought for one this side does
/// not answer.
///
/// # Safety
///
/// `name` is null or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_import_kind(name: *const c_char) -> u8 {
    if name.is_null() {
        return 0;
    }
    // SAFETY: by the contract above.
    imports::kind_of(unsafe { CStr::from_ptr(name) }.to_bytes())
}

/// The arrival the host's table names: `ios32_interpreter::arrive_answering_imports`.
///
/// # Safety
///
/// As `Ios32InterpreterHost::arrive`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_interpreter_arrive(
    cx: *mut Interpreter,
    left: u64,
    charged: *mut u64,
    rec: *mut *const ios32_ir::Record,
    index: *mut u32,
) -> u32 {
    // SAFETY: by the contract above, handed on.
    unsafe { ios32_interpreter::arrive_answering_imports(cx, left, charged, rec, index) }
}

/// The trap at `cx`'s pc, taken as the loop takes it (`ios32_interpreter::imports::take_trap`).
///
/// # Safety
///
/// `cx` is a live interpreter the calling thread alone is running, and its tables and window are
/// as the loop's own run needs them.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_import_take(cx: *mut Interpreter, pc: u32) -> Ios32ImportTaken {
    // SAFETY: by the contract above.
    match unsafe { imports::take_trap(&mut *cx, pc) } {
        Taken::NotOurs => Ios32ImportTaken::NotOurs,
        Taken::Answered => Ios32ImportTaken::Answered,
        Taken::Declined => Ios32ImportTaken::Declined,
    }
}

/// The import `name` answered for the bridge, against `cx`'s registers and window: true with the
/// registers the answer and the return still to make; false where it is refused, with the bridge's
/// words for why in `why` (`cap` bytes, terminated) and nothing written. A name this side does not
/// answer is refused.
///
/// # Safety
///
/// As `ios32_import_take`; `name` a NUL-terminated string, and `why` null or `cap` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_import_answer(
    name: *const c_char,
    cx: *mut Interpreter,
    why: *mut c_char,
    cap: usize,
) -> bool {
    // SAFETY: by the contract above.
    let (cx, asked) = unsafe { (&mut *cx, CStr::from_ptr(name)) };
    let said = |words: &str| {
        if why.is_null() || cap == 0 {
            return;
        }
        let n = words.len().min(cap.saturating_sub(1));
        // SAFETY: `cap` writable bytes, by the contract above, and `n` < cap.
        unsafe {
            core::ptr::copy_nonoverlapping(words.as_ptr(), why.cast::<u8>(), n);
            why.add(n).write(0);
        }
    };
    let Some((name, kind)) = imports::find(asked.to_bytes()) else {
        said("not an import the loop answers");
        return false;
    };
    let stored = if cx.host.is_null() {
        None
    } else {
        // SAFETY: the interpreter's callbacks.
        Some(unsafe { (*cx.host).stored })
    };
    let env = Env {
        base: cx.base,
        memory: cx.region_memory,
        region_end: cx.region_end,
        watch_lo: cx.mwatch_lo,
        watch_hi: cx.mwatch_hi,
        stored,
    };
    let lr = cx.cpu.r[14];
    // SAFETY: by the contract above.
    match unsafe { imports::answer(kind, name, &mut cx.cpu, &env, Asker::Bridge) } {
        Answer::Done => true,
        Answer::Refused(refusal) => {
            said(&refusal.words(lr));
            false
        }
        Answer::Declined => {
            said(name);
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_asked_as_the_image_spells_it() {
        // SAFETY: NUL-terminated names.
        unsafe {
            assert_ne!(ios32_import_kind(c"_pow".as_ptr()), 0);
            assert_ne!(ios32_import_kind(c"___strcat_chk".as_ptr()), 0);
            assert_eq!(ios32_import_kind(c"pow".as_ptr()), 0);
            assert_eq!(ios32_import_kind(c"_malloc".as_ptr()), 0);
            assert_eq!(ios32_import_kind(core::ptr::null()), 0);
        }
    }
}

//! The C ABI of the interpreter: `core/include/ios32/rust/interpreter.h`.
//!
//! `ios32::Interpreter` begins with an `Ios32Interpreter` -- [`ios32_interpreter::Interpreter`] -- and what is here
//! takes a pointer to that. The loop is entered from `Interpreter::runInner`, on the thread that
//! owns the interpreter, and calls back into the C++ through the `Ios32InterpreterHost` the state names;
//! it is re-entered on another interpreter from under such a call whenever a framework calls the
//! guest back, and keeps nothing between calls but what is in the state.

use ios32_interpreter::{FORMAT, Format, Interpreter, Refusal, SLICE_SPENT, Stop, Unstepped};
use ios32_ir::Record;

/// What `ios32_interpreter_step` answers: `IOS32_STEP_DONE` and the five after it, by their numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32InterpreterStep {
    /// The record ran, and `*next_pc` is where control goes.
    Done = 0,
    /// A guest access faulted, with the registers as the fault left them.
    Fault = 1,
    /// The host's record -- SVC, BKPT, UDF: nothing is changed but r15.
    Host = 2,
    /// A record to stop at, with the reason in `stop`: nothing is changed but r15.
    Stop = 3,
    /// The null-page fault a guest asked for, at `fault_addr`: nothing is changed but r15.
    NullFault = 4,
    /// A record no lowering makes, a stop as an unsupported one is: nothing is changed but r15.
    Unmade = 5,
}

// The numbers core/include/ios32/rust/interpreter.h gives the names, each held here; core/src/interpreter.cpp
// holds the header's side.
const _: () = assert!(
    Ios32InterpreterStep::Done as u32 == 0
        && Ios32InterpreterStep::Fault as u32 == 1
        && Ios32InterpreterStep::Host as u32 == 2
        && Ios32InterpreterStep::Stop as u32 == 3
        && Ios32InterpreterStep::NullFault as u32 == 4
        && Ios32InterpreterStep::Unmade as u32 == 5
);

// What a run answers is a number and no enum of this side's: an `ios32::StopReason`, most of
// them a callback's, handed back as they were given. These are the ones the loop gives by itself
// (`IOS32_RUN_STEP_LIMIT`, `IOS32_RUN_RETURNED` and the two refusals, which core/src/interpreter.cpp
// holds to `StopReason`), and `IOS32_RUN_FAULT` and `IOS32_RUN_NULL_FAULT`, which are no
// `StopReason`.
const RUN_STEP_LIMIT: u32 = SLICE_SPENT;
const RUN_RETURNED: u32 = 10;
const RUN_FAULT: u32 = 0x100;
const RUN_NULL_FAULT: u32 = 0x101;
const _: () = assert!(Refusal::Unsupported.reason() == 3 && Refusal::SimdNotLowered.reason() == 4);

/// Why a run ended, as the C++ reads it.
#[inline(always)]
pub(crate) fn stop_code(stop: Stop) -> u32 {
    match stop {
        Stop::StepLimit => RUN_STEP_LIMIT,
        Stop::Returned => RUN_RETURNED,
        Stop::Fault => RUN_FAULT,
        Stop::NullPage => RUN_NULL_FAULT,
        Stop::Refused(why) => why.reason(),
        Stop::Host(stop) => stop.reason(),
    }
}

/// The layout this library was built with, for the C++ to hold against its own.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_interpreter_format() -> *const Format {
    &raw const FORMAT
}

/// Runs the interpreter until something stops it or `max_steps` instructions have run. Answers an
/// `ios32::StopReason`, or `IOS32_RUN_FAULT` for a guest access that faulted in the loop itself.
///
/// # Safety
///
/// `cx` is the `Ios32Interpreter` at the head of a live `ios32::Interpreter` that the calling thread
/// alone is running, with `base` its guest window's base, the image tables as its `recordAt` left
/// them and `host` its callbacks; and the process's fault handler asks `ios32_interpreter_ext_has`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_interpreter_run(cx: *mut Interpreter, max_steps: u64) -> u32 {
    // SAFETY: the contract above is the loop's own.
    stop_code(unsafe { ios32_interpreter::run_loop::<false>(cx, max_steps) })
}

/// The same loop as `m32run --interpreter-diff` runs it: each store noted in the `Ios32InterpreterCheck` the
/// state names, and the sabotage it names committed.
///
/// # Safety
///
/// As `ios32_interpreter_run`; and `check` is null or a check nothing else is using.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_interpreter_run_checked(cx: *mut Interpreter, max_steps: u64) -> u32 {
    // SAFETY: the contract above is the loop's own.
    stop_code(unsafe { ios32_interpreter::run_loop::<true>(cx, max_steps) })
}

/// One record run against the state at `pc`, with where control goes next in `*next_pc`: what
/// `Interpreter::stepRecord`, `stepOne` and the loop the debug facilities have run a guest's record
/// by. Answers `IOS32_STEP_DONE` or one of the five after it.
///
/// # Safety
///
/// `cx` is as for `ios32_interpreter_run`, though the tables are not used and `host` may be null, when
/// no store is reported; `rec` points at a record and `next_pc` at room for a word.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_interpreter_step(
    cx: *mut Interpreter,
    rec: *const Record,
    pc: u32,
    next_pc: *mut u32,
) -> Ios32InterpreterStep {
    // SAFETY: the contract above is `stepped`'s own.
    unsafe { stepped::<false>(cx, rec, pc, next_pc) }
}

/// The same step by the instantiation that observes, as `ios32_interpreter_run_checked` is the loop's:
/// each store noted and told to a memory watch that covers it, and the sabotage a check names
/// committed.
///
/// # Safety
///
/// As `ios32_interpreter_step`; and `check` is null or a check nothing else is using.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_interpreter_step_checked(
    cx: *mut Interpreter,
    rec: *const Record,
    pc: u32,
    next_pc: *mut u32,
) -> Ios32InterpreterStep {
    // SAFETY: the contract above is `stepped`'s own.
    unsafe { stepped::<true>(cx, rec, pc, next_pc) }
}

/// One step, and its answer as the C++ reads it.
///
/// # Safety
///
/// As `ios32_interpreter_step`.
#[inline(always)]
unsafe fn stepped<const CHECK: bool>(
    cx: *mut Interpreter,
    rec: *const Record,
    pc: u32,
    next_pc: *mut u32,
) -> Ios32InterpreterStep {
    // SAFETY: by the contract the record can be read, it has no alignment, and nothing writes it
    // while it is run.
    let rec = unsafe { &*rec };
    // SAFETY: by the contract the state is this call's alone, with the window's base.
    let stepped = unsafe { ios32_interpreter::step::<CHECK>(&mut *cx, rec, pc) };
    // A record that did not run to its end went nowhere: the address after it, as the C++'s
    // own step leaves the word before it runs one.
    let after = pc.wrapping_add(u32::from(rec.size));
    let (answer, next) = match stepped {
        Ok(next) => (Ios32InterpreterStep::Done, next),
        Err(Unstepped::Fault) => (Ios32InterpreterStep::Fault, after),
        Err(Unstepped::NullPage) => (Ios32InterpreterStep::NullFault, after),
        Err(Unstepped::Host) => (Ios32InterpreterStep::Host, after),
        Err(Unstepped::Refused(_)) => (Ios32InterpreterStep::Stop, after),
        Err(Unstepped::Unmade) => (Ios32InterpreterStep::Unmade, after),
    };
    // SAFETY: by the contract `next_pc` points at room for a word.
    unsafe { next_pc.write(next) };
    answer
}

/// Whether `pc` is one of the loop's own guest accesses, which a fault handler steps over with x17
/// set instead of jumping away. Async-signal-safe: it reads a table and calls nothing.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_interpreter_ext_has(pc: u64) -> u32 {
    u32::from(ios32_interpreter::ext_has(pc))
}

/// How many such accesses there are.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_interpreter_ext_count() -> usize {
    ios32_interpreter::ext_count()
}

/// The signal an iPhone 5 raises at a record the interpreter stopped at -- 4 (SIGILL), 5 (SIGTRAP)
/// -- or nought where the stop is this side's own: `ios32_interpreter::signal::raised`, of the
/// record's opcode and number and of the instruction's word, its set and its size.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_interpreter_signal_of(op: u16, named: u32, word: u32, thumb: bool, size: u8) -> u32 {
    ios32_interpreter::signal::raised(ios32_ir::Op::from_u16(op), named, word, thumb, size)
}

/// Says whether FPSCR's mode is the host's FPCR's while guest code runs: `IOS32_FP_MODE`, which
/// the C++ reads once a process, before any guest code runs.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_fp_mode_set(on: bool) {
    ios32_interpreter::fp_mode::set(on);
}

/// Says whose answers the processor gives where ARMv7 leaves them to it: an iPhone 5's, or
/// execute()'s (`ios32_ir::answers`). `IOS32_DEVICE_ANSWERS`, which the C++ reads once a process,
/// and the probes that hold a record of execute()'s.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_device_answers_set(on: bool) {
    ios32_ir::answers::set(on);
}

/// The mistake `m32run --fp-mutate` asks the mode to make: `IOS32_FP_MUTATE_*`, nought for none.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_fp_mutate(kind: u32) {
    use ios32_interpreter::fp_mode::{Mutation, mutate};
    mutate(match kind {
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
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_format_is_the_sizes_the_header_gives() {
        // SAFETY: the function answers the address of a static.
        let f = unsafe { &*ios32_interpreter_format() };
        assert_eq!((f.cpu_size, f.record_size, f.interpreter_size), (432, 16, 936));
        assert_eq!(f.field.first().copied(), Some(432));
        assert!(f.field.windows(2).all(|w| w[0] < w[1]), "the fields are listed in order");
    }
}

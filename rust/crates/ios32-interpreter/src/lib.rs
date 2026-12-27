//! The interpreter: the state it shares with the C++ that owns it, and the loop over the integer,
//! scalar floating-point and NEON instructions. It is the one there is: the C++ interpreter it was
//! written from, `execute()`, is deleted, and what that answered is on record
//! (`tests/frozen/interpreter.txt`, `tests/vfp_oracle.txt`, `tests/neon_oracle.txt`), which is what
//! "as the C++ answered" means wherever these modules say it.
//!
//! `ios32::Interpreter` begins with an [`Interpreter`] -- the register file `ios32::CpuState` first, then
//! the image the last fetch landed in, the counters and the stop -- and everything on either side
//! reads and writes that one object in place. Nothing is copied at the boundary, which a trap, an
//! import answered in the loop, a callback into the guest and a lent turn all cross.
//!
//! [`run_loop`] is what `Interpreter::runLoop<false>` was and [`step`] is one record of it: the fetch, the
//! fusion of a compare with its branch, and one instruction (the `execute` module, an arm an
//! opcode) for the integer set -- data processing with every shifter form (`integer`), the
//! multiplies (`multiply`), loads and stores, the block moves and the exclusive pairs
//! (`transfer`), branches and interworking (`branch`) -- for VFP (`vfp`), and for NEON (the
//! `neon` module, over the vector registers as the `vector` module reads them). The floating
//! point's answers are held bit for bit to records of what the C++ gave, and the `fp` and `simd`
//! modules say why that takes writing the host's instructions out.
//!
//! The loop has two parts that are entries of their own, the same source under a const parameter:
//! [`arrive`], one arrival and no record, and [`walk_line`], the straight line from a record to
//! the next arrival. They are for an engine that runs a straight line some other way than a record
//! at a time and wants everything else to be the interpreter's -- the block JIT of `ios32-jit`.
//!
//! Every record a guest runs is run here. The loop runs a slice no debug facility is armed for;
//! a slice that has one armed is fetched by the C++ loop the facilities are in, which hands each
//! record to [`step`], and so do the C++'s `stepRecord` and `stepOne`. Three records are handed
//! back to the host with nothing changed -- SVC, BKPT and UDF, the stops, whose reason and report
//! belong to the loop that owns the bridge -- and what the lowering could not name is a stop this
//! side gives. What an arrival can need is the C++'s, called back (see [`Host`]).
//!
//! Guest memory is touched one host instruction at a time and a fault is an answer, not a jump:
//! see the `memory` module. Both entries are generic over `CHECK`, the instantiation
//! `m32run --interpreter-diff` uses, which notes each store and commits a sabotage when told to; the
//! plain one compiles neither.
//!
//! A record and its opcode are `ios32-ir`'s, which is the one dependency: the crate that opens an
//! image reads them through it too. `unsafe` is the access to guest memory, the host's floating-point and vector
//! instructions, the reading of an image's tables, and the calls back into the C++.

#![cfg_attr(
    not(test),
    deny(
        clippy::indexing_slicing,
        clippy::arithmetic_side_effects,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::wildcard_enum_match_arm
    )
)]

/// The directive `memory` opens its table of listed accesses with, in the words of the object
/// format: on an Apple system Mach-O's section `__DATA,__i32_ext`, which the linker keeps whatever
/// refers to it; on Linux an ELF section of a name the linker bounds with `__start_i32_ext` and
/// `__stop_i32_ext`, writable as `__DATA` is (its words are addresses, which a position-independent
/// executable has relocated where it is loaded) and kept by the linker (`R`) as the other is.
/// Said here, ahead of the modules, so that `memory`'s own lines -- which the line tables of the
/// Apple builds name -- stay where they were.
#[cfg(target_vendor = "apple")]
macro_rules! ext_section {
    () => {
        ".pushsection __DATA,__i32_ext,regular,no_dead_strip"
    };
}
#[cfg(target_os = "linux")]
macro_rules! ext_section {
    () => {
        ".pushsection i32_ext,\"awR\",%progbits"
    };
}

mod branch;
mod check;
mod condition;
mod execute;
mod floating_point;
pub mod fp_mode;
mod fpwatch;
pub mod imports;
mod integer;
mod layout;
mod memory;
mod multiply;
mod neon;
mod registers;
mod run;
pub mod signal;
mod simd;
pub mod standin;
mod state;
mod transfer;
mod vector;
mod vfp;

pub use branch::Set;
pub use execute::Refusal;
pub use memory::{ext_count, ext_has};
pub use run::{
    HostStop, Line, Place, SLICE_SPENT, Stop, Unstepped, Walked, arrive, arrive_answering_imports, run_loop, step,
    walk_line,
};
pub use state::{
    Arrive, CHECK_STORES, Check, Cpu, FORMAT, Format, Host, ImportTable, Interpreter, RegionEnd, Standin, StubSection,
    TALLY_WALKED, Tally, TlsBase,
};

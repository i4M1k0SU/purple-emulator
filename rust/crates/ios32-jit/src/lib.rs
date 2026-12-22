//! The block JIT: lowered records in, arm64 out.
//!
//! Neither the app as the project builds it nor `m32run` links this crate: the one library is
//! built with it only under the Cargo feature `jit`, for `build/m32run-jit` and for the app
//! built with `IOS32_JIT=1`, and the crate is a member of the workspace so that its tests and
//! the lints run all the same.
//!
//! What is here is arithmetic: an [`Emitter`] makes one block's words from the records of a
//! straight line, [`Blocks`] keeps what was compiled where every thread of a session finds it,
//! and [`Jit::run`] is the loop between them -- the interpreter's loop with one more way to run
//! a straight line. Nothing here maps memory, makes it executable or writes into it -- the host
//! does that (`core/src/jit_host.cpp`) and hands back an address to call; see [`Host`] -- and
//! nothing here interprets: an arrival, a record the emitter will not take and the end of a
//! slice a block is too long for are `ios32-interpreter`'s own loop, entered where it is needed,
//! over the state both share. A [`Jit`] is shared: one is a session's, and every thread of the
//! session runs in it at once.
//!
//! - `a64`: the arm64 forms as an enum, and the one `encode`.
//! - `cache`: which host register a guest register lives in for the length of a block.
//! - `floats`: which host vector register holds a guest float register's value for the length
//!   of a block, beside the state, which has it too.
//! - `form`: what the emitter makes of each opcode, in one match with no arm for the rest.
//! - `record`: a record's fields as the types the emitter decides on.
//! - `emit`: the emitter, and the line it writes beside a block for each guest access.
//! - `blocks`: what has been compiled, the cache in front of it, where each block's words
//!   are, and the counts.
//! - `tally`: why an instruction was the interpreter's and not a block's, and the sum of what
//!   the interpreters of a session counted of their slices, each in its own state.
//! - `shelf`: what `blocks` keeps its entries on, and the atomic slots a thread reads them by
//!   with no lock.
//! - `ways`: the ways out of a block as the loop reads them when a block answers one, what a
//!   block keeps outside its words, and the list of the links that were made.
//! - `arrivals`: the table of the arrivals a JIT has an answer for, by address and instruction
//!   set, which the loop reads in front of an arrival with no lock.
//! - `run`: the loop, what it asks of the host, the links it has made between blocks, and what
//!   is made of a fault inside a block.
//! - `check`: the mistakes `m32run-jit --jit-diff --mutate` has the emitter and the loop make.
//!
//! The words were held to the C++ emitter's, one for one, while that stood in `core/src/jit.cpp`, and
//! the runs to the C++ JIT's -- the stop, the registers, memory, every count and the size of the
//! code. Both are on record (`tests/frozen/jit.txt`), and `m32run-jit --jit-diff
//! words|gen|fields|cases` and `m32run-jit IMAGE --jit-diff mix|all --frozen` hold this crate to it.
//!
//! The dependencies are `ios32-ir`, for the record and its opcodes, and `ios32-interpreter`, for
//! the state a block is emitted for and the two parts of its loop the JIT's loop is made of.
//! `unsafe` is in `run` -- the call of a block, the calls of the interpreter, the shared state
//! between them -- in `shelf`, whose entries outlive every reference to them by its own
//! promise, in `ways`, which keeps what a block's words hold the address of by the same
//! promise, and in `arrivals`, whose tables are read through one cell by the same promise
//! again; and nowhere else.

#![deny(unsafe_code)]
#![deny(clippy::wildcard_enum_match_arm)]
#![cfg_attr(
    not(test),
    deny(
        clippy::indexing_slicing,
        clippy::arithmetic_side_effects,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable
    )
)]

pub mod a64;
mod arrivals;
mod blocks;
pub mod cache;
mod check;
mod emit;
mod floats;
mod form;
mod record;
mod run;
mod shelf;
mod tally;
mod ways;

#[cfg(test)]
mod tests;

pub use blocks::{Blocks, Holding, Key, Ledger, Made, Ran, Stats, Turn};
pub use check::Mutation;
pub use emit::{
    A_WAY, AccessLine, BY_VALUE, Emitted, Emitter, Layout, Leave, Leaves, MAX_RECORDS, MAX_WORDS, NOT_ENTERED,
    PROBE_HIT, PROBED, Refused, Round, SEE_WAY, Shape, Turns,
};
pub use form::{Family, Form, form, implemented};
pub use run::{Answer, Entry, Frame, Host, Jit, Recovered};
pub use tally::{Cause, OF_A_RECORD, Why};
pub use ways::Way;

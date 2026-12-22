//! The lowered record: what an image's code is made of, and what the interpreter runs.
//!
//! `core/include/ios32/ir.h` is the C++'s side of it and `core/include/ios32/ir_opcodes.def` the list of
//! opcodes. Here are the opcode as an enum held to that list ([`Op`]), the sixteen bytes of a record
//! as one type ([`Record`]) with its flags ([`Flags`]), and the one thing that is asked of a record
//! wherever it lies: whether the instruction set may be another after it ([`Record::interworks`]).
//! The crate that opens an image and the crate that runs its records both read a record through
//! this, so there is one layout, one list and one place a number becomes an opcode.
//!
//! No match on an opcode has an arm for "the rest": an opcode added to the list does not build
//! until every match has said what it is.
//!
//! No dependency and no `unsafe`.

#![forbid(unsafe_code)]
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

pub mod answers;
pub mod opcodes;
mod record;

#[cfg(test)]
mod tests;

pub use opcodes::Op;
pub use record::{Flags, NO_RECORD, REG_PC, Record};

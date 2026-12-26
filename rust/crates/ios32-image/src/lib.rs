//! The .i32 guest image: the parts of writing one and of opening one that only compute.
//!
//! An image is built from a Mach-O by `core/src/lower/image.cpp` and opened by `core/src/image.cpp`;
//! docs/image-format.md has the layout. What is here is what those two do that touches nothing but
//! bytes -- the string table, the questions the build asks of a binary (`writer`) and those the
//! launcher asks of one it has converted (`launcher`), the checks an image passes before anything
//! reads it, and the bit a record that says the next one follows it. The code map, the
//! lowering, the file and the mapping stay where they are, and so does the list of stand-ins, which is
//! handed in. The one part that touches files is `packed`, the compressed form a device keeps an image
//! in. A record of the code and its opcode are `ios32-ir`'s, which the interpreter reads them
//! through too.
//!
//! Each part answers what the C++ it was written from answered, byte for byte: `m32run --macho-diff`,
//! `--load-diff` and a build of the same binary both ways held the two to each other while that C++
//! stood, and the Python converter builds the same image by another hand. One thing was declared
//! different: `check` refuses four kinds of damaged image that the C++ let through to be read out of
//! bounds.
//!
//! No `unsafe`.

#![forbid(unsafe_code)]
#![deny(clippy::wildcard_enum_match_arm)]
#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]

mod check;
pub mod launcher;
pub mod packed;
mod string_table;
pub mod writer;

#[cfg(test)]
mod tests;

pub use check::{check, linear_next};
pub use string_table::StringTable;

/// `kImageVersion`: whether a host can read an image at all.
pub const IMAGE_VERSION: u32 = 5;
/// `kLoweringRevision`: which lowering the IR in an image came from.
pub const LOWERING_REVISION: u32 = 14;
pub const MAGIC: &[u8; 8] = b"IOS32IMG";

/// The sizes of the records an image is made of: `ImageHeader`, `ImageSegment`, `ImageSection`,
/// `ImageBind`, `ImageExport` and `StandinEntry`, all packed. A record of the code is an
/// `ios32_ir::Record`, and its size is that type's.
pub const HEADER_SIZE: usize = 128;
pub const SEGMENT_SIZE: usize = 24;
pub const SECTION_SIZE: usize = 16;
pub const BIND_SIZE: usize = 16;
pub const EXPORT_SIZE: usize = 8;
pub const STANDIN_ENTRY_SIZE: usize = 8;

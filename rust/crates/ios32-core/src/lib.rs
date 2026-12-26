//! The C ABI of the Rust core: the one static library the app and m32run link.
//!
//! Every other crate of the workspace is an rlib pulled in here, so the executable carries one copy of
//! the standard library. The PVRTC decoder, the .ipa reader, the GLSL translator, the Mach-O reader,
//! the image's parts that only compute, the guest window's ledger, the lowering, the interpreter -- of
//! it, the state it shares with the C++ that owns it, its loop, and the one record at a time the C++
//! asks for where it does the fetching -- the mixer the AVAudioEngine OpenAL renders through, and the
//! arithmetic of the Diffie-Hellman the bridge answers for CommonCrypto are here, and, behind the
//! feature `jit`, the block JIT. Capstone, which the lowering reads, is called
//! and not contained.
//!
//! Each `ios32_` function here is declared by hand in a header under `core/include/ios32/rust/`, and a
//! check holds the two lists to each other by name. The release profile aborts on a panic, so none
//! unwinds into the C++ that called.

#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]

mod almix;
mod build;
mod dh;
mod glsl;
mod guest_memory;
mod image;
mod imports;
mod interpreter;
#[cfg(feature = "jit")]
mod jit;
mod lower;
mod macho;
mod packed;
mod pvrtc;
mod standin;
mod strerror;
mod unzip;

/// What `ios32_rust_abi_version` answers. `IOS32_RUST_ABI_VERSION` in `core/include/ios32/rust/core.h`
/// is the same number, and goes up with it whenever a function declared in those headers changes what
/// it takes or returns.
pub const ABI_VERSION: u32 = 7;

/// The version of the C ABI this library was built with, for the C++ side to hold against its headers.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_rust_abi_version() -> u32 {
    ABI_VERSION
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_abi_version_is_the_constant() {
        assert_eq!(ios32_rust_abi_version(), ABI_VERSION);
    }
}

//! Take the .app out of an .ipa: the zip container by hand, inflate through miniz_oxide, CRC-32 through
//! crc32fast.
//!
//! This is the C++ reader that was `core/src/unzip.cpp` written again, and it decides what that decided: `core/include/ios32/rust/unzip.h`
//! is still where what an extraction does and why is told -- which archives are refused whole, why a
//! damaged member is installed unless the app cannot start without it, what happens to two members
//! whose paths differ only in case, and which links are made. A status, a detail, a name and the two
//! lists came out of both the same, and so did the tree: `m32run --unzip-diff` held the two to each
//! other while the C++ stood, and `m32run --unzip-frozen` holds this one to what both left.
//!
//! An extraction is a `Result`: the bundle's name and what was noted of its members ([`Extracted`]),
//! or why there is none ([`Refusal`]). The numbers a status and an errno cross the C ABI as are made
//! of those in `ios32-core` and nowhere here.
//!
//! What CoreFoundation answers is asked behind [`Host`]: whether two names are one name in different
//! Unicode forms or cases, and what an Info.plist names as the executable. [`Foundation`] asks
//! CoreFoundation itself (the `foundation` module), as the C++ door did before it was deleted; the
//! tests answer with plain functions of their own. CoreFoundation is Apple's, and so is `Foundation`:
//! on Linux, where the workspace is built for its checks, the tests' host is the reader's only one.
//! A refusal carries the errno, and its words are strerror's, put after the detail by the C ABI.
//!
//! A path is bytes from the archive to the file system, never a `str`: a name that is not UTF-8 is the
//! file system's to refuse.

#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]
#![deny(clippy::wildcard_enum_match_arm)]

mod destination;
mod error;
mod extract;
mod foundation;
mod links;
mod member;
mod names;
#[cfg(test)]
mod tests;
mod zip;

pub use error::{Errno, Refusal, Status, Step};
pub use extract::extract;

/// What the extractor asks of its caller and of CoreFoundation: [`Foundation`] in the library.
pub trait Host {
    /// How far the extraction has got, by written bytes.
    fn progress(&mut self, fraction: f32);
    /// A name in Unicode's composed form, and folded as a volume that ignores case compares it when
    /// `fold` is set. Bytes that are not UTF-8 come back as they are.
    fn normalize(&mut self, name: &[u8], fold: bool) -> Vec<u8>;
    /// CFBundleExecutable out of an Info.plist's bytes; None when it does not parse or names none.
    fn plist_executable(&mut self, plist: &[u8]) -> Option<Vec<u8>>;
}

/// What an extraction that was not refused came to: `ios32::UnzipResult`'s name and its two lists.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Extracted {
    /// The bundle, `<Name>.app`, in the archive's spelling.
    pub name: Vec<u8>,
    /// The members that were installed damaged, by their paths in the bundle, in archive order.
    pub damaged: Vec<Vec<u8>>,
    /// The members left out, or written over, for another spelling of their path.
    pub shadowed: Vec<Vec<u8>>,
}

/// How much Info.plist to read into memory when the executable's name is wanted. A real one is a few
/// kilobytes; this is a bound on a file that came from somewhere else, not a guess at a large plist.
const MAX_INFO_PLIST: u64 = 16 << 20;

/// A link's target is its member's data: a path, never long. And a bundle has a handful of links,
/// never thousands -- past this many the rest are dropped, which bounds the rounds the links pass can
/// take.
const MAX_LINK_TARGET: u64 = 1024;
const MAX_LINKS: usize = 1024;

// What CoreFoundation answers, on Apple's systems (the module says so of itself).
#[cfg(target_vendor = "apple")]
pub use foundation::{Foundation, normalize, plist_executable};

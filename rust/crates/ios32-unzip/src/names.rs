//! What a member's name says: which bundle it belongs to, whether it may be written, and whether the
//! app can start without it. A name is bytes the archive chose.

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

pub(crate) fn path_of(bytes: &[u8]) -> &Path {
    Path::new(OsStr::from_bytes(bytes))
}

/// The parts of a path, between its separators: one more than it has separators, so an empty part is
/// what a leading, trailing or doubled separator leaves.
pub(crate) fn components(path: &[u8]) -> impl DoubleEndedIterator<Item = &[u8]> {
    path.split(|&b| b == b'/')
}

/// Whether `name` begins with `prefix`, but for the case of ASCII's letters. Every byte of the prefix
/// is compared, a NUL like any other: a prefix is made of a name the archive chose, which can hold
/// one, and a comparison that ended there took for the bundle's own every member of any directory
/// that agreed with its name that far.
pub(crate) fn starts_with_ignoring_case(name: &[u8], prefix: &[u8]) -> bool {
    name.get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

/// The bundle a member is in or is: the `<Name>.app` of `Payload/<Name>.app/...`, in the member's own
/// spelling. Only directly under Payload/ -- a watchOS app lives at
/// `Payload/<Name>.app/Watch/<Watch>.app` and is a resource of the app above it, not a second
/// candidate.
pub(crate) fn bundle_of(name: &[u8]) -> Option<&[u8]> {
    const PAYLOAD: &[u8] = b"Payload/";
    if !starts_with_ignoring_case(name, PAYLOAD) {
        return None;
    }
    let bundle = components(name.get(PAYLOAD.len()..)?).next()?;
    bundle.last_chunk::<4>()?.eq_ignore_ascii_case(b".app").then_some(bundle)
}

/// Whether a path may be written under the destination at all.
///
/// This is the check the whole extractor exists to get right: the archive was obtained from somewhere
/// else, and an entry is a name it chose. `..` and a leading separator are the two ways out of a
/// directory, and an empty component is what a doubled separator leaves behind for them to hide in.
/// One separator at the very end is a directory's own, and leaves nothing.
pub(crate) fn safe_relative_path(rel: &[u8]) -> bool {
    if rel.is_empty() || rel.contains(&0) {
        return false;
    }
    let rel = rel.strip_suffix(b"/").unwrap_or(rel);
    components(rel).all(|part| !matches!(part, b"" | b"." | b".."))
}

/// The members an app cannot start without that are known by where they sit: its Info.plist, and the
/// binaries of the libraries it ships, which dyld loads before the app's first line. The executable is
/// known by name instead; see `Executables`.
pub(crate) fn essential_by_place(rel: &[u8]) -> bool {
    if rel == b"Info.plist" {
        return true;
    }
    let Some(rest) = rel.strip_prefix(b"Frameworks/") else { return false };
    let mut parts = rest.splitn(2, |&b| b == b'/');
    match (parts.next(), parts.next()) {
        // Frameworks/libX.dylib
        (Some(library), None) => library.strip_suffix(b".dylib").is_some_and(|stem| !stem.is_empty()),
        // Frameworks/X.framework/X
        (Some(dir), Some(binary)) => {
            dir.strip_suffix(b".framework").is_some_and(|stem| !stem.is_empty() && stem == binary)
        }
        (None, _) => false,
    }
}

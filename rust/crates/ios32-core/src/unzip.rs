//! The C ABI of the .ipa reader, `core/include/ios32/rust/unzip.h`: one call extracts and answers the
//! whole result; the caller reads it and frees it. CoreFoundation is asked from inside the reader
//! ([`ios32_unzip::Foundation`]), so this is built for Apple's systems alone; the words of an OS error
//! are strerror's, put after the detail here, so nothing is called back but the caller's progress.
#![cfg(target_vendor = "apple")]

use std::ffi::{CStr, c_char, c_void};
use std::ptr;

use ios32_unzip::{Errno, Extracted, Foundation, Refusal, Status};

use crate::strerror;

/// What `Ios32UnzipResult::status` is: `IOS32_UNZIP_*`, by their numbers.
#[repr(i32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32UnzipStatus {
    Ok = 0,
    NotAZip = 1,
    Corrupt = 2,
    Encrypted = 3,
    Unsupported = 4,
    Unsafe = 5,
    NoPayload = 6,
    ManyApps = 7,
    OutOfSpace = 8,
    WriteFailed = 9,
}

impl From<Status> for Ios32UnzipStatus {
    fn from(status: Status) -> Self {
        match status {
            Status::NotAZip => Self::NotAZip,
            Status::Corrupt => Self::Corrupt,
            Status::Encrypted => Self::Encrypted,
            Status::Unsupported => Self::Unsupported,
            Status::Unsafe => Self::Unsafe,
            Status::NoPayload => Self::NoPayload,
            Status::ManyApps => Self::ManyApps,
            Status::OutOfSpace => Self::OutOfSpace,
            Status::WriteFailed => Self::WriteFailed,
        }
    }
}

// The numbers core/include/ios32/rust/unzip.h gives the names, each held here. The reader's own
// Status is held to the same numbers, so that the conversion above changes no number.
const _: () = assert!(
    Ios32UnzipStatus::Ok as i32 == 0
        && Ios32UnzipStatus::NotAZip as i32 == 1
        && Ios32UnzipStatus::Corrupt as i32 == 2
        && Ios32UnzipStatus::Encrypted as i32 == 3
        && Ios32UnzipStatus::Unsupported as i32 == 4
        && Ios32UnzipStatus::Unsafe as i32 == 5
        && Ios32UnzipStatus::NoPayload as i32 == 6
        && Ios32UnzipStatus::ManyApps as i32 == 7
        && Ios32UnzipStatus::OutOfSpace as i32 == 8
        && Ios32UnzipStatus::WriteFailed as i32 == 9
);
const _: () = assert!(
    Status::NotAZip as i32 == Ios32UnzipStatus::NotAZip as i32
        && Status::Corrupt as i32 == Ios32UnzipStatus::Corrupt as i32
        && Status::Encrypted as i32 == Ios32UnzipStatus::Encrypted as i32
        && Status::Unsupported as i32 == Ios32UnzipStatus::Unsupported as i32
        && Status::Unsafe as i32 == Ios32UnzipStatus::Unsafe as i32
        && Status::NoPayload as i32 == Ios32UnzipStatus::NoPayload as i32
        && Status::ManyApps as i32 == Ios32UnzipStatus::ManyApps as i32
        && Status::OutOfSpace as i32 == Ios32UnzipStatus::OutOfSpace as i32
        && Status::WriteFailed as i32 == Ios32UnzipStatus::WriteFailed as i32
);

/// `Ios32UnzipText`: bytes the result owns, with a NUL after them that `len` does not count, so
/// that `text` is a C string as well.
#[repr(C)]
pub struct Ios32UnzipText {
    pub text: *const c_char,
    pub len: usize,
}

/// `Ios32UnzipResult`.
#[repr(C)]
pub struct Ios32UnzipResult {
    pub status: Ios32UnzipStatus,
    pub detail: Ios32UnzipText,
    pub name: Ios32UnzipText,
    pub damaged: *const Ios32UnzipText,
    pub damaged_count: usize,
    pub shadowed: *const Ios32UnzipText,
    pub shadowed_count: usize,
}

/// The result and everything it points into, freed as one. The result is first, so that a pointer
/// to it is a pointer to this.
#[repr(C)]
struct Held {
    result: Ios32UnzipResult,
    texts: Vec<Vec<u8>>,
    damaged: Vec<Ios32UnzipText>,
    shadowed: Vec<Ios32UnzipText>,
}

/// Bytes with their NUL, kept by `texts`, and the text that points at them. A Vec's buffer does not
/// move when the Vec does, so the pointer stays good for as long as `texts` holds the Vec.
fn text(texts: &mut Vec<Vec<u8>>, bytes: &[u8]) -> Ios32UnzipText {
    let mut owned = Vec::with_capacity(bytes.len().saturating_add(1));
    owned.extend_from_slice(bytes);
    owned.push(0);
    let t = Ios32UnzipText { text: owned.as_ptr().cast(), len: bytes.len() };
    texts.push(owned);
    t
}

const EINVAL: i32 = 22;

/// The result of one extraction, made into what the caller reads: the detail with the OS error's
/// words after it, joined by ": ", or alone where there is no detail.
fn held(status: Ios32UnzipStatus, mut detail: Vec<u8>, errno: i32, extracted: Extracted) -> Box<Held> {
    if errno != 0 {
        if !detail.is_empty() {
            detail.extend_from_slice(b": ");
        }
        detail.extend_from_slice(&strerror::words(errno));
    }
    let mut texts = Vec::new();
    let detail = text(&mut texts, &detail);
    let name = text(&mut texts, &extracted.name);
    let damaged: Vec<Ios32UnzipText> = extracted.damaged.iter().map(|m| text(&mut texts, m)).collect();
    let shadowed: Vec<Ios32UnzipText> = extracted.shadowed.iter().map(|m| text(&mut texts, m)).collect();
    let result = Ios32UnzipResult {
        status,
        detail,
        name,
        damaged: if damaged.is_empty() { ptr::null() } else { damaged.as_ptr() },
        damaged_count: damaged.len(),
        shadowed: if shadowed.is_empty() { ptr::null() } else { shadowed.as_ptr() },
        shadowed_count: shadowed.len(),
    };
    Box::new(Held { result, texts, damaged, shadowed })
}

/// Writes the contents of Payload/<Name>.app of the archive at `ipa` into the directory `dest`, which
/// exists, and answers what came of it, which the caller frees with `ios32_unzip_result_free`. Never
/// null. `progress` is told how far the extraction has got, by written bytes, with `ctx`; it may be
/// null. A null `ipa` or `dest` is `IOS32_UNZIP_NOT_A_ZIP`, with EINVAL's words as the detail.
///
/// # Safety
///
/// `ipa` and `dest` are null or NUL-terminated strings; `progress`, if not null, may be called with
/// `ctx` from this thread until this returns, and does not unwind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_unzip_extract(
    ipa: *const c_char,
    dest: *const c_char,
    progress: Option<unsafe extern "C" fn(ctx: *mut c_void, fraction: f32)>,
    ctx: *mut c_void,
) -> *const Ios32UnzipResult {
    let done = if ipa.is_null() || dest.is_null() {
        held(Ios32UnzipStatus::NotAZip, Vec::new(), EINVAL, Extracted::default())
    } else {
        // SAFETY: neither is null, so by the contract above each is a NUL-terminated string that
        // stays as it is for the length of the call.
        let (ipa, dest) = unsafe { (CStr::from_ptr(ipa), CStr::from_ptr(dest)) };
        let mut host = Foundation {
            progress: |fraction: f32| {
                if let Some(progress) = progress {
                    // SAFETY: the caller's function and its context, which the contract above says
                    // may be called with each other until this returns.
                    unsafe { progress(ctx, fraction) }
                }
            },
        };
        match ios32_unzip::extract(ipa.to_bytes(), dest.to_bytes(), &mut host) {
            Ok(extracted) => held(Ios32UnzipStatus::Ok, Vec::new(), 0, extracted),
            Err(refusal) => held(
                refusal.status().into(),
                refusal.detail(),
                Refusal::os_error(&refusal).map_or(0, Errno::get),
                Extracted::default(),
            ),
        }
    };
    let raw = Box::into_raw(done);
    // SAFETY: `raw` is a live box; its first field is the result, at the same address.
    unsafe { &raw const (*raw).result }
}

/// Frees what `ios32_unzip_extract` answered, once. Null does nothing.
///
/// # Safety
///
/// `result` is null or an answer of `ios32_unzip_extract` not yet freed, and nothing reads it after.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_unzip_result_free(result: *const Ios32UnzipResult) {
    if !result.is_null() {
        // SAFETY: by the contract above, the result of a box this library made, whose first field it
        // is: so it is the box's own address.
        drop(unsafe { Box::from_raw(result.cast_mut().cast::<Held>()) });
    }
}

/// A status as a stable short name -- for a log that has to say what happened on someone else's
/// phone, and for tests to ask by. Never a sentence. `?` for a number that is no status.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_unzip_status_name(status: i32) -> *const c_char {
    let name: &'static CStr = match status {
        0 => c"ok",
        1 => c"not-a-zip",
        2 => c"corrupt",
        3 => c"encrypted",
        4 => c"unsupported",
        5 => c"unsafe",
        6 => c"no-payload",
        7 => c"many-apps",
        8 => c"out-of-space",
        9 => c"write-failed",
        _ => c"?",
    };
    name.as_ptr()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    fn read(t: &Ios32UnzipText) -> Vec<u8> {
        // SAFETY: a text of a live result: `len` bytes and a NUL.
        let with_nul = unsafe { std::slice::from_raw_parts(t.text.cast::<u8>(), t.len + 1) };
        assert_eq!(with_nul[t.len], 0);
        with_nul[..t.len].to_vec()
    }

    #[test]
    fn a_null_argument_is_refused_with_einvals_words() {
        let dest = CString::new("/nowhere").unwrap();
        // SAFETY: a null pointer is allowed by the contract; the other is live.
        let r = unsafe { ios32_unzip_extract(ptr::null(), dest.as_ptr(), None, ptr::null_mut()) };
        // SAFETY: a live answer, freed once below.
        let got = unsafe { &*r };
        assert_eq!((got.status, read(&got.detail)), (Ios32UnzipStatus::NotAZip, b"Invalid argument".to_vec()));
        assert_eq!((got.damaged_count, got.damaged.is_null(), read(&got.name)), (0, true, Vec::new()));
        // SAFETY: freed once.
        unsafe { ios32_unzip_result_free(r) };
    }

    #[test]
    fn a_file_that_is_not_there_is_not_a_zip_and_says_the_os_errors_words_alone() {
        let ipa = CString::new("/nowhere/at/all.ipa").unwrap();
        let dest = CString::new("/nowhere").unwrap();
        // SAFETY: both strings are live.
        let r = unsafe { ios32_unzip_extract(ipa.as_ptr(), dest.as_ptr(), None, ptr::null_mut()) };
        // SAFETY: a live answer, freed once below.
        let got = unsafe { &*r };
        assert_eq!((got.status, read(&got.detail)), (Ios32UnzipStatus::NotAZip, b"No such file or directory".to_vec()));
        // SAFETY: freed once.
        unsafe { ios32_unzip_result_free(r) };
    }

    #[test]
    fn a_detail_and_an_os_error_are_joined() {
        let h = held(Ios32UnzipStatus::WriteFailed, b"Payload/X.app/a".to_vec(), 28, Extracted::default());
        assert_eq!(read(&h.result.detail), b"Payload/X.app/a: No space left on device");
        let named =
            Extracted { name: b"X.app".to_vec(), damaged: vec![b"a".to_vec(), b"b".to_vec()], shadowed: vec![] };
        let h = held(Ios32UnzipStatus::Ok, Vec::new(), 0, named);
        // SAFETY: the list has `damaged_count` texts, alive with `h`.
        let damaged = unsafe { std::slice::from_raw_parts(h.result.damaged, h.result.damaged_count) };
        assert_eq!(damaged.iter().map(read).collect::<Vec<_>>(), vec![b"a".to_vec(), b"b".to_vec()]);
        assert_eq!(
            (read(&h.result.name), h.result.shadowed.is_null(), read(&h.result.detail)),
            (b"X.app".to_vec(), true, vec![])
        );
    }

    #[test]
    fn every_status_has_its_name() {
        // SAFETY: each answer is a static C string.
        let name = |s| unsafe { CStr::from_ptr(ios32_unzip_status_name(s)) }.to_str().unwrap();
        let names: Vec<&str> = (0..=10).map(name).collect();
        assert_eq!(
            names,
            [
                "ok",
                "not-a-zip",
                "corrupt",
                "encrypted",
                "unsupported",
                "unsafe",
                "no-payload",
                "many-apps",
                "out-of-space",
                "write-failed",
                "?"
            ]
        );
    }
}

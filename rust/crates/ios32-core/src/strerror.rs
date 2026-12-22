//! The words of an OS error, as strerror says them, for the C ABI to put after a refusal's detail.
//!
//! Read through POSIX's `strerror_r` -- glibc's is `__xpg_strerror_r` -- into a buffer of the caller's
//! own: `strerror` may answer a buffer that a call on any other thread writes while it is read, and
//! an extraction or a build runs on whichever thread asked for it.

use core::ffi::{CStr, c_char};

unsafe extern "C" {
    #[cfg_attr(target_os = "linux", link_name = "__xpg_strerror_r")]
    fn strerror_r(errnum: i32, strerrbuf: *mut c_char, buflen: usize) -> i32;
}

/// strerror's words for `errno`, and for a number it has none for the words it has for that.
pub(crate) fn words(errno: i32) -> Vec<u8> {
    // Darwin's longest is under eighty bytes; one longer would be cut short here, not written past.
    let mut buf = [0u8; 256];
    // SAFETY: `buf` can be written for the length given, and strerror_r writes no more than that,
    // ending what it writes with a NUL, whatever it answers. What it answers is not needed: for a
    // number it has no words for it writes the ones strerror says and answers EINVAL.
    unsafe { strerror_r(errno, buf.as_mut_ptr().cast::<c_char>(), buf.len()) };
    CStr::from_bytes_until_nul(&buf).map_or(buf.as_slice(), CStr::to_bytes).to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe extern "C" {
        fn strerror(errnum: i32) -> *const c_char;
    }

    /// The words for a number strerror has none for, before the number: Darwin's, and glibc's.
    #[cfg(target_vendor = "apple")]
    const UNKNOWN: &str = "Unknown error: ";
    #[cfg(target_os = "linux")]
    const UNKNOWN: &str = "Unknown error ";

    #[test]
    fn the_words_are_strerrors() {
        for errno in (-2..120).chain([1000, i32::MAX, i32::MIN]) {
            // SAFETY: strerror answers a NUL-terminated string for any number; nothing else calls it
            // while it is read.
            let said = unsafe { CStr::from_ptr(strerror(errno)) }.to_bytes().to_vec();
            assert_eq!(words(errno), said, "errno {errno}");
        }
        assert_eq!(words(2), b"No such file or directory");
        assert_eq!(words(99999), format!("{UNKNOWN}99999").into_bytes());
    }

    #[test]
    fn threads_each_read_their_own_words() {
        let expected: Vec<Vec<u8>> = (1..=8).map(words).collect();
        std::thread::scope(|scope| {
            for (errno, want) in (1..=8).zip(&expected) {
                scope.spawn(move || {
                    for _ in 0..2000 {
                        assert_eq!(&words(errno), want);
                        assert_eq!(words(90000 + errno), format!("{UNKNOWN}{}", 90000 + errno).into_bytes());
                    }
                });
            }
        });
    }
}

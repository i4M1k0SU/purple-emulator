//! What CoreFoundation answers for the reader, asked of it directly: a name in Unicode's composed
//! form, the same folded as a volume that ignores case compares it, and the executable an
//! Info.plist names, in whichever of the three forms a plist is written in. Built for Apple's alone.
//!
//! These were the C++ door's (`core/src/unzip.cpp`), which the reader called back through for each;
//! they are asked here now, of the same CoreFoundation functions with the same arguments, so the
//! answers are the ones it gave: a name that is not UTF-8 is kept as it is, a string is taken out of
//! CoreFoundation by `CFStringGetCString` into room for its longest UTF-8 and cut at its first NUL,
//! and a plist that does not parse or names no executable is no answer. Both are asked only of an
//! archive with a damaged member or two members whose paths differ in case; a whole one costs no more.
#![cfg(target_vendor = "apple")]

use core::ffi::{c_char, c_void};
use core::ptr;

use crate::Host;

type CFIndex = isize;
type CFTypeRef = *const c_void;
type CFStringRef = *const c_void;
type CFMutableStringRef = *mut c_void;
type CFAllocatorRef = *const c_void;

const UTF8: u32 = 0x0800_0100; // kCFStringEncodingUTF8
const NORMALIZATION_FORM_C: isize = 2; // kCFStringNormalizationFormC
const COMPARE_CASE_INSENSITIVE: usize = 1; // kCFCompareCaseInsensitive
const PROPERTY_LIST_IMMUTABLE: usize = 0; // kCFPropertyListImmutable

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFAllocatorNull: CFAllocatorRef;
    fn CFStringCreateWithBytes(
        alloc: CFAllocatorRef,
        bytes: *const u8,
        len: CFIndex,
        encoding: u32,
        external: u8,
    ) -> CFStringRef;
    fn CFStringCreateMutableCopy(alloc: CFAllocatorRef, max: CFIndex, s: CFStringRef) -> CFMutableStringRef;
    fn CFStringNormalize(s: CFMutableStringRef, form: isize);
    fn CFStringFold(s: CFMutableStringRef, flags: usize, locale: CFTypeRef);
    fn CFStringGetLength(s: CFStringRef) -> CFIndex;
    fn CFStringGetMaximumSizeForEncoding(len: CFIndex, encoding: u32) -> CFIndex;
    fn CFStringGetCString(s: CFStringRef, buf: *mut c_char, size: CFIndex, encoding: u32) -> u8;
    fn CFDataCreateWithBytesNoCopy(
        alloc: CFAllocatorRef,
        bytes: *const u8,
        len: CFIndex,
        deallocator: CFAllocatorRef,
    ) -> CFTypeRef;
    fn CFPropertyListCreateWithData(
        alloc: CFAllocatorRef,
        data: CFTypeRef,
        options: usize,
        format: *mut isize,
        error: *mut CFTypeRef,
    ) -> CFTypeRef;
    fn CFGetTypeID(cf: CFTypeRef) -> usize;
    fn CFDictionaryGetTypeID() -> usize;
    fn CFStringGetTypeID() -> usize;
    fn CFDictionaryGetValue(dict: CFTypeRef, key: *const c_void) -> CFTypeRef;
    fn CFRelease(cf: CFTypeRef);
}

/// A CoreFoundation object this side made and releases.
struct Owned(CFTypeRef);

impl Drop for Owned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: a non-null object made by a CoreFoundation create or copy function, released once.
            unsafe { CFRelease(self.0) }
        }
    }
}

/// A string's text: room for its longest UTF-8 and the NUL, `CFStringGetCString`, and the bytes up to
/// the first NUL. Empty where CoreFoundation will not say it.
///
/// # Safety
///
/// `s` is a live CFString.
unsafe fn utf8(s: CFStringRef) -> Vec<u8> {
    // SAFETY: `s` is a live string, by the contract above.
    let max = unsafe { CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), UTF8) }.saturating_add(1);
    let mut buf = vec![0u8; usize::try_from(max).unwrap_or(0)];
    // SAFETY: `buf` has `max` writable bytes, which is the size handed over.
    if unsafe { CFStringGetCString(s, buf.as_mut_ptr().cast(), max, UTF8) } == 0 {
        return Vec::new();
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    buf.truncate(end);
    buf
}

/// A string of `bytes` as UTF-8, or none where they are not.
fn string(bytes: &[u8]) -> Option<Owned> {
    let len = CFIndex::try_from(bytes.len()).ok()?;
    // SAFETY: `bytes` is a live slice read for its length; the string copies them.
    let s = unsafe { CFStringCreateWithBytes(ptr::null(), bytes.as_ptr(), len, UTF8, 0) };
    (!s.is_null()).then_some(Owned(s))
}

/// `name` in Unicode's composed form (NFC), and folded as a volume that ignores case compares it when
/// `fold` is set. Bytes that are not UTF-8 come back as they are.
pub fn normalize(name: &[u8], fold: bool) -> Vec<u8> {
    let Some(s) = string(name) else { return name.to_vec() };
    // SAFETY: `s` is a live string; the copy is this side's to release.
    let m = Owned(unsafe { CFStringCreateMutableCopy(ptr::null(), 0, s.0) });
    drop(s);
    if m.0.is_null() {
        return name.to_vec();
    }
    let ms = m.0.cast_mut();
    // SAFETY: `ms` is the mutable copy just made.
    unsafe {
        CFStringNormalize(ms, NORMALIZATION_FORM_C);
        if fold {
            CFStringFold(ms, COMPARE_CASE_INSENSITIVE, ptr::null());
        }
        utf8(m.0)
    }
}

/// CFBundleExecutable out of an Info.plist's bytes, XML, binary or the old text form alike; none when
/// the plist does not parse or names none.
pub fn plist_executable(plist: &[u8]) -> Option<Vec<u8>> {
    let len = CFIndex::try_from(plist.len()).ok()?;
    // SAFETY: the bytes are borrowed, not copied, and not freed (kCFAllocatorNull); the data object is
    // released below, before the slice is gone.
    let data = Owned(unsafe { CFDataCreateWithBytesNoCopy(ptr::null(), plist.as_ptr(), len, kCFAllocatorNull) });
    if data.0.is_null() {
        return None;
    }
    // SAFETY: a live data object; no format or error is asked for.
    let list = Owned(unsafe {
        CFPropertyListCreateWithData(ptr::null(), data.0, PROPERTY_LIST_IMMUTABLE, ptr::null_mut(), ptr::null_mut())
    });
    drop(data);
    // SAFETY: `list` is null or a live property list, asked only for its type, and its value only
    // where it is a dictionary; the value is the dictionary's, not released here.
    let named = unsafe {
        if list.0.is_null() || CFGetTypeID(list.0) != CFDictionaryGetTypeID() {
            return None;
        }
        let key = string(b"CFBundleExecutable")?;
        let v = CFDictionaryGetValue(list.0, key.0);
        if v.is_null() || CFGetTypeID(v) != CFStringGetTypeID() {
            return None;
        }
        utf8(v)
    };
    Some(named)
}

/// The reader's host where CoreFoundation answers the names and the plist, and a caller's function
/// is told the progress.
pub struct Foundation<P: FnMut(f32)> {
    pub progress: P,
}

impl<P: FnMut(f32)> Host for Foundation<P> {
    fn progress(&mut self, fraction: f32) {
        (self.progress)(fraction);
    }

    fn normalize(&mut self, name: &[u8], fold: bool) -> Vec<u8> {
        normalize(name, fold)
    }

    fn plist_executable(&mut self, plist: &[u8]) -> Option<Vec<u8>> {
        plist_executable(plist).filter(|named| !named.is_empty())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_decomposed_name_is_composed_and_one_that_is_not_utf8_is_kept() {
        // "e" and a combining acute, as a Mac's file system writes it, against "é".
        assert_eq!(normalize("cafe\u{301}.app".as_bytes(), false), "café.app".as_bytes());
        assert_eq!(normalize(b"\xff\xfeGame", false), b"\xff\xfeGame");
        assert_eq!(normalize(b"", true), b"");
    }

    #[test]
    fn a_folded_name_compares_as_a_volume_that_ignores_case_compares_it() {
        assert_eq!(normalize(b"Payload/X.app/GAME", true), normalize(b"Payload/X.app/game", true));
        assert_eq!(normalize("CAFE\u{301}".as_bytes(), true), normalize("café".as_bytes(), true));
        assert_ne!(normalize(b"GAME", false), normalize(b"game", false));
    }

    #[test]
    fn the_executable_is_read_out_of_each_form_of_plist() {
        let xml = br#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Game</string></dict></plist>"#;
        assert_eq!(plist_executable(xml), Some(b"Game".to_vec()));
        let old = br#"{ CFBundleExecutable = "My Game"; }"#;
        assert_eq!(plist_executable(old), Some(b"My Game".to_vec()));
        // {"CFBundleExecutable": "G"} as Python's plistlib writes it in the binary form.
        let binary = b"bplist00\xd1\x01\x02\x5f\x10\x12CFBundleExecutableQG\x08\x0b\x20\
            \x00\x00\x00\x00\x00\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x03\
            \x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x22";
        assert_eq!(binary.len(), 69);
        assert_eq!(plist_executable(binary), Some(b"G".to_vec()));
        assert_eq!(plist_executable(b"<plist><array/></plist>"), None);
        assert_eq!(plist_executable(b"not a plist at all"), None);
        assert_eq!(
            plist_executable(b"<plist><dict><key>CFBundleExecutable</key><integer>3</integer></dict></plist>"),
            None
        );
    }
}

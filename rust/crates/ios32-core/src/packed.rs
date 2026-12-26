//! The C ABI of an image's packed form, `core/include/ios32/rust/image.h`: an image compressed into a
//! file, and expanded into another. The blocks are compressed with the system's libcompression, which
//! is Apple's, and so is what this is built for.
#![cfg(target_vendor = "apple")]

use core::ffi::{CStr, c_char, c_int, c_void};
use std::ffi::OsStr;
use std::fs::File;
use std::io;
use std::mem::ManuallyDrop;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::ptr;

use ios32_image::packed::{self, Codec, Failure, Packed};

use crate::image::{os_words, say};
use crate::macho::borrowed;

#[link(name = "compression")]
unsafe extern "C" {
    fn compression_encode_buffer(
        to: *mut u8,
        to_len: usize,
        from: *const u8,
        from_len: usize,
        scratch: *mut c_void,
        algorithm: u32,
    ) -> usize;
    fn compression_decode_buffer(
        to: *mut u8,
        to_len: usize,
        from: *const u8,
        from_len: usize,
        scratch: *mut c_void,
        algorithm: u32,
    ) -> usize;
}

unsafe extern "C" {
    fn fcntl(fd: c_int, command: c_int, ...) -> c_int;
}

const LZFSE: u32 = 0x801; // COMPRESSION_LZFSE
const F_PREALLOCATE: c_int = 42;
const F_ALLOCATEALL: u32 = 4;
const F_PEOFPOSMODE: c_int = 3;

/// `fstore_t`.
#[repr(C)]
struct Store {
    flags: u32,
    position: c_int,
    offset: i64,
    length: i64,
    allocated: i64,
}

/// LZFSE, which leaves about a fifth of an image. Of a 104 MB one zlib's deflate left as much and took
/// twice as long to compress it, and LZ4 left two fifths.
struct Lzfse;

impl Codec for Lzfse {
    fn pack(&self, whole: &[u8], packed: &mut [u8]) -> Option<usize> {
        // SAFETY: two live slices, each named with its own length, that do not overlap: one is
        // borrowed to be written. A null scratch has the library allocate its own.
        let n = unsafe {
            compression_encode_buffer(
                packed.as_mut_ptr(),
                packed.len(),
                whole.as_ptr(),
                whole.len(),
                ptr::null_mut(),
                LZFSE,
            )
        };
        (n != 0).then_some(n)
    }

    fn unpack(&self, packed: &[u8], whole: &mut [u8]) -> bool {
        // SAFETY: as in `pack`.
        let n = unsafe {
            compression_decode_buffer(
                whole.as_mut_ptr(),
                whole.len(),
                packed.as_ptr(),
                packed.len(),
                ptr::null_mut(),
                LZFSE,
            )
        };
        n == whole.len()
    }
}

/// Has the file system find `len` bytes for a file that has none, or say that it cannot. Asked before
/// anything is written, since a write into a full volume may be refused only once it is flushed, which
/// for a file that is mapped is a page that is not there. A file system that does not know the
/// question is asked nothing.
fn reserve(file: &File, len: u64) -> io::Result<()> {
    let Ok(length) = i64::try_from(len) else { return Err(io::ErrorKind::FileTooLarge.into()) };
    let mut store = Store { flags: F_ALLOCATEALL, position: F_PEOFPOSMODE, offset: 0, length, allocated: 0 };
    // SAFETY: the command's argument is an fstore_t, which `Store` is laid out as and which lives until
    // the call returns.
    if unsafe { fcntl(file.as_raw_fd(), F_PREALLOCATE, &raw mut store) } == -1 {
        let why = io::Error::last_os_error();
        if why.kind() == io::ErrorKind::StorageFull {
            return Err(why);
        }
    }
    file.set_len(len)
}

fn expand(from: &File, to: &File) -> Result<(), Failure> {
    let packed = Packed::read(from)?;
    reserve(to, packed.image_len()).map_err(Failure::Write)?;
    packed.expand(from, to, &Lzfse)
}

fn path(text: &CStr) -> &OsStr {
    OsStr::from_bytes(text.to_bytes())
}

/// The caller's descriptor as a file, for the length of a call: it stays open.
///
/// # Safety
///
/// `fd` is open and stays so for as long as the answer is used.
unsafe fn lent(fd: c_int) -> ManuallyDrop<File> {
    // SAFETY: open, by the contract above, and never closed by the answer, which does not drop.
    ManuallyDrop::new(unsafe { File::from_raw_fd(fd) })
}

/// Writes the packed form of the image in `image`'s `len` bytes to `to`: zero, or the length of why not,
/// of which as much as fits is written to `why`. The file is not taken away where that fails.
///
/// # Safety
///
/// `image` is null or names `len` bytes that can be read, `to` is a NUL-terminated path, and `why` is
/// null or names `cap` bytes that can be written and overlap neither.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_pack(
    image: *const u8,
    len: usize,
    to: *const c_char,
    why: *mut u8,
    cap: usize,
) -> usize {
    // SAFETY: the contract above, for the length of this call.
    let (image, to) = unsafe { (borrowed(image, len), CStr::from_ptr(to)) };
    let packed = packed::pack(image, &Lzfse).and_then(|bytes| {
        std::fs::write(path(to), bytes).map_err(|e| format!("write {}: {}", to.to_string_lossy(), os_words(&e)))
    });
    match packed {
        Ok(()) => 0,
        // SAFETY: the contract above is `say`'s.
        Err(text) => unsafe { say(text.as_bytes(), why, cap) },
    }
}

/// Writes the image a packed file holds to `to`, an empty file: zero, or the length of why not, of which
/// as much as fits is written to `why`. `error` is the errno of a read or a write that failed, and zero
/// where the file is not a packed image or is damaged.
///
/// # Safety
///
/// `from` is open to read and `to` to write, `why` is null or names `cap` bytes that can be written, and
/// `error` names an int that can be.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_expand(
    from: c_int,
    to: c_int,
    error: *mut c_int,
    why: *mut u8,
    cap: usize,
) -> usize {
    // SAFETY: the contract above, for the length of this call.
    let (from, to) = unsafe { (lent(from), lent(to)) };
    let (text, errno) = match expand(&from, &to) {
        Ok(()) => (String::new(), 0),
        Err(Failure::Damaged(what)) => (what.to_string(), 0),
        Err(Failure::Read(e) | Failure::Write(e)) => (os_words(&e), e.raw_os_error().unwrap_or(0)),
    };
    // SAFETY: the contract above, and `say`'s.
    unsafe {
        error.write(errno);
        say(text.as_bytes(), why, cap)
    }
}

/// Whether the image at `at`, packed or not, imports a symbol whose name starts with `prefix`. False for
/// one that cannot be read. Of a packed one only what is before its code is expanded.
///
/// # Safety
///
/// Both are NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_file_imports(at: *const c_char, prefix: *const c_char) -> bool {
    // SAFETY: the contract above, for the length of this call.
    let (at, prefix) = unsafe { (CStr::from_ptr(at), CStr::from_ptr(prefix)) };
    File::open(path(at)).is_ok_and(|file| packed::imports(&file, prefix.to_bytes(), &Lzfse).unwrap_or(false))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    fn sentence(call: impl FnOnce(*mut u8, usize) -> usize) -> String {
        let mut why = [0u8; 200];
        let n = call(why.as_mut_ptr(), why.len());
        String::from_utf8(why[..n].to_vec()).unwrap()
    }

    /// An image with no table in it, of several blocks: one LZFSE makes little of, and the rest zeroes.
    fn image() -> Vec<u8> {
        let mut out = b"IOS32IMG".to_vec();
        out.extend(ios32_image::IMAGE_VERSION.to_le_bytes());
        out.resize(1000, 0);
        let mut x = 1u32;
        out.extend((0..200_000).flat_map(|_| {
            x = x.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            x.to_le_bytes()
        }));
        out.resize(2_500_000, 0);
        out
    }

    #[test]
    fn an_image_is_packed_into_a_file_and_expanded_into_another() {
        let dir = std::env::temp_dir().join(format!("ios32-core-packed-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (at, out) = (dir.join("a.i32"), dir.join("b.i32"));
        let name = CString::new(at.as_os_str().as_bytes()).unwrap();
        let image = image();
        let pack = |image: &[u8], to: &CStr| {
            sentence(|why, cap| {
                // SAFETY: a live image, a path, and room for the sentence with its length.
                unsafe { ios32_image_pack(image.as_ptr(), image.len(), to.as_ptr(), why, cap) }
            })
        };
        assert_eq!(pack(&image, &name), "");
        assert!(std::fs::metadata(&at).unwrap().len() < 1_000_000);
        let expand = |errno: &mut c_int| {
            let (from, to) = (File::open(&at).unwrap(), File::create(&out).unwrap());
            sentence(|why, cap| {
                // SAFETY: two open files, an int, and room for the sentence with its length.
                unsafe { ios32_image_expand(from.as_raw_fd(), to.as_raw_fd(), errno, why, cap) }
            })
        };
        let mut errno = -1;
        assert_eq!((expand(&mut errno), errno), (String::new(), 0));
        assert_eq!(std::fs::read(&out).unwrap(), image);
        // Not a packed one, and a place that cannot be written.
        std::fs::write(&at, &image).unwrap();
        assert_eq!((expand(&mut errno), errno), ("bad magic (not a packed .i32 image)".to_string(), 0));
        assert_eq!(pack(&image[..100], &name), "image truncated");
        assert_eq!(pack(&image, c"/nowhere/a.i32"), "write /nowhere/a.i32: No such file or directory");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn more_than_a_volume_has_is_refused_before_anything_is_written() {
        let at = std::env::temp_dir().join(format!("ios32-core-reserve-{}", std::process::id()));
        let file = File::create(&at).unwrap();
        assert_eq!(reserve(&file, 1 << 50).unwrap_err().kind(), io::ErrorKind::StorageFull);
        assert_eq!(file.metadata().unwrap().len(), 0);
        reserve(&file, 1 << 20).unwrap();
        assert_eq!(file.metadata().unwrap().len(), 1 << 20);
        std::fs::remove_file(at).unwrap();
    }

    #[test]
    fn an_image_that_cannot_be_read_imports_nothing() {
        // SAFETY: two NUL-terminated strings.
        assert!(!unsafe { ios32_image_file_imports(c"/nowhere/a.i32".as_ptr(), c"".as_ptr()) });
    }
}

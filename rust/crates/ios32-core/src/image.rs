//! The C ABI of the image's computing parts: `core/include/ios32/rust/image.h`.

use std::num::NonZeroU32;
use std::ptr;
use std::slice;

use ios32_image::launcher::{self, BuiltFrom};
use ios32_image::writer::{self, SegmentRecord, StandinCode, StandinEntry, StandinName};
use ios32_image::{self as image, StringTable};
use ios32_ir::{Flags, Record};
use ios32_macho::{LibraryOrdinal, MachO};

use crate::macho::{Ios32Macho, Ios32MachoBytes, Ios32MachoStatus, borrowed, handle, status_of};
use crate::strerror;

/// The numbers of the .i32 format as this library has them, for the C++ to hold against its own.
#[repr(C)]
pub struct Ios32ImageFormat {
    pub version: u32,
    pub lowering: u32,
    pub header_size: u32,
    pub segment_size: u32,
    pub section_size: u32,
    pub bind_size: u32,
    pub export_size: u32,
    pub standin_entry_size: u32,
    pub record_size: u32,
    pub no_record: u32,
    pub if_thumb: u32,
    pub op_count: u32,
    pub packed_version: u32,
    pub packed_header_size: u32,
}

static FORMAT: Ios32ImageFormat = Ios32ImageFormat {
    version: image::IMAGE_VERSION,
    lowering: image::LOWERING_REVISION,
    header_size: image::HEADER_SIZE as u32,
    segment_size: image::SEGMENT_SIZE as u32,
    section_size: image::SECTION_SIZE as u32,
    bind_size: image::BIND_SIZE as u32,
    export_size: image::EXPORT_SIZE as u32,
    standin_entry_size: image::STANDIN_ENTRY_SIZE as u32,
    record_size: Record::SIZE as u32,
    no_record: ios32_ir::NO_RECORD,
    if_thumb: Flags::THUMB.bits() as u32,
    op_count: ios32_ir::opcodes::COUNT as u32,
    packed_version: image::packed::PACKED_VERSION,
    packed_header_size: image::packed::PACKED_HEADER_SIZE as u32,
};

const _: () = assert!(
    size_of::<SegmentRecord>() == image::SEGMENT_SIZE
        && size_of::<StandinEntry>() == image::STANDIN_ENTRY_SIZE
        && size_of::<StandinCode>() == 16
);

/// The format's numbers as the library was built with them. Never null, and never freed.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_image_format() -> *const Ios32ImageFormat {
    &FORMAT
}

/// Writes as much of `text` as `cap` has room for and says how long the whole of it is.
///
/// # Safety
///
/// `out` is null or names `cap` bytes that can be written.
pub(crate) unsafe fn say(text: &[u8], out: *mut u8, cap: usize) -> usize {
    if !out.is_null() && cap != 0 {
        let n = text.len().min(cap);
        // SAFETY: `out` is not null, so by the contract above it names `cap` writable bytes, of which
        // the first `n` are written; `text` is a live slice at least `n` long and is not the
        // caller's buffer.
        unsafe { ptr::copy_nonoverlapping(text.as_ptr(), out, n) };
    }
    text.len()
}

/// Whether a file is an image this host can read with every table inside it: zero, or the length of
/// the refusal, of which as much as fits is written to `why`.
///
/// # Safety
///
/// `data` is null or names `len` bytes that can be read; `why` is null or names `cap` bytes that can
/// be written and do not overlap them.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_check(data: *const u8, len: usize, why: *mut u8, cap: usize) -> usize {
    // SAFETY: the contract above is `borrowed`'s, for the length of this call.
    let file = unsafe { borrowed(data, len) };
    match image::check(file) {
        Ok(()) => 0,
        // SAFETY: the contract above is `say`'s.
        Err(text) => unsafe { say(text.as_bytes(), why, cap) },
    }
}

/// Sets, in `bits`, the bit of each record that the next record in the array follows in the guest's
/// address space. `bits` is handed in zeroed.
///
/// # Safety
///
/// `code` names `n_code` records of sixteen bytes and `pcmap` names `n_pcmap` words of four, both
/// readable; `bits` names `bits_len` bytes that can be written and overlap neither. A null pointer is
/// allowed where its count is zero.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_linear_next(
    code: *const u8,
    n_code: usize,
    pcmap: *const u8,
    n_pcmap: usize,
    pcmap_base: u32,
    bits: *mut u8,
    bits_len: usize,
) {
    if bits.is_null() || bits_len == 0 {
        return;
    }
    // SAFETY: by the contract above `code` names n_code * 16 readable bytes, or is null.
    let code = unsafe { borrowed(code, n_code.saturating_mul(Record::SIZE)) };
    // SAFETY: by the contract above `pcmap` names n_pcmap * 4 readable bytes, or is null.
    let pcmap = unsafe { borrowed(pcmap, n_pcmap.saturating_mul(4)) };
    // SAFETY: `bits` is not null, so by the contract above it names `bits_len` writable bytes that
    // nothing else reads or writes during the call.
    let bits = unsafe { slice::from_raw_parts_mut(bits, bits_len) };
    image::linear_next(code, pcmap, pcmap_base, bits);
}

/// An image's string table as it is built. Opaque to C.
pub struct Ios32ImageStrings(StringTable);

/// An empty string table: one NUL, which is the empty string at offset 0.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_image_strings_new() -> *mut Ios32ImageStrings {
    Box::into_raw(Box::new(Ios32ImageStrings(StringTable::new())))
}

/// The offset of a string in the table, added at the end if it is not there yet.
///
/// # Safety
///
/// `strings` came from `ios32_image_strings_new` and has not been freed, and no other call uses it
/// meanwhile; `s` is null or names `len` bytes that can be read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_strings_add(strings: *mut Ios32ImageStrings, s: *const u8, len: usize) -> u32 {
    // SAFETY: by the contract above it is a live Box of this module's that nothing else borrows.
    let table = unsafe { &mut *strings };
    // SAFETY: the contract above is `borrowed`'s, for the length of this call.
    table.0.add(unsafe { borrowed(s, len) })
}

/// The table's bytes, good until the next add or the free.
///
/// # Safety
///
/// `strings` came from `ios32_image_strings_new` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_strings_data(strings: *const Ios32ImageStrings) -> Ios32MachoBytes {
    // SAFETY: by the contract above it is a live Box of this module's.
    let table = unsafe { &*strings };
    Ios32MachoBytes { ptr: table.0.data().as_ptr(), len: table.0.data().len() }
}

/// Ends a string table. Null is allowed.
///
/// # Safety
///
/// `strings` is null or came from `ios32_image_strings_new` and has not been freed, and nothing uses
/// it or its bytes after this.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_strings_free(strings: *mut Ios32ImageStrings) {
    if !strings.is_null() {
        // SAFETY: not null, so by the contract above it is a Box this module leaked and still owns.
        drop(unsafe { Box::from_raw(strings) });
    }
}

#[repr(C)]
pub struct Ios32ImageSlot {
    pub address: u32,
    pub value: u32,
}

/// Bind slots whose symbol the image defines itself, by slot, or why the binds could not be read.
#[repr(C)]
pub struct Ios32ImageSlots {
    pub status: Ios32MachoStatus,
    pub error: Ios32MachoBytes,
    pub items: *const Ios32ImageSlot,
    pub count: usize,
    kept: (Vec<Ios32ImageSlot>, String),
}

/// The parse behind a handle C gave back.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed, and is not freed during `'h`.
unsafe fn parsed<'h>(macho: *const Ios32Macho) -> &'h Result<MachO<'h>, ios32_macho::Error> {
    // SAFETY: the contract above is `handle`'s.
    unsafe { handle(macho) }.parsed()
}

/// The bind slots whose symbol the image defines itself and what belongs in each. The caller's, to
/// give to `ios32_image_slots_free`.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_local_definitions(macho: *const Ios32Macho) -> *mut Ios32ImageSlots {
    // SAFETY: the contract above is `parsed`'s.
    let found = match unsafe { parsed(macho) } {
        Ok(mo) => writer::local_definitions(mo),
        Err(e) => Err(e.clone()),
    };
    let mut slots = Box::new(match found {
        Ok(pairs) => Ios32ImageSlots {
            status: Ios32MachoStatus::Ok,
            error: Ios32MachoBytes { ptr: ptr::null(), len: 0 },
            items: ptr::null(),
            count: 0,
            kept: (
                pairs.into_iter().map(|(address, value)| Ios32ImageSlot { address, value }).collect(),
                String::new(),
            ),
        },
        Err(e) => Ios32ImageSlots {
            status: status_of(&e),
            error: Ios32MachoBytes { ptr: ptr::null(), len: 0 },
            items: ptr::null(),
            count: 0,
            kept: (Vec::new(), e.into_text()),
        },
    });
    slots.items = slots.kept.0.as_ptr();
    slots.count = slots.kept.0.len();
    slots.error = Ios32MachoBytes { ptr: slots.kept.1.as_ptr(), len: slots.kept.1.len() };
    Box::into_raw(slots)
}

/// Ends what `ios32_image_local_definitions` gave. Null is allowed.
///
/// # Safety
///
/// `slots` is null or came from `ios32_image_local_definitions` and has not been freed, and nothing
/// uses it after this.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_slots_free(slots: *mut Ios32ImageSlots) {
    if !slots.is_null() {
        // SAFETY: not null, so by the contract above it is a Box this module leaked and still owns.
        drop(unsafe { Box::from_raw(slots) });
    }
}

/// The name a bind's library has in an image, for a library ordinal: the whole length, of which as
/// much as fits is written to `out`. Zero for a binary that was refused.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed; `out` is null or names `cap` bytes
/// that can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_library_name(
    macho: *const Ios32Macho,
    ordinal: i32,
    out: *mut u8,
    cap: usize,
) -> usize {
    // SAFETY: the contract above is `parsed`'s.
    let Ok(mo) = (unsafe { parsed(macho) }) else { return 0 };
    // SAFETY: the contract above is `say`'s.
    unsafe { say(&writer::library_name(mo, LibraryOrdinal::from(ordinal)), out, cap) }
}

/// Where a guest address falls in the concatenated segment payloads. False, with `out` untouched,
/// when no segment has a payload behind a word there.
///
/// # Safety
///
/// `segments` names `count` records laid out as `ImageSegment` is, at an address a 32-bit word can be
/// loaded from, or is null with a count of zero; `out` can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_payload_offset(
    segments: *const SegmentRecord,
    count: usize,
    addr: u32,
    out: *mut u32,
) -> bool {
    if segments.is_null() || count == 0 || out.is_null() {
        return false;
    }
    // SAFETY: `segments` is not null, so by the contract above it names `count` aligned records that
    // nothing writes during the call.
    let segments = unsafe { slice::from_raw_parts(segments, count) };
    match writer::payload_offset(segments, addr) {
        Some(off) => {
            // SAFETY: `out` is not null, so by the contract above it can be written.
            unsafe { *out = off };
            true
        }
        None => false,
    }
}

/// A stand-in known by the name of the function it stands in for.
#[repr(C)]
pub struct Ios32ImageStandinName {
    pub symbol: Ios32MachoBytes,
    pub id: u32,
}

/// The lists of stand-ins as C hands them in, as the crate reads them.
///
/// # Safety
///
/// `names` names `n_names` records whose `symbol` each names bytes that can be read, and `codes`
/// names `n_codes` records, all unwritten for `'n`; a null pointer is allowed where its count is zero.
unsafe fn stand_ins<'n>(
    names: *const Ios32ImageStandinName,
    n_names: usize,
    codes: *const StandinCode,
    n_codes: usize,
) -> (Vec<StandinName<'n>>, &'n [StandinCode]) {
    let names: &[Ios32ImageStandinName] = if names.is_null() || n_names == 0 {
        &[]
    } else {
        // SAFETY: not null, so by the contract above it names `n_names` readable records.
        unsafe { slice::from_raw_parts(names, n_names) }
    };
    let names = names
        .iter()
        // SAFETY: by the contract above each record's symbol names readable bytes that stay for `'n`.
        .map(|n| StandinName { symbol: unsafe { borrowed(n.symbol.ptr, n.symbol.len) }, id: n.id })
        .collect();
    let codes: &[StandinCode] = if codes.is_null() || n_codes == 0 {
        &[]
    } else {
        // SAFETY: not null, so by the contract above it names `n_codes` readable records.
        unsafe { slice::from_raw_parts(codes, n_codes) }
    };
    (names, codes)
}

/// The stand-ins a binary is eligible for, sorted by address: how many there are, of which the first
/// `cap` are written to `out`. Never more than `n_names + n_codes`. Zero for a binary that was
/// refused.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed; `names` and `codes` are as
/// `stand_ins` asks; `out` is null or names `cap` records that can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_substitutions(
    macho: *const Ios32Macho,
    names: *const Ios32ImageStandinName,
    n_names: usize,
    codes: *const StandinCode,
    n_codes: usize,
    out: *mut StandinEntry,
    cap: usize,
) -> usize {
    // SAFETY: the contract above is `parsed`'s.
    let Ok(mo) = (unsafe { parsed(macho) }) else { return 0 };
    // SAFETY: the contract above is `stand_ins`'s, for the length of this call.
    let (names, codes) = unsafe { stand_ins(names, n_names, codes, n_codes) };
    let recs = writer::substitutions_in(mo, &names, codes);
    if !out.is_null() {
        let n = recs.len().min(cap);
        // SAFETY: `out` is not null, so by the contract above it names `cap` writable records, of
        // which the first `n` are written from a live Vec at least `n` long.
        unsafe { ptr::copy_nonoverlapping(recs.as_ptr(), out, n) };
    }
    recs.len()
}

/// The span of guest addresses the binary's segments map. False, with nothing written, when it has
/// no loadable segment or was refused.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed; `base` and `end` can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_vm_span(macho: *const Ios32Macho, base: *mut u32, end: *mut u32) -> bool {
    // SAFETY: the contract above is `parsed`'s.
    let Ok(mo) = (unsafe { parsed(macho) }) else { return false };
    let Some((lo, hi)) = writer::vm_span(mo) else { return false };
    if base.is_null() || end.is_null() {
        return false;
    }
    // SAFETY: neither is null, so by the contract above both can be written.
    unsafe {
        *base = lo;
        *end = hi;
    }
    true
}

/// Whether an image's header is of this executable. True of a file that does not parse or maps
/// nothing: such a file is no reason to convert anything again.
///
/// # Safety
///
/// `macho` is null or names `len` bytes that can be read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_header_is_of(
    cpu_subtype: u32,
    entry: u32,
    vm_base: u32,
    vm_size: u32,
    macho: *const u8,
    len: usize,
) -> bool {
    // SAFETY: the contract above is `borrowed`'s, for the length of this call.
    let file = unsafe { borrowed(macho, len) };
    // A subtype of nought is an image from before the header said, which is of any slice.
    let header = BuiltFrom { subtype: NonZeroU32::new(cpu_subtype), entry, vm_base, vm_size };
    launcher::image_header_is_of(&header, file).unwrap_or(true)
}

/// How many pointers of a prebound binary read differently as dyld reads them. Zero for a file that
/// is not prebound or does not parse.
///
/// # Safety
///
/// `macho` is null or names `len` bytes that can be read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_prebinding_fixes_for(macho: *const u8, len: usize) -> u32 {
    // SAFETY: the contract above is `borrowed`'s, for the length of this call.
    launcher::prebinding_fixes_for(unsafe { borrowed(macho, len) }).unwrap_or(0)
}

/// FNV-1a over a function's bytes: what a stand-in known by its code is known by.
///
/// # Safety
///
/// `code` is null or names `len` bytes that can be read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_code_hash(code: *const u8, len: usize) -> u64 {
    // SAFETY: the contract above is `borrowed`'s, for the length of this call.
    writer::code_hash(unsafe { borrowed(code, len) })
}

/// What came of `ios32_image_build`: `Ios32ImageBuild`.
#[repr(C)]
pub struct Ios32ImageBuild {
    /// Nought for an image made, one for none, with `error` saying why.
    pub status: u32,
    pub error: Ios32MachoBytes,
    /// The image's bytes, where it was not written to a file.
    pub bytes: Ios32MachoBytes,
}

/// The answer and what it points into, freed as one; the answer is first.
#[repr(C)]
struct Built {
    answer: Ios32ImageBuild,
    error: String,
    bytes: Vec<u8>,
}

/// strerror's words for an OS error.
pub(crate) fn os_words(e: &std::io::Error) -> String {
    String::from_utf8_lossy(&strerror::words(e.raw_os_error().unwrap_or(0))).into_owned()
}

/// Builds the `.i32` image of the Mach-O in `macho`'s `len` bytes: everything the loader needs,
/// resolved here and laid out as flat tables (docs/image-format.md). With `out_path`, writes it there
/// and answers no bytes; without, answers them. `progress`, where it is not null, is told each stage
/// and how far into it, with `ctx`: "parsing", "binds", the lowering's own, "writing", and "done"
/// once a file is written. Never null; the caller frees it with `ios32_image_build_free`. The
/// lowering commits the fault `ios32_lower_set_mutation` asked for, if any.
///
/// # Safety
///
/// `macho` has `len` readable bytes (or is null with `len` nought), `out_path` is null or a
/// NUL-terminated path, and `progress` is null or may be called with `ctx` from this thread until
/// this returns, keeps no name it is handed, and does not unwind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_build(
    macho: *const u8,
    len: usize,
    out_path: *const core::ffi::c_char,
    progress: Option<crate::build::Ios32ImageProgress>,
    ctx: *mut core::ffi::c_void,
) -> *const Ios32ImageBuild {
    // SAFETY: the contract above.
    let file = unsafe { borrowed(macho, len) };
    let mut tell_c = |stage: &[u8], done: f32| {
        if let Some(p) = progress {
            // SAFETY: the caller's function and context, by the contract above.
            unsafe { p(ctx, stage.as_ptr(), stage.len(), done) };
        }
    };
    let mut told: Option<crate::build::Tell<'_>> = Some(&mut tell_c);
    let made =
        crate::build::build_image_bytes(file, &mut told, crate::lower::mutation()).map_err(|failed| failed.text());
    let made = match (made, out_path.is_null()) {
        (Ok(bytes), true) => Ok(bytes),
        (Ok(bytes), false) => {
            // SAFETY: not null, so a NUL-terminated path by the contract above.
            let path = unsafe { core::ffi::CStr::from_ptr(out_path) };
            let shown = path.to_string_lossy();
            use std::io::Write;
            let path =
                std::path::Path::new(<std::ffi::OsStr as std::os::unix::ffi::OsStrExt>::from_bytes(path.to_bytes()));
            match std::fs::File::create(path) {
                Err(e) => Err(format!("open {shown}: {}", os_words(&e))),
                Ok(mut f) => match f.write_all(&bytes) {
                    Err(e) => Err(format!("write {shown}: {}", os_words(&e))),
                    Ok(()) => {
                        tell_c(b"done", 1.0);
                        Ok(Vec::new())
                    }
                },
            }
        }
        (Err(why), _) => Err(why),
    };
    let built = match made {
        Ok(bytes) => Box::new(Built { answer: blank(0), error: String::new(), bytes }),
        Err(error) => Box::new(Built { answer: blank(1), error, bytes: Vec::new() }),
    };
    let mut built = built;
    // The buffers do not move when the box does, so the views stay good for as long as it lives.
    built.answer.error = Ios32MachoBytes { ptr: built.error.as_ptr(), len: built.error.len() };
    built.answer.bytes = Ios32MachoBytes { ptr: built.bytes.as_ptr(), len: built.bytes.len() };
    let raw = Box::into_raw(built);
    // SAFETY: a live box this function made, whose first field is the answer.
    unsafe { &raw const (*raw).answer }
}

fn blank(status: u32) -> Ios32ImageBuild {
    let none = Ios32MachoBytes { ptr: ptr::null(), len: 0 };
    Ios32ImageBuild { status, error: none, bytes: Ios32MachoBytes { ptr: ptr::null(), len: 0 } }
}

/// Frees what `ios32_image_build` answered, once. Null does nothing.
///
/// # Safety
///
/// `build` is null or an answer of `ios32_image_build` not yet freed, read by nothing after.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_build_free(build: *const Ios32ImageBuild) {
    if !build.is_null() {
        // SAFETY: by the contract above, the first field of a box this library made.
        drop(unsafe { Box::from_raw(build.cast_mut().cast::<Built>()) });
    }
}

/// How many stand-ins the binary in `macho` is eligible for, by the lists the build reads: what an
/// image built of it now would carry. `UINT32_MAX` for a file that does not parse.
///
/// # Safety
///
/// `macho` has `len` readable bytes, or is null with `len` nought.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_image_substitution_count_for(macho: *const u8, len: usize) -> u32 {
    // SAFETY: the contract above.
    let file = unsafe { borrowed(macho, len) };
    launcher::substitution_count_for(file, writer::STANDIN_NAMES, writer::STANDIN_CODES).unwrap_or(u32::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::macho::{ios32_macho_free, ios32_macho_open};

    #[test]
    fn the_format_handed_back_is_the_crates() {
        // SAFETY: the pointer is to a static.
        let f = unsafe { &*ios32_image_format() };
        assert_eq!((f.version, f.lowering, f.header_size, f.record_size), (5, 14, 128, 16));
        assert_eq!((f.no_record, f.if_thumb), (u32::MAX, 0x80));
        assert!(f.op_count > 100);
    }

    #[test]
    fn a_refusal_is_written_as_far_as_there_is_room_and_its_whole_length_said() {
        let image = [0u8; 200];
        let mut why = [b'.'; 16];
        // SAFETY: both buffers are live for the call and do not overlap; null with no room is allowed.
        unsafe {
            let said = ios32_image_check(image.as_ptr(), image.len(), why.as_mut_ptr(), why.len());
            assert_eq!(said, "bad magic (not an .i32 image)".len());
            assert_eq!(&why, b"bad magic (not a");
            assert_eq!(ios32_image_check(image.as_ptr(), 100, ptr::null_mut(), 0), "image truncated".len());
            assert_eq!(ios32_image_check(ptr::null(), 0, why.as_mut_ptr(), 4), "image truncated".len());
            assert_eq!(&why[..5], b"imagm");
        }
        let mut sound = b"IOS32IMG".to_vec();
        sound.extend_from_slice(&5u32.to_le_bytes());
        sound.resize(128, 0);
        let mut why = [b'.'; 8];
        // SAFETY: as above.
        assert_eq!(unsafe { ios32_image_check(sound.as_ptr(), sound.len(), why.as_mut_ptr(), why.len()) }, 0);
        assert_eq!(&why, b"........");
        let mut bits = [0u8; 1];
        // SAFETY: no records and no map, which a null pointer may stand for; `bits` is live.
        unsafe { ios32_image_linear_next(ptr::null(), 0, ptr::null(), 0, 0, bits.as_mut_ptr(), 1) };
        assert_eq!(bits, [0]);
    }

    #[test]
    fn a_string_table_is_built_through_the_abi() {
        // SAFETY: the table is used by this thread alone and freed once, after its bytes are read.
        unsafe {
            let t = ios32_image_strings_new();
            assert_eq!(ios32_image_strings_add(t, b"__TEXT".as_ptr(), 6), 1);
            assert_eq!(ios32_image_strings_add(t, ptr::null(), 0), 0);
            assert_eq!(ios32_image_strings_add(t, b"_main".as_ptr(), 5), 8);
            assert_eq!(ios32_image_strings_add(t, b"__TEXT".as_ptr(), 6), 1);
            let data = ios32_image_strings_data(t);
            assert_eq!(borrowed(data.ptr, data.len), b"\0__TEXT\0_main\0");
            ios32_image_strings_free(t);
            ios32_image_strings_free(ptr::null_mut());
        }
    }

    #[test]
    fn what_is_asked_of_a_refused_binary_is_answered_with_nothing() {
        let file = [0u8; 64];
        let mut name = [0u8; 8];
        let (mut base, mut end, mut off) = (7u32, 7u32, 7u32);
        // SAFETY: `file` outlives the handle; every out-pointer is to a live local.
        unsafe {
            let h = ios32_macho_open(file.as_ptr(), file.len());
            assert_eq!(ios32_image_library_name(h, 0, name.as_mut_ptr(), name.len()), 0);
            assert!(!ios32_image_vm_span(h, &mut base, &mut end));
            assert_eq!(ios32_image_substitutions(h, ptr::null(), 0, ptr::null(), 0, ptr::null_mut(), 0), 0);
            let slots = ios32_image_local_definitions(h);
            assert_eq!(((*slots).status, (*slots).count), (Ios32MachoStatus::Refused, 0));
            assert_eq!(
                borrowed((*slots).error.ptr, (*slots).error.len),
                b"not a little-endian 32-bit Mach-O (magic=0)"
            );
            ios32_image_slots_free(slots);
            ios32_image_slots_free(ptr::null_mut());
            ios32_macho_free(h);
            assert!(!ios32_image_payload_offset(ptr::null(), 0, 0x1000, &mut off));
            let segs = [SegmentRecord {
                vmaddr: 0x1000,
                vmsize: 0x1000,
                data_off: 0x40,
                data_size: 0x10,
                prot: 5,
                name_off: 1,
            }];
            assert!(ios32_image_payload_offset(segs.as_ptr(), 1, 0x1008, &mut off));
            assert!(ios32_image_header_is_of(9, 1, 2, 3, file.as_ptr(), file.len()));
            assert_eq!(ios32_image_prebinding_fixes_for(file.as_ptr(), file.len()), 0);
            assert_eq!(ios32_image_code_hash(b"a".as_ptr(), 1), 0xaf63_dc4c_8601_ec8c);
        }
        assert_eq!((base, end, off), (7, 7, 0x48));
    }
}

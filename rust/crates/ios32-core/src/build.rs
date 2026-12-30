//! The build of a `.i32` image from a Mach-O: `core/include/ios32/rust/image.h`, `ios32_image_build`.
//!
//! The layout, every field and how the format is versioned are in docs/image-format.md. Every byte of
//! the result is the one the C++ builder this was written from (`core/src/lower/image.cpp`, deleted)
//! wrote, which is the one `tools/m32/image.py` writes for the same binary. What it asks of the binary
//! and of bytes alone -- the string table, which slots the image answers itself, a library's name,
//! where a slot's payload is, the stand-ins, the span -- is `ios32-image`'s; the code map and the
//! lowering are `ios32-lower`'s; the reader is `ios32-macho`'s. The driving and the layout are here,
//! so a conversion is one call into the library where it was a call for every string, bind and table.

use core::ffi::c_void;
use core::fmt;
use std::collections::{BTreeMap, HashSet};

use ios32_image::StringTable;
use ios32_image::writer::{
    STANDIN_CODES, STANDIN_NAMES, SegmentRecord, library_name, local_definitions, payload_offset, substitutions_in,
    vm_span,
};
use ios32_image::{HEADER_SIZE, IMAGE_VERSION, LOWERING_REVISION, MAGIC, SECTION_SIZE, SEGMENT_SIZE};
use ios32_lower::Mutation;
use ios32_lower::map::{self, Refusal, Stage};
use ios32_macho::{BindKind, LibraryOrdinal, MH_BUNDLE, MH_DYLIB, MachO, S_ZEROFILL};

/// `kFlagEntryThumb`, `kFlagPrebindingAddends`, and a bind's `kBindLazy`, `kBindWeakCoalesce`,
/// `kBindWeakImport` (core/include/ios32/image.h); `kBindSymbolFlagsWeakImport`, the bind opcode's.
const FLAG_ENTRY_THUMB: u32 = 1 << 0;
const FLAG_PREBINDING_ADDENDS: u32 = 1 << 1;
const BIND_LAZY: u32 = 1 << 0;
const BIND_WEAK_COALESCE: u32 = 1 << 1;
const BIND_WEAK_IMPORT: u32 = 1 << 2;
const BIND_SYMBOL_FLAGS_WEAK_IMPORT: u32 = 0x1;
const BIND_SIZE: u32 = 16;
const RECORD_SIZE: u32 = 16;

/// Why a build made no image: the sentence the C++ builder said, or that a table could not be had.
#[derive(Debug, PartialEq, Eq)]
pub enum Failed {
    Refused(String),
    OutOfMemory,
}

impl Failed {
    pub fn text(&self) -> String {
        match self {
            Failed::Refused(why) => why.clone(),
            Failed::OutOfMemory => "out of memory building image".to_string(),
        }
    }
}

impl fmt::Display for Failed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.text())
    }
}

impl std::error::Error for Failed {}

impl From<ios32_macho::Error> for Failed {
    fn from(e: ios32_macho::Error) -> Self {
        Failed::Refused(e.text().to_string())
    }
}

/// Where a build has got to: the stage's name and how far into it.
pub type Tell<'t> = &'t mut dyn FnMut(&[u8], f32);

struct Told<'a, 't>(&'a mut Option<Tell<'t>>);

impl map::Progress for Told<'_, '_> {
    fn update(&mut self, stage: Stage, done: f32) {
        if let Some(tell) = self.0.as_mut() {
            tell(stage.name().as_bytes(), done);
        }
    }
}

fn tell(progress: &mut Option<Tell<'_>>, stage: &[u8], done: f32) {
    if let Some(t) = progress.as_mut() {
        t(stage, done);
    }
}

/// `%#llx`, as the C++ said an offset: `0` for nought and `0x..` otherwise.
fn hex(v: u64) -> String {
    if v == 0 { "0".to_string() } else { format!("{v:#x}") }
}

fn put32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

/// A word over four bytes that are already there; one that would not lie inside `out` is refused.
fn put32_at(out: &mut [u8], at: usize, v: u32) -> Result<(), Failed> {
    let len = out.len();
    match at.checked_add(4).and_then(|end| out.get_mut(at..end)) {
        Some(word) => {
            word.copy_from_slice(&v.to_le_bytes());
            Ok(())
        }
        None => Err(Failed::Refused(format!("a word at offset {at} is outside the image's {len} bytes"))),
    }
}

/// Every offset in an image is a 32-bit field of its header, so an image that would not fit in four
/// gigabytes is refused rather than laid out with offsets that wrap round past one another.
fn too_large() -> Failed {
    Failed::Refused("the image would be larger than 4 GiB".to_string())
}

/// How many of each record an image holds, and how many bytes its strings and its payload are.
struct Counts {
    seg: usize,
    sect: usize,
    bind: usize,
    func: usize,
    init: usize,
    export: usize,
    rebase: usize,
    strings: usize,
    code: usize,
    pcmap: usize,
    standin: usize,
    payload: u32,
}

/// Where each table of an image starts, in the order docs/image-format.md lays them out, and where
/// the image ends.
#[derive(Debug, PartialEq, Eq)]
struct Layout {
    seg: u32,
    sect: u32,
    bind: u32,
    func: u32,
    init: u32,
    export: u32,
    rebase: u32,
    strings: u32,
    code: u32,
    pcmap: u32,
    standin: u32,
    payload: u32,
    end: u32,
}

impl Layout {
    fn of(n: &Counts) -> Result<Layout, Failed> {
        let after = |at: u32, count: usize, size: u32| {
            u32::try_from(count)
                .ok()
                .and_then(|count| count.checked_mul(size))
                .and_then(|len| at.checked_add(len))
                .ok_or_else(too_large)
        };
        let aligned = |at: u32| at.checked_add(15).map(|at| at & !15).ok_or_else(too_large);
        let seg = HEADER_SIZE as u32;
        let sect = after(seg, n.seg, SEGMENT_SIZE as u32)?;
        let bind = after(sect, n.sect, SECTION_SIZE as u32)?;
        let func = after(bind, n.bind, BIND_SIZE)?;
        let init = after(func, n.func, 4)?;
        let export = after(init, n.init, 4)?;
        let rebase = after(export, n.export, 8)?;
        let strings = after(rebase, n.rebase, 4)?;
        let code = aligned(after(strings, n.strings, 1)?)?;
        let pcmap = after(code, n.code, RECORD_SIZE)?;
        let standin = after(pcmap, n.pcmap, 4)?;
        // A count and then the entries, written even when empty: a count of nought is "looked at,
        // nothing to stand in for", and an offset of nought an image from before the table existed.
        let payload = aligned(after(after(standin, 1, 4)?, n.standin, 8)?)?;
        let end = payload.checked_add(n.payload).ok_or_else(too_large)?;
        Ok(Layout { seg, sect, bind, func, init, export, rebase, strings, code, pcmap, standin, payload, end })
    }
}

/// The words of `__mod_init_func`, which the loader calls in order before `main`.
fn initialisers(mo: &MachO<'_>) -> Result<Vec<u32>, Failed> {
    let Some(init) = mo.section(b"__DATA", b"__mod_init_func") else { return Ok(Vec::new()) };
    let count = (init.size / 4) as usize;
    let mut words = Vec::new();
    if init.kind() == S_ZEROFILL {
        // Bytes the loader makes rather than reads, so nothing in the file bounds them and a section
        // header may say four gigabytes. A list of initialisers longer than the binary it would be in
        // is no list, and it is refused before a table that long is made.
        if init.size as usize > mo.data.len() {
            return Err(Failed::Refused(format!(
                "zero-fill __mod_init_func of {} bytes is larger than the file",
                hex(u64::from(init.size))
            )));
        }
        words.try_reserve_exact(count).map_err(|_| Failed::OutOfMemory)?;
        words.resize(count, 0);
    } else {
        let from = mo.data.get(init.offset as usize..).unwrap_or(&[]);
        let (whole, _) = from.get(..init.size as usize).unwrap_or(from).as_chunks::<4>();
        if whole.len() < count {
            return Err(Failed::Refused(format!("read past end of file at {}", hex((whole.len() * 4) as u64))));
        }
        words.try_reserve_exact(count).map_err(|_| Failed::OutOfMemory)?;
        words.extend(whole.iter().map(|w| u32::from_le_bytes(*w)));
    }
    Ok(words)
}

/// A file's bytes, parsed, checked and built: `buildImageBytes` of the C++, from "parsing" on.
pub fn build_image_bytes(file: &[u8], progress: &mut Option<Tell<'_>>, mutation: Mutation) -> Result<Vec<u8>, Failed> {
    tell(progress, b"parsing", 0.0);
    let mo = MachO::parse(file)?;
    // Decrypting an App Store binary is the user's to do. A still-encrypted __TEXT parses perfectly and
    // disassembles to noise, so the check is made loudly here.
    if mo.is_encrypted() {
        return Err(Failed::Refused(
            "binary is still encrypted (LC_ENCRYPTION_INFO cryptid is set); supply a decrypted copy".to_string(),
        ));
    }
    // Said, because the image is then not the slice anyone would expect.
    if let Some(note) = &mo.slice_note
        && !note.is_empty()
    {
        eprintln!("ios32: {note}");
    }
    build(&mo, progress, mutation)
}

/// The image of a parsed binary.
pub fn build(mo: &MachO<'_>, progress: &mut Option<Tell<'_>>, mutation: Mutation) -> Result<Vec<u8>, Failed> {
    let mut strings = StringTable::new();

    let segs: Vec<_> = mo.segments.iter().filter(|s| s.segname != b"__PAGEZERO" && s.vmsize != 0).collect();
    if segs.is_empty() {
        return Err(Failed::Refused("no loadable segments".to_string()));
    }
    let (vm_base, vm_end) = vm_span(mo).unwrap_or((0, 0));

    // __LINKEDIT holds only tables the runtime never touches: its payload is dropped and its mapping
    // kept, so guest pointers into it stay resolvable.
    let mut payloads: Vec<&[u8]> = Vec::new();
    let mut seg_recs: Vec<SegmentRecord> = Vec::new();
    let mut payload_cursor = 0u32;
    for s in &segs {
        let data: &[u8] = if s.segname == b"__LINKEDIT" {
            &[]
        } else {
            let from = mo.data.get(s.fileoff as usize..).unwrap_or(&[]);
            from.get(..s.filesize as usize).unwrap_or(from)
        };
        let size = u32::try_from(data.len()).map_err(|_| too_large())?;
        seg_recs.push(SegmentRecord {
            vmaddr: s.vmaddr,
            vmsize: s.vmsize,
            data_off: payload_cursor,
            data_size: size,
            prot: s.initprot & 7,
            name_off: strings.add(s.segname),
        });
        payloads.push(data);
        payload_cursor = payload_cursor.checked_add(size).ok_or_else(too_large)?;
    }

    let mut sect_recs: Vec<[u32; 4]> = Vec::with_capacity(mo.sections.len());
    for s in &mo.sections {
        let seg_off = strings.add(s.segname);
        sect_recs.push([s.addr, s.size, seg_off, strings.add(s.sectname)]);
    }

    tell(progress, b"binds", 0.0);
    // Binds sort on the whole record, so a tie on address is broken by string table offsets: symbol
    // before library, and both after every segment and section name above.
    let local: BTreeMap<u32, u32> = {
        let mut m = BTreeMap::new();
        for (addr, value) in local_definitions(mo)? {
            m.entry(addr).or_insert(value);
        }
        m
    };
    // The loader adds to a symbol what its slot holds. Of a name a library both defines and looks up
    // flat, the linker leaves there what is neither the addend nor an address: the addend is put in.
    let mut flat_addends: Vec<(u32, u32)> = Vec::new();
    let library = matches!(mo.filetype, MH_DYLIB | MH_BUNDLE);
    let mut bind_recs: Vec<[u32; 4]> = Vec::new();
    for b in mo.binds()? {
        if library && b.library_ordinal == LibraryOrdinal::FlatLookup && matches!(b.kind, BindKind::Regular) {
            flat_addends.push((b.address, b.addend as u32));
        }
        if b.symbol.is_empty() {
            continue;
        }
        let mut flags = 0;
        if matches!(b.kind, BindKind::Lazy) {
            flags |= BIND_LAZY;
        }
        if matches!(b.kind, BindKind::Weak) || local.contains_key(&b.address) {
            flags |= BIND_WEAK_COALESCE;
        }
        if b.flags & BIND_SYMBOL_FLAGS_WEAK_IMPORT != 0 {
            flags |= BIND_WEAK_IMPORT;
        }
        let lib = library_name(mo, b.library_ordinal);
        let sym_off = strings.add(b.symbol);
        bind_recs.push([b.address, sym_off, strings.add(&lib), flags]);
    }
    bind_recs.sort_unstable();

    // The same span the lowering accepts, and not the function starts raw.
    let code_ranges = map::code_ranges(mo);
    let mut func_recs: Vec<u32> =
        mo.function_starts.iter().copied().filter(|&a| code_ranges.iter().any(|&(lo, hi)| a >= lo && a < hi)).collect();
    func_recs.sort_unstable();
    let thumb: HashSet<u32> = mo.thumb_functions.iter().copied().collect();
    for a in &mut func_recs {
        if thumb.contains(a) {
            *a |= 1;
        }
    }

    // What a library defines, where it has to be slid, and what it calls itself. Its own name first,
    // so the string table comes out in the order the Python builds it.
    let mut export_recs: Vec<(u32, u32)> = Vec::new();
    let mut rebase_recs: Vec<u32> = Vec::new();
    let mut install_off = 0u32;
    if library {
        if let Some(name) = mo.install_name
            && !name.is_empty()
        {
            // What follows the last slash, or the whole name where there is none.
            let last = name.rsplit(|&c| c == b'/').next().unwrap_or(name);
            install_off = strings.add(last);
        }
        rebase_recs = mo.rebases()?.iter().map(|r| r.address).collect();
        // A library of iPhone OS 2 and 3 says them another way; and the slots given what the library
        // defines itself, above, are pointers into it as well.
        rebase_recs.extend(mo.classic_rebases()?);
        rebase_recs.extend(local.keys());
        rebase_recs.sort_unstable();
        rebase_recs.dedup();
    }
    // The exports of either kind of image, after the install name.
    for (name, addr) in mo.exports()?.iter() {
        export_recs.push((strings.add(name), vm_base.wrapping_add(addr)));
    }
    export_recs.sort_unstable();

    let init_recs = initialisers(mo)?;

    // The map has to reach past __text: symbol stubs sit in their own section and the guest branches
    // straight into them.
    let lowered = if mo.section(b"__TEXT", b"__text").is_some() {
        let mut told = Told(progress);
        let p: Option<&mut dyn map::Progress> = if told.0.is_some() { Some(&mut told) } else { None };
        Some(ios32_lower::code::lower_code(mo, p, mutation).map_err(|refusal| match refusal {
            Refusal::OutOfMemory => Failed::OutOfMemory,
            other => Failed::Refused(other.to_string()),
        })?)
    } else {
        None
    };
    let (pcmap_base, records, pcmap): (u32, &[ios32_ir::Record], &[u32]) =
        lowered.as_ref().map_or((0, &[], &[]), |l| (l.map.lo(), &l.records, &l.pcmap));

    let mut entry = mo.entry;
    let mut flags = 0;
    if entry & 1 != 0 || thumb.contains(&(entry & !1)) {
        flags |= FLAG_ENTRY_THUMB;
    }
    if mo.prebinding_fixes()? != 0 {
        flags |= FLAG_PREBINDING_ADDENDS;
    }
    entry &= !1;

    tell(progress, b"writing", 0.0);
    // The stand-ins this app is eligible for, resolved here because here is where the names are.
    let standin_recs = substitutions_in(mo, STANDIN_NAMES, STANDIN_CODES);

    let str_data = strings.data();
    let Layout {
        seg: off_seg,
        sect: off_sect,
        bind: off_bind,
        func: off_func,
        init: off_init,
        export: off_export,
        rebase: off_rebase,
        strings: off_str,
        code: off_code,
        pcmap: off_pcmap,
        standin: off_standin,
        payload: off_payload,
        end,
    } = Layout::of(&Counts {
        seg: seg_recs.len(),
        sect: sect_recs.len(),
        bind: bind_recs.len(),
        func: func_recs.len(),
        init: init_recs.len(),
        export: export_recs.len(),
        rebase: rebase_recs.len(),
        strings: str_data.len(),
        code: records.len(),
        pcmap: pcmap.len(),
        standin: standin_recs.len(),
        payload: payload_cursor,
    })?;
    // Every count below is of a table the layout found room for in 32 bits, so each says itself.
    let n_code = records.len() as u32;

    let mut out: Vec<u8> = Vec::new();
    out.try_reserve(end as usize).map_err(|_| Failed::OutOfMemory)?;
    out.extend_from_slice(MAGIC);
    for v in [
        IMAGE_VERSION,
        flags,
        entry,
        vm_base,
        vm_end.wrapping_sub(vm_base),
        seg_recs.len() as u32,
        off_seg,
        sect_recs.len() as u32,
        off_sect,
        bind_recs.len() as u32,
        off_bind,
        func_recs.len() as u32,
        off_func,
        init_recs.len() as u32,
        off_init,
        off_str,
        str_data.len() as u32,
        n_code,
        off_code,
        pcmap_base,
        pcmap.len() as u32,
        off_pcmap,
        export_recs.len() as u32,
        off_export,
        rebase_recs.len() as u32,
        off_rebase,
        install_off,
        // Which lowering produced the IR above: see kLoweringRevision.
        LOWERING_REVISION,
        // Which slice this came from: the low byte alone, since the top carries capability bits.
        mo.cpusubtype & 0xFF,
        off_standin,
    ] {
        put32(&mut out, v);
    }
    out.resize(HEADER_SIZE, 0);

    for s in &seg_recs {
        // Inside the payload, which the layout found ends in 32 bits.
        for v in [s.vmaddr, s.vmsize, off_payload + s.data_off, s.data_size, s.prot, s.name_off] {
            put32(&mut out, v);
        }
    }
    for r in sect_recs.iter().chain(bind_recs.iter()) {
        r.iter().for_each(|&v| put32(&mut out, v));
    }
    func_recs.iter().chain(init_recs.iter()).for_each(|&v| put32(&mut out, v));
    for &(sym_off, addr) in &export_recs {
        put32(&mut out, sym_off);
        put32(&mut out, addr);
    }
    rebase_recs.iter().for_each(|&v| put32(&mut out, v));
    out.extend_from_slice(str_data);
    out.resize(off_code as usize, 0);
    // SAFETY: a record is sixteen bytes of plain numbers with no padding, and the slice is the
    // lowering's, alive for the length of the copy.
    let record_bytes = unsafe { core::slice::from_raw_parts(records.as_ptr().cast::<u8>(), records.len() * 16) };
    out.extend_from_slice(record_bytes);
    pcmap.iter().for_each(|&v| put32(&mut out, v));
    put32(&mut out, standin_recs.len() as u32);
    for e in &standin_recs {
        put32(&mut out, e.addr);
        put32(&mut out, e.id);
    }
    out.resize(off_payload as usize, 0);
    for p in &payloads {
        out.extend_from_slice(p);
    }
    for (addr, value) in local.into_iter().chain(flat_addends) {
        let Some(into) = payload_offset(&seg_recs, addr) else {
            return Err(Failed::Refused(format!(
                "bind target {} has no segment payload behind it",
                hex(u64::from(addr))
            )));
        };
        put32_at(&mut out, off_payload as usize + into as usize, value)?;
    }
    Ok(out)
}

/// The progress callback of the C ABI, made a closure.
pub type Ios32ImageProgress = unsafe extern "C" fn(ctx: *mut c_void, stage: *const u8, stage_len: usize, done: f32);

#[cfg(test)]
mod tests {
    use super::*;
    use ios32_macho::{INDIRECT_SYMBOL_LOCAL, MH_TWOLEVEL, S_NON_LAZY_SYMBOL_POINTERS, Section, Segment, Symbol};

    /// A binary of one data segment and a `__mod_init_func` of `size` bytes, in a file of `file`.
    fn with_initialisers(file: &[u8], size: u32, flags: u32) -> MachO<'_> {
        MachO {
            data: file,
            segments: vec![Segment { segname: b"__DATA", vmaddr: 0x4000, vmsize: 0x1000, ..Segment::default() }],
            sections: vec![Section {
                segname: b"__DATA",
                sectname: b"__mod_init_func",
                addr: 0x4000,
                size,
                flags,
                ..Section::default()
            }],
            ..MachO::default()
        }
    }

    fn word(image: &[u8], at: usize) -> u32 {
        u32::from_le_bytes(image[at..at + 4].try_into().unwrap())
    }

    /// The count of initialisers and the two words where the list starts: the count and the offset
    /// are the header's fourteenth and fifteenth words.
    fn initialisers_of(image: &[u8]) -> (u32, u32, u32) {
        let at = word(image, 8 + 14 * 4) as usize;
        (word(image, 8 + 13 * 4), word(image, at), word(image, at + 4))
    }

    #[test]
    fn a_zero_fill_initialiser_list_longer_than_the_file_is_refused_before_it_is_made() {
        let file = [0u8; 64];
        // Four gigabytes, which was a table of a thousand million noughts and then an image of them.
        let mo = with_initialisers(&file, 0xFFFF_FFFC, S_ZEROFILL);
        let refused = "zero-fill __mod_init_func of 0xfffffffc bytes is larger than the file";
        assert_eq!(build(&mo, &mut None, Mutation::None), Err(Failed::Refused(refused.into())));
        let mo = with_initialisers(&file, 65, S_ZEROFILL);
        assert!(build(&mo, &mut None, Mutation::None).is_err());
        // One the file could hold is a list of noughts, as it always was.
        let mo = with_initialisers(&file, 8, S_ZEROFILL);
        assert_eq!(initialisers_of(&build(&mo, &mut None, Mutation::None).unwrap()), (2, 0, 0));
    }

    #[test]
    fn an_initialiser_list_in_the_file_is_read_from_it_and_one_cut_short_is_refused() {
        let mut file = vec![0u8; 64];
        file[16..24].copy_from_slice(&[1, 0, 0, 0, 2, 0, 0, 0]);
        let mut mo = with_initialisers(&file, 8, 0);
        mo.sections[0].offset = 16;
        assert_eq!(initialisers_of(&build(&mo, &mut None, Mutation::None).unwrap()), (2, 1, 2));
        mo.sections[0].offset = 56;
        mo.sections[0].size = 16;
        let refused = Failed::Refused("read past end of file at 0x8".into());
        assert_eq!(build(&mo, &mut None, Mutation::None), Err(refused));
    }

    #[test]
    fn a_library_of_before_the_rebase_stream_is_slid_whole() {
        // Two pointers: one the indirect table calls local, one bound to what the library defines.
        let mut file = [0u8; 64];
        file[4] = 0x14;
        let mut mo = MachO {
            data: &file,
            flags: MH_TWOLEVEL,
            segments: vec![Segment {
                segname: b"__DATA",
                vmaddr: 0x4000,
                vmsize: 0x1000,
                filesize: 64,
                ..Segment::default()
            }],
            sections: vec![Section {
                segname: b"__DATA",
                sectname: b"__nl_symbol_ptr",
                addr: 0x4000,
                size: 8,
                flags: S_NON_LAZY_SYMBOL_POINTERS,
                ..Section::default()
            }],
            symbols: vec![Symbol { name: b"_own", n_type: 0x0f, n_sect: 1, n_desc: 0, value: 0x4100 }],
            indirect_symbols: vec![INDIRECT_SYMBOL_LOCAL, 0],
            ..MachO::default()
        };
        // The count and the offset of the rebases are the header's twenty-fifth and twenty-sixth words.
        let rebases = |mo: &MachO| {
            let image = build(mo, &mut None, Mutation::None).unwrap();
            let at = word(&image, 8 + 25 * 4) as usize;
            (0..word(&image, 8 + 24 * 4) as usize).map(|i| word(&image, at + 4 * i)).collect::<Vec<_>>()
        };
        for (filetype, slid) in [(MH_DYLIB, &[0x4000, 0x4004][..]), (MH_BUNDLE, &[0x4000, 0x4004]), (0x2, &[])] {
            mo.filetype = filetype;
            assert_eq!(rebases(&mo), slid, "a file of type {filetype}");
        }
        // Linked flat, what it defines itself is the loader's to look for: the slot is an import, and
        // holds no more than what is to be added, whatever the linker left there.
        let slot = |mo: &MachO| {
            let image = build(mo, &mut None, Mutation::None).unwrap();
            word(&image, image.len() - file.len() + 4)
        };
        mo.filetype = MH_BUNDLE;
        assert_eq!(slot(&mo), 0x4100);
        mo.flags = 0;
        assert_eq!((rebases(&mo), slot(&mo)), (vec![0x4000], 0));
    }

    #[test]
    fn a_failed_build_says_its_text() {
        let failed: Box<dyn std::error::Error> = Box::new(Failed::OutOfMemory);
        assert_eq!(failed.to_string(), "out of memory building image");
        assert_eq!(Failed::from(ios32_macho::Error::Guarded("g".into())).to_string(), "g");
    }

    #[test]
    fn a_layout_past_four_gigabytes_is_refused_and_not_wrapped() {
        let none = Counts {
            seg: 0,
            sect: 0,
            bind: 0,
            func: 0,
            init: 0,
            export: 0,
            rebase: 0,
            strings: 0,
            code: 0,
            pcmap: 0,
            standin: 0,
            payload: 0,
        };
        let empty = Layout::of(&none).unwrap();
        assert_eq!((empty.seg, empty.code, empty.standin, empty.payload, empty.end), (128, 128, 128, 144, 144));
        // 2^28 binds of sixteen bytes are four gigabytes, which wrapped to nought and laid the tables
        // after them over the binds.
        assert_eq!(Layout::of(&Counts { bind: 1 << 28, ..none }), Err(too_large()));
        assert_eq!(Layout::of(&Counts { init: usize::MAX, ..none }), Err(too_large()));
        assert_eq!(Layout::of(&Counts { payload: u32::MAX - 143, ..none }), Err(too_large()));
        assert_eq!(Layout::of(&Counts { payload: u32::MAX - 144, ..none }).map(|l| l.end), Ok(u32::MAX));
        // Rounded up to sixteen past the top.
        let strings = (u32::MAX - 128 - 4) as usize;
        assert_eq!(Layout::of(&Counts { strings, ..none }), Err(too_large()));
    }
}

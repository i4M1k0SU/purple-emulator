//! The C ABI of the Mach-O reader: `core/include/ios32/rust/macho.h`.
//!
//! A binary is opened once and asked afterwards. `ios32_macho_open` reads the headers, the symbol
//! table and the function starts, as `lower::MachO`'s constructor does, and gives back a handle that
//! borrows the bytes it was given; the view and each table are made the first time they are asked for
//! and belong to the handle until `ios32_macho_free`. A binary that was refused still gives a handle,
//! whose view and tables carry the refusal.

use std::ptr;
use std::slice;
use std::sync::OnceLock;

use ios32_macho::{BindKind, DyldInfo, Dysymtab, Error, FileRange, MachO, Rebase, StartsSource, SymbolRun, Symtab};

/// Bytes that are not NUL-terminated and need not be text. `ptr` may be null where `len` is zero.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Ios32MachoBytes {
    pub ptr: *const u8,
    pub len: usize,
}

impl Ios32MachoBytes {
    const NONE: Self = Self { ptr: ptr::null(), len: 0 };

    fn of(bytes: &[u8]) -> Self {
        Self { ptr: bytes.as_ptr(), len: bytes.len() }
    }

    /// What the reader may not have, as `lower::MachO` has it: no bytes for none.
    fn of_some(bytes: Option<&[u8]>) -> Self {
        bytes.map_or(Self::NONE, Self::of)
    }
}

/// A list's first element and its length. `ptr` is never read where `len` is zero.
fn list<T>(items: &[T]) -> (*const T, usize) {
    (items.as_ptr(), items.len())
}

/// What a view or a table says of itself in `status`: `Ios32MachoStatus::Ok` and the two after it, by their
/// numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32MachoStatus {
    Ok = 0,
    /// Refused as the C++ reader refused it, in the same words.
    Refused = 1,
    /// Refused by this reader alone: an input the C++ reader answered by exhausting memory or the stack.
    Guarded = 2,
}

// The numbers core/include/ios32/rust/macho.h gives the names, each held here; core/src/lower/macho.cpp
// holds the header's side.
const _: () = assert!(
    Ios32MachoStatus::Ok as u32 == 0 && Ios32MachoStatus::Refused as u32 == 1 && Ios32MachoStatus::Guarded as u32 == 2
);

pub(crate) fn status_of(e: &Error) -> Ios32MachoStatus {
    match e {
        Error::Refused(_) => Ios32MachoStatus::Refused,
        Error::Guarded(_) => Ios32MachoStatus::Guarded,
    }
}

/// The bits `function_starts_source` is made of: `IOS32_MACHO_STARTS_*` in
/// core/include/ios32/rust/macho.h, which core/src/lower/macho.cpp reads back into the words.
#[repr(u32)]
#[derive(Clone, Copy)]
enum StartsBit {
    Symtab = 1,
    Objc = 2,
    LocalPointers = 4,
    FunctionStarts = 8,
}

const _: () = assert!(
    StartsBit::Symtab as u32 == 1
        && StartsBit::Objc as u32 == 2
        && StartsBit::LocalPointers as u32 == 4
        && StartsBit::FunctionStarts as u32 == 8
);

fn starts_bits(source: StartsSource) -> u32 {
    let bit = |set: bool, bit: StartsBit| if set { bit as u32 } else { 0 };
    match source {
        StartsSource::FunctionStarts => StartsBit::FunctionStarts as u32,
        StartsSource::Inferred { symtab, objc, local_pointers } => {
            bit(symtab, StartsBit::Symtab) | bit(objc, StartsBit::Objc) | bit(local_pointers, StartsBit::LocalPointers)
        }
    }
}

#[repr(C)]
pub struct Ios32MachoSegment {
    pub segname: Ios32MachoBytes,
    pub vmaddr: u32,
    pub vmsize: u32,
    pub fileoff: u32,
    pub filesize: u32,
    pub maxprot: u32,
    pub initprot: u32,
    pub flags: u32,
}

#[repr(C)]
pub struct Ios32MachoSection {
    pub sectname: Ios32MachoBytes,
    pub segname: Ios32MachoBytes,
    pub addr: u32,
    pub size: u32,
    pub offset: u32,
    pub align: u32,
    pub flags: u32,
    pub reserved1: u32,
    pub reserved2: u32,
}

#[repr(C)]
pub struct Ios32MachoSymbol {
    pub name: Ios32MachoBytes,
    pub value: u32,
    pub n_desc: u16,
    pub n_type: u8,
    pub n_sect: u8,
}

#[repr(C)]
pub struct Ios32MachoDice {
    pub offset: u32,
    pub length: u16,
    pub kind: u16,
}

/// Every field of `lower::MachO`, in its words. See `core/include/ios32/rust/macho.h`.
#[repr(C)]
pub struct Ios32MachoView {
    pub status: Ios32MachoStatus,
    pub error: Ios32MachoBytes,
    pub data: Ios32MachoBytes,
    pub fat_archs: *const Ios32MachoBytes,
    pub fat_arch_count: usize,
    pub slice_note: Ios32MachoBytes,
    pub cputype: u32,
    pub cpusubtype: u32,
    pub filetype: u32,
    pub ncmds: u32,
    pub sizeofcmds: u32,
    pub flags: u32,
    pub segments: *const Ios32MachoSegment,
    pub segment_count: usize,
    pub sections: *const Ios32MachoSection,
    pub section_count: usize,
    pub dylibs: *const Ios32MachoBytes,
    pub dylib_count: usize,
    pub install_name: Ios32MachoBytes,
    pub symbols: *const Ios32MachoSymbol,
    pub symbol_count: usize,
    pub indirect_symbols: *const u32,
    pub indirect_symbol_count: usize,
    pub function_starts: *const u32,
    pub function_start_count: usize,
    pub thumb_functions: *const u32,
    pub thumb_function_count: usize,
    pub function_starts_source: u32,
    pub objc_seed_note: Ios32MachoBytes,
    pub objc_unreadable_classes: *const Ios32MachoBytes,
    pub objc_unreadable_class_count: usize,
    pub dice: *const Ios32MachoDice,
    pub dice_count: usize,
    pub uuid: [u8; 16],
    pub has_uuid: bool,
    pub entry: u32,
    pub min_os: Ios32MachoBytes,
    pub sdk: Ios32MachoBytes,
    pub has_symtab: bool,
    pub symtab: [u32; 4],
    pub has_dysymtab: bool,
    pub dysymtab: [u32; 18],
    pub has_dyld_info: bool,
    pub dyld_info: [u32; 10],
    pub func_starts_cmd: [u32; 2],
    pub dice_cmd: [u32; 2],
    pub has_dice_cmd: bool,
    pub has_encryption: bool,
    pub cryptid: u32,
}

// The two sides are compiled apart, and this is what holds one's idea of a record to the other's:
// core/src/lower/macho.cpp asserts the same numbers of the header's structs.
const _: () = assert!(
    size_of::<Ios32MachoBytes>() == 16
        && size_of::<Ios32MachoSegment>() == 48
        && size_of::<Ios32MachoSection>() == 64
        && size_of::<Ios32MachoSymbol>() == 24
        && size_of::<Ios32MachoDice>() == 8
        && size_of::<Rebase>() == 8
        && size_of::<Ios32MachoView>() == 504
);

/// The view and the lists its pointers point into that the parse does not already hold.
struct ViewBox {
    view: Ios32MachoView,
    _fat_archs: Vec<Ios32MachoBytes>,
    _segments: Vec<Ios32MachoSegment>,
    _sections: Vec<Ios32MachoSection>,
    _dylibs: Vec<Ios32MachoBytes>,
    _symbols: Vec<Ios32MachoSymbol>,
    _unreadable: Vec<Ios32MachoBytes>,
    _dice: Vec<Ios32MachoDice>,
}

#[repr(C)]
pub struct Ios32MachoRebases {
    pub status: Ios32MachoStatus,
    pub error: Ios32MachoBytes,
    pub items: *const Rebase,
    pub count: usize,
}

#[repr(C)]
pub struct Ios32MachoExport {
    pub name: Ios32MachoBytes,
    pub address: u32,
}

#[repr(C)]
pub struct Ios32MachoExports {
    pub status: Ios32MachoStatus,
    pub error: Ios32MachoBytes,
    pub items: *const Ios32MachoExport,
    pub count: usize,
}

#[repr(C)]
pub struct Ios32MachoBind {
    pub symbol: Ios32MachoBytes,
    pub addend: i64,
    pub address: u32,
    pub library_ordinal: i32,
    pub bind_type: u32,
    pub flags: u32,
    pub definition: u32,
    pub lazy: bool,
    pub weak: bool,
    pub defined_here: bool,
}

#[repr(C)]
pub struct Ios32MachoBinds {
    pub status: Ios32MachoStatus,
    pub error: Ios32MachoBytes,
    pub items: *const Ios32MachoBind,
    pub count: usize,
}

#[repr(C)]
pub struct Ios32MachoCount {
    pub status: Ios32MachoStatus,
    pub error: Ios32MachoBytes,
    pub count: u32,
}

const _: () = assert!(size_of::<Ios32MachoExport>() == 24 && size_of::<Ios32MachoBind>() == 48);

/// A table as the ABI gives it, with what its pointers point into.
struct Table<Head, Kept> {
    head: Head,
    _kept: Kept,
}

/// The records of an export table, the names they point into, and a refusal's sentence.
type ExportsKept = (Vec<Ios32MachoExport>, ios32_macho::Exports, String);

/// An opened binary. Opaque to C.
pub struct Ios32Macho {
    /// Borrows the caller's bytes until `ios32_macho_free`, which no lifetime here can name: it is
    /// written `'static` and never handed out as that. `parsed` lends it for as long as the handle is
    /// borrowed, and no longer.
    parsed: Result<MachO<'static>, Error>,
    view: OnceLock<ViewBox>,
    rebases: OnceLock<Table<Ios32MachoRebases, (Vec<Rebase>, String)>>,
    exports: OnceLock<Table<Ios32MachoExports, ExportsKept>>,
    binds: OnceLock<Table<Ios32MachoBinds, (Vec<Ios32MachoBind>, String)>>,
    prebinding: OnceLock<Table<Ios32MachoCount, String>>,
}

impl Ios32Macho {
    /// The binary, or why it was refused, for as long as the handle is borrowed.
    pub(crate) fn parsed(&self) -> &Result<MachO<'_>, Error> {
        &self.parsed
    }

    /// What a table of a binary that could not be opened says: what the open said.
    fn refusal<'h, T>(&'h self, of: impl FnOnce(&'h MachO<'h>) -> Result<T, Error>) -> Result<T, Error> {
        match self.parsed() {
            Ok(mo) => of(mo),
            Err(e) => Err(e.clone()),
        }
    }
}

/// The bytes of a file as the Rust side reads them: the caller's, for as long as it says.
///
/// # Safety
///
/// `data` is null or names `len` bytes that can be read and that nothing writes for the whole of `'a`.
pub(crate) unsafe fn borrowed<'a>(data: *const u8, len: usize) -> &'a [u8] {
    if data.is_null() || len == 0 {
        return &[];
    }
    // SAFETY: `data` is not null, so by the contract above it names `len` readable bytes that stay
    // as they are for `'a`.
    unsafe { slice::from_raw_parts(data, len) }
}

/// Reads a thin Mach-O, or the best usable slice of a universal one. Never null: a binary that is
/// refused gives a handle whose view says why.
///
/// # Safety
///
/// `data` is null or names `len` bytes that can be read, and that stay mapped and unwritten until the
/// handle is given to `ios32_macho_free`: the handle and everything it gives back point into them.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_open(data: *const u8, len: usize) -> *mut Ios32Macho {
    // SAFETY: the contract above is `borrowed`'s, for a lifetime that ends at ios32_macho_free. It is
    // written `'static` because the handle cannot name it; nothing of that lifetime leaves the handle
    // but as a raw pointer in a table the handle owns.
    let file: &'static [u8] = unsafe { borrowed(data, len) };
    Box::into_raw(Box::new(Ios32Macho {
        parsed: MachO::parse(file),
        view: OnceLock::new(),
        rebases: OnceLock::new(),
        exports: OnceLock::new(),
        binds: OnceLock::new(),
        prebinding: OnceLock::new(),
    }))
}

/// Ends a handle and everything it gave back. Null is allowed.
///
/// # Safety
///
/// `macho` is null or came from `ios32_macho_open` and has not been freed, and nothing uses it or a
/// pointer it gave back after this.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_free(macho: *mut Ios32Macho) {
    if !macho.is_null() {
        // SAFETY: not null, so by the contract above it is a Box this module leaked and still owns.
        drop(unsafe { Box::from_raw(macho) });
    }
}

fn texts(of: &[String]) -> Vec<Ios32MachoBytes> {
    of.iter().map(|s| Ios32MachoBytes::of(s.as_bytes())).collect()
}

// The load commands as `lower::MachO` keeps them: each command's words in the order the file has
// them, noughts where there is no command, and a flag beside where the C++ has one.

fn range_words(FileRange { offset, size }: FileRange) -> [u32; 2] {
    [offset, size]
}

fn symtab_words(symtab: Option<Symtab>) -> [u32; 4] {
    let Symtab {
        symbols: ios32_macho::Table { offset: symoff, count: nsyms },
        strings: FileRange { offset: stroff, size: strsize },
    } = symtab.unwrap_or_default();
    [symoff, nsyms, stroff, strsize]
}

fn dysymtab_words(dysymtab: Option<Dysymtab>) -> [u32; 18] {
    let Dysymtab {
        local_symbols: SymbolRun { first: ilocalsym, count: nlocalsym },
        defined_external_symbols: SymbolRun { first: iextdefsym, count: nextdefsym },
        undefined_symbols: SymbolRun { first: iundefsym, count: nundefsym },
        contents: ios32_macho::Table { offset: tocoff, count: ntoc },
        modules: ios32_macho::Table { offset: modtaboff, count: nmodtab },
        referenced_symbols: ios32_macho::Table { offset: extrefsymoff, count: nextrefsyms },
        indirect_symbols: ios32_macho::Table { offset: indirectsymoff, count: nindirectsyms },
        external_relocations: ios32_macho::Table { offset: extreloff, count: nextrel },
        local_relocations: ios32_macho::Table { offset: locreloff, count: nlocrel },
    } = dysymtab.unwrap_or_default();
    [
        ilocalsym,
        nlocalsym,
        iextdefsym,
        nextdefsym,
        iundefsym,
        nundefsym,
        tocoff,
        ntoc,
        modtaboff,
        nmodtab,
        extrefsymoff,
        nextrefsyms,
        indirectsymoff,
        nindirectsyms,
        extreloff,
        nextrel,
        locreloff,
        nlocrel,
    ]
}

fn dyld_info_words(dyld_info: Option<DyldInfo>) -> [u32; 10] {
    let DyldInfo { rebase, bind, weak_bind, lazy_bind, export } = dyld_info.unwrap_or_default();
    let [[a, b], [c, d], [e, f], [g, h], [i, j]] = [rebase, bind, weak_bind, lazy_bind, export].map(range_words);
    [a, b, c, d, e, f, g, h, i, j]
}

fn view_of(parsed: &Result<MachO<'_>, Error>) -> ViewBox {
    let empty = MachO::default();
    let (mo, status, error) = match parsed {
        Ok(mo) => (mo, Ios32MachoStatus::Ok, Ios32MachoBytes::NONE),
        Err(e) => (&empty, status_of(e), Ios32MachoBytes::of(e.text().as_bytes())),
    };
    let fat_archs = texts(&mo.fat_archs);
    let segments: Vec<Ios32MachoSegment> = mo
        .segments
        .iter()
        .map(|s| Ios32MachoSegment {
            segname: Ios32MachoBytes::of(s.segname),
            vmaddr: s.vmaddr,
            vmsize: s.vmsize,
            fileoff: s.fileoff,
            filesize: s.filesize,
            maxprot: s.maxprot,
            initprot: s.initprot,
            flags: s.flags,
        })
        .collect();
    let sections: Vec<Ios32MachoSection> = mo
        .sections
        .iter()
        .map(|s| Ios32MachoSection {
            sectname: Ios32MachoBytes::of(s.sectname),
            segname: Ios32MachoBytes::of(s.segname),
            addr: s.addr,
            size: s.size,
            offset: s.offset,
            align: s.align,
            flags: s.flags,
            reserved1: s.reserved1,
            reserved2: s.reserved2,
        })
        .collect();
    let dylibs: Vec<Ios32MachoBytes> = mo.dylibs.iter().map(|d| Ios32MachoBytes::of(d)).collect();
    let symbols: Vec<Ios32MachoSymbol> = mo
        .symbols
        .iter()
        .map(|s| Ios32MachoSymbol {
            name: Ios32MachoBytes::of(s.name),
            value: s.value,
            n_desc: s.n_desc,
            n_type: s.n_type,
            n_sect: s.n_sect,
        })
        .collect();
    let unreadable = texts(&mo.objc_unreadable_classes);
    let dice: Vec<Ios32MachoDice> =
        mo.dice.iter().map(|d| Ios32MachoDice { offset: d.offset, length: d.length, kind: d.kind }).collect();
    let view = Ios32MachoView {
        status,
        error,
        data: Ios32MachoBytes::of(mo.data),
        fat_archs: list(&fat_archs).0,
        fat_arch_count: fat_archs.len(),
        slice_note: Ios32MachoBytes::of_some(mo.slice_note.as_deref().map(str::as_bytes)),
        cputype: mo.cputype,
        cpusubtype: mo.cpusubtype,
        filetype: mo.filetype,
        ncmds: mo.ncmds,
        sizeofcmds: mo.sizeofcmds,
        flags: mo.flags,
        segments: list(&segments).0,
        segment_count: segments.len(),
        sections: list(&sections).0,
        section_count: sections.len(),
        dylibs: list(&dylibs).0,
        dylib_count: dylibs.len(),
        install_name: Ios32MachoBytes::of_some(mo.install_name),
        symbols: list(&symbols).0,
        symbol_count: symbols.len(),
        indirect_symbols: list(&mo.indirect_symbols).0,
        indirect_symbol_count: mo.indirect_symbols.len(),
        function_starts: list(&mo.function_starts).0,
        function_start_count: mo.function_starts.len(),
        thumb_functions: list(&mo.thumb_functions).0,
        thumb_function_count: mo.thumb_functions.len(),
        function_starts_source: starts_bits(mo.function_starts_source),
        objc_seed_note: Ios32MachoBytes::of_some(mo.objc_seed_note.as_deref().map(str::as_bytes)),
        objc_unreadable_classes: list(&unreadable).0,
        objc_unreadable_class_count: unreadable.len(),
        dice: list(&dice).0,
        dice_count: dice.len(),
        uuid: mo.uuid.unwrap_or_default(),
        has_uuid: mo.uuid.is_some(),
        entry: mo.entry,
        min_os: Ios32MachoBytes::of(mo.min_os.as_bytes()),
        sdk: Ios32MachoBytes::of(mo.sdk.as_bytes()),
        has_symtab: mo.symtab.is_some(),
        symtab: symtab_words(mo.symtab),
        has_dysymtab: mo.dysymtab.is_some(),
        dysymtab: dysymtab_words(mo.dysymtab),
        has_dyld_info: mo.dyld_info.is_some(),
        dyld_info: dyld_info_words(mo.dyld_info),
        func_starts_cmd: range_words(mo.function_starts_table.unwrap_or_default()),
        dice_cmd: range_words(mo.data_in_code_table.unwrap_or_default()),
        has_dice_cmd: mo.data_in_code_table.is_some(),
        has_encryption: mo.encryption.is_some(),
        cryptid: mo.encryption.map_or(0, |e| e.cryptid),
    };
    // A refused binary's view points at nothing of `empty`, which ends here: its lists are empty, and
    // an empty list's pointer is never read.
    let view = if status == Ios32MachoStatus::Ok {
        view
    } else {
        Ios32MachoView {
            data: Ios32MachoBytes::NONE,
            slice_note: Ios32MachoBytes::NONE,
            install_name: Ios32MachoBytes::NONE,
            indirect_symbols: ptr::null(),
            function_starts: ptr::null(),
            thumb_functions: ptr::null(),
            objc_seed_note: Ios32MachoBytes::NONE,
            min_os: Ios32MachoBytes::NONE,
            sdk: Ios32MachoBytes::NONE,
            ..view
        }
    };
    ViewBox {
        view,
        _fat_archs: fat_archs,
        _segments: segments,
        _sections: sections,
        _dylibs: dylibs,
        _symbols: symbols,
        _unreadable: unreadable,
        _dice: dice,
    }
}

/// The handle behind a pointer C gave back.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed, and is not freed during `'a`.
pub(crate) unsafe fn handle<'a>(macho: *const Ios32Macho) -> &'a Ios32Macho {
    // SAFETY: by the contract above it is a live Box of this module's, and nothing holds it mutably:
    // the only `&mut` to a handle is the one ios32_macho_free takes.
    unsafe { &*macho }
}

/// Whether the binary was read: its status, and in `error`, where that is not null, the refusal --
/// the handle's until it is freed. What `ios32_macho_view` says in its first two fields, without the
/// view being made.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed; `error` is null or can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_refusal(
    macho: *const Ios32Macho,
    error: *mut Ios32MachoBytes,
) -> Ios32MachoStatus {
    // SAFETY: the contract above is `handle`'s.
    let h = unsafe { handle(macho) };
    let (status, text) = match h.parsed() {
        Ok(_) => (Ios32MachoStatus::Ok, Ios32MachoBytes::NONE),
        Err(e) => (status_of(e), Ios32MachoBytes::of(e.text().as_bytes())),
    };
    if !error.is_null() {
        // SAFETY: not null, so by the contract above it can be written.
        unsafe { *error = text };
    }
    status
}

/// Every field the reader read, or why it read none. The handle's until it is freed.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_view(macho: *const Ios32Macho) -> *const Ios32MachoView {
    // SAFETY: the contract above is `handle`'s.
    let h = unsafe { handle(macho) };
    &h.view.get_or_init(|| view_of(h.parsed())).view
}

/// [(address, type)] from the rebase opcode stream. The handle's until it is freed.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_rebases(macho: *const Ios32Macho) -> *const Ios32MachoRebases {
    // SAFETY: the contract above is `handle`'s.
    let h = unsafe { handle(macho) };
    let table = h.rebases.get_or_init(|| match h.refusal(MachO::rebases) {
        Ok(items) => Table {
            head: Ios32MachoRebases {
                status: Ios32MachoStatus::Ok,
                error: Ios32MachoBytes::NONE,
                items: list(&items).0,
                count: items.len(),
            },
            _kept: (items, String::new()),
        },
        Err(e) => {
            let status = status_of(&e);
            let text = e.into_text();
            Table {
                head: Ios32MachoRebases {
                    status,
                    error: Ios32MachoBytes::of(text.as_bytes()),
                    items: ptr::null(),
                    count: 0,
                },
                _kept: (Vec::new(), text),
            }
        }
    });
    &table.head
}

/// [(symbol, address)] the image publishes, sorted by name. The handle's until it is freed.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_exports(macho: *const Ios32Macho) -> *const Ios32MachoExports {
    // SAFETY: the contract above is `handle`'s.
    let h = unsafe { handle(macho) };
    let table = h.exports.get_or_init(|| match h.refusal(MachO::exports) {
        Ok(exports) => {
            let items: Vec<Ios32MachoExport> = exports
                .iter()
                .map(|(name, address)| Ios32MachoExport { name: Ios32MachoBytes::of(name), address })
                .collect();
            Table {
                head: Ios32MachoExports {
                    status: Ios32MachoStatus::Ok,
                    error: Ios32MachoBytes::NONE,
                    items: list(&items).0,
                    count: items.len(),
                },
                _kept: (items, exports, String::new()),
            }
        }
        Err(e) => {
            let status = status_of(&e);
            let text = e.into_text();
            Table {
                head: Ios32MachoExports {
                    status,
                    error: Ios32MachoBytes::of(text.as_bytes()),
                    items: ptr::null(),
                    count: 0,
                },
                _kept: (Vec::new(), ios32_macho::Exports::default(), text),
            }
        }
    });
    &table.head
}

/// All binds: regular, weak, then lazy. The handle's until it is freed.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_binds(macho: *const Ios32Macho) -> *const Ios32MachoBinds {
    // SAFETY: the contract above is `handle`'s.
    let h = unsafe { handle(macho) };
    let table = h.binds.get_or_init(|| match h.refusal(MachO::binds) {
        Ok(binds) => {
            let items: Vec<Ios32MachoBind> = binds
                .iter()
                .map(|b| {
                    let (lazy, weak) = match b.kind {
                        BindKind::Regular => (false, false),
                        BindKind::Weak => (false, true),
                        BindKind::Lazy => (true, false),
                    };
                    Ios32MachoBind {
                        symbol: Ios32MachoBytes::of(b.symbol),
                        addend: b.addend,
                        address: b.address,
                        library_ordinal: b.library_ordinal.into(),
                        bind_type: b.bind_type,
                        flags: b.flags,
                        definition: b.definition.unwrap_or(0),
                        lazy,
                        weak,
                        defined_here: b.definition.is_some(),
                    }
                })
                .collect();
            Table {
                head: Ios32MachoBinds {
                    status: Ios32MachoStatus::Ok,
                    error: Ios32MachoBytes::NONE,
                    items: list(&items).0,
                    count: items.len(),
                },
                _kept: (items, String::new()),
            }
        }
        Err(e) => {
            let status = status_of(&e);
            let text = e.into_text();
            Table {
                head: Ios32MachoBinds {
                    status,
                    error: Ios32MachoBytes::of(text.as_bytes()),
                    items: ptr::null(),
                    count: 0,
                },
                _kept: (Vec::new(), text),
            }
        }
    });
    &table.head
}

/// How many pointers of a prebound image read differently as dyld reads them. The handle's until it
/// is freed.
///
/// # Safety
///
/// `macho` came from `ios32_macho_open` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_macho_prebinding_fixes(macho: *const Ios32Macho) -> *const Ios32MachoCount {
    // SAFETY: the contract above is `handle`'s.
    let h = unsafe { handle(macho) };
    let table = h.prebinding.get_or_init(|| match h.refusal(MachO::prebinding_fixes) {
        Ok(count) => Table {
            head: Ios32MachoCount { status: Ios32MachoStatus::Ok, error: Ios32MachoBytes::NONE, count },
            _kept: String::new(),
        },
        Err(e) => {
            let status = status_of(&e);
            let text = e.into_text();
            Table {
                head: Ios32MachoCount { status, error: Ios32MachoBytes::of(text.as_bytes()), count: 0 },
                _kept: text,
            }
        }
    });
    &table.head
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A thin armv7 Mach-O of one segment and nothing else.
    fn thin() -> Vec<u8> {
        let mut out = Vec::new();
        for v in [0xFEED_FACEu32, 12, 9, 2, 1, 56, 0] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        for v in [1u32, 56] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out.extend_from_slice(b"__TEXT\0\0\0\0\0\0\0\0\0\0");
        for v in [0x4000u32, 0x1000, 0, 84, 7, 5, 0, 0] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    /// The bytes a view or a table names.
    ///
    /// # Safety
    ///
    /// `b` names bytes that are still alive.
    unsafe fn bytes<'a>(b: Ios32MachoBytes) -> &'a [u8] {
        // SAFETY: the contract above is `borrowed`'s.
        unsafe { borrowed(b.ptr, b.len) }
    }

    #[test]
    fn a_binary_is_opened_viewed_and_asked_through_the_abi() {
        let file = thin();
        // SAFETY: `file` outlives the handle, which is freed at the end of the block; every pointer
        // read is one the handle gave and is read before the free.
        unsafe {
            let h = ios32_macho_open(file.as_ptr(), file.len());
            let v = &*ios32_macho_view(h);
            assert_eq!((v.status, v.error.len), (Ios32MachoStatus::Ok, 0));
            assert_eq!((v.data.ptr, v.data.len), (file.as_ptr(), file.len()));
            assert_eq!((v.cputype, v.cpusubtype, v.ncmds), (12, 9, 1));
            assert_eq!(v.segment_count, 1);
            let seg = &*v.segments;
            assert_eq!((bytes(seg.segname), seg.vmaddr, seg.initprot), (&b"__TEXT"[..], 0x4000, 5));
            assert_eq!((v.symbol_count, v.function_start_count, v.function_starts_source), (0, 0, 0));
            // Asked again, the same view.
            assert!(std::ptr::eq(v, ios32_macho_view(h)));
            let mut why = Ios32MachoBytes::NONE;
            assert_eq!(ios32_macho_refusal(h, &mut why), Ios32MachoStatus::Ok);
            assert_eq!((*ios32_macho_rebases(h)).count, 0);
            assert_eq!(((*ios32_macho_exports(h)).status, (*ios32_macho_exports(h)).count), (Ios32MachoStatus::Ok, 0));
            assert_eq!((*ios32_macho_binds(h)).count, 0);
            assert_eq!(
                ((*ios32_macho_prebinding_fixes(h)).status, (*ios32_macho_prebinding_fixes(h)).count),
                (Ios32MachoStatus::Ok, 0)
            );
            ios32_macho_free(h);
        }
    }

    #[test]
    fn a_refused_binary_gives_a_handle_whose_view_and_tables_say_why() {
        let file = [0u8; 40];
        // SAFETY: as above; a null file of no length is allowed by the contract.
        unsafe {
            for h in [ios32_macho_open(file.as_ptr(), file.len()), ios32_macho_open(ptr::null(), 0)] {
                let v = &*ios32_macho_view(h);
                assert_eq!(v.status, Ios32MachoStatus::Refused);
                let said = bytes(v.error).to_vec();
                assert!(
                    said == b"not a little-endian 32-bit Mach-O (magic=0)" || said == b"file too small to be Mach-O",
                    "{}",
                    String::from_utf8_lossy(&said)
                );
                assert_eq!((v.segment_count, v.symbol_count, v.data.len), (0, 0, 0));
                let mut why = Ios32MachoBytes::NONE;
                assert_eq!(ios32_macho_refusal(h, &mut why), Ios32MachoStatus::Refused);
                assert_eq!(bytes(why), said);
                assert_eq!(ios32_macho_refusal(h, ptr::null_mut()), Ios32MachoStatus::Refused);
                let binds = &*ios32_macho_binds(h);
                assert_eq!((binds.status, binds.count, bytes(binds.error)), (Ios32MachoStatus::Refused, 0, &said[..]));
                assert_eq!(bytes((*ios32_macho_rebases(h)).error), said);
                assert_eq!(bytes((*ios32_macho_exports(h)).error), said);
                assert_eq!(bytes((*ios32_macho_prebinding_fixes(h)).error), said);
                ios32_macho_free(h);
            }
            ios32_macho_free(ptr::null_mut());
        }
    }
}

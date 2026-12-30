//! A minimal Mach-O reader for 32-bit ARM iOS executables.
//!
//! Scope is deliberately narrow: what the .i32 image build needs from an armv6/armv7/armv7s app
//! binary. Not a general Mach-O library, and not a loader -- nothing here maps anything.
//!
//! This is the C++ reader that was `core/src/lower/macho.cpp`, moved, and it answers what that one
//! answered field for field, with the same sentence for every binary it refuses: `m32run --macho-diff`
//! held the two to each other, and `m32run --macho-frozen` holds this one to what both said. It is as
//! lenient as that one was, because the leniency was learned from binaries that
//! ran on a device: a segment may claim more file than is there, a name may run past its command.
//!
//! Every field read is bounds-checked and every rejection is an `Error`, because this parses a file
//! the user chose rather than one the build produced. A truncated or hostile binary has to end as a
//! sentence in the importer, not as a signal: nothing here indexes, unwraps or allocates a length the
//! file names without being allowed to fail. Where the C++ answers an input by exhausting memory or
//! the stack, this refuses it with a sentence of its own, an `Error::Guarded`.
//!
//! Names are borrowed from the file. No dependency and no `unsafe`.

#![forbid(unsafe_code)]
#![deny(clippy::wildcard_enum_match_arm)]
#![cfg_attr(
    not(test),
    deny(clippy::indexing_slicing, clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unreachable)
)]

mod commands;
mod dyld;
mod objc;
mod opcodes;
mod view;

#[cfg(test)]
mod tests;

use std::collections::HashSet;
use std::hash::{BuildHasherDefault, Hasher};
use std::num::NonZeroU32;

pub use commands::{DyldInfo, Dysymtab, Encryption, FileRange, SymbolRun, Symtab, Table};
pub use dyld::BindSink;
pub use view::{Cursor, Error, Res, View, hex};
use view::{fail, guard, push};

pub const MH_MAGIC: u32 = 0xFEED_FACE;
pub const MH_MAGIC_64: u32 = 0xFEED_FACF;
/// mach_header filetype: a library, and what an app opens itself and never links, a library with no
/// name of its own
pub const MH_DYLIB: u32 = 0x6;
pub const MH_BUNDLE: u32 = 0x8;
/// mach_header flags
pub const MH_PREBOUND: u32 = 0x10;
pub const MH_TWOLEVEL: u32 = 0x80;
pub const FAT_MAGIC: u32 = 0xCAFE_BABE;
pub const FAT_CIGAM: u32 = 0xBEBA_FECA;

pub const CPU_TYPE_ARM: i32 = 12;
pub const CPU_SUBTYPE_ARM_V6: u32 = 6;
pub const CPU_SUBTYPE_ARM_V7: u32 = 9;
pub const CPU_SUBTYPE_ARM_V7S: u32 = 11;

const LC_REQ_DYLD: u32 = 0x8000_0000;
const LC_SEGMENT: u32 = 0x01;
const LC_SYMTAB: u32 = 0x02;
const LC_UNIXTHREAD: u32 = 0x05;
const LC_DYSYMTAB: u32 = 0x0B;
const LC_ID_DYLIB: u32 = 0x0D;
const LC_LOAD_DYLIB: u32 = 0x0C;
const LC_LOAD_WEAK_DYLIB: u32 = 0x18 | LC_REQ_DYLD;
const LC_UUID: u32 = 0x1B;
const LC_REEXPORT_DYLIB: u32 = 0x1F | LC_REQ_DYLD;
const LC_ENCRYPTION_INFO: u32 = 0x21;
const LC_DYLD_INFO: u32 = 0x22;
const LC_DYLD_INFO_ONLY: u32 = 0x22 | LC_REQ_DYLD;
const LC_VERSION_MIN_IPHONEOS: u32 = 0x25;
const LC_FUNCTION_STARTS: u32 = 0x26;
const LC_MAIN: u32 = 0x28 | LC_REQ_DYLD;
const LC_DATA_IN_CODE: u32 = 0x29;

/// section type (flags & SECTION_TYPE)
pub const SECTION_TYPE: u32 = 0xFF;
pub const S_REGULAR: u32 = 0x0;
pub const S_ZEROFILL: u32 = 0x1;
pub const S_NON_LAZY_SYMBOL_POINTERS: u32 = 0x6;
pub const S_LAZY_SYMBOL_POINTERS: u32 = 0x7;
pub const S_SYMBOL_STUBS: u32 = 0x8;
/// section attributes (flags & 0xFFFFFF00)
pub const S_ATTR_PURE_INSTRUCTIONS: u32 = 0x8000_0000;

/// nlist n_type
pub const N_STAB: u8 = 0xE0;
pub const N_TYPE: u8 = 0x0E;
pub const N_EXT: u8 = 0x01;
pub const N_UNDF: u8 = 0x0;
pub const N_SECT: u8 = 0xE;
pub const N_PEXT: u8 = 0x10;

/// nlist n_desc
pub const N_ARM_THUMB_DEF: u16 = 0x0008;
pub const N_WEAK_REF: u16 = 0x0040;
pub const N_WEAK_DEF: u16 = 0x0080;

pub const INDIRECT_SYMBOL_LOCAL: u32 = 0x8000_0000;
pub const INDIRECT_SYMBOL_ABS: u32 = 0x4000_0000;

pub const BIND_TYPE_POINTER: u32 = 1;
pub const BIND_SYMBOL_FLAGS_WEAK_IMPORT: u32 = 0x1;

/// A universal binary inside a slice of a universal binary is refused: the C++ reads it by calling
/// itself, and a slice that is its own container is a call that never returns.
const NESTED_FAT: &str = "a slice of this universal binary is itself a universal binary";

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Section<'a> {
    pub sectname: &'a [u8],
    pub segname: &'a [u8],
    pub addr: u32,
    pub size: u32,
    pub offset: u32,
    pub align: u32,
    pub flags: u32,
    pub reserved1: u32,
    pub reserved2: u32,
}

impl Section<'_> {
    pub fn kind(&self) -> u32 {
        self.flags & SECTION_TYPE
    }

    /// Instructions and nothing else, in the file: what a function start can point into.
    fn is_code(&self) -> bool {
        self.flags & S_ATTR_PURE_INSTRUCTIONS != 0 && self.kind() == S_REGULAR
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Segment<'a> {
    pub segname: &'a [u8],
    pub vmaddr: u32,
    pub vmsize: u32,
    pub fileoff: u32,
    pub filesize: u32,
    pub maxprot: u32,
    pub initprot: u32,
    pub flags: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Symbol<'a> {
    pub name: &'a [u8],
    pub n_type: u8,
    pub n_sect: u8,
    pub n_desc: u16,
    pub value: u32,
}

impl Symbol<'_> {
    pub fn is_undefined(&self) -> bool {
        self.n_type & N_TYPE == N_UNDF
    }
    pub fn is_external(&self) -> bool {
        self.n_type & N_EXT != 0
    }
    pub fn is_stab(&self) -> bool {
        self.n_type & N_STAB != 0
    }
    pub fn is_thumb(&self) -> bool {
        self.n_desc & N_ARM_THUMB_DEF != 0
    }
    /// The library an undefined symbol of a two-level image is looked for in: the high byte of
    /// n_desc, whose last two numbers are no library's.
    pub fn library_ordinal(&self) -> LibraryOrdinal {
        match self.n_desc >> 8 {
            0xFE => LibraryOrdinal::FlatLookup,
            0xFF => LibraryOrdinal::MainExecutable,
            nth => LibraryOrdinal::from(i32::from(nth)),
        }
    }
    /// Defined in a section of this image.
    pub fn is_here(&self) -> bool {
        self.n_type & N_TYPE == N_SECT
    }
    /// The value a pointer to it holds: a Thumb function's carries the bit that says so.
    pub fn pointer(&self) -> u32 {
        self.value | u32::from(self.is_thumb())
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct DiceEntry {
    /// file offset
    pub offset: u32,
    pub length: u16,
    pub kind: u16,
}

/// The library a bind's symbol is looked for in, by the number the binary gives it.
///
/// The number arrives as an i32, the width dyld and the C++ reader keep it in, and every i32 is one
/// of these and turns back into the same i32: a stream's ULEB128 is cut to 32 bits by all three, so
/// any number at all can arrive, and the image build names the library by whichever did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LibraryOrdinal {
    /// 0: the image itself.
    SelfImage,
    /// -1: the main executable.
    MainExecutable,
    /// -2: every image, in the order they were loaded.
    FlatLookup,
    /// The nth library the image links, counted from one -- `dylibs[n - 1]` -- whether or not the
    /// image links that many. At most `i32::MAX`, as far as the number reaches.
    Dylib(NonZeroU32),
    /// A number below -2, which names nothing dyld of this era knows: no linker writes one. Kept,
    /// because the image build names a library by it all the same.
    UnknownSpecial(i32),
}

impl LibraryOrdinal {
    /// What `BIND_OPCODE_SET_DYLIB_SPECIAL_IMM` names: the image itself for nought, and otherwise
    /// the immediate sign-extended from its four bits, -15 to -1, as dyld extends it.
    pub(crate) fn special(imm: u8) -> Self {
        match imm {
            0 => Self::SelfImage,
            _ => Self::from(i32::from((0xF0 | imm).cast_signed())),
        }
    }
}

impl From<i32> for LibraryOrdinal {
    fn from(n: i32) -> Self {
        match u32::try_from(n).ok().and_then(NonZeroU32::new) {
            Some(nth) => Self::Dylib(nth),
            None => match n {
                0 => Self::SelfImage,
                -1 => Self::MainExecutable,
                -2 => Self::FlatLookup,
                _ => Self::UnknownSpecial(n),
            },
        }
    }
}

impl From<LibraryOrdinal> for i32 {
    fn from(ordinal: LibraryOrdinal) -> Self {
        match ordinal {
            LibraryOrdinal::SelfImage => 0,
            LibraryOrdinal::MainExecutable => -1,
            LibraryOrdinal::FlatLookup => -2,
            // Made only of a positive i32, so the bits are that number's.
            LibraryOrdinal::Dylib(nth) => nth.get().cast_signed(),
            LibraryOrdinal::UnknownSpecial(n) => n,
        }
    }
}

/// Which of dyld's lists a bind is on, which says when it is made.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BindKind {
    /// Made as the image is loaded: the bind stream, a non-lazy pointer, an external relocation.
    Regular,
    /// The weak bind stream: a definition that one elsewhere may take the place of.
    Weak,
    /// The lazy bind stream, or a lazy pointer: made the first time it is called through.
    Lazy,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BindEntry<'a> {
    pub address: u32,
    pub symbol: &'a [u8],
    pub library_ordinal: LibraryOrdinal,
    /// `BIND_TYPE_POINTER`, or what a stream's `SET_TYPE_IMM` said.
    pub bind_type: u32,
    pub addend: i64,
    pub flags: u32,
    pub kind: BindKind,
    /// A classic bind names its symbol by index, so the symbol itself is known whatever its name is:
    /// where the image defines it, if it does, with the Thumb bit a pointer to it carries. What
    /// answers a bind whose symbol has no name left to look up.
    pub definition: Option<u32>,
}

/// One address the rebase stream names, and the kind of pointer the stream says is there.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rebase {
    pub address: u32,
    pub kind: u32,
}

/// What an image publishes: names and the address of each, relative to the image's first segment.
/// The names are kept end to end in one buffer.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Exports {
    names: Vec<u8>,
    /// (where the name starts, how long it is, the address)
    entries: Vec<(usize, usize, u32)>,
}

impl Exports {
    pub(crate) fn add(&mut self, name: &[u8], address: u32) -> Res<()> {
        self.names.try_reserve(name.len())?;
        let start = self.names.len();
        self.names.extend_from_slice(name);
        push(&mut self.entries, (start, name.len(), address))
    }

    /// By name and then address, the names compared as bytes: the order `std::sort` gives a vector of
    /// (std::string, uint32_t).
    pub(crate) fn sort(&mut self) {
        let names = &self.names;
        let name = |e: &(usize, usize, u32)| names.get(e.0..e.0 + e.1).unwrap_or(&[]);
        self.entries.sort_unstable_by(|a, b| name(a).cmp(name(b)).then(a.2.cmp(&b.2)));
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// How long the names are, end to end.
    pub(crate) fn name_bytes(&self) -> usize {
        self.names.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn iter(&self) -> impl Iterator<Item = (&[u8], u32)> {
        self.entries.iter().map(|&(start, len, address)| (self.names.get(start..start + len).unwrap_or(&[]), address))
    }
}

/// Where the function starts came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartsSource {
    /// `LC_FUNCTION_STARTS`, complete by construction: nothing is added to it.
    FunctionStarts,
    /// What stands in where that command is missing or names no start: the symbol table, then the
    /// Objective-C metadata, then the local pointers, each adding to the ones before, and each said
    /// where it added a start. None of them said is an image with no start at all.
    Inferred { symtab: bool, objc: bool, local_pointers: bool },
}

impl Default for StartsSource {
    fn default() -> Self {
        StartsSource::Inferred { symtab: false, objc: false, local_pointers: false }
    }
}

impl StartsSource {
    /// The words the converter's log uses.
    pub fn name(self) -> &'static str {
        match self {
            StartsSource::FunctionStarts => "LC_FUNCTION_STARTS",
            StartsSource::Inferred { symtab, objc, local_pointers } => match (symtab, objc, local_pointers) {
                (false, false, false) => "none",
                (true, false, false) => "LC_SYMTAB",
                (false, true, false) => "ObjC metadata",
                (true, true, false) => "LC_SYMTAB + ObjC metadata",
                (false, false, true) => "local pointers",
                (true, false, true) => "LC_SYMTAB + local pointers",
                (false, true, true) => "ObjC metadata + local pointers",
                (true, true, true) => "LC_SYMTAB + ObjC metadata + local pointers",
            },
        }
    }
}

/// An address no segment maps, which `MachO::read` has nothing to give for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Unmapped(pub u32);

/// A set of guest addresses. The default hasher is keyed against collisions an attacker picks, which
/// nothing here needs: the worst a chosen address does is slow its own conversion.
#[derive(Default)]
pub(crate) struct AddrHasher(u64);

impl Hasher for AddrHasher {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 = (self.0 ^ u64::from(b)).wrapping_mul(0x0100_0000_01B3);
        }
    }
    fn write_u32(&mut self, v: u32) {
        self.0 = u64::from(v).wrapping_mul(0x9E37_79B9_7F4A_7C15);
        self.0 ^= self.0 >> 29;
    }
}

pub(crate) type AddrSet = HashSet<u32, BuildHasherDefault<AddrHasher>>;

fn addr_set(of: &[u32]) -> Res<AddrSet> {
    let mut set = AddrSet::default();
    set.try_reserve(of.len())?;
    set.extend(of.iter().copied());
    Ok(set)
}

#[derive(Debug, Default)]
pub struct MachO<'a> {
    /// The thin slice, which is the whole file unless it came out of a fat one.
    pub data: &'a [u8],
    /// Every architecture the container held, in order, for the error message when none of them is
    /// one we can run.
    pub fat_archs: Vec<String>,
    /// Which slices of a universal binary were passed over and why, when the preferred one could not
    /// be used: none for a thin file and for a fat one whose best slice was whole.
    pub slice_note: Option<String>,

    pub cputype: u32,
    pub cpusubtype: u32,
    pub filetype: u32,
    pub ncmds: u32,
    pub sizeofcmds: u32,
    pub flags: u32,

    pub segments: Vec<Segment<'a>>,
    pub sections: Vec<Section<'a>>,
    /// index 0 == library ordinal 1
    pub dylibs: Vec<&'a [u8]>,
    /// What a library calls itself, from LC_ID_DYLIB: the name a bind in another image uses to say
    /// which library it wants. None for an executable.
    pub install_name: Option<&'a [u8]>,
    pub symbols: Vec<Symbol<'a>>,
    pub indirect_symbols: Vec<u32>,
    /// thumb bit stripped
    pub function_starts: Vec<u32>,
    /// The starts that are Thumb, in the order they were found; one may be there twice.
    pub thumb_functions: Vec<u32>,
    pub function_starts_source: StartsSource,
    /// Why the Objective-C metadata answered nothing, when it was asked and could not be read at all
    /// -- which is not the same as an image that has none.
    pub objc_seed_note: Option<String>,
    /// Entries in the class and category lists that do not point at one. Empty for every well-formed
    /// image.
    pub objc_unreadable_classes: Vec<String>,
    pub dice: Vec<DiceEntry>,
    pub uuid: Option<[u8; 16]>,
    pub entry: u32,
    pub min_os: String,
    pub sdk: String,

    /// The load commands the tables above were read through, each `None` where the binary has no
    /// such command; of a command given twice, the last.
    pub symtab: Option<Symtab>,
    pub dysymtab: Option<Dysymtab>,
    pub dyld_info: Option<DyldInfo>,
    /// `LC_FUNCTION_STARTS`. A table of no length is a command that names none, and the other three
    /// sources are asked as if there were no command at all.
    pub function_starts_table: Option<FileRange>,
    /// `LC_DATA_IN_CODE`.
    pub data_in_code_table: Option<FileRange>,
    pub encryption: Option<Encryption>,
}

/// Slices of a universal binary, each with the name the container gives it.
type Ranked<'a> = Vec<(String, &'a [u8])>;

// Which slice of a universal binary to read, best first. The slices of one app are the same program
// compiled for each processor the developer named, so the choice is which of them to run. armv7s
// first: it is the slice an iPhone 5 chose, so what runs is the program the newest 32-bit phones ran,
// and what the compiler was allowed in it beyond armv7 -- the hardware divide, one instruction where
// armv7 calls a helper, and VFPv4's fused multiply-add -- is lowered, interpreted and compiled by the
// JIT as the rest is. armv7 next. armv6 last, because its floating point predates VFPv3 and saves
// registers with `fldmiax`/`fstmdbx`.
const SLICE_ORDER: [u32; 3] = [CPU_SUBTYPE_ARM_V7S, CPU_SUBTYPE_ARM_V7, CPU_SUBTYPE_ARM_V6];

fn slice_rank(sub: u32) -> usize {
    SLICE_ORDER.iter().position(|&s| s == sub).unwrap_or(SLICE_ORDER.len())
}

fn subtype_name(sub: u32) -> Option<&'static str> {
    match sub {
        CPU_SUBTYPE_ARM_V6 => Some("armv6"),
        CPU_SUBTYPE_ARM_V7 => Some("armv7"),
        CPU_SUBTYPE_ARM_V7S => Some("armv7s"),
        _ => None,
    }
}

// Enough of the CPU table to name what a rejected binary turned out to be. Refusing an app the user
// just picked is the commonest thing this code will ever do -- every .ipa built this decade is arm64
// -- and "cpu16777228.-2147483646" tells them nothing about why or whether any other file would work.
fn cpu_name(cpu: i32, sub_full: i32) -> String {
    let sub = (sub_full as u32) & 0xFF;
    let known = match cpu {
        CPU_TYPE_ARM => subtype_name(sub),
        0x0100_000C => Some(if sub == 2 { "arm64e" } else { "arm64" }),
        0x0200_000C => Some("arm64_32"),
        0x0100_0007 => Some("x86_64"),
        7 => Some("i386"),
        _ => None,
    };
    match known {
        Some(name) => name.into(),
        None => format!("cpu{cpu}.{sub_full}"),
    }
}

// One sentence for both ways a 64-bit binary arrives -- as the whole file, or as every slice of a fat
// one -- because they are the same mistake.
const ONLY_32: &str = "; Purple Emulator runs armv6, armv7 and armv7s apps only";

fn version_string(v: u32) -> String {
    format!("{}.{}.{}", v >> 16, (v >> 8) & 0xFF, v & 0xFF)
}

impl<'a> MachO<'a> {
    /// Reads a thin Mach-O, or the best slice of a universal one that can be used.
    pub fn parse(file: &'a [u8]) -> Res<Self> {
        Self::parse_at(file, false)
    }

    fn parse_at(file: &'a [u8], in_fat: bool) -> Res<Self> {
        let all = View(file);
        if file.len() < 28 {
            return fail("file too small to be Mach-O");
        }
        let magic = all.u32(0)?;
        if magic == FAT_MAGIC || magic == FAT_CIGAM {
            if in_fat {
                return guard(NESTED_FAT);
            }
            return Self::pick_slice(all);
        }
        let mut mo = MachO { data: file, ..Default::default() };
        mo.parse_thin()?;
        Ok(mo)
    }

    fn view(&self) -> View<'a> {
        View(self.data)
    }

    fn parse_thin(&mut self) -> Res<()> {
        let data = self.view();
        let magic = data.u32(0)?;
        if magic == MH_MAGIC_64 {
            // cputype and cpusubtype sit at the same offsets in both headers.
            return fail(format!(
                "this is a 64-bit Mach-O ({}){ONLY_32}",
                cpu_name(data.u32(4)? as i32, data.u32(8)? as i32)
            ));
        }
        if magic != MH_MAGIC {
            return fail(format!("not a little-endian 32-bit Mach-O (magic={})", hex(u64::from(magic))));
        }

        self.cputype = data.u32(4)?;
        self.cpusubtype = data.u32(8)?;
        self.filetype = data.u32(12)?;
        self.ncmds = data.u32(16)?;
        self.sizeofcmds = data.u32(20)?;
        self.flags = data.u32(24)?;

        self.parse_load_commands()?;
        self.parse_symtab()?;
        self.parse_function_starts()?;
        self.parse_dice()
    }

    // -------------------------------------------------------------------- fat

    /// The 32-bit ARM slices of a universal binary, best first, each with the name the container
    /// gives it; and every architecture the container held.
    fn ranked_slices(all: View<'a>) -> Res<(Ranked<'a>, Vec<String>)> {
        // A slice is an entire Mach-O file that happens to begin part-way into the container, and
        // every file offset inside it is measured from its own start. Narrowing the window to it is
        // therefore the whole of the work: the symbol table, the dyld opcode streams and the section
        // payloads all land where the rest of this reader already looks for them, with no offset left
        // to adjust and none to forget.
        let count = all.be32(4)?;
        let mut archs: Vec<String> = Vec::new();
        let mut found: Vec<(usize, String, &'a [u8])> = Vec::new();
        for i in 0..count {
            let at = 8 + i as usize * 20;
            let cpu = all.be32(at)? as i32;
            let sub_full = all.be32(at + 4)? as i32;
            let offset = all.be32(at + 8)?;
            let size = all.be32(at + 12)?;
            // The top byte of a subtype carries capability bits rather than a different processor,
            // so the name comes from the low byte alone.
            let sub = (sub_full as u32) & 0xFF;
            let name = cpu_name(cpu, sub_full);
            push(&mut archs, name.clone())?;
            if cpu != CPU_TYPE_ARM {
                continue;
            }
            if u64::from(offset) + u64::from(size) > all.len() as u64 {
                return fail(format!("fat slice {name} runs past the file"));
            }
            push(&mut found, (slice_rank(sub), name, all.slice(offset as usize, size as usize).0))?;
        }
        if found.is_empty() {
            return fail(format!(
                "no 32-bit ARM slice in this universal binary (it holds {}){ONLY_32}",
                archs.join(", ")
            ));
        }
        // Stable, so two slices of one rank keep the container's order.
        found.sort_by_key(|f| f.0);
        Ok((found.into_iter().map(|(_, name, slice)| (name, slice)).collect(), archs))
    }

    fn pick_slice(all: View<'a>) -> Res<Self> {
        // The best slice is the one to take, unless it cannot be used: cracks of this era were lipo'd
        // together by hand, and the slice a container calls armv7 can be a copy of its armv6 slice cut
        // short of its own __LINKEDIT, while the armv6 slice beside it is whole. The
        // slices are one program compiled twice, so another that reads is the same app -- a worse
        // dialect to translate, but the app rather than an error. A slice still encrypted is passed
        // over the same way, and taken only when no other will do, so that the refusal still names
        // it.
        let (ranked, archs) = Self::ranked_slices(all)?;
        let mut first_error: Option<Error> = None;
        let mut passed: Vec<String> = Vec::new();
        let mut spare: Option<MachO<'a>> = None;
        // Named as the container names them, since that slice's own header says armv6.
        for (name, slice) in ranked {
            match Self::parse_at(slice, true) {
                Ok(mut one) => {
                    if !one.is_encrypted() {
                        one.fat_archs = archs;
                        if !passed.is_empty() {
                            one.slice_note = Some(format!("{}; the {name} slice is used", passed.join("; ")));
                        }
                        return Ok(one);
                    }
                    push(&mut passed, format!("the {name} slice is still encrypted"))?;
                    spare.get_or_insert(one);
                }
                Err(e @ Error::Guarded(_)) => return Err(e),
                Err(e @ Error::Refused(_)) => {
                    push(&mut passed, format!("the {name} slice cannot be read ({})", e.text()))?;
                    first_error.get_or_insert(e);
                }
            }
        }
        match (spare, first_error) {
            (Some(mut one), _) => {
                one.fat_archs = archs;
                Ok(one)
            }
            (None, Some(refused)) => Err(refused),
            // A container with no slice to try was refused before any was ranked.
            (None, None) => fail(""),
        }
    }

    /// "armv7", "armv7s", "armv6", or "arm?N" for a subtype no name is known for.
    pub fn arch(&self) -> String {
        match subtype_name(self.cpusubtype & 0xFF) {
            Some(name) => name.into(),
            None => format!("arm?{}", self.cpusubtype),
        }
    }

    pub fn is_encrypted(&self) -> bool {
        self.encryption.is_some_and(|e| e.applies())
    }

    // --------------------------------------------------------- load commands

    fn parse_load_commands(&mut self) -> Res<()> {
        let data = self.view();
        let mut pos = 28usize;
        let mut entry_is_file_offset = false;
        for _ in 0..self.ncmds {
            let cmd = data.u32(pos)?;
            let cmdsize = data.u32(pos + 4)?;
            let body = data.slice(pos, cmdsize as usize);
            // The words after `cmd` and `cmdsize`, for a command read a word at a time.
            let fields = Cursor::at(body, 8);

            match cmd {
                LC_SEGMENT => self.parse_segment(body)?,
                // What this library calls itself, which is the name a bind in another image uses to
                // ask for it.
                //
                // Read to its NUL from where the command says it starts, in the file and not in the
                // command, as dyld read it: the name is `(char*)cmd + cmd->dylib.name.offset`, a C
                // string, and nothing compared its end with cmdsize. A tool that adds a library to a
                // finished binary writes a command with whatever cmdsize the header had room to
                // account for and lets the name run on into the padding after the commands; such a
                // binary ran on a device. Past the end of the file is still refused.
                LC_ID_DYLIB => self.install_name = Some(data.cstr(pos + body.u32(8)? as usize)?),
                LC_LOAD_DYLIB | LC_LOAD_WEAK_DYLIB | LC_REEXPORT_DYLIB => {
                    let name = data.cstr(pos + body.u32(8)? as usize)?;
                    push(&mut self.dylibs, name)?;
                }
                LC_SYMTAB => self.symtab = Some(Symtab::read(fields)?),
                LC_DYSYMTAB => self.dysymtab = Some(Dysymtab::read(fields)?),
                LC_DYLD_INFO | LC_DYLD_INFO_ONLY => self.dyld_info = Some(DyldInfo::read(fields)?),
                LC_FUNCTION_STARTS => self.function_starts_table = Some(commands::linkedit_data(fields)?),
                LC_DATA_IN_CODE => self.data_in_code_table = Some(commands::linkedit_data(fields)?),
                LC_UUID => {
                    let Some(uuid) = body.0.get(8..24).and_then(|b| <[u8; 16]>::try_from(b).ok()) else {
                        return fail("truncated LC_UUID");
                    };
                    self.uuid = Some(uuid);
                }
                LC_VERSION_MIN_IPHONEOS => {
                    self.min_os = version_string(body.u32(8)?);
                    self.sdk = version_string(body.u32(12)?);
                }
                LC_ENCRYPTION_INFO => self.encryption = Some(Encryption::read(fields)?),
                LC_MAIN => {
                    self.entry = body.u64(8)? as u32;
                    entry_is_file_offset = true;
                }
                // ARM_THREAD_STATE: 17 uint32 (r0-r12, sp, lr, pc, cpsr)
                LC_UNIXTHREAD => self.entry = body.u32(16 + 15 * 4)?,
                _ => {}
            }

            // A command of no size leaves the reader where it stands, to read the same command again
            // for each one the header says is left. It was read without a refusal, so it is one this
            // has no use for -- every command it reads has a body, and that body is not there -- and
            // reading it again, four thousand million times for a count of that size, changes
            // nothing. Once is the same answer.
            if cmdsize == 0 {
                break;
            }
            pos += cmdsize as usize;
        }

        // LC_MAIN names main() as a file offset; LC_UNIXTHREAD names an address. dyld enters an
        // LC_MAIN image at `mach_header + entryoff`, so the two load commands arrive here meaning
        // different things, and only one of them is already a pc.
        //
        // Taking the offset for an address is off by the size of __PAGEZERO, which on armv7 is
        // 0x4000. That is small enough that the wrong value still lands inside __text: mapped, in a
        // code section, rejected by nothing -- just not on an instruction boundary.
        //
        // The header lies at the start of whichever segment maps file offset 0 -- __TEXT in every
        // image this loads, with __PAGEZERO mapping nothing.
        if entry_is_file_offset && let Some(s) = self.segments.iter().find(|s| s.fileoff == 0 && s.filesize > 0) {
            self.entry = self.entry.wrapping_add(s.vmaddr);
        }
        Ok(())
    }

    fn parse_segment(&mut self, body: View<'a>) -> Res<()> {
        let segname = body.fixed(8, 16)?;
        let vmaddr = body.u32(24)?;
        let vmsize = body.u32(28)?;
        let fileoff = body.u32(32)?;
        let filesize = body.u32(36)?;
        let maxprot = body.u32(40)?;
        let initprot = body.u32(44)?;
        let nsects = body.u32(48)?;
        let flags = body.u32(52)?;

        let mut off = 56usize;
        for _ in 0..nsects {
            let sec = Section {
                sectname: body.fixed(off, 16)?,
                segname: body.fixed(off + 16, 16)?,
                addr: body.u32(off + 32)?,
                size: body.u32(off + 36)?,
                offset: body.u32(off + 40)?,
                align: body.u32(off + 44)?,
                flags: body.u32(off + 56)?,
                reserved1: body.u32(off + 60)?,
                reserved2: body.u32(off + 64)?,
            };
            push(&mut self.sections, sec)?;
            off += 68;
        }
        push(&mut self.segments, Segment { segname, vmaddr, vmsize, fileoff, filesize, maxprot, initprot, flags })
    }

    // ---------------------------------------------------------------- symbols

    fn parse_symtab(&mut self) -> Res<()> {
        let data = self.view();
        if let Some(Symtab {
            symbols: Table { offset: symoff, count: nsyms },
            strings: FileRange { offset: stroff, .. },
        }) = self.symtab
        {
            // Room for as many as the file can hold, and never for as many as it says.
            self.symbols.try_reserve((nsyms as usize).min(data.len() / 12))?;
            for i in 0..nsyms as usize {
                let mut nlist = Cursor::at(data, symoff as usize + i * 12);
                let n_strx = nlist.u32()?;
                let n_type = nlist.u8()?;
                let n_sect = nlist.u8()?;
                let n_desc = nlist.u16()?;
                let value = nlist.u32()?;
                // The sum of two 32-bit fields, in 32 bits.
                let name: &[u8] = if n_strx != 0 { data.cstr(stroff.wrapping_add(n_strx) as usize)? } else { &[] };
                push(&mut self.symbols, Symbol { name, n_type, n_sect, n_desc, value })?;
            }
        }
        if let Some(Dysymtab { indirect_symbols: Table { offset: indirectsymoff, count: nindirectsyms }, .. }) =
            self.dysymtab
        {
            self.indirect_symbols.try_reserve((nindirectsyms as usize).min(data.len() / 4))?;
            for i in 0..nindirectsyms as usize {
                let word = data.u32(indirectsymoff as usize + i * 4)?;
                push(&mut self.indirect_symbols, word)?;
            }
        }
        Ok(())
    }

    // -------------------------------------------------------- function starts

    fn parse_function_starts(&mut self) -> Res<()> {
        // The stream is ULEB128 deltas from __TEXT.vmaddr. On ARM the low bit of each resulting
        // address is the Thumb flag, so this alone gives the decode mode for every function even in a
        // fully stripped binary.
        let mut source = StartsSource::default();
        if let Some(table) = self.function_starts_table
            && table.size != 0
        {
            let mut addr = self.segment(b"__TEXT").map_or(0, |text| text.vmaddr);
            let mut deltas = Cursor::new(self.view().range(table));
            while !deltas.at_end() {
                let delta = deltas.uleb128()?;
                if delta == 0 {
                    break;
                }
                addr = addr.wrapping_add(delta as u32);
                push(&mut self.function_starts, addr & !1)?;
                if addr & 1 != 0 {
                    push(&mut self.thumb_functions, addr & !1)?;
                }
            }
            source = StartsSource::FunctionStarts;
        }
        // A command that named no start gives way to the symbol table as no command does.
        if self.function_starts.is_empty() && self.function_starts_from_symtab()? {
            source = StartsSource::Inferred { symtab: true, objc: false, local_pointers: false };
        }
        // And a third source, wherever the first one is missing. LC_FUNCTION_STARTS is complete by
        // construction and nothing can add to it, but the symbol table's inventory is only what was
        // not stripped, and a stripped image of that era has nothing else *except* its Objective-C
        // metadata.
        if let StartsSource::Inferred { symtab: _, objc, local_pointers } = &mut source {
            *objc = self.function_starts_from_objc()?;
            *local_pointers = self.function_starts_from_local_pointers()?;
        }
        self.function_starts_source = source;
        Ok(())
    }

    /// Whether the symbol table named any start.
    fn function_starts_from_symtab(&mut self) -> Res<bool> {
        // The load command only arrived with iOS 4, so nothing built before then has one, and without
        // a substitute such an image has no function boundaries at all -- no seeds for recursive
        // descent, so no code. What it does have is LC_SYMTAB, which carries the identical two facts:
        // a symbol defined in a code section is a function entry, and its N_ARM_THUMB_DEF bit is that
        // function's decode mode. These older toolchains leave the low bit of n_value clear and put
        // the mode solely in n_desc, so the address is taken as written.
        //
        // This is weaker only where a binary has been stripped; what survives is exact, and gaps are
        // harmless because the entries that remain still bound the code between them.
        let mut seen = AddrSet::default();
        for s in &self.symbols {
            // n_sect counts from one, and names a code section.
            let in_code =
                s.n_sect.checked_sub(1).and_then(|i| self.sections.get(usize::from(i))).is_some_and(Section::is_code);
            if s.is_stab() || !in_code || !s.is_here() {
                continue;
            }
            let addr = s.value & !1;
            seen.try_reserve(1)?;
            if !seen.insert(addr) {
                continue;
            }
            push(&mut self.function_starts, addr)?;
            if s.is_thumb() {
                push(&mut self.thumb_functions, addr)?;
            }
        }
        self.function_starts.sort_unstable();
        Ok(!self.function_starts.is_empty())
    }

    /// Whether the Objective-C metadata added a start.
    fn function_starts_from_objc(&mut self) -> Res<bool> {
        let seeds = match objc::seeds(self)? {
            Ok(seeds) => seeds,
            Err(why) => {
                // Said, because this is the last of the three sources and an image that gets nothing
                // from it has no seeds at all.
                self.objc_seed_note = Some(format!("Objective-C metadata unreadable: {why}"));
                return Ok(false);
            }
        };
        self.objc_unreadable_classes = seeds.unreadable;

        // Merged into what the symbol table gave rather than replacing it, and an address already
        // claimed keeps the mode it was first claimed with.
        let mut seen = addr_set(&self.function_starts)?;
        let mut added = false;
        for (addr, thumb) in seeds.imps {
            seen.try_reserve(1)?;
            if addr == 0 || !seen.insert(addr) {
                continue;
            }
            push(&mut self.function_starts, addr)?;
            if thumb {
                push(&mut self.thumb_functions, addr)?;
            }
            added = true;
        }
        if added {
            self.function_starts.sort_unstable();
        }
        Ok(added)
    }

    /// Whether a local pointer added a start.
    fn function_starts_from_local_pointers(&mut self) -> Res<bool> {
        // crt1's `start` reaches main through a non-lazy pointer whose indirect entry says
        // INDIRECT_SYMBOL_LOCAL: the slot holds a local address with the Thumb flag in its low bit.
        // A stripped armv6-era guest can have a Thumb main that no other source names -- it is not a
        // method, and the entry is `start` -- so main was swept as ARM inside `start`'s range and
        // such a guest stopped on `svcge` at its first halfword.
        //
        // A local pointer into a code section is a function entry: nothing else a linker emits is
        // reached through one. Only where LC_FUNCTION_STARTS is missing, and an address already
        // claimed keeps the mode it was claimed with.
        let mut seen = addr_set(&self.function_starts)?;
        let mut found: Vec<(u32, bool)> = Vec::new();
        for sec in &self.sections {
            if sec.kind() != S_NON_LAZY_SYMBOL_POINTERS {
                continue;
            }
            for i in 0..sec.size / 4 {
                let Some(&idx) = self.indirect_symbols.get(sec.reserved1 as usize + i as usize) else { break };
                if idx & INDIRECT_SYMBOL_LOCAL == 0 || idx & INDIRECT_SYMBOL_ABS != 0 {
                    continue;
                }
                let Ok(word) = self.read_u32(sec.addr.wrapping_add(i.wrapping_mul(4))) else { continue };
                let thumb = word & 1 != 0;
                let addr = word & !1;
                // An ARM entry is word-aligned; anything else is not one.
                if !thumb && addr & 3 != 0 {
                    continue;
                }
                let in_code = self
                    .sections
                    .iter()
                    .any(|code| code.is_code() && addr >= code.addr && addr < code.addr.wrapping_add(code.size));
                if !in_code {
                    continue;
                }
                seen.try_reserve(1)?;
                if seen.insert(addr) {
                    push(&mut found, (addr, thumb))?;
                }
            }
        }
        if found.is_empty() {
            return Ok(false);
        }
        for (addr, thumb) in found {
            push(&mut self.function_starts, addr)?;
            if thumb {
                push(&mut self.thumb_functions, addr)?;
            }
        }
        self.function_starts.sort_unstable();
        Ok(true)
    }

    fn parse_dice(&mut self) -> Res<()> {
        let Some(FileRange { offset: dataoff, size: datasize }) = self.data_in_code_table else { return Ok(()) };
        let data = self.view();
        for i in 0..(datasize / 8) as usize {
            let mut record = Cursor::at(data, dataoff as usize + i * 8);
            let entry = DiceEntry { offset: record.u32()?, length: record.u16()?, kind: record.u16()? };
            push(&mut self.dice, entry)?;
        }
        Ok(())
    }

    // ----------------------------------------------------------------- lookup

    pub fn segment(&self, name: &[u8]) -> Option<&Segment<'a>> {
        self.segments.iter().find(|s| s.segname == name)
    }

    pub fn section(&self, seg: &[u8], sect: &[u8]) -> Option<&Section<'a>> {
        self.sections.iter().find(|s| s.segname == seg && s.sectname == sect)
    }

    /// The segment that maps `addr`, and how far into it. __PAGEZERO maps nothing.
    fn mapping(&self, addr: u32) -> Option<(&Segment<'a>, u32)> {
        self.segments
            .iter()
            .filter(|seg| seg.segname != b"__PAGEZERO")
            .find(|seg| addr >= seg.vmaddr && addr - seg.vmaddr < seg.vmsize)
            .map(|seg| (seg, addr - seg.vmaddr))
    }

    /// `dst.len()` bytes at guest address `addr`, or the address when nothing maps it. A segment
    /// whose vmsize outruns its file payload zero-fills the tail, which is how __bss reads.
    pub fn read(&self, addr: u32, dst: &mut [u8]) -> Result<(), Unmapped> {
        let (seg, delta) = self.mapping(addr).ok_or(Unmapped(addr))?;
        let avail = seg.filesize.saturating_sub(delta) as usize;
        let from = self.view().slice(seg.fileoff as usize + delta as usize, avail.min(dst.len())).0;
        dst.fill(0);
        if let Some(head) = dst.get_mut(..from.len()) {
            head.copy_from_slice(from);
        }
        Ok(())
    }

    /// The word at guest address `addr`, as `read` reads it.
    pub fn read_u32(&self, addr: u32) -> Result<u32, Unmapped> {
        let mut w = [0u8; 4];
        self.read(addr, &mut w)?;
        Ok(u32::from_le_bytes(w))
    }
}

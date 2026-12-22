//! Where the walk starts, and what it knows before it decodes anything: the spans of __TEXT that
//! are code, the functions that start in them, the symbol stubs, and gcc's switch helpers.
//!
//! Each is a function of `tools/m32/disassembler.py` of the same name, which is the reference.

use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashSet, TryReserveError};

use ios32_macho::{MachO, S_SYMBOL_STUBS, S_ZEROFILL, Section};

use crate::capstone::Mode;

/// A function start and the span up to the next one. The symbol stubs are spans of this kind
/// too: a fixed-size sequence each, and never in doubt about their set.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Function {
    pub addr: u32,
    pub end: u32,
    pub set: Mode,
}

/// The bytes of a section: its share of the file, cut where the file ends, or zeros for one
/// that has none.
pub fn section_data<'a>(mo: &MachO<'a>, sec: &Section<'a>) -> Result<Cow<'a, [u8]>, TryReserveError> {
    if sec.kind() == S_ZEROFILL {
        let size = usize::try_from(sec.size).unwrap_or(usize::MAX);
        let mut zeros = Vec::new();
        zeros.try_reserve_exact(size)?;
        zeros.resize(size, 0);
        return Ok(Cow::Owned(zeros));
    }
    let data: &'a [u8] = mo.data;
    let from = data.get(sec.offset as usize..).unwrap_or(&[]);
    Ok(Cow::Borrowed(from.get(..sec.size as usize).unwrap_or(from)))
}

/// Every section that holds stubs, whatever the linker called it -- `__symbolstub1`,
/// `__symbol_stub4`, `__picsymbolstub4` -- by its type, which has never changed.
pub fn stub_sections<'m, 'a>(mo: &'m MachO<'a>) -> impl Iterator<Item = &'m Section<'a>> {
    mo.sections.iter().filter(|sec| sec.kind() == S_SYMBOL_STUBS && sec.reserved2 != 0)
}

/// `executable_range`: the span the pc map covers, which is __TEXT's.
pub fn executable_range(mo: &MachO<'_>) -> (u32, u32) {
    mo.segment(b"__TEXT").map_or((0, 0), |seg| (seg.vmaddr, seg.vmaddr.wrapping_add(seg.vmsize)))
}

/// `code_ranges`: every span of __TEXT the lowering accepts as code, sorted. Not __text alone: a
/// compiler of this era puts a C++ static constructor in __StaticInit, coalesced template bodies
/// in __textcoal_nt, start-up code in sections of its own. And Marmalade's `s3e_code` is the game
/// its loader runs, megabytes of ARM no attribute marks as code; a later Marmalade put the same
/// in a regular section it named `__symbolstub1`, which a real stub section is not -- that one
/// says what it is in its type.
pub fn code_ranges(mo: &MachO<'_>) -> Vec<(u32, u32)> {
    const NAMES: [&[u8]; 7] = [
        b"__text",
        b"__StaticInit",
        b"__textcoal_nt",
        b"__text_startup",
        b"__constructor",
        b"__destructor",
        b"s3e_code",
    ];
    let span = |sec: &Section<'_>| (sec.addr, sec.addr.wrapping_add(sec.size));
    let mut out: Vec<(u32, u32)> =
        NAMES.iter().filter_map(|name| mo.section(b"__TEXT", name)).filter(|sec| sec.size != 0).map(span).collect();
    if let Some(sec) = mo.section(b"__TEXT", b"__symbolstub1")
        && sec.size != 0
        && sec.flags & 0xFF == 0
        && mo.section(b"__S3E_DATA", b"s3e_data").is_some()
    {
        out.push(span(sec));
    }
    out.sort_unstable();
    out
}

fn within(ranges: &[(u32, u32)], addr: u32) -> bool {
    ranges.iter().any(|&(lo, hi)| (lo..hi).contains(&addr))
}

/// `initialisers`: the address of every C++ static constructor in `__mod_init_func`, with the set
/// its pointer's low bit says -- the only place these functions' set is written down. A later
/// pointer to the same function says it again.
fn initialisers(mo: &MachO<'_>) -> Result<BTreeMap<u32, Mode>, TryReserveError> {
    let mut out = BTreeMap::new();
    let Some(sec) = mo.section(b"__DATA", b"__mod_init_func").filter(|sec| sec.size != 0) else { return Ok(out) };
    let raw = section_data(mo, sec)?;
    let words = raw.get(..(sec.size as usize).min(raw.len())).unwrap_or(&[]);
    for word in words.as_chunks::<4>().0.iter().map(|&w| u32::from_le_bytes(w)) {
        if word != 0 {
            out.insert(word & !1, Mode::of(word & 1 != 0));
        }
    }
    Ok(out)
}

/// Whether a section's first two words are an ARM function's start: `push {..., lr}`, or the one
/// pc-relative load the later Marmalade's entry puts before it (`ldr r0, [pc, #0x8c]; push {r4,
/// lr}`).
fn starts_with_a_prologue(first: u32, second: u32) -> bool {
    let push = |word: u32| word & 0xFFFF_4000 == 0xE92D_4000;
    push(first) || (first & 0x0F7F_0000 == 0x051F_0000 && first >> 28 == 0xE && push(second))
}

/// `functions`: the function starts inside the code ranges, sorted, each ending where the next
/// begins or its section does.
///
/// The starts are LC_FUNCTION_STARTS's (or what stands in for it), the static constructors, and
/// the entry point, which is the one that cannot be left out: an image whose only other seeds are
/// damaged Objective-C metadata has nothing else at the address the guest begins at. The
/// entry's set is put with the constructors', because the low bit of a pointer the loader itself
/// uses says more than a table's guess about the same address. And a code section nothing names a
/// function in, whose first words are an ARM prologue, starts with one: Marmalade's `s3e_code`,
/// entered there by its loader and described by nothing.
pub fn functions(mo: &MachO<'_>) -> Result<Vec<Function>, TryReserveError> {
    let ranges = code_ranges(mo);
    if ranges.is_empty() {
        return Ok(Vec::new());
    }
    let mut inits = initialisers(mo)?;
    let entry = mo.entry & !1;
    if mo.entry != 0 && within(&ranges, entry) {
        inits.insert(entry, Mode::of(mo.entry & 1 != 0));
    }
    let mut starts: BTreeSet<u32> = mo.function_starts.iter().copied().filter(|&a| within(&ranges, a)).collect();
    starts.extend(inits.keys().copied().filter(|&a| within(&ranges, a)));
    for &(lo, hi) in &ranges {
        // A span whose end wrapped holds nothing, as the reference's comparison has it.
        if lo < hi && starts.range(lo..hi).next().is_some() {
            continue;
        }
        let mut words = [0u8; 8];
        if mo.read(lo, &mut words).is_err() {
            continue;
        }
        let [a, b, c, d, e, f, g, h] = words;
        if starts_with_a_prologue(u32::from_le_bytes([a, b, c, d]), u32::from_le_bytes([e, f, g, h])) {
            starts.insert(lo);
        }
    }
    let thumb: HashSet<u32> = mo.thumb_functions.iter().copied().collect();
    let mut out = Vec::new();
    out.try_reserve_exact(starts.len())?;
    let mut ahead = starts.iter().copied().skip(1);
    for addr in starts.iter().copied() {
        // Never past the section it is in: two code sections are not contiguous, and a function
        // that ran on to the next would swallow whatever lies between. The last section that
        // holds it says where, as the reference has it.
        let section_end = ranges.iter().rev().find(|&&(lo, hi)| (lo..hi).contains(&addr)).map_or(0, |r| r.1);
        let end = ahead.next().map_or(section_end, |next| next.min(section_end));
        let set = inits.get(&addr).copied().unwrap_or(Mode::of(thumb.contains(&addr)));
        out.push(Function { addr, end, set });
    }
    Ok(out)
}

/// `stubs`: the symbol stubs, each a span of its section's stub size, in ARM. They live outside
/// __text and are no function starts, and decoding them is what makes a guest's call to an import
/// a named trap and not a dead end.
pub fn stubs(mo: &MachO<'_>) -> Result<Vec<Function>, TryReserveError> {
    let mut out = Vec::new();
    for sec in stub_sections(mo) {
        let size = sec.reserved2;
        let count = sec.size.checked_div(size).unwrap_or(0);
        out.try_reserve(count as usize)?;
        for i in 0..count {
            let addr = sec.addr.wrapping_add(i.wrapping_mul(size));
            out.push(Function { addr, end: addr.wrapping_add(size), set: Mode::Arm });
        }
    }
    Ok(out)
}

/// One of gcc's Thumb switch helpers, which libgcc for armv6 links into an image that needs it:
/// `blx ___switch8` is followed by a table whose head is the case count, and the helper never
/// comes back behind the call.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SwitchHelper {
    /// `___switchu8`: unsigned bytes.
    U8,
    /// `___switch8`: signed bytes.
    S8,
    /// `___switch16`: signed halfwords.
    S16,
    /// `___switch32`: signed words.
    S32,
}

impl SwitchHelper {
    const ALL: [SwitchHelper; 4] = [SwitchHelper::U8, SwitchHelper::S8, SwitchHelper::S16, SwitchHelper::S32];

    /// The helper a symbol names, once its leading underscores are off.
    fn named(name: &[u8]) -> Option<SwitchHelper> {
        match name {
            b"switchu8" => Some(SwitchHelper::U8),
            b"switch8" => Some(SwitchHelper::S8),
            b"switch16" => Some(SwitchHelper::S16),
            b"switch32" => Some(SwitchHelper::S32),
            _ => None,
        }
    }

    /// How wide an entry is, and the count before them.
    pub const fn width(self) -> u32 {
        match self {
            SwitchHelper::U8 | SwitchHelper::S8 => 1,
            SwitchHelper::S16 => 2,
            SwitchHelper::S32 => 4,
        }
    }

    pub const fn signed(self) -> bool {
        match self {
            SwitchHelper::U8 => false,
            SwitchHelper::S8 | SwitchHelper::S16 | SwitchHelper::S32 => true,
        }
    }

    /// What an entry is multiplied by to be an offset from the table.
    pub const fn scale(self) -> u32 {
        match self {
            SwitchHelper::U8 | SwitchHelper::S8 | SwitchHelper::S16 => 2,
            SwitchHelper::S32 => 1,
        }
    }

    /// The helper itself, as libgcc has it: ARM, the same words in every image that links it.
    /// What a helper is called is the linker's to keep or drop; what it does is these.
    const fn code(self) -> &'static [u32] {
        match self {
            SwitchHelper::U8 => &[0xE55E_C001, 0xE150_000C, 0x37DE_0000, 0x27DE_000C, 0xE08E_C080, 0xE12F_FF1C],
            SwitchHelper::S8 => &[0xE55E_C001, 0xE150_000C, 0x319E_00D0, 0x219E_00DC, 0xE08E_C080, 0xE12F_FF1C],
            SwitchHelper::S16 => &[
                0xE15E_C0B1,
                0xE150_000C,
                0xE08E_0080,
                0x31D0_00F1,
                0xE08E_C08C,
                0x21DC_00F1,
                0xE08E_C080,
                0xE12F_FF1C,
            ],
            SwitchHelper::S32 => &[
                0xE51E_C001,
                0xE150_000C,
                0xE08E_0100,
                0x3590_0003,
                0xE08E_C10C,
                0x259C_0003,
                0xE08E_C000,
                0xE12F_FF1C,
            ],
        }
    }

    /// Whether these are the helper's words, from the first.
    fn is_at(self, bytes: &[u8]) -> bool {
        let code = self.code();
        bytes.len() >= code.len().saturating_mul(4)
            && bytes.as_chunks::<4>().0.iter().zip(code).all(|(word, &want)| *word == want.to_le_bytes())
    }
}

/// `switch_helpers`: where each helper is. By name first: a helper is named by whichever symbol
/// claims its address first, so the rule is applied over every defined symbol and not over the
/// four names. Then, where `by_code` says, by its machine code, at the words of __text no symbol
/// names: a symbol table stripped down to what the binary exports has no `___switch8`, and every
/// table was walked as code -- two table bytes can read as Thumb `bl`s into the middle of ARM
/// functions.
pub fn switch_helpers(mo: &MachO<'_>, by_code: bool) -> Result<BTreeMap<u32, SwitchHelper>, TryReserveError> {
    let mut claimed = HashSet::new();
    let mut out = BTreeMap::new();
    for sym in &mo.symbols {
        if sym.is_stab() || sym.is_undefined() || sym.name.is_empty() {
            continue;
        }
        let at = sym.value & !1;
        if !claimed.insert(at) {
            continue;
        }
        let name = sym.name.iter().position(|&b| b != b'_').and_then(|from| sym.name.get(from..)).unwrap_or(&[]);
        if let Some(helper) = SwitchHelper::named(name) {
            out.insert(at, helper);
        }
    }
    if let Some(text) = mo.section(b"__TEXT", b"__text").filter(|_| by_code) {
        let raw = section_data(mo, text)?;
        // Every one of them starts by reading the count behind lr into ip.
        let first = 0u32.wrapping_sub(text.addr) & 3;
        for off in (first as usize..raw.len().saturating_sub(23)).step_by(4) {
            let Some(rest) = raw.get(off..) else { break };
            let Some(word) = rest.first_chunk::<4>().copied().map(u32::from_le_bytes) else { break };
            if word & 0xF00F_F000 != 0xE00E_C000 {
                continue;
            }
            if let Some(helper) = SwitchHelper::ALL.into_iter().find(|helper| helper.is_at(rest)) {
                let at = text.addr.wrapping_add(off as u32);
                if !claimed.contains(&at) {
                    out.insert(at, helper);
                }
            }
        }
    }
    Ok(out)
}

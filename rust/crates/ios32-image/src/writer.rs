//! What the image build asks of a binary: which bind slots it answers itself, a library's name, where
//! a slot lies in the payloads, the stand-ins it is eligible for and the span of its segments.

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

use ios32_macho::{BindKind, LibraryOrdinal, MH_BUNDLE, MH_DYLIB, MachO, Res};

/// A stand-in known by the name of the function it stands in for. See `kStandinNames` in ios32/standins.h,
/// which is where the list is and what hands it in.
#[derive(Clone, Copy, Debug)]
pub struct StandinName<'n> {
    pub symbol: &'n [u8],
    pub id: u32,
}

/// A stand-in known by the hash of the function's own bytes and their length. See `kStandinCodes`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct StandinCode {
    pub hash: u64,
    pub size: u32,
    pub id: u32,
}

/// The stand-ins known by name, and by the hash of their bytes: `kStandinNames` and `kStandinCodes`
/// of core/include/ios32/standins.h, which a test holds these to entry for entry. The build and the
/// launcher's question read these; the header's are what the C++ that finds a function by its hash
/// reads, and the prose of why each is on the list.
pub const STANDIN_NAMES: &[StandinName<'static>] = &[
    StandinName { symbol: b"_stbi_zlib_decode_malloc_guesssize", id: 1 },
    StandinName {
        symbol: b"__ZN21OldFaceDetectorOpenCV24icvEvalHidHaarClassifierEPNS_19CvHidHaarClassifierEfm",
        id: 2,
    },
];
pub const STANDIN_CODES: &[StandinCode] = &[
    StandinCode { hash: 0xe0fd_1b37_7e7c_df61, size: 0x298, id: 3 },
    StandinCode { hash: 0x6a90_7d43_6f09_bf9e, size: 0xd0, id: 4 },
    StandinCode { hash: 0xe8a5_2d00_5b94_f00e, size: 0x8c, id: 5 },
];

/// One entry of an image's substitution table: the guest function's entry, thumb bit included, and
/// which stand-in answers for it.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StandinEntry {
    pub addr: u32,
    pub id: u32,
}

/// One segment record of an image, as the build lays it out.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SegmentRecord {
    pub vmaddr: u32,
    pub vmsize: u32,
    pub data_off: u32,
    pub data_size: u32,
    pub prot: u32,
    pub name_off: u32,
}

/// FNV-1a over a function's bytes: `standinCodeHash`.
pub fn code_hash(code: &[u8]) -> u64 {
    code.iter().fold(0xcbf2_9ce4_8422_2325, |h, &b| (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3))
}

/// Bind slots whose symbol this image defines itself, and what belongs there: (slot, value), by slot.
///
/// dyld answers a bind against a symbol the image also exports by coalescing, and with a single image
/// loaded that image's own definition is the whole of the answer. An image with the bind opcode
/// streams says so plainly: the entry comes out of the weak stream, the linker has already left the
/// local address in the slot, and the loader has only to keep its hands off it. A classic image says
/// exactly the same thing through the indirect symbol table, where the slot holds nothing at all --
/// so the symbol reaches the loader as an ordinary import and gets an import trap. The address goes
/// into the slot at the build, where dyld would have put it.
///
/// A symbol is looked up by its name, and a name can be gone: one tool for stripping an image zeroes
/// the name of every weak definition and leaves the rest of the record. A bind with no name is
/// answered by the symbol its own index named. One with a name still goes by the name, the first of a
/// repeated one winning.
///
/// A library's name that is looked up flat is not one of them: the executable's comes before its own,
/// and only the loader knows what the others define.
pub fn local_definitions(mo: &MachO) -> Res<Vec<(u32, u32)>> {
    let mut defined: HashMap<&[u8], u32> = HashMap::new();
    for s in &mo.symbols {
        if s.is_stab() || s.name.is_empty() || !s.is_external() || !s.is_here() {
            continue;
        }
        // A pointer to a Thumb function carries the bit that says so, which is what dyld hands back
        // for a symbol marked N_ARM_THUMB_DEF.
        defined.entry(s.name).or_insert(s.pointer());
    }
    let mut out: Vec<(u32, u32)> = Vec::new();
    let library = matches!(mo.filetype, MH_DYLIB | MH_BUNDLE);
    mo.each_bind(&mut |b| {
        if b.kind == BindKind::Weak || (library && b.library_ordinal == LibraryOrdinal::FlatLookup) {
            return Ok(());
        }
        // Plus the bind's addend, as dyld adds it. Without it every entry of a VTT names the first
        // word of a construction vtable instead of its address point, twelve bytes on. Only a
        // relocation and the opcode stream carry one: an indirect slot's is zero.
        let value = if b.symbol.is_empty() { b.definition } else { defined.get(b.symbol).copied() };
        if let Some(value) = value {
            out.try_reserve(1)?;
            out.push((b.address, value.wrapping_add(b.addend as u32)));
        }
        Ok(())
    })?;
    // A slot named twice keeps what was said of it last, which is what assigning into a map by slot
    // comes to: the sort is stable, and of each run the last is kept.
    out.sort_by_key(|&(addr, _)| addr);
    let mut kept: Vec<(u32, u32)> = Vec::new();
    kept.try_reserve(out.len())?;
    for pair in out {
        match kept.last_mut() {
            Some(last) if last.0 == pair.0 => *last = pair,
            _ => kept.push(pair),
        }
    }
    Ok(kept)
}

/// Where a guest address falls in the concatenated segment payloads, for a word of four bytes there.
/// None when no segment has a payload behind all four.
///
/// The word's end is counted from the segment's start and not as an address, because an address has
/// only 32 bits to be counted in: of a segment at 0xFFFFF000 with 0x800 bytes of payload, the word at
/// 0xFFFFFFFE ends at address 2, which is below the payload's end, and it was answered 0xFFE -- an
/// offset past the payload, for the builder to write a word at.
pub fn payload_offset(segments: &[SegmentRecord], addr: u32) -> Option<u32> {
    segments.iter().find_map(|s| {
        let into = addr.checked_sub(s.vmaddr)?;
        (u64::from(into) + 4 <= u64::from(s.data_size)).then(|| s.data_off.wrapping_add(into))
    })
}

/// The name a bind's library has in an image: the last component of the path it was linked against,
/// or what a special ordinal means. A library the image does not link is named by its number.
pub fn library_name<'a>(mo: &MachO<'a>, ordinal: LibraryOrdinal) -> Cow<'a, [u8]> {
    match ordinal {
        LibraryOrdinal::Dylib(nth) => {
            let linked = usize::try_from(nth.get() - 1).ok().and_then(|i| mo.dylibs.get(i));
            match linked {
                Some(&path) => Cow::Borrowed(
                    path.iter().rposition(|&b| b == b'/').map_or(path, |slash| path.get(slash + 1..).unwrap_or(&[])),
                ),
                None => Cow::Owned(format!("ordinal{nth}").into_bytes()),
            }
        }
        LibraryOrdinal::SelfImage => Cow::Borrowed(b"self"),
        LibraryOrdinal::MainExecutable => Cow::Borrowed(b"main-executable"),
        LibraryOrdinal::FlatLookup => Cow::Borrowed(b"flat-namespace"),
        LibraryOrdinal::UnknownSpecial(n) => Cow::Owned(format!("ordinal{n}").into_bytes()),
    }
}

/// The stand-ins an app is eligible for, by the names in its own symbol table and by the hash of the
/// functions it has no name for. Sorted by address.
///
/// The builder writes this into the image, and the launcher asks the same question of an app it has
/// already converted: an image whose table is missing a name this host now has is one whose app would
/// run faster if it were converted again, and nothing else can tell. The two must give the same answer
/// or an app would be re-converted on every launch.
///
/// First of a repeated name wins, and of a repeated hash, so this and the Python's copy agree byte
/// for byte.
pub fn substitutions_in(mo: &MachO, names: &[StandinName], codes: &[StandinCode]) -> Vec<StandinEntry> {
    let mut recs: Vec<StandinEntry> = Vec::new();
    let mut seen: HashSet<&[u8]> = HashSet::new();
    for sym in &mo.symbols {
        if sym.is_stab() || sym.name.is_empty() || !sym.is_here() {
            continue;
        }
        if let Some(want) = names.iter().find(|want| want.symbol == sym.name)
            && seen.insert(sym.name)
        {
            recs.push(StandinEntry { addr: sym.pointer(), id: want.id });
        }
    }
    // And the ones with no name, found by the hash of their own bytes.
    //
    // This is what reaches the code that actually costs a frame: an app is stripped, its hot loops
    // are local symbols, and the name table above cannot see them. The function starts give the
    // boundaries -- a function runs from its own start to the next one -- and the hash over those
    // bytes is the whole of the claim.
    if !codes.is_empty() {
        // Copies of two lists the parse already holds, so no longer than the file let those be.
        let mut starts: Vec<u32> = mo.function_starts.iter().map(|f| f & !1).collect();
        starts.sort_unstable();
        starts.dedup();
        let mut thumb = mo.thumb_functions.clone();
        thumb.sort_unstable();
        let mut seen_code: HashSet<u64> = HashSet::new();
        for pair in starts.windows(2) {
            let &[start, next] = pair else { continue };
            let size = next - start;
            for want in codes.iter().filter(|want| want.size == size) {
                // The bytes, found through the segment that holds them. A function that straddles a
                // segment end, or one outside every segment, simply does not match -- a gap, not a
                // guess.
                let bytes = mo.segments.iter().filter(|seg| start >= seg.vmaddr).find_map(|seg| {
                    let off = u64::from(start - seg.vmaddr);
                    if off + u64::from(size) > u64::from(seg.filesize) {
                        return None;
                    }
                    let from = usize::try_from(u64::from(seg.fileoff) + off).ok()?;
                    mo.data.get(from..)?.get(..size as usize)
                });
                let Some(bytes) = bytes else { continue };
                if code_hash(bytes) != want.hash {
                    continue;
                }
                if seen_code.insert(want.hash) {
                    let is_thumb = thumb.binary_search(&start).is_ok();
                    recs.push(StandinEntry { addr: start | u32::from(is_thumb), id: want.id });
                }
                break;
            }
        }
    }
    // Stable, where the C++ sorts with std::sort: two stand-ins at one address keep the order they
    // were found in, which is what that sort does for the handful of entries there can be.
    recs.sort_by_key(|r| r.addr);
    recs
}

/// The span of guest addresses the image maps: from the lowest loadable segment's start to the highest
/// one's end. None when there is none. The header's vm_base and vm_size are this.
pub fn vm_span(mo: &MachO) -> Option<(u32, u32)> {
    let mut span: Option<(u32, u32)> = None;
    for s in mo.segments.iter().filter(|s| s.segname != b"__PAGEZERO" && s.vmsize != 0) {
        let end = s.vmaddr.wrapping_add(s.vmsize);
        span = Some(match span {
            None => (s.vmaddr, end),
            Some((base, top)) => (base.min(s.vmaddr), top.max(end)),
        });
    }
    span
}

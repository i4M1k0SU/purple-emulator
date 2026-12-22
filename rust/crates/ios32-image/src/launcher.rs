//! What the launcher asks of a binary it has already converted, each time it reads the catalog: the
//! same questions the build asked, answered without building anything.

use std::num::NonZeroU32;

use ios32_macho::{MH_MAGIC, MH_PREBOUND, MachO, Res};

use crate::writer::{StandinCode, StandinName, substitutions_in, vm_span};

/// How many stand-ins the binary is eligible for: what `substitutions_in` would list.
pub fn substitution_count_for(file: &[u8], names: &[StandinName], codes: &[StandinCode]) -> Res<u32> {
    let mo = MachO::parse(file)?;
    Ok(substitutions_in(&mo, names, codes).len() as u32)
}

/// What an image's header says of the executable it was built from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BuiltFrom {
    /// The low byte of the slice's subtype; none in an image from before the header said, which is
    /// of any slice.
    pub subtype: Option<NonZeroU32>,
    pub entry: u32,
    pub vm_base: u32,
    pub vm_size: u32,
}

/// Whether an image's header is of this executable: the slice the converter picks, its entry and the
/// span of its segments. None when the file says nothing either way -- it does not parse, or maps
/// nothing -- which the caller decides about.
pub fn image_header_is_of(header: &BuiltFrom, file: &[u8]) -> Option<bool> {
    let mo = MachO::parse(file).ok()?;
    let (base, end) = vm_span(&mo)?;
    if let Some(subtype) = header.subtype
        && subtype.get() != mo.cpusubtype & 0xFF
    {
        return Some(false);
    }
    Some(header.entry == mo.entry & !1 && header.vm_base == base && header.vm_size == end.wrapping_sub(base))
}

/// `MachO::prebinding_fixes` of a file, or the refusal of a file that does not parse.
///
/// Asked of every app whose image lacks the flag, which is nearly all of them, each time the catalog
/// is read -- so the headers are looked at first, and only a binary with a prebound slice is parsed.
/// Prebinding ended with the iPhone OS 3 era, so that is the old apps and none of the rest.
pub fn prebinding_fixes_for(file: &[u8]) -> Res<u32> {
    let word = |at: usize| file.get(at..)?.first_chunk::<4>().copied();
    let le32 = |at: usize| word(at).map(u32::from_le_bytes);
    let be32 = |at: usize| word(at).map(u32::from_be_bytes);
    let prebound =
        |at: usize| le32(at) == Some(MH_MAGIC) && le32(at + 24).is_some_and(|flags| flags & MH_PREBOUND != 0);
    let any = if be32(0) == Some(ios32_macho::FAT_MAGIC) && file.len() >= 8 {
        let count = be32(4).unwrap_or(0) as usize;
        (0..count)
            .take_while(|i| 8 + (i + 1) * 20 <= file.len())
            .any(|i| be32(8 + i * 20 + 8).is_some_and(|offset| prebound(offset as usize)))
    } else {
        prebound(0)
    };
    if !any {
        return Ok(0);
    }
    MachO::parse(file)?.prebinding_fixes()
}

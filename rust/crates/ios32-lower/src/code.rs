//! What a build makes of a binary's code: the code map, the record of every address it recorded,
//! and the pc map that says where each record is. The file it is laid out in is the C++'s
//! (`core/src/lower/image.cpp`).

use ios32_ir::{NO_RECORD, Record};
use ios32_macho::MachO;

use crate::Mutation;
use crate::map::{self, Bits, CodeMap, Decoders, Progress, Reader, Refusal, Stage};

/// The condition byte's top bit: a record the sweep found and control flow did not, which the
/// interpreter names the first time it runs one.
const COND_UNVERIFIED: u8 = 0x80;

/// How often the pass says how far it has got, in records.
const TICK: usize = 8192;

/// A binary's code, made.
pub struct LoweredCode {
    pub map: CodeMap,
    /// The records in address order.
    pub records: Vec<Record>,
    /// The record of each halfword of the map's span, or `NO_RECORD`.
    pub pcmap: Vec<u32>,
}

/// The code map of `mo` and the records made of it. `mutation` is a fault the lowering commits,
/// for `m32run --lower-diff --mutate`.
pub fn lower_code(
    mo: &MachO<'_>,
    mut progress: Option<&mut dyn Progress>,
    mutation: Mutation,
) -> Result<LoweredCode, Refusal> {
    let decoders = Decoders::open().map_err(Refusal::Decoder)?;
    let map = map::build(mo, &decoders, progress.as_mut().map(|told| &mut **told as &mut dyn Progress), mutation)?;
    let (records, pcmap) = records(&map, &Reader::new(mo, &decoders), progress, mutation)?;
    Ok(LoweredCode { map, records, pcmap })
}

/// The second pass: every address the map recorded decoded again -- the walk's own decodes are
/// gone by now on purpose, since capstone keeps 2,112 bytes for each and a large app has millions
/// -- and lowered, in address order. The pc map is dense over the span at
/// halfword granularity, so the record of a guest address is one shift and one load away, and
/// the two come out of the one walk.
fn records(
    map: &CodeMap,
    reader: &Reader<'_, '_>,
    mut progress: Option<&mut dyn Progress>,
    mutation: Mutation,
) -> Result<(Vec<Record>, Vec<u32>), Refusal> {
    let lo = map.lo();
    let slots = (map.hi().wrapping_sub(lo) >> 1).wrapping_add(1);
    let mut pcmap = Vec::new();
    pcmap.try_reserve_exact(slots as usize)?;
    pcmap.resize(slots as usize, NO_RECORD);
    // A record control flow reached always wins its slot, and a swept one never displaces it. The
    // two only meet where a constant pool put a record on an odd address.
    let mut verified = Bits::new(0, u64::from(slots))?;
    let total = map.stats().instructions;
    let mut records = Vec::new();
    records.try_reserve_exact(total as usize)?;
    let mut next_tick = 0;
    for addr in map.addresses() {
        let slot = addr.wrapping_sub(lo) >> 1;
        let swept = map.is_unverified(addr);
        if swept && verified.test(slot) && mutation != Mutation::SweepWinsSlot {
            continue;
        }
        if !swept {
            verified.set(slot);
        }
        // Every address in the map was decoded to get there, and this asks for that decode back,
        // so a miss is the two disagreeing and nothing about the app. A record claiming the
        // instruction is something it is not would be worse than stopping.
        let mut record = map.lowered(reader, addr, mutation).ok_or(Refusal::WillNotDecode(addr))?;
        if swept {
            record.cond |= COND_UNVERIFIED;
        }
        if let Some(at) = pcmap.get_mut(slot as usize) {
            *at = records.len() as u32;
        }
        records.try_reserve(1)?;
        records.push(record);
        // A stage of its own in the progress: a second pass over every instruction, after the
        // walk's fraction has reached one.
        if let Some(progress) = progress.as_deref_mut()
            && records.len() >= next_tick
        {
            next_tick = records.len().saturating_add(TICK);
            let done = records.len() as f32 / total.max(1) as f32;
            progress.update(Stage::Lowering, if done < 1.0 { done } else { 1.0 });
        }
    }
    Ok((records, pcmap))
}

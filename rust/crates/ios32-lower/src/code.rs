//! What a build makes of a binary's code: the code map, the record of every address it recorded,
//! and the pc map that says where each record is. The file it is laid out in is the C++'s
//! (`core/src/lower/image.cpp`).

use std::num::NonZeroUsize;
use std::ops::Range;
use std::thread;

use ios32_ir::{NO_RECORD, Record};
use ios32_macho::MachO;

use crate::Mutation;
use crate::map::{self, Bits, CodeMap, Decoders, Progress, Reader, Refusal, Stage};

/// The condition byte's top bit: a record the sweep found and control flow did not, which the
/// interpreter names the first time it runs one.
const COND_UNVERIFIED: u8 = 0x80;

/// How often the pass says how far it has got, in records.
const TICK: usize = 8192;

/// The most threads the second pass is cut among, and the fewest instructions worth one, as a
/// power of two.
const MOST_SHARES: usize = 4;
const LEAST_SHARE_BITS: u32 = 15;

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
    let cores = thread::available_parallelism().map_or(1, NonZeroUsize::get);
    let worth = (map.stats().instructions >> LEAST_SHARE_BITS).saturating_add(1) as usize;
    let shares = cores.min(MOST_SHARES).min(worth);
    let (records, pcmap) = records(&map, mo, &decoders, shares, progress, mutation)?;
    Ok(LoweredCode { map, records, pcmap })
}

/// The second pass: every address the map recorded decoded again -- the walk's own decodes are
/// gone by now on purpose, since capstone keeps 2,112 bytes for each and a large app has millions
/// -- and lowered, in address order. The pc map is dense over the span at
/// halfword granularity, so the record of a guest address is one shift and one load away, and
/// the two come out of the one walk.
///
/// No record depends on another but for its number, so the map is cut into `shares` of as many
/// instructions each, one to a thread, and what comes out is what a single share makes. The first
/// is this thread's, which says for all of them how far it has got.
pub(crate) fn records(
    map: &CodeMap,
    mo: &MachO<'_>,
    decoders: &Decoders,
    shares: usize,
    progress: Option<&mut dyn Progress>,
    mutation: Mutation,
) -> Result<(Vec<Record>, Vec<u32>), Refusal> {
    let slots = (map.hi().wrapping_sub(map.lo()) >> 1).wrapping_add(1);
    let mut pcmap = Vec::new();
    pcmap.try_reserve_exact(slots as usize)?;
    pcmap.resize(slots as usize, NO_RECORD);
    let total = map.stats().instructions as usize;
    let mut records = Vec::new();
    records.try_reserve_exact(total)?;

    let mut parts = Vec::new();
    let mut rest = pcmap.as_mut_slice();
    for span in map.cut(shares) {
        let (slots, after) = rest.split_at_mut(rest.len().min((span.end.wrapping_sub(span.start) >> 1) as usize));
        rest = after;
        parts.push((span, slots));
    }
    let mut parts = parts.into_iter();
    thread::scope(|scope| {
        let mine = parts.next();
        let theirs: Vec<_> = parts
            .map(|(span, slots)| {
                scope.spawn(move || {
                    let decoders = Decoders::open().map_err(Refusal::Decoder)?;
                    let mut records = Vec::new();
                    share(map, &Reader::new(mo, &decoders), span, slots, &mut records, None, mutation)?;
                    Ok::<_, Refusal>((records, slots))
                })
            })
            .collect();
        if let Some((span, slots)) = mine {
            let told = progress.map(|progress| (progress, total.div_ceil(shares.max(1))));
            share(map, &Reader::new(mo, decoders), span, slots, &mut records, told, mutation)?;
        }
        for one in theirs {
            let (more, slots) = one.join().unwrap_or_else(|panic| std::panic::resume_unwind(panic))?;
            let before = records.len() as u32;
            for at in slots.iter_mut().filter(|at| **at != NO_RECORD) {
                *at = at.wrapping_add(before);
            }
            records.try_reserve(more.len())?;
            records.extend_from_slice(&more);
        }
        Ok::<_, Refusal>(())
    })?;
    Ok((records, pcmap))
}

/// The records of the addresses in `span`, put after those in `records`, and where each is in
/// `slots`, which are the span's.
fn share(
    map: &CodeMap,
    reader: &Reader<'_, '_>,
    span: Range<u32>,
    slots: &mut [u32],
    records: &mut Vec<Record>,
    mut progress: Option<(&mut dyn Progress, usize)>,
    mutation: Mutation,
) -> Result<(), Refusal> {
    // A record control flow reached always wins its slot, and a swept one never displaces it. The
    // two only meet where a constant pool put a record on an odd address.
    let mut verified = Bits::new(0, slots.len() as u64)?;
    let mut next_tick = 0;
    for addr in map.addresses_in(span.clone()) {
        let slot = addr.wrapping_sub(span.start) >> 1;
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
        if let Some(at) = slots.get_mut(slot as usize) {
            *at = records.len() as u32;
        }
        records.try_reserve(1)?;
        records.push(record);
        // A stage of its own in the progress: a second pass over every instruction, after the
        // walk's fraction has reached one.
        if let Some((progress, total)) = progress.as_mut()
            && records.len() >= next_tick
        {
            next_tick = records.len().saturating_add(TICK);
            let done = records.len() as f32 / (*total).max(1) as f32;
            progress.update(Stage::Lowering, if done < 1.0 { done } else { 1.0 });
        }
    }
    Ok(())
}

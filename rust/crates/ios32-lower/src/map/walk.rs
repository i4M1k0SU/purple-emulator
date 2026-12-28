//! The walk: a recursive descent from every seed, which follows what control flow names and takes
//! what it reaches for code. `_build` and `_descend` of the reference.

use std::collections::BTreeMap;

use super::seeds::{self, Function, SwitchHelper};
use super::{Bits, CodeMap, ItCover, Progress, Reader, Refusal, Stage};
use crate::Mutation;
use crate::capstone::{ConditionCode, Detail, Held, Instruction, InstructionId, Mode, OperandKind, Reg};

/// Somewhere to go on from, in a set.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Work {
    pub addr: u32,
    pub set: Mode,
}

/// Literal pools are named by loads up to a page away, so the window that records them reaches
/// past the executable range at both ends.
const LITERAL_SLACK: u32 = 8192;

/// How often the walk says how far it has got, in records.
const TICK: u32 = 8192;

/// The detail of an instruction, or none for capstone's filler, which has no operands and no
/// condition.
pub(super) fn detail<'r>(instruction: &Instruction<'r>) -> Detail<'r> {
    instruction.detail.unwrap_or(Detail::NONE)
}

/// The mnemonic up to the size suffix capstone appends, which is where the reference splits it:
/// `ldr.w` and `ldr` are one instruction as far as the walk is concerned.
pub(super) fn stem<'t>(instruction: &Instruction<'t>) -> &'t [u8] {
    let mnemonic = instruction.mnemonic();
    mnemonic.split(|&b| b == b'.').next().unwrap_or(mnemonic)
}

/// The stem with the condition the printer appends taken off. This is what tells `add` from
/// `adds`: the S-bit form has the plain one's instruction number, so the number alone would let
/// `adds pc, ...` into the jump-table idiom that only ever appears without it.
pub(super) fn base_is(instruction: &Instruction<'_>, want: &[u8]) -> bool {
    const CONDITIONS: [&[u8; 2]; 16] = [
        b"eq", b"ne", b"cs", b"hs", b"cc", b"lo", b"mi", b"pl", b"vs", b"vc", b"hi", b"ls", b"ge", b"lt", b"gt", b"le",
    ];
    let stem = stem(instruction);
    let base = match stem.split_last_chunk::<2>() {
        Some((head, tail)) if !head.is_empty() && CONDITIONS.contains(&tail) => head,
        Some(_) | None => stem,
    };
    base == want
}

/// Whether an instruction runs whatever the flags are.
pub(super) fn unconditional(instruction: &Instruction<'_>) -> bool {
    matches!(detail(instruction).cc, ConditionCode::INVALID | ConditionCode::AL)
}

/// The conditions a switch's bounds check branches on.
pub(super) fn guards(cc: ConditionCode) -> bool {
    matches!(cc, ConditionCode::HI | ConditionCode::HS | ConditionCode::LS | ConditionCode::LO)
}

/// Whether control does not go on past an instruction that runs.
fn ends_flow(id: InstructionId) -> bool {
    matches!(
        id,
        InstructionId::B
            | InstructionId::BX
            | InstructionId::BXJ
            | InstructionId::UDF
            | InstructionId::TRAP
            | InstructionId::TBB
            | InstructionId::TBH
    )
}

pub(super) fn op_str_starts_with_pc(instruction: &Instruction<'_>) -> bool {
    instruction.op_str().starts_with(b"pc,")
}

/// The instructions that write their first operand, which with pc there are branches: `mov pc,
/// r12`, `add pc, r12, #1`, `ldr pc, [sp], #4`. In ARM each changes the instruction set by the
/// address's bit 0 (in Thumb the load does), so what follows one is no more the same set's code
/// than what follows a `bx`. `_WRITE_FIRST` of the reference.
const WRITE_FIRST: [&[u8]; 18] = [
    b"mov", b"mvn", b"add", b"adc", b"sub", b"sbc", b"rsb", b"rsc", b"and", b"orr", b"eor", b"bic", b"lsl", b"lsr",
    b"asr", b"ror", b"rrx", b"ldr",
];

/// Whether an instruction writes pc as its first operand: a branch, by data processing or a load.
fn writes_pc(instruction: &Instruction<'_>) -> bool {
    op_str_starts_with_pc(instruction) && WRITE_FIRST.iter().any(|base| base_is(instruction, base))
}

fn op_str_names_pc(instruction: &Instruction<'_>) -> bool {
    instruction.op_str().windows(2).any(|w| w == b"pc")
}

/// Whether an instruction that runs is one control does not come back from: a branch, a return or
/// a write to pc. `_leaves` of the reference.
pub(super) fn leaves(instruction: &Instruction<'_>) -> bool {
    let returns = matches!(instruction.id, InstructionId::POP | InstructionId::LDM) && op_str_names_pc(instruction);
    ends_flow(instruction.id) || returns || writes_pc(instruction)
}

/// The immediate operand at `at`, as an address.
pub(super) fn target(instruction: &Instruction<'_>, at: usize) -> Option<u32> {
    detail(instruction).operands.get(at).and_then(|op| op.as_imm()).map(i32::cast_unsigned)
}

/// The state of a walk: the map it is making, and what it knows that the map does not keep.
pub(super) struct Walk<'m, 'd, 'p> {
    pub reader: Reader<'m, 'd>,
    pub map: CodeMap,
    /// The functions, sorted, each with the span up to the next.
    pub functions: Vec<Function>,
    /// Whether `functions` is every function there is, each with its set, as LC_FUNCTION_STARTS
    /// is by construction. See `descend`.
    starts_complete: bool,
    /// The functions and then the stubs.
    seeds: Vec<Function>,
    pub switch_helpers: BTreeMap<u32, SwitchHelper>,
    /// Data-in-code entries by where they start, for a tbb/tbh table whose length the linker did
    /// record.
    pub dice_by_start: BTreeMap<u32, u16>,
    pub known_starts: Bits,
    pub arm_seeds: Bits,
    pub dice: Bits,
    pub table_bytes: Bits,
    /// Words a pc-relative load names, and which of them a Thumb load named -- the only witness
    /// to the set of the code a constant pool sits in. Wider than the executable range, because a
    /// load at the end of __text reaches a page past it.
    pub literal: Bits,
    literal_thumb: Bits,
    /// Words a load the sweep decoded names. Kept apart from `literal` because a swept load is a
    /// guess and `literal` steers the descent; this only stops the sweep reading such a word as an
    /// `it`. See `sweep_unreached`.
    pub swept_literal: Bits,
    /// Addresses a walked `adr` takes, in the literals' window: data, where a pool's exit would
    /// otherwise be taken for code. See `pool_exits`.
    adr_named: Bits,
    pub work: Vec<Work>,
    /// Literals awaiting a pool exit.
    pending: Vec<Work>,
    /// Spans holding the arms of a switch whose table is not in the image.
    pub arm_spans: Vec<(u32, u32)>,
    /// While a walk from the sweep's own evidence is running: the descent may take back the
    /// sweep's records in the other set, and what it records is still unverified.
    pub over_sweep: bool,
    progress: Option<&'p mut dyn Progress>,
    text_bytes: u32,
    next_tick: u32,
    /// A fault to commit, for `m32run --lower-diff --mutate`.
    pub mutation: Mutation,
}

impl<'m, 'd, 'p> Walk<'m, 'd, 'p> {
    /// Everything the walk knows before it decodes anything. `CodeMap` of the C++.
    pub fn new(
        reader: Reader<'m, 'd>,
        progress: Option<&'p mut dyn Progress>,
        mutation: Mutation,
    ) -> Result<Self, Refusal> {
        let mo = reader.mo;
        let (lo, hi) = seeds::executable_range(mo);
        let functions = seeds::functions(mo)?;
        let starts_complete = mo.function_starts_source == ios32_macho::StartsSource::FunctionStarts;
        let mut seeds = functions.clone();
        seeds.extend(seeds::stubs(mo)?);
        let switch_helpers = seeds::switch_helpers(mo, mutation != Mutation::HelperByName)?;

        let text_segment = mo.segment(b"__TEXT").map(|seg| seg.vmaddr);
        let mut dice_by_start = BTreeMap::new();
        if let Some(vmaddr) = text_segment {
            for d in &mo.dice {
                dice_by_start.insert(vmaddr.wrapping_add(d.offset), d.length);
            }
        }

        let span = u64::from(hi.wrapping_sub(lo));
        let map = CodeMap::new(lo, hi)?;
        let lit_lo = lo.saturating_sub(LITERAL_SLACK);
        let lit_len = u64::from(hi).wrapping_add(u64::from(LITERAL_SLACK)).wrapping_sub(u64::from(lit_lo));
        let mut walk = Walk {
            reader,
            map,
            functions,
            starts_complete,
            seeds,
            switch_helpers,
            dice_by_start,
            known_starts: Bits::new(lo, span)?,
            arm_seeds: Bits::new(lo, span)?,
            dice: Bits::new(lo, span)?,
            table_bytes: Bits::new(lo, span)?,
            literal: Bits::new(lit_lo, lit_len)?,
            literal_thumb: Bits::new(lit_lo, lit_len)?,
            swept_literal: Bits::new(lit_lo, lit_len)?,
            adr_named: Bits::new(lit_lo, lit_len)?,
            work: Vec::new(),
            pending: Vec::new(),
            arm_spans: Vec::new(),
            over_sweep: false,
            progress,
            text_bytes: 0,
            next_tick: 0,
            mutation,
        };
        if let Some(vmaddr) = text_segment {
            for d in &mo.dice {
                walk.dice.set_range(vmaddr.wrapping_add(d.offset), u32::from(d.length));
            }
        }
        for f in &walk.seeds {
            walk.known_starts.set(f.addr);
        }
        Ok(walk)
    }

    pub fn into_map(self) -> CodeMap {
        self.map
    }

    /// The function an address falls in, by the starts: the last that starts at or below it.
    pub fn function_at(&self, addr: u32) -> Option<&Function> {
        let after = self.functions.partition_point(|f| f.addr <= addr);
        after.checked_sub(1).and_then(|at| self.functions.get(at))
    }

    /// What was recorded at an address, decoded again. See `CodeMap::recorded`.
    pub fn recorded(&self, addr: u32) -> Option<Held<'d>> {
        self.map.recorded(&self.reader, addr)
    }

    pub fn decode_one(&self, addr: u32, set: Mode, undefined: bool) -> Option<Held<'d>> {
        self.reader.decode_one(&self.map.it_cover, addr, set, undefined)
    }

    pub fn it_cover(&mut self) -> &mut ItCover {
        &mut self.map.it_cover
    }

    pub fn record(&mut self, addr: u32, set: Mode, size: u32) {
        self.map.record(addr, set, size, self.over_sweep);
    }

    /// Says how far the walk has got: the bytes it has covered, of __text's.
    pub fn tick(&mut self) {
        self.next_tick = self.map.stats.instructions.wrapping_add(TICK);
        let (Some(progress), true) = (self.progress.as_deref_mut(), self.text_bytes != 0) else { return };
        let done = self.map.stats.code_bytes as f32 / self.text_bytes as f32;
        progress.update(Stage::Disassembling, if done < 1.0 { done } else { 1.0 });
    }

    pub fn tick_if_due(&mut self) {
        if self.map.stats.instructions >= self.next_tick {
            self.tick();
        }
    }

    /// The descent, then the sweep of whatever it could not reach. Pool exits and switch arms are
    /// settled between drains of the work, never during one, so the run of constants a stub sits
    /// behind is measured against everything the walk knows and not against whatever it happened
    /// to have read when the address came off the stack. `_build` of the reference.
    pub fn build(&mut self) -> Result<(), Refusal> {
        if let Some(text) = self.reader.mo.section(b"__TEXT", b"__text") {
            self.text_bytes = text.size;
        }
        self.tick();
        if self.map.hi == self.map.lo {
            return Ok(());
        }
        self.work.clear();
        self.work.extend(self.seeds.iter().map(|f| Work { addr: f.addr, set: f.set }));
        // And the entry point last, so that it comes off the stack first: a byte already covered
        // keeps the set it was first decoded in, and the entry's own set is the one this side
        // should be wrong about last. Pushed again where it is already a seed, it costs one pop
        // that finds its own work done.
        let entry = self.reader.mo.entry;
        if entry != 0 && (self.map.lo..self.map.hi).contains(&(entry & !1)) {
            self.work.push(Work { addr: entry & !1, set: Mode::of(entry & 1 != 0) });
        }
        while !self.work.is_empty() {
            self.descend();
            self.pool_exits();
            self.jump_table_arms();
        }
        self.map.stats.verified = self.map.stats.instructions;
        let verified_bytes = self.map.stats.code_bytes;
        self.sweep_unreached();
        // Coverage is measured against what control flow reached, so the sweep's bytes do not
        // count towards it.
        self.map.stats.code_bytes = verified_bytes;
        Ok(())
    }

    /// Takes work off the stack until there is none: `_descend` of the reference.
    pub fn descend(&mut self) {
        let mut targets = Vec::new();
        while let Some(Work { addr, set }) = self.work.pop() {
            if !(self.map.lo..self.map.hi).contains(&addr) {
                continue;
            }
            // Never inside a listed function of the other set: no branch that names its target in
            // its encoding gets there, so a walk that does is decoding data.
            if self.starts_complete
                && self.mutation != Mutation::StartsIgnored
                && let Some(f) = self.function_at(addr)
                && addr < f.end
                && f.set != set
            {
                continue;
            }
            if self.map.is_code(addr) {
                // A walk from the sweep's own evidence may take back what the sweep guessed in the
                // other set, and never what control flow reached. See `arm_entries_from_sweep`.
                if self.over_sweep && self.map.is_unverified(addr) && self.map.set_at(addr) != set {
                    self.map.unrecord(addr);
                } else {
                    if self.map.set_at(addr) != set {
                        self.map.stats.mode_conflicts = self.map.stats.mode_conflicts.wrapping_add(1);
                    }
                    continue;
                }
            }
            if self.dice.test(addr) || self.table_bytes.test(addr) {
                continue;
            }
            // A constant a pc-relative load in this same walk has named is data, whatever it
            // decodes as. Stepping over it keeps the descent alive across the pool, which is the
            // difference between covering Mono's trampoline table and stopping at the first entry
            // whose constant does not decode. A known function start is left to its own seed: it
            // carries the set the pool cannot say.
            if self.literal.test(addr) {
                let mut past = addr;
                while self.literal.test(past) {
                    past = past.wrapping_add(4);
                }
                if !self.known_starts.test(past) {
                    self.work.push(Work { addr: past, set });
                }
                continue;
            }
            let Some(held) = self.decode_one(addr, set, true) else { continue };
            // An encoding capstone will not name is still code: something branched to this address
            // or fell into it. ARM's undefined space is where a compiler puts a trap.
            if held.instruction().id == InstructionId::UNNAMED {
                self.record(addr, set, u32::from(held.instruction().size));
                self.map.stats.undefined = self.map.stats.undefined.wrapping_add(1);
                continue;
            }
            self.note_literal(&held.instruction(), set);
            self.note_adr(&held.instruction(), set);

            // An IT block is decoded as a unit, and every instruction in it noted rather than
            // recorded: recorded now, the "already seen" test above would skip them and their own
            // branch targets would never be followed -- which is how a `ble` inside an IT block
            // lost the block it jumps to. A lone `it`, with nothing decodable behind it, is recorded
            // as itself below. (The C++ decoded it again first, because the block took the slot
            // its decode was in; the cover has not changed since, so that decode is this one.)
            if set == Mode::Thumb
                && held.instruction().id == InstructionId::IT
                && let Some((block, n)) = self.reader.it_block(addr)
                && n > 1
            {
                self.map.stats.it_blocks = self.map.stats.it_blocks.wrapping_add(1);
                if self.mutation != Mutation::ItCoverLost {
                    for instruction in block.iter().take(n).skip(1) {
                        self.it_cover().cover(instruction.address as u32, addr);
                    }
                }
                let size = block.get(0).map_or(0, |it| u32::from(it.size));
                self.record(addr, Mode::Thumb, size);
                self.work.push(Work { addr: addr.wrapping_add(size), set: Mode::Thumb });
                continue;
            }
            let instruction = held.instruction();
            let size = u32::from(instruction.size);
            self.record(addr, set, size);
            self.tick_if_due();
            let unconditional = unconditional(&instruction);

            // Direct branch targets stay inside this traversal; calls do not, because every call
            // target is already a seed. cbz and cbnz name the register first and the target
            // second, unlike every other branch.
            match instruction.id {
                InstructionId::CBZ | InstructionId::CBNZ => {
                    if let Some(to) = target(&instruction, 1) {
                        self.work.push(Work { addr: to & !1, set });
                    }
                }
                InstructionId::B | InstructionId::BL | InstructionId::BLX => {
                    if let Some(to) = target(&instruction, 0).map(|to| to & !1) {
                        if instruction.id == InstructionId::B {
                            self.work.push(Work { addr: to, set });
                        } else if let Some(&helper) = self.switch_helpers.get(&to) {
                            targets.clear();
                            self.switch_helper_targets(&instruction, helper, &mut targets);
                            self.work.extend(targets.iter().map(|&t| Work { addr: t, set }));
                            // The helper reaches its table through lr, so control never comes
                            // back to the instruction after the call.
                            continue;
                        } else if !self.known_starts.test(to) {
                            // A call to something the function starts never listed: a symbol
                            // stub or a compiler-made thunk. blx changes the set as well.
                            let to_set = if instruction.id == InstructionId::BLX { set.other() } else { set };
                            self.work.push(Work { addr: to, set: to_set });
                        }
                    }
                }
                _ => {}
            }

            // A call through a register a literal loaded just before it names its target as
            // plainly as a `bl` does. See `literal_call_target`.
            if set == Mode::Arm
                && let Some(to) = self.literal_call_target(&instruction)
                && !self.known_starts.test(to.addr)
            {
                self.work.push(to);
            }
            if matches!(instruction.id, InstructionId::TBB | InstructionId::TBH) {
                targets.clear();
                self.table_targets(&instruction, instruction.id == InstructionId::TBB, &mut targets);
                self.work.extend(targets.iter().map(|&t| Work { addr: t, set }));
            } else if instruction.id == InstructionId::ADD
                && set == Mode::Arm
                && base_is(&instruction, b"add")
                && op_str_starts_with_pc(&instruction)
            {
                targets.clear();
                self.arm_table_targets(&instruction, &mut targets);
                self.work.extend(targets.iter().map(|&t| Work { addr: t, set: Mode::Arm }));
            } else if instruction.id == InstructionId::MOV
                && set == Mode::Thumb
                && unconditional
                && instruction.size == 2
                && base_is(&instruction, b"mov")
            {
                // A table of branches is the whole of where this goes, and what lies between it
                // and the table is padding.
                targets.clear();
                self.branch_table_targets(&instruction, &mut targets);
                if !targets.is_empty() {
                    self.work.extend(targets.iter().map(|&t| Work { addr: t, set: Mode::Thumb }));
                    continue;
                }
            }

            // A switch dispatched through a table the image does not hold branches, and the arms
            // are picked up from the span it runs over rather than from here; walking on as though
            // control fell out of it would find the first arm and call the rest data.
            if instruction.id == InstructionId::MOV
                && set == Mode::Arm
                && unconditional
                && base_is(&instruction, b"mov")
                && op_str_starts_with_pc(&instruction)
                && self.note_absent_table(&instruction)
            {
                continue;
            }

            // On to the next instruction, unless this is one control does not come back from. A
            // conditional `bx lr` still falls through on the other path. A write to pc is a branch:
            // the devprobe's `mov pc, r12` and `add pc, r12, #1` into Thumb, and Thumb's `ldr pc,
            // [sp], #4` into ARM, had the bytes after them walked in the branch's own set, and the
            // code of the other set there read as this one's -- which the branch then arrived at by
            // its address's bit 0 and could not take over, being no function
            // (Interpreter::lowerOnDemand). `mov lr, pc` in front makes it a call.
            if leaves(&instruction) && unconditional && !self.is_register_call(&instruction, set) {
                continue;
            }
            self.work.push(Work { addr: addr.wrapping_add(size), set });
        }
    }

    /// Every word a pc-relative load reads: `literal_targets` of the reference. The pc reads eight
    /// ahead in ARM and four in Thumb, and a literal load aligns it down -- which only ever moves a
    /// Thumb address.
    pub fn literal_words<'i>(&self, instruction: &Instruction<'i>, set: Mode) -> impl Iterator<Item = u32> + use<'i> {
        let operands = detail(instruction).operands;
        let words = match instruction.id {
            InstructionId::LDR => 1,
            InstructionId::LDRD => 2,
            // A double is two words, and the register's name is what says which it is.
            InstructionId::VLDR => {
                let double = operands
                    .get(0)
                    .and_then(|first| first.as_reg())
                    .is_some_and(|reg| self.reader.reg_name(reg).is_some_and(|name| name.first() == Some(&b'd')));
                if double { 2 } else { 1 }
            }
            _ => 0,
        };
        // Any other instruction names no word, and its operands are not read.
        let loads = if words == 0 { Detail::NONE.operands } else { operands };
        let pc = (instruction.address as u32).wrapping_add(set.pc_ahead()) & !3;
        loads
            .iter()
            .filter_map(|op| match op.kind {
                OperandKind::Mem(mem) if mem.index.is_none() && mem.base == Reg::PC => Some(mem.disp),
                OperandKind::Mem(_)
                | OperandKind::Invalid { .. }
                | OperandKind::Reg(_)
                | OperandKind::Imm(_)
                | OperandKind::Fp(_)
                | OperandKind::CImm(_)
                | OperandKind::PImm(_)
                | OperandKind::SetEnd(_)
                | OperandKind::SysReg(_)
                | OperandKind::Unknown { .. } => None,
            })
            .flat_map(move |disp| {
                [0u32, 4].into_iter().take(words).map(move |w| pc.wrapping_add(disp.cast_unsigned()).wrapping_add(w))
            })
    }

    /// The load is the only witness a constant pool has: nothing about a word says whether it is a
    /// constant or an instruction, and the linker leaves no data-in-code entry for a pool inside a
    /// prebuilt object. `_note_literal` of the reference.
    fn note_literal(&mut self, instruction: &Instruction<'_>, set: Mode) {
        for word in self.literal_words(instruction, set) {
            if self.literal.test(word) {
                continue;
            }
            if self.mutation != Mutation::LiteralUnmarked {
                self.literal.set(word);
            }
            if set == Mode::Thumb {
                self.literal_thumb.set(word);
            }
            self.pending.push(Work { addr: word, set });
            self.map.stats.literal_words = self.map.stats.literal_words.wrapping_add(1);
        }
    }

    /// Records the address an `adr` -- `add` or `sub rX, pc, #imm` -- takes: `_note_adr` of the
    /// reference. What a function takes the address of beside its own code is data, a string or a
    /// table behind the literal pool. Read off the encoding, which says the same thing to both
    /// builders whatever the disassembler calls the instruction. Not into lr or pc, which is how
    /// ARM code writes a return address and a branch.
    fn note_adr(&mut self, instruction: &Instruction<'_>, set: Mode) {
        if self.mutation == Mutation::AdrUnnoted {
            return;
        }
        let at = instruction.address as u32;
        let mut raw = [0u8; 4];
        let Some(bytes) = raw.get_mut(..usize::from(instruction.size)) else { return };
        if self.reader.mo.read(at, bytes).is_err() {
            return;
        }
        let half =
            |i: usize| raw.get(i..).and_then(|h| h.first_chunk::<2>()).map_or(0, |&h| u32::from(u16::from_le_bytes(h)));
        let (rd, imm, base, down) = match (set, instruction.size) {
            (Mode::Arm, _) => {
                let word = u32::from_le_bytes(raw);
                let form = word & 0x0FFF_0000;
                if word >> 28 == 0xF || (form != 0x028F_0000 && form != 0x024F_0000) {
                    return;
                }
                let rotate = ((word >> 8) & 0xF) << 1;
                ((word >> 12) & 0xF, (word & 0xFF).rotate_right(rotate), at.wrapping_add(8), form == 0x024F_0000)
            }
            (Mode::Thumb, 2) => {
                let hw = half(0);
                if hw & 0xF800 != 0xA000 {
                    return;
                }
                ((hw >> 8) & 7, (hw & 0xFF) << 2, at.wrapping_add(4) & !3, false)
            }
            (Mode::Thumb, _) => {
                let (hw1, hw2) = (half(0), half(2));
                // addw and subw with the pc for a base: 0xF20F and 0xF2AF, and bit 10.
                let form = hw1 & 0xFBFF;
                if (form != 0xF20F && form != 0xF2AF) || hw2 & 0x8000 != 0 {
                    return;
                }
                let imm = ((hw1 >> 10) & 1) << 11 | ((hw2 >> 12) & 7) << 8 | (hw2 & 0xFF);
                ((hw2 >> 8) & 0xF, imm, at.wrapping_add(4) & !3, form == 0xF2AF)
            }
        };
        if rd >= 14 {
            return;
        }
        self.adr_named.set(if down { base.wrapping_sub(imm) } else { base.wrapping_add(imm) });
    }

    /// A pool is only ever emitted between instructions, so the word past its last constant is
    /// code -- and often the only witness to it: Mono's interface thunks are laid out stub, pool,
    /// stub, pool for a whole page, entered only through a computed branch, and no stub names the
    /// one behind it. `_pool_exits` of the reference.
    fn pool_exits(&mut self) {
        let pending = std::mem::take(&mut self.pending);
        for Work { addr, set } in pending {
            let end = addr.wrapping_add(4);
            // A later constant ends this pool, not this one.
            if self.literal.test(end) {
                continue;
            }
            if self.map.is_code(end) || self.known_starts.test(end) {
                continue;
            }
            // Nor where the function takes the address of what follows: an `adr` names data. ARM's
            // compiler puts a function's strings straight behind its literal pool, and read as
            // Thumb a guest's "rb", "wb", "read", "write" branched all over the ARM around them.
            if self.adr_named.test(end) {
                continue;
            }
            // And only where the word decodes in the pool's set: the set is a guess about what
            // follows, and one that does not decode is the guess failing.
            if self.mutation != Mutation::PoolExitUndecoded && self.decode_one(end, set, false).is_none() {
                continue;
            }
            self.work.push(Work { addr: end, set });
        }
    }
}

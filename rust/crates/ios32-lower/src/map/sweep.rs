//! The sweep, and what the walk takes from it afterwards.
//!
//! What the descent left is nearly all constant pools, which decode as nonsense and are never
//! run. The sweep is there so that no address inside a function is left without a record: a jump
//! table nothing offline could resolve lands on a decode and not on a hole. Everything it adds is
//! marked, and the interpreter names each such address the first time it runs one -- which is how
//! the holes worth closing get found. Then the walk descends again from the few shapes in the
//! sweep's code that data does not take, and last gives up the IT blocks it read out of
//! constants.

use super::seeds;
use super::walk::{Walk, Work, detail, leaves, op_str_starts_with_pc, target, unconditional};
use crate::Mutation;
use crate::capstone::{Instruction, InstructionId, Mode, Reg};

/// How many instructions a Thumb entry may run before its push or its return.
const THUMB_ENTRY_WINDOW: usize = 4;

/// Whether an instruction is a `push` that saves the return address: `_pushes_lr` of the
/// reference.
fn pushes_lr(instruction: &Instruction<'_>) -> bool {
    instruction.id == InstructionId::PUSH && saves_lr(instruction)
}

fn saves_lr(instruction: &Instruction<'_>) -> bool {
    detail(instruction).operands.iter().any(|op| op.as_reg() == Some(Reg::LR))
}

/// Whether an address is in one of the spans.
fn within(spans: &[(u32, u32)], addr: u32) -> bool {
    spans.iter().any(|&(lo, hi)| (lo..hi).contains(&addr))
}

impl Walk<'_, '_, '_> {
    /// `sweep_unreached` of the reference: every function's span stepped through a word at a
    /// time in ARM and a halfword in Thumb -- never a byte, since the pc map is indexed by the
    /// halfword and a record at an odd address would shadow the instruction before it -- with
    /// everything not yet code decoded and recorded as the sweep's.
    pub fn sweep_unreached(&mut self) {
        // By index, a copy of one function at a time: the sweep asks `function_at` of the list as it
        // goes, so it is neither taken out of the walk nor copied whole for each image.
        for at in 0..self.functions.len() {
            let Some(&f) = self.functions.get(at) else { break };
            let step = f.set.step();
            let mut addr = f.addr;
            while addr < f.end {
                if self.map.is_code(addr) {
                    addr = addr.wrapping_add(step.max(self.map.record_size(addr)));
                    continue;
                }
                if self.dice.test(addr) || self.table_bytes.test(addr) {
                    addr = addr.wrapping_add(step);
                    continue;
                }
                let Some(held) = self.decode_one(addr, f.set, false) else {
                    addr = addr.wrapping_add(step);
                    continue;
                };
                // An IT block the descent never reached still covers the halfwords behind it, and
                // a halfword read alone has neither the condition the block gives it nor the S bit
                // the block takes away: `movs r3, #1` where the block says `movgt r3, #1`, and both
                // arms of an `ite` run. Naming the block here puts the covered addresses in the
                // cover before the sweep reaches them, which is what decides how each is read for
                // good.
                //
                // Unless a load reads the word as a constant, which no `it` is: a pool word whose
                // low halfword is 0xbfd4 reads as `ite le`, and gave GT to the head of a loop
                // behind the pool, which then never ran. And unless that load is itself a constant
                // read as one: see `code_runs_into`.
                //
                // With no block the `it` is recorded as itself, read as it was above. (The C++
                // decoded it again, the block having taken the slot its decode was in.)
                let word = addr & !3;
                if f.set == Mode::Thumb
                    && held.instruction().id == InstructionId::IT
                    && (!self.a_load_names(word) || self.code_runs_into(word, true))
                    && let Some((block, n)) = self.reader.it_block(addr)
                {
                    // But never over a `push {..., lr}`, a function's first instruction, which no
                    // compiler puts in an IT block. An `it` read out of the pool at a function's end
                    // otherwise covers the next function's prologue: `pushle {r7, lr}`, the push
                    // skipped, and its `pop {r7, pc}` back into a loop that had finished.
                    let n = block
                        .iter()
                        .enumerate()
                        .take(n)
                        .skip(1)
                        .find_map(|(at, instruction)| pushes_lr(&instruction).then_some(at))
                        .filter(|_| self.mutation != Mutation::PrologueInIt)
                        .unwrap_or(n);
                    if n > 1 {
                        self.map.stats.it_blocks = self.map.stats.it_blocks.wrapping_add(1);
                        for instruction in block.iter().take(n).skip(1) {
                            self.it_cover().cover(instruction.address as u32, addr);
                        }
                        let size = block.get(0).map_or(0, |it| u32::from(it.size));
                        self.record(addr, Mode::Thumb, size);
                        self.map.mark_unverified(addr);
                        addr = addr.wrapping_add(step.max(size));
                        continue;
                    }
                }
                let instruction = held.instruction();
                let size = u32::from(instruction.size);
                self.record(addr, f.set, size);
                // What a swept load names is evidence only as far as the load is one. A decode out
                // of a word a walked load names is a constant read as an instruction, and what it
                // seems to load says nothing: one function's constant read as `ldr r3, [pc,
                // #0x240]`, and took the block of the next function's `it eq`. Nor does a load name
                // a constant of another function's: a function's pool is its own.
                let last = addr.wrapping_add(size).wrapping_sub(1);
                if !self.literal.test(addr & !3) && !self.literal.test(last & !3) {
                    for named in self.literal_words(&instruction, f.set) {
                        if (f.addr..f.end).contains(&named) {
                            self.swept_literal.set(named);
                        }
                    }
                }
                self.tick_if_due();
                if self.mutation != Mutation::UnverifiedDropped {
                    self.map.mark_unverified(addr);
                }
                addr = addr.wrapping_add(step.max(size));
            }
        }
        self.arm_entries_from_sweep();
        self.thumb_entries_from_sweep();
        self.relative_init_tables();
        self.literal_thumb_pointers();
        self.constants_are_no_it_blocks();
    }

    /// Descends from each seed in turn, as the sweep's evidence: taking back what the sweep put
    /// there in the other set and never what control flow reached, and marking what it adds as
    /// the sweep's still.
    fn walk_from_the_sweep(&mut self, seeds: impl IntoIterator<Item = Work>) {
        for seed in seeds {
            self.over_sweep = true;
            self.work.push(seed);
            self.descend();
            self.over_sweep = false;
        }
    }

    /// `_constants_are_no_it_blocks`: a walked `it` in a word a load reads as a constant covers
    /// nothing. The walk takes the word past the last constant it knows of for the pool's exit,
    /// and where the pool goes on it reads constants as code; one that reads as an `it` gives its
    /// condition to whatever real instruction sits behind the pool. The loads that say so are the
    /// sweep's to find, so this comes last: every walked `it` whose word a load names, walked or
    /// swept, gives up its block, and what it covered reads as it does alone. In address order.
    ///
    /// Such a load is a guess, though, and where the walk runs straight into the word it is a wrong
    /// one: no code falls into a pool. See `code_runs_into`. Where the walk met the load first it
    /// stepped over the word and read what is behind it alone, and the `it` in the word is the
    /// sweep's: what that covers reads as covered after all.
    fn constants_are_no_it_blocks(&mut self) {
        let freed: Vec<u32> = self
            .map
            .it_cover
            .0
            .iter()
            .filter(|&(_, &start)| !self.map.is_unverified(start))
            .filter(|&(_, &start)| {
                let word = start & !3;
                self.a_load_names(word) && !self.code_runs_into(word, false)
            })
            .map(|(&addr, _)| addr)
            .collect();
        for addr in freed {
            self.map.it_cover.0.remove(&addr);
            self.map.it_decode.clear(addr);
        }
        let covered: Vec<u32> = self
            .map
            .it_cover
            .0
            .iter()
            .filter(|&(&addr, &start)| {
                self.map.is_unverified(start)
                    && self.literal.test(start & !3)
                    && self.map.is_code(addr)
                    && !self.map.is_unverified(addr)
                    && self.map.set_at(addr) == Mode::Thumb
                    && self.code_runs_into(start & !3, false)
            })
            .map(|(&addr, _)| addr)
            .collect();
        for addr in covered {
            self.map.it_decode.set(addr);
        }
    }

    /// Whether a load names `word`, a walked one or a swept one.
    fn a_load_names(&self, word: u32) -> bool {
        self.literal.test(word) || self.swept_literal.test(word)
    }

    /// `_code_runs_into`: whether the Thumb instruction in front of `word` goes on into it, so that
    /// the word is code whatever load names it.
    ///
    /// A load is a guess where it is read out of a constant, and the walk reads constants too: past
    /// a call that never returns, and past the last constant it knew of in a pool. One that reads
    /// as `ldr rN, [pc, #k]` names a word of whatever code is there: one named the `cmp r2, #0; it
    /// eq` of libpng's `png_set_read_fn`, and the default reader took the place of every reader the
    /// guest set. No code falls into a pool.
    ///
    /// The instruction is one the walk read where a walked `it` is asked about, and for the sweep's
    /// own (`swept`) one of either's: a pool is behind an instruction that leaves for the sweep as
    /// well, and what it reads in front of an `it` it came to in a line is the code the `it` is in.
    ///
    /// Where loads name the words in front too, the first of them is where to ask, since a pool is
    /// asked about where it begins: code that runs into the first and on through each to `word` is
    /// code in all of them. And where one of the loads is the walk's, which is the better witness,
    /// the code has to be the walk's whoever asks, and has to run into the word in front of the
    /// first as well: a constant no load names, between a call and the ones that are named, reads
    /// as an instruction that goes on, and a table of them reads as a whole line of code. Behind the
    /// first word either's instruction will do, since the walk steps over the words its loads name.
    ///
    /// What says nothing is a call -- one that never returns has the pool straight behind it -- and
    /// the padding between such a call and the pool.
    fn code_runs_into(&self, word: u32, swept: bool) -> bool {
        if self.mutation == Mutation::SweptLoadBelieved {
            return false;
        }
        let mut first = word;
        let mut walked = self.literal.test(word);
        while self.a_load_names(first.wrapping_sub(4)) {
            first = first.wrapping_sub(4);
            walked |= self.literal.test(first);
        }
        let from = if walked { first.wrapping_sub(4) } else { first };
        let swept = swept && !walked;
        (from..=word).step_by(4).all(|word| self.an_instruction_passes_into(word, swept || word > first))
    }

    /// `_an_instruction_passes_into`: whether the Thumb instruction that ends at `word`, or goes
    /// over its start, goes on to what is behind it.
    fn an_instruction_passes_into(&self, word: u32, swept: bool) -> bool {
        [word.wrapping_sub(2), word.wrapping_sub(4)].into_iter().any(|at| {
            self.map.is_code(at)
                && (swept || !self.map.is_unverified(at))
                && self.map.set_at(at) == Mode::Thumb
                && at.wrapping_add(self.map.record_size(at)) >= word
                && self.map.recorded(&self.reader, at).is_some_and(|held| {
                    let instruction = held.instruction();
                    let called = matches!(instruction.id, InstructionId::BL | InstructionId::BLX);
                    let passes_on = !(called || leaves(&instruction)) || !unconditional(&instruction);
                    passes_on && !self.pads(at)
                })
        })
    }

    /// Whether the halfword at `at` is one an assembler pads Thumb with: `nop`, `mov r8, r8` or
    /// nought. `_pads` of the reference.
    fn pads(&self, at: u32) -> bool {
        let mut halfword = [0u8; 2];
        self.reader.mo.read(at, &mut halfword).is_err()
            || matches!(u16::from_le_bytes(halfword), 0xBF00 | 0x46C0 | 0x0000)
    }

    /// `_arm_entries_from_sweep`: ARM code a swept Thumb `blx` names, where nothing else did.
    ///
    /// A stripped armv6 guest can have most of its code reached only by the sweep, in the set
    /// of the seed the range sits under, which is Thumb. Thumb-1 reaches far, and changes set, only
    /// through ARM: the linker puts ARM branch islands and veneers among the Thumb, and a compiler
    /// writes floating-point functions in ARM because Thumb-1 has no VFP. A swept `blx #imm` is
    /// the only witness to any of them. It is a guess, and one decoded out of a pool names
    /// nonsense, so a target is believed only where its ARM is a shape data does not take: an
    /// unconditional `b` into the stubs, the `ldr ip, [pc, #n]; add ip, pc, ip; bx ip` veneer, or a
    /// `push {..., lr}`. In address order.
    fn arm_entries_from_sweep(&mut self) {
        let stubs: Vec<(u32, u32)> =
            seeds::stub_sections(self.reader.mo).map(|sec| (sec.addr, sec.addr.wrapping_add(sec.size))).collect();
        let mut found: Vec<u32> = self
            .map
            .addresses()
            .filter(|&addr| self.map.is_unverified(addr) && self.map.set_at(addr) == Mode::Thumb)
            .filter_map(|addr| self.swept_blx_target(addr))
            .filter(|&to| to & 3 == 0 && (self.map.lo..self.map.hi).contains(&to))
            .filter(|&to| !self.map.is_code(to) || self.map.is_unverified(to))
            .filter(|&to| self.arm_entry_shape(to, &stubs))
            .collect();
        found.sort_unstable();
        found.dedup();
        self.walk_from_the_sweep(found.into_iter().map(|addr| Work { addr, set: Mode::Arm }));
    }

    /// Where a recorded `blx #imm` goes.
    fn swept_blx_target(&self, addr: u32) -> Option<u32> {
        let blx = self.recorded(addr)?;
        let blx = blx.instruction();
        if blx.mnemonic() != b"blx" {
            return None;
        }
        target(&blx, 0)
    }

    /// `_arm_entry_shape`.
    fn arm_entry_shape(&self, addr: u32, stubs: &[(u32, u32)]) -> bool {
        let Some(first) = self.decode_one(addr, Mode::Arm, false) else { return false };
        let first = first.instruction();
        match first.mnemonic() {
            b"b" if unconditional(&first) && target(&first, 0).is_some() => {
                target(&first, 0).is_some_and(|to| within(stubs, to))
            }
            b"push" => saves_lr(&first),
            b"ldr" if first.op_str().starts_with(b"ip, [pc") => {
                let is = |at: u32, mnemonic: &[u8], op_str: &[u8]| {
                    self.decode_one(at, Mode::Arm, false).is_some_and(|held| {
                        let instruction = held.instruction();
                        instruction.mnemonic() == mnemonic && instruction.op_str() == op_str
                    })
                };
                is(addr.wrapping_add(4), b"add", b"ip, pc, ip") && is(addr.wrapping_add(8), b"bx", b"ip")
            }
            _ => false,
        }
    }

    /// `_ranges_only_the_sweep_describes`: the code ranges no function start falls in, where the
    /// sweep is all there is to say what is code.
    fn ranges_only_the_sweep_describes(&self) -> Vec<(u32, u32)> {
        let starts = &self.reader.mo.function_starts;
        seeds::code_ranges(self.reader.mo)
            .into_iter()
            .filter(|&(lo, hi)| !starts.iter().any(|f| (lo..hi).contains(f)))
            .collect()
    }

    /// `_thumb_entries_from_sweep`: Thumb code a swept ARM `blx` names, where nothing else did --
    /// the mirror of the ARM entries, for Marmalade's s3e games, one ARM section with no symbols
    /// and no function starts, entered at its first byte and so nearly all the sweep's. Believed
    /// on the same terms: a target whose first few Thumb instructions run, with no branch among
    /// them, to the `push {..., lr}` that saves the return or the `bx lr` that is it. And only
    /// where nothing but the sweep describes the code: a section the linker listed starts for has
    /// every function in the list, and a `blx` the sweep read there that names somewhere else is a
    /// guess landing inside something.
    fn thumb_entries_from_sweep(&mut self) {
        let unnamed = self.ranges_only_the_sweep_describes();
        if unnamed.is_empty() {
            return;
        }
        let mut found: Vec<u32> = self
            .map
            .addresses()
            .filter(|&addr| self.map.is_unverified(addr) && self.map.set_at(addr) == Mode::Arm)
            .filter_map(|addr| self.swept_blx_target(addr))
            .filter(|&to| to & 1 == 0 && (self.map.lo..self.map.hi).contains(&to))
            .filter(|&to| within(&unnamed, to))
            .filter(|&to| !self.map.is_code(to) || self.map.is_unverified(to))
            .filter(|&to| self.thumb_entry_shape(to))
            .collect();
        found.sort_unstable();
        found.dedup();
        self.walk_from_the_sweep(found.into_iter().map(|addr| Work { addr, set: Mode::Thumb }));
    }

    /// `_thumb_entry_shape`. Each instruction alone, as the reference decodes it: nothing here sits
    /// in an IT block.
    fn thumb_entry_shape(&self, mut addr: u32) -> bool {
        for _ in 0..THUMB_ENTRY_WINDOW {
            let Some(run) = self.reader.session(addr, Mode::Thumb, 4) else { return false };
            let Some(instruction) = run.get(0) else { return false };
            match instruction.id {
                InstructionId::UNNAMED => return false,
                InstructionId::PUSH => {
                    if saves_lr(&instruction) {
                        return true;
                    }
                }
                InstructionId::BX => return instruction.op_str() == b"lr",
                InstructionId::B
                | InstructionId::BL
                | InstructionId::BLX
                | InstructionId::BXJ
                | InstructionId::CBZ
                | InstructionId::CBNZ
                | InstructionId::TBB
                | InstructionId::TBH
                | InstructionId::IT
                | InstructionId::POP
                | InstructionId::UDF
                | InstructionId::TRAP => return false,
                _ => {
                    if op_str_starts_with_pc(&instruction) {
                        return false;
                    }
                }
            }
            addr = addr.wrapping_add(u32::from(instruction.size));
        }
        false
    }

    /// `_pc_relative_bound`: whether the instruction at `addr` is the second half of a bound made
    /// pc-relative -- `ldr rX, [pc, #n]` and then `add rX, pc` (in ARM `add rX, pc, rX`) -- and
    /// what it comes to, and in which register.
    ///
    /// Asked of every address of the map, so of the word there first: decoding them all again to
    /// find the few was a third of a build.
    fn pc_relative_bound(&self, addr: u32) -> Option<(u32, Reg)> {
        if self.reader.word(addr).is_some_and(|word| !may_add_the_pc(self.map.set_at(addr), word)) {
            return None;
        }
        let add = self.recorded(addr)?;
        let add = add.instruction();
        if add.id != InstructionId::ADD {
            return None;
        }
        let set = self.map.set_at(addr);
        let ops = detail(&add).operands;
        let reg = ops.get(0)?.as_reg()?;
        let from_pc = ops.get(1).and_then(|op| op.as_reg()) == Some(Reg::PC);
        let shape = match set {
            Mode::Thumb => ops.len() == 2 && from_pc,
            Mode::Arm => ops.len() == 3 && from_pc && ops.get(2).and_then(|op| op.as_reg()) == Some(reg),
        };
        if !shape {
            return None;
        }
        let at = addr.wrapping_sub(set.step());
        if !self.map.is_code(at) || self.map.set_at(at) != set || self.map.record_size(at) != set.step() {
            return None;
        }
        let ldr = self.recorded(at)?;
        let ldr = ldr.instruction();
        if ldr.id != InstructionId::LDR {
            return None;
        }
        let l = detail(&ldr).operands;
        if l.len() != 2 || l.get(0)?.as_reg()? != reg {
            return None;
        }
        let mem = l.get(1)?.as_mem()?;
        if mem.base != Reg::PC || !mem.index.is_none() {
            return None;
        }
        let pc = match set {
            Mode::Thumb => at.wrapping_add(4) & !3,
            Mode::Arm => at.wrapping_add(8),
        };
        let k = self.reader.word(pc.wrapping_add(mem.disp.cast_unsigned()))?;
        Some((k.wrapping_add(addr).wrapping_add(set.pc_ahead()), reg))
    }

    /// Whether, within eight records of `from`, an entry is loaded through `bound` and the bound
    /// added back to it: `ldr rX, [rB]` and `add rX, rB` or `add rX, rX, rB`.
    fn walks_the_table(&self, from: u32, bound: Reg) -> bool {
        let mut at = from;
        for _ in 0..8 {
            if !self.map.is_code(at) {
                return false;
            }
            let here = at;
            at = at.wrapping_add(self.map.record_size(here));
            let Some(load) = self.recorded(here) else { continue };
            let load = load.instruction();
            if load.id != InstructionId::LDR {
                continue;
            }
            let l = detail(&load).operands;
            let Some(entry) = l.get(0).and_then(|op| op.as_reg()) else { continue };
            let through = l.get(1).and_then(|op| op.as_mem());
            if l.len() != 2 || !through.is_some_and(|m| m.base == bound && m.index.is_none() && m.disp == 0) {
                continue;
            }
            let then = here.wrapping_add(self.map.record_size(here));
            if !self.map.is_code(then) {
                return false;
            }
            let Some(sum) = self.recorded(then) else { continue };
            let sum = sum.instruction();
            if sum.id != InstructionId::ADD {
                continue;
            }
            let s = detail(&sum).operands;
            let reg = |i: usize| s.get(i).and_then(|op| op.as_reg());
            let adds_back = match s.len() {
                2 => reg(0) == Some(entry) && reg(1) == Some(bound),
                3 => reg(0) == Some(entry) && reg(1) == Some(entry) && reg(2) == Some(bound),
                _ => false,
            };
            if adds_back {
                return true;
            }
        }
        false
    }

    /// `_relative_init_tables`: the static constructors of an image built by ARM's compiler, from
    /// the table its C++ start-up walks. Building position-independent code, as Marmalade does,
    /// RVCT writes the init array as offsets from each entry to its function, and
    /// `__cpp_initialize__aeabi_` walks it: two bounds made pc-relative, then `ldr r0, [r4]; adds
    /// r0, r0, r4` and a call through r0. Nothing else names those functions. Recognised by that
    /// shape and nothing looser, and each entry walked in the set its low bit names, in address
    /// order.
    fn relative_init_tables(&mut self) {
        let mut found = Vec::new();
        for addr in self.map.addresses() {
            let Some((first, first_reg)) = self.pc_relative_bound(addr) else { continue };
            let second_ldr = addr.wrapping_add(self.map.record_size(addr));
            if !self.map.is_code(second_ldr) {
                continue;
            }
            let second_add = second_ldr.wrapping_add(self.map.record_size(second_ldr));
            if !self.map.is_code(second_add) {
                continue;
            }
            let Some((last, last_reg)) = self.pc_relative_bound(second_add) else { continue };
            if last_reg == first_reg || first & 3 != 0 || last <= first || last.wrapping_sub(first) > 0x1_0000 {
                continue;
            }
            if !self.walks_the_table(second_add.wrapping_add(self.map.record_size(second_add)), first_reg) {
                continue;
            }
            let mut entry = first;
            while entry < last {
                let Some(offset) = self.reader.word(entry) else { break };
                let to = entry.wrapping_add(offset);
                let (addr, set) = (to & !1, Mode::of(to & 1 != 0));
                let fits = (self.map.lo..self.map.hi).contains(&addr) && (set == Mode::Thumb || addr & 3 == 0);
                if fits && (!self.map.is_code(addr) || self.map.is_unverified(addr)) {
                    found.push(Work { addr, set });
                }
                entry = entry.wrapping_add(4);
            }
        }
        found.sort_unstable_by_key(|w| (w.addr, w.set == Mode::Thumb));
        found.dedup();
        self.walk_from_the_sweep(found);
    }

    /// `_literal_thumb_pointers`: Thumb code a literal names, where nothing else did. A function
    /// handed over as a pointer is named by nothing but the word a pc-relative load reads: a guest
    /// can pass its element's constructor, `ldr r1, =ctor|1`, to the runtime's array helper, and
    /// the constructor had been read as ARM by the sweep. Only where nothing but the sweep describes
    /// the code, and only for a word with the Thumb bit -- an odd word is an odd thing for data to
    /// be, and an ARM target is in the sweep's set already -- whose target has the Thumb entry's
    /// shape. Again while the walks find new literals, which is how a pointer reached only through
    /// another pointer's function is found: a handful of rounds at most.
    fn literal_thumb_pointers(&mut self) {
        let unnamed = self.ranges_only_the_sweep_describes();
        if unnamed.is_empty() {
            return;
        }
        let mut walked: Vec<u32> = Vec::new();
        for _round in 0..8 {
            let mut found: Vec<u32> = self
                .literal
                .iter()
                .filter_map(|at| self.reader.word(at))
                .filter(|word| word & 1 != 0)
                .map(|word| word & !1)
                .filter(|&to| (self.map.lo..self.map.hi).contains(&to) && within(&unnamed, to))
                .filter(|&to| {
                    !(self.map.is_code(to) && !self.map.is_unverified(to) && self.map.set_at(to) == Mode::Thumb)
                })
                .filter(|to| !walked.contains(to))
                .filter(|&to| self.thumb_entry_shape(to))
                .collect();
            found.sort_unstable();
            found.dedup();
            if found.is_empty() {
                break;
            }
            walked.extend(&found);
            self.walk_from_the_sweep(found.into_iter().map(|addr| Work { addr, set: Mode::Thumb }));
        }
    }
}

/// Whether the word at an address can be `add rX, pc` in Thumb, or `add rX, pc, rY` in ARM with
/// any condition and shift: the bits those have whatever their registers.
pub(super) const fn may_add_the_pc(set: Mode, word: u32) -> bool {
    match set {
        Mode::Thumb => word & 0xFF78 == 0x4478,
        Mode::Arm => word & 0x0FEF_0000 == 0x008F_0000,
    }
}

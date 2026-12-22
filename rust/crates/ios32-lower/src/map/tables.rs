//! Where a computed branch goes: the jump tables a switch is compiled to, and the calls through a
//! register whose target is as plain as a `bl`'s.

use super::seeds::SwitchHelper;
use super::walk::{Walk, Work, detail, guards, stem, target};
use crate::Mutation;
use crate::capstone::{Instruction, InstructionId, Mode, Reg};

/// Little-endian, `width` bytes from `bytes`, unsigned.
fn le(bytes: &[u8], width: u32) -> u32 {
    bytes.iter().take(width as usize).rev().fold(0, |v, &b| v << 8 | u32::from(b))
}

/// The same, sign-extended from its width.
fn le_signed(bytes: &[u8], width: u32) -> i32 {
    let v = le(bytes, width);
    match width {
        1 => i32::from(v as u8 as i8),
        2 => i32::from(v as u16 as i16),
        _ => v.cast_signed(),
    }
}

/// What the bounds check in front of a computed branch says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Guard {
    /// How many cases it admits.
    pub cases: u32,
    /// Where an index out of range goes, where the branch names it.
    pub default: Option<u32>,
}

/// Whether an instruction is a table's bound, `cmp rX, #k` -- of the register `register` where
/// one is given -- and the count it admits, from one to 512.
fn bound(instruction: &Instruction<'_>, register: Option<Reg>) -> Option<u32> {
    if stem(instruction) != b"cmp" {
        return None;
    }
    let ops = detail(instruction).operands;
    if ops.len() != 2 {
        return None;
    }
    let compared = ops.get(0)?.as_reg()?;
    if register.is_some_and(|want| compared != want) {
        return None;
    }
    let cases = i64::from(ops.get(1)?.as_imm()?).wrapping_add(1);
    (1..=512).contains(&cases).then_some(cases as u32)
}

/// Whether an instruction is a conditional branch on unsigned-greater and its kin: the other half
/// of a bounds check.
fn branches_on_a_bound(instruction: &Instruction<'_>) -> bool {
    instruction.mnemonic().first() == Some(&b'b') && guards(detail(instruction).cc)
}

impl Walk<'_, '_, '_> {
    /// `_switch_helper_targets`: the cases of a switch through one of gcc's helpers. The helper
    /// indexes the table with r0 and clamps an index out of range to the last entry, so the entry
    /// the guard would have skipped is a case too, and the table runs from nought to the count it
    /// holds, inclusive.
    pub fn switch_helper_targets(&mut self, instruction: &Instruction<'_>, helper: SwitchHelper, out: &mut Vec<u32>) {
        let width = helper.width();
        let table = (instruction.address as u32).wrapping_add(u32::from(instruction.size));
        let unresolved =
            |walk: &mut Self| walk.map.stats.unresolved_tables = walk.map.stats.unresolved_tables.wrapping_add(1);
        let mut head = [0u8; 4];
        let Some(head) = head.get_mut(..width as usize) else { return };
        if self.reader.mo.read(table, head).is_err() {
            return unresolved(self);
        }
        let count = le(head, width);
        if count > 1024 {
            return unresolved(self);
        }
        let mut raw = vec![0u8; width.wrapping_mul(count.wrapping_add(1)) as usize];
        if self.reader.mo.read(table.wrapping_add(width), &mut raw).is_err() {
            return unresolved(self);
        }
        for entry in raw.chunks_exact(width as usize) {
            let offset = if helper.signed() { le_signed(entry, width) } else { le(entry, width).cast_signed() };
            let to = table.wrapping_add(helper.scale().wrapping_mul(offset.cast_unsigned()));
            if !(self.map.lo..self.map.hi).contains(&to) {
                out.clear();
                return unresolved(self);
            }
            out.push(to);
        }
        self.map.stats.jump_tables = self.map.stats.jump_tables.wrapping_add(1);
        self.table_bytes.set_range(table, width.wrapping_mul(count.wrapping_add(2)));
    }

    /// `_table_length`: how many bytes a tbb or tbh table is. LC_DATA_IN_CODE is right where it
    /// says anything, and it is emitted per object file: a prebuilt static library carries none,
    /// so it stops partway through __text. Past that, the case count comes from the bounds check
    /// clang emits just before the table -- on the index register first, then any `cmp` that is
    /// itself a switch's guard. Nought where neither says.
    fn table_length(&self, instruction: &Instruction<'_>, tbb: bool) -> u32 {
        let at = instruction.address as u32;
        let table = at.wrapping_add(u32::from(instruction.size));
        if let Some(&length) = self.dice_by_start.get(&table) {
            return u32::from(length);
        }
        let width = if tbb { 1 } else { 2 };
        let index =
            detail(instruction).operands.get(0).and_then(|op| op.as_mem()).map_or(Reg::INVALID, |mem| mem.index);
        // The register matches, close by: the form clang emits almost always, and the one that
        // agrees with LC_DATA_IN_CODE wherever the two overlap.
        if !index.is_none() {
            for back in (2..24).step_by(2) {
                if let Some(cases) =
                    self.recorded(at.wrapping_sub(back)).and_then(|cmp| bound(&cmp.instruction(), Some(index)))
                {
                    return cases.wrapping_mul(width);
                }
            }
        }
        // Any `cmp rX, #k` whose next instruction branches on the bound: the bounded value
        // reloaded into another register, or floating point scheduled in between.
        for back in (2..64).step_by(2) {
            let guard = at.wrapping_sub(back);
            let Some(cmp) = self.recorded(guard) else { continue };
            let cmp = cmp.instruction();
            let Some(cases) = bound(&cmp, None) else { continue };
            let Some(next) = self.recorded(guard.wrapping_add(u32::from(cmp.size))) else { continue };
            if branches_on_a_bound(&next.instruction()) {
                return cases.wrapping_mul(width);
            }
        }
        0
    }

    /// `_tb_span`: a tbb or tbh table measured by itself. The entries are forward offsets and the
    /// case bodies follow the table, so the nearest target is where it ends.
    fn tb_span(&self, instruction: &Instruction<'_>, tbb: bool) -> u32 {
        let width = if tbb { 1 } else { 2 };
        let at = instruction.address as u32;
        let table = at.wrapping_add(u32::from(instruction.size));
        let pc = at.wrapping_add(4);
        let mut limit = None;
        let mut n = 0u32;
        while n < 512 {
            let mut raw = [0u8; 2];
            let Some(raw) = raw.get_mut(..width as usize) else { break };
            if self.reader.mo.read(table.wrapping_add(n.wrapping_mul(width)), raw).is_err() {
                break;
            }
            let to = pc.wrapping_add(le(raw, width).wrapping_mul(2));
            if !(self.map.lo..self.map.hi).contains(&to) || to <= table {
                break;
            }
            if limit.is_none_or(|limit| to < limit) {
                limit = Some(to);
            }
            n = n.wrapping_add(1);
            if limit.is_some_and(|limit| table.wrapping_add(n.wrapping_mul(width)) >= limit) {
                break;
            }
        }
        n.wrapping_mul(width)
    }

    /// `_table_targets`: the cases of a tbb or tbh. The table bytes are data in the instruction
    /// stream, and are never decoded, whatever LC_DATA_IN_CODE did or did not say.
    pub fn table_targets(&mut self, instruction: &Instruction<'_>, tbb: bool, out: &mut Vec<u32>) {
        let mut length = self.table_length(instruction, tbb);
        if length == 0 {
            length = self.tb_span(instruction, tbb);
        }
        if length != 0 && self.mutation == Mutation::TableLength {
            length = length.wrapping_add(if tbb { 1 } else { 2 });
        }
        let unresolved =
            |walk: &mut Self| walk.map.stats.unresolved_tables = walk.map.stats.unresolved_tables.wrapping_add(1);
        if length == 0 {
            return unresolved(self);
        }
        let at = instruction.address as u32;
        let table = at.wrapping_add(u32::from(instruction.size));
        let pc = at.wrapping_add(4);
        let mut raw = vec![0u8; length as usize];
        if self.reader.mo.read(table, &mut raw).is_err() {
            return unresolved(self);
        }
        let width = if tbb { 1 } else { 2 };
        out.extend(raw.chunks_exact(width as usize).map(|entry| pc.wrapping_add(le(entry, width).wrapping_mul(2))));
        self.map.stats.jump_tables = self.map.stats.jump_tables.wrapping_add(1);
        self.table_bytes.set_range(table, length);
    }

    /// `_arm_table_targets`: the cases of ARM's position-independent switch,
    ///
    /// ```text
    ///     ADR   Rbase, table
    ///     MOV   Ridx, Ridx, LSL#2
    ///     LDR   Roff, [Ridx, Rbase]
    ///     ADD   PC,   Roff, Rbase
    /// ```
    ///
    /// whose every entry is an offset from the table's own address -- which is also why nothing
    /// else in the image points at these blocks.
    pub fn arm_table_targets(&mut self, instruction: &Instruction<'_>, out: &mut Vec<u32>) {
        let ops = detail(instruction).operands;
        let [Some(_), Some(_), Some(base)] = [0, 1, 2].map(|at| ops.get(at).and_then(|op| op.as_reg())) else { return };
        if ops.len() != 3 {
            return;
        }
        let at = instruction.address as u32;
        // The table's address comes from the ADR just above, which capstone prints as what it
        // is, `add rX, pc, #imm`. The register it writes is read as the reference reads it,
        // whatever kind of operand the first is.
        let mut table = None;
        for back in (4..40).step_by(4) {
            let Some(prev) = self.recorded(at.wrapping_sub(back)) else { continue };
            let prev = prev.instruction();
            let p = detail(&prev).operands;
            let writes_base = p.get(0).is_some_and(|op| Reg::from_number(op.word()) == base);
            if stem(&prev) == b"adr"
                && writes_base
                && let Some(imm) = p.get(1).and_then(|op| op.as_imm())
            {
                table = Some(imm.cast_unsigned());
                break;
            }
            if stem(&prev) == b"add"
                && p.len() == 3
                && writes_base
                && p.get(1).and_then(|op| op.as_reg()) == Some(Reg::PC)
                && let Some(imm) = p.get(2).and_then(|op| op.as_imm())
            {
                // ARM's r15 reads as the instruction's address and eight.
                table = Some((prev.address as u32).wrapping_add(8).wrapping_add(imm.cast_unsigned()));
                break;
            }
        }
        // Some other computed branch that happens to end in `add pc`: no jump table, so no
        // unresolved one either.
        let Some(table) = table else { return };
        // The guard is a `cmp` whose flags a conditional branch reads, but nothing says the two are
        // next to each other, and clang schedules a dozen instructions between them. Where it
        // cannot be found the table bounds itself: every entry is an offset forward to a case
        // body that follows it.
        let span = self.arm_table_span(table);
        let cases = match self.range_guard(at, 4).map(|guard| guard.cases) {
            None => span,
            // The guard is an upper bound and the span a measurement, so where they disagree the
            // measurement wins -- downwards only. A table of twenty-five entries can sit behind
            // `cmp r0, #0x19; bls`, which admits twenty-six: believing it made the first case body
            // an entry, never lowered, and a Unity start-up stopped on "no IR at pc" there. A span
            // larger than the guard is the ordinary shape and no correction.
            Some(cases) if span != 0 && span < cases && self.mutation != Mutation::GuardOverSpan => span,
            Some(cases) => cases,
        };
        let unresolved =
            |walk: &mut Self| walk.map.stats.unresolved_tables = walk.map.stats.unresolved_tables.wrapping_add(1);
        if cases == 0 {
            return unresolved(self);
        }
        let mut raw = vec![0u8; cases as usize * 4];
        if self.reader.mo.read(table, &mut raw).is_err() {
            return unresolved(self);
        }
        let (lo, hi) = (self.map.lo, self.map.hi);
        out.extend(
            raw.as_chunks::<4>()
                .0
                .iter()
                .map(|&entry| table.wrapping_add(u32::from_le_bytes(entry)))
                .filter(|to| (lo..hi).contains(to)),
        );
        self.map.stats.jump_tables = self.map.stats.jump_tables.wrapping_add(1);
        self.table_bytes.set_range(table, cases.wrapping_mul(4));
    }

    /// `_branch_table_targets`: the entries of gcc's Thumb-2 switch through a table of branches,
    ///
    /// ```text
    ///     cmp   rI, #n
    ///     bhi   default
    ///     adr   rT, table
    ///     add.w rT, rT, rI, lsl #2
    ///     mov   pc, rT
    ///   table:
    ///     b.w   case0
    ///     b.w   case1 ...
    /// ```
    ///
    /// The dispatch is a `mov pc` and names nothing, so the walk went on into the table's first
    /// entry and from there into the first arm alone; the other arms were the sweep's, with the
    /// loads that say which words of the function's pools are constants. Read off the bytes, which
    /// say the same thing to both builders: the three instructions in a row, recorded, the table
    /// straight behind them or one padding halfword on, and as many entries as the guard admits
    /// that are each a `b.w`. The entries are walked as code, and every arm through its own.
    pub fn branch_table_targets(&mut self, instruction: &Instruction<'_>, out: &mut Vec<u32>) {
        let at = instruction.address as u32;
        let mut raw = [0u8; 10];
        if at < self.map.lo.wrapping_add(8) || self.reader.mo.read(at.wrapping_sub(8), &mut raw).is_err() {
            return;
        }
        let halves = raw.as_chunks::<2>().0;
        let hw: [u32; 5] = core::array::from_fn(|i| halves.get(i).map_or(0, |&h| u32::from(u16::from_le_bytes(h))));
        let [adr_wide, adr_rest, add_head, add_rest, mov] = hw;
        if mov & 0xFF87 != 0x4687 {
            return;
        }
        let rt = (mov >> 3) & 0xF;
        if rt >= 13 {
            return;
        }
        let is_recorded = |addr: u32, size: u32| {
            self.map.is_code(addr) && self.map.set_at(addr) == Mode::Thumb && self.map.record_size(addr) == size
        };
        // add.w rT, rT, rI, lsl #2
        if add_head != 0xEB00 | rt || add_rest & 0xFFF0 != (rt << 8) | 0x80 || !is_recorded(at.wrapping_sub(4), 4) {
            return;
        }
        // adr rT, table -- the wide form or the narrow one.
        let (adr, imm) =
            if adr_wide & 0xFBFF == 0xF20F && adr_rest & 0x8F00 == rt << 8 && is_recorded(at.wrapping_sub(8), 4) {
                (at.wrapping_sub(8), ((adr_wide >> 10) & 1) << 11 | ((adr_rest >> 12) & 7) << 8 | (adr_rest & 0xFF))
            } else if rt < 8 && adr_rest & 0xFF00 == 0xA000 | (rt << 8) && is_recorded(at.wrapping_sub(6), 2) {
                (at.wrapping_sub(6), (adr_rest & 0xFF) << 2)
            } else {
                return;
            };
        let table = (adr.wrapping_add(4) & !3).wrapping_add(imm);
        if table < at.wrapping_add(2) || table > at.wrapping_add(4) {
            return;
        }
        let Some(guard) = self.range_guard(adr, 2) else { return };
        for i in 0..guard.cases {
            let entry_at = table.wrapping_add(i.wrapping_mul(4));
            let mut entry = [0u8; 4];
            if !(self.map.lo..self.map.hi).contains(&entry_at) || self.reader.mo.read(entry_at, &mut entry).is_err() {
                break;
            }
            // b.w, unconditional: 11110 S imm10 / 10 J1 1 J2 imm11.
            let [_, high, _, top] = entry;
            if high & 0xF8 != 0xF0 || top & 0xD0 != 0x90 {
                break;
            }
            out.push(entry_at);
        }
        if !out.is_empty() {
            self.map.stats.jump_tables = self.map.stats.jump_tables.wrapping_add(1);
        }
    }

    /// `_arm_table_span`: an ARM table measured by itself. The entries are signed offsets from the
    /// table, so reading them until the table would overrun the nearest case body after it gives
    /// its length. Only the forward entries bound it: a switch whose arms were laid out before the
    /// table points backwards, and taking one of those for the end would stop at the first entry.
    fn arm_table_span(&self, table: u32) -> u32 {
        let (mut lo, mut hi) = (self.map.lo, self.map.hi);
        let mut limit = None;
        // A switch never jumps out of the function it is written in, which is what bounds the
        // table where no entry points forward at all.
        if let Some(f) = self.function_at(table)
            && table < f.end
        {
            lo = lo.max(f.addr);
            hi = hi.min(f.end);
            limit = Some(f.end);
        }
        let mut n = 0u32;
        while n < 512 {
            let Some(entry) = self.reader.word(table.wrapping_add(n.wrapping_mul(4))) else { break };
            let to = table.wrapping_add(entry);
            if !(lo..hi).contains(&to) || to & 3 != 0 || to == table {
                break;
            }
            if to > table && limit.is_none_or(|limit| to < limit) {
                limit = Some(to);
            }
            n = n.wrapping_add(1);
            if limit.is_some_and(|limit| table.wrapping_add(n.wrapping_mul(4)) >= limit) {
                break;
            }
        }
        n
    }

    /// `_note_absent_table`: a switch whose table is not in the image. Mono's ahead-of-time
    /// compiler leaves a switch's table in the GOT its runtime fills at start-up, so the words the
    /// dispatch indexes are nought on disk and nothing offline can say where an arm begins. The
    /// range check in front makes them found anyway: it proves the branch is a switch, and the
    /// arms are somewhere between it and the end of its function. Whether it was one.
    pub fn note_absent_table(&mut self, instruction: &Instruction<'_>) -> bool {
        let ops = detail(instruction).operands;
        let Some(through) = ops.get(1).and_then(|op| op.as_reg()) else { return false };
        if ops.len() != 2 {
            return false;
        }
        let at = instruction.address as u32;
        // The target has to have come out of memory: `mov pc, lr` is a return, and a switch whose
        // arms an immediate named would have needed none of this.
        let Some(load) = self.recorded(at.wrapping_sub(4)) else { return false };
        let load = load.instruction();
        if stem(&load) != b"ldr" {
            return false;
        }
        let l = detail(&load).operands;
        if l.len() != 2 || l.get(0).and_then(|op| op.as_reg()) != Some(through) {
            return false;
        }
        let Some(mem) = l.get(1).and_then(|op| op.as_mem()) else { return false };
        if mem.base == Reg::PC {
            return false;
        }
        let Some(guard) = self.range_guard(at, 4) else { return false };
        // A switch never jumps out of its function, which is what stops a guard of something else
        // claiming a stretch of constant pools two functions along.
        let Some(function_end) = self.function_at(at).map(|f| f.end) else { return false };
        let start = at.wrapping_add(u32::from(instruction.size));
        // An index out of range goes to the join every arm ends by branching to, which bounds the
        // arms tightly -- where the compiler put the join behind them. One JSON tokenizer's default
        // is the dispatch's own fall-through, with the arms past the comparisons that follow; there
        // the label is the front of the span.
        let end = match guard.default {
            Some(join) if start < join && join <= function_end => join,
            Some(_) | None => function_end,
        };
        self.arm_spans.push((start, end));
        self.map.stats.absent_tables = self.map.stats.absent_tables.wrapping_add(1);
        true
    }

    /// `_jump_table_arms`: an arm of a table not in the image is named by nothing at all -- the
    /// dispatch reads its address out of memory the loader never wrote, and every arm ends by
    /// branching to the join. What is left is that the arms tile their span, and a gap in the
    /// walk's coverage of it is where the next one starts.
    pub fn jump_table_arms(&mut self) {
        let spans = std::mem::take(&mut self.arm_spans);
        for (from, end) in spans {
            let mut addr = from;
            while addr < end
                && (self.map.is_code(addr)
                    || self.literal.test(addr)
                    || self.arm_seeds.test(addr)
                    || self.dice.test(addr)
                    || self.table_bytes.test(addr))
            {
                addr = addr.wrapping_add(4);
            }
            if addr >= end {
                continue;
            }
            self.arm_seeds.set(addr);
            self.work.push(Work { addr, set: Mode::Arm });
            // Coverage only grows, so everything below the seed is settled and the next pass may
            // start above it. Starting from the front each time is a fresh sweep of the whole span
            // every round, which a span reaching the end of a large function makes the most of the
            // walk.
            self.arm_spans.push((addr.wrapping_add(4), end));
        }
    }

    /// `_range_guard`: the `cmp rX, #k` and `b<hi|hs>` pair a computed branch at `addr` is bounded
    /// by, looked for in the instructions in front of it a `step` apart.
    pub fn range_guard(&self, addr: u32, step: u32) -> Option<Guard> {
        (1..64u32.div_ceil(step)).map(|k| addr.wrapping_sub(k.wrapping_mul(step))).find_map(|at| {
            let cmp = self.recorded(at)?;
            let cmp = cmp.instruction();
            if stem(&cmp) != b"cmp" {
                return None;
            }
            let ops = detail(&cmp).operands;
            if ops.len() != 2 {
                return None;
            }
            let k = ops.get(1)?.as_imm()?;
            let next = self.recorded(at.wrapping_add(u32::from(cmp.size)))?;
            let next = next.instruction();
            if !branches_on_a_bound(&next) {
                return None;
            }
            let cases = i64::from(k).wrapping_add(1);
            if !(1..=512).contains(&cases) {
                return None;
            }
            Some(Guard { cases: cases as u32, default: target(&next, 0).map(|to| to & !1) })
        })
    }

    /// `_literal_call_target`: where an ARM call through a register a literal just loaded goes.
    /// Marmalade's s3e code calls the engine's Thumb functions the pre-v5 way, `ldr r0, [pc, #n];
    /// mov lr, pc; bx r0`, the literal the function's address with its Thumb bit, and nothing else
    /// names those functions. Only this shape: the load immediately in front of the call (two in
    /// front, past the `mov lr, pc`), into the register it branches through, from a pc-relative
    /// literal that lands inside the image's code.
    pub fn literal_call_target(&self, instruction: &Instruction<'_>) -> Option<Work> {
        let back = match instruction.id {
            InstructionId::BX => 8,
            InstructionId::BLX => 4,
            _ => return None,
        };
        let through = detail(instruction).operands.get(0)?.as_reg()?;
        if instruction.id == InstructionId::BX && !self.is_register_call(instruction, Mode::Arm) {
            return None;
        }
        let at = (instruction.address as u32).wrapping_sub(back);
        if !self.map.is_code(at) || self.map.set_at(at) == Mode::Thumb {
            return None;
        }
        let load = self.recorded(at)?;
        let load = load.instruction();
        if stem(&load) != b"ldr" {
            return None;
        }
        let l = detail(&load).operands;
        if l.len() != 2 || l.get(0)?.as_reg()? != through {
            return None;
        }
        let mem = l.get(1)?.as_mem()?;
        if mem.base != Reg::PC || !mem.index.is_none() {
            return None;
        }
        let literal = (at.wrapping_add(8) & !3).wrapping_add(mem.disp.cast_unsigned());
        let value = self.reader.word(literal)?;
        let (to, set) = (value & !1, Mode::of(value & 1 != 0));
        if !(self.map.lo..self.map.hi).contains(&to) || (set == Mode::Arm && to & 3 != 0) {
            return None;
        }
        Some(Work { addr: to, set })
    }

    /// `_is_register_call`: the `mov lr, pc` and `bx rN` pair is how code that has to run on
    /// pre-v5 cores calls through a register, and Mono's ahead-of-time trampolines are written that
    /// way. Read as a plain jump the descent would stop at the branch, and the method body behind
    /// it would be reached by nothing.
    pub fn is_register_call(&self, instruction: &Instruction<'_>, set: Mode) -> bool {
        if set == Mode::Thumb {
            return false;
        }
        let Some(prev) = self.recorded((instruction.address as u32).wrapping_sub(4)) else { return false };
        let prev = prev.instruction();
        prev.id == InstructionId::MOV
            && super::walk::base_is(&prev, b"mov")
            && prev.op_str().iter().filter(|&&b| b != b' ').eq(b"lr,pc".iter())
    }
}

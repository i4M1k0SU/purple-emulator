//! What dyld is told: the rebase and bind opcode streams and the export trie of LC_DYLD_INFO, and
//! what stood in their place before it -- the indirect symbol table, the external relocations, the
//! symbol table as a list of exports, and prebinding.

use crate::opcodes::{BindOp, RebaseOp};
use crate::view::{Cursor, Res, View, fail, guard, push};
use crate::{
    BIND_SYMBOL_FLAGS_WEAK_IMPORT, BIND_TYPE_POINTER, BindEntry, BindKind, Dysymtab, Exports, INDIRECT_SYMBOL_ABS,
    INDIRECT_SYMBOL_LOCAL, LibraryOrdinal, MH_PREBOUND, MH_TWOLEVEL, MachO, N_PEXT, N_WEAK_DEF, N_WEAK_REF, Rebase,
    S_LAZY_SYMBOL_POINTERS, S_NON_LAZY_SYMBOL_POINTERS, Segment, Symbol, Table,
};

/// What a bind is handed to. An error ends the walk.
pub type BindSink<'s, 'a> = dyn FnMut(BindEntry<'a>) -> Res<()> + 's;

/// A stream that names more addresses than the file has bytes is not describing the file: a pointer
/// that wants rebasing or binding is four bytes of it. The count of a repeat opcode is a ULEB128, so
/// one byte flipped asks for 2^63 entries, which the C++ sets about making.
fn too_many(what: &str) -> String {
    format!("the {what} stream names more addresses than the file has bytes")
}

/// The rebase stream as it is read: the kind of pointer and the place the next rebase is at.
struct RebaseStream {
    rebase_type: u32,
    segment: u32,
    offset: u32,
}

impl RebaseStream {
    /// `count` rebases from the place reached, each moving the place on past its pointer and `skip`
    /// bytes more. Refused before any is made when they are more than the file could hold.
    fn emit(&mut self, mo: &MachO, out: &mut Vec<Rebase>, count: u64, skip: u64) -> Res<()> {
        let Some(seg) = mo.segments.get(self.segment as usize) else {
            return fail(format!("rebase names segment {}", self.segment));
        };
        let room = mo.data.len() as u64;
        if count > room - (out.len() as u64).min(room) {
            return guard(too_many("rebase"));
        }
        for _ in 0..count {
            push(out, Rebase { address: seg.vmaddr.wrapping_add(self.offset), kind: self.rebase_type })?;
            self.offset = (u64::from(self.offset) + 4).wrapping_add(skip) as u32;
        }
        Ok(())
    }
}

/// Where the binds of the three streams go, and how many they have made between them: as many as the
/// file has bytes, and no more.
struct Made<'s, 'k, 'a> {
    sink: &'s mut BindSink<'k, 'a>,
    count: u64,
    room: u64,
}

impl<'a> Made<'_, '_, 'a> {
    fn hand(&mut self, bind: BindEntry<'a>) -> Res<()> {
        self.count += 1;
        if self.count > self.room {
            return guard(too_many("bind"));
        }
        (self.sink)(bind)
    }
}

/// A bind stream as it is read: everything it has said so far, which is the bind it makes next.
struct BindStream<'a> {
    kind: BindKind,
    symbol: &'a [u8],
    flags: u32,
    bind_type: u32,
    addend: i64,
    ordinal: LibraryOrdinal,
    segment: u32,
    offset: u32,
}

impl<'a> BindStream<'a> {
    fn new(kind: BindKind) -> Self {
        BindStream {
            kind,
            symbol: &[],
            flags: 0,
            bind_type: BIND_TYPE_POINTER,
            addend: 0,
            ordinal: LibraryOrdinal::SelfImage,
            segment: 0,
            offset: 0,
        }
    }

    /// The bind at the place reached, handed on, and the place moved on past its pointer and `skip`
    /// bytes more.
    fn emit(&mut self, segments: &[Segment], made: &mut Made<'_, '_, 'a>, skip: u64) -> Res<()> {
        let Some(seg) = segments.get(self.segment as usize) else {
            return fail(format!("bind names segment {}", self.segment));
        };
        made.hand(BindEntry {
            address: seg.vmaddr.wrapping_add(self.offset),
            symbol: self.symbol,
            library_ordinal: self.ordinal,
            bind_type: self.bind_type,
            addend: self.addend,
            flags: self.flags,
            kind: self.kind,
            definition: None,
        })?;
        self.offset = (u64::from(self.offset) + 4).wrapping_add(skip) as u32;
        Ok(())
    }
}

impl<'a> MachO<'a> {
    /// [(symbol, address)] out of the export trie -- which is where a library publishes, and not its
    /// symbol table.
    ///
    /// An image with no LC_DYLD_INFO at all predates the trie, and its symbol table is where it
    /// publishes: the external symbols defined in a section, less the private externs, which is what
    /// dyld's classic loader searched. Addresses are relative to the image's first segment, as the
    /// trie's are, with the thumb bit from N_ARM_THUMB_DEF.
    ///
    /// Sorted by name and then address, the names as bytes.
    pub fn exports(&self) -> Res<Exports> {
        let mut out = Exports::default();
        let Some(info) = &self.dyld_info else {
            // Before the trie, the symbol table: a runtime of that era finds a game's entry points
            // with dlsym on its own executable, and an iOS 3 executable has no trie to find them in.
            let base = self
                .segments
                .iter()
                .filter(|s| s.segname != b"__PAGEZERO" && s.vmsize != 0)
                .map(|s| s.vmaddr)
                .min()
                .unwrap_or(0);
            for s in &self.symbols {
                if s.is_stab() || !s.is_external() || s.n_type & N_PEXT != 0 {
                    continue;
                }
                if !s.is_here() || s.name.is_empty() || s.value < base {
                    continue;
                }
                out.add(s.name, s.pointer().wrapping_sub(base))?;
            }
            out.sort();
            return Ok(out);
        };
        if info.export.size == 0 {
            return Ok(out);
        }
        let buf = self.view().range(info.export);

        // Iterative, so that a trie deep enough to overflow the stack is refused by the bound below
        // rather than by the stack. A node waiting to be read is where it is, how long its parent's
        // name is and its own label: the name of the node being read is one buffer, cut back to the
        // parent's and extended by the label, which holds because the walk is depth first --
        // whatever was read since the node was put down lies under one of its siblings, and begins
        // with their parent's name.
        struct Waiting<'a> {
            off: usize,
            parent_len: usize,
            label: &'a [u8],
        }
        let mut stack = vec![Waiting { off: 0, parent_len: 0, label: &[] }];
        let mut name: Vec<u8> = Vec::new();
        // A node is read once. The C++ reads one as often as it is pointed at, each time under a
        // longer name: a trie with a loop in it is 2^22 nodes of ever longer names before the bound
        // on the count is met, and none that a linker wrote points at a node twice.
        let mut visited = Vec::new();
        visited.try_reserve_exact(buf.len())?;
        visited.resize(buf.len(), false);
        let mut seen = 0usize;
        let room = buf.len().saturating_mul(64).max(1 << 20);
        while let Some(Waiting { off, parent_len, label }) = stack.pop() {
            let Some(was_here) = visited.get_mut(off) else { continue };
            if std::mem::replace(was_here, true) {
                return guard("export trie does not end");
            }
            seen += 1;
            if seen > 1 << 22 {
                return fail("export trie does not end");
            }
            name.truncate(parent_len);
            name.try_reserve(label.len())?;
            name.extend_from_slice(label);

            let mut node = Cursor::at(buf, off);
            let term = node.uleb128()?;
            if term != 0 {
                let mut entry = node;
                let flags = entry.uleb128()?;
                const KIND_MASK: u64 = 0x03;
                const ABSOLUTE: u64 = 0x02;
                const REEXPORT: u64 = 0x08;
                const STUB_AND_RESOLVER: u64 = 0x10;
                if flags & REEXPORT == 0 && flags & KIND_MASK != ABSOLUTE {
                    let addr = entry.uleb128()?;
                    if flags & STUB_AND_RESOLVER != 0 {
                        entry.uleb128()?;
                    }
                    out.add(&name, addr as u32)?;
                    // A chain of a hundred thousand nodes, each a symbol, is five thousand million
                    // bytes of names out of a trie of a few hundred thousand. No linker's trie says
                    // more than a few times its own length.
                    if out.name_bytes() > room {
                        return guard("the export trie names more than it could hold");
                    }
                }
            }
            node.skip(term as usize);
            if node.at_end() {
                continue;
            }
            let count = node.u8()?;
            for _ in 0..count {
                let label = node.to_nul();
                let child = node.uleb128()?;
                push(&mut stack, Waiting { off: child as usize, parent_len: name.len(), label })?;
            }
        }
        out.sort();
        Ok(out)
    }

    /// [(address, type)] from the rebase opcode stream.
    pub fn rebases(&self) -> Res<Vec<Rebase>> {
        let mut out: Vec<Rebase> = Vec::new();
        let Some(info) = &self.dyld_info else { return Ok(out) };
        let mut ops = Cursor::new(self.view().range(info.rebase));
        let mut at = RebaseStream { rebase_type: 0, segment: 0, offset: 0 };
        while !ops.at_end() {
            match RebaseOp::try_from(ops.u8()?)? {
                RebaseOp::Done => break,
                RebaseOp::SetTypeImm(rebase_type) => at.rebase_type = rebase_type,
                RebaseOp::SetSegmentAndOffsetUleb { segment } => {
                    at.segment = segment;
                    at.offset = ops.uleb128()? as u32;
                }
                // ld64 encodes backwards moves as a ULEB that wraps modulo 2**ptrsize, so this
                // addition must wrap too.
                RebaseOp::AddAddrUleb => at.offset = u64::from(at.offset).wrapping_add(ops.uleb128()?) as u32,
                RebaseOp::AddAddrImmScaled { pointers } => at.offset = at.offset.wrapping_add(pointers * 4),
                RebaseOp::DoRebaseImmTimes { times } => at.emit(self, &mut out, u64::from(times), 0)?,
                RebaseOp::DoRebaseUlebTimes => {
                    let times = ops.uleb128()?;
                    at.emit(self, &mut out, times, 0)?;
                }
                RebaseOp::DoRebaseAddAddrUleb => {
                    let skip = ops.uleb128()?;
                    at.emit(self, &mut out, 1, skip)?;
                }
                RebaseOp::DoRebaseUlebTimesSkippingUleb => {
                    let times = ops.uleb128()?;
                    let skip = ops.uleb128()?;
                    at.emit(self, &mut out, times, skip)?;
                }
            }
        }
        Ok(out)
    }

    /// The pointers a library of before the rebase stream holds into itself: those its local
    /// relocations name, and the pointers of its pointer sections that are to something of its own,
    /// which the linker left to the indirect table. In order, each once.
    pub fn classic_rebases(&self) -> Res<Vec<u32>> {
        let mut out: Vec<u32> = Vec::new();
        if self.dyld_info.is_some() {
            return Ok(out);
        }
        if let Some(Dysymtab { local_relocations: Table { offset, count }, .. }) = self.dysymtab {
            let data = self.view();
            for i in 0..count as usize {
                let mut relocation = Cursor::at(data, offset as usize + i * 8);
                let addr = relocation.u32()?;
                let info = relocation.u32()?;
                // Four bytes long and a plain pointer. A scattered one keeps its length, its kind
                // and its address in the first word; one that names no section is absolute.
                let plain = if addr & 0x8000_0000 != 0 {
                    (addr >> 28) & 3 == 2 && (addr >> 24) & 0xF == 0
                } else {
                    (info >> 25) & 3 == 2 && info >> 28 == 0 && info & 0x00FF_FFFF != 0
                };
                if plain {
                    push(&mut out, if addr & 0x8000_0000 != 0 { addr & 0x00FF_FFFF } else { addr })?;
                }
            }
        }
        for sec in &self.sections {
            if !matches!(sec.kind(), S_NON_LAZY_SYMBOL_POINTERS | S_LAZY_SYMBOL_POINTERS) {
                continue;
            }
            for i in 0..sec.size / 4 {
                let Some(&idx) = self.indirect_symbols.get(sec.reserved1 as usize + i as usize) else { break };
                if idx & INDIRECT_SYMBOL_LOCAL != 0 && idx & INDIRECT_SYMBOL_ABS == 0 {
                    push(&mut out, sec.addr.wrapping_add(i.wrapping_mul(4)))?;
                }
            }
        }
        out.sort_unstable();
        out.dedup();
        Ok(out)
    }

    /// All binds: regular + weak + lazy, flattened.
    pub fn binds(&self) -> Res<Vec<BindEntry<'a>>> {
        let mut out = Vec::new();
        self.each_bind(&mut |b| push(&mut out, b))?;
        Ok(out)
    }

    /// Every bind in the order `binds` lists them, handed over one at a time.
    pub fn each_bind(&self, sink: &mut BindSink<'_, 'a>) -> Res<()> {
        let Some(info) = &self.dyld_info else {
            // Before LC_DYLD_INFO, dyld learned where the imports went from two places in
            // LC_DYSYMTAB, and an image that has neither stream still has both. Nothing can be
            // inferred from the words already in the slots: a lazy pointer starts out aimed at
            // dyld_stub_binding_helper, a non-lazy one at zero, and an external relocation's slot
            // holds only its addend.
            self.indirect_binds(sink)?;
            return self.reloc_binds(sink);
        };
        let mut made = Made { sink, count: 0, room: self.data.len() as u64 };
        let data = self.view();
        for (range, kind) in
            [(info.bind, BindKind::Regular), (info.weak_bind, BindKind::Weak), (info.lazy_bind, BindKind::Lazy)]
        {
            self.bind_stream(data.range(range), kind, &mut made)?;
        }
        Ok(())
    }

    fn bind_stream(&self, buf: View<'a>, kind: BindKind, made: &mut Made<'_, '_, 'a>) -> Res<()> {
        let mut ops = Cursor::new(buf);
        let mut at = BindStream::new(kind);
        while !ops.at_end() {
            match BindOp::try_from(ops.u8()?)? {
                // A lazy stream ends each entry with DONE and goes on to the next.
                BindOp::Done => match kind {
                    BindKind::Lazy => {}
                    BindKind::Regular | BindKind::Weak => break,
                },
                BindOp::SetDylibOrdinalImm(ordinal) | BindOp::SetDylibSpecialImm(ordinal) => at.ordinal = ordinal,
                // Cut to the 32 bits dyld and the C++ reader keep it in.
                BindOp::SetDylibOrdinalUleb => at.ordinal = LibraryOrdinal::from(ops.uleb128()? as i32),
                BindOp::SetSymbolTrailingFlagsImm { flags } => {
                    at.flags = flags;
                    at.symbol = ops.cstr()?;
                }
                BindOp::SetTypeImm(bind_type) => at.bind_type = bind_type,
                BindOp::SetAddendSleb => at.addend = ops.sleb128()?,
                BindOp::SetSegmentAndOffsetUleb { segment } => {
                    at.segment = segment;
                    at.offset = ops.uleb128()? as u32;
                }
                BindOp::AddAddrUleb => at.offset = u64::from(at.offset).wrapping_add(ops.uleb128()?) as u32,
                BindOp::DoBind => at.emit(&self.segments, made, 0)?,
                BindOp::DoBindAddAddrUleb => {
                    let skip = ops.uleb128()?;
                    at.emit(&self.segments, made, skip)?;
                }
                BindOp::DoBindAddAddrImmScaled { pointers } => {
                    at.emit(&self.segments, made, u64::from(pointers) * 4)?;
                }
                BindOp::DoBindUlebTimesSkippingUleb => {
                    let times = ops.uleb128()?;
                    let skip = ops.uleb128()?;
                    for _ in 0..times {
                        at.emit(&self.segments, made, skip)?;
                    }
                }
            }
        }
        Ok(())
    }

    fn indirect_binds(&self, sink: &mut BindSink<'_, 'a>) -> Res<()> {
        // A pointer section's `reserved1` is where its run of indirect entries begins, one per slot,
        // and each entry is either an index into the symbol table or a marker saying the slot already
        // holds a local address that wants nothing but rebasing -- which the entry point relies on,
        // since it reaches main through a non-lazy pointer of exactly that kind.
        //
        // The stub sections carry a run of their own naming the same symbols, but a stub is code that
        // loads its lazy pointer and branches through it, so the pointer is the only site that wants
        // writing.
        const UNTOUCHABLE: u32 = INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS;
        for sec in &self.sections {
            let kind = match sec.kind() {
                S_NON_LAZY_SYMBOL_POINTERS => BindKind::Regular,
                S_LAZY_SYMBOL_POINTERS => BindKind::Lazy,
                _ => continue,
            };
            for i in 0..sec.size / 4 {
                let Some(&idx) = self.indirect_symbols.get(sec.reserved1 as usize + i as usize) else { break };
                if idx & UNTOUCHABLE != 0 {
                    continue;
                }
                let Some(sym) = self.symbols.get(idx as usize) else { continue };
                sink(self.classic_bind(sec.addr.wrapping_add(i.wrapping_mul(4)), sym, kind))?;
            }
        }
        Ok(())
    }

    /// The external relocations that name a symbol: (slot address, symbol), in the table's order.
    fn external_relocations(&self, each: &mut dyn FnMut(u32, &Symbol<'a>) -> Res<()>) -> Res<()> {
        let Some(Dysymtab { external_relocations: Table { offset: extreloff, count: nextrel }, .. }) = self.dysymtab
        else {
            return Ok(());
        };
        let data = self.view();
        for i in 0..nextrel as usize {
            let mut relocation = Cursor::at(data, extreloff as usize + i * 8);
            let addr = relocation.u32()?;
            let info = relocation.u32()?;
            // A scattered relocation reuses the address word for its own fields and is never
            // external, so it names no symbol to bind.
            if addr & 0x8000_0000 != 0 {
                continue;
            }
            // section-relative: a rebase, and the slide is zero
            if (info >> 27) & 1 == 0 {
                continue;
            }
            let Some(sym) = self.symbols.get((info & 0x00FF_FFFF) as usize) else { continue };
            each(addr, sym)?;
        }
        Ok(())
    }

    fn reloc_binds(&self, sink: &mut BindSink<'_, 'a>) -> Res<()> {
        // Everything the indirect table cannot describe arrives here: the __objc_classrefs and
        // superclass slots that name a framework class, and the isa of every constant string. Those
        // are what the ObjC bridge needs most, so an image whose relocations went unread has traps
        // for its functions and nothing at all for its classes.
        self.external_relocations(&mut |addr, sym| {
            let mut b = self.classic_bind(addr, sym, BindKind::Regular);
            // The slot of an external relocation holds its addend, and dyld adds the symbol to it.
            // It is not always zero: an entry of a VTT is `construction vtable + 12`, the address
            // point, and a type_info's vptr is `vtable + 8`. Carried in the entry so that a bind
            // against a symbol the image defines itself can be answered whole.
            if let Ok(slot) = self.read_u32(addr) {
                b.addend = if self.flags & MH_PREBOUND != 0 {
                    self.prebinding_addend(sym, slot)
                } else {
                    i64::from(slot as i32)
                };
            }
            sink(b)
        })
    }

    /// How many external relocations of a prebound image point at a symbol it defines itself and read
    /// differently under `prebinding_addend` than as the slot whole. Zero for an image that is not
    /// prebound.
    pub fn prebinding_fixes(&self) -> Res<u32> {
        if self.flags & MH_PREBOUND == 0 {
            return Ok(0);
        }
        let mut n = 0u32;
        self.external_relocations(&mut |addr, sym| {
            if sym.is_here()
                && let Ok(slot) = self.read_u32(addr)
                && self.prebinding_addend(sym, slot) as u32 != slot
            {
                n = n.wrapping_add(1);
            }
            Ok(())
        })?;
        Ok(n)
    }

    fn classic_bind(&self, addr: u32, sym: &Symbol<'a>, kind: BindKind) -> BindEntry<'a> {
        // The addend of a classic bind sits in the slot rather than in a table. An indirect pointer's is
        // zero, and a lazy one holds the address of its binding helper, which is no addend at all;
        // reloc_binds reads the slot for an external relocation, the one kind that carries a real one.
        //
        // The symbol the table's index names, when the image defines it: the same test the image build
        // makes of a symbol it finds by name.
        let defined_here = !sym.is_stab() && sym.is_external() && sym.is_here();
        BindEntry {
            address: addr,
            symbol: sym.name,
            // An image that was linked flat names no library of any symbol.
            library_ordinal: if self.flags & MH_TWOLEVEL == 0 {
                LibraryOrdinal::FlatLookup
            } else {
                sym.library_ordinal()
            },
            bind_type: BIND_TYPE_POINTER,
            addend: 0,
            flags: if sym.n_desc & N_WEAK_REF != 0 { BIND_SYMBOL_FLAGS_WEAK_IMPORT } else { 0 },
            kind,
            definition: defined_here.then(|| sym.pointer()),
        }
    }

    fn prebinding_addend(&self, sym: &Symbol, slot: u32) -> i64 {
        // A prebound image's slot does not hold the addend. It holds the whole address prebinding
        // worked out -- the symbol where it was found, plus the addend -- and dyld, relocating it
        // anyway, takes the symbol's n_value back off to get the addend alone.
        //
        // A symbol the image defines itself is the case that shows. The linker put the definition's
        // own address in the slot, so the slot read as the addend put each pointer at twice its
        // address. dyld's rule, as it is written:
        //   - weak and defined here: the slot minus n_value, and minus the Thumb bit for a Thumb
        //     definition, if the slot points into the definition's own section; otherwise the addend
        //     is lost and taken as zero;
        //   - defined here and Thumb: the slot minus n_value and the bit;
        //   - anything else: the slot minus n_value, which for an import is the address prebinding
        //     found it at and is zero in every app seen here.
        let here = sym.is_here();
        let thumb = u32::from(sym.is_thumb());
        if here && sym.n_desc & N_WEAK_DEF != 0 {
            let in_section = slot == sym.value
                || sym
                    .n_sect
                    .checked_sub(1)
                    .and_then(|i| self.sections.get(usize::from(i)))
                    .is_some_and(|s| slot >= s.addr && slot - s.addr < s.size);
            if !in_section {
                return 0;
            }
            return i64::from(slot.wrapping_sub(sym.value).wrapping_sub(thumb) as i32);
        }
        if here && sym.is_thumb() {
            return i64::from(slot.wrapping_sub(sym.value.wrapping_add(1)) as i32);
        }
        i64::from(slot.wrapping_sub(sym.value) as i32)
    }
}

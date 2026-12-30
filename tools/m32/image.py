"""Build a flat guest image (.i32) from a 32-bit Mach-O executable.

The runtime never parses Mach-O. Everything the loader needs is resolved
offline here and emitted as flat tables, which keeps the on-device loader small
and lets the static recompiler share exactly the same preprocessing.

Layout
------
    header (80 bytes)
    segment[]   vmaddr, vmsize, data_off, data_size, prot, name
    section[]   addr, size, segname, sectname
    bind[]      addr, symbol, library, flags
    func[]      guest address with bit0 = Thumb
    init[]      __mod_init_func entries
    string_table
    segment payloads

The image is loaded at its original vmaddr inside the guest window, so the
slide is always zero and Mach-O rebases are no-ops. We still count them and
check that every rebase target holds a plausible in-image pointer, which is a
cheap validation that the segment payloads were written correctly.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass

from . import constants as C
from .macho import PTR_MASK, MachO

MAGIC = b"IOS32IMG"
VERSION = 5

# Which lowering built the IR in an image, which is a different question from
# which format it is in. VERSION says whether a host can read the image at all
# and the loader refuses one that disagrees; this says whether the IR inside it
# came from the lowering the host now has.
#
# Without it a stale image loads perfectly and then stops the guest on a
# NEON_TODO this converter would no longer emit. One white screen survived
# three host updates that way: `vshl.u32 q11, q8, q7` was closed wholesale by
# the SIMD census, and a phone that had already converted the app kept its old
# image because the *format* had not moved.
#
# Raise it whenever ir.py changes what it lowers. It lives in the header's
# spare word, so raising it costs one re-conversion rather than making every
# existing image unloadable. Keep in step with kLoweringRevision in
# core/include/ios32/image.h.
# 4: an executable's export trie is kept. Nothing links against an executable,
# but a runtime that resolves its own entry points by name asks its own image
# for them through dlsym, and the table was empty for exactly the images that
# needed it.
# 5: VFP's short vectors -- `vmsr fpscr, r0` was a hard stop and
# `vmrs r0, fpscr` was answered as if it named APSR.
# 6: SWP and SWPB, ARM's pre-v6 atomic exchange.
# 7: `mcr p15, 0, Rt, c7, ...` -- armv6's barriers and cache maintenance.
# 8: ADR's backward form, `subw rd, pc, #imm`, folded from Align(PC, 4) as the
# forward `addw` already was.
# 9: a bind against a symbol the image defines itself keeps its addend. Every
# entry of a VTT is one, `construction vtable + 12`, and without the twelve a
# base constructor stores a vptr somewhere else in the heap.
# 10: a load into its own base register -- `ldr r5, [r5], #0` -- keeps what it
# loaded, and its record carries no write-back to undo that.
# 11: what the walk takes for code -- switch helpers known by their machine
# code, Thumb-2 tables of `b.w` walked whole, no block for a walked `it` in a
# constant, and no pool exit at a word an `adr` names.
# 12: a walked `it` keeps its block where the swept "load" naming its word is a
# constant itself or sits in another function; 11 took the condition from what
# such an `it` covered.
# 13: what an iPhone 5 runs, as it answered tools/devprobe: SSAT16 and USAT16,
# MSR of a constant, a logical instruction's rotated byte, VCVTB and VCVTT, a
# halfword's fixed point, VACGE and VACGT, VQRSHL, the word estimates and
# TPIDRURW are records, and VMRS of a register other than FPSCR is not taken.
# 14: a write to pc -- `mov pc, r12`, `add pc, r12, #1`, Thumb's `ldr pc,
# [sp], #4` -- ends the walk's straight line as a branch does, and the bytes
# after it are not walked in its set.
# 15: a walked `it` keeps its block where the walk runs straight into its word,
# whatever a swept load names; 14 took it for any constant of the same function
# that reads as a load.
# Adding a name to SUBSTITUTIONS does not raise this, and the reason is in
# core/include/ios32/image.h: raising it refuses to launch every app on the
# device until somebody converts it again. An app that is missing a stand-in
# because the list grew says so at every launch instead.
LOWERING = 15

HEADER_SIZE = 128

# Guest functions this host carries a stand-in for, by the name they answer to
# in the app's own symbol table. The numbers are StandinId in
# core/include/ios32/standins.h, they are written into images, and they must not
# be reused for anything else; tests/run_tests.py holds this list and that
# enum to each other.
#
# Only names specific enough that a function answering to one cannot be
# anything else. See the note at the top of standins.h about why _paeth is not
# here even though it is 17% of the call this was built for.
SUBSTITUTIONS = {
    "_stbi_zlib_decode_malloc_guesssize": 1,
    # Mangled, and the mangling is the point: the namespace and both argument
    # types are in it, so this names one vendored copy of OpenCV's cascade
    # evaluator and cannot match a function that merely shares a short name.
    # The runtime holds it to the function's own machine code as well -- see
    # kHaarEvalHash -- because what it stands in for is a struct layout.
    "__ZN21OldFaceDetectorOpenCV24icvEvalHidHaarClassifierEPNS_19CvHidHaarClassifierEfm": 2,
}
# Guest functions this host carries a stand-in for that have no name to match:
# hash of the function's own bytes -> (size, StandinId). See kStandinCodes in
# core/include/ios32/standins.h; tests/run_tests.py holds the two together.
SUBSTITUTION_CODES = {
    0xE0FD1B377E7CDF61: (0x298, 3),
    0x6A907D436F09BF9E: (0xD0, 4),
    0xE8A52D005B94F00E: (0x8C, 5),
}


def _fnv1a64(b: bytes) -> int:
    h = 0xCBF29CE484222325
    for x in b:
        h = ((h ^ x) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


SEGMENT_SIZE = 24
SECTION_SIZE = 16
BIND_SIZE = 16
FUNC_SIZE = 4
INIT_SIZE = 4
RECORD_SIZE = 16  # must match struct Record in core/include/ios32/ir.h

FLAG_ENTRY_THUMB = 1 << 0
# A prebound binary's self-binds read the way dyld reads them; set only where
# that changes a word. See kFlagPrebindingAddends in core/include/ios32/image.h.
FLAG_PREBINDING_ADDENDS = 1 << 1

BIND_FLAG_LAZY = 1 << 0
# From the weak_bind stream: a symbol defined in this image that dyld would
# coalesce across images. With a single image the pointer already holds the
# local definition, so the loader must leave it alone.
BIND_FLAG_WEAK_COALESCE = 1 << 1
# BIND_SYMBOL_FLAGS_WEAK_IMPORT on a regular bind: the symbol is allowed to be
# missing and resolves to null (e.g. weak-linked AdSupport).
BIND_FLAG_WEAK_IMPORT = 1 << 2

BIND_SYMBOL_FLAGS_WEAK_IMPORT = 0x1

SPECIAL_ORDINALS = {0: "self", C.BIND_SPECIAL_DYLIB_MAIN_EXECUTABLE: "main-executable",
                    C.BIND_SPECIAL_DYLIB_FLAT_LOOKUP: "flat-namespace"}

PROT_READ = 1
PROT_WRITE = 2
PROT_EXEC = 4


class _StringTable:
    def __init__(self) -> None:
        self._buf = bytearray(b"\0")
        self._map: dict[str, int] = {"": 0}

    def add(self, s: str) -> int:
        if s in self._map:
            return self._map[s]
        off = len(self._buf)
        self._buf += s.encode("utf-8") + b"\0"
        self._map[s] = off
        return off

    @property
    def data(self) -> bytes:
        return bytes(self._buf)


@dataclass
class ImageStats:
    segments: int
    sections: int
    binds: int
    rebases: int
    funcs: int
    inits: int
    vm_base: int
    vm_size: int
    payload_bytes: int
    entry: int
    entry_thumb: bool
    code: dict
    # Function starts the symbol table named outside every code section. Not an
    # error and not silent: dropping them is what lets the image build at all,
    # and a reader who is looking for a function that is missing should be able
    # to see that one was dropped and which.
    dropped_starts: tuple[int, ...] = ()


def build_code(mo: MachO) -> tuple[bytes, bytes, int, dict]:
    """Decode and lower every instruction, returning (code, pcmap, base, stats).

    The pc map is dense over __text at halfword granularity, so translating a
    guest address to an IR record is one shift and one load -- no search.
    """
    from .disassembler import CodeMap, Disassembler, executable_range
    from . import ir as IR

    text = mo.section("__TEXT", "__text")
    if text is None:
        return b"", b"", 0, {}
    # The map has to reach past __text: symbol stubs sit in their own section
    # and the guest branches straight into them.
    exec_lo, exec_hi = executable_range(mo)

    dis = Disassembler(mo)
    cm = CodeMap(dis)
    verified = len(cm.instructions)
    verified_bytes = cm.code_bytes()
    cm.sweep_unreached()

    records: list[bytes] = []
    pcmap = [0xFFFFFFFF] * ((exec_hi - exec_lo) // 2 + 1)
    op_counts: dict[str, int] = {}
    verified_slots: set[int] = set()
    for addr, instruction, thumb in cm.sorted_items():
        rec = IR.lower(instruction, thumb)
        unverified = addr in cm.unverified
        if unverified:
            rec.cond |= IR.CONDF_UNVERIFIED
        name = IR.OP_NAMES[rec.op & 0xFFFF]
        op_counts[name] = op_counts.get(name, 0) + 1
        slot = (addr - exec_lo) // 2
        # A record reached by following control flow always wins the slot; a
        # swept one must never displace it.
        if unverified and slot in verified_slots:
            continue
        if not unverified:
            verified_slots.add(slot)
        pcmap[slot] = len(records)
        records.append(rec.pack())

    stats = {
        "instructions": len(records),
        "verified": verified,
        "unverified": len(cm.unverified),
        "undefined": len(cm.undefined),
        "jump_tables": len(cm.jump_tables),
        "unresolved_tables": len(cm.unresolved_tables),
        "absent_tables": cm.absent_tables,
        "mode_conflicts": len(cm.mode_conflicts),
        "code_bytes": verified_bytes,
        "text_bytes": text.size,
        "ops": op_counts,
    }
    return (
        b"".join(records),
        struct.pack(f"<{len(pcmap)}I", *pcmap),
        exec_lo,
        stats,
    )


def local_definitions(mo: MachO) -> dict[int, int]:
    """Bind slots whose symbol this image defines itself, and what belongs there.

    dyld answers a bind against a symbol the image also exports by coalescing,
    and with a single image loaded that image's own definition is the whole of
    the answer. An image with the bind opcode streams says so plainly: the
    entry comes out of the weak stream, the linker has already left the local
    address in the slot, and the loader has only to keep its hands off it. A
    classic image says exactly the same thing through the indirect symbol
    table, where the slot holds nothing at all -- so the symbol reaches the
    loader as an ordinary import and gets an import trap.

    A static initialiser that loads such a slot gets the trap address and
    stores into the structure it thinks it has; the fault then names whichever
    symbol's trap happens to sit a slot or two along, and that symbol is bound
    and innocent. The address goes into the slot here, where dyld would have
    put it, so the bind can be flagged coalesced and passed over like the ones
    the weak stream declares.

    A name can be gone: one stripping tool zeroes the name of every weak
    definition and leaves the rest of the record. The indirect table and the
    relocations name a symbol by its index, so dyld bound them all the same. A
    bind with no name is answered by the symbol its own index named; one with
    a name still goes by the name, the first of a repeated one winning.
    """
    defined: dict[str, int] = {}
    for s in mo.symbols:
        if s.is_stab or not s.name or not s.is_external:
            continue
        if (s.n_type & C.N_TYPE) != C.N_SECT:
            continue
        # A pointer to a Thumb function carries the bit that says so, which is
        # what dyld hands back for a symbol marked N_ARM_THUMB_DEF. First of a
        # repeated name wins, as it does in the C++ that mirrors this.
        defined.setdefault(s.name, s.value | (1 if s.is_thumb else 0))
    # Plus the bind's addend, as dyld adds it: an entry of a VTT is
    # `construction vtable + 12`, and the bare symbol is the wrong word.
    out: dict[int, int] = {}
    library = mo.filetype in (C.MH_DYLIB, C.MH_BUNDLE)
    for b in mo.binds():
        # A library's name that is looked up flat is the executable's before
        # its own, and only the loader knows what the others define.
        if b.weak or (library and b.library_ordinal == C.BIND_SPECIAL_DYLIB_FLAT_LOOKUP):
            continue
        if not b.symbol:
            if b.definition is not None:
                out[b.address] = (b.definition + b.addend) & 0xFFFFFFFF
        elif b.symbol in defined:
            out[b.address] = (defined[b.symbol] + b.addend) & 0xFFFFFFFF
    return out


def flat_addends(mo: MachO) -> dict[int, int]:
    """What the slots of a library hold whose names are looked up flat.

    The loader adds to a symbol what its slot holds. Of a name a library both
    defines and looks up flat, the linker leaves there what is neither the
    addend nor an address: the addend is put in.
    """
    if mo.filetype not in (C.MH_DYLIB, C.MH_BUNDLE):
        return {}
    return {b.address: b.addend & 0xFFFFFFFF for b in mo.binds()
            if b.library_ordinal == C.BIND_SPECIAL_DYLIB_FLAT_LOOKUP and not (b.lazy or b.weak)}


def _payload_offset(seg_recs: list[tuple[int, int, int, int, int, int]], addr: int) -> int:
    """Where a guest address falls in the concatenated segment payloads."""
    for vmaddr, _vmsize, data_off, data_size, _prot, _name in seg_recs:
        if vmaddr <= addr and addr + 4 <= vmaddr + data_size:
            return data_off + (addr - vmaddr)
    raise ValueError(f"bind target {addr:#x} has no segment payload behind it")


def build(mo: MachO) -> tuple[bytes, ImageStats]:
    string_table = _StringTable()

    segs = [s for s in mo.segments if s.segname != "__PAGEZERO" and s.vmsize]
    if not segs:
        raise ValueError("no loadable segments")

    vm_base = min(s.vmaddr for s in segs)
    vm_end = max(s.vmaddr + s.vmsize for s in segs)

    # __LINKEDIT holds only tables the runtime never touches; drop its payload
    # but keep the mapping so guest pointers into it stay resolvable.
    payloads: list[bytes] = []
    seg_recs: list[tuple[int, int, int, int, int, int]] = []
    payload_cursor = 0
    for s in segs:
        if s.segname == "__LINKEDIT":
            data = b""
        else:
            data = mo.data[s.fileoff : s.fileoff + s.filesize]
        prot = s.initprot & 7
        seg_recs.append(
            (s.vmaddr, s.vmsize, payload_cursor, len(data), prot, string_table.add(s.segname))
        )
        payloads.append(data)
        payload_cursor += len(data)

    sect_recs = [
        (s.addr, s.size, string_table.add(s.segname), string_table.add(s.sectname))
        for s in mo.sections
    ]

    local = local_definitions(mo)

    bind_recs = []
    for b in mo.binds():
        if not b.symbol:
            continue
        flags = 0
        if b.lazy:
            flags |= BIND_FLAG_LAZY
        if b.weak or b.address in local:
            flags |= BIND_FLAG_WEAK_COALESCE
        if b.flags & BIND_SYMBOL_FLAGS_WEAK_IMPORT:
            flags |= BIND_FLAG_WEAK_IMPORT
        if 1 <= b.library_ordinal <= len(mo.dylibs):
            lib = mo.dylibs[b.library_ordinal - 1].rsplit("/", 1)[-1]
        else:
            lib = SPECIAL_ORDINALS.get(b.library_ordinal, f"ordinal{b.library_ordinal}")
        bind_recs.append((b.address, string_table.add(b.symbol), string_table.add(lib), flags))
    bind_recs.sort()

    # What this image *defines*, for the images that bind to it -- and, for an
    # executable, for the runtime inside it that looks its own entry points up
    # by name.
    # A library's own name, which is what a bind in another image names it by.
    install_off = string_table.add(mo.install_name.rsplit("/", 1)[-1]) if mo.install_name else 0

    # Out of the export trie and not the symbol table: a library publishes
    # through the first. libswiftCore has 413 global symbols and 12,016
    # exports, and every Swift name an app binds to is among the second set
    # only. Addresses in the trie are relative to the image's base, which for
    # a library built at zero is the address itself.
    #
    # An executable's trie is read too, and used to be skipped on the grounds
    # that nothing links against an executable. Nothing does -- but a runtime
    # that resolves its own entry points by name asks its own image for them,
    # and dlsym is how it asks. Corona is one: every plugin it loads goes
    # through IOSLoader::SymbolLoader, which spells "luaopen_" .. the module
    # name and hands it to dlsym(RTLD_MAIN_ONLY). A guest that exports those
    # had this side with nowhere to look them up, so `require "network"`
    # failed and every frame after it threw.
    export_recs = sorted(
        (string_table.add(name), vm_base + addr) for name, addr in mo.exports()
    )

    # Where the loader has to add the slide. An executable is loaded at the
    # address it was built for, so its rebases are no-ops and it carries none;
    # a library is built at zero and every pointer inside it is one of these.
    rebase_recs = []
    if mo.filetype in (C.MH_DYLIB, C.MH_BUNDLE):
        rebase_recs = sorted({addr for addr, _type in mo.rebases()} | set(mo.classic_rebases()) | set(local))

    # The same span the lowering will accept, and not mo.function_starts raw.
    #
    # disassembler.functions() drops a start that lands outside CODE_SECTIONS,
    # because there are no lowered bytes for it; this table did not, so the
    # image advertised a function the code map had never heard of and the
    # verifier -- correctly -- refused the image over it. Four of the staged
    # apps have exactly one such start and it is the same one every time: the
    # first address of __TEXT,__stub_helper, named by the symbol table of an
    # app that has no LC_FUNCTION_STARTS. That is the lazy-binding helper: code
    # the linker wrote, but not a function of this program's, and nothing calls
    # it here because the loader binds every import itself.
    #
    # Three of the four had no image at all for want of this, and the fourth has
    # one only because it was built before the lowering stopped filtering to
    # __text.
    from .disassembler import code_ranges

    ranges = code_ranges(mo)
    starts = sorted(mo.function_starts)
    kept = [a for a in starts if any(lo <= a < hi for lo, hi in ranges)]
    dropped_starts = [a for a in starts if a not in set(kept)]
    func_recs = [a | (1 if a in mo.thumb_functions else 0) for a in kept]

    init_sec = mo.section("__DATA", "__mod_init_func")
    init_recs: list[int] = []
    if init_sec:
        raw = mo.section_data(init_sec)
        init_recs = list(struct.unpack_from(f"<{init_sec.size // 4}I", raw, 0))

    entry = mo.entry or 0
    flags = 0
    if entry & 1 or (entry & ~1) in mo.thumb_functions:
        flags |= FLAG_ENTRY_THUMB
    if mo.prebinding_fixes():
        flags |= FLAG_PREBINDING_ADDENDS
    entry &= ~1

    code_blob, pcmap_blob, pcmap_base, code_stats = build_code(mo)

    # The stand-ins this app is eligible for. Local symbols too -- stb_image is
    # compiled into the app, so its entry points are static and every one of
    # them is `t` rather than `T` in nm's answer.
    standin_recs: list[tuple[int, int]] = []
    seen_standin: set[str] = set()
    for s in mo.symbols:
        if s.is_stab or not s.name or s.name not in SUBSTITUTIONS:
            continue
        if (s.n_type & C.N_TYPE) != C.N_SECT or s.name in seen_standin:
            continue
        seen_standin.add(s.name)
        standin_recs.append(
            (s.value | (1 if s.is_thumb else 0), SUBSTITUTIONS[s.name])
        )
    # And the ones with no name, found by the hash of their own bytes.
    #
    # This is what reaches the code that actually costs a frame: an app is
    # stripped, its hot loops are local symbols, and the name table above
    # cannot see them. The function starts give the boundaries -- a function
    # runs from its own start to the next one -- and the hash over those bytes
    # is the whole of the claim. Keep in step with kStandinCodes in
    # core/include/ios32/standins.h and with substitutions_in in
    # rust/crates/ios32-image/src/writer.rs, which must produce the same bytes.
    if SUBSTITUTION_CODES:
        starts = sorted({f & ~1 for f in mo.function_starts})
        seen_code: set[int] = set()
        for i in range(len(starts) - 1):
            size = starts[i + 1] - starts[i]
            for want_hash, (want_size, sid) in SUBSTITUTION_CODES.items():
                if want_size != size or want_hash in seen_code:
                    continue
                # Through the segment that holds them. A function that
                # straddles a segment end, or one outside every segment, simply
                # does not match -- a gap, not a guess.
                body = None
                for seg in mo.segments:
                    if starts[i] < seg.vmaddr:
                        continue
                    off = starts[i] - seg.vmaddr
                    if off + size > seg.filesize:
                        continue
                    if seg.fileoff + off + size > len(mo.data):
                        continue
                    body = mo.data[seg.fileoff + off:seg.fileoff + off + size]
                    break
                if body is None or _fnv1a64(body) != want_hash:
                    continue
                seen_code.add(want_hash)
                standin_recs.append(
                    (starts[i] | (1 if starts[i] in mo.thumb_functions else 0), sid)
                )
                break

    standin_recs.sort()

    # ---- assemble
    str_data = string_table.data
    off = HEADER_SIZE
    off_seg = off
    off += len(seg_recs) * SEGMENT_SIZE
    off_sect = off
    off += len(sect_recs) * SECTION_SIZE
    off_bind = off
    off += len(bind_recs) * BIND_SIZE
    off_func = off
    off += len(func_recs) * FUNC_SIZE
    off_init = off
    off += len(init_recs) * INIT_SIZE
    off_export = off
    off += len(export_recs) * 8
    off_rebase = off
    off += len(rebase_recs) * 4
    off_str = off
    off += len(str_data)
    off = (off + 15) & ~15
    off_code = off
    off += len(code_blob)
    off_pcmap = off
    off += len(pcmap_blob)
    # A count and then the entries, so the table describes itself: it hangs off
    # one header word rather than the two a count-and-offset pair would cost.
    # Zero when there are none, which is what an image built before this word
    # meant anything reads as. See ImageHeader::off_standin.
    # Written even when empty, so that a count of zero -- looked at, nothing
    # to stand in for -- is a different answer from an offset of zero, which
    # is an image converted before the table existed. See ImageHeader.
    off_standin = off
    off += 4 + len(standin_recs) * 8
    off = (off + 15) & ~15
    off_payload = off

    header = struct.pack(
        "<8s16I",
        MAGIC,
        VERSION,
        flags,
        entry,
        vm_base,
        vm_end - vm_base,
        len(seg_recs),
        off_seg,
        len(sect_recs),
        off_sect,
        len(bind_recs),
        off_bind,
        len(func_recs),
        off_func,
        len(init_recs),
        off_init,
        off_str,
    )
    header += struct.pack(
        "<14I",
        len(str_data),
        len(code_blob) // RECORD_SIZE,
        off_code,
        pcmap_base,
        len(pcmap_blob) // 4,
        off_pcmap,
        # v3: what a library defines, where it has to be slid, and what it
        # calls itself. All zero for an executable.
        len(export_recs),
        off_export,
        len(rebase_recs),
        off_rebase,
        install_off,
        LOWERING,
        # v5: which slice this came from, and one word held back. The low byte
        # alone -- the top of a subtype carries capability bits rather than a
        # different processor. See ImageHeader.
        mo.cpusubtype & 0xFF,
        off_standin,
    )
    header = header.ljust(HEADER_SIZE, b"\0")
    assert len(header) == HEADER_SIZE

    out = bytearray(header)
    for vmaddr, vmsize, doff, dsize, prot, name_off in seg_recs:
        out += struct.pack("<6I", vmaddr, vmsize, off_payload + doff, dsize, prot, name_off)
    for addr, size, seg_off, sect_off in sect_recs:
        out += struct.pack("<4I", addr, size, seg_off, sect_off)
    for addr, sym_off, lib_off, bflags in bind_recs:
        out += struct.pack("<4I", addr, sym_off, lib_off, bflags)
    for f in func_recs:
        out += struct.pack("<I", f)
    for i in init_recs:
        out += struct.pack("<I", i)
    for sym_off, addr in export_recs:
        out += struct.pack("<2I", sym_off, addr)
    for a in rebase_recs:
        out += struct.pack("<I", a)
    out += str_data
    out += b"\0" * (off_code - len(out))
    out += code_blob
    out += pcmap_blob
    out += struct.pack("<I", len(standin_recs))
    for addr, sid in standin_recs:
        out += struct.pack("<2I", addr, sid)
    out += b"\0" * (off_payload - len(out))
    for p in payloads:
        out += p
    for addr, value in (local | flat_addends(mo)).items():
        struct.pack_into("<I", out, off_payload + _payload_offset(seg_recs, addr), value)

    stats = ImageStats(
        segments=len(seg_recs),
        sections=len(sect_recs),
        binds=len(bind_recs),
        rebases=len(mo.rebases()),
        funcs=len(func_recs),
        inits=len(init_recs),
        vm_base=vm_base,
        vm_size=vm_end - vm_base,
        payload_bytes=payload_cursor,
        entry=entry,
        entry_thumb=bool(flags & FLAG_ENTRY_THUMB),
        code=code_stats,
        dropped_starts=tuple(dropped_starts),
    )
    return bytes(out), stats


def unmapped_starts(mo: MachO, blob: bytes) -> tuple[list[int], list[int]]:
    """Function starts with no IR record, split into real holes and data labels.

    Not every entry in LC_FUNCTION_STARTS is a function. Mono's AOT module
    emits its module tables into __text behind global labels, so a Unity build
    lists `class_name_table`, `class_info_offsets` and `specific_trampolines`
    among the code; each is a name string or a blob of pointers, each is
    referenced exactly once and as data, and no control flow can arrive at one.

    What separates those from a start the recompiler failed to cover is whether
    a single instruction can be formed there at all, decoded the same way the
    code map would decode it -- in the instruction set the entry declares. A
    real function begins with a real instruction; all 34 such labels in one
    Unity build begin with a word that means nothing in ARM. Deciding it on
    whether the bytes decode in *either* set would excuse nothing, because
    almost any halfword is a legal Thumb instruction and `class_name_table`
    reads as `ldr r3, [r4, #0x44]`.
    """
    import capstone as cs

    n_func, off_func = struct.unpack_from("<2I", blob, 8 + 11 * 4)
    n_code, _off_code, pcmap_base, n_pcmap, off_pcmap = struct.unpack_from(
        "<5I", blob, 8 + 17 * 4
    )
    if not n_code:
        return [], []
    engines = {False: cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_ARM),
               True: cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)}

    def decodes(addr: int, thumb: bool) -> bool:
        try:
            data = mo.read(addr, 4)
        except ValueError:
            return False
        instruction = next(engines[thumb].disasm(data, addr, 1), None)
        return instruction is not None and instruction.id != 0

    holes: list[int] = []
    labels: list[int] = []
    for i in range(n_func):
        (raw,) = struct.unpack_from("<I", blob, off_func + i * FUNC_SIZE)
        addr = raw & ~1
        slot = addr - pcmap_base
        if slot >= 0 and slot // 2 < n_pcmap:
            (idx,) = struct.unpack_from("<I", blob, off_pcmap + (slot // 2) * 4)
            if idx != 0xFFFFFFFF and idx < n_code:
                continue
        (holes if decodes(addr, bool(raw & 1)) else labels).append(addr)
    return holes, labels


def verify(mo: MachO, blob: bytes) -> list[str]:
    """Re-read the container and cross-check it against the Mach-O.

    Catches payload misplacement, truncated segments and bad rebase targets --
    the failure modes that would otherwise show up as mystery crashes deep
    inside the interpreter.
    """
    problems: list[str] = []
    fields = struct.unpack_from("<8s16I", blob, 0)
    if fields[0] != MAGIC:
        return ["bad magic"]
    (
        _magic,
        version,
        _flags,
        entry,
        vm_base,
        vm_size,
        n_seg,
        off_seg,
        _n_sect,
        _off_sect,
        n_bind,
        off_bind,
        n_func,
        off_func,
        _n_init,
        _off_init,
        _off_str,
    ) = fields
    if version != VERSION:
        problems.append(f"version {version} != {VERSION}")

    # segment payloads must match the Mach-O byte for byte, bar the handful of
    # slots the build resolves against the image's own definitions
    local = local_definitions(mo)
    mapped: list[tuple[int, int]] = []
    for i in range(n_seg):
        vmaddr, vmsize, doff, dsize, _prot, _name = struct.unpack_from(
            "<6I", blob, off_seg + i * SEGMENT_SIZE
        )
        mapped.append((vmaddr, vmaddr + vmsize))
        if dsize == 0:
            continue
        got = blob[doff : doff + dsize]
        try:
            want = bytearray(mo.read(vmaddr, dsize))
        except ValueError:
            problems.append(f"segment {vmaddr:#x} not readable from Mach-O")
            continue
        # The one place the payload is deliberately not the Mach-O's own bytes;
        # see local_definitions(). Re-derived rather than proved here, so this
        # check still stands for every byte around them.
        for addr, value in (local | flat_addends(mo)).items():
            if vmaddr <= addr and addr + 4 <= vmaddr + dsize:
                struct.pack_into("<I", want, addr - vmaddr, value)
        if got != bytes(want):
            problems.append(f"segment {vmaddr:#x} payload mismatch ({dsize} bytes)")

    def is_mapped(a: int) -> bool:
        return any(lo <= a < hi for lo, hi in mapped)

    if not is_mapped(entry):
        problems.append(f"entry {entry:#x} outside mapped range")
    if vm_size == 0:
        problems.append("empty vm range")
    if vm_base != min(lo for lo, _ in mapped):
        problems.append("vm_base disagrees with segment table")

    # every bind target must land in a writable mapped page
    for i in range(n_bind):
        addr, _sym, _lib, _f = struct.unpack_from("<4I", blob, off_bind + i * BIND_SIZE)
        if not is_mapped(addr):
            problems.append(f"bind target {addr:#x} not mapped")
            break

    # every function start must be inside __text
    text = mo.section("__TEXT", "__text")
    if text:
        for i in range(n_func):
            (raw,) = struct.unpack_from("<I", blob, off_func + i * FUNC_SIZE)
            a = raw & ~1
            if not (text.addr <= a < text.addr + text.size):
                problems.append(f"function start {a:#x} outside __text")
                break

    # code tables: every function start that really is code must resolve through
    # the pc map, and every pc map entry must point at a real record
    (n_code, off_code, _pcmap_base, n_pcmap, off_pcmap) = struct.unpack_from(
        "<5I", blob, 8 + 17 * 4
    )
    if n_code:
        if off_code + n_code * RECORD_SIZE > len(blob):
            problems.append("code table out of bounds")
        if off_pcmap + n_pcmap * 4 > len(blob):
            problems.append("pc map out of bounds")
        holes, _labels = unmapped_starts(mo, blob)
        if holes:
            problems.append(f"{len(holes)} function starts have no IR record")

    # rebase targets should hold pointers that land inside the image
    bad_rebases = 0
    for addr, _rtype in mo.rebases():
        try:
            val = mo.u32(addr)
        except ValueError:
            bad_rebases += 1
            continue
        if val and not is_mapped(val & PTR_MASK):
            bad_rebases += 1
    if bad_rebases:
        problems.append(f"{bad_rebases} rebase targets hold out-of-image pointers")

    return problems


def main(argv: list[str] | None = None) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="m32-image", description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("--no-verify", action="store_true")
    args = ap.parse_args(argv)

    mo = MachO.from_file(args.binary)
    blob, st = build(mo)

    if not args.no_verify:
        problems = verify(mo, blob)
        if problems:
            print("\033[31mverification failed:\033[0m")
            for p in problems:
                print(f"  - {p}")
            return 1
        print("\033[32mverified\033[0m: payloads, entry, binds, function starts, rebases")

    with open(args.output, "wb") as fh:
        fh.write(blob)

    print(f"wrote {args.output}  ({len(blob):,} bytes)")
    if mo.fat_archs:
        print(f"  slice   : {mo.arch} (of {', '.join(mo.fat_archs)})")
    if mo.slice_note:
        print(f"  \033[33mnote\033[0m    : {mo.slice_note}")
    print(f"  vm      : {st.vm_base:#x} + {st.vm_size:,} ({st.vm_size / 1024:.1f} KB)")
    print(f"  entry   : {st.entry:#x} ({'Thumb' if st.entry_thumb else 'ARM'})")
    print(f"  segments: {st.segments}   sections: {st.sections}")
    print(f"  binds   : {st.binds}   rebases: {st.rebases} (slide=0, no-op)")
    if mo.objc_seed_note:
        print(f"  \033[33mnote\033[0m    : {mo.objc_seed_note}")
    if mo.objc_unreadable_classes:
        n = len(mo.objc_unreadable_classes)
        print(f"  \033[33mnote\033[0m    : {n} class list "
              f"{'entry' if n == 1 else 'entries'} could not be read "
              f"({', '.join(mo.objc_unreadable_classes[:3])}"
              f"{', ...' if n > 3 else ''})")
    print(f"  funcs   : {st.funcs}   initialisers: {st.inits}")
    c = st.code
    if c:
        cov = 100.0 * c["code_bytes"] / c["text_bytes"]
        print(f"  code    : {c['instructions']:,} IR records "
              f"({c['verified']:,} reached by control flow, "
              f"{c['unverified']:,} swept)")
        print(f"            {cov:.1f}% of __text is code; "
              f"{c['jump_tables']} jump tables resolved, "
              f"{c['unresolved_tables']} not")
        # An image with almost no code in it is not an image, and the line
        # above is the only place that says so -- everything else, including
        # the verifier, passes. An app that is armv6-era, has no
        # LC_FUNCTION_STARTS and is stripped builds at a fraction of a per
        # cent: neither source of function starts answers and there are no
        # seeds to descend from. It runs exactly one instruction and stops on
        # `no IR at pc` at its own entry point.
        #
        # Twenty per cent because the low end of a working image is nowhere
        # near it. Measured over the staged apps: 75.1% to 98.9%, with the
        # stripped armv6 kind at 80.6% once its seeds come from its
        # Objective-C metadata. Nothing sits between a fraction of one and 75%.
        if cov < 20.0:
            print(f"\033[31m  WARNING\033[0m: only {cov:.1f}% of __text became "
                  f"code. Function starts came from {mo.function_starts_source}; "
                  f"with {st.funcs} of them there is nothing to descend from "
                  f"and the app will stop on its own entry point.")
        # A switch whose table Mono's runtime builds has nothing to resolve, so
        # counting it above would read as a table this tool failed on.
        if c["absent_tables"]:
            print(f"            {c['absent_tables']} more dispatch through a "
                  f"table the image does not hold")
        todo = c["ops"].get("VFP_TODO", 0) + c["ops"].get("NEON_TODO", 0)
        unsup = c["ops"].get("UNSUPPORTED", 0)
        done = c["instructions"] - todo - unsup
        print(f"            lowered {done:,} "
              f"({100.0 * done / max(1, c['instructions']):.1f}%), "
              f"SIMD deferred {todo:,}, unsupported {unsup:,}")
        # Traps a compiler wrote in ARM's undefined space count as unsupported
        # above, which would otherwise read as lowering this tool still owes.
        if c["undefined"]:
            print(f"            of those, {c['undefined']:,} are encodings ARM "
                  f"leaves undefined")
        _holes, labels = unmapped_starts(mo, blob)
        if labels:
            print(f"            {len(labels)} function starts label data, "
                  f"not code")
        if c["mode_conflicts"]:
            print(f"  \033[33mwarning\033[0m: {c['mode_conflicts']} ARM/Thumb "
                  f"mode conflicts")
        # Said rather than dropped quietly: the whole image used to fail over
        # these, so a reader who remembers that failure should be able to see
        # what took its place.
        if st.dropped_starts:
            print("            %d function start%s outside every code section, "
                  "dropped: %s"
                  % (len(st.dropped_starts),
                     "" if len(st.dropped_starts) == 1 else "s",
                     ", ".join(f"{a:#x}" for a in st.dropped_starts[:4])))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

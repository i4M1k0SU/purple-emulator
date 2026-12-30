"""Minimal Mach-O reader for 32-bit ARM iOS executables.

Scope is deliberately narrow: what the Purple Emulator loader and static
recompiler need from an armv7/armv7s app binary. Not a general Mach-O library.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field

from . import constants as C

# Guest pointer width. Everything Purple Emulator targets is ILP32.
PTR_MASK = 0xFFFFFFFF


def uleb128(buf: bytes, pos: int) -> tuple[int, int]:
    result = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not b & 0x80:
            return result, pos
        shift += 7


def sleb128(buf: bytes, pos: int) -> tuple[int, int]:
    result = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        shift += 7
        if not b & 0x80:
            if b & 0x40:
                result |= -(1 << shift)
            return result, pos


def cstr(buf: bytes, pos: int) -> str:
    end = buf.index(b"\0", pos)
    return buf[pos:end].decode("utf-8", "replace")


@dataclass
class Section:
    sectname: str
    segname: str
    addr: int
    size: int
    offset: int
    align: int
    flags: int
    reserved1: int
    reserved2: int

    @property
    def type(self) -> int:
        return self.flags & C.SECTION_TYPE

    @property
    def full_name(self) -> str:
        return f"{self.segname},{self.sectname}"


@dataclass
class Segment:
    segname: str
    vmaddr: int
    vmsize: int
    fileoff: int
    filesize: int
    maxprot: int
    initprot: int
    flags: int
    sections: list[Section] = field(default_factory=list)


@dataclass
class Symbol:
    name: str
    n_type: int
    n_sect: int
    n_desc: int
    value: int

    @property
    def is_undefined(self) -> bool:
        return (self.n_type & C.N_TYPE) == C.N_UNDF

    @property
    def is_external(self) -> bool:
        return bool(self.n_type & C.N_EXT)

    @property
    def is_stab(self) -> bool:
        return bool(self.n_type & C.N_STAB)

    @property
    def is_thumb(self) -> bool:
        return bool(self.n_desc & C.N_ARM_THUMB_DEF)

    @property
    def library_ordinal(self) -> int:
        """Of a two-level image: 254 and 255 are no library's number."""
        nth = (self.n_desc >> 8) & 0xFF
        return {0xFE: C.BIND_SPECIAL_DYLIB_FLAT_LOOKUP, 0xFF: C.BIND_SPECIAL_DYLIB_MAIN_EXECUTABLE}.get(nth, nth)


@dataclass
class DiceEntry:
    offset: int          # file offset
    length: int
    kind: int

    @property
    def kind_name(self) -> str:
        return C.DICE_KIND.get(self.kind, f"UNKNOWN({self.kind})")


@dataclass
class BindEntry:
    address: int
    symbol: str
    library_ordinal: int
    type: int
    addend: int
    flags: int
    lazy: bool
    weak: bool
    # A classic bind names its symbol by index, so the symbol is known whatever
    # its name is: where the image defines it, with the Thumb bit a pointer to
    # it carries, or None when it does not. What answers a bind whose symbol
    # has no name left to look up; see local_definitions in image.py.
    definition: int | None = None


# Which slice of a universal binary to read, best first: the same order, for the
# same reasons, as SLICE_ORDER in rust/crates/ios32-macho/src/lib.rs, which is
# the reader an image is built by. The slices of one app are the same program
# compiled for each processor the developer named, so the choice is which of
# them to run. armv7s first: it is the slice an iPhone 5 chose, and what the
# compiler was allowed in it beyond armv7 -- the hardware divide and VFPv4's
# fused multiply-add -- is lowered as the rest is. armv7 next. armv6 last,
# because its floating point predates VFPv3 and saves registers with
# `fldmiax`/`fstmdbx`. That is not a detail -- it leaves 198 instructions on one
# app's reached path unlowered where the armv7 slice of the same app leaves
# none.
_SLICE_ORDER = (C.CPU_SUBTYPE_ARM_V7S, C.CPU_SUBTYPE_ARM_V7, C.CPU_SUBTYPE_ARM_V6)


def _uleb(b: bytes, i: int) -> tuple[int, int]:
    """DWARF's variable-length integer, and the trie's."""
    r = 0
    shift = 0
    while True:
        c = b[i]
        i += 1
        r |= (c & 0x7F) << shift
        shift += 7
        if not c & 0x80:
            return r, i


class MachO:
    def __init__(self, data: bytes, path: str = "<memory>"):
        self.path = path
        self.fat_archs: list[str] = []
        # Which slices of a universal binary were passed over and why; see
        # _pick_slice. Empty for a thin file and for a whole best slice.
        self.slice_note: str = ""
        if len(data) < 28:
            raise ValueError("file too small to be Mach-O")
        magic = struct.unpack_from("<I", data, 0)[0]
        if magic in (C.FAT_MAGIC, C.FAT_CIGAM):
            self._pick_slice(data, path)
            return
        self.data = data
        if magic != C.MH_MAGIC:
            raise ValueError(f"not a little-endian 32-bit Mach-O (magic={magic:#x})")

        (
            _,
            self.cputype,
            self.cpusubtype,
            self.filetype,
            self.ncmds,
            self.sizeofcmds,
            self.flags,
        ) = struct.unpack_from("<7I", data, 0)

        self.segments: list[Segment] = []
        self.sections: list[Section] = []
        self.dylibs: list[str] = []          # index 0 == library ordinal 1
        # What a library calls itself, which is the name the images that bind
        # to it use. Empty for an executable.
        self.install_name: str = ""
        self.weak_dylibs: set[int] = set()
        self.symbols: list[Symbol] = []
        self.indirect_symbols: list[int] = []
        self.function_starts: list[int] = []
        self.thumb_functions: set[int] = set()
        self.function_starts_source = "none"
        # What the Objective-C fallback could not read, when it was asked.
        self.objc_seed_note: str = ""
        self.objc_unreadable_classes: list[str] = []
        self.dice: list[DiceEntry] = []
        self.uuid: bytes | None = None
        self.entry: int | None = None
        self.min_os: str | None = None
        self.sdk: str | None = None
        self.encryption: tuple[int, int, int] | None = None
        self.cmd_counts: dict[int, int] = {}
        self._dyld_info: tuple[int, ...] | None = None
        self._dysymtab: tuple[int, ...] | None = None

        self._parse_load_commands()
        self._parse_symtab()
        self._parse_function_starts()
        self._parse_dice()

    # ------------------------------------------------------------------- fat

    def _ranked_slices(self, data: bytes) -> list[tuple[str, bytes]]:
        """The 32-bit ARM slices of a universal binary, best first, named as the
        container names them.

        A slice is an entire Mach-O file that happens to begin part-way into
        the container, and every file offset inside it is measured from its own
        start. Narrowing the buffer to it is therefore the whole of the work:
        the symbol table, the dyld opcode streams and the section payloads all
        land where the rest of this reader already looks for them, with no
        offset left to adjust and none to forget.
        """
        count = struct.unpack_from(">I", data, 4)[0]
        candidates: list[tuple[int, str, bytes]] = []
        for i in range(count):
            cputype, cpusubtype, offset, size, _align = struct.unpack_from(
                ">2i3I", data, 8 + i * 20
            )
            # The top byte of a subtype carries capability bits rather than a
            # different processor, so the name comes from the low byte alone.
            sub = cpusubtype & 0xFF
            self.fat_archs.append(
                C.CPU_SUBTYPE_NAMES.get(sub, f"cpu{cputype}.{cpusubtype}")
            )
            if cputype != C.CPU_TYPE_ARM:
                continue
            if offset + size > len(data):
                raise ValueError(f"fat slice {self.fat_archs[-1]} runs past the file")
            candidates.append((sub, self.fat_archs[-1], data[offset : offset + size]))

        if not candidates:
            raise ValueError(
                f"universal binary with no 32-bit ARM slice: {', '.join(self.fat_archs)}"
            )
        rank = {sub: i for i, sub in enumerate(_SLICE_ORDER)}
        # sorted() is stable, so two slices of one rank keep the container's order.
        ranked = sorted(candidates, key=lambda c: rank.get(c[0], len(_SLICE_ORDER)))
        return [(name, payload) for _sub, name, payload in ranked]

    def _pick_slice(self, data: bytes, path: str) -> None:
        """Become the best slice that can be used.

        Cracks of this era were lipo'd together by hand: the slice a container
        calls armv7 can be a copy of its armv6 slice cut short of its own
        __LINKEDIT, while the armv6 slice beside it is whole. The
        slices are one program compiled twice, so another that reads is the
        same app. A slice still encrypted is passed over the same way and taken
        only when no other will do, so that the refusal still names it. As
        core/src/lower/macho.cpp's pickSlice.
        """
        ranked = self._ranked_slices(data)
        archs = list(self.fat_archs)
        first_error: Exception | None = None
        passed: list[str] = []
        spare: MachO | None = None
        for name, payload in ranked:
            try:
                one = MachO(payload, path)
            except (ValueError, struct.error, IndexError) as e:
                first_error = first_error or e
                passed.append(f"the {name} slice cannot be read ({e})")
                continue
            if not one.is_encrypted:
                self.__dict__.update(one.__dict__)
                self.fat_archs = archs
                if passed:
                    self.slice_note = "; ".join(passed) + f"; the {name} slice is used"
                return
            passed.append(f"the {name} slice is still encrypted")
            spare = spare or one
        if spare is None:
            raise first_error
        self.__dict__.update(spare.__dict__)
        self.fat_archs = archs

    # ---------------------------------------------------------------- header

    @property
    def arch(self) -> str:
        return C.CPU_SUBTYPE_NAMES.get(self.cpusubtype & 0xFF, f"arm?{self.cpusubtype}")

    @property
    def is_pie(self) -> bool:
        return bool(self.flags & 0x00200000)

    @property
    def flag_names(self) -> list[str]:
        return [n for bit, n in C.MH_FLAGS if self.flags & bit]

    @property
    def is_encrypted(self) -> bool:
        return self.encryption is not None and self.encryption[2] != 0

    # -------------------------------------------------------- load commands

    def _parse_load_commands(self) -> None:
        pos = 28
        entry_is_file_offset = False
        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack_from("<2I", self.data, pos)
            self.cmd_counts[cmd] = self.cmd_counts.get(cmd, 0) + 1
            body = self.data[pos : pos + cmdsize]

            if cmd == C.LC_SEGMENT:
                self._parse_segment(body, pos)
            elif cmd == C.LC_ID_DYLIB:
                # Read to its NUL in the file, not in the command, as dyld
                # read a library's name; see MachO::parseLoadCommands.
                self.install_name = cstr(self.data, pos + struct.unpack_from("<I", body, 8)[0])
            elif cmd in (C.LC_LOAD_DYLIB, C.LC_LOAD_WEAK_DYLIB, C.LC_REEXPORT_DYLIB):
                name_off = struct.unpack_from("<I", body, 8)[0]
                self.dylibs.append(cstr(self.data, pos + name_off))
                if cmd == C.LC_LOAD_WEAK_DYLIB:
                    self.weak_dylibs.add(len(self.dylibs))  # 1-based ordinal
            elif cmd == C.LC_SYMTAB:
                self._symtab = struct.unpack_from("<4I", body, 8)
            elif cmd == C.LC_DYSYMTAB:
                self._dysymtab = struct.unpack_from("<18I", body, 8)
            elif cmd in (C.LC_DYLD_INFO, C.LC_DYLD_INFO_ONLY):
                self._dyld_info = struct.unpack_from("<10I", body, 8)
            elif cmd == C.LC_FUNCTION_STARTS:
                self._func_starts_cmd = struct.unpack_from("<2I", body, 8)
            elif cmd == C.LC_DATA_IN_CODE:
                self._dice_cmd = struct.unpack_from("<2I", body, 8)
            elif cmd == C.LC_UUID:
                self.uuid = body[8:24]
            elif cmd == C.LC_VERSION_MIN_IPHONEOS:
                ver, sdk = struct.unpack_from("<2I", body, 8)
                self.min_os = _fmt_version(ver)
                self.sdk = _fmt_version(sdk)
            elif cmd == C.LC_ENCRYPTION_INFO:
                self.encryption = struct.unpack_from("<3I", body, 8)
            elif cmd == C.LC_MAIN:
                self.entry = struct.unpack_from("<Q", body, 8)[0]
                entry_is_file_offset = True
            elif cmd == C.LC_UNIXTHREAD:
                # ARM_THREAD_STATE: 17 uint32 (r0-r12, sp, lr, pc, cpsr)
                regs = struct.unpack_from("<17I", body, 16)
                self.entry = regs[15]

            pos += cmdsize

        # LC_MAIN names main() as a file offset; LC_UNIXTHREAD names an
        # address. dyld enters an LC_MAIN image at `mach_header + entryoff`,
        # so the two commands arrive here meaning different things and only
        # one of them is already a pc. See MachO::parseLoadCommands in
        # core/src/lower/macho.cpp, which has to agree with this.
        if entry_is_file_offset and self.entry is not None:
            for seg in self.segments:
                if seg.fileoff == 0 and seg.filesize > 0:
                    self.entry += seg.vmaddr
                    break

    def _parse_segment(self, body: bytes, _pos: int) -> None:
        segname = body[8:24].rstrip(b"\0").decode()
        vmaddr, vmsize, fileoff, filesize, maxprot, initprot, nsects, flags = (
            struct.unpack_from("<8I", body, 24)
        )
        seg = Segment(segname, vmaddr, vmsize, fileoff, filesize, maxprot, initprot, flags)
        off = 56
        for _ in range(nsects):
            sectname = body[off : off + 16].rstrip(b"\0").decode()
            ssegname = body[off + 16 : off + 32].rstrip(b"\0").decode()
            (addr, size, offset, align, _reloff, _nreloc, sflags, r1, r2) = (
                struct.unpack_from("<9I", body, off + 32)
            )
            sec = Section(sectname, ssegname, addr, size, offset, align, sflags, r1, r2)
            seg.sections.append(sec)
            self.sections.append(sec)
            off += 68
        self.segments.append(seg)

    # -------------------------------------------------------------- symbols

    def _parse_symtab(self) -> None:
        if not hasattr(self, "_symtab"):
            return
        symoff, nsyms, stroff, _strsize = self._symtab
        for i in range(nsyms):
            off = symoff + i * 12
            n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from(
                "<IBBhI", self.data, off
            )
            name = cstr(self.data, stroff + n_strx) if n_strx else ""
            self.symbols.append(Symbol(name, n_type, n_sect, n_desc, n_value))

        if self._dysymtab:
            indirectsymoff = self._dysymtab[12]
            nindirectsyms = self._dysymtab[13]
            self.indirect_symbols = list(
                struct.unpack_from(f"<{nindirectsyms}I", self.data, indirectsymoff)
            )

    def symbol_map(self) -> dict[int, Symbol]:
        """address -> defined symbol (thumb bit already stripped from value)."""
        out: dict[int, Symbol] = {}
        for s in self.symbols:
            if s.is_stab or s.is_undefined or not s.name:
                continue
            out.setdefault(s.value & ~1, s)
        return out

    # ------------------------------------------------------ function starts

    def _parse_function_starts(self) -> None:
        """Populates function_starts (thumb bit stripped) and thumb_functions.

        The stream is ULEB128 deltas from __TEXT.vmaddr. On ARM the low bit of
        each resulting address is the Thumb flag, so this alone gives the
        decode mode for every function even in a fully stripped binary.
        """
        dataoff, datasize = getattr(self, "_func_starts_cmd", (0, 0))
        if datasize:
            text_seg = self.segment("__TEXT")
            addr = text_seg.vmaddr if text_seg else 0
            buf = self.data[dataoff : dataoff + datasize]
            pos = 0
            while pos < len(buf):
                delta, pos = uleb128(buf, pos)
                if delta == 0:
                    break
                addr += delta
                self.function_starts.append(addr & ~1)
                if addr & 1:
                    self.thumb_functions.add(addr & ~1)
            self.function_starts_source = "LC_FUNCTION_STARTS"
        if not self.function_starts:
            self._function_starts_from_symtab()
        # And a third source, wherever the first one is missing. See
        # _function_starts_from_objc: LC_FUNCTION_STARTS is complete by
        # construction and nothing can add to it, but the symtab's inventory is
        # only what was not stripped, and a stripped image of that era has
        # nothing else *except* its Objective-C metadata.
        if self.function_starts_source != "LC_FUNCTION_STARTS":
            self._function_starts_from_objc()
            self._function_starts_from_local_pointers()

    def _function_starts_from_symtab(self) -> None:
        """The same inventory for images that predate LC_FUNCTION_STARTS.

        The load command only arrived with iOS 4, so nothing built before then
        has one, and without a substitute such an image has no function
        boundaries at all -- no seeds for recursive descent, so no code. What
        it does have is LC_SYMTAB, which carries the identical two facts: a
        symbol defined in a code section is a function entry, and its
        N_ARM_THUMB_DEF bit is that function's decode mode. These older
        toolchains leave the low bit of n_value clear and put the mode solely
        in n_desc, so the address is taken as written.

        This is weaker only where a binary has been stripped; what survives is
        exact, and gaps are harmless because the entries that remain still
        bound the code between them.
        """
        code_sects = {
            i + 1
            for i, s in enumerate(self.sections)
            if s.flags & C.S_ATTR_PURE_INSTRUCTIONS
            and (s.flags & C.SECTION_TYPE) == C.S_REGULAR
        }
        seen: set[int] = set()
        for s in self.symbols:
            if s.is_stab or s.n_sect not in code_sects:
                continue
            if (s.n_type & C.N_TYPE) != C.N_SECT:
                continue
            addr = s.value & ~1
            if addr in seen:
                continue
            seen.add(addr)
            self.function_starts.append(addr)
            if s.is_thumb:
                self.thumb_functions.add(addr)
        self.function_starts.sort()
        if self.function_starts:
            self.function_starts_source = "LC_SYMTAB"

    def _function_starts_from_objc(self) -> None:
        """What is left when an image predates iOS 4 *and* has been stripped.

        Such an image -- armv6+armv7 fat, no LC_FUNCTION_STARTS, and a symbol
        table holding its undefined names, a stab and __mh_execute_header --
        has both sources above answer nothing, and an image with no seeds has
        no code: a few IR records over the whole of __text, and the app stops
        on its own entry point with `no IR at pc`.

        Its Objective-C metadata is untouched, because the runtime reads it at
        launch and stripping cannot remove it: its classes and methods, each
        method_t carrying its IMP with the Thumb flag in the low bit --
        the same two facts LC_FUNCTION_STARTS carries, in the place the
        runtime keeps them. That is not the whole of the code, but a method is
        a function entry beyond argument, and recursive descent reaches the
        helpers from there.

        Only where LC_FUNCTION_STARTS is missing. That command is complete by
        construction and nothing here could add to it; the symtab's inventory
        is merely what survived, so this is merged into it rather than
        replacing it.

        Imported inside the function because objc32 reads this module: the
        dependency runs one way and this keeps it that way.
        """
        try:
            from .objc32 import ObjCImage
            objc = ObjCImage(self)
        except Exception as e:
            # Said, because this is the last of the three sources and an image
            # that gets nothing from it has no seeds at all -- and the caller
            # of this used to be the only place that knew, in a bare
            # `except: return` that made "no metadata" and "metadata this could
            # not read" the same silent answer.
            self.objc_seed_note = f"Objective-C metadata unreadable: {e}"
            return
        self.objc_unreadable_classes = list(objc.unreadable_classes)
        seen = set(self.function_starts)
        added = 0
        for holder in list(objc.classes) + list(objc.categories):
            for m in list(holder.methods) + list(holder.class_methods):
                addr = m.addr & ~1
                if not addr or addr in seen:
                    continue
                seen.add(addr)
                self.function_starts.append(addr)
                if m.is_thumb:
                    self.thumb_functions.add(addr)
                added += 1
        if not added:
            return
        self.function_starts.sort()
        self.function_starts_source = (
            "ObjC metadata" if self.function_starts_source == "none"
            else self.function_starts_source + " + ObjC metadata")

    def _function_starts_from_local_pointers(self) -> None:
        """The entry point's way to `main`, and every pointer of its kind.

        crt1's `start` reaches main through a non-lazy pointer whose indirect
        entry says INDIRECT_SYMBOL_LOCAL: the slot holds a local address, with
        the Thumb flag in its low bit. In a binary that is stripped and
        armv6-era, whose main is Thumb, no other source names main -- it is
        not a method, and the entry is `start`. So `start`'s range ran on over
        its literal pool and through main, main was swept as ARM, and such a
        guest stopped on `svcge` at main's first halfword.

        A local pointer into a code section is a function entry: nothing else
        a linker emits is reached through one. Only where LC_FUNCTION_STARTS
        is missing, for the reason _function_starts_from_objc gives, and an
        address already claimed keeps the mode it was claimed with.
        """
        code = [(sec.addr, sec.addr + sec.size) for sec in self.sections
                if sec.flags & C.S_ATTR_PURE_INSTRUCTIONS
                and (sec.flags & C.SECTION_TYPE) == C.S_REGULAR]
        seen = set(self.function_starts)
        added = 0
        for sec in self.sections:
            if (sec.flags & C.SECTION_TYPE) != C.S_NON_LAZY_SYMBOL_POINTERS:
                continue
            for i in range(sec.size // 4):
                slot = sec.reserved1 + i
                if slot >= len(self.indirect_symbols):
                    break
                idx = self.indirect_symbols[slot]
                if not idx & C.INDIRECT_SYMBOL_LOCAL or idx & C.INDIRECT_SYMBOL_ABS:
                    continue
                try:
                    word = self.u32(sec.addr + i * 4)
                except ValueError:
                    continue
                thumb = bool(word & 1)
                addr = word & ~1
                # An ARM entry is word-aligned; anything else is not one.
                if not thumb and addr & 3:
                    continue
                if addr in seen or not any(lo <= addr < hi for lo, hi in code):
                    continue
                seen.add(addr)
                self.function_starts.append(addr)
                if thumb:
                    self.thumb_functions.add(addr)
                added += 1
        if not added:
            return
        self.function_starts.sort()
        self.function_starts_source = (
            "local pointers" if self.function_starts_source == "none"
            else self.function_starts_source + " + local pointers")

    def _parse_dice(self) -> None:
        if not hasattr(self, "_dice_cmd"):
            return
        dataoff, datasize = self._dice_cmd
        for i in range(datasize // 8):
            offset, length, kind = struct.unpack_from("<IHH", self.data, dataoff + i * 8)
            self.dice.append(DiceEntry(offset, length, kind))

    # ---------------------------------------------------------- dyld opcodes

    def _exports_from_symtab(self) -> list[tuple[str, int]]:
        """What an image with no LC_DYLD_INFO publishes: its symbol table.

        The trie arrived with iOS 4.3's dyld, and before it dyld's classic
        loader answered dlsym from the external symbols defined in a section,
        less the private externs. ShiVa 3D's runtime finds each of a game's
        compiled AI models that way on its own executable -- four entry points
        for each model -- and an iOS 3 executable has no trie to find them in.
        Addresses are relative to the first segment, as the trie's are, with
        the thumb bit from N_ARM_THUMB_DEF. Kept in step with MachO::exports in
        core/src/lower/macho.cpp.
        """
        segs = [s for s in self.segments if s.segname != "__PAGEZERO" and s.vmsize]
        if not segs:
            return []
        base = min(s.vmaddr for s in segs)
        out: list[tuple[str, int]] = []
        for s in self.symbols:
            if s.is_stab or not s.is_external or s.n_type & C.N_PEXT:
                continue
            if (s.n_type & C.N_TYPE) != C.N_SECT or not s.name or s.value < base:
                continue
            out.append((s.name, ((s.value | (1 if s.is_thumb else 0)) - base) & 0xFFFFFFFF))
        out.sort()
        return out

    def exports(self) -> list[tuple[str, int]]:
        """[(symbol, address)] out of the export trie.

        A library's symbol table is not where it publishes. libswiftCore has
        413 global symbols and a 540 KB trie, and every Swift name the app
        binds to -- `__TZvOs7Process5_argcVs5Int32` among them -- is in the
        second and not the first. The trie is a prefix tree: each node carries
        the terminal for the name spelled by the path to it, then a byte of
        child count and one edge per child.
        """
        if not self._dyld_info:
            return self._exports_from_symtab()
        export_off, export_size = self._dyld_info[8], self._dyld_info[9]
        if not export_size:
            return []
        blob = self.data[export_off : export_off + export_size]
        out: list[tuple[str, int]] = []
        # Iterative rather than recursive: a trie deep enough to overflow the
        # stack is a trie this has no business trusting either way, and the
        # bound below is what says so.
        stack = [(0, "")]
        seen = 0
        while stack:
            off, prefix = stack.pop()
            if off >= len(blob):
                continue
            seen += 1
            if seen > 1 << 22:
                raise ValueError("export trie does not end")
            term, p = _uleb(blob, off)
            if term:
                q = p
                flags, q = _uleb(blob, q)
                kind = flags & C.EXPORT_SYMBOL_FLAGS_KIND_MASK
                if flags & C.EXPORT_SYMBOL_FLAGS_REEXPORT:
                    # Another library's symbol under this name. Nothing here
                    # re-exports, and following one needs the other image.
                    pass
                elif kind == C.EXPORT_SYMBOL_FLAGS_KIND_ABSOLUTE:
                    pass
                else:
                    addr, q = _uleb(blob, q)
                    if flags & C.EXPORT_SYMBOL_FLAGS_STUB_AND_RESOLVER:
                        _resolver, q = _uleb(blob, q)
                    out.append((prefix, addr))
            p += term
            if p >= len(blob):
                continue
            count = blob[p]
            p += 1
            for _ in range(count):
                end = blob.index(b"\0", p)
                label = blob[p:end].decode("utf-8", "replace")
                p = end + 1
                child, p = _uleb(blob, p)
                stack.append((child, prefix + label))
        out.sort()
        return out

    def classic_rebases(self) -> list[int]:
        """The pointers into itself of a library of before the rebase stream: its local relocations', and the
        pointer sections' that the indirect table calls local. Kept in step with MachO::classic_rebases in Rust."""
        if self._dyld_info or not self._dysymtab:
            return []
        out = set()
        at, count = self._dysymtab[16], self._dysymtab[17]
        for i in range(count):
            addr, info = struct.unpack_from("<2I", self.data, at + 8 * i)
            if addr & 0x80000000:
                if (addr >> 28) & 3 == 2 and not (addr >> 24) & 0xF:
                    out.add(addr & 0xFFFFFF)
            elif (info >> 25) & 3 == 2 and not info >> 28 and info & 0xFFFFFF:
                out.add(addr)
        for sec in self.sections:
            if sec.flags & C.SECTION_TYPE not in (C.S_NON_LAZY_SYMBOL_POINTERS, C.S_LAZY_SYMBOL_POINTERS):
                continue
            for i, idx in enumerate(self.indirect_symbols[sec.reserved1:sec.reserved1 + sec.size // 4]):
                if idx & C.INDIRECT_SYMBOL_LOCAL and not idx & C.INDIRECT_SYMBOL_ABS:
                    out.add(sec.addr + 4 * i)
        return sorted(out)

    def rebases(self) -> list[tuple[int, int]]:
        """Returns [(address, type)] from the rebase opcode stream."""
        if not self._dyld_info:
            return []
        off, size = self._dyld_info[0], self._dyld_info[1]
        buf = self.data[off : off + size]
        out: list[tuple[int, int]] = []
        pos = 0
        rtype = 0
        seg_index = 0
        seg_offset = 0

        def emit(count: int, skip: int) -> None:
            nonlocal seg_offset
            base = self.segments[seg_index].vmaddr
            for _ in range(count):
                out.append(((base + seg_offset) & PTR_MASK, rtype))
                seg_offset = (seg_offset + 4 + skip) & PTR_MASK

        while pos < len(buf):
            byte = buf[pos]
            pos += 1
            op = byte & C.REBASE_OPCODE_MASK
            imm = byte & C.REBASE_IMMEDIATE_MASK
            if op == C.REBASE_OPCODE_DONE:
                break
            elif op == C.REBASE_OPCODE_SET_TYPE_IMM:
                rtype = imm
            elif op == C.REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
                seg_index = imm
                seg_offset, pos = uleb128(buf, pos)
                seg_offset &= PTR_MASK
            elif op == C.REBASE_OPCODE_ADD_ADDR_ULEB:
                # ld64 encodes backwards moves as a ULEB that wraps modulo
                # 2**ptrsize, so this addition must wrap too.
                delta, pos = uleb128(buf, pos)
                seg_offset = (seg_offset + delta) & PTR_MASK
            elif op == C.REBASE_OPCODE_ADD_ADDR_IMM_SCALED:
                seg_offset = (seg_offset + imm * 4) & PTR_MASK
            elif op == C.REBASE_OPCODE_DO_REBASE_IMM_TIMES:
                emit(imm, 0)
            elif op == C.REBASE_OPCODE_DO_REBASE_ULEB_TIMES:
                count, pos = uleb128(buf, pos)
                emit(count, 0)
            elif op == C.REBASE_OPCODE_DO_REBASE_ADD_ADDR_ULEB:
                delta, pos = uleb128(buf, pos)
                emit(1, delta)
            elif op == C.REBASE_OPCODE_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB:
                count, pos = uleb128(buf, pos)
                skip, pos = uleb128(buf, pos)
                emit(count, skip)
            else:
                raise ValueError(f"bad rebase opcode {op:#x}")
        return out

    def binds(self) -> list[BindEntry]:
        """All binds: regular + weak + lazy, flattened."""
        if not self._dyld_info:
            return self._classic_binds()
        _ro, _rs, bo, bs, wo, ws, lo, ls = self._dyld_info[0:8]
        out: list[BindEntry] = []
        out += self._bind_stream(self.data[bo : bo + bs], lazy=False, weak=False)
        out += self._bind_stream(self.data[wo : wo + ws], lazy=False, weak=True)
        out += self._bind_stream(self.data[lo : lo + ls], lazy=True, weak=False)
        return out

    def _classic_binds(self) -> list[BindEntry]:
        """The same list for images that predate the bind opcode streams.

        Before LC_DYLD_INFO, dyld learned where the imports went from two
        places in LC_DYSYMTAB, and an image that has neither stream still has
        both. Nothing can be inferred from the words already in the slots: a
        lazy pointer starts out aimed at dyld_stub_binding_helper, a non-lazy
        one at zero, and an external relocation's slot holds only its addend.
        """
        return self._indirect_binds() + self._reloc_binds()

    def _indirect_binds(self) -> list[BindEntry]:
        """Function and data pointers, from the indirect symbol table.

        A pointer section's `reserved1` is where its run of indirect entries
        begins, one per slot, and each entry is either an index into the symbol
        table or a marker saying the slot already holds a local address that
        wants nothing but rebasing -- which the entry point relies on, since it
        reaches main through a non-lazy pointer of exactly that kind.

        The stub sections carry a run of their own naming the same symbols, but
        a stub is code that loads its lazy pointer and branches through it, so
        the pointer is the only site that wants writing.
        """
        untouchable = C.INDIRECT_SYMBOL_LOCAL | C.INDIRECT_SYMBOL_ABS
        out: list[BindEntry] = []
        for sec in self.sections:
            stype = sec.flags & C.SECTION_TYPE
            if stype not in (C.S_NON_LAZY_SYMBOL_POINTERS,
                             C.S_LAZY_SYMBOL_POINTERS):
                continue
            lazy = stype == C.S_LAZY_SYMBOL_POINTERS
            for i in range(sec.size // 4):
                slot = sec.reserved1 + i
                if slot >= len(self.indirect_symbols):
                    break
                idx = self.indirect_symbols[slot]
                if idx & untouchable or idx >= len(self.symbols):
                    continue
                out.append(self._classic_bind(sec.addr + i * 4,
                                              self.symbols[idx], lazy))
        return out

    def _reloc_binds(self) -> list[BindEntry]:
        """Data references to imported symbols, from the external relocations.

        Everything the indirect table cannot describe arrives here: the
        __objc_classrefs and superclass slots that name a framework class, and
        the isa of every constant string. Those are what the ObjC bridge needs
        most, so an image whose relocations went unread has traps for its
        functions and nothing at all for its classes.
        """
        if not self._dysymtab:
            return []
        extreloff, nextrel = self._dysymtab[14], self._dysymtab[15]
        out: list[BindEntry] = []
        for i in range(nextrel):
            addr, info = struct.unpack_from("<2I", self.data, extreloff + i * 8)
            # A scattered relocation reuses the address word for its own
            # fields and is never external, so it names no symbol to bind.
            if addr & 0x80000000:
                continue
            if not (info >> 27) & 1:
                continue  # section-relative: a rebase, and the slide is zero
            symbolnum = info & 0xFFFFFF
            if symbolnum >= len(self.symbols):
                continue
            b = self._classic_bind(addr, self.symbols[symbolnum], lazy=False)
            # The slot of an external relocation holds its addend, and dyld
            # adds the symbol to it: `construction vtable + 12` in a VTT.
            # Signed, as the C++ carries it.
            try:
                raw = struct.unpack("<I", self.read(addr, 4).ljust(4, b"\0"))[0]
            except ValueError:
                raw = 0
            if self.flags & C.MH_PREBOUND:
                raw = self._prebinding_addend(self.symbols[symbolnum], raw) & 0xFFFFFFFF
            b.addend = raw - (1 << 32) if raw & 0x80000000 else raw
            out.append(b)
        return out

    def prebinding_fixes(self) -> int:
        """How many external relocations of a prebound image point at a symbol
        it defines itself and read differently under _prebinding_addend than
        as the slot whole. Kept in step with MachO::prebindingFixes."""
        if not self.flags & C.MH_PREBOUND or not self._dysymtab:
            return 0
        extreloff, nextrel = self._dysymtab[14], self._dysymtab[15]
        n = 0
        for i in range(nextrel):
            addr, info = struct.unpack_from("<2I", self.data, extreloff + i * 8)
            if addr & 0x80000000 or not (info >> 27) & 1:
                continue
            symbolnum = info & 0xFFFFFF
            if symbolnum >= len(self.symbols):
                continue
            sym = self.symbols[symbolnum]
            if (sym.n_type & C.N_TYPE) != C.N_SECT:
                continue
            try:
                slot = struct.unpack("<I", self.read(addr, 4))[0]
            except (ValueError, struct.error):
                continue
            if self._prebinding_addend(sym, slot) & 0xFFFFFFFF != slot:
                n += 1
        return n

    def _prebinding_addend(self, sym: Symbol, slot: int) -> int:
        """The addend in a prebound image's slot, the way dyld takes it out.

        The slot holds the address prebinding worked out -- the symbol where
        it was found, plus the addend -- and dyld takes n_value back off. A
        symbol the image defines itself is the case that shows: read as the
        addend, the definition's own address put each vtable entry at twice
        its address. Kept in step with MachO::prebindingAddend in macho.cpp.
        """
        here = (sym.n_type & C.N_TYPE) == C.N_SECT
        if here and sym.n_desc & C.N_WEAK_DEF:
            in_section = slot == sym.value
            if not in_section and 1 <= sym.n_sect <= len(self.sections):
                s = self.sections[sym.n_sect - 1]
                in_section = s.addr <= slot < s.addr + s.size
            if not in_section:
                return 0
            return slot - sym.value - (1 if sym.is_thumb else 0)
        if here and sym.is_thumb:
            return slot - (sym.value + 1)
        return slot - sym.value

    def _classic_bind(self, addr: int, sym: Symbol, lazy: bool) -> BindEntry:
        # The addend of a classic bind sits in the slot rather than in a
        # table. An indirect pointer's is zero, and a lazy one holds its
        # binding helper's address, which is no addend; _reloc_binds() reads
        # the slot for an external relocation, the one kind that carries one.
        flags = C.BIND_SYMBOL_FLAGS_WEAK_IMPORT if sym.n_desc & C.N_WEAK_REF else 0
        # The symbol the table's index names, when the image defines it: the
        # test local_definitions makes of a symbol it finds by name.
        definition = None
        if (not sym.is_stab and sym.is_external
                and (sym.n_type & C.N_TYPE) == C.N_SECT):
            definition = sym.value | (1 if sym.is_thumb else 0)
        # An image that was linked flat names no library of any symbol.
        ordinal = sym.library_ordinal if self.flags & C.MH_TWOLEVEL else C.BIND_SPECIAL_DYLIB_FLAT_LOOKUP
        return BindEntry(addr, sym.name, ordinal,
                         C.BIND_TYPE_POINTER, 0, flags, lazy, False, definition)

    def _bind_stream(self, buf: bytes, *, lazy: bool, weak: bool) -> list[BindEntry]:
        out: list[BindEntry] = []
        pos = 0
        symbol = ""
        flags = 0
        btype = C.BIND_TYPE_POINTER
        addend = 0
        lib_ord = 0
        seg_index = 0
        seg_offset = 0

        def emit(skip: int = 0) -> None:
            nonlocal seg_offset
            base = self.segments[seg_index].vmaddr
            out.append(
                BindEntry(
                    (base + seg_offset) & PTR_MASK,
                    symbol,
                    lib_ord,
                    btype,
                    addend,
                    flags,
                    lazy,
                    weak,
                )
            )
            seg_offset = (seg_offset + 4 + skip) & PTR_MASK

        while pos < len(buf):
            byte = buf[pos]
            pos += 1
            op = byte & C.BIND_OPCODE_MASK
            imm = byte & C.BIND_IMMEDIATE_MASK
            if op == C.BIND_OPCODE_DONE:
                # lazy streams use DONE as a per-entry terminator, keep going
                if not lazy:
                    break
            elif op == C.BIND_OPCODE_SET_DYLIB_ORDINAL_IMM:
                lib_ord = imm
            elif op == C.BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB:
                lib_ord, pos = uleb128(buf, pos)
            elif op == C.BIND_OPCODE_SET_DYLIB_SPECIAL_IMM:
                lib_ord = (imm | 0xF0) - 0x100 if imm else 0
            elif op == C.BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM:
                flags = imm
                symbol = cstr(buf, pos)
                pos += len(symbol) + 1
            elif op == C.BIND_OPCODE_SET_TYPE_IMM:
                btype = imm
            elif op == C.BIND_OPCODE_SET_ADDEND_SLEB:
                addend, pos = sleb128(buf, pos)
            elif op == C.BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB:
                seg_index = imm
                seg_offset, pos = uleb128(buf, pos)
                seg_offset &= PTR_MASK
            elif op == C.BIND_OPCODE_ADD_ADDR_ULEB:
                delta, pos = uleb128(buf, pos)
                seg_offset = (seg_offset + delta) & PTR_MASK
            elif op == C.BIND_OPCODE_DO_BIND:
                emit()
            elif op == C.BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB:
                delta, pos = uleb128(buf, pos)
                emit(delta)
            elif op == C.BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED:
                emit(imm * 4)
            elif op == C.BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB:
                count, pos = uleb128(buf, pos)
                skip, pos = uleb128(buf, pos)
                for _ in range(count):
                    emit(skip)
            else:
                raise ValueError(f"bad bind opcode {op:#x}")
        return out

    # ---------------------------------------------------------------- lookup

    def segment(self, name: str) -> Segment | None:
        for s in self.segments:
            if s.segname == name:
                return s
        return None

    def section(self, segname: str, sectname: str) -> Section | None:
        for s in self.sections:
            if s.segname == segname and s.sectname == sectname:
                return s
        return None

    def stub_sections(self) -> list[Section]:
        """Every symbol-stub section, whatever the linker chose to call it.

        The name has changed across toolchains -- __symbolstub1, __symbol_stub4,
        __picsymbolstub4 -- while the section type never has, so matching on the
        type is what keeps an older image's imports from looking like calls into
        nothing.
        """
        return [
            s for s in self.sections
            if (s.flags & C.SECTION_TYPE) == C.S_SYMBOL_STUBS and s.reserved2
        ]

    def section_containing(self, addr: int) -> Section | None:
        for s in self.sections:
            if s.addr <= addr < s.addr + s.size:
                return s
        return None

    def read(self, addr: int, size: int) -> bytes:
        """Read `size` bytes at virtual address `addr`."""
        for seg in self.segments:
            if seg.segname == "__PAGEZERO":
                continue
            if seg.vmaddr <= addr < seg.vmaddr + seg.vmsize:
                delta = addr - seg.vmaddr
                if delta + size > seg.filesize:
                    # zero-fill tail (__bss/__common)
                    avail = max(0, seg.filesize - delta)
                    off = seg.fileoff + delta
                    return self.data[off : off + avail] + b"\0" * (size - avail)
                off = seg.fileoff + delta
                return self.data[off : off + size]
        raise ValueError(f"address {addr:#x} not mapped")

    def u32(self, addr: int) -> int:
        return struct.unpack("<I", self.read(addr, 4))[0]

    def cstring(self, addr: int) -> str:
        if addr == 0:
            return ""
        out = bytearray()
        while True:
            chunk = self.read(addr + len(out), 32)
            nul = chunk.find(b"\0")
            if nul >= 0:
                out += chunk[:nul]
                break
            out += chunk
            if len(out) > 4096:
                break
        return out.decode("utf-8", "replace")

    def section_data(self, sec: Section) -> bytes:
        if sec.type == C.S_ZEROFILL:
            return b"\0" * sec.size
        return self.data[sec.offset : sec.offset + sec.size]

    @classmethod
    def from_file(cls, path: str) -> "MachO":
        with open(path, "rb") as fh:
            return cls(fh.read(), path)


def _fmt_version(v: int) -> str:
    return f"{v >> 16}.{(v >> 8) & 0xFF}.{v & 0xFF}"

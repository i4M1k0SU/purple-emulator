"""Shared disassembly pass over a 32-bit ARM image.

Function boundaries and ARM/Thumb mode come from LC_FUNCTION_STARTS where the
image has one and from LC_SYMTAB where it does not, and literal pools / jump
tables come from LC_DATA_IN_CODE, so this needs no heuristics.
"""

from __future__ import annotations

import bisect
import sys
from dataclasses import dataclass
from typing import Iterator

from .macho import MachO


@dataclass
class Function:
    addr: int
    end: int
    thumb: bool

    @property
    def size(self) -> int:
        return self.end - self.addr


# The sections of __TEXT that hold code the linker records function starts in.
# __text is nearly all of it; the rest are where a compiler puts the pieces it
# wants kept apart -- static constructors, coalesced template bodies, startup
# code -- and each is ordinary ARM like any other.
#
# s3e_code is Marmalade's: the game the engine's loader runs is linked into it,
# ARM with no attribute, symbol or function start. See functions().
CODE_SECTIONS = ("__text", "__StaticInit", "__textcoal_nt", "__text_startup",
                 "__constructor", "__destructor", "s3e_code")


def code_ranges(mo: MachO) -> list[tuple[int, int]]:
    """Every span of __TEXT a function start may point into."""
    out = []
    for name in CODE_SECTIONS:
        sec = mo.section("__TEXT", name)
        if sec is not None and sec.size:
            out.append((sec.addr, sec.addr + sec.size))
    # And a later Marmalade's: a regular __TEXT,__symbolstub1, no type and no
    # attribute, beside an s3e_data. A real one is a stub section and says so
    # in its type. As the C++ does it.
    sec = mo.section("__TEXT", "__symbolstub1")
    if sec is not None and sec.size and (sec.flags & 0xFF) == 0 and \
            mo.section("__S3E_DATA", "s3e_data") is not None:
        out.append((sec.addr, sec.addr + sec.size))
    return sorted(out)


def initialisers(mo: MachO) -> dict[int, bool]:
    """The initialisers are entry points too, and are the only ones some of
    them have. `__mod_init_func` holds the address of every C++ static
    constructor, and an Xcode of this era put those bodies in
    `__TEXT,__StaticInit` -- a section LC_FUNCTION_STARTS does not describe at
    all. An image can have several and the linker record none of them, and
    then nothing is lowered there and none runs: a std::map one of them builds
    stays the zeroed bytes of __bss, and _Rb_tree_decrement walks into a null
    link on the first lookup. The low bit of each pointer is the Thumb bit, which is the only
    place these functions' instruction set is written down.
    """
    import struct

    sec = mo.section("__DATA", "__mod_init_func")
    if sec is None or not sec.size:
        return {}
    # Asked for rather than assumed: the suite hands this a stand-in that
    # answers for a single page and nothing else, and a code map built over one
    # has no initialisers to find.
    read = getattr(mo, "section_data", None)
    if read is None:
        return {}
    raw = read(sec)
    out: dict[int, bool] = {}
    for (p,) in struct.iter_unpack("<I", raw[: sec.size // 4 * 4]):
        if p:
            out[p & ~1] = bool(p & 1)
    return out


def functions(mo: MachO) -> list[Function]:
    """A function start is a function start wherever the linker put it. The
    filter used to be `__text` alone, which drops every C++ static constructor
    an Xcode of this era emitted: those go in `__TEXT,__StaticInit`, and one
    app has seven of them. None was lowered, so none ran -- and the std::map
    they were there to build stayed the zeroed bytes of __bss, which is what
    made _Rb_tree_decrement walk into a null link and stop the launch. The
    verifier has been saying so all along in its own words: "function start
    0x4c940 outside __text".
    """
    ranges = code_ranges(mo)
    if not ranges:
        return []
    inits = initialisers(mo)
    # And the entry point, which is a function start by definition and was the
    # one address never asked for. It is covered for free wherever
    # LC_FUNCTION_STARTS or the symbol table names it, which is nearly every
    # app -- and one that is stripped and armv6-era shows what the omission
    # costs: its seeds come from its Objective-C metadata, and `main` is not a
    # method, so with most of __text lowered the app still stops on `no IR at
    # pc` at its own entry. The low bit is the Thumb flag,
    # the same as everywhere else here.
    #
    # Asked for rather than assumed, like initialisers() above: the suite hands
    # this a stand-in that answers for a single page and has no entry point at
    # all.
    entry = {}
    if getattr(mo, "entry", None):
        at = mo.entry & ~1
        if any(lo <= at < hi for lo, hi in ranges):
            entry[at] = bool(mo.entry & 1) or at in getattr(
                mo, "thumb_functions", ())
    named = ({a for a in mo.function_starts
              if any(lo <= a < hi for lo, hi in ranges)}
             | {a for a in inits
                if any(lo <= a < hi for lo, hi in ranges)}
             | set(entry))
    # A code section nothing names a function in, whose first word is an ARM
    # `push {..., lr}`, starts with a function: Marmalade's s3e_code, which its
    # loader enters there and nothing else describes. One such game stopped on
    # "no IR at pc" as the loader called in. As the C++ builder does it.
    import struct
    read = getattr(mo, "read", None)
    for lo, hi in ranges:
        if read is None or any(lo <= a < hi for a in named):
            continue
        try:
            w0, w1 = struct.unpack("<2I", read(lo, 8))
        except Exception:
            continue
        # Or one pc-relative load ahead of the push, as the later Marmalade's
        # entry begins: `ldr r0, [pc, #0x8c]; push {r4, lr}`.
        push0 = (w0 & 0xFFFF4000) == 0xE92D4000
        push1 = ((w0 & 0x0F7F0000) == 0x051F0000 and (w0 >> 28) == 0xE and
                 (w1 & 0xFFFF4000) == 0xE92D4000)
        if push0 or push1:
            named.add(lo)
    starts = sorted(named)
    out = []
    for i, a in enumerate(starts):
        # The end is the next start, but never past the section this one is in:
        # two code sections are not contiguous, and a function that ran to the
        # start of the next one would swallow whatever lies between.
        here = next(hi for lo, hi in ranges if lo <= a < hi)
        end = min(starts[i + 1], here) if i + 1 < len(starts) else here
        # inits first, then the entry, then the map: each of the three knows
        # its own mode and the map only knows what some other source told it.
        if a in inits:
            thumb = inits[a]
        elif a in entry:
            thumb = entry[a]
        else:
            thumb = a in mo.thumb_functions
        out.append(Function(a, end, thumb))
    return out


def stubs(mo: MachO) -> list[Function]:
    """Symbol stubs, which live outside __text and are not function starts.

    Each is a short ARM sequence ending in a load into pc that jumps through
    the pointer the loader filled with an import trap, so decoding them is what
    turns a guest call to an imported function into a named ImportTrap rather
    than a dead end.
    """
    out = []
    for sec in mo.stub_sections():
        size = sec.reserved2
        out += [
            Function(sec.addr + i * size, sec.addr + (i + 1) * size, thumb=False)
            for i in range(sec.size // size)
        ]
    return out


# gcc's Thumb switch helpers, by entry width, entry signedness, and the scale
# applied to an entry to get an address. The case count sits at the head of the
# table in the same width as an entry.
SWITCH_TABLE_FORMS = {
    "switchu8": (1, False, 2),
    "switch8": (1, True, 2),
    "switch16": (2, True, 2),
    "switch32": (4, True, 1),
}

# The helpers themselves, as gcc's libgcc for armv6 has them: ARM, each one the
# same words in every image that links it. What a helper is called is the
# linker's to keep or drop; what it does is these.
SWITCH_HELPER_CODE = {
    "switchu8": (0xE55EC001, 0xE150000C, 0x37DE0000, 0x27DE000C, 0xE08EC080,
                 0xE12FFF1C),
    "switch8": (0xE55EC001, 0xE150000C, 0x319E00D0, 0x219E00DC, 0xE08EC080,
                0xE12FFF1C),
    "switch16": (0xE15EC0B1, 0xE150000C, 0xE08E0080, 0x31D000F1, 0xE08EC08C,
                 0x21DC00F1, 0xE08EC080, 0xE12FFF1C),
    "switch32": (0xE51EC001, 0xE150000C, 0xE08E0100, 0x35900003, 0xE08EC10C,
                 0x259C0003, 0xE08EC000, 0xE12FFF1C),
}


def switch_helpers(mo: MachO) -> dict[int, str]:
    """Where the switch helpers live in this image, and which form each reads.

    A switch in armv6-era code compiles to `blx ___switch8` with the table laid
    out immediately after the call, and the helper reaches it through lr, so
    control never comes back to the instruction after the branch. Both halves
    of that matter: walking on into the table decodes it as instructions, and
    the case bodies behind it are reachable by nothing else at all.

    By name where the image kept one, and by its machine code where it did
    not: a symbol table stripped down to what the binary exports has no
    `___switch8` in it, and every table in the image was then read as code --
    two table bytes can read as Thumb `bl`s into the middle of ARM
    functions, and the walk from them claim thousands of ARM
    instructions as Thumb. Looked for at the words of __text and only where
    no symbol names the address, as the C++ does it.
    """
    import struct

    named = mo.symbol_map()
    out = {
        addr: sym.name.lstrip("_")
        for addr, sym in named.items()
        if sym.name.lstrip("_") in SWITCH_TABLE_FORMS
    }
    sec = mo.section("__TEXT", "__text")
    read = getattr(mo, "section_data", None)
    if sec is None or not sec.size or read is None:
        return out
    raw = read(sec)
    for kind, words in SWITCH_HELPER_CODE.items():
        code = struct.pack(f"<{len(words)}I", *words)
        at = raw.find(code)
        while at >= 0:
            addr = sec.addr + at
            if not addr & 3 and addr not in named:
                out[addr] = kind
            at = raw.find(code, at + 1)
    return out


def executable_range(mo: MachO) -> tuple[int, int]:
    """Address span the pc map has to cover: __text plus the stub sections."""
    seg = mo.segment("__TEXT")
    return (seg.vmaddr, seg.vmaddr + seg.vmsize) if seg else (0, 0)


def data_in_code_addrs(mo: MachO) -> set[int]:
    """Byte addresses inside __text that are data, not instructions."""
    text_seg = mo.segment("__TEXT")
    if text_seg is None:
        return set()
    out: set[int] = set()
    for d in mo.dice:
        va = text_seg.vmaddr + d.offset  # dice offsets are file offsets, slide 0
        out.update(range(va, va + d.length))
    return out


class Disassembler:
    def __init__(self, mo: MachO):
        import capstone as cs

        self.cs = cs
        self.mo = mo
        self.arm = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_ARM)
        self.thumb = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)
        for md in (self.arm, self.thumb):
            md.detail = True
            md.skipdata = True
        self.dice = data_in_code_addrs(mo)
        self.functions = functions(mo)
        self.stubs = stubs(mo)
        self.switch_helpers = switch_helpers(mo)

    def iter_function(self, fn: Function) -> Iterator:
        md = self.thumb if fn.thumb else self.arm
        try:
            code = self.mo.read(fn.addr, fn.size)
        except ValueError:
            return
        for instruction in md.disasm(code, fn.addr):
            if instruction.address in self.dice:
                continue
            yield instruction

    def __iter__(self) -> Iterator[tuple[Function, object]]:
        for fn in self.functions:
            for instruction in self.iter_function(fn):
                yield fn, instruction


class CodeMap:
    """Exact instruction map built by recursive descent from every function start.

    A linear sweep between consecutive LC_FUNCTION_STARTS entries also swallows
    the constant pools clang parks after a function's last instruction, and
    decoding those as ARM produces convincing nonsense -- coprocessor
    instructions, writes to PC. Following control flow instead separates code
    from data exactly, with no heuristics: seeds come from LC_FUNCTION_STARTS,
    jump table targets come from LC_DATA_IN_CODE.
    """

    # Instructions after which control does not fall through.
    _TERMINATORS = {"b", "bx", "bxj", "udf", "trap", "tbb", "tbh"}
    # Instructions that write their first operand, which with pc there are
    # branches: `mov pc, r12`, `add pc, r12, #1`, `ldr pc, [sp], #4`. In ARM
    # each of them changes the instruction set by the address's bit 0 (in
    # Thumb the load does), so what follows one is no more the same set's
    # code than what follows a `bx`.
    _WRITE_FIRST = {"mov", "mvn", "add", "adc", "sub", "sbc", "rsb", "rsc", "and", "orr", "eor", "bic",
                    "lsl", "lsr", "asr", "ror", "rrx", "ldr"}

    def __init__(self, dis: "Disassembler", compact: bool = False):
        self.dis = dis
        self.mo = dis.mo
        # `compact` holds each reached instruction as a _Slim rather than as
        # capstone's object, which copies the 1,864-byte detail union of every
        # architecture capstone knows into each one: 4.6 KB an instruction, so
        # a big app's walk wanted more memory than the Mac had and its swap
        # filled the disk. The walk itself reads the fresh decode; only the
        # look-backs and the caller read the stored one, and those decode it
        # again. The image builder leaves it off, so its records cannot move.
        self._compact = compact
        self._it_of: dict[int, int] = {}     # covered addr -> its `it`, compact
        self._full_cache: dict[tuple[int, bool], object] = {}
        self.instructions: dict[int, object] = {}   # addr -> capstone instruction
        self.thumb_at: dict[int, bool] = {}  # addr -> decode mode
        self.mode_conflicts: list[int] = []
        self.jump_tables: dict[int, list[int]] = {}  # tbb/tbh addr -> targets
        self.table_source: dict[int, str] = {}       # "dice" or "cmp"
        self.table_bytes: set[int] = set()           # inline table data
        self.unresolved_tables: list[int] = []
        self.unverified: set[int] = set()            # from the linear sweep
        self.undefined: set[int] = set()             # reached, but no encoding
        # Word read by a pc-relative load -> the instruction set of the load,
        # which is the only witness to the mode of the code the pool sits in.
        self.literal_words: dict[int, bool] = {}
        self._pool_pending: list[int] = []           # literals awaiting an exit
        # Addresses a walked `adr` takes: data, where a pool's exit would be.
        self.adr_named: set[int] = set()
        # Address ranges holding the arms of a switch whose jump table is not
        # in the image, and the arm entries already handed to the walk.
        self._arm_spans: list[tuple[int, int]] = []
        self._taken_back: set[int] = set()  # see _arm_entries_from_sweep
        self._arm_seeds: set[int] = set()
        self.absent_tables = 0
        # IT-aware decodings waiting to be visited; see _build.
        self._it_decoded: dict[int, object] = {}
        # Covered addr -> the `it` whose block covers it, in either mode, and
        # the words a swept load names. See _constants_are_no_it_blocks.
        self._it_start: dict[int, int] = {}
        self._swept_literals: set[int] = set()
        self.it_blocks = 0
        self._fn_starts = [f.addr for f in dis.functions]
        # Whether the functions are every function there is, each with its
        # instruction set: LC_FUNCTION_STARTS is that by construction, and
        # nothing rebuilt from a symbol table or from metadata is. See _descend.
        self._starts_complete = getattr(dis.mo, "function_starts_source", "") == "LC_FUNCTION_STARTS"
        self._dice_by_start = {
            dis.mo.segment("__TEXT").vmaddr + d.offset: d for d in dis.mo.dice
        }
        self._build()

    # `it` sets the condition for the next 1-4 instructions, and capstone only
    # knows that if it decodes them in the same session as the `it` itself.
    _IT_RE = None  # set below, after the module-level regex exists

    def _decode_one(self, addr: int, thumb: bool, *, undefined: bool = False):
        """The decode at `addr`, or None.

        `undefined` asks for capstone's `.byte` filler in place of None where
        the encoding has no name, which is what a caller that already knows the
        address is code wants. A caller that is guessing does not: the guess
        would be a record asserting an undefined instruction sits in the middle
        of a constant pool.
        """
        # An instruction covered by an IT block was already decoded with its
        # condition attached. Re-decoding it alone would lose that.
        if thumb:
            cached = self._it_decoded.get(addr)
            if cached is not None:
                return cached
            start = self._it_of.get(addr)
            if start is not None:
                return self._covered(addr, start)
        return self._decode_alone(addr, thumb, undefined)

    def _decode_alone(self, addr: int, thumb: bool, undefined: bool):
        md = self.dis.thumb if thumb else self.dis.arm
        try:
            code = self.mo.read(addr, 4)
        except ValueError:
            return None
        for instruction in md.disasm(code, addr):
            return instruction if (instruction.id or undefined) else None
        return None

    def _covered(self, addr: int, start: int):
        """`addr` as the IT block at `start` decodes it."""
        for b in self._decode_it_block(start)[1:]:
            if b.address == addr:
                return b
        return None

    def _decode_it_block(self, addr: int) -> list:
        """Decode an IT instruction together with the instructions it covers.

        Decoding one instruction at a time loses the IT state entirely: capstone
        renders `POPNE {r4,r7,pc}` as a plain `POP`, which then looks like an
        unconditional return and truncates the function right there. Everything
        after it becomes unreachable. The whole block has to come out of a
        single disassembly session.
        """
        md = self.dis.thumb
        try:
            code = self.mo.read(addr, 24)
        except ValueError:
            return []
        out = []
        for instruction in md.disasm(code, addr):
            if instruction.id == 0:
                break
            out.append(instruction)
            # `it` plus at most four conditional instructions.
            if len(out) >= 5:
                break
        return out

    def _park_it_block(self, block: list) -> None:
        """Hold the decodings an IT block gives the instructions it covers.

        The first block to cover an address keeps it. Compact mode keeps only
        which `it` that was, and _decode_one decodes the block again from it,
        which gives back the same instruction.
        """
        for b in block[1:]:
            self._it_start.setdefault(b.address, block[0].address)
            if self._compact:
                self._it_of.setdefault(b.address, block[0].address)
            else:
                self._it_decoded.setdefault(b.address, b)

    def _keep(self, instruction, thumb: bool, alone: bool = False):
        """What is stored for a decode just made. A compact one remembers how
        it was made, because an address decoded on its own before a block
        came to cover it keeps that decode -- a function's first `push`
        straight after an IT block reads unconditionally in one and as
        `pushvc` in the other. Nothing parks the address in between: a block
        parks only what lies behind it. The `it` itself is always alone."""
        if not self._compact:
            return instruction
        it = None if alone or not thumb else self._it_of.get(instruction.address)
        return _Slim(self, instruction, thumb, it)

    def full(self, addr: int):
        """The capstone instruction at a reached address, whichever mode."""
        instruction = self.instructions[addr]
        return instruction.full() if isinstance(instruction, _Slim) else instruction

    def _full(self, addr: int, thumb: bool, it: int | None):
        key = (addr, thumb, it)
        instruction = self._full_cache.get(key)
        if instruction is None:
            if len(self._full_cache) >= 64:
                self._full_cache.clear()
            instruction = (self._covered(addr, it) if it is not None
                    else self._decode_alone(addr, thumb, True))
            self._full_cache[key] = instruction
        return instruction

    def _build(self) -> None:
        seeds = self.dis.functions + self.dis.stubs
        work: list[tuple[int, bool]] = [(f.addr, f.thumb) for f in seeds]
        self._known_starts = {f.addr for f in seeds}
        # The entry point last, which means first: _descend pops from the end,
        # a byte already decoded keeps the mode it was first decoded in, and
        # the entry's mode is the one to be wrong about last.
        #
        # Being a seed is not enough on its own. The seeds are sorted by
        # address and the entry is usually among the lowest, so it was drained
        # near the end -- after every other seed had had its say about the
        # bytes around it. A Clutch dump whose only seeds come from damaged
        # Objective-C metadata can have a garbage IMP that claims as a Thumb
        # function the `bne` in the middle of `start`'s argv loop; decoding it
        # as Thumb covers those bytes first, the ARM walk from the entry
        # arrives to find them taken and stops, and the app dies on
        # "unsupported IR op" before running an instruction of its own. One
        # conflict, at the only address where a conflict is fatal.
        #
        # Pushed again rather than moved: it is already in `seeds` for its end
        # address, and the duplicate pop finds its own work done and agrees
        # with itself, which costs nothing and counts no conflict.
        entry = getattr(self.mo, "entry", None)
        if entry:
            for f in self.dis.functions:
                if f.addr == entry & ~1:
                    work.append((f.addr, f.thumb))
                    break
        # Pool exits and switch arms are settled between drains, never during
        # one, so the run of constants a stub sits behind is measured against
        # everything the walk knows rather than against whatever it happened to
        # have read by the time the address came off the stack.
        while work:
            self._descend(work)
            work = self._pool_exits() + self._jump_table_arms()

    def _descend(self, work: list[tuple[int, bool]], over_sweep: bool = False) -> None:
        cs = self.dis.cs
        known_starts = self._known_starts
        lo, hi = executable_range(self.mo)

        while work:
            addr, thumb = work.pop()
            if not (lo <= addr < hi):
                continue
            # Never inside a listed function in the other instruction set. A
            # branch that names its target in its encoding keeps the set (`b`,
            # `bl`, `cbz`) or lands at a function start in the other one
            # (`blx`), and a start is a seed in its own right; a walk that
            # arrives mid-function in the other set is decoding data. Flurry's
            # -O0 Thumb branches to a label LLVM left past its last
            # instruction, into its constant pool, and falls through `mov pc,
            # r1` into its jump tables; both read as Thumb `bl`s into ARM
            # methods. Walked first -- seeds come off the stack from the top --
            # those bytes kept the Thumb reading, and a guest that links it
            # came back from a `release` into a Thumb `movs` that ran on to an
            # undefined word in another method's pool.
            if self._starts_complete:
                i = bisect.bisect_right(self._fn_starts, addr) - 1
                if i >= 0 and addr < self.dis.functions[i].end and \
                        self.dis.functions[i].thumb != thumb:
                    continue
            if addr in self.instructions:
                # A walk started from the sweep's own evidence may take back
                # what the sweep guessed in the other mode, and never what
                # control flow reached. See _arm_entries_from_sweep.
                if over_sweep and addr in self.unverified and self.thumb_at[addr] != thumb:
                    del self.instructions[addr]
                    del self.thumb_at[addr]
                    self.unverified.discard(addr)
                    self._taken_back.add(addr)
                else:
                    if self.thumb_at[addr] != thumb:
                        self.mode_conflicts.append(addr)
                    continue
            if addr in self.dis.dice or addr in self.table_bytes:
                continue
            # A constant a pc-relative load in this same walk has already named
            # is data, whatever it happens to decode as. Stepping over it keeps
            # the descent alive across the pool, which is the difference
            # between covering Mono's trampoline table and stopping at the
            # first entry whose constant does not decode: the table is thousands
            # of five-word stubs, each with its constant sitting in the fall-
            # through of a `blx`, and one bad decode used to orphan every stub
            # after it. A known function start is left to its own seed -- it
            # carries the instruction set the pool cannot tell us.
            if addr in self.literal_words:
                nxt = addr
                while nxt in self.literal_words:
                    nxt += 4
                if nxt not in known_starts:
                    work.append((nxt, thumb))
                continue
            instruction = self._decode_one(addr, thumb, undefined=True)
            if instruction is None:
                continue
            # An encoding capstone will not name is still code here: something
            # branched to this address or fell into it. ARM's undefined space
            # is where a compiler puts a trap, and Mono's interface-method
            # thunks end their table walk with one for the case where no entry
            # matched. Recording it keeps the guest's report honest -- an
            # undefined instruction rather than a jump into a hole -- and it
            # terminates the walk for the same reason `udf` does.
            if instruction.id == 0:
                self.instructions[addr] = self._keep(instruction, thumb)
                self.thumb_at[addr] = thumb
                self.undefined.add(addr)
                continue
            self._note_literal(instruction, thumb)
            self._note_adr(instruction, thumb)

            # An IT block has to be decoded as a unit, then every instruction in
            # it re-queued so its own successors are followed normally.
            if thumb and _IT_RE.match(instruction.mnemonic.split(".")[0]):
                block = self._decode_it_block(addr)
                if len(block) > 1:
                    self.it_blocks += 1
                    # The covered instructions are parked in the cache rather
                    # than recorded here. Recording them now would make the
                    # "already seen" test at the top of this loop skip them,
                    # and their own branch targets would never be followed --
                    # which is exactly how `ble` inside an IT block lost the
                    # block it jumps to.
                    self._park_it_block(block)
                    self.instructions[addr] = self._keep(block[0], True, alone=True)
                    self.thumb_at[addr] = True
                    work.append((block[0].address + block[0].size, True))
                    continue

            self.instructions[addr] = self._keep(instruction, thumb)
            self.thumb_at[addr] = thumb

            stem = instruction.mnemonic.split(".")[0]
            base = _strip_cond(stem)
            uncond = instruction.cc in (0, 15)  # capstone: 0 invalid, 15 == AL

            # Direct branch targets stay inside this traversal; calls do not,
            # because every call target is already a seed.
            #
            # cbz/cbnz name the register first and the target second, unlike
            # every other branch -- reading operand 0 for them silently drops
            # the target and leaves whole basic blocks unvisited.
            if base in ("cbz", "cbnz"):
                if len(instruction.operands) > 1 and \
                        instruction.operands[1].type == cs.arm.ARM_OP_IMM:
                    work.append((instruction.operands[1].imm & ~1, thumb))
            elif base in ("b", "bl", "blx"):
                if instruction.operands and instruction.operands[0].type == cs.arm.ARM_OP_IMM:
                    target = instruction.operands[0].imm & ~1
                    if base == "b":
                        work.append((target, thumb))
                    elif target in self.dis.switch_helpers:
                        kind = self.dis.switch_helpers[target]
                        for t in self._switch_helper_targets(instruction, kind):
                            work.append((t, thumb))
                        continue
                    elif target not in known_starts:
                        # A call to something LC_FUNCTION_STARTS never listed:
                        # a symbol stub or a compiler-generated thunk. blx also
                        # toggles the instruction set.
                        work.append((target, not thumb if base == "blx" else thumb))
            # A call through a register a literal loaded just before it --
            # `ldr rN, [pc, #x]; mov lr, pc; bx rN`, or `ldr rN, [pc, #x];
            # blx rN` -- names its target as plainly as a `bl` does, with the
            # instruction set in the literal's low bit. See
            # _literal_call_target.
            if not thumb:
                lit = self._literal_call_target(instruction)
                if lit is not None and lit[0] not in known_starts:
                    work.append(lit)
            if base in ("tbb", "tbh"):
                for t in self._table_targets(instruction, base):
                    work.append((t, thumb))
            elif base == "add" and not thumb and instruction.op_str.startswith("pc,"):
                for t in self._arm_table_targets(instruction):
                    work.append((t, False))
            elif base == "mov" and thumb and uncond and instruction.size == 2:
                # A table of branches is the whole of where this goes, and
                # what lies between it and the table is padding.
                arms = self._branch_table_targets(instruction)
                if arms:
                    for t in arms:
                        work.append((t, True))
                    continue

            # A switch dispatched through a table the image does not hold
            # branches, and the arms it branches to are picked up from the span
            # it runs over rather than from here; walking on as though control
            # fell out of it would find the first arm and call the rest data.
            if base == "mov" and not thumb and uncond and \
                    instruction.op_str.startswith("pc,") and self._note_absent_table(instruction):
                continue

            # Fall through unless this is an unconditional terminator. A
            # conditional `bx lr` still falls through on the other path. A
            # write to pc is a branch: the devprobe's `mov pc, r12` and
            # `add pc, r12, #1` into Thumb, and Thumb's `ldr pc, [sp], #4`
            # into ARM, had the bytes after them walked in the branch's own
            # set, and the code of the other set there read as this one's --
            # which the branch then arrived at by its address's bit 0 and
            # could not take over, being no function (Interpreter::
            # lowerOnDemand). `mov lr, pc` in front makes it a call.
            if self._leaves(instruction) and uncond and \
                    not self._is_register_call(instruction, thumb):
                continue
            work.append((addr + instruction.size, thumb))

    def _leaves(self, instruction) -> bool:
        """Whether an instruction that runs is one control does not come back
        from: a branch, a return or a write to pc."""
        base = _strip_cond(instruction.mnemonic.split(".")[0])
        returns = base in ("pop", "ldm", "ldmia") and "pc" in instruction.op_str
        jumps = base in self._WRITE_FIRST and instruction.op_str.startswith("pc,")
        return base in self._TERMINATORS or returns or jumps

    def _note_literal(self, instruction, thumb: bool) -> None:
        for word in literal_targets(self.dis.cs, instruction, thumb):
            if word not in self.literal_words:
                self.literal_words[word] = thumb
                self._pool_pending.append(word)

    def _note_adr(self, instruction, thumb: bool) -> None:
        """Records the address an `adr` -- `add|sub rX, pc, #imm` -- takes.

        What a function takes the address of beside its own code is data: a
        string or a table the compiler put behind the literal pool. Read off
        the encoding, which says the same thing to both builders whatever the
        disassembler calls the instruction. Not into lr or pc, which is how
        ARM code writes a return address and a branch.
        """
        a = instruction.address
        try:
            raw = self.mo.read(a, instruction.size)
        except ValueError:
            return
        if not thumb:
            w = int.from_bytes(raw, "little")
            form = w & 0x0FFF0000
            if w >> 28 == 0xF or form not in (0x028F0000, 0x024F0000):
                return
            rd, rot, imm = (w >> 12) & 0xF, ((w >> 8) & 0xF) * 2, w & 0xFF
            imm = ((imm >> rot) | (imm << (32 - rot))) & 0xFFFFFFFF
            base, down = a + 8, form == 0x024F0000
        elif instruction.size == 2:
            hw = int.from_bytes(raw, "little")
            if hw & 0xF800 != 0xA000:
                return
            rd, imm, base, down = (hw >> 8) & 7, (hw & 0xFF) * 4, (a + 4) & ~3, False
        else:
            hw1, hw2 = int.from_bytes(raw[:2], "little"), int.from_bytes(raw[2:], "little")
            # addw / subw with pc for a base: 0xF20F and 0xF2AF, and bit 10.
            if hw1 & 0xFBFF not in (0xF20F, 0xF2AF) or hw2 & 0x8000:
                return
            rd = (hw2 >> 8) & 0xF
            imm = ((hw1 >> 10) & 1) << 11 | ((hw2 >> 12) & 7) << 8 | hw2 & 0xFF
            base, down = (a + 4) & ~3, hw1 & 0xFBFF == 0xF2AF
        if rd >= 14:
            return
        self.adr_named.add((base - imm if down else base + imm) & 0xFFFFFFFF)

    def _pool_exits(self) -> list[tuple[int, bool]]:
        """Where each constant pool the walk has found gives way to code again.

        A pool is only ever emitted between instructions, so the word past its
        last constant is code -- and often the only witness to it. Mono's
        interface thunks are laid out stub, pool, stub, pool for a whole page,
        entered exclusively through a computed branch; no stub names the one
        behind it, and the last thing each one executes is a `pop` into pc or
        the undefined instruction it traps on, so nothing falls out of a stub
        either. Reading the exit off the load that names the pool is what makes
        the page walkable, where the pool-skipping in `_descend` only helps a
        walk that already had a way onto the constants.
        """
        out = []
        pending, self._pool_pending = self._pool_pending, []
        for word in pending:
            end = word + 4
            if end in self.literal_words:
                continue  # some later constant is the end of this pool, not us
            if end in self.instructions or end in self._known_starts:
                continue
            # Nor where the function takes the address of what follows: an
            # `adr` names data. ARM's compiler puts a function's strings
            # straight behind its literal pool, and a guest's "rb", "wb",
            # "read", "write" can read as Thumb branch all over the ARM code
            # around them -- into the middle of an ARM function, whose word
            # after a `bl` then held a Thumb record for the callee to return
            # to. See CodeMap::poolExits.
            if end in self.adr_named:
                continue
            # And only where the word decodes in the pool's mode, which is a
            # guess about what follows: a guest can keep a Thumb
            # function behind an ARM one's pool, and the guess claimed its
            # `push {r4, lr}` as an undefined ARM word before the Thumb `bl`
            # that names it was reached.
            if self._decode_one(end, self.literal_words[word]) is None:
                continue
            out.append((end, self.literal_words[word]))
        return out

    def _note_absent_table(self, instruction) -> bool:
        """Whether this `mov pc, rD` reads a jump table the image does not hold.

        Mono's ahead-of-time compiler leaves a switch's table in the GOT its
        runtime fills at startup, so the words the dispatch indexes are zero on
        disk and nothing offline can say where an arm begins. The range check
        in front is what makes them recoverable anyway: it proves the branch is
        a switch, and the arms are somewhere between it and the end of the
        function the switch is written in.
        """
        cs = self.dis.cs
        ops = instruction.operands
        if len(ops) != 2 or ops[1].type != cs.arm.ARM_OP_REG:
            return False
        # The target has to have come out of memory. `mov pc, lr` is a return,
        # and a switch whose arms an immediate named anywhere would have needed
        # none of this.
        load = self.instructions.get(instruction.address - 4)
        if load is None or load.mnemonic.split(".")[0] != "ldr":
            return False
        lops = load.operands
        if len(lops) != 2 or lops[0].type != cs.arm.ARM_OP_REG or \
                lops[0].reg != ops[1].reg or lops[1].type != cs.arm.ARM_OP_MEM:
            return False
        if load.reg_name(lops[1].mem.base) == "pc":
            return False

        guard = self._range_guard(instruction.address)
        if guard is None:
            return False
        # A switch never jumps out of the function it is written in, so the
        # function is what stops a guard belonging to something else from
        # claiming a stretch of constant pools two functions along.
        i = bisect.bisect_right(self._fn_starts, instruction.address) - 1
        if i < 0:
            return False
        start, end = instruction.address + instruction.size, self.dis.functions[i].end
        # An out-of-range index goes to the join every arm ends by branching
        # to, which bounds the arms tightly -- but only where the compiler put
        # the join behind them. A JSON tokenizer can dispatch
        # three switches whose default is the dispatch's own fall-through, with
        # the arms sitting past the character comparisons that follow; there
        # the label is the front of the span rather than its back, and all it
        # can say is that the arms are somewhere further on.
        if guard[1] is not None and start < guard[1] <= end:
            end = guard[1]
        self._arm_spans.append((start, end))
        self.absent_tables += 1
        return True

    def _jump_table_arms(self) -> list[tuple[int, bool]]:
        """The next arm of each switch whose table the image does not hold.

        An arm is named by nothing at all: the dispatch reads its address out
        of memory the loader never wrote, and every arm ends by branching to
        the join, so no arm leads to the one behind it either. What is left is
        that the arms tile their span, and a gap in the walk's coverage of it
        is where the next one starts. Taking the lowest gap and letting the
        walk settle before looking again is what keeps a constant that a load
        in an earlier arm names from being read as an arm of its own: the load
        always sits in front of the word it names, so a walk working upwards
        has already called that word data by the time it reaches it.
        """
        out, live = [], []
        for start, end in self._arm_spans:
            addr = start
            while addr < end and (addr in self.instructions
                                  or addr in self.literal_words
                                  or addr in self._arm_seeds
                                  or addr in self.dis.dice
                                  or addr in self.table_bytes):
                addr += 4
            if addr >= end:
                continue
            self._arm_seeds.add(addr)
            out.append((addr, False))
            # Coverage only ever grows, so everything below the seed is settled
            # for good and the next pass may start above it. Rescanning from
            # the front instead costs a fresh sweep of the whole span every
            # round, which a span reaching the end of a large function turns
            # into the dominant cost of the walk.
            live.append((addr + 4, end))
        self._arm_spans = live
        return out

    def _range_guard(self, addr: int, step: int = 4) -> tuple[int, int | None] | None:
        """The `cmp rX, #k` / `b<hi|hs>` pair a computed branch is bounded by.

        Returns the case count and, where the branch names one, the address an
        out-of-range index goes to. `step` is the instruction alignment of the
        code in front of `addr`: four in ARM, two in Thumb.
        """
        cs = self.dis.cs
        guard_ccs = {cs.arm.ARM_CC_HI, cs.arm.ARM_CC_HS, cs.arm.ARM_CC_LS,
                     cs.arm.ARM_CC_LO}
        for a in range(addr - step, addr - 64, -step):
            prev = self.instructions.get(a)
            if prev is None or prev.mnemonic.split(".")[0] != "cmp":
                continue
            ops = prev.operands
            if len(ops) != 2 or ops[1].type != cs.arm.ARM_OP_IMM:
                continue
            nxt = self.instructions.get(a + prev.size)
            if nxt is None:
                continue
            if not (nxt.mnemonic.split(".")[0].startswith("b") and
                    nxt.cc in guard_ccs):
                continue
            cases = ops[1].imm + 1
            if not 1 <= cases <= 512:
                continue
            dest = nxt.operands[0] if nxt.operands else None
            if dest is not None and dest.type == cs.arm.ARM_OP_IMM:
                return cases, dest.imm & ~1
            return cases, None
        return None

    def _literal_call_target(self, instruction) -> tuple[int, bool] | None:
        """The target of an ARM call through a register a literal just loaded.

        Marmalade's s3e code is ARM calling the engine's Thumb functions the
        pre-v5 way: `ldr r0, [pc, #n]; mov lr, pc; bx r0`, the literal the
        function's address with its Thumb bit. Nothing else names those
        functions, so the sweep read them as ARM, and such a game stopped on
        "no IR" at the first one the loader's call into the game reached. Only
        this shape: the load immediately in front of the call (two in front,
        past the `mov lr, pc`), into the register it branches through, from a
        pc-relative literal that lands inside the image's code.
        """
        cs = self.dis.cs
        base = _strip_cond(instruction.mnemonic.split(".")[0])
        if base not in ("bx", "blx") or not instruction.operands or \
                instruction.operands[0].type != cs.arm.ARM_OP_REG:
            return None
        reg = instruction.operands[0].reg
        if base == "bx":
            if not self._is_register_call(instruction, False):
                return None
            at = instruction.address - 8
        else:
            at = instruction.address - 4
        if at not in self.instructions or self.thumb_at.get(at):
            return None
        ldr = self.full(at)
        if _strip_cond(ldr.mnemonic.split(".")[0]) != "ldr" or len(ldr.operands) != 2:
            return None
        dst, src = ldr.operands
        if dst.type != cs.arm.ARM_OP_REG or dst.reg != reg or \
                src.type != cs.arm.ARM_OP_MEM or src.mem.base != cs.arm.ARM_REG_PC or \
                src.mem.index:
            return None
        lit = ((ldr.address + 8) & ~3) + src.mem.disp
        try:
            value = int.from_bytes(self.mo.read(lit, 4), "little")
        except Exception:
            return None
        target, tt = value & ~1, bool(value & 1)
        lo, hi = executable_range(self.mo)
        if not (lo <= target < hi) or (not tt and target & 3):
            return None
        return target, tt

    def _is_register_call(self, instruction, thumb: bool) -> bool:
        """Whether a `bx rN` is really a call, from the `mov lr, pc` in front.

        The pair is how code that has to run on pre-v5 cores calls through a
        register, and Mono's ahead-of-time trampolines are written that way:
        the link register is loaded with the address two instructions on, which
        is where control comes back to. Read as a plain jump the descent stops
        at the branch, and the method body immediately behind it -- the whole
        point of the trampoline -- is reachable by nothing at all.
        """
        if thumb:
            return False
        prev = self.instructions.get(instruction.address - 4)
        if prev is None:
            return False
        if _strip_cond(prev.mnemonic.split(".")[0]) != "mov":
            return False
        return prev.op_str.replace(" ", "") == "lr,pc"

    def _switch_helper_targets(self, instruction, kind: str) -> list[int]:
        """Case bodies of a `blx ___switchN`, whose table starts at the return
        address.

        The helper indexes the table with r0 and clamps out-of-range indices to
        the final entry, so the entry the guard would have skipped is a real
        case body too and the table runs from 0 to the stored count inclusive.
        """
        width, signed, scale = SWITCH_TABLE_FORMS[kind]
        table = instruction.address + instruction.size
        try:
            count = int.from_bytes(self.mo.read(table, width), "little")
            if count > 1024:
                raise ValueError
            raw = self.mo.read(table + width, width * (count + 1))
        except ValueError:
            self.unresolved_tables.append(instruction.address)
            return []

        lo, hi = executable_range(self.mo)
        out = []
        for i in range(count + 1):
            off = int.from_bytes(raw[i * width : (i + 1) * width], "little",
                                 signed=signed)
            t = (table + scale * off) & 0xFFFFFFFF
            if not (lo <= t < hi):
                self.unresolved_tables.append(instruction.address)
                return []
            out.append(t)

        self.table_source[instruction.address] = "switch-helper"
        self.jump_tables[instruction.address] = out
        self.table_bytes.update(range(table, table + width * (count + 2)))
        return out

    def _table_length(self, instruction, base: str) -> tuple[int, str]:
        """Byte length of a tbb/tbh jump table, and where that came from.

        LC_DATA_IN_CODE is authoritative but incomplete: it is emitted per
        object file, and prebuilt static libraries in this image (the CRI
        middleware) carry none, so it stops partway through __text. For those,
        recover the case count from the bounds check clang always emits just
        before the table -- `cmp rIndex, #k` / `bhi default` means k+1 cases.
        """
        table_addr = instruction.address + instruction.size
        d = self._dice_by_start.get(table_addr)
        if d is not None:
            return d.length, "dice"

        cs = self.dis.cs
        index_reg = None
        if instruction.operands and instruction.operands[0].type == cs.arm.ARM_OP_MEM:
            index_reg = instruction.operands[0].mem.index
        width = 1 if base == "tbb" else 2

        def bound_at(addr: int, require_reg) -> int | None:
            prev = self.instructions.get(addr)
            if prev is None or prev.mnemonic.split(".")[0] != "cmp":
                return None
            ops = prev.operands
            if len(ops) != 2 or ops[0].type != cs.arm.ARM_OP_REG:
                return None
            if ops[1].type != cs.arm.ARM_OP_IMM:
                return None
            if require_reg is not None and ops[0].reg != require_reg:
                return None
            cases = ops[1].imm + 1
            return cases if 1 <= cases <= 512 else None

        # Exact match on the index register, close by. This is the form clang
        # emits almost always and it agrees with LC_DATA_IN_CODE everywhere the
        # two overlap.
        if index_reg is not None:
            for addr in range(instruction.address - 2, instruction.address - 24, -2):
                cases = bound_at(addr, index_reg)
                if cases:
                    return cases * width, "cmp"

        # Relaxed: any `cmp rX, #k` that is itself the switch guard, i.e. the
        # very next instruction is a conditional branch on unsigned-greater.
        # Covers the cases where the bounded value is reloaded into a different
        # register, or where FP instructions were scheduled in between.
        guard_ccs = {cs.arm.ARM_CC_HI, cs.arm.ARM_CC_HS, cs.arm.ARM_CC_LS,
                     cs.arm.ARM_CC_LO}
        for addr in range(instruction.address - 2, instruction.address - 64, -2):
            cases = bound_at(addr, None)
            if not cases:
                continue
            nxt = self.instructions.get(addr + self.instructions[addr].size)
            if nxt is None:
                continue
            if nxt.mnemonic.split(".")[0].startswith("b") and nxt.cc in guard_ccs:
                return cases * width, "cmp-guard"
        return 0, "none"

    def _tb_span(self, instruction, base: str) -> int:
        """Table length in bytes for an unguarded `tbb`/`tbh`."""
        width = 1 if base == "tbb" else 2
        table_addr = instruction.address + instruction.size
        pc = instruction.address + 4  # Thumb PC during execution of the tbb/tbh
        lo, hi = executable_range(self.mo)
        limit = None
        n = 0
        while n < 512:
            try:
                raw = self.mo.read(table_addr + n * width, width)
            except ValueError:
                break
            t = pc + 2 * int.from_bytes(raw, "little")
            if not (lo <= t < hi) or t <= table_addr:
                break
            limit = t if limit is None else min(limit, t)
            n += 1
            if table_addr + n * width >= limit:
                break
        return n * width

    def _table_targets(self, instruction, base: str) -> list[int]:
        length, source = self._table_length(instruction, base)
        if length == 0:
            # Same self-bounding as the ARM form: the entries are forward
            # offsets and the case bodies follow the table, so the nearest
            # target is the end of it. Reached when the `cmp` that guards the
            # switch is far enough from the branch, with floating point
            # scheduled in between, that neither the exact nor the relaxed
            # match finds it.
            length, source = self._tb_span(instruction, base), "self-bounded"
        if length == 0:
            self.unresolved_tables.append(instruction.address)
            return []
        self.table_source[instruction.address] = source

        table_addr = instruction.address + instruction.size
        pc = instruction.address + 4  # Thumb PC during execution of the tbb/tbh
        raw = self.mo.read(table_addr, length)
        if base == "tbb":
            entries = list(raw)
        else:
            entries = [int.from_bytes(raw[i : i + 2], "little")
                       for i in range(0, len(raw) - 1, 2)]
        out = [pc + 2 * e for e in entries]
        self.jump_tables[instruction.address] = out
        # The table bytes are data sitting in the instruction stream; never
        # decode them, whatever LC_DATA_IN_CODE did or did not say.
        self.table_bytes.update(range(table_addr, table_addr + length))
        return out

    def _arm_table_targets(self, instruction) -> list[int]:
        """Targets of ARM's PC-relative switch idiom.

            ADR   Rbase, table
            MOV   Ridx, Ridx, LSL#2
            LDR   Roff, [Ridx, Rbase]
            ADD   PC,   Roff, Rbase

        Each table entry is an offset from the table's own address, so the
        table is position-independent and holds no relocations -- which is
        also why nothing else in the image points at these blocks. Without
        this the cases are reachable only by the linear sweep, and the
        interpreter refuses to run swept code.
        """
        cs = self.dis.cs
        ops = instruction.operands
        if len(ops) != 3 or any(o.type != cs.arm.ARM_OP_REG for o in ops):
            return []
        off_reg, base_reg = ops[1].reg, ops[2].reg

        # The table address comes from the ADR just above -- which capstone
        # renders in its expanded form, `add rX, pc, #imm`, not as `adr`.
        table_addr = None
        for a in range(instruction.address - 4, instruction.address - 40, -4):
            prev = self.instructions.get(a)
            if prev is None:
                continue
            pops = prev.operands
            stem = prev.mnemonic.split(".")[0]
            if stem == "adr" and pops and pops[0].reg == base_reg and \
                    len(pops) > 1 and pops[1].type == cs.arm.ARM_OP_IMM:
                table_addr = pops[1].imm
                break
            if stem == "add" and len(pops) == 3 and pops[0].reg == base_reg and \
                    pops[1].type == cs.arm.ARM_OP_REG and \
                    pops[1].reg == cs.arm.ARM_REG_PC and \
                    pops[2].type == cs.arm.ARM_OP_IMM:
                # ARM's r15 reads as the instruction address plus eight.
                table_addr = prev.address + 8 + pops[2].imm
                break
        if table_addr is None:
            # Some other computed branch that happens to end in `add pc`. Not a
            # jump table, so not an unresolved one either.
            return []

        cases, source = self._arm_table_length(instruction)
        # The guard is a `cmp` whose flags a conditional branch reads, but
        # nothing says the two are adjacent, and clang happily schedules a
        # dozen instructions between them and combines the flags through
        # `movhi`/`movne` into a plain `bne`. When the guard cannot be found,
        # the table still bounds itself: every entry is an offset forward from
        # the table's own address to a case body that follows it, so the lowest
        # target is where the table stops.
        span = self._arm_table_span(table_addr)
        if not cases:
            cases, source = span, "self-bounded"
        elif span and span < cases:
            # The guard is an *upper* bound and the span is a measurement, so
            # where they disagree the measurement wins. They do disagree:
            # a guest can have a table of twenty-five entries behind
            #
            #     cmp r0, #0x19
            #     bls <the table code>
            #     trap
            #
            # which admits twenty-six indices. Believing the guard makes the
            # word after the table a twenty-sixth entry -- and that word is the
            # first case body, so it is marked as table data, never lowered,
            # and read as an offset that lands nowhere and is dropped. The
            # guest then branches to it and stops on "no IR at pc": Unity's
            # -[UnityAppController startUnity:] dies there on every launch,
            # after the graphics device is made and before anything is drawn.
            #
            # Only ever downwards. A span larger than the guard is a table
            # whose case bodies are further away than the guard says there are
            # cases, which is the ordinary shape and not a correction.
            cases, source = span, "cmp-guard, bounded by the span"
        if not cases:
            self.unresolved_tables.append(instruction.address)
            return []
        self.table_source[instruction.address] = source

        try:
            raw = self.mo.read(table_addr, cases * 4)
        except ValueError:
            self.unresolved_tables.append(instruction.address)
            return []
        lo, hi = executable_range(self.mo)
        out = []
        for i in range(cases):
            delta = int.from_bytes(raw[i * 4 : i * 4 + 4], "little", signed=True)
            t = (table_addr + delta) & 0xFFFFFFFF
            if lo <= t < hi:
                out.append(t)
        self.jump_tables[instruction.address] = out
        self.table_bytes.update(range(table_addr, table_addr + cases * 4))
        return out

    def _branch_table_targets(self, instruction) -> list[int]:
        """The entries of gcc's Thumb-2 switch through a table of branches.

            cmp   rI, #n
            bhi   default
            adr   rT, table
            add.w rT, rT, rI, lsl #2
            mov   pc, rT
          table:
            b.w   case0
            b.w   case1 ...

        The dispatch is a `mov pc` and names nothing, so the walk went on past
        it into the table's first entry and from there into the first arm
        alone. Every other arm was left to the sweep, and with it the loads
        that say which words of the function's pools are constants: one
        guest's walk took the word behind the last constant it knew of for the
        pool's exit, read the rest of the pool as code, and found an `ittt hs`
        in a constant -- which gave a condition to the first instructions of
        the arm behind the pool. Entered with the carry clear, the arm skipped
        the loads of a selector and a class and sent a message to its own
        code bytes.

        Read off the bytes, which say the same thing to both builders: the
        three instructions in a row, recorded, the table straight behind them
        or one padding halfword on, and as many entries as the guard admits
        that are a `b.w` each. The entries are code and are walked as such;
        every arm is reached through its own.
        """
        a = instruction.address
        try:
            raw = self.mo.read(a - 8, 10)
        except ValueError:
            return []
        hw = [int.from_bytes(raw[i:i + 2], "little") for i in range(0, 10, 2)]
        mov = hw[4]
        if mov & 0xFF87 != 0x4687:
            return []
        rt = (mov >> 3) & 0xF
        if rt >= 13:
            return []

        def is_recorded(at: int, size: int) -> bool:
            prev = self.instructions.get(at)
            return prev is not None and bool(self.thumb_at.get(at)) and prev.size == size

        # add.w rT, rT, rI, lsl #2
        if hw[2] != 0xEB00 | rt or hw[3] & 0xFFF0 != (rt << 8) | 0x80 or \
                not is_recorded(a - 4, 4):
            return []
        # adr rT, table -- the wide form or the narrow one.
        if hw[0] & 0xFBFF == 0xF20F and hw[1] & 0x8F00 == rt << 8 and \
                is_recorded(a - 8, 4):
            adr = a - 8
            imm = ((hw[0] >> 10) & 1) << 11 | ((hw[1] >> 12) & 7) << 8 | hw[1] & 0xFF
        elif rt < 8 and hw[1] & 0xFF00 == 0xA000 | rt << 8 and is_recorded(a - 6, 2):
            adr = a - 6
            imm = (hw[1] & 0xFF) * 4
        else:
            return []
        table = ((adr + 4) & ~3) + imm
        if not a + 2 <= table <= a + 4:
            return []
        guard = self._range_guard(adr, 2)
        if guard is None:
            return []
        lo, hi = executable_range(self.mo)
        out = []
        for i in range(guard[0]):
            at = table + 4 * i
            try:
                entry = self.mo.read(at, 4)
            except ValueError:
                break
            # b.w, unconditional: 11110 S imm10 / 10 J1 1 J2 imm11.
            if not (lo <= at < hi) or entry[1] & 0xF8 != 0xF0 or entry[3] & 0xD0 != 0x90:
                break
            out.append(at)
        if not out:
            return []
        self.table_source[instruction.address] = "branch-table"
        self.jump_tables[instruction.address] = out
        return out

    def _arm_table_span(self, table_addr: int) -> int:
        """Case count from the table's own extent, for an unguarded switch.

        Entries are signed offsets from the table address, so reading them
        until the table would overrun the nearest case body *after* it gives
        the exact length. Only the forward entries bound it: a switch whose
        arms were laid out before the table points backwards, and treating one
        of those as the end stops the table at its first entry and loses every
        case. The function containing the table is what bounds it instead when
        no entry points forward at all, because a switch never jumps out of the
        function it is written in.
        """
        lo, hi = executable_range(self.mo)
        fn = next((f for f in self.dis.functions if f.addr <= table_addr < f.end), None)
        if fn is not None:
            lo, hi = max(lo, fn.addr), min(hi, fn.end)
        limit = fn.end if fn is not None else None
        n = 0
        while n < 512:
            try:
                raw = self.mo.read(table_addr + n * 4, 4)
            except ValueError:
                break
            delta = int.from_bytes(raw, "little", signed=True)
            t = (table_addr + delta) & 0xFFFFFFFF
            if not (lo <= t < hi) or (t & 3) or t == table_addr:
                break
            if t > table_addr:
                limit = t if limit is None else min(limit, t)
            n += 1
            if limit is not None and table_addr + n * 4 >= limit:
                break
        return n

    def _arm_table_length(self, instruction) -> tuple[int, str]:
        """Case count for an ARM switch, from the `cmp rX, #k` / `bhi` guard."""
        guard = self._range_guard(instruction.address)
        return (guard[0], "cmp-guard") if guard else (0, "none")

    def sweep_unreached(self) -> None:
        """Linear-sweep whatever recursive descent could not reach.

        Almost all of it is constant pools, which decode as nonsense but are
        never executed. The point is that no address inside a function is left
        without an IR record, so a jump table nothing offline could resolve
        lands on the decode rather than on a hole. Everything added here is
        flagged, and the interpreter names each address the first time it runs
        one -- which is how the holes worth closing get found.
        """
        skip = self.dis.dice | self.table_bytes
        # Words a swept load names: never read as an `it`. See
        # CodeMap::sweepUnreached.
        swept_literals = self._swept_literals
        for fn in self.dis.functions:
            # Step by the instruction alignment, never by one byte. The pc map
            # is indexed at halfword granularity, so a record placed at an odd
            # address would land in the slot belonging to the instruction
            # before it and shadow a perfectly good decode.
            step = 2 if fn.thumb else 4
            addr = fn.addr
            while addr < fn.end:
                if addr in self.instructions:
                    addr += max(step, self.instructions[addr].size)
                    continue
                if addr in skip:
                    addr += step
                    continue
                instruction = self._decode_one(addr, fn.thumb)
                if instruction is None:
                    addr += step
                    continue
                # An IT block the descent never reached still covers the
                # halfwords behind it, and a halfword decoded on its own
                # carries neither the condition the block gives it nor the S
                # bit the block takes away. Parking the block's decodings now
                # is what _decode_one reads when the sweep reaches them, a
                # halfword later. See CodeMap::sweepUnreached.
                alone = False
                # Unless a load reads the word as a constant, which no `it` is:
                # a pool word read as `ite le` gives GT to the loop
                # head behind it. And unless that load is itself a constant read
                # as one. See CodeMap::sweepUnreached and _code_runs_into.
                word = addr & ~3
                if fn.thumb and _IT_RE.match(instruction.mnemonic.split(".")[0]) and \
                        (not self._a_load_names(word) or self._code_runs_into(word, swept=True)):
                    block = self._decode_it_block(addr)
                    # But never over a `push {..., lr}`, a function's first
                    # instruction, which no compiler puts in an IT block: an
                    # `it` read out of the pool at a function's end covered the
                    # next prologue. See CodeMap::sweepUnreached.
                    for i in range(1, len(block)):
                        if _pushes_lr(block[i], self.dis.cs.arm):
                            block = block[:i]
                            break
                    if len(block) > 1:
                        self.it_blocks += 1
                        self._park_it_block(block)
                        instruction, alone = block[0], True
                self.instructions[addr] = self._keep(instruction, fn.thumb, alone)
                self.thumb_at[addr] = fn.thumb
                self.unverified.add(addr)
                # A decode out of a word a walked load names is a constant read
                # as an instruction, and what it seems to load says nothing; nor
                # does a load name a constant of another function's. See
                # CodeMap::sweepUnreached.
                if not alone and not any(w in self.literal_words for w in
                                         range(addr & ~3, addr + instruction.size, 4)):
                    swept_literals.update(w for w in literal_targets(self.dis.cs, instruction, fn.thumb)
                                          if fn.addr <= w < fn.end)
                addr += max(step, instruction.size)
        self._arm_entries_from_sweep()
        self._thumb_entries_from_sweep()
        self._relative_init_tables()
        self._literal_thumb_pointers()
        self._constants_are_no_it_blocks()

    def _constants_are_no_it_blocks(self) -> None:
        """A walked `it` in a word a load reads as a constant covers nothing.

        The walk takes the word past the last constant it knows of for the
        pool's exit, and where the pool goes on -- its other constants named by
        loads the walk never reached -- it reads constants as code. One that
        reads as an `it` gives its condition to whatever real instructions sit
        behind the pool: the head of the next function, or of a switch's arm.
        The sweep has refused such a word since it could (see sweep_unreached);
        the walk cannot know while it runs, because the loads that say so are
        the sweep's to find. So this comes last: every walked `it` whose word a
        load names, walked or swept, gives up the block it made, and what the
        block covered reads as it does alone. A swept load counts only where it
        is one: not decoded out of a constant itself, and naming a word of its
        own function (see sweep_unreached). Nor does a load count where the
        walk runs straight into the word: no code falls into a pool. See
        _code_runs_into. Where the walk met the load first it stepped over the
        word and read what is behind it alone, and the `it` in the word is the
        sweep's: what that covers reads as covered after all.
        """
        freed = []
        for addr, start in self._it_start.items():
            word = start & ~3
            if start not in self.unverified and self._a_load_names(word) and \
                    not self._code_runs_into(word, swept=False):
                freed.append(addr)
        for addr in freed:
            del self._it_start[addr]
            parked = self._it_decoded.pop(addr, None)
            self._it_of.pop(addr, None)
            held = self.instructions.get(addr)
            if held is None:
                continue
            # Only a record made through the block; one made before the block
            # came to cover the address never had its condition.
            if isinstance(held, _Slim):
                if held._it is None:
                    continue
            elif held is not parked:
                continue
            alone = self._decode_alone(addr, True, True)
            if alone is not None:
                self.instructions[addr] = self._keep(alone, True, alone=True)
        for addr, start in self._it_start.items():
            if start in self.unverified and start & ~3 in self.literal_words and \
                    addr in self.instructions and addr not in self.unverified and \
                    self.thumb_at[addr] and self._code_runs_into(start & ~3, swept=False):
                self.instructions[addr] = self._keep(self._covered(addr, start), True)

    def _a_load_names(self, word: int) -> bool:
        """Whether a load names `word`, a walked one or a swept one."""
        return word in self.literal_words or word in self._swept_literals

    def _code_runs_into(self, word: int, swept: bool) -> bool:
        """Whether the Thumb instruction in front of `word` goes on into it, so
        that the word is code whatever load names it.

        A load is a guess where it is read out of a constant, and the walk
        reads constants too: past a call that never returns, and past the last
        constant it knew of in a pool. One that reads as `ldr rN, [pc, #k]`
        names a word of whatever code is there: one named the `cmp r2, #0; it
        eq` of libpng's `png_set_read_fn`, and the default reader took the
        place of every reader the guest set. No code falls into a pool.

        The instruction is one the walk read where a walked `it` is asked
        about, and for the sweep's own (`swept`) one of either's: a pool is
        behind an instruction that leaves for the sweep as well, and what it
        reads in front of an `it` it came to in a line is the code the `it` is
        in.

        Where loads name the words in front too, the first of them is where to
        ask, since a pool is asked about where it begins: code that runs into
        the first and on through each to `word` is code in all of them. And
        where one of the loads is the walk's, which is the better witness, the
        code has to be the walk's whoever asks, and has to run into the word in
        front of the first as well: a constant no load names, between a call
        and the ones that are named, reads as an instruction that goes on, and
        a table of them reads as a whole line of code. Behind the first word
        either's instruction will do, since the walk steps over the words its
        loads name.

        What says nothing is a call -- one that never returns has the pool
        straight behind it -- and the padding between such a call and the
        pool.
        """
        first = word
        walked = word in self.literal_words
        while self._a_load_names(first - 4):
            first -= 4
            walked = walked or first in self.literal_words
        swept = swept and not walked
        return all(self._an_instruction_passes_into(each, swept or each > first)
                   for each in range(first - 4 if walked else first, word + 1, 4))

    def _an_instruction_passes_into(self, word: int, swept: bool) -> bool:
        """Whether the Thumb instruction that ends at `word`, or goes over its
        start, goes on to what is behind it."""
        for at in (word - 2, word - 4):
            held = self.instructions.get(at)
            if held is None or not swept and at in self.unverified or not self.thumb_at[at] or \
                    at + held.size < word:
                continue
            instruction = self.full(at)
            base = _strip_cond(instruction.mnemonic.split(".")[0])
            passes_on = instruction.cc not in (0, 15) or \
                not (base in ("bl", "blx") or self._leaves(instruction))
            if passes_on and not self._pads(at):
                return True
        return False

    def _pads(self, at: int) -> bool:
        """Whether the halfword at `at` is one an assembler pads Thumb with:
        `nop`, `mov r8, r8` or nought."""
        try:
            halfword = self.mo.read(at, 2)
        except ValueError:
            return True
        return int.from_bytes(halfword, "little") in (0xBF00, 0x46C0, 0x0000)

    def _arm_entries_from_sweep(self) -> None:
        """ARM code a swept Thumb `blx` names, where nothing else did.

        Of an armv6 binary that is stripped, most of the code is
        reached only by the sweep -- in the mode of whatever seed the range
        sits under, which is Thumb. Thumb-1 reaches far, and changes mode,
        only through ARM: the linker puts ARM branch islands and long-branch
        veneers in among the Thumb code, and a compiler writes its
        floating-point functions in ARM because Thumb-1 has no VFP. A swept
        `blx #imm` is the only witness to any of them, and the sweep had
        decoded each one as Thumb: such a game stopped on `undefined
        instruction` at its first island.

        A swept instruction is a guess, and a `blx` decoded out of a constant
        pool names nonsense -- so a target is believed only when its ARM
        decode is a shape data does not happen to take: an unconditional `b`
        into the symbol stubs, the `ldr ip, [pc, #n]; add ip, pc, ip; bx ip`
        veneer, or a `push {..., lr}` prologue. From each the walk descends in
        ARM, taking back what the sweep put there and never what control flow
        reached; what it adds stays unverified, being the sweep's evidence
        still. In address order, as the C++ does it.
        """
        cs = self.dis.cs
        lo, hi = executable_range(self.mo)
        stubs = [(sec.addr, sec.addr + sec.size) for sec in self.mo.stub_sections()]
        seeds: list[int] = []
        for addr in sorted(self.unverified):
            if not self.thumb_at.get(addr):
                continue
            if not self.instructions[addr].mnemonic.startswith("blx"):
                continue
            instruction = self.full(addr)
            if instruction is None or instruction.mnemonic != "blx" or not instruction.operands or \
                    instruction.operands[0].type != cs.arm.ARM_OP_IMM:
                continue
            target = instruction.operands[0].imm & 0xFFFFFFFF
            if target & 3 or not (lo <= target < hi):
                continue
            if target in self.instructions and target not in self.unverified:
                continue
            if self._arm_entry_shape(target, stubs):
                seeds.append(target)
        for target in sorted(set(seeds)):
            # Everything this walk records is the sweep's evidence, including
            # an address it took back from the sweep and recorded again.
            before = set(self.instructions)
            self._taken_back = set()
            self._descend([(target, False)], over_sweep=True)
            self.unverified.update(a for a in self.instructions
                                   if a not in before or a in self._taken_back)

    def _arm_entry_shape(self, addr: int, stubs: list[tuple[int, int]]) -> bool:
        cs = self.dis.cs
        first = self._decode_alone(addr, False, False)
        if first is None:
            return False
        ops = first.operands
        if first.mnemonic == "b" and first.cc in (0, 15) and ops and \
                ops[0].type == cs.arm.ARM_OP_IMM:
            return any(a <= (ops[0].imm & 0xFFFFFFFF) < b for a, b in stubs)
        if first.mnemonic == "push":
            return any(o.type == cs.arm.ARM_OP_REG and first.reg_name(o.reg) == "lr"
                       for o in ops)
        if first.mnemonic == "ldr" and first.op_str.startswith("ip, [pc"):
            second = self._decode_alone(addr + 4, False, False)
            third = self._decode_alone(addr + 8, False, False)
            return (second is not None and second.mnemonic == "add" and
                    second.op_str == "ip, pc, ip" and third is not None and
                    third.mnemonic == "bx" and third.op_str == "ip")
        return False

    def _ranges_only_the_sweep_describes(self) -> list[tuple[int, int]]:
        """The code ranges no function start falls in."""
        return [(a, b) for a, b in code_ranges(self.mo)
                if not any(a <= f < b for f in self.mo.function_starts)]

    def _literal_thumb_pointers(self) -> None:
        """Thumb code a literal names, where nothing else did.

        A function handed over as a pointer is named by nothing but the word a
        pc-relative load reads: a guest that passes its static array's element
        constructor, `ldr r1, =ctor|1`, to the runtime's array helper, which
        calls it through a register, has the sweep read the constructor
        as ARM.

        Only in ranges the sweep alone describes, only for a word with the
        Thumb bit set, and only to a target with the Thumb entry shape.
        Repeated while the walks find new literals, a handful of rounds at
        most. As the C++ does it.
        """
        unnamed = self._ranges_only_the_sweep_describes()
        if not unnamed:
            return
        lo, hi = executable_range(self.mo)
        walked: set[int] = set()
        for _ in range(8):
            seeds: set[int] = set()
            for at in sorted(self.literal_words):
                try:
                    word = int.from_bytes(self.mo.read(at, 4), "little")
                except ValueError:
                    continue
                if not word & 1:
                    continue
                t = word & ~1
                if not (lo <= t < hi) or not any(a <= t < b for a, b in unnamed):
                    continue
                if t in self.instructions and t not in self.unverified and self.thumb_at.get(t):
                    continue
                if t in walked:
                    continue
                if self._thumb_entry_shape(t):
                    seeds.add(t)
            if not seeds:
                break
            for target in sorted(seeds):
                walked.add(target)
                before = set(self.instructions)
                self._taken_back = set()
                self._descend([(target, True)], over_sweep=True)
                self.unverified.update(a for a in self.instructions
                                       if a not in before or a in self._taken_back)

    def _pc_relative_bound(self, addr: int) -> tuple[int, int] | None:
        """`ldr rX, [pc, #n]; add rX, pc` ending at `addr`: (value, rX)."""
        arm = self.dis.cs.arm
        if addr not in self.instructions:
            return None
        add = self.full(addr)
        if add is None or add.id != arm.ARM_INS_ADD:
            return None
        thumb = bool(self.thumb_at.get(addr))
        ops = add.operands
        if not ops or ops[0].type != arm.ARM_OP_REG:
            return None
        r = ops[0].reg
        if thumb:
            if len(ops) != 2 or ops[1].type != arm.ARM_OP_REG or ops[1].reg != arm.ARM_REG_PC:
                return None
        elif (len(ops) != 3 or ops[1].type != arm.ARM_OP_REG or ops[1].reg != arm.ARM_REG_PC
              or ops[2].type != arm.ARM_OP_REG or ops[2].reg != r):
            return None
        at = addr - (2 if thumb else 4)
        if at not in self.instructions or bool(self.thumb_at.get(at)) != thumb or \
                self.instructions[at].size != (2 if thumb else 4):
            return None
        ldr = self.full(at)
        if ldr is None or ldr.id != arm.ARM_INS_LDR:
            return None
        lo = ldr.operands
        if len(lo) != 2 or lo[0].type != arm.ARM_OP_REG or lo[0].reg != r or \
                lo[1].type != arm.ARM_OP_MEM or lo[1].mem.base != arm.ARM_REG_PC or lo[1].mem.index:
            return None
        lit = (((at + 4) & ~3) if thumb else at + 8) + lo[1].mem.disp
        try:
            k = int.from_bytes(self.mo.read(lit & 0xFFFFFFFF, 4), "little")
        except ValueError:
            return None
        return (k + addr + (4 if thumb else 8)) & 0xFFFFFFFF, r

    def _relative_init_tables(self) -> None:
        """The static constructors of an image built by ARM's compiler.

        Building position-independent code, as Marmalade does, RVCT writes the
        init array as offsets from each entry to its function rather than as
        addresses, and __cpp_initialize__aeabi_ walks it: two bounds made
        pc-relative, then `ldr r0, [r4]; adds r0, r0, r4` and a call through
        r0. Nothing else names those functions, so the sweep read them in the
        mode of the range they sit in, and a guest that calls the
        first Thumb one finds ARM records there.

        Recognised by that shape and nothing looser; each entry's target is
        walked in the mode its low bit names, taking back what the sweep put
        there. In address order, as the C++ does it.
        """
        arm = self.dis.cs.arm
        lo, hi = executable_range(self.mo)
        seeds: list[tuple[int, bool]] = []
        for addr in sorted(self.instructions):
            first = self._pc_relative_bound(addr)
            if first is None:
                continue
            ldr_b = addr + self.instructions[addr].size
            if ldr_b not in self.instructions:
                continue
            add_b = ldr_b + self.instructions[ldr_b].size
            last = self._pc_relative_bound(add_b) if add_b in self.instructions else None
            if last is None or last[1] == first[1]:
                continue
            (start, ra), (end, _) = first, last
            if start & 3 or end <= start or end - start > 0x10000:
                continue
            walks = False
            at = add_b + self.instructions[add_b].size
            for _ in range(8):
                if walks or at not in self.instructions:
                    break
                here, at = at, at + self.instructions[at].size
                load = self.full(here)
                if load is None or load.id != arm.ARM_INS_LDR:
                    continue
                lops = load.operands
                if len(lops) != 2 or lops[0].type != arm.ARM_OP_REG or \
                        lops[1].type != arm.ARM_OP_MEM or lops[1].mem.base != ra or \
                        lops[1].mem.index or lops[1].mem.disp:
                    continue
                rx = lops[0].reg
                if at not in self.instructions:
                    break
                total = self.full(at)
                if total is None or total.id != arm.ARM_INS_ADD:
                    continue
                aops = total.operands
                regs = [o.reg if o.type == arm.ARM_OP_REG else None for o in aops]
                walks = regs == [rx, ra] or regs == [rx, rx, ra]
            if not walks:
                continue
            for entry in range(start, end, 4):
                try:
                    word = int.from_bytes(self.mo.read(entry, 4), "little")
                except ValueError:
                    break
                to = (entry + word) & 0xFFFFFFFF
                t, tt = to & ~1, bool(to & 1)
                if not (lo <= t < hi) or (not tt and t & 3):
                    continue
                if t in self.instructions and t not in self.unverified:
                    continue
                seeds.append((t, tt))
        for target, thumb in sorted(set(seeds)):
            before = set(self.instructions)
            self._taken_back = set()
            self._descend([(target, thumb)], over_sweep=True)
            self.unverified.update(a for a in self.instructions
                                   if a not in before or a in self._taken_back)

    # How many instructions a Thumb entry may run before its push or return.
    _THUMB_ENTRY_WINDOW = 4

    def _thumb_entries_from_sweep(self) -> None:
        """Thumb code a swept ARM `blx` names, where nothing else did.

        Marmalade's s3e games are one ARM section with no symbols and no
        function starts, entered at its first byte, so nearly all of it is the
        sweep's -- in ARM, the mode of that one seed. The compiler writes some
        functions in Thumb and calls them with `blx #imm`, and the sweep had
        decoded each one as ARM: one such game died in the first, on a
        `stmdavc` that is two Thumb instructions read as one.

        The mirror of _arm_entries_from_sweep, believed on the same terms: a
        target is taken only when its first few Thumb instructions run, with
        no branch among them, to the `push {..., lr}` that saves the return or
        to the `bx lr` that is it. The compiler loads a constant or two before
        the push, so the push is not always first. In address order, as the
        C++ does it.

        And only where nothing but the sweep describes the code. A section the
        linker listed function starts for has every one of its functions in
        that list, and a `blx` the sweep read there that names somewhere else
        is a guess landing in the middle of something: such a target can be
        the inside of an ARM function, and the walk from it take back that
        function's records and run them as Thumb.
        """
        cs = self.dis.cs
        lo, hi = executable_range(self.mo)
        unnamed = self._ranges_only_the_sweep_describes()
        if not unnamed:
            return
        seeds: list[int] = []
        for addr in sorted(self.unverified):
            if self.thumb_at.get(addr):
                continue
            if not self.instructions[addr].mnemonic.startswith("blx"):
                continue
            instruction = self.full(addr)
            if instruction is None or instruction.mnemonic != "blx" or not instruction.operands or \
                    instruction.operands[0].type != cs.arm.ARM_OP_IMM:
                continue
            target = instruction.operands[0].imm & 0xFFFFFFFF
            if target & 1 or not (lo <= target < hi):
                continue
            if not any(a <= target < b for a, b in unnamed):
                continue
            if target in self.instructions and target not in self.unverified:
                continue
            if self._thumb_entry_shape(target):
                seeds.append(target)
        for target in sorted(set(seeds)):
            before = set(self.instructions)
            self._taken_back = set()
            self._descend([(target, True)], over_sweep=True)
            self.unverified.update(a for a in self.instructions
                                   if a not in before or a in self._taken_back)

    def _thumb_entry_shape(self, addr: int) -> bool:
        arm = self.dis.cs.arm
        stops = {arm.ARM_INS_B, arm.ARM_INS_BL, arm.ARM_INS_BLX, arm.ARM_INS_BXJ,
                 arm.ARM_INS_CBZ, arm.ARM_INS_CBNZ, arm.ARM_INS_TBB, arm.ARM_INS_TBH,
                 arm.ARM_INS_IT, arm.ARM_INS_POP, arm.ARM_INS_UDF, arm.ARM_INS_TRAP}
        for _ in range(self._THUMB_ENTRY_WINDOW):
            # Alone, as the C++ decodes it: nothing here sits in an IT block.
            instruction = self._decode_alone(addr, True, False)
            if instruction is None:
                return False
            if instruction.id == arm.ARM_INS_PUSH:
                if any(o.type == arm.ARM_OP_REG and instruction.reg_name(o.reg) == "lr"
                       for o in instruction.operands):
                    return True
            elif instruction.id == arm.ARM_INS_BX:
                return instruction.op_str == "lr"
            elif instruction.id in stops or instruction.op_str.startswith("pc,"):
                return False
            addr += instruction.size
        return False

    def sorted_items(self) -> list[tuple[int, object, bool]]:
        """Every reached instruction in address order. Compact mode yields
        them one at a time as _Slim, because a list of millions of tuples is
        the memory it was asked to save; `.full()` gives the decode."""
        if self._compact:
            return ((a, self.instructions[a], self.thumb_at[a]) for a in sorted(self.instructions))
        return [(a, self.instructions[a], self.thumb_at[a]) for a in sorted(self.instructions)]

    def code_bytes(self) -> int:
        return sum(i.size for i in self.instructions.values())


class _Slim:
    """A reached instruction without capstone's detail: its address, size,
    mnemonic and id, which is what the walk asks of a stored instruction most,
    and a fresh decode for anything else."""

    __slots__ = ("address", "size", "mnemonic", "id", "_cm", "_thumb", "_it")

    def __init__(self, cm: CodeMap, instruction, thumb: bool, it: int | None):
        self.address = instruction.address
        self.size = instruction.size
        self.mnemonic = sys.intern(instruction.mnemonic)
        self.id = instruction.id
        self._cm = cm
        self._thumb = thumb
        self._it = it

    def full(self):
        return self._cm._full(self.address, self._thumb, self._it)

    def __getattr__(self, name: str):
        return getattr(self.full(), name)


import re as _re

_IT_RE = _re.compile(r"^it[te]{0,3}$")


def _pushes_lr(instruction, arm) -> bool:
    """Whether an instruction is a `push` that saves the return address."""
    if instruction.id != arm.ARM_INS_PUSH:
        return False
    return any(op.type == arm.ARM_OP_REG and op.reg == arm.ARM_REG_LR
               for op in instruction.operands)

_COND_SUFFIXES = ("eq", "ne", "cs", "hs", "cc", "lo", "mi", "pl", "vs", "vc",
                  "hi", "ls", "ge", "lt", "gt", "le")


def _strip_cond(stem: str) -> str:
    for cc in _COND_SUFFIXES:
        if stem.endswith(cc) and len(stem) > len(cc):
            return stem[: -len(cc)]
    return stem


def literal_targets(cs_mod, instruction, thumb: bool) -> list[int]:
    """The word addresses a pc-relative load reads, or nothing for any other
    instruction.

    The load is the only witness a constant pool has. Nothing about the word
    itself says whether it is a constant or an instruction -- half of Mono's
    trampoline constants happen to decode as some conditional `adc`, and the
    other half decode as nothing at all -- and the linker leaves no
    data-in-code entry for a pool inside a prebuilt object. The instruction
    that reads it does say so, unambiguously.
    """
    base = _strip_cond(instruction.mnemonic.split(".")[0])
    if base not in ("ldr", "ldrd", "vldr"):
        return []
    try:
        ops = instruction.operands
    except Exception:
        return []
    out = []
    for o in ops:
        if o.type != cs_mod.arm.ARM_OP_MEM or o.mem.index:
            continue
        if instruction.reg_name(o.mem.base) != "pc":
            continue
        # PC reads eight ahead in ARM and four ahead in Thumb, and a literal
        # load aligns it down -- which only ever moves a Thumb address.
        pc = instruction.address + (4 if thumb else 8)
        at = ((pc & ~3) + o.mem.disp) & 0xFFFFFFFF
        width = 4
        if base == "ldrd":
            width = 8
        elif base == "vldr" and ops and ops[0].type == cs_mod.arm.ARM_OP_REG:
            width = 8 if instruction.reg_name(ops[0].reg).startswith("d") else 4
        out.extend(range(at, at + width, 4))
    return out


def operand_shape(cs_mod, instruction) -> str:
    """A coarse operand signature, e.g. 'reg,reg,imm' or 'reg,[reg,imm]'.

    Instructions that share a shape share a lowering rule, so shape frequency is
    a direct measure of how much code each rule buys us.
    """
    arm = cs_mod.arm
    parts = []
    for op in instruction.operands:
        if op.type == arm.ARM_OP_REG:
            parts.append("reg")
        elif op.type == arm.ARM_OP_IMM:
            parts.append("imm")
        elif op.type == arm.ARM_OP_MEM:
            m = op.mem
            inner = "reg" if m.base else ""
            if m.index:
                inner += "+reg"
            if m.disp:
                inner += "+imm"
            parts.append(f"[{inner}]")
        elif op.type == arm.ARM_OP_FP:
            parts.append("fp")
        elif op.type == arm.ARM_OP_SYSREG:
            parts.append("sysreg")
        else:
            parts.append(f"op{op.type}")
        if getattr(op, "shift", None) and op.shift.type != 0:
            parts[-1] += "<<"
    return ",".join(parts)

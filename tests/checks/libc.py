"""The libc bridge, read as source: libSystem, the C++ runtimes and their streams."""

from __future__ import annotations

from pathlib import Path
import ctypes
import json
import os
import re
import struct
import subprocess
import tempfile

from tests.harness import (ARMV6_SYMTAB_APP, CATEGORIES_APP, CONFORMS_TO_PROTOCOL_APP, DISPATCH_APP, DISPATCH_IMAGE,
                           M32RUN, PRIMARY, PRIMARY_IMAGE, ROOT, check, fixture, read_source, staged_image)
from tests.harness import asm_image, fixture_values, tier  # noqa: E402
from tools.m32 import MachO
from tools.m32 import ObjCImage
from tools.m32 import constants as C
from tools.m32.macho import uleb128


def _unwind_frames(mo: MachO, most: int) -> list[dict[str, int]]:
    """Where an app's functions put the fields of their unwind frames.

    Read out of the app rather than out of a header, because the layout is not
    anything this side chooses: the guest's own compiled code fills the fields
    in, and the guest's own personality routine is handed a pointer to the
    struct. Every function that can catch or clean up sets one of these up in
    its prologue and passes it to _Unwind_SjLj_Register, so the prologue is the
    specification.

    Nothing here knows the offsets in advance. Each field is recognised by
    where its value came from -- the personality routine is the one read out of
    the __gxx_personality_sj0 pointer, the language-specific data is the one
    that lands in __gcc_except_tab, the frame pointer is r7 itself -- and the
    offset is whatever the store used. So agreement with the bridge's constants
    is evidence and not a restatement.
    """
    import capstone as cs  # noqa: PLC0415
    from capstone import arm  # noqa: PLC0415

    slots = [b.address for b in mo.binds()
             if b.symbol in ("___gxx_personality_sj0", "___objc_personality_v0")]
    text = mo.section("__TEXT", "__text")
    tab = next((s for s in mo.sections
                if s.full_name.endswith(",__gcc_except_tab")), None)
    if not slots or not text or not tab:
        return []
    thumbs = set(mo.thumb_functions)
    mds = {}
    for t in (False, True):
        mds[t] = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB if t else cs.CS_MODE_ARM)
        mds[t].detail = True

    out: list[dict[str, int]] = []
    for start in sorted(mo.function_starts):
        if not (text.addr <= start < text.addr + text.size):
            continue
        thumb = start in thumbs
        # Registers, as far as anything worth following: a literal value, an
        # address dereferenced once, the stack pointer. Enough for the three
        # ways an app of this era names a constant -- a word in the literal
        # pool, a movw/movt pair, and either of those plus the program counter.
        reg: dict[int, tuple | None] = {}
        stores: dict[int, tuple | None] = {}
        base = None
        for instruction in mds[thumb].disasm(mo.read(start, 192), start):
            ops, m = instruction.operands, instruction.mnemonic
            ahead = instruction.address + (4 if thumb else 8)
            if m in ("bl", "blx"):
                break  # the registration call itself, and the end of setting up
            if (m.startswith("str") and len(ops) == 2
                    and ops[1].type == arm.ARM_OP_MEM
                    and ops[1].mem.base == arm.ARM_REG_SP):
                src = ops[0].reg
                stores[ops[1].mem.disp] = (
                    ("sp",) if src == arm.ARM_REG_SP else
                    ("fp",) if src == arm.ARM_REG_R7 else reg.get(src))
                continue
            if not ops or ops[0].type != arm.ARM_OP_REG:
                continue
            d = ops[0].reg
            # Taken before anything is written, because `ldr r3, [r3]` is the
            # shape the personality pointer arrives in and the destination is
            # its own base.
            was = reg.pop(d, None)
            if m.startswith("ldr") and len(ops) == 2 and ops[1].type == arm.ARM_OP_MEM:
                b = ops[1].mem.base
                bp = was if b == d else reg.get(b)
                if b == arm.ARM_REG_PC:
                    reg[d] = ("val", mo.u32((ahead & ~3) + ops[1].mem.disp))
                elif (bp or (None,))[0] == "val" and ops[1].mem.disp == 0:
                    reg[d] = ("deref", bp[1])
            elif m.startswith("movw"):
                reg[d] = ("val", ops[1].imm)
            elif m.startswith("movt"):
                reg[d] = ("val", ((was[1] if was and was[0] == "val" else 0) & 0xFFFF)
                          | (ops[1].imm << 16))
            elif m.startswith("mov") and ops[1].type == arm.ARM_OP_REG:
                reg[d] = ("sp",) if ops[1].reg == arm.ARM_REG_SP else reg.get(ops[1].reg)
            elif m.startswith("orr"):
                reg[d] = was  # the Thumb bit going onto a landing pad address
            elif (m.startswith("add") and ops[-1].type == arm.ARM_OP_REG
                  and ops[-1].reg == arm.ARM_REG_PC):
                if was and was[0] == "val":
                    reg[d] = ("val", (was[1] + ahead) & 0xFFFFFFFF)
            elif (m.startswith("add") and ops[-1].type == arm.ARM_OP_IMM
                  and (ops[1].reg if len(ops) == 3 else d) == arm.ARM_REG_SP
                  and d == arm.ARM_REG_R0):
                base = ops[-1].imm  # the frame itself, on its way to the call

        if base is None:
            continue
        kinds: dict[str, int] = {}
        for off, p in stores.items():
            if not p:
                continue
            rel = off - base
            if p[0] == "deref" and p[1] in slots:
                kinds["personality"] = rel
            elif p[0] == "val" and tab.addr <= p[1] < tab.addr + tab.size:
                kinds["lsda"] = rel
            elif p[0] == "val" and text.addr <= (p[1] & ~1) < text.addr + text.size:
                kinds["pc"] = rel
            elif p[0] in ("fp", "sp"):
                kinds[p[0]] = rel
        if len(kinds) == 5:
            out.append(kinds)
            if len(out) >= most:
                break
    return out


def _call_site_numbering(mo: MachO, lsda_off: int,
                         site_off: int) -> tuple[int, int, int]:
    """How each function numbers the call sites it parks on: from one, or zero.

    The personality routine turns the value in the frame's call-site slot into
    a row of the table the frame's language-specific data names, and which row
    is not a choice this side gets to make -- the compiler that built the guest
    wrote both halves. So it is read off the guest: a function's stores into
    that slot are the values it can be parked on, and the table it names says
    how many rows there are to be parked on. One-based means the set is
    exactly 1..rows; zero-based, 0..rows-1.

    Returns (one-based, zero-based, neither). The third is not a failure --
    it counts functions where this could not follow the value into the slot,
    which is a scanner that stops at the first branch meeting a compiler that
    hoists a constant out of a loop.

    Getting this wrong is invisible until an app both raises and catches:
    every frame is read one row too far, a @catch is read as the cleanup after
    it, and the search says nobody wants the exception.
    """
    import capstone as cs  # noqa: PLC0415
    from capstone import arm  # noqa: PLC0415

    tab = next((s for s in mo.sections
                if s.full_name.endswith(",__gcc_except_tab")), None)
    text = mo.section("__TEXT", "__text")
    if tab is None or text is None:
        return (0, 0, 0)
    raw = mo.section_data(tab)

    def rows(lsda: int) -> int:
        """Rows in the call-site table of the record at `lsda`."""
        p = lsda - tab.addr + 1                 # landing pads: always omitted
        tt = raw[p]
        p += 1
        if tt != 0xFF:                          # a type table, so an offset
            _, p = uleb128(raw, p)
        p += 1                                  # the call-site encoding
        length, p = uleb128(raw, p)
        end, n = p + length, 0
        while p < end:
            _, p = uleb128(raw, p)
            _, p = uleb128(raw, p)
            n += 1
        return n

    thumbs = set(mo.thumb_functions)
    mds = {t: cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB if t else cs.CS_MODE_ARM)
           for t in (False, True)}
    for md in mds.values():
        md.detail = True
    starts = sorted(a for a in mo.function_starts
                    if text.addr <= a < text.addr + text.size)
    one = zero = neither = 0
    for i, start in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else text.addr + text.size
        # Constants only, and only as far as the first branch: a register whose
        # value came from anywhere else is not a call-site number this can
        # vouch for, and one carried across a branch is not either.
        reg: dict[int, int] = {}
        imm: set[int] = set()
        base: int | None = None
        lsda: int | None = None
        sites: set[int] = set()
        try:
            code = mo.read(start, min(end - start, 1 << 14))
        except ValueError:
            continue
        for instruction in mds[start in thumbs].disasm(code, start):
            ops, m = instruction.operands, instruction.mnemonic
            ahead = instruction.address + (4 if start in thumbs else 8)
            d = ops[0].reg if ops and ops[0].type == arm.ARM_OP_REG else None
            if m.startswith("movw"):
                reg[d] = ops[1].imm & 0xFFFF
                imm.add(d)
            elif m.startswith("movt"):
                reg[d] = (reg.get(d, 0) & 0xFFFF) | ((ops[1].imm & 0xFFFF) << 16)
                imm.discard(d)
            elif (m.startswith("mov") and len(ops) == 2
                  and ops[1].type == arm.ARM_OP_IMM):
                reg[d] = ops[1].imm & 0xFFFFFFFF
                imm.add(d)
            elif (m.startswith("mvn") and len(ops) == 2
                  and ops[1].type == arm.ARM_OP_IMM):
                reg[d] = (~ops[1].imm) & 0xFFFFFFFF
                imm.add(d)
            elif (m.startswith("ldr") and len(ops) == 2
                  and ops[1].type == arm.ARM_OP_MEM
                  and ops[1].mem.base == arm.ARM_REG_PC):
                try:
                    reg[d] = mo.u32((ahead & ~3) + ops[1].mem.disp)
                except ValueError:
                    reg.pop(d, None)
                imm.discard(d)
            elif (m.startswith("add") and ops
                  and ops[-1].type == arm.ARM_OP_REG
                  and ops[-1].reg == arm.ARM_REG_PC):
                if d in reg:
                    reg[d] = (reg[d] + ahead) & 0xFFFFFFFF
                imm.discard(d)
            elif (m.startswith("add") and ops and base is None
                  and ops[-1].type == arm.ARM_OP_IMM
                  and (ops[1].reg if len(ops) == 3 else d) == arm.ARM_REG_SP
                  and d == arm.ARM_REG_R0):
                base = ops[-1].imm       # the frame, on its way to the register
            elif (m.startswith("str") and len(ops) == 2
                  and ops[1].type == arm.ARM_OP_MEM
                  and ops[1].mem.base == arm.ARM_REG_SP and base is not None):
                v = reg.get(ops[0].reg)
                if v is None:
                    pass
                elif (ops[1].mem.disp == base + lsda_off
                      and tab.addr <= v < tab.addr + tab.size):
                    lsda = v
                elif ops[1].mem.disp == base + site_off and ops[0].reg in imm:
                    sites.add(v)
            elif m in ("bl", "blx", "b", "bx"):
                reg.clear()
                imm.clear()
        if lsda is None:
            continue
        # -1 is "in no region", and is not a row of anything.
        small = sorted(v for v in sites if v < 1024)
        if not small:
            continue
        try:
            n = rows(lsda)
        except IndexError:
            continue
        if small == list(range(1, n + 1)):
            one += 1
        elif small == list(range(0, n)):
            zero += 1
        else:
            neither += 1
    return (one, zero, neither)


def _protocol_adopters(mo: MachO, protocol: str) -> list[tuple[str, int, int]]:
    """Classes whose class_ro_t lists `protocol`, with their method counts.

    (name, instance methods, class methods). A protocol adopted by a class that
    implements it entirely in class methods is one whose conformer is the class
    object itself, which is the case -conformsToProtocol: used to get wrong.
    """
    def u32(a: int) -> int:
        d = mo.read(a, 4)
        return int.from_bytes(d, "little") if d and len(d) == 4 else 0

    def cstr(a: int) -> str:
        out = bytearray()
        for i in range(256):
            c = mo.read(a + i, 1)
            if not c or c == b"\0":
                break
            out += c
        return out.decode("utf8", "replace")

    def count(ml: int) -> int:
        return u32(ml + 4) if ml else 0

    sec = mo.section("__DATA", "__objc_classlist")
    if not sec:
        return []
    out: list[tuple[str, int, int]] = []
    for i in range(sec.size // 4):
        cls = u32(sec.addr + i * 4)
        if not cls:
            continue
        ro = u32(cls + 16) & ~3
        protocols = u32(ro + 24)
        if not protocols:
            continue
        names = [cstr(u32(u32(protocols + 4 + k * 4) + 4))
                 for k in range(min(u32(protocols), 64))]
        if protocol not in names:
            continue
        meta = u32(cls)
        mro = u32(meta + 16) & ~3 if meta else 0
        out.append((cstr(u32(ro + 16)), count(u32(ro + 20)),
                    count(u32(mro + 20)) if mro else 0))
    return sorted(out)


@tier("local")
def check_unwinder() -> None:
    """C++ exceptions, which armv7 iOS unwound by longjmp rather than by DWARF.

    Two things are pinned here, and neither is a restatement of the code.

    The first is the frame layout the bridge reads. It belongs to whichever
    compiler built the guest, so it is derived from staged apps -- an armv6
    Thumb one and armv7 ones -- by recognising each field from where its value
    came from rather than from the offset it went to. Getting one of these
    wrong does not fail: it hands the guest's personality routine a
    language-specific data pointer that is really a frame pointer, and the
    tables are then read at an address that means nothing.

    The second is the reason the personality routines themselves are refused
    rather than stood in for. Every staged app that imports one imports no way
    of raising anything at all -- no __cxa_throw, no _Unwind_SjLj_RaiseException
    -- so their landing pads are unreachable code the linker kept because the
    tables name it. The day an app arrives that has both, this check fails and
    says the refusal has started to matter.
    """
    print("\nsetjmp/longjmp exceptions")
    src = read_source("core/src/bridge/libc_bridge.mm")

    def const(name: str) -> int | None:
        m = re.search(rf"constexpr uint32_t {name} = (\d+);", src)
        return int(m.group(1)) if m else None

    want = tuple(sorted({
        "personality": const("kSjLjPersonality"),
        "lsda": const("kSjLjLsda"),
        "fp": const("kSjLjJbufFp"),
        "pc": const("kSjLjJbufPc"),
        "sp": const("kSjLjJbufSp"),
    }.items()))
    # How many frames and call sites each app has at least is the overlay's
    # to say, as what it knows of the app.
    known = fixture_values("check_unwinder")
    for name, path in (("armv6_symtab", ARMV6_SYMTAB_APP), ("primary", PRIMARY),
                       ("categories", CATEGORIES_APP)):
        if not path.exists():
            check(f"the {name} app is staged", False, True)
            continue
        if known is None:
            continue
        least = known["frames_least"][name]
        frames = _unwind_frames(MachO.from_file(str(path)), 200)
        check(f"the {name} app writes its unwind frames where the bridge reads them",
              (len(frames) >= least,
               sorted({tuple(sorted(f.items())) for f in frames})),
              (True, [want]))

    # ...and which row of the call-site table the value in that frame's
    # call-site slot names. See _call_site_numbering: the answer is the
    # compiler's and not this side's, so it is counted out of the guests rather
    # than asserted. sjljPersonality reads the stored value as a one-based row,
    # and every function in the corpus that can be followed agrees.
    for name, path in (("primary", PRIMARY), ("categories", CATEGORIES_APP),
                       ("dispatch", DISPATCH_APP)):
        if not path.exists() or known is None:
            continue
        least = known["call_sites_least"][name]
        one, zero, _ = _call_site_numbering(
            MachO.from_file(str(path)), const("kSjLjLsda"),
            const("kSjLjCallSite"))
        check(f"the {name} app numbers its call sites from one, not zero",
              (one >= least, zero), (True, 0))

    # Nothing raises. __cxa_throw and _Unwind_SjLj_RaiseException are the only
    # two ways into an unwind, and a guest that carries its own C++ runtime
    # defines them itself rather than importing them.
    raisers = {"___cxa_throw", "___cxa_allocate_exception",
               "__Unwind_SjLj_RaiseException", "__Unwind_RaiseException",
               "__Unwind_SjLj_Resume_or_Rethrow"}
    personalities = {"___gxx_personality_sj0", "___gxx_personality_v0",
                     "___objc_personality_v0"}
    # And the data symbols the same apps read: a type_info's first word is one
    # of the C++ ABI's vtables, and fprintf(stderr, ...) is a load out of
    # __stderrp. Both fault on the read when they are left as import traps.
    data = {"___stdinp", "___stdoutp", "___stderrp"}
    binder = read_source("core/src/bridge/objc_bridge.mm")
    unbound: set[str] = set()
    for name, path in (("armv6_symtab", ARMV6_SYMTAB_APP), ("primary", PRIMARY),
                       ("categories", CATEGORIES_APP), ("dispatch", DISPATCH_APP)):
        if not path.exists():
            continue
        syms = {b.symbol for b in MachO.from_file(str(path)).binds()}
        if syms & personalities:
            check(f"the {name} app imports a personality routine and no way to raise",
                  sorted(syms & raisers), [])
        for s in syms:
            if s in data or s.startswith("__ZTVN10__cxxabiv1"):
                if f'"{s}"' not in binder:
                    unbound.add(s)
    check("every C++ ABI vtable and standard stream the apps import is bound",
          sorted(unbound), [])

    # The unwinder's state belongs to a thread, not to the session.
    #
    # It used to be one shared record, on the reasoning that pushes and pops
    # are balanced and so a list several threads share comes back to the same
    # shape. That holds only while one thread raises at a time.
    # An analytics SDK can throw on its batching dispatcher's thread, and when
    # the main thread is inside the try block in Unity's repaintDisplayLink at that
    # moment the raise walks out of its own frames into the main thread's --
    # killing the raising thread and leaving the main thread's chain head
    # pointing at a frame that was never its own, which the next display tick
    # reads a call site out of.
    #
    # So: every field of it is thread-local, and every guest context has a host
    # thread of its own. (The cooperative scheduler, the one place where two
    # guest threads shared a host thread, parked and restored the whole record
    # around a bite; it is gone, and the swap with it.)
    header = read_source("core/include/ios32/libc_bridge.h")
    for field in ("sjlj_top_", "caught_exceptions_", "objc_exceptions_",
                  "pending_exc_", "pending_handler_"):
        check(f"the unwinder keeps {field} per thread",
              f"static thread_local" in "".join(
                  line for line in header.splitlines()
                  if line.strip().endswith(f"{field};")),
              True)

    # A protocol can be adopted by something that is not an object.
    #
    # -conformsToProtocol: read the receiver's class and walked from there,
    # which for a class receiver is its metaclass -- and the protocol list is
    # on the class. Every +conformsToProtocol: therefore answered no.
    # Unity is what asks: its WWW request provider implements
    # UnityWWWRequestProvider with a single class method, so the provider is the
    # class itself, and +[UnityWWWConnectionDelegate
    # newRequestForHTTPMethod:url:headers:] opens by asserting it conforms.
    # Counted out of the staged app rather than asserted from memory.
    if CONFORMS_TO_PROTOCOL_APP.exists():
        mo = MachO.from_file(str(CONFORMS_TO_PROTOCOL_APP))
        adopters = _protocol_adopters(mo, "UnityWWWRequestProvider")
        check("the class that adopts UnityWWWRequestProvider implements it "
              "with class methods and no instance ones",
              adopters, [("UnityWWWRequestDefaultProvider", 0, 1)])
    check("a class asked about a protocol is walked from the class",
          "class_isMetaClass((Class)const_cast<void*>(rc))" in
          read_source("core/src/bridge/objc_bridge.mm"), True)

    # A name resolved at run time need not be a name the app imports.
    #
    # dlsym answers out of the slot dyld filled in, which exists only for a
    # symbol in the import table -- and an SDK's FBSDKDynamicFrameworkLoader
    # does not import what it resolves, that being
    # the point of it. It also dereferences the answer without checking, so a
    # name this side cannot produce is a fault at address zero rather than a
    # path the SDK has. An app can ask for Security constants it does not
    # import; the count is taken out of the apps rather than remembered.
    binder = read_source("core/src/bridge/objc_bridge.mm")
    answerable = set(re.findall(r'"(kSec[A-Za-z0-9]+)"', binder))
    for name, path in (("conforms_to_protocol", CONFORMS_TO_PROTOCOL_APP), ("categories", CATEGORIES_APP),
                       ("primary", PRIMARY), ("dispatch", DISPATCH_APP)):
        if not path.exists():
            continue
        mo = MachO.from_file(str(path))
        sec = mo.section("__TEXT", "__cstring")
        if not sec:
            continue
        asked = {t for t in (b.decode("utf8", "replace")
                             for b in mo.read(sec.addr, sec.size).split(b"\0"))
                 if re.fullmatch(r"kSec[A-Za-z0-9]+", t)}
        imported = {b.symbol.removeprefix("_") for b in mo.binds()}
        check(f"every Security constant the {name} app looks up by name can be "
              f"answered without an import of it",
              sorted(asked - imported - answerable), [])


@tier("anywhere")
def check_a_malloc_zone_is_callable() -> None:
    """sqlite on Apple calls through _sqliteZone_->malloc and ->size rather
    than the malloc_zone_* functions: a guest that opens a database with the
    zone's members zero branches there. Each member is the trap of the public
    call that does the same job with the same arguments, zone first.
    """
    print("\na malloc zone the guest calls through")
    src = read_source("core/src/bridge/libc_bridge.mm")
    z = src[src.index('auto& zone = string_cells_["\\1malloc_zone"];'):]
    z = z[:z.index("    }  // and on into case 13")]
    check("the zone's function members are traps, at version 8's offsets",
          all(f'{{{at}, "{name}"}}' in z for at, name in (
              (8, "_malloc_zone_ios32_size"), (12, "_malloc_zone_malloc"),
              (16, "_malloc_zone_calloc"), (24, "_malloc_zone_free"),
              (28, "_malloc_zone_realloc"), (56, "_malloc_zone_memalign"))) and
          "trapForSymbol(name)" in z and
          "memory.write<uint32_t>(zone + kZoneVersion, 8);" in z, True)
    check("...and the three with no public twin are answered",
          all(f'sym == "{n}"' in z for n in (
              "_malloc_zone_ios32_size", "_malloc_zone_ios32_free_definite_size",
              "_malloc_zone_ios32_pressure_relief")), True)
    check("...listed where the chain claims them",
          all(f'{{"{n}", 12}}' in src for n in (
              "_malloc_zone_ios32_size", "_malloc_zone_ios32_free_definite_size",
              "_malloc_zone_ios32_pressure_relief", "_malloc_zone_memalign")), True)


@tier("anywhere")
def check_helper_dispatch() -> None:
    """Every compiler helper the bridge answers is answered without its lock.

    armv7 has no integer divide and no inline double arithmetic, so every
    division, modulo and float operation in a guest's source is a call to one
    of libgcc's helpers -- structurally the highest-frequency imports an armv7
    binary can have. A guest's parser can make ___umodsi3 four fifths of
    every trap it takes.

    They are answered out of one block at the head of LibcBridge::call, and
    every one of them reads its arguments, computes and returns. So each must
    also be on ObjCBridge's unlocked list: without that, seven guest threads
    queue on the bridge's own mutex for x % y. Counted out of the two files
    rather than kept in step by hand.
    """
    libc = read_source("core/src/bridge/libc_bridge.mm")
    start = libc.index("sym.helperPrefix()")
    # The block ends at the first line that closes it at the outer indent.
    end = libc.index("\n    }\n", start)
    block = libc[start:end]
    answered = set(re.findall(r'sym == "(___[A-Za-z0-9_]+)"', block))
    answered |= {f"___{op}vfp" for op in re.findall(r'op == "([a-z0-9]+)"', block)}
    # And the ones whose one body is the library's (___fixdfdi, ___cmpdi2,
    # ___divmodsi4 and the rest of what the C++ loop's table lacked), which
    # the bridge answers through ios32_import_answer.
    imports = (ROOT / "rust/crates/ios32-interpreter/src/imports.rs").read_text()
    answered |= {n for n, k in re.findall(r'\("(___[a-z0-9]+)", kind::(\w+)\)', imports)
                 if k.startswith(("FIX_", "FLOAT_", "CMP_", "UCMP_", "DIVMOD_", "UDIVMOD_"))}
    unlocked = set(re.findall(r'\{"(___[A-Za-z0-9_]+)", Unlocked::Libc\}',
                              read_source("core/src/bridge/objc_bridge.mm")))
    check("every compiler helper the bridge answers skips the bridge lock",
          sorted(answered - unlocked), [])
    check("the helper block answers a useful number of them",
          len(answered) >= 35, True)


@tier("anywhere")
def check_throw_census() -> None:
    """What the guest threw, and what each throw cost to walk.

    A guest whose loading screen stops moving has a trap histogram that says
    why it is busy -- as many ___cxa_throw in one heartbeat as
    allocate/begin/end, twenty thousand exceptions a second -- and then stops
    being able to help. It cannot say which twenty thousand, and it cannot say
    whether the cost is the count or the chain: a search phase calls the
    guest's own personality routine once per frame, so one throw down a deep
    chain is arbitrarily expensive on its own.

    Two counters answer it together, and neither is on the hot path in any
    way that matters: a bump per throw, a linear scan of at most sixteen
    type_info pointers, and a bump per frame searched. The names are read out
    of guest memory in the report and never at the throw.
    """
    hdr = read_source("core/include/ios32/libc_bridge.h")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    objc = read_source("core/src/bridge/objc_bridge.mm")

    check("a throw is counted where the guest makes it",
          "noteThrow(tinfo);" in libc, True)
    check("and a frame where the search walks one",
          "++unwind_frames_;" in libc, True)
    check("the kind is kept by type_info pointer, not by name",
          "uint32_t tinfo = 0;" in hdr and "guestString" not in
          libc[libc.index("noteThrow(tinfo);") - 400:
               libc.index("noteThrow(tinfo);")], True)
    # The Itanium type_info is a vtable pointer and then the name, so the
    # name is the second word -- and reading it belongs in the report.
    check("the name is read in the report, out of the second word",
          "memory_.read<uint32_t>(k[i].tinfo + 4)" in objc, True)
    check("the report says both numbers and the ratio between them",
          "frames searched (%.1f a " in objc, True)


@tier("local")
def check_libstdcxx_ostringstream() -> None:
    """The whole ostringstream group, read out of a guest's own instantiation.

    The streambuf table next door settles the *order* of the virtuals. This
    settles the other half: where a stream's pieces sit, and what the two
    addends are that a guest stores as its vptrs. The dispatch app instantiates
    basic_ostringstream over an allocator of its own, so its vtable, the construction
    vtable its VTT points at, and the VTT itself are all in the binary --

        __ZTVSt19basic_ostringstream...   44, 0, &TI, ~T, ~T-delete,
                                          -44, -44, &TI, Tv0_n12_~T, Tv0_n12_~T-delete
        __ZTT...                          V+12, TC+12, TC+32, V+32

    -- and libc_bridge.mm builds exactly those ten words and those four
    entries. 44 is where basic_ios starts inside an ostringstream; 12 and 32
    are the two address points; the negated pair is the virtual base looking
    back at the complete object.

    The numbers are taken out of the binary rather than written here, and then
    the source's own constants are compared against them: a table this side
    builds from a number nobody read is the thing the whole family was refused
    over.
    """
    import struct

    source = read_source("core/src/bridge/libc_bridge.mm")
    # Its allocator's mangled name, the instruction words of the inlined
    # destructor below and the Thumb load of the stream state are each app's,
    # and the overlay's to say.
    known = fixture_values("check_libstdcxx_ostringstream")
    if known is None:
        return
    if DISPATCH_APP.exists():
        out = subprocess.run(["nm", "-arch", "armv7", str(DISPATCH_APP)],
                             capture_output=True, text=True).stdout
        at = {}
        for line in out.splitlines():
            parts = line.split(None, 2)
            if len(parts) == 3 and parts[1] in "TtDdSsBb":
                at[parts[2].strip()] = int(parts[0], 16)
        mo = MachO.from_file(str(DISPATCH_APP))

        def word(a: int) -> int:
            d = mo.read(a, 4)
            return struct.unpack("<I", d)[0] if d and len(d) == 4 else -1

        alloc = known["allocator"]
        vtable = at.get("__ZTVSt19basic_ostringstream" + alloc, 0)
        vtt = at.get("__ZTTSt19basic_ostringstream" + alloc, 0)
        ctor = at.get("__ZTCSt19basic_ostringstream" + alloc + "0_So", 0)
        if vtable and vtt and ctor:
            # The offsets, as signed words. Everything else in the table is a
            # relocation into the same binary and is checked by position below.
            def signed(a: int) -> int:
                v = word(a)
                return v - (1 << 32) if v >= (1 << 31) else v

            check("the dispatch app's ostringstream vtable carries the virtual-base offset "
                  "in front of the primary address point, and its negation in "
                  "front of the second",
                  [signed(vtable), signed(vtable + 4),
                   signed(vtable + 20), signed(vtable + 24)],
                  [44, 0, -44, -44])
            check("its VTT names the two address points with the construction "
                  "vtable's two between them",
                  [word(vtt) - vtable, word(vtt + 4) - ctor,
                   word(vtt + 8) - ctor, word(vtt + 12) - vtable],
                  [12, 12, 32, 32])
            # And what this side builds, from the same numbers.
            shape = re.search(r"constexpr StreamShape kOss\{(\d+), (\d+), (\d+), "
                              r"(\d+), (\d+), (\d+)\};", source)
            check("the ostringstream this side builds puts basic_ios where "
                  "the dispatch app's vtable says it is",
                  int(shape.group(2)) if shape else None, signed(vtable))
            check("...and stores the two vptrs at the addends the VTT uses",
                  [f"vt + {shape.group(6)}" if shape else None,
                   "memory.write<uint32_t>(self, vt + 12);" in source],
                  [f"vt + {word(vtt + 12) - vtable}", True])
        # The stringbuf table's address point is two words in, which is the
        # same reading as the streambuf one next door: word 1 is the type_info,
        # so the functions start at word 2.
        sb = at.get("__ZTVSt15basic_stringbuf" + alloc, 0)
        if sb:
            check("the dispatch app's stringbuf vtable holds its type_info one word in",
                  word(sb + 4) == at.get("__ZTISt15basic_stringbuf" + alloc, -1), True)
            check("...so this side's stringbuf vptr is the table plus eight",
                  "memory.write<uint32_t>(self + shape.buf, sbvt + 8);" in source, True)

    # The same three facts, from the other side: a guest that inlines the
    # destructor writes the ABI out as instructions.
    #
    # An inlined ~basic_ostringstream is the sequence below, and it is
    # the crash the family was refused over -- with the VTT unbound,
    # `sub r1, r1, #12` reads 0xfffffff4.
    #
    #     ldr r1, [r0]        ; VTT[0], the primary address point
    #     str r1, [sp, #4]    ; -> the object's vptr
    #     sub r1, r1, #12     ; the virtual-base offset, three words in front
    #     ldr r0, [r0, #12]   ; VTT[3], the virtual base's address point
    #     ldr r1, [r1]
    #     ...
    #     str r0, [r6, r1]    ; -> the object's second vptr
    #     add r0, r2, #8      ; the stringbuf table's address point
    if CONFORMS_TO_PROTOCOL_APP.exists():
        mo = MachO.from_file(str(CONFORMS_TO_PROTOCOL_APP))
        words = known["inlined_destructor"]
        want = b"".join(struct.pack("<I", w) for w in words)
        found = []
        for s in mo.sections:
            if s.sectname != "__text":
                continue
            data = mo.read(s.addr, s.size) or b""
            i = data.find(want)
            while i >= 0:
                found.append((s.addr + i, data[i + 20:i + 40]))
                i = data.find(want, i + 1)
        check("the conforms_to_protocol app inlines the ostringstream vptr stores exactly once",
              len(found), 1)
        if found:
            tail = [w for (w,) in struct.iter_unpack("<I", found[0][1])]
            # `add rd, rn, #imm` in ARM is 0xE28.. with the immediate in the
            # low byte, which is what says where the stringbuf's address point
            # is; the two loads above give 12 for both the offset in front of
            # the table and the VTT's fourth entry.
            check("...and the three numbers in it are twelve, twelve and eight",
                  [words[2] & 0xFF, words[3] & 0xFF,
                   next((w & 0xFF) for w in tail if (w & 0xFFFFF000) == 0xE2820000)],
                  [12, 12, 8])

    # And where the stream state lives, out of the primary app's own code,
    # which reads it through the vptr rather than at a constant offset:
    #
    #     ldr.w r0, [r0, #-12]   ; the virtual-base offset
    #     add   r0, r1           ; -> basic_ios
    #     ldr   r1, [r0, #0x14]  ; _M_streambuf_state
    #
    # The 20 is decoded out of the Thumb encoding rather than written here:
    # a `ldr rt, [rn, #imm5*4]` is 0x6800 with imm5 in bits 10..6.
    if PRIMARY.exists():
        mo = MachO.from_file(str(PRIMARY))
        want = bytes.fromhex(known["stream_state_load"])
        sites = []
        for s in mo.sections:
            if s.sectname != "__text":
                continue
            data = mo.read(s.addr, s.size) or b""
            i = data.find(want)
            while i >= 0:
                sites.append(s.addr + i)
                i = data.find(want, i + 1)
        check("the primary app reads its stream's state through the virtual-base offset",
              len(sites), 1)
        if sites:
            instruction = struct.unpack("<H", want[6:8])[0]
            check("...at twenty bytes into basic_ios, which is where this side "
                  "writes it", [(instruction >> 6) & 0x1F, "kIosState = 20" in source],
                  [5, True])


@tier("anywhere")
def check_libsystem_atomics() -> None:
    """OSAtomic, OSMemoryBarrier and OSSpinLock, none of which did their job.

    The same mistake the exclusive monitor already had corrected, one level up.
    STREX used to succeed unconditionally on a comment that said
    "single-threaded for now"; these were a read, an arithmetic operation and a
    write, on a comment that said a race could not be observed. Guest contexts
    have host threads of their own -- which is how every one of these apps runs
    -- so it can, and the failure is the one this project keeps being bitten
    by: not a crash, but a lost update and two threads quietly inside one
    critical section.

    OSMemoryBarrier is the sharpest of the three, because the instruction form
    and the library form are the same request and were answered two different
    ways: OP_BARRIER emits a sequentially consistent fence and explains why,
    while the call did nothing at all. Unity's preload handshake rests on it --
    the worker publishes the finished operation, calls it, and waits; the main
    loop reads that field, integrates and posts. Without a fence the main loop
    can miss the field, and then it polls a queue that never drains while the
    worker waits for a post that never comes. The apps that import it import
    OSAtomicCompareAndSwap32Barrier as well.

    OSSpinLock answered "taken" without taking anything too. It could not be
    fixed in place -- a wait spun inside the bridge's own critical section
    holds the lock its holder needs to reach the unlock -- so it moved to
    dispatchGuestMutex, where the three waits that answer a contended
    pthread_mutex already are. Apps import the pair.
    """
    print("\nlibSystem atomics")
    src = read_source("core/src/bridge/libc_bridge.mm")
    # The OSAtomic family's one body is the library's now
    # (rust/crates/ios32-interpreter/src/imports.rs), which the loop answers
    # where the guest calls one and the bridge answers through.
    imports = (ROOT / "rust/crates/ios32-interpreter/src/imports.rs").read_text()
    # Every read-modify-write goes through the host compare-and-swap the
    # interpreter's own exclusive pair is built on, in a loop, rather than
    # through a plain write.
    check("the OSAtomic read-modify-writes go through a compare-and-swap",
          "match unsafe { memory::cas32(base, cell, was, now) } {" in imports
          and 'if (sym == "_OSAtomicAdd32"' not in src, True)
    # Including the bit forms, whose neighbours belong to other threads.
    check("...the bit forms too, byte-wide",
          "match unsafe { memory::cas8(base, at, was, now) } {" in imports, True)
    # And compare-and-swap is one operation rather than a compare and a store.
    check("...and OSAtomicCompareAndSwap is one operation",
          "match unsafe { memory::cas32(base, r2, r0, r1) } {" in imports, True)
    # The library barrier is the instruction barrier.
    interpreter = (ROOT / "rust/crates/ios32-interpreter/src/execute.rs").read_text()
    check("OSMemoryBarrier fences, the way the instruction does",
          "        kind::MEMORY_BARRIER => {\n            fence(Ordering::SeqCst);" in imports
          and "        Op::Barrier => fence(Ordering::SeqCst),\n" in interpreter, True)
    # And so does the instruction where a block of the JIT runs it, which made no word of it
    # until 2026-12-13: a session's threads run their blocks at once on host threads of their
    # own, and the host orders memory weakly. `fence(SeqCst)` is `dmb ish` on this host, and so
    # is the word a block makes of a DMB, a DSB or an ISB; the call is answered by the loop,
    # whichever engine its caller is in. (tests/checks/jit.py,
    # check_a_guest_barrier_is_a_host_barrier_in_a_block, reads the words a block makes of each
    # and runs two threads through them.)
    jit = {n: (ROOT / "rust/crates/ios32-jit/src" / n).read_text() for n in ("form.rs", "emit.rs", "a64.rs")}
    check("...and where a block runs the instruction it is the same fence, `dmb ish`",
          ("        Op::Barrier => Form::Fence,\n" in jit["form.rs"],
           "            Form::Fence => {\n                if !self.mutated(Mutation::BarrierDropped) {\n"
           "                    self.push(A64::DmbIsh);\n" in jit["emit.rs"],
           "            A64::DmbIsh => 0xD503_3BBF,\n" in jit["a64.rs"]), (True, True, True))
    # And a Barrier form is its plain form between two full fences, as Apple's
    # are (a dmb ish either side): the exclusive pair alone lets a store before
    # it pass a load after it, which a Dekker flag raised with one depends on
    # not happening. Every Barrier name has its own kind; no plain one does.
    named = re.findall(r'\("(_OSAtomic\w+)", kind::(\w+)( \+ kind::BARRIER)?\)', imports)
    check("...and the Barrier forms fence either side of their plain form's answer, and only they",
          (sorted(n for n, _, b in named if n.endswith("Barrier") != bool(b)), len(named) > 35,
           "        fence(Ordering::SeqCst);\n        // SAFETY: by the contract above, handed on.\n"
           "        let answered = unsafe { answer(kind.wrapping_sub(kind::BARRIER), name, cpu, env, asker) };\n"
           "        fence(Ordering::SeqCst);\n" in imports),
          ([], True, True))
    # And the spin locks are answered where the waiting already lives, not
    # here: a wait spun inside the bridge's own critical section holds the one
    # lock the holder needs to reach its unlock, which is the deadlock
    # _pthread_mutex_lock grew a pump, a handover and a bounded takeover to
    # avoid. libc no longer answers them at all.
    objc = read_source("core/src/bridge/objc_bridge.mm")
    symh = read_source("core/include/ios32/bridge_sym.h")
    check("the spin locks left libc for the guest-mutex path",
          "// The spin locks are not here any more." in src
          and 'if (sym == "_OSSpinLockLock" || sym == "_OSSpinLockUnlock"' not in src
          and 'sym == "_OSSpinLockLock" || sym == "_os_unfair_lock_lock";' in objc,
          True)
    check("...through a gate of their own at the head of the chain",
          'bool spinPrefix() const {' in symh
          and 'word_ == symWord("_OSSpinL", 8)' in symh
          and "if (__builtin_expect(sym.spinPrefix(), 0)) {" in objc, True)
    # OSSpinLockTry answers the opposite way round from pthread_mutex_trylock:
    # true when it got the lock, where pthread answers zero.
    check("...and the try form's verdict is inverted, both ways",
          "returnToGuest(interpreter, spin_try ? 1 : 0);" in objc
          and "returnToGuest(interpreter, spin_try ? 0 : 16 /* EBUSY */);" in objc,
          True)
    # And when a guest runtime gives up, the report says where it gave up
    # from. The name of the function that called abort says nothing about why: a
    # collector prints "Collecting from unknown thread" to stderr and then calls
    # abort, and the two lines sit next to each other in the log with nothing
    # tying them together.
    check("an abort carries the chain that reached it",
          "what += objc.guestCallChain(cpu.r[7]);" in src, True)


# The whole of what a guest can reach a socket through, and what each name is
# for. The list is the test: the argument against opening networking at all was
# that a guest handed a descriptor goes on to call the rest of these, so a
# family with a hole in it is the failure that argument described.
SOCKET_FAMILY = {
    "_socket": "a descriptor",
    "_socketpair": "two joined descriptors",
    "_connect": "reaching a peer",
    "_bind": "taking an address",
    "_listen": "accepting on it",
    "_accept": "a descriptor per peer",
    "_shutdown": "half-closing",
    "_send": "writing",
    "_recv": "reading",
    "_sendto": "writing a datagram",
    "_recvfrom": "reading one, with its sender",
    "_sendmsg": "writing scattered buffers",
    "_recvmsg": "reading into them",
    "_setsockopt": "options in",
    "_getsockopt": "options out",
    "_getsockname": "the local address",
    "_getpeername": "the remote one",
    "_select": "waiting on several",
    "_poll": "the same, the other spelling",
    "_ioctl": "FIONBIO and FIONREAD",
    "_fcntl": "O_NONBLOCK",
    "_close": "giving one back",
    "_getaddrinfo": "a name to addresses",
    "_freeaddrinfo": "giving that answer back",
    "_gai_strerror": "what went wrong with it",
    "_gethostbyname": "the older resolver",
    "_gethostbyname2": "and its family argument",
    "_gethostbyaddr": "the reverse of it",
    "_getnameinfo": "an address to a name",
    "___h_errno": "where that failure is reported",
    "_htons": "port order",
    "_htonl": "address order",
    "_ntohs": "back again",
    "_ntohl": "and again",
    "_inet_addr": "a dotted quad",
    "_inet_aton": "the checked form of it",
    "_inet_ntoa": "the way back",
    "_inet_ntop": "the modern way back",
    "_inet_pton": "and the modern way in",
    "_getifaddrs": "this device's own addresses",
    "_freeifaddrs": "giving that list back",
    "_if_nametoindex": "an interface by name",
    "_gethostname": "this device's name",
}


# The guest struct layouts every shim in the family is written against, as
# _Static_asserts. Sizes come out of the bridge source where it names them, so
# a constant changed there without the shape really changing fails here. The
# offsets are the ones the shims read and write at, and the three that matter
# most are addrinfo's pointers: Darwin puts ai_canonname before ai_addr and
# glibc does not, so a layout copied from the wrong platform's netdb.h reads
# the address as a string and hands the guest a canonical name it will walk.
_ABI_PROBE = """
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <netdb.h>
#include <ifaddrs.h>
#include <poll.h>
#include <stddef.h>
#define A(e) _Static_assert(e, #e)
/* Not decoration: without this every assertion below is about whichever
   machine the compiler defaulted to, and the ones that matter would pass. */
A(sizeof(void*) == %(pointer)d);
A(sizeof(socklen_t) == 4);
A(sizeof(struct sockaddr_in) == %(sockaddr_in)d);
A(sizeof(struct sockaddr_in6) == 28);
A(sizeof(fd_set) == %(fd_set)d);
A(sizeof(struct pollfd) == 8);
A(offsetof(struct pollfd, events) == 4);
A(offsetof(struct pollfd, revents) == 6);
A(sizeof(struct timeval) == %(timeval)d);
A(sizeof(struct iovec) == %(iovec)d);
A(sizeof(struct ifaddrs) == %(ifaddrs)d);
A(sizeof(struct addrinfo) == %(addrinfo)d);
A(sizeof(struct hostent) == %(hostent)d);
A(sizeof(struct msghdr) == %(msghdr)d);
/* The numbers that cross untranslated, because they are the same kernel's. */
A(AF_INET == 2 && AF_INET6 == 30 && SOCK_STREAM == 1 && SOCK_DGRAM == 2);
A(SO_RCVTIMEO == 0x1006 && SO_SNDTIMEO == 0x1005);
A(EAI_NONAME == 8);
%(offsets)s
int main(void) { return 0; }
"""


# Where each member of the three built-by-hand structs sits in the guest. Only
# the guest's, because the host's are reached through its own headers and by
# name; these are the numbers a shim writes at, and getting one of them wrong
# is a field written over its neighbour rather than a compile error.
_ABI_OFFSETS = """
A(offsetof(struct addrinfo, ai_flags) == 0);
A(offsetof(struct addrinfo, ai_family) == 4);
A(offsetof(struct addrinfo, ai_socktype) == 8);
A(offsetof(struct addrinfo, ai_protocol) == 12);
A(offsetof(struct addrinfo, ai_addrlen) == 16);
A(offsetof(struct addrinfo, ai_canonname) == %(ai_canonname)d);
A(offsetof(struct addrinfo, ai_addr) == %(ai_addr)d);
A(offsetof(struct addrinfo, ai_next) == %(ai_next)d);
A(offsetof(struct hostent, h_name) == 0);
A(offsetof(struct hostent, h_aliases) == 4);
A(offsetof(struct hostent, h_addrtype) == 8);
A(offsetof(struct hostent, h_length) == 12);
A(offsetof(struct hostent, h_addr_list) == 16);
A(offsetof(struct msghdr, msg_name) == 0);
A(offsetof(struct msghdr, msg_namelen) == 4);
A(offsetof(struct msghdr, msg_iov) == 8);
A(offsetof(struct msghdr, msg_iovlen) == 12);
A(offsetof(struct msghdr, msg_control) == 16);
A(offsetof(struct msghdr, msg_controllen) == 20);
A(offsetof(struct msghdr, msg_flags) == 24);
"""


# What the host's own sockets do, asked of the host rather than assumed. Every
# line here is a claim a shim is written on top of, and three of them are
# claims written into its comments -- which is the reason this exists at all:
# an assertion nobody checked is how a comment comes to say the opposite of
# what the platform does.
_BEHAVIOUR_PROBE = r"""
#include <sys/socket.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>

static int waitfor(int fd, short events) {
    struct pollfd p = {fd, events, 0};
    poll(&p, 1, 5000);
    return p.revents;
}

int main(void) {
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    fcntl(srv, F_SETFL, fcntl(srv, F_GETFL, 0) | O_NONBLOCK);
    struct sockaddr_in at;
    memset(&at, 0, sizeof at);
    at.sin_family = AF_INET;
    at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    /* sin_len deliberately left zero, the way a caller that memsets and fills
       in three fields leaves it. */
    printf("bind with sin_len zero %d\n", bind(srv, (struct sockaddr*)&at, sizeof at));
    socklen_t n = sizeof at;
    getsockname(srv, (struct sockaddr*)&at, &n);
    printf("getsockname wrote %u\n", n);
    listen(srv, 4);

    int cl = socket(AF_INET, SOCK_STREAM, 0);
    fcntl(cl, F_SETFL, fcntl(cl, F_GETFL, 0) | O_NONBLOCK);
    int rc = connect(cl, (struct sockaddr*)&at, sizeof at);
    printf("nonblocking connect errno %d\n", rc == 0 ? 0 : errno);
    printf("connect completes on pollout %d\n", (waitfor(cl, POLLOUT) & POLLOUT) != 0);
    int pending = 1;
    socklen_t plen = sizeof pending;
    getsockopt(cl, SOL_SOCKET, SO_ERROR, &pending, &plen);
    printf("so_error after that %d\n", pending);

    waitfor(srv, POLLIN);
    int acc = accept(srv, NULL, NULL);
    int inherited = 0;
    socklen_t ilen = sizeof inherited;
    getsockopt(acc, SOL_SOCKET, SO_NOSIGPIPE, &inherited, &ilen);
    printf("accepted inherits so_nosigpipe %d\n", inherited);

    char b[4];
    errno = 0;
    /* Sequenced, because the order printf evaluates its arguments in is not
       fixed and errno read first is the errno of whatever ran before. */
    ssize_t empty = recv(cl, b, sizeof b, 0);
    int why = errno;
    printf("recv on an empty one %zd %d\n", empty, why);
    printf("eagain is %d\n", EAGAIN);
    printf("einprogress is %d\n", EINPROGRESS);

    close(acc);
    int rev = waitfor(cl, POLLIN);
    printf("closed peer shows pollin pollhup %d %d\n",
           (rev & POLLIN) != 0, (rev & POLLHUP) != 0);
    printf("recv after that %zd\n", recv(cl, b, sizeof b, 0));
    return 0;
}
"""


def _abi_probe(tmp: Path, sdk: str, target: str, sizes: dict) -> tuple[int, str]:
    src = tmp / f"abi_{target}.c"
    src.write_text(_ABI_PROBE % sizes)
    r = subprocess.run(
        ["xcrun", "--sdk", sdk, "clang", "-target", target,
         "-isysroot", subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"],
                                     capture_output=True, text=True).stdout.strip(),
         "-fsyntax-only", str(src)],
        capture_output=True, text=True)
    return r.returncode, r.stderr


@tier("local")
def check_sockets() -> None:
    """The BSD socket family, over the two things that decide whether it works.

    The refusal this replaced argued that half a network stack is worse than
    none, because a guest handed a working descriptor goes on to connect, send,
    select and walk a resolver answer. That argument is the specification, and
    the first half of this is the completeness it asks for: every call in
    SOCKET_FAMILY is really compared against, and every socket import of the
    staged app the family was written for is answered. `make census` cannot say this --
    it matches a bare name anywhere in the sources, so `select`, `send`,
    `connect`, `bind` and `accept` all read as answered from the English in a
    comment, which is why the census only ever named six of them.

    The second half is the guest's ABI, which is what every one of these shims
    is really built on. sockaddr_in, sockaddr_in6, fd_set and pollfd are the
    same bytes in both worlds and are passed through; addrinfo, hostent,
    msghdr, iovec and timeval are not and are built or translated by hand. Both
    halves of that claim are put to the SDK the guest was compiled against and
    to the host's own headers, so a shape that is not what the shim thinks fails
    here rather than in an app -- and the pass-throughs are asserted to be the
    same *and* the translations to be different, because a translation nobody
    needed is as wrong as one that was missed.

    And last, the host behaviour the waiting is written on top of, asked rather
    than assumed. Three of those answers are claims that appear in the shims'
    own comments.
    """
    print("\nbsd sockets")
    src = read_source("core/src/bridge/libc_bridge.mm")

    answered = set(re.findall(r'sym == "(_+\w+)"', src))
    check("every call in the family is answered",
          sorted(s for s in SOCKET_FAMILY if s not in answered), [])
    # The refusal, and the resolver's stand-in for one, both gone. A name that
    # is compared against and then refused is the failure this replaced.
    check("socket() no longer refuses the whole protocol family",
          "EAFNOSUPPORT" in src, False)
    check("the resolver really resolves",
          "::getaddrinfo(" in src and "::gethostbyname2(" in src, True)

    # An app with a network game. Its import list is the floor the census
    # measured, and it is read from the binary rather than repeated; how many
    # it has at least is the overlay's to say.
    if not CATEGORIES_APP.exists():
        check("the app the family was written for is staged", False, True)
    elif (known := fixture_values("check_sockets")) is not None:
        nm = subprocess.run(["nm", "-u", str(CATEGORIES_APP)], capture_output=True, text=True)
        wanted = sorted({s for s in nm.stdout.split() if s in SOCKET_FAMILY})
        check("the staged app's socket imports are found", len(wanted) >= known["imports_least"], True)
        check("every one of them is answered",
              [s for s in wanted if s not in answered], [])

    # No wait may hold the guest. Both halves go for the length of one, and the
    # thread pump is asked for on the way out -- which is the whole of what the
    # refusal was worried about, and the only part of it a source read can pin.
    wait = re.search(r"auto waitAsking = .*?\n    \};", src, re.S)
    check("there is one place the family waits", bool(wait), True)
    body = wait.group(0) if wait else ""
    check("the wait gives up the guest turn and the bridge",
          ("lendGuestTurn()" in body, "regainGuestTurn(lent)" in body), (True, True))
    check("and asks for the thread pump on the way out", "yield_ = true;" in body, True)
    check("no shim blocks on a socket the host still calls blocking",
          "O_NONBLOCK" in src and "adoptSocket" in src, True)

    def const(name: str) -> int:
        m = re.search(rf"constexpr uint32_t {name} = (\d+)", src)
        return int(m.group(1)) if m else -1

    guest = {
        "offsets": "",
        "pointer": 4,
        "sockaddr_in": const("kSockAddrIn"),
        "fd_set": const("kFdSetWords") * 4,
        "timeval": 8,
        "iovec": 8,
        "ifaddrs": const("kIfAddrs"),
        "addrinfo": const("kAddrInfo"),
        "ai_canonname": 20,
        "ai_addr": 24,
        "ai_next": 28,
        "hostent": const("kHostEnt"),
        "msghdr": const("kMsgHdr"),
    }
    check("the widths the shims name are read out of the source",
          sorted(k for k, v in guest.items() if isinstance(v, int) and v <= 0), [])
    guest["offsets"] = _ABI_OFFSETS % guest
    # The three pointer members the shims place by hand rather than by name.
    check("the addrinfo writer puts the canonical name, the address and the "
          "link where Darwin does",
          [f"link + {guest[k]}" in src
           for k in ("ai_canonname", "ai_addr", "ai_next")],
          [True, True, True])

    with tempfile.TemporaryDirectory() as tmp:
        tmpd = Path(tmp)
        rc, err = _abi_probe(tmpd, "iphoneos", "armv7-apple-ios8.0", guest)
        check("every guest layout is what the iOS SDK says it is",
              (rc, err.strip().splitlines()[0] if err.strip() else ""), (0, ""))

        # And the other side of the same claim. Passed through unchanged where
        # the two agree, built by hand where they do not -- so this asserts the
        # host's widths, which differ from the guest's in exactly five places.
        host = dict(guest)
        host.update(offsets="", pointer=8, timeval=16, iovec=16, ifaddrs=56,
                    addrinfo=48, hostent=32, msghdr=48)
        rc, err = _abi_probe(tmpd, "macosx", "arm64-apple-macos12.0", host)
        check("and the host's are what the shims translate to",
              (rc, err.strip().splitlines()[0] if err.strip() else ""), (0, ""))
        check("the shapes that are passed through are the same either side",
              [k for k in ("sockaddr_in", "fd_set") if guest[k] != host[k]], [])
        check("the shapes that are built by hand are not",
              sorted(k for k in ("addrinfo", "hostent", "msghdr", "iovec", "timeval")
                     if guest[k] == host[k]), [])

        # The host's own answers, which the waiting is written against.
        beh = tmpd / "behaviour.c"
        beh.write_text(_BEHAVIOUR_PROBE)
        exe = tmpd / "behaviour"
        built = subprocess.run(["xcrun", "clang", "-o", str(exe), str(beh)],
                               capture_output=True, text=True)
        if built.returncode != 0:
            check("the socket behaviour probe builds", built.stderr.strip(), "")
            return
        ran = subprocess.run([str(exe)], capture_output=True, text=True)
        got = dict(re.findall(r"^([a-z_ ]+?) (-?\d+(?: -?\d+)*)$", ran.stdout, re.M))
        eagain = got.get("eagain is")
        einprogress = got.get("einprogress is")
        # readSockaddr repairs sa_len on the way through and says in as many
        # words that this is not what makes the call work. That is only true if
        # the kernel takes the length from the argument, so it is asked.
        check("a sockaddr_in whose sin_len is zero binds anyway",
              got.get("bind with sin_len zero"), "0")
        check("and the kernel answers addresses at their real length",
              got.get("getsockname wrote"), str(guest["sockaddr_in"]))
        # The connect shim's whole path: EINPROGRESS, then POLLOUT, then
        # SO_ERROR as the verdict.
        check("a nonblocking connect is in progress rather than failed",
              got.get("nonblocking connect errno"), einprogress)
        check("it completes as writability", got.get("connect completes on pollout"), "1")
        check("and reports its verdict through SO_ERROR",
              got.get("so_error after that"), "0")
        # Why an accepted descriptor is adopted rather than assumed.
        check("an accepted descriptor does not inherit SO_NOSIGPIPE",
              got.get("accepted inherits so_nosigpipe"), "0")
        check("an empty nonblocking read is the would-block answer the wait "
              "is put around",
              got.get("recv on an empty one"), f"-1 {eagain}")
        # select translates a hang-up into readability; that is only right if
        # the read that follows is the end of stream rather than an error.
        check("a peer that closed shows as readable, not only as hung up",
              got.get("closed peer shows pollin pollhup"), "1 1")
        check("and the read behind it is the end of the stream",
              got.get("recv after that"), "0")


_THROWS_BESIDE_A_STREAM = """
namespace std {
struct exception { exception() noexcept; virtual ~exception() noexcept; virtual const char* what() const noexcept; };
inline exception::exception() noexcept {}
struct runtime_error : exception { explicit runtime_error(const char*); ~runtime_error() noexcept override; void* said; };
struct overflow_error : runtime_error { explicit overflow_error(const char*); ~overflow_error() noexcept override; };
}
struct Refusal { virtual ~Refusal() {} };
struct Timeout : Refusal { ~Timeout() override {} };
// Ahead of the type_infos, as the linkers of the time put the pointers to what is imported.
extern char stream[] __asm("STREAM");
extern "C" __attribute__((used)) const void* const theStream[] = {stream};
extern "C" int passesOneOfTheRuntimes() {
    try { try { throw Timeout(); } catch (std::overflow_error&) { return 1; } } catch (...) { return 2; }
}
extern "C" int byItsBase() {
    try { throw std::overflow_error("a sum"); } catch (std::exception&) { return 3; } catch (...) { return 4; }
}
"""

_THROWS_BESIDE_A_STREAM_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/usr/lib/libc++.1.dylib'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ ___cxa_throw, ___cxa_begin_catch, ___cxa_end_catch, ___cxa_allocate_exception, ___cxa_free_exception,
                   ___gxx_personality_sj0, __Unwind_SjLj_Register, __Unwind_SjLj_Unregister, __Unwind_SjLj_Resume,
                   __ZSt9terminatev, __ZdlPv, __ZdlPvm, __ZNSt3__14coutE, __ZSt5wcout, __ZSt4cout, __ZTISt9exception,
                   __ZTISt14overflow_error, __ZTVSt9exception, __ZNSt14overflow_errorC1EPKc,
                   __ZNSt14overflow_errorD1Ev, __ZNSt9exceptionD2Ev, __ZTVN10__cxxabiv117__class_type_infoE,
                   __ZTVN10__cxxabiv120__si_class_type_infoE ]
...
"""


@tier("mac")
def check_a_throw_in_an_app_with_a_standard_stream() -> None:
    """A C++ exception is caught or passed on by its type in an app that also imports std::cout or std::wcout.

    The records of std::exception and what derives from it are made by this side, over the vtables of the guest's own
    type_infos. A stream's tables come with them, and were made as the stream was bound, before those vtables were
    where the import came first: no catch could read a record then. A thread of a remote desktop's app ended so,
    throwing a class of its own past a catch of std::overflow_error."""
    print("\na throw in an app with a standard stream")
    entries = ("passesOneOfTheRuntimes", "byItsBase")
    streams = {"libc++'s cout": "__ZNSt3__14coutE", "wcout": "__ZSt5wcout", "libstdc++'s cout": "__ZSt4cout"}
    got = {}
    with tempfile.TemporaryDirectory() as tmp:
        where = Path(tmp)
        (where / "libc++.tbd").write_text(_THROWS_BESIDE_A_STREAM_STUB)
        for name, symbol in streams.items():
            (where / "a.mm").write_text(_THROWS_BESIDE_A_STREAM.replace("STREAM", symbol))
            subprocess.run(["xcrun", "-sdk", "iphoneos", "clang++", "-arch", "armv7", "-miphoneos-version-min=8.0",
                            "-dynamiclib", "-nostdlib", "-Os", "-fexceptions", "-Wl,-no_adhoc_codesign", "-install_name",
                            "@executable_path/a.dylib", str(ROOT / "tools/inject/libSystem.tbd"),
                            str(where / "libc++.tbd"), str(where / "a.mm"), "-o", str(where / "a.dylib")],
                           check=True, capture_output=True, timeout=120)
            subprocess.run([str(M32RUN), "--build-image", str(where / "a.dylib"), str(where / "a.i32")], check=True,
                           capture_output=True, timeout=120)
            names = subprocess.run(["xcrun", "nm", str(where / "a.dylib")], capture_output=True, text=True).stdout
            at = {n: a for a, n in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
            r = subprocess.run([str(M32RUN), str(where / "a.i32"), "--classes", "0",
                                *(word for entry in entries for word in ("--guestcall", "0x" + at[entry]))],
                               capture_output=True, text=True, timeout=120)
            got[name] = re.findall(r"^  call 0x[0-9a-f]+  (?:returned .*0x)?(.*)$",
                                   re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)
    check("a class of its own passes a catch of std::overflow_error, and one of those is caught as std::exception",
          got, dict.fromkeys(streams, ["2", "3"]))


@tier("local")
def check_guest_signals() -> None:
    """A fault the guest asked to be told about is one it is told about.

    sigaction and signal answered success and remembered nothing, which is the
    same to the guest as "installed" and not the same at all. Two things do
    this and both matter: a crash reporter catches every fatal signal so it
    can write a report and chain to whoever was there before it, and a runtime
    turns a null dereference into an exception by catching SIGSEGV. An app
    can have both, from two different places, and the fault that reached them
    was one it should never have had, which is what the last four checks here are about.

    Every line here is content. The chained handler is what a crash reporter
    keeps so it can call whoever was there before it; the register file in the
    mcontext is what a reporter prints and what a collector reads its boundary
    out of; and the one-shot is what keeps a handler that faults from being a
    loop with the app's own reporter at the bottom of it.
    """
    print("\nguest signals")
    if not DISPATCH_IMAGE.exists():
        check("the signal probe's app is staged", False, True)
        return
    r = subprocess.run(
        [str(M32RUN), str(DISPATCH_IMAGE), "--classes", "0", "--signals"],
        capture_output=True, text=True, timeout=300,
    )
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("the probe runs to the end", r.returncode, 0)

    def line(pattern: str) -> str:
        m = re.search(pattern, out)
        return m.group(1) if m else "missing"

    # What a chaining reporter needs, and what sixteen bytes of zeros denied
    # it: the handler that was there before this one.
    check("a fresh signal has no handler to hand back",
          line(r"the first install found (\w+) there"), "0")
    check("...and the next install is handed the one before it",
          line(r"the second install found (\w+) with"), "0xaaaa1")
    check("...with its flags, because SA_SIGINFO decides the signature",
          line(r"second install found \w+ with flags (\w+)"), "0x40")

    # The delivery itself. The return address is nought on purpose: every
    # handler this is for leaves by longjmp, and one that returns faults again
    # into the guard below.
    check("the fault goes to the guest's own handler",
          line(r"delivered (\w+) to"), "yes")
    check("...at the handler's address, with the mode bit off",
          line(r"delivered \w+ to (\w+) with"), "0xbbbb0")
    check("...with the signal number as its first argument",
          line(r"with r0=(\d+)"), "11")
    check("...returning to the sigreturn trap", line(r"returning to the sigreturn trap: (\w+)"), "yes")
    # Mono's handler returns, having written its exception path into the
    # context: that is its NullReferenceException. One that returns without
    # moving the pc is refused, as the one-shot always was.
    check("sigreturn resumes at the context's pc with its registers",
          line(r"sigreturn resumes at (\w+ with r4=\w+)"), "0x9998 with r4=0x7777")
    check("...and refuses a handler that left the pc on the fault",
          line(r"a handler that returns where it faulted: (\w+)"), "refused")
    # The code and the exception state are an iPhone 5's (iOS 9.0.2, the
    # device probe's os.signal rows): SEGV_ACCERR for every SIGSEGV, the
    # exception number nought, and the fault status a read of the null page
    # has there, a translation fault on a page.
    check("the siginfo says which signal and where",
          line(r"siginfo: signo (\d+ code \d+ addr \w+)"), "11 code 2 addr 0")
    check("the ucontext carries an mcontext",
          line(r"ucontext: mcsize (\d+, mcontext \w+, exception \d+, fsr \w+)"),
          "340, mcontext set, exception 0, fsr 0x7")
    # The rest of the fault status, read where it is made: a page nothing maps
    # is a translation fault (7), a mapped page that refused the access and
    # the kernel's half a permission fault (0xf), and a store sets WnR --
    # 0xf reading 0xe0000000 and 0x80f writing code, on the device.
    turn = read_source("core/src/bridge/objc_bridge.mm")
    check("...whose fault status is the processor's, a store's with WnR",
          ("const bool refused = fault_addr >= 0x80000000u ||" in turn,
           "(fault_addr >= 0x1000u && memory_.isMapped(fault_addr));" in turn,
           "const uint32_t fsr = (refused ? 0xfu : 0x7u) | (store ? 0x800u : 0u);" in turn,
           "case OP_STR: case OP_STRB: case OP_STRH: case OP_STRD: case OP_STM:" in turn),
          (True, True, True, True))
    # The register file is the half a null ucontext cost: a handler that reads
    # uc_mcontext twenty-eight bytes in dies on it.
    check("...and the mcontext carries the register file",
          line(r"register file it carries: (r0=\w+ r4=\w+ sp=\w+ lr=\w+)"),
          "r0=0x1111 r4=0x4444 sp=0xb6008000 lr=0x5555")
    check("a fault inside a handler is not delivered again",
          line(r"without leaving the first: (\w+)"), "refused")
    check("...and the longjmp out is what ends it",
          line(r"after the longjmp out: (\w+)"), "delivered")

    # And where the fault itself came from, which was not a handler at all.
    #
    # pthread_get_stackaddr_np used to answer with the top of the callback
    # slice the caller's sp was on. A collector asks once and keeps the
    # answer; it then subtracts it from an sp on a *different* slice, and a
    # top below that sp underflows the subtraction into a range of four
    # billion bytes. Boehm walks that range in the 0x1fc-byte pieces
    # GC_mark_from cuts and dies on the first one past the end of the
    # mapping -- always the region's end plus (sp mod 0x1fc), and always moving
    # when the region moves.
    #
    # The property is an agreement rather than a number: every slice has to
    # be told the same top, and that top has to be at or above the highest sp
    # any slice can have. A per-slice answer fails the first; a top taken
    # from the outermost slice fails the second.
    check("every callback slice is told the same stack top",
          line(r"the two agree: (\w+)"), "yes")
    check("...and it is above every slice's sp",
          line(r"above every slice's sp: (\w+)"), "yes")
    # Read from the header rather than written down here. The region is placed
    # against the main stack -- it sits directly on top of the slices, so the
    # bound is its top and the extent is the pair -- and a literal address in
    # a test is what the m32run probe beside this one had, which stopped being
    # an address the day the region moved.
    hdr = read_source("core/include/ios32/objc_bridge.h")
    layout: dict[str, int] = {}
    for name in ("kGuestStackTop", "kGuestStackSize", "kCallStackSlice",
                 "kCallStackDepth", "kCallStackSize", "kCallStackBase",
                 "kCallStackTop"):
        c = re.search(rf"constexpr uint32_t {name} = ([^;]+);", hdr)
        layout[name] = int(eval(re.sub(r"(\d)u\b", r"\1", c.group(1)).strip(),
                                dict(layout)))
    check("...which is the top of the whole run, not of one slice of it",
          line(r"from the outermost slice the top is (\w+)"),
          hex(layout["kGuestStackTop"]))
    # And the main stack is told the same, because the main context stands on
    # it until UIApplicationMain and in a slice from then on, and a collector
    # asks once. il2cpp asks during main(), on the main stack; told the main
    # stack's own top -- below every slice -- it pushes (sp, top) low above high
    # from every callback afterwards, which is an empty range, and the main
    # thread's frames above the collector's own are never scanned again.
    check("the main stack is told the same top",
          line(r"from the main stack the top is (\w+)"),
          hex(layout["kGuestStackTop"]))
    check("...the same one every slice is told",
          line(r"the main stack and the slices are told one top: (\w+)"), "yes")
    # Which is only safe because nothing between them is a hole: the scan
    # from any slice runs up through the ones above it and main()'s frames to
    # that top.
    check("...with everything from the main stack up to it mapped",
          line(r"everything from the main stack up to it is mapped: (\w+)"),
          "yes")
    # One run, so one extent, whichever part of it is asked from.
    run = layout["kGuestStackTop"] - layout["kCallStackBase"]
    check("and the size is the run's, from a slice",
          line(r"size answers (\w+) from the outermost"), hex(run))
    check("...and from the main stack",
          line(r"\.\.\.and (\w+) from the main stack"), hex(run))
    # What the agreement costs, which is the half that was wrong for a year.
    # The bound is what a conservative collector scans up to, so the outermost
    # frame -- where an app spends nearly all of its time -- pays the distance
    # from its sp to it on every collection. With the slices counted up from
    # kCallStackBase that was the whole twenty megabytes; counted down it is
    # the frame. The main stack is *over* the slices now, so this stays a
    # frame only because the outermost slice starts directly under main()'s
    # frames once UIApplicationMain has been called -- which is how a device
    # lays them out, and what a runtime depends on that takes a local in main()
    # as its stack base and scans from a callback's sp up to it. See
    # kGuestStackTop and setMainFrameFloor.
    check("...and the outermost frame's scan is a frame, not the region",
          int(line(r"outermost frame scans (\d+) bytes") or "0") <= 4096, True)
    check("...because the outermost slice starts under main()'s frames",
          line(r"outermost slice starts under main\(\)'s frames: (\w+)"), "yes")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.find('if (sym == "_UIApplicationMain") {')
    check("...as UIApplicationMain moves it there, from the main stack",
          i >= 0 and "setMainFrameFloor((cpu.sp() - 64) & ~0xFu);"
          in src[i:i + 1200] and "cpu.sp() > kCallStackTop" in src[i:i + 1200],
          True)
    i = src.find("uint32_t callSlotTopLive(uint32_t slot) {")
    check("...and the outermost slice's top is where it was moved to",
          i >= 0 and "if (const uint32_t floor = mainFrameFloor()) return floor;"
          in src[i:i + 900], True)
    check("...for one session, not for the process",
          "setMainFrameFloor(0);" in src[src.find("ObjCBridge::ObjCBridge("):][:20000],
          True)
    # And main()'s frames are still a run of their own to the unwinder: a host
    # frame -- UIApplicationMain's, or whatever main() called that called
    # back -- stands between them and the outermost slice, however close the
    # two now are. A landing pad in main() is not one a callback can longjmp
    # to.
    lsrc = read_source("core/src/bridge/libc_bridge.mm")
    i = lsrc.find("uint32_t stackOf(uint32_t addr) {")
    body = lsrc[i:i + 1200] if i >= 0 else ""
    check("main()'s frames are no slice's to the unwinder",
          "if (addr >= (floor ? floor : kCallStackTop) && addr < kGuestStackTop) return 0;"
          in body, True)
    check("...and the outermost slice is one run either side of the main stack's bottom",
          body.find("return 0;") < body.find(
              "if (addr >= kCallStackTop - kCallStackSlice && addr < kGuestStackTop) return 1;"),
          True)


@tier("mac")
def check_a_signal_handler_ends_with_its_call_and_its_session() -> None:
    """A handler that leaves by neither door is over when its call is.

    A fault inside a guest's own signal handler is not handed to it again,
    and what says a handler is running is a mark of the host thread's. Only
    the two ways a handler returns took it off -- the sigreturn trap and a
    longjmp -- so a handler that left another way left it standing for good:
    one that raised its signal again (a crash reporter puts SIG_DFL back and
    re-raises), one that raised an Objective-C exception, one that faulted
    itself. Each of those ends the call into the guest the handler was
    entered in, and every later fault on that thread went to nobody -- in the
    next session too, because the main thread is every session's. A game
    whose handler raised an exception carried on, and the next launch died at
    the same pc without its handler being asked.

    `m32run IMAGE --sigleave` faults a callback twice on one thread under each
    of three handlers, leaves the session inside a handler, and then faults
    a callback of a second session, made over the same memory, on the same
    thread. Each fault is handed to the handler; the one inside a handler is
    still not; and the second session's handler is handed a siginfo and a
    context of its own session's, not ones a thread kept from the first.
    """
    print("\na signal handler ends with its call and its session")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--sigleave"],
                           capture_output=True, text=True, timeout=300)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    check("m32run --sigleave runs to the end", r.returncode, 0)
    said = dict(re.findall(r"(?m)^  (session \d, [^:]+): (.*)$", out))

    def told(label: str) -> tuple[str, str]:
        """How many signals a call had delivered and its handler ran, and why it stopped."""
        m = re.fullmatch(r"(stopped, \d+ signals? delivered, the handler ran \d+ times?): (.*)",
                         said.get(label, ""))
        return (m[1], m[2]) if m else (said.get(label, "missing"), "")

    once = "stopped, 1 signal delivered, the handler ran 1 time"
    for session in (1, 2):
        first = told(f"session {session}, a handler that raises its signal again")
        again = told(f"session {session}, the same fault again")
        check(f"session {session}: a handler that raises its signal again ends the call it was entered "
              f"in, and the same fault on the same thread goes to the handler again",
              (first[0], first[1].startswith("guest raised signal 11 at itself"),
               again[0], again[1].startswith("guest raised signal 11 at itself")),
              (once, True, once, True))
    first = told("session 1, a handler that raises an exception")
    again = told("session 1, the same fault again after the exception")
    check("a handler that raises an exception nothing in the guest catches ends its call too, and the "
          "next fault goes to the handler",
          (first[0], "Ios32ProbeSignalRaise" in first[1], again[0], "Ios32ProbeSignalRaise" in again[1]),
          (once, True, once, True))
    inside = told("session 1, a handler that faults itself")
    check("a fault inside a handler is still handed to nobody: the handler ran once, one signal was "
          "delivered, and the call stopped on the fault at the null page's 0x10",
          (inside[0], bool(re.search(r"touching 0x10\b", inside[1]))), (once, True))
    check("...and its call over, the session's last handler, left running, was entered",
          said.get("session 1, a handler left running as the session ends"), "delivered")
    check("the next session's handler is handed a siginfo and a context of that session's, not the "
          "ones the thread kept from the last",
          said.get("session 2, the siginfo and the context its handler is handed"), "the session's own")
    # Each death the log says is the fault inside the handler, and the
    # second session has none.
    check("the one death is the fault inside the handler",
          re.findall(r"(?m)^  died: \S+ touching (0x\w+)", out), ["0x10"])

    src = read_source("core/src/bridge/objc_bridge.mm")
    call = src[src.index("bool ObjCBridge::makeGuestCall(GuestCalls& c,"):]
    call = call[:call.index("\n}\n")]
    mark = call.find("const SignalHandlerMark signals(in_signal_handler_, signal_fault_pc_);")
    check("the mark is put back where each call into the guest ends, around its run, and is the session's",
          ("if (t_signal_session != serial_) {" in call, mark >= 0,
           0 <= mark < call.find("r = runGuestCall(")),
          (True, True, True))


@tier("anywhere")
def check_zlib_gets_the_pointer_it_was_given() -> None:
    """A pointer the guest handed zlib goes through even with a zero count.

    zlib checks the pointers itself -- a null next_out is Z_STREAM_ERROR, and
    so is a null next_in with a non-zero avail_in -- so nulling them for
    "nothing to do here" turns the Z_BUF_ERROR a device would have answered
    into a stream error. A guest may open every stream with exactly that call:
    a real output pointer, no room in it yet, and -2 where the phone of the day
    said -5.
    """
    print("\nzlib is given the pointer the guest gave")
    src = read_source("core/src/bridge/libc_bridge.mm")
    at = src.index("auto z_load = [&](uint32_t g, z_stream* zs) -> bool {")
    body = src[at:src.index("auto z_store", at)]
    for name in ("in_p", "out_p"):
        check(f"{name} keeps a mapped pointer when the count is zero",
              f"{name} = avail_" in body and "memory.isMapped(" in body
              and "memory.host(" in body, True)
    # And a count with no pointer behind it is still refused.
    check("...and a count with nothing behind it still fails the call",
          "if ((avail_in && !in_p) || (avail_out && !out_p)) return false;"
          in body, True)


@tier("anywhere")
def check_an_init_leaves_the_stream_its_own_fields() -> None:
    """inflateInit2 does not touch next_in, avail_in, next_out or avail_out.

    zlib lets an application fill the stream before the init or after it, and
    cocos2d's ZipUtils fills it before: next_in and avail_in are set, then
    inflateInit2(&d_stream, 15+16), then inflate. This side made a fresh host
    z_stream, inited that, and wrote all of it back over the guest's -- so
    avail_in came back zero and the first inflate answered Z_BUF_ERROR with
    nothing to read.

    Z_BUF_ERROR is not one of the cases ZipUtils gives up on. It doubles the
    output buffer and tries again: 256 KB, 512 KB, 1 MB, on to 512 MB, and then
    returns a texture that never decoded: a particle effect drawn with no
    texture, and a 512 MB guest block that comes with it.

    A reset is the same rule. inflateSync is not: it consumes input to find the
    next block boundary, so that one takes the input side in and gives it back.
    """
    print("\nan init leaves the guest's own stream fields alone")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("z_store can be told to leave them",
          "auto z_store = [&](uint32_t g, z_stream* zs, bool io = true)" in src,
          True)
    at = src.index('if (sym == "_inflateInit_" || sym == "_inflateInit2_"')
    check("...and the init tells it to",
          "z_store(g, zs, false);" in src[at:src.index('if (sym == "_inflate" ||', at)],
          True)
    # The short forms are the zlib format in both directions, and the long
    # forms take the window the guest names.
    body = src[at:src.index('if (sym == "_inflate" ||', at)]
    check("an init's window is 15 unless the guest names one",
          "window = MAX_WBITS;" in body and "-15" not in
          "".join(l for l in body.splitlines() if not l.lstrip().startswith("//")), True)
    # One table for the process, emptied with the session, and each stream
    # ended as its own kind.
    state = src[src.index("struct ZStreams {"):src.index("ZStreams& zStreams()")]
    check("a stream is ended as the kind it was made",
          "if (e.deflating) deflateEnd(e.zs);" in state
          and "else inflateEnd(e.zs);" in state, True)
    check("...and a session's end ends what it left and puts the log's count back",
          "closed += zStreams().clear();" in src
          and "said.store(0, std::memory_order_relaxed);" in state, True)
    check("...and nothing of zlib's is counted or kept for the process",
          "static std::map<uint32_t, z_stream*>" in src
          or "static uint32_t table_addr" in src
          or "static uint32_t version_addr" in src, False)
    at = src.index('if (sym == "_inflateReset" || sym == "_deflateReset"')
    body = src[at:at + 1200]
    check("a reset does too, and a sync does not",
          'const bool syncing = sym == "_inflateSync";' in body
          and "z_store(g, zs, syncing);" in body
          and "if (syncing && !z_load(g, zs))" in body, True)


@tier("anywhere")
def check_realpath_answers_through_the_guests_links() -> None:
    """realpath says a path in the guest's home back through the link it took.

    The host's realpath follows /tmp/i32-xxxx/h/Library to the launcher's
    container under /Users/<the person>/..., two hundred characters before the
    guest's own part begins. Office's Win32 layer canonicalises every path that
    way and checks MAX_PATH: a cache directory that long is an "invalid
    location" to it, and the launch ends in an error dialog.
    """
    print("\nrealpath answers through the guest's links")
    lib = read_source("core/src/bridge/libc_bridge.mm")
    fn = lib[lib.index('if (sym == "_realpath" || sym == "_realpath$DARWIN_EXTSN") {'):]
    fn = fn[:fn.index("\n    }\n")]
    check("realpath maps its answer back through the links, and a system path off the iOS root",
          ("seen = objc.guestViewOfRealPath(seen);" in fn, "seen.erase(0, root.size());" in fn,
           "memory.writeBytes(at, seen.data(), n);" in fn),
          (True, True, True))
    cwd = lib[lib.index('if (sym == "_getcwd" || sym == "_getwd") {'):]
    check("...and getcwd's the same way, which is getwd's too",
          "const std::string seen = objc.guestViewOfRealPath(cwd);" in cwd[:cwd.index("\n    }\n")], True)
    ob = read_source("core/src/bridge/objc_bridge.mm")
    check("...the links' real targets are taken when the home is made, longest first",
          ("if (::realpath(link.fileSystemRepresentation, real))" in ob,
           "lead(container);" in ob,
           "return x.first.size() > y.first.size();" in ob),
          (True, True, True))


@tier("anywhere")
def check_thread_state() -> None:
    """A Mach port that names a context, and a stop that is real.

    Three things were wrong together and none of them works alone.

    A port named nothing. _mach_thread_self answered a constant, so every
    context held the same one: a collector kept port 2 for all of its contexts
    and asked this side for "the" thread's registers, which is a question with
    no truthful answer whatever machinery stands behind it. The port is the
    running context's own now -- its slot's, the number
    _pthread_mach_thread_np answers for it -- and task_threads lists those.

    A suspend suspended nothing. thread_get_state is the second half of a
    stop-the-world whose first half was a lie, so a collector told a running
    thread's registers went on into a protocol waiting for a stop that never
    came, and the guest sat on its loading screen. thread_suspend now parks the
    context at its next safe point -- between slices, outside the bridge, where
    the interpreter's registers are exactly the guest's own -- and waits for it
    there with the bridge's own section released, because the context being
    asked to park may be inside it.

    And a read of a moving thread is refused. Parked is the whole of what makes
    an answer truthful, so a context that could not be brought to a stop is
    refused rather than answered with registers that are still moving.
    """
    print("\nthread_get_state")
    src = read_source("core/src/bridge/libc_bridge.mm")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("a Mach port names the context that is running",
          "machThreadsHonest() ? objc.machThreadSelf() : kThreadPort" in src
          and "machThreadsHonest() ? objc.machThreadPorts()" in src, True)
    check("...thread_suspend parks it at a safe point and waits",
          "objc.machThreadSuspend(a.next());" in src
          and 't->suspend_parked.store(1, std::memory_order_release);' in objc,
          True)
    # And the main context parks too, at the trap that brought it into the
    # bridge and before the section is taken -- it has no thread of its own to
    # park in, and it is the context both Unity apps ask about.
    check("...the main context parks at its trap, outside the section",
          "void ObjCBridge::parkMainContext(Interpreter& interpreter) {" in objc
          and "parkMainContext(interpreter);\n    }\n    // The signal count as this trap arrived"
          in objc
          and objc.index("parkMainContext(interpreter);\n    }\n    // The signal count")
          < objc.index("    // The one door from guest code into the bridge"), True)
    # Whatever the context is holding, which is the opposite of what this said
    # first. "Park only with nothing held" reads like prudence and is in
    # practice a rule of never parking: a Unity guest's main context holds guest
    # mutexes -- thirteen, in the one counted -- for as long as it is inside
    # Unity's main loop, every heartbeat of every run, and its preload worker
    # holds the queue's mutex for the whole of a load. Both are exactly the
    # threads a collector needs stopped. The real thread_suspend stops a thread
    # where it stands, mutex in hand or not, and a collector between the stop
    # and the resume marks memory and takes nothing.
    #
    # What made the livelock was the loop above it and not the lock: thread_info
    # was refused, so Boehm never recorded which threads it had stopped and went
    # round the list for ever. See check_thread_info.
    check("...whatever the context is holding, as a real stop does",
          "if (main_locks_.load(std::memory_order_acquire) != 0) return;"
          not in objc
          and "t->locks_held.load(std::memory_order_acquire) == 0" not in objc,
          True)
    # And bounded, for the one case a real stop does not have: the thread that
    # asked for it dying before it can lift it. Without this, one abort in the
    # guest parks the host's main thread for the rest of the session.
    check("...bounded, for a stop whose asker died",
          "constexpr double kLongestStop = 5.0;" in objc
          and objc.count("stop(s) were still outstanding") == 2, True)
    # Reachable from the inner trap loop as well as between slices. A slice
    # ends early at every trap, so a thread that asks this side for something
    # every few instructions never reaches a slice boundary -- which is the
    # same argument the teardown flag is tested there for.
    # And behind the switch there too, because that loop turns nine million
    # times in five seconds and with the switch off `suspends` can never be
    # anything but zero: a predictable branch on a cached bool rather than an
    # atomic load on the hot path.
    check("...reachable by a thread that traps instead of running",
          "                suspended = true;" in objc
          and "if (suspended) continue;" in objc
          and objc.count("__builtin_expect(machThreadsHonest(), 0)") == 6, True)
    # ...and the main context the other way round: reachable at the end of a
    # slice as well as at a trap, because a stretch of guest arithmetic asks
    # this side for nothing at all. A main context can spend whole seconds
    # inside a PVRTC decompressor of its own; a suspend that waits for a trap is
    # withdrawn before one comes, and one withdrawal is the whole failure --
    # Boehm reads the registers of the thread it therefore did not stop and
    # answers the refusal with ABORT("thread_get_state failed").
    #
    # The trap park cannot cover it by being moved earlier: it is already the
    # first thing dispatch does after the two fast paths, and a Unity main
    # thread's traps are two thirds the guest's own mutex lock and unlock,
    # which is exactly what those fast paths answer.
    #
    # The end of a slice is ObjCBridge::atGuestSliceEnd, which a call's own
    # loop asks with park set; between two calls of one GuestCalls it is asked
    # without, as nothing parked there before either.
    check("...and by a main context that runs without trapping at all",
          "    if (park && __builtin_expect(machThreadsHonest(), 0) &&\n"
          "        !current_thread_ &&\n"
          "        main_suspends_.load(std::memory_order_acquire) > 0) {\n"
          "        parkMainContext(nested);\n"
          "    }\n"
          "    offerGuestTurn();" in objc
          and "atGuestSliceEnd(nested, slot, &run.steps_told, /*park=*/true);" in objc, True)
    # Outside the bridge's section, because the context being asked to park may
    # be inside it: a wait that held the lock it needs would be this thread
    # waiting for that one and that one waiting for this.
    check("...waited for with the bridge's section released",
          "HostCall outside(*this);" in objc, True)
    check("...and only a stopped context's registers are answered",
          "objc.machThreadRegisters(port)" in src
          and "if (!d.names_a_context || d.is_the_caller || d.running) return nullptr;"
          in objc, True)
    # The flavour is checked too: the VFP and exception states have no honest
    # answer here either.
    check("...for the flavour that can be filled in, and no other",
          "constexpr uint32_t kArmThreadState = 1, kArmThreadState32 = 9;" in src,
          True)
    # And all of it behind a switch that is off unless the app's own image
    # carries a collector that stops its threads by port. A collector given a
    # stop-the-world it can use will use it, and this side cannot yet be
    # stopped safely everywhere it can be asked to stop, so it is turned on for
    # that collector alone -- see check_mach_threads_are_per_app, which holds
    # that the image decides and nothing else.
    check("...and off unless asked for, because it costs another app",
          'getenv("IOS32_MACHTHREADS");' in objc
          and src.count("machThreadsHonest()") >= 4, True)


@tier("anywhere")
def check_thread_locals_are_thread_local() -> None:
    """A pthread key holds one value per context, not one for the whole guest.

    The shim kept a single value per key. That is not a small inaccuracy: every
    context read every other context's value and the last write won, so a thread
    on its way out setting its own keys to null wrote that null on to every
    other thread at once.

    Mono is where it shows. After a guest thread exits, Mono's main thread
    reads one of its own thread-locals through mono_native_tls_get_value, gets
    null and dereferences it. Mono's own SIGSEGV handler aborts on a fault
    outside managed code, and an abort inside RepaintDisplayLink leaves Unity's
    loop flag set: "PlayerLoop called recursively!" from then on, and no
    further frame.

    The identity is the one pthread_self already answers with, so a callback
    that borrows the main context's identity reads the main context's keys --
    the same thing it borrows everywhere else -- and an unset key answers null,
    exactly as the real one does.
    """
    print("\nthread-local storage is thread-local")
    src = read_source("core/src/bridge/libc_bridge.mm")
    head = read_source("core/include/ios32/libc_bridge.h")
    check("the slot is the context's identity above the key",
          "static uint64_t threadLocalSlot(uint32_t key) {" in src
          and "static_cast<uint64_t>(ObjCBridge::currentContextIdentity()) << 32"
          in src, True)
    check("...and the map is wide enough to hold both",
          "std::map<uint64_t, uint32_t> pthread_values_;" in head, True)
    check("...read and written through it, past the TSD array",
          "pthread_values_[threadLocalSlot(key)] = value;" in src
          and "pthread_values_.find(threadLocalSlot(key))" in src, True)
    # And a key that is destroyed is destroyed for every context, because the
    # key is what pthread_key_delete takes and it belonged to all of them.
    check("...a deleted key goes from every context",
          "if (static_cast<uint32_t>(it->first) == key)" in src
          and "it = pthread_values_.erase(it);" in src, True)
    # And a recycled slot keeps the port the last thread there answered
    # pthread_mach_thread_np with, because that is a Mach port somebody may
    # still hold: a collector records one per thread and forgets it only when
    # the thread's key destructor says so, which this side does not run.
    # Asked about a slot that has since been reused, a port that names no
    # context is a refusal, and Boehm answers a refusal with an abort. Kept, the
    # port names a live context with a real stack, which is what a recycled
    # thread id names anywhere.
    #
    # The identity -- the pthread_t -- is the same number and is kept with it,
    # except where the slot's last thread ended joinable and unjoined: that
    # thread's pthread_t is still its own, and the next thread is given
    # another. See check_a_join_is_of_the_thread_not_of_its_slot.
    #
    # The keys filed under an identity do not survive with it: a new thread
    # must find them unset, and one that inherited a Mono thread's would be
    # handed a record saying it was already attached.
    objc = read_source("core/src/bridge/objc_bridge.mm")
    slot_of = objc[objc.index("uint32_t ObjCBridge::pthreadForSlot(const GuestThread* was, "
                              "uint32_t* port, bool* kept) {"):]
    slot_of = slot_of[:slot_of.index("\n}\n")]
    check("a recycled thread slot keeps its port",
          ("pthreadForSlot(slot < threads_.size() ? &threads_[slot] : nullptr, &port, &kept);"
           in objc,
           "    made.port = port;" in objc,
           "    *port = was ? was->port : 0;" in slot_of), (True, True, True))
    check("...and its identity with it, where its last thread is owed no join",
          ("    if (last) {\n        *kept = true;\n        return last;\n    }" in slot_of,
           "    made.identity = keep;" in objc), (True, True))
    check("...and starts with none of the last thread's keys",
          "libc_.forgetThreadLocals(keep);" in objc
          and "libc_.forgetThreadLocals(id);" in slot_of
          and "void forgetThreadLocals(uint32_t context) {" in head, True)


@tier("anywhere")
def check_thread_info() -> None:
    """The question a stop-the-world asks first, which was refused.

    Boehm's GC_suspend_thread_list asks thread_info for THREAD_BASIC_INFO and
    reads one word of the answer, suspend_count: zero means "stop it", non-zero
    means somebody already has. A thread it cannot ask about is recorded as
    already suspended and skipped -- so refusing this did not make the collector
    careful, it made it stop nothing at all.

    Then GC_push_all_stacks asked for the registers of threads this side had
    never been told to stop, thread_get_state refused those too, and the guest's
    own answer to that is ABORT("thread_get_state failed"). A Unity preload
    worker that dies there is holding the mutex Unity's main loop polls, so the
    engine waits for a worker that has aborted and the splash screen never goes
    away. One refused call, two threads' worth of consequence, and nothing in
    the log names it until the abort does.
    """
    print("\nthread_info")
    src = read_source("core/src/bridge/libc_bridge.mm")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("THREAD_BASIC_INFO is answered, not refused",
          "constexpr uint32_t kThreadBasicInfo = 3, kWords = 10;" in src
          and 'if (sym == "_thread_info") {\n        ret32(cpu, kKernInvalidArgument);'
          not in src, True)
    # The one field that decides the protocol, from the count this side keeps.
    check("...with the suspend count this side actually holds",
          "d.suspends,                            // suspend_count" in src
          and "out.suspends = main_suspends_.load(std::memory_order_acquire);"
          in objc
          and "out.suspends = t->suspends.load(std::memory_order_acquire);"
          in objc, True)
    # Run state agrees with what thread_get_state will say about the same
    # context a moment later: a collector that is told "running" and then
    # refused the registers has been told two consistent things.
    check("...and a run state that agrees with the register answer",
          "d.suspends ? kStopped : (d.running ? kRunning : kWaiting)," in src,
          True)
    # Every other flavour is still refused. The timings are not kept here and
    # inventing them would be a worse answer than none.
    check("...for that flavour alone, and behind the same switch",
          "flavour != kThreadBasicInfo" in src
          and "machThreadsHonest() ? objc.describeMachThreadPort(port)" in src,
          True)
    # And the whole sequence is counted, because until it was the only evidence
    # any of it had run was the line printed when a step of it was refused: an
    # app that crashes before its first collection and an app whose collections
    # all succeed left exactly the same log.
    check("...and every step of the sequence is counted",
          "objc.countMachList();" in src
          and "objc.countMachAsk();" in src
          and "objc.countMachRead(true);" in src
          and "objc.countMachRead(false);" in src
          # main granted / main withdrawn / thread granted-or-withdrawn, and
          # a context with no guest code running, granted without a park
          and objc.count("countMachStop(") == 4, True)


@tier("anywhere")
def check_a_short_string_ends_inside_itself() -> None:
    """libc++'s short string holds its terminator, so it fits one fewer char.

    `__short` is a size byte and `__data_[__min_cap]`, and `__min_cap` is
    `(sizeof(__long) - 1)/sizeof(char)` -- twelve bytes less one, so eleven on
    a 32-bit build. The NUL lives in those eleven bytes, which is why libc++'s
    own capacity() answers `__min_cap - 1`: ten characters, and an eleventh
    promotes the string to the long form.

    Eleven here kept an eleven-character string short, and setSize then wrote
    the terminator at p+1+11 -- the thirteenth byte of a twelve-byte object.
    One byte past the end, deterministically, every time, on whatever field
    follows the string.

    What it costs depends on what lies beside the string. A node that stores a
    pointer first and assigns the string beside it second has the low byte of
    that pointer cleared by an eleven-character name, and the pointer then
    leads a few bytes into some other live object.

    It reads as a different kind of dangling pointer every time it is
    collected. What gives it away is that every bad pointer ends in 00.
    """
    print("\na short string ends inside itself")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("a short string holds ten characters, not eleven",
          "constexpr uint32_t kShortCap = 10;" in src, True)
    # And the terminator is what the eleventh byte is for, which is the reason
    # the number is ten: setSize writes it at dataOf(p) + n unconditionally,
    # and for a short string dataOf is p + 1.
    check("...because setSize writes the terminator after the characters",
          "memory.write<uint8_t>(dataOf(p) + n, 0);" in src
          and "return isLong(p) ? memory.read<uint32_t>(p + 8) : p + 1;" in src,
          True)
    # Ten and eleven differ only for a string of exactly eleven characters,
    # which is the one length that used to overrun. reserve is what decides
    # it, and it must promote rather than keep such a string short.
    check("...so eleven characters go to the long form",
          "const uint32_t had = capOf(p);\n            if (want <= had) return true;" in src
          and "memory.write<uint32_t>(p, (cap + 1) | 1u);" in src, True)
    # And it grows by doubling: a string built a character at a time copied
    # all of itself per character, and a launch that reads its data files that
    # way takes minutes.
    check("...and a string grows by doubling, as libc++'s own does",
          "const uint64_t doubled = 2ull * had;" in src, True)


@tier("anywhere")
def check_a_leaked_string_is_written_in_place() -> None:
    """A libstdc++ string the guest has leaked a pointer into.

    libstdc++ marks a representation "leaked" by setting its refcount to -1:
    somebody holds a raw pointer into the characters, so the buffer must not
    move. swrite's in-place branch tested `refs == 0` -- exactly one owner and
    nobody looking -- and -1 is not 0, so every write to a leaked string took
    the reallocating path instead: allocate, copy, and free the block the guest
    is holding a pointer into. Which is the one thing the mark exists to
    forbid.

    Unity's ToLower is what that cost. It copies a string, leaks it with
    _M_leak_hard, takes begin() once, and calls end() on every turn of the
    loop. Each end() came through here, moved the characters, and freed the
    block the iterator was walking; the iterator is never refreshed, so end()
    could never equal it. One ToLower of one asset path wrote ToLower(byte)
    through megabytes of guest heap -- and every 0x50 byte in a heap pointer is
    an ASCII 'P', which lower-cases to 'p', so a live 0x50...... pointer became
    an unmapped 0x70....... A preload worker that died on one still held the
    mutex Unity's PlayerLoop polls in WaitForAllAsyncOperationsToComplete, and
    the main thread span there for ever.

    Not reproducible run to run, because whether it dies quickly or grinds
    depends on where the allocator puts the two alternating blocks.

    The in-place branch must not touch the refcount, or the mark it just
    honoured is gone.
    """
    print("\na leaked string is written in place")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("a leaked representation is written in place",
          "if (rep && refs <= 0 && len <= cap) {" in src, True)
    # The three writes of the in-place arm, and none of them at rep + 8.
    arm = src[src.index("if (rep && refs <= 0 && len <= cap) {"):]
    arm = arm[:arm.index("const uint32_t want = libstdcxxCapacity(len, cap, 1);")]
    check("...and the leaked mark survives it",
          "rep + 8" not in arm, True)
    check("...the mark itself is still what libstdc++ writes",
          "0xFFFFFFFFu" in src or "0xffffffffu" in src, True)


@tier("local")
def check_a_framework_loader_resolves_security_by_name() -> None:
    """An SDK's keychain, resolved the way the SDK resolves it.

    Its DynamicFrameworkLoader links nothing of Security. It dlopens the
    framework by path, and each +loadk... getter keeps dlsym(handle, "kSec...")
    in a static and returns what that points at; SecItemCopyMatching and the
    rest are called through pointers kept the same way, unchecked. Both halves
    have been answered wrongly: a function resolved to null, which was a call to
    address 0 inside application:didFinishLaunchingWithOptions:, and an
    imported constant resolved one indirection short, which keyed the keychain
    query by the guest's own cell addresses.

    So the getters are run rather than read -- each one through the
    interpreter, with the bridge answering its dispatch_once_f, its dlopen and
    its dlsym -- and what comes back is held against this Mac's own Security,
    read here through ctypes rather than through anything the bridge says: a
    getter that answers through the same wrong dlsym as the bind agrees with
    the bind. It must also be the very object the variable dlsym answered
    holds, since the keychain compares these by identity. The names are taken
    out of each app that carries the loader.
    """
    print("\na framework loader resolves Security by name")
    if not M32RUN.exists():
        print("  (m32run not built; skipped)")
        return
    security = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cf.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long,
                                      ctypes.c_uint32]

    def framework_text(name: str) -> str:
        # What m32run's own description of the object would say about it,
        # less the class and the handle: its text, or zero for a NULL.
        value = ctypes.c_void_p.in_dll(security, name).value
        if not value:
            return "zero"
        buf = ctypes.create_string_buffer(256)
        cf.CFStringGetCString(value, buf, len(buf), 0x08000100)  # UTF-8
        return f'"{buf.value.decode()}"'

    apps = [(part, fixture(part)) for part in
            ("framework_loader", "framework_loader_2", "framework_loader_3")]
    for label, app in apps:
        image = staged_image(app)
        if not app.exists() or not image.exists():
            continue
        mo = MachO.from_file(str(app))
        getters = {m.name: m.imp for c in ObjCImage(mo).classes
                   if c.name.endswith("DynamicFrameworkLoader")
                   for m in c.class_methods if m.name.startswith("loadkSec")}
        sec = mo.section("__TEXT", "__cstring")
        spelled = {t for t in (b.decode("utf8", "replace")
                               for b in mo.read(sec.addr, sec.size).split(b"\0"))
                   if re.fullmatch(r"Sec[A-Z][A-Za-z0-9]+", t)}
        functions = sorted(n for n in spelled if hasattr(security, n))
        if not getters or not functions:
            continue
        constants = sorted(g.removeprefix("load") for g in getters)
        args = [str(M32RUN), str(image), "--classes", "0", "--budget", "0"]
        for name in constants + functions:
            args += ["--dlsym", name]
        for name in constants:
            args += ["--guestcall", hex(getters["load" + name])]
        r = subprocess.run(args, capture_output=True, text=True)
        said = dict(re.findall(r"(?m)^  (dlsym \S+|call 0x[0-9a-f]+)  (.*)$", r.stdout))
        held = {n: said.get(f"dlsym {n}", "").partition(", holding ")[2] for n in constants}
        returned = {n: said.get(f"call {getters['load' + n]:#x}", "").removeprefix("returned ")
                    for n in constants}
        check(f"{label}: every Security function it spells by name is answered by "
              f"dlsym as that function's trap",
              {n: said.get(f"dlsym {n}") for n in functions},
              {n: f"a trap for _{n}" for n in functions})
        check(f"{label}: every +loadkSec... getter returns the framework's own constant",
              {n: re.sub(r'^a \S+ (".*") \(0x[0-9a-f]+\)$', r"\1", returned[n])
               for n in constants},
              {n: framework_text(n) for n in constants})
        check("...the very object the variable dlsym answers with holds",
              returned, held)


# What the app asks of the libraries it opens. `said` is what they told it, two digits each: whose, and 1 it began,
# 2 it ended, 3 its atexit, 4 its +load.
_OPENS_ITS_OWN = """
extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);
extern int dlclose(void *);
extern char *dlerror(void);
typedef int (*Fn)(void);
#define ANY ((void *)-2)
static unsigned said;
void devprobe_own_library_says(int number, const char *what) {
    said = said << 8 | number << 4 | (what[0] == 'b' ? 1 : what[0] == 'e' ? 2 : what[0] == 'a' ? 3 : 4);
}
static unsigned heard(void) { unsigned s = said; said = 0; return s; }
static int asks(void *in, const char *name) { Fn fn = (Fn)dlsym(in, name); return fn ? fn() : -1; }
static void *open(const char *name, int mode) {
    static char path[1024];
    const char *where = WHERE;
    int n = 0;
    while (*where) path[n++] = *where++;
    while (*name) path[n++] = *name++;
    path[n] = 0;
    return dlopen(path, mode);
}
static int there(const char *name) { void *h = open(name, 0x12); if (h) dlclose(h); return h != 0; }
static void *one, *two, *linked, *classes;

int before(void) { return there("one.dylib") << 8 | (dlsym(ANY, "own_number") != 0) << 4 | (dlclose(0) == 0); }
int missing(void) { return open("none.dylib", 2) != 0; }
int local(void) { one = open("one.dylib", 6); return heard() << 16 | asks(one, "own_number") << 8 | *(int *)dlsym(one, "own_value"); }
int again(void) { return (open("one.dylib", 6) == one) << 8 | (dlsym(ANY, "own_only_one") != 0) << 4 | (dlsym(one, "malloc") != 0); }
int others(void) {
    two = open("two.dylib", 9);
    return heard() << 12 | asks(one, "own_number") << 8 | asks(two, "own_number") << 4 | asks(ANY, "own_number");
}
int closedOnce(void) {
    asks(one, "own_calls"), asks(one, "own_calls"), asks(one, "own_asks_for_its_end");
    *(int *)dlsym(one, "own_value") = 7;
    dlclose(one);
    return heard() << 8 | there("one.dylib") << 4 | asks(one, "own_calls");
}
int closedTwice(void) { dlclose(one); return heard() << 4 | there("one.dylib"); }
int reopened(void) {
    one = open("one.dylib", 2);
    return heard() << 16 | asks(one, "own_calls") << 8 | *(int *)dlsym(one, "own_value");
}
int linksOne(void) {
    dlclose(one), heard();
    linked = open("linked.dylib", 2);
    return heard() << 8 | asks(linked, "linked_asks") << 4 | asks(linked, "own_number");
}
int linkedCloses(void) { dlclose(linked); return heard() << 8 | there("linked.dylib") << 4 | there("one.dylib"); }
int hasAClass(void) { classes = open("classes.dylib", 2); return heard() << 4 | asks(classes, "classes_calls"); }
int classStays(void) {
    dlclose(classes);
    int left = heard() << 8 | there("classes.dylib") << 4;
    classes = open("classes.dylib", 2);
    return heard() << 16 | left | asks(classes, "classes_calls");
}
int byWord(void) {
    void *in = dlopen("@executable_path/one.dylib", 2);
    return asks(in, "own_number") << 8 | (dlopen("one.dylib", 2) != 0) << 4 | (dlopen("@loader_path/two.dylib", 2) == two);
}
int loadable(void) { return asks(open("loadable.so", 2), "loadable_asks"); }
int flat_and_the_apps(void) { return 5; }
int flat(void) {
    void *first = open("flat1.dylib", 6), *second = open("flat2.dylib", 6), *third = open("flat3.dylib", 6);
    return asks(first, "flat_reads") << 20 | asks(second, "flat_reads") << 16 |
           asks(second, "flat_asks_the_apps") << 12 | asks(third, "flat_asks_the_first");
}
int others_names(void) {
    void *second = open("flat2.dylib", 2);
    open("flat3.dylib", 2);
    return (dlsym(ANY, "flat_asks_the_first") != 0) << 8 | (dlsym(second, "flat_asks_the_first") != 0) << 4 |
           (dlsym(second, "flat_reads") != 0);
}
"""

_LOADABLE = "static int seven(void) { return 7; } int (*volatile g_table[1])(void) = {seven}; int loadable_asks(void) { return g_table[0](); }"


@tier("mac")
def check_an_app_opens_its_own_libraries() -> None:
    """dlopen of a library the app ships: a game's modules, an emulator's cores.

    Every one but the frameworks and the libraries an app is linked against was "image not found": a game whose
    menus and rules are three modules beside its executable ended itself as the first was refused. What the calls
    answer is what an iPhone 5 answered (cases/libc_own_library.m of tools/devprobe, whose libraries these are): the
    names of one opened RTLD_LOCAL are its handle's alone, one let go of as often as it was opened ends, and begins
    afresh the next time with its variables as the file has them, what a library links begins before it and ends
    after it, and one with a class in it stays."""
    print("\nan app opens its own libraries")
    own = ROOT / "tools/devprobe/libraries"
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        (t / "Foundation.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\n"
            "install-name: '/System/Library/Frameworks/Foundation.framework/Foundation'\nexports:\n"
            "  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, __objc_empty_cache, __objc_empty_vtable ]\n"
            "    objc-classes: [ NSObject ]\n...\n")
        (t / "app.c").write_text(_OPENS_ITS_OWN)
        (t / "loadable.c").write_text(_LOADABLE)
        made = (("app", t / "app.c", ["-dynamiclib", f'-DWHERE="{t}/"']),
                ("one.dylib", own / "own.c", ["-dynamiclib", "-DOWN_NUMBER=1"]),
                ("two.dylib", own / "own.c", ["-dynamiclib", "-DOWN_NUMBER=2"]),
                ("linked.dylib", own / "linked.c", ["-dynamiclib", str(t / "one.dylib")]),
                ("classes.dylib", own / "classes.m", ["-dynamiclib"]),
                ("loadable.so", t / "loadable.c", ["-bundle"]),
                *((f"flat{n}.dylib", own / "flat.c", ["-dynamiclib", f"-DFLAT_NUMBER={n}", "-Wl,-flat_namespace"])
                  for n in (1, 2, 3)))
        for name, source, more in made:
            named = ["-install_name", f"@executable_path/{name}"] if "-dynamiclib" in more else []
            # ARM code: the linker of today drops the Thumb bit of a function's address in data.
            subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                            "-marm", "-Os", "-w", "-Wl,-no_adhoc_codesign", "-Wl,-undefined,dynamic_lookup", *more, *named,
                            str(source), str(t / "Foundation.tbd"), "-o", str(t / name)],
                           check=True, capture_output=True, timeout=120)
            subprocess.run([str(M32RUN), "--build-image", str(t / name), str(t / (name + ".i32"))], check=True,
                           capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "app")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        want = (("before one is opened there is nothing of it, and no handle is no handle", "before", 0),
                ("a file that is not there is refused", "missing", 0),
                ("one begins, and its function and variable are found", "local", 0x11 << 16 | 1 << 8 | 41),
                ("the same handle again; RTLD_LOCAL hides its names, and it finds the C library's", "again", 0x101),
                ("two has the same names: each handle its own, and any the RTLD_GLOBAL one's", "others", 0x21122),
                ("let go of once of twice it is there with what it holds", "closedOnce", 0x13),
                ("...and twice, it ends: its atexit, then its destructor", "closedTwice", 0x13120),
                ("...and begins afresh, its variables as in the file", "reopened", 0x11 << 16 | 1 << 8 | 41),
                ("what a library links begins first, and is found through it", "linksOne", 0x1131 << 8 | 0xA1),
                ("...and ends after it", "linkedCloses", 0x3212 << 8),
                ("one with a class runs its +load and then its constructor", "hasAClass", 0x44411),
                ("...and stays, however it is let go of", "classStays", 0x12),
                ("@executable_path and @loader_path name them, a bare name does not", "byWord", 0x101),
                ("a loadable bundle's pointers are its own", "loadable", 7),
                ("names left to be looked up flat: its own variable, the app's function before its own, another library's",
                 "flat", 1 << 20 | 2 << 16 | 5 << 12 | 100),
                ("a name of another library, open to all, is not found by this one's handle", "others_names", 0x101))
        run = [str(M32RUN), str(t / "app.i32"), "--classes", "0"]
        for name, *_ in made[1:]:
            run += ["--opens", f"{t / (name + '.i32')}={t / name}"]
        for _, name, _ in want:
            run += ["--guestcall", hex(at[name])]
        r = subprocess.run(run, capture_output=True, text=True, timeout=120)
        said = re.findall(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+))$",
                          re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)
        for i, (what, _, answer) in enumerate(want):
            check(what, f"{int(said[i] or '0', 16):#x}" if i < len(said) else r.stdout[-300:] + r.stderr[-300:], f"{answer:#x}")


_BEGINS = """
__attribute__((objc_root_class)) @interface NSObject @end
extern void says(int);
@interface NAME : NSObject @end
@implementation NAME
+ (void)load { says(NUMBER << 4 | 1); }
@end
__attribute__((constructor)) static void begins(void) { says(NUMBER << 4 | 2); }
#if NUMBER == 1
static volatile unsigned long long said;  // or the compiler works the constructor out beforehand
void says(int what) { said = said << 8 | what; }
int heardFirst(void) { return said >> 32; }
int heardLast(void) { return (int)said; }
extern int ofTheMiddle(void);
int linked(void) { return ofTheMiddle(); }
#elif NUMBER == 2
extern int ofTheLast(void);
int ofTheMiddle(void) { return ofTheLast(); }
#else
int ofTheLast(void) { return NUMBER; }
#endif
"""


@tier("mac")
def check_linked_libraries_begin_before_the_app() -> None:
    """The +load methods and constructors of the frameworks an app ships are run, as dyld runs them.

    They were passed over: a library that fills its tables in a constructor, or puts its methods in place in a +load,
    was used as if it had. Of each image the +load methods are first and then its constructors, and a library goes
    after what it links itself; the executable is last. Swift's own runtime is left out. That one's function has the
    name of one the middle library binds to the last, which is the library it names, and not the first to have it."""
    print("\nlinked libraries begin before the app")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "Foundation.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\n"
            "install-name: '/System/Library/Frameworks/Foundation.framework/Foundation'\nexports:\n"
            "  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, __objc_empty_cache, __objc_empty_vtable ]\n"
            "    objc-classes: [ NSObject ]\n...\n")
        (t / "begins.m").write_text(_BEGINS)
        for name, number, links in (("last", 3, []), ("libswiftOther", 4, []), ("middle", 2, ["last"]),
                                    ("app", 1, ["middle"])):
            subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                            "-marm", "-Os", "-w", "-Wl,-no_adhoc_codesign", "-Wl,-undefined,dynamic_lookup", "-dynamiclib",
                            f"-DNUMBER={number}", f"-DNAME=Of{name}", "-install_name", f"@rpath/{name}", str(t / "begins.m"),
                            str(t / "Foundation.tbd"), *(str(t / lib) for lib in links), "-o", str(t / name)],
                           check=True, capture_output=True, timeout=120)
            subprocess.run([str(M32RUN), "--build-image", str(t / name), str(t / f"{name}.i32")], check=True,
                           capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "app")], capture_output=True, text=True).stdout
        at = {name: addr for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        r = subprocess.run([str(M32RUN), str(t / "app.i32"), "--classes", "0", "--begins",
                            *(arg for lib in ("middle", "libswiftOther", "last") for arg in ("--lib", str(t / f"{lib}.i32"))),
                            *(arg for name in ("heardFirst", "heardLast", "linked") for arg in ("--guestcall", "0x" + at[name]))],
                           capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = re.findall(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+))$", out, re.M)
    heard = [int(v or "0", 16) for v in said]
    check("what the middle one links, the middle one and the app, of each its +load and then its constructor",
          [f"{v:#x}" for v in heard[:2]] or out[-400:] + r.stderr[-400:], ["0x3132", "0x21221112"])
    check("...and a name two of them define is the one's the bind names", heard[2:], [3])
    launch = read_source("core/host/guest_runtime.mm")
    check("...and the launcher goes by the same list",
          "for (const size_t k : s->loader->beginnings()) {" in launch, True)


# What tools/devprobe's cases/net_ifreq.m asks, said a line an answer: "ifreq NAME REQUEST errno written" and then
# the number, or the address's length, its family, what it is in getifaddrs's list and whether the rest is zero.
_ASKS_OF_ONE = r"""
typedef unsigned int u32;
typedef unsigned char u8;
extern int socket(int, int, int), ioctl(int, unsigned long, ...), pipe(int*), getifaddrs(void*), printf(const char*, ...);
extern int strcmp(const char*, const char*);
extern void* memset(void*, int, unsigned long);
extern char* strncpy(char*, const char*, unsigned long);
extern int* __error(void);
struct in { u8 len, family; unsigned short port; u32 addr; u8 zero[8]; };
struct ifa { struct ifa* next; char* name; u32 flags; struct in *addr, *mask, *far; void* data; };
struct req { char name[16]; u8 b[16]; };

static const char* same(const char* name, u32 v) {
    struct ifa* a = 0;
    if (!v) return "zero";
    getifaddrs(&a);
    for (; a; a = a->next) {
        if (strcmp(a->name, name) || !a->addr || a->addr->family != 2) continue;
        if (a->addr->addr == v) return "its address";
        if (a->far && a->far->family == 2 && a->far->addr == v) return "its far end";
        return a->mask && a->mask->addr == v ? "its mask" : "other";
    }
    return "other";
}

static void ask(int s, const char* as, const char* name, int n, int address) {
    struct req q;
    const struct in* in = (const struct in*)q.b;
    int i, written = 0, rest = 1, r, e;
    memset(&q, 0xA5, sizeof q);
    memset(q.name, 0, 16);
    strncpy(q.name, name, 15);
    *__error() = 0;
    r = ioctl(s, 0xC0206900u | n, &q);
    e = r ? *__error() : 0;
    for (i = 0; i < 16; i++)
        if (q.b[i] != 0xA5) written = i + 1;
    if (r) printf("ifreq %s %d %d %d\n", as, n, e, written);
    else if (!address)
        printf("ifreq %s %d 0 %d %u\n", as, n, written, written == 2 ? q.b[0] | q.b[1] << 8 : *(u32*)q.b);
    else {
        for (i = 0; i < 8; i++) rest = rest && !in->zero[i];
        // A mask's length by its own rule: up to its last byte that is not zero.
        for (i = 8; i > 4 && !q.b[i - 1]; i--) {}
        printf("ifreq %s %d 0 %d %d %d %d %s\n", as, n, n == 37 ? in->len == i : in->len, in->family,
               rest && !in->port, n == 37 ? i : 0, same(name, in->addr));
    }
}

void all(void) {
    static const char* const names[] = {"lo0", "pdp_ip0", "ap1", "en0", "en1", "awdl0", "nosuch0", ""};
    static const u8 asked[] = {33, 34, 35, 37, 17, 23, 51, 53};
    int i, k, ends[2], s = socket(2, 2, 0);
    struct req q;
    for (i = 0; i < 8; i++)
        for (k = 0; k < 8; k++) ask(s, names[i][0] ? names[i] : "empty", names[i], asked[k], k < 4);
    ask(socket(2, 1, 0), "stream", "lo0", 33, 1);
    ask(socket(30, 2, 0), "six", "lo0", 33, 1);
    ask(socket(30, 2, 0), "six", "lo0", 51, 0);
    pipe(ends);
    ask(ends[0], "pipe", "lo0", 33, 1);
    ask(-1, "nothing", "lo0", 33, 1);
    memset(&q, 'x', sizeof q);
    *__error() = 0;
    i = ioctl(s, 0xC0206921u, &q);
    printf("ifreq endless 33 %d 0\n", i ? *__error() : 0);
}
"""


@tier("mac")
def check_a_socket_is_told_of_one_interface() -> None:
    """ioctl's requests that name one interface, answered as an iPhone 5 answered them (cases/net_ifreq.m).

    All but SIOCGIFCONF were ENOTTY, "Inappropriate ioctl for device": a game that serves a match to the network it
    is on asked its own address of lo0 and en0, and had none to give. What an address is, is the host's, so an
    address is held to what getifaddrs lists for the same interface; an interface the host gives none has none here
    either, and the one an iPhone's radio would carry is asked nothing of.
    """
    print("\na socket is told of one interface")
    device = {what: json.loads(value) for what, value in
              (line.split("\t") for line in (ROOT / "tests/data/device_net_ifreq_iphone5_ios9.txt").read_text().splitlines()
               if line and not line.startswith("#"))}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "stub.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, _socket, _ioctl, _pipe, _getifaddrs, "
            "_printf, _strcmp, _memset, _strncpy, ___error ]\n...\n")
        (t / "asks.c").write_text(_ASKS_OF_ONE)
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                        "-marm", "-Os", "-w", "-fno-builtin", "-fno-stack-protector", "-Wl,-no_adhoc_codesign", "-dynamiclib",
                        str(t / "asks.c"), str(t / "stub.tbd"), "-o", str(t / "asks")], check=True, capture_output=True,
                       timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "asks"), str(t / "asks.i32")], check=True,
                       capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "asks")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _all$", names, re.M)
        r = subprocess.run([str(M32RUN), str(t / "asks.i32"), "--classes", "0", "--guestcall", "0x" + at[1]],
                           capture_output=True, text=True, timeout=120)
    said: dict[tuple[str, int], list[str]] = {}
    for line in re.findall(r"ifreq (.*)", r.stdout + r.stderr):
        name, number, *rest = line.split(" ", 6)
        said[name, int(number)] = rest
    requests = {"SIOCGIFADDR": 33, "SIOCGIFDSTADDR": 34, "SIOCGIFBRDADDR": 35, "SIOCGIFNETMASK": 37, "SIOCGIFFLAGS": 17,
                "SIOCGIFMETRIC": 23, "SIOCGIFMTU": 51, "SIOCGIFPHYS": 53}

    def want(answer: dict, number: int) -> list[str]:
        if "errno" in answer:
            return [str(answer["errno"]), "0"]
        if "value" in answer:
            return ["0", str(answer["written"]), str(int(answer["value"], 16))]
        mask = number == 37
        return ["0", "1" if mask else str(answer["len"]), "2", "1", *((str(answer["len"]),) if mask else ("0",)), answer["is"]]

    def got(name: str, number: int) -> list[str]:
        rest = said.get((name, number), [])
        return rest[:4] + rest[4].split(" ", 1) if len(rest) == 5 else rest

    check("every question is answered", len(said) or r.stderr[-400:], 8 * 8 + 6)
    for name in ("lo0", "pdp_ip0", "ap1", "en0", "en1", "awdl0", "nosuch0", "empty"):
        wanted = [want(device[name][k], n) for k, n in requests.items()]
        have = [got(name, n) for n in requests.values()]
        if name == "en0":
            # The mask is the network's the host is on, whose length is by the same rule.
            wanted[3][4] = have[3][4] if len(have[3]) > 4 else "?"
            if have[0] == ["49", "0"]:  # A host that is on none.
                wanted[0] = wanted[2] = wanted[3] = have[0]
        check(f"{name}'s address, far end, broadcast address, mask, flags, metric, MTU and wire", have, wanted)
    of = device["asked.of"]
    check("a stream's socket is told the same, an IPv6 one no address, a pipe and no descriptor nothing",
          [got("stream", 33), got("six", 33), got("six", 51), got("pipe", 33), got("nothing", 33)],
          [want(of["a stream"], 33), want(of["an IPv6 socket"], 33), want(of["an IPv6 socket's MTU"], 51),
           want(of["a pipe"], 33), want(of["nothing"], 33)])
    check("a name without an end is no interface's", got("endless", 33)[:1], [str(device["a.name.without.an.end"]["errno"])])


_IS_READY = r"""
typedef unsigned int u32;
extern int open(const char*, int, ...), close(int), pipe(int*), poll(void*, u32, int), printf(const char*, ...);
extern int select(int, u32*, u32*, u32*, int*);
extern long write(int, const void*, unsigned long);
extern int* __error(void);

static void selected(const char* as, const char* how, int fd, int which, int usec) {
    u32 sets[3][32];
    int i, k, got, t[2] = {0, usec};
    for (i = 0; i < 3; i++)
        for (k = 0; k < 32; k++) sets[i][k] = which >> i & 1 && k == fd / 32 ? 1u << fd % 32 : 0;
    *__error() = 0;
    got = select(fd + 1, sets[0], sets[1], sets[2], t);
    if (got < 0) printf("ready %s|select %s|errno %d\n", as, how, *__error());
    else printf("ready %s|select %s|%c%c%c %d\n", as, how, sets[0][fd / 32] >> fd % 32 & 1 ? 'r' : '-',
                sets[1][fd / 32] >> fd % 32 & 1 ? 'w' : '-', sets[2][fd / 32] >> fd % 32 & 1 ? 'e' : '-', got);
}

static void polled(const char* as, const char* how, int fd, int events) {
    struct { int fd; short events, revents; } p = {fd, events, 0};
    int got = poll(&p, 1, 0);
    if (p.revents) printf("ready %s|poll %s|0x%x %d\n", as, how, p.revents, got);
    else printf("ready %s|poll %s|0 %d\n", as, how, got);
}

static void ask(const char* as, int fd) {
    selected(as, "read", fd, 1, 0);
    selected(as, "read, 10 ms", fd, 1, 10000);
    selected(as, "write", fd, 2, 0);
    selected(as, "all", fd, 7, 0);
    polled(as, "read", fd, 1);
    polled(as, "write", fd, 4);
    polled(as, "all", fd, 7);
}

void all(void) {
    static const char* const files[][2] = {{"urandom", "/dev/urandom"}, {"random", "/dev/random"}, {"null", "/dev/null"},
                                           {"zero", "/dev/zero"}, {"directory", "/"}};
    int i, ends[2], got, device, t[2] = {0, 0};
    u32 both[32];
    for (i = 0; i < 5; i++) ask(files[i][0], open(files[i][1], 0));
    pipe(ends);
    ask("pipe.empty", ends[0]);
    device = open("/dev/urandom", 0);
    for (i = 0; i < 32; i++) both[i] = (i == device / 32 ? 1u << device % 32 : 0) | (i == ends[0] / 32 ? 1u << ends[0] % 32 : 0);
    got = select((device > ends[0] ? device : ends[0]) + 1, both, 0, 0, t);
    printf("ready beside||%d, device %d, pipe %d\n", got, both[device / 32] >> device % 32 & 1, both[ends[0] / 32] >> ends[0] % 32 & 1);
    write(ends[1], "x", 1);
    ask("pipe.full", ends[0]);
    close(ends[0]);
    ask("closed", ends[0]);
}
"""


@tier("mac")
def check_a_device_is_ready_to_select_and_not_to_poll() -> None:
    """select and poll of a descriptor that is no socket, answered as an iPhone 5 answered them (cases/libc_ready.m).

    select was asked of poll, and Darwin's poll has POLLNVAL for a device or a directory, which was read as "not
    ready". OpenSSL gathers its seed by opening /dev/urandom and reading it only if select says it can be read: it got
    none, and an app with OpenSSL in it could make no key.
    """
    print("\na device is ready to select, and not to poll")
    device = {what: json.loads(value) for what, value in
              (line.split("\t") for line in (ROOT / "tests/data/device_libc_ready_iphone5_ios9.txt").read_text().splitlines()
               if line and not line.startswith("#"))}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "stub.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, _open, _close, _pipe, _select, _poll, "
            "_printf, _write, ___error, _memset ]\n...\n")
        (t / "asks.c").write_text(_IS_READY)
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                        "-marm", "-Os", "-w", "-fno-builtin", "-fno-stack-protector", "-Wl,-no_adhoc_codesign", "-dynamiclib",
                        str(t / "asks.c"), str(t / "stub.tbd"), "-o", str(t / "asks")], check=True, capture_output=True,
                       timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "asks"), str(t / "asks.i32")], check=True,
                       capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "asks")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _all$", names, re.M)
        r = subprocess.run([str(M32RUN), str(t / "asks.i32"), "--classes", "0", "--guestcall", "0x" + at[1]],
                           capture_output=True, text=True, timeout=120)
    said: dict[str, dict[str, str]] = {}
    for line in re.findall(r"ready (.*\|.*\|.*)", r.stdout + r.stderr):
        what, how, answer = line.split("|")
        said.setdefault(what, {})[how] = answer
    for what in ("urandom", "random", "null", "zero", "directory", "pipe.empty", "pipe.full", "closed"):
        # Whether a pipe's reading end can be written to is the kernel's to say, and to poll today's says no.
        left = ("poll write", "poll all") if what.startswith("pipe") else ()
        check(f"{what}: as the device has it",
              {how: answer for how, answer in said.get(what, {}).items() if how not in left} or r.stderr[-400:],
              {how: answer for how, answer in device[what].items() if how not in left})
    check("a device beside an empty pipe is the one that is ready", said.get("beside"), {"": device["beside"]})


_RAISES = r"""
typedef unsigned int u32;
extern int raise(int), kill(int, int), getpid(void), pthread_kill(void*, int), printf(const char*, ...);
extern int sigaction(int, const void*, void*);
extern void* signal(int, void*);
extern void* pthread_self(void);
extern int* __error(void);
extern int setjmp(int*);
extern void longjmp(int*, int);

static int back[64];
static void leaves(int number) { longjmp(back, number); }
static __attribute__((noinline)) void deeper(void) {
    volatile int room[64];
    room[0] = raise(30);
}
static volatile int ran, code, names, context, entered, inside, deepest;
static void handled(int number) { ran = ran * 100 + number; }
static void informed(int number, int* info, u32* at) {
    ran = ran * 100 + number;
    code = info[2];
    names = info[0] == number;
    /* The mcontext's sp and pc: the caller's, whose frame is above this one's and whose code is this image's. */
    context = at && at[7] && ((u32*)at[7])[3 + 13] > (u32)&number && ((u32*)at[7])[3 + 15] - (u32)&handled + 0x4000 < 0x8000;
}
static void twice(int number) {
    if (++inside > deepest) deepest = inside;
    if (++entered == 1) raise(number);
    --inside;
}

void all(void) {
    static const int nothing[] = {16, 19, 20, 23, 28, 29};
    struct { void* handler; u32 mask, flags; } act = {(void*)informed, 0, 0x40}, left;
    int i, said;
    signal(30, (void*)1);
    printf("signal ignored.raise|%d\n", raise(30));
    printf("signal ignored.kill|%d\n", kill(getpid(), 30));
    for (i = 0; i < 6; i++) printf("signal nothingByItself|%d\n", raise(nothing[i]));
    signal(30, (void*)handled);
    said = raise(30);
    printf("signal handler.raise|%d %d\n", said, ran);
    ran = 0;
    said = raise(30);
    printf("signal handler.again|%d %d\n", said, ran);
    ran = 0;
    said = kill(getpid(), 30);
    printf("signal handler.kill|%d %d\n", said, ran);
    ran = 0;
    sigaction(31, &act, 0);
    said = raise(31);
    printf("signal info.raise|%d %d %d %d %d\n", said, ran, code, names, context);
    ran = 0;
    act.handler = (void*)handled;
    act.flags = 4;
    sigaction(31, &act, 0);
    said = raise(31);
    sigaction(31, 0, &left);
    printf("signal once|%d %d %d\n", said, ran, left.handler == 0);
    signal(30, (void*)twice);
    said = raise(30);
    printf("signal raisedInItsHandler|%d %d %d\n", said, entered, deepest);
    signal(30, (void*)handled);
    ran = 0;
    said = pthread_kill(pthread_self(), 30);
    printf("signal ownThread|%d %d\n", said, ran);
    signal(30, (void*)leaves);
    for (i = 0; i < 2; i++) {
        said = setjmp(back);
        if (!said && i) deeper();
        else if (!said) raise(30);
        printf("signal left|%d\n", said);
    }
    printf("signal raiseZero|%d\n", raise(0));
    said = raise(40);
    printf("signal raiseForty|%d %d\n", said, *__error());
}
void ends(void) {
    signal(30, 0);
    raise(30);
    printf("signal went on|0\n");
}
"""


@tier("mac")
def check_a_signal_the_guest_sends_itself() -> None:
    """raise() and kill() of the app's own, as an iPhone 5 answered them (cases/fw_dispatch_source.m, fw.signal.*).

    Every one of them ended the app, a signal it ignores among them, and one it had a handler for. A handler has run by
    the time the call returns, and one that raises its own signal is entered again once it has returned.
    """
    print("\na signal the guest sends itself")
    device = {name[len("signal."):]: json.loads(value) for name, value in
              (line.split("\t") for line in
               (ROOT / "tests/data/device_dispatch_sources_iphone5_ios9.txt").read_text().splitlines()
               if line.startswith("signal."))}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "stub.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, _raise, _kill, _getpid, _signal, "
            "_sigaction, _pthread_kill, _pthread_self, _printf, _setjmp, _longjmp, ___error, _memset, _memcpy ]\n...\n")
        (t / "raises.c").write_text(_RAISES)
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                        "-marm", "-Os", "-w", "-fno-builtin", "-fno-stack-protector", "-Wl,-no_adhoc_codesign", "-dynamiclib",
                        str(t / "raises.c"), str(t / "stub.tbd"), "-o", str(t / "raises")], check=True, capture_output=True,
                       timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "raises"), str(t / "raises.i32")], check=True,
                       capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "raises")], capture_output=True, text=True).stdout

        def calls(function: str) -> str:
            at = re.search(rf"^([0-9a-f]+) . _{function}$", names, re.M)
            r = subprocess.run([str(M32RUN), str(t / "raises.i32"), "--classes", "0", "--guestcall", "0x" + at[1]],
                               capture_output=True, text=True, timeout=120)
            return re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

        out, end = calls("all"), calls("ends")
    said: dict[str, list[list[int]]] = {}
    for what, answer in re.findall(r"signal (\S+)\|([-\d ]+)", out):
        said.setdefault(what, []).append([int(n) for n in answer.split()])
    fields = {"handler.raise": ("answer", "handled by then"), "handler.again": ("answer", "handled by then"),
              "handler.kill": ("answer", "handled by then"), "ownThread": ("answer", "handled by then"),
              "info.raise": ("answer", "handled by then", "code", "names it", "context"),
              "once": ("answer", "handled by then", "back to nothing"), "raiseForty": ("answer", "errno"),
              "raisedInItsHandler": ("answer", "entered by then", "one inside another")}
    for what, value in device.items():
        want = ([[n] for n in value] if isinstance(value, list) else
                [[int(value[field]) for field in fields[what]]] if isinstance(value, dict) else [[value]])
        check(f"{what}: as the device has it", said.get(what, out[-300:]), want)
    check("a handler that leaves by longjmp has left, and is entered the next time", said.get("left", out[-300:]),
          [[30], [30]])
    check("one with neither a handler nor a reason to go on ends the app, by its number",
          ("guest raised signal 30 at itself" in end, "went on" in end), (True, False))


_NOTIFIES = r"""
typedef unsigned int u32;
typedef unsigned long long u64;
extern int printf(const char*, ...), usleep(u32), pipe(int*), fcntl(int, int, ...), getpid(void);
extern long read(int, void*, unsigned long);
extern u32 notify_post(const char*), notify_check(int, int*), notify_get_state(int, u64*), notify_set_state(int, u64);
extern u32 notify_suspend(int), notify_resume(int), notify_cancel(int), notify_register_check(const char*, int*);
extern u32 notify_register_dispatch(const char*, int*, void*, void (^)(int)), notify_register_signal(const char*, int, int*);
extern u32 notify_register_file_descriptor(const char*, int*, int, int*);
extern _Bool notify_is_valid_token(int);
extern void *dispatch_queue_create(const char*, void*), *signal(int, void*);

static volatile int runs, with, signalled;
static int once;
static void handled(int number) { signalled = signalled * 100 + number; }
static char name[64];
static void named(const char* what) {
    const char* start = "com.example.i32.";
    int n = 0, pid = getpid();
    for (; start[n]; n++) name[n] = start[n];
    for (; pid; pid /= 10) name[n++] = '0' + pid % 10;
    while ((name[n++] = *what++)) {}
}
static int changed(int token) {
    int it = -1;
    u32 status = notify_check(token, &it);
    return status ? 100 + (int)status : it;
}

void all(void) {
    int token = -1, other = -1, a, b, c, d;
    u64 state = 99, seen = 99;
    named(".check");
    a = notify_register_check(name, &token);
    b = notify_register_check(name, &other);
    printf("notify check.registered|%d %d %d %d\n", a, b, token < 0, token != other);
    a = changed(token);
    printf("notify check.beforeAnyPost|%d %d\n", a, changed(token));
    a = notify_post(name);
    usleep(100000);
    b = changed(token);
    printf("notify posted|%d %d %d\n", a, b, changed(token));
    a = notify_get_state(token, &state);
    b = notify_set_state(token, 0x1234567890ull);
    c = notify_get_state(other, &seen);
    printf("notify state|%d %d %d %d %x%08x\n", a, b, c, (int)state, (u32)(seen >> 32), (u32)seen);
    a = notify_is_valid_token(token);
    b = notify_cancel(token);
    c = notify_is_valid_token(token);
    d = notify_cancel(token);
    printf("notify cancelled|%d %d %d %d %d %d %d %d\n", a, b, c, d, changed(token), notify_is_valid_token(98765),
           notify_cancel(98765), notify_get_state(98765, &state));
    a = notify_post(0);
    printf("notify noName|%d %d\n", a, notify_register_check(0, &token));

    named(".dispatch");
    const int one = getpid() ? 1 : 0;
    a = notify_register_dispatch(name, &token, dispatch_queue_create("q", 0), ^(int its) { with = its; runs += one; });
    usleep(200000);
    printf("notify dispatch.registered|%d\n", a);
    printf("notify dispatch.beforeAnyPost|%d\n", runs);
    notify_post(name);
    usleep(200000);
    printf("notify dispatch.posted|%d %d\n", runs, with == token);
    runs = 0;
    for (a = 0; a < 3; a++) { notify_post(name); usleep(100000); }
    printf("notify dispatch.postedThrice|%d\n", runs);
    runs = 0;
    notify_suspend(token);
    notify_post(name);
    notify_post(name);
    usleep(200000);
    a = runs;
    notify_resume(token);
    usleep(200000);
    printf("notify dispatch.suspended|%d %d\n", a, runs);
    runs = 0;
    notify_cancel(token);
    notify_post(name);
    usleep(200000);
    printf("notify dispatch.cancelled|%d\n", runs);
    named(".once");
    notify_register_dispatch(name, &once, dispatch_queue_create("q", 0), ^(int its) {
      notify_cancel(its);
      usleep(100000);
      printf("notify itsLastRun|%d\n", one);
    });
    notify_post(name);
    usleep(400000);

    named(".elsewhere");
    int fd = -1, word = 0;
    a = notify_register_file_descriptor(name, &fd, 0, &token);
    signal(31, (void*)handled);
    b = notify_register_signal(name, 31, &other);
    fcntl(fd, 4, 4);
    c = read(fd, &word, 4);
    notify_post(name);
    usleep(300000);
    d = read(fd, &word, 4);
    printf("notify descriptor|%d %d %d %d\n", a, c, d, (int)__builtin_bswap32(word) == token);
    printf("notify signal|%d %d\n", b, signalled);
    notify_cancel(token);
    notify_cancel(other);
    printf("notify descriptorCancelled|%d\n", fcntl(fd, 1) >= 0);
}
"""


@tier("mac")
def check_an_app_hears_the_notifications_it_posts() -> None:
    """notify(3) between an app and itself, as an iPhone 5 answered it (cases/os_notify.m).

    Every call was answered as working, and nothing was ever told: a post went to nobody and a token never changed,
    while the same name posted or observed through CFNotificationCenter's Darwin centre went to the system's broker.
    """
    print("\nan app hears the notifications it posts")
    device = {name: json.loads(value) for name, value in
              (line.split("\t") for line in (ROOT / "tests/data/device_notify_iphone5_ios9.txt").read_text().splitlines()
               if line and not line.startswith("#"))}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "stub.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, _printf, _usleep, _pipe, _fcntl, _getpid, "
            "_read, _signal, _dispatch_queue_create, _memcpy, _memset, __NSConcreteGlobalBlock, __NSConcreteStackBlock, "
            "___udivsi3, ___umodsi3, ___divsi3, ___modsi3, ___udivmodsi4, ___divmodsi4, "
            + ", ".join(f"_notify_{what}" for what in
                        ("post", "check", "get_state", "set_state", "suspend", "resume", "cancel", "register_check",
                         "register_dispatch", "register_signal", "register_file_descriptor", "is_valid_token"))
            + " ]\n...\n")
        (t / "notifies.c").write_text(_NOTIFIES)
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                        "-marm", "-Os", "-w", "-fblocks", "-fno-builtin", "-fno-stack-protector", "-Wl,-no_adhoc_codesign",
                        "-dynamiclib", str(t / "notifies.c"), str(t / "stub.tbd"), "-o", str(t / "notifies")], check=True,
                       capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "notifies"), str(t / "notifies.i32")], check=True,
                       capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "notifies")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _all$", names, re.M)
        r = subprocess.run([str(M32RUN), str(t / "notifies.i32"), "--classes", "0", "--guestcall", "0x" + at[1]],
                           capture_output=True, text=True, timeout=120, env={**os.environ, "IOS32_BLOCKDEBUG": "1"})
    said = dict(re.findall(r"notify (\S+)\|(.+)", re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)))
    failed = (r.stdout + r.stderr)[-400:]

    def as_device(what: str, want: str, why: str) -> None:
        check(why, said.get(what, failed).strip(), want)

    registered, state = device["check.registered"], device["state"]
    as_device("check.registered", " ".join(str(int(v)) for v in registered.values()), "two tokens of one name are two")
    as_device("check.beforeAnyPost", " ".join(device["check.beforeAnyPost"]),
              "a new token says once that its name was posted")
    as_device("posted", " ".join(str(v) for v in device["check.posted"][:3]), "a post is seen by the next check, and by no check after it")
    as_device("state", " ".join(map(str, state["statuses"])) + f' {int(state["at first"], 16)} {state["by the other token"]:0>9}',
              "a name's state is nought until it is set, and every token of the name reads it")
    answers = device["cancelled"]
    as_device("cancelled", " ".join(str(int(v)) for v in answers[:4]) + " 102 " +
              " ".join(str(int(v)) for v in answers[5:]), "a token cancelled, and one never given, are refused")
    as_device("noName", f'{device["noName"][0]} {device["noName"][2]}', "no name is refused")
    as_device("dispatch.registered", str(device["dispatch.registered"]), "a block is registered")
    as_device("dispatch.beforeAnyPost", str(device["dispatch.beforeAnyPost"]), "...and is not run before a post")
    as_device("dispatch.posted", "%d %d" % (device["dispatch.posted"]["runs"], device["dispatch.posted"]["told its token"]),
              "...runs for one, and is handed its token")
    as_device("dispatch.postedThrice", str(device["dispatch.postedThrice"]), "...three times for three")
    as_device("dispatch.suspended", " ".join(str(v) for v in device["dispatch.suspended"].values()),
              "...not while it is suspended, and once when it is resumed")
    as_device("dispatch.cancelled", str(device["dispatch.cancelled"]), "...and not once it is cancelled")
    check("a block is let go once it is cancelled, and one that cancels itself after that run",
          re.findall(r"block 0x[0-9a-f]+ (given back)|(notify itsLastRun\|1)", r.stderr),
          [("given back", ""), ("", "notify itsLastRun|1"), ("given back", "")])
    by_descriptor = device["elsewhere.descriptor"]
    as_device("descriptor", f'0 {by_descriptor["before"]} {by_descriptor["bytes"]} {int(by_descriptor["names its token"])}',
              "a descriptor is written the token")
    as_device("signal", f'0 {device["elsewhere.signal"][1]}', "a signal's handler runs")
    as_device("descriptorCancelled", str(int(device["elsewhere.descriptorCancelled"])),
              "the descriptor is closed with its token")


_ASKS_FOR_VARIABLES = r"""
typedef unsigned int u32;
extern void* dlsym(void*, const char*);
extern int printf(const char*, ...);
extern void* dispatch_source_create(void*, u32, u32, void*);
#define ANY ((void*)-2)

/* The image's own of a name the system has too: the program is searched first. */
int optind = 7;

void all(void) {
    static const char* const types[] = {"timer", "data_add", "data_or", "read", "write", "vnode", "proc", "signal",
                                        "memorypressure", "mach_send", "mach_recv"};
    char name[64];
    int i, k, n;
    for (i = 0; i < 11; i++) {
        const char* start = "_dispatch_source_type_";
        for (n = 0; start[n]; n++) name[n] = start[n];
        for (k = 0; (name[n + k] = types[i][k]); k++) {}
        printf("variable %s|%d\n", types[i], dispatch_source_create(dlsym(ANY, name), 0, 0, 0) != 0);
    }
    float* m = dlsym(ANY, "CGAffineTransformIdentity");
    printf("variable identity|%d\n", m ? (int)(m[0] * 1000 + m[1] * 100 + m[2] * 10 + m[3]) : -1);
    double* d = dlsym(ANY, "kCFAbsoluteTimeIntervalSince1970");
    printf("variable epoch|%d\n", d ? (int)*d : -1);
    u32* page = dlsym(ANY, "vm_kernel_page_size");
    printf("variable page|%d\n", page ? *page : -1);
    char*** env = dlsym(ANY, "environ");
    printf("variable environ|%d\n", env && *env && **env != 0);
    void** key = dlsym(ANY, "NSURLErrorDomain");
    printf("variable string|%d\n", key && *key);
    printf("variable once|%d\n", dlsym(ANY, "environ") == (void*)env && dlsym(ANY, "CGAffineTransformIdentity") == (void*)m);
    int* own = dlsym(ANY, "optind");
    printf("variable own|%d\n", own == &optind ? *own : -1);
    printf("variable function|%d\n", dlsym(ANY, "strlen") != 0);
    printf("variable nothing|%d\n", dlsym(ANY, "a_name_nothing_has") != 0);
}
"""


@tier("mac")
def check_dlsym_finds_a_variable_the_app_does_not_import() -> None:
    """dlsym for a variable of the system's that the app's own import table does not name.

    A variable is made here for an import of it, so one that was only asked for by name was not there: a source type of
    libdispatch's, a rectangle, a number, environ were all null, and only a constant that holds an object was found.
    """
    print("\ndlsym finds a variable the app does not import")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "stub.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\n"
            "exports:\n  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, _dlsym, _printf, "
            "_dispatch_source_create, _memcpy, _memset, ___divsf3vfp, ___fixsfsivfp, ___fixdfsivfp ]\n...\n")
        (t / "asks.c").write_text(_ASKS_FOR_VARIABLES)
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-nostdlib",
                        "-marm", "-Os", "-w", "-fno-builtin", "-fno-stack-protector", "-Wl,-no_adhoc_codesign", "-dynamiclib",
                        str(t / "asks.c"), str(t / "stub.tbd"), "-o", str(t / "asks")], check=True, capture_output=True,
                       timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "asks"), str(t / "asks.i32")], check=True,
                       capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "asks")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _all$", names, re.M)
        r = subprocess.run([str(M32RUN), str(t / "asks.i32"), "--classes", "0", "--guestcall", "0x" + at[1]],
                           capture_output=True, text=True, timeout=120)
    said = {what: int(value) for what, value in re.findall(r"variable ([^|\n]+)\|(-?\d+)", r.stdout + r.stderr)}
    types = ("timer", "data_add", "data_or", "read", "write", "vnode", "proc", "signal", "memorypressure", "mach_send",
             "mach_recv")
    check("every type of dispatch source is found, and a source is made of it",
          {what: said.get(what) for what in types}, dict.fromkeys(types, 1))
    check("a transform, a number, the page size, the environment and a string hold what an import of them would",
          [said.get(what) for what in ("identity", "epoch", "page", "environ", "string")], [1001, 978307200, 4096, 1, 1])
    check("a name has one address, and the app's own of a name comes first",
          (said.get("once"), said.get("own")), (1, 7))
    check("a function is still a function, and a name nothing has is nothing",
          (said.get("function"), said.get("nothing")), (1, 0))


@tier("local")
def check_dlsym_answers_a_name_that_enters_at_the_top() -> None:
    """dlsym, asked for a function whose row in the entry table has section 0.

    dlsym answers a function this side bridges with a trap under its own name,
    and decided "bridges" by entrySection, which answers the case of the
    switch a name enters at. Nought there is two things: no row, and a row
    that enters at the top -- where the compiler's arithmetic helpers are
    answered, twenty-two of them. An app that binds its imports itself, through
    dlopen and dlsym out of a table of its own, was told ___udivdi3 does not
    exist, stored the null in its lazy pointer and went to address 0. And with
    IOS32_SECTIONS=0, which makes every section nought, no libc name was
    answered at all.
    """
    print("\ndlsym answers a name that enters at the top of the chain")
    if not PRIMARY_IMAGE.exists():
        return

    def ask(names: list[str], env: dict | None = None) -> dict[str, str]:
        args = [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--budget", "0"]
        for n in names:
            args += ["--dlsym", n]
        r = subprocess.run(args, capture_output=True, text=True,
                           env={**os.environ, **(env or {})})
        return dict(re.findall(r"(?m)^  dlsym (\S+)  (.*)$", r.stdout))

    names = ["__udivdi3", "__divsi3", "__modsi3", "__umoddi3", "strlen",
             "no_such_function_anywhere"]
    want = {"__udivdi3": "a trap for ___udivdi3", "__divsi3": "a trap for ___divsi3",
            "__modsi3": "a trap for ___modsi3", "__umoddi3": "a trap for ___umoddi3",
            "strlen": "a trap for _strlen"}
    got = ask(names)
    check("a compiler helper is answered as its trap, like any libc name",
          {n: got.get(n) for n in want}, want)
    check("...and a name nothing answers is still refused",
          got.get("no_such_function_anywhere", "").startswith("a trap"), False)
    got = ask(names, {"IOS32_SECTIONS": "0"})
    check("...whatever the sections say about where a name enters",
          {n: got.get(n) for n in want}, want)
    src = read_source("core/src/bridge/libc_bridge.mm")
    at = src.find('const std::string under = "_" + name;')
    check("dlsym asks whether the table has the name, not where it enters",
          ("LibcBridge::answersByName(under)" in src[at:at + 200],
           "entrySection(under)" in src[at:at + 200]), (True, False))


@tier("local")
def check_dlsym_reads_the_guests_exports() -> None:
    """dlsym, asked about a name the guest's own image defines.

    "Nothing links against an executable" was written in both lowerers and in
    the dlsym handler, and it is true -- but a runtime that resolves its own
    entry points by name asks its own image for them, and dlsym is how it asks.
    Corona is one: Corona::IOSLoader::SymbolLoader spells "luaopen_" .. the
    module name, hands it to dlsym(RTLD_MAIN_ONLY), and pushes a closure only
    if something comes back.

    A Corona app exports its modules that way, _luaopen_network among them.
    With nowhere to look them up, `require "network"` fails, the main chunk
    dies part-way through, and from then on Corona abandons every frame before
    it renders: a black screen for as long as the app runs.

    The failure is silent, which is what makes it expensive: dlFail says
    nothing, so the log never names the symbol.

    Both lowerers keep the trie now, and both revisions move together -- they
    are compared byte for byte, and leaving one behind made the two images
    differ in exactly one byte, which is what the parity check caught.
    """
    print("\ndlsym reads the guest's exports")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    py = read_source("tools/m32/image.py")
    cpp = read_source("rust/crates/ios32-core/src/build.rs")
    hdr = read_source("core/include/ios32/image.h")
    check("dlsym falls through to the guest's own images",
          "for (const auto& [img, slide] : interpreter.loaderRef().images()) {" in libc
          and "const ImageExport* e = img->exports();" in libc, True)
    check("...matching the trie's leading underscore against the name asked for",
          "if (sym.size() > 1 && sym[0] == '_' && sym.substr(1) == name) {" in libc,
          True)
    check("...after the three the bridge answers itself",
          libc.rindex("img->exports()") > libc.index("objc.namedObjectCell("), True)
    # RTLD_NEXT asks for the definition after the caller's. Everyplay wraps
    # AUGraphStart under its own name and finds the original that way; handed
    # its own wrapper, it recurses off the stack.
    loop = libc[libc.index("const bool next = handle == kNextHandle;"):]
    loop = loop[:loop.index("const ImageExport* e = img->exports();")]
    check("...except under RTLD_NEXT, which passes over the caller's own image",
          "constexpr uint32_t kNextHandle = 0xFFFFFFFFu;" in libc and
          "caller >= lo && caller < lo + seg[k].vmsize" in loop and
          "bool past_caller = !next;" in loop, True)
    # A GL entry point by any handle, as the host's OpenGLES has it: Unity 5
    # fills its GLES table from dlopen(NULL) and calls glGetString through it
    # unchecked, so a name it is refused is a call to zero.
    check("...and a GL name by any handle, when the host's OpenGLES has it",
          'name.compare(0, 2, "gl") == 0 &&' in libc
          and "isupper(static_cast<unsigned char>(name[2]))" in libc
          and "if ((handle == kFrameworkHandle || own || gl_name || audio_name) &&" in libc, True)
    # And the audio families, which FMOD resolves the same way: told
    # AudioQueueNewOutput does not exist, it goes to zero.
    check("...and the audio families the bridges answer",
          '"AudioQueue", "AudioOutputUnit", "AudioUnit", "AudioComponent",' in libc
          and "name[0] == 'a' && name[1] == 'l' &&" in libc, True)
    # The trie has to survive the lowering, in both builders, or there is
    # nothing to read.
    check("the Python keeps an executable's exports",
          "    export_recs = sorted(\n"
          "        (string_table.add(name), vm_base + addr) for name, addr in mo.exports()\n"
          "    )" in py, True)
    check("...and so does the Rust build",
          "    for (name, addr) in mo.exports()?.iter() {\n"
          "        export_recs.push((strings.add(name), vm_base.wrapping_add(addr)));\n"
          "    }\n"
          "    export_recs.sort_unstable();" in cpp, True)
    # An image from before LC_DYLD_INFO has no trie, and dyld's classic
    # loader answered dlsym from its symbol table. ShiVa 3D finds each of a
    # game's compiled AI models with dlsym on its own executable, and when each
    # is "symbol not found" no AI model registers and the game never comes up.
    # The categories app is a classic executable with much to export -- an
    # audio library's API among it -- and its thumb functions carry the bit
    # the trie would have. A symbol it exports, and how many it exports at
    # least, are the overlay's to say.
    known = fixture_values("check_dlsym_reads_the_guests_exports") if CATEGORIES_APP.exists() else None
    if known is not None:
        mo = MachO(CATEGORIES_APP.read_bytes(), str(CATEGORIES_APP))
        exported = known["symbol"]
        ex = dict(mo.exports())
        thumb = {s.name for s in mo.symbols if s.is_thumb and s.is_external
                 and not s.is_stab and (s.n_type & C.N_TYPE) == C.N_SECT}
        base = min(s.vmaddr for s in mo.segments if s.segname != "__PAGEZERO" and s.vmsize)
        sym = {s.name: s for s in mo.symbols if s.is_external and not s.is_stab
               and (s.n_type & C.N_TYPE) == C.N_SECT}
        check("an image with no export trie publishes its symbol table",
              (len(ex) > known["exports_more_than"], exported in ex), (True, True))
        check("...at the symbol's address less the image's base, as the trie has it",
              ex.get(exported),
              (sym[exported].value
               | (1 if sym[exported].is_thumb else 0)) - base)
        check("...with the thumb bit where N_ARM_THUMB_DEF says so",
              all(ex[n] & 1 for n in thumb if n in ex) and bool(thumb & ex.keys()), True)
    mpy = read_source("tools/m32/macho.py")
    mrs = read_source("rust/crates/ios32-macho/src/dyld.rs")
    check("...and the on-device reader reads it the same way",
          ("if !s.is_here() || s.name.is_empty() || s.value < base {" in mrs,
           "out.add(s.name, s.pointer().wrapping_sub(base))?;" in mrs,
           "return self._exports_from_symtab()" in mpy),
          (True, True, True))
    # One byte apart is still a different image, and the suite compares them
    # byte for byte.
    import re as _re
    a = _re.search(r"^LOWERING = (\d+)$", py, _re.M)
    b = _re.search(r"constexpr uint32_t kLoweringRevision = (\d+);", hdr)
    check("the two lowering revisions agree",
          (a.group(1) if a else "?"), (b.group(1) if b else "!"))
    # 15 is the block a walked `it` keeps where code runs straight into its
    # word, whatever a swept load names.
    # 14 is a write to pc ending the walk's straight line as a branch does:
    # `mov pc, r12`, `add pc, r12, #1` and Thumb's `ldr pc, [sp], #4` had the
    # other set's code behind them walked in their own.
    # 13 is what an iPhone 5 runs and the lowering did not take: SSAT16 and
    # USAT16, MSR of a constant, a rotated byte, VCVTB and VCVTT, a halfword's
    # fixed point, VACGE and VACGT, VQRSHL, the word estimates and TPIDRURW,
    # and VMRS of a register other than FPSCR no longer taken.
    # 12 is the block a walked `it` keeps where the swept "load" naming its
    # word is a constant itself or another function's; 11 took it away.
    # 11 is what the walk takes for code: switch helpers known by their words,
    # tables of `b.w` walked whole, no block for an `it` in a constant, no pool
    # exit at a word an `adr` names. 10 is a load into its own base register,
    # which keeps what it loaded; 9
    # is the addend of a bind the image answers itself, which a VTT is made
    # of; 8 is ADR's backward form, `subw rd, pc`, folded from the aligned pc; 7
    # was `mcr p15, 0, Rt, c7, ...`, armv6's spelling of the barriers, 6 SWP
    # and SWPB and 5 VFP's short vectors. An image converted before any of
    # them holds a stop, or a wrong address, where the app has an instruction.
    check("...and were raised for this", a is not None and a.group(1) == "15", True)


@tier("local")
def check_scanf_answers_what_libc_answers() -> None:
    """Two defects in fscanf, neither fatal alone, which together looped 16.7M times.

    An asset migration can read a 22-line SQL file with `%4095[^\n]%n%*c`
    inside `while (!feof(f))`. It ran 16,777,216 times and then died -- not by
    finishing, but because the handle index wrapped at 2**24 and every send
    after that failed. The migration applied nothing, and a second launch did
    it all again.

    The stream's end-of-file indicator was being cleared. The shim ends every
    call by seeking to where the format stopped, and fseek always clears EOF --
    so a caller whose loop is `while (!feof(f))` never leaves it. A short read
    means the file ended inside the chunk, so when the scan reached that end
    too the stream is standing at it: one read there sets the indicator and
    consumes nothing.

    And %n was counted as an assignment. C says plainly that it does not
    increment the number scanf answers with. fscanf returned 2 where libc
    returns 1, the guest's `cmp r0,#1` failed on every line, and the statement
    it had just read was never appended -- so every one of those 16.7 million
    sqlite3_exec calls ran the empty string, which returns SQLITE_OK.

    Neither fix alone is enough, which is worth keeping: %n alone still loops
    for ever, and the EOF fix alone terminates in 22 iterations having applied
    nothing at all -- a silent no-op migration. Both together match native libc
    byte for byte.
    """
    print("\nscanf answers what libc answers")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("%n is written but not counted",
          "const int before = filled;" in src and "filled = before;" in src, True)
    check("the end-of-file indicator survives the seek",
          "if (got < cap && used >= got) (void)::fgetc(f);" in src, True)
    # The one that made it 16.7 million rather than 22: both share scanGuest,
    # so sscanf gets the %n fix too.
    check("...and sscanf shares the count, being the same scanner",
          src.count("scanGuest(") >= 2, True)

    # A guest of the kind it is for really does write it this way.
    exe = fixture("scans_sql_with_n")
    known = fixture_values("check_scanf_answers_what_libc_answers") if exe.exists() else None
    sql = exe.parent / known["sql"] if known is not None else exe.parent / "(no file named)"
    if exe.exists():
        out = subprocess.run(["strings", str(exe)], capture_output=True,
                             text=True).stdout
        # The literal is split across the string table -- the tail of the
        # format is what stands alone -- so the tail is what is checked.
        check("the guest really scans with a trailing %n",
              any(ln.endswith("%n%*c") for ln in out.split("\n")), True)
    if sql.exists():
        lines = len([x for x in sql.read_text(errors="replace").splitlines() if x])
        check("...over a file of a couple of dozen lines", lines < 40, True)

    # ---- and the third, found the same way and two years later
    #
    # An input failure and a matching failure are different answers in C: the
    # first is EOF, the second is the number of conversions made. The scanner
    # told them apart by whether anything was left in the input -- before
    # skipping the whitespace the conversion skips for itself. A file that ends
    # with a newline, which is every text file anybody has ever written, leaves
    # exactly that whitespace in front of the end, so the last read of every
    # such file answered 0 where libc answers EOF.
    #
    # A guest that reads its tables with `while ((e = parse(f)) != 0)`, where
    # parse() returns 0 only on EOF, never stops: an allocation per round, a
    # guest arena that only grows, and a game that never finishes loading.
    #
    # Driven rather than read, and against this host's own stdio rather than
    # against an expectation: what is under test is agreement, and the probe
    # reads a file of the shape that failed with both.
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--scanf"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --scanf failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def sline(pattern: str) -> str:
        m = re.search(pattern, out)
        return m.group(1) if m else "missing"

    check("a file that ends in a newline ends the scan",
          sline(r"bridge: (\d+ entries read, last answer -?\d+)"),
          "2 entries read, last answer -1")
    check("...which is what this host's own stdio does with it",
          sline(r"libc:   (\d+ entries read, last answer -?\d+)"),
          "2 entries read, last answer -1")
    check("...and the probe says so itself", sline(r"the two (\w+)"), "agree")
    check("the scanner tells an input failure from a matching one",
          "if (conv != 'n' && look >= in.size()) {" in src
          and "return filled == 0 ? -1 : filled;" in src, True)


@tier("anywhere")
def check_istream_extracts_into_a_char_buffer() -> None:
    """operator>>(istream&, char*) is bridged, width-bounded and NUL-ended.

    A guest can read its level scripts a token at a time this way from every
    frame, and every frame failed on the missing bridge.
    """
    print("\nistream extracts into a char buffer")
    src = read_source("core/src/bridge/libc_bridge.mm")
    sym = "__ZStrsIcSt11char_traitsIcEERSt13basic_istreamIT_T0_ES6_PS3_"
    arm = src[src.index(f'if (sym == "{sym}") {{'):]
    arm = arm[:arm.index("ret32(cpu, self);")]
    check("routed, width() - 1 at most, NUL-terminated",
          (f'{{"{sym}", 169}},' in src,
           "size_t limit = width > 0 ? static_cast<size_t>(width) - 1 : (1u << 30);" in arm,
           "memory.write<uint8_t>(dst + static_cast<uint32_t>(got.size()), 0);" in arm),
          (True, True, True))


@tier("anywhere")
def check_sqlite_file_systems_are_answered() -> None:
    """sqlite3_vfs_find answers none; a guest's own file system is agreed to.

    A VFS is a struct of the host's function pointers, which a guest shim
    wrapping the default would call as its own code. An app that registers such
    a shim as it starts stops there on a missing bridge.
    """
    print("\nSQLite's file systems are answered")
    src = read_source("core/src/bridge/libc_bridge.mm")
    for name in ("_sqlite3_vfs_find", "_sqlite3_vfs_register", "_sqlite3_vfs_unregister"):
        check(f"{name} is routed", f'{{"{name}", 307}},' in src, True)
    check("...the default is not handed over",
          'if (sym == "_sqlite3_vfs_find") {\n            ret32(cpu, 0);' in src, True)
    check("...and a registration is agreed to",
          'if (sym == "_sqlite3_vfs_register" || sym == "_sqlite3_vfs_unregister") {\n'
          '            ret32(cpu, SQLITE_OK);' in src, True)


@tier("anywhere")
def check_a_base_uflow_asks_the_guests_underflow() -> None:
    """The base streambuf's uflow is underflow() and a gbump(1), not eof.

    A guest's streambuf may override underflow alone and read through the base
    xsgetn. The base uflow in its vtable is one of this side's traps, every
    trap default was answered eof, and the guest's underflow was never asked:
    what it read came back as zeroes.
    """
    print("\na base uflow asks the guest's underflow")
    src = read_source("core/src/bridge/libc_bridge.mm")
    sv = src[src.index("auto sbVirtual = [&](uint32_t sb, uint32_t slot, std::vector<uint32_t> args,"):]
    sv = sv[:sv.index("\n    };\n")]
    check("a trap in the uflow slot runs the guest's underflow, then takes and bumps gptr",
          ("if (slot == kSlotUflow && fn && Loader::isTrap(fn)) {" in sv,
           "memory.read<uint32_t>(vptr + kSlotUnderflow * 4)" in sv,
           "objc.callGuestPointer(under, {sb}, {}, &r, &why)" in sv,
           "memory.write<uint32_t>(sb + kSbGptr, g + 1);" in sv,
           sv.index("slot == kSlotUflow") < sv.index("if (!fn || Loader::isTrap(fn)) return true;")),
          (True, True, True, True, True))
    lib_h = read_source("core/include/ios32/libc_bridge.h")
    check("...and a filebuf's seeks and reads have a report budget of their own",
          ("uint32_t filebuf_reports_ = 0;" in lib_h,
           src.count("filebuf_reports_ < kStreamReports")), (True, 2))


@tier("anywhere")
def check_strcoll_is_strcmp_here() -> None:
    """strcoll, which every guest carrying a Lua walks into.

    Lua 5.1 compares two strings with strcoll -- l_strcmp calls it for every
    `<` between strings and every table.sort of them -- and an unbridged import
    ends the guest call it happens in. Corona is Lua, and the first comparison
    a Corona app reaches takes the whole launch with it.

    In the C locale strcoll is strcmp, and the C locale is the one a guest here
    runs in: nothing calls setlocale for it and LC_ALL is not in the
    environment a session is given.
    """
    print("\nstrcoll is strcmp here")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("strcoll is answered", '{"_strcoll", 22},' in src, True)
    check("...as strcmp, which is what it is in this locale",
          'if (sym == "_strcmp" || sym == "_strcoll") {' in src, True)


@tier("anywhere")
def check_the_char_codecvt_is_libstdcxxs() -> None:
    """codecvt<char, char, mbstate_t> has a base constructor and a vtable.

    A guest that derives a facet from it stops on its constructor without them.
    """
    print("\nthe char codecvt is libstdc++'s")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("routed, built and answered as the conversion that converts nothing",
          ('{"__ZNSt7codecvtIcc11__mbstate_tEC2Em", 169},' in src,
           'out["__ZTVSt7codecvtIcc11__mbstate_tE"] = table({' in src,
           '"__ZNSt7codecvtIcc11__mbstate_tE2idE"' in
               src[src.index('for (const char* id : {"__ZNSt5ctypeIcE2idE"'):][:600],
           'const uint32_t vt = iostreamTable("__ZTVSt7codecvtIcc11__mbstate_tE", interpreter.loaderRef(), objc);' in src),
          (True, True, True, True))


@tier("anywhere")
def check_a_framework_raise_reaches_the_guest() -> None:
    """A raise out of Foundation, offered to the guest's own @catch.

    A guest of this era uses @catch as control flow, and a raise out of a
    framework is one it wrote a handler for as readily as one of its own. This
    side caught the NSException at the send and turned it into an error, which
    ends the guest call -- so the handler the guest had ready never ran.

    Muneris is an SDK that does it. It broadcasts a lifecycle selector to every
    plugin conforming to MunerisPluginProtocol and lets +[NSInvocation
    invocationWithMethodSignature:nil] raise for each plugin that does not
    implement it; -[AbstractMunerisPluginExecutor callPlugin:] catches
    NSException and calls -retryNext. That is how it skips a plugin, with
    _OBJC_EHTYPE_$_NSException as the one filter of each frame declaring the
    catch. With the raise thrown away instead, the first plugin that implements
    none of the lifecycle methods ends the whole launch.

    Spelled as the guest's own _objc_exception_throw rather than as a second
    unwinder, because there is only one right answer to which frame catches an
    NSException and it is already written: the personality routine is the
    guest's, and the type match is against the guest's own
    _OBJC_EHTYPE_$_NSException, which is bound to a record whose class word is
    this side's handle for NSException -- so a host exception matches it.

    Offered rather than forced. When no frame of the guest's catches, nothing
    has been disturbed -- phase one only reads -- and the raise is reported
    exactly as it always was. And a framework's raise that nothing catches is
    not the app's death the way the guest's own uncaught raise is: it is a
    failed send, which is what it has always been called.
    """
    print("\na framework raise reaches the guest")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    head = read_source("core/include/ios32/libc_bridge.h")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("there is one entry point for a host raise",
          "bool LibcBridge::raiseHostObjCException(uint32_t obj, Interpreter& interpreter,"
          in libc, True)
    check("...which goes through the guest's own throw rather than a second unwinder",
          'call("_objc_exception_throw", interpreter, objc, &why,' in libc, True)
    check("...with the object where the guest would have put it",
          "cpu.r[0] = obj;" in libc and "const uint32_t saved = cpu.r[0];" in libc,
          True)
    # The register is put back on every path that does not land the guest
    # somewhere else, so a caller that goes on to report the raise reports it
    # with the arguments it actually had.
    check("...and the register restored when nothing caught it",
          "cpu.r[0] = saved;" in libc, True)
    check("...a framework's uncaught raise is not the guest's death",
          "if (host_raise_) {" in libc and "err->clear();" in libc, True)
    check("...the flag is cleared however the raise ends",
          libc.count("host_raise_ = false;") >= 1
          and libc.count("host_raise_ = true;") == 1, True)
    check("...and it is declared where the resume is",
          "bool host_raise_ = false;" in head
          and "bool raiseHostObjCException(uint32_t obj, Interpreter& interpreter,"
          in head, True)
    # Both send paths, because there are two and only one of them was fixed
    # the last time something was added at this point -- see the note on
    # blocking sends having two paths rather than one.
    # And msgSend around the body, for a raise from a hand-written path.
    check("both send paths offer the raise to the guest",
          objc.count("libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this,")
          == 4, True)
    # And +[NSException raise:format:] and its va_list form, which are answered
    # by hand and were reported as failed sends.
    check("...and so do the hand-written raise:format: arms",
          objc.count("if (raiseGuestNSException(interpreter, [nm UTF8String],") == 2, True)
    # The libffi path's own tail, and the one the NSInvocation path, the typed
    # struct call and a send the libffi path took over from NSInvocation share
    # (hostSendRaised).
    raised = objc[objc.index("BridgeResult ObjCBridge::hostSendRaised("):]
    raised = raised[:raised.index("\n}\n")]
    check("...and each still reports it when no frame catches",
          (objc.count("if (!why.empty()) {\n                result.error = why;"),
           "if (!why.empty()) {\n            result.error = why;" in raised),
          (1, True))
    check("...the NSInvocation path, the typed struct call and a typed send through one tail",
          (objc.count("hostSendRaised(interpreter, "),
           "libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this," in raised),
          (3, True))


@tier("anywhere")
def check_an_unknown_selector_is_offered_to_the_guests_catch() -> None:
    """A selector a host object has no method for, raised as a device raises it.

    A device sends the receiver -doesNotRecognizeSelector: once the resolver,
    -forwardingTargetForSelector: and -forwardInvocation: have had their turn,
    and NSObject's raises NSInvalidArgumentException, "-[X sel]: unrecognized
    selector sent to instance 0x...". A guest of this era catches that as
    readily as its own raise. This side ended the guest call instead -- "guest
    main FAILED" -- with whatever state the guest's @catch would have put right
    left as no device leaves it: a 2010 game engine sends -needsRendering to the
    first view in its window, with no test, inside its render thread's @try,
    and the @catch that logs "Thread quitted for reason:" and marks the thread
    stopped never ran, so the thread stayed marked running for good.

    So the raise is made with the device's name and reason and offered to the
    guest's @catch the way a framework's raise is (hostSendRaised): taken, the
    send is handled and said; not taken, the send is refused exactly as it
    always was. The guest's own -doesNotRecognizeSelector: comes first where
    its classes have one, and -doesNotRecognizeSelector: sent by the guest to
    NSObject's raises the same.
    """
    print("\nan unknown selector is offered to the guest's @catch")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    body = objc[objc.index('        result.error = std::string("unknown selector ") +'):]
    body = body[:body.index("\n    }\n")]
    check("the unknown selector is raised as NSInvalidArgumentException, offered to the guest",
          'raiseGuestNSException(interpreter, "NSInvalidArgumentException",\n'
          "                                      unrecognizedSelectorReason(receiver, "
          "recv_handle, sel_name)," in body, True)
    # Taken, handled and said; an unwind with something to say is that; and
    # nothing to say is today's error and line, which come last.
    taken = body[body.index('raiseGuestNSException(interpreter, "NSInvalidArgumentException"'):]
    check("...taken, the send is handled and the line says so",
          ("offered to the \"\n                      @\"guest's @catch, which took it" in taken,
           "result.handled = true;" in taken[:taken.index("if (!why.empty())")]),
          (True, True))
    check("...an unwind that had something to say is what the send answers",
          "if (!why.empty()) {" in taken and "result.error = why;" in taken, True)
    check("...and with no frame to take it, the send is refused as it always was",
          body.endswith('        NSLog(@"ios32: %s", result.error.c_str());\n        return result;'),
          True)
    # The device's order: the guest's resolver and forwarding before the raise,
    # and its own -doesNotRecognizeSelector: before NSObject's.
    resolver = objc.index("static SEL resolve_inst = @selector(resolveInstanceMethod:);")
    forward = objc.index("static SEL forward_sel = @selector(forwardingTargetForSelector:);")
    own = objc.index("static SEL refuse = @selector(doesNotRecognizeSelector:);")
    raised = objc.index('raiseGuestNSException(interpreter, "NSInvalidArgumentException",\n'
                        "                                      unrecognizedSelectorReason(receiver, "
                        "recv_handle, sel_name),")
    check("...after the resolver and the forwarding, and the guest's own refusal first",
          resolver < forward < own < raised, True)
    check("...which is entered as the guest's, and a raise out of it lands as the send returns",
          ("callGuestPointer(\n                own_refusal," in body,
           "if (libc_.hasPendingUnwind()) {" in body
           and "returnToGuest(interpreter, 0);" in body),
          (True, True))
    # The reason, word for word.
    reason = objc[objc.index("std::string ObjCBridge::unrecognizedSelectorReason("):]
    reason = reason[:reason.index("\n}\n")]
    check("the reason is the device's, by the name the guest is answered for the class",
          ('"]: unrecognized selector sent to "' in reason,
           '(on_class ? "class " : "instance ")' in reason,
           "guestVisibleClassName((void*)named)" in reason),
          (True, True, True))
    # And the guest's own -doesNotRecognizeSelector: send to NSObject's, which
    # is behind the late bit like every other name asked past the gate.
    arm = objc[objc.index('        !strcmp(sel_name, "doesNotRecognizeSelector:")) {'):]
    arm = arm[:arm.index("\n    }\n")]
    check("-doesNotRecognizeSelector: sent to NSObject's raises the same, offered",
          ("unrecognizedSelectorReason(receiver, recv_handle,\n" in arm,
           "missing.c_str())," in arm, '"doesNotRecognizeSelector:",' in objc),
          (True, True, True))


@tier("anywhere")
def check_a_thrown_object_that_names_nothing_is_caught_by_no_class() -> None:
    """A @catch whose class is known, met by a thrown word that names no object.

    The personality routine refused both halves of that question with one
    message, "guest catch names X, which this side cannot resolve to a class"
    -- for a record whose class it had resolved, when what it could not name
    was the thrown object. The question then went to the record. A nil
    exception is libobjc's to answer, and its answer is that no class catches
    it and the walk goes on; the throw is said, once, as the throw.
    """
    print("\na thrown object that names nothing is caught by no class")
    src = read_source("core/src/bridge/libc_bridge/personality_format_scan.mm")
    arm = src[src.index("} else if (id cls = (id)objc.catchClassFor(type_word)) {"):]
    arm = arm[:arm.index("            } else {")]
    check("a class that resolves is asked about the thrown object, and nil matches nothing",
          "matches = thrown && [thrown isKindOfClass:(Class)cls] != NO;" in arm, True)
    check("...and the nil is said as the throw, not as the catch's class",
          ("names no object" in arm, "cannot resolve" in arm), (True, False))


@tier("anywhere")
def check_made_paths_fold_through_the_home() -> None:
    """A path the guest makes, moves or removes goes through its home as one it opens.

    The bundle in the guest's home is a link, and the kernel takes `..` from a
    link's target. fopen has `<bundle>/../Documents/x` folded as text first, so
    it reads the home's Documents as a device did. mkdir did not: it made
    Documents/Saves beside the real .app, and the fopen that followed looked
    for the file in a directory nobody had made. A port of a desktop engine
    builds its save path that way, got null from the open, and wrote through
    it.

    So every call that names a path folds it, and the ones that make or remove
    fold only -- nothing a guest makes is moved to the system's root or onto a
    font file this side wrote, which is what guestSystemPath also answers. The
    question of whether a path is one of the home's own entries is asked after
    the fold: unfolded, `<bundle>/../Documents` is a directory that is none of
    them. foldThroughHome itself is run by --survey; a harness on the Mac has
    no home of links, so the callers are read here.
    """
    print("\nmade paths fold through the home")
    hdr = read_source("core/include/ios32/libc_bridge.h")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("the fold alone is a function of its own",
          "bool guestHomeFoldedPath(const std::string& path, std::string* out);" in hdr
          and "bool guestHomeFoldedPath(const std::string& path, std::string* out) {" in src,
          True)
    at = src.find("bool guestHomeFoldedPath(const std::string& path, std::string* out) {")
    body = src[at:src.find("\n}\n", at)]
    check("...over the home guestSystemPath folds through, and nothing else",
          ('links + "/h"' in body, "return foldThroughHome(home, path, out) || foldOutOfALink(path, out);" in body,
           "systemRootPath" in body, "retiredSystemFontFile" in body),
          (True, True, False, False))
    at = src.find("bool guestSystemPath(const std::string& path, std::string* out) {")
    check("...which guestSystemPath asks, so there is one home",
          "guestHomeFoldedPath(path, &folded)" in src[at:src.find("\n}\n", at)], True)

    def branch(test: str) -> str:
        i = src.find(test)
        if i < 0:
            return ""
        j = src.find("return true;\n    }\n", i)
        return src[i:j]

    fold = "guestHomeFoldedPath("
    for name, test, call in (
            ("mkdir and chmod", 'if (sym == "_mkdir" || sym == "_chmod") {', "::mkdir("),
            ("mkfifo", 'if (sym == "_mkfifo") {', "::mkfifo("),
            ("utimes and utime", 'if (sym == "_utimes" || sym == "_utime") {', "::utimes("),
            ("symlink and link, where the link is made",
             'if (sym == "_symlink" || sym == "_link") {', "::symlink("),
            ("removefile", 'if (sym == "_removefile") {', "::removefile("),
            ("getxattr", 'if (sym == "_getxattr" || sym == "_fgetxattr") {', "::getxattr("),
            ("removexattr", 'if (sym == "_removexattr" || sym == "_fremovexattr") {', "::removexattr("),
            ("chown and lchown", 'if (sym == "_fchown" || sym == "_chown" || sym == "_lchown") {', "::chown("),
            ("statvfs", 'if (sym == "_statvfs" || sym == "_fstatvfs") {', "::statvfs("),
            ("openat", 'if (sym == "_openat") {', "::openat("),
            ("pathconf", 'if (sym == "_pathconf") {', "::pathconf(")):
        b = branch(test)
        check(f"{name} fold the path before the call",
              0 <= b.find(fold) < b.find(call), True)
    b = branch('if (sym == "_symlink" || sym == "_link") {')
    check("...and a symbolic link's target is still stored as it was written",
          ("guestHomeFoldedPath(target" in b,
           'if (sym == "_link")\n            if (std::string sys; '
           'guestSystemPath(target, &sys)) target = sys;' in b),
          (False, True))

    b = branch('if (sym == "_chdir" || sym == "_rmdir" || sym == "_unlink" || sym == "_remove") {')
    check("rmdir, unlink and remove fold it, and chdir reads it as stat does",
          (0 <= b.find(fold) < b.find("::rmdir("),
           0 <= b.find("guestSystemPath(path, &sys)") < b.find("::chdir(")),
          (True, True))
    check("...and the home's own entries are asked about after the fold",
          0 <= b.find(fold) < b.find("objc.guestHomeEntry(path)"), True)
    b = branch('if (sym == "_removefile") {')
    check("...as they are for removefile",
          0 <= b.find(fold) < b.find("objc.guestHomeEntry(path)"), True)
    b = branch('if (sym == "_rename") {')
    check("rename folds each end, before it asks about either",
          0 <= b.find("for (std::string* end : {&from, &to})") < b.find(fold)
          < b.find("objc.guestHomeEntry(*end)") < b.find("::rename("), True)
    for name, test in (("opendir", 'if (sym == "_opendir") {'),
                       ("scandir", 'if (sym == "_scandir") {')):
        b = branch(test)
        check(f"{name} opens the directory stat was asked about",
              0 <= b.find("guestSystemPath(") < b.find("::opendir("), True)


@tier("anywhere")
def check_system_paths() -> None:
    """A guest asked about the system, on a harness whose system is macOS.

    A simulator process is not chrooted. `/usr/sbin/sshd` resolves against the
    developer's Mac, where it exists, and it exists on no iPhone -- so a
    jailbreak check that walks such paths through -[NSFileManager
    fileExistsAtPath:] concludes the phone is jailbroken on the strength of the
    machine Purple Emulator happens to be running on. Measured on this Mac:
    `/usr/sbin/sshd` and `/usr/libexec/sftp-server` exist, and none of the
    twenty-one paths of one such check exists under the iOS 26.5 RuntimeRoot.

    Three facts, and none of them is a list of jailbreak paths:

      * the answer comes from the iOS system volume the simulator already has
        and names in IPHONE_SIMULATOR_ROOT. On a device the variable is unset
        and nothing here runs at all, which is what makes this safe to ship
        without a device to test it on.
      * it is authoritative only where it models the question. If the path's
        own *directory* exists under it then a file missing there is a file iOS
        does not have -- /usr/sbin is there with twelve entries and no sshd. If
        the directory is not modelled at all -- /dev, /tmp and /var are none of
        them carried -- there is nothing better than the host's answer and the
        path is left alone. That is also what keeps every path this side handed
        the guest untouched, because the system volume models no part of the
        data container they live in.
      * it is applied at every guest-facing path and not only at the one the
        app happened to use. A guest that asks whether a file exists and then
        opens it has to be told the same thing twice.
    """
    print("\nsystem paths")
    hdr = read_source("core/include/ios32/libc_bridge.h")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("the root is the simulator's, and empty on a device",
          'getenv("IPHONE_SIMULATOR_ROOT")' in src
          and "bool guestSystemPath(" in hdr, True)
    # The symptom is an app *not* saying something, and an absence is not
    # evidence until the other arm has been run.
    check("...and there is a switch to put the harness's root back",
          'getenv("IOS32_SYSROOT")' in src, True)
    check("...and a path already under it is left alone",
          "if (path.compare(0, root.size(), root) == 0) return false;" in src,
          True)
    # The simulator's container is on the Mac, under /Users: a guest that makes
    # its data directory one component at a time asks about /Users first, and
    # answered from the iOS root it is not there.
    check("...and so is the way to the process's own home and bundle",
          ("NSHomeDirectory() ?: @\"\"" in src,
           "if (ancestor || inside) return false;" in src),
          (True, True))
    # The directory and not the file: a missing file under a modelled
    # directory is an answer, a missing directory is silence.
    check("...and it answers only where it models the directory",
          "const std::string dir = slash == 0" in src
          and "if (::stat((root + dir).c_str(), &st) != 0 || !S_ISDIR(st.st_mode))"
          in src, True)
    for sym in ('"_fopen"', '"_open"', '"_access"'):
        i = src.find("if (sym == " + sym + ")")
        check(f"...and {sym.strip(chr(34))} goes through it",
              i >= 0 and "guestSystemPath" in src[i:i + 700], True)
    check("...and so do stat and lstat",
          'got = sym == "_stat" ? ::stat' in src
          and src.index("guestSystemPath(path, &sys)) path = sys;\n            got = sym")
          > 0, True)
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("...and -[NSFileManager fileExistsAtPath:], which never reached the "
          "bridge at all",
          'strcmp(sel_name, "fileExistsAtPath:") == 0' in objc
          and "guestSystemPath(" in objc, True)
    # The isDirectory: form writes a guest BOOL, which is one byte there.
    check("...including the isDirectory: form, whose out parameter is a byte",
          'strcmp(sel_name, "fileExistsAtPath:isDirectory:") == 0' in objc
          and "memory_.write<uint8_t>(cpu.r[3], isdir ? 1 : 0);" in objc, True)


@tier("anywhere")
def check_icu_regex() -> None:
    """RegexKitLite's ICU, forwarded rather than refused -- and what it must own.

    RegexKitLite's category on NSString compiles with uregex_open and walks
    with uregex_find. Thirteen ICU imports had no answer, and an import with no
    bridge abandons the guest call that made it: an app that routes every
    screen it opens by matching a URL path against patterns it registers at
    launch never finishes launching, and its window comes up empty.

    Refusing was not on offer. RegexKitLite reads a failed uregex_open as "this
    pattern matches nothing" rather than as an error, so a refusal would have
    left an app that launches, routes nowhere and says nothing about it -- the
    same blank screen with the evidence removed.

    Four facts, and not one of them is the forward being made:

      * uregex_setText does not copy. Its own header says so, and the matching
        that follows reads the caller's buffer long after the shim returned.
        So the bridge keeps the copy and hands ICU that, rather than a pointer
        into guest memory the guest is free to release while a regex is still
        set to it -- a read this side could not survive, because bridge code
        runs with the guest fault handler down.
      * the parse error is filled here and copied out. It is the same 72 bytes
        on both sides, but ICU writes all of them, and a pointer this side has
        rejected must not become a write into whatever the guest passed.
      * the two append calls take a `UChar **` the callee walks forward, so
        the guest's own buffer is written through -- the pieces of a
        replacement have to land next to each other -- and what goes back is
        how far the host pointer moved, over a unit that is two bytes wide.
      * a preflight is a null destination and a capacity of nothing, which is
        what RegexKitLite does before every allocation. The normal path, not a
        rejected one.
    """
    print("\nICU regular expressions")
    src = read_source("core/src/bridge/libc_bridge.mm")
    hdr = read_source("core/include/ios32/libc_bridge.h")

    from tools.m32.closure import bridged_symbols  # noqa: PLC0415
    have = bridged_symbols(ROOT)
    # The app's own import table, which is where the list came from.
    icu = ("_uregex_open", "_uregex_close", "_uregex_find", "_uregex_findNext",
           "_uregex_setText", "_uregex_reset", "_uregex_start", "_uregex_end",
           "_uregex_groupCount", "_uregex_appendReplacement",
           "_uregex_appendTail", "_u_strlen", "_u_errorName")
    check("every ICU name the app imports is answered",
          sorted(s for s in icu if s not in have), [])

    # The record exists because ICU is left pointing into it between calls.
    check("...a compiled expression keeps its pattern and its subject text",
          "std::vector<IcuChar> pattern;" in src
          and "std::vector<IcuChar> text;" in src, True)
    check("...and setText hands ICU that copy, never the guest's own buffer",
          "re->text.swap(copy);" in src
          and "set_fn(re->re, re->text.data()," in src, True)
    # Host objects, so they go back at the end of a session like the rest.
    check("...and an expression the guest never closed is closed for it",
          "icuRegexes().clear();" in src, True)

    m = re.search(r"kIcuParseErrorSize = ([^;]+);", src)
    size = eval(m.group(1).replace("kIcuParseContextLen", "16")) if m else None
    check("the parse error is the 72 bytes both sides lay out", size, 72)
    check("...and reaches the guest only through a checked range",
          "if (parse_err && range(parse_err, kIcuParseErrorSize))" in src, True)

    check("an append moves the guest's pointer by what ICU wrote, in bytes",
          "dest_g + static_cast<uint32_t>((moved - dest) * 2)" in src, True)
    check("...and a destination is taken only when there is room behind it",
          "if (dest_g && cap > 0) {" in src, True)

    # u_errorName's answer outlives the call on a device, so the guest is given
    # an address that outlives it here -- and one the next session cannot
    # inherit, which is why this one is a member and the regex table is not.
    check("each error name is copied into the guest's heap once",
          "icu_error_names_.emplace(text, at);" in src, True)
    check("...into a table that belongs to the session, not to the process",
          "std::map<std::string, uint32_t> icu_error_names_;" in hdr, True)

    # Where each name enters the chain. A wrong number here sends a symbol into
    # a case *past* the one that answers it, which is the only way this table
    # can be worse than not being there at all.
    table_src = src[src.index("constexpr LibcEntry kLibcEntry[] = {"):]
    table_src = table_src[:table_src.index("\n};")]
    rows = re.findall(r'\{"([^"]+)",\s*(\d+)\}', table_src)
    table = {n: int(v) for n, v in rows}
    body = src[src.index("bool LibcBridge::call("):]
    answered_at: dict[str, int] = {}
    case = None
    for line in body.split("\n"):
        m = re.match(r"\s*case (\d+): \{", line)
        if m:
            case = int(m.group(1))
        for s in re.findall(r'sym == "(_u_[A-Za-z]+|_uregex_[A-Za-z]+)"', line):
            answered_at.setdefault(s, case)
    check("...and every one of them enters the chain where it is answered",
          sorted(s for s in answered_at if table.get(s) != answered_at[s]), [])
    # Sorted, because entrySection bisects it -- byte order, the order
    # std::string::compare bisects by. A name out of order costs its entry
    # rather than giving a wrong one, because the bisect answers only on an
    # exact match and a name it cannot find walks the whole chain; that is
    # what four hundred and sixty of them were doing until the table was put
    # in order, which is why the next check covers every entry and not only
    # the ICU ones.
    names = [n for n, _ in rows]
    check("...and the whole table is sorted, so that the bisect finds every name",
          [a for a, b in zip(names, names[1:]) if a.encode() > b.encode()], [])
    first: dict[str, int] = {}
    case = None
    for line in body.split("\n"):
        m = re.match(r"\s*case (\d+): \{", line)
        if m:
            case = int(m.group(1))
        if case is not None:
            for q in re.findall(r'"(_[A-Za-z0-9_$]+)"', line):
                first.setdefault(q, case)
    check("...and no name enters the chain past the first case that spells it",
          sorted(n for n, v in table.items() if n in first and v > first[n]), [])


@tier("anywhere")
def check_a_fixed_pthread_key_is_answered() -> None:
    """_pthread_key_init_np takes one of Darwin's fixed keys.

    libswiftCore's thread-local storage asks for __PTK_FRAMEWORK_SWIFT_KEY0
    (100) by number inside a dispatch_once and reads it inline afterwards.
    Unbridged, a guest's first Swift view fails on it. The slot is in every
    context's TSD array already; pthread_key_create only has to stop short of
    handing the number out.
    """
    print("\na fixed pthread key")
    src = read_source("core/src/bridge/libc_bridge.mm")
    check("routed with pthread_key_create",
          '{"_pthread_key_init_np", 4},' in src, True)
    arm = src[src.index('if (sym == "_pthread_key_init_np") {'):]
    arm = arm[:arm.index("\n    }\n")]
    osrc = read_source("core/src/bridge/objc_bridge.mm")
    hook = osrc[osrc.index('if (sym == "_objc_setHook_getImageName" || sym == "_objc_setHook_getClass") {'):]
    hook = hook[:hook.index("\n    }\n")]
    check("and the hooks the same runtime installs are taken, with no previous one",
          ('{"_objc_setHook_getClass", 126},' in osrc,
           '{"_objc_setHook_getImageName", 126},' in osrc,
           "memory_.write<uint32_t>(out_old, 0);" in hook),
          (True, True, True))
    check("...a key past the TSD array is EINVAL, any other is taken",
          ("if (key >= ObjCBridge::kThreadTsdSlots) {" in arm,
           "if (pthread_keys_ < key) pthread_keys_ = key;" in arm,
           "ret32(cpu, 0);" in arm),
          (True, True, True))


@tier("anywhere")
def check_pthread_once_calls_its_initialiser_and_answers_zero() -> None:
    """pthread_once runs its initialiser to the end, then answers 0.

    It used to resume the guest *at* the initialiser, so the initialiser's own
    return became pthread_once's -- with whatever a void function leaves in r0
    as the answer. A guest that checks it aborts with "pthread once: Unknown
    error" and a number that is an address. The probe in check_sqlite runs one
    whose r0 is rand()'s value.
    """
    print("\npthread_once calls its initialiser and answers zero")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    arm = libc[libc.index('    if (sym == "_pthread_once") {'):]
    arm = arm[:arm.index("\n    }\n")]
    check("the initialiser is called and returned from, then 0 is the answer",
          ("objc.callGuestPointer(init, {}, {}, &out, &why)" in arm, "resume_" in arm,
           arm.rstrip().endswith("ret32(cpu, 0);\n        return true;") or
           arm.index("ret32(cpu, 0);") > arm.index("callGuestPointer")),
          (True, False, True))


@tier("local")
def check_libcxx_streams() -> None:
    """libc++'s iostreams, read out of an app that carries them compiled in.

    Some apps link /usr/lib/libc++.1.dylib rather than libstdc++, and
    iOS ships that library only in architectures a 32-bit guest is not, so
    every out-of-line member they name is this side's to supply. The refusal
    that used to stand in libc_bridge.mm was the same one libstdc++'s had: a
    table written from the class declarations puts different functions at the
    offsets a guest dispatches through, with nothing saying so.

    It does not have to be written from the declarations. An app that
    instantiates basic_stringbuf, basic_ostringstream and basic_stringstream in
    its own image has the linker write their vtables into __DATA and leave
    every slot the class did *not* override as a bind naming the libc++ member that
    fills it. That is the linker's own record of which member goes in which
    slot, and it is what this reads. The binary is stripped, so each table is
    found by its type_info rather than by name: a word holding the address of
    __ZTI... is a table's type_info slot and the address point is the word
    after it.

    Two tables are read and they overlap: the app's own basic_stringbuf
    overrides seekoff, seekpos, underflow, pbackfail and overflow, and Realm's
    File::Streambuf overrides seekpos, sync and overflow. Between them every
    slot but one is named by a bind in at least one of the two, and the one
    neither names is the one both override.

    The field offsets are the other half and come out of instructions, at
    addresses in the app that the private overlay's fixture-values.toml names.
    Each is decoded here rather than trusted, and then the constants the
    source uses are read back and compared -- so a shim that moved a field would fail this even though
    nothing about the binary changed.
    """
    print("\nlibc++ iostreams")
    mcd = fixture("libcxx_streams_compiled_in")
    whole = read_source("core/src/bridge/libc_bridge.mm")
    # Only the libc++ function's own body. The libstdc++ block in the same file
    # spells constants of the same names over a different library's layout --
    # kSbGptr is 8 there and 12 here -- and a test that read the wrong one
    # would pass while the shim wrote into the wrong field.
    start = whole.index("bool LibcBridge::libcxxStreams")
    source = whole[start:whole.index("// Which case in LibcBridge::call", start)]
    if not mcd.exists():
        check("an app with libc++'s streams compiled in is staged, so libc++'s tables can be read", False, True)
        return
    at = fixture_values("check_libcxx_streams")
    if at is None:
        return
    mo = MachO.from_file(str(mcd))
    binds = {b.address: b.symbol for b in mo.binds()}
    defined: dict[str, int] = {}
    for s in mo.symbols:
        if not s.is_undefined and s.name:
            defined.setdefault(s.name, s.value)

    def word(at: int) -> int:
        d = mo.read(at, 4)
        return struct.unpack("<I", d)[0] if d and len(d) == 4 else 0

    def signed(at: int) -> int:
        v = word(at)
        return v - (1 << 32) if v >= (1 << 31) else v

    # Every place in the image that holds the address of a type_info. Each is a
    # vtable's type_info slot: the two words before it are the offsets and the
    # word after it is the address point.
    data = {}
    for seg in mo.segments:
        for sec in seg.sections:
            if sec.size and sec.offset and "__DATA" in sec.full_name:
                data[sec.addr] = mo.section_data(sec)

    def slots_holding(ti: int) -> list[int]:
        out = []
        for base, blob in data.items():
            for off in range(0, len(blob) - 3, 4):
                if struct.unpack_from("<I", blob, off)[0] == ti:
                    out.append(base + off)
        return sorted(out)

    # ---- the fourteen virtuals of basic_streambuf<char>
    member = "NSt3__115basic_streambufIcNS_11char_traitsIcEEE"
    order = ["D1Ev", "D0Ev", "5imbueERKNS_6localeE", "6setbufEPci",
             "7seekoffExNS_8ios_base7seekdirEj",
             "7seekposENS_4fposI11__mbstate_tEEj", "4syncEv", "9showmanycEv",
             "6xsgetnEPci", "9underflowEv", "5uflowEv", "9pbackfailEi",
             "6xsputnEPKci", "8overflowEi"]

    def inherited(ti_name: str, label: str) -> dict[int, str]:
        """Which of the fourteen slots of this class's table are still libc++'s."""
        ti = defined.get(ti_name, 0)
        if not ti:
            check(f"{label}'s type_info is defined in the image", False, True)
            return {}
        found: dict[int, str] = {}
        for at in slots_holding(ti):
            point = at + 4
            here = {}
            for i in range(14):
                sym = binds.get(point + i * 4, "")
                if sym.startswith("__ZN") and member in sym:
                    here[i] = sym[sym.index(member) + len(member):]
            if len(here) > len(found):
                found = here
        return found

    buf = inherited("__ZTINSt3__115basic_stringbufIcNS_11char_traitsIcEENS_9allocatorIcEEEE",
                    "the app's own stringbuf")
    realm = inherited("__ZTIN5realm4util4File9StreambufE", "Realm's File::Streambuf")
    check("the slots the app's own stringbuf inherits name libc++'s members in "
          "<streambuf>'s declared order",
          sorted(buf.items()), sorted((i, order[i]) for i in buf))
    check("...and so do the ones Realm's File::Streambuf inherits",
          sorted(realm.items()), sorted((i, order[i]) for i in realm))
    # What the two together leave unnamed: the destructors, which every class
    # has its own of and which the Itanium ABI puts at the front, and the two
    # members both classes override. Of those two, seekpos can only be 5 --
    # Realm's table names seekoff at 4 and the stringbuf's names sync at 6 --
    # and overflow can only be 13, because 12 is xsputn and the table is
    # fourteen slots long.
    named = set(buf) | set(realm)
    check("between them the two tables leave only the destructors and the two "
          "members both classes override",
          sorted(set(range(14)) - named), [0, 1, 5, 13])
    check("...and the free slot between seekoff and sync is the one seekpos "
          "has to take", [4 in named, 5 in named, 6 in named],
          [True, False, True])
    # And the slots the shims dispatch through, which are the numbers above.
    for name, want in (("kSlotSync", 6), ("kSlotUnderflow", 9),
                       ("kSlotUflow", 10), ("kSlotXsputn", 12),
                       ("kSlotOverflow", 13)):
        m = re.search(rf"\b{name} = (\d+)", source)
        check(f"the shim's {name} is the slot the tables put {order[want]} in",
              int(m.group(1)) if m else None, want)

    # ---- the virtual-base offsets, out of the stream tables' own first words
    def shapes(ti_name: str) -> list[tuple[int, int]]:
        ti = defined.get(ti_name, 0)
        return sorted({(signed(at - 8), signed(at - 4)) for at in slots_holding(ti)}) \
            if ti else []

    check("a libc++ ostringstream puts basic_ios 56 bytes in, and its virtual "
          "base looks back at the whole object from there",
          shapes("__ZTINSt3__119basic_ostringstreamIcNS_11char_traitsIcEENS_9allocatorIcEEEE"),
          [(-56, -56), (56, 0)])
    check("a stringstream puts it at 64, with the ostream half eight bytes in "
          "and 56 of its own",
          shapes("__ZTINSt3__118basic_stringstreamIcNS_11char_traitsIcEENS_9allocatorIcEEEE"),
          [(-64, -64), (56, -8), (64, 0)])

    # ---- the field offsets, decoded from the instructions the source names
    #
    # Thumb's three encodings for a load or store at a constant offset. T1 is
    # `0110 1iiiii nnn ddd` for a word and `0111 1iiiii nnn ddd` for a byte,
    # the immediate scaled by four and by one; the SP-relative form is
    # `1001 0ddd iiiiiiii`, scaled by four; and the 32-bit form carries a
    # twelve-bit immediate in its second halfword.
    def halfword(at: int) -> int:
        d = mo.read(at, 2)
        return struct.unpack("<H", d)[0] if d and len(d) == 2 else 0

    def offset(at: int) -> int | None:
        h = halfword(at)
        if (h >> 11) == 0b01101:                      # ldr rd, [rn, #imm]
            return ((h >> 6) & 0x1F) * 4
        if (h >> 11) == 0b01111:                      # ldrb rd, [rn, #imm]
            return (h >> 6) & 0x1F
        if (h >> 11) in (0b10010, 0b10011):           # str/ldr rd, [sp, #imm]
            return (h & 0xFF) * 4
        if (h >> 11) == 0b10101:                      # add rd, sp, #imm
            return (h & 0xFF) * 4
        if (h >> 11) == 0b00110:                      # adds rd, #imm
            return h & 0xFF
        if h in (0xF8D2, 0xF890, 0xF8C0):             # the .w forms
            return halfword(at + 2) & 0xFFF
        return None

    def constant(name: str) -> int | None:
        m = re.search(rf"\b{name} = (0x[0-9a-fA-F]+|\d+)", source)
        return int(m.group(1), 0) if m else None

    # basic_stringbuf::underflow, which is the whole streambuf layout in one
    # function: pptr, egptr and gptr, and __mode_ as a byte.
    check("basic_stringbuf::underflow reads pptr where the shims write it",
          offset(at["underflow_pptr"]), constant("kSbPptr"))
    check("...and egptr", offset(at["underflow_egptr"]), constant("kSbEgptr"))
    check("...and gptr", offset(at["underflow_gptr"]), constant("kSbGptr"))
    # __put_character_sequence, which is the whole ios_base layout in one.
    check("__put_character_sequence reads the fill character where the shims "
          "write it", offset(at["put_fill"]), constant("kIosFill"))
    check("...and the format flags", offset(at["put_flags"]), constant("kIosFlags"))
    check("...and the streambuf", offset(at["put_rdbuf"]), constant("kIosRdbuf"))
    check("...and the stream state", offset(at["put_state"]), constant("kIosState"))
    # And the two constants that make the padding come out right, which the
    # same function tests against: adjustfield, and left inside it.
    # The same function's `and r0, r5, #0xb0` and `cmp r0, #0x20`: adjustfield,
    # and left inside it. Not a load, so the immediate is read straight out of
    # the two encodings -- the 32-bit AND's second halfword, whose top bits are
    # zero here so the modified immediate is the byte itself, and the 16-bit
    # CMP's imm8.
    check("...against libc++'s adjustfield and the left inside it, which is "
          "the numbering the shims' own flag constants use",
          [halfword(at["put_and"]), halfword(at["put_and"] + 2), halfword(at["put_cmp"]) & 0xFF],
          [0xF005, 0x00B0, constant("kFmtLeft")])

    # basic_ios's own two members, out of the standalone ostream Realm builds:
    # the object at sp+0x1c, its basic_ios four bytes in, and __tie_ and
    # __fill_ written straight after ios_base::init returns.
    ostream_at = offset(at["ostream_at"])
    ios_at = ostream_at + offset(at["ios_in_ostream"])
    check("a standalone basic_ostream keeps its basic_ios four bytes in, which "
          "is the offset the vtable this side builds carries",
          [ios_at - ostream_at,
           bool(re.search(r"\n        4, 0, static_cast<int32_t>\(ti_cxx_ostream\),",
                          whole))],
          [4, True])
    check("__tie_ and __fill_ are written at 72 and 76 into that basic_ios",
          [offset(at["tie"]) - ios_at, offset(at["fill"]) - ios_at],
          [constant("kIosTie"), constant("kIosFill")])
    check("...so basic_ios is 80 bytes, which is what the shims bound their "
          "writes by", constant("kIosSize"), offset(at["fill"]) - ios_at + 4)

    # The pos_type both seek virtuals return: the failure path of the app's own
    # seekoff zeroes 128 bytes and then writes -1 into the two words at 128.
    check("a libc++ pos_type carries its offset 128 bytes in, behind a Darwin "
          "mbstate_t", [offset(at["pos_off"]), offset(at["pos_off_high"])],
          [constant("kPosOff"), constant("kPosOff") + 4])
    check("...so the whole of one is 136 bytes", constant("kPosSize"),
          constant("kPosOff") + 8)

    # The facet a stream reaches on its first insertion, and the slot it calls.
    # The measurement is only that slot seven is called with one character and
    # its answer used as one; naming it do_widen is this side's reading of
    # <locale>, and answering it with the identity is the C locale's own.
    check("the guest calls the seventh slot of the ctype facet, with a space",
          [offset(at["widen_slot"]), halfword(at["widen_space"]) & 0xFF], [0x1C, 0x20])
    # Named twice in the file, apart from its row in kLibcEntry: once as the
    # seventh entry of the facet table the bind loop mints, and once as the
    # arm that answers it.
    check("...and this side's facet table puts do_widen there, and a shim "
          "answers it",
          whole.count('"__ZNKSt3__15ctypeIcE8do_widenEc"')
          - whole.count('{"__ZNKSt3__15ctypeIcE8do_widenEc", '), 2)


@tier("anywhere")
def check_the_way_to_the_guest_links_is_the_hosts() -> None:
    """/tmp is answered by the Mac when the guest's links live under it.

    A guest that makes its directories a prefix at a time starts at /tmp.
    Answered from the simulator's iOS root, which carries none, the first mkdir
    fails, a logger that reports it fails the same way, and the recursion runs
    through every call slice.
    """
    print("\nthe way to the guest's links is the host's")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    # The iOS root's half of guestSystemPath, which is where the process's own
    # paths are told apart; the other half folds paths through the home.
    sp = libc[libc.index("static bool systemRootPath(const std::string& path, std::string* out) {"):]
    sp = sp[:sp.index("\n}\n")]
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    header = read_source("core/include/ios32/libc_bridge.h")
    check("guestSystemPath counts the link directory as the process's own",
          ("guestLinkDirectory()" in sp,
           sp.index("guestLinkDirectory()") < sp.index("for (const std::string& o : own)"),
           "return guestLinkRoot().fileSystemRepresentation;" in bridge,
           "std::string guestLinkDirectory();" in header),
          (True, True, True, True))


@tier("anywhere")
def check_a_pixel_buffer_the_guest_made_is_locked() -> None:
    """CVPixelBufferLockBaseAddress answers a buffer the guest made itself.

    A recorder makes a pixel buffer with CVPixelBufferCreate, locks it, and
    appends it to its movie only when the lock answers zero. The lock knew only
    the camera's frames, so it failed for every one of the recorder's, no
    frame was appended, the movie was empty, and the game's "watch your play"
    button had nothing to show.
    """
    print("\na pixel buffer the guest made is locked")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    i = libc.index("    auto pixbuf = [&]() -> CVPixelBufferRef {")
    fn = libc[i:libc.index("    };", i)]
    check("a pixel buffer word is the camera's frame or an object of the handle table",
          ("if (void* cam = objc.cameraPixelBuffer(word)) return (CVPixelBufferRef)cam;" in fn,
           "void* made = word ? objc.tokenFor(word, &an_object) : nullptr;" in fn,
           "CFGetTypeID((CFTypeRef)made) == CVPixelBufferGetTypeID()" in fn),
          (True, True, True))
    j = libc.index('    if (sym == "_CVPixelBufferLockBaseAddress") {')
    lock = libc[j:libc.index("        ++pixel_copies_;", j)]
    check("the guest's own buffer is locked the way it asked, the camera's read-only",
          ("const bool writable = !(flags & kCVPixelBufferLock_ReadOnly) &&" in lock,
           "!objc.cameraPixelBuffer(word);" in lock,
           "pb, lock_writable ? 0 : kCVPixelBufferLock_ReadOnly)" in lock),
          (True, True, True))
    check("...and what a texture drew into it is committed before it is copied",
          "if (pb && !nested) ios32::cachePixelBufferWillBeRead(pb);" in lock, True)
    k = libc.index('    if (sym == "_CVPixelBufferUnlockBaseAddress") {')
    unlock = libc[k:libc.index("        ret32(cpu, kCVReturnSuccess);", k)]
    check("the outer unlock of a write lock puts the copy back into the buffer",
          ("pixel_mirrored_ == pb && pixel_lock_depth_ == 1 && pixel_writable_ &&" in unlock,
           "!(flags & kCVPixelBufferLock_ReadOnly)" in unlock,
           "memcpy(base, host(pixel_mirror_ + pixel_planes_[i]), n);" in unlock),
          (True, True, True))
    check("...and unlocks with the flags it locked with",
          ("pixel_mirrored_ == pb && pixel_writable_ ? 0 : kCVPixelBufferLock_ReadOnly;" in unlock,
           "CVPixelBufferUnlockBaseAddress(pb, held);" in unlock),
          (True, True))


def _camera_frames() -> tuple[str, dict[str, str]]:
    """What `m32run --camera-frames` said, by question: (what went wrong, answers)."""
    if not PRIMARY_IMAGE.exists():
        return f"{PRIMARY_IMAGE.name} is missing", {}
    env = {k: v for k, v in os.environ.items() if not k.startswith("IOS32_")}
    with tempfile.TemporaryDirectory() as tmp:
        env["TMPDIR"] = tmp
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--camera-frames", "--classes", "0"],
                           capture_output=True, text=True, timeout=300, env=env)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = dict(re.findall(r"^  ([^\t\n]+)\t(.*)$", out, re.M))
    return ("" if r.returncode == 0 else f"m32run exited {r.returncode}: {r.stderr[-2000:]}"), said


# What a frame of each format answers. The pixels are one in the grey field and one in the moving
# band: BGRA as drawn, and in 4:2:0 the luma there and the chroma of its two by two block, by
# BT.601 in video range (16-235) and in full range.
_CAMERA_PLANES = {"planar, planes": "1, 2", "plane 0": "640x480", "plane 1": "320x240"}
_CAMERA_FRAME = {
    "BGRA": {"format": "BGRA", "planar, planes": "0, 0", "bytes per row covers a row": "yes",
             "pixel 100,200 BGRA": "64 100 128 255", "pixel 100,band BGRA": "240 100 48 255"},
    "420v": {"format": "420v", **_CAMERA_PLANES,
             "pixel 100,200 Y Cb Cr": "106 108 142", "pixel 100,band Y Cb Cr": "102 197 95"},
    "420f": {"format": "420f", **_CAMERA_PLANES,
             "pixel 100,200 Y Cb Cr": "104 105 145", "pixel 100,band Y Cb Cr": "100 206 90"},
}
_CAMERA_FRAME["none"] = _CAMERA_FRAME["420v"]


@tier("local")
def check_a_camera_frame_answers_what_its_delegate_asks() -> None:
    """A camera's frame answers what its delegate asks of it, in the format it asked for.

    The frame reaches the guest as two tokens the ObjC bridge keeps for the frame in flight -- guest
    cells, not handles -- and a call answered from the generated table resolves its argument
    through the handle table, where neither is a token at all: the call was refused, said once as
    "_CVPixelBufferGetPixelFormatType was handed 0x... which is not a token this side ever gave
    out", and answered with nought. A crawl's game read its frame's format as nought inside
    -captureOutput:didOutputSampleBuffer:fromConnection: and died touching 0. The hand-written arms
    for the frame (width, height, planes, rows, the lock and its base addresses) had no arm for
    the format; nor for the extended pixels, for the retain and release a delegate keeps the
    buffer past its callback with -- CVPixelBufferRetain answered nought for the buffer it was to
    keep -- or for the sample buffer's format description, which is how a delegate reads the
    frame's size and format without the pixel buffer. Each is answered by hand now, and a retain
    and a release of the frame's token are counted on the frame, as CFRetain and CFRelease are.

    And the frame is in the format the guest asked its AVCaptureVideoDataOutput for. The stand-in
    camera made every frame 32BGRA, a guest that asked for 4:2:0 read rows of four bytes as a
    luma plane, and one that asked for none was given BGRA where an iPhone's output makes its own
    bi-planar video-range frames. It makes what -setVideoSettings: names now where an iPhone makes
    that -- 32BGRA, '420v' and '420f' -- and '420v' for no settings, an empty dictionary, or a
    format an iPhone does not make.

    m32run --camera-frames draws the stand-in's frame for each ask and hands it over as a delegate
    is handed one -- the two tokens and the delivery's reference, with no delegate to call -- and
    asks each question by name of the hand-written bridges and then of the generated table, as
    dispatch does, listing what the generated table refused.
    """
    print("\na camera frame answers what its delegate asks of it")
    error, said = _camera_frames()
    check("m32run --camera-frames runs", error, "")
    check("the stand-in makes what the settings ask where an iPhone makes it, and '420v' for none",
          [said.get(f"asked {a}") for a in ("nothing", "an empty dictionary", "BGRA", "420v", "420f",
                                            "2vuy", "a string", "before any settings")],
          ["420v", "420v", "BGRA", "420v", "420f", "420v", "420v", "420v"])
    common = {
        "image buffer is the frame's": "yes",
        "size": "640x480",
        "data size covers the rows": "yes",
        "extended pixels": "0 0 0 0",
        "lock": "0",
        "unlock": "0",
        "CVPixelBufferRetain answers it, holds the frame past the delivery, "
        "and CVPixelBufferRelease lets it go": "yes, 640, 0",
        "CVBufferRetain answers it, holds the frame past the delivery, "
        "and CVBufferRelease lets it go": "yes, 480, 0",
        "the next frame's description is the same handle": "yes",
        "refused": "none",
        "unanswered": "none",
    }
    for asked, frame in _CAMERA_FRAME.items():
        want = {**common, **frame,
                "description": f"a handle, {frame['format']}, 640x480"}
        check(f"settings asking {asked}: the frame answers each question asked, none refused",
              {q: said.get(f"{asked} {q}") for q in want}, want)
    check("a pixel buffer the guest made answers the same, its retain and release counted natively",
          (said.get("own made"), said.get("own format, size"),
           said.get("own CVPixelBufferRetain answers it and counts, CVPixelBufferRelease gives it back"),
           said.get("own refused")),
          ("yes", "BGRA, 64x48", "yes, 1, 0", "none"))
    check("...and a word that is no token is answered with nothing, and touches nothing",
          (said.get("word format, retain"), said.get("word released")), ("0, 0", "yes"))

    libc = read_source("core/src/bridge/libc_bridge.mm")
    table = libc[libc.index("constexpr LibcEntry kLibcEntry[] = {"):]
    table = dict(re.findall(r'\{"([^"]+)",\s*(\d+)\}', table[:table.index("\n};")]))
    answered = ("_CVPixelBufferGetPixelFormatType", "_CVPixelBufferGetExtendedPixels",
                "_CVPixelBufferRetain", "_CVPixelBufferRelease", "_CVBufferRetain",
                "_CVBufferRelease", "_CMSampleBufferGetFormatDescription")
    check("each is answered by hand, where the frame's tokens are known",
          [table.get(s) for s in answered], ["308"] * 6 + ["309"])
    generated = read_source("core/src/bridge/generated_bridges.mm")
    refused = (ROOT / "docs/generated_bridges_refused.txt").read_text()
    hand = refused[refused.index("already answered by a hand-written bridge"):]
    hand = hand[:hand.index("\n---")]
    check("...out of the generated table, and listed as hand-written",
          ([s for s in answered if f'"{s}"' in generated],
           [s for s in answered if f"    {s}\n" not in hand]), ([], []))
    send = read_source("core/src/bridge/objc_bridge/msgsend_body_3.mm")
    arm = send[send.index('strcmp(sel_name, "setVideoSettings:") == 0'):]
    arm = arm[:arm.index("\n        }\n")]
    check("the guest's -setVideoSettings: is heard, and travels on to the output",
          ('objc_getClass("AVCaptureVideoDataOutput")' in arm, "noteCameraSettings(" in arm,
           "returnToGuest" in arm, "result.handled" in arm,
           '"setVideoSettings:",' in read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")),
          (True, True, False, False, True))


@tier("anywhere")
def check_a_shared_range_is_whole_host_pages() -> None:
    """vm_remap with copy FALSE shares host pages, and vm_allocate makes room.

    The guest's pages are 4 KiB, a phone's 16 KiB, and only whole host pages
    can be one memory at two addresses. A ring buffer allocates twice its
    length, gives the upper half back and remaps the lower half there; that
    upper half has to start on a host page, so a span of whole host pages is
    placed on one. And a range given back stops being the other's view, so
    that what is handed out there next is nobody's mirror.
    """
    print("\na shared range is whole host pages")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("vm_allocate puts a span of whole host pages on a host page",
          ("const uint32_t host_page = static_cast<uint32_t>(memory.hostPageSize());" in libc,
           "if (!at && !mask && host_page > GuestMappings::kPageSize && size >= host_page &&"
           in libc,
           "    mask = host_page - 1;" in libc),
          (True, True, True))
    memory = read_source("core/src/guest_memory.cpp")
    i = memory.index("bool GuestMemory::sharePages(uint32_t at, uint32_t from, uint32_t size) {")
    share = memory[i:memory.index("\n}\n", memory.index("bool GuestMemory::shareHostPages(", i))]
    check("the host remaps whole host pages, copy FALSE, over the target",
          ("if ((at % hp) || (from % hp) || (size % hp)) return false;" in share,
           "VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE" in share,
           "/*copy=*/FALSE" in share),
          (True, True, True))
    j = libc.index("bool GuestMappings::unmap(uint32_t addr, uint32_t length) {")
    unmap = libc[j:libc.index("\n}\n", j)]
    check("...and an unmap gives either side pages of its own again",
          ("if (!shared_.empty()) {" in unmap,
           "memory_->freshPages(static_cast<uint32_t>(f_lo), static_cast<uint32_t>(f_hi - f_lo));"
           in unmap),
          (True, True))
    k = libc.index("bool GuestMappings::share(uint32_t at, uint32_t from, uint32_t length) {")
    rec = libc[k:libc.index("\n}\n", k)]
    check("...which knows both because share() records both",
          ("shared_.push_back(Span{at, length});" in rec,
           "shared_.push_back(Span{from, length});" in rec),
          (True, True))


@tier("anywhere")
def check_a_worker_waiting_for_ever_is_kept_waiting() -> None:
    """select and poll asked to wait for ever are kept to it off the main thread.

    The socket bound -- five seconds, then "nothing ready" -- is for the main
    thread, whose wait would be taken from the frame. A worker asking to wait
    for ever is woken on a device by a descriptor or not at all; answered with
    nothing ready, one shared worker popped its queue anyway and took up an
    entry whose owner had been freed, which a device never reached. Now the
    wait is made again until something is ready or the session ends (EINTR).
    """
    print("\na worker waiting for ever is kept waiting")
    socks = read_source("core/src/bridge/libc_bridge/call_sysctl_sockets.mm")
    fn = socks[socks.index("auto waitForEver = [&](bool forever,"):]
    fn = fn[:fn.index("\n    };\n")]
    check("off the main thread a wait for ever is made again until something happens",
          ("if (!forever || pthread_main_np()) return waitAsking(ask, limit);" in fn,
           "if (got != 0) return got;" in fn,
           "if (objc.isShutDown()) {" in fn, "errno = EINTR;" in fn),
          (True, True, True, True))
    poll = read_source("core/src/bridge/libc_bridge/call_poll_notify_asl.mm")
    check("...for poll's negative timeout and select's missing timeval",
          ("waitForEver(timeout < 0, [&](int ms) { return ::poll(fds.data(), count, ms); }, limit)" in poll,
           "ready = waitForEver(\n                !tp," in poll),
          (True, True))


@tier("anywhere")
def check_the_net_watch_names_who_the_guest_asks_for() -> None:
    """IOS32_NETWATCH logs each resolver question and each connect's peer with its answer.

    A guest that waits minutes on a server that is gone logs nothing while it
    waits, and no line anywhere says which host. Under the switch getaddrinfo,
    gethostbyname and connect each say who was asked for and what came of it,
    once per distinct question and answer; without it nothing is read or said,
    and with it the answers are the same.
    """
    print("\nthe net watch names who the guest asks for")
    src = read_source("core/src/bridge/libc_bridge.mm")
    on = src[src.index("bool netWatchOn() {"):]
    on = on[:on.index("\n}\n")]
    check("the switch is read once, and 0 is off",
          ('getenv("IOS32_NETWATCH")' in on, "static const bool on" in on,
           'strcmp(v, "0") != 0' in on), (True, True, True))
    say = src[src.index("void netWatchSay("):]
    say = say[:say.index("\n}\n")]
    check("a line is said once per call, peer and answer, under a lock and a ceiling",
          ('if (!said.insert(std::string(call) + "\\x1f" + who + "\\x1f" + answer).second) return;'
           in say, "std::lock_guard<std::mutex> lock(guard);" in say,
           "if (said.size() >= kNetWatchLines) return;" in say,
           'NSLog(@"ios32: net: %s %@ -> %s (%.1f s)", call,' in say), (True,) * 4)
    i = src.index('if (sym == "_connect") {')
    fn = src[i:src.index('if (sym == "_bind") {', i)]
    after = fn[fn.index("auto answered = [&](int e) {"):]
    check("every answer connect gives after its address is read goes through the watch",
          ('netWatchSay("connect", netPeer(reinterpret_cast<struct sockaddr*>(&ss)),' in after,
           "return fail(" in after[after.index("};"):], "ret32(cpu, 0);" in after[after.index("};"):],
           after.count("return answered("),
           "if (e) return fail(e);\n            ret32(cpu, 0);\n            return true;" in after),
          (True, False, False, 7, True))
    i = src.index('if (sym == "_getaddrinfo") {')
    fn = src[i:src.index('if (sym == "_freeaddrinfo") {', i)]
    check("getaddrinfo says the node, the service and the resolver's answer, after the call",
          (-1 < fn.find("objc.regainGuestTurn(lent);") < fn.find('netWatchSay("getaddrinfo",'),
           "answer = std::string(::gai_strerror(rc))" in fn,
           "netPeer(it->ai_addr)" in fn,
           fn.find('netWatchSay("getaddrinfo",') < fn.find("if (rc != 0 || !head) {")),
          (True, True, True, True))
    i = src.index('if (sym == "_gethostbyname" || sym == "_gethostbyname2" ||')
    check("...and the older resolver its name",
          'netWatchSay("gethostbyname", name,' in src[i:i + 4000], True)
    check("nothing is built for a line when the switch is off",
          src.count("if (netWatchOn()) {"), 3)
    doc = (ROOT / "docs/debugging.md").read_text()
    check("the switch is documented beside the errno watch",
          (-1 < doc.find("- `IOS32_ERRNOWATCH=1`") < doc.find("- `IOS32_NETWATCH=1`"),
           "`ios32: net: ...`" in doc), (True, True))


# The driver the dyld arm is run under; see check_dyld_answers_an_images_version_min.
_DYLD_VERSIONS_DRIVER = r"""
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

// What the arm reaches for outside itself: guest memory as one region, its
// arguments, the Info.plist's SDK the launcher read, and the log, counted.
static int g_said = 0;
#define NSLog(...) (++g_said)
struct Memory {
    uint32_t base = 0x10000;
    std::vector<uint8_t> bytes = std::vector<uint8_t>(0x1000, 0);
    uint32_t regionEnd(uint32_t a) const {
        return a >= base && a < base + bytes.size() ? base + static_cast<uint32_t>(bytes.size()) : 0;
    }
    template <class T> T read(uint32_t a) const {
        T v;
        memcpy(&v, &bytes[a - base], sizeof v);
        return v;
    }
    void put(uint32_t a, std::vector<uint32_t> words) {
        memcpy(&bytes[a - base], words.data(), words.size() * 4);
    }
};
static double g_told = 0;
static double guestLinkedSdkTold() { return g_told; }
struct Args {
    std::vector<uint32_t> v;
    size_t i = 0;
    uint32_t next() { return i < v.size() ? v[i++] : 0; }
};

static bool linked_sdk_said_ = false;
static uint32_t ask(const std::string& sym, Memory& memory, uint32_t main_header,
                    std::vector<uint32_t> args = {}) {
    Args a{args};
    int cpu = 0;
    uint32_t r0 = 0xDEADDEADu;
    auto ret32 = [&](int, uint32_t v) { r0 = v; };
    auto machHeader = [&] { return main_header; };
    auto arm = [&]() -> bool {
//@@ARM@@
        return false;
    };
    if (!arm()) return 0xBAD0BAD0u;
    (void)cpu;
    return r0;
}

static void both(const char* label, Memory& m, uint32_t main_header, uint32_t hdr) {
    printf("%s: 0x%08x 0x%08x\n", label, ask("_dyld_get_sdk_version", m, main_header, {hdr}),
           ask("_dyld_get_min_os_version", m, main_header, {hdr}));
}
static void program(const char* label, Memory& m, uint32_t main_header) {
    printf("%s: 0x%08x 0x%08x\n", label, ask("_dyld_get_program_sdk_version", m, main_header),
           ask("_dyld_get_program_min_os_version", m, main_header));
}
// A 32-bit header and its commands, each a list of words whose second is its size.
static void header(Memory& m, uint32_t at, uint32_t magic, std::vector<std::vector<uint32_t>> cmds) {
    uint32_t size = 0;
    for (auto& c : cmds) size += static_cast<uint32_t>(c.size()) * 4;
    m.put(at, {magic, 12, 9, 2, static_cast<uint32_t>(cmds.size()), size, 0});
    uint32_t to = at + 28;
    for (auto& c : cmds) {
        m.put(to, c);
        to += static_cast<uint32_t>(c.size()) * 4;
    }
}

int main() {
    Memory m;
    const std::vector<uint32_t> uuid = {0x1b, 24, 1, 2, 3, 4};
    const uint32_t exe = 0x10000, with = 0x10100, without = 0x10200, nought = 0x10300,
                   other = 0x10400, past = 0x11000 - 36, bare = 0x10500;
    header(m, exe, 0xFEEDFACEu, {uuid, {0x25, 16, 0x00090000, 0x00090100}});
    header(m, with, 0xFEEDFACEu, {uuid, {0x25, 16, 0x00040301, 0x00060100}});
    header(m, without, 0xFEEDFACEu, {uuid});
    header(m, nought, 0xFEEDFACEu, {{0x25, 16, 0x00030000, 0}});
    header(m, other, 0xFEEDFACFu, {{0x25, 16, 0x00040301, 0x00060100}});
    header(m, past, 0xFEEDFACEu, {{0x1b, 8}});
    m.put(past + 16, {2});
    header(m, bare, 0xFEEDFACEu, {uuid});
    // Another image's, with the executable's Info.plist SDK told.
    g_told = 7.0;
    both("a header with the command", m, exe, with);
    both("a header without one", m, exe, without);
    both("one whose sdk is nought", m, exe, nought);
    both("a 64-bit header", m, exe, other);
    both("commands past what is mapped", m, exe, past);
    both("no header at all", m, exe, 0);
    both("an address nothing is mapped at", m, exe, 0x40000);
    // The executable with the command: its own fields whatever the
    // Info.plist says, the same through its header, and a difference said
    // once.
    g_said = 0;
    g_told = 0;
    program("the program's with the command, no DTPlatformVersion", m, exe);
    g_told = 9.1;
    program("...DTPlatformVersion 9.1", m, exe);
    g_told = 4.3;
    program("...DTPlatformVersion 4.3", m, exe);
    program("...asked again", m, exe);
    both("...its header", m, exe, exe);
    printf("...the difference said: %d\n", g_said);
    // The executable without it: the Info.plist's SDK, and a minimum of 0.
    g_said = 0;
    for (double told : {10.3, 4.3, 3.0, 0.0}) {
        g_told = told;
        char label[64];
        snprintf(label, sizeof label, "the program's without it, DTPlatformVersion %g", told);
        program(label, m, bare);
    }
    g_told = 6.1;
    both("...its header, DTPlatformVersion 6.1", m, bare, bare);
    printf("...said: %d\n", g_said);
    // A name of its kin the arm does not answer.
    printf("another name: 0x%08x\n", ask("_dyld_get_image_slide", m, exe, {exe}));
    return 0;
}
"""


@tier("mac")
def check_dyld_answers_an_images_version_min() -> None:
    """dyld_get_program_sdk_version and its three kin answer an image's LC_VERSION_MIN_IPHONEOS.

    libdyld's since iOS 6 and in no public header, they are what UIKit asks
    to choose between an old behaviour and a new one, and a guest's code, or a
    library it links, asks them the same way, by import or through dlsym.
    They had no bridge: the import was refused and the guest call that made
    it ended there. They are answered from the header in guest memory -- the
    executable's, or the one the guest hands over -- packed 0xXXXXYYZZ: the
    command's version for the minimum and its sdk for the SDK. An image with
    no such command, or whose sdk is nought, has a minimum of 0, as dyld
    answered; the executable's SDK is then its Info.plist's
    DTPlatformVersion as the launcher read it (guestLinkedSdkTold), the
    bridge's one link SDK, and another image's 0. A header that is not a
    32-bit Mach-O one, or whose commands run past what is mapped, is 0. Where
    the executable's command and its Info.plist differ, the command is
    answered and the difference said once.

    The arm is cut out of the libc bridge as it stands and run, on this Mac,
    against a guest memory of one region and headers made in it; the rows
    that send the four names to its case, and so dlsym to their traps, are
    read. m32run --dyld-versions asks the same through the traps
    (check_dyld_answers_through_its_traps).
    """
    print("\ndyld answers an image's version min")
    src = read_source("core/src/bridge/libc_bridge/call_mach_dyld_osatomic.mm")
    head = '    if (sym == "_dyld_get_program_sdk_version" || sym == "_dyld_get_program_min_os_version" ||'
    at = src.find(head)
    arm = src[at:src.index("\n        return true;\n    }\n", at) + len("\n        return true;\n    }\n")] \
        if at >= 0 else ""
    check("the arm is where the cut looks for it", bool(arm), True)
    if not arm:
        return
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "dyld.mm"
        program.write_text(_DYLD_VERSIONS_DRIVER.replace("//@@ARM@@", arm))
        exe = Path(tmp) / "dyld"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-x", "objective-c++", "-Wall",
                                "-o", str(exe), str(program)], capture_output=True, text=True,
                               timeout=300)
        check("the arm builds on its own", built.returncode == 0 or built.stderr[-2000:], True)
        if built.returncode != 0:
            return
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
    said = dict(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
    check("an image's SDK and minimum are its LC_VERSION_MIN_IPHONEOS's sdk and version",
          said.get("a header with the command"), "0x00060100 0x00040301")
    check("...0 and 0 without one, whatever the executable's Info.plist says; a minimum alone "
          "where its sdk is nought; 0 for what is no 32-bit header, runs past what is mapped, "
          "is null or is not mapped",
          [said.get(k) for k in ("a header without one", "one whose sdk is nought", "a 64-bit header",
                                 "commands past what is mapped", "no header at all",
                                 "an address nothing is mapped at")],
          ["0x00000000 0x00000000", "0x00000000 0x00030000"] + ["0x00000000 0x00000000"] * 4)
    check("the program's are its command's whatever its Info.plist says, the same through its "
          "header, and a difference is said once",
          [said.get(k) for k in ("the program's with the command, no DTPlatformVersion",
                                 "...DTPlatformVersion 9.1", "...DTPlatformVersion 4.3",
                                 "...asked again", "...its header",
                                 "...the difference said")],
          ["0x00090100 0x00090000"] * 5 + ["1"])
    check("...and without the command its SDK is the one its Info.plist names, its "
          "minimum 0, through its header too, and nothing is said",
          [said.get(k) for k in ("the program's without it, DTPlatformVersion 10.3",
                                 "the program's without it, DTPlatformVersion 4.3",
                                 "the program's without it, DTPlatformVersion 3",
                                 "the program's without it, DTPlatformVersion 0",
                                 "...its header, DTPlatformVersion 6.1", "...said")],
          ["0x000a0300 0x00000000", "0x00040300 0x00000000", "0x00030000 0x00000000",
           "0x00000000 0x00000000", "0x00060100 0x00000000", "0"])
    check("...and the arm answers these four names and no other",
          said.get("another name"), "0xbad0bad0")
    table = read_source("core/src/bridge/libc_bridge/entry_table.mm")
    case = src[:at].rfind("    case ")
    check("each name enters the chain at the arm's case, which is how dlsym finds its trap",
          [re.search(r'\{"' + re.escape(n) + r'", (\d+)\}', table).group(1)
           if re.search(r'\{"' + re.escape(n) + r'", (\d+)\}', table) else None
           for n in ("_dyld_get_min_os_version", "_dyld_get_program_min_os_version",
                     "_dyld_get_program_sdk_version", "_dyld_get_sdk_version")],
          [re.match(r"    case (\d+):", src[case:]).group(1)] * 4)


# The guest's zone engine beside this host's libc, in one process: for each zone named, TZ set here
# and tzset, and the same questions asked of both -- tzname (the host's WILDABBR, "   ", read as the
# device's, "WILDABBR"), timezone and daylight; localtime across
# the range a 32-bit time_t holds and either side of every transition; mktime of the wall times
# around each transition, an hour either way (into the hours clocks skipped and read twice), and of
# fields out of range, with tm_isdst -1, 0 and 1. mktime is asked at a 64-bit time_t, the host's.
_ZONE_ENGINE_DRIVER = r"""
#include "ios32/guest_time_zone.h"
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <dirent.h>
#include <sys/stat.h>
using namespace ios32;
static long missed = 0, asked = 0;
static void miss(const std::string& z, const std::string& what) {
    if (missed++ < 20) printf("differs %s: %s\n", z.c_str(), what.c_str());
}
static void walk(const std::string& root, const std::string& rel, std::vector<std::string>* out) {
    DIR* d = opendir((root + "/" + rel).c_str());
    if (!d) return;
    while (dirent* e = readdir(d)) {
        const std::string n = e->d_name;
        if (n[0] == '.' || n[0] == '+' || n == "posixrules" || n == "posix" || n == "right" || n == "Factory" ||
            n.find('.') != std::string::npos) continue;
        const std::string r = rel.empty() ? n : rel + "/" + n;
        struct stat st;
        if (stat((root + "/" + r).c_str(), &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) walk(root, r, out);
        else if (S_ISREG(st.st_mode)) out->push_back(r);
    }
    closedir(d);
}
static std::string said(const struct tm& t) {
    char b[160];
    snprintf(b, sizeof b, "%d-%d-%d %d:%d:%d w%d y%d dst%d off%ld %s", t.tm_year, t.tm_mon, t.tm_mday, t.tm_hour,
             t.tm_min, t.tm_sec, t.tm_wday, t.tm_yday, t.tm_isdst, t.tm_gmtoff, t.tm_zone ? t.tm_zone : "-");
    return b;
}
static std::string said(const tz::Tm& t) {
    char b[160];
    snprintf(b, sizeof b, "%d-%d-%d %d:%d:%d w%d y%d dst%d off%d %s", t.year, t.mon, t.mday, t.hour, t.min, t.sec,
             t.wday, t.yday, t.isdst, t.gmtoff, t.zone.c_str());
    return b;
}
// A name of the host's tzname as iOS 9's libc said it: this Mac's WILDABBR is "   ", the device's
// "WILDABBR" (libc.locale.tzname:GMT), and the engine is to say the device's.
static std::string asTheDeviceSaid(const char* name) {
    return std::string(name) == "   " ? std::string("WILDABBR") : std::string(name);
}
static bool same(const struct tm& h, const tz::Tm& m) {
    return h.tm_year == m.year && h.tm_mon == m.mon && h.tm_mday == m.mday && h.tm_hour == m.hour &&
           h.tm_min == m.min && h.tm_sec == m.sec && h.tm_wday == m.wday && h.tm_yday == m.yday &&
           h.tm_isdst == m.isdst && h.tm_gmtoff == m.gmtoff && std::string(h.tm_zone ? h.tm_zone : "") == m.zone;
}
int main(int argc, char** argv) {
    std::vector<std::string> zones;
    for (int i = 1; i < argc; ++i) {
        if (std::string(argv[i]) == "--all") walk("/usr/share/zoneinfo", "", &zones);
        else zones.push_back(argv[i]);
    }
    for (const std::string& name : zones) {
        setenv("TZ", name.c_str(), 1);
        tzset();
        const tz::Zone z = tz::zoneFor(name);
        const tz::Names n = tz::namesOf(z);
        ++asked;
        const std::string host_std = asTheDeviceSaid(tzname[0]), host_dst = asTheDeviceSaid(tzname[1]);
        if (n.std != host_std || n.dst != host_dst || n.timezone != timezone || n.daylight != daylight)
            miss(name, "tzname " + n.std + "/" + n.dst + " where the host has " + host_std + "/" + host_dst);
        std::vector<int64_t> times;
        for (int64_t t = INT32_MIN; t <= INT32_MAX; t += 23 * 86400 + 4321) times.push_back(t);
        for (int64_t at : z.ats)
            if (at > INT32_MIN + 4000 && at < INT32_MAX - 4000)
                for (int d : {-3601, -1, 0, 1, 3600}) times.push_back(at + d);
        for (int64_t t : times) {
            const time_t ht = static_cast<time_t>(t);
            struct tm h;
            localtime_r(&ht, &h);
            tz::Tm m;
            tz::localsub(z, t, &m);
            ++asked;
            if (!same(h, m)) miss(name, "localtime " + std::to_string(t) + ": " + said(m) + " where the host has " + said(h));
        }
        std::vector<struct tm> walls;
        for (int64_t at : z.ats) {
            if (at < -2145916800LL || at > 2145916800LL) continue;
            for (int d : {-3600, -1, 0, 1800, 3600}) {
                const time_t ht = static_cast<time_t>(at + d);
                struct tm h;
                localtime_r(&ht, &h);
                walls.push_back(h);
                h.tm_hour += 1;
                walls.push_back(h);
                h.tm_hour -= 2;
                walls.push_back(h);
            }
        }
        for (int y = 2; y < 137; y += 9)
            for (int mo = -1; mo < 14; mo += 5) {
                struct tm h = {};
                h.tm_year = y; h.tm_mon = mo; h.tm_mday = (mo * 7) % 33 - 1; h.tm_hour = 25; h.tm_min = -3; h.tm_sec = 61;
                walls.push_back(h);
            }
        for (const struct tm& w : walls)
            for (int isdst : {-1, 0, 1}) {
                struct tm h = w;
                h.tm_isdst = isdst; h.tm_wday = -7; h.tm_yday = -7; h.tm_gmtoff = 12345; h.tm_zone = nullptr;
                tz::Tm m;
                m.year = h.tm_year; m.mon = h.tm_mon; m.mday = h.tm_mday; m.hour = h.tm_hour; m.min = h.tm_min;
                m.sec = h.tm_sec; m.isdst = isdst; m.wday = -7; m.yday = -7; m.gmtoff = 12345;
                const struct tm before = h;
                const time_t ht = mktime(&h);
                const int64_t mt = tz::mktime(z, &m, 64);
                ++asked;
                if (static_cast<int64_t>(ht) != mt || (ht != -1 && !same(h, m)))
                    miss(name, "mktime of " + said(before) + ": " + std::to_string(mt) + " " + said(m) +
                                   " where the host has " + std::to_string(static_cast<long>(ht)) + " " + said(h));
            }
    }
    printf("zones %zu asked %ld differ %ld\n", zones.size(), asked, missed);
    return missed ? 1 : 0;
}
"""


# local: it holds the engine to this Mac's libc, which moves with the macOS release: macOS 27's mktime
# answers 1974 of 3.4 million questions otherwise.
@tier("local")
def check_the_guest_time_zone_is_read_as_this_hosts_libc_reads_it() -> None:
    """The guest's zone engine (core/include/ios32/guest_time_zone.h) answers as the host's own libc does.

    A guest's TZ is the guest's: setenv keeps it in the guest's environment and the process's TZ --
    the launcher's -- is never set, so the zone it names is read and converted in by the engine, not by
    the host's localtime. Both are tzcode, as the device's libc is, and this holds the one to the
    other: every zone in this host's /usr/share/zoneinfo and the POSIX values a guest may set ("JST-9",
    "EST5EDT", a zone with rules of its own, one with summer time and no rules, "<+09>-9", a short name,
    "", a name that is no zone), TZ set in a driver of the check's own and the same questions asked of
    both -- tzname, timezone and daylight; localtime over the whole range of a 32-bit time_t and either
    side of every transition; mktime of the wall times about every transition, into the hour skipped
    and the hour read twice, and of fields out of range, with tm_isdst -1, 0 and 1. The answers at those
    edges are the host libc's, and an iPhone 5 on iOS 9.0.2 gave the same (libc.locale.mktime, held by
    check_the_time_conversions_answer_as_the_device_did): a fixed zone does not hold tm_isdst against
    the time, a zone with transitions and no summer time answers -1 to tm_isdst 1, a skipped time asked
    with -1 is standard time, and the time read twice is whichever the search halving time_t's range
    meets first. mktime is asked at the host's 64-bit time_t; the guest's is the same search over 32
    bits. One name is the device's and not the host's: tzcode's WILDABBR -- tzname[1] of a zone with no
    summer time, both names of TZ="" -- is "WILDABBR" in iOS 9's libc and "   " in this host's, so the
    host's "   " is read as "WILDABBR".
    """
    print("\nthe guest's time zone is read as this host's libc reads it")
    if not Path("/usr/share/zoneinfo/America/New_York").exists():
        check("this host has a time zone database to compare with", False, True)
        return
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        (tmp / "zones.cpp").write_text(_ZONE_ENGINE_DRIVER)
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                                "-I", str(ROOT / "core/include"), str(tmp / "zones.cpp"), "-o", str(tmp / "zones")],
                               capture_output=True, text=True)
        check("the engine compiles alone, with nothing but the standard library", (built.returncode, built.stderr[-2000:]),
              (0, ""))
        if built.returncode != 0:
            return
        values = ["GMT", "UTC", "", "bogus/zone", "Asia/Tokyo/../Tokyo", "JST-9", "EST5EDT", "XYZ5ABC", "AB5",
                  "CET-1CEST,M3.5.0,M10.5.0/3", "<+09>-9", ":Asia/Tokyo", "/usr/share/zoneinfo/America/New_York"]
        for what, argv in (("POSIX values and names a guest may set", values), ("every zone in the database", ["--all"])):
            ran = subprocess.run([str(tmp / "zones"), *argv], capture_output=True, text=True, timeout=600)
            last = ran.stdout.strip().splitlines()[-1] if ran.stdout.strip() else ran.stderr[-500:]
            check(f"{what}: the engine and the host's libc agree", (ran.returncode, last.split(" differ ")[-1]),
                  (0, "0"))
            if ran.returncode != 0:
                print(ran.stdout[-3000:])


# What a file mapped shared is to its mappings, to read and to write: a program of its own, asked on the Mac and as a
# guest. WHERE is the directory its file is made in.
_FILE_MAPPED_SHARED = r"""#ifndef __arm__
#define PAGE 16384
#else
#define PAGE 4096
#endif
typedef unsigned char byte;
typedef long long wide;
extern int printf(const char *, ...), open(const char *, int, ...), close(int), ftruncate(int, wide), unlink(const char *);
extern int munmap(void *, unsigned long), mprotect(void *, unsigned long, int), msync(void *, unsigned long, int);
extern long pread(int, void *, unsigned long, wide), pwrite(int, const void *, unsigned long, wide);
extern void *mmap(void *, unsigned long, int, int, int, wide);
extern void *memset(void *, int, unsigned long);
extern int *__error(void);
extern int pthread_create(void **, const void *, void *(*)(void *), void *), pthread_join(void *, void **);
enum { R = 1, W = 2, SHARED = 1, PRIVATE = 2, FIXED = 0x10, ANON = 0x1000, RDWR = 2, NEW = 0x0602 };
#define GONE ((byte *)-1)
static const char kFile[] = WHERE "/mapped.bin";

// A file of `pages` pages, each full of its own number and one.
static int made(int pages) {
    static byte page[PAGE];
    int fd = open(kFile, NEW, 0644);
    for (int i = 0; i < pages; i++) {
        memset(page, i + 1, PAGE);
        pwrite(fd, page, PAGE, (wide)i * PAGE);
    }
    return fd;
}
static byte *mapped(int fd, int pages, int prot, wide at) { return mmap(0, (unsigned long)pages * PAGE, prot, SHARED, fd, at); }
static int inFile(int fd, wide at) {
    byte b = 0;
    return pread(fd, &b, 1, at) == 1 ? b : -1;
}
static int ends(int fd, int answer) {
    close(fd);
    unlink(kFile);
    return answer;
}
#define BIT(n, what) ((what) ? 1 << (n) : 0)

// Two mappings of one file, and the file itself, whoever writes.
int asked_one_memory(void) {
    int fd = made(2), other = open(kFile, RDWR);
    volatile byte *a = mapped(fd, 2, R | W, 0), *b = mapped(other, 2, R | W, 0);
    close(other);
    int all = BIT(0, a[0] == 1 && b[PAGE] == 2);
    a[5] = 77;
    all |= BIT(1, b[5] == 77) | BIT(2, inFile(fd, 5) == 77);
    b[PAGE + 5] = 78;
    all |= BIT(3, a[PAGE + 5] == 78);
    byte c = 79;
    pwrite(fd, &c, 1, 9);
    all |= BIT(4, a[9] == 79 && b[9] == 79) | BIT(5, a[5] == 77 && b[PAGE + 5] == 78);
    all |= BIT(6, msync((void *)a, 2 * PAGE, 0x10) == 0) | BIT(7, munmap((void *)a, 2 * PAGE) == 0);
    b[6] = 80;
    all |= BIT(8, munmap((void *)b, 2 * PAGE) == 0 && inFile(fd, 6) == 80 && inFile(fd, 5) == 77);
    return ends(fd, all);
}
// Mapped longer than it is, and then made longer.
int asked_grown(void) {
    int fd = made(1);
    volatile byte *a = mapped(fd, 12, R | W, 0);
    ftruncate(fd, 12 * PAGE);
    a[11 * PAGE + 3] = 81;
    byte c = 82;
    pwrite(fd, &c, 1, 10 * PAGE);
    return ends(fd, BIT(0, inFile(fd, 11 * PAGE + 3) == 81) | BIT(1, a[10 * PAGE] == 82) | BIT(2, munmap((void *)a, 12 * PAGE) == 0));
}
// What the descriptor was opened for, and what was asked of the mapping.
int asked_to_write(void) {
    int fd = made(2), only = open(kFile, 0);
    byte *no = mapped(only, 1, R | W, 0);
    int why = no == GONE ? *__error() : 0;
    volatile byte *read = mapped(only, 2, R, 0), *later = mapped(fd, 2, R, 0), *a = mapped(fd, 2, R | W, 0);
    a[1] = 90;
    int all = BIT(0, read[1] == 90 && later[1] == 90);
    all |= BIT(1, mprotect((void *)read, PAGE, R | W) == -1 && *__error() == 13);
    all |= BIT(2, mprotect((void *)later, 2 * PAGE, R | W) == 0);
    later[PAGE + 1] = 91;
    all |= BIT(3, inFile(fd, PAGE + 1) == 91 && read[PAGE + 1] == 91);
    munmap((void *)a, 2 * PAGE), munmap((void *)later, 2 * PAGE), munmap((void *)read, 2 * PAGE);
    close(only);
    return ends(fd, why * 16 + all);
}
// From a page on that is none of the host's.
int asked_from_a_page_on(void) {
    int fd = made(9), all = 0;
    for (int i = 0; i < 9; i++) {
        volatile byte *a = mapped(fd, 1, R | W, i * PAGE);
        if (a[0] == i + 1 && a[PAGE - 1] == i + 1) all++;
        a[2] = 100 + i;
        if (inFile(fd, i * PAGE + 2) == 100 + i) all += 16;
        munmap((void *)a, PAGE);
    }
    volatile byte *b = mapped(fd, 6, R | W, 3 * PAGE);
    b[5 * PAGE + 7] = 99;
    return ends(fd, all + 256 * (b[0] == 4 && b[5 * PAGE] == 9 && inFile(fd, 8 * PAGE + 7) == 99) + 512 * munmap((void *)b, 6 * PAGE));
}
// Given back in parts, and the room taken by others: nothing of theirs is in the file.
int asked_in_parts(void) {
    enum { N = 16, M = 64 };
    int fd = made(N), all = 0;
    volatile byte *a = mapped(fd, N, R | W, 0);
    munmap((void *)(a + PAGE), 2 * PAGE);
    munmap((void *)(a + 5 * PAGE), 5 * PAGE);
    static byte *taken[M];
    for (int i = 0; i < M; i++) {
        taken[i] = mmap(0, PAGE, R | W, PRIVATE | ANON, -1, 0);
        if (taken[i][0] == 0 && taken[i][PAGE - 1] == 0) all++;
        memset(taken[i], 0xEE, PAGE);
    }
    int kept = 0, still = 0;
    for (int i = 0; i < N; i++) {
        if (inFile(fd, i * PAGE) == i + 1 && inFile(fd, i * PAGE + PAGE - 1) == i + 1) kept++;
        if ((i >= 1 && i < 3) || (i >= 5 && i < 10)) continue;
        if (a[i * PAGE] != i + 1) continue;
        a[i * PAGE + 1] = 50 + i;
        if (inFile(fd, i * PAGE + 1) == 50 + i) still++;
    }
    munmap((void *)a, PAGE), munmap((void *)(a + 3 * PAGE), 2 * PAGE), munmap((void *)(a + 10 * PAGE), 6 * PAGE);
    int after = 0;
    for (int i = 0; i < M; i++) {
        byte *b = mmap(0, PAGE, R | W, PRIVATE | ANON, -1, 0);
        if (b[0] == 0 && b[PAGE - 1] == 0 && taken[i][9] == 0xEE) after++;
        memset(b, 0xDD, PAGE);
        munmap(taken[i], PAGE), munmap(b, PAGE);
    }
    for (int i = 0; i < N; i++) if (inFile(fd, i * PAGE) == i + 1) kept++;
    return ends(fd, ((all * 100 + kept) * 100 + still) * 100 + after);
}
// Memory of its own put over the middle of it.
int asked_put_over(void) {
    int fd = made(8);
    volatile byte *a = mapped(fd, 8, R | W, 0);
    byte *over = mmap((void *)(a + PAGE), 2 * PAGE, R | W, PRIVATE | ANON | FIXED, -1, 0);
    int all = BIT(0, over == a + PAGE && over[0] == 0 && over[2 * PAGE - 1] == 0);
    memset(over, 0xEE, 2 * PAGE);
    int kept = 0;
    for (int i = 0; i < 8; i++) kept += inFile(fd, i * PAGE) == i + 1;
    all |= BIT(1, kept == 8) | BIT(2, a[0] == 1 && a[3 * PAGE] == 4 && a[PAGE] == 0xEE);
    a[7 * PAGE] = 70;
    all |= BIT(3, inFile(fd, 7 * PAGE) == 70) | BIT(4, munmap((void *)a, 8 * PAGE) == 0);
    byte *b = mmap(0, 32 * PAGE, R | W, PRIVATE | ANON, -1, 0);
    memset(b, 0xDD, 32 * PAGE);
    kept = 0;
    for (int i = 0; i < 7; i++) kept += inFile(fd, i * PAGE) == i + 1;
    all |= BIT(5, kept == 7);
    munmap(b, 32 * PAGE);
    return ends(fd, all);
}
// A part given back before memory of its own is put over the rest: the room of both is used again.
int asked_used_again(void) {
    enum { ROUNDS_OF_IT = 300 };
    int fd = made(4);
    byte *low = 0, *high = 0;
    for (int i = 0; i < ROUNDS_OF_IT; i++) {
        byte *a = mapped(fd, 4, R | W, 0);
        munmap(a + PAGE, 2 * PAGE);
        mmap(a + 3 * PAGE, PAGE, R | W, PRIVATE | ANON | FIXED, -1, 0);
        munmap(a, PAGE), munmap(a + 3 * PAGE, PAGE);
        if (!low || a < low) low = a;
        if (a > high) high = a;
    }
    return ends(fd, high - low < ROUNDS_OF_IT * PAGE);
}
// What one thread writes and then names, as a database does, read by another that goes by the name.
enum { SLOTS = 64, ROUNDS = 20000 };
static int shared_fd;
static void *reads(void *nothing) {
    volatile unsigned *head = (unsigned *)mapped(shared_fd, 1, R | W, 0);
    volatile unsigned *body = (unsigned *)mapped(shared_fd, 2, R, PAGE);
    unsigned wrong = 0, last = 0;
    while (last < ROUNDS) {
        unsigned named = *head;
        __sync_synchronize();
        if (named < last || (named && body[named % SLOTS * 16] < named)) wrong++;
        last = named;
        head[1] = named;
    }
    munmap((void *)head, PAGE), munmap((void *)body, 2 * PAGE);
    return (void *)(unsigned long)wrong;
}
int asked_by_another_thread(void) {
    void *other, *wrong;
    shared_fd = made(3);
    volatile unsigned *head = (unsigned *)mapped(shared_fd, 1, R | W, 0);
    volatile unsigned *body = (unsigned *)mapped(shared_fd, 2, R | W, PAGE);
    head[0] = head[1] = 0;
    for (unsigned i = 0; i < SLOTS; i++) body[i * 16] = 0;
    pthread_create(&other, 0, reads, 0);
    for (unsigned i = 1; i <= ROUNDS; i++) {
        while (head[1] + SLOTS / 2 < i) __sync_synchronize();
        body[i % SLOTS * 16] = i;
        __sync_synchronize();
        *head = i;
    }
    pthread_join(other, &wrong);
    munmap((void *)head, PAGE), munmap((void *)body, 2 * PAGE);
    return ends(shared_fd, 1000 + (int)(unsigned long)wrong);
}
#ifndef __arm__
#define SAY(name) printf(#name " %d\n", asked_##name())
int main(void) {
    SAY(one_memory), SAY(grown), SAY(to_write), SAY(from_a_page_on), SAY(in_parts), SAY(put_over), SAY(used_again);
    SAY(by_another_thread);
}
#endif
"""


@tier("mac")
def check_a_file_mapped_shared_is_the_file() -> None:
    """Two shared mappings of a file are one memory, and the file: in a program of ours, as the Mac's kernel has it.

    The same source is built for the Mac and for an armv7 guest. A mapping was a copy of the file here, read in as it
    was made and written back by msync, munmap and the next mapping: what one thread wrote through one of them, another
    that had its own never saw, and the older of two copies could go over the newer in the file. A database that maps
    its file once more as it grows, and has its readers follow a number in the first page, read a top that named nothing
    and ended the app. The host's pages are four of the guest's: a part given back, or covered by other memory, may not
    take the file's bytes with it, nor put anything of its own in the file."""
    print("\na file mapped shared is the file")
    with tempfile.TemporaryDirectory() as tmp:
        where = Path(tmp)
        (where / "a.c").write_text(_FILE_MAPPED_SHARED)
        clang = ["xcrun", "clang", "-Os", "-w", f'-DWHERE="{where}"', str(where / "a.c")]
        phone = ["xcrun", "-sdk", "iphoneos", *clang[1:], "-arch", "armv7", "-miphoneos-version-min=8.0"]
        for argv in ([*clang, "-o", str(where / "mac")], [*phone, "-c", "-o", str(where / "a.o")]):
            subprocess.run(argv, check=True, capture_output=True, timeout=120)
        wanted = subprocess.run(["xcrun", "nm", "-uj", str(where / "a.o")], capture_output=True, text=True).stdout.split()
        (where / "libSystem.tbd").write_text(
            "--- !tapi-tbd\ntbd-version: 4\ntargets: [ armv7-ios ]\ninstall-name: /usr/lib/libSystem.B.dylib\nexports:\n"
            f"  - targets: [ armv7-ios ]\n    symbols: [ dyld_stub_binder, {', '.join(wanted)} ]\n...\n")
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-dynamiclib",
                        "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                        str(where / "a.o"), str(where / "libSystem.tbd"), "-o", str(where / "a.dylib")], check=True,
                       capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(where / "a.dylib"), str(where / "a.i32")], check=True,
                       capture_output=True, timeout=120)
        said = subprocess.run([str(where / "mac")], capture_output=True, text=True, timeout=120).stdout
        want = {k: int(v) for k, v in re.findall(r"^(\w+) (-?\d+)$", said, re.M)}
        names = subprocess.run(["xcrun", "nm", str(where / "a.dylib")], capture_output=True, text=True).stdout
        at = {n: "0x" + a for a, n in re.findall(r"^([0-9a-f]+) . _asked_(\w+)$", names, re.M)}
        check("the Mac's own are one memory", (want.get("one_memory"), want.get("by_another_thread")), (511, 1000))
        for name, value in want.items():
            try:
                r = subprocess.run([str(M32RUN), str(where / "a.i32"), "--classes", "0", "--guestcall", at[name]],
                                   capture_output=True, text=True, errors="replace", timeout=90)
                word = re.search(r"returned (?:guest memory )?(0x[0-9a-f]+|zero)", re.sub(r"\033\[[0-9;]*m", "", r.stdout))
                got = int(word[1].replace("zero", "0"), 0) if word else (r.returncode, r.stderr[-300:])
            except subprocess.TimeoutExpired:
                got = "no answer in 90 s"
            check(f"the guest's {name.replace('_', ' ')}", got, value)
        check("every one of them was asked", sorted(at), sorted(want))

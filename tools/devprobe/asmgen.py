"""Assembly made from tables: the functions a case runs, written as data.

    python3 tools/devprobe/build.py --generate DIR    # the files made, to read

A table is a Python file in tools/devprobe/cases/tables/; a name that begins
with "_" is a helper the tables import, not a table. It says FUNCTIONS, a
list of functions made with arm() and thumb(). build.py makes of
cases/tables/<stem>.py the assembly generated_<stem>.S and the header
generated_<stem>.h in the build's own directory -- they are not kept in the
tree -- assembles the first with the cases, and lets a case include the
second:

    #import "generated_<stem>.h"

which declares each function, dpgen_<stem>_<name>, and the table of them,
dpgen_<stem>_table, of dpgen_<stem>_count entries: a DPGenEntry each
(devprobe.h), the function's name, where its code begins, its state, its
frame and its size in bytes. A case calls an entry through DPGenFunction or
DPGenCall, which set the Thumb bit by the state: the assembler gives a
pointer to a Thumb function in data the bit and the linker of today drops
it. So a group of cases is a table and a case file that runs it, and each
owner adds files of their own.

A function is a body of instructions in a frame:

- "regs": called with a DPGenFrame in r0, it saves what a callee saves, sets
  APSR (NZCV, Q and GE, with `msr APSR_nzcvqg`) and r0-r12 from the frame,
  runs the body, and writes r0-r12 and APSR as the body left them back to
  the frame. The body may use r0-r12 as it likes and leaves sp as it found
  it.
- "vfp": "regs", and FPSCR -- as the function found it, with the frame's
  fpscrClear cleared and fpscrSet set, read back into `fpscr` -- and d0-d15
  from the frame before the body; FPSCR and d0-d15 back to the frame after
  it, and FPSCR put back as it was found.
- "raw": the body is the whole function, return and all, with whatever
  arguments the case calls it with; the header declares it as taking one
  pointer.

A body line is an instruction as the assembler of today reads it (unified
syntax; ARM or Thumb by the function), or a word given by its encoding for
an instruction that assembler refuses or rewrites: inst() for ARM,
inst_n() and inst_w() for Thumb's 16- and 32-bit ones. Every table is
assembled with VFPv4 and NEON (-mfpu=neon-vfpv4) and the integer divide
(.arch_extension idiv), which an iPhone 5's A6 has and armv7 does not; a
table that is to run on an older processor keeps to armv7's own.
"""

from __future__ import annotations

import importlib.util
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

# The symbols' prefix; build.py's shape allows a Thumb function only with it.
PREFIX = "_dpgen_"

# The frames a function may have, as DPGenEntry's flags say them.
FRAMES = {"raw": 0, "regs": 1, "vfp": 2}
FLAG_THUMB = 1
FRAME_SHIFT = 8

# DPGenFrame's offsets (devprobe.h, which asserts them, as the header made
# here asserts them again).
OFFSETS = {
    "r": 0, "apsr": 52, "fpscrClear": 56, "fpscrSet": 60, "d": 64,
    "outR": 192, "outApsr": 244, "outFpscr": 248, "fpscr": 252, "outD": 256,
    "saved": 384,
}
FRAME_SIZE = 400

_NAME = re.compile(r"[a-z][a-z0-9_]*\Z")


@dataclass
class Function:
    name: str
    state: str                       # "arm" or "thumb"
    body: list[str] = field(default_factory=list)
    frame: str = "regs"
    note: str = ""


def arm(name: str, *body: str, frame: str = "regs", note: str = "") -> Function:
    """An ARM function whose body is the lines given."""
    return Function(name, "arm", list(body), frame, note)


def thumb(name: str, *body: str, frame: str = "regs", note: str = "") -> Function:
    """A Thumb function whose body is the lines given."""
    return Function(name, "thumb", list(body), frame, note)


def inst(word: int) -> str:
    """An ARM instruction by its encoding."""
    if not 0 <= word <= 0xFFFFFFFF:
        raise ValueError(f"an ARM instruction is 32 bits, not {word:#x}")
    return f".inst 0x{word:08x}"


def inst_n(half: int) -> str:
    """A 16-bit Thumb instruction by its encoding."""
    if not 0 <= half <= 0xFFFF or (half >> 11) in (0b11101, 0b11110, 0b11111):
        raise ValueError(f"{half:#x} is not a 16-bit Thumb instruction")
    return f".inst.n 0x{half:04x}"


def inst_w(word: int) -> str:
    """A 32-bit Thumb instruction by its encoding, the first halfword in the
    high bits (as the architecture manual writes it)."""
    if not 0 <= word <= 0xFFFFFFFF or (word >> 27) not in (0b11101, 0b11110, 0b11111):
        raise ValueError(f"{word:#x} is not a 32-bit Thumb instruction")
    return f".inst.w 0x{word:08x}"


# ------------------------------------------------------------------ frames

_REGS_IN = """\
    push {r4-r11, lr}
    push {r0}
    ldr r1, [r0, #%(apsr)d]
    msr APSR_nzcvqg, r1
    ldm r0, {r0-r12}
"""

_VFP_IN = """\
    push {r4-r11, lr}
    vpush {d8-d15}
    push {r0}
    vmrs r1, fpscr
    str r1, [r0, #%(saved)d]
    ldr r2, [r0, #%(fpscrClear)d]
    bic r1, r1, r2
    ldr r2, [r0, #%(fpscrSet)d]
    orr r1, r1, r2
    add r2, r0, #%(d)d
    vldmia r2, {d0-d15}
    vmsr fpscr, r1
    vmrs r1, fpscr
    str r1, [r0, #%(fpscr)d]
    ldr r1, [r0, #%(apsr)d]
    msr APSR_nzcvqg, r1
    ldm r0, {r0-r12}
"""

# r0 and APSR as the body left them go on the stack first, under the frame's
# address; nothing after the body's last instruction sets a flag before APSR
# is read.
_OUT_HEAD = """\
    push {r0}
    mrs r0, APSR
    push {r0}
    ldr r0, [sp, #8]
    add r0, r0, #%(outR1)d
    stmia r0, {r1-r12}
    ldr r0, [sp, #8]
"""

_OUT_VFP = """\
    vmrs r1, fpscr
    str r1, [r0, #%(outFpscr)d]
    add r1, r0, #%(outD)d
    vstmia r1, {d0-d15}
    ldr r1, [r0, #%(saved)d]
    vmsr fpscr, r1
"""

_OUT_TAIL = """\
    pop {r1}
    str r1, [r0, #%(outApsr)d]
    pop {r1}
    str r1, [r0, #%(outR)d]
    add sp, sp, #4
"""


def _frame_text(template: str) -> str:
    return template % {**OFFSETS, "outR1": OFFSETS["outR"] + 4}


def _wrap(fn: Function) -> list[str]:
    if fn.frame == "raw":
        return []
    head = _frame_text(_REGS_IN if fn.frame == "regs" else _VFP_IN)
    tail = _frame_text(_OUT_HEAD)
    if fn.frame == "vfp":
        tail += _frame_text(_OUT_VFP)
    tail += _frame_text(_OUT_TAIL)
    tail += "    vpop {d8-d15}\n" if fn.frame == "vfp" else ""
    tail += "    pop {r4-r11, pc}\n"
    return [head, tail]


# ------------------------------------------------------------------ tables

class TableError(ValueError):
    pass


def load(path: Path) -> list[Function]:
    """The FUNCTIONS of a table file, which may import this module as asmgen
    and its own helpers beside it."""
    for d in (str(Path(__file__).resolve().parent), str(path.resolve().parent)):
        if d not in sys.path:
            sys.path.insert(0, d)
    spec = importlib.util.spec_from_file_location(f"devprobe_table_{path.stem}", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    fns = getattr(mod, "FUNCTIONS", None)
    if not isinstance(fns, (list, tuple)):
        raise TableError(f"{path.name}: no FUNCTIONS list")
    return list(fns)


def tables(directory: Path) -> list[Path]:
    """The table files of a directory, in the order of their names."""
    return sorted(p for p in directory.glob("*.py") if not p.name.startswith("_"))


def _check(stem: str, fns: list[Function]) -> None:
    if not _NAME.match(stem):
        raise TableError(f"a table's name is lower case letters, digits and _, not {stem!r}")
    seen: set[str] = set()
    for fn in fns:
        if not isinstance(fn, Function):
            raise TableError(f"{stem}: {fn!r} is not made by arm() or thumb()")
        if not _NAME.match(fn.name):
            raise TableError(f"{stem}: a function's name is lower case letters, digits and _, not {fn.name!r}")
        if fn.name in seen:
            raise TableError(f"{stem}: {fn.name} is named twice")
        seen.add(fn.name)
        if fn.state not in ("arm", "thumb"):
            raise TableError(f"{stem}.{fn.name}: the state is arm or thumb, not {fn.state!r}")
        if fn.frame not in FRAMES:
            raise TableError(f"{stem}.{fn.name}: the frame is one of {sorted(FRAMES)}, not {fn.frame!r}")
        for line in fn.body:
            if not isinstance(line, str):
                raise TableError(f"{stem}.{fn.name}: a body line is text, not {line!r}")
            words = line.split()
            if not words:
                continue
            if fn.state == "arm" and words[0] in (".inst.n", ".inst.w"):
                raise TableError(f"{stem}.{fn.name}: {words[0]} is Thumb's; ARM's is .inst")
            if fn.state == "thumb" and words[0] == ".inst":
                raise TableError(f"{stem}.{fn.name}: a Thumb word says its width, .inst.n or .inst.w")


def _comment(text: str) -> list[str]:
    # No quote of either kind: a line the assembler reads as a string would
    # take the rest of the file with it.
    return [f"    @ {line}".rstrip() for line in text.replace("'", "").replace('"', "").splitlines()]


def generate(stem: str, fns: list[Function], source: str = "") -> tuple[str, str]:
    """The assembly and the header made of a table's functions."""
    _check(stem, fns)
    made_from = source or f"cases/tables/{stem}.py"
    asm = [f"@ Made by tools/devprobe/asmgen.py from {made_from}; not kept in the tree.",
           "    .syntax unified",
           "    .arch_extension idiv",
           "    .text"]
    for i, fn in enumerate(fns):
        sym = f"{PREFIX}{stem}_{fn.name}"
        asm += ["", *_comment(fn.note), "    .p2align 2"]
        if fn.state == "thumb":
            asm += ["    .thumb", f"    .thumb_func {sym}"]
        else:
            asm += ["    .arm"]
        asm += [f"    .globl {sym}", f"    .private_extern {sym}", f"{sym}:"]
        head, tail = _wrap(fn) or ["", ""]
        asm += [head.rstrip("\n")] if head else []
        asm += [f"    {line.strip()}" for body in fn.body for line in body.splitlines() if line.strip()]
        asm += [tail.rstrip("\n")] if tail else []
        asm += [f"Ldpgen_{stem}_end_{i}:"]
    asm += ["", "    .section __TEXT,__cstring,cstring_literals"]
    for i, fn in enumerate(fns):
        asm += [f"Ldpgen_{stem}_name_{i}:", f'    .asciz "{fn.name}"']
    asm += ["", "    .section __DATA,__const", "    .p2align 2",
            f"    .globl {PREFIX}{stem}_table", f"    .private_extern {PREFIX}{stem}_table",
            f"{PREFIX}{stem}_table:"]
    for i, fn in enumerate(fns):
        sym = f"{PREFIX}{stem}_{fn.name}"
        flags = (FLAG_THUMB if fn.state == "thumb" else 0) | (FRAMES[fn.frame] << FRAME_SHIFT)
        asm += [f"    .long Ldpgen_{stem}_name_{i}",
                f"    .long {sym}",
                f"    .long 0x{flags:x}",
                f"    .long Ldpgen_{stem}_end_{i} - {sym}"]
    asm += [f"    .globl {PREFIX}{stem}_count", f"    .private_extern {PREFIX}{stem}_count",
            f"{PREFIX}{stem}_count:", f"    .long {len(fns)}", ""]

    guard = f"DEVPROBE_GENERATED_{stem.upper()}_H"
    h = [f"// Made by tools/devprobe/asmgen.py from {made_from}; not kept in the tree.",
         f"#ifndef {guard}", f"#define {guard}", "", '#import "devprobe.h"', "#include <stddef.h>", ""]
    for name, off in OFFSETS.items():
        h.append(f"_Static_assert(offsetof(DPGenFrame, {name}) == {off}, "
                 f"\"DPGenFrame.{name} is where asmgen.py writes it\");")
    h += [f"_Static_assert(sizeof(DPGenFrame) == {FRAME_SIZE}, \"DPGenFrame's size\");", "",
          f"extern const DPGenEntry dpgen_{stem}_table[];",
          f"extern const uint32_t dpgen_{stem}_count;", ""]
    for fn in fns:
        arg = "void *arg" if fn.frame == "raw" else "DPGenFrame *f"
        h.append(f"void dpgen_{stem}_{fn.name}({arg});  // {fn.state}, {fn.frame}")
    h += ["", "#endif", ""]
    return "\n".join(asm), "\n".join(h)


def generate_all(directory: Path, out: Path) -> list[Path]:
    """generated_<stem>.S and .h in `out` for each table in `directory`;
    returns the assembly files."""
    out.mkdir(parents=True, exist_ok=True)
    made = []
    for path in tables(directory):
        asm, header = generate(path.stem, load(path), f"cases/tables/{path.name}")
        (out / f"generated_{path.stem}.S").write_text(asm)
        (out / f"generated_{path.stem}.h").write_text(header)
        made.append(out / f"generated_{path.stem}.S")
    return made

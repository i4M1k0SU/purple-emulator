"""The CPU cases replayed: what cases/cpu_integer.m, cpu_vfp.m, cpu_memory.m
and example_generated.m ask, and of cases/cpu_traps.m the coprocessor's and
VMRS's instructions and the thread register user code writes, asked of
Purple Emulator's engines without the app.

    python3 tools/devprobe/cpu_replay.py DEVICE.jsonl [--m32run PATH] [--only PREFIX] [--show N]

The functions are the tables' own (cases/tables/cpu_*.py and example.py),
assembled as build.py assembles them; the inputs and the lines are the case
files', written again here a function for a function -- the same pools, the
same frames, the same text and FNV -- so that a line made here is the line the
app would have written under Purple Emulator, and is held to the device's by name.
The functions are run by `m32run --guest-frames` (core/host/m32run/
probe_guestframes.cpp), by the interpreter and by the JIT in build/m32run-jit, three
ways (WAYS): lowered where the engine arrives in them; from an image `m32run
--build-image` made of a binary that holds them as the app's executable does
(image_binary: __text, a local symbol each and LC_FUNCTION_STARTS with the Thumb
bits build.py sets), walked from those starts and lowered as the launcher converts
the app; and from that image in slices of one step, the host raising every
cumulative flag in FPSR between two, as the bridge's own code may at the end of each
slice of a callback (kGuestSlice, 131,072 steps), which a case's sweep of a thousand
calls reaches and a call here never does. The app's run was the second and the
third: the first showed neither what the walk made of ARM's `mov pc, r12` into Thumb
nor the IXC a slice's end left in a VMLA.F64's flags. The calls between LDREX and
STREX that cpu_memory.m makes into getpid and strlen are made here into two routines
of the guest's own, which answer the same and touch no memory: no system is under
them. Of the build of traps: a step that raised a signal on the device is a death,
and the engines' is a stop; TPIDRURW written and read back "across a yield" is the
two halves called one after the other inside one call, which has no sleep and no
yield between them, as one thread of the app's would run them under Purple Emulator.

tests/checks/interpreter.py (check_the_processor_answers_as_the_iphone_did)
holds both engines to tests/data/devprobe_cpu_iphone5.jsonl, the iPhone 5's
answers with each long line's "out" left as its FNV. Run with the device's
whole file, this prints, for each line that differs, the inputs whose
answers differ.
"""

from __future__ import annotations

import json
import os
import re
import struct
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import asmgen  # noqa: E402

TABLES = HERE / "cases" / "tables"
TARGET = "armv7-apple-ios9.0"
ASFLAGS = ["-target", TARGET, "-mfpu=neon-vfpv4", "-x", "assembler"]

# The tables a replay assembles, in the order the app's cases run them.
STEMS = ("cpu_alu", "cpu_long", "cpu_special", "cpu_vfp", "cpu_neon", "cpu_wb", "cpu_excl", "example", "cpu_trap")

# Where --guest-frames lets a job put things: its span, and in it the code,
# the frames and buffers, a template area, and the stack at the top.
SPAN = 0x60000000
CODE_AT = SPAN + 0x10000
FRAME_AT = SPAN + 0x200000
TEMPLATE_AT = SPAN + 0x201000
BUFFER_AT = SPAN + 0x202000      # 128-aligned, as DPCpuBuffer is
STRING_AT = SPAN + 0x203000
SWAP_AT = SPAN + 0x203800        # cpu_traps.m's gSwapWord
SECOND_FRAME_AT = SPAN + 0x204000

# DPGenFrame (asmgen.OFFSETS).
OFF = asmgen.OFFSETS
FRAME_SIZE = asmgen.FRAME_SIZE

STOPS = ("Running", "ImportTrap", "Undefined", "UnsupportedOp", "SimdNotLowered", "NoCode", "UnverifiedCode",
         "Supervisor", "MemoryFault", "StepLimit", "Returned")
RETURNED = STOPS.index("Returned")


def fnv1a64(data: bytes) -> int:
    h = 0xcbf29ce484222325
    for b in data:
        h = ((h ^ b) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h


# ------------------------------------------------------------------ the code

@dataclass
class Fn:
    name: str
    table: str
    at: int          # the guest address of its first instruction
    thumb: bool
    frame: str
    size: int

    @property
    def entry(self) -> int:
        return self.at | (1 if self.thumb else 0)


def _macho_object(data: bytes) -> tuple[bytes, int, list[tuple[str, int]], int]:
    """(__text's bytes, its address, (name, value) of each symbol defined in
    it, its relocation count) of a 32-bit Mach-O object."""
    magic, _cpu, _sub, _ftype, ncmds = struct.unpack_from("<5I", data, 0)
    if magic != 0xFEEDFACE:
        raise SystemExit("cpu_replay: the assembler made no 32-bit Mach-O object")
    pos, text, text_index, symtab, index = 28, None, 0, None, 0
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", data, pos)
        if cmd == 0x1:  # LC_SEGMENT
            nsects = struct.unpack_from("<I", data, pos + 48)[0]
            for s in range(nsects):
                at = pos + 56 + 68 * s
                index += 1
                sect = data[at:at + 16].split(b"\0", 1)[0]
                seg = data[at + 16:at + 32].split(b"\0", 1)[0]
                if (seg, sect) == (b"__TEXT", b"__text"):
                    addr, sz, off, _align, _reloff, nreloc = struct.unpack_from("<6I", data, at + 32)
                    text = (data[off:off + sz], addr, nreloc)
                    text_index = index
        elif cmd == 0x2:  # LC_SYMTAB
            symtab = struct.unpack_from("<4I", data, pos + 8)
        pos += size
    if text is None or symtab is None:
        raise SystemExit("cpu_replay: the object has no __text or no symbols")
    symoff, nsyms, stroff, _ = symtab
    syms = []
    for i in range(nsyms):
        strx, ntype, sect, _desc, value = struct.unpack_from("<IBBHI", data, symoff + 12 * i)
        if ntype & 0xE == 0xE and sect == text_index:
            syms.append((data[stroff + strx:].split(b"\0", 1)[0].decode(), value))
    return text[0], text[1], syms, text[2]


def assemble(work: Path, stems=STEMS, code_at: int = CODE_AT) -> tuple[bytes, dict[str, dict[str, Fn]]]:
    """The tables' functions as one run of code for `code_at`, and each by
    table and name. The code has no relocation, so it runs wherever it is put."""
    code = bytearray()
    found: dict[str, dict[str, Fn]] = {}
    for stem in stems:
        fns = asmgen.load(TABLES / f"{stem}.py")
        asm, _header = asmgen.generate(stem, fns)
        src = work / f"generated_{stem}.S"
        src.write_text(asm)
        obj = work / f"{stem}.o"
        r = subprocess.run(["xcrun", "clang", *ASFLAGS, "-c", str(src), "-o", str(obj)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise SystemExit(f"cpu_replay: {stem} did not assemble:\n{r.stderr}")
        text, base, syms, nreloc = _macho_object(obj.read_bytes())
        if nreloc:
            raise SystemExit(f"cpu_replay: {stem}'s code has {nreloc} relocation(s), which this cannot apply")
        while len(code) % 16:
            code.append(0)
        at = code_at + len(code)
        code += text
        by_name = {name: value for name, value in syms}
        table: dict[str, Fn] = {}
        for fn in fns:
            sym = asmgen.PREFIX + stem + "_" + fn.name
            if sym not in by_name:
                raise SystemExit(f"cpu_replay: {sym} is not in what {stem} assembled to")
            off = by_name[sym] - base
            table[fn.name] = Fn(fn.name, stem, at + off, fn.state == "thumb", fn.frame, 0)
        # A function runs to where the next begins.
        starts = sorted(f.at for f in table.values()) + [at + len(text)]
        for f in table.values():
            f.size = starts[starts.index(f.at) + 1] - f.at
        found[stem] = table
    return bytes(code), found


# ------------------------------------------------------------------ the job

class Job:
    """What m32run --guest-frames is to do, and how to read what it did."""

    def __init__(self, code: bytes, base: int = CODE_AT):
        self.out = bytearray(b"IOS32JOB")
        self.out += struct.pack("<2I", base, len(code)) + self._padded(code)
        self.reads: list[list[int]] = []   # each call's spans' sizes
        self.calls: list[tuple] = []        # what each call is to be read as

    @staticmethod
    def _padded(b: bytes) -> bytes:
        return bytes(b) + b"\0" * (-len(b) % 4)

    def write(self, addr: int, data: bytes) -> None:
        self.out += struct.pack("<3I", 1, addr, len(data)) + self._padded(data)

    def copy(self, dst: int, src: int, n: int) -> None:
        self.out += struct.pack("<4I", 2, dst, src, n)

    def slices(self, n: int) -> None:
        """The calls after this run in slices of n steps, the host raising
        every flag in FPSR between two (0: whole)."""
        self.out += struct.pack("<2I", 4, n)

    def call(self, entry: int, args: tuple, spans: list[tuple[int, int]], said) -> None:
        a = list(args) + [0] * (4 - len(args))
        self.out += struct.pack("<6I", 3, entry, *a) + struct.pack("<I", len(spans))
        for addr, n in spans:
            self.out += struct.pack("<2I", addr, n)
        self.reads.append([n for _addr, n in spans])
        self.calls.append(said)

    def bytes(self) -> bytes:
        return bytes(self.out) + struct.pack("<I", 0)

    def answers(self, data: bytes) -> list[tuple[int, list[bytes]]]:
        out, at = [], 0
        for sizes in self.reads:
            stop = struct.unpack_from("<I", data, at)[0]
            at += 4
            spans = []
            for n in sizes:
                spans.append(data[at:at + n])
                at += n
            out.append((stop, spans))
        if at != len(data):
            raise SystemExit(f"cpu_replay: m32run wrote {len(data)} bytes where the job asks for {at}")
        return out


def frame(r=(), apsr=0, fpscr_clear=0, fpscr_set=0, d=None) -> bytes:
    """The part of a DPGenFrame a function reads: r0-r12 and APSR, and for a
    "vfp" frame FPSCR's two masks and d0-d15. What it writes is after them,
    and every call writes all of that."""
    f = bytearray(OFF["d"] + (128 if d is not None else 0))
    for i, v in enumerate(r):
        struct.pack_into("<I", f, OFF["r"] + 4 * i, v & 0xFFFFFFFF)
    struct.pack_into("<3I", f, OFF["apsr"], apsr, fpscr_clear, fpscr_set)
    if d is None:
        return bytes(f[:OFF["apsr"] + 4])
    if d is not None:
        struct.pack_into("<16Q", f, OFF["d"], *d)
    return bytes(f)


# The spans of a frame a line is made of.
OUT_R = (FRAME_AT + OFF["outR"], 4 * 13)
OUT_APSR = (FRAME_AT + OFF["outApsr"], 4)
OUT_FPSCRS = (FRAME_AT + OFF["outFpscr"], 8)   # outFpscr, then fpscr (as the body began)
OUT_D = (FRAME_AT + OFF["outD"], 8 * 16)


# ------------------------------------------------------------------ cpu_integer.m

EDGES = (0x00000000, 0x00000001, 0x00000002, 0x0000007f, 0x00000080, 0x000000ff, 0x00007fff, 0x00008000,
         0x0000ffff, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff, 0x0000001f, 0x00000020)
SHIFTS = (0, 1, 2, 7, 8, 15, 16, 31, 32, 33, 63, 64, 128, 255, 256, 257, 0xffffff01, 0x80000020, 0xffffffff)
TUPLES = 16 * 16 + 64


def int_inputs() -> list[tuple[list[int], int]]:
    """cpu_integer.m's makeInputs: (r0-r5, APSR) of each of the 320."""
    s = [0x12345678]

    def lcg() -> int:
        s[0] = (s[0] * 1664525 + 1013904223) & 0xFFFFFFFF
        return s[0]

    def seeded() -> int:
        hi = lcg() >> 16
        return (hi << 16 | (lcg() >> 16)) & 0xFFFFFFFF

    def lanes() -> int:
        v = 0
        for i in range(4):
            pick = lcg() >> 24
            b = (0x00, 0x01, 0x7f, 0x80, 0x81, 0xfe, 0xff)[pick % 7] if pick < 7 * 32 else (lcg() >> 24)
            v |= b << (8 * i)
        return v

    out = []
    for i in range(TUPLES):
        r = [0] * 6
        if i < 256:
            r[1], r[2] = EDGES[i // 16], EDGES[i % 16]
            r[0], r[4], r[5] = EDGES[(i * 11 + 5) % 16], EDGES[(i * 7 + 3) % 16], EDGES[(i * 5 + 1) % 16]
        else:
            ln = (i & 1) != 0
            r[1] = lanes() if ln else seeded()
            r[2] = lanes() if ln else seeded()
            r[0] = seeded()
            r[4] = lanes() if ln else seeded()
            r[5] = seeded()
        r[3] = SHIFTS[i % len(SHIFTS)]
        apsr = (i & 0xF) << 28 | ((i * 7 + (i >> 4)) & 0xF) << 16
        out.append((r, apsr))
    return out


def int_frame(i: int, apsr_or: int = 0) -> bytes:
    r, apsr = INPUTS[i]
    regs = r + [(0x60606060 + k * 0x01010101) & 0xFFFFFFFF for k in range(6, 13)]
    return frame(regs, apsr | apsr_or)


INPUTS = int_inputs()

Q_NAMES = ("qadd_r0_r1_r2", "qdsub_r0_r1_r2", "ssat_r0_8_r2", "usat_r0_8_r2", "ssat16_r0_8_r2", "usat16_r0_8_r2",
           "smlabb_r0_r1_r2_r4", "smlawt_r0_r1_r2_r4", "smlad_r0_r1_r2_r4", "smlsdx_r0_r1_r2_r4", "qadd16_r0_r1_r2",
           "mul_r0_r1_r2")


def apsr_bits(apsr: int) -> int:
    return ((apsr >> 27) & 0x1F) << 4 | ((apsr >> 16) & 0xF)


def sweep_json(text: str) -> dict:
    return {"tuples": TUPLES, "fnv": f"0x{fnv1a64(text.encode()):016x}", "out": text}


def integer_lines(job: Job, fns: dict[str, dict[str, Fn]]) -> None:
    sweeps = [(f, "alu", False, 0) for f in fns["cpu_alu"].values()]
    sweeps += [(f, "long", True, 0) for f in fns["cpu_long"].values()]
    for state in "at":
        for q in Q_NAMES:
            f = fns["cpu_alu"].get(f"{state}_{q}")
            if f:
                sweeps.append((f, "alu", False, 1 << 27))
    for f, table, long, apsr_or in sweeps:
        name = f"cpu.{table}.{f.name}{'.Q1' if apsr_or else ''}"
        for i in range(TUPLES):
            job.write(FRAME_AT, int_frame(i, apsr_or))
            job.call(f.entry, (FRAME_AT,), [OUT_R, OUT_APSR], ("sweep", name, i, long))


def finish_sweep(entries: list) -> dict:
    parts = []
    for spans, long in entries:
        r = struct.unpack("<13I", spans[0])
        apsr = struct.unpack("<I", spans[1])[0]
        head = f"{r[5]:08x}:" if long else ""
        parts.append(f"{head}{r[0]:08x}.{apsr_bits(apsr):03x}")
    return sweep_json(" ".join(parts))


MSR_VALUES = (0xffffffff, 0x08000000, 0xf0000000, 0x000f0000, 0x00000000, 0xa80a01df)
MSR_APSR = (0x00000000, 0xf80f0000)
APSR_BITS = 0xf80f0000


def special_lines(job: Job, fns: dict[str, dict[str, Fn]]) -> None:
    for f in fns["cpu_special"].values():
        name = f"cpu.special.{f.name}"
        if f.name.startswith(("a_msr", "t_msr", "a_mrs", "t_mrs")):
            for a in MSR_APSR:
                for v in MSR_VALUES:
                    job.write(FRAME_AT, frame((0, v), a))
                    job.call(f.entry, (FRAME_AT,), [OUT_R, OUT_APSR], ("msr", name))
            continue
        job.write(FRAME_AT, frame())
        job.call(f.entry, (FRAME_AT,), [OUT_R], ("special", name, f))


def finish_msr(entries: list) -> dict:
    out = []
    for spans in entries:
        r0 = struct.unpack_from("<I", spans[0])[0]
        apsr = struct.unpack("<I", spans[1])[0]
        out.append(f"{r0 & APSR_BITS:08x}.{apsr & APSR_BITS:08x}")
    return {"r1": "ffffffff 08000000 f0000000 000f0000 00000000 a80a01df", "apsrIn": "00000000 f80f0000",
            "out": " ".join(out)}


def finish_special(spans: list, f: Fn) -> dict:
    r = struct.unpack("<13I", spans[0])
    if f.name.startswith(("to_", "stay_")):
        return {"r1": r[1]}
    at = r[0] - f.at
    return {"r0": f"{'-' if at < 0 else '+'}0x{abs(at):x}"}


# ------------------------------------------------------------------ cpu_vfp.m

S = (0x00000000, 0x80000000, 0x00000001, 0x00400000, 0x807fffff, 0x00800000, 0x3f800000, 0xbf800000,
     0x3fc00000, 0x40490fdb, 0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000, 0x7fc00001, 0xffc00002,
     0x7f800003, 0xff800004, 0x4f000000, 0xcf000000, 0x4f800000, 0x3f000000, 0x0c000000, 0x5f000000)
T = (0x00000000, 0x80000000, 0x00000001, 0x00400000, 0x00800000, 0x3f800000, 0xbf800000,
     0x3fc00000, 0x3f800001, 0x3f7fffff, 0x7f7fffff, 0x7f800000, 0x7fc00001, 0x7f800003)
A = (0x00000000, 0x80000000, 0x00400000, 0xbf800000, 0x3fc00000,
     0x7f7fffff, 0x7f800000, 0xff800000, 0x7fc00005, 0x7f800006)
U = S + (0x4effffff, 0x4f7fffff, 0xbf7fffff, 0x40200000, 0xc0200000, 0xbf000000, 0x4b000001, 0xcf000001,
         0x477fe000, 0x477ff000, 0x38800000, 0x33800000, 0x33000000, 0x387fc000, 0x40800000, 0x3e800000,
         0xc0800000, 0x7f000000, 0x5f800000, 0x4e800000)
I = (0x00000000, 0x00000001, 0x00000002, 0x0000007f, 0x00000080, 0x000000ff, 0x00007fff, 0x00008000,
     0x0000ffff, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff, 0x0000001f, 0x00000020,
     0x01000001, 0x01000003, 0x00ffffff, 0x7fffffc0, 0x7fffff80, 0x80000080, 0xfffffff0, 0x00010000,
     0xffff0000, 0x40000000, 0x00000003, 0x00000000)
H = (0x0000, 0x8000, 0x0001, 0x03ff, 0x0400, 0x3c00, 0xbc00, 0x3e00,
     0x7bff, 0xfbff, 0x7c00, 0xfc00, 0x7e01, 0xfe02, 0x7c03, 0x7fff)
D = (0x0000000000000000, 0x8000000000000000, 0x0000000000000001, 0x0008000000000000,
     0x800fffffffffffff, 0x0010000000000000, 0x3ff0000000000000, 0xbff0000000000000,
     0x3ff8000000000000, 0x400921fb54442d18, 0x7fefffffffffffff, 0xffefffffffffffff,
     0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000001, 0xfff8000000000002,
     0x7ff0000000000003, 0xfff0000000000004, 0x41e0000000000000, 0xc1e0000000000000,
     0x41f0000000000000, 0x3fe0000000000000, 0x2000000000000000, 0x5ff0000000000000)
TD = (0x0000000000000000, 0x8000000000000000, 0x0000000000000001, 0x0008000000000000,
      0x0010000000000000, 0x3ff0000000000000, 0xbff0000000000000, 0x3ff0000000000001,
      0x3fefffffffffffff, 0x7fefffffffffffff, 0x7ff0000000000000, 0x7ff8000000000001,
      0x7ff0000000000003)
AD = (0x0000000000000000, 0x8000000000000000, 0x0008000000000000, 0xbff0000000000000,
      0x7fefffffffffffff, 0x7ff0000000000000, 0x7ff8000000000005, 0x7ff0000000000006)
UD = D + (0x41dfffffffc00000, 0x41efffffffe00000, 0xbfe0000000000000, 0x4004000000000000,
          0xc004000000000000, 0x3810000000000000, 0x36a0000000000000, 0x36a0000000000001,
          0x3690000000000000, 0x47efffffe0000000, 0x47effffff0000000, 0x4330000000000001)

FZ, DN, AHP = 1 << 24, 1 << 25, 1 << 26
FPSCR_FLAGS = 0xF800009F
MODE_BITS = AHP | DN | FZ | (3 << 22) | 0x00370000
MODES = {"FZ0DN0": 0, "FZ1DN1": FZ | DN, "FZ0DN0.RP": 1 << 22, "FZ0DN0.RM": 2 << 22, "FZ0DN0.RZ": 3 << 22,
         "FZ0DN0.AHP": AHP}
A5 = 0xa5a5a5a5a5a5a5a5


def flags16(fpscr: int) -> int:
    return ((fpscr >> 27) & 0x1F) << 8 | (fpscr & 0x9F)


class Regs:
    """d0-d15 of a frame, written a single or a double or a quad at a time."""

    def __init__(self):
        self.d = [A5] * 16

    def s(self, i: int, v: int) -> None:
        shift = (i & 1) * 32
        self.d[i // 2] = (self.d[i // 2] & ~(0xFFFFFFFF << shift)) | (v << shift)

    def q(self, i: int, lanes) -> None:
        self.d[2 * i] = lanes[1] << 32 | lanes[0]
        self.d[2 * i + 1] = lanes[3] << 32 | lanes[2]


def shape_of(name: str) -> tuple[str, bool] | None:
    u = name.find("_")
    if u <= 0 or u >= 8:
        return None
    shape = name[:u]
    rounds = shape.endswith("r")
    return (shape[:-1] if rounds else shape), rounds


def scalar_inputs(shape: str):
    """Each run of a scalar shape: (the registers, what is read: 's', 'd' or
    'flags')."""
    def regs():
        return Regs()
    if shape in ("b32", "c32"):
        for x in S:
            for y in S:
                r = regs(); r.s(2, x); r.s(4, y)
                yield r, "flags" if shape[0] == "c" else "s"
    elif shape == "t32":
        for x in T:
            for y in T:
                for a in A:
                    r = regs(); r.s(0, a); r.s(2, x); r.s(4, y)
                    yield r, "s"
    elif shape in ("u32", "s32", "h32", "w32", "k32"):
        for x in U:
            r = regs(); r.s(2, x)
            yield r, {"w": "d", "k": "flags"}.get(shape[0], "s")
    elif shape in ("i32", "j64"):
        for x in I:
            r = regs(); r.s(2, x)
            yield r, "d" if shape[0] == "j" else "s"
    elif shape == "g32":
        for i, x in enumerate(H):
            r = regs(); r.s(2, x | H[(i + 7) % len(H)] << 16)
            yield r, "s"
    elif shape == "xf32":
        for x in U:
            r = regs(); r.s(0, x)
            yield r, "s"
    elif shape == "xi32":
        for x in I:
            r = regs(); r.s(0, x)
            yield r, "s"
    elif shape in ("b64", "c64"):
        for x in D:
            for y in D:
                r = regs(); r.d[1] = x; r.d[2] = y
                yield r, "flags" if shape[0] == "c" else "d"
    elif shape == "t64":
        for x in TD:
            for y in TD:
                for a in AD:
                    r = regs(); r.d[0] = a; r.d[1] = x; r.d[2] = y
                    yield r, "d"
    elif shape in ("u64", "s64", "n64", "k64"):
        for x in UD:
            r = regs(); r.d[1] = x
            yield r, {"u": "d", "k": "flags"}.get(shape[0], "s")
    elif shape == "xf64":
        for x in UD:
            r = regs(); r.d[0] = x
            yield r, "d"
    elif shape == "xi64":
        for x in I:
            r = regs(); r.d[0] = 0xa5a5a5a500000000 | x
            yield r, "d"


def neon_inputs(shape: str):
    """Each run of a NEON shape: (the registers, the lanes read)."""
    if shape in ("qb", "qd"):
        pairs, step = len(S) * len(S), 4 if shape == "qb" else 2
        for p in range(0, pairs, step):
            a = [S[(p + l) // len(S)] if p + l < pairs else 0 for l in range(4)]
            b = [S[(p + l) % len(S)] if p + l < pairs else 0 for l in range(4)]
            r = Regs()
            if step == 4:
                r.q(1, a); r.q(2, b)
            else:
                r.d[2] = b[0] << 32 | a[0]
                r.d[4] = b[1] << 32 | a[1]
            yield r, 4 if step == 4 else 2
    elif shape == "qt":
        n = len(T) * len(T) * len(A)
        for p in range(0, n, 4):
            a = [T[(p + l) // (len(T) * len(A))] for l in range(4)]
            b = [T[((p + l) // len(A)) % len(T)] for l in range(4)]
            acc = [A[(p + l) % len(A)] for l in range(4)]
            r = Regs(); r.q(0, acc); r.q(1, a); r.q(2, b)
            yield r, 4
    elif shape in ("qu", "qn"):
        for p in range(0, len(U), 4):
            r = Regs(); r.q(1, [U[p + l] if p + l < len(U) else 0 for l in range(4)])
            yield r, 4 if shape == "qu" else 2
    elif shape == "qi":
        for p in range(0, len(I), 4):
            r = Regs(); r.q(1, [I[p + l] if p + l < len(I) else 0 for l in range(4)])
            yield r, 4
    elif shape == "qh":
        for p in range(0, len(H), 4):
            r = Regs(); r.d[2] = H[p] | H[p + 1] << 16 | H[p + 2] << 32 | H[p + 3] << 48
            yield r, 4
    elif shape.startswith("z"):
        for i in range(TUPLES):
            x = INPUTS[i][0]
            q1 = [x[1], x[2], x[4], x[5]]
            q2 = [x[2], x[1], x[5], x[0]]
            shifts = [x[3], (-x[3]) & 0xFFFFFFFF, (x[3] * 0x01010101) & 0xFFFFFFFF,
                      ((x[3] ^ 0x80) * 0x00010001) & 0xFFFFFFFF]
            q0 = [x[0], x[3], x[4], x[5]]
            r = Regs(); r.q(1, q1); r.q(2, shifts if shape[1] == "s" else q2)
            if shape[1] == "a":
                r.q(0, q0)
            yield r, 4


RECPE_TABLES = (("e+0", 0, 0), ("e+1", 0, 1), ("e+64", 0, 64), ("e+126", 0, 126), ("e+127", 0, 127),
                ("e+128", 0, 128), ("e+189", 0, 189), ("e+252", 0, 252), ("e+253", 0, 253), ("e+254", 0, 254),
                ("e-0", 1, 0), ("e-1", 1, 1), ("e-127", 1, 127), ("e-253", 1, 253))
RSQRTE_TABLES = (("e+0", 0, 0), ("e+1", 0, 1), ("e+2", 0, 2), ("e+125", 0, 125), ("e+126", 0, 126),
                 ("e+127", 0, 127), ("e+128", 0, 128), ("e+253", 0, 253), ("e+254", 0, 254))
WORD_TABLES = (("top9", -1, 0),)


def estimate_inputs(sign: int, exponent: int):
    n = 512 if sign < 0 else 256
    for p in range(0, n, 4):
        lanes = [((p + l) << 23 | 0x2aaaaa) & 0xFFFFFFFF if sign < 0
                 else sign << 31 | exponent << 23 | (p + l) << 15 | 0x2aaa for l in range(4)]
        r = Regs(); r.q(1, lanes)
        yield r, 4


def float_lines(job: Job, fns: dict[str, dict[str, Fn]]) -> None:
    def run(f: Fn, name: str, mode: str, runs, read) -> None:
        for regs, what in runs:
            job.write(FRAME_AT, frame(fpscr_clear=FPSCR_FLAGS | MODE_BITS, fpscr_set=MODES[mode], d=regs.d))
            job.call(f.entry, (FRAME_AT,), [OUT_FPSCRS, OUT_D], (read, name, mode, what))

    for f in fns["cpu_vfp"].values():
        if f.frame != "vfp":
            continue
        got = shape_of(f.name)
        if not got:
            continue
        shape, rounds = got
        modes = ["FZ0DN0", "FZ1DN1"] + (["FZ0DN0.RP", "FZ0DN0.RM", "FZ0DN0.RZ"] if rounds else [])
        modes += ["FZ0DN0.AHP"] if shape in ("h32", "g32") else []
        for mode in modes:
            run(f, f"cpu.vfp.{f.name}.{mode}", mode, scalar_inputs(shape), "scalar")
    for f in fns["cpu_neon"].values():
        got = shape_of(f.name)
        if not got:
            continue
        shape, _ = got
        if shape == "e":
            tables = WORD_TABLES if "u32" in f.name else RSQRTE_TABLES if "vrsqrte" in f.name else RECPE_TABLES
            for tname, sign, exponent in tables:
                run(f, f"cpu.neon.{f.name}.{tname}", "FZ0DN0", estimate_inputs(sign, exponent), "neon")
        elif shape.startswith("z"):
            run(f, f"cpu.neon.{f.name}", "FZ0DN0", neon_inputs(shape), "neon")
        else:
            for mode in ("FZ0DN0", "FZ1DN1", "FZ0DN0.RZ"):
                run(f, f"cpu.neon.{f.name}.{mode}", mode, neon_inputs(shape), "neon")
    f = fns["cpu_vfp"].get("fpscr_write_read")
    if f:
        for v in (0xffffffff, 0x00000000, 0x00070000, 0x00030000, 0x00300000, 0x00009f00, 0x04000000,
                  0x08000000, 0x00000060, 0x00006000, 0x00080000, 0xf0000000, 0x0000009f, 0x03c00000):
            job.write(FRAME_AT, struct.pack("<I", v))
            job.call(f.entry, (FRAME_AT,), [(FRAME_AT, 4)], ("fpscr", f"cpu.vfp.fpscr.write:0x{v:08x}", v))


def finish_float(entries: list, mode: str) -> dict:
    parts, first = [], None
    for read, spans, what in entries:
        out_fpscr, began = struct.unpack("<2I", spans[0])
        d = struct.unpack("<16Q", spans[1])
        if first is None:
            first = began
        if read == "scalar":
            if what == "flags":
                parts.append(f"{flags16(out_fpscr):04x}")
                continue
            v = f"{d[0] & 0xFFFFFFFF:08x}" if what == "s" else f"{d[0]:016x}"
        else:
            v = ".".join(f"{(d[l // 2] >> ((l & 1) * 32)) & 0xFFFFFFFF:08x}" for l in range(what))
        parts.append(f"{v}:{flags16(out_fpscr):04x}")
    text = " ".join(parts)
    return {"mode": mode, "fpscr": f"0x{first:08x}", "tuples": len(parts),
            "fnv": f"0x{fnv1a64(text.encode()):016x}", "out": text}


# ------------------------------------------------------------------ cpu_memory.m

WB_WORDS = 160


def where(v: int, buf: int, f: Fn) -> str:
    if buf <= v < buf + 4 * WB_WORDS:
        return f"@+0x{v - buf:x}"
    if f.at <= v < f.at + f.size + 64:
        return f"pc+0x{v - f.at:x}"
    return f"{v:08x}"


def changes(f: Fn, buf: int, before: list[int], after: list[int], regs_in: list[int], regs_out, mask: int) -> dict:
    r = {f"r{i}": where(regs_out[i], buf, f) for i in range(13) if mask >> i & 1 and regs_out[i] != regs_in[i]}
    m = {f"+0x{i * 4:x}": where(after[i], buf, f) for i in range(WB_WORDS) if after[i] != before[i]}
    return {"r": r, "mem": m}


# Two routines that stand for getpid and strlen between an LDREX and its
# STREX: the first answers a number, the second counts the bytes of r0's
# string. Neither stores.
ROUTINES = struct.pack("<10I",
                       0xe3a00f7b,   # mov r0, #492
                       0xe12fff1e,   # bx lr
                       0xe1a01000,   # mov r1, r0
                       0xe4d12001,   # 1: ldrb r2, [r1], #1
                       0xe3520000,   # cmp r2, #0
                       0x1afffffc,   # bne 1b
                       0xe0410000,   # sub r0, r1, r0
                       0xe2400001,   # sub r0, r0, #1
                       0xe12fff1e,   # bx lr
                       0)


# A routine that calls two functions one after the other, r2 on the frame in
# r0 and then r3 on the frame in r1: TPIDRURW written by the first and read by
# the second within one call.
ONE_AFTER_THE_OTHER = struct.pack("<7I",
                                  0xe92d4070,   # push {r4, r5, r6, lr}
                                  0xe1a04001,   # mov r4, r1
                                  0xe1a05003,   # mov r5, r3
                                  0xe12fff32,   # blx r2
                                  0xe1a00004,   # mov r0, r4
                                  0xe12fff35,   # blx r5
                                  0xe8bd8070)   # pop {r4, r5, r6, pc}


def memory_lines(job: Job, fns: dict[str, dict[str, Fn]]) -> None:
    # The two routines are at the end of the code (`replay`), where code is lowered.
    getpid_at = fns["_routines"]["getpid"].at
    strlen_at = fns["_routines"]["strlen"].at
    job.write(STRING_AT, b"devprobe\0")
    words_span = (BUFFER_AT, 4 * WB_WORDS)
    # ARM's as cpu_memory.m runs them, and Thumb's as cases/cpu_traps.m does
    # (cpu.traps.wb.<function>, its "changes" where the function returned).
    for f in fns["cpu_wb"].values():
        words = [0xb0000000 | i * 4 for i in range(WB_WORDS)]
        regs = [BUFFER_AT + 0x100 + 0x10 * i for i in range(12)] + [8]
        name = f"cpu.traps.wb.{f.name}" if f.thumb else f"cpu.wb.{f.name}"
        job.write(BUFFER_AT, struct.pack(f"<{WB_WORDS}I", *words))
        job.write(FRAME_AT, frame(regs))
        job.call(f.entry, (FRAME_AT,), [OUT_R, words_span], ("memory", name, f, words, regs, 0x1FFF))
    for f in fns["cpu_excl"].values():
        words = [0xe0000000 | i * 4 for i in range(WB_WORDS)]
        a = BUFFER_AT
        regs = [0, 0, 0x52525252, 0x53535353, a, a + 4, a + 128, STRING_AT,
                strlen_at if "strlen" in f.name else getpid_at, 0, 0x5a5a5a5a, 0x5b5b5b5b, 0]
        job.write(BUFFER_AT, struct.pack(f"<{WB_WORDS}I", *words))
        job.write(FRAME_AT, frame(regs))
        mask = (1 << 9 | 1 << 10) if "call_" in f.name else 0x1FFF
        job.call(f.entry, (FRAME_AT,), [OUT_R, words_span], ("memory", f"cpu.excl.{f.name}", f, words, regs, mask))


# ------------------------------------------------------------------ cpu_traps.m

# The instructions of cpu_trap.py whose answers are the same every run: the
# CP15 reads of the identification and counter registers and the three
# barrier writes, and VMRS of the registers PL0 may not read.
TRAP_FUNCTIONS = ("mrc_midr", "mrc_ctr", "mrc_mpidr", "mrc_pmccntr", "mrc_pmuserenr", "mcr_cp15isb",
                  "mcr_cp15dsb", "mcr_cp15dmb", "vmrs_fpsid", "vmrs_mvfr0", "vmrs_mvfr1", "vmrs_fpexc",
                  "vmrs_mvfr0_thumb")


def trap_lines(job: Job, fns: dict[str, dict[str, Fn]]) -> None:
    table = fns["cpu_trap"]
    # cpu_traps_instructions: r0-r12 0xa5a5a5a5 but r1 0x11111111 and r4 the
    # swap word's address, APSR clear.
    for n in TRAP_FUNCTIONS:
        f = table[n]
        regs = [0xa5a5a5a5] * 13
        regs[1], regs[4] = 0x11111111, SWAP_AT
        job.write(SWAP_AT, struct.pack("<I", 0x5157a5a5))
        job.write(FRAME_AT, frame(regs))
        job.call(f.entry, (FRAME_AT,), [OUT_R, OUT_APSR, (SWAP_AT, 4)], ("trap", f"cpu.traps.{n}"))
    # cpu_traps_thread_registers: TPIDRURW read; written with r2, read back
    # and put back; and written by one function and read by another.
    f = table["mrc_tpidrurw"]
    job.write(FRAME_AT, frame())
    job.call(f.entry, (FRAME_AT,), [OUT_R], ("tp", "cpu.tp.mrc_tpidrurw"))
    f = table["tpidrurw_write_read"]
    job.write(FRAME_AT, frame((0, 0, 0x5a5a1234)))
    job.call(f.entry, (FRAME_AT,), [OUT_R], ("tp", "cpu.tp.tpidrurw_write_read"))
    both = fns["_routines"]["one_after_the_other"]
    job.write(FRAME_AT, frame((0, 0, 0x5a5a4321)))
    job.write(SECOND_FRAME_AT, frame())
    job.call(both.entry, (FRAME_AT, SECOND_FRAME_AT, table["tpidrurw_set"].entry,
                          table["tpidrurw_get_and_put_back"].entry),
             [(SECOND_FRAME_AT + OFF["outR"], 4 * 13)], ("tp", "cpu.tp.tpidrurw_across_a_yield"))


def zero_or_not(v: int) -> str:
    return "0x00000000" if v == 0 else "nonzero"


def finish_tp(name: str, spans: list) -> dict:
    r = struct.unpack("<13I", spans[0])
    if name.endswith("mrc_tpidrurw"):
        return {"value": zero_or_not(r[0])}
    if name.endswith("write_read"):
        return {"old": zero_or_not(r[1]), "readBack": f"0x{r[3]:08x}", "putBack": r[0] == r[1]}
    return {"after": f"0x{r[0]:08x}"}


# ------------------------------------------------------------------ example_generated.m

def example_lines(job: Job, fns: dict[str, dict[str, Fn]]) -> None:
    pairs = ((7, 0xfffffffe), (0x7fffffff, 1), (0x80000000, 0x80000000))
    for n in ("adds_arm", "adds_thumb", "adds_arm_inst", "adds_thumb_inst"):
        f = fns["example"][n]
        for x, y in pairs:
            job.write(FRAME_AT, frame((0, x, y)))
            job.call(f.entry, (FRAME_AT,), [OUT_R, OUT_APSR],
                     ("example", f"example.{n}:0x{x:08x},0x{y:08x}", f, True))
    f = fns["example"]["adds_thumb"]
    job.write(FRAME_AT, frame((0, 7, 0xfffffffe)))
    job.call(f.entry, (FRAME_AT,), [OUT_R, OUT_APSR], ("example", "example.adds_thumb.byName:0x00000007,0xfffffffe",
                                                     f, False))
    for n in ("vfma_arm", "vfma_thumb"):
        f = fns["example"][n]
        d = [0] * 16
        d[0] = 0x3f800001bf800000
        d[1] = 0x3f7fffff
        job.write(FRAME_AT, frame(fpscr_clear=FPSCR_FLAGS, d=d))
        job.call(f.entry, (FRAME_AT,), [OUT_FPSCRS, OUT_D], ("fma", f"example.{n}:-1,1+2^-23,1-2^-24"))


# ------------------------------------------------------------------ the app's image

# Where the binary below puts its code: __TEXT where an app's begins, and
# __text a page into it.
IMAGE_TEXT = 0x00004000
IMAGE_CODE_AT = IMAGE_TEXT + 0x1000
N_ARM_THUMB_DEF = 0x0008


def _uleb(v: int) -> bytes:
    out = bytearray()
    while True:
        byte = v & 0x7F
        v >>= 7
        out.append(byte | (0x80 if v else 0))
        if not v:
            return bytes(out)


def image_binary(code: bytes, functions: list[Fn]) -> bytes:
    """An armv7 executable that holds `code` at IMAGE_CODE_AT the way the
    app's holds the same functions: in __TEXT,__text, each named by a local
    symbol (N_ARM_THUMB_DEF on a Thumb one) and listed in LC_FUNCTION_STARTS
    with its Thumb bit, as build.py leaves the table (set_thumb_starts); the
    labels inside a function are no symbol and no start, as the assembler
    leaves them. The entry is the first function. `m32run --build-image`
    converts it as the launcher converts an app: walked from those starts,
    lowered and laid out."""
    page = 0x1000
    text_size = page + -(-len(code) // page) * page
    starts = sorted(functions, key=lambda f: f.at)
    stream, prev = bytearray(), IMAGE_TEXT
    for f in starts:
        stream += _uleb(f.entry - prev)
        prev = f.entry
    stream += b"\0" * (-len(stream) % 4)
    strtab, nlist = bytearray(b"\0"), bytearray()
    for f in starts:
        nlist += struct.pack("<IBBhI", len(strtab), 0x0E, 1, N_ARM_THUMB_DEF if f.thumb else 0, f.at)
        strtab += f"_dpgen_{f.table}_{f.name}".encode() + b"\0"
    strtab += b"\0" * (-len(strtab) % 4)
    starts_off = text_size
    sym_off = starts_off + len(stream)
    str_off = sym_off + len(nlist)
    end = str_off + len(strtab)

    def segment(name: bytes, vmaddr: int, vmsize: int, fileoff: int, filesize: int, prot: int,
                sections: list[bytes]) -> bytes:
        body = b"".join(sections)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vmaddr, vmsize, fileoff, filesize, prot, prot,
                           len(sections), 0) + body

    text_section = struct.pack("<16s16s9I", b"__text", b"__TEXT", IMAGE_CODE_AT, len(code), page, 4, 0, 0,
                               0x80000400, 0, 0)
    regs = [0] * 17
    regs[15] = starts[0].entry
    cmds = (segment(b"__TEXT", IMAGE_TEXT, text_size, 0, text_size, 5, [text_section])
            + segment(b"__LINKEDIT", IMAGE_TEXT + text_size, -(-(end - text_size) // page) * page, text_size,
                      end - text_size, 1, [])
            + struct.pack("<6I", 2, 24, sym_off, len(starts), str_off, len(strtab))     # LC_SYMTAB
            + struct.pack("<4I", 0x26, 16, starts_off, len(stream))                    # LC_FUNCTION_STARTS
            + struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs))                         # LC_UNIXTHREAD
    header = struct.pack("<7I", 0xFEEDFACE, 12, 9, 2, 5, len(cmds), 0x85)
    out = bytearray(end)
    out[:len(header) + len(cmds)] = header + cmds
    out[page:page + len(code)] = code
    out[starts_off:starts_off + len(stream)] = stream
    out[sym_off:sym_off + len(nlist)] = nlist
    out[str_off:str_off + len(strtab)] = strtab
    return bytes(out)


# ------------------------------------------------------------------ the run

# The three ways the functions are run, each by the interpreter and by the
# JIT: lowered where the engine arrives in them, as a guest's copy of its
# own text is; from the app's image, walked and lowered as the launcher
# converts the app; and from that image in slices of one step, the host's
# code raising every flag between two, as the bridge's does at the end of
# each slice of a callback (kGuestSlice) -- which the app's run of a case
# reaches and a call here, a few hundred steps, never does. The second and
# the third are what the app's own run of the cases went through; a
# difference the first does not show is in the image or at a slice's end.
WAYS = (("", False, 0), (" on the app's image", True, 0), (" on the app's image in slices", True, 1))


def _routines(code: bytes, fns: dict[str, dict[str, Fn]], base: int) -> bytes:
    code += b"\0" * (-len(code) % 16)
    at = base + len(code)
    fns["_routines"] = {"getpid": Fn("getpid", "_routines", at, False, "raw", 8),
                        "strlen": Fn("strlen", "_routines", at + 8, False, "raw", 28),
                        "one_after_the_other": Fn("one_after_the_other", "_routines", at + len(ROUTINES), False,
                                                  "raw", len(ONE_AFTER_THE_OTHER))}
    return code + ROUTINES + ONE_AFTER_THE_OTHER


def replay(m32run: Path, work: Path, only: str = "", ways=WAYS) -> dict[str, dict[str, dict]]:
    """Each engine's lines, each way: {engine and way: {case: {"value": ...} or
    {"died": True}}}, the engine "interpreter" or "jit" and the way "" (lowered
    where the engine arrives), " on the app's image" or " on the app's image
    in slices"."""
    engines = {}
    assembled, at_code = assemble(work)
    for way, on_image, slices in ways:
        base = IMAGE_CODE_AT if on_image else CODE_AT
        fns = {stem: {n: Fn(f.name, f.table, f.at - CODE_AT + base, f.thumb, f.frame, f.size)
                      for n, f in table.items()} for stem, table in at_code.items()}
        code = _routines(assembled, fns, base)
        job = Job(code, base)
        if slices:
            job.slices(slices)
        for make in (integer_lines, special_lines, float_lines, memory_lines, example_lines, trap_lines):
            make(job, fns)
        (work / "job").write_bytes(job.bytes())
        args = [str(m32run), "--guest-frames", str(work / "job"), str(work / "answers")]
        if on_image:
            binary, image = work / "replay.bin", work / "replay.i32"
            binary.write_bytes(image_binary(code, [f for table in fns.values() for f in table.values()]))
            r = subprocess.run([str(m32run), "--build-image", str(binary), str(image)], capture_output=True,
                               text=True)
            if r.returncode != 0:
                raise SystemExit(f"cpu_replay: {m32run.name} --build-image failed:\n{r.stdout}{r.stderr}")
            args.append(str(image))
        r = subprocess.run(args, capture_output=True, text=True)
        if r.returncode != 0:
            raise SystemExit(f"cpu_replay: {m32run.name} --guest-frames failed:\n{r.stdout}{r.stderr}")
        for engine in ("interpreter", "jit"):
            path = work / f"answers.{engine}"
            if path.exists():
                engines[engine + way] = lines(job, job.answers(path.read_bytes()), only)
                path.unlink()
    return engines


def lines(job: Job, answers: list, only: str) -> dict[str, dict]:
    out: dict[str, dict] = {}
    dead: set[str] = set()
    groups: dict[str, list] = {}
    modes: dict[str, str] = {}
    for said, (stop, spans) in zip(job.calls, answers):
        kind, name = said[0], said[1]
        if only and not name.startswith(only):
            continue
        # A function is a step: one that does not return is the step's death,
        # and the app writes no more of it.
        if stop != RETURNED:
            dead.add(name)
            out[name] = {"died": True, "stop": STOPS[stop] if stop < len(STOPS) else str(stop)}
            continue
        if name in dead:
            continue
        if kind == "sweep":
            groups.setdefault(name, []).append((spans, said[3]))
        elif kind == "msr":
            groups.setdefault(name, []).append(spans)
        elif kind == "special":
            out[name] = {"value": finish_special(spans, said[2])}
        elif kind in ("scalar", "neon"):
            groups.setdefault(name, []).append((kind, spans, said[3]))
            modes[name] = said[2]
        elif kind == "fpscr":
            word = struct.unpack("<I", spans[0])[0]
            v = said[2]
            out[name] = {"value": {"wrote": f"0x{v:08x}", "read": f"0x{word:08x}", "kept": f"0x{word & v:08x}"}}
        elif kind == "memory":
            f, before, regs_in, mask = said[2], said[3], said[4], said[5]
            regs_out = struct.unpack("<13I", spans[0])
            after = list(struct.unpack(f"<{WB_WORDS}I", spans[1]))
            out[name] = {"value": changes(f, BUFFER_AT, before, after, regs_in, regs_out, mask)}
        elif kind == "example":
            r0 = struct.unpack_from("<I", spans[0])[0]
            apsr = struct.unpack("<I", spans[1])[0]
            v = {"r0": f"0x{r0:08x}", "apsr": f"0x{apsr:08x}"}
            if said[3]:
                v["thumb"] = said[2].thumb
            out[name] = {"value": v}
        elif kind == "trap":
            r0 = struct.unpack_from("<I", spans[0])[0]
            apsr = struct.unpack("<I", spans[1])[0]
            swap = struct.unpack("<I", spans[2])[0]
            out[name] = {"value": {"r0": f"0x{r0:08x}", "apsr": f"0x{apsr & 0xf80f0000:08x}",
                                   "swapWord": f"0x{swap:08x}", "fpscr": None, "d": {}}}
        elif kind == "tp":
            out[name] = {"value": finish_tp(name, spans)}
        elif kind == "fma":
            out_fpscr, began = struct.unpack("<2I", spans[0])
            s0 = struct.unpack_from("<I", spans[1])[0]
            out[name] = {"value": {"s0": f"0x{s0:08x}", "fpscr": f"0x{began:08x}", "after": f"0x{out_fpscr:08x}"}}
    for name, entries in groups.items():
        if name in out:
            continue
        if name.startswith(("cpu.alu.", "cpu.long.")):
            out[name] = {"value": finish_sweep(entries)}
        elif name.startswith("cpu.special."):
            out[name] = {"value": finish_msr(entries)}
        else:
            out[name] = {"value": finish_float(entries, modes[name])}
    return out


# ------------------------------------------------------------------ the device's lines

def device_lines(path: Path) -> dict[str, dict]:
    """The lines of a devprobe run (or of the kept file) a replay makes. Of a
    run of traps, the Thumb write-backs -- what changed where the function
    returned -- and the coprocessor's, VMRS's and TPIDRURW's -- what the case
    said beside the trap -- and a death where it raised a signal."""
    out = {}
    for line in path.read_text().splitlines():
        try:
            o = json.loads(line)
        except ValueError:
            continue
        name = o.get("case", "")
        trapped = name.startswith("cpu.traps.wb.t_")
        said = name.startswith(("cpu.traps.mrc_", "cpu.traps.mcr_", "cpu.traps.vmrs_", "cpu.tp.mrc_tpidrurw",
                                "cpu.tp.tpidrurw_"))
        if trapped or said:
            value = o.get("value")
            if isinstance(value, dict) and "trap" in value:
                returned = isinstance(value["trap"], dict) and value["trap"].get("returned")
                kept = value.get("changes") if trapped else {k: v for k, v in value.items() if k != "trap"}
                out[name] = {"value": kept} if returned else {"died": True}
            else:
                out[name] = {"died": True} if o.get("died") else {"value": value}
            continue
        if name.startswith(("cpu.alu.", "cpu.long.", "cpu.special.", "cpu.vfp.", "cpu.neon.", "cpu.wb.",
                            "cpu.excl.", "example.")) and name not in ("cpu.alu.inputs", "cpu.vfp.pools"):
            if name.startswith(("example.udf",)):
                continue
            out[name] = {"died": True} if o.get("died") else {"value": o.get("value")}
    return out


def kept(line: dict) -> dict:
    """A line as the kept file has it: a long line's "out" left as its FNV."""
    if "value" in line and isinstance(line["value"], dict) and "out" in line["value"] and "fnv" in line["value"]:
        v = dict(line["value"])
        del v["out"]
        return {"value": v}
    return {"died": True} if line.get("died") else line


def differs(mine: dict, device: dict) -> bool:
    if device.get("died") or mine.get("died"):
        return bool(device.get("died")) != bool(mine.get("died"))
    return kept(mine) != kept(device)


def explain(name: str, mine: dict, device: dict, show: int) -> list[str]:
    if mine.get("died") or device.get("died"):
        return [f"  device {'died' if device.get('died') else 'answered'}, "
                f"Purple Emulator {('stopped: ' + mine.get('stop', '')) if mine.get('died') else 'answered'}"]
    dv, mv = device["value"], mine["value"]
    if "out" in dv and "out" in mv:
        d, m = dv["out"].split(), mv["out"].split()
        bad = [i for i in range(max(len(d), len(m))) if (d[i] if i < len(d) else None) != (m[i] if i < len(m) else None)]
        out = [f"  {len(bad)} of {len(d)} entries differ"
               + (f"; fpscr {dv.get('fpscr')} against {mv.get('fpscr')}" if dv.get("fpscr") != mv.get("fpscr") else "")]
        for i in bad[:show]:
            out.append(f"    [{i}] device {d[i] if i < len(d) else '-'}  Purple Emulator {m[i] if i < len(m) else '-'}")
        return out
    return [f"  device          {json.dumps(dv)}", f"  Purple Emulator {json.dumps(mv)}"]


def main() -> int:
    import argparse
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("device", type=Path, help="a devprobe run of the device's, or the kept file")
    p.add_argument("--m32run", type=Path, default=HERE.parent.parent / "build/m32run-jit")
    p.add_argument("--only", default="", help="the lines whose names begin so")
    p.add_argument("--show", type=int, default=4, help="entries said of a line that differs")
    a = p.parse_args()
    if not a.m32run.exists():
        a.m32run = HERE.parent.parent / "build/m32run"
    device = device_lines(a.device)
    with tempfile.TemporaryDirectory() as tmp:
        engines = replay(a.m32run, Path(tmp), a.only)
    status = 0
    for engine, mine in engines.items():
        names = [n for n in device if n.startswith(a.only)]
        wrong = [n for n in names if differs(mine.get(n, {"died": True, "stop": "not made"}), device[n])]
        print(f"{engine}: {len(names) - len(wrong)} of {len(names)} lines as the device's")
        for n in wrong:
            print(n)
            for line in explain(n, mine.get(n, {"died": True, "stop": "not made"}), device[n], a.show):
                print(line)
        status |= bool(wrong)
    return status


if __name__ == "__main__":
    sys.exit(main())

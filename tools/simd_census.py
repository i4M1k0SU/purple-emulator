#!/usr/bin/env python3
"""Which VFP/NEON forms the guests use, and which of them the lowering drops.

An instruction `tools/m32/ir.py` does not lower becomes VFP_TODO or NEON_TODO,
and the interpreter stops the guest thread there with "SIMD not lowered". That
is a silent failure in the only sense that matters: the app draws nothing and
the log names one encoding, so the obvious repair is to add that one stem and
move on. It never converges -- one black screen was `vshl.u32`, and behind it
were another thirty forms the same app would have hit next.

So the question is asked wholesale instead. Every guest binary the tree can
reach is disassembled with the same code map the image builder uses, every
instruction the lowering would see is run through the real `IR.lower`, and what
comes back VFP_TODO/NEON_TODO/UNSUPPORTED is grouped by *form* rather than by
mnemonic. Form, because a stem that is lowered in one shape and refused in
another is exactly the gap a name list cannot show: `vshr` is lowered, and
`vshr` with a register shift amount is `vshl` under a different spelling and is
not.

The counts are per instruction, not per app, and each row names the apps it
came from so a fix can be aimed at something that will be seen.

    tools/simd_census.py                    # every app under apps/
    tools/simd_census.py APP.app [...]      # named bundles or binaries
    tools/simd_census.py --all              # lowered forms too, not just gaps
    tools/simd_census.py --swept            # and what only the sweep reached

`--swept` counts the linear sweep's finds in a table of their own. They are
owed nothing -- almost all of it is constant pools -- but the image does carry
them, flagged, and the interpreter will run one if a jump table it could not
resolve lands there, naming it in the log as unverified code when it does.

Recursive descent reaches some data too: the word after a literal pool is
taken for code, and so are the arms of a switch whose table is not in the
image. Most of what that finds lowers to something, and is never run. What it
cannot lower is set apart by one fact rather than by reading every address: an
encoding no armv7 processor executes is not an instruction of these apps,
whatever the walk says, because the hardware they shipped for would have
stopped on it too. Capstone decodes for ARMv8's AArch32, which adds
half-precision arithmetic and a few v8 forms to armv7's; those land in a table
of their own, and the first table is what is owed.
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from tools.m32 import ir as IR  # noqa: E402
from tools.m32.disassembler import CodeMap, Disassembler  # noqa: E402
from tools.m32.macho import MachO  # noqa: E402

import capstone.arm as arm  # noqa: E402

# What "not lowered" means, in the words of the op table. UNSUPPORTED is in
# here because a `v`-prefixed instruction never reaches the integer path: the
# only way one lands there is capstone's filler for an encoding with no name.
GAP_OPS = {"VFP_TODO", "NEON_TODO", "UNSUPPORTED"}

# The v8 stems capstone knows and armv7 does not: IEEE maxNum/minNum, the
# directed roundings and conversions, select, and the later dot products and
# complex arithmetic.
_V8_STEMS = {
    "vmaxnm", "vminnm", "vrinta", "vrintn", "vrintp", "vrintm", "vrintx",
    "vrintz", "vrintr", "vseleq", "vselge", "vselgt", "vselvs", "vcvta",
    "vcvtn", "vcvtp", "vcvtm", "vsdot", "vudot", "vfmal", "vfmsl", "vcmla",
    "vcadd", "vjcvt", "vins", "vmovx",
}


_LIST_REG = re.compile(r"[ds]\d+")


def not_armv7(instruction) -> str | None:
    """Why no armv7 processor executes this decoding, or None if one does.

    Half precision is the bulk of it. armv7 can convert between f16 and f32
    and do nothing else with one -- the arithmetic arrived in ARMv8.2 -- so a
    `vnmla.f16` or a `vmul.f16` in one of these binaries is a run of bytes
    that happens to decode, not something the app ever ran. Every one the
    census has met so far was text or a table of float constants.

    The other is a register list that runs past d31, which ARM leaves
    UNPREDICTABLE and no compiler writes. capstone wraps a structure store's
    list back to d0 (`vst4.16 {d30, d31, d0, d1}`) and names a table past the
    end after system registers (`vtbl.8 d0, {d30, d31, fpinst2}, d1`). Both
    were what the 191-app census still listed after everything else lowered.
    """
    if "{" in instruction.op_str:
        inside = instruction.op_str.split("{", 1)[1].split("}", 1)[0]
        names = [x.strip().split("[", 1)[0] for x in inside.split(",") if x.strip()]
        nums = [int(n[1:]) for n in names if _LIST_REG.fullmatch(n)]
        if len(nums) != len(names) or any(b <= a for a, b in zip(nums, nums[1:])):
            return "a register list past d31, which ARM leaves UNPREDICTABLE"
    stem = IR._v_stem(instruction.mnemonic)
    if stem in _V8_STEMS:
        return "ARMv8"
    dtypes = IR._dtypes(instruction.mnemonic)
    if "f16" in dtypes and not (stem in ("vcvt", "vcvtb", "vcvtt")
                                and set(dtypes) <= {"f16", "f32"}):
        return "half precision beyond a conversion to f32"
    return None


def app_binaries(bundle: Path) -> list[Path]:
    """The executable a bundle names, plus everything it ships beside it.

    A framework or dylib under Frameworks/ is guest code like any other -- it
    is disassembled, lowered and interpreted the same way -- and an app can
    carry fifteen of them, one of which is the whole Swift runtime.
    Leaving them out would report the app as using almost no SIMD when most of
    what it runs is in there.
    """
    out: list[Path] = []
    plist = bundle / "Info.plist"
    name = None
    if plist.exists():
        try:
            name = plistlib.loads(plist.read_bytes()).get("CFBundleExecutable")
        except Exception:
            name = None
    main = bundle / (name or bundle.name.removesuffix(".app"))
    if not main.is_file():
        main = bundle / bundle.name.removesuffix(".app")
    if main.is_file():
        out.append(main)
    fw = bundle / "Frameworks"
    if fw.is_dir():
        for p in sorted(fw.iterdir()):
            if p.is_file() and p.suffix == ".dylib":
                out.append(p)
            elif p.is_dir() and p.suffix == ".framework":
                inner = p / p.name.removesuffix(".framework")
                if inner.is_file():
                    out.append(inner)
    return out


def discover(roots: list[Path]) -> list[tuple[str, Path]]:
    """(app label, binary) for everything worth disassembling."""
    found: list[tuple[str, Path]] = []
    for root in roots:
        if root.is_file():
            found.append((root.name, root))
            continue
        if root.suffix == ".app":
            for b in app_binaries(root):
                found.append((root.name.removesuffix(".app"), b))
            continue
        # A directory of bundles: apps/, or a staging tree under build/.
        for sub in sorted(root.rglob("*.app")):
            # A bundle inside another bundle's Plugins is still guest code, but
            # the label should say which app carries it.
            for b in app_binaries(sub):
                found.append((sub.name.removesuffix(".app"), b))
    return found


# ------------------------------------------------------------------- forms

_LANE_RE = re.compile(r"\[(\d+)\]")


def operand_form(instruction) -> str:
    """A compact spelling of the operand shape, one character per operand.

    `q` `d` `s` are the vector/scalar register files, `r` a core register, `#`
    an immediate, `f` a floating literal, `[]` a memory operand, and `{n}` a
    register list of n entries. A trailing `@lane` marks a subscript, because
    the by-scalar forms are a different instruction wearing the same name and
    the reference lowering has been wrong about exactly that twice.
    """
    parts: list[str] = []
    listed = 0
    for op in instruction.operands:
        if op.type == arm.ARM_OP_MEM:
            parts.append("[]")
        elif op.type == arm.ARM_OP_IMM:
            parts.append("#")
        elif op.type == arm.ARM_OP_FP:
            parts.append("f")
        elif op.type == arm.ARM_OP_REG:
            kind, _ = IR._reg_class(op)
            parts.append({"s": "s", "d": "d", "q": "q", "c": "r"}.get(kind, "?"))
        else:
            parts.append("?")
    # A `{d0, d1}` list is printed by capstone as consecutive register
    # operands, so the braces are the only witness that it is one operand.
    if "{" in instruction.op_str:
        inside = instruction.op_str.split("{", 1)[1].split("}", 1)[0]
        listed = len([x for x in inside.split(",") if x.strip()])
        rest = parts[listed:]
        parts = [f"{{{listed}}}"] + rest
    form = ",".join(parts)
    braces = instruction.op_str.split("}")[0] if "}" in instruction.op_str else ""
    if "[]" in braces:
        form += "@dup"
    elif _LANE_RE.search(braces):
        form += "@lane"
    elif _LANE_RE.search(instruction.op_str):
        form += "@lane"
    if instruction.writeback:
        form += "!"
    return form


def form_key(instruction) -> tuple[str, str, str]:
    stem = IR._v_stem(instruction.mnemonic)
    dtypes = ".".join(IR._dtypes(instruction.mnemonic))
    return stem, dtypes, operand_form(instruction)


# ------------------------------------------------------------------- sweep


@dataclass
class Scan:
    """One binary's census. `gaps` is what is owed: armv7 forms the descent
    reached that the lowering refuses. `foreign` is what the descent reached
    that no armv7 processor executes, and `swept` what only the linear sweep
    found -- the last two are kept for the reader, not for the lowering."""
    seen: int = 0
    gaps: Counter = field(default_factory=Counter)
    foreign: Counter = field(default_factory=Counter)
    lowered: Counter = field(default_factory=Counter)
    swept: Counter = field(default_factory=Counter)
    example: dict = field(default_factory=dict)
    swept_example: dict = field(default_factory=dict)
    why: dict = field(default_factory=dict)


def _tally(mo, binary: Path, items, gaps: Counter, lowered: Counter,
           example: dict, foreign: Counter | None = None,
           why: dict | None = None) -> int:
    seen = 0
    for addr, instruction, thumb in items:
        if not (instruction.mnemonic.startswith("v") or instruction.mnemonic.startswith("f")):
            continue
        if instruction.id == 0:
            continue
        # A compact map holds the stored instruction without its detail, and
        # only the VFP/NEON ones are worth decoding again.
        full = getattr(instruction, "full", None)
        if full is not None:
            instruction = full()
        seen += 1
        key = form_key(instruction)
        rec = IR.lower(instruction, thumb)
        name = IR.OP_NAMES[rec.op & 0xFFFF]
        if name not in GAP_OPS:
            lowered[key] += 1
            continue
        reason = not_armv7(instruction) if foreign is not None else None
        if reason:
            foreign[key] += 1
            why.setdefault(key, reason)
        else:
            gaps[key] += 1
        if key not in example:
            try:
                raw = mo.read(addr, instruction.size)
            except ValueError:
                raw = b""
            example[key] = (binary.name, addr, raw.hex(), thumb,
                            f"{instruction.mnemonic} {instruction.op_str}")
    return seen


def scan(binary: Path, swept: bool = False) -> Scan:
    """The census of one binary; `swept` is empty unless it is asked for."""
    mo = MachO.from_file(str(binary))
    dis = Disassembler(mo)
    # Compact: the full objects of a big app's walk were more memory than the
    # Mac had, and its swap filled the disk under the survey.
    cm = CodeMap(dis, compact=True)
    # The ranking is of what recursive descent reached, never of what the
    # linear sweep found: that is almost all constant pools decoded as if they
    # were code, and a pool full of float data disassembles to a convincing
    # pile of coprocessor instructions. Counting those in would put invented
    # forms at the top of the ranking. They are counted apart, on request.
    out = Scan()
    out.seen = _tally(mo, binary, cm.sorted_items(), out.gaps, out.lowered,
                      out.example, out.foreign, out.why)
    if swept:
        reached = set(cm.instructions)
        cm.sweep_unreached()
        only = [(a, cm.instructions[a], cm.thumb_at[a])
                for a in sorted(cm.unverified) if a not in reached]
        _tally(mo, binary, only, out.swept, Counter(), out.swept_example)
    return out


def _ranking(title: str, gaps: Counter, by_app: dict, example: dict,
             why: dict | None = None) -> None:
    print(f"\n{title}")
    print(f"{'count':>7}  {'form':<34} apps")
    for key, n in gaps.most_common():
        stem, dt, form = key
        spelled = f"{stem}.{dt} {form}" if dt else f"{stem} {form}"
        apps = ", ".join(f"{a}({c})" for a, c in by_app[key].most_common())
        print(f"{n:>7}  {spelled:<34} {apps}")
        b, addr, raw, thumb, text = example[key]
        print(f"{'':>7}  e.g. {b} {addr:#x} "
              f"{'T' if thumb else 'A'} {raw} -- {text}")
        if why and key in why:
            print(f"{'':>7}  not armv7: {why[key]}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("paths", nargs="*", help="bundles, binaries or directories")
    ap.add_argument("--all", action="store_true",
                    help="list the lowered forms too")
    ap.add_argument("--csv", help="write the ranked gaps here as CSV")
    ap.add_argument("--swept", action="store_true",
                    help="count what only the linear sweep reached, apart")
    args = ap.parse_args()

    roots = [Path(p) for p in args.paths] or [ROOT / "apps", ROOT / "build/apps"]
    roots = [r for r in roots if r.exists()]
    targets = discover(roots)
    if not targets:
        print("nothing to scan", file=sys.stderr)
        return 1

    total = Scan()
    by_app: dict = defaultdict(Counter)
    foreign_by_app: dict = defaultdict(Counter)
    swept_by_app: dict = defaultdict(Counter)
    for label, binary in targets:
        try:
            one = scan(binary, args.swept)
        except Exception as e:  # a bundle may hold an arm64-only slice
            print(f"  skip {binary.name}: {e}", file=sys.stderr)
            continue
        total.seen += one.seen
        total.gaps.update(one.gaps)
        total.foreign.update(one.foreign)
        total.lowered.update(one.lowered)
        total.swept.update(one.swept)
        for k, v in one.gaps.items():
            by_app[k][label] += v
        for k, v in one.foreign.items():
            foreign_by_app[k][label] += v
        for k, v in one.swept.items():
            swept_by_app[k][label] += v
        for k, v in one.example.items():
            total.example.setdefault(k, v)
        for k, v in one.swept_example.items():
            total.swept_example.setdefault(k, v)
        for k, v in one.why.items():
            total.why.setdefault(k, v)
        tail = (f", {sum(one.swept.values()):,} more swept-only"
                if args.swept else "")
        print(f"  {label}/{binary.name}: {one.seen:,} vfp+neon, "
              f"{sum(one.gaps.values()):,} not lowered, "
              f"{sum(one.foreign.values()):,} not armv7{tail}", file=sys.stderr)

    owed, foreign = total.gaps, total.foreign
    print(f"\n{total.seen:,} VFP/NEON instructions, "
          f"{sum(total.lowered.values()):,} lowered, {sum(owed.values()):,} not "
          f"({len(owed)} distinct forms), and {sum(foreign.values()):,} more "
          f"in {len(foreign)} forms that are not armv7 instructions")

    _ranking("reached by recursive descent:", owed, by_app, total.example)
    if foreign:
        _ranking("reached, but no armv7 processor executes them -- bytes the "
                 "walk read as code, owed nothing:", foreign, foreign_by_app,
                 total.example, total.why)
    if args.swept:
        _ranking(f"swept only -- {sum(total.swept.values()):,} in "
                 f"{len(total.swept)} forms, owed nothing:",
                 total.swept, swept_by_app, total.swept_example)

    if args.all:
        print(f"\nlowered:\n{'count':>7}  form")
        for key, n in total.lowered.most_common():
            stem, dt, form = key
            spelled = f"{stem}.{dt} {form}" if dt else f"{stem} {form}"
            print(f"{n:>7}  {spelled}")

    if args.csv:
        rows = ["count,stem,dtypes,form,apps,example"]
        for key, n in owed.most_common():
            stem, dt, form = key
            apps = "; ".join(f"{a}({c})" for a, c in by_app[key].most_common())
            rows.append(f'{n},{stem},{dt},"{form}","{apps}",'
                        f'{total.example[key][2]}')
        Path(args.csv).write_text("\n".join(rows) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

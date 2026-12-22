"""What does the interpreter/recompiler actually have to implement?

Ranks every instruction form in the image by how much code it covers, so the
semantics work can be done in payoff order instead of alphabetically. The
cumulative column answers the question that matters: how many rules until the
guest runs?
"""

from __future__ import annotations

import argparse
import collections
import sys

from .disassembler import Disassembler, operand_shape
from .macho import MachO

# Coarse buckets. An instruction's bucket decides which part of the runtime has
# to grow to support it.
GROUPS: list[tuple[str, tuple[str, ...]]] = [
    ("move", ("mov", "movs", "movw", "movt", "mvn", "mrs", "msr")),
    ("alu", ("add", "adds", "adc", "sub", "subs", "sbc", "rsb", "rsc", "and", "orr",
             "eor", "bic", "orn", "cmp", "cmn", "tst", "teq", "neg")),
    ("shift", ("lsl", "lsr", "asr", "ror", "rrx")),
    ("mul", ("mul", "mla", "mls", "umull", "umlal", "umaal", "smull", "smlal", "smul",
             "smulbb", "smultb", "smulbt", "smultt", "smmul", "sdiv", "udiv")),
    ("bitfield", ("ubfx", "sbfx", "bfi", "bfc", "clz", "rev", "rev16", "revsh",
                  "rbit", "uxtb", "uxth", "sxtb", "sxth", "uxtab", "sxtab", "pkhbt")),
    ("load", ("ldr", "ldrb", "ldrh", "ldrsb", "ldrsh", "ldrd", "ldm", "ldmib",
              "ldmda", "ldmdb", "pop", "ldrex", "ldrexb")),
    ("store", ("str", "strb", "strh", "strd", "stm", "stmib", "stmda", "stmdb",
               "push", "strex", "strexb")),
    ("branch", ("b", "bl", "blx", "bx", "cbz", "cbnz", "tbb", "tbh", "it")),
    ("vfp", ("vmov", "vldr", "vstr", "vadd", "vsub", "vmul", "vdiv", "vcmp",
             "vcmpe", "vcvt", "vabs", "vneg", "vsqrt", "vmrs", "vmsr", "vpush",
             "vpop", "vnmul", "vmla", "vmls", "vnmls")),
    ("neon", ("vld1", "vld2", "vld3", "vld4", "vst1", "vst2", "vst3", "vst4",
              "vorr", "vand", "vbic", "veor", "vdup", "vext", "vrhadd", "vaddl",
              "vmull", "vshl", "vshr", "vzip", "vuzp", "vtrn", "vrev64", "vmax",
              "vmin", "vpadd", "vqadd", "vtbl", "vbsl", "vceq", "vcge", "vcgt")),
    ("sync", ("dmb", "dsb", "isb", "clrex", "svc", "bkpt", "nop", "pld", "yield")),
]

_GROUP_OF: dict[str, str] = {}
for _name, _mnems in GROUPS:
    for _m in _mnems:
        _GROUP_OF[_m] = _name


def group_of(mnemonic: str) -> str:
    base = mnemonic.split(".")[0]
    if base in _GROUP_OF:
        return _GROUP_OF[base]
    # strip a trailing condition code (addeq, ldrne, ...)
    for cc in ("eq", "ne", "cs", "hs", "cc", "lo", "mi", "pl", "vs", "vc",
               "hi", "ls", "ge", "lt", "gt", "le"):
        if base.endswith(cc) and base[: -len(cc)] in _GROUP_OF:
            return _GROUP_OF[base[: -len(cc)]]
        if base.endswith(cc + "s") and base[: -len(cc) - 1] in _GROUP_OF:
            return _GROUP_OF[base[: -len(cc) - 1]]
    if base.startswith("v"):
        return "neon"
    return "other"


def strip_cond(mnemonic: str) -> str:
    """add.w / addeq / addseq -> add. Condition and width are handled uniformly
    by the lowering, so they must not split a form into separate rules."""
    base = mnemonic.split(".")[0]
    if base in _GROUP_OF:
        return base
    for cc in ("eq", "ne", "cs", "hs", "cc", "lo", "mi", "pl", "vs", "vc",
               "hi", "ls", "ge", "lt", "gt", "le"):
        if base.endswith(cc):
            stem = base[: -len(cc)]
            if stem in _GROUP_OF or (stem.endswith("s") and stem[:-1] in _GROUP_OF):
                return stem
    return base


def report(path: str, top: int, by_group: bool) -> None:
    mo = MachO.from_file(path)
    dis = Disassembler(mo)

    forms = collections.Counter()
    groups = collections.Counter()
    mnemonics = collections.Counter()
    total = 0
    undecodable = 0

    for _fn, instruction in dis:
        if instruction.id == 0:
            undecodable += 1
            continue
        total += 1
        stem = strip_cond(instruction.mnemonic)
        g = group_of(instruction.mnemonic)
        groups[g] += 1
        mnemonics[stem] += 1
        try:
            shape = operand_shape(dis.cs, instruction)
        except Exception:
            shape = "?"
        forms[(g, stem, shape)] += 1

    print(f"{total:,} instructions decoded from {len(dis.functions):,} functions")
    if undecodable:
        print(f"{undecodable:,} bytes could not be decoded (skipdata)")

    print("\n\033[1mby group\033[0m")
    for g, n in groups.most_common():
        print(f"  {g:<10} {n:>8,}  {100.0 * n / total:5.1f}%")

    if by_group:
        print("\n\033[1mmnemonics per group\033[0m")
        per_group: dict[str, collections.Counter] = collections.defaultdict(
            collections.Counter
        )
        for (g, stem, _shape), n in forms.items():
            per_group[g][stem] += n
        for g, _n in groups.most_common():
            items = per_group[g].most_common()
            print(f"  {g} ({len(items)} mnemonics)")
            print("    " + ", ".join(f"{m}:{c:,}" for m, c in items[:24]))
            if len(items) > 24:
                print(f"    ... {len(items) - 24} more")

    print(f"\n\033[1mtop {top} instruction forms (mnemonic + operand shape)\033[0m")
    print(f"  {'#':>5} {'count':>8} {'cum%':>6}  {'group':<9} form")
    cum = 0
    for i, ((g, stem, shape), n) in enumerate(forms.most_common(top), 1):
        cum += n
        print(f"  {i:>5} {n:>8,} {100.0 * cum / total:5.1f}%  {g:<9} {stem} {shape}")

    print(f"\n\033[1mcoverage curve\033[0m ({len(forms):,} distinct forms total)")
    ordered = forms.most_common()
    cum = 0
    marks = [50, 75, 90, 95, 99, 99.9]
    mi = 0
    for i, (_k, n) in enumerate(ordered, 1):
        cum += n
        pct = 100.0 * cum / total
        while mi < len(marks) and pct >= marks[mi]:
            print(f"  {marks[mi]:>5}% of instructions <- {i} forms")
            mi += 1
    # what remains after dropping SIMD, which the first milestone can skip
    int_total = total - groups["neon"] - groups["vfp"]
    int_forms = [k for k in forms if k[0] not in ("neon", "vfp")]
    print(
        f"\n  integer-only subset: {int_total:,} instructions "
        f"({100.0 * int_total / total:.1f}%) in {len(int_forms):,} forms"
    )


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="m32-isa", description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("-n", "--top", type=int, default=40)
    ap.add_argument("-g", "--groups", action="store_true",
                    help="list the mnemonics inside each group")
    args = ap.parse_args(argv)
    report(args.binary, args.top, args.groups)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

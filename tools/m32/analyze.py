"""Feasibility report for a 32-bit iOS binary.

Answers the questions that decide the Purple Emulator design:
  * how much code is there, and how much of it is statically reachable?
  * how many indirect branches must the runtime dispatch table cover?
  * which native ObjC classes get subclassed (native->guest bridge work)?
  * how wide is the framework API surface (guest->native bridge work)?
"""

from __future__ import annotations

import argparse
import collections
import sys

from . import constants as C
from .macho import MachO
from .objc32 import ObjCImage


def human(n: int) -> str:
    if n < 1024:
        return f"{n}B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f}KB"
    return f"{n / (1024 * 1024):.1f}MB"


def hdr(title: str) -> None:
    print(f"\n\033[1m== {title} ==\033[0m")


# ---------------------------------------------------------------- thumb map


def build_thumb_map(mo: MachO, objc: ObjCImage) -> dict[int, bool]:
    """address -> is_thumb, in increasing order of authority.

    LC_FUNCTION_STARTS wins: it carries the Thumb flag in the low bit of every
    entry and survives stripping, so it covers the whole image on its own.
    """
    out: dict[int, bool] = {}
    for s in mo.symbols:
        if s.is_stab or s.is_undefined or not s.name:
            continue
        out[s.value & ~1] = s.is_thumb
    for c in objc.classes:
        for m in c.methods + c.class_methods:
            out[m.addr] = m.is_thumb
    for cat in objc.categories:
        for m in cat.methods + cat.class_methods:
            out[m.addr] = m.is_thumb
    for addr in mo.function_starts:
        out[addr] = addr in mo.thumb_functions
    return out


# ------------------------------------------------------------ code analysis


def analyse_code(mo: MachO, objc: ObjCImage, verbose: bool = False) -> dict:
    try:
        import capstone as cs
    except ImportError:
        print("capstone not installed; skipping code analysis", file=sys.stderr)
        return {}

    text = mo.section("__TEXT", "__text")
    if text is None:
        return {}

    thumb_map = build_thumb_map(mo, objc)
    thumb_known = sum(1 for v in thumb_map.values() if v)
    default_thumb = thumb_known * 2 >= len(thumb_map) if thumb_map else True

    md_arm = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_ARM)
    md_thumb = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)
    for md in (md_arm, md_thumb):
        md.detail = True
        md.skipdata = True

    # data-in-code regions: literal pools and jump tables embedded in __text.
    # Expanded to an address set because we test every decoded instruction.
    text_seg = mo.segment("__TEXT")
    dice_addrs: set[int] = set()
    dice_bytes = 0
    for d in mo.dice:
        va = text_seg.vmaddr + d.offset  # dice offsets are file offsets == va - vmaddr
        dice_addrs.update(range(va, va + d.length))
        dice_bytes += d.length

    funcs = [a for a in mo.function_starts if text.addr <= a < text.addr + text.size]
    funcs.sort()
    text_end = text.addr + text.size
    bounds = {f: (funcs[i + 1] if i + 1 < len(funcs) else text_end)
              for i, f in enumerate(funcs)}

    stats = collections.Counter()
    indirect_sites: list[tuple[int, str]] = []
    branch_targets: set[int] = set()
    neon_mnemonics = collections.Counter()
    covered = 0

    IND_MNEM = {"bx", "blx", "bxj"}
    for fn in funcs:
        end = bounds[fn]
        is_thumb = thumb_map.get(fn, default_thumb)
        md = md_thumb if is_thumb else md_arm
        try:
            code = mo.read(fn, end - fn)
        except ValueError:
            continue
        stats["funcs"] += 1
        stats["thumb_funcs" if is_thumb else "arm_funcs"] += 1
        for instruction in md.disasm(code, fn):
            if instruction.address in dice_addrs:
                continue
            if instruction.id == 0:  # skipdata filler — no operand detail available
                stats["undecodable"] += 1
                continue
            stats["instructions"] += 1
            covered += instruction.size
            m = instruction.mnemonic
            base = m.split(".")[0]

            # Control flow. `bx lr` and `pop {...,pc}` are returns, not
            # computed branches — the recompiler emits a plain `return` for
            # them, so they must not inflate the dispatch-table estimate.
            if base in IND_MNEM and instruction.operands:
                op = instruction.operands[0]
                if op.type != cs.arm.ARM_OP_REG:
                    stats["direct_branches"] += 1
                    _add_target(branch_targets, instruction)
                elif base == "bx" and op.reg == cs.arm.ARM_REG_LR:
                    stats["returns"] += 1
                else:
                    stats["indirect_branches"] += 1
                    stats["indirect_calls" if base == "blx" else "indirect_jumps"] += 1
                    if verbose:
                        indirect_sites.append((instruction.address, f"{m} {instruction.op_str}"))
            elif base in ("b", "bl"):
                if instruction.operands and instruction.operands[0].type == cs.arm.ARM_OP_IMM:
                    stats["direct_branches"] += 1
                    _add_target(branch_targets, instruction)
                else:
                    stats["indirect_branches"] += 1
                    stats["indirect_jumps"] += 1
            elif base in ("tbb", "tbh"):
                stats["jump_tables"] += 1
            elif base in ("pop", "ldm", "ldmib", "ldmda", "ldmdb") and "pc" in instruction.op_str:
                stats["returns"] += 1
            elif base in ("ldr", "mov") and instruction.op_str.startswith("pc,"):
                stats["indirect_branches"] += 1
                stats["pc_writes"] += 1
                if verbose:
                    indirect_sites.append((instruction.address, f"{m} {instruction.op_str}"))

            # NEON / VFP usage: SIMD register operands
            if any(
                op.type == cs.arm.ARM_OP_REG
                and cs.arm.ARM_REG_D0 <= op.reg <= cs.arm.ARM_REG_D31
                for op in instruction.operands
            ) or m.startswith("v"):
                stats["simd_instructions"] += 1
                neon_mnemonics[base] += 1

    stats["text_size"] = text.size
    stats["covered"] = covered
    stats["dice_bytes"] = dice_bytes
    return {
        "stats": stats,
        "neon": neon_mnemonics,
        "indirect_sites": indirect_sites,
        "default_thumb": default_thumb,
        "n_funcs": len(funcs),
    }


def _add_target(targets: set[int], instruction) -> None:
    import capstone as cs

    if instruction.operands and instruction.operands[0].type == cs.arm.ARM_OP_IMM:
        targets.add(instruction.operands[0].imm & ~1)


# ---------------------------------------------------------------- reporting


def report(path: str, *, verbose: bool = False, list_sel: bool = False) -> None:
    mo = MachO.from_file(path)
    objc = ObjCImage(mo)

    hdr("binary")
    print(f"path        : {path}")
    universal = f"  (slice of {', '.join(mo.fat_archs)})" if mo.fat_archs else ""
    print(f"arch        : {mo.arch}  (cpusubtype {mo.cpusubtype}){universal}")
    print(f"filetype    : {mo.filetype}   flags: {' '.join(mo.flag_names)}")
    print(f"min iOS     : {mo.min_os}   built with SDK {mo.sdk}")
    print(f"entry       : {mo.entry:#x}" if mo.entry else "entry       : ?")
    if mo.encryption:
        off, size, cid = mo.encryption
        state = "\033[31mENCRYPTED\033[0m" if cid else "\033[32mdecrypted\033[0m"
        print(f"FairPlay    : cryptid={cid} ({state}) off={off:#x} size={size:#x}")
    print(f"uuid        : {mo.uuid.hex() if mo.uuid else '-'}")

    hdr("segments")
    for seg in mo.segments:
        print(
            f"  {seg.segname:<12} vm {seg.vmaddr:#010x}+{seg.vmsize:<9} "
            f"file {seg.fileoff:#x}+{seg.filesize}"
        )
        for s in seg.sections:
            print(f"      {s.sectname:<20} {s.addr:#010x} {human(s.size):>10}")

    # ---- imports
    hdr("imports")
    undef = [s for s in mo.symbols if s.is_undefined and s.name and not s.is_stab]
    by_lib: dict[str, list[str]] = collections.defaultdict(list)
    for s in undef:
        ordinal = s.library_ordinal
        if 1 <= ordinal <= len(mo.dylibs):
            lib = mo.dylibs[ordinal - 1].rsplit("/", 1)[-1]
        else:
            lib = f"<ordinal {ordinal}>"
        by_lib[lib].append(s.name)
    print(f"{len(undef)} undefined symbols across {len(by_lib)} libraries")
    for lib, syms in sorted(by_lib.items(), key=lambda kv: -len(kv[1])):
        weak = " (weak)" if any(
            i + 1 in mo.weak_dylibs and d.endswith(lib)
            for i, d in enumerate(mo.dylibs)
        ) else ""
        print(f"  {len(syms):>4}  {lib}{weak}")
        if verbose:
            for name in sorted(syms):
                print(f"          {name}")

    # ---- objc
    hdr("objective-c")
    n_methods = sum(len(c.methods) + len(c.class_methods) for c in objc.classes)
    n_cat_methods = sum(len(c.methods) + len(c.class_methods) for c in objc.categories)
    n_ivars = sum(len(c.ivars) for c in objc.classes)
    ii = mo.section("__DATA", "__objc_imageinfo")
    arc = "unknown"
    if ii:
        flags = int.from_bytes(mo.section_data(ii)[4:8], "little")
        arc = "ARC" if flags & (1 << 6) else "MRR (non-ARC)"
    print(f"guest classes    : {len(objc.classes)}  ({len(objc.nonlazy_classes)} non-lazy, +load)")
    print(f"guest methods    : {n_methods} (+{n_cat_methods} in {len(objc.categories)} categories)")
    print(f"guest ivars      : {n_ivars}")
    print(f"selector refs    : {len(objc.selectors)}")
    print(f"memory model     : {arc}")

    sub = objc.subclassed_native_classes()
    print(f"\nnative classes subclassed by guest: {len(sub)}")
    print("  (each needs a synthesised native class + IMP trampolines)")
    for native, guests in sub.items():
        print(f"    {native:<28} <- {', '.join(guests)}")

    ext = set(objc.external_classrefs) | set(objc.external_superrefs)
    print(f"\nnative classes referenced (+[Cls ...] / alloc): {len(ext)}")
    print("    " + ", ".join(sorted(ext)))

    guest_sels = set()
    for c in objc.classes:
        guest_sels |= {m.name for m in c.methods + c.class_methods}
    for c in objc.categories:
        guest_sels |= {m.name for m in c.methods + c.class_methods}
    native_sels = [s for s in objc.selectors if s not in guest_sels]
    print(
        f"\nselectors not implemented by guest: {len(native_sels)} / {len(objc.selectors)}"
    )
    print("  -> upper bound on the guest->native method surface to marshal")
    if list_sel:
        for s in native_sels:
            print(f"    {s}")

    # ---- code
    hdr("code")
    text = mo.section("__TEXT", "__text")
    print(f"__text           : {human(text.size)} at {text.addr:#x}")
    print(f"function starts  : {len(mo.function_starts)} "
          f"(from {mo.function_starts_source})")
    dice_by_kind = collections.Counter(d.kind_name for d in mo.dice)
    print(f"LC_DATA_IN_CODE  : {len(mo.dice)} entries  {dict(dice_by_kind)}")
    print(f"rebases          : {len(mo.rebases())}")
    binds = mo.binds()
    print(
        f"binds            : {len(binds)} "
        f"({sum(1 for b in binds if b.lazy)} lazy, "
        f"{sum(1 for b in binds if b.weak)} weak)"
    )
    print(f"__mod_init_func  : {_count_ptrs(mo, '__mod_init_func')} C++ static ctors")

    res = analyse_code(mo, objc, verbose=verbose)
    if res:
        st = res["stats"]
        cov = 100.0 * st["covered"] / st["text_size"]
        print(f"\ndisassembled     : {st['instructions']:,} instructions, {cov:.1f}% of __text")
        print(
            f"  ARM / Thumb    : {st['arm_funcs']} ARM, {st['thumb_funcs']} Thumb "
            f"(default assumed: {'Thumb' if res['default_thumb'] else 'ARM'})"
        )
        print(f"  direct branch  : {st['direct_branches']:,}")
        print(f"  returns        : {st['returns']:,}  (bx lr / pop pc)")
        print(f"  tbb/tbh tables : {st['jump_tables']:,}  (resolved via LC_DATA_IN_CODE)")
        print(
            f"  indirect branch: {st['indirect_branches']:,}  "
            f"= {st['indirect_calls']:,} blx reg + {st['indirect_jumps']:,} bx reg "
            f"+ {st['pc_writes']:,} pc writes"
        )
        ratio = 100.0 * st["indirect_branches"] / max(1, st["instructions"])
        print(f"                   {ratio:.2f}% of instructions -> runtime dispatch table")
        print(f"  SIMD/VFP       : {st['simd_instructions']:,} instructions")
        top = res["neon"].most_common(15)
        if top:
            print("    top SIMD mnemonics: " + ", ".join(f"{m}({n})" for m, n in top))
        if verbose and res["indirect_sites"]:
            print("\n  indirect branch sites:")
            for addr, txt in res["indirect_sites"][:200]:
                print(f"    {addr:#010x}  {txt}")


def _count_ptrs(mo: MachO, sectname: str) -> int:
    sec = mo.section("__DATA", sectname)
    return sec.size // 4 if sec else 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="m32-analyze", description=__doc__)
    ap.add_argument("binary", help="path to a thin armv7 Mach-O executable")
    ap.add_argument("-v", "--verbose", action="store_true",
                    help="list every import and indirect branch site")
    ap.add_argument("--selectors", action="store_true",
                    help="list all selectors not implemented by the guest")
    args = ap.parse_args(argv)
    report(args.binary, verbose=args.verbose, list_sel=args.selectors)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

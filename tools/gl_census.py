#!/usr/bin/env python3
"""Which GL surface the guests actually use, and which of it this side answers.

The same question the SIMD census asks, one layer up. A GL entry point nothing
here answers is a bridged symbol that traps and is declined, and the app draws
nothing or draws it wrong -- but unlike a missing instruction it says so only
if somebody happens to be reading the log, so the obvious repair is to add the
one function the log named and move on. That never converges either: one
white screen was `glDisable(GL_LIGHTING)`, and the fix that mattered was not
adding GL_LIGHTING but noticing that *every* ES 1.1 enum forwarded to an ES 2.0
driver raises GL_INVALID_ENUM, and that GL errors are sticky, so the next
caller of glGetError takes the blame.

So both halves are counted wholesale:

  the entry points -- every gl*/EAGL symbol each guest binary imports, against
  what gles_bridge.mm answers and what gl_dispatch.h routes to the two
  backends. Three states: answered, forwarded to the real driver only, or not
  answered at all.

  the enums -- the constants each app actually passes. A guest of this era
  loads them as immediates (`movw r0, #0xde1`), so the value that reaches
  glEnable is usually visible in the instruction before the call. That is the
  half a symbol list cannot show: `glEnable` is answered, and `glEnable`
  with GL_LIGHTING is a different question.

The enum half is deliberately conservative. It reports what it can prove --
an immediate written into the argument register with nothing between it and
the call -- and says how many call sites it could not read, so a low count is
visible as low confidence rather than as an absence.

    tools/gl_census.py                     # every app under apps/
    tools/gl_census.py APP.app [...]       # named bundles or binaries
    tools/gl_census.py --enums             # the enum half as well (slower)
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from tools.m32.macho import MachO  # noqa: E402

# The census shares its idea of "what is a guest binary" with the SIMD one;
# importing it keeps the two answering for the same set of files.
from tools.simd_census import app_binaries, discover  # noqa: E402
from tools.source_unit import read_unit  # noqa: E402


# ------------------------------------------------------------------ what we answer

# A symbol gles_bridge.mm names in its dispatch chain. Read out of the source
# rather than listed here, because a list here would be a second place to
# forget: the file is the only record of what is really answered, and it moves
# every time a bridge is added.
_ANSWERS_RE = re.compile(r'sym == "(_(?:gl|EAGL|egl)\w*)"')

# An entry point gl_dispatch.h routes, which is what decides whether Metal can
# answer it at all. Anything outside this list reaches the real driver even
# when Metal is up -- which is not wrong, but it is worth knowing, because a
# frame that mixes the two is a frame nobody has thought about.
_ROUTED_RE = re.compile(r"^\s*\w[\w ]*\bios32_(gl\w+)\(", re.M)


def bridged_symbols(root: Path) -> set[str]:
    src = read_unit(root / "core/src/bridge/gles_bridge.mm")
    return set(_ANSWERS_RE.findall(src))


def routed_symbols(root: Path) -> set[str]:
    hdr = read_unit(root / "core/include/ios32/gl_dispatch.h")
    return {"_" + n for n in _ROUTED_RE.findall(hdr)}


# ------------------------------------------------------------------ what they import

# `gl` followed by a capital, not `gl` followed by anything. The looser form
# this started as reported an app's own symbols as unanswered GL entry
# points -- a `_globalinit_..._func5` and its `_token5` twin, which are a
# compiler's static-initialiser names and begin `_gl` by accident.
# Two rows in a table of 34, and the table's own headline number. Every real
# entry point in ES 1.1, ES 2.0, ES 3.0 and every extension is `gl` or `egl`
# followed by an upper-case letter, and EAGL is a prefix in its own right.
_GL_RE = re.compile(r"^_(?:gl[A-Z]|EAGL|egl[A-Z])")


def gl_imports(binary: Path) -> set[str]:
    """Every GL-ish symbol this binary imports.

    Imports rather than every symbol it mentions: a static library linked into
    the app brings its own definitions, and those are guest code that will be
    interpreted like any other. What matters here is the boundary -- the names
    that leave the image and land in a trap.
    """
    try:
        mo = MachO.from_file(binary)
    except Exception:
        return set()
    out: set[str] = set()
    for b in mo.binds():
        name = getattr(b, "symbol", None) or getattr(b, "name", None)
        if name and _GL_RE.match(name):
            out.add(name)
    # A binary of this age may bind lazily through the indirect symbol table
    # rather than through the bind opcodes; binds() already folds both in, so
    # the undefined symbols are read as well only to catch a name that is
    # imported and never called through a slot -- rare, and cheap to include.
    for s in mo.symbols:
        name = getattr(s, "name", "")
        if name and _GL_RE.match(name) and not getattr(s, "value", 0):
            out.add(name)
    return out


# ------------------------------------------------------------------- the enums

# Every GL_* constant the SDK defines, so a number can be reported under the
# name the app's author wrote. Read out of the headers rather than listed here
# for the same reason the answered set is read out of the source: a list here
# would go stale, and a stale name on a census row is worse than a bare number.
def gl_enum_names() -> dict[int, list[str]]:
    import subprocess
    sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    names: dict[int, list[str]] = defaultdict(list)
    if not sdk:
        return names
    hdrs = Path(sdk) / "System/Library/Frameworks/OpenGLES.framework/Headers"
    define = re.compile(r"^#define\s+(GL_\w+)\s+0x([0-9A-Fa-f]+)")
    for h in sorted(hdrs.rglob("*.h")):
        for line in h.read_text(errors="replace").splitlines():
            m = define.match(line)
            if m:
                v = int(m.group(2), 16)
                if m.group(1) not in names[v]:
                    names[v].append(m.group(1))
    return names


def gl_enum_parameters() -> dict[str, set[int]]:
    """symbol -> which of its parameters are declared GLenum.

    Without this the walk-back reports whatever happened to be left in r1-r3
    from the *previous* call's argument set-up: glEnable takes one argument and
    the census was printing four, three of them belonging to somebody else. The
    declarations are the only thing that says how many there are and which of
    them are enums at all -- a GLfloat argument holding 0xbf800000 is -1.0 and
    is not a constant anybody named.

    Read from the same headers the values come from, so the two halves cannot
    disagree.
    """
    import subprocess
    sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    out: dict[str, set[int]] = {}
    if not sdk:
        return out
    hdrs = Path(sdk) / "System/Library/Frameworks/OpenGLES.framework/Headers"
    # The parameter list is not the end of the declaration: an availability
    # macro sits between it and the semicolon --
    #   GL_API void GL_APIENTRY glEnable (GLenum cap) OPENGLES_DEPRECATED(...);
    # -- and requiring `);` found two prototypes out of several hundred, which
    # left every symbol looking like "arity unknown" and put the neighbouring
    # call's registers back in the report.
    proto = re.compile(r"\b(gl[A-Z]\w*)\s*\(([^;)]*)\)[^;]*;")
    for h in sorted(hdrs.rglob("*.h")):
        text = h.read_text(errors="replace")
        for m in proto.finditer(text):
            name, params = m.group(1), m.group(2).strip()
            if params in ("void", ""):
                out.setdefault("_" + name, set())
                continue
            which = set()
            for i, one in enumerate(params.split(",")):
                if re.search(r"\bGLenum\b", one) and "*" not in one:
                    which.add(i)
            out.setdefault("_" + name, set()).update(which)
    return out


def stub_map(mo: MachO) -> dict[int, str]:
    """Stub address -> the symbol it stands for, for the GL names only."""
    out: dict[int, str] = {}
    ind, syms = mo.indirect_symbols, mo.symbols
    for s in mo.stub_sections():
        size = s.reserved2
        if not size:
            continue
        for i in range(s.size // size):
            k = s.reserved1 + i
            if k >= len(ind):
                break
            idx = ind[k]
            name = syms[idx].name if idx < len(syms) else ""
            if name and _GL_RE.match(name):
                out[s.addr + i * size] = name
    return out


# How far back a constant is looked for. An enum is loaded into its register
# within a handful of instructions of the call in every compiler output of this
# era -- the argument set-up is the last thing before the branch -- and reading
# further back starts finding constants that belong to the call before.
_LOOKBACK = 10


def enum_arguments(binary: Path, want: set[str],
                   params: dict[str, set[int]]) -> tuple[dict, Counter, Counter]:
    """(symbol -> {arg index -> Counter of values}, calls read, calls not read).

    Conservative by construction: a value is reported only when an immediate is
    written into the argument register and nothing between that write and the
    call touches the register again. Everything else is counted as unread, so a
    thin result reads as low confidence rather than as an absence.
    """
    from tools.m32.disassembler import CodeMap, Disassembler
    import capstone.arm as arm

    mo = MachO.from_file(str(binary))
    stubs = stub_map(mo)
    if not stubs:
        return {}, Counter(), Counter()
    dis = Disassembler(mo)
    cm = CodeMap(dis)
    items = cm.sorted_items()

    found: dict[str, dict[int, Counter]] = defaultdict(lambda: defaultdict(Counter))
    read: Counter = Counter()
    unread: Counter = Counter()

    for n, (addr, instruction, thumb) in enumerate(items):
        if not instruction.mnemonic.startswith("bl"):
            continue
        ops = instruction.operands
        if not ops or ops[0].type != arm.ARM_OP_IMM:
            continue
        target = ops[0].imm & ~1
        sym = stubs.get(target) or stubs.get(ops[0].imm)
        if not sym or (want and sym not in want):
            continue
        # Walk back, newest first, keeping the first thing that writes each of
        # r0-r3. A movw/movt pair builds one value in two instructions, so the
        # high half is remembered until its partner is seen.
        state: dict[int, int] = {}
        high: dict[int, int] = {}
        settled: dict[int, int] = {}
        for back in range(1, _LOOKBACK + 1):
            if n - back < 0:
                break
            _, prev, _ = items[n - back]
            pops = prev.operands
            if not pops or pops[0].type != arm.ARM_OP_REG:
                continue
            rd = pops[0].reg - arm.ARM_REG_R0
            if not (0 <= rd <= 3) or rd in settled:
                continue
            m = prev.mnemonic
            if m.startswith("movt") and len(pops) > 1 and pops[1].type == arm.ARM_OP_IMM:
                high[rd] = pops[1].imm & 0xFFFF
            elif (m.startswith("movw") or m.startswith("mov")) and len(pops) > 1 \
                    and pops[1].type == arm.ARM_OP_IMM:
                settled[rd] = (pops[1].imm & 0xFFFF) | (high.pop(rd, 0) << 16)
            else:
                # Anything else that writes the register hides whatever was
                # there; the argument is not readable from here.
                settled[rd] = None
        take = params.get(sym)
        for rd in range(4):
            v = settled.get(rd)
            if v is None:
                continue
            # Only a parameter the declaration calls GLenum. An unknown symbol
            # (an extension this SDK no longer ships) keeps every register, so
            # it is visible rather than silently empty.
            if take is not None and rd not in take:
                continue
            found[sym][rd][v] += 1
        read[sym] += 1
        if not any(settled.get(r) is not None for r in range(4)):
            unread[sym] += 1
    return found, read, unread


# ------------------------------------------------------------------- reporting


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="*", type=Path)
    ap.add_argument("--all", action="store_true",
                    help="answered entry points too, not just the gaps")
    ap.add_argument("--enums", action="store_true",
                    help="the constants each app passes, as well (slower)")
    ap.add_argument("--only", default="",
                    help="restrict the enum half to these symbols, comma separated")
    args = ap.parse_args(argv)

    roots = args.paths or [ROOT / "apps"]
    answers = bridged_symbols(ROOT)
    routed = routed_symbols(ROOT)

    per_symbol: dict[str, set[str]] = defaultdict(set)
    apps: set[str] = set()
    for label, binary in discover(roots):
        apps.add(label)
        for sym in gl_imports(binary):
            per_symbol[sym].add(label)

    if not per_symbol:
        print("no GL imports found; is apps/ staged?")
        return 0

    def state(sym: str) -> str:
        # The OES spelling is answered under the core name.
        #
        # Framebuffer objects arrived in ES 1.1 as an extension and were folded
        # into ES 2.0 unchanged, so gles_bridge.mm strips the suffix and
        # retries -- same arguments, same meaning, only the name moved. A
        # census that did not model that reported thirteen entry points as
        # missing which sixteen apps use on every frame and which have worked
        # since before any of this was written. It is the same rule this
        # project applies to its own diagnostics: an assertion in a report has
        # to check its own claim, or it inverts the investigation it was
        # written to guide.
        core = sym[:-3] if sym.endswith("OES") and len(sym) > 3 else None
        if sym in answers or (core and core in answers):
            here = sym if sym in answers else core
            return "answered" if here in routed else "answered, driver only"
        if sym in routed or (core and core in routed):
            return "routed, not decoded"
        return "NOT ANSWERED"

    rows = sorted(per_symbol.items(), key=lambda kv: (-len(kv[1]), kv[0]))
    gaps = [(s, a) for s, a in rows if state(s) == "NOT ANSWERED"]

    print(f"--- {len(per_symbol)} GL entry points across {len(apps)} apps")
    print(f"    {len(rows) - len(gaps)} answered, {len(gaps)} not\n")

    def show(title: str, items: list[tuple[str, set[str]]]) -> None:
        if not items:
            return
        print(title)
        for sym, used_by in items:
            who = ", ".join(sorted(used_by)[:6])
            if len(used_by) > 6:
                who += f", +{len(used_by) - 6} more"
            print(f"  {len(used_by):3d}  {sym:<40s} {who}")
        print()

    show("--- imported and not answered", gaps)
    if args.all:
        show("--- answered", [(s, a) for s, a in rows if state(s) != "NOT ANSWERED"])

    if args.enums:
        want = {s.strip() for s in args.only.split(",") if s.strip()}
        names = gl_enum_names()
        params = gl_enum_parameters()
        per_call: dict[str, dict[int, Counter]] = defaultdict(
            lambda: defaultdict(Counter))
        who: dict[tuple[str, int, int], set[str]] = defaultdict(set)
        read: Counter = Counter()
        unread: Counter = Counter()
        for label, binary in discover(roots):
            found, r, u = enum_arguments(binary, want, params)
            read.update(r)
            unread.update(u)
            for sym, args_seen in found.items():
                for rd, vals in args_seen.items():
                    per_call[sym][rd].update(vals)
                    for v in vals:
                        who[(sym, rd, v)].add(label)

        print("--- the constants the apps pass")
        print("    read at %d call sites; %d more could not be read\n"
              % (sum(read.values()), sum(unread.values())))
        for sym in sorted(per_call):
            # Argument 0 is the receiver of the question for most of these --
            # glEnable's capability, glTexEnvi's target -- and is the one worth
            # showing first. The rest follow so a pair like (target, pname) is
            # visible together.
            print(f"  {sym}   [{read[sym]} read, {unread[sym]} not]")
            for rd in sorted(per_call[sym]):
                for v, n in per_call[sym][rd].most_common():
                    # A small number is far more likely to be a count, an index
                    # or a size than an enum, and printing every 0 and 1 as if
                    # it were one buries the rows that matter.
                    label = "/".join(names.get(v, []))
                    if not label:
                        if v < 0x1000:
                            continue
                        label = "?"
                    apps_here = sorted(who[(sym, rd, v)])
                    shown = ", ".join(apps_here[:4])
                    if len(apps_here) > 4:
                        shown += f", +{len(apps_here) - 4} more"
                    print(f"     arg{rd}  {v:#07x}  {label:<38s} x{n:<5d} {shown}")
            print()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""Which imports one entry point can reach, before anything is run.

The device answers this one symbol at a time: the guest traps on an import
with no bridge, the thread dies, and whatever UIKit was in the middle of
raises. Fix that symbol and the next run finds the next one: round trip after
round trip to one screen of an app, each removing one import and revealing one
more.

The image already holds everything needed to answer it offline. Function
bounds and ARM/Thumb mode come from LC_FUNCTION_STARTS, the exact instruction
map from the same recursive descent the lowering uses, and a stub's symbol from
the indirect symbol table -- so a call to an import is a named edge, not a dead
end. Walking those edges from a seed gives the imports that entry point can
reach, and diffing that against the bridges says which of them would trap.

This reads the Mach-O and prints. It builds no image and changes none.

Three edge kinds, in decreasing confidence:

  call      bl/blx/b to a fixed address. Exact.
  msgsend   a selector referenced in the body, expanded to every guest method
            implementing it. Over-approximate on purpose: the receiver's class
            is not known statically, so the alternative to "any implementor" is
            "none of them", and this walk exists to over-count rather than to
            be surprised.
  fnptr     a code address materialised as a constant -- a literal-pool word or
            a movw/movt pair -- which is how a function pointer, an IMP passed
            to class_addMethod and a C callback all reach their callee.

What no static walk sees is listed by --limits, because a closure that does
not name its blind spots reads as complete.
"""

from __future__ import annotations

import argparse
import collections
import re
import sys
from pathlib import Path

from .disassembler import CodeMap, Disassembler, functions, literal_targets
from .macho import MachO
from .objc32 import ObjCImage
from ..source_unit import read_unit, units

# Where the bridges live. Each answers a chain of `sym == "_name"` tests, so
# the set of names they answer is the set of literals they compare against --
# there is no table to read at runtime, and building one would mean calling
# into shims that have side effects. core/src/bridge/generated_bridges.mm is in the glob
# too and needs nothing special: the generated table names every symbol it
# answers, as a literal, in the entry that answers it.
#
# Not the prefixes. A handful of bridges do claim a whole family at once --
# `sym.compare(0, 4, "_CC_")` is every CommonCrypto digest -- and reading those
# as claims was tried: `sym.compare(0, 3, "___")` inside libc_bridge's argument
# reader is the same shape and claims nothing, and taking it for a claim made
# an app's soft-float helpers report as bridged when not one of
# them is. Over-reporting a gap costs somebody an afternoon; under-reporting it
# is the tool saying an app will run when it will not. So the prefix families
# stay in the list -- _CC_*, _SecItem* and a few more, forty-odd names -- and
# the count is read as an upper bound. tools/generate_bridges.py reads the same
# prefixes and makes the same mistake, in the direction that costs coverage
# rather than correctness: a symbol it wrongly thinks is hand-written is one it
# declines to generate.
BRIDGE_GLOB = "core/src/**/*.mm"

# Bridges that rewrite a name before matching it, so the literal scan below
# cannot see what they really answer.
#
# There is one, and it is worth the machinery: framebuffer objects arrived in
# ES 1.1 as an extension and were folded into ES 2.0 unchanged, so GlesBridge
# strips an OES suffix and retries under the core name (gles_bridge.mm, around
# the top of GlesBridge::call). Nine entry points two staged apps both
# import were reported here as unbridged when every one of them works.
#
# That over-report is not harmless. The whole point of this tool is to answer
# "will a newly added app run" before anybody runs it, and an answer that
# cries wolf about nine working functions is one nobody can act on.
REWRITES = ((lambda s: s[:-3] if s.endswith("OES") else None),)

# The four the ObjC bridge dispatches itself rather than treating as C. A guest
# call to one of these is a message send, and the marshaller drives that from
# the callee's type encoding, so no per-selector work follows from reaching it.
MSGSEND = {
    "_objc_msgSend", "_objc_msgSendSuper", "_objc_msgSendSuper2",
    "_objc_msgSend_stret", "_objc_msgSendSuper2_stret",
    "_objc_msgSend_fpret",
}


def bridged_symbols(root: Path) -> set[str]:
    """Every import name the bridges answer to, read off their source.

    A symbol is bridged if some `.mm` compares it against `sym`, or lists it in
    one of the tables that stand in for a chain -- the libm forwarders, the
    no-op sets and the generated table are arrays of names, not `if` arms.
    """
    out: set[str] = set()
    # `sym == "_foo"`, `sym != "_foo"`, and bare "_foo" inside a brace-init
    # list of names. The last is why this matches any underscore-led literal
    # rather than only the ones next to a comparison: libc_bridge's libm table
    # and the ignore sets carry a hundred names with no operator in sight, and
    # generated_bridges.mm is four figures of exactly that.
    lit = re.compile(r'"(_[A-Za-z_][A-Za-z0-9_]*)"')
    for path in units(root, BRIDGE_GLOB):
        for m in lit.finditer(read_unit(path)):
            out.add(m.group(1))
    return out


def is_bridged(sym: str, have: set[str]) -> bool:
    """Whether an import reaches a bridge, under its own name or another."""
    if sym in have:
        return True
    return any(alias in have for alias in
               (r(sym) for r in REWRITES) if alias)


class Closure:
    # `code=False` skips the recursive descent, which is the whole cost of
    # building this -- three minutes on a 103MB image. Everything that
    # only needs the tables (which imports exist, which are bridged) does not
    # need to know where they are called from.
    def __init__(self, mo: MachO, objc: ObjCImage, *, code: bool = True):
        self.mo = mo
        self.objc = objc
        self.fns = functions(mo) if code else []
        self._starts = [f.addr for f in self.fns]
        self.imps = objc.imp_map()

        # stub address -> import name. Same derivation the recompiler uses to
        # name an ios32_import call.
        self.stub_names: dict[int, str] = {}
        for sec in mo.stub_sections():
            for i in range(sec.size // sec.reserved2):
                slot = sec.reserved1 + i
                if slot < len(mo.indirect_symbols):
                    idx = mo.indirect_symbols[slot]
                    if idx < len(mo.symbols):
                        self.stub_names[sec.addr + i * sec.reserved2] = \
                            mo.symbols[idx].name

        # selector -> (owning class, imp) for every guest method. A category's
        # methods are filed under the class it extends, because that is the
        # class a receiver of them has.
        self.by_sel: dict[str, list[tuple[str, int]]] = collections.defaultdict(list)
        self.owner_of: dict[int, str] = {}
        for c in objc.classes:
            for m in c.methods + c.class_methods:
                self.by_sel[m.name].append((c.name, m.addr))
                self.owner_of[m.addr] = c.name
        for cat in objc.categories:
            for m in cat.methods + cat.class_methods:
                self.by_sel[m.name].append((cat.cls_name, m.addr))
                self.owner_of[m.addr] = cat.cls_name

        # class -> its guest superclasses. A message to an instance can land on
        # an inherited implementation, so a live class makes its whole chain
        # live.
        by_name = {c.name: c for c in objc.classes}
        self.chain: dict[str, list[str]] = {}
        for c in objc.classes:
            up, cur = [], c
            while cur.superclass_name in by_name and cur.superclass_name not in up:
                up.append(cur.superclass_name)
                cur = by_name[cur.superclass_name]
            self.chain[c.name] = up

        # Classref cell -> class name. A guest class's cell holds a rebased
        # pointer to the class object; an imported one is a bind.
        cls_at = {c.addr: c.name for c in objc.classes}
        self.classref_at: dict[int, str] = {}
        for sect in ("__objc_classrefs", "__objc_superrefs"):
            sec = mo.section("__DATA", sect)
            if sec is None:
                continue
            for i in range(sec.size // 4):
                at = sec.addr + i * 4
                bound = objc.bind_at.get(at)
                if bound:
                    continue  # a framework class: nothing of ours behind it
                w = self._word(at)
                if w in cls_at:
                    self.classref_at[at] = cls_at[w]

        # Address of every selref cell, so a constant that equals one is a
        # selector reference rather than an accident. The cell holds a pointer
        # to the name; the guest loads the cell, never the string.
        self.selref_at: dict[int, str] = {}
        sec = mo.section("__DATA", "__objc_selrefs")
        if sec is not None:
            for i in range(sec.size // 4):
                at = sec.addr + i * 4
                try:
                    self.selref_at[at] = mo.cstring(mo.u32(at))
                except (ValueError, IndexError):
                    pass

        # Symbol-pointer cell -> import name. A guest that takes the address of
        # an imported function -- a comparator handed to qsort, a CFRelease
        # stored in a callback struct -- reads the cell rather than the stub.
        self.ptr_sym: dict[int, str] = {b.address: b.symbol for b in mo.binds()}

        self._body: dict[int, list] = collections.defaultdict(list)
        if not code:
            return
        self.dis = Disassembler(mo)
        self.cm = CodeMap(self.dis)
        for addr, instruction, _thumb in self.cm.sorted_items():
            if addr in self.cm.unverified:
                continue  # a swept guess is not evidence of a call
            fn = self._owner(addr)
            if fn is not None:
                self._body[fn].append(instruction)

    def _owner(self, addr: int) -> int | None:
        import bisect
        i = bisect.bisect_right(self._starts, addr) - 1
        if i < 0:
            return None
        f = self.fns[i]
        return f.addr if addr < f.end else None

    # ------------------------------------------------------------ edges

    def edges(self, fn: int) -> list[tuple]:
        """What this function body reaches, as tagged edges.

            ("call", addr)          a fixed branch target
            ("import", name)        a call to a symbol stub, or through its
                                    pointer cell
            ("send", sel, cls)      a message; cls is the receiver's class when
                                    the code names it, else None
            ("class", name)         a classref taken -- +alloc, a class method,
                                    a comparison against [x class]
            ("fnptr", addr)         a code address materialised into a register

        The image is not PIE but its code is position-independent, so nothing
        useful is a bare pool word: a selector reference is a word holding
        `cell - pc` followed by `ldr rD, [pc, rM]`, and an ivar offset is the
        same shape followed by `add rD, pc, rM`. So a pool word is tracked in
        the register that read it and only becomes an address when a
        pc-relative form makes one -- reading the pool alone reports offsets as
        pointers, which is how `+[PNUDPConnectionService deletePairingTable:]`
        came out as a caller of _CGContextClip.

        Registers carry a small symbolic value rather than a number, because
        the receiver of a send is worth as much as the selector: `("cls", C)`
        from a classref cell resolves `+[C sel]` exactly, and `("self",)` --
        r0 on entry, and wherever the prologue copies it -- resolves `[self
        sel]` against the class this method belongs to. Between them they name
        the receiver of most sends, which is what keeps the walk from expanding
        `dealloc` to every class that has one.

        The tracking is straight-line and does not reset at a branch target, so
        a value can be stale. Harmless: every use has to land exactly on a
        selref cell, a classref cell, a stub or a function start.
        """
        cs = self.dis.cs
        arm = cs.arm
        out: list[tuple] = []
        lo, hi = fn, self._end(fn)
        # r0 holds self on entry to a method, and the prologue almost always
        # parks it in a callee-saved register before the first call.
        regs: dict[int, tuple] = ({arm.ARM_REG_R0: ("self",)}
                                  if fn in self.owner_of else {})
        clobber = (arm.ARM_REG_R0, arm.ARM_REG_R1, arm.ARM_REG_R2,
                   arm.ARM_REG_R3, arm.ARM_REG_R12, arm.ARM_REG_LR)

        for instruction in self._body[fn]:
            base = instruction.mnemonic.split(".")[0]
            stem = _strip_cc(base)
            thumb = self.cm.thumb_at.get(instruction.address, False)
            ops = instruction.operands

            if stem in ("bl", "blx", "b"):
                target = None
                if ops and ops[0].type == arm.ARM_OP_IMM:
                    t = ops[0].imm & ~1
                    # A `b` inside the body is a branch, not a call; only one
                    # that leaves it is a tail call worth following.
                    if stem != "b" or not (lo <= t < hi):
                        target = t
                elif stem == "blx" and ops and ops[0].type == arm.ARM_OP_REG:
                    v = regs.get(ops[0].reg)
                    if v and v[0] == "imp":
                        out.append(("import", v[1]))
                    elif v and v[0] in ("addr", "imm"):
                        target = v[1] & ~1
                if target is not None:
                    name = self.stub_names.get(target)
                    if name in MSGSEND:
                        out.append(self._send(regs, name, arm))
                    elif name is not None:
                        out.append(("import", name))
                    else:
                        out.append(("call", target))
                if stem in ("bl", "blx"):
                    for r in clobber:
                        regs.pop(r, None)
                continue

            dst = ops[0].reg if ops and ops[0].type == arm.ARM_OP_REG else None
            pc = (instruction.address + 4) & ~3 if thumb else instruction.address + 8
            val: tuple | None = None

            if stem in ("ldr", "ldrd", "vldr"):
                lits = literal_targets(cs, instruction, thumb)
                if lits:
                    w = self._word(lits[0])
                    val = None if w is None else ("imm", w)
                elif len(ops) >= 2 and ops[1].type == arm.ARM_OP_MEM:
                    m = ops[1].mem
                    at = None
                    if m.base and instruction.reg_name(m.base) == "pc" and m.index:
                        off = regs.get(m.index)
                        if off and off[0] == "imm":
                            at = (pc + off[1]) & 0xFFFFFFFF
                    elif m.base and not m.index:
                        b = regs.get(m.base)
                        if b and b[0] == "addr":
                            at = (b[1] + m.disp) & 0xFFFFFFFF
                    if at is not None:
                        val = self._at(at, out)
            elif base == "movw" and len(ops) >= 2 and ops[1].type == arm.ARM_OP_IMM:
                val = ("imm", ops[1].imm & 0xFFFF)
            elif base == "movt" and len(ops) >= 2 and ops[1].type == arm.ARM_OP_IMM:
                prev = regs.get(dst)
                lo16 = prev[1] & 0xFFFF if prev and prev[0] == "imm" else 0
                v = (lo16 | (ops[1].imm << 16)) & 0xFFFFFFFF
                val = ("addr", v)
                out.append(("fnptr", v))
            elif stem == "mov" and len(ops) == 2 and ops[1].type == arm.ARM_OP_REG:
                val = regs.get(ops[1].reg)
            elif stem == "add" and len(ops) >= 2:
                # `add rD, pc, rM`, and Thumb's two-operand `add rD, pc`.
                names = [instruction.reg_name(o.reg) for o in ops[1:]
                         if o.type == arm.ARM_OP_REG]
                if "pc" in names:
                    src = [o.reg for o in ops[1:] if o.type == arm.ARM_OP_REG
                           and instruction.reg_name(o.reg) != "pc"]
                    off = regs.get(src[0]) if src else regs.get(dst)
                    if off and off[0] == "imm":
                        v = (pc + off[1]) & 0xFFFFFFFF
                        val = ("addr", v)
                        out.append(("fnptr", v))
            elif base == "adr" and len(ops) >= 2 and ops[1].type == arm.ARM_OP_IMM:
                v = (pc + ops[1].imm) & 0xFFFFFFFF
                val = ("addr", v)
                out.append(("fnptr", v))

            # Every register the instruction writes loses what it held, except
            # the one this just gave a value to.
            try:
                _, written = instruction.regs_access()
            except Exception:
                written = [dst] if dst is not None else []
            for r in written:
                if r != dst or val is None:
                    regs.pop(r, None)
            if val is not None and dst is not None:
                regs[dst] = val
        return out

    def _at(self, at: int, out: list) -> tuple | None:
        """What a load from data cell `at` puts in the register."""
        sel = self.selref_at.get(at)
        if sel is not None:
            return ("sel", sel)
        cls = self.classref_at.get(at)
        if cls is not None:
            out.append(("class", cls))
            return ("cls", cls)
        name = self.ptr_sym.get(at)
        if name is not None:
            return ("imp", name) if not name.startswith("_OBJC_") else None
        w = self._word(at)
        if w is None:
            return None
        if (w & ~1) in self.stub_names or (w & ~1) in self._start_set:
            out.append(("fnptr", w & ~1))
        return ("addr", w)

    @property
    def _start_set(self) -> set[int]:
        if not hasattr(self, "_ss"):
            self._ss = {f.addr for f in self.fns}
        return self._ss

    def _send(self, regs: dict, stub: str, arm) -> tuple:
        """A message send, with the receiver's class where the code names it.

        objc_msgSendSuper2 takes `{self, class}` in r0 rather than a receiver,
        and the class it names is always the enclosing method's own -- the
        runtime starts its search one above. Nothing about r0 helps there, so
        those are left unresolved rather than guessed.
        """
        sel = regs.get(arm.ARM_REG_R1)
        name = sel[1] if sel and sel[0] == "sel" else None
        recv = regs.get(arm.ARM_REG_R0)
        if "Super" in stub or recv is None:
            return ("send", name, None)
        if recv[0] == "cls":
            return ("send", name, recv[1])
        if recv[0] == "self":
            return ("send", name, "@self")
        return ("send", name, None)

    def _word(self, at: int) -> int | None:
        try:
            return self.mo.u32(at)
        except (ValueError, IndexError):
            return None

    def _end(self, fn: int) -> int:
        import bisect
        i = bisect.bisect_left(self._starts, fn)
        return self.fns[i].end if i < len(self.fns) else fn

    # ------------------------------------------------------------- walk

    def walk(self, seeds: dict[int, str], *, follow_sel: bool = True,
             live: set[str] | None = None):
        """Reachable functions and imports, with why each was reached.

        `seeds` is address -> label. Returns (imports, visited, why), where
        `why` maps each import and each function to the seed-rooted chain that
        first reached it -- the only part of the answer a reader can check.

        A send whose receiver the code names resolves to one method, up the
        superclass chain, exactly as the runtime would. A send whose receiver
        it does not name expands to implementations in classes the walk has
        already reached, and to nothing else. That restriction is the whole
        tool: expanded to every class implementing the selector, one screen
        of an app reaches most of the app's functions and well over a hundred
        unbridged imports, because `release` and `dealloc` are implemented
        forty times over and one arm into an unrelated class drags in its whole
        subtree. A class becomes live when something takes its classref --
        which is what +alloc and every class-method send compile to -- or when
        one of its methods is already reached.
        """
        imports: dict[str, list[str]] = {}
        why: dict[int, list[str]] = {a: [lbl] for a, lbl in seeds.items()}
        work = list(seeds)
        visited: set[int] = set()
        live_cls: set[str] = set(live or ())
        want_sel: dict[str, list[str]] = {}   # selector -> path that named it
        pending: list[int] = []
        self.n_send = self.n_send_exact = 0

        def make_live(name: str, path: list[str]) -> None:
            for c in [name] + self.chain.get(name, []):
                if c in live_cls:
                    continue
                live_cls.add(c)
                for sel, path2 in want_sel.items():
                    for owner, imp in self.by_sel.get(sel, ()):
                        if owner == c:
                            self._reach(imp, path2, why, pending, visited)

        def resolve(cls: str, sel: str) -> int | None:
            for c in [cls] + self.chain.get(cls, []):
                for owner, imp in self.by_sel.get(sel, ()):
                    if owner == c:
                        return imp
            return None

        for a in seeds:
            if a in self.owner_of:
                live_cls.add(self.owner_of[a])

        while work or pending:
            if not work:
                work, pending = pending, []
                continue
            fn = work.pop()
            if fn in visited:
                continue
            visited.add(fn)
            owner = self.owner_of.get(fn)
            path = why.get(fn, [])
            if owner:
                make_live(owner, path)
            for edge in self.edges(fn):
                kind = edge[0]
                if kind == "import":
                    imports.setdefault(edge[1], path + [f"call {edge[1]}"])
                elif kind == "call":
                    self._reach(edge[1], path, why, work, visited)
                elif kind == "class":
                    make_live(edge[1], path + [f"classref {edge[1]}"])
                elif kind == "fnptr":
                    t = edge[1] & ~1
                    if t in self.stub_names:
                        imports.setdefault(self.stub_names[t], path + ["fnptr"])
                    elif t in self._start_set:
                        self._reach(t, path + ["fnptr"], why, work, visited)
                elif kind == "send" and follow_sel:
                    sel, recv = edge[1], edge[2]
                    if sel is None:
                        continue
                    self.n_send += 1
                    cls = owner if recv == "@self" else recv
                    if cls is not None:
                        self.n_send_exact += 1
                        imp = resolve(cls, sel)
                        if imp is not None:
                            self._reach(imp, path + [f"[{cls} {sel}]"], why,
                                        pending, visited)
                        continue
                    if sel in want_sel:
                        continue
                    want_sel[sel] = path + [f"msgsend {sel}"]
                    for own, imp in self.by_sel.get(sel, ()):
                        if own in live_cls:
                            self._reach(imp, want_sel[sel], why, pending, visited)
        self.selectors_followed = want_sel
        self.live_classes = live_cls
        return imports, visited, why

    def _reach(self, target: int, path: list[str], why, work, visited) -> None:
        t = target & ~1
        if t in visited or t in why:
            return
        label = self.imps.get(t) or f"sub_{t:x}"
        why[t] = path + [label]
        work.append(t)


def _strip_cc(stem: str) -> str:
    for cc in ("eq", "ne", "cs", "hs", "cc", "lo", "mi", "pl", "vs", "vc",
               "hi", "ls", "ge", "lt", "gt", "le", "al"):
        if stem.endswith(cc) and len(stem) > len(cc):
            return stem[: -len(cc)]
    return stem


LIMITS = """\
What this walk cannot see
-------------------------
* A message send resolves to every guest method with that selector, and to
  nothing at all when the receiver is a framework class -- so an import a
  native method reaches on the guest's behalf is invisible. UIKit drawing a
  cell calls CoreGraphics itself; none of that is the guest's import.
* A selector built at run time -- NSSelectorFromString, a name out of a nib or
  a plist -- has no selref, so the methods behind it are unreachable here.
  This is the shape of the KVC gap the nib produced: setValue:forKey: names an
  accessor in a string.
* A class named by string -- NSClassFromString, a nib's class name -- reaches
  no +load, no +initialize and none of its methods unless something else does.
  The seeds have to name those classes; --nib does it from a nib's own strings.
* A function pointer read out of data the walk does not evaluate: a table of
  IMPs built at run time, a callback stored in an ivar, a dlsym result.
* dlopen/dlsym by name, and anything a signal or thread entry reaches that
  nothing calls directly.
* An import behind a runtime branch is still counted. The list is an upper
  bound on one screen, not a prediction that every name on it is called.
"""


def seeds_for(cl: Closure, classes: list[str], sels: list[str]) -> dict[int, str]:
    """Every method UIKit can call on an instance of one of these classes.

    The superclass chain is included, because a view controller's own class
    overrides three or four of the twenty methods UIKit sends it and the rest
    are its guest superclass's -- `-[PNTableViewController viewDidLoad]` is
    reached by nothing inside the app and runs on every appearance.
    """
    out: dict[int, str] = {}
    want = set(classes)
    for name in list(want):
        want.update(cl.chain.get(name, []))
    for c in cl.objc.classes:
        if c.name not in want:
            continue
        for m in c.methods + c.class_methods:
            out[m.addr] = f"-[{c.name} {m.name}]"
    for cat in cl.objc.categories:
        if cat.cls_name not in want:
            continue
        for m in cat.methods + cat.class_methods:
            out[m.addr] = f"-[{cat.cls_name}({cat.name}) {m.name}]"
    for s in sels:
        for a in cl.by_sel.get(s, ()):
            out[a] = cl.imps.get(a, f"sub_{a:x}")
    return out


def nib_classes(paths: list[str], known: set[str]) -> list[str]:
    """Guest class names a nib will ask the runtime for.

    A class instantiated from a nib is reached by nothing the walk can follow:
    the name is a string in a keyed archive and UIKit does the alloc. Matching
    against the classes the image defines is what keeps this from being a
    guess -- the archive's strings run together with its type codes, so a
    pattern alone yields things like `PNUserStatsLabelVUIView`.
    """
    out: set[str] = set()
    word = re.compile(rb"[A-Za-z_][A-Za-z0-9_]{2,}")
    for p in paths:
        for m in word.finditer(Path(p).read_bytes()):
            s = m.group().decode()
            if s in known:
                out.add(s)
    return sorted(out)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="m32-closure", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("binary", help="thin armv7 Mach-O executable")
    ap.add_argument("-c", "--class", dest="classes", action="append", default=[],
                    help="seed with every method of this guest class")
    ap.add_argument("-s", "--selector", action="append", default=[],
                    help="seed with every guest method implementing this selector")
    ap.add_argument("--nib", action="append", default=[],
                    help="seed with the classes named inside this nib")
    ap.add_argument("--root", default=".", help="repo root, for the bridge sources")
    ap.add_argument("--no-selectors", action="store_true",
                    help="follow only fixed-address calls (a lower bound)")
    ap.add_argument("--why", action="append", default=[],
                    help="print the path that reached this import")
    ap.add_argument("--all", action="store_true",
                    help="every import in the binary, not a closure")
    ap.add_argument("--limits", action="store_true",
                    help="print what a static walk cannot see and exit")
    args = ap.parse_args(argv)

    if args.limits:
        print(LIMITS)
        return 0

    mo = MachO.from_file(args.binary)
    objc = ObjCImage(mo)
    cl = Closure(mo, objc, code=not args.all)
    have = bridged_symbols(Path(args.root))

    known = {c.name for c in objc.classes}
    classes = list(args.classes) + nib_classes(args.nib, known)
    if args.all:
        imports = {n: ["<all>"] for n in cl.stub_names.values()}
        visited: set[int] = set()
    else:
        if not classes and not args.selector:
            ap.error("nothing to walk from: pass --class, --selector or --nib")
        seeds = seeds_for(cl, classes, args.selector)
        if not seeds:
            ap.error(f"no guest methods matched {classes or args.selector}")
        imports, visited, why = cl.walk(seeds, follow_sel=not args.no_selectors)
        print(f"seeds     : {len(seeds)} methods across {len(classes)} classes")
        print(f"reached   : {len(visited)} functions of {len(cl.fns)} "
              f"({100.0 * len(visited) / max(1, len(cl.fns)):.1f}%)")
        print(f"sends     : {cl.n_send}, {cl.n_send_exact} with a named "
              f"receiver ({100.0 * cl.n_send_exact / max(1, cl.n_send):.0f}%)")
        print(f"widened by: {len(cl.selectors_followed)} selectors over "
              f"{len(cl.live_classes)} live classes")

    c_imports = {n: p for n, p in imports.items() if n not in MSGSEND}
    missing = sorted(n for n in c_imports if not is_bridged(n, have))
    print(f"imports   : {len(imports)} reached, {len(c_imports)} of them C")
    print(f"unbridged : {len(missing)}")
    for n in missing:
        print(f"    {n}")
    for n in args.why:
        path = imports.get(n)
        print(f"\n{n}:")
        if path is None:
            print("    not reached")
        else:
            for step in path:
                print(f"    {step}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Which Bonjour types the guests' GKSessions use, for the launcher's NSBonjourServices.

A game of iOS 4 to 6 that plays the phones near it does so with GameKit's
GKSession, which advertises and browses for a Bonjour service type made of the
session ID the game passes (tools/gksession_type.py has the rule). Since iOS
14 a device lets an app use only the types its Info.plist lists under
NSBonjourServices, and a guest's Bonjour is the launcher's: a type
ios32/Info.plist and ios32/Info-JIT.plist do not list is refused, and the game
finds nobody. The list cannot be added to while a guest runs, so it is made
beforehand, from the apps themselves, and this is what makes it.

Each app's executable is searched for what says it may use Bonjour: the
selector of -[GKSession initWithSessionID:displayName:sessionMode:], the peer
picker (GKPeerPickerController), NSNetService, DNS-SD and CFNetService, and
any "_name._tcp" or "_name._udp" written in it. Where it sends the init, the
session ID it passes is read from its code. Each function is disassembled
from its start to the next, straight through, with the constants followed
through the registers: movw/movt and an add of pc, a pc-relative ldr (ARM's
`ldr rX, [pc, rY]` among them), adr, a load from an address already known,
and a global NSString * read once more. At each call made with a reference to
the init's selector loaded into r1, r2 is a CFString of the image -- the
session ID -- or nil, or not known. A value the caller passed in, one kept on
the stack or one made at run time is not known; nor is a branch followed, so
what one arm of an if set can reach the other.

The types an app needs, then:

  - each session ID read, as GameKit makes its type;
  - and its CFBundleIdentifier's, where it passes nil or an empty ID (GameKit
    takes its main bundle's identifier, which on a device is the game's own
    and which the bridge passes for a guest), where an ID was not read or no
    call was found, where the executable is encrypted or cannot be read, and
    where the app uses the peer picker alone, whose session GameKit makes
    with no ID.

The "_name._tcp" strings and the other APIs' marks are written in the app's
line and not listed: an NSNetService's type is made at run time as often as
not, and the launcher says which type a guest asked for and that the list
does not have it the first time it is asked (docs/bridge.md, "GameKit's
GKSession and the local network"). The plists list, of the census's types,
only the hashed ones, and besides them the types of protocols, which are
kept by hand in a table (_PROTOCOL_TYPES in tests/checks/local_network.py).

    tools/gksession_census.py PATH...                 # a JSON line an app, on stdout
    tools/gksession_census.py -o apps.jsonl PATH...   # ...into a file
    tools/gksession_census.py --plist PATH...         # the types to list, one a line
    tools/gksession_census.py -j 4 PATH...            # four apps at once

A PATH is an .ipa, an .app or a folder, searched for both; --skip NAME passes
over every folder of that name. An app's line is written where it uses
GKSession, the peer picker or any of Bonjour, or could not be read: its path,
bundle_id, name, marks, bonjour_strings, and where it uses GKSession or the
peer picker, encrypted, selrefs (references to the init's selector), calls
(one a call: {"at", "session"}, the session null for nil, or {"at",
"unread": true}), types, and bundle_type ({"type", "because"}) where its
bundle identifier's type is one of them. --plist writes every app's types
together, as NSBonjourServices spells them, in the order Python's sorted()
puts them and none twice -- the plists' order -- and the apps' lines only
with -o. A line on stderr says how many apps were read and what was found.
"""

from __future__ import annotations

import argparse
import json
import multiprocessing
import os
import plistlib
import re
import struct
import sys
import unicodedata
import zipfile
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from tools.gksession_type import as_listed, service_type  # noqa: E402
from tools.m32.macho import MachO  # noqa: E402

SELECTOR = "initWithSessionID:displayName:sessionMode:"

# What says an app may use Bonjour, searched for in the executable's bytes.
MARKS = {
    "gksession": SELECTOR.encode(),
    "peer_picker": b"GKPeerPickerController",
    "netservice": b"NSNetService",
    "dnssd_register": b"_DNSServiceRegister",
    "dnssd_browse": b"_DNSServiceBrowse",
    "cfnetservice": b"_CFNetServiceCreate",
}

# A service type written out in the binary, "_name._tcp" or "_name._udp".
_TYPE_RE = re.compile(rb"_[A-Za-z0-9][A-Za-z0-9-]{0,14}\._(?:tcp|udp)\.?")

_APP_PLIST = re.compile(r"Payload/[^/]+\.app/Info\.plist")


# ------------------------------------------------------------------ the apps


def bundles(paths: Iterable[Path], skip: set[str] = frozenset()) -> list[Path]:
    """Every .app and .ipa a path names or holds, in the order a sorted walk meets them."""
    found: list[Path] = []
    for path in paths:
        if path.suffix == ".app" and path.is_dir() or path.suffix.lower() == ".ipa" and path.is_file():
            found.append(path)
            continue
        if not path.is_dir():
            raise SystemExit(f"{path}: not an .ipa, an .app or a folder")
        for dirpath, dirnames, filenames in os.walk(path):
            # A name beginning with a dot is hidden, or the resource fork a
            # FAT volume keeps beside each file ("._x.ipa").
            descend = []
            for d in sorted(dirnames):
                if d.startswith(".") or d in skip:
                    continue
                if d.endswith(".app"):
                    found.append(Path(dirpath, d))
                else:
                    descend.append(d)
            dirnames[:] = descend
            for f in sorted(filenames):
                if not f.startswith(".") and f.lower().endswith(".ipa"):
                    found.append(Path(dirpath, f))
    return found


def read_bundle(path: Path) -> tuple[dict, bytes]:
    """An app's Info.plist and the bytes of the executable it names."""
    if path.is_dir():
        info = plistlib.loads((path / "Info.plist").read_bytes())
        return info, (path / info.get("CFBundleExecutable", path.stem)).read_bytes()
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        plists = sorted(n for n in names if _APP_PLIST.fullmatch(n))
        if not plists:
            raise ValueError("no Payload/*.app/Info.plist")
        info = plistlib.loads(z.read(plists[0]))
        app = plists[0][: -len("Info.plist")]
        want = app + info.get("CFBundleExecutable", Path(app).stem)
        # The name in the plist and the member's may be the same text in two
        # normal forms of Unicode.
        member = {unicodedata.normalize("NFC", n): n for n in names}.get(
            unicodedata.normalize("NFC", want))
        if member is None:
            raise ValueError(f"no executable {want}")
        return info, z.read(member)


# ------------------------------------------------------- the code, read for the ID


@dataclass
class Image:
    """What reading a session ID asks of a binary.

    cfstrings: a CFString's address -> its text. selrefs: the addresses of the
    references to the init's selector. word: the 32-bit word at an address, or
    None where nothing is mapped.
    """

    cfstrings: dict[int, str]
    selrefs: set[int]
    word: Callable[[int], int | None]


@dataclass(frozen=True)
class Call:
    """A send of the init: where, and what r2 held -- "name" (the session ID), "nil" or "unread"."""

    at: int
    kind: str
    session: str | None = None

    def as_json(self) -> dict:
        if self.kind == "unread":
            return {"at": hex(self.at), "unread": True}
        return {"at": hex(self.at), "session": self.session}


class _Selector:
    """The value of a register loaded from a reference to the init's selector."""

    def __repr__(self) -> str:
        return "<the init's selector>"


_SEL = _Selector()

_ALIAS = {"sb": "r9", "sl": "r10", "fp": "r11", "ip": "r12"}
_CORE = re.compile(r"r(?:1[0-2]|[0-9])|sb|sl|fp|ip|sp|lr|pc")
_IT = re.compile(r"it[te]{0,3}")

# What a call leaves no value in: the argument registers, r9 (volatile on iOS
# since 3.0), ip and lr.
_CALL_CLOBBERS = ("r0", "r1", "r2", "r3", "r9", "r12", "lr")

# Mnemonics, less any condition and width, that write no core register --
# besides a base written back, which is looked at for every instruction.
_WRITE_NOTHING = {"cmp", "cmn", "tst", "teq", "push", "vpush", "cbz", "cbnz", "bx", "nop",
                  "pld", "pli", "dmb", "dsb", "isb", "svc", "bkpt", "udf", "trap", "yield"}

# Those that write their first two operands.
_WRITE_TWO = {"ldrd", "ldrexd", "umull", "smull", "umlal", "smlal"}


def _reg(text: str) -> str | None:
    text = text.strip().rstrip("!")
    return _ALIAS.get(text, text) if _CORE.fullmatch(text) else None


def _imm(text: str) -> int:
    return int(text.strip().lstrip("#"), 0)


def _operands(ops: str) -> list[str]:
    """The operands, split at the commas outside [] and {}."""
    if "[" not in ops and "{" not in ops:
        return [p.strip() for p in ops.split(",")] if ops else []
    out: list[str] = []
    depth = 0
    cur: list[str] = []
    for ch in ops:
        if ch in "[{":
            depth += 1
        elif ch in "]}":
            depth -= 1
        if ch == "," and depth == 0:
            out.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur).strip())
    return [o for o in out if o]


def _written(stem: str, parts: list[str]) -> list[str]:
    """The core registers an instruction writes, its base's write-back aside."""
    if not parts or stem in _WRITE_NOTHING or _IT.fullmatch(stem) or stem.startswith(("st", "vst")):
        return []
    if stem.startswith("ldm") or stem in ("pop", "vpop"):
        regs = parts[-1].strip("{}^ ")
        return [r for r in (_reg(x) for x in regs.split(",")) if r]
    if stem in _WRITE_TWO:
        return [r for r in (_reg(x) for x in parts[:2]) if r]
    if stem.startswith("v"):
        out = []
        for p in parts:
            r = _reg(p)
            if not r:
                break
            out.append(r)
        return out
    r = _reg(parts[0])
    return [r] if r else []


def _moved_base(parts: list[str]) -> str | None:
    """The base register an access writes back ("[rn, #4]!", "rn!, {...}") or post-indexes ("[rn], #4")."""
    for k, p in enumerate(parts):
        if p.endswith("!"):
            return _reg(p.strip("[]!").split(",")[0])
        if p.startswith("[") and p.endswith("]") and k + 1 < len(parts):
            return _reg(p[1:-1].split(",")[0])
    return None


def _call(at: int, value: object, image: Image) -> Call:
    if value == 0 and isinstance(value, int):
        return Call(at, "nil")
    if isinstance(value, int):
        if value in image.cfstrings:
            return Call(at, "name", image.cfstrings[value])
        # A global NSString *: the variable's address, read once more.
        held = image.word(value)
        if held in image.cfstrings:
            return Call(at, "name", image.cfstrings[held])
    return Call(at, "unread")


_DISASSEMBLERS: dict[bool, object] = {}


def _disassembler(thumb: bool):
    md = _DISASSEMBLERS.get(thumb)
    if md is None:
        import capstone  # noqa: PLC0415

        md = capstone.Cs(capstone.CS_ARCH_ARM, capstone.CS_MODE_THUMB if thumb else capstone.CS_MODE_ARM)
        # Data in the code (a literal pool) is stepped over, not stopped at.
        md.skipdata = True
        _DISASSEMBLERS[thumb] = md
    return md


def session_calls(code: bytes, start: int, thumb: bool, image: Image) -> list[Call]:
    """The sends of the init in one function's code, straight through from `start`."""
    regs: dict[str, object] = {}
    found: list[Call] = []
    mask = 0xFFFFFFFF

    def known(text: str, pc: int) -> int | None:
        if text.startswith("#"):
            return _imm(text)
        r = _reg(text)
        if r == "pc":
            return pc
        v = regs.get(r) if r else None
        return v if isinstance(v, int) and v is not _SEL else None

    def put(r: str | None, v: object) -> None:
        if r is None:
            return
        if v is None:
            regs.pop(r, None)
        else:
            regs[r] = v & mask if isinstance(v, int) else v

    for addr, _size, mnemonic, ops in _disassembler(thumb).disasm_lite(code, start):
        if mnemonic == ".byte":
            regs.clear()
            continue
        stem = mnemonic.split(".")[0]
        parts = _operands(ops)
        pc = addr + (4 if thumb else 8)
        # adr, ldr (literal) and add/sub of pc with an immediate read pc
        # rounded down to a word in Thumb; add of pc as a register does not.
        aligned = pc & ~3 if thumb else pc
        d = _reg(parts[0]) if parts else None

        if stem in ("bl", "blx") or mnemonic in ("b", "b.w"):
            if regs.get("r1") is _SEL:
                found.append(_call(addr, regs.get("r2"), image))
            if stem != "b":
                for r in _CALL_CLOBBERS:
                    regs.pop(r, None)
            continue
        if stem == "movw" and len(parts) == 2:
            put(d, _imm(parts[1]) & 0xFFFF)
        elif stem == "movt" and len(parts) == 2:
            low = regs.get(d)
            put(d, (low & 0xFFFF) | ((_imm(parts[1]) & 0xFFFF) << 16)
                if isinstance(low, int) and low is not _SEL else None)
        elif stem in ("mov", "movs") and len(parts) == 2:
            src = _reg(parts[1])
            if parts[1].startswith("#"):
                put(d, _imm(parts[1]))
            elif src == "pc":
                put(d, pc)
            elif src:
                put(d, regs.get(src))
            else:
                put(d, None)
        elif stem == "adr" and len(parts) == 2:
            put(d, aligned + _imm(parts[1]))
        elif stem in ("add", "adds", "addw", "sub", "subs", "subw") and len(parts) in (2, 3):
            a, b = (parts[0], parts[1]) if len(parts) == 2 else (parts[1], parts[2])
            if _reg(a) == "pc" and b.startswith("#"):
                x, y = aligned, _imm(b)
            else:
                x, y = known(a, pc), known(b, pc)
            if x is None or y is None:
                put(d, None)
            else:
                put(d, x + y if stem.startswith("add") else x - y)
        elif stem == "ldr" and len(parts) >= 2 and parts[1].startswith("["):
            inner = [x.strip() for x in parts[1][1:parts[1].index("]")].split(",")]
            base = _reg(inner[0])
            at = aligned if base == "pc" else known(inner[0], pc)
            if len(inner) == 1:
                off = 0
            elif len(inner) == 2 and inner[1].startswith("#"):
                off = _imm(inner[1])
            elif len(inner) == 2 and _reg(inner[1]):
                off = known(inner[1], pc)
            else:
                off = None
            value = None
            if at is not None and off is not None:
                where = (at + off) & mask
                value = _SEL if where in image.selrefs else image.word(where)
            put(d, value)
            moved = _moved_base(parts)
            if moved != d:
                put(moved, None)
        else:
            for r in _written(stem, parts):
                regs.pop(r, None)
            put(_moved_base(parts), None)
    return found


def macho_image(mo: MachO) -> Image:
    """The CFStrings and the init's selector references of a binary, and its words."""
    cfstrings: dict[int, str] = {}
    selrefs: set[int] = set()

    def word(addr: int) -> int | None:
        try:
            return mo.u32(addr)
        except (ValueError, struct.error):
            return None

    for seg in ("__DATA", "__DATA_CONST"):
        sec = mo.section(seg, "__cfstring")
        if sec is not None:
            raw = mo.section_data(sec)
            for i in range(0, len(raw) - 15, 16):
                _isa, flags, ptr, length = struct.unpack_from("<4I", raw, i)
                try:
                    text = mo.read(ptr, length * 2 if flags & 0x10 else length)
                except ValueError:
                    continue
                cfstrings[sec.addr + i] = text.decode("utf-16-le" if flags & 0x10 else "utf-8", "replace")
        sec = mo.section(seg, "__objc_selrefs")
        if sec is not None:
            raw = mo.section_data(sec)
            for i in range(0, len(raw) - 3, 4):
                target = struct.unpack_from("<I", raw, i)[0]
                try:
                    if target and mo.cstring(target) == SELECTOR:
                        selrefs.add(sec.addr + i)
                except ValueError:
                    pass
    return Image(cfstrings, selrefs, word)


def init_calls(mo: MachO) -> tuple[int, list[Call]]:
    """(the init's selector references, the sends of it) in a binary's __text."""
    image = macho_image(mo)
    if not image.selrefs:
        return 0, []
    text = mo.section("__TEXT", "__text")
    if text is None:
        return len(image.selrefs), []
    code = mo.section_data(text)
    end = text.addr + text.size
    starts = sorted(a for a in mo.function_starts if text.addr <= a < end)
    if not starts:
        # No function is known: the whole section, as Thumb and as ARM.
        return len(image.selrefs), (session_calls(code, text.addr, True, image)
                                    + session_calls(code, text.addr, False, image))
    found: list[Call] = []
    for k, start in enumerate(starts):
        stop = starts[k + 1] if k + 1 < len(starts) else end
        found += session_calls(code[start - text.addr:stop - text.addr], start,
                               start in mo.thumb_functions, image)
    return len(image.selrefs), found


# ------------------------------------------------------------------- the types


def types_for(rec: dict) -> tuple[list[str], dict | None]:
    """The types an app's line gives the list, and its bundle identifier's with the reason, if it is one."""
    marks = rec.get("marks", [])
    if "gksession" not in marks and "peer_picker" not in marks:
        return [], None
    calls = rec.get("calls", [])
    types = {as_listed(service_type(c["session"])) for c in calls if c.get("session")}
    because = []
    if rec.get("error"):
        because.append("the executable could not be read")
    elif rec.get("encrypted"):
        because.append("the executable is encrypted")
    elif "gksession" not in marks:
        because.append("the peer picker alone")
    elif not calls:
        because.append("no call of the init was found")
    else:
        if any("session" in c and c["session"] is None for c in calls):
            because.append("a nil session ID")
        if any(c.get("session") == "" for c in calls):
            because.append("an empty session ID")
        if any(c.get("unread") for c in calls):
            because.append("a session ID not read")
    bundle_type = None
    if because:
        bid = rec.get("bundle_id")
        if isinstance(bid, str) and bid:
            bundle_type = {"type": as_listed(service_type(bid)), "because": "; ".join(because)}
            types.add(bundle_type["type"])
        else:
            bundle_type = {"type": None, "because": "; ".join(because) + "; no CFBundleIdentifier"}
    return sorted(types), bundle_type


def census(path: Path) -> dict:
    """One app's line."""
    rec: dict = {"path": str(path)}
    try:
        info, exe = read_bundle(path)
    except Exception as e:  # noqa: BLE001 -- any app that cannot be read is said so and passed
        rec["error"] = f"{type(e).__name__}: {e}"
        return rec
    rec["bundle_id"] = info.get("CFBundleIdentifier")
    rec["name"] = info.get("CFBundleDisplayName") or info.get("CFBundleName")
    rec["marks"] = [k for k, v in MARKS.items() if v in exe]
    rec["bonjour_strings"] = sorted({m.decode("ascii") for m in _TYPE_RE.findall(exe)})
    if "gksession" in rec["marks"] or "peer_picker" in rec["marks"]:
        try:
            mo = MachO(exe, str(path))
            rec["encrypted"] = mo.is_encrypted
            if "gksession" in rec["marks"] and not mo.is_encrypted:
                count, calls = init_calls(mo)
                rec["selrefs"] = count
                rec["calls"] = [c.as_json() for c in calls]
        except Exception as e:  # noqa: BLE001
            rec["error"] = f"{type(e).__name__}: {e}"
        rec["types"], rec["bundle_type"] = types_for(rec)
    return rec


def _said(rec: dict) -> bool:
    return bool(rec.get("error") or rec.get("marks") or rec.get("bonjour_strings"))


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", type=Path, help="an .ipa, an .app or a folder of them")
    ap.add_argument("-o", "--output", type=Path, help="write the apps' lines here, not on stdout")
    ap.add_argument("--plist", action="store_true",
                    help="write the types to list on stdout, one a line, sorted, none twice")
    ap.add_argument("-j", "--jobs", type=int, default=1,
                    help="read this many apps at once, each in a process of its own")
    ap.add_argument("--skip", action="append", default=[], metavar="NAME",
                    help="pass over every folder of this name")
    args = ap.parse_args(argv)

    found = bundles(args.paths, set(args.skip))
    out = open(args.output, "w", encoding="utf-8") if args.output else (None if args.plist else sys.stdout)
    from_sessions: set[str] = set()
    from_bundles: set[str] = set()
    uses = read_ids = unreadable = 0
    pool = multiprocessing.Pool(args.jobs) if args.jobs > 1 else None
    try:
        lines = pool.imap(census, found) if pool else map(census, found)
        for n, rec in enumerate(lines, 1):
            if out is not None and _said(rec):
                out.write(json.dumps(rec, ensure_ascii=False) + "\n")
                out.flush()
            unreadable += bool(rec.get("error"))
            if "types" in rec:
                uses += 1
                named = {as_listed(service_type(c["session"]))
                         for c in rec.get("calls", []) if c.get("session")}
                read_ids += bool(named)
                from_sessions |= named
                if rec["bundle_type"] and rec["bundle_type"]["type"]:
                    from_bundles.add(rec["bundle_type"]["type"])
            if n % 100 == 0:
                print(f"{n} of {len(found)}", file=sys.stderr, flush=True)
    finally:
        if pool:
            pool.close()
            pool.join()
        if out is not None and out is not sys.stdout:
            out.close()
    every = sorted(from_sessions | from_bundles)
    print(f"{len(found)} apps read, {unreadable} of them not; {uses} use GKSession or the peer "
          f"picker, a session ID read in {read_ids}; {len(every)} types, {len(from_sessions)} "
          f"from session IDs and {len(from_bundles)} from bundle identifiers", file=sys.stderr)
    if args.plist:
        for t in every:
            print(t)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

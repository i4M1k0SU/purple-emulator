#!/usr/bin/env python3
"""Where the emulator's answers differ from the device's.

    python3 tools/devprobe/compare.py DEVICE EMULATOR [--only PREFIX] [--same] [--all]

DEVICE and EMULATOR are what the measurement app said (tools/devprobe/), each
either its devprobe.jsonl or a log with its lines in it -- Purple Emulator's
Documents/ios32.log, a device's system log -- where each line is found after
"devprobe: ". A log may hold several runs; a run begins with the line that
says what ran ({"meta": ...}) and the last run in a file is the one read.

Every case named on either side is compared, by everything its line says but
its name and its kind: the value, the bytes, ok, a skip and its reason,
whether it was late, and whether the process died in it. Values are compared
as JSON, so 150.5 and 150.50 are the same. What differs is printed with its
kind, the device's line first; bytes are printed one above the other with
the hex digits that differ marked.

A run that died and was launched again goes on in the same file: the
process's end is a line of its own, {"case": ..., "died": true}, compared as
any other, and {"resume": ...} says where it went on, which is no case and
is counted apart. A large line (DPReportLarge) is all there in the
devprobe.jsonl and a summary in the log, {"case": ..., "large": {"length",
"fnv1a64"}}: a summary is compared with the other side's summary or with the
whole line's own, which is FNV-1a of its bytes, so a log and a file can be
compared; what in it differs is for the two files to say.

A case's kind is "abi" -- what the processor and the calling convention
decide, which is the same on every iOS -- "behaviour" -- what a framework
chose, which iOS changed from version to version and by the SDK an app was
linked against, so that one device's answer is one system's -- "core" --
what the A6 alone chose where the architecture leaves the choice open -- or
"device" -- a fact of the model, which Purple Emulator answers as the model
it says it is. The kind is read from either side's line; a line without one
(a run of before kinds were said) is taken for abi, and so is a kind this
does not know. The two runs are to be of the same build: the meta lines'
"sdk", the SDK the binary said it was linked against, and "runs", the cases
or the traps, are compared where both have them, and their "uuid", the
executable's, is said where it differs. And of the same cases: a launch that
asked for some alone (`devprobe://?only=NAME`) says "only" in its meta line,
and two runs that asked for different ones -- or one that asked and one of
every case -- are different runs.

The exit status is 1 when an abi case differs (any case, with --all), when a
run did not reach its end, or when the two runs are of builds linked against
different SDKs, of different runs or of different cases asked for; 2 when a
file holds no run; and 0 otherwise. The cases that differ are counted by kind, beside the cases of
each kind compared.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

PREFIX = "devprobe: "
KINDS = ("abi", "behaviour", "core", "device")
# The kinds whose difference is no failure unless --all: the version's, the
# processor's and the model's answers, which Purple Emulator may answer
# otherwise on purpose.
LENIENT = ("behaviour", "core", "device")


class Run:
    def __init__(self, source: str):
        self.source = source
        self.meta: dict = {}
        self.cases: dict[str, dict] = {}
        # Each case's line as it was written, of which a large line's summary
        # is FNV-1a.
        self.raw: dict[str, str] = {}
        self.repeated: list[str] = []
        self.resumes: list[dict] = []
        self.done: int | None = None
        self.lines = 0


def read_run(path: Path) -> Run | None:
    """The last run in a file, or None if it holds none."""
    runs: list[Run] = []
    for raw in path.read_text(errors="replace").splitlines():
        text = raw.strip()
        if not text.startswith("{"):
            at = raw.find(PREFIX + "{")
            if at < 0:
                continue
            text = raw[at + len(PREFIX):].strip()
        try:
            obj = json.loads(text)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        if "meta" in obj:
            runs.append(Run(str(path)))
            runs[-1].meta = obj
            continue
        if not runs:
            # Lines before any meta line: a file cut at its start.
            runs.append(Run(str(path)))
        run = runs[-1]
        if "resume" in obj:
            # Where a run that died went on: no case.
            run.resumes.append(obj)
        elif "done" in obj:
            run.done = obj["done"]
        elif "case" in obj:
            name = str(obj.pop("case"))
            if name in run.cases:
                run.repeated.append(name)
            run.cases[name] = obj
            run.raw[name] = text
            run.lines += 1
    return runs[-1] if runs else None


def fnv1a64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for b in data:
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def is_summary(line: dict | None) -> bool:
    return bool(line) and isinstance(line.get("large"), dict) and set(line) <= {"kind", "large"}


def summary_of(run: Run, name: str) -> dict | None:
    """What a large line's summary says of the case's line in `run`: its own
    where it is a summary, or that of the whole line."""
    line = run.cases.get(name)
    if line is None:
        return None
    if is_summary(line):
        return {k: line["large"].get(k) for k in ("length", "fnv1a64")}
    raw = run.raw[name].encode("utf-8")
    return {"length": len(raw), "fnv1a64": f"0x{fnv1a64(raw):016x}"}


def describe(run: Run) -> str:
    m = run.meta
    who = " ".join(str(m[k]) for k in ("system", "machine") if m.get(k)) or "(no meta line)"
    built = f", linked against SDK {m['sdk']}" if m.get("sdk") else ""
    runs = f", a run of {m['runs']}" if m.get("runs") else ""
    if m.get("only"):
        runs += f" asking for {m['only']} alone"
    end = f"done {run.done}" if run.done is not None else "NOT DONE"
    died = sum(1 for line in run.cases.values() if line.get("died"))
    went_on = (f", resumed {len(run.resumes)} time{'s' if len(run.resumes) != 1 else ''}"
               f" after {died} death{'s' if died != 1 else ''}") if run.resumes else ""
    return f"{who}{built}{runs}: {run.lines} lines, {end}{went_on}"


def marked(a: str, b: str) -> str:
    """Carets under the characters of b that are not a's."""
    return "".join("^" if i >= len(a) or a[i] != ch else " " for i, ch in enumerate(b)).rstrip()


def kind_of(*lines: dict | None) -> str:
    for line in lines:
        if line and line.get("kind"):
            return str(line["kind"])
    return "abi"


def fails(kind: str) -> bool:
    """Whether a difference of this kind fails a run without --all: abi's,
    and a kind not known, which is held as abi is."""
    return kind not in LENIENT


def without_kind(line: dict | None) -> dict | None:
    return None if line is None else {k: v for k, v in line.items() if k != "kind"}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("device", type=Path)
    ap.add_argument("emulator", type=Path)
    ap.add_argument("--only", default="", help="compare only the cases whose names begin with this")
    ap.add_argument("--same", action="store_true", help="print the cases that agree as well")
    ap.add_argument("--all", action="store_true",
                    help="exit 1 on a behaviour case that differs as well as on an abi one")
    args = ap.parse_args()

    runs = []
    for p in (args.device, args.emulator):
        r = read_run(p)
        if r is None:
            print(f"{p}: no devprobe lines in it", file=sys.stderr)
            return 2
        runs.append(r)
    dev, emu = runs
    print(f"device:   {describe(dev)}")
    print(f"emulator: {describe(emu)}")

    problems = 0
    for side, r in (("device", dev), ("emulator", emu)):
        if r.done is None:
            print(f"{side}: the run did not reach its end")
            problems += 1
        elif r.done != r.lines:
            print(f"{side}: said done {r.done} with {r.lines} lines of cases in it")
            problems += 1
        for name in r.repeated:
            print(f"{side}: {name} was said more than once; the last is compared")
    sdks = (dev.meta.get("sdk"), emu.meta.get("sdk"))
    if all(sdks) and sdks[0] != sdks[1]:
        print(f"the runs are of different builds: the device's says SDK {sdks[0]}, "
              f"the emulator's SDK {sdks[1]}")
        problems += 1
    # A run before builds of traps were is a run of cases.
    kinds_of_run = tuple(r.meta.get("runs", "cases") if r.meta else None for r in (dev, emu))
    if all(kinds_of_run) and kinds_of_run[0] != kinds_of_run[1]:
        print(f"the runs are of different runs: the device's of {kinds_of_run[0]}, "
              f"the emulator's of {kinds_of_run[1]}")
        problems += 1
    # A run of every case says no "only".
    asked = tuple(r.meta.get("only", "") if r.meta else None for r in (dev, emu))
    if None not in asked and asked[0] != asked[1]:
        print(f"the runs are of different cases: the device's asked for {asked[0] or 'every case'}, "
              f"the emulator's for {asked[1] or 'every case'}")
        problems += 1
    uuids = (dev.meta.get("uuid"), emu.meta.get("uuid"))
    if all(uuids) and uuids[0] != uuids[1]:
        print(f"the runs are of different executables (uuid {uuids[0]} and {uuids[1]}): "
              "the cases one has and the other has not are said as such")

    names = [n for n in dict.fromkeys(list(dev.cases) + list(emu.cases)) if n.startswith(args.only)]
    differ: dict[str, int] = {}
    compared: dict[str, int] = {}
    for name in names:
        a, b = without_kind(dev.cases.get(name)), without_kind(emu.cases.get(name))
        kind = kind_of(dev.cases.get(name), emu.cases.get(name))
        compared[kind] = compared.get(kind, 0) + 1
        if a is not None and b is not None and (is_summary(a) or is_summary(b)):
            # A large line: by its summary.
            sa, sb = summary_of(dev, name), summary_of(emu, name)
            if sa == sb:
                if args.same:
                    print(f"\n  same  {name} [{kind}]: large, {json.dumps(sa, sort_keys=True)}")
                continue
            differ[kind] = differ.get(kind, 0) + 1
            print(f"\n{name} [{kind}]")
            print(f"  large     device:   {json.dumps(sa, sort_keys=True)}")
            print(f"            emulator: {json.dumps(sb, sort_keys=True)}")
            print("            (the two devprobe.jsonl files have the whole lines)")
            continue
        if a == b:
            if args.same:
                print(f"\n  same  {name} [{kind}]: {json.dumps(a, sort_keys=True)}")
            continue
        differ[kind] = differ.get(kind, 0) + 1
        print(f"\n{name} [{kind}]")
        if a is None or b is None:
            print(f"  only on the {'emulator' if a is None else 'device'}: "
                  f"{json.dumps(a if b is None else b, sort_keys=True)}")
            continue
        for key in dict.fromkeys(list(a) + list(b)):
            if a.get(key) == b.get(key):
                continue
            if key == "bytes" and isinstance(a.get(key), str) and isinstance(b.get(key), str):
                print(f"  bytes     device:   {a[key]}")
                print(f"            emulator: {b[key]}")
                print(f"                      {marked(a[key], b[key])}")
                continue
            if isinstance(a.get(key), dict) and isinstance(b.get(key), dict):
                for sub in dict.fromkeys(list(a[key]) + list(b[key])):
                    if a[key].get(sub) != b[key].get(sub):
                        print(f"  {key}.{sub}")
                        print(f"            device:   {json.dumps(a[key].get(sub))}")
                        print(f"            emulator: {json.dumps(b[key].get(sub))}")
                continue
            print(f"  {key}")
            print(f"            device:   {json.dumps(a.get(key))}")
            print(f"            emulator: {json.dumps(b.get(key))}")
    total = sum(differ.values())
    by_kind = ", ".join(f"{n} {k}" for k, n in sorted(differ.items()))
    print(f"\n{total} of {len(names)} cases differ" + (f": {by_kind}" if by_kind else ""))
    order = [k for k in KINDS if k in compared] + sorted(k for k in compared if k not in KINDS)
    if compared:
        print("by kind: " + ", ".join(f"{k} {differ.get(k, 0)} of {compared[k]}"
                                      + ("" if fails(k) else " (not failing without --all)")
                                      for k in order))
    failing = total if args.all else sum(n for k, n in differ.items() if fails(k))
    return 1 if failing or problems else 0


if __name__ == "__main__":
    raise SystemExit(main())

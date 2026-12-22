#!/usr/bin/env python3
"""Put the code of a corpus's binaries through the lowering, and hold what it builds to a record.

The lowering is Rust. While the C++ it was written from was kept beside it
this handed each binary to both and said where they differed; there is one
lowering now, and what this does is what its `--record` and `--hold` did
then, on what apps really shipped: the executable of every app in the
archives it is given, and the libraries the app carries with it, each handed
to `m32run --lower-diff frozen-image BINARY record`, which builds the code
map, the records and the pc map and answers with a line for the map's span,
one for each of its four bitmaps, one for what the walk counted, one for the
records and one for the pc map -- or with the sentence the binary was refused
or guarded with.

    python3 -I tools/compat/lower_corpus_diff.py --apps apps.jsonl --out out.jsonl
    python3 -I tools/compat/lower_corpus_diff.py One.ipa Two.ipa

`--apps` is a survey's list, a JSON object a line with `key`, `source` (the
.ipa) and `identifier`; archives may also be named outright. Of each archive
three kinds of member are read: the app's own executable, named by
CFBundleExecutable in its Info.plist; every `Frameworks/*.dylib`; and the
executable of every `*.framework`, the file named as the framework is. A
member already seen in another archive -- the same CRC-32 and length -- is not
read again.

One app at a time: its binaries are written under a directory of their own
in TMPDIR, by a number and not by the name the archive gives them, `m32run`
reads them, and the directory is deleted before the next archive is opened.
The archives are somebody else's data: nothing in one is trusted to be what
it says, and nothing from one is run.

One line of JSON for each archive goes to `--out`, and a total to stdout. A
binary is `built`, `refused`, or `guarded`: refused by the Mach-O reader for
its size or its shape before it reads further. The exit status is 1 if a
line was not the record's or `m32run` gave up, and 0 otherwise. Meant to be
run with -I: it imports nothing but the standard library, and reads nothing
but the files it is given.

Beside those it reads the private overlay's compat.toml, which says what it
never opens -- directories of archives known to be bad, and titles, by their
key in a survey and by their bundle identifier (tools/compat/denied.py);
`--denied-under DIR` adds a directory. An overlay that is there and cannot be
read stops it before it opens anything.

`--record FILE` writes a line an archive, named by the SHA-256 of the
archive, with how many lines its binaries' builds came to and a digest of
them, and `--hold FILE` holds a pass to what was written down
(tools/compat/frozen_corpus.py). Every binary of an archive is built then,
seen in another or not. With neither it is a pass that counts what was
built, refused and guarded.
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent


def denied_list():
    """tools/compat/denied.py, loaded by its path: -I leaves this directory off sys.path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location("denied", Path(__file__).resolve().with_name("denied.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Archives that are not read at all -- directories of archives known to be bad,
# and titles, by their key in a survey and by their bundle identifier -- as the
# private overlay's compat.toml says (tools/compat/denied.py); --denied-under
# adds directories.
DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()

# No binary of the era is longer than this, and a member that says it is is not
# written out.
MAX_BINARY = 1 << 30
# An Info.plist longer than this is not one.
MAX_PLIST = 4 << 20
# How long m32run may take over one app's binaries.
TIMEOUT = 3600


def denied(path: str, key: str = "", identifier: str = "") -> str:
    """Why an archive is not read, or the empty string."""
    real = os.path.realpath(path)
    for prefix in DENIED_UNDER:
        if path.startswith(prefix) or real.startswith(prefix):
            return "under a directory that is not read"
    if key in DENIED_KEYS or identifier in DENIED_IDENTIFIERS:
        return "a title that is not read"
    return ""


def app_root(names: list[str]) -> str:
    """`Payload/<Name>.app/` of the first app the archive holds, or the empty string."""
    for name in names:
        parts = name.split("/")
        if len(parts) >= 3 and parts[0] == "Payload" and parts[1].endswith(".app"):
            return "/".join(parts[:2]) + "/"
    return ""


def bundle_info(z: zipfile.ZipFile, root: str) -> dict:
    """The app's Info.plist as a dictionary, or an empty one."""
    try:
        info = z.getinfo(root + "Info.plist")
        if info.file_size > MAX_PLIST:
            return {}
        got = plistlib.loads(z.read(info))
        return got if isinstance(got, dict) else {}
    except Exception:  # noqa: BLE001 -- whatever a damaged archive or plist raises
        return {}


def wanted_members(z: zipfile.ZipFile) -> tuple[str, list[tuple[str, zipfile.ZipInfo]]]:
    """The bundle identifier, and (kind, member) for each binary of the app worth reading."""
    infos = z.infolist()
    root = app_root([m.filename for m in infos])
    if not root:
        return "", []
    info = bundle_info(z, root)
    identifier = info.get("CFBundleIdentifier")
    executable = info.get("CFBundleExecutable")
    if not isinstance(executable, str) or not executable or "/" in executable:
        executable = root.split("/")[1].removesuffix(".app")
    out: list[tuple[str, zipfile.ZipInfo]] = []
    for m in infos:
        name = m.filename
        if not name.startswith(root) or name.endswith("/"):
            continue
        rest = name[len(root):]
        parts = rest.split("/")
        if rest == executable:
            out.append(("executable", m))
        elif len(parts) == 2 and parts[0] == "Frameworks" and parts[1].endswith(".dylib"):
            out.append(("dylib", m))
        elif (len(parts) >= 2 and parts[-2].endswith(".framework")
              and parts[-1] == parts[-2].removesuffix(".framework")):
            out.append(("framework", m))
    return identifier if isinstance(identifier, str) else "", out


def write_member(z: zipfile.ZipFile, m: zipfile.ZipInfo, dest: Path) -> str:
    """Writes a member to `dest`. Why it could not be, or the empty string."""
    if m.file_size > MAX_BINARY:
        return f"{m.file_size} bytes, which no binary is"
    try:
        with z.open(m) as src, open(dest, "wb") as out:
            left = MAX_BINARY
            while True:
                block = src.read(min(1 << 20, left + 1))
                if not block:
                    break
                left -= len(block)
                if left < 0:
                    return "inflates past what it says"
                out.write(block)
    except (OSError, zipfile.BadZipFile, zlib.error, EOFError, RuntimeError, NotImplementedError,
            ValueError, struct.error) as e:
        return f"{type(e).__name__}: {e}"
    return ""


def frozen_corpus():
    """tools/compat/frozen_corpus.py, loaded by its path: -I leaves this directory off sys.path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "frozen_corpus", Path(__file__).resolve().with_name("frozen_corpus.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def frozen_binaries(m32run: str, modes: list[list[str]], files: list[tuple[str, str, Path]]) -> tuple[list[str], str]:
    """The lines `m32run MODE FILE record` prints for each file, in order, and why it gave up or ""."""
    lines: list[str] = []
    for _, member, path in files:
        for mode in modes:
            try:
                r = subprocess.run([m32run, *mode, str(path), "record"], capture_output=True, timeout=TIMEOUT)
            except subprocess.TimeoutExpired:
                return lines, f"m32run took more than {TIMEOUT} seconds over {member}"
            said = [l for l in r.stdout.decode("utf-8", "replace").splitlines() if l and not l.startswith("#")]
            if r.returncode != 0 or not said:
                return lines, (f"m32run {' '.join(mode)} exited {r.returncode} over {member}: "
                               f"{r.stderr.decode('utf-8', 'replace')[-300:]}")
            lines += said
    return lines, ""


def verdict(lines: list[str]) -> str:
    """What a binary's lines say became of it: built, refused, or guarded."""
    parts = {l.split()[0].rsplit("/", 1)[-1] for l in lines}
    return "guarded" if "guarded" in parts else "refused" if "refused" in parts else "built"


def one_archive(path: str, key: str, m32run: str, tmp: Path, seen: set[tuple[int, int]],
                frozen: bool = False) -> dict:
    """Every binary of one archive, written out, built, and deleted."""
    result: dict = {"key": key, "archive": path, "binaries": []}
    try:
        z = zipfile.ZipFile(path)
    except (OSError, zipfile.BadZipFile, ValueError, NotImplementedError, struct.error, EOFError) as e:
        result["unreadable"] = f"{type(e).__name__}: {e}"
        return result
    work = Path(tempfile.mkdtemp(prefix="lower-", dir=tmp))
    try:
        with z:
            identifier, members = wanted_members(z)
            result["identifier"] = identifier
            why = denied(path, key, identifier)
            if why:
                result["skipped"] = why
                return result
            files: list[tuple[str, str, Path]] = []
            for kind, m in members:
                # A record's line is the archive's own: every binary of it, seen before or not.
                if not frozen and (m.CRC, m.file_size) in seen:
                    result.setdefault("repeated", []).append(m.filename)
                    continue
                seen.add((m.CRC, m.file_size))
                dest = work / f"{len(files)}.bin"
                why = write_member(z, m, dest)
                if why:
                    result["binaries"].append({"member": m.filename, "kind": kind,
                                               "verdict": "unreadable", "said": why})
                    dest.unlink(missing_ok=True)
                    continue
                files.append((kind, m.filename, dest))
        lines: list[str] = []
        for kind, member, dest in files:
            mine, why = frozen_binaries(m32run, [["--lower-diff", "frozen-image"]], [(kind, member, dest)])
            if why:
                result["error"] = why
                break
            result["binaries"].append({"member": member, "kind": kind, "bytes": dest.stat().st_size,
                                       "verdict": verdict(mine)})
            lines += mine
        if frozen and "error" not in result:
            result["frozen"] = [frozen_corpus().sha256(path), *frozen_corpus().collapsed(lines)]
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return result


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("archives", nargs="*", help=".ipa files to read")
    ap.add_argument("--apps", help="a survey's apps.jsonl: key, source and identifier a line")
    ap.add_argument("--only", help="keys to read from --apps, separated by commas")
    ap.add_argument("--limit", type=int, default=0, help="stop after this many archives")
    ap.add_argument("--m32run", default=str(ROOT / "build/m32run"), help="the m32run to run")
    ap.add_argument("--out", help="write a line of JSON for each archive here")
    ap.add_argument("--tmp", help="where binaries are written while they are read (default TMPDIR)")
    ap.add_argument("--record", help="write a line an archive of what the lowering built")
    ap.add_argument("--hold", help="hold this pass to the lines --record wrote there")
    ap.add_argument("--denied-under", action="append", default=[], metavar="DIR",
                    help="a directory whose archives are not opened, beside the ones the "
                         "private overlay's compat.toml names (may be given again)")
    args = ap.parse_args()
    global DENIED_UNDER
    DENIED_UNDER += denied_list().directories(args.denied_under)
    frozen = frozen_corpus().Frozen(
        "corpus/lower", args.record, args.hold,
        "What the lowering built of the binaries of each archive of a corpus (tools/compat/lower_corpus_diff.py).")

    rows: list[tuple[str, str, str]] = [(os.path.basename(a), a, "") for a in args.archives]
    if args.apps:
        only = set(args.only.split(",")) if args.only else None
        with open(args.apps) as f:
            for line in f:
                if not line.strip():
                    continue
                r = json.loads(line)
                source = r.get("archive") or r.get("source") or ""
                if source.lower().endswith(".ipa") and (only is None or r.get("key") in only):
                    rows.append((r.get("key", ""), source, r.get("identifier", "")))
    if args.limit:
        rows = rows[:args.limit]
    if not Path(args.m32run).is_file():
        print(f"no {args.m32run}: run make first", file=sys.stderr)
        return 2
    tmp = Path(args.tmp or tempfile.gettempdir())
    tmp.mkdir(parents=True, exist_ok=True)

    out = open(args.out, "w") if args.out else None
    seen: set[tuple[int, int]] = set()
    total = {"archives": 0, "skipped": 0, "unreadable": 0, "binaries": 0, "built": 0, "refused": 0,
             "guarded": 0, "member_unreadable": 0, "errors": 0}
    for key, path, identifier in rows:
        why = denied(path, key, identifier)
        result = ({"key": key, "archive": path, "skipped": why} if why
                  else one_archive(path, key, args.m32run, tmp, seen, frozen.wanted))
        if "frozen" in result:
            frozen.add(*result["frozen"])
        if "skipped" in result:
            total["skipped"] += 1
        elif "unreadable" in result:
            total["unreadable"] += 1
        else:
            total["archives"] += 1
        for b in result.get("binaries", []):
            if b["verdict"] == "unreadable":
                total["member_unreadable"] += 1
                continue
            total["binaries"] += 1
            total[b["verdict"]] += 1
            if b["verdict"] == "guarded":
                print(f"GUARDED {result['key']}: {b['member']}", flush=True)
        if "error" in result:
            total["errors"] += 1
            print(f"ERROR {result['key']}: {result['error']}", flush=True)
        if out:
            out.write(json.dumps(result, ensure_ascii=False) + "\n")
            out.flush()
    if out:
        out.close()
    print(json.dumps(total))
    wrong = frozen.finish()
    return 1 if total["errors"] or wrong else 0


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Put the archives of a corpus through the .ipa reader, and hold what it leaves to a record.

The reader of an .ipa is Rust. While the C++ it was written from was kept
beside it this gave each archive to both and said where they differed; there
is one reader now, and what this does is what its `--record` and `--hold` did
then, on what people really packed: each archive it is given goes to `m32run
--unzip-frozen ARCHIVE record`, which extracts it, writes down the result,
every call of the progress bar and the whole tree -- each path with its kind,
mode, length and SHA-256 or link target -- removes the tree and answers with
a digest of what it wrote down.

    python3 -I tools/compat/unzip_corpus_diff.py --apps apps.jsonl --out out.jsonl
    python3 -I tools/compat/unzip_corpus_diff.py One.ipa Two.ipa

`--apps` is a survey's list, a JSON object a line with `key`, `source` (the
.ipa) and `identifier`; archives may also be named outright. An archive is
somebody else's data: this reads its central directory, for how much room its
tree needs, and nothing else of it.

A tree is on the disk only while its archive is read, and a few gigabytes
at the largest. Before an archive is started the volume under `--work` must
have room for its tree, for the trees of the archives being read at that
moment, and `--free-gb` beyond that (5 by default); an archive waits while
others hold the room, and is passed over, and said to be, when the disk could
not hold it even alone.

`--record FILE` writes a line an archive, named by the SHA-256 of the
archive, with how many paths it left and a digest of the result, of every
call of the bar bit for bit and of the tree, and `--hold FILE` holds a pass
to what was written down (tools/compat/frozen_corpus.py). With neither it is
a pass that says which archives the reader gave up on.

One line of JSON for each archive goes to `--out`, which is appended to: an
archive whose key already has a result there is not read again, so a run
that was stopped goes on where it stopped. A total goes to stdout. The exit
status is 1 if a line was not the record's or m32run gave up on an archive,
and 0 otherwise.
Meant to be run with -I: it imports nothing but the standard library.

It reads the private overlay's compat.toml, which says what it never
opens -- directories of archives known to be bad, and titles, by their
key in a survey and by their bundle identifier (tools/compat/denied.py);
`--denied-under DIR` adds a directory. An overlay that is there and cannot be
read stops it before it opens anything.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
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

# One archive is an extraction and a reading of the tree; an hour is past
# anything a corpus holds, and a reader that hangs must not hold the run.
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


def expanded(path: str) -> int:
    """The bytes an archive's tree may take, by its central directory.

    Every member is counted, not only the bundle's: more room than is needed
    is the safe mistake. An archive zipfile cannot read -- the readers refuse
    most of those before they write anything -- is taken for four times its
    own length.
    """
    try:
        with zipfile.ZipFile(path) as z:
            return sum(max(m.file_size, 0) for m in z.infolist())
    except (OSError, zipfile.BadZipFile, ValueError, NotImplementedError, struct.error, EOFError):
        try:
            return 4 * os.path.getsize(path)
        except OSError:
            return 0


class Room:
    """The disk under the work directory, shared out between the archives being read."""

    def __init__(self, work: Path, keep: int):
        self.work, self.keep = work, keep
        self.held = 0
        self.running = 0
        self.turn = threading.Condition()

    def take(self, need: int) -> bool:
        """Waits for room for `need` bytes; False if the disk cannot hold them even alone."""
        with self.turn:
            while True:
                free = shutil.disk_usage(self.work).free
                if free - self.held - need >= self.keep:
                    self.held += need
                    self.running += 1
                    return True
                if self.running == 0:
                    return False
                self.turn.wait(timeout=30)

    def give(self, need: int) -> None:
        with self.turn:
            self.held -= need
            self.running -= 1
            self.turn.notify_all()


def frozen_corpus():
    """tools/compat/frozen_corpus.py, loaded by its path: -I leaves this directory off sys.path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "frozen_corpus", Path(__file__).resolve().with_name("frozen_corpus.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def one_archive(key: str, path: str, m32run: str, room: Room) -> dict:
    result: dict = {"key": key, "archive": path}
    need = expanded(path)
    result["expanded"] = need
    if not room.take(need):
        # Not a result: a later run, with more room, reads it.
        result["no_room"] = True
        return result
    work = tempfile.mkdtemp(prefix="unzip-diff-", dir=room.work)
    try:
        began = time.monotonic()
        try:
            r = subprocess.run([m32run, "--unzip-frozen", path, "record"], capture_output=True,
                               env={**os.environ, "TMPDIR": work}, timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            result["error"] = f"no answer in {TIMEOUT} s"
            return result
        result["seconds"] = round(time.monotonic() - began, 3)
        words = r.stdout.decode("utf-8", "replace").split()
        if r.returncode != 0 or len(words) != 3 or not words[0].startswith("unzip/"):
            result["error"] = (f"m32run exited {r.returncode}: "
                               + r.stderr.decode("utf-8", "replace")[-300:])
            return result
        result["result"] = "recorded"
        result["frozen"] = [words[0][len("unzip/"):], int(words[1]), words[2]]
        return result
    finally:
        shutil.rmtree(work, ignore_errors=True)
        room.give(need)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("archives", nargs="*", help=".ipa files to read")
    ap.add_argument("--apps", help="a survey's apps.jsonl: key, source and identifier a line")
    ap.add_argument("--only", help="keys to read from --apps, separated by commas")
    ap.add_argument("--limit", type=int, default=0, help="stop after this many archives")
    ap.add_argument("--m32run", default=str(ROOT / "build/m32run"), help="the m32run to run")
    ap.add_argument("--out", help="append a line of JSON for each archive here, and skip what it holds")
    ap.add_argument("--work", help="where the trees are made and removed (default: $TMPDIR)")
    ap.add_argument("--free-gb", type=float, default=5.0, help="room to leave on the disk")
    ap.add_argument("--jobs", type=int, default=2, help="archives read at once")
    ap.add_argument("--record", help="write a line an archive of what the reader left")
    ap.add_argument("--hold", help="hold this pass to the lines --record wrote there")
    ap.add_argument("--denied-under", action="append", default=[], metavar="DIR",
                    help="a directory whose archives are not opened, beside the ones the "
                         "private overlay's compat.toml names (may be given again)")
    args = ap.parse_args()
    global DENIED_UNDER
    DENIED_UNDER += denied_list().directories(args.denied_under)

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

    frozen = frozen_corpus().Frozen(
        "corpus/unzip", args.record, args.hold,
        "What the reader of an .ipa left of each archive of a corpus (tools/compat/unzip_corpus_diff.py).")
    done: set[str] = set()
    if args.out and os.path.exists(args.out):
        with open(args.out) as f:
            for line in f:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue  # a line cut short by whatever stopped the run
                # A pass goes on from the lines it has; the result of a
                # comparison of two readers, from before, is not one of them.
                if "result" in r and "frozen" not in r:
                    continue
                if "result" in r or "skipped" in r:
                    done.add(r.get("key", ""))
                if "frozen" in r:
                    frozen.add(*r["frozen"])
    out = open(args.out, "a") if args.out else None

    work = Path(args.work or tempfile.gettempdir())
    work.mkdir(parents=True, exist_ok=True)
    room = Room(work, int(args.free_gb * (1 << 30)))
    total = {"archives": 0, "errors": 0, "skipped": 0, "resumed": 0, "paths": 0}
    said = threading.Lock()

    def record(result: dict) -> None:
        with said:
            if "skipped" in result or "no_room" in result:
                total["skipped"] += 1
                why = result.get("skipped", "no room on the disk for its tree")
                print(f"SKIPPED {result['key']}: {why}", flush=True)
            elif "error" in result:
                total["errors"] += 1
                print(f"ERROR {result['key']}: {result['error']}", flush=True)
            else:
                total["archives"] += 1
                total["paths"] += result["frozen"][1]
                frozen.add(*result["frozen"])
            if out:
                out.write(json.dumps(result, ensure_ascii=False) + "\n")
                out.flush()

    with concurrent.futures.ThreadPoolExecutor(max(args.jobs, 1)) as pool:
        pending = []
        for key, path, identifier in rows:
            why = denied(path, key, identifier)
            if why:
                if key not in done:
                    record({"key": key, "archive": path, "skipped": why})
                else:
                    total["resumed"] += 1
                continue
            if key in done:
                total["resumed"] += 1
                continue
            pending.append(pool.submit(one_archive, key, path, args.m32run, room))
        for p in concurrent.futures.as_completed(pending):
            record(p.result())
    if out:
        out.close()
    print(json.dumps(total))
    wrong = frozen.finish()
    return 1 if total["errors"] or wrong else 0


if __name__ == "__main__":
    raise SystemExit(main())

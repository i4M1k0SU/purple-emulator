#!/usr/bin/env python3
"""List the distinct lowered records of every .i32 image under a directory, for m32run --interpreter-diff.

`m32run --interpreter-diff corpus` runs every distinct record it is given through
the interpreter, against several register files each, and says how each
ended, which records were the host's and which no lowering makes, and what a
run showed wrong by itself. (While the interpreter moved to Rust with the C++
kept beside it, the same mode held the two to each other a record at a time;
the C++ is deleted, and what it answered for the staged image's records is
on record, tests/frozen/interpreter.txt.) This finds what to give it. Every `.i32` under the
directories named is read where it is -- its header, then its code, sixteen
bytes a record -- and each record not seen before is kept, with the marker the
linear sweep leaves in the condition byte taken off, since it is not part of
the instruction.

    python3 -I tools/compat/interpreter_corpus.py build/apps --out build/interpreter-corpus.rec
    python3 -I tools/compat/interpreter_corpus.py build/apps other/images --out all.rec --run

`--out` gets the records, sorted, one after another with nothing between
them, which is a file `m32run --interpreter-diff corpus` reads as it reads an
image. `--run` then hands that file to m32run (`--m32run` says where it is,
`-k` how many register files a record) and the exit status is its: 1 if any
run was wrong by itself. One line of JSON an image goes to stdout -- how many records
it has and how many of them no earlier image had -- and a total after them.

An image is somebody else's data and nothing in it is trusted: a header whose
numbers do not fit the file is said and skipped. Meant to be run with -I: it
imports nothing but the standard library and tools/packed_image.py, which has
m32run expand an image kept packed, and reads nothing but the files under the
directories it is given.

Beside those it reads the private overlay's compat.toml, which says what it
never opens -- directories of images known to be bad, and titles, by their
key in a survey and by their bundle identifier (tools/compat/denied.py);
`--denied-under DIR` adds a directory. An overlay that is there and cannot be
read stops it before it opens anything.
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent


def loaded(file: Path):
    """A module of tools/, loaded by its path: -I leaves this directory off sys.path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(file.stem, file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def denied_list():
    return loaded(Path(__file__).resolve().with_name("denied.py"))


packed_image = loaded(ROOT / "tools/packed_image.py")


# What is not read at all -- directories of archives known to be bad, and
# titles, by their key in a survey and by their bundle identifier, wherever
# either appears in a path -- as the private overlay's compat.toml says
# (tools/compat/denied.py); --denied-under adds directories.
DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()

MAGIC = b"IOS32IMG"
HEADER = 128
RECORD = 16
# n_code and off_code: the eighteenth and nineteenth words after the magic.
N_CODE_AT = 8 + 4 * 17


def denied(path: Path) -> bool:
    """Whether a path, as written or as it resolves, is one this must not open."""
    for text in {str(path), os.path.realpath(path)}:
        if any((text + "/").startswith(d) or d in text + "/" for d in DENIED_UNDER):
            return True
        parts = set(Path(text).parts)
        if parts & DENIED_KEYS or parts & DENIED_IDENTIFIERS:
            return True
        if any(k in text for k in DENIED_KEYS | DENIED_IDENTIFIERS):
            return True
    return False


def images_under(top: Path):
    """Every .i32 under a directory, or the file itself, in a fixed order."""
    if top.is_file():
        if not denied(top):
            yield top
        return
    for here, dirs, files in os.walk(top, followlinks=True):
        dirs[:] = sorted(d for d in dirs if not denied(Path(here) / d))
        for name in sorted(files):
            path = Path(here) / name
            if name.endswith(".i32") and not denied(path):
                yield path


def records_of(path: Path, m32run: Path = packed_image.M32RUN):
    """The records of one image, sixteen bytes each, or a reason it has none."""
    try:
        image = packed_image.whole(path, m32run)
    except subprocess.CalledProcessError:
        return None, "a packed image that does not expand"
    if len(image) < HEADER or image[:8] != MAGIC:
        return None, "not an image"
    n_code, off_code = struct.unpack_from("<II", image, N_CODE_AT)
    if off_code < HEADER or off_code + n_code * RECORD > len(image):
        return None, f"its code ({n_code} records at {off_code}) does not fit its {len(image)} bytes"
    return image[off_code:off_code + n_code * RECORD], ""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("where", nargs="+", type=Path, help="directories of images, or images")
    ap.add_argument("--out", type=Path, required=True, help="where the distinct records go")
    ap.add_argument("--run", action="store_true", help="then run m32run --interpreter-diff corpus on them")
    ap.add_argument("--m32run", type=Path, default=ROOT / "build/m32run")
    ap.add_argument("-k", type=int, default=8, help="register files a record, for --run")
    ap.add_argument("--denied-under", action="append", default=[], metavar="DIR",
                    help="a directory whose images are not read, beside the ones the "
                         "private overlay's compat.toml names (may be given again)")
    args = ap.parse_args()
    global DENIED_UNDER
    DENIED_UNDER += denied_list().directories(args.denied_under)

    seen: set[bytes] = set()
    images = total = skipped = 0
    done: set[str] = set()
    for top in args.where:
        if denied(top):
            print(f"interpreter_corpus: {top} is not read", file=sys.stderr)
            continue
        for path in images_under(top):
            real = os.path.realpath(path)
            if real in done:
                continue
            done.add(real)
            code, why = records_of(path, args.m32run)
            if code is None:
                skipped += 1
                print(json.dumps({"image": str(path), "skipped": why}))
                continue
            before = len(seen)
            view = memoryview(code)
            for at in range(0, len(code), RECORD):
                rec = bytearray(view[at:at + RECORD])
                rec[2] &= 0x0F
                seen.add(bytes(rec))
            images += 1
            total += len(code) // RECORD
            print(json.dumps({"image": str(path), "records": len(code) // RECORD, "new": len(seen) - before}),
                  flush=True)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with open(args.out, "wb") as f:
        for rec in sorted(seen):
            f.write(rec)
    print(json.dumps({"images": images, "skipped": skipped, "records": total, "distinct": len(seen),
                      "out": str(args.out)}))
    if not args.run:
        return 0
    env = dict(os.environ)
    r = subprocess.run([str(args.m32run), "--interpreter-diff", "corpus", "-k", str(args.k), str(args.out)], env=env)
    return r.returncode


if __name__ == "__main__":
    sys.exit(main())

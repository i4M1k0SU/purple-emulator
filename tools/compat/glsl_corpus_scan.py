#!/usr/bin/env python3
"""Gather the shader sources archives ship, as pair files the GLSL translator's arms read.

The GLSL translator is Rust. `m32run --glsl-frozen` holds it to a record on
the pairs the repository has and on mutants of them; this gives it what apps
really shipped, without running one: the shader sources an archive
has as files of their own -- `.vsh` and `.fsh`, `.vert` and `.frag`, `_vs.glsl`
and `_fs.glsl` and their like -- written into a directory in the form
IOS32_GLSL_CORPUS writes a guest's links in (core/include/ios32/glsl_corpus.h).

    python3 -I tools/compat/glsl_corpus_scan.py --out shaders One.ipa Two.ipa
    python3 -I tools/compat/glsl_corpus_scan.py --out shaders --apps apps.jsonl --translate

`--apps` is a survey's list, a JSON object a line with `key`, `source` (the
.ipa) and `identifier`; archives may also be named outright. An archive is
read where it is: its central directory, then each member whose name says it
is a shader, inflated in memory, one at a time. A member already seen in
another archive -- the same CRC-32 and length -- is not read again.

A vertex shader and a fragment shader of one directory whose names differ
only in the word or the extension that says which they are make a pair. One
with no partner is paired with a plain shader of the other kind, so that it is
still read. This is not what a game links -- an engine that puts its shaders
together from pieces, or keeps them inside its executable, is only seen by
running it with IOS32_GLSL_CORPUS -- and it is not claimed to be: the
translator is given bytes somebody shipped, and what is asked is that it
answers them as its record of them says, whatever the answer is.

The archives are somebody else's data: nothing in one is trusted to be what it
says, a member is bytes and never text, and a member over a megabyte is not a
shader. `--translate` runs `m32run --glsl-say --kinds` over the directory at
the end, which says how many pairs translate and in what words the rest are
refused, and exits with its status. Meant to be run with -I: it imports nothing but the
standard library, and reads nothing but the files it is given.

Beside those it reads the private overlay's compat.toml, which says what it
never opens -- directories of archives known to be bad, and titles, by their
key in a survey and by their bundle identifier (tools/compat/denied.py);
`--denied-under DIR` adds a directory. An overlay that is there and cannot be
read stops it before it opens anything.

`--record FILE` and `--hold FILE` put each archive's pairs through the
translator (`m32run --glsl-frozen DIR record`), an archive at a time: a line
an archive, named by
the SHA-256 of the archive, with how many lines its pairs' answers came to
and a digest of them, written down or held to what was written down
(tools/compat/frozen_corpus.py). Every shader of an archive is read then,
seen in another or not, and its pairs are written to a directory of its own
under `--out` that is removed again.

`--nesting` adds how deep the shaders read go, which is what the translator's
limit on nesting (NEST_LIMIT) is to be held against: the deepest
that brackets of any kind stand inside one another, the longest run of
operators at one level of one statement -- a sum of fifty terms is a tree
fifty deep -- and the longest ladder of `else if`, each with the archive and
member it was found in. Counted from the text, comments out and macros as they
are written, so a little over what a parser would count and never under but
for what a macro hides.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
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

# The size limit of a pair file (kGlslCorpusPairLimit); a member near it is
# not a shader anybody wrote.
MAX_MEMBER = 1 << 20

PLAIN_VS = b"attribute vec4 a_pos;\nvoid main() { gl_Position = a_pos; }\n"
PLAIN_FS = b"precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n"

# An extension that says which stage a file is, and a word in a name that does.
VERTEX_EXT = {"vsh", "vert", "vs", "vp", "vshader", "vertex", "glslv"}
FRAGMENT_EXT = {"fsh", "frag", "fs", "fp", "fshader", "fragment", "psh", "ps", "glslf"}
EITHER_EXT = {"glsl", "shader", "txt", "sh", "gles", "es2"}
STAGE_WORD = re.compile(r"(?:^|[._\- ])(vs|vert|vertex|vsh|fs|frag|fragment|fsh|ps|pixel)(?=$|[._\- ])", re.I)
VERTEX_WORDS = {"vs", "vert", "vertex", "vsh"}


def denied(path: str, key: str = "", identifier: str = "") -> str:
    """Why an archive is not read, or the empty string."""
    real = os.path.realpath(path)
    for prefix in DENIED_UNDER:
        if path.startswith(prefix) or real.startswith(prefix):
            return "under a directory that is not read"
    if key in DENIED_KEYS or identifier in DENIED_IDENTIFIERS:
        return "a title that is not read"
    return ""


def stage_of(name: str) -> tuple[str, str] | None:
    """("vertex" or "fragment", what the name is without the part that says so), or None."""
    directory, _, base = name.rpartition("/")
    stem, dot, ext = base.rpartition(".")
    if not dot:
        return None
    ext = ext.lower()
    if ext in VERTEX_EXT:
        return "vertex", f"{directory}/{stem}".lower()
    if ext in FRAGMENT_EXT:
        return "fragment", f"{directory}/{stem}".lower()
    if ext in EITHER_EXT:
        m = None
        for m in STAGE_WORD.finditer(stem):
            pass
        if m:
            stage = "vertex" if m.group(1).lower() in VERTEX_WORDS else "fragment"
            return stage, f"{directory}/{stem[:m.start(1)]}{stem[m.end(1):]}.{ext}".lower()
    return None


def inflate(data: bytes, limit: int) -> bytes | None:
    """Raw deflate, inflated to no more than `limit` bytes, or None."""
    try:
        d = zlib.decompressobj(-15)
        out = d.decompress(data, limit + 1)
    except zlib.error:
        return None
    return out if len(out) <= limit else None


def read_member(archive, m: zipfile.ZipInfo) -> bytes | None:
    """A member's data by the central directory's word, or None if it cannot be had."""
    if m.flag_bits & 1 or m.file_size > MAX_MEMBER or m.compress_type not in (0, 8):
        return None
    archive.seek(m.header_offset)
    local = archive.read(30)
    if len(local) != 30 or local[:4] != b"PK\x03\x04":
        return None
    name_len, extra_len = struct.unpack("<HH", local[26:30])
    archive.seek(m.header_offset + 30 + name_len + extra_len)
    raw = archive.read(m.compress_size)
    if m.compress_type == 0:
        return raw[:m.file_size]
    return inflate(raw, m.file_size)


NESTING_TOKEN = re.compile(rb"[A-Za-z_]\w*|[0-9.][\w.]*|&&|\|\||\^\^|[<>=!]=|[-+*/%<>.]|[()\[\]{};,=?:]")


def nesting(data: bytes) -> dict[str, int]:
    """How deep a source goes: {"brackets", "operators", "else_if"}. See --nesting."""
    text = re.sub(rb"/\*.*?\*/|//[^\n]*", b" ", data, flags=re.S)
    depth = 0
    deepest = {"brackets": 0, "operators": 0, "else_if": 0}
    run: dict[int, int] = {}      # operators so far in the statement, by depth
    ladder: dict[int, int] = {}   # `else if` so far, by depth
    last = b""
    for m in NESTING_TOKEN.finditer(text):
        t = m.group()
        if t in (b"(", b"[", b"{"):
            depth += 1
            run[depth] = 0
            deepest["brackets"] = max(deepest["brackets"], depth)
        elif t in (b")", b"]", b"}"):
            depth = max(0, depth - 1)
        elif t in (b";", b",", b"=", b"?", b":"):
            run[depth] = 0
        elif t == b"if":
            ladder[depth] = ladder.get(depth, 0) + 1 if last == b"else" else 0
            deepest["else_if"] = max(deepest["else_if"], ladder[depth])
        elif not (t[:1].isalnum() or t[:1] == b"_" or (t[:1] == b"." and len(t) > 1)):
            run[depth] = run.get(depth, 0) + 1
            deepest["operators"] = max(deepest["operators"], run[depth])
        last = t
    return deepest


def looks_like_a_shader(data: bytes) -> bool:
    """Whether the bytes are source of the language at all: a main() and something it says to GL."""
    return b"\x00" not in data[:4096] and re.search(rb"\bmain\s*\(", data) is not None and b"gl_" in data


def pair_file(vertex: bytes, fragment: bytes) -> bytes:
    """A pair with no bound locations, as ios32/glsl_corpus.h lays one out."""
    return (b"ios32-glsl-pair 1\nbound 0\nvertex %d\n%s\nfragment %d\n%s\n"
            % (len(vertex), vertex, len(fragment), fragment))


def keep(out: Path, vertex: bytes, fragment: bytes, origin: str) -> bool:
    """Writes one pair and its line of the index; False for a pair already there or over the limit."""
    text = pair_file(vertex, fragment)
    if len(text) > MAX_MEMBER:
        return False
    name = hashlib.sha256(text).hexdigest()[:32]
    try:
        fd = os.open(out / f"{name}.glslpair", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except FileExistsError:
        return False
    with os.fdopen(fd, "wb") as f:
        f.write(text)
    where = re.sub(r"[^\x21-\x7e]", "_", origin) or "-"
    with open(out / "index.tsv", "a") as f:
        f.write(f"{name}\t{where}\n")
    return True


def frozen_corpus():
    """tools/compat/frozen_corpus.py, loaded by its path: -I leaves this directory off sys.path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "frozen_corpus", Path(__file__).resolve().with_name("frozen_corpus.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def frozen_archive(path: str, key: str, infos: list, out: Path, m32run: str) -> tuple[list, str]:
    """One archive's pairs through `m32run --glsl-frozen`: its line's three words, and why not or ""."""
    import shutil
    own = out / "one-archive"
    shutil.rmtree(own, ignore_errors=True)
    own.mkdir(parents=True)
    try:
        one_archive(path, key, infos, own)
        r = subprocess.run([m32run, "--glsl-frozen", str(own), "record"], capture_output=True, timeout=600)
        if r.returncode != 0:
            return [], f"m32run exited {r.returncode}: {r.stderr.decode('utf-8', 'replace')[-300:]}"
        # A line's name has this run's directory in it; what it holds does not.
        lines = [" ".join(l.split()[1:]) for l in r.stdout.decode("utf-8", "replace").splitlines()
                 if l.startswith("glsl/")]
        mod = frozen_corpus()
        return [mod.sha256(path), *mod.collapsed(lines)], ""
    except (OSError, subprocess.TimeoutExpired) as e:
        return [], f"{type(e).__name__}: {e}"
    finally:
        shutil.rmtree(own, ignore_errors=True)


def one_archive(path: str, key: str, infos: list[zipfile.ZipInfo], out: Path) -> dict:
    """The shaders of one archive, paired and written."""
    result = {"key": key, "archive": path, "members": 0, "shaders": 0, "pairs": 0, "alone": 0, "written": 0,
              "nesting": {}}
    vertex: dict[str, bytes] = {}
    fragment: dict[str, bytes] = {}
    with open(path, "rb") as archive:
        for m, (stage, stem) in infos:
            result["members"] += 1
            data = read_member(archive, m)
            if data is None or not looks_like_a_shader(data):
                continue
            result["shaders"] += 1
            (vertex if stage == "vertex" else fragment).setdefault(stem, data)
            for what, deep in nesting(data).items():
                if deep > result["nesting"].get(what, (0, ""))[0]:
                    result["nesting"][what] = (deep, f"{os.path.basename(path)}: {m.filename}")
    for stem in sorted(set(vertex) | set(fragment)):
        v, f = vertex.get(stem), fragment.get(stem)
        result["pairs" if v is not None and f is not None else "alone"] += 1
        result["written"] += keep(out, PLAIN_VS if v is None else v, PLAIN_FS if f is None else f, key)
    return result


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("archives", nargs="*", help=".ipa files to read")
    ap.add_argument("--out", required=True, help="the directory the pair files are written to")
    ap.add_argument("--apps", help="a survey's apps.jsonl: key, source and identifier a line")
    ap.add_argument("--only", help="keys to read from --apps, separated by commas")
    ap.add_argument("--limit", type=int, default=0, help="stop after this many archives")
    ap.add_argument("--translate", action="store_true",
                    help="run m32run --glsl-say --kinds over the directory at the end")
    ap.add_argument("--nesting", action="store_true", help="say how deep the shaders read are nested")
    ap.add_argument("--m32run", default=str(ROOT / "build/m32run"), help="the m32run to run")
    ap.add_argument("--record", help="write a line an archive of what the translator answered")
    ap.add_argument("--hold", help="hold this pass to the lines --record wrote there")
    ap.add_argument("--denied-under", action="append", default=[], metavar="DIR",
                    help="a directory whose archives are not opened, beside the ones the "
                         "private overlay's compat.toml names (may be given again)")
    args = ap.parse_args()
    global DENIED_UNDER
    DENIED_UNDER += denied_list().directories(args.denied_under)
    frozen = frozen_corpus().Frozen(
        "corpus/glsl", args.record, args.hold,
        "What the GLSL translator answered for the shader pairs of each archive of a corpus "
        "(tools/compat/glsl_corpus_scan.py).")
    if frozen.wanted and not Path(args.m32run).is_file():
        print(f"no {args.m32run}: run make first", file=sys.stderr)
        return 2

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
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    seen: set[tuple[int, int]] = set()
    total = {"archives": 0, "skipped": 0, "unreadable": 0, "with_shaders": 0, "members": 0, "shaders": 0,
             "pairs": 0, "alone": 0, "written": 0}
    deepest: dict[str, tuple[int, str]] = {}
    for key, path, identifier in rows:
        if denied(path, key, identifier):
            total["skipped"] += 1
            continue
        try:
            with zipfile.ZipFile(path) as z:
                infos = z.infolist()
        except (OSError, zipfile.BadZipFile, ValueError, NotImplementedError, struct.error, EOFError):
            total["unreadable"] += 1
            continue
        total["archives"] += 1
        wanted = []
        for m in infos:
            stage = None if m.filename.endswith("/") else stage_of(m.filename)
            if stage is None or (not frozen.wanted and (m.CRC, m.file_size) in seen):
                continue
            seen.add((m.CRC, m.file_size))
            wanted.append((m, stage))
        if frozen.wanted:
            # A line for every archive read, with or without a shader in it.
            words, why = frozen_archive(path, key, wanted, out, args.m32run)
            if why:
                print(f"ERROR {key}: {why}", flush=True)
                total["unreadable"] += 1
            else:
                frozen.add(*words)
            continue
        if not wanted:
            continue
        try:
            result = one_archive(path, key, wanted, out)
        except OSError as e:
            print(f"ERROR {key}: {type(e).__name__}: {e}", flush=True)
            total["unreadable"] += 1
            continue
        total["with_shaders"] += result["shaders"] > 0
        for k in ("members", "shaders", "pairs", "alone", "written"):
            total[k] += result[k]
        for what, found in result["nesting"].items():
            deepest[what] = max(deepest.get(what, (0, "")), found)
    print(json.dumps(total))
    if args.nesting:
        for what in ("brackets", "operators", "else_if"):
            deep, where = deepest.get(what, (0, "-"))
            print(f"nesting: {what} {deep} ({where})")
    if frozen.wanted:
        return 1 if frozen.finish() else 0
    if not args.translate:
        return 0
    if not Path(args.m32run).is_file():
        print(f"no {args.m32run}: run make first", file=sys.stderr)
        return 2
    r = subprocess.run([args.m32run, "--glsl-say", "--kinds", str(out)])
    return r.returncode


if __name__ == "__main__":
    sys.exit(main())

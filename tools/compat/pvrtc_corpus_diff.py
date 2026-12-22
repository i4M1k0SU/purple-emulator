#!/usr/bin/env python3
"""Put the PVRTC textures of a corpus through the decoder, and hold what it answers to a record.

The PVRTC decoder is Rust. While the C++ it was written from was kept beside
it this fed every level to both and said where they differed; there is one
decoder now, and what this does is what its `--record` and `--hold` did then:
every PVRTC level of every texture in the archives it is given is fed to
`pvrtc_check frozen -`, which decodes it and answers with digests.

    python3 -I tools/compat/pvrtc_corpus_diff.py --apps apps.jsonl --out out.jsonl
    python3 -I tools/compat/pvrtc_corpus_diff.py One.ipa Two.ipa

`--apps` is a survey's list, a JSON object a line with `key`, `source` (the
.ipa) and `identifier`; archives may also be named outright. An archive is
read where it is: its central directory, then each member whose name has
`pvr` in it, inflated in memory, one at a time. A member already seen in
another archive -- the same CRC-32 and length -- is not read again.

What a member holds is worked out from its bytes, and the archives are
somebody else's data: nothing in one is trusted to be what it says. A CCZ or
gzip wrapper is taken off; a PVR version 2 or 3 header gives the format, the
size and the count of mip levels; a headerless `.pvrtc` is taken for a square
texture, with or without its mip chain, in whichever of 4bpp and 2bpp its
length fits. Every level is fed as the header gives it, whatever that is: a
size that is no power of two or data that runs out are levels the decoder
must refuse, and `pvrtc_check` counts those apart.

`--record FILE` writes a line an archive, named by the SHA-256 of the archive,
with how many levels it had and digests of what they were and of what they
decoded to, and `--hold FILE` holds a pass to what was written down
(tools/compat/frozen_corpus.py). Every archive's members are read then, seen
before or not, so that a line is the archive's own. With neither it is a pass
that counts: what decoded, what was refused, and whether the tool gave up.

One line of JSON for each archive goes to `--out`, and a total to stdout. The
exit status is 1 if a line was not the record's or `pvrtc_check` gave up, and 0
otherwise. Meant to be run with -I: it imports nothing but the standard
library, and reads nothing but the files it is given.

Beside those it reads the private overlay's compat.toml, which says what it
never opens -- directories of archives known to be bad, and titles, by their
key in a survey and by their bundle identifier (tools/compat/denied.py);
`--denied-under DIR` adds a directory. An overlay that is there and cannot be
read stops it before it opens anything.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import struct
import subprocess
import sys
import threading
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

# A member larger than this inflated is not a texture any device of the era
# could have loaded, and is not inflated: 2048x2048 at 32 bits a texel is 16 MB.
MAX_MEMBER = 256 << 20
# A header's own numbers are not believed past these.
MAX_SIDE = 1 << 14
MAX_LEVELS = 16

GL_RGB_4BPP, GL_RGB_2BPP, GL_RGBA_4BPP, GL_RGBA_2BPP = 0x8C00, 0x8C01, 0x8C02, 0x8C03


def denied(path: str, key: str = "", identifier: str = "") -> str:
    """Why an archive is not read, or the empty string."""
    real = os.path.realpath(path)
    for prefix in DENIED_UNDER:
        if path.startswith(prefix) or real.startswith(prefix):
            return "under a directory that is not read"
    if key in DENIED_KEYS or identifier in DENIED_IDENTIFIERS:
        return "a title that is not read"
    return ""


def level_bytes(two: bool, width: int, height: int) -> int:
    """The length of one level, as the decoders have it."""
    return max(width, 16 if two else 8) * max(height, 8) * (2 if two else 4) // 8


def inflate(data: bytes, wbits: int, limit: int = MAX_MEMBER) -> bytes | None:
    """`data` inflated, or None if it is not a stream or is longer than `limit`."""
    try:
        d = zlib.decompressobj(wbits)
        out = d.decompress(data, limit + 1)
    except zlib.error:
        return None
    return out if len(out) <= limit else None


def unwrapped(data: bytes) -> bytes | None:
    """The texture file inside a CCZ or gzip wrapper, or the data itself."""
    if data[:4] == b"CCZ!":
        # compression type, version, reserved, length: sixteen bytes, big-endian.
        return inflate(data[16:], 15) if len(data) > 16 else None
    if data[:2] == b"\x1f\x8b":
        return inflate(data, 31)
    return data


def levels_of(data: bytes, name: str) -> tuple[str, list[tuple[int, int, int, bytes]]]:
    """What a member is, and its PVRTC levels as (format, width, height, bytes)."""
    if len(data) >= 52 and data[44:48] == b"PVR!":
        head, height, width, mips, flags = struct.unpack_from("<IIIII", data, 0)
        alpha_mask = struct.unpack_from("<I", data, 40)[0]
        kind = flags & 0xFF
        if kind not in (0x0C, 0x0D, 0x18, 0x19):
            return "pvr2-other", []
        two = kind in (0x0C, 0x18)
        alpha = bool(flags & 0x8000) or alpha_mask != 0
        count, at = mips + 1, head if 52 <= head <= len(data) else 52
        label = "pvr2"
    elif len(data) >= 52 and data[:4] == b"PVR\x03":
        fmt_lo, fmt_hi = struct.unpack_from("<II", data, 8)
        height, width, depth, surfaces, faces, count, meta = struct.unpack_from("<IIIIIII", data, 24)
        if fmt_hi != 0 or fmt_lo > 3:
            return "pvr3-other", []
        if depth > 1 or surfaces > 1 or faces > 1:
            return "pvr3-not-flat", []
        two, alpha = fmt_lo < 2, bool(fmt_lo & 1)
        at = 52 + meta
        label = "pvr3"
    elif name.lower().endswith(".pvrtc"):
        return raw_levels(data)
    else:
        return "unknown", []
    if not (0 < width <= MAX_SIDE and 0 < height <= MAX_SIDE) or not 0 < count <= MAX_LEVELS:
        return label + "-bogus", []
    fmt = (GL_RGBA_2BPP if two else GL_RGBA_4BPP) if alpha else (GL_RGB_2BPP if two else GL_RGB_4BPP)
    out = []
    for _ in range(count):
        if at >= len(data):
            break
        # A last level the data stops short of is fed as it is: both refuse it.
        n = level_bytes(two, width, height)
        out.append((fmt, width, height, data[at:at + n]))
        at += n
        width, height = max(width // 2, 1), max(height // 2, 1)
    return label, out


def raw_levels(data: bytes) -> tuple[str, list[tuple[int, int, int, bytes]]]:
    """A headerless .pvrtc: square, a power of two, one level or a whole chain.

    Nothing says which format it is, so it is fed as each its length fits, with
    alpha and without: any 64 bits are a block in all of them.
    """
    out = []
    for two in (False, True):
        side = 1
        while side <= MAX_SIDE:
            chain, s, total = [], side, 0
            while True:
                chain.append((s, total))
                total += level_bytes(two, s, s)
                if s == 1:
                    break
                s //= 2
            if level_bytes(two, side, side) == len(data):
                chain = chain[:1]
            elif total != len(data):
                side *= 2
                continue
            for fmt in ((GL_RGB_2BPP, GL_RGBA_2BPP) if two else (GL_RGB_4BPP, GL_RGBA_4BPP)):
                out += [(fmt, s, s, data[at:at + level_bytes(two, s, s)]) for s, at in chain]
            break
    return ("raw" if out else "raw-other"), out


def read_member(archive, m: zipfile.ZipInfo) -> bytes | None:
    """A member's data by the central directory's word, or None if it cannot be had.

    The local header is read for its two lengths only: in archives of this era
    its copy of the name may disagree with the directory's, which is not a
    reason to refuse the member.
    """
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
    return inflate(raw, -15, m.file_size)


def frozen_corpus():
    """tools/compat/frozen_corpus.py, loaded by its path: -I leaves this directory off sys.path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "frozen_corpus", Path(__file__).resolve().with_name("frozen_corpus.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def one_archive(path: str, key: str, wanted: list[zipfile.ZipInfo], check: str) -> dict:
    """Feed every PVRTC level of the members in `wanted` to one `pvrtc_check frozen -`."""
    result = {"key": key, "archive": path, "members": len(wanted), "pvrtc_members": 0, "kinds": {},
              "levels": 0, "decoded": 0, "refused": 0, "texels": 0}
    fed: list[tuple[str, int, int, int, int, int]] = []
    proc = subprocess.Popen([check, "frozen", "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    # What it says is read as it says it: a pipe nobody reads fills and stops
    # it while its input is still being written.
    heard: list[bytes] = []
    listener = threading.Thread(target=lambda: heard.append(proc.stdout.read()), daemon=True)
    listener.start()
    try:
        with open(path, "rb") as archive:
            for m in wanted:
                data = read_member(archive, m)
                data = unwrapped(data) if data is not None else None
                if data is None:
                    kind, levels = "unreadable", []
                else:
                    kind, levels = levels_of(data, m.filename)
                result["kinds"][kind] = result["kinds"].get(kind, 0) + 1
                result["pvrtc_members"] += bool(levels)
                for i, (fmt, w, h, blob) in enumerate(levels):
                    fed.append((m.filename, i, fmt, w, h, len(blob)))
                    proc.stdin.write(struct.pack("<IIII", fmt, w, h, len(blob)) + blob)
        proc.stdin.close()
        listener.join()
        said = b"".join(heard).decode("utf-8", "replace")
        status = proc.wait()
    except OSError as e:
        proc.kill()
        proc.wait()
        result["error"] = f"{type(e).__name__}: {e}"
        return result
    for line in said.splitlines():
        if line.startswith("levels "):
            # levels N, decoded D, refused R, texels T, asked X, answered Y
            words = line.replace(",", "").split()
            result.update(levels=int(words[1]), decoded=int(words[3]), refused=int(words[5]),
                          texels=int(words[7]), asked=words[9], answered=words[11])
    if status not in (0, 1) or result["levels"] != len(fed):
        result["error"] = f"pvrtc_check exited {status} after {result['levels']} of {len(fed)} levels: {said[-200:]}"
    return result


def one_frozen(path: str, key: str, wanted: list[zipfile.ZipInfo], check: str) -> dict:
    """one_archive with the archive's SHA-256 beside the answer."""
    result = one_archive(path, key, wanted, check)
    try:
        result["sha256"] = frozen_corpus().sha256(path)
    except OSError as e:
        result["error"] = f"{type(e).__name__}: {e}"
    return result


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("archives", nargs="*", help=".ipa files to read")
    ap.add_argument("--apps", help="a survey's apps.jsonl: key, source and identifier a line")
    ap.add_argument("--only", help="keys to read from --apps, separated by commas")
    ap.add_argument("--limit", type=int, default=0, help="stop after this many archives")
    ap.add_argument("--check", default=str(ROOT / "build/pvrtc_check"), help="the pvrtc_check to run")
    ap.add_argument("--out", help="write a line of JSON for each archive here")
    ap.add_argument("--jobs", type=int, default=2, help="archives decoded at once")
    ap.add_argument("--record", help="write a line an archive of what the decoder that runs answered")
    ap.add_argument("--hold", help="hold this pass to the lines --record wrote there")
    ap.add_argument("--denied-under", action="append", default=[], metavar="DIR",
                    help="a directory whose archives are not opened, beside the ones the "
                         "private overlay's compat.toml names (may be given again)")
    args = ap.parse_args()
    global DENIED_UNDER
    DENIED_UNDER += denied_list().directories(args.denied_under)
    frozen = frozen_corpus().Frozen(
        "corpus/pvrtc", args.record, args.hold,
        "The PVRTC levels of each archive of a corpus through the decoder (tools/compat/pvrtc_corpus_diff.py).")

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
    if not Path(args.check).is_file():
        print(f"no {args.check}: run make first", file=sys.stderr)
        return 2

    out = open(args.out, "w") if args.out else None
    seen: set[tuple[int, int]] = set()
    total = {"archives": 0, "skipped": 0, "unreadable": 0, "members": 0, "pvrtc_members": 0,
             "levels": 0, "decoded": 0, "refused": 0, "texels": 0, "errors": 0}
    kinds: dict[str, int] = {}

    def record(result: dict) -> None:
        for k in ("members", "pvrtc_members", "levels", "decoded", "refused", "texels"):
            total[k] += result.get(k, 0)
        total["errors"] += "error" in result
        for kind, n in result.get("kinds", {}).items():
            kinds[kind] = kinds.get(kind, 0) + n
        if "error" in result:
            print(f"ERROR {result['key']}: {result['error']}", flush=True)
        if frozen.wanted and "error" not in result:
            frozen.add(result["sha256"], result["levels"], result["asked"], result["answered"])
        if out:
            out.write(json.dumps(result, ensure_ascii=False) + "\n")
            out.flush()

    # The central directories are read here, in order, so that which archive a
    # repeated member is read from does not depend on which worker was first.
    with concurrent.futures.ThreadPoolExecutor(max(args.jobs, 1)) as pool:
        pending = []
        for key, path, identifier in rows:
            why = denied(path, key, identifier)
            if why:
                total["skipped"] += 1
                if out:
                    out.write(json.dumps({"key": key, "archive": path, "skipped": why}) + "\n")
                continue
            try:
                with zipfile.ZipFile(path) as z:
                    infos = z.infolist()
            except (OSError, zipfile.BadZipFile, ValueError, NotImplementedError, struct.error,
                    EOFError) as e:
                total["unreadable"] += 1
                if out:
                    out.write(json.dumps({"key": key, "archive": path,
                                          "unreadable": f"{type(e).__name__}: {e}"}) + "\n")
                continue
            total["archives"] += 1
            wanted = []
            for m in infos:
                base = m.filename.rsplit("/", 1)[-1].lower()
                if m.filename.endswith("/") or "pvr" not in base:
                    continue
                if not frozen.wanted and (m.CRC, m.file_size) in seen:
                    continue
                seen.add((m.CRC, m.file_size))
                wanted.append(m)
            if frozen.wanted:
                # A line for every archive read, with or without a texture in it.
                pending.append(pool.submit(one_frozen, path, key, wanted, args.check))
            elif wanted:
                pending.append(pool.submit(one_archive, path, key, wanted, args.check))
            # Keep the queue short: a result holds little, a member list can be long.
            while len(pending) > 4 * max(args.jobs, 1):
                record(pending.pop(0).result())
        for p in pending:
            record(p.result())
    if out:
        out.close()
    print(json.dumps({**total, "kinds": dict(sorted(kinds.items()))}))
    wrong = frozen.finish()
    return 1 if total["errors"] or wrong else 0


if __name__ == "__main__":
    raise SystemExit(main())

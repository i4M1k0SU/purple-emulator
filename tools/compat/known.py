#!/usr/bin/env python3
"""Which apps of a new set were verified already.

    python3 -m tools.compat.known write CORPUS... [--exclude DIR] [--results DIR] --out OUT
    python3 -m tools.compat.known match NEW... [--exclude DIR] --known OUT/known-apps.jsonl --out DIR

`write` reads every app of the corpus that was verified -- its Info.plist and
its executable, never more of an archive -- and puts beside each what the
crawls said about it last (the newest line for its key in any
build/compat/*/crawl/results.jsonl). It writes OUT/known-apps.jsonl, one app a
line, and OUT/known-apps.tsv to read.

`match` reads a new set the same way and sorts each of its apps against that
list, by the strongest of these that holds:

  same-contents  every file of the bundle is one a verified app has, under
                 the same name: the names, sizes and CRC-32s an archive's own
                 directory lists, so a set packed again is still the set
  same-binary    the executable is the same bytes (SHA-256)
  same-build     the executable carries an LC_UUID a verified one carries: the
                 same build decrypted or packed by another hand, whose bytes
                 differ where the decrypter wrote
  same-version   the same bundle identifier and the same CFBundleShortVersionString
                 and CFBundleVersion, the executable different
  other-version  the identifier is known, the version is not
  new            none of it

It writes DIR/match.tsv (every new app, its class, and the verified app and
result it matched), DIR/match.jsonl, and DIR/to-verify.txt: the paths of the
new and other-version apps, which are the ones the corpus has not seen.

Keys are corpus.discover's, so the same roots and exclusions give the keys
the crawls used.
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import plistlib
import struct
import sys
import time
import zipfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools.compat.corpus import (App, discover, member_name, read_member,  # noqa: E402
                                 same_name)

LC_UUID = 0x1B
CLASSES = ("same-contents", "same-binary", "same-build", "same-version",
           "other-version", "new")
# The tables are read by the person who sorts the set, in their language; the
# .jsonl files keep the names above.
LABELS = {"same-contents": "中身が同一", "same-binary": "実行ファイルが同一",
          "same-build": "同じビルド（復号・梱包違い）", "same-version": "同じ版（実行ファイル違い）",
          "other-version": "既知アプリの別の版", "new": "未検証", "unreadable": "読めない"}


def macho_uuids(data: bytes) -> list[str]:
    """Every LC_UUID in an executable, one per slice, as hex.

    Any slice: a new set holds 64-bit builds as well, and a build is the same
    build whichever slices it was cut to.
    """
    def thin(at: int) -> str | None:
        if at + 28 > len(data):
            return None
        magic = struct.unpack_from("<I", data, at)[0]
        if magic == 0xFEEDFACE:
            header = 28
        elif magic == 0xFEEDFACF:
            header = 32
        else:
            return None
        ncmds, sizeofcmds = struct.unpack_from("<2I", data, at + 16)
        p, end = at + header, at + header + sizeofcmds
        for _ in range(ncmds):
            if p + 8 > min(end, len(data)):
                break
            cmd, size = struct.unpack_from("<2I", data, p)
            if cmd == LC_UUID and size >= 24 and p + 24 <= len(data):
                return data[p + 8:p + 24].hex()
            if size < 8:
                break
            p += size
        return None

    if len(data) < 8:
        return []
    magic = struct.unpack_from(">I", data, 0)[0]
    if magic in (0xCAFEBABE, 0xCAFEBABF):
        wide = magic == 0xCAFEBABF
        count = struct.unpack_from(">I", data, 4)[0]
        found = []
        for i in range(min(count, 16)):
            if wide:
                if 8 + i * 32 + 32 > len(data):
                    break
                offset = struct.unpack_from(">Q", data, 8 + i * 32 + 8)[0]
            else:
                if 8 + i * 20 + 20 > len(data):
                    break
                offset = struct.unpack_from(">I", data, 8 + i * 20 + 8)[0]
            u = thin(offset)
            if u:
                found.append(u)
        return found
    u = thin(0)
    return [u] if u else []


def _contents_digest(entries: list[tuple[str, int, int]]) -> str:
    """One digest of a bundle's files: (name inside the bundle, size, CRC-32), sorted."""
    h = hashlib.sha256()
    for name, size, crc in sorted(entries):
        h.update(f"{name}\0{size}\0{crc:08x}\n".encode("utf-8", "surrogateescape"))
    return h.hexdigest()


def fingerprint(app: App) -> dict:
    """What identifies one app, read from its archive or bundle."""
    out = {"key": app.key, "source": app.source, "identifier": app.identifier,
           "name": app.name, "executable": app.executable}
    entries: list[tuple[str, int, int]] = []
    info_bytes = b""
    exe = b""
    if app.archive:
        out["archive_size"] = os.path.getsize(app.archive)
        with zipfile.ZipFile(app.archive) as z:
            for m in z.infolist():
                n = member_name(m)
                if m.is_dir() or not n.startswith(app.inner):
                    continue
                rel = n[len(app.inner):]
                entries.append((rel, m.file_size, m.CRC))
                if rel == "Info.plist":
                    info_bytes = read_member(app.archive, m)
                elif same_name(rel, app.executable):
                    exe = read_member(app.archive, m)
    else:
        bundle = Path(app.path)
        for dirpath, _dirs, files in os.walk(bundle):
            for f in files:
                p = Path(dirpath) / f
                if p.is_symlink():
                    continue
                rel = p.relative_to(bundle).as_posix()
                data = p.read_bytes()
                entries.append((rel, len(data), zlib.crc32(data) & 0xFFFFFFFF))
                if rel == "Info.plist":
                    info_bytes = data
                elif same_name(rel, app.executable):
                    exe = data
    try:
        info = plistlib.loads(info_bytes) if info_bytes else {}
    except Exception:
        info = {}
    if not isinstance(info, dict):
        info = {}
    out["short_version"] = str(info.get("CFBundleShortVersionString") or "")
    out["bundle_version"] = str(info.get("CFBundleVersion") or "")
    out["files"] = len(entries)
    out["contents"] = _contents_digest(entries)
    out["executable_size"] = len(exe)
    out["executable_sha256"] = hashlib.sha256(exe).hexdigest() if exe else ""
    out["uuids"] = macho_uuids(exe)
    return out


def latest_results(results_glob: str) -> dict[str, dict]:
    """The newest crawl result for each key, and how many there were."""
    latest: dict[str, tuple[tuple[float, int], dict]] = {}
    counts: dict[str, int] = {}
    for f in glob.glob(results_glob):
        m = os.path.getmtime(f)
        with open(f, errors="replace") as fh:
            for i, line in enumerate(fh):
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                k = r.get("key")
                if not k:
                    continue
                counts[k] = counts.get(k, 0) + 1
                if k not in latest or (m, i) > latest[k][0]:
                    latest[k] = ((m, i), r)
    out = {}
    for k, ((m, _i), r) in latest.items():
        out[k] = {"end": r.get("end", ""), "reason": r.get("reason", ""),
                  "presses": r.get("presses", 0), "screens": r.get("screens", 0),
                  "crash": r.get("crash", "") or "",
                  "date": time.strftime("%Y-%m-%d", time.localtime(m)),
                  "crawls": counts[k]}
    return out


def result_text(r: dict | None) -> str:
    if not r:
        return "未クロール"
    return (f"{r['end']}/{r['reason'] or '-'} 押下{r['presses']} 画面{r['screens']} "
            f"{r['date']}（{r['crawls']}回）")


def _apps(roots: list[str], exclude: list[str]) -> list[App]:
    return discover([Path(r) for r in roots], exclude=[Path(e) for e in exclude])


def write(roots: list[str], exclude: list[str], results: str, out: Path) -> list[dict]:
    out.mkdir(parents=True, exist_ok=True)
    found = latest_results(results)
    apps = _apps(roots, exclude)
    rows = []
    with open(out / "known-apps.jsonl", "w") as js:
        for n, app in enumerate(apps, 1):
            try:
                row = fingerprint(app)
            except (OSError, zipfile.BadZipFile, KeyError) as why:
                print(f"known: {app.source}: unreadable ({why})", flush=True)
                continue
            row["result"] = found.get(app.key)
            rows.append(row)
            js.write(json.dumps(row, ensure_ascii=False) + "\n")
            if n % 100 == 0:
                print(f"known: {n}/{len(apps)}", flush=True)
    with open(out / "known-apps.tsv", "w") as tsv:
        tsv.write("キー\t名前\tバンドルID\t版\tビルド番号\t最新の結果\tビルドID(LC_UUID)\tファイル\n")
        for r in rows:
            tsv.write("\t".join([r["key"], r["name"], r["identifier"], r["short_version"],
                                 r["bundle_version"], result_text(r["result"]),
                                 ",".join(r["uuids"]), r["source"]]) + "\n")
    print(f"known: {len(rows)} apps, {sum(1 for r in rows if r['result'])} of them crawled",
          flush=True)
    return rows


def classify(row: dict, known: list[dict]) -> tuple[str, dict | None]:
    """The strongest class that holds for one new app, and the verified app it holds for."""
    def first(test) -> dict | None:
        # A crawled app before one never crawled, so the answer names a result.
        hits = [k for k in known if test(k)]
        hits.sort(key=lambda k: k.get("result") is None)
        return hits[0] if hits else None

    tests = [
        ("same-contents", lambda k: k["contents"] == row["contents"]),
        ("same-binary", lambda k: bool(row["executable_sha256"])
         and k["executable_sha256"] == row["executable_sha256"]),
        ("same-build", lambda k: bool(set(row["uuids"]) & set(k["uuids"]))),
        ("same-version", lambda k: bool(row["identifier"])
         and k["identifier"] == row["identifier"]
         and k["short_version"] == row["short_version"]
         and k["bundle_version"] == row["bundle_version"]),
        ("other-version", lambda k: bool(row["identifier"])
         and k["identifier"] == row["identifier"]),
    ]
    for name, test in tests:
        hit = first(test)
        if hit is not None:
            return name, hit
    return "new", None


def match(roots: list[str], exclude: list[str], known_path: Path, out: Path) -> list[dict]:
    known = [json.loads(line) for line in open(known_path) if line.strip()]
    out.mkdir(parents=True, exist_ok=True)
    apps = _apps(roots, exclude)
    rows = []
    with open(out / "match.jsonl", "w") as js:
        for n, app in enumerate(apps, 1):
            try:
                row = fingerprint(app)
            except (OSError, zipfile.BadZipFile, KeyError) as why:
                row = {"key": app.key, "source": app.source, "identifier": app.identifier,
                       "name": app.name, "error": str(why)}
                rows.append({**row, "class": "unreadable", "known": None})
                js.write(json.dumps(rows[-1], ensure_ascii=False) + "\n")
                continue
            cls, hit = classify(row, known)
            row = {**row, "class": cls,
                   "known": None if hit is None else {
                       "key": hit["key"], "source": hit["source"],
                       "version": hit["short_version"], "build": hit["bundle_version"],
                       "result": hit.get("result")}}
            rows.append(row)
            js.write(json.dumps(row, ensure_ascii=False) + "\n")
            if n % 100 == 0:
                print(f"match: {n}/{len(apps)}", flush=True)
    with open(out / "match.tsv", "w") as tsv:
        tsv.write("分類\t名前\tバンドルID\t版\tビルド番号\tファイル\t一致した検証済みキー\t"
                  "検証済みの版\t検証済みの結果\t検証済みのファイル\n")
        for r in rows:
            k = r.get("known") or {}
            tsv.write("\t".join([LABELS.get(r["class"], r["class"]), r.get("name", ""), r.get("identifier", ""),
                                 r.get("short_version", ""), r.get("bundle_version", ""),
                                 r["source"], k.get("key", ""), k.get("version", ""),
                                 result_text(k.get("result")) if k else "",
                                 k.get("source", "")]) + "\n")
    with open(out / "to-verify.txt", "w") as todo:
        for r in rows:
            if r["class"] in ("new", "other-version", "unreadable"):
                todo.write(r["source"] + "\n")
    counts = {c: sum(1 for r in rows if r["class"] == c) for c in (*CLASSES, "unreadable")}
    print("match: " + ", ".join(f"{c} {n}" for c, n in counts.items() if n), flush=True)
    return rows


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("write", help="fingerprint the verified corpus")
    w.add_argument("roots", nargs="+")
    w.add_argument("--exclude", action="append", default=[])
    w.add_argument("--results", default=str(ROOT / "build/compat/*/crawl/results.jsonl"),
                   help="glob of crawl results files")
    w.add_argument("--out", required=True)
    m = sub.add_parser("match", help="sort a new set against the verified corpus")
    m.add_argument("roots", nargs="+")
    m.add_argument("--exclude", action="append", default=[])
    m.add_argument("--known", required=True)
    m.add_argument("--out", required=True)
    args = ap.parse_args(argv)
    if args.cmd == "write":
        write(args.roots, args.exclude, args.results, Path(args.out))
    else:
        match(args.roots, args.exclude, Path(args.known), Path(args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())

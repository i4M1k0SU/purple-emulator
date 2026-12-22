#!/usr/bin/env python3
"""Every app of a corpus, read without running any of it.

    python3 -m tools.compat.static_survey CORPUS... --out OUT [--simd] [--jobs N]

For each app: what its binary is (slices, encryption, the SDK it was built
against, the frameworks it links, whether it brought a Swift runtime or draws
with OpenGL ES), what its Info.plist promises (orientations, device family,
the nib or storyboard it starts from), which of its imports nothing in the
bridges answers -- by tools/census.py's own reading, not a copy of it -- and,
with --simd, which VFP/NEON forms the lowering would refuse
(tools/simd_census.py's).

Written as OUT/static/apps/<key>.json, one per app, and then as
OUT/static/summary.json and OUT/static/summary.md. The summary is ranked by how
many apps each gap stops, because that is the order work should be done in: one
import forty apps need is worth more than forty imports one app needs.

Nothing here is cached between runs on purpose. Every answer depends on the
bridges and the lowering as they are today, and the point of running it again
is to see those answers move.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import time
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools import census  # noqa: E402
from tools.compat.corpus import App, discover, materialized, members  # noqa: E402

# A slice the emulator can run, in sliceRank's order (core/src/lower/macho.cpp).
RUNNABLE_SLICES = ("armv7", "armv7s", "armv6")


def _framework(dylib: str) -> str:
    """`/System/Library/Frameworks/UIKit.framework/UIKit` -> `UIKit`."""
    for part in dylib.split("/"):
        if part.endswith(".framework"):
            return part.removesuffix(".framework")
    return dylib.rsplit("/", 1)[-1]


def binary_facts(app: App, bundle: Path) -> dict:
    """What the executable itself says, read with the project's own Mach-O reader."""
    from tools.m32.macho import MachO

    out: dict = {}
    binary = bundle / app.executable
    try:
        mo = MachO.from_file(str(binary))
    except Exception as why:   # an arm64-only build, a truncated file
        out["error"] = str(why)
        archs = subprocess.run(["lipo", "-archs", str(binary)],
                               capture_output=True, text=True).stdout.split()
        out["slices"] = archs
        out["runnable"] = False
        return out
    out["slices"] = mo.fat_archs or [mo.arch]
    out["slice"] = mo.arch
    out["runnable"] = mo.arch in RUNNABLE_SLICES
    out["encrypted"] = mo.is_encrypted
    out["min_os"] = mo.min_os
    out["sdk"] = mo.sdk
    links = [_framework(d) for d in mo.dylibs]
    out["links"] = sorted(set(links))
    out["weak_links"] = sorted({_framework(mo.dylibs[i - 1]) for i in mo.weak_dylibs})
    out["opengl"] = "OpenGLES" in links
    out["functions"] = len(mo.function_starts)
    return out


def bundle_facts(app: App, bundle: Path) -> dict:
    """What the bundle around the executable says.

    The listing and the size are read from the archive's directory when the
    app is in one, because the scratch copy holds only the binaries.
    """
    try:
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
    except Exception:
        info = {}
    if app.archive:
        entries = members(app)
        rels = [m.filename[len(app.inner):] for m in entries]
        shipped = sorted({r.split("/")[1] for r in rels
                          if r.startswith("Frameworks/") and r.split("/")[1]})
        size = sum(m.file_size for m in entries)
    else:
        fw = bundle / "Frameworks"
        shipped = sorted(p.name for p in fw.iterdir()) if fw.is_dir() else []
        size = 0
        for root, _dirs, files in os.walk(bundle):
            for f in files:
                try:
                    size += os.lstat(os.path.join(root, f)).st_size
                except OSError:
                    pass
    orientations = info.get("UISupportedInterfaceOrientations") or (
        [info["UIInterfaceOrientation"]] if info.get("UIInterfaceOrientation") else [])
    schemes = []
    for t in info.get("CFBundleURLTypes") or []:
        if isinstance(t, dict):
            schemes += [str(s) for s in t.get("CFBundleURLSchemes") or []]
    return {
        "bundled": shipped,
        "swift": any(n.startswith("libswift") for n in shipped),
        "orientations": [str(o) for o in orientations],
        "landscape_only": bool(orientations) and all("Landscape" in str(o)
                                                     for o in orientations),
        "device_family": info.get("UIDeviceFamily") or [],
        "required_capabilities": info.get("UIRequiredDeviceCapabilities") or [],
        "main_nib": info.get("NSMainNibFile") or "",
        "main_storyboard": info.get("UIMainStoryboardFile") or "",
        "url_schemes": schemes,
        "exits_on_suspend": bool(info.get("UIApplicationExitsOnSuspend")),
        "bytes": size,
    }


def simd_gaps(app: App, scratch: Path | None = None) -> dict:
    """The forms tools/simd_census.py says the lowering refuses, by form."""
    with materialized(app, scratch) as bundle:
        return _simd_gaps(bundle)


def _simd_gaps(bundle: Path) -> dict:
    from tools import simd_census as sc

    gaps: Counter = Counter()
    seen = 0
    for binary in sc.app_binaries(bundle):
        try:
            s = sc.scan(binary)
        except Exception as why:
            return {"error": f"{binary.name}: {why}"}
        seen += s.seen
        for (stem, dt, form), n in s.gaps.items():
            gaps[f"{stem}.{dt} {form}" if dt else f"{stem} {form}"] += n
    return {"simd_instructions": seen, "forms": dict(gaps.most_common())}


def _simd_job(app_dict: dict, scratch: str) -> tuple[str, dict]:
    app = App(**app_dict)
    return app.key, simd_gaps(app, Path(scratch))


@contextlib.contextmanager
def simulator(udid: str | None):
    """The device the data-symbol probe runs on, booted for as long as it is asked.

    census.probe answers "is this constant an object the generic path binds"
    by running a small program on a simulator, because UIKit's constants do
    not exist on macOS. Without one booted it answers nothing, and every
    NSString constant an app imports -- the most common import there is --
    is listed as a gap. Named, the device is booted for the probe and shut down
    again afterwards, and only if it was not already running.
    """
    if not udid:
        yield "booted"
        return
    state = subprocess.run(["xcrun", "simctl", "list", "devices"],
                           capture_output=True, text=True).stdout
    was_up = any(udid in line and "(Booted)" in line for line in state.splitlines())
    if not was_up:
        subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True)
        subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], capture_output=True)
    try:
        yield udid
    finally:
        if not was_up:
            subprocess.run(["xcrun", "simctl", "shutdown", udid], capture_output=True)


def probed(records: dict[str, dict], device: str) -> bool:
    """Drop the data symbols the generic path resolves, once for every app."""
    wanted = sorted({s for r in records.values() for s in r["imports_unanswered"]})
    linked = sorted({f for r in records.values() for f in r.get("binary", {}).get("links", [])})
    verdicts = census.probe(wanted, device, linked) if wanted else {}
    for r in records.values():
        r["imports_unanswered"] = [s for s in r["imports_unanswered"]
                                   if verdicts.get(s) != "object"]
        r["import_families"] = dict(Counter(census.family(s)
                                            for s in r["imports_unanswered"]))
    return bool(verdicts)


def survey(apps: list[App], out: Path, simd: bool, jobs: int,
           scratch: Path | None = None, resume: bool = False,
           min_free_gb: float = 3.0, sim: str | None = None) -> dict:
    per_app = out / "static" / "apps"
    per_app.mkdir(parents=True, exist_ok=True)
    answers = census.Answers()

    def write(key: str, rec: dict) -> None:
        (per_app / f"{key}.json").write_text(json.dumps(rec, ensure_ascii=False, indent=1))

    records: dict[str, dict] = {}
    for i, app in enumerate(apps, 1):
        # One scratch copy per app, gone before the next one is made: for an
        # app inside an archive that is a few megabytes of binaries, and the
        # archive itself is never unpacked.
        with materialized(app, scratch) as bundle:
            rec = {"app": app.as_dict(), "binary": binary_facts(app, bundle),
                   "bundle": bundle_facts(app, bundle)}
            try:
                rec["imports_unanswered"] = answers.missing(bundle)
            except census.NotAnApp as why:
                rec["imports_unanswered"] = []
                rec["error"] = str(why)
        records[app.key] = rec
        print(f"[{i}/{len(apps)}] {app.key}: "
              f"{len(rec['imports_unanswered'])} imports with no written answer",
              flush=True)

    # A data symbol the generic path resolves is not a gap, and whether it does
    # is asked of a probe built against the launcher's frameworks -- once, for
    # every name any app is missing, rather than once per app.
    # Booted for the probe alone, and down again before the SIMD pass needs
    # the memory.
    with simulator(sim) as device:
        was_probed = probed(records, device)
    for key, r in records.items():
        # What a run that stops in the SIMD pass already learned is kept, and
        # so is what an earlier run's SIMD pass learned when asked to resume.
        old = per_app / f"{key}.json"
        if resume and old.exists():
            try:
                if "simd" in json.loads(old.read_text()):
                    r["simd"] = json.loads(old.read_text())["simd"]
            except (OSError, json.JSONDecodeError):
                pass
        write(key, r)

    if simd:
        # Disassembling is the slow part -- tens of seconds and one to two and a
        # half gigabytes for a big app -- and on a Mac short of both memory and
        # disk the memory comes out of swap, which comes out of the disk. So
        # each app gets a process of its own that is gone when it is done
        # (max_tasks_per_child), and nothing more is started while the disk is
        # below `min_free_gb`: a survey that stops half done is worth more
        # than one that fills the disk.
        todo = [a for a in apps if "simd" not in records[a.key]]
        with ProcessPoolExecutor(max_workers=max(1, jobs), max_tasks_per_child=1) as pool:
            pending = {}
            queue = list(todo)
            done = len(apps) - len(todo)
            stopped = False
            while queue or pending:
                while queue and len(pending) < max(1, jobs) and not stopped:
                    free = shutil.disk_usage(out).free / 2**30
                    if free < min_free_gb:
                        print(f"[simd] {free:.1f} GB free, under {min_free_gb}; "
                              f"stopping with {len(queue)} apps left (--resume to go on)",
                              flush=True)
                        stopped = True
                        break
                    a = queue.pop(0)
                    pending[pool.submit(_simd_job, a.as_dict(), str(scratch or ""))] = a
                if not pending:
                    break
                finished = next(as_completed(pending))
                a = pending.pop(finished)
                done += 1
                try:
                    key, result = finished.result()
                except Exception as why:   # a worker the system killed, say
                    key, result = a.key, {"error": str(why)}
                records[key]["simd"] = result
                write(key, records[key])
                print(f"[simd {done}/{len(apps)}] {key}: "
                      f"{len(result.get('forms', {}))} refused forms", flush=True)
    return {"records": records, "probed": was_probed}


def summarise(result: dict, out: Path, roots: list[Path]) -> None:
    records = result["records"]
    by_import: dict[str, list[str]] = defaultdict(list)
    by_form: dict[str, list[str]] = defaultdict(list)
    form_count: Counter = Counter()
    linked: Counter = Counter()
    for key, r in sorted(records.items()):
        for s in r["imports_unanswered"]:
            by_import[s].append(key)
        for form, n in (r.get("simd") or {}).get("forms", {}).items():
            by_form[form].append(key)
            form_count[form] += n
        for f in r["binary"].get("links", []):
            linked[f] += 1

    def flags(r: dict) -> list[str]:
        b = r["binary"]
        out_ = []
        if not b.get("runnable"):
            out_.append("no-32bit-arm")
        if b.get("encrypted"):
            out_.append("encrypted")
        if r["bundle"].get("swift"):
            out_.append("swift")
        if b.get("opengl"):
            out_.append("gl")
        if r["bundle"].get("landscape_only"):
            out_.append("landscape")
        if r.get("error"):
            out_.append("error")
        return out_

    summary = {
        "generated": time.strftime("%Y-%m-%d %H:%M:%S"),
        "roots": [str(r) for r in roots],
        "probed_data_symbols": result["probed"],
        "apps": [{"key": k, "identifier": r["app"]["identifier"],
                  "name": r["app"]["name"], "version": r["app"]["version"],
                  "flags": flags(r),
                  "imports_unanswered": len(r["imports_unanswered"]),
                  "simd_forms": len((r.get("simd") or {}).get("forms", {}))}
                 for k, r in sorted(records.items())],
        "imports": {s: {"family": census.family(s), "apps": keys}
                    for s, keys in sorted(by_import.items(),
                                          key=lambda kv: (-len(kv[1]), kv[0]))},
        "simd": {f: {"instructions": form_count[f], "apps": keys}
                 for f, keys in sorted(by_form.items(),
                                       key=lambda kv: (-len(kv[1]), kv[0]))},
        "links": dict(linked.most_common()),
    }
    (out / "static" / "summary.json").write_text(
        json.dumps(summary, ensure_ascii=False, indent=1))

    # The same, for a reader. Ranked by apps affected, then by name.
    lines = [f"# Static survey, {summary['generated']}", "",
             f"{len(records)} apps from {', '.join(summary['roots'])}.", ""]
    if not result["probed"]:
        lines += ["**The data-symbol probe did not run**, so data symbols the generic "
                  "path resolves are still listed below as gaps.", ""]
    blocked = [a for a in summary["apps"] if {"no-32bit-arm", "encrypted", "error"}
               & set(a["flags"])]
    if blocked:
        lines += ["## Cannot run as they are", ""]
        lines += [f"- `{a['key']}` {a['name']} — {', '.join(a['flags'])}" for a in blocked]
        lines.append("")
    lines += ["## Unanswered imports, by how many apps need them", "",
              "| apps | import | family | e.g. |", "|---:|---|---|---|"]
    for s, v in list(summary["imports"].items())[:200]:
        lines.append(f"| {len(v['apps'])} | `{s}` | {v['family']} | "
                     f"{', '.join(v['apps'][:6])}{' …' if len(v['apps']) > 6 else ''} |")
    if summary["simd"]:
        lines += ["", "## SIMD forms the lowering refuses", "",
                  "| apps | instructions | form | e.g. |", "|---:|---:|---|---|"]
        for f, v in list(summary["simd"].items())[:100]:
            lines.append(f"| {len(v['apps'])} | {v['instructions']} | `{f}` | "
                         f"{', '.join(v['apps'][:6])} |")
    lines += ["", "## Per app", "",
              "| app | name | imports | simd | flags |", "|---|---|---:|---:|---|"]
    for a in sorted(summary["apps"], key=lambda a: -a["imports_unanswered"]):
        lines.append(f"| `{a['key']}` | {a['name']} | {a['imports_unanswered']} | "
                     f"{a['simd_forms']} | {' '.join(a['flags'])} |")
    (out / "static" / "summary.md").write_text("\n".join(lines) + "\n")
    print(f"\nwrote {out / 'static' / 'summary.md'}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="static_survey", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("roots", nargs="+", type=Path,
                    help=".app bundles, .ipa files, or directories holding them")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--scratch", type=Path, default=None,
                    help="where an archived app's binaries are written while it is "
                         "read, and removed again (default: the system's temporary "
                         "directory)")
    ap.add_argument("--simd", action="store_true",
                    help="also disassemble every binary for refused SIMD forms (slow)")
    ap.add_argument("--jobs", type=int, default=1,
                    help="SIMD processes at once; each can take 2.5 GB")
    ap.add_argument("--resume", action="store_true",
                    help="keep the SIMD results an earlier run of OUT already has")
    ap.add_argument("--min-free-gb", type=float, default=3.0,
                    help="start no SIMD process while the disk has less free")
    ap.add_argument("--simulator", default=None,
                    help="the simulator the data-symbol probe runs on; booted for it "
                         "and shut down again if it was not running")
    ap.add_argument("--resummarise", action="store_true",
                    help="read OUT's per-app records back, probe their data symbols "
                         "again and rewrite the summary, without surveying anything")
    ap.add_argument("--only", nargs="*", default=[],
                    help="keys or bundle identifiers to restrict the run to")
    ap.add_argument("--exclude", type=Path, action="append", default=[],
                    help="a directory under a root not to look in (repeatable)")
    args = ap.parse_args(argv)

    if args.resummarise:
        per_app = args.out / "static" / "apps"
        records = {p.stem: json.loads(p.read_text()) for p in sorted(per_app.glob("*.json"))}
        if not records:
            print(f"no records under {per_app}")
            return 2
        with simulator(args.simulator) as device:
            was_probed = probed(records, device)
        for key, r in records.items():
            (per_app / f"{key}.json").write_text(json.dumps(r, ensure_ascii=False, indent=1))
        summarise({"records": records, "probed": was_probed}, args.out, args.roots)
        return 0

    apps = discover(args.roots, exclude=args.exclude)
    if args.only:
        want = set(args.only)
        apps = [a for a in apps if a.key in want or a.identifier in want]
    if not apps:
        print("no apps found")
        return 2
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "static").mkdir(exist_ok=True)
    (args.out / "static" / "corpus.json").write_text(
        json.dumps([a.as_dict() for a in apps], ensure_ascii=False, indent=1))
    result = survey(apps, args.out, args.simd, args.jobs, args.scratch,
                    args.resume, args.min_free_gb, args.simulator)
    summarise(result, args.out, args.roots)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

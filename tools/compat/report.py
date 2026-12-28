#!/usr/bin/env python3
"""The survey read back as one list of what to look at, worst first.

    python3 -m tools.compat.report --out OUT [--no-sheets]

Reads what static_survey and crawl wrote under OUT and writes OUT/report/:

    triage.md       how many apps got to each stage, every app in the first
                    category that fits it, in the order below, and the
                    emulator's own gaps ranked by how many apps each stopped
    triage.json     the apps by category, for a program
    sheets/KEY.jpg  each app's screenshots on one page (contact_sheet.swift)

The categories, in the order an app is put in the first that fits; stages.py
says how each is judged:

    died, hung    the app's process went, or its main thread did
    unimplemented, no_bridge, not_lowered, unrecognized, uncaught
                  the runtime said it met something it does not implement
    stage 0       it did not start
    stage 1       every picture of it is one colour
    stage 2       it draws, and no press changed anything
    stage 3       presses change it, and it has fewer than four looks
    server        it stopped at stage 1 to 3 with nothing else wrong, and a
                  request to its server failed: what the app does today on a
                  phone too, and no fault of the emulator's. The requests are
                  listed for a person to check the guess by
    stage 4       it has four looks or more, and nothing went wrong
    not measured  it was not run, or its walk is gone

An app with several defects is listed under each, in full under the first.
What the runtime says it cannot do is certain to be the emulator's, and a
death or a hang most likely is. The stages below 4 are where to look, which
is what the sheets are for: a page of small screens is enough to tell a
dialogue that never closed from a game that is simply waiting. `odd-aspect`
-- the guest draws in a shape no device's screen has -- is a hint, listed
apart from the category an app is in.

A row of results.jsonl from before the crawl judged its apps is judged here,
from the walk's crawl.jsonl and the log beside it.
"""

from __future__ import annotations

import argparse
import json
import subprocess
from collections import defaultdict
from pathlib import Path

from tools.compat import stages
from tools.compat.stages import GAP_SIGNALS, HUNG_AFTER, ODD_ASPECT, stall_longest

HERE = Path(__file__).resolve().parent

FAULTS = tuple(d for d in stages.DEFECTS if d != ODD_ASPECT)
ORDER = [*FAULTS, "stage 0", "stage 1", "stage 2", "stage 3", "server", "stage 4",
         "not measured"]


def judged(r: dict, crawl: Path) -> dict:
    """A row with its stage and defects: its own, or worked out from what the
    crawl kept of the app. Without a walk to read there is no stage."""
    if "stage" in r:
        return r
    app_dir = crawl / r["key"]
    if not (app_dir / "crawl.jsonl").exists():
        return {**r, "defects": stages.measure(r, [])["defects"], "held_by_server": []}
    failed = r.get("signals", {}).get("network", {}).get("distinct", [])

    def log() -> str:
        # The rows kept some of the failures, for a log that has been removed.
        return stages.read_log(app_dir) or \
            "\n".join(f"ios32: net: failed -- {f}" for f in failed)
    return {**r, **stages.judge(r, stages.read_events(app_dir / "crawl.jsonl") or [], log)}


def category(r: dict) -> str:
    """The first of ORDER that fits a judged row."""
    fault = next((d for d in FAULTS if d in r["defects"]), None)
    if fault:
        return fault
    if "stage" not in r:
        return "not measured"
    return "server" if r["held_by_server"] else f"stage {r['stage']}"


def ended_itself(r: dict) -> bool:
    """Whether the app ended its own session (exit, abort) -- as an app may
    when the server its scenes come from does not answer."""
    said = " ".join(x for x in r.get("message", []) if x)
    return r.get("reason") == "session-ended" and (
        "終了を求めました" in said or "asked to stop" in said or
        any("guest called exit" in d
            for d in r.get("signals", {}).get("failed", {}).get("distinct", [])))


def entry(r: dict) -> list[str]:
    """What triage.md says of one app."""
    sig = r.get("signals", {})
    how_far = f"stage {r['stage']}, {r['looks']} looks, {r['answered']} of " \
              f"{r.get('presses', 0) - r.get('unpressable', 0)} presses answered" \
        if "stage" in r else "no stage"
    static_note = ""
    if r["static"]:
        static_note = (f" — static: {r['static'].get('imports_unanswered', 0)} "
                       f"unanswered imports {' '.join(r['static'].get('flags', []))}")
    touch = f", touch: {r['touch']}" if r.get("touch") and r["touch"] != "real" else ""
    lines = [f"- **{r['name']}** `{r['key']}` — {how_far}, {r.get('end')}/{r.get('reason') or '-'}"
             f"{touch}{static_note}"]
    said = " / ".join(x for x in r.get("message", []) if x)
    if said:
        lines.append(f"  - launcher: {said[:200]}")
    if ended_itself(r):
        lines.append("  - the app ended itself")
    lines += [f"  - server: {f}" for f in r["held_by_server"]]
    first = next((f"{s}: {sig[s]['distinct'][0][:100]}" for s in
                  GAP_SIGNALS + ("died", "failed", "network") if s in sig), "")
    if stall_longest(sig):
        first = (first + "; " if first else "") + f"longest stall {stall_longest(sig)} s"
    if first:
        lines.append(f"  - {first}")
    if r.get("crash"):
        lines.append(f"  - crash: {r['crash'][:200]}")
    lines.append(f"  - files: {r.get('dir', '-')}" + (f", sheet: {r['sheet']}"
                                                      if r.get("sheet") else ""))
    return lines


def tables(rows: list[dict]) -> list[str]:
    """How many apps got to each stage, and how many have each defect."""
    lines = ["", "| stage | | apps | with a defect | held by a server | neither |",
             "|---:|---|---:|---:|---:|---:|"]
    for n, name in enumerate(stages.STAGES):
        at = [category(r) for r in rows if r.get("stage") == n]
        held, bare = at.count("server"), at.count(f"stage {n}")
        lines.append(f"| {n} | {name} | {len(at)} | {len(at) - held - bare} | {held} | {bare} |")
    unmeasured = sum("stage" not in r for r in rows)
    if unmeasured:
        lines.append(f"| | not measured | {unmeasured} | | | |")
    lines += ["", "| defect | apps |", "|---|---:|"]
    lines += [f"| {d} | {sum(d in r['defects'] for r in rows)} |" for d in stages.DEFECTS]
    return lines


def contact_sheet(tool: Path, app_dir: Path, out: Path, title: str) -> bool:
    shots = sorted([*(app_dir / "shots").glob("*.png"), *(app_dir / "shots").glob("*.jpg")])
    if not shots:
        return False
    # Thirty at most: the first twenty-four steps and the last six, which is
    # where a walk that went somewhere and one that went nowhere differ.
    if len(shots) > 30:
        shots = shots[:24] + shots[-6:]
    args = [str(tool), str(out), "6", "160", title] + [f"{p.stem}={p}" for p in shots]
    return subprocess.run(args, capture_output=True).returncode == 0


def build_sheet_tool(report: Path) -> Path | None:
    tool = report / ".bin" / "contact_sheet"
    src = HERE / "contact_sheet.swift"
    if tool.exists() and tool.stat().st_mtime >= src.stat().st_mtime:
        return tool
    tool.parent.mkdir(parents=True, exist_ok=True)
    r = subprocess.run(["xcrun", "swiftc", "-O", str(src), "-o", str(tool)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print("contact_sheet did not build:\n" + r.stderr[-2000:])
        return None
    return tool


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="report", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--no-sheets", action="store_true")
    args = ap.parse_args(argv)

    results_path = args.out / "crawl" / "results.jsonl"
    # The last line per app wins, so a re-run of one app replaces its verdict.
    results: dict[str, dict] = {}
    if results_path.exists():
        for line in results_path.read_text().splitlines():
            if line.strip():
                r = json.loads(line)
                results[r["key"]] = r
    static_path = args.out / "static" / "summary.json"
    static = json.loads(static_path.read_text()) if static_path.exists() else {}
    static_apps = {a["key"]: a for a in static.get("apps", [])}
    if not results and not static_apps:
        print(f"nothing under {args.out} to report on")
        return 2

    report = args.out / "report"
    (report / "sheets").mkdir(parents=True, exist_ok=True)
    tool = None if args.no_sheets else build_sheet_tool(report)

    by_cat: dict[str, list[dict]] = defaultdict(list)
    # The same gap in many apps is one fix, so gaps are counted by app.
    gap_apps: dict[tuple[str, str], set[str]] = defaultdict(set)
    rows = [judged(r, args.out / "crawl") for _, r in sorted(results.items())]
    for r in rows:
        key = r["key"]
        r["category"] = category(r)
        r["static"] = static_apps.get(key, {})
        by_cat[r["category"]].append(r)
        for s in GAP_SIGNALS:
            for d in r.get("signals", {}).get(s, {}).get("distinct", []):
                gap_apps[(s, d)].add(key)
        # A stall's text carries its own seconds and step count, so every line
        # of one is a row of its own; what is worth counting is how long.
        longest = stall_longest(r.get("signals", {}))
        if longest:
            bucket = (f"the main thread stayed away {HUNG_AFTER} s or more" if longest >= HUNG_AFTER
                      else f"the main thread stayed away 5 to {HUNG_AFTER - 1} s")
            gap_apps[("stall", bucket)].add(key)
        # A record a damaged staging wrote has no directory of its own; see
        # crawl's "damaged" verdict.
        if tool and r.get("dir"):
            sheet = report / "sheets" / f"{key}.jpg"
            if contact_sheet(tool, Path(r["dir"]), sheet,
                             f"{r['name']} ({key}) — {r['category']}, {r.get('end')}/"
                             f"{r.get('reason') or '-'}"):
                r["sheet"] = str(sheet)

    lines = ["# Compatibility survey", ""]
    if static_apps:
        lines.append(f"{len(static_apps)} apps surveyed statically "
                     f"(see static/summary.md); {len(rows)} crawled.")
    else:
        lines.append(f"{len(rows)} apps crawled.")
    lines += tables(rows)

    if gap_apps:
        lines += ["", "## What the runtime said it could not do, by how many apps", "",
                  "| apps | kind | detail |", "|---:|---|---|"]
        for (kind, detail), keys in sorted(gap_apps.items(),
                                           key=lambda kv: (-len(kv[1]), kv[0])):
            shown = ", ".join(sorted(keys)[:5]) + (" …" if len(keys) > 5 else "")
            lines.append(f"| {len(keys)} | {kind} | `{detail[:120]}` ({shown}) |")

    for c in ORDER:
        here = by_cat.get(c, [])
        others = [r for r in rows if c in r["defects"] and r["category"] != c]
        if here or others:
            lines += ["", f"## {c} ({len(here) + len(others)})", ""]
        if c == "stage 4":
            lines += [", ".join(f"{r['name']} `{r['key']}`" for r in here)] if here else []
            continue
        for r in here:
            lines += entry(r)
        lines += [f"- `{r['key']}` — under {r['category']}" for r in others]
    odd = [r for r in rows if ODD_ASPECT in r["defects"]]
    if odd:
        lines += ["", f"## {ODD_ASPECT} ({len(odd)})", ""]
        lines += [f"- **{r['name']}** `{r['key']}` — draws {r['aspect']} to 1; under "
                  f"{r['category']}" for r in odd]

    (report / "triage.md").write_text("\n".join(lines) + "\n")
    (report / "triage.json").write_text(json.dumps(
        {c: by_cat.get(c, []) for c in ORDER}, ensure_ascii=False, indent=1))
    print(f"wrote {report / 'triage.md'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

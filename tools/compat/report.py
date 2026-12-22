#!/usr/bin/env python3
"""The survey read back as one list of what to look at, worst first.

    python3 -m tools.compat.report --out OUT [--no-sheets]

Reads what static_survey and crawl wrote under OUT and writes OUT/report/:

    triage.md       every app put in the first category that fits it, in the
                    order below, and the emulator's own gaps ranked by how
                    many apps each one stopped
    triage.json     the same, for a program
    sheets/KEY.jpg  each app's screenshots on one page (contact_sheet.swift)

The categories, in the order an app is put in the first that fits:

    crashed       the session ended without the crawler ending it
    hung          the walk stopped making progress, or the main thread stayed
                  away from its run loop for half a minute or more
    gap           the runtime said it met something it does not implement:
                  an import, a selector, an instruction, an uncaught raise
    no-launch     the app never came up
    exited        the app ended itself (exit, abort) -- as an app may when
                  the CDN its Unity scenes come from does not answer
    blank         most of its screenshots are a single colour
    shallow       it ran, but the walk could press almost nothing
    slow          the main thread stayed away for five seconds or more, and
                  came back: a loading screen, or the emulator being slow
    environment   only what the outside world caused: a server that is gone,
                  a URL the crawl would not open
    fine          nothing above

Only the first three are certain to be the emulator's. The rest are where to
look, which is what the sheets are for: a page of small screens is enough to
tell a dialogue that never closed from a game that is simply waiting.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent

GAP_SIGNALS = ("unimplemented", "no_bridge", "not_lowered", "unrecognized", "uncaught")


HUNG_AFTER = 30   # seconds the main thread may stay away before it is hung


def stall_longest(sig: dict) -> int:
    st = sig.get("stall") or {}
    if "longest" in st:
        return st["longest"]
    secs = [int(m) for d in st.get("distinct", []) for m in re.findall(r"for (\d+) s", d)]
    return max(secs, default=0)


def category(r: dict) -> str:
    sig = r.get("signals", {})
    said = " ".join(x for x in r.get("message", []) if x)
    exited = "終了を求めました" in said or "asked to stop" in said or \
        any("guest called exit" in d for d in sig.get("failed", {}).get("distinct", []))
    if r.get("crash") or r.get("end") == "process-gone" or \
            (r.get("reason") == "session-ended" and not exited):
        return "crashed"
    if r.get("end") in ("no-progress", "timeout", "hung-at-launch") or \
            stall_longest(sig) >= HUNG_AFTER:
        return "hung"
    if any(s in sig for s in GAP_SIGNALS):
        return "gap"
    if r.get("end") in ("never-started", "not-launched") or r.get("reason") == "did-not-launch" \
            or (r.get("launch") or {}).get("launched") == "no":
        return "no-launch"
    if r.get("reason") == "session-ended" and exited:
        return "exited"
    # From the pictures, not the frame counter: a guest can draw through a
    # path that counter does not see, and its screens then come out as
    # "presented no frames".
    shots = r.get("shots") or 0
    if shots and r.get("flat_shots", 0) >= max(1, shots * 0.8):
        return "blank"
    if (r.get("presses", 0) - r.get("unpressable", 0)) < 2 or r.get("screens", 0) <= 1:
        return "shallow"
    if "stall" in sig:
        return "slow"
    if "network" in sig or "url_refused" in sig:
        return "environment"
    return "fine"


ORDER = ["crashed", "hung", "gap", "no-launch", "exited", "blank", "shallow", "slow",
         "environment", "fine"]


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
    for key, r in sorted(results.items()):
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
                     f"(see static/summary.md); {len(results)} crawled.")
    else:
        lines.append(f"{len(results)} apps crawled.")
    lines += ["", "| category | apps |", "|---|---:|"]
    lines += [f"| {c} | {len(by_cat.get(c, []))} |" for c in ORDER]

    if gap_apps:
        lines += ["", "## What the runtime said it could not do, by how many apps", "",
                  "| apps | kind | detail |", "|---:|---|---|"]
        for (kind, detail), keys in sorted(gap_apps.items(),
                                           key=lambda kv: (-len(kv[1]), kv[0])):
            shown = ", ".join(sorted(keys)[:5]) + (" …" if len(keys) > 5 else "")
            lines.append(f"| {len(keys)} | {kind} | `{detail[:120]}` ({shown}) |")

    for c in ORDER:
        rows = by_cat.get(c, [])
        if not rows or c == "fine":
            continue
        lines += ["", f"## {c} ({len(rows)})", ""]
        for r in rows:
            sig = r.get("signals", {})
            first = next((f"{s}: {sig[s]['distinct'][0][:100]}" for s in
                          GAP_SIGNALS + ("died", "failed", "network")
                          if s in sig), "")
            if stall_longest(sig):
                first = (first + "; " if first else "") + \
                    f"longest stall {stall_longest(sig)} s"
            said = " / ".join(x for x in r.get("message", []) if x)
            static_note = ""
            if r["static"]:
                static_note = (f" — static: {r['static'].get('imports_unanswered', 0)} "
                               f"unanswered imports {' '.join(r['static'].get('flags', []))}")
            lines.append(
                f"- **{r['name']}** `{r['key']}` — {r.get('end')}/{r.get('reason') or '-'}, "
                f"{r.get('presses', 0)} presses, {r.get('screens', 0)} screens"
                f"{', touch: ' + r['touch'] if r.get('touch') and r['touch'] != 'real' else ''}"
                f"{static_note}")
            if said:
                lines.append(f"  - launcher: {said[:200]}")
            if first:
                lines.append(f"  - {first}")
            if r.get("crash"):
                lines.append(f"  - crash: {r['crash'][:200]}")
            lines.append(f"  - files: {r.get('dir', '-')}" + (f", sheet: {r['sheet']}"
                                                     if r.get("sheet") else ""))
    fine = by_cat.get("fine", [])
    if fine:
        lines += ["", f"## fine ({len(fine)})", "",
                  ", ".join(f"{r['name']} `{r['key']}`" for r in fine)]

    (report / "triage.md").write_text("\n".join(lines) + "\n")
    (report / "triage.json").write_text(json.dumps(
        {c: by_cat.get(c, []) for c in ORDER}, ensure_ascii=False, indent=1))
    print(f"wrote {report / 'triage.md'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

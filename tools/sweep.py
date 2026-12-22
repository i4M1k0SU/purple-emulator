#!/usr/bin/env python3
"""Launch every staged app in turn and say where each one got to.

One app at a time is how this project has always been worked, and it is how a
fix to the interpreter or the bridge gets shipped without anybody noticing that
it moved three other apps -- in either direction. A change to the shared parts
is a change to all of them, and the only way to know is to run all of them.

For each app: stop whatever is running, clear the log, launch the host with
IOS32_AUTOLAUNCH pointed at that app, wait, take a screenshot, and read the
log back. What comes out is one line per app -- whether it reached its
delegate, how far its interpreter got, whether anything is being drawn, and
the first thing it asked for that nothing answered -- plus a screenshot per
app, which is the half no counter can replace: an app can run ten million
instructions a second at sixty frames and show a black screen.

    tools/sweep.py --udid <simulator> --out /tmp/sweep

It is deliberately not a pass/fail. Half of these apps talk to servers that
were switched off a decade ago and there is nothing to be done about that;
what the table is for is the *difference* between two runs of it.
"""

from __future__ import annotations

import argparse
import plistlib
import re
import subprocess
import time
from pathlib import Path


def container(udid: str, bundle: str) -> Path | None:
    out = subprocess.run(["xcrun", "simctl", "get_app_container", udid, bundle, "data"],
                         capture_output=True, text=True)
    return Path(out.stdout.strip()) if out.returncode == 0 else None


def staged(data: Path) -> list[tuple[str, str]]:
    """Every app the host has been given, as (directory name, bundle id)."""
    found = []
    for app in sorted((data / "Documents/apps").glob("*.app")):
        try:
            with open(app / "Info.plist", "rb") as fh:
                info = plistlib.load(fh)
        except Exception:
            continue
        identifier = info.get("CFBundleIdentifier")
        if identifier:
            # An app with no image has not been converted, and the launcher
            # will refuse it rather than run it. Reported rather than
            # converted: a conversion is a minute of somebody's afternoon and
            # this is meant to be a reading, not a build.
            stem = app.name[:-4] if app.name.endswith(".app") else app.name
            image = data / "Documents/images" / f"{stem}_app" / "guest.i32"
            found.append((app.name, identifier if image.exists() else ""))
    return found


def last(pattern: str, log: str) -> str | None:
    hits = re.findall(pattern, log)
    return hits[-1] if hits else None


def verdict(log: str, crash: str) -> dict[str, str]:
    """What one run's log says, in the few numbers that separate the cases."""
    out: dict[str, str] = {}
    # Whether the guest got a window on the screen, which is the last thing
    # every app that starts at all does and the first thing every app that
    # does not, never does.
    #
    # Read from the adoption line and not from -didFinishLaunching: the
    # callback trace is budgeted and an app that spends its budget during
    # +load has its own delegate call fall off the end, which read as "no"
    # for four apps that plainly run. Nothing budgets the adoption.
    out["launched"] = "yes" if "ios32: adopted a" in log else "no"
    steps = last(r"([0-9]+) guest steps", log)
    out["steps"] = f"{int(steps):,}" if steps else "-"
    frames = last(r"metal: ([0-9]+) frames", log)
    out["frames"] = frames or "-"
    gl = last(r"([0-9]+) GL calls", log)
    out["gl"] = gl or "-"
    # The first thing it asked for that nothing answered, which is the single
    # most actionable line a run produces.
    missing = re.findall(r"no bridge for (\S+)", log)
    out["missing"] = missing[0] if missing else ""
    stop = re.findall(r"guest stopped before launching: (.+)", log)
    out["stopped"] = stop[0][:60] if stop else ""
    out["crash"] = crash.strip().split("\t")[-1][:60] if crash else ""
    return out


def run_one(udid: str, host: str, bundle: str, seconds: float,
            shot: Path) -> dict[str, str]:
    subprocess.run(["xcrun", "simctl", "terminate", udid, host],
                   capture_output=True)
    data = container(udid, host)
    if not data:
        return {"launched": "?", "steps": "-", "frames": "-", "gl": "-",
                "missing": "no container", "stopped": "", "crash": ""}
    log = data / "Documents/ios32.log"
    crashed = data / "Documents/ios32-crash.txt"
    for path in (log, crashed):
        path.unlink(missing_ok=True)
    env = {"SIMCTL_CHILD_IOS32_AUTOLAUNCH": bundle,
           "SIMCTL_CHILD_IOS32_AUTOLAUNCH_DWELL": "1800"}
    subprocess.run(["xcrun", "simctl", "launch", udid, host],
                   capture_output=True, env={**_environ(), **env})
    time.sleep(seconds)
    subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", str(shot)],
                   capture_output=True)
    text = log.read_text(errors="replace") if log.exists() else ""
    return verdict(text, crashed.read_text(errors="replace") if crashed.exists() else "")


def _environ() -> dict[str, str]:
    import os
    return dict(os.environ)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="sweep", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--host", default="jp.i4m1k0su.ios32")
    ap.add_argument("--seconds", type=float, default=25)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("only", nargs="*", help="directory names, or all of them")
    args = ap.parse_args(argv)

    data = container(args.udid, args.host)
    if not data:
        print("the host is not installed on that simulator")
        return 2
    apps = staged(data)
    if args.only:
        want = set(args.only)
        apps = [a for a in apps if a[0] in want or a[1] in want]
    if not apps:
        print("nothing staged")
        return 2
    args.out.mkdir(parents=True, exist_ok=True)

    print(f"{'app':34s} {'del':4s} {'steps':>14s} {'frames':>7s} {'gl':>9s}  note")
    for name, bundle in apps:
        if not bundle:
            print(f"{name[:34]:34s} {'-':4s} {'-':>14s} {'-':>7s} {'-':>9s}  "
                  "no image; not converted", flush=True)
            continue
        shot = args.out / (name.replace("/", "_") + ".png")
        v = run_one(args.udid, args.host, bundle, args.seconds, shot)
        note = v["crash"] or v["stopped"] or v["missing"]
        print(f"{name[:34]:34s} {v['launched']:4s} {v['steps']:>14s} "
              f"{v['frames']:>7s} {v['gl']:>9s}  {note}", flush=True)
    subprocess.run(["xcrun", "simctl", "terminate", args.udid, args.host],
                   capture_output=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""How far an app got in its walk, what went wrong on the way, and whether a
server that is gone is what it stopped at.

The number of screens a walk counted is no measure of it: a guest that
animates goes from screen to screen with nobody pressing, and one that draws a
single colour still has view trees that differ. So an app is judged by its
pictures and by what followed each press, in five stages:

    0  it did not start, or no picture of it was taken
    1  every picture is one colour
    2  it draws, and no press changed anything
    3  presses change it, and it has fewer than four looks
    4  it has four looks or more

and, apart from the stage, by its defects:

    died          the process went, or the runtime said the guest died
    hung          the main thread stayed away from its run loop for half a
                  minute or more, or the walk stopped making progress
    unimplemented, no_bridge, not_lowered, unrecognized, uncaught
                  the runtime said it met something it does not implement
                  (crawl.py's LOG_SIGNALS)
    odd-aspect    what the guest draws has the shape of no device's screen.
                  A hint, where the others are the emulator's: a guest may
                  have made its view so

An app at stage 1, 2 or 3 with none of the defects but the hint, in whose log
a request failed the way it does when its server is gone, is held by its
server. That is what the app does on a phone today, so it is not a fault of
the emulator's -- but it is a machine's guess, so the requests that say so are
kept with it for a person to look at.

crawl.py writes all of it into each row of results.jsonl; report.py works it
out for a row from before that, from the walk's crawl.jsonl and the log.
"""

from __future__ import annotations

import gzip
import json
import re
from collections import Counter
from collections.abc import Callable
from pathlib import Path
from urllib.parse import urlsplit

STAGES = ("did not start", "one colour", "answers no press", "under four looks",
          "four looks or more")

GAP_SIGNALS = ("unimplemented", "no_bridge", "not_lowered", "unrecognized", "uncaught")
ODD_ASPECT = "odd-aspect"
DEFECTS = ("died", "hung", *GAP_SIGNALS, ODD_ASPECT)

FLAT = 3         # a picture whose brightness spreads less than this is one colour
APART = 10       # bits of 64 two pictures' hashes differ by and are still one look
LOOKS = 4        # looks that make stage 4
HUNG_AFTER = 30  # seconds the main thread may stay away before it is hung


def read_events(path: Path) -> list[dict] | None:
    """The walk's lines, or None when there is no such file."""
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return None
    events = []
    for line in text.splitlines():
        try:
            events.append(json.loads(line))
        except ValueError:
            continue    # the line the walk was writing when it ended
    return events


def read_log(app_dir: Path) -> str:
    """The launcher's log as the crawl kept it, whole or gzipped; empty without one."""
    try:
        if (app_dir / "ios32.log").exists():
            return (app_dir / "ios32.log").read_text(errors="replace")
        with gzip.open(app_dir / "ios32.log.gz", "rt", errors="replace") as f:
            return f.read()
    except (OSError, EOFError):
        return ""


def stall_longest(signals: dict) -> int:
    """Seconds of the longest time the main thread stayed away from its run loop."""
    st = signals.get("stall") or {}
    if "longest" in st:
        return st["longest"]
    return max((int(m) for d in st.get("distinct", []) for m in re.findall(r"for (\d+) s", d)),
               default=0)


def _apart(a: str, b: str) -> bool:
    return (int(a, 16) ^ int(b, 16)).bit_count() > APART


def _looks(hashes: list[str]) -> int:
    """How many different pictures there are: each is a look when it is apart
    from every look before it."""
    looks: list[str] = []
    for h in hashes:
        if all(_apart(h, seen) for seen in looks):
            looks.append(h)
    return len(looks)


def _answered(events: list[dict]) -> int:
    """How many presses something came of: before the next press, another
    screen's key than the pressed one's, or a picture apart from the last one
    before the press."""
    answered = 0
    shown = None                                  # the last picture's hash
    waiting: tuple[str | None, str | None] | None = None   # the pressed screen's key, picture
    for e in events:
        kind = e.get("event")
        if kind == "press":
            if e.get("via") != "unpressable":
                waiting = e.get("key"), shown
        elif kind == "state":
            if waiting and waiting[0] and e.get("key") and e["key"] != waiting[0]:
                answered += 1
                waiting = None
        elif kind == "shot":
            h = (e.get("picture") or {}).get("hash")
            if not h:
                continue
            if waiting and waiting[1] and _apart(h, waiting[1]):
                answered += 1
                waiting = None
            shown = h
    return answered


# The screens of the devices the guests were made for, long side by short.
SCREENS = (3 / 2, 4 / 3, 16 / 9)
SHAPE_SLACK = 0.04


def odd_aspect(events: list[dict]) -> float | None:
    """The shape of what the guest draws, long side by short, when it is no
    screen's; None when it is one.

    The shape most of its pictures have, held to a device's screen of either
    orientation, to the host's own (a guest that fills it), and to a square,
    which guests do make: a board, or a view as wide as the screen is long, to
    turn in."""
    shapes: Counter[tuple[float, float]] = Counter()
    for e in events:
        if e.get("event") != "shot":
            continue
        box, screen = e.get("content"), e.get("screen")
        if box and len(box) == 4 and min(box[2:]) > 0:
            host = max(screen) / min(screen) if screen and min(screen) > 0 else 1.0
            shapes[round(max(box[2:]) / min(box[2:]), 2), host] += 1
    if not shapes:
        return None
    (shape, host), _ = shapes.most_common(1)[0]
    return None if any(abs(shape - s) < SHAPE_SLACK for s in (*SCREENS, host, 1.0)) else shape


def measure(row: dict, events: list[dict]) -> dict:
    """The stage, the looks, the presses answered and the defects of one walk.

    `row` is its verdict: `end`, `reason` and `signals` are read."""
    signals = row.get("signals") or {}
    pictures = [e["picture"] for e in events
                if e.get("event") == "shot" and (e.get("picture") or {}).get("hash")]
    drawn = [p["hash"] for p in pictures if (p.get("spread") or 0) >= FLAT]
    looks, answered = _looks(drawn), _answered(events)
    if row.get("reason") == "did-not-launch" or row.get("end") == "hung-at-launch" or not pictures:
        stage = 0
    elif not drawn:
        stage = 1
    elif not answered:
        stage = 2
    else:
        stage = 3 if looks < LOOKS else 4

    defects = []
    if row.get("end") == "process-gone" or "died" in signals:
        defects.append("died")
    if stall_longest(signals) >= HUNG_AFTER or \
            row.get("end") in ("no-progress", "timeout", "hung-at-launch"):
        defects.append("hung")
    defects += [g for g in GAP_SIGNALS if g in signals]
    aspect = odd_aspect(events)
    if aspect is not None:
        defects.append(ODD_ASPECT)
    return {"stage": stage, "looks": looks, "answered": answered, "defects": defects,
            "aspect": aspect}


# ---------------------------------------------------------------- the server

# What the bridge logs of the guest's network (`net:` in core/src/bridge): each
# request with its address, the status of each answer the guest asked for it,
# `failed -- DOMAIN CODE: ... (ADDRESS)` for an error handed to a delegate, and
# `DOMAIN CODE: ...` for one the guest asked its code or description. Many of
# them are no failure -- a request is only sent, `200` is an answer, the errors
# of Game Center, the store, location and files say nothing of a server -- so a
# failure is one of these codes, or a status of 400 and over.
_URL_CODES = {
    -1001: "timed out", -1003: "host not found", -1004: "cannot connect",
    -1005: "connection lost", -1006: "host not found", -1007: "redirected without end",
    -1008: "resource unavailable", -1010: "redirected nowhere", -1011: "bad answer",
    -1012: "authentication given up", -1013: "authentication required", -1014: "empty answer",
    -1015: "answer not understood", -1016: "answer not understood",
    -1017: "answer not understood",
    -1200: "no secure connection", -1201: "certificate out of date",
    -1202: "certificate not trusted", -1203: "certificate of an unknown root",
    -1204: "certificate not yet valid", -1205: "client certificate refused",
    -1206: "client certificate required",
}
# Left out on purpose, since no server is behind them: -999 (the guest
# cancelled), -1000 and -1002 (not an address), -1009 and -1018 to -1021 (this
# host is offline), -1022 (this host's transport security), -1100 and on (a
# file), and ASIHTTPRequest's 6, "Unable to create read stream", which is the
# bridge giving the guest no stream.
FAILURES = {
    "NSURLErrorDomain": _URL_CODES,
    "AFNetworkingErrorDomain": _URL_CODES,
    "com.alamofire.error.serialization.response": _URL_CODES,
    "kCFErrorDomainCFNetwork": {1: "host not found", 2: "host not found", **_URL_CODES},
    "ASIHTTPRequestErrorDomain": {1: "cannot connect", 2: "timed out"},
}
# The two whose requests go past NSURLConnection, so no line named their address.
_UNNAMED = ("kCFErrorDomainCFNetwork", "ASIHTTPRequestErrorDomain")

_NET = re.compile(r"ios32: net: ([^\n]+)")
_ERROR = re.compile(r"(?:failed -- )?([\w.]+) (-?\d+): ")
_STATUS = re.compile(r"([45]\d\d) https?://")
_ADDRESS = re.compile(r"https?://[^\s?#)]+")

# Services an app carries a library of beside what it does: advertising,
# statistics, crash reports, notices, score boards. Theirs are the first
# servers to have gone and many apps ask one, but an app does not wait for its
# advertisement: a failure here says nothing of why a screen stays, and taken
# for a reason it would hide the apps the emulator stopped.
SIDE_SERVICES = frozenset("""
    adcolony.com admob.com adtilt.com adwhirl.com adzcore.com applovin.com chartboost.com
    doubleclick.net faad.co googleadservices.com greystripe.com inmobi.com inner-active.mobi
    kiip.me leadboltapps.net mdotm.com mkhoj.com mobclix.com mojiva.com mopub.com mydas.mobi
    openx.com playhaven.com revmob.com tapjoy.com tapjoyads.com upsight-api.com w3i.com
    ad-brix.com amplitude.com appsflyer.com fiksu.com flurry.com gameanalytics.com
    google-analytics.com kontagent.net localytics.com mixpanel.com mobileapptracking.com
    pinchmedia.com scorecardresearch.com swrve.com cloud.unity3d.com stats.unity3d.com
    bugsense.com crashlytics.com crittercism.com hockeyapp.net testflightapp.com
    pushwoosh.com urbanairship.com
    openfeint.com plusplus.com scoreloop.com
""".split())
# ...and what a publisher calls its own, in the host's name or the path.
_SIDE_NAME = re.compile(r"[./_-](?:ads?\d*|analytics|beacons?|metrics|stats?|telemetry|tracking)"
                        r"(?![a-z])", re.I)


def _side(address: str) -> bool:
    """Whether an address is no server the app would wait for: a side service,
    this device itself, or a name no server ever had -- one ending in `.cpm`,
    which is how the address of an advertisement is found respelt so that it is
    not reached, and one with no dot in it."""
    try:
        host = urlsplit(address).hostname or ""
    except ValueError:
        return True
    if "." not in host or host.startswith("127.") or host.endswith(".cpm"):
        return True
    labels = host.split(".")
    return bool(_SIDE_NAME.search(address)) or \
        any(".".join(labels[i:]) in SIDE_SERVICES for i in range(len(labels) - 1))


def server_failures(log: str, most: int = 2) -> list[str]:
    """The first `most` failures of the app's own servers in a log, each as what
    happened, its code and the address without its query: `host not found
    (-1003): http://example.com/start`. One line to a host and a kind."""
    said: dict[tuple[str, str], str] = {}
    named = None    # the last address a line named, which an error without one is about
    for line in _NET.findall(log):
        addresses = _ADDRESS.findall(line)
        named = addresses[-1] if addresses else named
        status, error = _STATUS.match(line), _ERROR.match(line)
        address = named
        if status:
            what = f"HTTP {status[1]}"
        elif error and int(error[2]) in FAILURES.get(error[1], ()):
            what = f"{FAILURES[error[1]][int(error[2])]} ({error[2]})"
            if error[1] in _UNNAMED:
                address, what = None, f"{what[:-1]} of {error[1]})"
        else:
            continue
        if address and _side(address):
            continue
        host = address.split("/")[2] if address else ""
        said.setdefault((what, host), f"{what}: {address[:120]}" if address else what)
        if len(said) == most:
            break
    return list(said.values())


def judge(row: dict, events: list[dict], log: Callable[[], str]) -> dict:
    """measure(), with `held_by_server`: the failed requests of an app that
    stopped at its server, empty for any other. `log` is asked for the
    launcher's log only when the app may be one."""
    m = measure(row, events)
    stopped = 1 <= m["stage"] <= 3 and not [d for d in m["defects"] if d != ODD_ASPECT]
    return {**m, "held_by_server": server_failures(log()) if stopped else []}

#!/usr/bin/env python3
"""The Bonjour service type a GKSession advertises and browses for.

A game of iOS 4 to 6 finds the other phones of a game over the local network
with GameKit's GKSession, and GameKit makes the session's Bonjour service type
out of the session ID the game passes. Since iOS 14 a device lets an app use
only the types its Info.plist lists under NSBonjourServices, and a guest's
Bonjour is the launcher's: a type ios32/Info.plist (and ios32/Info-JIT.plist)
does not list is refused on a device, and the game finds nobody. This says
which type a session ID is, to be written there.

GameKit's rule, read in the iOS 27.3 simulator's GameKitServices
(-[GKSessionInternal initWithSessionID:displayName:session:sessionMode:]) and
measured there: a session ID of 1 to 14 UTF-8 bytes, each of them 0-9, a-z or
'-', and neither the first nor the last '-', is the type as it stands,
"_<id>._udp."; any other is fourteen characters of its HMAC-SHA1 under an
empty key, five bits each from the low bits of each byte up, written 0-9 and
then a-v. A nil or empty session ID is the app's bundle identifier first --
on a device the game's own, which is what to give here. The bridge's
ios32::gkSessionServiceType is the same rule, and tests/checks/local_network.py
holds both to what the simulator answered.

Usage: tools/gksession_type.py [--plist] [--] SESSIONID...

One line a session ID: the type as GameKit names it, a tab, and the ID.
--plist writes the type as NSBonjourServices lists one instead, with no dot
at the end, ready to be put in the plist. Everything but --plist and -- is a
session ID, so an ID may begin with '-'.
"""
from __future__ import annotations

import hashlib
import hmac
import sys

_PLAIN = set("0123456789abcdefghijklmnopqrstuvwxyz-")


def service_type(session_id: str) -> str:
    """The type GKSession advertises and browses for, "_..._udp."."""
    raw = session_id.encode("utf-8")
    if (1 <= len(raw) <= 14 and all(c in _PLAIN for c in session_id)
            and not session_id.startswith("-") and not session_id.endswith("-")):
        return f"_{session_id}._udp."
    digest = hmac.new(b"", raw, hashlib.sha1).digest()
    out = []
    i = shift = 0
    for _ in range(14):
        v = (digest[i] >> shift) & 0x1F
        if shift > 2:
            i += 1
            if shift == 3:
                shift = 0
            else:
                v += (digest[i] << (8 - shift)) & 0x1F
                shift -= 3
        else:
            shift += 5
        out.append(chr((ord("0") + v) if v < 10 else (ord("a") + v - 10)))
    return "_" + "".join(out) + "._udp."


def as_listed(service: str) -> str:
    """The type as NSBonjourServices spells it: no dot at the end."""
    return service.rstrip(".")


def main(argv: list[str]) -> int:
    plist = False
    ids: list[str] = []
    options = True
    for a in argv:
        if options and a == "--plist":
            plist = True
        elif options and a == "--":
            options = False
        else:
            ids.append(a)
    if not ids:
        print("usage: tools/gksession_type.py [--plist] [--] SESSIONID...", file=sys.stderr)
        return 2
    for sid in ids:
        if not sid:
            print("an empty session ID is the app's bundle identifier to GameKit: give that",
                  file=sys.stderr)
            return 2
        t = service_type(sid)
        print(as_listed(t) if plist else t, sid, sep="\t")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

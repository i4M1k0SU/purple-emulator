#!/usr/bin/env python3
"""The names the system's frameworks took after the apps this runs were built.

A class of an app's may have a method its framework gave the same name to years
later: -menu, -role, -maskView. Nobody called it on a device of its day but the
app. Today's UIKit does, and takes the answer for what it means by the name. The
core has to tell such a method from an override, and which version a name came
with is written nowhere but in the SDK's headers, as the availability the
compiler checks. So the build asks the compiler: clang writes every declaration
of a framework's headers with its availability (-extract-api), and this keeps
the instance methods and accessors that came with iOS 10 or later to a class
that is older than that.

    python3 tools/generate_taken_names.py --sdk iphoneos OUT

OUT is a C++ fragment, a row {class, selector, version} each, sorted, that
core/src/bridge/taken_names.cpp includes. It follows the SDK the build uses and
is no part of the tree. See docs/bridge.md, "A name the framework took since".
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

# Those whose classes an app derives from.
FRAMEWORKS = ("Foundation", "QuartzCore", "UIKit", "MapKit", "GLKit")
# An app this runs was linked with an SDK of iOS 10 at the latest.
FIRST = 10
# In iOS 10 the informal protocols of before were written down as real ones,
# CALayerDelegate among them: what a protocol says came with that version is an
# old name. Later ones were new.
FIRST_PROTOCOL = 11

_MEMBER = re.compile(r"c:objc\((cs|pl)\)(\w+)(?:\(ext\)\w+)?\((im|py)\)(.+)$")
_OF_A_CATEGORY = re.compile(r"c:objc\((cy)\)(\w+)@\w+\((im|py)\)(.+)$")
_KIND = re.compile(r"c:objc\((cs|pl)\)(\w+)$")


def headers(sdk: str, framework: str) -> list[str]:
    return sorted(map(str, Path(sdk, "System/Library/Frameworks", framework + ".framework", "Headers").rglob("*.h")))


def declarations(sdk: str, framework: str) -> dict:
    with tempfile.TemporaryDirectory() as where:
        out = Path(where, "api.json")
        subprocess.run(["xcrun", "clang", "-extract-api", f"--product-name={framework}", "-isysroot", sdk, "-target",
                        "arm64-apple-ios16.0", "-x", "objective-c-header", *headers(sdk, framework), "-o", str(out)],
                       check=True)
        return json.loads(out.read_bytes())


def introduced(symbol: dict) -> int:
    for one in symbol.get("availability", []):
        if one["domain"] == "ios" and "introduced" in one:
            return one["introduced"]["major"]
    return 0


def selectors(kind: str, name: str, symbol: dict) -> list[str]:
    """A method's selector, or a property's two."""
    if kind == "im":
        return [name]
    text = "".join(f["spelling"] for f in symbol["declarationFragments"])
    own = re.search(r"getter\s*=\s*(\w+)", text)
    out = [own[1] if own else name]
    if "readonly" not in text:
        out.append("set" + name[0].upper() + name[1:] + ":")
    return out


def taken(apis: list[dict]) -> list[tuple[str, str, int]]:
    above: dict[str, str] = {}
    adopts: dict[str, set[str]] = defaultdict(set)
    since: dict[str, int] = {}
    members: dict[str, dict[str, int]] = defaultdict(dict)
    classes = set()
    for api in apis:
        for symbol in api["symbols"]:
            precise = symbol["identifier"]["precise"]
            if kind := _KIND.match(precise):
                since[kind[2]] = introduced(symbol)
                if kind[1] == "cs":
                    classes.add(kind[2])
            if found := _MEMBER.match(precise) or _OF_A_CATEGORY.match(precise):
                for name in selectors(found[3], found[4], symbol):
                    members[found[2]][name] = min(introduced(symbol), members[found[2]].get(name, 99))
        for one in api["relationships"]:
            source, target = (one[end].rsplit(")", 1)[-1] for end in ("source", "target"))
            if one["kind"] == "inheritsFrom":
                above[source] = target
            elif one["kind"] == "conformsTo":
                adopts[source].add(target)

    def of(owner: str, seen: frozenset = frozenset()) -> dict[str, int]:
        """What a class or a protocol declares, its protocols' too, each with the version it came with."""
        said = {name: max(version, since.get(owner, 0)) for name, version in members[owner].items()}
        if owner not in classes:
            said = {name: version if version >= FIRST_PROTOCOL else 0 for name, version in said.items()}
        for protocol in adopts[owner] - seen:
            for name, version in of(protocol, seen | {owner}).items():
                said[name] = min(version, said.get(name, 99))
        return said

    rows = []
    for name in sorted(classes):
        if since.get(name, 0) >= FIRST:
            continue
        inherited: dict[str, int] = {}
        up = above.get(name)
        while up:
            for selector, version in of(up).items():
                inherited[selector] = min(version, inherited.get(selector, 99))
            up = above.get(up)
        rows += [(name, selector, version) for selector, version in of(name).items()
                 if version >= FIRST and inherited.get(selector, 99) >= version]
    # As strcmp has them, which is how the core looks one up.
    return sorted(rows, key=lambda row: (row[0].encode(), row[1].encode()))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sdk", default="iphoneos", help="whose headers: an SDK's name, or its path")
    parser.add_argument("out", type=Path)
    given = parser.parse_args()
    sdk = given.sdk
    if not Path(sdk).is_dir():
        sdk = subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"], check=True, capture_output=True,
                             text=True).stdout.strip()
    rows = taken([declarations(sdk, framework) for framework in FRAMEWORKS])
    if not rows:
        print("error: the SDK's headers say of no name when it came", file=sys.stderr)
        return 1
    given.out.parent.mkdir(parents=True, exist_ok=True)
    given.out.write_text("".join(f'{{"{name}", "{selector}", {version}}},\n' for name, selector, version in rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())

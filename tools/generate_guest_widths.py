#!/usr/bin/env python3
"""The guest's own type encoding of every framework method whose arguments or
return the message bridge would otherwise read at the wrong width, by class.

The bridge reads a method's type encoding from this side's runtime, where a
CGFloat and a double both say `d`, an NSInteger and a long long both say `q`,
and a struct of either says the same letters inside its braces. In the 32-bit
guest the first of each pair is four bytes and the second eight. Which one a
method means is written in the SDK's headers, and only there -- and it is not
a question of the selector alone: -[NSLayoutConstraint constant] is a CGFloat
and -[NSUnitConverterLinear constant] a double; +[UIView animateWithDuration:
delay:usingSpringWithDamping:initialSpringVelocity:options:animations:
completion:] takes two doubles and two CGFloats in one call.

tools/generate_double_selectors.py answered it with five lists of selector
names, one boolean each. This answers it the way the compiler that built the
guest did: the same umbrella headers are read twice, as the guest
(armv7-apple-ios10.0) and as this side (arm64-apple-ios13.0), and clang itself
is asked for each parameter's and each return's `@encode` on both targets. A
method's guest encoding is then exactly what a guest compiled against the SDK
would have in its own binary: `f` for a CGFloat, `d` for an NSTimeInterval,
`i` for an NSInteger, `q` for an int64_t or an NS_OPTIONS of uint64_t, `^q`
for a long long *, `{?=iiif}` for MKTileOverlayPath where this side has
`{?=qqqd}`. Nothing is inferred from a type's name, so a CGFloat under a name
of its own (docs/cgfloat-under-another-name.md) needs no special reading.

Only what the bridge would get wrong without it is emitted. Without a table
the bridge reads every `d` as a CGFloat, every `q`/`Q` as an NSInteger, a `^d`
and a `^q` as a pointer to one of those, and a struct's fields the same way
except that the `d` fields of a struct named in kCGFloatStructs are CGFloats
(encodings.mm's flattenStruct). A selector is emitted when any declaration of
it, in any class, category or protocol, has a guest encoding that reading
does not give; and then every declaration of that selector is, with the class
it is declared on, so that the bridge can tell the class that means a double
from the class that means a CGFloat. A protocol's declaration is emitted for
every class whose headers adopt the protocol, the class's own declaration
first. Each selector also has one entry with no class, the answer for a
receiver none of whose classes declare it: argument by argument, the
declarations' answer where they agree, and where they do not the protocols'
answer if the protocols that declare it agree, else the narrow one (see
own_answer).

Run it when the SDK moves; the output is checked in as a header, because the
build must not need an SDK parse:

    tools/generate_guest_widths.py -o core/include/ios32/guest_widths.h

It takes some minutes: two AST dumps of some seventy frameworks, streamed, and
two compiles of every type spelling the methods are written with.
"""

from __future__ import annotations

import argparse
import json
import pickle
import re
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# The headers generate_double_selectors.py reads, and the frameworks it did
# not: JavaScriptCore's JSValue numbers, WebKit's progress, EventKit's alarm
# offsets, Core Data's staleness interval, Multipeer Connectivity's
# invitation timeout, UserNotifications' trigger interval, and the rest of
# the frameworks a guest of the era could link. SpriteKit and SceneKit were
# read before only through GameKit; they are named now.
HEADERS = [
    "<Foundation/Foundation.h>",
    "<UIKit/UIKit.h>",
    "<CoreGraphics/CoreGraphics.h>",
    "<QuartzCore/QuartzCore.h>",
    "<AVFoundation/AVFoundation.h>",
    "<CoreMedia/CoreMedia.h>",
    "<CoreVideo/CoreVideo.h>",
    "<CoreLocation/CoreLocation.h>",
    "<MapKit/MapKit.h>",
    "<MediaPlayer/MediaPlayer.h>",
    "<GameKit/GameKit.h>",
    "<StoreKit/StoreKit.h>",
    "<MessageUI/MessageUI.h>",
    "<CoreText/CoreText.h>",
    "<CoreImage/CoreImage.h>",
    "<Security/Security.h>",
    "<SystemConfiguration/SystemConfiguration.h>",
    "<AudioToolbox/AudioToolbox.h>",
    "<OpenGLES/ES2/gl.h>",
    "<GLKit/GLKit.h>",
    "<CoreMotion/CoreMotion.h>",
    "<SpriteKit/SpriteKit.h>",
    "<SceneKit/SceneKit.h>",
    "<JavaScriptCore/JavaScriptCore.h>",
    "<WebKit/WebKit.h>",
    "<EventKit/EventKit.h>",
    "<CoreData/CoreData.h>",
    "<MultipeerConnectivity/MultipeerConnectivity.h>",
    "<UserNotifications/UserNotifications.h>",
    "<GameController/GameController.h>",
    "<Photos/Photos.h>",
    "<Accounts/Accounts.h>",
    "<Social/Social.h>",
    "<CoreBluetooth/CoreBluetooth.h>",
    "<PassKit/PassKit.h>",
    "<AVKit/AVKit.h>",
    "<ReplayKit/ReplayKit.h>",
    "<CloudKit/CloudKit.h>",
    "<CoreTelephony/CTCallCenter.h>",
    "<QuickLook/QuickLook.h>",
    "<AddressBookUI/AddressBookUI.h>",
    "<EventKitUI/EventKitUI.h>",
    "<SafariServices/SafariServices.h>",
    "<AdSupport/AdSupport.h>",
    "<iAd/iAd.h>",
    # ALAssetRepresentation's -size and the offset of -getBytes:fromOffset:
    # length:error: are long longs, which an asset browser of the era read.
    "<AssetsLibrary/AssetsLibrary.h>",
    # And the others iOS 10 had on a 32-bit device: LAContext's seconds, a
    # quantity of HealthKit's, GameplayKit's time between two updates.
    "<LocalAuthentication/LocalAuthentication.h>",
    "<HealthKit/HealthKit.h>",
    "<HealthKitUI/HealthKitUI.h>",
    "<HomeKit/HomeKit.h>",
    "<GameplayKit/GameplayKit.h>",
    "<Contacts/Contacts.h>",
    "<ContactsUI/ContactsUI.h>",
    "<CoreAudioKit/CoreAudioKit.h>",
    "<CoreSpotlight/CoreSpotlight.h>",
    "<ExternalAccessory/ExternalAccessory.h>",
    "<Intents/Intents.h>",
    "<IntentsUI/IntentsUI.h>",
    "<CallKit/CallKit.h>",
    "<PushKit/PushKit.h>",
    "<Messages/Messages.h>",
    "<NetworkExtension/NetworkExtension.h>",
    "<NotificationCenter/NotificationCenter.h>",
    "<PhotosUI/PhotosUI.h>",
    "<Speech/Speech.h>",
    "<UserNotificationsUI/UserNotificationsUI.h>",
    "<VideoSubscriberAccount/VideoSubscriberAccount.h>",
    "<WatchConnectivity/WatchConnectivity.h>",
]

TARGET_GUEST = "armv7-apple-ios10.0"
TARGET_HOST = "arm64-apple-ios13.0"

# What the bridge reads a struct's `d` fields as CGFloats by: the generated
# names and the five it adds by hand (encodings.mm's isCGFloatStruct). The
# reading without a table is the bridge's, so the names are the bridge's.
CGFLOAT_STRUCTS_EXTRA = {"CGRect", "_CGRect", "_CGPoint", "_CGSize", "CGFloat"}

QUALIFIERS = "rnNoORV"


def sdk_path(sdk: str) -> str:
    return subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"],
                          capture_output=True, text=True, check=True).stdout.strip()


# ---------------------------------------------------------------- the parse

class Parse:
    """The Objective-C declarations of one target's parse."""

    def __init__(self) -> None:
        # (owner, meta, selector) -> (return spelling, [parameter spellings],
        # the desugared spellings of the same), owner the class a method is
        # declared on (an interface's or a category's) or "<Protocol>".
        self.methods: dict[tuple[str, bool, str], tuple] = {}
        # class -> protocols its interface and categories name
        self.adopts: dict[str, set[str]] = defaultdict(set)
        # protocol -> the protocols it inherits
        self.inherits: dict[str, set[str]] = defaultdict(set)
        self.supers: dict[str, str] = {}


def _type(node: dict) -> tuple[str, str]:
    t = node or {}
    q = t.get("qualType", "")
    return q, t.get("desugaredQualType", q)


def _take_container(node: dict, out: Parse) -> None:
    kind = node.get("kind")
    if kind == "ObjCInterfaceDecl":
        owner = node.get("name", "")
        if node.get("super"):
            out.supers[owner] = node["super"].get("name", "")
        for p in node.get("protocols", []) or []:
            out.adopts[owner].add(p.get("name", ""))
    elif kind == "ObjCCategoryDecl":
        owner = (node.get("interface") or {}).get("name", "")
        for p in node.get("protocols", []) or []:
            out.adopts[owner].add(p.get("name", ""))
    elif kind == "ObjCProtocolDecl":
        name = node.get("name", "")
        owner = f"<{name}>"
        for p in node.get("protocols", []) or []:
            out.inherits[name].add(p.get("name", ""))
    else:
        return
    if not owner or owner == "<>":
        return
    for m in node.get("inner", []) or []:
        if m.get("kind") != "ObjCMethodDecl" or not m.get("name"):
            continue
        params = [c for c in m.get("inner", []) or [] if c.get("kind") == "ParmVarDecl"]
        # A variadic method's encoding says nothing of what follows its last
        # named argument, and the bridge answers those by name.
        if m.get("variadic"):
            continue
        ret = _type(m.get("returnType"))
        args = [_type(p.get("type")) for p in params]
        key = (owner, not m.get("instance", True), m["name"])
        # The first declaration stands: an interface comes before the class
        # extensions and categories that may repeat a method of it.
        out.methods.setdefault(key, (ret, args))


def _top_level_objc(stream):
    """The translation unit's Objective-C containers, one at a time.

    clang pretty-prints the dump, four spaces in for each top-level node, so a
    node is the lines between "    {" and "    }": no character-by-character
    scan of a document that is gigabytes long, and no node that is not an
    interface, a category or a protocol is parsed at all.
    """
    lines: list[str] = []
    collecting = False
    wanted = False
    for line in stream:
        if not collecting:
            if line == "    {\n":
                collecting, wanted, lines = True, None, [line]
            continue
        if wanted is None and line.startswith('      "kind": '):
            wanted = line.strip().rstrip(",") in (
                '"kind": "ObjCInterfaceDecl"', '"kind": "ObjCCategoryDecl"',
                '"kind": "ObjCProtocolDecl"')
        if wanted is not False:
            lines.append(line)
        if line in ("    }\n", "    },\n"):
            collecting = False
            if wanted:
                text = "".join(lines).rstrip().rstrip(",")
                yield json.loads(text)
            lines = []


def parse_target(sdk: str, target: str, source: Path) -> Parse:
    out = Parse()
    cmd = ["xcrun", "--sdk", sdk, "clang", "-fsyntax-only", "-Xclang", "-ast-dump=json",
           "-target", target, "-isysroot", sdk_path(sdk), "-w", str(source)]
    print(f"  {target}: parsing", file=sys.stderr)
    with tempfile.TemporaryFile("w+") as err:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=err, text=True,
                                bufsize=1 << 20)
        try:
            for node in _top_level_objc(proc.stdout):
                _take_container(node, out)
        finally:
            proc.stdout.close()
            proc.wait()
        # A header that does not parse for one target is a table missing what
        # it declares, so it ends the run rather than a quiet table.
        if proc.returncode != 0:
            err.seek(0)
            raise SystemExit(f"{target}: clang's AST dump failed ({proc.returncode}):\n"
                             f"{err.read()[:2000]}")
    print(f"  {target}: {len(out.methods)} methods", file=sys.stderr)
    return out


# ------------------------------------------------------------ the encodings

def _spelling(written: str) -> str:
    """A written type as something @encode takes outside a method:
    `instancetype` is only a return type's word."""
    return re.sub(r"\binstancetype\b", "id", written)


def encode_all(sdk: str, target: str, headers_src: str,
               spellings: dict[str, str], tmp: Path) -> dict[str, str]:
    """Each type spelling's `@encode` on this target, by clang.

    `spellings` maps a written spelling to its desugared one, which is tried
    where the written one is not a type outside its declaration -- a
    collection's `ObjectType` is the commonest. What neither compiles as is
    answered "" and its method is left out.
    """
    order = sorted(spellings)
    use = {s: _spelling(s) for s in order}
    failed: set[str] = set()
    src = tmp / f"enc_{target}.m"
    for _round in range(4):
        live = [s for s in order if s not in failed]
        # headers_src ends in a newline, so the first spelling is on the line
        # after its last.
        first = headers_src.count("\n") + 1
        src.write_text(headers_src + "".join(f"char ios32_e{k}[] = @encode({use[s]});\n"
                                             for k, s in enumerate(live)))
        r = subprocess.run(["xcrun", "--sdk", sdk, "clang", "-fsyntax-only", "-ferror-limit=0",
                            "-w", "-target", target, "-isysroot", sdk_path(sdk), str(src)],
                           capture_output=True, text=True)
        bad_lines = {int(m.group(1)) for m in
                     re.finditer(rf"{re.escape(str(src))}:(\d+):\d+: error", r.stderr)}
        if not bad_lines:
            break
        for line in bad_lines:
            k = line - first
            if 0 <= k < len(live):
                s = live[k]
                desugared = _spelling(spellings[s])
                if use[s] != desugared:
                    use[s] = desugared
                else:
                    failed.add(s)
    else:
        raise SystemExit(f"{target}: the type spellings still do not compile")
    live = [s for s in order if s not in failed]
    asm = subprocess.run(["xcrun", "--sdk", sdk, "clang", "-S", "-o", "-", "-w", "-target",
                          target, "-isysroot", sdk_path(sdk), str(src)],
                         capture_output=True, text=True)
    if asm.returncode != 0:
        raise SystemExit(f"{target}: {asm.stderr[:400]}")
    found = dict(re.findall(r"^_ios32_e(\d+):\s*\n\s*\.asciz\s+\"(.*)\"$", asm.stdout, re.M))
    # An empty encoding -- a vector's -- is a byte of zeros, which the
    # assembler is told as a zerofill and not as a string.
    for k in re.findall(r"^\.zerofill __DATA,__\w+,_ios32_e(\d+),1,\d+$", asm.stdout, re.M):
        found.setdefault(k, "")
    # Every spelling that compiled is read back, or the run ends: one the
    # pattern missed would leave its methods out without a word.
    missing = [s for k, s in enumerate(live) if str(k) not in found]
    if missing or len(found) != len(live):
        raise SystemExit(f"{target}: {len(missing)} encodings not read back out of the "
                         f"assembly, the first: {missing[:3]}")
    out = {s: "" for s in order}
    for k, s in enumerate(live):
        out[s] = found[str(k)]
    print(f"  {target}: {len(live)} of {len(order)} type spellings encoded", file=sys.stderr)
    return out


# ------------------------------------------------- reading an encoding

def skip_type(enc: str, i: int) -> int:
    """Where the type that starts at `i` ends: qualifiers, a pointer's target,
    an aggregate's body and the frame offset after it included."""
    while i < len(enc) and enc[i] in QUALIFIERS:
        i += 1
    if i >= len(enc):
        return i
    c = enc[i]
    if c == "^":
        i += 1
        if i < len(enc) and enc[i] == "?":
            i += 1
        else:
            i = skip_type(enc, i)
            return i
    elif c == "@":
        i += 1
        if i < len(enc) and enc[i] == "?":
            i += 1
        elif i < len(enc) and enc[i] == '"':
            i = enc.index('"', i + 1) + 1
    elif c in "{([":
        depth = 0
        while i < len(enc):
            if enc[i] in "{([":
                depth += 1
            elif enc[i] in "})]":
                depth -= 1
                if depth == 0:
                    i += 1
                    break
            i += 1
    elif c == "b":
        i += 1
        while i < len(enc) and enc[i].isdigit():
            i += 1
        return i
    else:
        i += 1
    while i < len(enc) and enc[i].isdigit():
        i += 1
    return i


def types_of(enc: str) -> list[str]:
    out, i = [], 0
    while i < len(enc):
        j = skip_type(enc, i)
        if j <= i:
            break
        out.append(re.sub(r"\d+$", "", enc[i:j]) if enc[i] not in "{([" else enc[i:j])
        i = j
    return out


def strip_qualifiers(t: str) -> str:
    return t.lstrip(QUALIFIERS)


class Flat:
    """An aggregate encoding as the sizes of its scalars, in the order
    encodings.mm's flattenStruct lists them; None where it would refuse."""

    @staticmethod
    def guest(enc: str) -> list[int] | None:
        """The guest's own encoding read with the guest's widths."""
        sizes = {"c": 1, "C": 1, "B": 1, "s": 2, "S": 2, "i": 4, "I": 4, "l": 4, "L": 4,
                 "f": 4, "q": 8, "Q": 8, "d": 8, "D": 8, "@": 4, "#": 4, "*": 4, ":": 4}
        return Flat._walk(enc, lambda k, cg: sizes.get(k))

    @staticmethod
    def default(enc: str, cgfloat_structs: set[str]) -> list[int] | None:
        """This side's encoding read the bridge's way with no table: `q`/`Q`
        four bytes, `d` four inside a struct named as all CGFloat, eight
        elsewhere."""
        sizes = {"c": 1, "C": 1, "B": 1, "s": 2, "S": 2, "i": 4, "I": 4, "f": 4,
                 "q": 4, "Q": 4, "l": 4, "L": 4, "D": 8, "@": 4, "#": 4, "*": 4, ":": 4}

        def size(k: str, cg: bool) -> int | None:
            if k == "d":
                return 4 if cg else 8
            return sizes.get(k)
        return Flat._walk(enc, size, cgfloat_structs)

    @staticmethod
    def _walk(enc: str, size, cgfloat_structs: set[str] | None = None) -> list[int] | None:
        out: list[int] = []
        pos = [0]

        def member(cg: bool) -> bool:
            i = pos[0]
            if i >= len(enc):
                return False
            c = enc[i]
            if c in "{(":
                return aggregate(cg)
            if c == "[":
                pos[0] += 1
                n = 0
                while pos[0] < len(enc) and enc[pos[0]].isdigit():
                    n = n * 10 + int(enc[pos[0]])
                    pos[0] += 1
                mark = len(out)
                if not member(cg):
                    return False
                elem = out[mark:]
                del out[mark:]
                if pos[0] >= len(enc) or enc[pos[0]] != "]":
                    return False
                pos[0] += 1
                out.extend(elem * n)
                return True
            if c == "b":
                return False  # bitfields: left to the bridge's own reading
            if c == "^":
                pos[0] = skip_type(enc, i)
                out.append(4)
                return True
            s = size(c, cg)
            if s is None:
                return False
            out.append(s)
            pos[0] += 1
            return True

        def aggregate(cg: bool) -> bool:
            i = pos[0]
            if enc[i] == "(":
                return False  # unions: likewise
            j = i + 1
            while j < len(enc) and enc[j] not in "=}":
                j += 1
            name = enc[i + 1:j]
            if j >= len(enc) or enc[j] == "}":
                pos[0] = j + 1
                return True
            inner_cg = cg or (cgfloat_structs is not None and name in cgfloat_structs)
            pos[0] = j + 1
            # CMTime's shape, which the bridge reads as int64_t's whatever
            # its name: see flattenStruct.
            if cgfloat_structs is not None and name in ("?", "CMTime") and \
                    enc.startswith("qiIq}", pos[0]):
                out.extend([8, 4, 4, 8])
                pos[0] += 5
                return True
            while pos[0] < len(enc) and enc[pos[0]] != "}":
                if not member(inner_cg):
                    return False
            pos[0] += 1
            return True

        if not member(False):
            return None
        return out


# ------------------------------------------------ comparing the two sides

WIDE_DOUBLE, WIDE_LL, PTR_DOUBLE, PTR_LL, STRUCT = "D", "Q", "P", "L", "S"


def position_reading(host: str, guest: str, cgfloat_structs: set[str]) -> str:
    """What one position needs that the bridge's reading without a table does
    not give it: "" for nothing, else one of the kinds above."""
    h, g = strip_qualifiers(host), strip_qualifiers(guest)
    if h == "d":
        return WIDE_DOUBLE if g == "d" else ""
    if h in ("q", "Q"):
        return WIDE_LL if g in ("q", "Q") else ""
    if h in ("^d",):
        return PTR_DOUBLE if g == "^d" else ""
    if h in ("^q", "^Q"):
        return PTR_LL if g in ("^q", "^Q") else ""
    agg_h = h[1:] if h.startswith("^") else h
    agg_g = g[1:] if g.startswith("^") else g
    if agg_h[:1] == "{" and agg_g[:1] == "{":
        default = Flat.default(agg_h, cgfloat_structs)
        truth = Flat.guest(agg_g)
        if default is not None and truth is not None and default != truth:
            return STRUCT
    return ""


def compatible(host: list[str], guest: list[str]) -> bool:
    """Whether a guest encoding pairs with this side's position by position:
    the bridge does the same before it uses an entry."""
    if len(host) != len(guest):
        return False
    for h, g in zip(host, guest):
        h, g = strip_qualifiers(h), strip_qualifiers(g)
        if h == "d" and g not in ("d", "f"):
            return False
        if h in ("q", "Q") and g not in ("q", "Q", "i", "I", "l", "L"):
            return False
    return True


def wide_rank(host: str, guest: str) -> int:
    """Whether a declaration's answer for one position is the wide one: a
    real double or long long, or a pointer to one."""
    h, g = strip_qualifiers(host), strip_qualifiers(guest)
    if (h, g) in (("d", "d"), ("q", "q"), ("Q", "Q"), ("q", "Q"), ("Q", "q"),
                  ("^d", "^d"), ("^q", "^q"), ("^Q", "^Q")):
        return 1
    return 0


def width_kind(host: str, guest: str) -> str:
    """A position's answer reduced to what decides it, for comparing two
    declarations."""
    h, g = strip_qualifiers(host), strip_qualifiers(guest)
    if h in ("d", "q", "Q", "^d", "^q", "^Q"):
        return f"{h}:{g}"
    if h.lstrip("^")[:1] == "{":
        return f"{h}:{g}"
    return ""


def own_answer(owners: list[str], hosts: list[str], guests: list[str],
               cgfloat_structs: set[str]) -> int:
    """Which declaration a selector's own entry takes one position from: the
    entry a receiver gets when none of its classes declares the selector.

    Where the declarations agree, any of them. Where they do not, the
    protocols' answer, if the protocols that declare the selector agree on
    one: a receiver no header names is most often a framework's private class
    standing behind a protocol -- UIKit's transition context answers
    -percentComplete as UIViewControllerTransitionCoordinatorContext declares
    it, a CGFloat, where GKAchievement's is a double. Else the narrow one, the
    CGFloat or the NSInteger, of the commonest letter on this side, and of two
    as common the one declared both ways -- EKRecurrenceRule's -frequency, an
    NSInteger, says nothing of whether a `d` is a CGFloat's: the
    private classes found answering such a selector are CGFloat's --
    SpriteKit's PKPhysicsWorld -speed and PKPhysicsJointDistance -frequency,
    which descend from none of the SK classes that declare them. The wide one,
    which the selector lists answered for every argument at once, reads a
    float's word and the next as a double.
    """
    kinds = [width_kind(h, g) for h, g in zip(hosts, guests)]
    asked = [k for k, kind in enumerate(kinds) if kind]
    if len({kinds[k] for k in asked}) <= 1:
        return asked[0] if asked else 0
    protocols = [k for k in asked if owners[k].startswith("<")]
    if protocols and len({kinds[k] for k in protocols}) == 1:
        return protocols[0]
    narrow = [k for k in asked if not wide_rank(hosts[k], guests[k])]
    if not narrow:
        return asked[0]
    wide = {strip_qualifiers(hosts[k]) for k in asked if wide_rank(hosts[k], guests[k])}
    letters = [strip_qualifiers(hosts[k]) for k in narrow]
    commonest = max(letters, key=lambda letter: (letters.count(letter), letter in wide))
    of_it = [k for k in narrow if strip_qualifiers(hosts[k]) == commonest]
    # A struct's narrow answer is the reading without a table, where one has it.
    as_read = [k for k in of_it
               if not position_reading(hosts[k], guests[k], cgfloat_structs)]
    return (as_read or of_it)[0]


# ------------------------------------------------------------------- main

def cgfloat_structs_of_bridge() -> set[str]:
    hdr = (ROOT / "core/include/ios32/double_selectors.h").read_text()
    at = hdr.index("kCGFloatStructs[] = {")
    names = set(re.findall(r'"([^"]+)"', hdr[at:hdr.index("};", at)]))
    return names | CGFLOAT_STRUCTS_EXTRA


def build(sdk: str, parsed: Path | None = None) -> tuple[list[tuple], dict, dict]:
    cg_structs = cgfloat_structs_of_bridge()
    headers_src = "".join(f"#import {h}\n" for h in HEADERS)
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        src = tmp / "headers.m"
        src.write_text(headers_src)
        if parsed and parsed.exists():
            parses = pickle.loads(parsed.read_bytes())
        else:
            parses = {t: parse_target(sdk, t, src) for t in (TARGET_GUEST, TARGET_HOST)}
            if parsed:
                parsed.write_bytes(pickle.dumps(parses))
        encs = {}
        for t, p in parses.items():
            spellings: dict[str, str] = {}
            for ret, args in p.methods.values():
                for w, d in [ret, *args]:
                    spellings.setdefault(w, d)
            encs[t] = encode_all(sdk, t, headers_src, spellings, tmp)

    guest, host = parses[TARGET_GUEST], parses[TARGET_HOST]
    stats = defaultdict(int)

    def method_enc(t: str, decl: tuple) -> str | None:
        (ret, _), args = decl[0], decl[1]
        parts = [encs[t].get(ret, "")]
        parts += ["@", ":"]
        parts += [encs[t].get(w, "") for w, _ in args]
        if any(not p or re.search(r"\[\d+\]", p) for p in parts):
            return None  # a type clang does not encode, or a vector's
        return "".join(parts)

    # Every method both parses declare, with both encodings.
    decls: dict[tuple[str, bool, str], tuple[str, str]] = {}
    for key in sorted(set(guest.methods) & set(host.methods)):
        g = method_enc(TARGET_GUEST, guest.methods[key])
        h = method_enc(TARGET_HOST, host.methods[key])
        if g is None or h is None:
            stats["not encodable"] += 1
            continue
        if not compatible(types_of(h), types_of(g)):
            stats["not paired"] += 1
            continue
        decls[key] = (h, g)
    stats["declared on one side only"] = len(set(guest.methods) ^ set(host.methods))

    # Which selectors the reading without a table gets wrong anywhere.
    needs: set[str] = set()
    kinds = defaultdict(int)
    for (owner, meta, sel), (h, g) in decls.items():
        for hp, gp in zip(types_of(h), types_of(g)):
            k = position_reading(hp, gp, cg_structs)
            if k:
                needs.add(sel)
                kinds[k] += 1

    # The classes each protocol is adopted by, through categories and
    # inherited protocols.
    def closure(names: set[str]) -> set[str]:
        out, todo = set(), list(names)
        while todo:
            n = todo.pop()
            if n in out:
                continue
            out.add(n)
            todo.extend(guest.inherits.get(n, ()))
        return out
    adopters: dict[str, set[str]] = defaultdict(set)
    for cls, protos in guest.adopts.items():
        for p in closure(protos):
            adopters[p].add(cls)

    entries: dict[tuple[str, bool, str], tuple[str, str]] = {}
    for (owner, meta, sel), hg in decls.items():
        if sel not in needs or owner.startswith("<"):
            continue
        entries[(owner, meta, sel)] = hg
    for (owner, meta, sel), hg in decls.items():
        if sel not in needs or not owner.startswith("<"):
            continue
        for cls in sorted(adopters.get(owner[1:-1], ())):
            entries.setdefault((cls, meta, sel), hg)

    # One entry with no class for each selector, argument by argument.
    by_sel: dict[str, list[tuple[str, str, str]]] = defaultdict(list)
    for (owner, meta, sel), (h, g) in sorted(decls.items()):
        if sel in needs:
            by_sel[sel].append((owner, h, g))
    collisions: dict[str, list[str]] = {}
    own: dict[str, tuple[str, str]] = {}
    for sel, ohgs in by_sel.items():
        owners = [o for o, _, _ in ohgs]
        hosts = [types_of(h) for _, h, _ in ohgs]
        guests = [types_of(g) for _, _, g in ohgs]
        n = len(hosts[0])
        if any(len(x) != n for x in hosts + guests):
            continue
        h_out, g_out = [], []
        differing = []
        for pos in range(n):
            pick = own_answer(owners, [h[pos] for h in hosts], [g[pos] for g in guests],
                              cg_structs)
            h_out.append(hosts[pick][pos])
            g_out.append(guests[pick][pos])
            seen = {width_kind(h[pos], g[pos]) for h, g in zip(hosts, guests)}
            seen.discard("")
            if len(seen) > 1:
                differing.append(pos)
        own[sel] = ("".join(h_out), "".join(g_out))
        if differing:
            names = []
            for (owner, meta, s), (h, g) in sorted(decls.items()):
                if s == sel:
                    names.append(f"{'+' if meta else '-'}[{owner.strip('<>')} "
                                 f"{'(protocol) ' if owner.startswith('<') else ''}{g}]")
            collisions[sel] = names
    stats["selectors"] = len(needs)
    stats["entries by class"] = len(entries)
    for k, v in kinds.items():
        stats[f"positions {k}"] = v
    rows = [(sel, cls, meta, h, g) for (cls, meta, sel), (h, g) in entries.items()]
    rows += [(sel, "", False, h, g) for sel, (h, g) in own.items()]
    rows.sort(key=lambda r: (r[0], r[1], r[2]))
    return rows, collisions, stats


def emit(rows: list[tuple], collisions: dict[str, list[str]], sdk_name: str) -> str:
    lines = [
        "// Generated by tools/generate_guest_widths.py. Do not edit.",
        "//",
        "// The guest's own type encoding of every framework method whose `d`, `q`,",
        "// `^d`, `^q` or struct this side's encoding cannot say the width of, by the",
        "// class that declares it: clang's @encode of each parameter and the return",
        "// for armv7-apple-ios10.0 and for arm64-apple-ios13.0, from the umbrella",
        f"// headers of {sdk_name}. A selector is here when any declaration of it is",
        "// not what the bridge reads without a table -- every `d` a CGFloat, every",
        "// `q` an NSInteger, a pointer to either the same, a struct's fields by its",
        "// name -- and then with every class that declares it, a protocol's",
        "// declaration under each class that adopts the protocol. The entry with no",
        "// class is the selector's own answer, for a receiver none of whose classes",
        "// declare it: each position the declarations' answer where they agree;",
        "// where they do not, the protocols' where those agree, else the narrow one.",
        "// `host` and `guest` are whole method encodings without frame offsets, the",
        "// return first, then self and _cmd.",
        "//",
        f"// {len(collisions)} selectors are declared at one width in one class and",
        "// another in another; the guest encodings of each declaration:",
        "//",
    ]
    for sel in sorted(collisions):
        lines.append(f"//   {sel}")
        for n in collisions[sel]:
            lines.append(f"//     {n}")
    lines += [
        "#pragma once",
        "",
        "namespace ios32 {",
        "",
        "struct GuestWidths {",
        "    const char* selector;",
        "    // The class the selector is declared on, a category's class for a",
        "    // category's method; empty for the selector's own answer.",
        "    const char* cls;",
        "    // A class method.",
        "    bool meta;",
        "    const char* host;",
        "    const char* guest;",
        "};",
        "",
        "// Sorted by selector, then class.",
        "inline constexpr GuestWidths kGuestWidths[] = {",
    ]
    for sel, cls, meta, h, g in rows:
        lines.append(f'    {{"{sel}", "{cls}", {"true" if meta else "false"}, '
                     f'"{h}", "{g}"}},')
    lines += ["};", "", "}  // namespace ios32", ""]
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("--sdk", default="iphoneos")
    # Where the two parses are kept, to be read again instead of made: they
    # are most of the run, and only the SDK changes them.
    ap.add_argument("--parsed", type=Path)
    args = ap.parse_args()
    rows, collisions, stats = build(args.sdk, args.parsed)
    sdk_name = Path(sdk_path(args.sdk)).name
    Path(args.output).write_text(emit(rows, collisions, sdk_name))
    for k in sorted(stats):
        print(f"  {k}: {stats[k]}", file=sys.stderr)
    print(f"{stats['selectors']} selectors, {stats['entries by class']} entries by class, "
          f"{len(collisions)} selectors declared at two widths -> {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

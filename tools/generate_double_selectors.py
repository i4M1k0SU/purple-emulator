#!/usr/bin/env python3
"""Every framework selector that really takes or returns a `double`, or a
`long long`, or takes a pointer to a real `double`, and every struct whose
`double` fields are really CGFloat.

The ambiguity this resolves is the whole reason the file exists. On a 64-bit
host CGFloat *is* double, so both spell `d` in a method's type encoding -- and
the encoding is all the runtime can be asked for. On the 32-bit guest they are
different widths: CGFloat is a float in one core register, a double is a pair.
Marshalling one as the other leaves every argument after it a register out of
place, and the guest reading half a number.

`q`/`Q` is the same ambiguity in the integers. NSInteger is `long` on a 64-bit
host, so it encodes as `q` beside a genuine `long long` -- and on the guest the
first is one register and the second a pair. That one is the reading the
runtime cannot do either, and getting it wrong on a return leaves the guest
with the low half of a number and whatever r1 last held for the high one.

The same ambiguity again, one level down: a struct's `d` fields are CGFloat in
the geometry types and a genuine double in CLLocationCoordinate2D, and the
encoding writes both the same way. A struct is listed when it has at least one
CGFloat field and no real-double field -- and the scan reports any struct that
mixes the two, because a name is not enough to describe one and none exists
today.

And once more behind a pointer. `^d` is a `CGFloat *` -- -getRed:green:blue:
alpha:, four floats in the guest -- and it is a `double *` -- -[NSScanner
scanDouble:], NSCalendar's `NSTimeInterval *` -- whose eight bytes are the
guest's too. Read as the first, the second has a float's four bytes written
into the low half of the guest's double and its high half left as it was: a
tempo of 150 read by -scanDouble: came back as 5.56e-315. So the selectors
with a pointer to a real double are listed with which of their arguments it
is, and a `^d` anywhere else is still a CGFloat's.

The headers still know the difference, because they were written with the names
rather than with the widths. So the answer is taken from clang's AST of the
same umbrella headers generate_bridges.py parses: a parameter counts as a real
double when its canonical type is `double` and no part of how it was written
says CGFloat, and as a real long long when its canonical type is `long long` --
which is what NSInteger, NSUInteger and CFIndex are precisely not, since those
desugar to `long`.

"No part of how it was written" is more than the outermost name, and reading
only that name is what this got wrong until UIWindow found it out. A type can
be a CGFloat under a name of its own -- `typedef CGFloat UIWindowLevel` -- and
then the spelling clang reports for -setWindowLevel: is `UIWindowLevel`, which
desugars to `double` and says nothing about CGFloat. The AST gives the two ends
of the chain and never the hops between them, so the hops are recovered by
walking the TypedefDecls first and closing the set of names that reach CGFloat;
a written type counts as CGFloat when the name it reduces to is in that set.
Seven other names are in it today: UIWindowLevel, UIFontWeight, UIFontWidth,
MKZoomScale, UIScrollViewDecelerationRate, its collection-layout twin, and
CGPDFReal. The thirteen selectors that moved are in
docs/cgfloat-under-another-name.md, with what each of them cost.

A pointer is read the same way, from the other end. clang desugars only the
outermost sugar of a type, and a pointer is not sugar: `NSTimeInterval *` is
reported as itself, with no `double` anywhere in it. So the name the pointer
points at is followed through the same typedefs, to `double` or not, and a
name that reaches CGFloat on the way is CGFloat's.

Run it when the SDK moves; the output is checked in as a header, because the
build must not need an SDK parse and the list only changes when Apple's does.

    tools/generate_double_selectors.py -o core/include/ios32/double_selectors.h
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path

# The same set generate_bridges.py parses, minus the pure C libraries: only
# Objective-C methods are at stake here.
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
    # GLKViewController's four clocks -- timeSinceLastUpdate and its three
    # neighbours -- are NSTimeInterval and were narrowed as CGFloat for want of
    # this: a guest's whole frame step read as 1e-307 and nothing moved.
    "<GLKit/GLKit.h>",
    # The update intervals, CMAttitude's angles and CMLogItem's timestamp.
    "<CoreMotion/CoreMotion.h>",
]


# What a written type can carry around the one name that matters. A parameter
# is spelled plainly, but a struct field can be `const CGFloat` and the answer
# must not turn on that.
QUALIFIERS = {"const", "volatile", "restrict",
              "_Nullable", "_Nonnull", "_Null_unspecified"}


def base_name(written: str) -> str:
    """The single type name a written spelling reduces to, or "" if it is not
    one. `unsigned long long` is three words and no name; `const CGFloat` is
    CGFloat with a qualifier in front of it."""
    names = [w for w in written.split() if w not in QUALIFIERS]
    return names[0] if len(names) == 1 else ""


def collect_typedefs(node: dict, out: dict[str, str]) -> None:
    """Every typedef in the translation unit, mapped to the name it was written
    with. That written name is the hop clang's AST JSON does not otherwise
    report: a *use* of a typedef carries the outermost spelling and the
    canonical type, and nothing in between."""
    if node.get("kind") == "TypedefDecl" and node.get("name"):
        type_node = node.get("type", {}) or {}
        out[node["name"]] = base_name(type_node.get("qualType", ""))
    for child in node.get("inner", []) or []:
        collect_typedefs(child, out)


def names_written_as(typedefs: dict[str, str], seeds: set[str]) -> set[str]:
    """The seeds, plus every typedef that reaches one of them by name.

    `typedef CGFloat UIWindowLevel` is the chain that was found the hard way:
    -setWindowLevel: is written UIWindowLevel, which desugars to `double` and
    mentions CGFloat nowhere, so it was read as a real double and a guest
    raising a window at UIWindowLevelAlert had its four bytes taken as the low
    half of eight. 2000.0f read that way is 5.7175e-315, a denormal that sorts
    among the level-0 windows rather than over them.

    Closed rather than taken one hop deep, because a typedef of a typedef of
    CGFloat is the same four bytes and nothing stops the SDK from writing one.
    A spelling that is not a plain name -- `CGFloat *`, `unsigned long long` --
    reduces to nothing and joins no set, which is what a pointer or a builtin
    should do here.
    """
    names = set(seeds)
    growing = True
    while growing:
        growing = False
        for name, written_as in typedefs.items():
            if name not in names and written_as in names:
                names.add(name)
                growing = True
    return names


def is_cgfloat(written: str, cgfloats: set[str]) -> bool:
    """Whether a written spelling means CGFloat, by any of its names."""
    # The substring test stays underneath the name lookup rather than being
    # replaced by it: a spelling clang decorates into something that is no
    # longer a single word -- an attribute, a macro that survived -- reduces to
    # no name at all, and mentioning CGFloat is still an answer.
    return base_name(written) in cgfloats or "CGFloat" in written


def is_real_double(type_node: dict, cgfloats: set[str]) -> bool:
    """Whether this type is a double the guest also passes as eight bytes."""
    if not isinstance(type_node, dict):
        return False
    written = type_node.get("qualType", "")
    desugared = type_node.get("desugaredQualType", written)
    if desugared.strip() != "double":
        return False
    # CGFloat is the whole ambiguity: written as itself, or reached through a
    # typedef of it under any name. Anything that is one is four bytes in the
    # guest and is left to the float path.
    return not is_cgfloat(written, cgfloats)


def is_real_long_long(type_node: dict) -> bool:
    """Whether this type is the eight-byte integer on both sides.

    NSInteger and NSUInteger are `long` on a 64-bit host and encode as `q`/`Q`
    beside these, but are four bytes in the guest; they desugar to `long`, so
    matching the canonical spelling exactly is the whole test. int64_t, off_t
    and their like reach `long long` through typedefs and belong here.

    This is the test the double side should have had, and it does not have the
    same blind spot: it reads the far end of the chain, so every hop on the way
    is already accounted for -- AVAudioFramePosition is int64_t is `long long`
    and is caught, UIFocusGroupPriority is NSInteger is `long` and is not.
    What it cannot see is a type whose two sides disagree in the *other*
    direction: `long` on a 64-bit host and `long long` in a 32-bit guest. The
    SDK has exactly two, intmax_t and uintmax_t, and no Objective-C method in
    these headers is declared with either -- checked, and checked again on
    every run below, because the day one appears the canonical spelling stops
    being the whole answer.
    """
    if not isinstance(type_node, dict):
        return False
    written = type_node.get("qualType", "")
    desugared = type_node.get("desugaredQualType", written)
    return desugared.strip() in ("long long", "unsigned long long")


def double_pointee(type_node: dict, doubles: set[str]) -> str:
    """The name a pointer to a double points at, as it was written --
    `double`, `NSTimeInterval`, `CGFloat` -- or "" for a type that is not one.

    `doubles` is every name that reaches `double`, CGFloat's among them; which
    of the two the pointee is, is the caller's question. Nullability and const
    are not part of the answer: `nullable double *` and `const NSTimeInterval
    *` point at what `double *` and `NSTimeInterval *` do. The desugared
    spelling is read, so a typedef of the pointer itself is read as the
    pointer it names; a pointer at a pointer is not one.
    """
    if not isinstance(type_node, dict):
        return ""
    written = type_node.get("qualType", "")
    desugared = type_node.get("desugaredQualType", written)
    words = [w for w in desugared.replace("*", " * ").split() if w not in QUALIFIERS]
    if len(words) != 2 or words[1] != "*" or words[0] not in doubles:
        return ""
    return words[0]


def walk(node: dict, found: dict[str, set[str]], names: dict[str, set[str]]) -> None:
    cgfloats = names["cgfloat"]
    if node.get("kind") == "RecordDecl" and node.get("name"):
        cg = real = 0
        for field in node.get("inner", []) or []:
            if field.get("kind") != "FieldDecl":
                continue
            type_node = field.get("type", {}) or {}
            written = type_node.get("qualType", "")
            desugared = type_node.get("desugaredQualType", written)
            if desugared.strip() != "double":
                continue
            # Through the same chain as a parameter's: a field written with
            # one of CGFloat's other names is a field of CGFloat.
            if is_cgfloat(written, cgfloats):
                cg += 1
            else:
                real += 1
        # A struct with no double fields at all says nothing either way --
        # CGRect is one, and it is reached through the CGPoint and CGSize it
        # holds. Only a struct that has them and means CGFloat by all of them
        # can be narrowed by name.
        if cg and not real:
            found["cgfloat_structs"].add(node["name"])
        elif cg and real:
            found["mixed_structs"].add(node["name"])
    if node.get("kind") == "ObjCMethodDecl":
        sel = node.get("name")
        if sel:
            def double(t: dict) -> bool:
                return is_real_double(t, cgfloats)
            for kind, is_it in (("double", double),
                                ("long_long", is_real_long_long)):
                if is_it(node.get("returnType", {})):
                    found[f"returns_{kind}"].add(sel)
                for child in node.get("inner", []) or []:
                    if child.get("kind") != "ParmVarDecl":
                        continue
                    if is_it(child.get("type", {})):
                        found[f"takes_{kind}"].add(sel)
                        break
            # The other reading of the same letter, kept for the collision
            # report: the tables are keyed by selector and not by class, so a
            # name one class declares with a double and another with a CGFloat
            # is answered as a double for both. See collisions().
            def cgfloat(t: dict) -> bool:
                written = (t or {}).get("qualType", "")
                desugared = (t or {}).get("desugaredQualType", written)
                return desugared.strip() == "double" and is_cgfloat(written, cgfloats)
            if cgfloat(node.get("returnType", {})):
                found["returns_cgfloat"].add(sel)
            if any(cgfloat(c.get("type", {})) for c in node.get("inner", []) or []
                   if c.get("kind") == "ParmVarDecl"):
                found["takes_cgfloat"].add(sel)
            # A pointer to a double, by argument: a real double's, kept as
            # "N selector" with N the argument after _cmd counting from 0, and
            # a CGFloat's the same way for the collision report.
            params = [c for c in node.get("inner", []) or []
                      if c.get("kind") == "ParmVarDecl"]
            for k, c in enumerate(params):
                pointee = double_pointee(c.get("type", {}), names["double"])
                if not pointee:
                    continue
                kind = "cgfloat" if is_cgfloat(pointee, cgfloats) else "double"
                found[f"takes_{kind}_pointer"].add(f"{k} {sel}")
            # And NSInteger's side of `q`: `long` on this host, one word in
            # the guest.
            def nsinteger(t: dict) -> bool:
                written = (t or {}).get("qualType", "")
                return (t or {}).get("desugaredQualType", written).strip() in (
                    "long", "unsigned long")
            if nsinteger(node.get("returnType", {})):
                found["returns_nsinteger"].add(sel)
            if any(nsinteger(c.get("type", {})) for c in node.get("inner", []) or []
                   if c.get("kind") == "ParmVarDecl"):
                found["takes_nsinteger"].add(sel)
            # The one shape the long long test cannot answer; see it for why.
            # Reported rather than guessed at, and empty every run so far.
            types = [node.get("returnType", {}) or {}]
            types += [c.get("type", {}) or {}
                      for c in node.get("inner", []) or []
                      if c.get("kind") == "ParmVarDecl"]
            for t in types:
                if base_name(t.get("qualType", "")) in names["intmax"]:
                    found["intmax_selectors"].add(sel)
    for child in node.get("inner", []) or []:
        walk(child, found, names)


def parse(sdk: str) -> dict[str, set[str]]:
    with tempfile.NamedTemporaryFile("w", suffix=".m", delete=False) as fh:
        for h in HEADERS:
            fh.write(f"#import {h}\n")
        source = fh.name
    sdk_path = subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"],
                              capture_output=True, text=True).stdout.strip()
    cmd = ["xcrun", "--sdk", sdk, "clang", "-fsyntax-only",
           "-Xclang", "-ast-dump=json", "-target", "arm64-apple-ios13.0",
           "-isysroot", sdk_path, "-w", source]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    Path(source).unlink(missing_ok=True)
    kinds = ["takes_double", "returns_double",
             "takes_long_long", "returns_long_long",
             "cgfloat_structs", "mixed_structs", "intmax_selectors",
             "takes_cgfloat", "returns_cgfloat",
             "takes_nsinteger", "returns_nsinteger",
             "takes_double_pointer", "takes_cgfloat_pointer"]
    found: dict[str, set[str]] = {k: set() for k in kinds}
    if not proc.stdout:
        print("clang produced no AST:", proc.stderr[:400], file=sys.stderr)
        return found
    tu = json.loads(proc.stdout)
    # The typedefs first, and the whole translation unit's worth of them: a
    # method is classified by the names its types were written with, and what
    # those names mean is only knowable once every typedef has been read.
    typedefs: dict[str, str] = {}
    collect_typedefs(tu, typedefs)
    names = {"cgfloat": names_written_as(typedefs, {"CGFloat"}),
             "intmax": names_written_as(typedefs, {"intmax_t", "uintmax_t"}),
             "double": names_written_as(typedefs, {"double"})}
    print(f"{len(names['cgfloat'])} names are CGFloat: "
          f"{', '.join(sorted(names['cgfloat']))}", file=sys.stderr)
    walk(tu, found, names)
    return found


def collisions(found: dict[str, set[str]]) -> dict[str, list[str]]:
    """Selectors some declaration writes with a real double and another with
    a CGFloat, in the same position (a parameter or the return), and the same
    for a real long long against an NSInteger, and for a pointer to a real
    double against a pointer to a CGFloat in the same argument.

    A table keyed by selector answers both as the wide one, which is wrong for
    the class that meant the narrow one: its four bytes are read as half of
    eight. Nothing here can settle one -- that takes knowing which class a
    guest sends it to -- so they are said on every run, for whoever adds a
    header to read the list before and after.
    """
    return {
        "takes as a real double and another as a CGFloat":
            sorted(found["takes_double"] & found["takes_cgfloat"]),
        "returns as a real double and another as a CGFloat":
            sorted(found["returns_double"] & found["returns_cgfloat"]),
        "takes as a real long long and another as an NSInteger":
            sorted(found["takes_long_long"] & found["takes_nsinteger"]),
        "returns as a real long long and another as an NSInteger":
            sorted(found["returns_long_long"] & found["returns_nsinteger"]),
        # By argument: "N selector" in both sets is one argument a class
        # declares as a pointer to a real double and another as a pointer to
        # a CGFloat. Listed by the selector, with the argument counted from 1.
        "takes as a pointer to a real double and another as a pointer to a CGFloat":
            [f"{sel} (argument {int(k) + 1})" for k, sel in sorted(
                (e.split(" ", 1) for e in
                 found["takes_double_pointer"] & found["takes_cgfloat_pointer"]),
                key=lambda e: (e[1], int(e[0])))],
    }


def pointer_args(entries: set[str]) -> dict[str, int]:
    """"N selector" entries as one mask of arguments per selector, bit N the
    argument N after _cmd. A selector two classes declare with a pointer to a
    real double in different arguments has both bits."""
    masks: dict[str, int] = {}
    for entry in entries:
        k, sel = entry.split(" ", 1)
        if int(k) >= 32:
            raise SystemExit(f"{sel}: argument {int(k) + 1} does not fit a mask of 32")
        masks[sel] = masks.get(sel, 0) | (1 << int(k))
    return masks


def emit(found: dict[str, set[str]]) -> str:
    def block(name: str, names: set[str]) -> str:
        lines = [f"inline constexpr const char* {name}[] = {{"]
        for sel in sorted(names):
            lines.append(f'    "{sel}",')
        lines.append("};")
        return "\n".join(lines)

    def pointers(name: str, entries: set[str]) -> str:
        lines = [f"inline constexpr RealDoublePointerArgs {name}[] = {{"]
        for sel, mask in sorted(pointer_args(entries).items()):
            lines.append(f'    {{"{sel}", {mask:#x}}},')
        lines.append("};")
        return "\n".join(lines)

    return f"""// Generated by tools/generate_double_selectors.py. Do not edit.
//
// Every framework selector whose encoding says `d` and means it, and every one
// whose `q`/`Q` means a genuine eight-byte integer, every one whose `^d` is a
// pointer to a real double and which argument that is, and every struct whose
// `d` fields are all CGFloat. A CGFloat says `d` too on the host this runs on,
// and an NSInteger says `q`; both are four bytes in the guest. See the script
// for why the headers are the only place the pairs can be told apart -- and
// for why a CGFloat under a name of its own, UIWindowLevel and six others, has
// to be followed through its typedefs before it can be told from a real
// double.
#pragma once

namespace ios32 {{

{block("kSelectorsTakingRealDouble", found["takes_double"])}

{block("kSelectorsReturningRealDouble", found["returns_double"])}

{block("kSelectorsTakingRealLongLong", found["takes_long_long"])}

{block("kSelectorsReturningRealLongLong", found["returns_long_long"])}

// A selector and which of its arguments are pointers to a real double --
// `double *`, `NSTimeInterval *` -- bit 0 the first after _cmd. Every other
// `^d` is a CGFloat *, four bytes in the guest.
struct RealDoublePointerArgs {{
    const char* selector;
    unsigned args;
}};

{pointers("kSelectorsTakingRealDoublePointers", found["takes_double_pointer"])}

{block("kCGFloatStructs", found["cgfloat_structs"])}

}}  // namespace ios32
"""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("--sdk", default="iphoneos")
    args = ap.parse_args()
    found = parse(args.sdk)
    if not any(found.values()):
        return 1
    # A struct with both kinds of `d` field cannot be described by its name,
    # which is all flattenStruct has to go on. None exists today; if one
    # appears, say so rather than narrowing its real doubles by mistake.
    if found["mixed_structs"]:
        print("structs mixing CGFloat and real double, which a name cannot "
              "describe: " + ", ".join(sorted(found["mixed_structs"])),
              file=sys.stderr)
        return 1
    # And the integers' version of the same admission: intmax_t is `long` here
    # and `long long` in the guest, so the canonical spelling that decides the
    # long long lists would call one four bytes when it is eight. No method in
    # these headers has ever used one -- if that changes, it is louder than a
    # silently wrong entry, and the table still generates.
    if found["intmax_selectors"]:
        print("selectors written with intmax_t/uintmax_t, which are `long` on "
              "this host and `long long` in the guest: "
              + ", ".join(sorted(found["intmax_selectors"])), file=sys.stderr)
    for where, sels in collisions(found).items():
        if sels:
            print(f"selectors one class {where} ({len(sels)}): " + ", ".join(sels),
                  file=sys.stderr)
    Path(args.output).write_text(emit(found))
    print(f"{len(found['takes_double'])} selectors take a real double, "
          f"{len(found['returns_double'])} return one; "
          f"{len(found['takes_long_long'])} take a real long long, "
          f"{len(found['returns_long_long'])} return one; "
          f"{len(pointer_args(found['takes_double_pointer']))} take a pointer to a "
          f"real double; "
          f"{len(found['cgfloat_structs'])} structs are all CGFloat "
          f"-> {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

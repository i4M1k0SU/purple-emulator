#!/usr/bin/env python3.14
"""Apple's names that the launcher carries and the iOS SDK does not declare, and the record of them.

    python3.14 tools/nonpublic.py list [APP]     # the names, and where in the binary each is
    python3.14 tools/nonpublic.py record [APP]   # write them to tests/data/apple-nonpublic-names.txt
    python3.14 tools/nonpublic.py check [APP]    # how they differ from the record; exit 1 if they do

APP is a built ios32.app; without one, the newest built in Release-JIT under build/
(published_launchers()): the published build, the .ipa with the JIT, which
tools/make_ipa.sh makes. A name is Apple's and not published when the strings of the
simulator runtime's shared cache have it -- a selector, a class, a symbol, a key
Apple's own code uses, or the class or selector of a method's symbol -- and no
declaration of the iPhoneOS SDK names it: an @interface or @protocol, a method, a
property with its getter and setter, a C function (and so its symbol), an extern
variable, a type, an enum's constant, a member or a macro of the headers with their
comments taken out, the subframeworks' among them, and a type or what Objective-C sees
of a member in a .swiftinterface, which is where a class only Swift sees is
published.

What is read of the binary -- the launcher's executable, and ios32.debug.dylib
beside it in a Debug build -- is what can name an API: the selectors it sends or
defines (__objc_methname, told apart by its Objective-C metadata), the classes and
protocols it names (__objc_classname), its C strings shaped as names (__cstring),
and the symbols it imports. The compiler's own imports (the Swift runtime, the C++
library, the retain and release helpers ARC calls) are not counted, nor are the
instance variables of the launcher's own classes. Names that match without being an
API -- a piece of a longer name, a key of a property list, a font -- are in
tests/data/apple-nonpublic-noise.txt, each with why, and are not counted either.

The SDK's names and what the shared cache was asked are kept under
build/nonpublic/, so that only the first run reads the 4 GB of the cache.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys
from typing import NamedTuple

ROOT = Path(__file__).resolve().parent.parent
RECORD = ROOT / "tests/data/apple-nonpublic-names.txt"
NOISE = ROOT / "tests/data/apple-nonpublic-noise.txt"
CACHE = ROOT / "build/nonpublic"


# ---- the SDK's declarations

# Words of C and Objective-C that are never the name a declaration declares.
_KEYWORDS = frozenset("""
    auto break case char const continue default do double else enum extern float for goto if inline int long
    register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while
    _Bool _Complex _Imaginary _Atomic _Alignas _Noreturn _Static_assert _Thread_local _Nullable _Nonnull
    _Null_unspecified _Nullable_result __nullable __nonnull __null_unspecified nullable nonnull null_unspecified
    null_resettable __kindof __unsafe_unretained __strong __weak __autoreleasing __block __restrict __inline
    __inline__ __const __volatile __signed __unused __covariant __contravariant id instancetype in out inout
    oneway bycopy byref class template typename namespace public private protected virtual operator using
    friend explicit mutable constexpr noexcept decltype bool true false nullptr this new delete throw try catch
    asm __asm __asm__ __attribute__ __attribute __declspec _Pragma __typeof__ __typeof typeof __extension__
""".split())

# Function-like macros that wrap a declaration's name rather than decorate it: their
# arguments are names the declaration declares.
_DECLARING = re.compile(r"(?:^|_)(?:ENUM|OPTIONS|DECL\w*|TYPED_ENUM|STRING_ENUM)$|^(?:OS|XPC|DISPATCH)_\w*DECL")

_TOKEN = re.compile(r"""
    (?P<str>"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*')
  | (?P<at>@[A-Za-z_]\w*)
  | (?P<id>[A-Za-z_$][\w$]*)
  | (?P<num>\.?\d[\w.]*)
  | (?P<op>::|->|\.\.\.|[^\s\w])
""", re.X)

_COMMENT_OR_STRING = re.compile(r"""//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'""", re.S)


def _without_comments(text: str) -> str:
    """The text with its comments made spaces; a string's text, which could hold // or /*, is kept."""
    return _COMMENT_OR_STRING.sub(lambda m: m[0] if m[0][0] in "\"'" else (" " if m[0][1] == "/" else
                                                                            " " + "\n" * m[0].count("\n")), text)


def _directives_out(text: str, macros: dict[str, bool],
                    bodies: dict[str, list[tuple[list[str], str]]], aliases: set[str] | None = None) -> str:
    """The text without its preprocessor lines. Each #define's name goes into `macros`, True if it takes
    arguments, a function-like one's parameters and body into `bodies`, and the one name an object-like
    one stands for into `aliases` (resolv.h's `#define res_init res_9_init` publishes res_9_init too, the
    symbol a call of res_init is). Every branch of an #if is kept: the declarations of either are the
    SDK's."""
    text = text.replace("\\\n", " ")
    kept = []
    for line in text.split("\n"):
        stripped = line.lstrip()
        if stripped.startswith("#"):
            m = re.match(r"#\s*define\s+([A-Za-z_]\w*)(?:\(([^)]*)\))?(.*)", stripped)
            if m:
                takes = m[2] is not None
                macros[m[1]] = macros.get(m[1], False) or takes
                if takes:
                    params = [a.strip() for a in m[2].split(",") if a.strip()]
                    bodies.setdefault(m[1], []).append((params, m[3]))
                elif aliases is not None and re.fullmatch(r"\s*[A-Za-z_]\w*\s*", m[3]) \
                        and m[3].strip() not in _KEYWORDS:
                    aliases.add(m[3].strip())
            kept.append("")
        else:
            kept.append(line)
    return "\n".join(kept)


def _tokens(text: str) -> list[str]:
    return [m[0] if not m["str"] else '""' for m in _TOKEN.finditer(text)]


def _group_end(toks: list[str], i: int, opening: str = "(", closing: str = ")") -> int:
    """The index past the group that opens at toks[i]."""
    depth = 0
    for j in range(i, len(toks)):
        if toks[j] == opening:
            depth += 1
        elif toks[j] == closing:
            depth -= 1
            if depth == 0:
                return j + 1
        elif toks[j] in ("@end", "@interface", "@protocol", "@implementation") and opening != "(":
            return j
    return len(toks)


def _arguments(toks: list[str]) -> tuple[str, ...]:
    """A macro invocation's arguments, each as its text, split at the commas outside parentheses."""
    out, depth, cur = [], 0, []
    for t in toks:
        if t == "," and depth == 0:
            out.append(" ".join(cur))
            cur = []
            continue
        if t in ("(", "[", "{"):
            depth += 1
        elif t in (")", "]", "}"):
            depth -= 1
        cur.append(t)
    if cur or out:
        out.append(" ".join(cur))
    return tuple(out)


def _is_name(t: str) -> bool:
    return bool(t) and (t[0].isalpha() or t[0] in "_$") and t not in _KEYWORDS


class _Headers:
    """The names Objective-C and C headers declare, read from their tokens."""

    def __init__(self, macros: dict[str, bool], bodies: dict[str, list[tuple[list[str], str]]] | None = None):
        self.macros = macros
        self.bodies = bodies or {}
        self.names: set[str] = set()
        self.c_names: set[str] = set()
        self._expanded: dict[tuple[str, tuple[str, ...]], frozenset[str]] = {}

    def _pasted(self, macro: str, args: tuple[str, ...], depth: int = 0) -> frozenset[str]:
        """The names a function-like macro makes by pasting (##) its arguments onto other words -- OS_OBJECT_DECL's
        dispatch_queue_t and OS_dispatch_queue, from DISPATCH_DECL(dispatch_queue) -- through the macros it
        invokes in turn."""
        key = (macro, args)
        if key in self._expanded:
            return self._expanded[key]
        self._expanded[key] = frozenset()
        made: set[str] = set()
        for params, body in self.bodies.get(macro, ()):
            variadic = params[-1:] == ["..."]
            named = params[:-1] if variadic else params
            if len(args) < len(named) or len(args) > len(named) and not variadic:
                continue
            sub = dict(zip(named, args))
            sub["__VA_ARGS__"] = ", ".join(args[len(named):])
            text = re.sub(r"(?<![#\w])#\s*\w+", '""', body.replace("##", "\0"))
            text = re.sub(r"[A-Za-z_]\w*", lambda m: sub.get(m[0], m[0]), text)
            before = set(re.findall(r"[A-Za-z_]\w*", re.sub(r"[A-Za-z_]\w*", lambda m: sub.get(m[0], m[0]),
                                                                body.replace("##", " "))))
            text = re.sub(r"\s*\0\s*", "", text)
            made |= {w for w in re.findall(r"[A-Za-z_]\w*", text) if w not in before}
            if depth < 6:
                toks = _tokens(text)
                for k, t in enumerate(toks):
                    if t in self.bodies and toks[k + 1:k + 2] == ["("]:
                        end = _group_end(toks, k + 1)
                        made |= self._pasted(t, _arguments(toks[k + 2:end - 1]), depth + 1)
        self._expanded[key] = frozenset(made)
        return self._expanded[key]

    def _undecorated(self, toks: list[str]) -> list[str]:
        """toks without attributes and macros: a function-like macro with its arguments (a declaring one's
        names kept, and the macro left as a word standing for a type), an object-like macro alone."""
        out = []
        i = 0
        while i < len(toks):
            t = toks[i]
            if t in ("__attribute__", "__attribute", "__declspec", "_Pragma", "__asm", "__asm__", "asm",
                     "__typeof__", "__typeof", "typeof", "_Alignas", "decltype", "alignas"):
                i = _group_end(toks, i + 1) if i + 1 < len(toks) and toks[i + 1] == "(" else i + 1
                continue
            if t in self.macros and i + 1 < len(toks) and toks[i + 1] == "(" and self.macros[t]:
                end = _group_end(toks, i + 1)
                if t in self.bodies:
                    self.names |= self._pasted(t, _arguments(toks[i + 2:end - 1]))
                if _DECLARING.search(t):
                    self.names.update(a for a in toks[i + 2:end - 1] if _is_name(a))
                    out.append("__declared_type")
                i = end
                continue
            # A header that defines a word of the language (zconf.h's `const`, sqlite3.h's `double`) does so
            # for a compiler that lacks it, not for this one.
            if t in self.macros and not self.macros[t] and t not in _KEYWORDS:
                i += 1
                continue
            out.append(t)
            i += 1
        return out

    @staticmethod
    def _declarator_name(piece: list[str]) -> str | None:
        """The name one declarator declares: a pointer to a function or a block is (*name) or (^name); a
        function is the name before its parameters; anything else the last name, before an array's size or
        an initialiser."""
        depth = 0
        for j, t in enumerate(piece):
            if t in ("=", ":") and depth == 0:
                piece = piece[:j]
                break
            if t == "(" and depth == 0:
                # (*name) or (^name), then ), [ or ( -- a pointer to a function or a block; otherwise a
                # parenthesis after a name opens the parameters of a function of that name.
                k = j + 1
                while k < len(piece) and piece[k] in ("*", "^", "&", "const", "volatile", "_Nullable",
                                                      "_Nonnull", "__nullable", "__nonnull"):
                    k += 1
                if (k > j + 1 and k < len(piece) and _is_name(piece[k])
                        and piece[k + 1:k + 2] in ([")"], ["["], ["("])):
                    return piece[k]
                if j > 0 and _is_name(piece[j - 1]):
                    return piece[j - 1]
            if t in ("(", "[", "<"):
                depth += 1
            elif t in (")", "]", ">"):
                depth -= 1
        depth = 0
        last = None
        for t in piece:
            if t in ("(", "[", "<"):
                depth += 1
            elif t in (")", "]", ">"):
                depth -= 1
            elif depth == 0 and _is_name(t):
                last = t
        return last

    def _declarators(self, toks: list[str]) -> None:
        depth = 0
        start = 0
        pieces = []
        for j, t in enumerate(toks):
            if t in ("(", "[", "{", "<"):
                depth += 1
            elif t in (")", "]", "}", ">"):
                depth -= 1
            elif t == "," and depth == 0:
                pieces.append(toks[start:j])
                start = j + 1
        pieces.append(toks[start:])
        for piece in pieces:
            name = self._declarator_name([t for t in piece if t not in ("typedef", "extern", "static")])
            if name and name != "__declared_type":
                self.names.add(name)

    def statement(self, toks: list[str]) -> None:
        """One C declaration, with the bodies of the aggregates in it."""
        toks = self._undecorated(toks)
        if not toks:
            return
        if "{" in toks:
            b = toks.index("{")
            e = _group_end(toks, b, "{", "}")
            head, body, tail = toks[:b], toks[b + 1:e - 1], toks[e:]
            if "(" in head and head[-1:] == [")"]:
                self._declarators(head)
                return
            for k, t in enumerate(head):
                if t in ("struct", "union", "enum", "class") and k + 1 < len(head) and _is_name(head[k + 1]):
                    self.names.add(head[k + 1])
            if "enum" in head or "__declared_type" in head:
                depth = 0
                first = True
                for t in body:
                    if first and depth == 0 and _is_name(t):
                        self.names.add(t)
                        first = False
                    if t in ("(", "[", "{"):
                        depth += 1
                    elif t in (")", "]", "}"):
                        depth -= 1
                    elif t == "," and depth == 0:
                        first = True
            else:
                self.body(body)
            if tail:
                self._declarators(tail)
            return
        if toks[0] in ("struct", "union", "enum", "class") and len(toks) == 2:
            self.names.add(toks[1])
            return
        self._declarators(toks)

    def method(self, toks: list[str]) -> None:
        """An Objective-C method: its selector, whose parts may be words C++ keeps for itself (`-class`,
        `+new`)."""
        word = re.compile(r"[A-Za-z_]\w*").fullmatch
        i = 1
        if i < len(toks) and toks[i] == "(":
            i = _group_end(toks, i)
        if i >= len(toks) or not word(toks[i]) and toks[i] != ":":
            return
        if i + 1 >= len(toks) or toks[i + 1] != ":":
            self.names.add(toks[i])
            return
        parts = []
        while i < len(toks):
            if toks[i] == ":":
                part = ""
            elif word(toks[i]) and i + 1 < len(toks) and toks[i + 1] == ":":
                part = toks[i]
                i += 1
            else:
                break
            parts.append(part + ":")
            i += 1
            if i < len(toks) and toks[i] == "(":
                i = _group_end(toks, i)
            # The argument's name, which follows its type whatever comes after it.
            while i < len(toks) and toks[i] in ("__attribute__", "__unused"):
                i = _group_end(toks, i + 1) if toks[i + 1:i + 2] == ["("] else i + 1
            if i < len(toks) and word(toks[i]):
                i += 1
        self.names.add("".join(parts))

    def property(self, toks: list[str]) -> None:
        """An Objective-C property: its name, which is also its key, its getter, and its setter unless it is
        read-only."""
        i = 1
        attrs: list[str] = []
        if i < len(toks) and toks[i] == "(":
            end = _group_end(toks, i)
            attrs = toks[i + 1:end - 1]
            i = end
        getter = setter = None
        for k, t in enumerate(attrs):
            if t == "getter" and attrs[k + 1:k + 2] == ["="]:
                getter = attrs[k + 2]
            if t == "setter" and attrs[k + 1:k + 2] == ["="]:
                setter = attrs[k + 2] + ":"
        # One property or several of a type: `GLfloat constantAttenuation, linearAttenuation;`.
        rest = self._undecorated(toks[i:])
        depth, start, pieces = 0, 0, []
        for j, t in enumerate(rest):
            if t in ("(", "[", "<"):
                depth += 1
            elif t in (")", "]", ">"):
                depth -= 1
            elif t == "," and depth == 0:
                pieces.append(rest[start:j])
                start = j + 1
        pieces.append(rest[start:])
        if len(pieces) > 1:
            kind = pieces[0][:-1]
            pieces = [pieces[0]] + [kind + p for p in pieces[1:]]
        for piece in pieces:
            name = self._declarator_name(piece)
            if not name:
                continue
            self.names.add(name)
            self.names.add(getter or name)
            if "readonly" not in attrs:
                self.names.add(setter or f"set{name[:1].upper()}{name[1:]}:")

    def body(self, toks: list[str]) -> None:
        """A run of declarations: a header's text, an aggregate's members, a container's methods."""
        i = 0
        n = len(toks)
        while i < n:
            t = toks[i]
            if t in ("@interface", "@protocol") and i + 1 < n and _is_name(toks[i + 1]):
                if t == "@protocol" and toks[i + 2:i + 3] in ([";"], [","]):
                    i = toks.index(";", i) + 1 if ";" in toks[i:] else n
                    continue
                self.names.add(toks[i + 1])
                i += 2
                while i < n:
                    if toks[i] == "(":
                        i = _group_end(toks, i)
                    elif toks[i] == "<":
                        i = _group_end(toks, i, "<", ">")
                    elif toks[i] == ":" or (_is_name(toks[i]) and toks[i - 1] == ":"):
                        i += 1
                    else:
                        break
                if i < n and toks[i] == "{":
                    i = _group_end(toks, i, "{", "}")
                continue
            if t == "@protocol" and toks[i + 1:i + 2] == ["("]:
                i = _group_end(toks, i + 1)
                continue
            if t in ("@class", "@compatibility_alias", "@import"):
                while i < n and toks[i] != ";":
                    i += 1
                i += 1
                continue
            if t.startswith("@") and t != "@property":
                i += 1
                continue
            if t in ("}", ";", "{"):
                i += 1
                continue
            if t == "extern" and toks[i + 1:i + 2] == ['""'] and toks[i + 2:i + 3] == ["{"]:
                i += 3
                continue
            if t == "namespace":
                i += 1
                while i < n and toks[i] not in ("{", ";"):
                    i += 1
                i += 1
                continue
            if t in ("public", "private", "protected") and toks[i + 1:i + 2] == [":"]:
                i += 2
                continue
            # A macro that stands alone before a declaration -- an availability, NS_HEADER_AUDIT_BEGIN(...),
            # AV_INIT_UNAVAILABLE -- ends at no semicolon, and would take the declaration after it for its
            # own. One that declares (NS_ENUM, DISPATCH_DECL) begins the statement it is in.
            if t in self.macros and t not in _KEYWORDS:
                if not self.macros[t]:
                    i += 1
                    continue
                if toks[i + 1:i + 2] == ["("] and not _DECLARING.search(t):
                    end = _group_end(toks, i + 1)
                    if t in self.bodies:
                        self.names |= self._pasted(t, _arguments(toks[i + 2:end - 1]))
                    i = end
                    continue
            # A statement: to its semicolon, or to the end of a function's body.
            j = i
            depth = 0
            while j < n:
                u = toks[j]
                if u.startswith("@") and j > i:
                    break
                if u in ("(", "["):
                    depth += 1
                elif u in (")", "]"):
                    depth -= 1
                elif u == "}" and depth <= 0:
                    break
                elif u == ";" and depth <= 0:
                    break
                elif u == "{" and depth <= 0:
                    end = _group_end(toks, j, "{", "}")
                    if j > i and toks[j - 1] == ")" or t in ("-", "+"):
                        j = end
                        break
                    j = end
                    continue
                j += 1
            stmt = toks[i:j]
            if t in ("-", "+"):
                self.method([x for x in stmt if x not in ("{",)])
            elif t == "@property":
                self.property(stmt)
            else:
                # A C declaration's names are also symbols' (a function's or a variable's is `_` and it).
                outer, self.names = self.names, set()
                self.statement(stmt)
                self.c_names |= self.names
                outer |= self.names
                self.names = outer
            i = j + 1 if j < n and toks[j] == ";" else max(j, i + 1)


def _swift_names(text: str) -> set[str]:
    """What a .swiftinterface publishes that a name in a binary can be: its types -- a class only Swift sees,
    UIHostingController, is published here and nowhere else -- and what Objective-C sees of its members, the
    names @objc gives them or, for an @objc member without one, its own. A Swift-only member is not reached
    by a selector or a symbol of its name (SwiftUI's `_statusBar(hidden:)` publishes no `_statusBar`), and
    an internal declaration is not published at all."""
    names: set[str] = set(re.findall(r"@objc\(([^)\s]+)\)", text))
    types = re.compile(r"\b(?:class|struct|enum|protocol|actor|typealias|associatedtype)\s+`?([A-Za-z_]\w*)")
    member = re.compile(r"\b(func|var|let)\s+`?([A-Za-z_]\w*)`?\s*(\(\s*\))?")
    for line in text.split("\n"):
        if re.search(r"\b(?:internal|fileprivate|private)\b", line):
            continue
        names.update(types.findall(line))
        m = member.search(line) if re.search(r"@objc\b(?!\()", line) else None
        # A function's selector is its name where it takes nothing; one that takes arguments has a selector
        # made by rules of their own, and is left out. A variable is its getter, and its setter unless it
        # can only be read.
        if m and (m[1] != "func" or m[3]):
            names.add(m[2])
            if m[1] == "var" and "{ get }" not in line:
                names.add(f"set{m[2][:1].upper()}{m[2][1:]}:")
    return names


def sdk() -> Path | None:
    """The iPhoneOS SDK xcrun names, or None where there is none."""
    try:
        r = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True)
    except OSError:
        return None
    path = Path(r.stdout.strip())
    return path if r.returncode == 0 and path.is_dir() else None


def sdk_version(path: Path) -> str:
    settings = json.loads((path / "SDKSettings.json").read_text())
    return f"{settings.get('CanonicalName', path.name)} ({settings.get('Version', '?')})"


def _headers_of(path: Path) -> list[Path]:
    found = [p for p in path.rglob("*.h") if "usr/lib/swift" not in p.as_posix()]
    return sorted(found)


def _swiftinterfaces_of(path: Path) -> list[Path]:
    """One interface a module: the arm64e one where there are several."""
    chosen: dict[Path, Path] = {}
    for p in sorted(path.rglob("*.swiftinterface")):
        if p.name.endswith(".private.swiftinterface") or p.name.endswith(".package.swiftinterface"):
            continue
        if p.parent not in chosen or p.name == "arm64e-apple-ios.swiftinterface":
            chosen[p.parent] = p
    return sorted(chosen.values())


def _own_digest() -> str:
    return hashlib.sha256(Path(__file__).read_bytes()).hexdigest()[:16]


class Published(NamedTuple):
    """What the SDK declares: every name, and of them those of C, whose symbols are `_` and the name."""

    names: frozenset[str]
    c_names: frozenset[str]

    def has(self, name: str) -> bool:
        """Whether a string names something published: a declared name, or a symbol of a C one."""
        return name in self.names or name[:1] == "_" and ":" not in name and name[1:] in self.c_names


def _read(headers: list[str], interfaces: list[str] = ()) -> Published:
    macros: dict[str, bool] = {}
    bodies: dict[str, list[tuple[list[str], str]]] = {}
    aliases: set[str] = set()
    texts = [_directives_out(_without_comments(raw), macros, bodies, aliases) for raw in headers]
    reader = _Headers(macros, bodies)
    for text in texts:
        reader.body(_tokens(text))
    names = reader.names | set(macros) | aliases
    # What an interface's inlinable code calls by @_silgen_name is imported by whoever inlines it: Swift's
    # autoreleasepool {} is _objc_autoreleasePoolPush.
    silgen = {n for text in interfaces for n in re.findall(r'@_silgen_name\("([^"]+)"\)', text)}
    for text in interfaces:
        names |= _swift_names(_without_comments(text))
    return Published(frozenset(names | silgen), frozenset(reader.c_names | set(macros) | aliases | silgen))


def declared(headers: list[str], interfaces: list[str] = ()) -> set[str]:
    """Every name the texts of these headers and Swift interfaces declare; the macros of every header are
    known while each is read, as the SDK's are when one includes another."""
    return set(_read(headers, interfaces).names)


def public_names(path: Path) -> Published:
    """Every name the SDK declares (the module's docstring says which), kept under build/nonpublic/ for
    the SDK and this file as they are."""
    key = hashlib.sha256(f"{path}\0{sdk_version(path)}\0{_own_digest()}".encode()).hexdigest()[:16]
    kept = CACHE / f"public-{key}.json"
    if kept.is_file():
        both = json.loads(kept.read_text())
        return Published(frozenset(both["names"]), frozenset(both["c"]))
    headers = []
    for h in _headers_of(path):
        try:
            headers.append(h.read_text(errors="replace"))
        except OSError:
            continue
    published = _read(headers, [p.read_text(errors="replace") for p in _swiftinterfaces_of(path)])
    CACHE.mkdir(parents=True, exist_ok=True)
    for old in CACHE.glob("public-*"):
        old.unlink()
    kept.write_text(json.dumps({"names": sorted(published.names), "c": sorted(published.c_names)}, indent=0))
    return published


# ---- what the binary names

_CPU_ARM64 = 0x0100000C


class _MachO:
    """A 64-bit Mach-O's sections, and its pointers as the linker left them: a chained fixup's target is
    its low 36 bits, an address or (DYLD_CHAINED_PTR_64_OFFSET) an offset from the header; a bind is None."""

    def __init__(self, data: bytes):
        offset = 0
        if data[:4] == b"\xca\xfe\xba\xbe":
            count = struct.unpack_from(">I", data, 4)[0]
            for k in range(count):
                cputype, _, off, _, _ = struct.unpack_from(">iiIII", data, 8 + 20 * k)
                if cputype & 0xFFFFFFFF == _CPU_ARM64:
                    offset = off
                    break
            else:
                raise ValueError("no arm64 slice")
        self.data = memoryview(data)[offset:]
        magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", self.data, 0)
        if magic != 0xFEEDFACF:
            raise ValueError("not a 64-bit Mach-O")
        self.sections: dict[tuple[str, str], tuple[int, int, int]] = {}
        self.segments: list[tuple[int, int, int]] = []
        self.base = None
        at = 32
        for _ in range(ncmds):
            cmd, size = struct.unpack_from("<II", self.data, at)
            if cmd == 0x19:
                segname = bytes(self.data[at + 8:at + 24]).rstrip(b"\0").decode()
                vmaddr, vmsize, fileoff, filesize, _, _, nsects, _ = struct.unpack_from("<QQQQiiII", self.data,
                                                                                       at + 24)
                if segname == "__TEXT":
                    self.base = vmaddr
                self.segments.append((vmaddr, vmsize, fileoff))
                for k in range(nsects):
                    s0 = at + 72 + 80 * k
                    sect = bytes(self.data[s0:s0 + 16]).rstrip(b"\0").decode()
                    seg = bytes(self.data[s0 + 16:s0 + 32]).rstrip(b"\0").decode()
                    addr, ssize, soff = struct.unpack_from("<QQI", self.data, s0 + 32)
                    self.sections[(seg, sect)] = (addr, ssize, soff)
            at += size
        self.base = self.base or 0

    def section(self, name: str, segments: tuple[str, ...] = ("__TEXT",)) -> tuple[int, bytes]:
        for seg in segments:
            if (seg, name) in self.sections:
                addr, size, off = self.sections[(seg, name)]
                return addr, bytes(self.data[off:off + size])
        return 0, b""

    def strings(self, name: str) -> dict[int, str]:
        """The C strings of a __TEXT section, by their address."""
        addr, raw = self.section(name)
        out, start = {}, 0
        for k, b in enumerate(raw):
            if b == 0:
                if k > start:
                    out[addr + start] = raw[start:k].decode("utf-8", "replace")
                start = k + 1
        return out

    def offset_of(self, addr: int) -> int | None:
        for vmaddr, vmsize, fileoff in self.segments:
            if vmaddr <= addr < vmaddr + vmsize:
                return fileoff + addr - vmaddr
        return None

    def pointer(self, addr: int) -> int | None:
        off = self.offset_of(addr)
        if off is None or off + 8 > len(self.data):
            return None
        raw = struct.unpack_from("<Q", self.data, off)[0]
        if raw >> 63:
            return None
        target = raw & ((1 << 36) - 1)
        return target + self.base if target and target < self.base else target or None

    def u32(self, addr: int) -> int:
        off = self.offset_of(addr)
        return struct.unpack_from("<I", self.data, off)[0] if off is not None else 0

    def i32(self, addr: int) -> int:
        off = self.offset_of(addr)
        return struct.unpack_from("<i", self.data, off)[0] if off is not None else 0

    def pointers(self, name: str) -> list[int]:
        """The targets of a section of pointers, __objc_classlist and the like, where they are not binds."""
        for seg in ("__DATA_CONST", "__DATA", "__DATA_DIRTY"):
            if (seg, name) in self.sections:
                addr, size, _ = self.sections[(seg, name)]
                return [t for t in (self.pointer(addr + k) for k in range(0, size, 8)) if t]
        return []


def _objc_metadata(m: _MachO, methnames: dict[int, str]) -> dict[str, set[str]]:
    """What the binary's own Objective-C metadata names: the selectors of the methods its classes and
    categories define ("defines"), of the protocols it carries, its own or adopted ("protocol"), and
    its classes' instance variables ("ivar") and properties ("property")."""
    out: dict[str, set[str]] = {"defines": set(), "protocol": set(), "ivar": set(), "property": set()}
    listed: set[int] = set()

    def string(ptr: int | None) -> str | None:
        if not ptr:
            return None
        if ptr in methnames:
            return methnames[ptr]
        off = m.offset_of(ptr)
        if off is None:
            return None
        end = bytes(m.data[off:off + 512]).find(b"\0")
        return bytes(m.data[off:off + max(end, 0)]).decode("utf-8", "replace") if end > 0 else None

    def methods(lst: int | None, into: str) -> None:
        if not lst:
            return
        flags, count = m.u32(lst), m.u32(lst + 4)
        entsize = flags & 0xFFFC
        for k in range(min(count, 100000)):
            e = lst + 8 + k * entsize
            if flags & 0x80000000:
                selref = e + m.i32(e)
                listed.add(selref)
                name = string(m.pointer(selref))
            else:
                name = string(m.pointer(e))
            if name:
                out[into].add(name)

    def properties(lst: int | None) -> None:
        if not lst:
            return
        entsize, count = m.u32(lst) & 0xFFFC, m.u32(lst + 4)
        for k in range(min(count, 100000)):
            name = string(m.pointer(lst + 8 + k * entsize))
            if name:
                out["property"].add(name)

    def ro(cls: int) -> None:
        data = m.pointer(cls + 32)
        if not data:
            return
        data &= ~7
        methods(m.pointer(data + 32), "defines")
        ivars = m.pointer(data + 48)
        if ivars:
            entsize, count = m.u32(ivars) & 0xFFFC, m.u32(ivars + 4)
            for k in range(min(count, 100000)):
                name = string(m.pointer(ivars + 8 + k * entsize + 8))
                if name:
                    out["ivar"].add(name)
        properties(m.pointer(data + 64))

    for cls in m.pointers("__objc_classlist"):
        ro(cls)
        meta = m.pointer(cls)
        if meta:
            ro(meta)
    for cat in m.pointers("__objc_catlist"):
        methods(m.pointer(cat + 16), "defines")
        methods(m.pointer(cat + 24), "defines")
        properties(m.pointer(cat + 40))
    for proto in m.pointers("__objc_protolist"):
        for at in (24, 32, 40, 48):
            methods(m.pointer(proto + at), "protocol")
        properties(m.pointer(proto + 56))
    out["listed"] = listed
    return out


def _stub_selrefs(m: _MachO) -> set[int]:
    """The selector references the stubs of objc_msgSend load (__objc_stubs, which -fobjc-msgsend-selector-stubs
    makes one of a selector sent): each is `adrp x1, ref@PAGE; ldr x1, [x1, ref@PAGEOFF]`."""
    addr, raw = m.section("__objc_stubs")
    found, pages = set(), {}
    for k in range(0, len(raw) - 3, 4):
        ins = struct.unpack_from("<I", raw, k)[0]
        pc = addr + k
        if ins & 0x9F000000 == 0x90000000:
            imm = ((ins >> 5) & 0x7FFFF) << 2 | (ins >> 29) & 3
            imm -= (imm & 0x100000) << 1
            pages[ins & 31] = (pc & ~0xFFF) + (imm << 12)
        elif ins & 0xFFC00000 == 0xF9400000 and (ins >> 5) & 31 in pages:
            found.add(pages[(ins >> 5) & 31] + ((ins >> 10) & 0xFFF) * 8)
    return found


# Where a name is in the binary, in the order a line of the record gives them.
PLACES = ("import", "sends", "defines", "protocol", "property", "ivar", "selector", "class", "string")


def binary_names(path: Path) -> dict[str, set[str]]:
    """Every string of one binary that can name an API, with where it is: an imported symbol ("import", as
    the C name or the class it is), a selector the code refers to ("sends"), one its classes define, a
    protocol lists, a property or an instance variable has, any other of __objc_methname ("selector"), a
    name of __objc_classname ("class") and a C string ("string")."""
    m = _MachO(path.read_bytes())
    found: dict[str, set[str]] = {}
    methnames = m.strings("__objc_methname")
    meta = _objc_metadata(m, methnames)
    # A selector reference a relative method list names its method by is not the code's; one a stub of
    # objc_msgSend loads is, and so is any other. A selector the code sends that is also a method of the
    # launcher's own, by a reference outside the stubs, is told as defined alone.
    refs = range(*_span(m, "__objc_selrefs"), 8)
    code = (set(refs) - meta["listed"]) | _stub_selrefs(m)
    sent = {methnames.get(m.pointer(a) or 0) for a in code} - {None}
    for name in methnames.values():
        places = {p for p in ("defines", "protocol", "property", "ivar") if name in meta[p]}
        if name in sent:
            places.add("sends")
        found.setdefault(name, set()).update(places or {"selector"})
    for name in m.strings("__objc_classname").values():
        found.setdefault(name, set()).add("class")
    for name in m.strings("__cstring").values():
        found.setdefault(name, set()).add("string")
    for name in meta["property"]:
        found.setdefault(name, set()).add("property")
    r = subprocess.run(["xcrun", "nm", "-u", "-j", str(path)], capture_output=True, text=True, check=True)
    for symbol in r.stdout.split():
        found.setdefault(symbol, set()).add("import")
    return found


def _span(m: _MachO, name: str) -> tuple[int, int]:
    for seg in ("__DATA_CONST", "__DATA", "__DATA_DIRTY"):
        if (seg, name) in m.sections:
            addr, size, _ = m.sections[(seg, name)]
            return addr, addr + size
    return 0, 0


# ---- Apple's vocabulary: the strings of the simulator runtime's shared cache


def runtime(version: str | None = None) -> dict | None:
    """The iOS simulator runtime to read Apple's names from: the one of `version` (the SDK's) where it is
    installed, else the newest. Found by asking simctl, since a runtime is mounted where its disk image
    was, under a name with a random part."""
    try:
        r = subprocess.run(["xcrun", "simctl", "list", "runtimes", "-j"], capture_output=True, text=True)
        runtimes = json.loads(r.stdout)["runtimes"] if r.returncode == 0 else []
    except (OSError, ValueError, KeyError):
        return None
    usable = [rt for rt in runtimes if rt.get("platform") == "iOS" and rt.get("isAvailable")
              and shared_caches(rt)]
    if not usable:
        return None
    exact = [rt for rt in usable if rt.get("version") == version]
    return (exact or sorted(usable, key=lambda rt: [int(x) for x in re.findall(r"\d+", rt["version"])]))[-1]


def shared_caches(rt: dict) -> list[Path]:
    """A runtime's arm64 shared cache: the main file and its numbered subcaches."""
    where = Path(rt.get("runtimeRoot", "")) / "System/Library/Caches/com.apple.dyld"
    main = where / "dyld_sim_shared_cache_arm64"
    if not main.is_file():
        return []
    return [main] + sorted(p for p in where.glob("dyld_sim_shared_cache_arm64.*") if p.suffix[1:].isdigit())


def runtime_name(rt: dict) -> str:
    return f"{rt.get('name', 'iOS ' + rt.get('version', '?'))} ({rt.get('buildversion', '?')})"


def apple_has(words: set[str], rt: dict) -> set[str]:
    """Which of `words` are strings of the runtime's shared cache, whole. What the cache was asked is kept
    in build/nonpublic/ by the runtime's build, so that it is read again only for words not asked before."""
    caches = shared_caches(rt)
    key = hashlib.sha256("\0".join(f"{p}:{p.stat().st_size}" for p in caches).encode()).hexdigest()[:16]
    kept = CACHE / f"cache-{rt.get('buildversion', 'unknown')}-{key}.json"
    known: dict[str, bool] = json.loads(kept.read_text()) if kept.is_file() else {}
    asked = {w.encode() for w in words if w not in known and "\n" not in w}
    if asked:
        # strings(1) cuts the cache into its printable runs; a set says which are asked for. (grep -F with
        # thousands of words is slower than the cache is long.)
        there: set[bytes] = set()
        strings = subprocess.Popen(["strings", "-a", *map(str, caches)], stdout=subprocess.PIPE,
                                   env=dict(os.environ, LC_ALL="C"))
        for line in strings.stdout:
            line = line.rstrip(b"\n")
            if line in asked:
                there.add(line)
            # A method's symbol, -[Class selector]: a method whose selector string the cache does not keep
            # by itself (a direct method's) is still Apple's, by its class and its name.
            if line[:2] in (b"-[", b"+[") and line[-1:] == b"]" and b" " in line:
                cls, _, sel = line[2:-1].partition(b" ")
                cls = cls.split(b"(", 1)[0]
                if sel in asked:
                    there.add(sel)
                if cls in asked:
                    there.add(cls)
        if strings.wait() != 0:
            raise RuntimeError(f"strings could not read the shared cache: {', '.join(map(str, caches))}")
        known.update({w.decode(): w in there for w in asked})
        CACHE.mkdir(parents=True, exist_ok=True)
        kept.write_text(json.dumps(known, sort_keys=True, indent=0))
    return {w for w in words if known.get(w)}


# ---- which names count

# What the compiler and the linker import on the code's behalf, which no header
# declares because nobody calls it by name: ARC's and the blocks' entries, the
# synthesized accessors', the stack guard's, the Swift runtime and the C++
# library (by their prefixes).
_EMITTED = frozenset("""
    objc_alloc objc_alloc_init objc_autorelease objc_autoreleasePoolPop objc_autoreleasePoolPush
    objc_autoreleaseReturnValue objc_claimAutoreleasedReturnValue objc_copyWeak objc_destroyWeak objc_initWeak
    objc_loadWeakRetained objc_moveWeak objc_msgSendSuper2 objc_opt_class objc_opt_isKindOfClass objc_opt_new
    objc_opt_respondsToSelector objc_opt_self objc_release objc_retain objc_retainAutorelease
    objc_retainAutoreleaseReturnValue objc_retainAutoreleasedReturnValue objc_retainBlock objc_storeStrong
    objc_storeWeak objc_unsafeClaimAutoreleasedReturnValue objc_getProperty objc_setProperty_atomic
    objc_setProperty_atomic_copy objc_setProperty_nonatomic objc_setProperty_nonatomic_copy objc_copyStruct
    objc_copyCppObjectAtomic objc_begin_catch objc_end_catch objc_exception_rethrow objc_terminate
    __objc_personality_v0 _objc_empty_cache __CFConstantStringClassReference _NSConcreteGlobalBlock
    _NSConcreteStackBlock _Block_object_assign _Block_object_dispose __stack_chk_fail __stack_chk_guard
    __chkstk_darwin dyld_stub_binder __dso_handle _tlv_bootstrap __sincos_stret __sincosf_stret __exp10
    __exp10f __bzero __memcpy_chk __memmove_chk __memset_chk __strcpy_chk __strcat_chk __strncpy_chk
    __strncat_chk __sprintf_chk __snprintf_chk __vsprintf_chk __vsnprintf_chk __stpcpy_chk __stpncpy_chk
    __strlcpy_chk __strlcat_chk __memccpy_chk objc_allocWithZone OBJC_EHTYPE_id __NSArray0__struct
    __NSDictionary0__struct __kCFBooleanTrue __kCFBooleanFalse _availability_version_check __divti3 __udivti3
    __modti3 __umodti3 __powidf2 __powisf2 __atomic_load __atomic_store __atomic_exchange
    __atomic_compare_exchange __dynamic_cast __gcc_personality_v0
""".split())
_EMITTED_PREFIXES = ("$s", "$S", "_T0", "swift_", "_swift", "__swift", "objc_retain_x", "objc_release_x",
                     "__cxa_", "__gxx_", "_Unwind_", "_ZNSt3__1", "_ZNKSt3__1", "_ZSt", "_ZTVN10__cxxabiv1",
                     "_ZTISt", "_ZTVSt", "_ZTSSt", "_ZTINSt", "_ZTVNSt", "_ZTSNSt", "_ZdlPv", "_ZdaPv", "_Znwm",
                     "_Znam", "_ZNSt", "_ZNKSt")
# The C++ ABI's type information of a fundamental type (`_ZTIi`, `_ZTIPKc`), and a type's name as the C++
# library's type information spells it (`NSt3__112system_errorE`).
_LIBRARY = re.compile(r"^_ZT[ISV]P?K?[a-z]$|^N?St3__1")
# The classes the compiler makes a constant literal of (@[...], @{...}, @1), and Swift's, by their mangled names.
_EMITTED_CLASSES = re.compile(r"^NSConstant(?:Array|Dictionary|IntegerNumber|FloatNumber|DoubleNumber)$|^_Tt")

# A C string is taken for a name when it is shaped as one: a selector with its
# colons, a name that begins with an underscore, or one in camel case. A word of
# one case alone -- "error", "Default" -- is too often only a word.
_SHAPE = re.compile(r"^(?:[A-Za-z_]\w*(?::\w*)*:|_+[A-Za-z]\w*|[a-z]+[A-Z]\w*|[A-Z]{2,}[a-z]\w*"
                    r"|[A-Z][a-z0-9]+[A-Z]\w*|[a-z][a-z0-9]*(?:_[a-z0-9]+)+)$")
_IDENTIFIER = re.compile(r"^[A-Za-z_$][\w$]*(?::[\w$]*)*$")


def imported_name(symbol: str) -> str | None:
    """What an imported symbol is a name of -- the class `_OBJC_CLASS_$_X` is, the C name a symbol is less
    its underscore and any `$VARIANT` -- or None for what the compiler imports (_EMITTED)."""
    for kind in ("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_EHTYPE_$_"):
        if symbol.startswith(kind):
            name = symbol[len(kind):]
            return None if _EMITTED_CLASSES.match(name) else name
    name = symbol[1:] if symbol.startswith("_") else symbol
    name = name.split("$", 1)[0] if not name.startswith("$") else name
    if not name or name in _EMITTED or name.startswith(_EMITTED_PREFIXES) or _LIBRARY.match(name):
        return None
    return name


def noise() -> dict[str, str]:
    """tests/data/apple-nonpublic-noise.txt: names that match without naming an API, each with why."""
    out = {}
    if NOISE.is_file():
        for line in NOISE.read_text().split("\n"):
            if line.strip() and not line.startswith("#"):
                name, _, why = line.partition(" ")
                out[name] = why.strip()
    return out


def nonpublic(app: Path, public: Published, rt: dict) -> tuple[dict[str, set[str]], set[str]]:
    """The names of Apple's in the app that the SDK does not declare, with where each is, and the noise
    list's names that matched."""
    found: dict[str, set[str]] = {}
    for binary in _binaries(app):
        for name, places in binary_names(binary).items():
            found.setdefault(name, set()).update(places)
    return classify(found, public, rt)


def classify(found: dict[str, set[str]], public: Published, rt: dict) -> tuple[dict[str, set[str]], set[str]]:
    """Of a binary's strings and where each is (binary_names), Apple's names the SDK does not declare, and
    the noise list's names that matched."""
    named: dict[str, set[str]] = {}
    for name, places in found.items():
        if "import" in places:
            c = imported_name(name)
            if c is not None and c not in public.names:
                named.setdefault(c, set()).add("import")
            places = places - {"import"}
        # A string that is the symbol of what the compiler or the C++ library imports -- a guest's import the
        # bridge answers, by its symbol -- is no more Apple's API than the import is.
        if places == {"string"} and (name.startswith("_") and imported_name(name) is None or _LIBRARY.match(name)):
            continue
        if places and len(name) >= 4 and _IDENTIFIER.match(name) and not public.has(name):
            if places != {"string"} or _SHAPE.match(name):
                named.setdefault(name, set()).update(places)
    # An import is Apple's by where it is bound. Any other name is Apple's if the shared cache has it -- or
    # has it as a symbol, for a C string that names a function to look up.
    others = {n for n, p in named.items() if "import" not in p}
    symbols = {"_" + n for n in others
               if named[n] == {"string"} and ":" not in n and (n.lstrip("_")[:1].isupper() or "_" in n.strip("_"))}
    apple = apple_has(others | symbols, rt)
    result = {}
    for n, p in named.items():
        if p == {"ivar"}:
            # An instance variable of the launcher's own class is its own, whatever Apple's are called.
            continue
        if "import" in p or n in apple or "_" + n in symbols and "_" + n in apple:
            result[n] = p
    listed = noise()
    matched = {n for n in result if n in listed}
    return {n: p for n, p in result.items() if n not in listed}, matched


# ---- the published build, and the record


def published_launchers(build: Path = ROOT / "build") -> list[Path]:
    """The launchers Xcode built in the configuration Release-JIT under build/, for the simulator or a device,
    newest first: in build/xcode or a DerivedData of their own there, and in tools/make_ipa.sh's,
    build/ipa/derived, a level further down. Release's, the App Store's build, are not among them, nor is
    the add-on's host, which tools/make_addon.sh builds in that configuration too."""
    found = [p for pattern in ("*/Build/Products/Release-JIT-iphone*/ios32.app",
                               "*/*/Build/Products/Release-JIT-iphone*/ios32.app")
             for p in build.glob(pattern) if (p / "ios32").is_file() and not _is_the_addons(p)]
    return sorted(found, key=lambda p: (p / "ios32").stat().st_mtime, reverse=True)


def _is_the_addons(app: Path) -> bool:
    """Whether a built launcher is the add-on's host: a library (MH_DYLIB), which each app's program loads."""
    with open(app / app.stem, "rb") as f:
        head = f.read(16)
    return len(head) == 16 and struct.unpack("<IiiI", head)[::3] == (0xFEEDFACF, 6)


def not_the_published(app: Path) -> str | None:
    """Why a built launcher is not the published build, the .ipa's, or None when it is. The JIT's build is
    told by its Info.plist, which is ios32/Info-JIT.plist's (a key only that file has), the add-on's by
    being a library, and the crawler's by a class the crawler's Objective-C defines (the files
    IOS32_CRAWLER_NOT_BUILT_0 leaves out)."""
    if _is_the_addons(app):
        return "it is the add-on's host (IOS32_ADDON=1)"
    plain = plistlib.load(open(ROOT / "ios32/Info.plist", "rb"))
    jit = plistlib.load(open(ROOT / "ios32/Info-JIT.plist", "rb"))
    built = plistlib.load(open(app / "Info.plist", "rb"))
    if not any(k in built for k in set(jit) - set(plain)):
        return "it has no JIT (IOS32_JIT=0): the App Store's build"
    pbx = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    files = re.search(r'IOS32_CRAWLER_NOT_BUILT_0 = "([^"]*)"', pbx)
    classes = set()
    for name in (files[1].split() if files else []):
        source = ROOT / "ios32" / name
        if source.suffix == ".m" and source.is_file():
            classes |= set(re.findall(r"@implementation\s+(\w+)", source.read_text()))
    if not classes:
        return "the crawler's classes cannot be told from the project"
    for binary in _binaries(app):
        if classes & set(_MachO(binary.read_bytes()).strings("__objc_classname").values()):
            return "it has the crawler (IOS32_CRAWLER=1)"
    return None


def _binaries(app: Path) -> list[Path]:
    """What of a built launcher is its code: the executable, and ios32.debug.dylib beside it in a Debug build."""
    return [b for b in (app / app.stem, app / f"{app.stem}.debug.dylib") if b.is_file()]


_HEADER = """\
# Apple's names the published build of the launcher, the .ipa with the JIT, carries that the iOS SDK
# does not declare.
#
# tools/nonpublic.py record writes this file from a launcher built in Release-JIT (tools/make_ipa.sh's
# build, with no crawler), and the suite holds the newest such build to it, line for line
# (check_the_launcher_names_of_apples_only_what_the_record_lists). A name that comes or goes is a change
# whose commit says why (AGENTS.md, "APIs Apple does not publish"). How a name is found, and what it cannot
# see, is in docs/architecture.md, "Apple's names the launcher carries".
#
# A line is a name and where in the binary it is: import (a symbol it imports, as its C name or class),
# sends (a selector its code refers to), defines (a method of its own classes), protocol (a method of a
# protocol it carries), property (a property of its own), ivar (an instance variable of its own, where the
# name is somewhere else too), selector (any other of __objc_methname), class (__objc_classname) and string
# (a C string).
"""


def record_text(found: dict[str, set[str]], public_from: str, apple_from: str) -> str:
    lines = [f"{n}  {','.join(p for p in PLACES if p in found[n])}" for n in sorted(found)]
    return (_HEADER + f"#\n# The SDK: {public_from}. The runtime: {apple_from}.\n\n" + "\n".join(lines) + "\n")


def read_record(path: Path = RECORD) -> dict[str, str]:
    out = {}
    if path.is_file():
        for line in path.read_text().split("\n"):
            if line.strip() and not line.startswith("#"):
                name, _, places = line.partition("  ")
                out[name] = places.strip()
    return out


def differences(found: dict[str, set[str]], recorded: dict[str, str]) -> list[str]:
    """What the record does not say of the launcher: a name come, a name gone, a name found elsewhere."""
    now = {n: ",".join(p for p in PLACES if p in places) for n, places in found.items()}
    out = [f"+ {n}  {now[n]}" for n in sorted(set(now) - set(recorded))]
    out += [f"- {n}  {recorded[n]}" for n in sorted(set(recorded) - set(now))]
    out += [f"~ {n}  {recorded[n]} -> {now[n]}" for n in sorted(set(now) & set(recorded)) if now[n] != recorded[n]]
    return out


def survey(app: Path) -> tuple[dict[str, set[str]], set[str], str, str] | str:
    """The app's names (nonpublic), the noise list's that matched, and which SDK and runtime said so; or why
    they cannot be told here."""
    path = sdk()
    if path is None:
        return "no iPhoneOS SDK (xcrun --sdk iphoneos)"
    rt = runtime(json.loads((path / "SDKSettings.json").read_text()).get("Version"))
    if rt is None:
        return "no iOS simulator runtime with its shared cache (xcrun simctl list runtimes)"
    found, matched = nonpublic(app, public_names(path), rt)
    return found, matched, sdk_version(path), runtime_name(rt)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("list", "record", "check"))
    parser.add_argument("app", nargs="?", type=Path,
                        help="a built ios32.app (the newest Release-JIT one if left out)")
    args = parser.parse_args(argv)
    app = args.app
    if app is None:
        apps = published_launchers()
        if not apps:
            print("no launcher built in Release-JIT under build/: tools/make_ipa.sh", file=sys.stderr)
            return 2
        app = apps[0]
    app = app.resolve()
    why = not_the_published(app)
    if why and args.command != "list":
        print(f"{app}: not the published build: {why}", file=sys.stderr)
        return 2
    said = survey(app)
    if isinstance(said, str):
        print(said, file=sys.stderr)
        return 2
    found, matched, public_from, apple_from = said
    stale = sorted(set(noise()) - matched)
    if args.command == "list":
        for n in sorted(found):
            print(f"{n}  {','.join(p for p in PLACES if p in found[n])}")
        print(f"{len(found)} names; {len(matched)} of the noise list's matched", file=sys.stderr)
        return 0
    if args.command == "record":
        RECORD.write_text(record_text(found, public_from, apple_from))
        print(f"{RECORD.relative_to(ROOT)}: {len(found)} names, from {app}", file=sys.stderr)
        for n in stale:
            print(f"  {NOISE.relative_to(ROOT)} lists {n}, which the launcher no longer has", file=sys.stderr)
        return 0
    made_with = f"The SDK: {public_from}. The runtime: {apple_from}."
    if RECORD.is_file() and f"# {made_with}" not in RECORD.read_text():
        print(f"(the record was made with another SDK or runtime than this Mac's -- {made_with} -- which can move "
              "a name in or out of it with no change to the code)", file=sys.stderr)
    diff = differences(found, read_record())
    for line in diff:
        print(line)
    for n in stale:
        print(f"! {n}  listed as noise, and the launcher no longer has it")
    return 1 if diff or stale else 0


if __name__ == "__main__":
    sys.exit(main())

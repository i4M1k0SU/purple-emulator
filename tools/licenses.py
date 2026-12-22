#!/usr/bin/env python3
"""The licences of what the app is made of: the data of the licence screen, and whether it is stale.

licenses/licenses.toml lists every part of the app that someone else wrote -- the vendored C under
third_party/, the guest libraries the bundle ships, the crates rust/Cargo.lock pins -- with the
licence each is used under and where its text is read from. This copies each text into
licenses/<id>.txt and writes ios32/LicenseTexts.swift from those copies, which the app compiles
(the project's ios32 folder is synchronised with the file system, so the file needs no entry in the
project). The manifest's head says what an entry has.

    python3.14 tools/licenses.py            says what is stale; exit 1 if anything is
    python3.14 tools/licenses.py --write    copies the texts and writes the Swift, then says what
                                            is still missing (an entry for a new dependency is the
                                            manifest's to add by hand)

It takes Python 3.11 or later, for tomllib; the python3 macOS comes with is older, so it is run as
the tests are, with python3.14.

Stale is: no entry of the app's own, or one that is not the first, or whose texts are not
LICENSE-APPSTORE.md, TRADEMARKS.md and LICENSE, in that order; a LICENSE that is not the GNU GPL
version 3 as the FSF publishes it (by its MD5); a crate in Cargo.lock that is not ours, a folder under third_party/, a .guestlib in
ios32/GuestLibraries/ or a library OTHER_LDFLAGS links by its path that no entry covers or says it builds; a library
or framework OTHER_LDFLAGS names that the manifest's [system] list does not, or the other way round;
an entry whose text is missing, or is not its source's any more; a crate whose published licence is
not what the entry says it is offered under; and a Swift file that is not what the texts make. The
suite holds the tree to it (tests/checks/licenses.py).

A crate's text is read from cargo's own copy of its source, $CARGO_HOME/registry/src/*/, which a
build of the Rust core fills (offline: nothing here fetches anything).

The Rust standard library's notices are narrowed to the crates std is built with for the targets its
entry names, and that is the toolchain's to say: the toolchain rust-toolchain.toml names is asked for
its sysroot (`rustc --print sysroot`, with rustup told to install nothing), whose lib/rustlib/<target>/lib/
has the standard library each target is built with and whose lib/rustlib/src/rust/library/ (the
rust-src component) has the library's Cargo.lock and the source of the crates it vendors. Where any
of those is not there, the entry's text cannot be made, and this says which is missing.
"""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import subprocess
import sys
import textwrap
from dataclasses import dataclass
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # before Python 3.11, which macOS's own python3 is
    raise SystemExit("tools/licenses.py reads TOML, which takes Python 3.11 or later: "
                     "python3.14 tools/licenses.py") from None

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = "licenses/licenses.toml"
TEXTS = "licenses"
SWIFT = "ios32/LicenseTexts.swift"
LOCK = "rust/Cargo.lock"
PROJECT = "ios32.xcodeproj/project.pbxproj"
GUEST_LIBRARIES = "ios32/GuestLibraries"

# The app's own licence: GPL-3.0-only, with an additional permission for the App Store that its
# maintainer alone holds, and a note that the names and the icon are not licensed. Its entry shows
# the three files in this order -- the permission, the names, the GPL -- and LICENSE is the GPL's
# text as the FSF publishes it, which is never edited: its MD5 is held here (and by the suite).
OWN_TEXTS = ["LICENSE-APPSTORE.md", "TRADEMARKS.md", "LICENSE"]
GPL3_MD5 = "d32239bcb673463ab874e80d47fae504"

KEYS = {"id", "name", "version", "license", "license_name", "offered", "why", "crate", "covers", "built", "used",
        "texts", "own", "rustc", "std_for", "std_unlinked"}
# Where a library built from a folder under third_party/ is put (the Makefile's THIRD_PARTY): what an entry's `built`
# names, and nothing a clone has until it is built.
BUILT = "build/third_party"
SOURCE_KEYS = {"path", "crate_file", "from", "to", "condense", "heading"}
# Where the toolchain's sysroot keeps the standard library's source (the rust-src component): its
# Cargo.lock and, under vendor/, the crates it depends on.
LIBRARY = "lib/rustlib/src/rust/library"
# The sources of texts kept in the repository because nothing else has them: licenses/sources/. Every file
# there is some entry's source.
SOURCES = "licenses/sources"


class Unreadable(Exception):
    """A text's source that is not there, or not where the manifest says."""


@dataclass
class Component:
    id: str
    name: str
    version: str
    license: str
    license_name: str | None
    offered: str | None
    crate: str | None
    covers: list[str]
    built: list[str]
    texts: list[dict]
    own: bool
    rustc: str | None
    std_for: list[str]
    std_unlinked: dict[str, str]


def cargo_home() -> Path:
    return Path(os.environ.get("CARGO_HOME") or Path.home() / ".cargo")


def external_crates(root: Path) -> dict[str, list[str]]:
    """The packages of Cargo.lock that come from a registry, each with its versions."""
    lock = tomllib.loads((root / LOCK).read_text())
    crates: dict[str, list[str]] = {}
    for package in lock.get("package", []):
        if "source" in package:
            crates.setdefault(package["name"], []).append(package["version"])
    return crates


def crate_dir(name: str, version: str, home: Path) -> Path | None:
    """cargo's copy of a crate's source, or None where no build has fetched it."""
    found = sorted((home / "registry/src").glob(f"*/{name}-{version}"))
    return found[0] if found else None


def alternatives(expression: str) -> list[str]:
    """The licences an SPDX expression offers a choice of: "MIT OR Apache-2.0" is two."""
    return [part.strip().strip("()") for part in expression.replace("/", " OR ").split(" OR ")]


def load(root: Path) -> tuple[list[Component], dict, list[str]]:
    """The manifest's components and its [system] table, and what is wrong with how it is written."""
    data = tomllib.loads((root / MANIFEST).read_text())
    wrong: list[str] = []
    crates = external_crates(root)
    components = []
    for n, raw in enumerate(data.get("component", [])):
        who = raw.get("id", f"component {n + 1}")
        unknown = sorted(set(raw) - KEYS)
        if unknown:
            wrong.append(f"{MANIFEST}: {who} has keys this does not know: {', '.join(unknown)}")
        for key in ("id", "name", "license", "used", "texts"):
            if not raw.get(key):
                wrong.append(f"{MANIFEST}: {who} has no {key}")
        if not re.fullmatch(r"[A-Za-z0-9._-]+", str(raw.get("id", "-"))):
            wrong.append(f"{MANIFEST}: {who}: an id is a file name of letters, digits, '.', '_' and '-'")
        crate = raw.get("crate")
        version = raw.get("version", "")
        if crate:
            if "version" in raw:
                wrong.append(f"{MANIFEST}: {who} is a crate, whose version is rust/Cargo.lock's: drop `version`")
            if "covers" in raw or "built" in raw:
                wrong.append(f"{MANIFEST}: {who} is a crate, which covers itself: drop `covers` and `built`")
            versions = crates.get(crate, [])
            if len(versions) > 1:
                wrong.append(f"{LOCK} has {crate} at {', '.join(versions)}, and an entry is one version")
            version = versions[0] if versions else ""
        elif not version and not raw.get("own"):
            wrong.append(f"{MANIFEST}: {who} has no version")
        built = raw.get("built", [])
        if not (isinstance(built, list) and all(isinstance(b, str) and b.startswith(BUILT + "/") for b in built)):
            wrong.append(f"{MANIFEST}: {who}: `built` lists libraries under {BUILT}/, the Makefile's, by their paths")
        if built and not raw.get("covers"):
            wrong.append(f"{MANIFEST}: {who} says it builds {', '.join(map(str, built))} and covers no source to "
                         "build them from")
        if raw.get("offered") and not raw.get("why"):
            wrong.append(f"{MANIFEST}: {who} is offered under {raw['offered']} and does not say why {raw.get('license')}")
        if raw.get("offered") and raw.get("license") not in alternatives(raw["offered"]):
            wrong.append(f"{MANIFEST}: {who} is used under {raw.get('license')}, "
                         f"which is not one of {raw['offered']}")
        for text in raw.get("texts", []):
            odd = sorted(set(text) - SOURCE_KEYS)
            if odd or ("path" in text) == ("crate_file" in text) or ("from" in text) != ("to" in text):
                wrong.append(f"{MANIFEST}: {who}: a text is a `path` or a `crate_file`, with `from` and `to` "
                             f"or neither: {text}")
            if "crate_file" in text and not crate:
                wrong.append(f"{MANIFEST}: {who} reads a crate_file and is not a crate")
            if text.get("condense", "rust-copyright") != "rust-copyright":
                wrong.append(f"{MANIFEST}: {who}: the one way a text is condensed is \"rust-copyright\"")
            if "heading" in text and not (isinstance(text["heading"], str) and text["heading"].strip()
                                          and "\n" not in text["heading"]):
                wrong.append(f"{MANIFEST}: {who}: a text's heading is one line of words: {text}")
        # The standard library's notices are narrowed to what std is built with for some targets, and
        # every crate their standard library has that std does not depend on is named, with why.
        std_for = raw.get("std_for", [])
        std_unlinked = raw.get("std_unlinked", {})
        condensed = any("condense" in t for t in raw.get("texts", []))
        if condensed and not (std_for and isinstance(std_for, list) and all(isinstance(t, str) for t in std_for)):
            wrong.append(f"{MANIFEST}: {who}: its notices are narrowed to the crates std is built with for the "
                         "targets `std_for` names: name them")
        if condensed and not (isinstance(std_unlinked, dict)
                              and all(isinstance(v, str) and v.strip() for v in std_unlinked.values())):
            wrong.append(f"{MANIFEST}: {who}: `std_unlinked` names each crate of the targets' standard library "
                         "that std does not depend on, with why the app does not carry it")
        if not condensed and ("std_for" in raw or "std_unlinked" in raw):
            wrong.append(f"{MANIFEST}: {who} has `std_for` or `std_unlinked` and no notices to narrow")
        components.append(Component(id=str(raw.get("id", "")), name=str(raw.get("name", "")), version=version,
                                    license=str(raw.get("license", "")), license_name=raw.get("license_name"),
                                    offered=raw.get("offered"),
                                    crate=crate, covers=list(raw.get("covers", [])),
                                    built=list(built) if isinstance(built, list) else [],
                                    texts=list(raw.get("texts", [])),
                                    own=bool(raw.get("own", False)), rustc=raw.get("rustc"),
                                    std_for=list(std_for) if isinstance(std_for, list) else [],
                                    std_unlinked=dict(std_unlinked) if isinstance(std_unlinked, dict) else {}))
    ids = [c.id for c in components]
    for twice in sorted({i for i in ids if ids.count(i) > 1}):
        wrong.append(f"{MANIFEST}: two entries are {twice}")
    owns = [c.id for c in components if c.own]
    if len(owns) > 1:
        wrong.append(f"{MANIFEST}: the app has one licence of its own, and {', '.join(owns)} each say they are it")
    return components, data.get("system", {}), wrong


def read_source(root: Path, component: Component, text: dict, home: Path, sysroot: Path | None = None) -> str:
    """One of a component's texts, as its source has it now. `sysroot` is the Rust toolchain's, asked of
    rustc where it is not given."""
    if "path" in text:
        where = root / text["path"]
        name = text["path"]
    else:
        directory = crate_dir(component.crate or "", component.version, home)
        if directory is None:
            raise Unreadable(f"{component.crate} {component.version} is not in cargo's registry under {home} "
                             "(a build of the Rust core fetches it)")
        where = directory / text["crate_file"]
        name = str(where)
    try:
        body = where.read_text(encoding="utf-8").replace("\r\n", "\n")
    except OSError as e:
        raise Unreadable(f"{name}: {e.strerror or e}") from None
    if "from" in text:
        lines = body.splitlines(keepends=True)
        first = next((k for k, line in enumerate(lines) if text["from"] in line), None)
        if first is None:
            raise Unreadable(f"{name} has no line with {text['from']!r}")
        last = next((k for k in range(first, len(lines)) if text["to"] in lines[k]), None)
        if last is None:
            raise Unreadable(f"{name} has no line with {text['to']!r} after {text['from']!r}")
        body = textwrap.dedent("".join(lines[first:last + 1]))
    if "condense" in text:
        std = std_crates(root, component, sysroot)
        narrowed, supplied = narrow_rust_copyright(body, name, std)
        body = condense_rust_copyright(narrowed, name, rust_copyright_intro(std, supplied))
    if "heading" in text:
        body = f"== {text['heading']} ==\n\n{body}"
    return body


# The Rust standard library's notices, narrowed to what the app carries.
#
# The toolchain's COPYRIGHT-library lists, after the library's own terms and the in-tree files under
# others, a section ("📦 name-version") for every crate of the library's workspace and of the tools
# that make its source, for every target and feature: clap and regex, SGX's fortanix-sgx-abi, UEFI's
# r-efi, wasm's and Hermit's. A static library carries only what std is built with for its target:
# the crates std depends on in the library's Cargo.lock -- which has every target's and every
# feature's -- that the toolchain's standard library for the target has (lib/rustlib/<target>/lib/,
# only what was built), at the version that lock pins; where COPYRIGHT-library lists a crate at
# several versions, that one. Every crate of that standard library that std does not depend on is the
# manifest's to name in `std_unlinked`, with why the app does not carry it (the test harness,
# proc_macro, the profiler's runtime). One it does not name stops this, so that a crate a new
# toolchain brings is looked at rather than left out, and so does a name it gives that std depends
# on. A crate std is built with that COPYRIGHT-library does not list -- in 1.100.1 the ones std's
# `backtrace` feature brings in, addr2line, object and miniz_oxide, and through them adler2 and
# memchr 2.8.3 -- is given from the toolchain's copy of its source, library/vendor/<name>-<version>/,
# in COPYRIGHT-library's layout: its crates.io address, the authors and licence its Cargo.toml gives,
# a line saying where it is from, and its licence files. The head -- the short and longer versions and
# the in-tree files -- is kept whole.


@dataclass
class StdCrates:
    """What the Rust standard library is built with for some targets, as the toolchain says."""
    targets: list[str]
    vendor: Path                    # the toolchain's copy of the crates the library depends on
    linked: list[tuple[str, str]]   # the crates.io crates std is built with: (name, version), sorted


CRATE_HEADING = re.compile(r"📦 (.+?)-(\d+\.\d+\.\d+\S*)")
VENDOR_NOTICE = re.compile(r"(?i)(?:un)?licen[cs]e|copying|copyright|notice|authors")


def _crate_name(name: str) -> str:
    """A package's name as rustc writes the crate: '-' is '_'. A name is compared in this form."""
    return name.replace("-", "_")


def _and(words: list[str]) -> str:
    return words[0] if len(words) == 1 else f"{', '.join(words[:-1])} and {words[-1]}"


def toolchain_sysroot(root: Path) -> Path | None:
    """`rustc --print sysroot` of the toolchain rust-toolchain.toml names, or None where there is no rustc to
    ask. As for the version, rustup is told not to install anything."""
    rustc = shutil.which("rustc") or str(cargo_home() / "bin/rustc")
    try:
        ran = subprocess.run([rustc, "--print", "sysroot"], cwd=root, capture_output=True, text=True, timeout=60,
                             env={**os.environ, "RUSTUP_AUTO_INSTALL": "0"})
    except (OSError, subprocess.TimeoutExpired):
        return None
    said = ran.stdout.strip()
    return Path(said) if ran.returncode == 0 and said else None


def sysroot_crates(sysroot: Path, target: str) -> set[str]:
    """The crates of the toolchain's standard library for `target`, by their lib<name>-<hash>.rlib (or .rmeta)."""
    lib = sysroot / "lib/rustlib" / target / "lib"
    if not lib.is_dir():
        raise Unreadable(f"the toolchain has no standard library for {target}: {lib} is not there "
                         f"(rustup target add {target})")
    names = {m[1] for p in lib.iterdir() if (m := re.fullmatch(r"lib(\w+)-[0-9a-f]+\.(?:rlib|rmeta)", p.name))}
    if not names:
        raise Unreadable(f"{lib} has no crate (lib<name>-<hash>.rlib) in it")
    return names


def std_dependencies(lock: str, where: str) -> list[dict]:
    """The packages of the library's Cargo.lock that std depends on, through any number of others, and std."""
    by_name: dict[str, list[dict]] = {}
    for package in tomllib.loads(lock).get("package", []):
        by_name.setdefault(package["name"], []).append(package)

    def one(dependency: str) -> dict:
        name, *version = dependency.split()
        found = [p for p in by_name.get(name, []) if not version or p["version"] == version[0]]
        if len(found) != 1:
            raise Unreadable(f"{where} has {len(found)} packages for {dependency!r}, and std's dependencies are "
                             "read from it")
        return found[0]
    reached: dict[tuple[str, str], dict] = {}
    todo = [one("std")]
    while todo:
        package = todo.pop()
        if (package["name"], package["version"]) not in reached:
            reached[(package["name"], package["version"])] = package
            todo += [one(d) for d in package.get("dependencies", [])]
    return list(reached.values())


def std_crates(root: Path, component: Component, sysroot: Path | None = None) -> StdCrates:
    """The crates.io crates std is built with for the targets `component.std_for` names; see above."""
    targets = component.std_for
    sysroot = sysroot or toolchain_sysroot(root)
    if sysroot is None:
        raise Unreadable(f"there is no rustc to ask for its sysroot, whose standard library for {_and(targets)} says "
                         "which crates std is built with (the toolchain rust-toolchain.toml names)")
    lock = sysroot / LIBRARY / "Cargo.lock"
    try:
        dependencies = std_dependencies(lock.read_text(encoding="utf-8"), str(lock))
    except OSError:
        raise Unreadable(f"{lock} is not there: it says which crates std depends on, at which versions, and is the "
                         "rust-src component's (rustup component add rust-src)") from None
    except tomllib.TOMLDecodeError as e:
        raise Unreadable(f"{lock} cannot be read: {e}") from None
    reached = {_crate_name(p["name"]) for p in dependencies}
    unlinked = {_crate_name(n): n for n in component.std_unlinked}
    built: set[str] = set()
    wrong = []
    for target in targets:
        names = sysroot_crates(sysroot, target)
        built |= names
        wrong += [f"the toolchain's standard library for {target} has {n}, which std does not depend on (the "
                  f"library's Cargo.lock) and {MANIFEST}'s {component.id} does not name in `std_unlinked`: say "
                  "whether the app carries it" for n in sorted(names - reached - set(unlinked))]
    wrong += [f"{MANIFEST}'s {component.id} names {unlinked[n]} in `std_unlinked`, and std depends on it (the "
              "library's Cargo.lock)" for n in sorted(set(unlinked) & reached)]
    wrong += [f"{MANIFEST}'s {component.id} names {unlinked[n]} in `std_unlinked`, and the standard library for "
              f"{_and(targets)} has no such crate" for n in sorted(set(unlinked) - reached - built)]
    if wrong:
        raise Unreadable("; ".join(wrong))
    return StdCrates(targets=list(targets), vendor=sysroot / LIBRARY / "vendor",
                     linked=sorted((p["name"], p["version"]) for p in dependencies
                                   if "source" in p and _crate_name(p["name"]) in built))


def vendor_section(std: StdCrates, crate: str, version: str, name: str) -> list[str]:
    """A crate's section in COPYRIGHT-library's layout, made from the toolchain's library/vendor/ copy of it."""
    directory = std.vendor / f"{crate}-{version}"
    try:
        package = tomllib.loads((directory / "Cargo.toml").read_text(encoding="utf-8")).get("package", {})
        files = sorted(p for p in directory.iterdir() if p.is_file() and VENDOR_NOTICE.match(p.name))
        notices = [(p.name, p.read_text(encoding="utf-8").replace("\r\n", "\n")) for p in files]
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as e:
        raise Unreadable(f"std is built with {crate} {version} for {_and(std.targets)}, which {name} does not list, "
                         f"and the toolchain's copy of it cannot be read: {directory}: "
                         f"{getattr(e, 'strerror', None) or e}") from None
    if not notices:
        raise Unreadable(f"std is built with {crate} {version} for {_and(std.targets)}, which {name} does not list, "
                         f"and the toolchain's copy of it, {directory}, has no licence file")
    out = [f"📦 {crate}-{version}", "", f"URL: https://crates.io/crates/{crate}/{version}", "",
           f"Authors: {', '.join(package.get('authors', []))}".rstrip(), "",
           f"License: {package.get('license', '')}".rstrip(), "",
           f"From: the toolchain's library/vendor/{crate}-{version}/, as COPYRIGHT-library does not list it", "",
           "Notices:", ""]
    for file, body in notices:
        out += [" " * 16 + file, ""] + _trim(body.split("\n")) + [""]
    return out


def narrow_rust_copyright(text: str, name: str, std: StdCrates) -> tuple[str, list[str]]:
    """COPYRIGHT-library's text with only the crates std is built with, each at its version, and which of them
    it does not list and were given from library/vendor/ ("name version"); see above."""
    lines = text.split("\n")
    first = next((k for k, line in enumerate(lines) if line.startswith("📦 ")), None)
    if first is None:
        raise Unreadable(f"{name} is not the toolchain's COPYRIGHT-library as text: it lists no crate")
    sections: dict[tuple[str, str], list[str]] = {}
    for line in lines[first:]:
        if line.startswith("📦 "):
            m = CRATE_HEADING.fullmatch(line)
            if m is None:
                raise Unreadable(f"{name} lists {line[2:]!r}, which is not a crate's name and version")
            if (_crate_name(m[1]), m[2]) in sections:
                raise Unreadable(f"{name} lists {line[2:]} twice")
            section = sections[(_crate_name(m[1]), m[2])] = [line]
        else:
            section.append(line)
    out, supplied = _trim(lines[:first]), []
    for crate, version in std.linked:
        section = sections.get((_crate_name(crate), version))
        if section is None:
            section = vendor_section(std, crate, version, name)
            supplied.append(f"{crate} {version}")
        out += [""] + _trim(section)
    return "\n".join(out) + "\n", supplied


def rust_copyright_intro(std: StdCrates, supplied: list[str]) -> list[str]:
    """What the condensed notices say of themselves first."""
    words = ("The notices of the Rust standard library and of the crates it is built with for iOS, from the "
             "toolchain's COPYRIGHT-library. Of the crates it lists, only those are kept that std depends on in the "
             f"library's Cargo.lock and that the toolchain's standard library for {_and(std.targets)} has, at the "
             "version that lock pins")
    if supplied:
        words += (f"; {_and(supplied)}, which it does not list, are given in its layout from the toolchain's own "
                  "copy of their source (library/vendor/)")
    words += (". Each notice keeps its own lines, and a licence's standard text that the notices repeat is printed "
              "once, at the end, where each of them points. The library's own code is used under the MIT licence; "
              "its text, and those of the other licences the in-tree files are under, follow these notices.")
    return textwrap.wrap(words, 100) + [""]


def in_tree_licences(text: str) -> list[str]:
    """The licences COPYRIGHT-library's in-tree files are under, by their SPDX ids, in the order it names them."""
    lines = text.split("\n")
    first = next((k for k, line in enumerate(lines) if line.startswith("📦 ")), len(lines))
    starts = [k for k, line in enumerate(lines[:first]) if line.strip() == "In-tree files"]
    ids: list[str] = []
    for line in lines[starts[-1] if starts else first:first]:
        if line.startswith("License:"):
            for word in re.split(r"[\s()]+", line[len("License:"):]):
                if word and word not in ("AND", "OR", "WITH") and word not in ids:
                    ids.append(word)
    return ids


# The Rust standard library's notices, condensed.
#
# The toolchain's share/doc/rust/COPYRIGHT-library.html (kept as text, licenses/sources/rust-std/) is
# 1.4 MB: the library's own terms and the parts of it under others, then every crate it lists, each
# with the files of its notices -- and most of those files are the same licence's standard text
# again, the Apache License alone some 120 times, and most of the crates the narrowing above leaves
# still give it and the MIT licence's each. What a notice asks to go with a copy
# is its copyright lines and the licence's text, and the text once is the text. So each notice keeps
# every line of its own -- the crate's name, address, authors and licence, the notice's file name and
# whatever its file says before the licence's standard text begins, which is where its copyright
# lines and statements are -- and the standard text is printed once, at the end, where the notice
# points to it. Texts are the same when their words are, whitespace aside; one that differs in a
# word is another text, printed once in its turn. Of the Apache License, the terms are compared up
# to END OF TERMS AND CONDITIONS; the appendix after them, the instructions for applying the
# licence, is left out where it is the template (or the start of it) with no name filled in, and
# kept, with the notice, where a name is; what follows the appendix (the LLVM exception) is a text of
# its own.

NOTICE_FILE = re.compile(r"^ {16}([A-Za-z0-9._-]+)$")
LICENCE_STARTS = [
    ("MIT", re.compile(r"^\s*Permission is hereby granted, free of charge")),
    ("Apache-2.0", re.compile(r"^\s*Apache License\s*$")),
    ("Unlicense", re.compile(r"^\s*This is free and unencumbered software")),
    ("BSL-1.0", re.compile(r"^\s*Boost Software License")),
    ("Zlib", re.compile(r"^\s*This software is provided 'as-is'")),
    ("BSD", re.compile(r"^\s*Redistribution and use in source and binary forms")),
]
APACHE_APPENDIX = (
    'APPENDIX: How to apply the Apache License to your work. To apply the Apache License to your work, attach '
    'the following boilerplate notice, with the fields enclosed by brackets "" replaced with your own '
    "identifying information. (Don't include the brackets!) The text should be enclosed in the appropriate "
    "comment syntax for the file format. We also recommend that a file or class name and description of purpose "
    'be included on the same "printed page" as the copyright notice for easier identification within '
    "third-party archives. Copyright yyyy name of copyright owner Licensed under the Apache License, Version 2.0 "
    '(the "License"); you may not use this file except in compliance with the License. You may obtain a copy '
    "of the License at http://www.apache.org/licenses/LICENSE-2.0 Unless required by applicable law or agreed "
    'to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT '
    "WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific "
    "language governing permissions and limitations under the License.")


def _words(lines: list[str]) -> str:
    return " ".join(" ".join(lines).split())


def _trim(lines: list[str]) -> list[str]:
    while lines and not lines[0].strip():
        lines = lines[1:]
    while lines and not lines[-1].strip():
        lines = lines[:-1]
    return lines


def condense_rust_copyright(text: str, name: str, intro: list[str]) -> str:
    """COPYRIGHT-library's text with each licence's standard text printed once, `intro` first; see above."""
    lines = text.split("\n")
    first = next((k for k, line in enumerate(lines) if line.startswith("📦 ")), None)
    if first is None or "Out-of-tree dependencies" not in text:
        raise Unreadable(f"{name} is not the toolchain's COPYRIGHT-library as text: it lists no crate")
    crates: list[list[str]] = []
    for line in lines[first:]:
        if line.startswith("📦 "):
            crates.append([line])
        else:
            crates[-1].append(line)
    texts: dict[str, tuple[str, list[str]]] = {}

    def label(kind: str, body: list[str]) -> str:
        key = _words(body)
        if key not in texts:
            if kind == "MIT" and "Data Files" in key:
                kind = "Unicode-3.0"
            seen = sum(1 for named, _ in texts.values() if named.split(",")[0] == kind)
            texts[key] = (kind if not seen else f"{kind}, variant {seen + 1}", textwrap.dedent("\n".join(body)).split("\n"))
        return texts[key][0]

    out = list(intro) + _trim(lines[:first])
    notices = 0
    for crate in crates:
        if "Notices:" not in crate:
            out += [""] + _trim(crate)
            continue
        at = crate.index("Notices:")
        out += [""] + _trim(crate[:at + 1])
        files: list[tuple[str, list[str]]] = []
        for line in crate[at + 1:]:
            m = NOTICE_FILE.match(line)
            if m:
                files.append((m[1], []))
            elif files:
                files[-1][1].append(line)
            elif line.strip():
                out.append(line)
        for file, body in files:
            notices += 1
            body = _trim(body)
            start = next(((kind, k) for k, line in enumerate(body) for kind, r in LICENCE_STARTS if r.match(line)),
                         None)
            out += ["", f"    {file}", ""]
            if start is None:
                out += body
                continue
            kind, k = start
            head, licence, tail = _trim(body[:k]), body[k:], []
            if kind == "Apache-2.0":
                end = next((j for j, line in enumerate(licence) if line.strip() == "END OF TERMS AND CONDITIONS"), None)
                if end is not None:
                    licence, tail = licence[:end + 1], _trim(licence[end + 1:])
            appendix: list[str] = []
            if tail and tail[0].strip().startswith("APPENDIX: How to apply"):
                stop = next((j for j, line in enumerate(tail) if "limitations under the License." in line),
                            len(tail) - 1)
                appendix, tail = tail[:stop + 1], _trim(tail[stop + 1:])
                # The template, whole or cut short, with no name filled in: instructions, not a notice.
                if APACHE_APPENDIX.startswith(re.sub(r"[\[\]{}]", "", _words(appendix)).replace("https://", "http://")):
                    appendix = []
            out += head + ([""] if head else []) + [f"[{label(kind, licence)}: its text is at the end]"]
            if appendix:
                out += [""] + appendix
            if tail:
                named = "LLVM-exception" if "LLVM Exceptions" in _words(tail) else f"{kind}, what follows its terms"
                out += ["", f"[{label(named, tail)}: its text is at the end]"]
    if not notices:
        raise Unreadable(f"{name} has crates and not one notice file under them")
    out += ["", "", "The licences' texts the notices above point to", ""]
    for named, body in texts.values():
        out += ["", f"== {named} ==", ""] + _trim(body)
    return "\n".join(out) + "\n"


def toolchain_version(root: Path) -> str | None:
    """`rustc --version` of the toolchain rust-toolchain.toml names, or None where there is no rustc to ask.

    rustup is told not to install a toolchain it does not have: this asks, and fetches nothing.
    """
    rustc = shutil.which("rustc") or str(cargo_home() / "bin/rustc")
    try:
        ran = subprocess.run([rustc, "--version"], cwd=root, capture_output=True, text=True, timeout=60,
                             env={**os.environ, "RUSTUP_AUTO_INSTALL": "0"})
    except (OSError, subprocess.TimeoutExpired):
        return None
    said = ran.stdout.strip()
    return said if ran.returncode == 0 and said.startswith("rustc ") else None


def expected_text(root: Path, component: Component, home: Path, sysroot: Path | None = None) -> str:
    """licenses/<id>.txt as the sources make it: the texts in order, a blank line apart."""
    parts = [read_source(root, component, text, home, sysroot).rstrip() for text in component.texts]
    return "\n\n".join(parts) + "\n"


def published_license(component: Component, home: Path) -> str | None:
    directory = crate_dir(component.crate or "", component.version, home)
    if directory is None:
        return None
    try:
        return tomllib.loads((directory / "Cargo.toml").read_text()).get("package", {}).get("license")
    except (OSError, tomllib.TOMLDecodeError):
        return None


def linked(root: Path) -> tuple[set[str], set[str], set[str]]:
    """What OTHER_LDFLAGS names, in every configuration and SDK: libraries by -l, frameworks, and paths."""
    project = (root / PROJECT).read_text()
    libraries, frameworks, paths = set(), set(), set()
    for block in re.findall(r'"?OTHER_LDFLAGS(?:\[[^\]]*\])?"? = \((.*?)\);', project, re.S):
        words = [w.strip().strip('"') for w in block.split(",")]
        words = [w for w in words if w]
        for k, word in enumerate(words):
            if word.startswith("-l"):
                libraries.add(word[2:])
            elif word == "-framework" and k + 1 < len(words):
                frameworks.add(words[k + 1])
            elif word.startswith("$(SRCROOT)/"):
                paths.add(word[len("$(SRCROOT)/"):])
    return libraries, frameworks, paths


def swift_string(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def swift_block(s: str) -> str:
    """A raw multi-line literal of `s`, with as many #s as it takes for nothing in it to end or escape."""
    n = 1
    while '"""' + "#" * n in s or "\\" + "#" * n in s:
        n += 1
    marks = "#" * n
    return f'{marks}"""\n{s}\n"""{marks}'


def swift_entry(component: Component, text: str, indent: str) -> str:
    offered = swift_string(component.offered) if component.offered else "nil"
    name = swift_string(component.license_name) if component.license_name else "nil"
    return (f"{indent}LicenseEntry(\n"
            f"{indent}    id: {swift_string(component.id)},\n"
            f"{indent}    name: {swift_string(component.name)},\n"
            f"{indent}    version: {swift_string(component.version)},\n"
            f"{indent}    license: {swift_string(component.license)},\n"
            f"{indent}    licenseName: {name},\n"
            f"{indent}    offered: {offered},\n"
            f"{indent}    text: {swift_block(text.removesuffix(chr(10)))}\n"
            f"{indent})")


def render(components: list[Component], texts: dict[str, str]) -> str:
    """ios32/LicenseTexts.swift: the app's own entry, if there is one, and the rest by name."""
    own = next((c for c in components if c.own), None)
    rest = sorted((c for c in components if not c.own), key=lambda c: (c.name.casefold(), c.id))
    lines = [
        "// Generated by tools/licenses.py from licenses/licenses.toml, rust/Cargo.lock and the texts in",
        "// licenses/. Not to be edited: change those and run `tools/licenses.py --write`. The suite fails",
        "// while this is not what they make (check_the_licenses_cover_what_the_app_is_made_of).",
        "",
        "extension LicenseEntry {",
        "    /// The app's own licence, listed first, or nil while it has none.",
    ]
    if own is None:
        lines.append("    static let own: LicenseEntry? = nil")
    else:
        lines.append("    static let own: LicenseEntry? =")
        lines.append(swift_entry(own, texts[own.id], "        "))
    lines += ["", "    /// What the app is made of that someone else wrote, in the order the screen lists it.",
              "    static let thirdParty: [LicenseEntry] = ["]
    lines += [swift_entry(c, texts[c.id], "        ") + "," for c in rest]
    lines += ["    ]", "}", ""]
    return "\n".join(lines)


def problems(root: Path = ROOT, home: Path | None = None, sysroot: Path | None = None) -> list[str]:
    """Everything that makes the licence screen's data stale or incomplete, as sentences; [] when none.
    `sysroot` is the Rust toolchain's, asked of rustc where it is not given."""
    home = home or cargo_home()
    try:
        components, system, out = load(root)
    except (OSError, tomllib.TOMLDecodeError) as e:
        return [f"{MANIFEST} or {LOCK} cannot be read: {e}"]

    # The app's own: first, its three texts, and the GPL's text as published.
    owns = [c for c in components if c.own]
    if not owns:
        out.append(f"{MANIFEST} has no entry of the app's own (own = true), which the screen lists first")
    elif components[0] is not owns[0]:
        out.append(f"{MANIFEST}: the app's own entry, {owns[0].id}, is not the first")
    if owns and [(t.get("path"), set(t) - {"path"}) for t in owns[0].texts] != [(f, set()) for f in OWN_TEXTS]:
        out.append(f"{MANIFEST}: the app's own entry shows {', '.join(OWN_TEXTS)}, whole and in that order")
    try:
        md5 = hashlib.md5((root / "LICENSE").read_bytes()).hexdigest()
    except OSError:
        md5 = "missing"
    if md5 != GPL3_MD5:
        out.append(f"LICENSE is not the GNU GPL version 3 as published (MD5 {md5}, not {GPL3_MD5}); "
                   "it is the GPL's own text and is not edited")

    # What the app is made of, and whether an entry covers each.
    crates = external_crates(root)
    named = {c.crate for c in components if c.crate}
    for crate in sorted(set(crates) - named):
        out.append(f"{LOCK} has {crate} {', '.join(crates[crate])}, and {MANIFEST} has no entry for it")
    for crate in sorted(named - set(crates)):
        out.append(f"{MANIFEST} has an entry for the crate {crate}, which {LOCK} does not have")
    covered = [path for c in components for path in c.covers]
    for path in covered:
        if not (root / path).exists():
            out.append(f"{MANIFEST} covers {path}, which is not there")

    # A library built under build/ from what an entry covers is that entry's, by the path it names: there is
    # nothing of it in a clone to look at, and the folder it is built in is not the entry's to cover.
    built = [path for c in components for path in c.built]

    def is_covered(path: str) -> bool:
        return path in built or any(path == c or path.startswith(c.rstrip("/") + "/") for c in covered)
    third_party = sorted(p for p in (root / "third_party").iterdir() if p.is_dir()) \
        if (root / "third_party").is_dir() else []
    for folder in third_party:
        rel = folder.relative_to(root).as_posix()
        if not is_covered(rel):
            out.append(f"{rel} is in the tree, and no entry of {MANIFEST} covers it")
    shipped = sorted((root / GUEST_LIBRARIES).glob("*.guestlib")) if (root / GUEST_LIBRARIES).is_dir() else []
    for library in shipped:
        rel = library.relative_to(root).as_posix()
        if not is_covered(rel):
            out.append(f"{rel} is shipped in the bundle, and no entry of {MANIFEST} covers it")
    libraries, frameworks, paths = linked(root)
    for path in sorted(paths):
        if not is_covered(path):
            out.append(f"{PROJECT} links $(SRCROOT)/{path}, and no entry of {MANIFEST} covers it or says it builds it")
    for kind, have, listed in (("library", libraries, set(system.get("libraries", []))),
                               ("framework", frameworks, set(system.get("frameworks", [])))):
        for name in sorted(have - listed):
            out.append(f"{PROJECT} links the {kind} {name}, which {MANIFEST}'s [system] does not list")
        for name in sorted(listed - have):
            out.append(f"{MANIFEST}'s [system] lists the {kind} {name}, which {PROJECT} does not link")

    # Each crate's licence as it publishes it.
    for c in components:
        if not c.crate or c.crate not in crates:
            continue
        published = published_license(c, home)
        if published is None:
            out.append(f"{c.crate} {c.version}'s Cargo.toml is not in cargo's registry under {home} "
                       "(a build of the Rust core fetches it)")
            continue
        said = " OR ".join(alternatives(published))
        if c.offered is None and said != c.license:
            out.append(f"{c.crate} {c.version} is published under {published}, and {MANIFEST} says {c.license}")
        elif c.offered is not None and alternatives(c.offered) != alternatives(published):
            out.append(f"{c.crate} {c.version} is published under {published}, and {MANIFEST} says it is "
                       f"offered under {c.offered}")

    # Each text: there, and its source's.
    texts: dict[str, str] = {}
    for c in components:
        copy = root / TEXTS / f"{c.id}.txt"
        if not copy.exists():
            out.append(f"{TEXTS}/{c.id}.txt is missing: run tools/licenses.py --write")
        else:
            texts[c.id] = copy.read_text(encoding="utf-8")
        try:
            want = expected_text(root, c, home, sysroot)
        except Unreadable as e:
            out.append(f"{c.id}'s text cannot be read from its source: {e}")
            continue
        # The licences the standard library's in-tree files are under each have their text: a heading
        # of it among the condensed notices' texts or the entry's others.
        headed = set(re.findall(r"(?m)^== ([^ ,:]+)", want))
        for text in (t for t in c.texts if "condense" in t and "path" in t):
            for licence in in_tree_licences((root / text["path"]).read_text(encoding="utf-8")):
                if licence not in headed:
                    out.append(f"the in-tree files of {text['path']} are under {licence}, and {c.id}'s text has no "
                               f"{licence} text: copy $(rustc --print sysroot)/share/doc/rust/licenses/{licence}.txt "
                               f"into {Path(text['path']).parent.as_posix()}/ and add it to the entry's texts, with "
                               "a heading")
        if c.id in texts and texts[c.id] != want:
            have = texts[c.id].splitlines()
            line = next((k for k, (a, b) in enumerate(zip(have, want.splitlines())) if a != b),
                        min(len(have), len(want.splitlines())))
            out.append(f"{TEXTS}/{c.id}.txt is not its source's text any more (from line {line + 1}): "
                       "run tools/licenses.py --write")
    ids = {c.id for c in components}
    for stray in sorted((root / TEXTS).glob("*.txt")):
        if stray.stem not in ids:
            out.append(f"{TEXTS}/{stray.name} is no entry's text")
    read = {t["path"] for c in components for t in c.texts if "path" in t} | {c.rustc for c in components if c.rustc}
    for stray in sorted(p for p in (root / SOURCES).rglob("*") if p.is_file()) if (root / SOURCES).is_dir() else []:
        rel = stray.relative_to(root).as_posix()
        if rel not in read and stray.name != ".DS_Store":
            out.append(f"{rel} is no entry's source")

    # The Rust standard library's version: the release its notices were copied from, and the one
    # rust-toolchain.toml's channel is now, where there is a rustc to ask. The channel is "stable", so
    # the version is not written anywhere a reader of the tree could check it without the toolchain.
    for c in components:
        if not c.rustc:
            continue
        try:
            recorded = (root / c.rustc).read_text().strip()
        except OSError:
            out.append(f"{c.rustc} is missing: it says which rustc {c.id}'s notices were copied from")
            continue
        said = re.fullmatch(r"rustc (\S+) \(.*\)", recorded)
        if not said or said[1] != c.version:
            out.append(f"{c.rustc} says {recorded!r}, and {MANIFEST} says {c.id} is {c.version}")
        running = toolchain_version(root)
        if running is not None and running != recorded:
            out.append(f"the Rust toolchain rust-toolchain.toml names is {running}, and {c.id}'s notices are "
                       f"{recorded}'s: copy them again from it (see {MANIFEST})")

    # The Swift the app compiles.
    if all(c.id in texts for c in components):
        made = render(components, texts)
        swift = root / SWIFT
        if not swift.exists():
            out.append(f"{SWIFT} is missing: run tools/licenses.py --write")
        elif swift.read_text(encoding="utf-8") != made:
            out.append(f"{SWIFT} is not what the texts make: run tools/licenses.py --write")
    return out


def write(root: Path = ROOT, home: Path | None = None, sysroot: Path | None = None) -> list[str]:
    """Copies every text that can be read from its source, writes the Swift, and says what is still wrong."""
    home = home or cargo_home()
    components, _, _ = load(root)
    for c in components:
        try:
            want = expected_text(root, c, home, sysroot)
        except Unreadable:
            continue
        copy = root / TEXTS / f"{c.id}.txt"
        if not copy.exists() or copy.read_text(encoding="utf-8") != want:
            copy.write_text(want, encoding="utf-8")
            print(f"wrote {TEXTS}/{c.id}.txt")
    texts = {c.id: (root / TEXTS / f"{c.id}.txt").read_text(encoding="utf-8")
             for c in components if (root / TEXTS / f"{c.id}.txt").exists()}
    if all(c.id in texts for c in components):
        made = render(components, texts)
        swift = root / SWIFT
        if not swift.exists() or swift.read_text(encoding="utf-8") != made:
            swift.write_text(made, encoding="utf-8")
            print(f"wrote {SWIFT}")
    return problems(root, home, sysroot)


def main(argv: list[str]) -> int:
    if argv not in ([], ["--write"]):
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    left = write() if argv == ["--write"] else problems()
    for line in left:
        print(f"licenses: {line}")
    if left:
        return 1
    components, _, _ = load(ROOT)
    print(f"licenses: {len(components)} entries, each with its text, and {SWIFT} is theirs")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

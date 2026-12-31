#!/usr/bin/env python3
"""The licences of what the app is made of: the list the licence screen shows, made as the app is built.

    python3.14 tools/licenses.py OUT.json   writes the list; a phase of the Xcode project runs this for
                                            every build, into the app's bundle (Licenses.json)
    python3.14 tools/licenses.py            says which part of the tree no entry covers; exit 1 if any

Nothing of the list is kept in the repository, so nothing of it goes stale: each part's version, its
licence and its text are read from the part itself, as the build has it.

  - A crate of rust/Cargo.lock that is not ours: the version the lock pins, the licence its Cargo.toml
    publishes -- where that is a choice, the one that asks least of an app that ships it compiled
    (PREFERRED) -- and that licence's file, from cargo's own copy of its source,
    $CARGO_HOME/registry/src/*/, which the build of the Rust core before it has filled. No entry
    names it: a new crate is listed because it is in the lock.
  - The Rust standard library: the release `rustc --version` says, and the notices that toolchain
    carries (share/doc/rust/COPYRIGHT-library.html), narrowed to the crates std is built with for the
    targets the app is built for and condensed; see below. The toolchain is the one
    rust-toolchain.toml names, and rustup is told to install nothing.
  - Everything else -- the app itself, the C under third_party/, the guest library the bundle ships --
    has an entry in licenses/licenses.toml, for no file of theirs says it in a form to read: the name,
    the licence, and the files the text and the version are in.

So moving to another release of any of them changes no file here. What does take a person is a part of
a new kind -- a folder under third_party/, a .guestlib in ios32/GuestLibraries/, a library the project
links -- and that is what the second form says, and the suite with it (tests/checks/licenses.py). It
also holds the app's own entry to be first, with LICENSE-APPSTORE.md, TRADEMARKS.md and LICENSE for its
texts, and LICENSE to be the GNU GPL version 3 as the FSF publishes it (by its MD5).

It takes Python 3.11 or later, for tomllib; the python3 macOS comes with is older.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import textwrap
from dataclasses import dataclass
from html.parser import HTMLParser
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # before Python 3.11, which macOS's own python3 is
    raise SystemExit("error: tools/licenses.py reads TOML, which takes Python 3.11 or later: "
                     "python3.14 tools/licenses.py") from None

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = "licenses/licenses.toml"
LOCK = "rust/Cargo.lock"
PROJECT = "ios32.xcodeproj/project.pbxproj"
GUEST_LIBRARIES = "ios32/GuestLibraries"

# The app's own licence: GPL-3.0-only, with an additional permission for the App Store that its
# maintainer alone holds, and a note that the names and the icon are not licensed. Its entry shows
# the three files in this order -- the permission, the names, the GPL -- and LICENSE is the GPL's
# text as the FSF publishes it, which is never edited: its MD5 is held here (and by the suite).
OWN_TEXTS = ["LICENSE-APPSTORE.md", "TRADEMARKS.md", "LICENSE"]
GPL3_MD5 = "d32239bcb673463ab874e80d47fae504"

KEYS = {"id", "name", "version", "license", "license_name", "offered", "why", "covers", "built", "used", "texts",
        "own", "std_for"}
# Where a library built from a folder under third_party/ is put (the Makefile's THIRD_PARTY): what an entry's `built`
# names, and nothing a clone has until it is built.
BUILT = "build/third_party"
# In the toolchain's sysroot: the standard library's source (the rust-src component), with its Cargo.lock and,
# under vendor/, the crates it depends on; the notices of the library; and the texts of licences they name.
LIBRARY = "lib/rustlib/src/rust/library"
NOTICES = "share/doc/rust/COPYRIGHT-library.html"
LICENCES = "share/doc/rust/licenses"
# Of the licences a crate is offered under, the one that asks least of an app that ships it compiled: 0BSD and
# the dedications to the public domain ask nothing, Zlib and Boost nothing of a binary, MIT, ISC and the BSDs that
# the notice go with it, and Apache-2.0 its whole text and any NOTICE file besides. One that is not here comes last.
PREFERRED = ["0BSD", "MIT-0", "CC0-1.0", "Unlicense", "Zlib", "BSL-1.0", "MIT", "ISC", "BSD-2-Clause",
             "BSD-3-Clause", "Apache-2.0"]
# A crate's files that are its licences or its notices, by their names.
NOTICE_NAMES = re.compile(r"(?i)(?:un)?licen[cs]e|copying|copyright|notice|authors")


class Unreadable(Exception):
    """Something the list is made from that is not there, or not as it was."""


@dataclass
class Component:
    """An entry of the manifest."""
    id: str
    name: str
    version: str | dict
    license: str
    license_name: str | None
    offered: str | None
    covers: list[str]
    built: list[str]
    texts: list[str]
    own: bool
    std_for: list[str]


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
    """The licences an SPDX expression offers a choice of: "MIT OR Apache-2.0" is two. One that asks for several
    at once in any part of it ("(MIT OR Apache-2.0) AND Unicode-3.0") is no choice, and is one, whole."""
    parts = [part.strip() for part in expression.replace("/", " OR ").split(" OR ")]
    return [expression] if " AND " in expression or "(" in expression else parts


def load(root: Path) -> tuple[list[Component], dict, list[str]]:
    """The manifest's components and its [system] table, and what is wrong with how it is written."""
    data = tomllib.loads((root / MANIFEST).read_text())
    wrong: list[str] = []
    components = []
    for n, raw in enumerate(data.get("component", [])):
        who = raw.get("id", f"component {n + 1}")
        unknown = sorted(set(raw) - KEYS)
        if unknown:
            wrong.append(f"{MANIFEST}: {who} has keys this does not know: {', '.join(unknown)}")
        for key in ("id", "name", "license", "used"):
            if not raw.get(key):
                wrong.append(f"{MANIFEST}: {who} has no {key}")
        std_for = raw.get("std_for", [])
        texts = raw.get("texts", [])
        if bool(texts) == bool(std_for) or not all(isinstance(t, str) for t in texts):
            wrong.append(f"{MANIFEST}: {who} has `texts`, the files its licence is in, or is the Rust standard library "
                         "and has `std_for`, the targets it is linked for")
        version = raw.get("version", "")
        if isinstance(version, dict) and set(version) != {"path", "match"}:
            wrong.append(f"{MANIFEST}: {who}: a version that is read from a file has the file's `path` and a `match`")
        if bool(version) == bool(raw.get("own") or std_for):
            wrong.append(f"{MANIFEST}: {who}: every entry has a version but the app's own, whose build says it, and the "
                         "Rust standard library's, which is the toolchain's")
        built = raw.get("built", [])
        if not all(isinstance(b, str) and b.startswith(BUILT + "/") for b in built):
            wrong.append(f"{MANIFEST}: {who}: `built` lists libraries under {BUILT}/, the Makefile's, by their paths")
        if built and not raw.get("covers"):
            wrong.append(f"{MANIFEST}: {who} says it builds {', '.join(map(str, built))} and covers no source to "
                         "build them from")
        if raw.get("offered") and not raw.get("why"):
            wrong.append(f"{MANIFEST}: {who} is offered under {raw['offered']} and does not say why {raw.get('license')}")
        if raw.get("offered") and raw.get("license") not in alternatives(raw["offered"]):
            wrong.append(f"{MANIFEST}: {who} is used under {raw.get('license')}, "
                         f"which is not one of {raw['offered']}")
        components.append(Component(id=str(raw.get("id", "")), name=str(raw.get("name", "")), version=version,
                                    license=str(raw.get("license", "")), license_name=raw.get("license_name"),
                                    offered=raw.get("offered"), covers=list(raw.get("covers", [])),
                                    built=list(built), texts=list(texts), own=bool(raw.get("own", False)),
                                    std_for=list(std_for)))
    ids = [c.id for c in components]
    for twice in sorted({i for i in ids if ids.count(i) > 1}):
        wrong.append(f"{MANIFEST}: two entries are {twice}")
    owns = [c.id for c in components if c.own]
    if len(owns) > 1:
        wrong.append(f"{MANIFEST}: the app has one licence of its own, and {', '.join(owns)} each say they are it")
    return components, data.get("system", {}), wrong


def read(where: Path, name: str | None = None) -> str:
    """A file's text, however its lines end; Unreadable, by `name`, where it is not there."""
    try:
        return where.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        raise Unreadable(f"{name or where}: {getattr(e, 'strerror', None) or e}") from None


def joined(texts: list[str]) -> str:
    """Several texts as one, a blank line apart."""
    return "\n\n".join(text.rstrip() for text in texts)


def version_of(root: Path, component: Component) -> str:
    """An entry's version: as it says it, or what `match` finds in the file `path`, its groups joined with dots."""
    if isinstance(component.version, str):
        return component.version
    found = re.search(component.version["match"], read(root / component.version["path"], component.version["path"]))
    if found is None:
        raise Unreadable(f"{component.version['path']} has no version of {component.name} where {MANIFEST} says")
    return ".".join(found.groups())


def notice_files(directory: Path) -> list[Path]:
    """The files of a crate's source that are its licences and its notices."""
    return sorted(p for p in directory.iterdir() if p.is_file() and NOTICE_NAMES.match(p.name))


def crate_entry(name: str, version: str, id: str, home: Path) -> dict:
    """A crate as the screen lists it: the licence of those it is published under that asks least, and the files
    of its source that are that one's -- every licence file it has where none is named for it."""
    directory = crate_dir(name, version, home)
    if directory is None:
        raise Unreadable(f"{name} {version} is not in cargo's registry under {home} "
                         "(a build of the Rust core fetches it)")
    package = tomllib.loads(read(directory / "Cargo.toml")).get("package", {})
    published = package.get("license") or "see its text"
    offered = alternatives(published)
    chosen = min(offered, key=lambda l: PREFERRED.index(l) if l in PREFERRED else len(PREFERRED))
    files = notice_files(directory)
    word = {"BSL-1.0": "boost"}.get(chosen, re.split(r"-\d", chosen)[0]).lower()
    texts = [read(p) for p in [p for p in files if word in p.name.lower()] or files]
    if not texts:
        texts = [f"{name} {version} is published under {published}, and its source has no file of its licence.\n\n"
                 f"https://crates.io/crates/{name}/{version}\n\nAuthors: {', '.join(package.get('authors', []))}"]
    return entry(id, name, version, chosen, joined(texts), offered=" OR ".join(offered) if len(offered) > 1 else None)


def entry(id: str, name: str, version: str, license: str, text: str, license_name: str | None = None,
          offered: str | None = None) -> dict:
    """One entry of the list, as ios32/LicenseEntry.swift reads it."""
    return {"id": id, "name": name, "version": version, "license": license, "licenseName": license_name,
            "offered": offered, "text": text.rstrip()}


def listed(root: Path = ROOT, home: Path | None = None, sysroot: Path | None = None) -> dict:
    """The licence screen's list: the app's own entry, and the rest by their names. `sysroot` is the Rust
    toolchain's, asked of rustc where it is not given."""
    home = home or cargo_home()
    own, rest = None, []
    for c in load(root)[0]:
        if c.std_for:
            version, text = rust_std(root, c, sysroot)
        else:
            version, text = version_of(root, c), joined([read(root / t, t) for t in c.texts])
        made = entry(c.id, c.name, version, c.license, text, c.license_name, c.offered)
        if c.own:
            own = made
        else:
            rest.append(made)
    for name, versions in external_crates(root).items():
        rest += [crate_entry(name, v, name if len(versions) == 1 else f"{name}-{v}", home) for v in versions]
    return {"own": own, "thirdParty": sorted(rest, key=lambda e: (e["name"].casefold(), e["id"]))}


def rust_std(root: Path, component: Component, sysroot: Path | None = None) -> tuple[str, str]:
    """The Rust standard library's version and its notices, both the toolchain's.

    A release may lay its notices out in a way this does not read, or its library's source. The notices are then
    given whole, with those of the crates they leave out as far as those can be told: that is more than the app
    carries, and asks nothing more of it, where a build that stopped would hold the update up."""
    sysroot = sysroot or toolchain_sysroot(root)
    if sysroot is None:
        raise Unreadable("there is no rustc to ask for the standard library's notices (the toolchain "
                         "rust-toolchain.toml names)")
    said = re.match(r"rustc (\S+)", ask(sysroot / "bin/rustc", "--version", root) or "")
    if said is None:
        raise Unreadable(f"{sysroot}/bin/rustc does not say its version")
    text = plain_text(read(sysroot / NOTICES))
    std = None
    try:
        std = std_crates(component.std_for, sysroot)
        narrowed, supplied = narrow_rust_copyright(text, NOTICES, std)
        text = condense_rust_copyright(narrowed, NOTICES, rust_copyright_intro(std, supplied))
    except (Unreadable, LookupError, ValueError) as e:
        print(f"warning: tools/licenses.py: the Rust standard library's notices are listed whole: {e}", file=sys.stderr)
        for crate, version in std.linked if std else []:
            if not re.search(rf"(?<![\w-]){re.escape(crate)}-{re.escape(version)}(?![\w.])", text):
                try:
                    section = vendor_section(std, crate, version)
                except Unreadable:
                    section = [f"📦 {crate}-{version}", "", f"URL: https://crates.io/crates/{crate}/{version}"]
                text = joined([text, "\n".join(section)])
    # The licence the library's own code is used under, and those of the in-tree files that no notice above has.
    headed = set(re.findall(r"(?m)^== ([^ ,:]+)", text))
    needed = [(component.license, "the library's own code")]
    needed += [(l, "of the in-tree files above") for l in in_tree_licences(text) if l not in headed | {component.license}]
    for licence, whose in needed:
        kept = sysroot / LICENCES / f"{licence}.txt"
        body = read(kept) if kept.exists() else f"https://spdx.org/licenses/{licence}.html"
        text = joined([text, f"== {licence}: {whose} ==\n\n{body}"])
    return said[1], text


class _PlainText(HTMLParser):
    """An HTML page's text: a block's lines with their indentation, the blocks a blank line apart, a list's items
    marked, preformatted text as it is, and what opens a <details> -- a notice's file name -- sixteen spaces in."""
    BLOCKS = {"html", "head", "title", "body", "div", "ul", "li", "h1", "h2", "h3", "p", "details", "summary", "pre"}

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.blocks: list[str] = []
        self.now = ""
        self.pre = False

    def flush(self) -> None:
        lines = [line.rstrip() for line in self.now.split("\n")]
        text = "\n".join(lines).strip("\n") if self.pre else "\n".join(line for line in lines if line)
        if text.strip():
            self.blocks.append(text)
        self.now = ""

    def handle_starttag(self, tag: str, attrs: list) -> None:
        if tag in self.BLOCKS:
            self.flush()
            self.pre = tag == "pre"
            self.now = {"li": "- ", "summary": " " * 16}.get(tag, "")

    def handle_endtag(self, tag: str) -> None:
        if tag in self.BLOCKS:
            self.flush()
            self.pre = False

    def handle_data(self, data: str) -> None:
        self.now += data


def plain_text(page: str) -> str:
    parser = _PlainText()
    parser.feed(page)
    parser.close()
    parser.flush()
    return "\n\n".join(parser.blocks) + "\n"


# The Rust standard library's notices, narrowed to what the app carries.
#
# The toolchain's COPYRIGHT-library lists, after the library's own terms and the in-tree files under
# others, a section ("📦 name-version") for every crate of the library's workspace and of the tools
# that make and test it, for every target and feature: clap and regex, SGX's fortanix-sgx-abi,
# UEFI's r-efi, wasm's and Hermit's. A static library carries only what std is built with for its
# target: the crates std depends on in the library's Cargo.lock -- which has every target's and
# every feature's -- that the toolchain's standard library for the target has
# (lib/rustlib/<target>/lib/, only what was built), at the version that lock pins; where
# COPYRIGHT-library lists a crate at several versions, that one. What else that standard library
# has, std does not depend on, and the app, which names std alone, does not carry: the test harness
# and its getopts, proc_macro, the profiler's runtime. A crate std is built with that
# COPYRIGHT-library does not list (ones std's `backtrace` feature brings in, addr2line and object,
# and in some releases what they use) is given from the toolchain's copy of its source,
# library/vendor/<name>-<version>/, in COPYRIGHT-library's layout: its crates.io address, the
# authors and licence its Cargo.toml gives, a line saying where it is from, and its licence files.
# The head -- the short and longer versions and the in-tree files -- is kept whole.


@dataclass
class StdCrates:
    """What the Rust standard library is built with for some targets, as the toolchain says."""
    targets: list[str]
    vendor: Path                    # the toolchain's copy of the crates the library depends on
    linked: list[tuple[str, str]]   # the crates.io crates std is built with: (name, version), sorted


CRATE_HEADING = re.compile(r"📦 (.+?)-(\d+\.\d+\.\d+\S*)")


def _crate_name(name: str) -> str:
    """A package's name as rustc writes the crate: '-' is '_'. A name is compared in this form."""
    return name.replace("-", "_")


def _and(words: list[str]) -> str:
    return words[0] if len(words) == 1 else f"{', '.join(words[:-1])} and {words[-1]}"


def ask(rustc: str | Path, question: str, root: Path) -> str | None:
    """What a rustc answers, asked in `root`, or None where there is none to ask. rustup is told not to install
    a toolchain it does not have: this asks, and fetches nothing."""
    try:
        ran = subprocess.run([str(rustc), *question.split()], cwd=root, capture_output=True, text=True, timeout=60,
                             env={**os.environ, "RUSTUP_AUTO_INSTALL": "0"})
    except (OSError, subprocess.TimeoutExpired):
        return None
    return ran.stdout.strip() or None if ran.returncode == 0 else None


def toolchain_sysroot(root: Path) -> Path | None:
    """The sysroot of the toolchain rust-toolchain.toml names, or None where there is no rustc to ask."""
    said = ask(shutil.which("rustc") or cargo_home() / "bin/rustc", "--print sysroot", root)
    return Path(said) if said else None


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


def std_crates(targets: list[str], sysroot: Path) -> StdCrates:
    """The crates.io crates std is built with for `targets`; see above."""
    lock = sysroot / LIBRARY / "Cargo.lock"
    try:
        dependencies = std_dependencies(lock.read_text(encoding="utf-8"), str(lock))
    except OSError:
        raise Unreadable(f"{lock} is not there: it says which crates std depends on, at which versions, and is the "
                         "rust-src component's (rustup component add rust-src)") from None
    except tomllib.TOMLDecodeError as e:
        raise Unreadable(f"{lock} cannot be read: {e}") from None
    built = set().union(*(sysroot_crates(sysroot, target) for target in targets))
    return StdCrates(targets=list(targets), vendor=sysroot / LIBRARY / "vendor",
                     linked=sorted((p["name"], p["version"]) for p in dependencies
                                   if "source" in p and _crate_name(p["name"]) in built))


def vendor_section(std: StdCrates, crate: str, version: str) -> list[str]:
    """A crate's section in COPYRIGHT-library's layout, made from the toolchain's library/vendor/ copy of it."""
    directory = std.vendor / f"{crate}-{version}"
    try:
        package = tomllib.loads(read(directory / "Cargo.toml")).get("package", {})
        notices = [(p.name, read(p)) for p in notice_files(directory)]
    except (OSError, tomllib.TOMLDecodeError) as e:
        raise Unreadable(f"{directory}: {getattr(e, 'strerror', None) or e}") from None
    out = [f"📦 {crate}-{version}", "", f"URL: https://crates.io/crates/{crate}/{version}", "",
           f"Authors: {', '.join(package.get('authors', []))}".rstrip(), "",
           f"License: {package.get('license', '')}".rstrip(), "",
           f"From: the toolchain's library/vendor/{crate}-{version}/, as COPYRIGHT-library does not list it", "",
           "Notices:" if notices else "Notices: its source has none", ""]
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
            section = vendor_section(std, crate, version)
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
# The toolchain's share/doc/rust/COPYRIGHT-library.html is megabytes of text: the library's own terms and the parts of it under others, then every crate it lists, each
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


def problems(root: Path = ROOT) -> list[str]:
    """What of the app no entry covers, and what is wrong with the entries, as sentences; [] when nothing."""
    try:
        components, system, out = load(root)
    except (OSError, tomllib.TOMLDecodeError) as e:
        return [f"{MANIFEST} cannot be read: {e}"]

    # The app's own: first, its three texts, and the GPL's text as published.
    owns = [c for c in components if c.own]
    if not owns:
        out.append(f"{MANIFEST} has no entry of the app's own (own = true), which the screen lists first")
    elif components[0] is not owns[0]:
        out.append(f"{MANIFEST}: the app's own entry, {owns[0].id}, is not the first")
    if owns and owns[0].texts != OWN_TEXTS:
        out.append(f"{MANIFEST}: the app's own entry shows {', '.join(OWN_TEXTS)}, whole and in that order")
    try:
        md5 = hashlib.md5((root / "LICENSE").read_bytes()).hexdigest()
    except OSError:
        md5 = "missing"
    if md5 != GPL3_MD5:
        out.append(f"LICENSE is not the GNU GPL version 3 as published (MD5 {md5}, not {GPL3_MD5}); "
                   "it is the GPL's own text and is not edited")

    # What the app is made of that is not read from the thing itself, and whether an entry covers each.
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

    return out


def main(argv: list[str]) -> int:
    if len(argv) > 1 or any(a.startswith("-") for a in argv):
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    if argv:
        try:
            made = json.dumps(listed(), ensure_ascii=False, indent=1) + "\n"
        except Unreadable as e:
            print(f"error: tools/licenses.py: {e}", file=sys.stderr)
            return 1
        out = Path(argv[0])
        out.parent.mkdir(parents=True, exist_ok=True)
        if not out.exists() or out.read_text(encoding="utf-8") != made:
            out.write_text(made, encoding="utf-8")
        return 0
    left = problems()
    for line in left:
        print(f"licenses: {line}")
    if not left:
        print(f"licenses: every part of the app is covered: {len(load(ROOT)[0])} entries, and the crates of {LOCK}")
    return 1 if left else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

"""The licence screen: the list a build makes (licenses/licenses.toml, tools/licenses.py), and the screen."""

from __future__ import annotations

from html import escape
from pathlib import Path
import collections
import contextlib
import functools
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402
from tests.checks.launcher import _run_catalyst_driver, _swift_member, catalog_words
from tools import licenses


def _licence_tree(into: Path) -> Path:
    """A copy of what tools/licenses.py reads of the repository, to spoil: the manifest and the files it names,
    Cargo.lock, the project, the folders of third_party/ and the guest libraries by name. Returns its root."""
    root = into / "tree"
    shutil.copytree(ROOT / "licenses", root / "licenses")
    files = [licenses.LOCK, licenses.PROJECT, "rust-toolchain.toml"]
    for component in tomllib.loads((ROOT / licenses.MANIFEST).read_text())["component"]:
        files += component.get("texts", [])
        if isinstance(component.get("version"), dict):
            files.append(component["version"]["path"])
    for rel in files:
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / rel, root / rel)
    for folder in (ROOT / "third_party").iterdir():
        if folder.is_dir():
            (root / "third_party" / folder.name).mkdir(parents=True, exist_ok=True)
    (root / licenses.GUEST_LIBRARIES).mkdir(parents=True, exist_ok=True)
    for library in (ROOT / licenses.GUEST_LIBRARIES).glob("*.guestlib"):
        (root / licenses.GUEST_LIBRARIES / library.name).write_bytes(b"")
    return root


def _edit(root: Path, rel: str, old: str, new: str) -> None:
    text = (root / rel).read_text()
    assert old in text, (rel, old)
    (root / rel).write_text(text.replace(old, new, 1))


def _made(*args, **kwargs) -> tuple[dict | None, str]:
    """What licenses.listed gives, and what it said: a warning, or why it made no list."""
    said = io.StringIO()
    with contextlib.redirect_stderr(said):
        try:
            made = licenses.listed(*args, **kwargs)
        except licenses.Unreadable as e:
            return None, str(e)
    return made, said.getvalue().strip()


@functools.lru_cache(maxsize=1)
def _this_builds() -> tuple[dict | None, str]:
    """The list as a build of this tree with this toolchain makes it."""
    return _made(ROOT)


def _text(made: dict | None, id: str) -> str:
    return next((e["text"] for e in (made or {}).get("thirdParty", []) if e["id"] == id), "")


@tier("anywhere")
def check_the_licenses_cover_what_the_app_is_made_of() -> None:
    """The app's own licence comes first, and every part of the app that cannot say its licence itself has an entry.

    The list is made as the app is built, of what the build is made of (the check after this one), so a
    version or a text cannot be stale and nothing here asks. What a build cannot see is a part of a new
    kind: a library vendored under third_party/, a guest library shipped beside libxml2, a library the
    project links from somewhere else would ship with no notice. The app's own entry is to be there,
    first, and to be the three files at the root -- the App Store permission, the names and the GPL --
    and LICENSE is the GPL's text as the FSF publishes it, by its MD5, which is written here as well as
    in the tool so that neither alone can be moved to fit an edited text. So the tool is held here to
    find nothing, and then to find each of those in a copy of the tree spoiled one way at a time.
    """
    print("\nthe licences cover what the app is made of")
    left = licenses.problems()
    check("every folder and library has an entry, and the app's own is the first", left, [])
    check("the GPL's MD5 the tool holds LICENSE to is the published text's, and LICENSE is that text",
          (licenses.GPL3_MD5, hashlib.md5((ROOT / "LICENSE").read_bytes()).hexdigest(), licenses.OWN_TEXTS),
          ("d32239bcb673463ab874e80d47fae504", "d32239bcb673463ab874e80d47fae504",
           ["LICENSE-APPSTORE.md", "TRADEMARKS.md", "LICENSE"]))

    def spoiled(how) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = _licence_tree(Path(tmp))
            try:
                how(root)
            except AssertionError as e:
                return [f"the spoiling did not apply: {e}"]
            return licenses.problems(root)

    def edit(rel: str, old: str, new: str):
        return lambda root: _edit(root, rel, old, new)

    def own_entry(where: str):
        def apply(root: Path) -> None:
            head, system = (root / licenses.MANIFEST).read_text().split("\n[system]\n")
            entries = head.split("\n[[component]]\n")
            [own] = [e for e in entries if "\nown = true\n" in e]
            entries.remove(own)
            if where == "last":
                entries.append(own.split("\n\n#")[0] + "\n")
            (root / licenses.MANIFEST).write_text("\n[[component]]\n".join(entries) + "\n[system]\n" + system)
        return apply
    gpl = (ROOT / "LICENSE").read_text().replace("Version 3, 29 June 2007", "Version 3, 29 June 2008", 1)
    linked = '"$(SRCROOT)/build/third_party/iphoneos/libffi.a",'
    cases = [
        ("the untouched copy", lambda root: None, []),
        ("the app's own entry taken out", own_entry("nowhere"),
         ["licenses/licenses.toml has no entry of the app's own (own = true), which the screen lists first"]),
        ("the app's own entry put after the rest", own_entry("last"),
         ["licenses/licenses.toml: the app's own entry, ios32, is not the first"]),
        ("the app's own entry without TRADEMARKS.md", edit(licenses.MANIFEST, '    "TRADEMARKS.md",\n', ""),
         ["licenses/licenses.toml: the app's own entry shows LICENSE-APPSTORE.md, TRADEMARKS.md, LICENSE, whole "
          "and in that order"]),
        ("a word of the GPL's text changed", edit("LICENSE", "Version 3, 29 June 2007", "Version 3, 29 June 2008"),
         [f"LICENSE is not the GNU GPL version 3 as published (MD5 {hashlib.md5(gpl.encode()).hexdigest()}, not "
          "d32239bcb673463ab874e80d47fae504); it is the GPL's own text and is not edited"]),
        ("a folder vendored under third_party/", lambda root: (root / "third_party/zstd").mkdir(),
         ["third_party/zstd is in the tree, and no entry of licenses/licenses.toml covers it"]),
        ("a guest library shipped beside libxml2",
         lambda root: (root / licenses.GUEST_LIBRARIES / "libsqlite3.0.guestlib").write_bytes(b""),
         ["ios32/GuestLibraries/libsqlite3.0.guestlib is shipped in the bundle, and no entry of "
          "licenses/licenses.toml covers it"]),
        ("a static library linked by its path from somewhere no entry covers",
         edit(licenses.PROJECT, linked, linked + '\n\t\t\t\t\t"$(SRCROOT)/vendor/libzstd.a",'),
         ["ios32.xcodeproj/project.pbxproj links $(SRCROOT)/vendor/libzstd.a, and no entry of "
          "licenses/licenses.toml covers it or says it builds it"]),
        ("a library built beside capstone's and libffi's that no entry says it builds",
         edit(licenses.PROJECT, linked, linked + '\n\t\t\t\t\t"$(SRCROOT)/build/third_party/iphoneos/libzstd.a",'),
         ["ios32.xcodeproj/project.pbxproj links $(SRCROOT)/build/third_party/iphoneos/libzstd.a, and no entry of "
          "licenses/licenses.toml covers it or says it builds it"]),
        ("a library said to be built somewhere other than build/third_party/",
         edit(licenses.MANIFEST, '"build/third_party/iphoneos/libffi.a"', '"vendor/libffi.a"'),
         ["licenses/licenses.toml: libffi: `built` lists libraries under build/third_party/, the Makefile's, by "
          "their paths",
          "ios32.xcodeproj/project.pbxproj links $(SRCROOT)/build/third_party/iphoneos/libffi.a, and no entry of "
          "licenses/licenses.toml covers it or says it builds it"]),
        ("the simulator linking the SDK's libffi again",
         edit(licenses.PROJECT, '"$(SRCROOT)/build/third_party/iphonesimulator/libffi.a",', '"-lffi",'),
         ["ios32.xcodeproj/project.pbxproj links the library ffi, which licenses/licenses.toml's [system] does "
          "not list"]),
        ("a library of the SDK linked by -l that [system] does not list",
         edit(licenses.PROJECT, '"-lz",', '"-lz",\n\t\t\t\t\t"-lsqlite3",'),
         ["ios32.xcodeproj/project.pbxproj links the library sqlite3, which licenses/licenses.toml's "
          "[system] does not list"]),
        ("an entry with neither files nor a toolchain to read its licence from",
         edit(licenses.MANIFEST, 'std_for = ["aarch64-apple-ios", "aarch64-apple-ios-sim"]\n', ""),
         ["licenses/licenses.toml: rust-std has `texts`, the files its licence is in, or is the Rust standard library "
          "and has `std_for`, the targets it is linked for",
          "licenses/licenses.toml: rust-std: every entry has a version but the app's own, whose build says it, and "
          "the Rust standard library's, which is the toolchain's"]),
    ]
    check("...and a copy of the tree spoiled one way at a time is found wanting by each, in the words that say how",
          [(name, spoiled(how)) for name, how, _ in cases], [(name, want) for name, _, want in cases])
    ran = subprocess.run([sys.executable, str(ROOT / "tools/licenses.py")], capture_output=True, text=True,
                         timeout=120)
    check("`tools/licenses.py` says so, with status 0",
          (ran.returncode, ran.stdout.strip()),
          (0, f"licenses: every part of the app is covered: {len(licenses.load(ROOT)[0])} entries, and the crates "
              "of rust/Cargo.lock"))


# A toolchain and a cargo registry made up here, small enough to say what the list has to be of them.

_MIT = ("Permission is hereby granted, free of charge, to any person obtaining a copy of this software, to deal in "
        "it\nwithout restriction.\n")


def _made_up_registry(home: Path, crates: list[tuple[str, str, str, dict[str, str]]]) -> Path:
    """$CARGO_HOME with a source for each (name, version, licence, files)."""
    for name, version, licence, files in crates:
        directory = home / "registry/src/index.crates.io-0" / f"{name}-{version}"
        directory.mkdir(parents=True)
        said = f'license = "{licence}"\n' if licence else ""
        (directory / "Cargo.toml").write_text(f'[package]\nname = "{name}"\nversion = "{version}"\n'
                                              f'authors = ["{name}\'s author"]\n{said}')
        (directory / "README.md").write_text("no licence\n")
        for file, text in files.items():
            (directory / file).write_text(text)
    return home


def _made_up_lock(root: Path, crates: list[tuple[str, str, str, dict[str, str]]]) -> None:
    """A Cargo.lock of a crate of the workspace's own and these."""
    (root / licenses.LOCK).write_text('version = 4\n\n[[package]]\nname = "ios32-core"\nversion = "0.1.0"\n' + "".join(
        f'\n[[package]]\nname = "{name}"\nversion = "{version}"\n'
        'source = "registry+https://github.com/rust-lang/crates.io-index"\n' for name, version, _, _ in crates))


def _made_up_toolchain(sysroot: Path, release: str, built: str = "2.1.0", listed: str | None = None,
                       mark: str = "📦 ", source: bool = True) -> Path:
    """A toolchain of `release`: a rustc that says so, a standard library for the two iOS targets that is built with
    the crates `linked` at `built` and `unlisted` 0.3.0, its library's Cargo.lock and their sources, and a
    COPYRIGHT-library.html that has linked (at `listed`, and an older one), a crate of another target and a tool
    but not `unlisted`, each headed by `mark` and its name and version."""
    (sysroot / "bin").mkdir(parents=True)
    (sysroot / "bin/rustc").write_text(f"#!/bin/sh\necho 'rustc {release} (0123456789 2030-01-02)'\n")
    (sysroot / "bin/rustc").chmod(0o755)
    for target in ("aarch64-apple-ios", "aarch64-apple-ios-sim"):
        lib = sysroot / "lib/rustlib" / target / "lib"
        lib.mkdir(parents=True)
        for crate in ("std", "core", "test", "getopts", "linked", "unlisted"):
            (lib / f"lib{crate}-0123456789abcdef.rlib").write_bytes(b"")
    registry = 'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
    library = sysroot / licenses.LIBRARY
    if source:
        library.mkdir(parents=True)
        (library / "Cargo.lock").write_text(
            '[[package]]\nname = "std"\nversion = "0.0.0"\ndependencies = ["core", "linked", "other-target"]\n\n'
            '[[package]]\nname = "core"\nversion = "0.0.0"\n\n'
            f'[[package]]\nname = "linked"\nversion = "{built}"\n{registry}dependencies = ["unlisted"]\n\n'
            f'[[package]]\nname = "unlisted"\nversion = "0.3.0"\n{registry}\n'
            f'[[package]]\nname = "other-target"\nversion = "1.0.0"\n{registry}\n'
            '[[package]]\nname = "test"\nversion = "0.0.0"\ndependencies = ["getopts", "std"]\n\n'
            f'[[package]]\nname = "getopts"\nversion = "0.2.0"\n{registry}')
        vendored = library / "vendor/unlisted-0.3.0"
        vendored.mkdir(parents=True)
        (vendored / "Cargo.toml").write_text('[package]\nname = "unlisted"\nauthors = ["U. N. Listed"]\nlicense = "MIT"\n')
        (vendored / "LICENSE").write_text("Copyright (c) 2030 U. N. Listed\n\n" + _MIT)

    def section(name: str, version: str) -> str:
        return (f"    <h3>{mark}{name}-{version}</h3>\n    <p><b>URL:</b> <a href=\"#\">"
                f"https://crates.io/crates/{name}/{version}</a></p>\n    <p><b>Authors:</b> {name}&#39;s &#60;author&#62;"
                "</p>\n    <p><b>License:</b> MIT</p>\n    \n        <p><b>Notices:</b>\n        \n            <details>\n"
                "                <summary><code>LICENSE-MIT</code></summary>\n                <pre>\n"
                + escape(f"Copyright (c) 2030 {name} {version}\n\n{_MIT}") + "\n                </pre>\n"
                "            </details>\n        </p>\n")
    page = sysroot / licenses.NOTICES
    page.parent.mkdir(parents=True)
    page.write_text(
        "<!DOCTYPE html>\n<html>\n<head>\n    <title>Copyright notices</title>\n</head>\n<body>\n"
        "<h2>In-tree files</h2>\n<div>\n    <p>\n    <b>File/Directory:</b> <code>.</code>\n    </p>\n"
        "    <p><b>License:</b> Apache-2.0 OR MIT</p>\n    <p><b>Copyright:</b> The Rust Project Developers</p>\n"
        "    <div>\n    <p>\n    <b>File/Directory:</b> <code>library/unicode</code>\n    </p>\n"
        "    <p><b>License:</b> Unicode-3.0</p>\n    <p><b>Copyright:</b> 1991 Unicode, Inc</p>\n    </div>\n</div>\n"
        "<h2>Out-of-tree dependencies</h2>\n" + section("linked", "1.9.9") + section("linked", listed or built)
        + section("other-target", "1.0.0") + section("a-tool", "4.0.0") + "</body>\n</html>\n", encoding="utf-8")
    texts = sysroot / licenses.LICENCES
    texts.mkdir()
    (texts / "MIT.txt").write_text(_MIT)
    (texts / "Unicode-3.0.txt").write_text("UNICODE LICENSE V3\n")
    (texts / "Apache-2.0.txt").write_text("Apache License\n")
    return sysroot


@tier("anywhere")
def check_the_licence_list_follows_what_the_build_is_made_of() -> None:
    """An update of a crate, of the Rust toolchain or of a submodule changes the list by itself, and stops nothing.

    The list used to be a copy in the repository that a check held to its sources, and each release of
    Rust failed the suite until somebody copied its notices. Now a build makes it. Held here on a tree
    whose Cargo.lock, cargo registry and Rust toolchain are made up: the crates are listed because they
    are in the lock, with no entry in the manifest, each under the licence that asks least of those it
    publishes and with that one's file -- all it has where none is named for it, and a line that says so
    where it has none; two versions of a crate are two rows. Then every one of them moves to another
    version, a crate comes and one goes, and capstone's and libffi's sources say other releases: the list
    says the new ones, each with its new text, without a file of licenses/ touched. A crate cargo has
    not fetched makes no list, since its text is nowhere.
    """
    print("\nthe licence list follows what the build is made of")
    crates = [
        ("quick", "1.0.0", "MIT OR Apache-2.0", {"LICENSE-MIT": "Copyright quick 1.0.0\n" + _MIT,
                                                 "LICENSE-APACHE": "Apache License\n"}),
        ("zlibbed", "0.4.0", "Apache-2.0/MIT/Zlib", {"LICENSE": "The MIT text\n", "LICENSE-ZLIB.md": "zlib 0.4.0\r\nas is\r\n"}),
        ("both", "2.0.0", "(MIT OR Apache-2.0) AND Unicode-3.0", {"LICENSE-MIT": "one\n", "LICENSE-UNICODE": "two\n"}),
        ("twice", "1.0.0", "ISC", {"COPYING": "isc of 1\n"}),
        ("twice", "2.0.0", "ISC", {"COPYING": "isc of 2\n"}),
        ("bare", "0.1.0", "MIT", {}),
    ]
    later = [
        ("quick", "3.0.0", "MIT OR Apache-2.0", {"LICENSE-MIT": "Copyright quick 3.0.0\n" + _MIT}),
        ("both", "2.0.1", "Unicode-3.0", {"LICENSE-UNICODE": "two again\n"}),
        ("came", "0.0.1", "", {"NOTICE": "a notice\n"}),
    ]
    with tempfile.TemporaryDirectory() as tmp:
        root = _licence_tree(Path(tmp))
        home = _made_up_registry(Path(tmp) / "cargo", crates + later)
        _made_up_lock(root, crates)
        first, said = _made(root, home, _made_up_toolchain(Path(tmp) / "one", "2.0.0"))
        before = {p: p.read_bytes() for p in (root / "licenses").rglob("*") if p.is_file()}
        _made_up_lock(root, later)
        _edit(root, "third_party/libffi/configure.ac", "AC_INIT([libffi],[", "AC_INIT([libffi],[9.")
        _edit(root, "third_party/capstone/include/capstone/capstone.h", "#define CS_VERSION_EXTRA ",
              "#define CS_VERSION_EXTRA 7")
        _edit(root, "third_party/capstone/LICENSE.TXT", "Copyright (c) 2013, COSEINC.",
              "Copyright (c) 2013-2030, COSEINC.")
        second, said_then = _made(root, home, _made_up_toolchain(Path(tmp) / "two", "2.1.0", built="2.2.0"))
        untouched = before == {p: p.read_bytes() for p in (root / "licenses").rglob("*") if p.is_file()}
        covered = licenses.problems(root)
        _made_up_lock(root, later + [("unfetched", "1.0.0", "MIT", {})])
        unfetched = _made(root, home, Path(tmp) / "two")

    def rows(made: dict | None, ids: set[str]) -> list[tuple]:
        return [(e["id"], e["name"], e["version"], e["license"], e["offered"], e["text"])
                for e in (made or {}).get("thirdParty", []) if e["id"] in ids]
    ids = {"quick", "zlibbed", "both", "twice-1.0.0", "twice-2.0.0", "twice", "bare", "came"}
    check("each crate of the lock is listed: under the licence that asks least, with that one's file, all its files "
          "where it is no choice, its lines ended as ours, and in words where it has none",
          (said, rows(first, ids)),
          ("", [("bare", "bare", "0.1.0", "MIT", None,
                 "bare 0.1.0 is published under MIT, and its source has no file of its licence.\n\n"
                 "https://crates.io/crates/bare/0.1.0\n\nAuthors: bare's author"),
                ("both", "both", "2.0.0", "(MIT OR Apache-2.0) AND Unicode-3.0", None, "one\n\ntwo"),
                ("quick", "quick", "1.0.0", "MIT", "MIT OR Apache-2.0", ("Copyright quick 1.0.0\n" + _MIT).rstrip()),
                ("twice-1.0.0", "twice", "1.0.0", "ISC", None, "isc of 1"),
                ("twice-2.0.0", "twice", "2.0.0", "ISC", None, "isc of 2"),
                ("zlibbed", "zlibbed", "0.4.0", "Zlib", "Apache-2.0 OR MIT OR Zlib", "zlib 0.4.0\nas is")]))
    check("...and after they moved, one came and three went, the list is of the new ones: nothing is asked of the "
          "manifest, and no file of licenses/ was written",
          (said_then, rows(second, ids), covered, untouched),
          ("", [("both", "both", "2.0.1", "Unicode-3.0", None, "two again"),
                ("came", "came", "0.0.1", "see its text", None, "a notice"),
                ("quick", "quick", "3.0.0", "MIT", "MIT OR Apache-2.0", ("Copyright quick 3.0.0\n" + _MIT).rstrip())],
           [], True))

    def versions(made: dict | None) -> dict[str, str]:
        return {e["id"]: e["version"] for e in (made or {}).get("thirdParty", [])
                if e["id"] in ("capstone", "libffi", "rust-std")}
    header = (ROOT / "third_party/capstone/include/capstone/capstone.h").read_text()
    major, minor, extra = (re.search(rf"(?m)^#define {n} (\d+)$", header)[1]
                           for n in ("CS_API_MAJOR", "CS_API_MINOR", "CS_VERSION_EXTRA"))
    libffi = re.search(r"AC_INIT\(\[libffi\],\[([^\]]+)\]", (ROOT / "third_party/libffi/configure.ac").read_text())[1]
    check("capstone's and libffi's versions are what their sources say, and the Rust standard library's is the "
          "toolchain's, before and after",
          (versions(first), versions(second)),
          ({"capstone": f"{major}.{minor}.{extra}", "libffi": libffi, "rust-std": "2.0.0"},
           {"capstone": f"{major}.{minor}.7{extra}", "libffi": f"9.{libffi}", "rust-std": "2.1.0"}))
    check("...and so are their texts",
          ("Copyright (c) 2013, COSEINC." in _text(first, "capstone"),
           "Copyright (c) 2013-2030, COSEINC." in _text(second, "capstone"),
           re.findall(r"(?m)^📦 .+$", _text(first, "rust-std")), re.findall(r"(?m)^📦 .+$", _text(second, "rust-std"))),
          (True, True, ["📦 linked-2.1.0", "📦 unlisted-0.3.0"], ["📦 linked-2.2.0", "📦 unlisted-0.3.0"]))
    check("a crate cargo has not fetched makes no list, and is named",
          (unfetched[0], unfetched[1].startswith("unfetched 1.0.0 is not in cargo's registry under ")), (None, True))


@tier("anywhere")
def check_the_licence_list_is_of_this_tree() -> None:
    """The list a build of this tree makes: the app's own licence, and every crate, submodule and library it is made of.

    With the toolchain rust-toolchain.toml names and the crates cargo has fetched, as the build phase
    makes it, and with nothing here that knows a version: a crate's is Cargo.lock's, read here again. The
    command writes the same list into the file it is given and leaves one that says the same alone, so
    that a build with nothing changed signs nothing anew; and it fails, naming what it could not read,
    where it can make none.
    """
    print("\nthe licence list is of this tree")
    made, said = _this_builds()
    check("a list is made", (made is not None, said), (True, ""))
    if made is None:
        return
    own = made["own"] or {}
    check("the app's own is `own`: Purple Emulator, GPL-3.0-only with its words for the App Store's permission and "
          "no version, its text the three files at the root, a blank line apart",
          ({k: own.get(k) for k in ("id", "name", "version", "license", "licenseName", "offered")},
           own.get("text") == "\n\n".join((ROOT / f).read_text().rstrip() for f in licenses.OWN_TEXTS)),
          ({"id": "ios32", "name": "Purple Emulator", "version": "", "license": "GPL-3.0-only",
            "licenseName": "GPL-3.0-only (with an additional permission for App Store distribution)",
            "offered": None}, True))
    lock = re.findall(r'(?m)^name = "([^"]+)"\nversion = "([^"]+)"\nsource = ', (ROOT / licenses.LOCK).read_text())
    rest = made["thirdParty"]
    named = {c.id for c in licenses.load(ROOT)[0] if not c.own}
    check("the rest are the manifest's and every crate of Cargo.lock that is not ours, at its version, by their names",
          (sorted((e["name"], e["version"]) for e in rest if e["id"] not in named), len(lock) > 0,
           [e["id"] for e in rest if e["id"] in named] == sorted(named, key=str.casefold),
           [e["name"].casefold() for e in rest] == sorted(e["name"].casefold() for e in rest)),
          (sorted(lock), True, True, True))
    check("...each with a version, a licence and a text",
          [e["id"] for e in rest if not (e["version"] and e["license"] and len(e["text"]) > 200)], [])
    check("...the vendored libraries' and the crates' words among them",
          [w for w in ("Copyright (c) 2013, COSEINC.", "University of Illinois/NCSA",
                       "Anthony Green, Red Hat, Inc and others.", "Daniel Veillard", "Alex Crichton",
                       "Copyright notices for The Rust Standard Library", "Unicode, Inc")
           if not any(w in e["text"] for e in rest)], [])
    # A channel moves by itself, and what a build is made of with it: a release is moved to, in a commit.
    with tempfile.TemporaryDirectory() as tmp:
        rustc = Path(tmp) / "rustc"
        rustc.write_text('#!/bin/sh\necho "$(pwd -P) $1 $RUSTUP_AUTO_INSTALL"\n')
        rustc.chmod(0o755)
        asked = licenses.ask(rustc, "--version", ROOT)
    check("the toolchain asked is the one rust-toolchain.toml names, for rustc is asked beside it, and rustup is told "
          "to install none", asked, f"{ROOT.resolve()} --version 0")
    check("...and rust-toolchain.toml names a release and no channel",
          re.fullmatch(r"\d+\.\d+\.\d+", tomllib.loads((ROOT / "rust-toolchain.toml").read_text())
                       ["toolchain"]["channel"]) is not None, True)
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "a directory/Licenses.json"
        command = [sys.executable, str(ROOT / "tools/licenses.py"), str(out)]
        codes = [subprocess.run(command, capture_output=True, text=True, timeout=120).returncode]
        written = json.loads(out.read_text(encoding="utf-8")) if out.exists() else None
        if out.exists():
            os.utime(out, (1, 1))
        codes.append(subprocess.run(command, capture_output=True, text=True, timeout=120).returncode)
        left_alone = out.exists() and out.stat().st_mtime == 1
        nowhere = Path(tmp) / "no.json"
        none = subprocess.run(command[:2] + [str(nowhere)], capture_output=True, text=True, timeout=120,
                              env={**os.environ, "CARGO_HOME": str(Path(tmp) / "empty"),
                                   "RUSTUP_HOME": os.environ.get("RUSTUP_HOME") or str(Path.home() / ".rustup")})
    check("the command writes that list, and leaves a file that has it alone",
          (codes, written == made, left_alone), ([0, 0], True, True))
    check("...and with no crate fetched writes none and fails, in the words Xcode takes for an error",
          (none.returncode, nowhere.exists(), re.sub(r" [\d.]+ is .*", " …", none.stderr.strip().split("\n")[-1])),
          (1, False, f"error: tools/licenses.py: {lock[0][0]} …"))


def _licences_as_read(files: list[Path | None], bundled: dict | None = None) -> tuple[str, list[dict]]:
    """ios32/LicenseEntry.swift, ios32/LicenseLayout.swift and ios32/Localisation.swift as the app compiles them,
    each list printed back by tools/licenses_check.swift. Built into build/tmp/licenses_check when any of them is
    newer than what is there. For None, the list of the program's own bundle, which
    is the directory it is in and has `bundled`, or none. Returns (why it could not be asked, empty when it was; a list's entries for each)."""
    out = ROOT / "build/tmp/licenses_check"
    out.mkdir(parents=True, exist_ok=True)
    binary = out / "check"
    sources = [ROOT / "ios32/LicenseEntry.swift", ROOT / "ios32/LicenseLayout.swift",
               ROOT / "ios32/Localisation.swift", ROOT / "tools/licenses_check.swift"]
    if not binary.exists() or any(binary.stat().st_mtime < p.stat().st_mtime for p in sources):
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-module-cache-path",
                            str(ROOT / "build/swift-module-cache"), *map(str, sources), "-o", str(binary)],
                           capture_output=True, text=True, timeout=600)
        if r.returncode != 0:
            return "it does not build: " + r.stderr.strip()[-2000:], []
    (out / "Licenses.json").unlink(missing_ok=True)
    if bundled:
        (out / "Licenses.json").write_text(json.dumps(bundled, ensure_ascii=False), encoding="utf-8")
    read = []
    for file in files:
        ran = subprocess.run([str(binary), *([str(file)] if file else [])], capture_output=True, text=True, timeout=60)
        if ran.returncode != 0:
            return f"it exited {ran.returncode}: {ran.stderr.strip()[-2000:]}", []
        read.append(json.loads(ran.stdout))
    return "", read


@tier("mac")
def check_the_licenses_read_back_as_their_texts() -> None:
    """The app reads the list as the tool made it, every field and every text of it, and shows each text's words.

    ios32/LicenseEntry.swift decodes Licenses.json, so what tools/licenses.py writes is given to it as
    the app compiles it and every entry printed back (tools/licenses_check.swift): the fields and the
    texts are the tool's, in its order. What each page shows of its text (LicenseLayout, its paragraphs
    rather than its lines) has the text's words in their order, and the blocks the rule makes of the
    GPL, capstone's BSD and LLVM texts and the Rust notices are the ones it was tried to make. A file
    that is no list or is not there, and a bundle without one, are an empty list and not a crash.
    """
    print("\nthe licences read back as their texts")
    made, said = _this_builds()
    check("a list is made", (made is not None, said), (True, ""))
    if made is None:
        return
    with tempfile.TemporaryDirectory() as tmp:
        files = [Path(tmp) / name for name in ("Licenses.json", "broken.json", "nothing.json")]
        files[0].write_text(json.dumps(made, ensure_ascii=False), encoding="utf-8")
        files[1].write_text('{"own": 3}')
        why, read = _licences_as_read([*files, None])
        why, bundled = (why, []) if why else _licences_as_read([None], made)
    check("the app's model builds and reads it", why, "")
    if why:
        return
    entries = read[0]
    fields = ("id", "name", "version", "license", "licenseName", "offered", "text")
    check("every entry is the tool's, field by field and in its order",
          ([{k: e[k] for k in fields} for e in [entries["own"], *entries["thirdParty"]]]
           == [made["own"], *made["thirdParty"]], len(entries["thirdParty"]) > 5), (True, True))
    check("...its line in the list the version and the licence, the app's own in words",
          [e["summary"] for e in [entries["own"], *entries["thirdParty"]]],
          [made["own"]["licenseName"]] + [f"{e['version']} · {e['license']}" for e in made["thirdParty"]])
    check("...and so it is read from the program's own bundle, where the build puts it", bundled == read[:1], True)
    check("a file that is no list, none, and a bundle that has none are an empty list",
          [(e["own"], e["thirdParty"]) for e in read[1:]], [(None, [])] * 3)

    # What the page shows of each text: its paragraphs, by LicenseLayout. The words are the text's, in its
    # order -- but for a heading's marks and the space after a word a line's end broke with a hyphen --
    # and the blocks are what the rule makes of the texts it was tried on.
    def words(text: str, original: bool) -> str:
        if original:
            text = re.sub(r"(?m)^(?:#{1,6} (.+)|== (.+) ==)$", lambda m: m[1] or m[2], text)
        return re.sub(r"(?<=[A-Za-z])- (?=[a-z])", "-", " ".join(text.split()))
    every = [e for e in [entries["own"]] + entries["thirdParty"] if e]
    check("each page shows its text's words, all of them and in their order, a heading's marks aside",
          [e["id"] for e in every if words(e["shown"], False) != words(e["text"], True)], [])
    kinds = {e["id"]: collections.Counter(k for para in e["kinds"] for k in para) for e in every}
    check("...the GPL's five sample notices kept as written, five headings, the GPL's and Apache's titles centred; "
          "capstone's table as written, its rules, its six list items; each of the Rust notices' texts headed",
          ((kinds["ios32"]["verbatim"], kinds["ios32"]["heading"], kinds["ios32"]["centered"] >= 6),
           (kinds["capstone"]["verbatim"], kinds["capstone"]["rule"], kinds["capstone"]["item"]),
           kinds["rust-std"]["heading"]),
          ((5, 5, True), (1, 4, 6),
           len(re.findall(r"(?m)^== .+ ==$", _text(made, "rust-std")))))


def _the_toolchains_notices() -> tuple[Path | None, str]:
    """The sysroot of the toolchain in use and what the list shows of its standard library's notices, or None where
    they could not be read as they are laid out -- which is said, and is no failure: they are then listed whole
    (check_a_rust_release_that_cannot_be_read_is_listed_whole)."""
    made, said = _this_builds()
    sysroot = licenses.toolchain_sysroot(ROOT)
    check("there is a Rust toolchain, and a list with its standard library's notices",
          (sysroot is not None, len(_text(made, "rust-std")) > 10000), (True, True))
    if said:
        print(f"  \033[33mskip\033[0m {said}")
    return (None if said or not _text(made, "rust-std") else sysroot), _text(made, "rust-std")

def _std_parts(source: str, shown: str) -> tuple[str, dict[str, str], list[str], list[str]]:
    """Of the toolchain's COPYRIGHT-library and what the list shows of it: the source's head (what
    comes before its first crate), its crates' sections by their "📦 name-version" line, the crates shown, and
    those of them the source does not list (given from the toolchain's library/vendor/)."""
    sections = re.split(r"(?m)^(?=📦 )", source)
    crates = {s.split("\n", 1)[0]: s for s in sections[1:]}
    listed = re.findall(r"(?m)^📦 .+$", shown)
    return sections[0], crates, listed, [c for c in listed if c not in crates]


@tier("anywhere")
def check_the_rust_standard_librarys_notices_are_condensed_and_kept() -> None:
    """The Rust standard library's notices are the toolchain's, condensed: every line of their own kept, each standard text once.

    libios32_core.a carries the standard library, and its notices -- the toolchain's
    COPYRIGHT-library.html -- are megabytes, most of it the same licences' texts again, the Apache
    License more than a hundred times. tools/licenses.py keeps of them the
    head and the crates std is built with for iOS (the check after this one holds which), and
    condenses those: each notice keeps its own lines and points to its licence's text, printed once
    at the end, where the words are the same whitespace aside. Held here, of the head and of every
    crate shown that the source lists: every line that names a crate, its address, its authors, its
    licence or a copyright is in what is shown, but for the Apache appendix's template line with no
    name in it; every line that is not shown is a line of a standard text that is there in another
    wrapping. Of a crate the source does not list, given from the toolchain's own copy of its source
    (library/vendor/): its authors and licence as its Cargo.toml gives them, the line that says where
    it is from, and every line of its licence files that a copyright or licence is named on. Every
    distinct text there once, each pointed to; every licence the in-tree files are under with its text
    under a heading; the notice files all there; and the whole a twentieth of the source or less. All of
    it is of the toolchain in use, whichever release that is, and no version is written here.
    """
    print("\nthe Rust standard library's notices are condensed and kept")
    sysroot, shown = _the_toolchains_notices()
    if sysroot is None:
        return
    source = licenses.plain_text((sysroot / licenses.NOTICES).read_text(encoding="utf-8"))
    head, crates, listed, supplied = _std_parts(source, shown)
    kept_source = head + "".join(crates[c] for c in listed if c in crates)
    kept = {line.strip() for line in shown.split("\n")}
    named = re.compile(r"^\s*(Copyright|©|\(c\)|Authors:|License:|URL:|📦|File/Directory:)", re.I)
    template = re.compile(r"^Copyright [\[{]yyyy[\]}] [\[{]name of copyright owner[\]}]$")
    check("of the head and every crate shown that the toolchain's notices list, every crate, address, author, "
          "licence and copyright line is shown, but the Apache appendix's template",
          sorted({line.strip() for line in kept_source.split("\n")
                  if named.match(line) and line.strip() not in kept and not template.match(line.strip())}), [])
    words = " ".join(shown.split())
    gone = sorted({line.strip() for line in kept_source.split("\n") if line.strip() and line.strip() not in kept})

    def of_the_template(line: str) -> bool:
        """A line of the Apache appendix's template, with no name in it, which the condensing leaves out."""
        said = re.sub(r"[\[\]{}]", "", " ".join(line.split())).replace("https://", "http://")
        return template.match(line) is not None or (len(said) > 20 and said in licenses.APACHE_APPENDIX)
    check("...and a line of theirs that is not shown is a line of a standard text shown in another wrapping, or of "
          "the appendix's template",
          [g for g in gone if " ".join(g.split()) not in words and not of_the_template(g)], [])

    # A crate COPYRIGHT-library does not list: from the toolchain's library/vendor/<name>-<version>/.
    vendored = []
    for line in supplied:
        directory = sysroot / licenses.LIBRARY / "vendor" / line[2:]
        package = tomllib.loads((directory / "Cargo.toml").read_text(encoding="utf-8"))["package"]
        files = licenses.notice_files(directory)
        section = {s.strip() for s in shown[shown.index(line + "\n"):].split("\n📦 ", 1)[0].split("\n")}
        own = [f"Authors: {', '.join(package.get('authors', []))}".rstrip(), f"License: {package['license']}",
               f"From: the toolchain's library/vendor/{line[2:]}/, as COPYRIGHT-library does not list it"]
        own += [p.name for p in files]
        held = {l.strip() for p in files for l in p.read_text(encoding="utf-8").split("\n")
                if re.match(r"\s*(Copyright|©|\(c\))", l) and not template.match(l.strip())}
        vendored.append((line, [w for w in own if w not in section] + sorted(held - kept), bool(files)))
    check("...and of a crate they do not list, given from the toolchain's copy of its source, its authors and licence, "
          "where it is from, its licence files and every copyright line in them",
          vendored, [(line, [], True) for line in supplied])

    # The texts: each once, each pointed to; and those the in-tree files are under.
    own = "\n== MIT: the library's own code ==\n"
    condensed = shown[:shown.index(own)] if own in shown else shown
    ends = re.findall(r"(?m)^== (.+) ==$", condensed)
    pointed = sorted(set(re.findall(r"\[(.+?): its text is at the end\]", shown)))
    in_tree = licenses.in_tree_licences(source)
    check("...each text the notices point to printed once, and each pointed to; every licence the in-tree files are "
          "under with its text under a heading, those no crate's notice gives after the notices",
          (len(ends) == len(set(ends)), pointed == sorted(ends),
           [l for l in in_tree if not re.search(rf"(?m)^== {re.escape(l)}[ ,:].* ==$|^== {re.escape(l)} ==$", shown)],
           own in shown),
          (True, True, [], True))
    vendor_files = sum(len(re.findall(r"(?m)^    [A-Za-z0-9._-]+$",
                                      shown[shown.index(line + "\n"):].split("\n📦 ", 1)[0])) for line in supplied)
    check("...the notice files of the crates shown all there, and the whole a twentieth of the source or less",
          (len(re.findall(r"(?m)^    [A-Za-z0-9._-]+$", shown)), len(shown.encode()) * 20 <= len(source.encode())),
          (len(re.findall(r"(?m)^ {16}[A-Za-z0-9._-]+$", kept_source)) + vendor_files, True))


def _what_std_is_built_with(sysroot: Path, targets: list[str]) -> tuple[list[tuple[str, str]], set[str]]:
    """Read here, apart from tools/licenses.py: the crates.io crates std reaches in the library's Cargo.lock that
    the targets' standard libraries have, as (name, version), and the crate names those standard libraries have
    that std does not reach. A crate's name is a package's with '_' for '-'."""
    packages = tomllib.loads((sysroot / licenses.LIBRARY / "Cargo.lock").read_text())["package"]

    def find(dependency: str) -> dict:
        name, *version = dependency.split()
        [package] = [p for p in packages if p["name"] == name and (not version or p["version"] == version[0])]
        return package
    reached: dict[tuple[str, str], dict] = {}
    todo = [find("std")]
    while todo:
        package = todo.pop()
        if (package["name"], package["version"]) not in reached:
            reached[(package["name"], package["version"])] = package
            todo.extend(find(d) for d in package.get("dependencies", []))
    names = {p["name"].replace("-", "_") for p in reached.values()}
    built = {m[1] for t in targets for f in (sysroot / "lib/rustlib" / t / "lib").iterdir()
             if (m := re.fullmatch(r"lib(\w+)-[0-9a-f]+\.(?:rlib|rmeta)", f.name))}
    linked = sorted((p["name"], p["version"]) for p in reached.values()
                    if "source" in p and p["name"].replace("-", "_") in built)
    return linked, built - names


@tier("anywhere")
def check_the_rust_standard_librarys_notices_are_of_what_it_is_built_with_for_ios() -> None:
    """The Rust standard library's notices are of the crates std is built with for iOS, each at its version, and nothing else.

    The toolchain's COPYRIGHT-library lists the library workspace's crates for every target and feature
    and those of the tools that make and test it -- clap and regex, SGX's fortanix-sgx-abi (MPL-2.0),
    UEFI's r-efi (which offers LGPL), wasm's, Hermit's -- and an app carries only what std is built with
    for its target. tools/licenses.py keeps the crates std depends on in the library's Cargo.lock that
    the toolchain's standard library for aarch64-apple-ios and -sim has, at the lock's versions, and
    gives those COPYRIGHT-library does not list from the toolchain's library/vendor/. Held here against
    the toolchain in use, read apart from the tool: the crates shown are those; no crate the source
    lists that std is not built with is shown, and of a crate it lists at several versions, only the
    lock's; the head is kept whole; and the version is what rustc says.
    """
    print("\nthe Rust standard library's notices are of what it is built with for iOS")
    sysroot, shown = _the_toolchains_notices()
    if sysroot is None:
        return
    [std] = [c for c in licenses.load(ROOT)[0] if c.std_for]
    linked, others = _what_std_is_built_with(sysroot, std.std_for)
    source = licenses.plain_text((sysroot / licenses.NOTICES).read_text(encoding="utf-8"))
    head, crates, listed, _ = _std_parts(source, shown)
    check("the crates shown are those std depends on in the library's Cargo.lock that the toolchain's standard "
          "library for aarch64-apple-ios and -sim has, at the lock's versions",
          (std.std_for, listed, len(listed) > 3),
          (["aarch64-apple-ios", "aarch64-apple-ios-sim"], [f"📦 {n}-{v}" for n, v in linked], True))
    names = {licenses.CRATE_HEADING.fullmatch(line)[1].replace("-", "_") for line in listed}
    check("...none of what else is in that standard library, which has its test harness, and many a crate listed for "
          "other targets and tools left out",
          (sorted(names & others), "test" in others, len(set(crates) - set(listed)) > 50), ([], True, True))
    trimmed = "\n".join(licenses._trim(head.split("\n")))
    check("...the head of the notices whole: the short and longer versions and the in-tree files",
          (trimmed in shown, "In-tree files" in trimmed, "library/core/src/unicode" in trimmed), (True, True, True))
    said = subprocess.run(["rustc", "--version"], cwd=ROOT, capture_output=True, text=True, timeout=60,
                          env={**os.environ, "RUSTUP_AUTO_INSTALL": "0"}).stdout.split()
    check("...and the version the one rustc says",
          [e["version"] for e in _this_builds()[0]["thirdParty"] if e["id"] == "rust-std"], said[1:2])


@tier("anywhere")
def check_a_rust_release_that_cannot_be_read_is_listed_whole() -> None:
    """A Rust release whose notices or library are laid out otherwise is listed with its notices whole, and stops no build.

    Narrowing and condensing the standard library's notices reads the toolchain's own files, whose
    layout is Rust's to change. The notices whole are more than the app carries and lack nothing of
    it, so a release that cannot be read gives those, with a warning in the build's log that says what
    was not as expected. Held on made-up toolchains: one as they are, which is narrowed to the crate
    std is built with for iOS and the one that is not listed, given from the library's own copy; one
    whose crates have no headings to find; one that has no source of the library (no rust-src); one
    with no standard library for a target; and one where the copy of the crate that is not listed is
    gone. Each but the first names every crate it lists, with its notice, and the crate that is not
    listed wherever it can be told, by its address where nothing more of it is there; all have the
    licences the library's own files are under.
    """
    print("\na Rust release that cannot be read is listed whole")

    def without(rel: str):
        return lambda sysroot: shutil.rmtree(sysroot / rel)
    cases = [
        ("as they are", {}, None),
        ("no headings", {"mark": "Crate "}, None),
        ("no rust-src", {"source": False}, None),
        ("no target", {}, without("lib/rustlib/aarch64-apple-ios-sim")),
        ("no copy", {}, without(licenses.LIBRARY + "/vendor/unlisted-0.3.0")),
    ]
    got = {}
    with tempfile.TemporaryDirectory() as tmp:
        root = _licence_tree(Path(tmp))
        _made_up_lock(root, [])
        for k, (name, how, spoil) in enumerate(cases):
            sysroot = _made_up_toolchain(Path(tmp) / str(k), "3.0.0", **how)
            if spoil:
                spoil(sysroot)
            made, said = _made(root, Path(tmp), sysroot)
            text = _text(made, "rust-std")
            got[name] = (re.sub(r": .*", "", said.replace("warning: tools/licenses.py: ", "")),
                         sorted(re.findall(r"(?m)^(?:📦|Crate) ([a-z-]+-\d+\.\d+\.\d+)$", text)),
                         "Copyright (c) 2030 U. N. Listed" in text,
                         sorted(w for w in ("linked", "other-target", "a-tool") if f"Copyright (c) 2030 {w} " in text),
                         [h for h in ("MIT", "Unicode-3.0") if f"== {h}: " in text and
                          {"MIT": _MIT.strip(), "Unicode-3.0": "UNICODE LICENSE V3"}[h] in text],
                         "https://crates.io/crates/unlisted/0.3.0" in text)
    whole = "the Rust standard library's notices are listed whole"
    all_listed = ["a-tool-4.0.0", "linked-1.9.9", "linked-2.1.0", "other-target-1.0.0"]
    everyone = ["a-tool", "linked", "other-target"]
    texts = ["MIT", "Unicode-3.0"]
    check("a toolchain as they are is narrowed, without a word; the others are whole, and say so",
          got,
          {"as they are": ("", ["linked-2.1.0", "unlisted-0.3.0"], True, ["linked"], texts, True),
           "no headings": (whole, all_listed + ["unlisted-0.3.0"], True, everyone, texts, True),
           "no rust-src": (whole, all_listed, False, everyone, texts, False),
           "no target": (whole, all_listed, False, everyone, texts, False),
           "no copy": (whole, all_listed + ["unlisted-0.3.0"], False, everyone, texts, True)})


@tier("anywhere")
def check_libxml2s_files_with_notices_of_their_own_are_shown() -> None:
    """The files of libxml2 the guest library is built from that carry a notice of their own are shown with it.

    libxml2's Copyright file covers every file but those "covered by a similar licence but with
    different Copyright notices" -- hash.c, list.c and the trio files -- and dict.c's head carries
    such a notice too. tools/guestlibs/build_libxml2.sh compiles dict.c, hash.c and list.c, not
    trio; the head comment of each is copied from the release into
    licenses/sources/libxml2/file-notices.txt, which the manifest's libxml2 entry shows after the
    Copyright file. Held here: every file of the five the build compiles has its section there,
    with the copyright line the release gives it, and what the app shows for libxml2 has it; and a
    file the build does not compile has none.
    """
    print("\nlibxml2's files with notices of their own are shown")
    build = read_source("tools/guestlibs/build_libxml2.sh")
    srcs = set(re.findall(r"[A-Za-z0-9_]+\.c", build[build.index("SRCS=("):build.index(")", build.index("SRCS=("))]))
    holders = {
        "dict.c": "Copyright (C) 2003-2012 Daniel Veillard.",
        "hash.c": "Copyright (C) 2000,2012 Bjorn Reese and Daniel Veillard.",
        "list.c": "Copyright (C) 2000 Gary Pennington and Daniel Veillard.",
        "trio.c": None, "triostr.c": None,
    }
    notices = (ROOT / "licenses/sources/libxml2/file-notices.txt").read_text(encoding="utf-8")
    shown = _text(_this_builds()[0], "libxml2")
    sections = dict(re.findall(r"(?ms)^--- ([A-Za-z0-9_]+\.c) ---\n(.*?)(?=^--- |\Z)", notices))
    built = sorted(f for f in holders if f in srcs)
    check("the build compiles dict.c, hash.c and list.c of the files with notices of their own, and no trio file",
          built, ["dict.c", "hash.c", "list.c"])
    check("...each has its section, with the copyright line the release gives it",
          [(f, f in sections and holders[f] is not None and holders[f] in sections[f]) for f in built],
          [(f, True) for f in built])
    check("...no section for a file the build does not compile",
          sorted(set(sections) - srcs), [])
    check("...and what the app shows for libxml2 is the Copyright file and then these notices",
          (shown.index("Except where otherwise noted") < shown.index("--- dict.c ---") if
           "Except where otherwise noted" in shown and "--- dict.c ---" in shown else False,
           all(holders[f] in shown for f in built)),
          (True, True))


@tier("anywhere")
def check_the_settings_open_the_licenses() -> None:
    """Settings ends with a group of Licenses, 'Privacy Policy', the build and 'Send the logs', in that order; the first opens the list.

    The row is the first of the build's section, the screen's last -- the four rows about the app
    rather than a setting of it, together -- and a NavigationLink to LicensesView; its name is in the
    catalog in both languages, as
    the list's and the page's words are. The project's ios32 folder is synchronised with the file
    system, so the two files are compiled because they are there: the project names neither. The list
    itself is a phase's of the project, which has the Makefile write it into the bundle: after the Rust
    core, whose build fetches the crates it reads, and after Resources, which makes the directory; and
    on every build, for what it reads is not in the tree.
    """
    print("\nthe settings open the licences")
    view = read_source("ios32/LauncherView.swift")
    settings = _swift_member(view, "    private var settings: some View {")
    listed = re.findall(r"(?m)^                (\w+Section)$", settings)
    build = _swift_member(view, "    private var buildSection: some View {")
    check("the build's section is the list's last, and has the licences, the privacy policy, the build and the logs "
          "in that order",
          (listed[-1], "licensesSection" in listed,
           [re.sub(r"\W.*", "", r) for r in re.findall(r"(?m)^ {12,16}(licensesRow|privacyPolicyRow|LabeledContent|LogShareButton)", build)],
           "header:" in build or "footer:" in build),
          ("buildSection", False, ["licensesRow", "privacyPolicyRow", "LabeledContent", "LogShareButton"], False))
    section = _swift_member(view, "    private var licensesRow: some View {")
    check("...the first a link to the list, named Licenses",
          ("        NavigationLink {\n            LicensesView()\n        } label: {\n"
           '            Text("Licenses")\n        }\n' in section,
           section.count("NavigationLink"), "private var licensesSection" in view), (True, 1, False))
    page = read_source("ios32/LicensesView.swift")
    check("the page is a text view that cannot be edited and can be selected and scrolled",
          [w for w in ("view.isEditable = false", "view.isSelectable = true", "view.isScrollEnabled = true",
                       "view.dataDetectorTypes = []", "view.adjustsFontForContentSizeCategory = true")
           if w not in page], [])
    check("...and the app's own licence a section of its own before the rest",
          page.index("            if let own {\n                Section {\n                    LicenseRow(entry: own)")
          < page.index("                ForEach(thirdParty) { LicenseRow(entry: $0) }"), True)

    catalog = catalog_words()
    words = {"Licenses": "ライセンス", "License %@": "ライセンス %@",
             "License %1$@ (chosen from %2$@)": "ライセンス %1$@（%2$@ から選択）", "Version: %@": "バージョン: %@",
             "Software by other developers that is built into this app, and the licenses it is used under.":
                 "このアプリに組み込まれている、ほかの開発者によるソフトウェアとそのライセンスです。",
             "GPL-3.0-only (with an additional permission for App Store distribution)":
                 "GPL-3.0-only（App Store で配布するための追加の許可つき）"}
    check("the row's, the list's and the page's words are in the catalog, in Japanese too",
          {k: catalog.get(k) for k in words}, words)

    project = (ROOT / licenses.PROJECT).read_text()
    exceptions = re.search(r"membershipExceptions = \((.*?)\);", project, re.S)[1]
    names = ("LicenseEntry.swift", "LicensesView.swift")
    check("the project's ios32 folder is synchronised, and compiles the two files without naming them",
          ("isa = PBXFileSystemSynchronizedRootGroup;" in project and "path = ios32;" in project,
           [n for n in names if n in project], [n for n in names if (ROOT / "ios32" / n).exists()],
           sorted(set(re.findall(r"IOS32_JIT_NOT_BUILT_\d = ([^;]+);", project)))),
          (True, [], list(names), ["JIT.xcstrings"]))
    phases = re.findall(r"/\* (.+?) \*/,", re.search(r"buildPhases = \((.*?)\);", project, re.S)[1])
    phase = re.search(r"5100AD05000000000000AD05 /\* List the licences \*/ = \{(.*?)\n\t\t\};", project, re.S)[1]
    makefile = (ROOT / "Makefile").read_text()
    check("a phase of every build has the list written into the bundle, after the Rust core and Resources and before "
          "the stamp",
          ([p for p in phases if p in ("Build the Rust core", "Resources", "List the licences", "Stamp the commit")],
           "alwaysOutOfDate = 1;" in phase, "\\nset -e" in phase or '"set -e\\n' in phase,
           'make licenses LICENSES=\\"$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Licenses.json\\"' in phase,
           '"$$p" tools/licenses.py "$(LICENSES)"' in makefile,
           re.search(r"\.PHONY: all [^:]*\blicenses\b", makefile) is not None),
          (["Build the Rust core", "Resources", "List the licences", "Stamp the commit"], True, True, True, True, True))
    # A Python per case: one that has tomllib (this one, which prints what it is given), one that has not.
    # The rule's last two are named by their paths: with one of them here, there is no having none.
    beside = any(subprocess.run([p, "-c", "import tomllib"], capture_output=True).returncode == 0
                 for p in ("/opt/homebrew/bin/python3", "/usr/local/bin/python3") if Path(p).exists())
    cases = [("the first has it", ("python3",)), ("the second alone", ("python3.14",))] + [("none", ())] * (not beside)
    ran = {}
    with tempfile.TemporaryDirectory() as tmp:
        for name, have in cases:
            where = Path(tmp) / name
            where.mkdir()
            for p in ("python3", "python3.14", "python3.13", "python3.12", "python3.11"):
                (where / p).write_text(f'#!/bin/sh\n[ "$1" = -c ] && exit {0 if p in have else 1}\necho "{p} $*"\n')
                (where / p).chmod(0o755)
            got = subprocess.run(["make", "-s", "licenses", "PYTHON=python3", f"LICENSES={tmp}/a list.json"], cwd=ROOT,
                                 capture_output=True, text=True, timeout=120,
                                 env={**os.environ, "PATH": f"{where}:/usr/bin:/bin"})
            ran[name] = (got.returncode, got.stdout.strip().replace(tmp, "…"), "error: tools/licenses.py" in got.stderr)
    check("...with a Python that can read the manifest, looked for past a python3 that is too old, which Xcode's is",
          ran, {"the first has it": (0, "python3 tools/licenses.py …/a list.json", False),
                "the second alone": (0, "python3.14 tools/licenses.py …/a list.json", False),
                **({} if beside else {"none": (2, "", True)})})
    entry = read_source("ios32/LicenseEntry.swift")
    check("...where the screen reads it",
          ('Bundle.main.url(forResource: "Licenses", withExtension: "json")' in entry,
           "LicenseList.built.own" in page, "LicenseList.built.thirdParty" in page), (True, True, True))
    kept = subprocess.run(["git", "ls-files", "licenses"], cwd=ROOT, capture_output=True, text=True).stdout.split()
    check("nothing the list is made of is kept a second time: licenses/ has the manifest and the one text nothing else "
          "has", kept, [licenses.MANIFEST, "licenses/sources/libxml2/file-notices.txt"])
    readme = (ROOT / "README.md").read_text()
    notes, how = (ROOT / "docs/architecture.md").read_text(), (ROOT / "docs/licences.md").read_text()
    check("the notes say how the list is made, and where it comes from",
          ("licenses/licenses.toml" in how, "tools/licenses.py" in how, "Licenses.json" in how,
           "tools/licenses.py" in notes, "Licenses.json" in notes), (True,) * 5)
    licence = readme[readme.index("\n## License\n"):]
    end = licence.find("\n## ", 1)
    licence = licence if end < 0 else licence[:end]
    check("...and the README has a License section: GPL-3.0-only, the maintainer's App Store permission, contributions under "
          "the same terms, the names and the icon, and where the third parties' licences are",
          [w for w in ("GPL-3.0-only", "[LICENSE](LICENSE)", "[LICENSE-APPSTORE.md](LICENSE-APPSTORE.md)",
                       "i4M1k0SU", "pull request", "[TRADEMARKS.md](TRADEMARKS.md)", "`licenses/licenses.toml`",
                       "[docs/licences.md](docs/licences.md)")
           if w not in " ".join(licence.split())], [])


# What says the page shows a licence by its paragraphs: a hard-wrapped paragraph of the app's own
# permission and one of the GPL each a line of their own, whole; the BSD's list items each their own
# line, not joined to each other or to the sentence before them; libffi's notice, which begins with its
# name and not with "Copyright", a paragraph with the line after it; the
# Markdown headings set as headings, and no line beginning with their marks.
_REFLOWED = (
    ("the permission's first paragraph is one line",
     lambda pages: "This program is free software: you can redistribute it and/or modify it under the terms of the "
                   "GNU General Public License as published by the Free Software Foundation, version 3 of the License "
                   "only (GPL-3.0-only). See the file LICENSE for the full text." in pages["ios32"]["text"].split("\n")),
    ("the GPL's first paragraph is one line",
     lambda pages: "The GNU General Public License is a free, copyleft license for software and other kinds of works."
                   in pages["ios32"]["text"].split("\n")),
    ("the BSD conditions are three items, a line each",
     lambda pages: [line[:40] for line in pages["capstone"]["text"].split("\n") if line.startswith("* ")][:3]
                   == ["* Redistributions of source code must re", "* Redistributions in binary form must re",
                       "* Neither the name of the developer(s) n"]
                   and "* Redistributions of source code must retain the above copyright notice, this list of "
                       "conditions and the following disclaimer." in pages["capstone"]["text"].split("\n")),
    ("libffi's notice is one paragraph with the line after it",
     lambda pages: "libffi - Copyright (c) 1996-2026  Anthony Green, Red Hat, Inc and others. See source files for "
                   "details." in pages["libffi"]["text"].split("\n")),
    ("the Markdown headings are headings, without their marks",
     lambda pages: pages["ios32"]["headings"] == ["Additional permission for distribution through the App Store",
                                                   "Additional permission under GNU GPL version 3 section 7",
                                                   "Contributions", "Names and icon", "Names and icon"]
                   and not any(line.startswith("#") for line in pages["ios32"]["text"].split("\n"))),
)


# local: it reads what a Mac Catalyst app of its own shows and answers on this Mac; on a CI runner, a
# virtual Mac of macOS 27, it read otherwise or nothing.
@tier("local")
def check_the_licenses_screen_lists_and_opens_each_text() -> None:
    """The list and each page, drawn and opened by Mac Catalyst's SwiftUI as the app has them, each text shown by its paragraphs.

    ios32/LicensesView.swift, with the model, the list a build of this tree makes, the layout and the
    localisation, is built for Mac Catalyst with tools/licenses_view_check.swift for a main, which
    draws the list in a navigation stack as Settings pushes it, counts its rows, opens each as a tap does
    and reads the page: the title is the part's name, there is one text view, its text is the
    heading and the licence as LicenseLayout shows it -- what tools/licenses_check.swift prints of
    the same code -- it cannot be edited, a part of it is selected, the longest is taller than the
    view and scrolls to its end. The texts are hard-wrapped at some 72 columns, and a view that
    wrapped them again showed every paragraph ragged: the page shows a paragraph as one line for
    the view to wrap, list items and copyright lines each on their own, Markdown's headings as
    headings, tables and indented blocks as written in a fixed-width face (_REFLOWED says how that
    is told). The app's own row comes first, alone in its section. Then the list is drawn without
    it, which it still has a shape for. And the driver is built again with the page's reflow taken
    out of LicensesView.swift -- each paragraph its lines as written -- and every one of those
    signs is gone.
    """
    print("\nthe licence screen lists and opens each text, in Mac Catalyst's SwiftUI")
    view = ROOT / "ios32/LicensesView.swift"
    files = tuple(ROOT / f for f in ("ios32/LicenseEntry.swift", "ios32/LicenseLayout.swift",
                                     "ios32/LicensesView.swift", "ios32/Localisation.swift"))
    made, said = _this_builds()
    check("a list is made", (made is not None, said), (True, ""))
    if made is None:
        return
    listed = ROOT / "build/tmp/licenses_view/Licenses.json"
    listed.parent.mkdir(parents=True, exist_ok=True)
    listed.write_text(json.dumps(made, ensure_ascii=False), encoding="utf-8")
    driver = (ROOT / "tools/licenses_view_check.swift").read_text()
    check("the driver takes its list in one place the check can put this one in", driver.count("LicenseList.built"), 1)
    driver = driver.replace("LicenseList.built", f"LicenseList.read(URL(fileURLWithPath: {json.dumps(str(listed))}))!")
    why, lines = _run_catalyst_driver("LicensesProbe", driver, files)
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
        return
    check("the driver runs", why, "")
    if why:
        return
    said = [json.loads(line) for line in lines if line.startswith("{")]
    own, rest = made["own"], made["thirdParty"]
    steps = [s["step"] for s in said]
    want = ["the list"] + ["open"] * (1 + len(rest)) + ["without an own entry"]
    check("it lists, opens the app's own row and then every other, and lists without an entry of the app's own",
          steps, want)
    if steps != want:
        return
    first, pages, bare = said[0], said[1:-1], said[-1]
    check("the list is titled Licenses: a section of the app's own row and one of a row a part, each row with "
          "room for its two lines; without the app's own, the second alone",
          (first["title"], first["rows"], first["every row two lines high"], bare["rows"]),
          ("Licenses", [1, len(rest)], True, [len(rest)]))

    def heading(c: dict) -> str:
        shown = c["licenseName"] or c["license"]
        lines = [f"Version: {c['version']}"] if c["version"] else []
        lines.append(f"License {shown} (chosen from {c['offered']})" if c["offered"] else f"License {shown}")
        return "\n".join(lines)
    why, read = _licences_as_read([listed])
    shown = {e["id"]: e["shown"] for r in read for e in [r["own"], *r["thirdParty"]]}
    check("each row opens its own page, the app's own first and the rest in the order of their names: titled with "
          "its name, pushed onto the list, of one text view",
          [(p["id"], p["title"], p["depth"], p["text views"]) for p in pages],
          [(c["id"], c["name"], 2, 1) for c in [own] + rest])
    check("...whose text is the heading, a blank line and the licence as LicenseLayout shows it -- the app's own, "
          "the App Store's permission, the names and the GPL",
          (why, [p["id"] for p, c in zip(pages, [own] + rest) if p["text"] != heading(c) + "\n\n" + shown.get(c["id"], "")],
           pages[0]["text"].split("\n")[:3]),
          ("", [], ["License GPL-3.0-only (with an additional permission for App Store distribution)", "",
                    "Additional permission for distribution through the App Store"]))
    by_id = {p["id"]: p for p in pages}
    check("...each paragraph one line for the view to wrap, list items and copyright lines on their own, the "
          "headings headings",
          [name for name, holds in _REFLOWED if not holds(by_id)], [])
    check("...which cannot be edited, can be selected and scrolls, a part of it selected, its width the screen's",
          {(p["editable"], p["selectable"], p["scrolls"], p["selected"] == p["text"][:10], p["fills the width"])
           for p in pages}, {(False, True, True, True, True)})
    longest = max(pages, key=lambda p: len(p["text"]))
    faces = set().union(*(set(p["fonts"]) for p in pages))
    check("...the longest taller than the view and scrolled to its end, and so the app's own with the GPL and the "
          "Rust standard library's notices, some 36 kilobytes each; the heading, the text, the headings and the "
          "tables at their faces",
          (longest["id"], longest["taller than its view"], longest["scrolled to its end"],
           (pages[0]["taller than its view"], pages[0]["scrolled to its end"]),
           (by_id["rust-std"]["taller than its view"], by_id["rust-std"]["scrolled to its end"]), sorted(faces),
           sorted(by_id["capstone"]["fonts"])),
          (max([own] + rest, key=lambda c: len(shown.get(c["id"], "")))["id"], True, True, (True, True), (True, True),
           ["UICTFontTextStyleFootnote", "UICTFontTextStyleHeadline", "UICTFontTextStyleSubhead", "monospaced"],
           ["UICTFontTextStyleFootnote", "UICTFontTextStyleSubhead", "monospaced"]))

    # The same, with the reflow taken out: each paragraph its lines as written.
    source = view.read_text()
    call = "        let paragraphs = LicenseLayout.paragraphs(of: text)\n"
    check("the page's paragraphs are LicenseLayout's, in one place the check can take them out of",
          source.count(call), 1)
    if source.count(call) != 1:
        return
    with tempfile.TemporaryDirectory() as tmp:
        unflowed = Path(tmp) / "LicensesView.swift"
        unflowed.write_text(source.replace(call, '        let paragraphs = text.components(separatedBy: "\\n\\n")'
                                                 '.map { [LicenseBlock.verbatim($0)] }\n'))
        why, lines = _run_catalyst_driver("LicensesProbeUnflowed", driver,
                                          tuple(unflowed if f == view else f for f in files))
    check("...and the driver runs with the page's reflow taken out", why, "")
    if why:
        return
    flat = {s["id"]: s for s in (json.loads(line) for line in lines if line.startswith("{")) if s["step"] == "open"}
    check("...where not one of those signs holds: each paragraph shows its hard breaks, the headings their marks",
          [name for name, holds in _REFLOWED if holds(flat)], [])

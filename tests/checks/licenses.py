"""The licence screen: its data (licenses/, tools/licenses.py), the Swift it is made into, and the screen."""

from __future__ import annotations

from pathlib import Path
import collections
import contextlib
import hashlib
import io
import json
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402
from tests.checks.launcher import _run_catalyst_driver, _swift_member
from tools import licenses


def _licence_tree(into: Path) -> Path:
    """A copy of what tools/licenses.py reads, to spoil: the manifest, the texts and their sources, Cargo.lock,
    the project, rust-toolchain.toml, the generated Swift, the folders of third_party/ with the files the
    manifest reads in them, and the guest libraries by name. Returns the copy's root."""
    root = into / "tree"
    shutil.copytree(ROOT / "licenses", root / "licenses")
    for rel in (licenses.LOCK, licenses.PROJECT, licenses.SWIFT, "rust-toolchain.toml"):
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / rel, root / rel)
    for folder in (ROOT / "third_party").iterdir():
        if folder.is_dir():
            (root / "third_party" / folder.name).mkdir(parents=True)
    (root / licenses.GUEST_LIBRARIES).mkdir(parents=True)
    for library in (ROOT / licenses.GUEST_LIBRARIES).glob("*.guestlib"):
        (root / licenses.GUEST_LIBRARIES / library.name).write_bytes(b"")
    manifest = tomllib.loads((ROOT / licenses.MANIFEST).read_text())
    for component in manifest["component"]:
        for text in component["texts"]:
            if "path" in text:
                (root / text["path"]).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / text["path"], root / text["path"])
    return root


@tier("anywhere")
def check_the_licenses_cover_what_the_app_is_made_of() -> None:
    """The app's own licence comes first, and every part of the app someone else wrote has an entry, a text that is its source's, and a place in the Swift.

    The licence screen (設定 > ライセンス) is made from licenses/licenses.toml by tools/licenses.py,
    which copies each text into licenses/ and writes ios32/LicenseTexts.swift. It is only true while
    it is not stale, and nothing in a build would say that it was: a crate added to Cargo.lock, a
    library vendored under third_party/, a guest library shipped beside libxml2 or a static library
    linked by its path would ship with no notice, and a licence updated at its source would go on
    being shown as it was. The app's own entry is to be there, first, and to be the three files at
    the root -- the App Store permission, the names and the GPL -- and LICENSE is the GPL's text as
    the FSF publishes it, by its MD5, which is written here as well as in the tool so that neither
    alone can be moved to fit an edited text. So the tool's own reading is held here to find
    nothing, and then to find each of those in a copy of the tree spoiled one way at a time -- and
    `--write` to put right what is its to put right.
    """
    print("\nthe licences cover what the app is made of")
    left = licenses.problems()
    check("nothing is missing or stale: every crate, folder and library has an entry, every text is its "
          "source's, and the Swift is what the texts make", left, [])
    if left:
        return  # the spoilings below are of a tree that is not stale

    def spoiled(how) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = _licence_tree(Path(tmp))
            try:
                how(root)
            except AssertionError as e:
                return [f"the spoiling did not apply: {e}"]
            return licenses.problems(root)

    def edit(rel: str, old: str, new: str):
        def apply(root: Path) -> None:
            text = (root / rel).read_text()
            assert old in text, (rel, old)
            (root / rel).write_text(text.replace(old, new, 1))
        return apply

    def without_entry(crate: str):
        def apply(root: Path) -> None:
            text = (root / licenses.MANIFEST).read_text()
            entries = text.split("\n[[component]]\n")
            kept = [e for e in entries if f'\ncrate = "{crate}"\n' not in e]
            assert len(kept) == len(entries) - 1, crate
            (root / licenses.MANIFEST).write_text("\n[[component]]\n".join(kept))
        return apply

    check("the GPL's MD5 the tool holds LICENSE to is the published text's, and LICENSE is that text",
          (licenses.GPL3_MD5, hashlib.md5((ROOT / "LICENSE").read_bytes()).hexdigest(), licenses.OWN_TEXTS),
          ("d32239bcb673463ab874e80d47fae504", "d32239bcb673463ab874e80d47fae504",
           ["LICENSE-APPSTORE.md", "TRADEMARKS.md", "LICENSE"]))

    def without_own(root: Path) -> None:
        text = (root / licenses.MANIFEST).read_text()
        entries = text.split("\n[[component]]\n")
        kept = [e for e in entries if "\nown = true\n" not in e]
        assert len(kept) == len(entries) - 1
        (root / licenses.MANIFEST).write_text("\n[[component]]\n".join(kept))

    def own_last(root: Path) -> None:
        text = (root / licenses.MANIFEST).read_text()
        head, system = text.split("\n[system]\n")
        entries = head.split("\n[[component]]\n")
        own = next(e for e in entries if "\nown = true\n" in e)
        entries.remove(own)
        (root / licenses.MANIFEST).write_text("\n[[component]]\n".join(entries + [own.split("\n\n#")[0] + "\n"])
                                             + "\n[system]\n" + system)

    lines = {f: len((ROOT / f).read_text().rstrip().splitlines()) for f in licenses.OWN_TEXTS}
    gpl = (ROOT / "LICENSE").read_text()
    lock = (ROOT / licenses.LOCK).read_text()
    miniz = re.search(r'name = "miniz_oxide"\nversion = "([^"]+)"', lock)[1]
    cfg_if = re.search(r'name = "cfg-if"\nversion = "([^"]+)"', lock)[1]
    cases = [
        ("the untouched copy", lambda root: None, []),
        ("the app's own entry taken out", without_own,
         ["licenses/licenses.toml has no entry of the app's own (own = true), which the screen lists first",
          "licenses/ios32.txt is no entry's text",
          "ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
        ("the app's own entry put after the rest", own_last,
         ["licenses/licenses.toml: the app's own entry, ios32, is not the first"]),
        ("the app's own entry without TRADEMARKS.md",
         edit(licenses.MANIFEST, '    { path = "TRADEMARKS.md" },\n', ""),
         ["licenses/licenses.toml: the app's own entry shows LICENSE-APPSTORE.md, TRADEMARKS.md, LICENSE, whole "
          "and in that order",
          f"licenses/ios32.txt is not its source's text any more (from line {lines['LICENSE-APPSTORE.md'] + 2}): "
          "run tools/licenses.py --write"]),
        ("a word of the GPL's text changed",
         edit("LICENSE", "Version 3, 29 June 2007", "Version 3, 29 June 2008"),
         ["LICENSE is not the GNU GPL version 3 as published (MD5 "
          + hashlib.md5(gpl.replace("Version 3, 29 June 2007", "Version 3, 29 June 2008", 1).encode()).hexdigest()
          + ", not d32239bcb673463ab874e80d47fae504); it is the GPL's own text and is not edited",
          "licenses/ios32.txt is not its source's text any more (from line "
          f"{lines['LICENSE-APPSTORE.md'] + lines['TRADEMARKS.md'] + 3 + next(k for k, l in enumerate(gpl.splitlines()) if 'Version 3, 29 June 2007' in l)}"
          "): run tools/licenses.py --write"]),
        ("a crate's entry taken out of the manifest", without_entry("cfg-if"),
         [f"rust/Cargo.lock has cfg-if {cfg_if}, and licenses/licenses.toml has no entry for it",
          "licenses/cfg-if.txt is no entry's text",
          "ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
        ("a folder vendored under third_party/", lambda root: (root / "third_party/zstd").mkdir(),
         ["third_party/zstd is in the tree, and no entry of licenses/licenses.toml covers it"]),
        ("a guest library shipped beside libxml2",
         lambda root: (root / licenses.GUEST_LIBRARIES / "libsqlite3.0.guestlib").write_bytes(b""),
         ["ios32/GuestLibraries/libsqlite3.0.guestlib is shipped in the bundle, and no entry of "
          "licenses/licenses.toml covers it"]),
        ("a static library linked by its path from somewhere no entry covers",
         edit(licenses.PROJECT, '"$(SRCROOT)/build/third_party/iphoneos/libffi.a",',
              '"$(SRCROOT)/build/third_party/iphoneos/libffi.a",\n\t\t\t\t\t"$(SRCROOT)/vendor/libzstd.a",'),
         ["ios32.xcodeproj/project.pbxproj links $(SRCROOT)/vendor/libzstd.a, and no entry of "
          "licenses/licenses.toml covers it or says it builds it"]),
        ("a library built beside capstone's and libffi's that no entry says it builds",
         edit(licenses.PROJECT, '"$(SRCROOT)/build/third_party/iphoneos/libffi.a",',
              '"$(SRCROOT)/build/third_party/iphoneos/libffi.a",\n\t\t\t\t\t'
              '"$(SRCROOT)/build/third_party/iphoneos/libzstd.a",'),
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
        ("a crate moved to a version cargo has not fetched",
         edit(licenses.LOCK, f'name = "miniz_oxide"\nversion = "{miniz}"', 'name = "miniz_oxide"\nversion = "0.8.999"'),
         ["miniz_oxide 0.8.999's Cargo.toml is not in cargo's registry under " + str(licenses.cargo_home())
          + " (a build of the Rust core fetches it)",
          "miniz_oxide's text cannot be read from its source: miniz_oxide 0.8.999 is not in cargo's registry under "
          + str(licenses.cargo_home()) + " (a build of the Rust core fetches it)",
          "ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
        ("a crate said to be offered under less than it publishes",
         edit(licenses.MANIFEST, 'offered = "MIT OR Zlib OR Apache-2.0"', 'offered = "MIT OR Zlib"'),
         [f"miniz_oxide {miniz} is published under MIT OR Zlib OR Apache-2.0, and licenses/licenses.toml says it "
          "is offered under MIT OR Zlib",
          "ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
        ("a licence changed at its source",
         edit("third_party/capstone/LICENSE.TXT", "Copyright (c) 2013, COSEINC.", "Copyright (c) 2013-2026, COSEINC."),
         ["licenses/capstone.txt is not its source's text any more (from line 6): run tools/licenses.py --write"]),
        ("a text taken out of licenses/", lambda root: (root / "licenses/libffi.txt").unlink(),
         ["licenses/libffi.txt is missing: run tools/licenses.py --write"]),
        ("the Swift edited by hand",
         edit(licenses.SWIFT, 'license: "Zlib"', 'license: "MIT"'),
         ["ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
    ]
    # The Rust standard library's notices: the release they are, the manifest's version, a notice changed
    # in them, a file beside them that nothing reads.
    recorded = (ROOT / "licenses/sources/rust-std/rustc-version.txt").read_text().strip()
    version = re.fullmatch(r"rustc (\S+) \(.*\)", recorded)[1]
    running = licenses.toolchain_version(ROOT)
    other = "rustc 1.99.0 (0000000aa 2026-01-01)"
    cases += [
        ("the Rust standard library's version not the release its notices are",
         edit(licenses.MANIFEST, f'version = "{version}"', 'version = "1.99.0"'),
         [f"licenses/sources/rust-std/rustc-version.txt says {recorded!r}, and licenses/licenses.toml says rust-std "
          "is 1.99.0",
          "ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
        ("the Rust standard library's notices another release's than the toolchain's",
         lambda root: (edit(licenses.MANIFEST, f'version = "{version}"', 'version = "1.99.0"')(root),
                       (root / "licenses/sources/rust-std/rustc-version.txt").write_text(other + "\n")),
         ([f"the Rust toolchain rust-toolchain.toml names is {running}, and rust-std's notices are {other}'s: copy "
           "them again from it (see licenses/licenses.toml)"] if running else [])
         + ["ios32/LicenseTexts.swift is not what the texts make: run tools/licenses.py --write"]),
        ("a notice of the toolchain's COPYRIGHT-library changed",
         edit("licenses/sources/rust-std/COPYRIGHT-library.txt", "Copyright: 2019 The Crossbeam Project Developers",
              "Copyright: 2019-2026 The Crossbeam Project Developers"),
         ["licenses/rust-std.txt is not its source's text any more (from line …"]),
        # memchr 2.8.0's, aho-corasick's, regex's...: of crates std is not built with for iOS, which are not shown.
        ("a notice of the toolchain's COPYRIGHT-library changed in a crate std is not built with for iOS",
         edit("licenses/sources/rust-std/COPYRIGHT-library.txt", "Copyright (c) 2015 Andrew Gallant",
              "Copyright (c) 2015-2026 Andrew Gallant"),
         []),
        ("the text of a licence the standard library's in-tree files are under taken out of its entry",
         edit(licenses.MANIFEST, '    { path = "licenses/sources/rust-std/Unicode-3.0.txt", heading = '
                                 '"Unicode-3.0: library/core/src/unicode" },\n', ""),
         ["the in-tree files of licenses/sources/rust-std/COPYRIGHT-library.txt are under Unicode-3.0, and rust-std's "
          "text has no Unicode-3.0 text: copy $(rustc --print sysroot)/share/doc/rust/licenses/Unicode-3.0.txt into "
          "licenses/sources/rust-std/ and add it to the entry's texts, with a heading",
          "licenses/rust-std.txt is not its source's text any more (from line …",
          "licenses/sources/rust-std/Unicode-3.0.txt is no entry's source"]),
        ("a file under licenses/sources/ that no entry reads",
         lambda root: (root / "licenses/sources/rust-std/Apache-2.0.txt").write_text("Apache License\n"),
         ["licenses/sources/rust-std/Apache-2.0.txt is no entry's source"]),
    ]

    def matched(got: list[str], want: list[str]) -> list[str]:
        """`got`, with a sentence that begins as a wanted one ending in … given as that one."""
        return [next((w for w in want if w.endswith("…") and g.startswith(w[:-1])), g) for g in got]
    found = [(name, matched(spoiled(how), want)) for name, how, want in cases]
    check("...and a copy of the tree spoiled one way at a time is found stale by each, in the words that say how",
          found, [(name, want) for name, _, want in cases])
    # A channel moves by itself: the day a release came out, every build began to use it, and the notices
    # were the last one's.
    check("rust-toolchain.toml names a release and no channel, the one the standard library's notices are of",
          tomllib.loads((ROOT / "rust-toolchain.toml").read_text())["toolchain"]["channel"],
          next(c.version for c in licenses.load(ROOT)[0] if c.id == "rust-std"))
    if running is None:
        print("  \033[33mskip\033[0m no rustc to ask, so the Rust standard library's notices were not held to the "
              "toolchain's release")
    else:
        std = next(c for c in licenses.load(ROOT)[0] if c.id == "rust-std")
        check("...and the Rust standard library's notices are the release of the toolchain rust-toolchain.toml names",
              (running, version), (recorded, std.version))

    # --write puts right what is its own to: the texts and the Swift. An entry is the manifest's.
    with tempfile.TemporaryDirectory() as tmp:
        root = _licence_tree(Path(tmp))
        edit("third_party/capstone/LICENSE.TXT", "Copyright (c) 2013, COSEINC.", "Copyright (c) 2013-2026, COSEINC.")(root)
        (root / "licenses/libffi.txt").unlink()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            left = licenses.write(root)
        mended = (left, sorted(out.getvalue().splitlines()),
                  "Copyright (c) 2013-2026, COSEINC." in (root / licenses.SWIFT).read_text())
        without_entry("cfg-if")(root)
        with contextlib.redirect_stdout(io.StringIO()):
            still = licenses.write(root)
    check("--write copies a changed text and a missing one again and writes the Swift from them; an entry it "
          "cannot make, and says so",
          (mended, still),
          (([], ["wrote ios32/LicenseTexts.swift", "wrote licenses/capstone.txt", "wrote licenses/libffi.txt"], True),
           [f"rust/Cargo.lock has cfg-if {cfg_if}, and licenses/licenses.toml has no entry for it",
            "licenses/cfg-if.txt is no entry's text"]))

    # The command the README gives says the same, with its status.
    ran = subprocess.run([sys.executable, str(ROOT / "tools/licenses.py")], capture_output=True, text=True,
                         timeout=120)
    check("`tools/licenses.py` says the tree is up to date, with status 0",
          (ran.returncode, ran.stdout.strip().splitlines()[-1:]),
          (0, [f"licenses: {len(licenses.load(ROOT)[0])} entries, each with its text, and "
               "ios32/LicenseTexts.swift is theirs"]))


def _licences_as_compiled(swift: Path) -> tuple[str, dict]:
    """ios32/LicenseEntry.swift, `swift` (the generated file), ios32/LicenseLayout.swift and
    ios32/Localisation.swift as the app compiles them, printed back by tools/licenses_check.swift. Built into build/tmp/licenses_check when any of them is
    newer than what is there. Returns (why it could not be asked, empty when it was; the entries)."""
    out = ROOT / "build/tmp/licenses_check"
    out.mkdir(parents=True, exist_ok=True)
    binary = out / ("check" if swift == ROOT / licenses.SWIFT else "check-other")
    sources = [ROOT / "ios32/LicenseEntry.swift", swift, ROOT / "ios32/LicenseLayout.swift",
               ROOT / "ios32/Localisation.swift", ROOT / "tools/licenses_check.swift"]
    if swift != ROOT / licenses.SWIFT or not binary.exists() \
            or any(binary.stat().st_mtime < p.stat().st_mtime for p in sources):
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-parse-as-library", "-module-cache-path",
                            str(ROOT / "build/swift-module-cache"), *map(str, sources), "-o", str(binary)],
                           capture_output=True, text=True, timeout=600)
        if r.returncode != 0:
            return "it does not build: " + r.stderr.strip()[-2000:], {}
    ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
    if ran.returncode != 0:
        return f"it exited {ran.returncode}: {ran.stderr.strip()[-2000:]}", {}
    return "", json.loads(ran.stdout)


@tier("mac")
def check_the_licenses_read_back_as_their_texts() -> None:
    """The entries the app compiles are the manifest's, the app's own first, each text the file's byte for byte.

    The texts go into the app as raw string literals, which is one more place for a text to become
    another -- an escape, a delimiter inside the text, a line ending, the last newline. So the
    generated file is compiled as the app compiles it and every entry printed back
    (tools/licenses_check.swift) and held to licenses/: the fields to the manifest and Cargo.lock, the
    order to the names', and the text to the file. The app's own is `own` and not one of the rest,
    and its text is LICENSE-APPSTORE.md, TRADEMARKS.md and LICENSE at the root, a blank line apart.
    What each page shows of its text (LicenseLayout, its paragraphs rather than its lines) has the
    text's words in their order, and the blocks the rule makes of the GPL, capstone's BSD and LLVM
    texts and the Rust notices are the ones it was tried to make. Then a copy of the tree whose TRADEMARKS.md says the literal's delimiter and its escape is
    written and compiled the same way, and reads back as written.
    """
    print("\nthe licences read back as their texts")
    why, entries = _licences_as_compiled(ROOT / licenses.SWIFT)
    check("the generated Swift builds and runs with the model the app has", why, "")
    if why:
        return
    components, _, _ = licenses.load(ROOT)
    rest = sorted((c for c in components if not c.own), key=lambda c: (c.name.casefold(), c.id))
    own = entries["own"] or {}
    root_files = "\n\n".join((ROOT / f).read_text().rstrip() for f in licenses.OWN_TEXTS)
    check("the app's own entry is `own`: Purple Emulator, GPL-3.0-only with its words for the App Store's "
          "permission and no version, its text the three files at the root in order",
          ({k: own.get(k) for k in ("id", "name", "version", "license", "licenseName", "offered", "summary")},
           own.get("text") == root_files, own.get("text", "") + "\n" == (ROOT / "licenses/ios32.txt").read_text()),
          ({"id": "ios32", "name": "Purple Emulator", "version": "", "license": "GPL-3.0-only",
            "licenseName": "GPL-3.0-only（App Store で配布するための追加の許可つき）", "offered": None,
            "summary": "GPL-3.0-only（App Store で配布するための追加の許可つき）"}, True, True))
    check("...and the rest in the order of their names", [e["id"] for e in entries["thirdParty"]], [c.id for c in rest])
    check("...each entry's fields the manifest's, a crate's version Cargo.lock's, and its summary the version "
          "and the licence",
          [(e["name"], e["version"], e["license"], e["licenseName"], e["offered"], e["summary"])
           for e in entries["thirdParty"]],
          [(c.name, c.version, c.license, None, c.offered, f"{c.version} · {c.license}") for c in rest])
    check("...and each text licenses/<id>.txt's, byte for byte, but for the file's last newline",
          [e["id"] for e in entries["thirdParty"]
           if e["text"] + "\n" != (ROOT / "licenses" / f"{e['id']}.txt").read_text(encoding="utf-8")], [])
    check("...with the vendored libraries' and the crates' words in them",
          [w for w in ("Copyright (c) 2013, COSEINC.", "University of Illinois/NCSA",
                       "libffi - Copyright (c) 1996-2026  Anthony Green, Red Hat, Inc and others.",
                       "Daniel Veillard", "Jonas Schievink", "Alex Crichton", "Sam Rijs", "oyvindln",
                       "Copyright notices for The Rust Standard Library", "1991-2024 Unicode, Inc")
           if not any(w in e["text"] for e in entries["thirdParty"])], [])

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
           len(re.findall(r"(?m)^== .+ ==$", (ROOT / "licenses/rust-std.txt").read_text(encoding="utf-8")))))

    # A text that says the literal's own delimiter and escape.
    with tempfile.TemporaryDirectory() as tmp:
        root = _licence_tree(Path(tmp))
        with open(root / "TRADEMARKS.md", "a") as fh:
            fh.write('\nIt says """# and \\# and ends.\n')
        with contextlib.redirect_stdout(io.StringIO()):
            left = licenses.write(root)
        why, mine = _licences_as_compiled(root / licenses.SWIFT)
        written = "\n\n".join((root / f).read_text().rstrip() for f in licenses.OWN_TEXTS)
    check("a text with the literal's delimiter and escape in it reads back as written, the app's own still the "
          "one `own`",
          (left, why, (mine.get("own") or {}).get("text") == written, 'It says """# and \\# and ends.' in written,
           [e["id"] for e in mine.get("thirdParty", [])]),
          ([], "", True, True, [c.id for c in rest]))


def _std_parts(source: str, shown: str) -> tuple[str, dict[str, str], list[str], list[str]]:
    """Of the toolchain's COPYRIGHT-library and what licenses/rust-std.txt shows of it: the source's head (what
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
    COPYRIGHT-library, kept as text in licenses/sources/rust-std/ -- are 1.4 MB, most of it the same
    licences' texts again, the Apache License some 120 times. tools/licenses.py keeps of them the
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
    under a heading; the notice files all there; and the whole a twentieth of the source or less.
    """
    print("\nthe Rust standard library's notices are condensed and kept")
    source = (ROOT / "licenses/sources/rust-std/COPYRIGHT-library.txt").read_text(encoding="utf-8")
    shown = (ROOT / "licenses/rust-std.txt").read_text(encoding="utf-8")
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
    sysroot = licenses.toolchain_sysroot(ROOT)
    if sysroot is None:
        print("  \033[33mskip\033[0m no rustc to ask, so the crates given from the toolchain's library/vendor/ "
              "were not held to it")
        vendored = []
    else:
        vendored = []
        for line in supplied:
            directory = sysroot / licenses.LIBRARY / "vendor" / line[2:]
            package = tomllib.loads((directory / "Cargo.toml").read_text(encoding="utf-8"))["package"]
            files = sorted(p for p in directory.iterdir() if p.is_file() and licenses.VENDOR_NOTICE.match(p.name))
            section = {s.strip() for s in shown[shown.index(line + "\n"):].split("\n📦 ", 1)[0].split("\n")}
            own = [f"Authors: {', '.join(package.get('authors', []))}".rstrip(), f"License: {package['license']}",
                   f"From: the toolchain's library/vendor/{line[2:]}/, as COPYRIGHT-library does not list it"]
            own += [p.name for p in files]
            held = {l.strip() for p in files for l in p.read_text(encoding="utf-8").split("\n")
                    if re.match(r"\s*(Copyright|©|\(c\))", l) and not template.match(l.strip())}
            vendored.append((line, [w for w in own if w not in section] + sorted(held - kept), bool(files)))
    check("...and of a crate they do not list, given from the toolchain's copy of its source, its authors and licence, "
          "where it is from, its licence files and every copyright line in them",
          vendored, [(line, [], True) for line in supplied] if sysroot else [])

    # The texts: each once, each pointed to; and those the in-tree files are under.
    headings = [t["heading"] for c in tomllib.loads((ROOT / licenses.MANIFEST).read_text())["component"]
                if c["id"] == "rust-std" for t in c["texts"] if "heading" in t]
    condensed = shown[:shown.index(f"\n== {headings[0]} ==\n")] if headings else shown
    ends = re.findall(r"(?m)^== (.+) ==$", condensed)
    pointed = sorted(set(re.findall(r"\[(.+?): its text is at the end\]", shown)))
    in_tree = licenses.in_tree_licences(source)
    check("...each text the notices point to printed once, and each pointed to; every licence the in-tree files are "
          "under with its text under a heading, those no crate's notice gives after the notices",
          (len(ends) == len(set(ends)), pointed == sorted(ends),
           [l for l in in_tree if not re.search(rf"(?m)^== {re.escape(l)}[ ,:].* ==$|^== {re.escape(l)} ==$", shown)],
           [l for l in in_tree if not any(e.split(",")[0] == l for e in ends)
            and not any(h.startswith(l + ":") for h in headings)]),
          (True, True, [], []))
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


def _fake_sysroot(into: Path, real: Path, targets: list[str], extra: str | None = None, source: bool = True,
                  without: str | None = None) -> Path:
    """A sysroot of empty files named as `real`'s standard library for `targets` (with `extra`, a file name, added
    to the first's), and the library's Cargo.lock and vendored crates linked to `real`'s -- all of them, none
    (source False), or all but the crate `without`."""
    fake = into / "sysroot"
    for k, target in enumerate(targets):
        lib = fake / "lib/rustlib" / target / "lib"
        lib.mkdir(parents=True)
        for f in (real / "lib/rustlib" / target / "lib").iterdir():
            (lib / f.name).write_bytes(b"")
        if extra and k == 0:
            (lib / extra).write_bytes(b"")
    if source:
        library = fake / licenses.LIBRARY
        (library / "vendor").mkdir(parents=True)
        (library / "Cargo.lock").symlink_to(real / licenses.LIBRARY / "Cargo.lock")
        for crate in (real / licenses.LIBRARY / "vendor").iterdir():
            if crate.name != without:
                (library / "vendor" / crate.name).symlink_to(crate)
    return fake


@tier("anywhere")
def check_the_rust_standard_librarys_notices_are_of_what_it_is_built_with_for_ios() -> None:
    """The Rust standard library's notices are of the crates std is built with for iOS, each at its version, and nothing else.

    The toolchain's COPYRIGHT-library lists 141 crates: the library workspace's for every target and
    feature and the tools' that make its source -- clap and regex, SGX's fortanix-sgx-abi (MPL-2.0),
    UEFI's r-efi (which offers LGPL), wasm's, Hermit's -- and an app carries only what std is built
    with for its target. tools/licenses.py keeps the crates std depends on in the library's
    Cargo.lock that the toolchain's standard library for aarch64-apple-ios and -sim has, at the
    lock's versions, gives those COPYRIGHT-library does not list from the toolchain's library/vendor/,
    and stops on a crate of those standard libraries that std does not depend on and the manifest's
    `std_unlinked` does not name. Held here, against the toolchain read apart from the tool: the
    crates shown are those, and the tool's; the manifest names every other crate of the standard
    library and nothing else; no crate the source lists that std is not built with is shown, and of a
    crate it lists at several versions, only the lock's; the head is kept whole. Then a copy of the
    tree, with a sysroot of empty files named as the toolchain's, spoiled one way at a time: a crate
    no one has classified, a crate std depends on said not to be linked, one that is not linked no
    longer said to be, a target the toolchain has no standard library for, no rust-src, and a crate
    COPYRIGHT-library does not list without its vendored copy -- each stops the tool, in the words
    that say which.
    """
    print("\nthe Rust standard library's notices are of what it is built with for iOS")
    sysroot = licenses.toolchain_sysroot(ROOT)
    check("there is a rustc to ask for its sysroot", sysroot is not None, True)
    if sysroot is None:
        return
    manifest = tomllib.loads((ROOT / licenses.MANIFEST).read_text())
    entry = next(c for c in manifest["component"] if c["id"] == "rust-std")
    std = next(c for c in licenses.load(ROOT)[0] if c.id == "rust-std")
    linked, others = _what_std_is_built_with(sysroot, entry["std_for"])
    source = (ROOT / "licenses/sources/rust-std/COPYRIGHT-library.txt").read_text(encoding="utf-8")
    shown = (ROOT / "licenses/rust-std.txt").read_text(encoding="utf-8")
    head, crates, listed, _ = _std_parts(source, shown)
    try:
        tools = [f"📦 {n}-{v}" for n, v in licenses.std_crates(ROOT, std).linked]
    except licenses.Unreadable as e:
        tools = [str(e)]
    check("the crates shown are those std depends on in the library's Cargo.lock that the toolchain's standard "
          "library for aarch64-apple-ios and -sim has, at the lock's versions, and the tool's",
          (entry["std_for"], listed, tools),
          (["aarch64-apple-ios", "aarch64-apple-ios-sim"], [f"📦 {n}-{v}" for n, v in linked],
           [f"📦 {n}-{v}" for n, v in linked]))
    check("...the manifest's std_unlinked names every other crate of those standard libraries, each with why",
          (sorted(entry["std_unlinked"]), all(w.strip() for w in entry["std_unlinked"].values())),
          (sorted(others), True))
    lock_versions = {n: v for n, v in linked}
    versions = collections.defaultdict(list)
    for line in crates:
        versions[licenses.CRATE_HEADING.fullmatch(line)[1]].append(licenses.CRATE_HEADING.fullmatch(line)[2])
    shown_versions = collections.defaultdict(list)
    for line in listed:
        shown_versions[licenses.CRATE_HEADING.fullmatch(line)[1]].append(licenses.CRATE_HEADING.fullmatch(line)[2])
    others_listed = ("clap", "regex", "rayon", "serde", "fortanix-sgx-abi", "r-efi", "r-efi-alloc", "wasip1",
                     "wasip2", "wasip3", "wit-bindgen", "hermit-abi", "dlmalloc", "moto-rt", "vex-sdk", "unwinding",
                     "getopts", "rustc-literal-escaper", "foldhash", "rand")
    check("...no crate std is not built with for iOS is shown (of clap, regex, fortanix-sgx-abi, r-efi, wasm's, "
          "Hermit's... that the toolchain's notices list), and of one they list at other versions or several, only "
          "the lock's",
          ([n for n in others_listed if n in versions and n in shown_versions],
           [n for n in ("clap", "fortanix-sgx-abi", "r-efi") if n not in versions],
           {n: (vs, shown_versions[n]) for n, vs in versions.items()
            if n in lock_versions and vs != [lock_versions[n]]}),
          ([], [], {n: (vs, [lock_versions[n]]) for n, vs in versions.items()
                    if n in lock_versions and vs != [lock_versions[n]]}))
    check("...which is so of some: hashbrown, libc and memchr, in 1.100.1",
          sorted(n for n, vs in versions.items() if n in lock_versions and vs != [lock_versions[n]]) != [], True)
    trimmed = "\n".join(licenses._trim(head.split("\n")))
    check("...and the head -- the short and longer versions, the in-tree files -- kept whole",
          (trimmed in shown, "Short version for non-lawyers" in trimmed, "In-tree files" in trimmed,
           "library/core/src/unicode" in trimmed), (True, True, True, True))

    # A copy of the tree and a sysroot of empty files named as the toolchain's, spoiled one way at a time.
    def spoiled(how, **fake) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = _licence_tree(Path(tmp))
            made = _fake_sysroot(Path(tmp), sysroot, entry["std_for"], **fake)
            if how:
                text = (root / licenses.MANIFEST).read_text()
                old, new = how
                if old not in text:
                    return [f"the spoiling did not apply: {old!r}"]
                (root / licenses.MANIFEST).write_text(text.replace(old, new, 1))
            return licenses.problems(root, sysroot=made)
    cannot = "rust-std's text cannot be read from its source: "
    unnamed = ("the toolchain's standard library for {} has {}, which std does not depend on (the library's "
               "Cargo.lock) and licenses/licenses.toml's rust-std does not name in `std_unlinked`: say whether the "
               "app carries it")
    first, second = entry["std_for"]
    vendored = sorted(set(listed) - set(crates))
    cases = [
        ("the copy, untouched", None, {}, []),
        ("a crate in the standard library for iOS that no one has classified", None,
         {"extra": "libnewcrate-0123456789abcdef.rlib"}, [cannot + unnamed.format(first, "newcrate")]),
        ("a crate std depends on said not to be linked",
         ('std_unlinked.sysroot = ', 'std_unlinked.memchr = "a mistake"\nstd_unlinked.sysroot = '), {},
         [cannot + "licenses/licenses.toml's rust-std names memchr in `std_unlinked`, and std depends on it (the "
          "library's Cargo.lock)"]),
        ("a crate that is not linked no longer said to be",
         (next((line for line in (ROOT / licenses.MANIFEST).read_text().splitlines(keepends=True)
                if line.startswith("std_unlinked.getopts = ")), "std_unlinked.getopts, which the manifest has not"),
          ""), {},
         [cannot + unnamed.format(first, "getopts") + "; " + unnamed.format(second, "getopts")]),
        ("a crate said not to be linked that no standard library has",
         ('std_unlinked.sysroot = ', 'std_unlinked.left_behind = "gone"\nstd_unlinked.sysroot = '), {},
         [cannot + "licenses/licenses.toml's rust-std names left_behind in `std_unlinked`, and the standard library "
          f"for {first} and {second} has no such crate"]),
        ("a target the toolchain has no standard library for",
         ('std_for = ["aarch64-apple-ios", "aarch64-apple-ios-sim"]',
          'std_for = ["aarch64-apple-ios", "aarch64-apple-ios-sim", "aarch64-apple-tvos"]'), {},
         [cannot + "the toolchain has no standard library for aarch64-apple-tvos: …"]),
        ("no rust-src", None, {"source": False},
         [cannot + "…/lib/rustlib/src/rust/library/Cargo.lock is not there: it says which crates std depends on, at "
          "which versions, and is the rust-src component's (rustup component add rust-src)"]),
    ]
    if vendored:
        crate = vendored[0][2:]
        name, version = licenses.CRATE_HEADING.fullmatch(vendored[0]).groups()
        cases.append((f"{crate}, which COPYRIGHT-library does not list, without its vendored copy", None,
                      {"without": crate},
                      [cannot + f"std is built with {name} {version} for {first} and {second}, which "
                       "licenses/sources/rust-std/COPYRIGHT-library.txt does not list, and the toolchain's copy of it "
                       "cannot be read: …"]))

    def matched(got: list[str], want: list[str]) -> list[str]:
        """`got`, with a sentence that matches a wanted one with … in it given as that one."""
        def fits(g: str, w: str) -> bool:
            if "…" not in w:
                return g == w
            parts = w.split("…")
            return g.startswith(parts[0]) and g.endswith(parts[-1]) and all(p in g for p in parts)
        return [next((w for w in want if fits(g, w)), g) for g in got]
    found = [(name, matched(spoiled(how, **fake), want)) for name, how, fake, want in cases]
    check("...and a copy of the tree with a sysroot as the toolchain's is spoiled one way at a time, and each stops "
          "the tool, in the words that say which",
          found, [(name, want) for name, _, _, want in cases])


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
    shown = (ROOT / "licenses/libxml2.txt").read_text(encoding="utf-8")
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
    """設定 ends with a group of ライセンス, プライバシーポリシー, the build and ログを送る, in that order; the first opens the list.

    The row is the first of the build's section, the screen's last -- the four rows about the app
    rather than a setting of it, together -- and a NavigationLink to LicensesView; its name is in the
    catalog in both languages, as
    the list's and the page's words are. The project's ios32 folder is synchronised with the file
    system, so the three files are compiled because they are there: the project names none of them
    and excepts none of them, and a build without the JIT leaves none of them out.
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
    check("...the first a link to the list, named ライセンス",
          ("        NavigationLink {\n            LicensesView()\n        } label: {\n"
           '            Text("ライセンス")\n        }\n' in section,
           section.count("NavigationLink"), "private var licensesSection" in view), (True, 1, False))
    page = read_source("ios32/LicensesView.swift")
    check("the page is a text view that cannot be edited and can be selected and scrolled",
          [w for w in ("view.isEditable = false", "view.isSelectable = true", "view.isScrollEnabled = true",
                       "view.dataDetectorTypes = []", "view.adjustsFontForContentSizeCategory = true")
           if w not in page], [])
    check("...and the app's own licence a section of its own before the rest",
          page.index("            if let own {\n                Section {\n                    LicenseRow(entry: own)")
          < page.index("                ForEach(thirdParty) { LicenseRow(entry: $0) }"), True)

    catalog = json.loads((ROOT / "ios32/Localizable.xcstrings").read_text())["strings"]
    words = {k: catalog.get(k, {}).get("localizations", {}).get("en", {}).get("stringUnit", {}).get("value")
             for k in ("ライセンス", "ライセンス %@", "ライセンス %1$@（%2$@ から選択）", "バージョン: %@",
                       "このアプリに組み込まれている、ほかの開発者によるソフトウェアとそのライセンスです。",
                       "GPL-3.0-only（App Store で配布するための追加の許可つき）")}
    check("the row's, the list's and the page's words are in the catalog, in English too",
          words, {"ライセンス": "Licenses", "ライセンス %@": "License %@",
                  "ライセンス %1$@（%2$@ から選択）": "License %1$@ (chosen from %2$@)", "バージョン: %@": "Version: %@",
                  "このアプリに組み込まれている、ほかの開発者によるソフトウェアとそのライセンスです。":
                      "Software by other developers that is built into this app, and the licenses it is used under.",
                  "GPL-3.0-only（App Store で配布するための追加の許可つき）":
                      "GPL-3.0-only (with an additional permission for App Store distribution)"})

    project = (ROOT / licenses.PROJECT).read_text()
    exceptions = re.search(r"membershipExceptions = \((.*?)\);", project, re.S)[1]
    names = ("LicenseEntry.swift", "LicenseTexts.swift", "LicensesView.swift")
    check("the project's ios32 folder is synchronised, and compiles the three files without naming them",
          ("isa = PBXFileSystemSynchronizedRootGroup;" in project and "path = ios32;" in project,
           [n for n in names if n in project], [n for n in names if (ROOT / "ios32" / n).exists()],
           sorted(set(re.findall(r"IOS32_JIT_NOT_BUILT_\d = ([^;]+);", project)))),
          (True, [], list(names), ["JIT.xcstrings"]))
    readme = (ROOT / "README.md").read_text()
    notes = (ROOT / "docs/architecture.md").read_text()
    check("the README says how the list is made again, and the notes where it comes from",
          ("python3.14 tools/licenses.py --write" in readme, "licenses/licenses.toml" in readme,
           "tools/licenses.py" in notes, "ios32/LicenseTexts.swift" in notes), (True, True, True, True))
    licence = readme[readme.index("\n## License\n"):]
    end = licence.find("\n## ", 1)
    licence = licence if end < 0 else licence[:end]
    check("...and has a License section: GPL-3.0-only, the maintainer's App Store permission, contributions under "
          "the same terms, the names and the icon, and where the third parties' licences are",
          [w for w in ("GPL-3.0-only", "[LICENSE](LICENSE)", "[LICENSE-APPSTORE.md](LICENSE-APPSTORE.md)",
                       "i4M1k0SU", "pull request", "[TRADEMARKS.md](TRADEMARKS.md)", "`licenses/`")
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

    ios32/LicensesView.swift, with the model, the generated entries, the layout and the
    localisation, is built for Mac Catalyst with tools/licenses_view_check.swift for a main, which
    draws the list in a navigation stack as 設定 pushes it, counts its rows, opens each as a tap does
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
    files = tuple(ROOT / f for f in ("ios32/LicenseEntry.swift", licenses.SWIFT, "ios32/LicenseLayout.swift",
                                     "ios32/LicensesView.swift", "ios32/Localisation.swift"))
    driver = (ROOT / "tools/licenses_view_check.swift").read_text()
    why, lines = _run_catalyst_driver("LicensesProbe", driver, files)
    if why.startswith("there is no window server"):
        print(f"  \033[33mskip\033[0m {why}")
        return
    check("the driver runs", why, "")
    if why:
        return
    said = [json.loads(line) for line in lines if line.startswith("{")]
    components, _, _ = licenses.load(ROOT)
    own = next(c for c in components if c.own)
    rest = sorted((c for c in components if not c.own), key=lambda c: (c.name.casefold(), c.id))
    steps = [s["step"] for s in said]
    want = ["the list"] + ["open"] * (1 + len(rest)) + ["without an own entry"]
    check("it lists, opens the app's own row and then every other, and lists without an entry of the app's own",
          steps, want)
    if steps != want:
        return
    first, pages, bare = said[0], said[1:-1], said[-1]
    check("the list is titled ライセンス: a section of the app's own row and one of a row a part, each row with "
          "room for its two lines; without the app's own, the second alone",
          (first["title"], first["rows"], first["every row two lines high"], bare["rows"]),
          ("ライセンス", [1, len(rest)], True, [len(rest)]))

    def heading(c) -> str:
        shown = c.license_name or c.license
        lines = [f"バージョン: {c.version}"] if c.version else []
        lines.append(f"ライセンス {shown}（{c.offered} から選択）" if c.offered else f"ライセンス {shown}")
        return "\n".join(lines)
    why, compiled = _licences_as_compiled(ROOT / licenses.SWIFT)
    shown = {e["id"]: e["shown"] for e in [compiled.get("own") or {}] + compiled.get("thirdParty", []) if e}
    check("each row opens its own page, the app's own first and the rest in the order of their names: titled with "
          "its name, pushed onto the list, of one text view",
          [(p["id"], p["title"], p["depth"], p["text views"]) for p in pages],
          [(c.id, c.name, 2, 1) for c in [own] + rest])
    check("...whose text is the heading, a blank line and the licence as LicenseLayout shows it -- the app's own, "
          "the App Store's permission, the names and the GPL",
          (why, [p["id"] for p, c in zip(pages, [own] + rest) if p["text"] != heading(c) + "\n\n" + shown.get(c.id, "")],
           pages[0]["text"].split("\n")[:3]),
          ("", [], ["ライセンス GPL-3.0-only（App Store で配布するための追加の許可つき）", "",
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
          (max([own] + rest, key=lambda c: len(shown.get(c.id, ""))).id, True, True, (True, True), (True, True),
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

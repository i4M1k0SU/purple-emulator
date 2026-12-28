"""What every check shares: where things are, check(), and the ways of reading a source file and running m32run."""

from __future__ import annotations

import functools
import gzip
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent

sys.path.insert(0, str(ROOT))
from tools import fixtures  # noqa: E402

# An app sits at `apps/<name>.app`, which is the shape the launcher keeps in
# its own Documents directory and so the shape an app copied off a phone
# arrives in. A test that cannot find its material skips rather than fails.
def staged(bundle: str, executable: str) -> Path:
    return ROOT / "apps" / bundle / executable

# The image `make apps` builds of a staged app's executable: under the bundle's
# own name, build/apps/<name>.app/guest.i32.
def staged_image(executable: Path) -> Path:
    return ROOT / "build" / "apps" / executable.parent.name / "guest.i32"


def fixture(part: str, overlay: Path | None = None) -> Path:
    """The staged executable that plays a part (tools/fixtures.py, PARTS), as the private overlay's
    fixtures.toml names it. With no such file, or no such part in it, a path under apps/ that is never
    there and says why -- so a check of it skips, as it does when the app is not staged."""
    return fixtures.where(part, overlay) or staged(f"({part}: not named in {fixtures.FILE_NAME})", part)


def fixture_image(part: str) -> Path:
    """The image `make apps` builds of the executable that plays a part: staged_image of it."""
    return staged_image(fixture(part))


def fixture_values(name: str) -> dict | None:
    """What a check knows of the staged app it is about -- the private overlay's fixture-values.toml table
    `name` (tools/fixtures.py, values) -- or None, said as a skip, as a check says an app that is not staged."""
    found = fixtures.values(name)
    if found is None:
        print(f"  \033[33mskip\033[0m no [{name}] in the private overlay's {fixtures.VALUES_FILE}")
    return found


def mix_args(name: str = "primary_mix") -> list[str] | None:
    """`--mix FILE` for m32run: the image's own functions its arms of the mix run, which only the private
    overlay knows (tools/fixtures.py, mix_file) -- or None, said as a skip, as fixture_values says a table
    that is not there."""
    path = fixtures.mix_file(name)
    if path is None:
        print(f"  \033[33mskip\033[0m no [{name}] in the private overlay's {fixtures.VALUES_FILE}")
        return None
    return ["--mix", str(path)]


# The app the local checks are mostly of, and its image, which `make image`
# builds from it (the Makefile's APP and IMAGE). The image's place is the
# part's, not the app's: build/fixtures/primary.i32.
PRIMARY = fixture("primary")

PRIMARY_IMAGE = fixtures.image("primary")

# armv6 with only LC_SYMTAB.
ARMV6_SYMTAB_APP = fixture("armv6_symtab")

# An app with categories of its own, and the one the checks of them were written for.
CATEGORIES_APP = fixture("categories")

CATEGORIES_IMAGE = fixture_image("categories")

# An app that imports libdispatch, and so one whose import traps lead to the
# queue shims at all.
DISPATCH_APP = fixture("dispatch")

DISPATCH_IMAGE = fixture_image("dispatch")

# Unity against the iOS 9.1 SDK, whose own code asks a *class* whether it
# conforms to a protocol.
CONFORMS_TO_PROTOCOL_APP = fixture("conforms_to_protocol")

M32RUN = ROOT / "build/m32run"

# m32run with the block JIT in it, which m32run itself has not: the checks that
# run the JIT run this one, and never without asking m32run_jit_is_stale first.
M32RUN_JIT = ROOT / "build/m32run-jit"

GEN_OBJECT = ROOT / "build/core/src/bridge/generated_bridges.o"

from tools.m32 import constants as C  # noqa: E402
from tools.source_unit import read_unit  # noqa: E402


def read_source(rel: str) -> str:
    """A source file as text, with the parts it was cut into put back.

    Every check that reads the tree as text asks here, so a file can be cut
    into parts without a check noticing: see tools/source_unit.py.
    """
    return read_unit(ROOT / rel)


def launcher_model() -> str:
    """The launcher's model, its settings' first: they are a file of their own, which the add-on's page has too."""
    return read_source("ios32/SettingsModel.swift") + "\n" + read_source("ios32/LauncherModel.swift")


def launcher_view() -> str:
    """The launcher's view, the sections of its settings first, for the same reason."""
    return read_source("ios32/SettingsSections.swift") + "\n" + read_source("ios32/LauncherView.swift")


def _make_prerequisites(dep: Path) -> list[Path]:
    """The files a compiler's .d file says an object was made from."""
    text = dep.read_text().replace("\\\n", " ")
    rule = text.split("\n", 1)[0]
    names = re.sub(r"\\ ", "\0", rule.split(":", 1)[1]).split()
    return [ROOT / n.replace("\0", " ") for n in names]


def m32run_jit_is_stale() -> str:
    """Why build/m32run-jit is not to be believed, or "" when it is.

    It is a second binary, and a suite that ran an old one would be told
    about a JIT, an interpreter or a probe that is no longer the tree's. So a
    check that runs it asks first, and a missing or old one is a failure and
    never a skip. It is not older than what it was linked from -- every
    object m32run links too, the Rust library, and its own objects under
    build/jit, the interpreter's with the JIT's arm among them -- and those
    are not older than any file the compiler read for them, by the
    dependency files it wrote beside them.
    """
    if not M32RUN_JIT.exists():
        return "build/m32run-jit is missing: make build/m32run-jit"
    linked = M32RUN_JIT.stat().st_mtime
    own = sorted((ROOT / "build/jit").rglob("*.o"))
    for must in ("core/src/jit.o", "core/src/jit_host.o", "core/src/interpreter.o", "core/host/m32run.o"):
        if ROOT / "build/jit" / must not in own:
            return f"build/jit/{must} is missing: make build/m32run-jit"
    mk = (ROOT / "Makefile").read_text()
    rust = re.search(r"(?m)^\$\(BUILD\)/m32run-jit: .*\$\((RUST_LIB|RUST_JIT_LIB)\)$", mk)
    lib = ROOT / ("build/rust-jit" if rust and rust[1] == "RUST_JIT_LIB" else "build/rust") \
        / "aarch64-apple-darwin/release/libios32_core.a"
    shared = [p for p in (ROOT / "build/core").rglob("*.o")
              if p != ROOT / "build/core/host/m32run.o"]
    for obj in own + shared + [lib]:
        if not obj.exists():
            return f"{obj.relative_to(ROOT)} is missing: make build/m32run-jit"
        if obj.stat().st_mtime > linked:
            return f"build/m32run-jit is older than {obj.relative_to(ROOT)}: make build/m32run-jit"
    for obj in own:
        dep = obj.with_suffix(".d")
        if not dep.exists():
            return f"{dep.relative_to(ROOT)} is missing: make build/m32run-jit"
        made = obj.stat().st_mtime
        for src in _make_prerequisites(dep):
            if not src.exists() or src.stat().st_mtime > made:
                return (f"{obj.relative_to(ROOT)} is older than {src.name}, or that is gone: "
                        "make build/m32run-jit")
    return ""


def frozen_record_holds(name: str, who: str) -> None:
    """What every part's frozen record is held to: tools/frozen.py's PARTS[name]. `who` answers.

    The record is what the part's differential asked, with a digest of what
    was answered, written down while the C++ and the Rust agreed -- both
    were held to it, each in its turn, until the C++ of the part was deleted
    -- and it is the tree's only while three things hold. Every run of the
    part is as the record has it, by the one implementation there is. Made
    again it is the same bytes
    however often, and those are the file's but for the lines that say the
    day -- the commit and the two compilers -- unless what it is a record of
    is gone (the interpreter's, of the C++ execute()): then making it is
    refused with the reason and where it was last made. And a record that says something
    else is noticed: one
    digit of one line of each run changed, a line taken out and a line put
    in each end a hold with status 1 and the line's name.

    A run over staged inputs holds the ones this tree has, and says how many
    of the record's it has not. Its lines are the private overlay's record and
    not the tree's (tools/frozen.py): where the overlay has one it is held,
    made again and spoiled as the tree's is, and where it has none the runs
    over staged inputs are skipped, and that is said.
    """
    from tools import frozen
    part = frozen.PARTS[name]
    if not part.path.exists():
        check(f"{part.file} is there", False, True)
        return
    held, counts = frozen.hold(name)
    check(f"{part.file}: every run is as the record has it, with {who} answering",
          ([(" ".join(h.run.args), h.input[:12], h.status, h.said.strip().splitlines()[-1:])
            for h in held if h.status != 0], len(held) >= sum(r.inputs is None for r in part.runs)),
          ([], True))
    if counts["held"] or counts["absent"] or counts["unrecorded"]:
        print(f"  ({counts['held']} staged inputs held, {counts['absent']} of the record's are not in this "
              f"tree and were skipped, {counts['unrecorded']} of this tree's are not in the record)")
    if counts["skipped"]:
        print(f"  ({frozen.shown(part.overlay)}, the private overlay's record, is not there: "
              f"{frozen.how_many_runs(counts['skipped'])} over staged inputs skipped)")

    def day(text: str) -> list[str]:
        return [l for l in text.splitlines() if not l.startswith(("# commit: ", "# clang: ", "# rustc: "))]
    tree = part.path.read_text()
    # The private overlay's record, which only a part with runs over staged inputs has.
    overlay = part.overlay.read_text() if part.staged and part.overlay.exists() else None
    if part.gone:
        # A record of something that is no longer there to ask: it is held, and
        # asking for it to be made says why it is not and changes nothing.
        said = [subprocess.run([sys.executable, str(ROOT / "tools/frozen.py"), verb, name], capture_output=True,
                               text=True) for verb in ("record", "print")]
        check(f"{part.file}: it cannot be made again, and `record` and `print` say so, say where it was last "
              "made, and leave the file as it is",
              ([(r.returncode != 0, r.stdout, part.gone in r.stderr) for r in said],
               part.path.read_text() == tree and (overlay is None or part.overlay.read_text() == overlay),
               all(f"# {l}".rstrip() in tree for l in part.says.splitlines())),
              ([(True, "", True)] * 2, True, True))
    else:
        made = [frozen.make(name) for _ in range(2)]
        check(f"{part.file}: made again it is the same bytes twice over, and they are the tree's but for the "
              "lines of the day",
              (made[0][0] == made[1][0], day(made[1][0]) == day(tree),
               [l.split(":")[0] for l in tree.splitlines()
                if l.startswith(("# commit: ", "# clang: ", "# rustc: "))]),
              (True, True, ["# commit", "# clang", "# rustc"]))
        if overlay is not None or made[1][1] is not None:
            check(f"{part.file}: ...and so is the private overlay's record of the runs over staged inputs",
                  (made[0][1] == made[1][1], made[1][1] is not None and overlay is not None
                   and day(made[1][1]) == day(overlay),
                   [l.split(":")[0] for l in (overlay or "").splitlines()
                    if l.startswith(("# commit: ", "# clang: ", "# rustc: "))]),
                  (True, True, ["# commit", "# clang", "# rustc"]))

    # A record that says something else. One line of each run that this tree
    # can make is spoiled three ways in turn, in the file the run's lines are in.
    spoiled = []
    with tempfile.TemporaryDirectory() as d:
        for run in part.runs:
            text = overlay if run.staged else tree
            if text is None:
                continue
            mine = [l for l in frozen.body(text) if l.startswith(run.prefix)]
            if run.inputs is not None:
                here = {frozen.sha256(q) for q in run.inputs()}
                mine = [l for l in mine if l[len(run.prefix):].split("/", 1)[0] in here]
            if not mine:
                continue
            victim = mine[len(mine) // 2]
            only = (run, victim[len(run.prefix):].split("/", 1)[0] if run.inputs is not None else "")
            words = victim.split()
            digit = "0" if words[-1][-1] != "0" else "1"
            extra = " ".join([words[0] + "-and-one-more", *words[1:]])
            for what, bad_text in (("a digit", text.replace(victim + "\n", victim[:-1] + digit + "\n")),
                                   ("a line gone", text.replace(victim + "\n", extra + "\n")),):
                bad = Path(d) / "record.txt"
                bad.write_text(bad_text)
                held, _ = frozen.hold(name, record=bad, only=only)
                named = [h for h in held if h.status == 1 and f"frozen {words[0]}" in h.said]
                also = [h for h in held if h.status == 1 and f"frozen {words[0]}-and-one-more: IN THE RECORD AND NOT RUN" in h.said]
                spoiled.append((run.prefix, what, len(named), len(also) if what == "a line gone" else 0,
                                sorted({h.status for h in held} - {0, 1})))
    check(f"{part.file}: a record with a digit changed, or a line renamed, is not held to: status 1, "
          "the line named, and the renamed one said to be in the record and not run",
          spoiled, [(x[0], x[1], 1, int(x[1] == "a line gone"), []) for x in spoiled])
    check(f"{part.file}: ...for every run this tree has an input for",
          (len(spoiled) >= 2 * sum(r.inputs is None for r in part.runs), len(spoiled) % 2), (True, 0))


_failures: list[str] = []


_checks = 0


def check(name: str, got, want) -> None:
    global _checks
    _checks += 1
    if got == want:
        print(f"  \033[32mok\033[0m   {name}: {got}")
    else:
        print(f"  \033[31mFAIL\033[0m {name}: got {got!r}, want {want!r}")
        _failures.append(name)


# ---- where a check runs
#
# Every check says what it needs to run, by one of three words, and
# `run_tests.py --only` runs the checks of the words it is given:
#
#   anywhere  Python 3.14, capstone 5.0.9 as pip installs it, git, the Rust
#             toolchain rust-toolchain.toml names, and the tree with its
#             submodules checked out. Linux runs these.
#   mac       macOS and Xcode -- xcrun, the SDKs, Apple's clang, metal,
#             plutil -- and what `make` builds of the tree under build/:
#             m32run, m32run-jit, glslc, the objects and the check tools.
#   local     what only a developer's Mac has: the apps under apps/ and the
#             images made of them (build/apps, build/fixtures, build/frozen),
#             the private overlay that says which app plays which part
#             (private/, or IOS32_PRIVATE: tools/fixtures.py), the launcher
#             Xcode built, /Volumes, the home folder; and
#             what that Mac itself is, which a CI runner is not: what a Mac
#             Catalyst app of a check's own shows there, the Apple GPU, the
#             processor's counters, and what its macOS release's UIKit and
#             libc answer. Nothing but that Mac runs these.
#
# Each needs what the one before it does. With --only, a check that reaches
# for what its word does not have -- a program or a file of a later word --
# fails where it reaches, on a Mac as on Linux, so a wrong word is seen on
# the machine that has everything.
TIERS = ("anywhere", "mac", "local")

# What a Linux machine with Python and git runs, by name.
_ANYWHERE_PROGRAMS = {
    "git", "python", "python3", "python3.14", "sh", "bash", "env", "true", "false", "cat", "sed", "grep", "diff",
    "cmp", "tar", "gzip", "unzip", "zip", "sort", "make", "cargo", "rustc", "rustup", "find", "ls", "cp", "mv",
    "rm", "mkdir", "touch", "head", "tail", "wc", "awk", "file", "strings", "uname", "date", "sleep", "echo",
    "printf", "test", "[", "stat", "kill", "ps", "tr", "cut", "xargs", "chmod", "ln", "readlink", "realpath",
    "dirname", "basename",
}

# Under build/, what is made of the staged apps rather than of the tree.
_LOCAL_BUILDS = ("apps", "fixtures", "frozen", "compat", "xcode")

# The private overlay, where it is when it is not private/ in the tree.
_PRIVATE = os.path.realpath(fixtures.private_root())

_chosen: frozenset[str] = frozenset(TIERS)
_guarded = False
_running: list[str] = []
_passed_over: dict[str, set[str]] = {t: set() for t in TIERS}
_reached: list[str] = []
_kept: tuple[str, ...] = ()
# Every check tier() has marked, by the name of the module that defines it, in
# the order the module defines them: what tests/run_tests.py runs (checks_of).
_registered: dict[str, list] = {}


class _PastItsTier(BaseException):
    """What a check is stopped by when it reaches past its tier: a BaseException, so that no
    `except Exception` in a check takes it for one of the check's own."""


def tier(where: str):
    """The tier a check runs in: one of TIERS. The check is registered to be run (checks_of); one of a tier not
    chosen is passed over and counted."""
    if where not in TIERS:
        raise ValueError(f"{where!r} is no tier: {', '.join(TIERS)}")

    def mark(fn):
        @functools.wraps(fn)
        def run(*args, **kwargs):
            # A check run from inside another -- the JIT's runs the thread
            # checks again through m32run-jit -- is run as part of that one.
            if not _running and where not in _chosen:
                _passed_over[where].add(fn.__name__)
                return None
            _running.append(where)
            try:
                return fn(*args, **kwargs)
            except _PastItsTier:
                return None
            finally:
                _running.pop()
                if not _running and _reached:
                    reached = list(dict.fromkeys(_reached))
                    _reached.clear()
                    check(f"{fn.__name__} reaches only what a check of {where} may", reached, [])
        run.tier = where
        _registered.setdefault(run.__module__, []).append(run)
        return run
    return mark


def checks_of(module) -> list:
    """The checks a module defines, as tier() marked them: in the order the module defines them."""
    return list(_registered.get(module.__name__, ()))


def chosen(where: str) -> bool:
    return where in _chosen


def choose(tiers) -> None:
    """Run the checks of these tiers alone, and fail one that reaches past its own."""
    global _chosen, _guarded, _kept
    unknown = [t for t in tiers if t not in TIERS]
    if unknown or not tiers:
        raise SystemExit(f"--only takes {', '.join(TIERS)}, separated by commas: not {','.join(unknown) or 'nothing'}")
    _chosen = frozenset(tiers)
    # The interpreter's own files -- its library, its site-packages, capstone's
    # among them -- the temporary directory, and the Rust toolchain's are every
    # tier's.
    import site
    root = os.path.realpath(ROOT)
    kept = {sys.prefix, sys.base_prefix, sys.exec_prefix, site.getusersitepackages(), tempfile.gettempdir(),
            "/tmp", "/private/tmp", "/var/folders", "/private/var/folders",
            os.environ.get("CARGO_HOME") or os.path.expanduser("~/.cargo"),
            os.environ.get("RUSTUP_HOME") or os.path.expanduser("~/.rustup"), *sys.path}
    kept = {os.path.realpath(k) for k in kept if k}
    _kept = tuple(sorted(k for k in kept if k != "/" and k != root and not k.startswith(root + os.sep)))
    if not _guarded:
        _guarded = True
        sys.addaudithook(_watch)


def passed_over() -> dict[str, int]:
    """How many check functions of each tier this run did not run."""
    return {t: len(names) for t, names in _passed_over.items() if names}


def _path_tier(path) -> str:
    """The tier a file or directory is of, by where it is."""
    if isinstance(path, bytes):
        path = os.fsdecode(path)
    if not isinstance(path, (str, os.PathLike)):
        return "anywhere"
    path = os.fspath(path)
    # A name of one part is relative to a directory the event does not say
    # (shutil.rmtree opens each entry by its name under the one before), and
    # is taken as no reach at all.
    if not os.path.isabs(path) and os.sep not in path:
        return "anywhere"
    path = os.path.realpath(path)
    root = os.path.realpath(ROOT)
    if path == _PRIVATE or path.startswith(_PRIVATE + os.sep):
        return "local"
    if path == root or path.startswith(root + os.sep):
        parts = path[len(root) + 1:].split(os.sep)
        if parts[0] in ("apps", "private"):
            return "local"
        if parts[0] == "build":
            if len(parts) > 1 and (parts[1] in _LOCAL_BUILDS or "Build" in parts[2:3] or "DerivedData" in parts):
                return "local"
            return "mac"
        return "anywhere"
    if any(path == k or path.startswith(k + os.sep) for k in _kept):
        return "anywhere"
    if path.startswith(("/Volumes/", os.path.realpath(os.path.expanduser("~")) + os.sep)):
        return "local"
    if path.startswith(("/Applications/", "/Library/", "/System/", "/usr/libexec/", "/private/var/db/")):
        return "mac"
    return "anywhere"


def _ours(path: str) -> bool:
    """Whether a program run by its path is the tree's or one a check wrote: in the tree, or where a check
    writes."""
    path = os.path.realpath(path)
    root = os.path.realpath(ROOT)
    return path.startswith(root + os.sep) or any(path.startswith(k + os.sep) for k in _kept)


def _program_tier(argv) -> tuple[str, str]:
    """The tier a program run is of, and its name: what it is, then the files it is handed."""
    if isinstance(argv, (bytes, os.PathLike)):
        argv = [argv]
    elif isinstance(argv, str):
        argv = argv.split()
    argv = [os.fsdecode(a) if isinstance(a, (bytes, os.PathLike)) else a for a in (argv or [])]
    if not argv or not isinstance(argv[0], str):
        return "anywhere", "?"
    name = os.path.basename(argv[0])
    first = argv[0]
    here = _path_tier(first) if os.sep in first else "anywhere"
    if here != "anywhere":
        worst = here
    elif first == sys.executable or name in _ANYWHERE_PROGRAMS or (os.sep in first and _ours(first)):
        worst = "anywhere"
    else:
        worst = "mac"
    for a in argv[1:]:
        # A file it is handed is reached through it -- if it is there to be.
        if isinstance(a, str) and os.sep in a and not a.startswith("-") and os.path.exists(a):
            t = _path_tier(a)
            if TIERS.index(t) > TIERS.index(worst):
                worst, name = t, a
    return worst, name


def _watch(event: str, args) -> None:
    """The audit hook: a running check that reaches past its tier is stopped there and failed."""
    if not _running:
        return
    if event == "open":
        what, name = _path_tier(args[0]), args[0]
    elif event in ("os.listdir", "os.scandir", "glob.glob", "os.chdir", "os.remove", "os.rename", "os.mkdir",
                   "os.rmdir", "shutil.rmtree", "shutil.copytree", "shutil.copyfile"):
        what, name = (_path_tier(args[0]), args[0]) if args and args[0] is not None else ("anywhere", "")
    elif event == "subprocess.Popen":
        what, name = _program_tier(args[1] if args[1] is not None else args[0])
    elif event in ("os.posix_spawn", "os.exec", "os.spawn"):
        what, name = _program_tier(args[1] if len(args) > 1 else args[0])
    elif event == "os.system":
        command = args[0].decode() if isinstance(args[0], bytes) else str(args[0])
        what, name = _program_tier(command.split()[:1])
    else:
        return
    here = _running[-1]
    if TIERS.index(what) > TIERS.index(here):
        _reached.append(f"{what}: {os.fsdecode(name) if isinstance(name, (bytes, os.PathLike)) else name}")
        raise _PastItsTier(_reached[-1])


def launcher_info() -> dict:
    """What the launcher's bundle will carry, from both places it comes from.

    Xcode generates the Info.plist now, so a key is either an
    INFOPLIST_KEY_<name> build setting or one of the few things a build
    setting cannot say, which stay in ios32/Info.plist. A test that reads only
    the file would pass on a key nobody set and fail on one that moved.

    Booleans are build settings' YES/NO; a space-separated list is an array,
    which is how UISupportedInterfaceOrientations is written. Neither is
    guessed at -- both are what the product's plist came out holding when this
    was moved, checked by diffing it against the one the old file produced.
    """
    import plistlib
    info = plistlib.load(open(ROOT / "ios32/Info.plist", "rb"))
    pbx = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    for name, raw in re.findall(r"INFOPLIST_KEY_(\w+) = (\"[^\"]*\"|[^;\n]+);", pbx):
        value = raw.strip().strip('"')
        if value in ("YES", "NO"):
            info[name] = value == "YES"
        elif " " in value and not value.endswith("."):
            info[name] = value.split()
        else:
            info[name] = value
    return info


def run_m32run(*extra: str) -> str:
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--imports", "--classes", "0", *extra],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run failed:\n{r.stdout}\n{r.stderr}")
    # The bridge logs through NSLog, which lands on stderr; the callback trace
    # lives there and the tests check it.
    return re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)


def asm_image(where: Path, source: str, stub: str = "") -> Path:
    """A guest library of `source`, armv7 assembly, as an image in the directory `where`: the functions of a probe's own.

    `stub` is a .tbd's text, of a library it links besides libSystem."""
    (where / "a.s").write_text("    .syntax unified\n    .text\n    .code 32\n    .align 2\n" + source)
    stubs = [str(ROOT / "tools/inject/libSystem.tbd")]
    if stub:
        (where / "more.tbd").write_text(stub)
        stubs.append(str(where / "more.tbd"))
    subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-dynamiclib",
                    "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                    *stubs, str(where / "a.s"), "-o", str(where / "a.dylib")],
                   check=True, capture_output=True, timeout=120)
    subprocess.run([str(M32RUN), "--build-image", str(where / "a.dylib"), str(where / "a.i32")], check=True,
                   capture_output=True, timeout=120)
    return where / "a.i32"


def shipped_libxml2() -> Path:
    """The libxml2 the launcher ships, as an image for m32run's --lib: the one guest library of the tree's own."""
    shipped = ROOT / "ios32/GuestLibraries/libxml2.2.guestlib"
    image = ROOT / "build/libxml2.2.i32"
    if not image.exists() or image.stat().st_mtime < max(shipped.stat().st_mtime, M32RUN.stat().st_mtime):
        with tempfile.TemporaryDirectory() as tmp:
            dylib = Path(tmp) / "libxml2.2.dylib"
            dylib.write_bytes(gzip.decompress(shipped.read_bytes()))
            subprocess.run([str(M32RUN), "--build-image", str(dylib), str(image)], check=True, capture_output=True)
    return image


def field(text: str, pattern: str, cast=int):
    m = re.search(pattern, text)
    if not m:
        raise SystemExit(f"pattern not found in m32run output: {pattern}")
    return cast(m.group(1))


def damaged_ipa(path: Path, bundle: str, members: dict[str, bytes],
                bad_crc: tuple[str, ...] = (), broken: dict[str, int] | None = None) -> None:
    """An .ipa of `members` under Payload/<bundle>/, some of them damaged on purpose.

    Both kinds of damage are to one member's data and leave the archive's own
    structure as zipfile wrote it, which is the line the installers draw: a
    damaged member may be installed, a broken archive may not.

    A name in `bad_crc` is deflated whole and given a CRC-32 that disagrees, in
    both copies of its header, so its stream decodes in full and only the
    checksum says otherwise. A name in `broken` is deflated in two parts -- the
    first `broken[name]` bytes, a full flush, then the rest -- and the block
    header after the flush is given type 3, which deflate does not have. The
    flush puts that header on a byte of its own, so the stream fails exactly
    there and everything before it decodes: what a reader can keep is exactly
    the first `broken[name]` bytes.
    """
    import zipfile
    import zlib

    broken = broken or {}
    prefix = f"Payload/{bundle}/"
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for rel, data in members.items():
            if rel not in broken:
                z.writestr(prefix + rel, data)
                continue
            c = zlib.compressobj(9, zlib.DEFLATED, -zlib.MAX_WBITS)
            head = c.compress(data[:broken[rel]]) + c.flush(zlib.Z_FULL_FLUSH)
            tail = c.compress(data[broken[rel]:]) + c.flush()
            # Written stored, as the stream's own bytes, and marked deflated
            # below: zipfile has no way to take a stream made elsewhere.
            z.writestr(zipfile.ZipInfo(prefix + rel), head + bytes([tail[0] | 0x06]) + tail[1:],
                       compress_type=zipfile.ZIP_STORED)
    blob = bytearray(path.read_bytes())
    # No archive comment, so the end-of-central-directory record is the last
    # 22 bytes; its directory size and offset are at 12 and 16.
    size, at = struct.unpack_from("<II", blob, len(blob) - 22 + 12)
    end = at + size
    while at < end:
        name_len, extra_len, comment_len = struct.unpack_from("<HHH", blob, at + 28)
        rel = blob[at + 46:at + 46 + name_len].decode()[len(prefix):]
        local = struct.unpack_from("<I", blob, at + 42)[0]
        if rel in bad_crc or rel in broken:
            data = members[rel]
            crc = zlib.crc32(data) ^ (0xFFFFFFFF if rel in bad_crc else 0)
            # (central, local): the CRC is at 16 and 14, the method at 10 and
            # 8, the uncompressed size at 24 and 22.
            struct.pack_into("<I", blob, at + 16, crc)
            struct.pack_into("<I", blob, local + 14, crc)
            if rel in broken:
                struct.pack_into("<H", blob, at + 10, zipfile.ZIP_DEFLATED)
                struct.pack_into("<H", blob, local + 8, zipfile.ZIP_DEFLATED)
                struct.pack_into("<I", blob, at + 24, len(data))
                struct.pack_into("<I", blob, local + 22, len(data))
        at += 46 + name_len + extra_len + comment_len
    path.write_bytes(bytes(blob))


def _s3e_code_macho(mod_init: int | None = None) -> bytes:
    """An image with Marmalade's s3e_code section beside __text.

    __text holds the entry, an ARM `bx lr` at 0x1800. s3e_code at 0x1900 has
    no attribute, symbol or function start: an ARM `push {r7, lr}; pop {r7,
    pc}` at its first word, and a second function at 0x1910 that nothing
    calls. With `mod_init`, a __mod_init_func holding that one address too,
    which is something m32run runs.
    """
    def sect(name, seg, addr, size, off, flags, r1=0):
        return struct.pack("<16s16s9I", name, seg, addr, size, off, 2, 0, 0, flags, r1, 0)

    def segcmd(name, vm, vs, fo, fs, sects, prot):
        body = b"".join(sects)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vm, vs, fo, fs,
                           prot, prot, len(sects), 0) + body

    text = segcmd(b"__TEXT", 0x1000, 0x1000, 0, 0x1000,
                  [sect(b"__text", b"__TEXT", 0x1800, 0x10, 0x800, 0x80000400),
                   sect(b"s3e_code", b"__TEXT", 0x1900, 0x20, 0x900, 0)], 5)
    dsects = [sect(b"__nl_symbol_ptr", b"__DATA", 0x2000, 4, 0x1000, 6, 0)]
    if mod_init is not None:
        dsects.append(sect(b"__mod_init_func", b"__DATA", 0x2004, 4, 0x1004, 9))
    data = segcmd(b"__DATA", 0x2000, 0x1000, 0x1000, 0x1000, dsects, 3)
    symoff, stroff, indoff = 0x1100, 0x1110, 0x1120
    symtab = struct.pack("<6I", 2, 24, symoff, 1, stroff, 8)
    dysym = struct.pack("<20I", 0xb, 80, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                        indoff, 1, 0, 0, 0, 0)
    regs = [0] * 17
    regs[15] = 0x1800
    thread = struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs)
    cmds = text + data + symtab + dysym + thread
    hdr = struct.pack("<7I", 0xfeedface, 12, 6, 2, 5, len(cmds), 0x85)
    out = bytearray(0x2000)
    out[:len(hdr) + len(cmds)] = hdr + cmds
    out[0x800:0x804] = bytes.fromhex("1eff2fe1")            # bx lr, the entry
    out[0x900:0x908] = bytes.fromhex("80402de98080bde8")    # push {r7, lr}; pop {r7, pc}
    out[0x908:0x910] = bytes.fromhex("00f020e300f020e3")    # nop x2
    out[0x910:0x918] = bytes.fromhex("10402de91080bde8")    # push {r4, lr}; pop {r4, pc}
    struct.pack_into("<I", out, 0x1000, 0x1800)
    if mod_init is not None:
        struct.pack_into("<I", out, 0x1004, mod_init)
    struct.pack_into("<IBBhI", out, symoff, 1, 1, 0, 0, 0)
    out[stroff:stroff + 8] = b"\0_f\0\0\0\0\0"
    struct.pack_into("<I", out, indoff, C.INDIRECT_SYMBOL_LOCAL)
    return bytes(out)


def _s3e_code_macho_with(code: bytes) -> bytes:
    """_s3e_code_macho, with `code` at the start of s3e_code instead."""
    blob = bytearray(_s3e_code_macho())
    blob[0x900:0x920] = b"\0" * 0x20
    blob[0x900:0x900 + len(code)] = code
    return bytes(blob)


# The structure forms that move one element per register, or fill every lane
# from one, on the interpreter. check_neon_execution holds the emitted C to the
# same forms with memory it can print; here the harness shows only registers,
# so a load reads the table's second half through r1, and a store runs inside
# a frame of its own: thirty-two known bytes go to the stack, the store writes
# over some of them through r2, and vld1.64 brings all thirty-two back into
# d28-d31. Expected values are arm64's vld4_lane_u8, vst3_lane_u16 and the
# rest over the same file.
_LANE_STORE_IN = "20d04de2" "0d20a0e1" "cf0242f4"   # sub sp; mov r2, sp; vst1.64 {d16-d19}


_LANE_STORE_OUT = "cfc26df4" "20d08de2"             # vld1.64 {d28-d31}, [sp]; add sp


_LANE_BACK = (28, 29, 30, 31)


_NEON_LANE_CASES = [
    ("vld4.8 {d0[2]-d3[2]}", "4f03a1f4", False, False, (0, 1, 2, 3),
     "00000000ff02ffff 800000007f01ffff 00ff01007f808081 ffffffff00170000"),
    ("vld2.32 {d0[],d1[]}!", "8d0da1f4", False, False, (0, 1),
     "1780010217800102 0f1008030f100803"),
    ("vld4.16 to all lanes", "4f0fa1f4", False, False, (0, 1, 2, 3),
     "0102010201020102 1780178017801780 0803080308030803 0f100f100f100f10"),
    ("vld3.32 {d0[1]-d2[1]}", "8f0aa1f4", False, False, (0, 1, 2),
     "17800102ffffffff 0f1008037fffffff 51447bdd7f808081"),
    ("vld2.8 {d4[3],d5[3]}", "6f41a1f4", False, False, (4, 5),
     "922ba049020dbc74 7858f23a01145ba1"),
    ("vld3.16 to all lanes, spaced", "6f0ea1f4", False, False, (0, 2, 4),
     "0102010201020102 1780178017801780 0803080308030803"),
    ("vld4.32 one lane, spaced", "4f1ba1f4", False, False, (1, 3, 5, 7),
     "8000000017800102 ffffffff0f100803 7858f23a51447bdd fbe0b4d9f317cdb4"),
    ("vld3.8 to all lanes!", "0d0ea1f4", False, False, (0, 1, 2),
     "0202020202020202 0101010101010101 8080808080808080"),
    ("vld2.16 one lane, spaced", "6f65a1f4", False, False, (6, 8),
     "47fd7ea101024fb1 44e877e51780836e"),
    ("vld4.8 to all lanes", "0f0fa1f4", False, False, (0, 1, 2, 3),
     "0202020202020202 0101010101010101 8080808080808080 1717171717171717"),
    ("vst2.8 {d0[1],d1[1]}!", _LANE_STORE_IN + "2d0182f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "0f1008031780ffff f317cdb451447bdd e5375570c4f7121f e43412426ec0a792"),
    ("vst4.32 {d4[1]-d7[1]}", _LANE_STORE_IN + "8f4b82f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "7858f23a922ba049 fbe0b4d947fd7ea1 e5375570c4f7121f e43412426ec0a792"),
    ("vst3.16 {d8[2]-d10[2]}", _LANE_STORE_IN + "8f8682f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "0f1035d4070377e5 f317cdb451447bdd e5375570c4f7121f e43412426ec0a792"),
    ("vst2.32 one lane, spaced", _LANE_STORE_IN + "4f8982f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "9c2c70b0da0a836e f317cdb451447bdd e5375570c4f7121f e43412426ec0a792"),
    ("vst4.16 {d0-d3}!", _LANE_STORE_IN + "4d0002f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "00008081ffffffff 00007f807fffffff ffff010000000000 ffff00ff80000000"),
    ("vst3.32 one lane, spaced", _LANE_STORE_IN + "cf1a82f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "ffffffff80000000 f317cdb47858f23a e5375570c4f7121f e43412426ec0a792"),
    ("vst4.8 {d20[5]-d23[5]}, r3", _LANE_STORE_IN + "a343c2f4" + _LANE_STORE_OUT,
     False, False, _LANE_BACK,
     "0f100803e388402c f317cdb451447bdd e5375570c4f7121f e43412426ec0a792"),
]

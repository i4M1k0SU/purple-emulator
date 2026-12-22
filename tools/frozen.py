"""The frozen answers under tests/frozen/: which there are, how each is made and how each is held.

A part of the core that moved to Rust was held to the C++ it was written from
by a differential that ran both. Before the C++ of a part is deleted, what the
differential asked is written down with a digest of what was answered, while
the two sides agree: that file is the part's record, and afterwards the one
side that is left is held to it. docs/architecture.md, "Frozen answers".

    python3 tools/frozen.py hold [PART...]      every run of a part held to its record
    python3 tools/frozen.py print [--overlay] PART
                                                the record as it would be made now, on stdout: the tree's, or
                                                with --overlay the private overlay's
    python3 tools/frozen.py record PART...      the record made again, in place: the tree's and the overlay's

A record is made again only on purpose, in a commit that changes no source,
and its diff is read line by line against the change that moved the answers.
One record cannot be made again at all: the interpreter's is what the C++
interpreter, execute(), answered, and execute() is deleted. `record interpreter`
and `print interpreter` say so and where it was last made; it is held as it stands.

A run is a tool and its arguments; `record` after them prints its lines and a
path after them holds the run to the lines of its own prefix in that file
(core/host/frozen.h). A run over an input that is not in the repository
-- a staged app's binary or image -- names its lines by the input's SHA-256
and nothing else: the record holds a line for each input there was on the day,
a hold skips the ones that are not here and says how many, and making the
record again keeps their lines as they are.

Those lines are not the tree's. An app a person has is theirs, and so is what
was answered of it: a part's lines over staged inputs are kept in the private
overlay (tools/fixtures.py), in frozen/ under the same file name as the tree's
record, which keeps the lines of every other run. A run's lines are all in one
of the two -- the name of a line over a staged input begins with the input's
SHA-256 -- and each run is held to the file that has them. A tree without the
overlay's record holds the tree's lines alone and says that it skipped the
rest; making the record writes the overlay's only where there is one, or
where there are staged inputs to make its lines of.
"""

from __future__ import annotations

import atexit
import concurrent.futures
import functools
import hashlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from tools import fixtures  # noqa: E402
from tools.compat import denied as compat_denied  # noqa: E402

# How many inputs of one run are read at a time: a run over the staged apps is
# a process an input, and some of those take seconds each.
JOBS = 4


@dataclass
class Run:
    """One mode's run: `tool args... record` prints its lines, `tool args... FILE` holds them."""
    tool: str
    args: list[str]
    prefix: str
    # For a run over inputs that are not in the repository: a function that
    # lists the ones this tree has. `{input}` in args is the input's path and
    # the lines' names begin PREFIX + sha256 + "/". `{mix}` is the file of the
    # input's own functions `m32run --mix` reads, which the private overlay
    # has (tools/fixtures.py, mix_file).
    inputs: object = None
    # Whether the record says, in a line of the reader's, which input each
    # SHA-256 is: for inputs the suite makes, which have names of its own.
    named: bool = False
    # Whether this is another way through lines a run before it made: held to
    # them as any run is, and no part of making the record.
    again: bool = False

    def argv(self, last: str, path: Path | None = None) -> list[str]:
        def filled(a: str) -> str:
            if "{mix}" in a:
                mix = fixtures.mix_file()
                a = a.replace("{mix}", str(mix) if mix is not None else
                              f"(no [primary_mix] in the private overlay's {fixtures.VALUES_FILE})")
            return a.replace("{input}", str(path))
        return [str(ROOT / self.tool), *(filled(a) for a in self.args), last]

    def said(self) -> str:
        return " ".join([self.tool, *self.args, "record"])

    @property
    def staged(self) -> bool:
        """Whether this is a run over staged inputs -- inputs the suite does not make, which have no
        names of their own -- whose lines are the private overlay's record and not the tree's."""
        return self.inputs is not None and not self.named


@dataclass
class Part:
    file: str
    says: str
    runs: list[Run] = field(default_factory=list)
    # For a record of something that is no longer there to ask: why it cannot
    # be made again, and where it last was. Such a record is only held.
    gone: str = ""

    @property
    def path(self) -> Path:
        """The tree's record: the lines of every run but the ones over staged inputs."""
        return ROOT / self.file

    @property
    def overlay(self) -> Path:
        """The private overlay's record: the lines of the runs over staged inputs, under the tree's file name."""
        return fixtures.private_root() / "frozen" / Path(self.file).name

    @property
    def staged(self) -> bool:
        """Whether the part has runs over staged inputs, and so lines in the overlay's record."""
        return any(run.staged for run in self.runs)

    def record(self, run: Run) -> Path:
        """The file a run's lines are in, and it is held to."""
        return self.overlay if run.staged else self.path

    def text(self) -> str:
        """Every line of the part's record this tree has: the tree's file, and the overlay's after it if it is
        there. Only a check of the local tier may read the overlay."""
        text = self.path.read_text()
        if self.staged and self.overlay.exists():
            text += self.overlay.read_text()
        return text


def how_many_runs(n: int) -> str:
    """How many runs, said."""
    return f"{n} run" if n == 1 else f"{n} runs"


def shown(path: Path) -> str:
    """A path as a hold says it: from the top of the tree where it is under it."""
    try:
        return path.relative_to(ROOT).as_posix()
    except ValueError:
        return str(path)


@functools.cache
def staged_binaries() -> tuple[Path, ...]:
    """The executable of every app staged under apps/, which is whatever this tree has, but for a title the
    private overlay's compat.toml says is not read, by its bundle identifier (tools/compat/denied.py): an
    overlay that cannot be read is refused rather than read as denying nothing."""
    bundles = sorted((ROOT / "apps").glob("*.app"))
    denied = compat_denied.load().identifiers if bundles else frozenset()
    found = []
    for bundle in bundles:
        try:
            with open(bundle / "Info.plist", "rb") as f:
                info = plistlib.load(f)
        except Exception:
            continue
        name = info.get("CFBundleExecutable")
        if info.get("CFBundleIdentifier") in denied or not name or not (bundle / name).is_file():
            continue
        found.append(bundle / name)
    return tuple(found)


def staged_binary() -> list[Path]:
    """The one staged binary the differentials damage, if this tree has it: staged_app's."""
    return staged_app()


@functools.cache
def made_binaries() -> tuple[Path, ...]:
    """The binaries the image checks make, written out: tests/checks/image.py's own, and four the reader refuses."""
    import struct
    if str(ROOT) not in sys.path:
        sys.path.insert(0, str(ROOT))
    from tests.checks import image
    from tools.m32 import constants as C
    tmp = Path(tempfile.mkdtemp(prefix="frozen-made-"))
    atexit.register(shutil.rmtree, tmp, ignore_errors=True)
    out = list(image._reader_inputs(tmp))
    arm64 = struct.pack(">2I", C.FAT_MAGIC, 1) + struct.pack(">2i3I", 0x0100000C, 0, 0x1000, 16, 14)
    own = struct.pack(">2I", C.FAT_MAGIC, 1) + struct.pack(">2i3I", C.CPU_TYPE_ARM, 9, 0, 64, 0)
    for name, blob in (("empty", b""),
                       ("thin64", struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0)),
                       ("fat64", arm64.ljust(0x1000, b"\0") + b"\0" * 16),
                       ("own-container", own.ljust(64, b"\0"))):
        (tmp / f"{name}.bin").write_bytes(blob)
        out.append(tmp / f"{name}.bin")
    return tuple(out)


@functools.cache
def made_code_binaries() -> tuple[Path, ...]:
    """The made binaries a code map is built of: the readers' own, and one for each fault of the map
    the staged binary does not show (tests/checks/image.py, _code_map_fault_binaries)."""
    out = list(made_binaries())
    from tests.checks import image
    tmp = Path(tempfile.mkdtemp(prefix="frozen-code-"))
    atexit.register(shutil.rmtree, tmp, ignore_errors=True)
    for fault, blob in image._code_map_fault_binaries().items():
        (tmp / f"map-{fault}.bin").write_bytes(blob)
        out.append(tmp / f"map-{fault}.bin")
    return tuple(out)


def made_thin_binaries() -> list[Path]:
    """The made binaries that are one slice, which are the ones damaged a few hundred ways each."""
    return [p for p in made_binaries() if p.name.split(".")[0] in
            ("self-bound", "prebound-arm", "prebound-thumb", "local-pointers", "arm-island", "listed-modes",
             "s3e", "s3e-with-init")]


# The commit whose tools/m32 lowered the staged binary into the image the records' image-named lines
# are of: the interpreter's corpus lines (interpreter/corpus/ and interpreter/null-page/corpus/), the
# JIT's words and runs (jit/words/ and jit/runs/) -- the private overlay's frozen/ records -- and the
# memory watch's oracle (the overlay's tests/mwatch_oracle.txt) are named by its SHA-256. It is
# the commit the interpreter's record was made at, lowering revision 12. A change to the lowering
# moves the staged image, and the interpreter's lines cannot be made again over another one
# (execute() is deleted), so they are held over this image, which `make recorded-image` makes again
# from the staged binary with that commit's lowering, byte for byte.
RECORDED_LOWERING = "59c74bf4875a2835589cc395694c4eb6af9e0a7b"
RECORDED_IMAGE = ROOT / "build/frozen/recorded.i32"


def recorded_image() -> list[Path]:
    """The image the records' corpus, words and runs lines are of, if this tree has made it: the
    staged binary as RECORDED_LOWERING's tools/m32 lowered it (`make recorded-image`)."""
    return [RECORDED_IMAGE] if RECORDED_IMAGE.exists() else []


def staged_app() -> list[Path]:
    """The binary that image is staged from, found as the Makefile's APP is, if this tree has the app: the
    one the private overlay's fixtures.toml names for the part primary (tools/fixtures.py).

    The interpreter's lockstep is run over it and its lines are named by it:
    lockstep builds the image itself, so the lines outlive a change to the
    lowering, which the SHA-256 of a staged image does not.
    """
    binary = fixtures.app("primary")
    return [binary] if binary is not None else []


def kept_loops() -> list[Path]:
    """The Mach-O binaries kept for the interpreter's lockstep: the loops and probes four checks assemble."""
    return sorted((ROOT / "tests/frozen/interpreter").glob("*.dylib"))


def kept_probes() -> list[Path]:
    """Of those, the two that are run from twelve seeds: a seed is the registers a function starts from."""
    return [p for p in kept_loops() if p.stem in ("neon-host-path", "vfp-inline-forms")]


PARTS: dict[str, Part] = {
    "pvrtc": Part(
        "tests/frozen/pvrtc.txt",
        "What the PVRTC decoder answers for the levels `pvrtc_check diff` put through two decoders:\n"
        "every power-of-two shape up to 1024 a side in the four formats on noise (pvrtc/shape/), levels\n"
        "of one block repeated (pvrtc/fill/), what is refused and what a refusal leaves in the caller's\n"
        "vector (pvrtc/refused/), the Rust function alone on what the header keeps from it (pvrtc/abi)\n"
        "and how long a level is said to be (pvrtc/bytes/). A line is a chunk of cases: how many, a\n"
        "digest of what was asked and a digest of what was answered. `build/pvrtc_check frozen list\n"
        "NAME` prints a line's cases.",
        [Run("build/pvrtc_check", ["frozen"], "pvrtc/")]),
    "guest_memory": Part(
        "tests/frozen/guest_memory.txt",
        "What one guest window answers over `m32run --guest-memory-fuzz`'s sequences of changes: a line a\n"
        "sequence, named by its seed, with how many changes it made, a digest of the changes and a\n"
        "digest of everything two windows were compared by -- whether each change was made and the\n"
        "sentence it was refused with, the regions, the committed bytes, the closed pages, every\n"
        "question's answer at every edge, and after each commit the kernel's account of the window's\n"
        "pages. Host pages of 16 KiB. `m32run --guest-memory-fuzz 400 0x6D656D2D66757A7A list NAME` prints a\n"
        "line's changes.",
        [Run("build/m32run", ["--guest-memory-fuzz", "400", "0x6D656D2D66757A7A"], "guest-memory/fuzz/")]),
    "unzip": Part(
        "tests/frozen/unzip.txt",
        "What the reader of an .ipa leaves of the archives in tests/frozen/unzip/, each whole and then\n"
        "damaged the ways `m32run --unzip-frozen` damages one from a seed that is its name: cut short,\n"
        "a bit flipped, the directory's counts and lengths changed, entries pointed at one another's\n"
        "data, bytes after the end. A line is an archive whole or sixteen damaged copies of one kind:\n"
        "how many, a digest of the copies' bytes, and a digest of what `--unzip-diff` wrote down of\n"
        "each -- the result, every call of the progress bar bit for bit, and every path left with its\n"
        "kind, mode, length and SHA-256 or target. `m32run --unzip-frozen tests/frozen/unzip list NAME`\n"
        "prints a line's archives.",
        [Run("build/m32run", ["--unzip-frozen", "tests/frozen/unzip"], "unzip/")]),
    "jit": Part(
        "tests/frozen/jit.txt",
        "What the block JIT answers. It was first made where `m32run-jit --jit-diff` held two JITs to\n"
        "each other, and has been made again since, on purpose, where a change to the one that is left\n"
        "moved its words or its runs: the commit that did says which lines moved and why. The\n"
        "emitter, by its words: a digest of each block's words, records, loads, stores and the opcode\n"
        "that ended it, for the hand-made cases a line each (jit/cases/), for generated ARM and Thumb\n"
        "64 runs a line (jit/gen/SEED/) and for records nobody lowered 256 runs a line\n"
        "(jit/fields/SEED/), each with a digest of the runs' records, and for every address of the\n"
        "staged image that has a record 4,096 starts a line (jit/words/SHA-256 of the image/). The\n"
        "runs: a digest of each function's stop, registers, flags, d0-d31, memory, how many\n"
        "instructions ran, what was interpreted and every counter, 8 functions of the profile a line\n"
        "and 64 of the image's table (jit/runs/SHA-256/mix/ and table/). `list NAME` after a mode's\n"
        "arguments, or after --frozen for the runs, prints a line's blocks or functions.",
        [Run("build/m32run-jit", ["--jit-diff", "cases"], "jit/cases/"),
         Run("build/m32run-jit", ["--jit-diff", "gen", "200000", "1"], "jit/gen/1/"),
         Run("build/m32run-jit", ["--jit-diff", "fields", "200000", "1"], "jit/fields/1/"),
         Run("build/m32run-jit", ["--jit-diff", "words", "{input}"], "jit/words/", recorded_image),
         Run("build/m32run-jit", ["{input}", "--classes", "0", "--mix", "{mix}", "--jit-diff", "all", "--frozen"],
             "jit/runs/", recorded_image)]),
    "glsl": Part(
        "tests/frozen/glsl.txt",
        "What the GLSL translator answers where `m32run --glsl-diff` held two translators to each\n"
        "other: every program of the fixed-function variants (glsl/ff:), every program of the GLKit\n"
        "effect (glsl/glk:) and each vertex shader of tests/shaders with each fragment shader\n"
        "(glsl/tests/shaders:), 64 pairs a line; and 24 mutants of each pair --glsl-diff mutated, of\n"
        "those three sets and of tests/shaders/edge, a line the mutants of 64 pairs (glsl-fuzz/24/).\n"
        "A line is how many answers, a digest of the pairs' bytes, and a digest of the line\n"
        "`--glsl-say --lines` prints of each answer: whether it translated, the refusal's words, the\n"
        "MSL's hash and length, and every field of the reflection. The edge pairs themselves are in\n"
        "tests/shaders/edge/expected.tsv, a row each. `m32run --glsl-frozen [--fuzz 24] SET list\n"
        "NAME` prints a line's answers.",
        [Run("build/m32run", ["--glsl-frozen", s], f"glsl/{s}:") for s in ("ff", "glk", "tests/shaders")] +
        [Run("build/m32run", ["--glsl-frozen", "--fuzz", "24", s], f"glsl-fuzz/24/{s}:")
         for s in ("ff", "glk", "tests/shaders", "tests/shaders/edge")]),
    "lower": Part(
        "tests/frozen/lower.txt",
        "What the lowering answers where `m32run --lower-diff` held two lowerings to each other. gen\n"
        "and words: the records of 1,024 runs a line -- machine code from the encoder, and words\n"
        "nobody assembled -- with how many runs, a digest of the runs' bytes and a digest of every\n"
        "record's sixteen bytes (lower/gen/SEED/, lower/words/SEED/). image: what the build makes of a\n"
        "binary, named by the SHA-256 of its bytes -- a line for the code map's span, one for each of\n"
        "its four bitmaps with how many bits are set, one for the eleven numbers the walk counted, one\n"
        "for the records and one for the pc map, or the sentence it was refused or guarded with\n"
        "(lower/image/). The binaries are the ones the image checks make, which the lines `# input`\n"
        "name, and the executable of every staged app. `m32run --lower-diff gen 60000 7 list NAME`\n"
        "prints a line's runs, and `--lower-diff frozen-image FILE list NAME` a binary's build. `runs`\n"
        "had no record: every fault it showed, gen or words shows.",
        [Run("build/m32run", ["--lower-diff", "gen", "60000", "7"], "lower/gen/7/"),
         Run("build/m32run", ["--lower-diff", "words", "60000", "7"], "lower/words/7/"),
         Run("build/m32run", ["--lower-diff", "frozen-image", "{input}"], "lower/image/", made_code_binaries,
             named=True),
         Run("build/m32run", ["--lower-diff", "frozen-image", "{input}"], "lower/image/", staged_binaries)]),
    "interpreter": Part(
        "tests/frozen/interpreter.txt",
        "What the interpreter answers where `m32run --interpreter-diff` held the Rust to the C++ execute(),\n"
        "in the three modes drawn from a seed. gen: machine code from the encoder, lowered as an\n"
        "image's is, a thousand records a line against three register files each (interpreter/gen/SEED/),\n"
        "with a digest of the records, their addresses and the register files and a digest of what\n"
        "each run left -- a fault and its address, or whether it ran, why it stopped, where control\n"
        "goes and in which set; r0-r15, NZCV, d0-d31, FPSCR, GE, the exclusive monitor; and the bytes\n"
        "wherever it stored -- a line for the scratch block at the end, and a line, `told`, for what\n"
        "a memory watch over the whole space was told of every run that did not fault: how many\n"
        "stores, and the address, width and value of each in order. corpus: every distinct record of\n"
        "the staged image, named by the SHA-256 of the image, a thousand a line against eight register\n"
        "files each (interpreter/corpus/): a census of lowered records, which a change to the lowering\n"
        "ends. lockstep: every function of the binary that image is staged from, named by the SHA-256\n"
        "of the binary -- lockstep builds the image itself, so these lines outlive such a change --\n"
        "through one engine's own loop from made-up arguments, eight functions a line -- how each run\n"
        "of instructions ended, the registers after it, the scratch block at each function's end --\n"
        "and a line for every writable region at the end (interpreter/lockstep/SHA-256/STEPS/).\n"
        "gen and corpus again with a load\n"
        "from the null page the fault a guest asked for, as IOS32_NULL_PAGE_FAULTS=1 has it\n"
        "(interpreter/null-page/), and lockstep again under a memory watch over the whole space, with what\n"
        "the watch was told in each run's digest (interpreter/watched/lockstep/). lockstep of that binary\n"
        "again at 600,000 steps a function (interpreter/lockstep-600000-1/), and of the four binaries\n"
        "kept in tests/frozen/interpreter/, which the lines `# input` name -- loops of scalar floating\n"
        "point and of NEON assembled for the checks, and two probes compiled for them -- each function\n"
        "to its end, the probes from twelve seeds (interpreter/lockstep-3000000-SEED/). The record was made\n"
        "of execute()'s answers while the Rust agreed with every one of them; a hold runs the Rust, and\n"
        "the host for SVC, BKPT and UDF. lockstep's lines are held five ways more, which are no\n"
        "records of their own: --plain (the Rust loop as an app runs it), --instrumented (the loop\n"
        "the debug facilities have, a record a step of the Rust's), both, and --null-page in each\n"
        "loop, where the staged binary's lines are the same since its first page is not mapped.\n"
        "`m32run --interpreter-diff gen 150000 3 list NAME`, `corpus IMAGE list NAME` and `lockstep IMAGE\n"
        "list NAME` print a line's runs. The scalar floating point and NEON over chosen operands are\n"
        "tests/vfp_oracle.txt and tests/neon_oracle.txt.",
        [Run("build/m32run", ["--interpreter-diff", "gen", "150000", "3"], "interpreter/gen/3/"),
         Run("build/m32run", ["--interpreter-diff", "gen", "500000", "7"], "interpreter/gen/7/"),
         Run("build/m32run", ["--interpreter-diff", "gen", "500000", "99"], "interpreter/gen/99/"),
         Run("build/m32run", ["--interpreter-diff", "corpus", "{input}"], "interpreter/corpus/", recorded_image),
         Run("build/m32run", ["--interpreter-diff", "lockstep", "{input}"], "interpreter/lockstep/", staged_app),
         Run("build/m32run", ["--interpreter-diff", "--null-page", "gen", "150000", "3"], "interpreter/null-page/gen/3/"),
         Run("build/m32run", ["--interpreter-diff", "--null-page", "corpus", "{input}"], "interpreter/null-page/corpus/",
             recorded_image),
         Run("build/m32run", ["--interpreter-diff", "--watched", "lockstep", "{input}"], "interpreter/watched/lockstep/",
             staged_app),
         Run("build/m32run", ["--interpreter-diff", "lockstep", "{input}", "600000"], "interpreter/lockstep-600000-1/",
             staged_app),
         Run("build/m32run", ["--interpreter-diff", "lockstep", "{input}", "3000000"], "interpreter/lockstep-3000000-1/",
             kept_loops, named=True)] +
        [Run("build/m32run", ["--interpreter-diff", "--seed", str(seed), "lockstep", "{input}", "3000000"],
             f"interpreter/lockstep-3000000-{seed}/", kept_probes, named=True) for seed in range(2, 13)] +
        [Run("build/m32run", ["--interpreter-diff", *how, "lockstep", "{input}"], "interpreter/lockstep/", staged_app,
             again=True)
         for how in (["--plain"], ["--instrumented"], ["--plain", "--instrumented"], ["--null-page"],
                     ["--null-page", "--instrumented"])],
        gone="it is what the C++ interpreter, execute(), answered, and execute() is deleted. It was last made, "
             "and can only be made, at the last commit that had execute(): the parent of the commit that deleted "
             "core/src/interp/execute.cpp (git log --diff-filter=D -- core/src/interp/execute.cpp). It is held "
             "as it stands: python3 tools/frozen.py hold interpreter"),
    "macho": Part(
        "tests/frozen/macho.txt",
        "What the Mach-O reader answers where `m32run --macho-diff` and `--macho-fuzz` held two readers\n"
        "to each other. A binary is named by the SHA-256 of its bytes and has a line for its fields\n"
        "(every field of lower::MachO, with how many symbols), one each for the rebases, the exports\n"
        "and the binds (how many entries; the prebinding count is in the binds'), and one for what the\n"
        "launcher asks of it -- or one line, `refused` or `guarded`, with a digest of the sentence\n"
        "(macho/). The binaries are the ones the image checks make, which the lines `# input` name,\n"
        "and the executable of every staged app. Damaged a few hundred or a few thousand ways, as\n"
        "--macho-fuzz damages one, 64 copies of a kind of damage are a line (macho-fuzz/): the made\n"
        "binaries of one slice and one staged app. `m32run --macho-frozen [fuzz] FILE list NAME`\n"
        "prints a line's reading, or its copies.",
        [Run("build/m32run", ["--macho-frozen", "{input}"], "macho/", made_binaries, named=True),
         Run("build/m32run", ["--macho-frozen", "{input}"], "macho/", staged_binaries),
         Run("build/m32run", ["--macho-frozen", "fuzz", "{input}"], "macho-fuzz/", made_thin_binaries, named=True),
         Run("build/m32run", ["--macho-frozen", "fuzz", "{input}"], "macho-fuzz/", staged_binary)]),
}


@functools.cache
def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while block := f.read(1 << 20):
            h.update(block)
    return h.hexdigest()


def toolchain() -> list[str]:
    """The header's lines about the day: the commit and the two compilers."""
    def first(argv: list[str]) -> str:
        try:
            r = subprocess.run(argv, capture_output=True, text=True, cwd=ROOT)
        except OSError:
            return "unknown"
        return (r.stdout.splitlines() or ["unknown"])[0].strip()
    return [f"# commit: {first(['git', 'rev-parse', 'HEAD'])} (HEAD when this was recorded; no hold reads these lines)",
            f"# clang: {first(['clang++', '--version'])}",
            f"# rustc: {first(['rustc', '--version'])}"]


def body(text: str) -> list[str]:
    """A record's lines that are answers: not the reader's."""
    return [l for l in text.splitlines() if l and not l.startswith("#")]


def lines_by_input(text: str, prefix: str) -> dict[str, list[str]]:
    """The lines of `prefix` in a record, by the SHA-256 their names carry after it."""
    out: dict[str, list[str]] = {}
    for l in body(text):
        if l.startswith(prefix):
            out.setdefault(l[len(prefix):].split("/", 1)[0], []).append(l)
    return out


def kept_apart(name: str) -> list[str]:
    """The lines in the tree's record of a part with runs over staged inputs that say where their lines are."""
    return ["# Its runs over staged inputs -- a staged app's binary, or an image made of one -- have their lines",
            f"# in the private overlay's frozen/{Path(PARTS[name].file).name} (tools/fixtures.py) and not here: "
            "they are of apps,",
            "# which are not the tree's. A hold reads that file too where it is there."]


def overlay_header(name: str) -> list[str]:
    """The lines the private overlay's record of a part begins with, before the day's."""
    part = PARTS[name]
    out = [f"# The lines of {part.file}'s runs over staged inputs, kept apart from that record, which",
           "# says what they are. A line is named by its input's SHA-256 and by nothing else, and a hold skips",
           "# the inputs a tree does not have."]
    if part.gone:
        out += [f"# Held by `python3 tools/frozen.py hold {name}`, with the tree's record, and not made again:",
                "# see that record."]
    else:
        out += [f"# Held by `python3 tools/frozen.py hold {name}`, with the tree's record, and made by",
                f"# `python3 tools/frozen.py record {name}`."]
    return out


def make(name: str) -> tuple[str, str | None, list[str]]:
    """A part's record as this tree makes it -- the tree's file, and the private overlay's or None where it has
    none and nothing to make one of -- and what there is to say about making it."""
    part = PARTS[name]
    if part.gone:
        raise SystemExit(f"{part.file} cannot be made again: {part.gone}")
    notes: list[str] = []
    old = {False: part.path.read_text() if part.path.exists() else "",
           True: part.overlay.read_text() if part.staged and part.overlay.exists() else ""}
    out = {False: [f"# {l}".rstrip() for l in part.says.splitlines()], True: overlay_header(name)}
    out[False].append(f"# Held by `python3 tools/frozen.py hold {name}`, made by `python3 tools/frozen.py record {name}`:")
    out[False].append("# a commit that records it again changes no source. docs/architecture.md, \"Frozen answers\".")
    if part.staged:
        out[False] += kept_apart(name)
    day = toolchain()
    out[False] += day
    out[True] += day
    # Whether the overlay's record has a line to keep or to make.
    overlaid = bool(old[True])
    # The inputs runs of this prefix have already spoken for: two runs of one
    # mode over two kinds of input share a prefix, and each keeps its own.
    spoken: set[str] = set()
    for run in part.runs:
        if run.again:
            continue
        if run.inputs is None or not any(r is not run and r.prefix == run.prefix for r in part.runs):
            spoken = set()
        into = out[run.staged]
        into.append(f"# command: {run.said()}")
        if run.inputs is None:
            r = subprocess.run(run.argv("record"), capture_output=True, text=True, cwd=ROOT)
            if r.returncode != 0:
                raise SystemExit(f"{run.said()}: status {r.returncode}\n{r.stdout[-2000:]}{r.stderr[-2000:]}")
            into += [l for l in body(r.stdout) if l.startswith(run.prefix)]
            continue
        here = {sha256(p): p for p in run.inputs()}
        # A made input is made here every time, so a line of one that is no
        # longer made goes; a staged input's lines stay while it is away.
        kept = {} if run.named else {d: l for d, l in lines_by_input(old[run.staged], run.prefix).items()
                                     if d not in spoken}
        spoken |= set(here)
        overlaid |= run.staged and bool(here)
        with concurrent.futures.ThreadPoolExecutor(JOBS) as pool:
            said = dict(zip(sorted(here), pool.map(
                lambda d: subprocess.run(run.argv("record", here[d]), capture_output=True, text=True, cwd=ROOT),
                sorted(here))))
        for digest in sorted(set(kept) | set(here)):
            if digest not in here:
                into += kept[digest]
                continue
            if run.named:
                into.append(f"# input {digest} is {here[digest].name.split('.')[0]}")
            r = said[digest]
            if r.returncode != 0:
                raise SystemExit(f"{run.said()} on {digest}: status {r.returncode}\n"
                                 f"{r.stdout[-2000:]}{r.stderr[-2000:]}")
            into += [l for l in body(r.stdout) if l.startswith(run.prefix + digest + "/")]
        absent = len(set(kept) - set(here))
        if absent:
            notes.append(f"{run.said()}: the lines of {absent} inputs that are not here are kept as they were")
    return ("\n".join(out[False]) + "\n", "\n".join(out[True]) + "\n" if overlaid else None, notes)


@dataclass
class Held:
    """One hold: the run, its input's SHA-256 if it has one, the status and what was said."""
    run: Run
    input: str
    status: int
    said: str
    seconds: float


def hold(name: str, env: dict[str, str] | None = None, record: Path | None = None,
         before: list[str] | None = None, only: tuple[Run, str] | None = None) -> tuple[list[Held], dict[str, int]]:
    """Every run of a part held to its record (or to `record`), or `only` one run over one input.

    Each run is held to the file its lines are in: the tree's record, or for
    a run over staged inputs the private overlay's. `record` stands for that
    file, whichever it is. `before` goes in front of each run's own
    arguments, which is where a mode's --tamper or --mutate goes. The second
    answer counts the inputs: how many a run over staged inputs held, how
    many of the record's are not in this tree, and how many of this tree's
    the record has no line for; and the runs over staged inputs that were not
    held because the overlay's record is not there (`skipped`).
    """
    part = PARTS[name]
    texts: dict[Path, str] = {}
    held: list[Held] = []
    counts = {"held": 0, "absent": 0, "unrecorded": 0, "skipped": 0}
    for run in part.runs:
        todo: list[tuple[str, Path | None]] = [("", None)]
        if only is not None and run is not only[0]:
            continue
        path = record or part.record(run)
        if path not in texts:
            # The tree's record is always there; the overlay's is where a person has one.
            texts[path] = path.read_text() if not run.staged or path.exists() else ""
        if run.staged and record is None and not path.exists():
            counts["skipped"] += 1
        if run.inputs is not None:
            kept = lines_by_input(texts[path], run.prefix)
            here = {sha256(p): p for p in run.inputs()}
            # Runs that share a prefix and a file share its lines: what is
            # absent or new is counted once, over all of them.
            mates = [r for r in part.runs if r.prefix == run.prefix and r.staged == run.staged]
            every = set().union(*({sha256(p) for p in r.inputs()} for r in mates))
            if run is mates[0]:
                counts["absent"] += len(set(kept) - every)
            if not run.again:
                counts["unrecorded"] += len(set(here) - set(kept))
            if only is not None:
                here = {d: p for d, p in here.items() if d == only[1]}
            todo = [(d, here[d]) for d in sorted(set(kept) & set(here))]
            if not run.again:
                counts["held"] += len(todo)
        def one(item: tuple[str, Path | None]) -> Held:
            argv = run.argv(str(path), item[1])
            argv[2:2] = before or []
            t0 = time.monotonic()
            r = subprocess.run(argv, capture_output=True, text=True, cwd=ROOT, env=env)
            return Held(run, item[0], r.returncode, r.stdout + r.stderr, time.monotonic() - t0)
        with concurrent.futures.ThreadPoolExecutor(JOBS if len(todo) > 1 else 1) as pool:
            held += pool.map(one, todo)
    return held, counts


def main(argv: list[str]) -> int:
    overlay = len(argv) >= 3 and argv[1] == "print" and argv[2] == "--overlay"
    if overlay:
        argv = argv[:2] + argv[3:]
    if len(argv) >= 2 and argv[1] in ("hold", "print", "record") and all(n in PARTS for n in argv[2:]):
        names = argv[2:] or (list(PARTS) if argv[1] == "hold" else [])
        if argv[1] == "print" and len(names) == 1:
            made = make(names[0])
            if overlay and made[1] is None:
                print(f"{names[0]}: no overlay's record would be made: "
                      + ("the part has no runs over staged inputs" if not PARTS[names[0]].staged else
                         f"{shown(PARTS[names[0]].overlay)} is not there, and no staged input is here"),
                      file=sys.stderr)
                return 1
            sys.stdout.write(made[1] if overlay else made[0])
            return 0
        if argv[1] == "record" and names:
            for name in names:
                part = PARTS[name]
                text, overlaid, notes = make(name)
                part.path.parent.mkdir(parents=True, exist_ok=True)
                part.path.write_text(text)
                print(f"{part.file}: {len(body(text))} lines, {len(text)} bytes")
                if overlaid is not None:
                    part.overlay.parent.mkdir(parents=True, exist_ok=True)
                    part.overlay.write_text(overlaid)
                    print(f"{shown(part.overlay)}: {len(body(overlaid))} lines, {len(overlaid)} bytes")
                elif part.staged:
                    print(f"  {shown(part.overlay)} is not there, and no staged input is here: it is not made")
                for n in notes:
                    print(f"  {n}")
            return 0
        if argv[1] == "hold":
            status = 0
            for name in names:
                began = time.monotonic()
                held, counts = hold(name)
                wrong = [h for h in held if h.status != 0]
                took = time.monotonic() - began
                more = ""
                if counts["absent"] or counts["unrecorded"] or counts["held"]:
                    more = (f", {counts['held']} staged inputs held, {counts['absent']} of the record's "
                            f"not here and skipped, {counts['unrecorded']} here and not in the record")
                print(f"{PARTS[name].file}: {len(held)} holds in {took:.1f} s, {len(wrong)} not as the record "
                      f"has it{more}")
                if counts["skipped"]:
                    print(f"  {shown(PARTS[name].overlay)}, the private overlay's record, is not there: "
                          f"{how_many_runs(counts['skipped'])} over staged inputs skipped")
                for h in wrong:
                    status = 1
                    print(f"  {' '.join(h.run.args)} {h.input}: status {h.status}")
                    for l in h.said.splitlines()[-12:]:
                        print(f"    {l}")
            return status
    print(__doc__.split("\n\n")[2], file=sys.stderr)
    print(f"parts: {' '.join(PARTS)}", file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))

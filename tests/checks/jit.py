"""The block JIT's checks: what build/m32run-jit's records and differentials say."""

from __future__ import annotations

import hashlib
import os
import re
import subprocess
import tempfile
import textwrap
from pathlib import Path

from tests.harness import (M32RUN, M32RUN_JIT, PRIMARY_IMAGE, ROOT, check, frozen_record_holds, m32run_jit_is_stale,
                           read_source, shipped_libxml2)
from tests.harness import fixture_values, mix_args, tier  # noqa: E402
from tools import fixtures  # noqa: E402

_CRATE = ROOT / "rust/crates/ios32-jit"


def _functions(*names: str) -> dict[str, str] | None:
    """The addresses of the staged image's functions the checks run, by what each is (the overlay's
    primary_functions), as m32run's arguments write them; None, said as a skip, when it does not name them all."""
    found = fixtures.values("primary_functions") or {}
    missing = [name for name in names if name not in found]
    if missing:
        print(f"  \033[33mskip\033[0m the private overlay's primary_functions does not name {', '.join(missing)}")
        return None
    return {name: f"{found[name]:#x}" for name in names}


def _function(name: str) -> str | None:
    """One of _functions()."""
    found = _functions(name)
    return None if found is None else found[name]


# What `m32run-jit --jit-diff --mutate` takes, and where each shows. `cases`
# shows every mistake of the emitter's; the staged image's own blocks show
# those its records have, which the overlay's table of
# check_the_jit_answers_as_on_record says -- and the last nine are the loop's,
# which only a run shows. (Until unit 7i gave every guest register a host
# register of its own, the same in every block, there were four more of the
# emitter's: the destination allocated before operand two, a cache load left
# inside a condition's skip, the register cache kept after a refusal, and a
# turn begun with the flags where the first turn found them. With nothing
# loaded inside a block, nothing allocated and the flags in the host's from
# every block's first word, none of them can be made; the two of the loop's
# entry and the way back to it are in their place. A block a record
# too long showed in the cases alone while a record that reads the pc ended a
# block.) What
# each of the three of floating point does to an answer is a NaN's payload,
# a last bit or an unordered compare, which the oracle run through blocks
# shows (check_scalar_floating_point_runs_in_blocks); and of the three of
# NEON likewise, by NEON's oracle
# (check_the_neon_a_compiler_writes_for_scalars_runs_in_blocks).
_EMITTER_MUTATIONS = (
    "nz-only", "rotated-imm", "fallthrough-term",
    "cond-branch-dropped", "skipped-pc", "blx-lr", "lsr-zero", "asr-zero", "ldm-db-start",
    "ldm-order", "bit0", "thumb-lr", "park-order", "pair-order", "cset-invert", "imm-shifted",
    "addconst-sign", "max-records", "thumb-pc", "vadd-order", "vmla-fused", "vcmp-unordered", "vn-lane-kind",
    "vn-mla-fused", "vn-max-nan", "turn-left", "link-left", "shift-32", "ldrd-base", "ldrd-second",
    "call-links", "long-high", "shift-carry", "logic-carry", "sum-ror", "table-entry", "vn-rhadd-sign", "vn-permute-halves", "vn-widen-sign", "vn-narrow-round",
    "vn-structure-members", "float-behind", "float-skipped", "entry-flags", "leave-order", "barrier-dropped")
# The emitter's mistakes that are of a line alone -- where a fault is put back to -- which no block's words show:
# --jit-faults is where to see them.
_LINE_MUTATIONS = ("ldrd-second",)
_FLOAT_MUTATIONS = ("vadd-order", "vmla-fused", "vcmp-unordered")
_NEON_MUTATIONS = ("vn-lane-kind", "vn-mla-fused", "vn-max-nan")
# The five of unit 7j's forms, each of one family: see check_the_rest_of_neon_by_census_runs_in_blocks.
# The opcodes of NEON unit 7j took, by the census of what a guest walked on a phone.
_NEON_REST_TAKEN = ("VN_RHADD", "VN_UZP", "VN_ZIP", "VN_TRN", "VN_REV", "VN_SWP", "VN_ADDL", "VN_ADDW", "VN_MULL",
                    "VN_MLAL", "VN_MLSL", "VN_RSHRN", "VN_QMOVN", "VN_QRSHRN", "VN_RSHR", "VN_LDN", "VN_STN")
_NEON_REST_MUTATIONS = ("vn-rhadd-sign", "vn-permute-halves", "vn-widen-sign", "vn-narrow-round",
                        "vn-structure-members")
# The one of the emitter's that is of a block that goes round inside itself, and the loop's one of
# a fault in such a block: see check_a_block_counts_itself_and_one_that_branches_to_its_own_start_goes_round.
_TURN_MUTATIONS = ("turn-left",)
# The one of the emitter's that is of a block's way in by a link, and the loop's two of the links it
# makes and undoes: see check_blocks_go_to_each_other_by_links_the_two_switches_undo.
_LINK_MUTATIONS = ("link-left",)
_LOOP_MUTATIONS = ("cache-tag", "entries", "turn-fault", "link-standin", "link-kept", "turn-standin", "probe-standin",
                   "probe-kept", "cache-kept")

# What the checks below know of the staged image -- the mistakes its own
# blocks have nothing of, the JIT against the interpreter over the profile's
# functions and the first 1,500 of its table, the mistakes the profile shows
# a slice at a time, and the functions two runs of one engine differ on -- is
# the private overlay's, by the check's name (tools/fixtures.py's values()).


def _jit_diff(*args: str, env: dict[str, str] | None = None) -> tuple[int, str]:
    r = subprocess.run([str(M32RUN_JIT), "--jit-diff", *args], capture_output=True, text=True,
                       timeout=600, env=env)
    return r.returncode, r.stdout + r.stderr


def _totals(out: str) -> dict:
    m = re.search(r"(?m)^jit-diff (\w+): .*?(\d+) starts, (\d+) blocks, (\d+) records -> (\d+) words, "
                  r"(\d+) loads, (\d+) stores; the emitter ([0-9a-f]{16})(?:; told to commit ([a-z0-9-]+))?"
                  r"(?:; (\d+) tampered with)?$", out)
    if not m:
        return {}
    return {"mode": m[1], "starts": int(m[2]), "blocks": int(m[3]), "records": int(m[4]),
            "words": int(m[5]), "hash": m[8], "mutated": m[9], "tampered": int(m[10] or 0)}


def _mix() -> list[str]:
    """`--mix FILE`: the staged image's own functions, which the arms of the mix run (tests/harness.py,
    mix_args) -- or nothing where the overlay has none, and then such an arm says so and stops. A check that
    runs one asks mix_args() first, and skips without it."""
    path = fixtures.mix_file()
    return ["--mix", str(path)] if path is not None else []


def _jit_runs(*args: str) -> tuple[int, str] | None:
    """`--jit-diff` over the staged image's mix and table, or None, said, where the overlay has no mix."""
    mix = mix_args()
    if mix is None:
        return None
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *mix, "--jit-diff", *args],
                       capture_output=True, text=True, timeout=900)
    return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)


@tier("local")
def check_the_jit_answers_as_on_record() -> None:
    """tests/frozen/jit.txt: the JIT's words and runs, held to a record of them.

    --jit-diff held a second emitter to the first word for word, and a second
    JIT to the first by its runs, while there were two. After a mode's
    arguments `record` asks the emitter for the same blocks and writes a
    digest a chunk of them -- a case, 64 runs of gen, 256 of fields, 4,096
    starts of the staged image -- and a path there holds a run to the
    record; `IMAGE --jit-diff mix|all --frozen` is the runs' form of it, a
    digest a function of what the second JIT was held to the first in. The
    record was made while the C++ JIT and the Rust one both answered it, and
    the Rust one, which is the only one now, is held to it. It was made again,
    on purpose, when the JIT became an engine of Interpreter::run: a block is
    a stretch of one straight line and hands a register's destination back
    marked and not masked, and a run counts every instruction and ends where
    the interpreter's would. And a third time when a fault inside a block
    became the interpreter's: a block load of its own base keeps the base
    back until its last word is in, and a function that faults in compiled
    code leaves the guest's own state. The image's lines are named by its
    SHA-256 and are skipped in a tree that has no such image.

    Each mistake --mutate knows is one the record notices where the live
    comparison did: every mistake of the emitter's in the cases, those of
    them the image's own blocks have and not the others, a shift
    recorded as nought and a barrier dropped in fields,
    and two of the loop's nine in the runs, the cache's tag only once more
    functions than the profile's are run (the third is of a fault in a later
    turn of a block that goes round, which --jit-faults shows, the next two
    are of the links between blocks, which --jit-standins and --jit-links
    show, the sixth is of a block that goes round for an interpreter it was
    not made for, which --jit-standins shows, the next two are of the
    table of arrivals, which --jit-standins and --jit-links show, and the
    last is of the cache in front of the blocks where the null page's switch
    is thrown, which --jit-links shows). --tamper is noticed in every mode.
    """
    print("\nthe JIT against its record")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    from tools import frozen
    part = frozen.PARTS["jit"]
    base = dict(os.environ)
    frozen_record_holds("jit", "the JIT")
    lines = frozen.body(part.text())
    kinds = {k: [l for l in lines if l.startswith(f"jit/{k}/")] for k in ("cases", "gen", "fields", "words", "runs")}
    check("a line a case, and chunks of generated runs with a digest of their records beside the answers'",
          (len(kinds["cases"]), len(kinds["gen"]) > 100, len(kinds["fields"]) > 100,
           {len(l.split()) for k in ("cases", "gen", "fields") for l in kinds[k]}), (50, True, True, {4}))
    check("...as many generated starts as the live modes were asked for",
          (sum(int(l.split()[1]) for l in kinds["gen"]) >= 9000, sum(int(l.split()[1]) for l in kinds["fields"]) >= 30000),
          (True, True))
    # The words and runs are of the image the record names: the staged binary as the commit the
    # interpreter's record was made at lowered it (tools/frozen.py's RECORDED_IMAGE), which a change to
    # the lowering does not move as it moves the staged image.
    RECORDED = frozen.RECORDED_IMAGE
    have = RECORDED.exists() and any(l.startswith(f"jit/words/{frozen.sha256(RECORDED)}/") for l in lines)
    if not have:
        print("  (skipped: the image the record's words and runs are of is not in this tree: `make recorded-image`)")
    check("the words and runs are held over the image the record names, made again by the lowering of the commit "
          "tools/frozen.py names, and not over the staged image",
          [r.inputs.__name__ for r in part.runs if r.inputs is not None], ["recorded_image"] * 2)

    def held(run: frozen.Run, *before: str, scope: str | None = None, env: dict[str, str] | None = None) -> tuple[int, str]:
        argv = run.argv(str(part.record(run)), RECORDED)
        if scope:
            argv[argv.index("all")] = scope
        argv[2:2] = before
        r = subprocess.run(argv, capture_output=True, text=True, timeout=900, env=env or base)
        return r.returncode, r.stdout

    def wrong(out: str) -> int:
        m = re.search(r"(?m)^frozen: (\d+) of the lines of \S+ are NOT what", out)
        return int(m[1]) if m else 0
    cases, gen, fields, words, runs = part.runs
    rc, out = held(cases)
    check("the emitter's line says what it made and its hash, and no word of which emitter",
          (rc, _totals(out).get("blocks"), "C++" in out), (0, 334, False))
    modes = [("cases", cases), ("gen", gen), ("fields", fields)] + ([("words", words)] if have else [])
    for name, run in modes:
        rc, out = held(run, "--tamper", "word")
        check(f"a word spoiled in {name} fails the hold, on the answers",
              (rc, wrong(out) > 0, set(re.findall(r"(?m)^frozen \S+: ([A-Z' ]+)", out)),
               _totals(out).get("tampered", 0) > 0),
              (1, True, {"NOT THE RECORD'S ANSWER"}, True))
    missed = [m for m in _EMITTER_MUTATIONS if held(cases, "--mutate", m)[0] != (0 if m in _LINE_MUTATIONS else 1)]
    check("the cases' lines notice each of the emitter's forty-six mistakes but the one of a line alone, which "
          "no block's words show", (missed, len(_EMITTER_MUTATIONS)), ([], 46))
    check("...and not the loop's, which no block shows",
          [held(cases, "--mutate", m)[0] for m in _LOOP_MUTATIONS], [0] * 9)
    check("fields' lines notice a shift recorded as nought, and a barrier that makes no word",
          [held(fields, "--mutate", m)[0] for m in ("lsr-zero", "asr-zero", "barrier-dropped")], [1, 1, 1])
    rc, out = held(fields)
    reasons = re.search(r"(?m)^  and why, as the emitter says it: (.*)$", out)
    check("fields' records nobody lowered reach every reason the emitter has for declining but the two that "
          "need no record, a conversion that rounds by FPSCR's mode and NEON lanes the host has no one "
          "instruction for among them",
          (rc, reasons is not None and len(reasons[1].split(";")) - 1,
           reasons is not None and "a conversion rounded by FPSCR's mode x" in reasons[1],
           reasons is not None and "NEON lanes or operands the host has no one instruction for x" in reasons[1]),
          (0, 12, True, True))
    rc, out = held(gen)
    m = re.search(r"(\d+) opcodes of which the emitter takes (\d+);", out)
    check("gen's runs are of every opcode the lowering makes of real ARM and Thumb, nearly all the emitter "
          "takes among them",
          (rc, m is not None and int(m[1]) > 250 and int(m[2]) >= 55, _totals(out).get("blocks", 0) > 50000),
          (0, True, True))
    # What the image's own lines come to is the overlay's: how many starts, blocks and records its words
    # are, which of the emitter's mistakes its blocks have nothing of, and how many functions its runs are.
    known = fixture_values("check_the_jit_answers_as_on_record") if have else None
    if known is not None:
        rc, out = held(words)
        t = _totals(out)
        reasons = re.search(r"(?m)^  and why, as the emitter says it: (.*)$", out)
        check("words: every address of the staged image with a record",
              (rc, t.get("starts", 0) > known["words_starts_over"], t.get("blocks", 0) > known["words_blocks_over"]),
              (0, True, True))
        # (A flag-setting shift was the first from unit 7g, which took the forms that were the interpreter's
        # opcode -- a long multiply, a doubleword transfer, a bit field -- until unit 7k took it and the
        # shifter's carry.)
        check("...and the emitter says why it declined what it declined: an opcode that is the interpreter's first, "
              "and nowhere in the image the pc, which was first while a record that reads it ended a block",
              (reasons is not None and re.match(r"the interpreter's opcode x\d+;", reasons[1]) is not None,
               reasons is not None and "the pc" in reasons[1], t.get("blocks", 0) > known["blocks_over"],
               t.get("records", 0) > known["records_over"]), (True, False, True, True))
        shown = {m: held(words, "--mutate", m)[0] for m in _EMITTER_MUTATIONS}
        not_in_the_image = tuple(known["not_in_the_image"])
        check("the image's lines notice those of them its blocks have, and have nothing of the others",
              ([m for m in _EMITTER_MUTATIONS if shown[m] != (0 if m in not_in_the_image + _LINE_MUTATIONS else 1)],
               sum(v == 1 for v in shown.values())), ([], known["shown"]))
        rc, out = held(runs)
        m = re.search(r"jit-diff runs: the JIT over (\d+) functions, which stop as:.* "
                      r"guest memory fault x(\d+)", out)
        check("the runs: every function of the profile and of the image's table, hundreds of which fault",
              (rc, m is not None and int(m[1]) > known["runs_functions_over"],
               m is not None and int(m[2]) > known["runs_faults_over"]), (0, True, True))
        for kind in ("reg", "memory", "stat"):
            rc, out = held(runs, "--tamper", kind, scope="mix")
            check(f"a spoiled {kind} of the JIT's answer fails the hold",
                  (rc, wrong(out) > 0, "tampered with" in out), (1, True, True))
        check("an entry not counted fails the hold on the profile's functions, and a mistake of the emitter's too",
              ([held(runs, "--mutate", m, scope="mix")[0] for m in ("entries", "bit0")]), [1, 1])
        check("a block cache answered without its record compared fails it once the table's functions run, "
              "and not on the profile's alone",
              (held(runs, "--mutate", "cache-tag")[0], held(runs, "--mutate", "cache-tag", scope="mix")[0]),
              (1, 0))
        name = next(l.split()[0] for l in kinds["runs"] if "/mix/" in l)
        r = subprocess.run(runs.argv("list", RECORDED)[:-1] + ["list", name], capture_output=True, text=True,
                           timeout=900, env=base)
        said = [l for l in r.stdout.splitlines() if l.startswith("jit/runs/")]
        check("`--frozen list` prints a line's functions with how each stopped",
              (r.returncode, len(said), re.fullmatch(
                  name + r" 0x[0-9a-f]{8}: [a-z ]+ after \d+ instructions, \d+ interpreted, \d+ blocks, "
                  r"\d+ entries, answered [0-9a-f]{16}", said[0]) is not None), (0, 8, True))
    r = subprocess.run(cases.argv("list")[:-1] + ["list", "jit/cases/012"], capture_output=True, text=True,
                       env=base)
    check("`list` prints a line's blocks",
          (r.returncode, r.stdout.splitlines()[1:3]),
          (0, ["jit/cases/012 is the case of an operand shifted right by a recorded nought",
               "jit/cases/012 block at 0x1000: a block, 54 words, 2 records, 8 loads, 8 stores, nothing declined, "
               "answered " + r.stdout.splitlines()[2][-16:]]))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is and what makes it",
          ("`tests/frozen/jit.txt`" in notes, "`m32run-jit --jit-diff cases record" in notes,
           "--jit-diff all --frozen record" in notes), (True, True, True))


@tier("local")
def check_the_jit_is_the_rust_one_and_no_other() -> None:
    """build/m32run-jit has one JIT: the Rust emitter and loop behind ios32::Jit, and no C++ emitter beside them.

    The block JIT was written in C++ (core/src/jit.cpp) and then again in
    Rust (rust/crates/ios32-jit), and while there were two `--jit-diff` held
    the second emitter to the first word for word -- over every address of an
    image, generated ARM and Thumb, records nobody lowered and blocks made by
    hand -- and the second JIT to the first by its runs: the stop, the
    registers, the flags, memory, every counter and the size of the code.
    What both answered is the record check_the_jit_answers_as_on_record
    holds the one JIT to. The C++ emitter and its dispatch loop are deleted,
    and the Rust loop that was written from it is the interpreter's own now.

    What is left in C++ is the host's and stays: ios32::Jit, which hands the
    Rust JIT the code buffer and tells the interpreter its slices have a JIT;
    and core/src/jit_host.cpp, the one place memory is made executable. The
    JIT is entered from Interpreter::runRust and nowhere else (see
    check_the_jit_runs_under_the_interpreters_run).

    The JIT is still held to the interpreter, live, over the functions of
    the staged image, and comes out equal on every one that is the same
    function twice. The function of the profile's whose stand-in the
    interpreter's arrival ran and the JIT's loop did not is no difference
    any more: every arrival is the interpreter's. Nor are those of the
    first 1,500 that fault in compiled code: the fault is put back to the
    record it was in and taken again by the interpreter. What the runs come
    to on the staged image is the overlay's (tools/fixtures.py's values()).
    """
    print("\nthe JIT is the Rust one and no other")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return

    rc, out = _jit_diff("mutations")
    check("--jit-diff mutations names the mistakes --mutate takes",
          (rc, tuple(out.split())), (0, _EMITTER_MUTATIONS + _LOOP_MUTATIONS))
    hdr = (ROOT / "core/include/ios32/jit.h").read_text()
    check("...which are jit.h's list",
          tuple(re.findall(r'(?m)^    X\(\w+, "([a-z0-9-]+)"\)', hdr)),
          _EMITTER_MUTATIONS + _LOOP_MUTATIONS)
    rc, out = _jit_diff("--mutate", "no-such", "cases", "record")
    check("a name that is no mistake's is refused",
          (rc, "--mutate does not know no-such" in out), (2, True))

    # ---- the library's JIT, asked
    nm = subprocess.run(["nm", str(M32RUN_JIT)], capture_output=True, text=True).stdout
    check("m32run-jit has the library's JIT",
          (" T _ios32_jit_emit\n" in nm, " T _ios32_jit_run\n" in nm), (True, True))
    rc, out = _jit_diff("words", str(PRIMARY_IMAGE))
    check("`--jit-diff words IMAGE` with nothing to hold to and no address says how it is used",
          (rc, "usage: m32run-jit --jit-diff [--mutate KIND] [--tamper word] words" in out), (2, True))
    dct = _function("dct")
    if dct is not None:
        rc, out = _jit_diff("words", str(PRIMARY_IMAGE), dct)
        check("one block is asked for by its address, and printed",
              (rc, re.search(rf"(?m)^block at {dct}\n  a block, \d+ words, \d+ records, .*\n  [0-9a-f]{{8}} ", out)
               is not None), (0, True))

    # ---- the runs, against the interpreter
    known = fixture_values("check_the_jit_is_the_rust_one_and_no_other")
    arrival = _function("standin_arrival") if known is not None else None
    if arrival is None:
        known = None
    got = _jit_runs() if known is not None else None
    if got is None:
        known = None
    rc, out = got or (0, "")

    def tally(what: str):
        m = re.search(r"three-way differential over \d+ " + what + r"\n(?:.*\n)*?"
                      r"    (\d+) agree, (\d+) differ, (\d+) not reproducible;", out)
        return tuple(int(m[i]) for i in (1, 2, 3)) if m else None
    if known is not None:
        mix, table = tally("functions a real profile is made of"), tally("functions from the image table")
        check("the runs: the JIT against the interpreter is where it was on the profile's functions",
              (rc, mix), (0, tuple(known["mix"])))
        check("...and on the first 1,500 of the image's table", table, tuple(known["table"]))
        differing = re.findall(r"(?m)^    (0x[0-9a-f]+) JIT differs: stop ([a-z ]+)/"
                               r"(guest memory fault|import trap|returned|[a-z ]+?)(?: r\d|$| memory)",
                               out)
        arrival = f"{int(arrival, 16):#010x}"
        standin = [d for d in differing if d[0] == arrival]
        faults = [d for d in differing if d[1:] == ("guest memory fault", "guest memory fault")]
        check("the function whose stand-in only the interpreter's arrival ran is no difference now",
              (len(standin), arrival in out), (0, False))
        check("...nor are those that fault in compiled code, whose registers were the host's at the fault: "
              "nothing differs",
              (len(faults), len(differing) - len(faults)), (0, 0))
    for args in (("mix", "--mutate", "entries"), ("mix", "--tamper", "reg")):
        got = _jit_runs(*args)
        if got is None:
            break
        rc, out = got
        check(f"{args[1]} spoils the JIT its record is held to, and without --frozen is refused",
              (rc, "they go with --frozen" in out), (2, True))

    # ---- the benchmark's own differential
    if dct is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench-jit", f"{dct}:200"],
                           capture_output=True, text=True, timeout=300)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        m = re.search(r"compiled (\d+) blocks, (\d+) guest instructions -> (\d+) host .*\n"
                      r"    (\d+) block entries a call, (\d+) instructions interpreted", out)
        check("--bench-jit: the interpreter and the JIT leave the same, and the function is all compiled",
              (r.returncode, "differential: interpreter == JIT" in out and "not reproducible" not in out,
               m is not None and int(m[1]) > 0 and int(m[4]) > 0 and int(m[5]) == 0), (0, True, True))

    # ---- the Rust JIT that runs, as it is written
    rust = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    abi = (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()
    host_cpp = (ROOT / "core/src/jit_host.cpp").read_text()
    cxx = (ROOT / "core/src/jit.cpp").read_text()
    made_executable = (r"\bmmap\b|\bmprotect\b|\bvm_remap\b|pthread_jit_write_protect_np|sys_icache_invalidate|"
                       r"MAP_JIT|PROT_EXEC")
    # What is the JIT's and not its tests': a file of the crate up to its tests. The tests of the loop map
    # pages of their own to run a block's words from, where what a turn inside a block costs and leaves
    # is what the words do (run.rs, `mod words`).
    # The one other mapping is of the cache in front of the blocks (shelf.rs, `Front`): eight million slots on
    # pages the system hands over as noughts, read and written and never run -- asked of the system and not
    # of the allocator, which may write every byte of pages it was given back to nought.
    shelf_code = re.sub(r"//[^\n]*", "", rust["shelf.rs"].split("#[cfg(test)]")[0])
    check("memory is mapped, opened, written and closed in jit_host.cpp, and in no other file of the JIT: but for "
          "the slots of the cache in front of the blocks, which the shelf maps to be read and written and never "
          "run",
          ([name for name, text in {**rust, "core/jit.rs": abi, "jit.cpp": cxx}.items()
            if re.search(made_executable, re.sub(r"//[^\n]*", "", text.split("#[cfg(test)]")[0]))],
           len(re.findall(made_executable, host_cpp)) > 8,
           re.findall(made_executable, shelf_code), "const READ_WRITE: i32 = 0x1 | 0x2;\n" in shelf_code,
           re.findall(r"PROT_EXEC|MAP_JIT|mprotect|0x4\b|0x0800", shelf_code)),
          (["shelf.rs"], True, ["mmap", "mmap"], True, []))
    check("...and in the tests of the loop, which run the words of a block that goes round from pages they map",
          ([name for name, text in rust.items() if re.search(made_executable, re.sub(r"//[^\n]*", "", text))],
           "    #[cfg(all(any(target_os = \"macos\", target_os = \"linux\"), target_arch = \"aarch64\"))]\n"
           "    mod words {\n" in rust["run.rs"],
           "        impl Host for Mapped {\n" in rust["run.rs"]), (["run.rs", "shelf.rs"], True, True))
    install = host_cpp[host_cpp.index("const void* JitCode::install(const uint32_t* words, size_t count) {"):]
    install, patch = install[:install.index("bool JitCode::patch(")], install[install.index("bool JitCode::patch("):]
    check("...the copy between the two halves of the toggle, or through the view that is written through, and the "
          "instruction cache told of where the block runs before its address is answered",
          ("        pthread_jit_write_protect_np(0);\n        memcpy(dst, words, bytes);\n"
           "        pthread_jit_write_protect_np(1);\n" in install,
           "    uint8_t* dst = write_ + used_;\n    void* at = run_ + used_;\n" in install,
           "    {\n        memcpy(dst, words, bytes);\n    }\n    sys_icache_invalidate(at, bytes);\n"
           "    used_ += bytes;\n    return at;\n" in install,
           install.count("sys_icache_invalidate("), "mprotect" in install),
          (True, True, True, 1, False))
    # One word of what was installed is written over, the same two ways and with the cache told the same: a
    # link from a block's way out to another block, and its undoing. Only a `b` over a `b`
    # (check_blocks_go_to_each_other_by_links_the_two_switches_undo).
    check("...and the one word of a block that is written afterwards goes the same way: between the two halves of "
          "the toggle or through the view that is written through, the cache told, and only a `b` over a `b`",
          ("        pthread_jit_write_protect_np(0);\n        __atomic_store_n(dst, word, __ATOMIC_RELAXED);\n"
           "        pthread_jit_write_protect_np(1);\n" in patch,
           "    uint32_t* dst = reinterpret_cast<uint32_t*>(write_ + (where - run_));\n" in patch,
           "    sys_icache_invalidate(const_cast<void*>(at), 4);\n    return true;\n" in patch,
           "    const auto is_b = [](uint32_t w) { return (w & 0xFC000000u) == 0x14000000u; };\n" in patch,
           "    if (!run_ || !is_b(word)) return false;\n" in patch and "    if (!is_b(was)) return false;\n" in patch,
           patch.count("sys_icache_invalidate("), "mprotect" in patch),
          (True, True, True, True, True, 1, False))
    check("...which the JIT installs through, by the callback it is handed, and nothing else does; and writes its "
          "links through, by another",
          ("        const void* at = jit->code_.install(words, count);\n" in cxx,
           cxx.count("code_.install("),
           "        return static_cast<Jit*>(self)->code_.patch(at, word) ? 1u : 0u;\n" in cxx,
           cxx.count("code_.patch(")), (True, 1, True, 1))
    check("the blocks are emitted for the interpreter's own state, in place: the registers first, the flags a word",
          ("offset_of!(Interpreter, cpu) == 0" in abi, "offset_of!(Cpu, r) == 0" in abi,
           "offset_of!(Cpu, n) == FLAGS_OFFSET as usize" in abi), (True, True, True))
    check("unsafe is the loop's file, the shelf's that every thread reads what was made off, the file's that keeps "
          "what a block's words hold the address of, the file's whose tables of arrivals are read through one "
          "cell, and the ABI's, and the emitter has none",
          (sorted(name for name, text in rust.items() if re.search(r"\bunsafe\b", re.sub(r"//[^\n]*", "", text))),
           "#![deny(unsafe_code)]" in rust["lib.rs"], "#![allow(unsafe_code)]" in rust["run.rs"],
           "#![allow(unsafe_code)]" in rust["shelf.rs"], "#![allow(unsafe_code)]" in rust["ways.rs"],
           "#![allow(unsafe_code)]" in rust["arrivals.rs"]),
          (["arrivals.rs", "run.rs", "shelf.rs", "ways.rs"], True, True, True, True, True))
    loop = rust["run.rs"]
    loop = loop[loop.index("    pub unsafe fn run("):loop.index("#[cfg(test)]")]
    check("the loop owns nothing a fault's jump would have to drop: no Vec, no Box, no guard",
          re.findall(r"\b(?:Vec|Box|String|HashMap|Instant|Rc|Arc|Mutex|let _guard|let making|let mut making)\b",
                     loop), [])
    # And where a link is made or undone, each out of the loop's own words, in a function that is called and
    # returns: a link made; the links undone for a memory watch; the turns made again after one; and an
    # interpreter of a kind not seen before.
    check("...and the JIT's lock is taken where a block is compiled or found behind the cache, where what the table "
          "has is dropped for the null page's switch, where a link is made or the links are undone, where a fault's "
          "line is read and where the counts are and what the JIT holds, and let go before anything of the guest's "
          "runs",
          (rust["run.rs"].split("#[cfg(test)]")[0].count("self.making()"),
           "        let mut making = self.making();\n"
           "        if !self.blocks.known(&making.ledger, Key::of(place), Self::MASK) {\n" in rust["run.rs"],
           "        let faulted = self.making().ledger.faulted(frame.pc);\n" in loop,
           loop.count("self.making()"), loop.count("making"),
           "        let mut making = self.making();\n        if making.emitter.guards_null_page() == on {\n"
           in rust["run.rs"],
           [name for name in ("fn watched(&self) {", "unsafe fn turn_again(&self, cxp: *const Interpreter) {",
                              "unsafe fn seen_anew(&self, cxp: *const Interpreter) {", "    unsafe fn link(\n",
                              "pub fn given_up(&self, lo: u32, span: u32) {", "    unsafe fn arrived(")
            if rust["run.rs"].split(name)[1].split("\n    }\n")[0].count("let mut making = self.making();") != 1]),
          (15, True, True, 1, 1, True, []))
    check("the block cache is atomic slots of a fixed number, each naming what was made of a record: the entry "
          "and its count are in what a slot names",
          ("    made: Shelf<Info, CACHE_SLOTS>,\n" in rust["blocks.rs"],
           "        let info = self.made.shown(key.slot(mask))?;\n" in rust["blocks.rs"],
           "        (self.0 >> 4) & mask\n" in rust["blocks.rs"],
           "    pub(crate) fn entered(&self) {\n        if let Some(tail) = self.tail() {\n"
           "            tail.entered();\n" in rust["blocks.rs"]
           and "    pub(crate) fn entered(&self) {\n        self.entries.fetch_add(1, Ordering::Relaxed);\n"
           in rust["ways.rs"]),
          (True, True, True, True))
    check("...read with one load and no lock, of an entry that was whole before the slot named it and stays "
          "where it is until the JIT is gone",
          ("    front: Front<T, SLOTS>,\n" in rust["shelf.rs"]
           and "    slots: NonNull<[AtomicPtr<T>; SLOTS]>,\n" in rust["shelf.rs"],
           "        let entry = self.front.get(slot)?.load(Ordering::Acquire);\n" in rust["shelf.rs"],
           "        if front.swap(entry.as_ptr(), Ordering::Release).is_null() {\n" in rust["shelf.rs"],
           rust["shelf.rs"].split("#[cfg(test)]")[0].count("Box::from_raw("),
           "impl<T, const SLOTS: usize> Drop for Shelf<T, SLOTS> {\n" in rust["shelf.rs"],
           "    pub(crate) fn find(&self, key: Key, any_tag: bool, mask: usize) -> Option<&Info> {\n"
           in rust["blocks.rs"]), (True, True, True, 1, True, True))
    # The cache was 16,384 slots, and a phone's session compiled 16,817 blocks: every slot was shared out, and a
    # miss is the JIT's lock and its map. It is a slot to a record now, of an image as large as the table of
    # arrivals' largest, on pages the system hands over as noughts and nobody walks.
    shelf = rust["shelf.rs"].split("#[cfg(test)]")[0]
    # (What notes the pages a slot was shown on is a bit a page, a vector of its own: not the slots.)
    shelf = shelf[:shelf.index("pub(crate) struct Pages {")] + shelf[shelf.index("/// What a shelf holds of the"):]
    check("...a slot to a record of an image of up to 8,388,608 records, so that no two records of one image share "
          "one: the mask is still a constant, the slots are pages the system hands over as noughts, and nothing "
          "walks them -- what shows something is listed, and only that is made to show nothing again",
          ("const CACHE_BITS: u32 = 23;\n" in rust["blocks.rs"], "const MOST: usize = 1 << 23;\n" in rust["arrivals.rs"],
           "        let pages = unsafe { mmap(ptr::null_mut(), Self::LAYOUT.size(), READ_WRITE, PRIVATE_ANONYMOUS, -1, 0) };\n"
           in shelf, "        unsafe { munmap(self.slots.as_ptr().cast(), Self::LAYOUT.size()) };\n" in shelf,
           "        for slot in kept.shown.drain(..) {\n" in shelf,
           re.findall(r"self\.front\.iter\(\)|for front in self\.front|vec!\[|collect::<Vec<_>>", shelf),
           "    fn eight_million_slots_cost_the_pages_of_those_shown_and_show_nothing_again_by_those_alone() {\n"
           in rust["shelf.rs"]),
          (True, True, True, True, True, [], True))
    check("...and a miss of it is counted in the state's tally by the loop, which is this thread's, with whether "
          "something made was found behind it: what the line says",
          ("        unsafe { one_more(&raw mut (*cxp).tally.missed) };\n        let mut making = self.making();\n"
           in rust["run.rs"],
           "            unsafe { one_more(&raw mut (*cxp).tally.found_behind) };\n" in rust["run.rs"],
           "    pub missed: u64,\n    pub found_behind: u64,\n}" in
           (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text(),
           "; the cache in front of the blocks missed %llu times in %llu slots, %llu of "
           in (ROOT / "core/src/jit.cpp").read_text()), (True, True, True, True))
    check("...keyed by the record a block begins at, and not by its address: two images have records of their own "
          "at one pc",
          ("pub struct Key(usize);" in rust["blocks.rs"], "        Key(place.at.addr())\n" in rust["blocks.rs"],
           "by_key: HashMap<Key, usize>," in rust["blocks.rs"]), (True, True, True))

    # ---- the Rust emitter, as it is written
    src = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    form = src["form.rs"]
    body = form[form.index("pub const fn form(op: Op) -> Form {"):]
    body = body[:body.index("\n}\n")]
    named = re.findall(r"\bOp::(\w+)", body)
    opcodes = re.findall(r"IR_OP\((\w+)\)", (ROOT / "core/include/ios32/ir_opcodes.def").read_text())
    interpreter = body[body.index("// ---- the interpreter's, a family an arm"):]
    check("form() names every opcode once, in a match with no arm for the rest",
          (len(named), len(set(named)), len(opcodes), re.findall(r"(?m)^\s*_\s*(?:if\b.*)?=>", body)),
          (289, 289, 289, []))
    families = re.findall(r"=> Form::Interpreter\(Family::(\w+)\)", interpreter)
    check("...a hundred and forty-four to a form of their own, the scalar floating point's thirty-one and "
          "NEON's forty-one among them, and the other 145 to the interpreter, a family an arm: what the "
          "interpreter walks for a JIT is counted by them",
          (len(re.findall(r"\bOp::\w+", interpreter)), families, body.count("=> Form::Interpreter"),
           len(re.findall(r"=> Form::Float\w+", body)),
           len(re.findall(r"=> Form::(?:Vector\w+|LaneToCore|CoreToLane)", body))),
          (145, ["VfpArithmetic", "Neon", "NeonRest", "Rest"], 4, 31, 41))
    check("...and it is the only match on an opcode in the crate, with what is implemented read off it",
          ([name for name, text in src.items()
            if name not in ("form.rs", "tests.rs") and "Op::" in text.split("#[cfg(test)]")[0]],
           "pub const fn implemented(op: Op) -> bool {\n    match form(op) {\n"
           "        Form::Interpreter(_) => false,\n" in form), ([], True))
    check("no match in the crate has a wildcard arm over an enum, by the lint that says so",
          "#![deny(clippy::wildcard_enum_match_arm)]" in src["lib.rs"], True)
    words_made = {name: len(re.findall(r"0x[0-9A-Fa-f]{4}_[0-9A-Fa-f]{4}", text.split("#[cfg(test)]")[0]))
                  for name, text in src.items() if name != "tests.rs"}
    # (The loop has two numbers of that shape that are no instruction: where an import's trap is, which is
    # the interpreter's own bound, said again for a link that is never made there.)
    check("an instruction becomes a word in a64.rs and nowhere else",
          ({k: v for k, v in words_made.items() if v and k not in ("a64.rs", "record.rs")
            and not (k == "run.rs" and "const TRAP_BASE: u32 = 0xF000_0000;\n" in src[k] and v == 1)},
           src["a64.rs"].count("pub const fn encode(self) -> u32 {"),
           len(re.findall(r"\.encode\(\)", src["emit.rs"])) > 0,
           re.findall(r"<<\s*(?:5|10|16|21|22)\b", src["emit.rs"])), ({}, 1, True, []))
    emit = src["emit.rs"]
    check("a refusal is a Result and a reason, and what a refused record did is undone by value",
          ("fn one(&mut self, rec: &Record, next: u32) -> Result<Option<Exit>, Refused> {" in emit,
           "            let saved = self.state;\n" in emit,
           "                    // Undone by value: the state is the copy taken before the record.\n"
           "                    self.state = saved;\n" in emit, "#[derive(Clone, Copy, PartialEq, Eq, Debug)]\nstruct State {\n"
           "    flags: Flags,\n" in emit), (True, True, True, True))
    check("a guest register is a type that cannot be the pc, and has one host register, the same in every block",
          ("pub const fn new(number: u8) -> Option<Guest> {" in src["cache.rs"],
           "pub const HOMES: [X; Guest::COUNT] = {" in src["cache.rs"],
           "    pub fn of(number: u8) -> Result<X, Refused> {\n        let guest = Guest::new(number).ok_or(Refused::Pc)?;\n"
           in src["cache.rs"]), (True, True, True))
    toml = (_CRATE / "Cargo.toml").read_text()
    core_toml = (ROOT / "rust/crates/ios32-core/Cargo.toml").read_text()
    check("the crate depends on the record's crate and the interpreter's, whose loop its own is made of, and the "
          "library has it only under the feature",
          (toml[toml.index("[dependencies]"):].split(), 'jit = ["dep:ios32-jit"]' in core_toml,
           "ios32-jit = { workspace = true, optional = true }" in core_toml),
          (["[dependencies]", "ios32-interpreter.workspace", "=", "true", "ios32-ir.workspace", "=", "true"],
           True, True))
    mk = (ROOT / "Makefile").read_text()
    check("m32run-jit links the library that has the JIT, and m32run the one that has not",
          (re.search(r"(?m)^\$\(BUILD\)/m32run-jit: .* \$\(RUST_JIT_LIB\) \$\(THIRD_PARTY_MACOS\)$", mk) is not None,
           re.search(r"(?m)^\$\(BUILD\)/m32run: .* \$\(RUST_LIB\) \$\(THIRD_PARTY_MACOS\)$", mk) is not None), (True, True))

    # ---- where it is
    host = (ROOT / "core/host/m32run.cpp").read_text()
    check("the differentials are parts of m32run.cpp the macro includes",
          "#if IOS32_JIT\n#include \"m32run/probe_jitdiff.cpp\"\n#include \"m32run/probe_jitslices.cpp\"\n"
          "#include \"m32run/probe_jitthreads.cpp\"\n#include \"m32run/probe_jitsessions.cpp\"\n"
          "#include \"m32run/probe_jitfaults.cpp\"\n#include \"m32run/probe_jitstandins.cpp\"\n"
          "#include \"m32run/probe_jitlinks.cpp\"\n#include \"m32run/probe_jitfences.cpp\"\n#endif\n" in host,
          True)
    probe = (ROOT / "core/host/m32run/probe_jitdiff.cpp").read_text()
    check("the emitter reads one straight line: the differential's through a function it is handed, and the "
          "JIT's off the tables of the image the interpreter is in",
          ("    pub fn block(\n        &mut self,\n        line: impl Iterator<Item = Record> + Clone,\n"
           "        start: u32,\n        slide: u32,\n        turns: Turns,\n    ) -> Emitted {\n"
           in rust["emit.rs"], "recordAt(" in cxx,
           "        let line = || unsafe { place.line(cx) };\n" in rust["run.rs"],
           "        let emitted = emitter.block(line(), place.pc, cx.slide, turns);\n" in rust["run.rs"],
           "    const Ios32JitBlock b = ios32_jit_emit(\n" in probe, probe.count("ios32_jit_emit(")),
          (True, False, True, True, True, 1))
    check("the mistakes are compiled into the checked instantiation alone, of the emitter and of the loop",
          ("impl<const CHECK: bool> Emitter<CHECK> {\n    #[inline(always)]\n"
           "    fn mutated(&self, mutation: Mutation) -> bool {\n"
           "        CHECK && self.mutation == Some(mutation)\n" in rust["emit.rs"],
           "impl<H: Host, const CHECK: bool> Jit<H, CHECK> {\n    #[inline(always)]\n"
           "    fn mutated(&self, mutation: Mutation) -> bool {\n"
           "        CHECK && self.mutation == Some(mutation)\n" in rust["run.rs"],
           "        None => {\n            let mut emitter = Emitter::new();\n" in abi,
           "        (None, true, true) => Ios32Jit::Plain(Jit::new(host)),\n"
           "        (None, true, false) => Ios32Jit::Plain(Jit::new(host).without_links()),\n"
           "        (None, false, true) => Ios32Jit::Plain(Jit::new(host).uncounted()),\n"
           "        (None, false, false) => Ios32Jit::Plain(Jit::new(host).uncounted().without_links()),\n"
           "        (mutation @ Some(_), _, true) => Ios32Jit::Checked(Jit::mutated_by(host, mutation)),\n"
           "        (mutation @ Some(_), _, false) => Ios32Jit::Checked(Jit::mutated_by(host, mutation).without_links()),\n"
           in abi),
          (True, True, True, True))


def _jit_slices(*args: str, lib: bool = False, mutate: str | None = None) -> tuple[int, str]:
    argv = [str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix()]
    if lib:
        argv += ["--lib", str(shipped_libxml2())]
    if mutate:
        argv += ["--mutate", mutate]
    r = subprocess.run(argv + ["--jit-slices", *args], capture_output=True, text=True, timeout=1800)
    return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)


def _slice_tallies(out: str) -> dict:
    """What --jit-slices said of each set of functions: (functions, agree, of them to a fault, differ, not
    reproducible)."""
    said = {}
    for m in re.finditer(r"(?m)^  jit-slices: (\d+) (.*?),? in slices of 1 to \d+ instructions, seed \d+: (\d+) agree, "
                         r"(\d+) of them to a fault and in it, (\d+) differ, (\d+) not reproducible$", out):
        kind = ("library" if "library" in m[2] else "served" if "served" in m[2] else "all")
        said[kind] = tuple(int(m[i]) for i in (1, 3, 4, 5, 6))
    return said


def _the_image_under_the_interpreters_run(known: dict, fn: dict) -> None:
    """What check_the_jit_runs_under_the_interpreters_run asks of the staged image's functions, with what the
    overlay's table of it says they come to and the functions by what they are."""
    known_to_differ = {address: why for address, why in known["known_to_differ"]}

    # ---- what used to differ
    def bench(*functions: str) -> dict:
        argv = [str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix()]
        for f in functions:
            argv += ["--bench-jit", f + ":20"]
        r = subprocess.run(argv, capture_output=True, text=True, timeout=600)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        parts = re.split(r"(?m)^  (0x[0-9a-f]+) x20, ", out)
        return {parts[i]: parts[i + 1] for i in range(1, len(parts) - 1, 2)}
    four = (fn["standin_arrival"], fn["doubles"], fn["neon_sixth"], fn["msw_multiplies"])
    said = said_before = bench(*four)
    check("a function the host stands in for is answered by the stand-in through the JIT too, and two that call "
          "an import the loop answers run to their end",
          [("differential: interpreter == JIT" in said.get(f, ""), "!=" in said.get(f, ""))
           for f in four[:3]], [(True, False)] * 3)
    m = re.search(r"(\d+) block entries a call, (\d+) instructions interpreted", said.get(fn["doubles"], ""))
    steps = re.match(r"(\d+) guest instructions a call", said.get(fn["doubles"], ""))
    check("...the second of them, which is doubles, through blocks alone now that the emitter takes scalar "
          "floating point",
          (m is not None and int(m[1]) > known["doubles_entries_over"] and int(m[2]) == 0,
           steps is not None and int(steps[1]) > known["doubles_steps_over"]), (True, True))
    m = re.search(r"(\d+) block entries a call, (\d+) instructions interpreted", said.get(fn["neon_sixth"], ""))
    check("...and the third, whose arithmetic is NEON on D registers, through blocks but for two instructions "
          "now that the emitter takes that",
          (m is not None and int(m[1]) > known["neon_entries_over"] and int(m[2]) <= 2,
           "interpreter == JIT" in said.get(fn["neon_sixth"], "")),
          (True, True))
    # What shows the interpreter's own walk between blocks is a function of what the emitter still declines:
    # one whose most-significant-word multiplies are the interpreter's. (Others showed it in turn while the
    # emitter declined the shifter's carry, doubleword loads and stores, NEON, and doubles.)
    m = re.search(r"(\d+) block entries a call, (\d+) instructions interpreted", said.get(fn["msw_multiplies"], ""))
    steps = re.match(r"(\d+) guest instructions a call", said.get(fn["msw_multiplies"], ""))
    check("...and a fourth through blocks and the interpreter's own walk of what the emitter declines, which "
          "is its most-significant-word multiplies, to the same end",
          (m is not None and int(m[1]) > known["msw_entries_over"] and int(m[2]) > known["msw_interpreted_over"],
           steps is not None and m is not None and int(steps[1]) > int(m[2]),
           "differential: interpreter == JIT" in said.get(fn["msw_multiplies"], "")), (True, True, True))
    # The list is the mix's (MixEntry, "-- WHY"), as the overlay hands it over; the code has none of its own.
    listed = {}
    for line in fixtures.values("primary_mix")["file"].splitlines():
        line = line.split("#")[0]
        if " --" in line:
            listed[int(line.split()[0], 0)] = line.split(" --", 1)[1].strip()
    source = (ROOT / "core/host/m32run/probe_jitslices.cpp").read_text()
    check("the functions two runs of one engine differ on are a list, with why: the mix's, which the code reads",
          (listed, re.search(r"(?m)^    \{0x[0-9a-f]+, \"", source) is None, "m.why" in source), (known_to_differ, True, True))
    said = bench(*(hex(f) for f in known_to_differ))
    # The interpreter runs a function twice before the JIT does, and two runs that differ are said to: the JIT
    # is held to what they agree on, and these two are no red "!=" there any more (both were, for that alone).
    check("...which --bench-jit reads where two runs of the interpreter differ, and holds the JIT to the rest",
          [("differential: not reproducible: two runs of the interpreter differ, in " in said.get(hex(f), ""),
            "differential: on the rest, interpreter == JIT" in said.get(hex(f), ""), "!=" in said.get(hex(f), ""),
            f"known: two runs of one engine differ here, because {why}" in said.get(hex(f), ""))
           for f, why in known_to_differ.items()], [(True, True, False, True)] * 2)
    # And one the list does not have: a function that counts its calls in a global of the image's own data,
    # outside the 64 KB compared, which no engine puts back -- the interpreter's runs, the generated C's (the
    # interpreter's again, for a function with none) and the JIT's one after another made r1 N+1 by the first
    # and 3(N+1) by the third, a red "!=" for a JIT that had done nothing wrong.
    said = bench(fn["own_data_count"])
    check("a function that leaves a count of its calls in the image's own data is not reproducible, said with "
          "the register and its two values, and the JIT is held to the rest; one that leaves nothing is compared "
          "whole, as it was",
          (f"differential: not reproducible: two runs of the interpreter differ, in {known['own_data_said']}; "
           "it leaves something in the guest's own data" in said.get(fn["own_data_count"], ""),
           "differential: on the rest, interpreter == JIT  (r0-r14, NZCV, d0-d31, 64 KB of guest memory, where the "
           "interpreter's two runs agree)" in said.get(fn["own_data_count"], ""),
           "!=" in said.get(fn["own_data_count"], ""),
           [f for f in four if "not reproducible" in said_before.get(f, "")]),
          (True, True, False, []))

    # ---- a slice at a time
    every_over, library_over = known["every_over"], (2400, 2450, 250)
    for n, seed in (("1", "1"), ("7", "1"), ("131072", "1"), ("7", "0")):
        rc, out = _jit_slices(n, seed, lib=True)
        t = _slice_tallies(out)
        every, library, served = t.get("all", ()), t.get("library", ()), t.get("served", ())
        check(f"slices of 1 to {n}, seed {seed}: no function of the profile or the table differs, those "
              "that end in a fault among them",
              (rc, every[3:4], len(every) == 5 and every[0] > every_over[0] and every[1] > every_over[1]
               and every[2] > every_over[2] and every[4] < known["every_faults_under"]), (0, (0,), True))
        check("...nor one of a library loaded at a slide, where every address a record holds is moved",
              (library[3:4], len(library) == 5 and library[0] > library_over[0] and library[1] > library_over[1]
               and library[2] > library_over[2],
               re.search(r"library loaded 0x[0-9a-f]*[1-9a-f][0-9a-f]* from where it was built for", out) is not None),
              ((0,), True, True))
        check("...nor one of the profile's with its imports served, but for the two on the list, which are named",
              (served[3:4], len(served) == 5 and served[1] > known["served_over"],
               [f"{f:#010x} is not run with its imports served: two runs of one engine differ then, because {why}"
                in out for f, why in known_to_differ.items()]), ((0,), True, [True, True]))
        # What a block that goes round inside itself did in those: no turn in slices of one instruction;
        # with slices of up to seven, many turns taken inside and many slices that ended inside a loop of one
        # block, which is where a turn that asked the wrong thing of what is left would show; and with slices
        # of up to 131,072 more turns and a few such ends.
        m = re.search(r"(?m)^    of the (\d+) blocks the JIT entered in those, (\d+) were a turn taken inside one of "
                      r"the (\d+) it made that branch to their own start; (\d+) times such a block left with less of "
                      r"the slice left than a turn$", out)
        entered, turns, rounds, cut = (int(x) for x in m.groups()) if m else (0, 0, 0, 0)
        check("...and of the blocks the JIT entered over the image, those that were a turn taken inside a block "
              "that branches to its own start, and the slices that ended inside such a loop",
              (m is not None, rounds > known["rounds_over"], turns == 0 if n == "1" else turns > known["turns_over"],
               cut > known["cut_over"] if n != "131072" else 0 < cut < known["cut_whole_under"], turns < entered),
              (True, True, True, True, True))
        # And what the links did: none in slices of one instruction, which are over before the loop comes
        # from a block's way out to the next block; many made with slices of up to seven, where a slice ends
        # inside a chain of linked blocks all the time, and more with slices of up to 131,072. The same of
        # the library. (The other seed draws a slice short nearly every time, and fewer blocks are entered so.)
        made = [tuple(int(x) for x in m) for m in re.findall(
            r"(?m)^    and (\d+) were entered from another block by one of the (\d+) links it made, (\d+) of which "
            r"it undid$", out)]
        linked_over = known["linked_over"]
        check("...and those that were entered from another block by a link, of the image's and of the library's, "
              "with no link undone",
              (len(made), [(linked == 0, links == 0) if n == "1" else
                           (linked > linked_over.get(f"{n} {seed}", linked_over["else"]),
                            links > known["links_over"])
                           for linked, links, _ in made[:2]],
               [undone for _, _, undone in made], made[0][0] < entered if made else False),
              (3, [(True, True)] * 2, [0, 0, 0], True))
    rc, out = _jit_slices("7", "1", fn["dct"])
    check("one function is asked for by its address", (rc, _slice_tallies(out).get("all", ())[:2]), (0, (1, 1)))
    rc, out = _jit_slices("0", "1")
    check("a slice has a length", (rc, "--jit-slices N SEED [mix|all|<function>]" in out), (2, True))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--jit-slices", "7", "1"],
                       capture_output=True, text=True)
    check("m32run --jit-slices says the arm is m32run-jit's",
          (r.returncode, "m32run: --jit-slices is the JIT's, and this binary is built without it: "
           "make build/m32run-jit" in r.stderr), (2, True))

    # ---- and it notices
    missed = []
    for mutation in known["shown_by_the_profile"]:
        rc, out = _jit_slices("7", "1", "mix", mutate=mutation)
        if rc != 1 or "JIT differs in slice" not in out or f"the JIT is told to commit {mutation}" not in out:
            missed.append(mutation)
    check("each mistake of the emitter's that the profile's functions have a block and an operand for shows on them",
          missed, [])
    shown = [m for m in _FLOAT_MUTATIONS if _jit_slices("7", "1", "mix", mutate=m)[0] != 0]
    check("...and none of the three of floating point, which wait for a NaN the profile's functions are not handed",
          shown, [])
    shown = [m for m in _NEON_MUTATIONS if _jit_slices("7", "1", "mix", mutate=m)[0] != 0]
    check("...nor of the three of NEON, which wait for a NaN or for lanes of singles whose sum as words is "
          "another: NEON's oracle run through blocks is what shows them", shown, [])
    rc, out = _jit_slices("7", "1", "mix", mutate="cset-invert")
    m = re.search(r"(?m)^    0x[0-9a-f]{8} JIT differs in slice (\d+), (\d+) instructions in\n((?:      .*\n)+)", out)
    check("...with the slice it shows in and what the two left there",
          (m is not None, m is not None and re.search(r"(?m)^      (r\d+|nzcv|the stop's pc|instructions): "
                                                      r"interpreter \S+, jit \S+$", m[3]) is not None), (True, True))


@tier("local")
def check_the_jit_runs_under_the_interpreters_run() -> None:
    """The JIT is an engine of Interpreter::run: a slice ends as the interpreter's would have, step for step.

    The JIT was an object a harness called -- Jit::call, Jit::resume -- with a
    loop of its own that knew a block, the sentinel and a trap, and handed
    everything else to the interpreter an instruction at a time. So it ran the
    guest's copy of a function the host answers itself, returned "step limit"
    where the interpreter had answered an import in its loop and gone on,
    counted block entries where a slice is counted in instructions and no
    instruction of a block in `steps`, and paid a call out of the library and
    back for every instruction of a stretch the emitter does not take.

    It runs under Interpreter::run now. The one place a slice is handed to
    the Rust loop (Interpreter::runRust) hands it to the JIT's loop instead
    where the interpreter has one, and that loop is the interpreter's own,
    entered a part at a time: every arrival is `arrive`, which is the
    arrival of `run_loop`, the same source under a const parameter; a line
    the emitter declines, and the end of a slice a block is too long for, is
    `walk_line`, likewise; and a block is one more way to run the records
    between two arrivals, all of them or none. Nothing calls a JIT: the
    harness calls Interpreter::call, and a slice with a debug facility armed
    is the facilities' loop as it was.

    `m32run-jit IMAGE --jit-slices N SEED` asks for exactly what that
    promises: every function of the profile, of the image's table and of a
    library loaded at a slide beside it, by the interpreter and by the JIT in
    slices of 1 to N instructions whose lengths one seed draws for both, and
    after every slice the stop, the registers, the flags, d0-d31, FPSCR, the
    count of instructions and of fused pairs, the stop's pc, the set the
    last branch named and the memory handed to it. A function that faults is
    held in the slice that faults as in every other, with the address of the
    fault besides (check_a_fault_in_a_block_is_the_interpreters), and one
    that is not the same twice by the interpreter alone is counted apart.
    """
    print("\nthe JIT runs under Interpreter::run")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return

    # What the image's functions come to -- which functions, how many blocks and instructions a call, how
    # many of the profile's and of the table's a slice at a time, which mistakes the profile shows -- is the
    # overlay's (tools/fixtures.py's values()).
    known = fixture_values("check_the_jit_runs_under_the_interpreters_run")
    fn = known and _functions("standin_arrival", "doubles", "neon_sixth", "msw_multiplies", "own_data_count", "dct")
    if fn and mix_args() is not None:
        _the_image_under_the_interpreters_run(known, fn)

    # ---- as it is written
    run_cpp = (ROOT / "core/src/interpreter/run.cpp").read_text()
    i = run_cpp.index("StopReason Interpreter::runRust(uint64_t max_steps, bool gate_open, bool probing,")
    slice_ = run_cpp[i:run_cpp.index("const Ios32InterpreterHost Interpreter::kRustHost", i)]
    arm = slice_[slice_.index("#if IOS32_JIT\n"):slice_.index("#endif\n")]
    check("a slice is handed to the JIT in one place, where the Rust loop is handed one, and only under IOS32_JIT",
          (run_cpp.count("ios32_jit_run("),
           "        const uint32_t r = ios32_jit_run(g_jits[jit_].jit.load(std::memory_order_relaxed), core(),\n"
           "                                         max_steps - taken);\n" in arm,
           slice_.count("#if IOS32_JIT\n"),
           slice_.index("#endif\n") < slice_.index("const uint32_t r = check_ ? ios32_interpreter_run_checked(")),
          (1, True, 1, True))
    check("...a slice the Rust loop would take its own arrivals in, with no check hung, the pair fused and the "
          "floats not watched -- and the null page's fault asked for keeps no slice from it any more",
          ("    if (__builtin_expect(jit_ != 0, 0) && plain && !check_ && kFuseCmpBranch &&\n"
           "        !(run_flags_ & IOS32_INTERPRETER_FPWATCH)) {\n" in arm,
           "null_page_faults_" in arm), (True, False))
    i = run_cpp.index("StopReason Interpreter::runInner(uint64_t max_steps) {")
    inner = run_cpp[i:run_cpp.index("// One import trap answered without leaving the loop, or a refusal.", i)]
    pad = inner[:inner.index("    g_fault_armed = 1;\n")]
    check("...and a slice with a facility armed never reaches it: runInner sends that to the facilities' loop, and "
          "names the JIT only on its landing pad, for a fault, and where it counts a slice the JIT is not handed: the whole "
          "of it, or the part a frame's profile counts",
          ("    if (!instrumented)\n        return runRust(max_steps, gate_open, probing, have_cntfns, have_skipfns);\n"
           "#if IOS32_JIT\n"
           "    // The loop of the facilities from here: a slice the JIT is not handed,\n"
           "    // which a session that has one counts.\n"
           "    if (jit_ != 0) noteSliceElsewhere(jit_, JitSliceReason::Facility);\n"
           "#endif\n"
           in inner,
           "        if (jit_ != 0 && (counting || other_facility))\n"
           "            noteSliceElsewhere(jit_, JitSliceReason::Facility);\n" in inner,
           pad.count("#if IOS32_JIT\n"), inner.count("#if IOS32_JIT\n")), (True, True, 1, 3))
    check("a fault of an access the interpreter made for the JIT is landed as one of its own",
          arm.count("            _longjmp(g_fault_jmp, 1);\n"), 1)
    hdr = (ROOT / "core/include/ios32/jit.h").read_text()
    cxx = (ROOT / "core/src/jit.cpp").read_text()
    abi_h = (ROOT / "core/include/ios32/rust/jit.h").read_text()
    check("nothing calls a JIT: ios32::Jit has no call and no resume, and tells the interpreter it is there -- "
          "the one it was made for, or every one made over its session's loader",
          (re.findall(r"\b(?:StopReason call|StopReason resume|runGuarded|stepOne|lastStop)\b", hdr + cxx),
           "    number_ = addJit(rust_, session);\n" in cxx,
           "    if (rust_) interpreter.setJit(number_);\n" in cxx,
           "    if (interpreter_) interpreter_->setJit(0);\n    removeJit(number_);\n" in cxx,
           "uint32_t addJit(Ios32Jit* jit, const Loader* session);" in hdr),
          ([], True, True, True, True))
    check("...and what it hands the Rust JIT is the code buffer and nothing of an interpreter",
          (re.findall(r"\b(?:step_one|take_trap|last_stop|ios32_jit_resume|return_sentinel|trap_base)\b",
                      abi_h + (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()),
           "uint32_t ios32_jit_run(const Ios32Jit* jit, Ios32Interpreter* cx, uint64_t max_steps);" in abi_h),
          ([], True))
    loop = (_CRATE / "src/run.rs").read_text().split("#[cfg(test)]")[0]
    check("the JIT's loop is made of the interpreter's: its arrival, and its walk of a line",
          (loop.count("arrive::<false>(cxp, left)"), loop.count("walk_line::<false>(cxp, place, limit)"),
           re.findall(r"\b(?:step_one|take_trap|Landmarks|is_trap|return_sentinel)\b", loop)), (1, 1, []))
    emit = (_CRATE / "src/emit.rs").read_text()
    check("...a block is entered only with as much of the slice left as it runs, which the cache in front is asked "
          "once, and counted as its records: by the block, which is handed what is left and hands back what is "
          "left then, and has added its records to the state's count and its pairs to theirs in its own words",
          ("    pub(crate) fn find(&self, key: Key, any_tag: bool, mask: usize) -> Option<&Info> {\n"
           in (_CRATE / "src/blocks.rs").read_text(),
           "                Some((info, &Made::Block { entry, records, .. })) if u64::from(records) <= left => {\n"
           in loop,
           "                    let Answer { next: answer, left: after } = unsafe { entry.call(cxp, left, base) };\n"
           in loop
           and "                    left = after;\n" in loop
           and "cx.steps = cx.steps.wrapping_add(u64::from(records))" not in loop
           and "            self.counted(Count::Steps, length);\n            if pairs != 0 {\n"
               "                self.counted(Count::FusedPairs, narrow(pairs));\n            }\n"
               "            self.push(A64::CountImm { op: Sum::Sub, rd: X::LEFT, rn: X::LEFT, imm12: length });\n" in emit,
           "                Some((_, Made::Block { .. })) => {\n" in loop
           and "                    unsafe { kept_for_walk(kept, place.at, SLICE_END) };\n                    left\n"
           in loop), (True, True, True, True))
    # What the loop does after a block it reads off what the block answers and not off the block it entered:
    # a block may have gone on to another by a link, and the one that comes back says which way out it left
    # by (check_blocks_go_to_each_other_by_links_the_two_switches_undo).
    check("...and after it the set its exit named is left for the arrival, or the line is fallen further along: "
          "by the way out the block answered, or by the value a register held",
          ("                    if answer & A_WAY != 0 {\n" in loop
           and "                        let way = unsafe { &*way_of(answer) };\n" in loop
           and "                        cx.names_by_value(target);\n                        cx.cpu.r[15] = target & !1;\n"
           in loop,
           "                        on = if way.falls {\n"
           "                            cx.tally.fell = cx.tally.fell.wrapping_add(1);\n"
           "                            Some(way.after)\n" in loop
           and "    if way.falls && next == way.after.pc {\n" in loop,
           "                            cx.names_if_none_did(way.set);\n" in loop
           and "        cx.names_if_none_did(way.set);\n" in loop), (True, True, True))
    interp = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    check("the interpreter's loop is one source with three entries: a run, an arrival, a line",
          ("    unsafe { walk::<CHECK, WHOLE>(cxp, max_steps, Place::NOWHERE, &mut never) }\n" in interp,
           "    let stop = unsafe { walk::<CHECK, ARRIVAL>(cxp, left, Place::NOWHERE, &mut short) };\n" in interp,
           "    let stop = unsafe { walk::<CHECK, LINE>(cxp, limit, from, &mut short) };\n" in interp,
           interp.count("\n            if PART == LINE {\n"), interp.count("\n    if PART == LINE {\n"),
           interp.count("\n            if PART == ARRIVAL {\n"),
           interp.count("unsafe fn walk<const CHECK: bool, const PART: u8>(")), (True, True, True, 1, 1, 1, 1))
    check("the emitter adds the image's slide wherever a record holds an address of it",
          ("                let taken = self.slid(rec.imm) & !1;\n" in emit,
           "                    return Ok(Some(Exit::To(taken)));\n" in emit,
           "        let known = match (flags.absolute(), from_pc) {\n"
           "            (true, _) => Some(self.slid(rec.imm)),\n" in emit
           and "        let (addr, written_back) = if let Some(address) = known {\n"
               "            self.mov_imm(X::S0, address);\n" in emit,
           "            (Record { imm: self.slid(rec.imm), ..*rec }, None)\n" in emit
           and "            self.mov_imm(X::S0, self.slid(rec.imm));\n" in emit,
           emit.count("self.slid(")), (True, True, True, True, 8))
    check("...hands a destination a register held back whole and marked, for the loop to read the set off; and "
          "where there are two ways out one test chooses between them",
          ("pub const BY_VALUE: u64 = 1 << 32;" in emit,
           "        self.push(A64::mov(X::S0, reg));\n"
           "        if interwork == Interwork::No && told_apart {\n"
           "            self.push(A64::bfi(X::S0, X::ZR, 0, 1));\n        }\n"
           "        self.push(A64::MarkByValue { rd: X::S0 });\n" in emit,
           "                self.push(A64::BranchIfNotZero { rt: X::S2, words: 0 });\n"
           "                leaves[0] = Some(self.way(otherwise, goes_on, own));\n" in emit),
          (True, True, True))
    check("...and never ends a block between a compare and the conditional branch the interpreter answers it with",
          ("            let paired = compared && Predicate::of(&rec) != Predicate::Always && is_branch(&rec);\n" in emit,
           "            if !paired && (!room || unverified(&rec)) {\n" in emit), (True, True))
    mk = (ROOT / "Makefile").read_text()
    check("m32run-jit has an interpreter.o of its own, compiled with IOS32_JIT, in place of m32run's",
          ("JIT_AGAIN = core/src/interpreter.cpp $(HOST_SRC)\n" in mk,
           "JIT_CORE_OBJ = $(filter-out $(BUILD)/core/src/interpreter.o,$(CORE_OBJ))\n"
           "$(BUILD)/m32run-jit: $(JIT_CORE_OBJ) $(HOST_MM_OBJ) $(JIT_OBJ) $(MAC_EXTRA) $(RUST_JIT_LIB) "
           "$(THIRD_PARTY_MACOS)\n" in mk),
          (True, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the JIT runs and what holds it there",
          ("--jit-slices N SEED" in notes, "`ios32_jit_run`" in notes,
           "`arrive`" in notes and "`walk_line`" in notes), (True, True, True))


def _jit_faults(env: dict[str, str] | None = None) -> tuple[int, str]:
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--jit-faults"], capture_output=True, text=True,
                       timeout=900, env=env)
    return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout)


def _fault_tallies(out: str) -> dict:
    """What --jit-faults said of each way it ran its forms: (runs, forms, agree, differ, faults put back from a
    block, faults that were the interpreter's)."""
    return {m[1]: tuple(int(m[i]) for i in range(2, 8)) for m in re.finditer(
        r"(?m)^  jit-faults, ([a-z, ]+): (\d+) runs of (\d+) forms, (\d+) agree, (\d+) differ; (\d+) fault\(s\) put "
        r"back to their record from inside a block, (\d+) taken by the interpreter in a record the emitter "
        r"declines$", out)}


@tier("local")
def check_a_fault_in_a_block_is_the_interpreters() -> None:
    """A guest fault inside a compiled block is put back to the record it was in, and the interpreter takes it.

    A block touches guest memory with no bounds check -- the 4 GiB window is
    the check -- so a guest access of a block can fault, and the guest's
    registers are in the host's when it does. The fault used to land on the
    interpreter's pad with the state as the block had left it: registers
    the block had written and not stored were lost, the count of
    instructions was short by the records the block had run, and a guest
    with a handler of its own for the page was asked about a state that was
    not its own. `--jit-slices` held such a function only up to the fault
    (hundreds of the staged image's functions at one seed), and the live
    three-way count had some that differed.

    Now the emitter writes a line beside each block for each guest access:
    which word it is, how far into the block its record is, which guest
    registers the block had written when the record began, and whether the
    flags were the host's. The fault handler, for a pc inside the code
    buffer, keeps the host's registers; the landing pad hands them to
    `ios32_jit_recover`, which puts the guest's state back as that record
    began with it, counts the records before it, and has the interpreter's
    own loop run the one record -- which faults again, as the interpreter
    faults. So the registers, r15, the pc of the stop, the address, and
    what a guest's handler is told and may change are the interpreter's,
    with none of it written a second time. What it asks of the emitter is
    that a record can be run again from its start after its first run went
    as far as any access of it: a write-back lands after the access, and a
    block load that loads its own base keeps it out of the register until
    the last word is in.

    `m32run-jit IMAGE --jit-faults` is every form of guest access the
    emitter makes, one routine each, in ARM and where there is a 16-bit
    encoding in Thumb: run with the address unmapped (a block move once for
    each of its words being the first over the edge), with the fault
    answered by a handler that moves the base, and with nothing faulting,
    by the interpreter and by the JIT, and everything the two left
    compared. The JIT counts the faults it put back, so a form whose fault
    did not come out of a block is not passed as one that did; the four
    forms the emitter declines are named as the interpreter's. And
    `--guardfault`, a guest's own Mach exception handler answering a fault
    in a page the guest closed, is run by m32run-jit through the JIT and
    prints the lines m32run prints.
    """
    print("\na fault in a block is the interpreter's")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return

    # ---- every form, faulting
    rc, out = _jit_faults()
    t = _fault_tallies(out)
    unmapped, answered, there = (t.get(k, ()) for k in ("unmapped", "answered by a handler", "nothing faults"))
    check("every form of guest access the emitter makes faults alike by the interpreter and by the JIT",
          (rc, unmapped[3:4], len(unmapped) == 6 and unmapped[1] > 80 and unmapped[0] > 140
           and unmapped[2] == unmapped[0]), (0, (0,), True))
    check("...the fault taken inside a block and put back, each time but in the records the emitter declines",
          len(unmapped) == 6 and (unmapped[4] > 130, unmapped[4] + unmapped[5] == unmapped[0], unmapped[5]),
          (True, True, 6))
    check("...and alike where a handler answers it and the access is made again, and where nothing faults",
          (answered[3:4], len(answered) == 6 and answered[2] == answered[0] and answered[4] >= unmapped[4],
           there[3:6]), ((0,), True, (0, 0, 0)))
    forms = re.findall(r"(?m)^  (arm|thumb) +(.*?) +(guest memory fault|[a-z ]+) at (0x[0-9a-f]+), (\d+) "
                       r"instruction\(s\) in; (in a block|the interpreter's record)$", out)
    check("a line a form: each a guest memory fault past the edge of what is mapped, four or three instructions in",
          (len(forms) == unmapped[1] if unmapped else False,
           {f[2] for f in forms}, {f[3][:8] for f in forms}, {(f[0], f[4]) for f in forms}),
          (True, {"guest memory fault"}, {"0xb70100"}, {("arm", "4"), ("thumb", "3")}))
    declined = sorted({f[1] for f in forms if f[5] == "the interpreter's record"})
    check("the forms that are the interpreter's from the start are a block move written back to a register in "
          "its own list, each way",
          declined, ["ldm r5!, {r4, r5, r6}", "stm r5!, {r4, r5, r6}"])
    a64 = (_CRATE / "src/a64.rs").read_text()
    kinds = re.search(r"pub enum Access \{\n((?:    \w+,\n)+)\}", a64)
    made = {f[1].split()[0][:-2] if f[1].split()[0].endswith("ne") else f[1].split()[0]
            for f in forms if f[5] == "in a block"}
    check("...and every kind of access the encoder has is among the forms that fault in a block, with both block "
          "moves, each way they run",
          (kinds is not None and sorted(k.strip(" ,").lower() for k in kinds[1].splitlines()),
           {"ldr", "ldrb", "ldrh", "ldrsb", "ldrsh", "str", "strb", "strh", "ldm", "stm", "push", "pop"} - made,
           {"ldmib", "ldmda", "ldmdb", "stmib", "stmda", "stmdb"} - made),
          (["ldr", "ldrb", "ldrh", "ldrsb", "ldrsh", "str", "strb", "strh"], set(), set()))
    check("...a load of the pc, a load into its own base, a literal's address, one under a condition, and a block "
          "load of its own base, which the block itself wrote",
          [text in {f[1] for f in forms if f[5] == "in a block"} for text in
           ("ldr pc, [r1]", "pop {r4, pc}", "ldr r0, [r0]", "ldr r0, [pc, #0xff8]", "ldrne r0, [r1]",
            "ldmne r1!, {r4, r5, r6}", "ldm r8, {r4, r8, r9}", "ldm r1, {r7, r8, r9}", "ldr r0, [r1] (no compare)")],
          [True] * 9)
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--jit-faults"], capture_output=True, text=True)
    check("m32run --jit-faults says the arm is m32run-jit's",
          (r.returncode, "m32run: --jit-faults is the JIT's, and this binary is built without it: "
           "make build/m32run-jit" in r.stderr), (2, True))

    # ---- a guest's own handler
    def guardfault(binary) -> list[str]:
        r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--classes", "0", "--guardfault"], capture_output=True,
                           text=True, timeout=300)
        lines = re.sub(r"\033\[[0-9;]*m", "", r.stdout).splitlines()
        return lines[lines.index("== a fault in a page the guest closed =="):] if r.returncode == 0 and \
            "== a fault in a page the guest closed ==" in lines else []
    plain, jitted = guardfault(M32RUN), guardfault(M32RUN_JIT)
    last = re.fullmatch(r"  the jit compiled (\d+) instruction\(s\), left (\d+) to the interpreter, and put (\d+) "
                        r"fault\(s\) inside a block back to the record that faulted", jitted[-1] if jitted else "")
    check("a fault a guest's own exception handler answers goes through the JIT as through the interpreter: "
          "m32run-jit --guardfault prints m32run's lines",
          (len(plain) > 20, jitted[:-1] == plain, "  3 fault(s) answered by the guest's handler in all" in plain),
          (True, True, True))
    check("...with the loads and the store that fault compiled, and each fault put back from inside a block",
          last is not None and (int(last[1]) > 10, int(last[3])), (True, 5))

    # ---- as it is written
    interp = read_source("core/src/interpreter.cpp")
    handler = interp[interp.index("void faultHandler(int sig, siginfo_t* info, void* uctx) {"):]
    handler = handler[:handler.index("\n}\n")]
    # The second arm of the two: the first is which faults are a block's at all
    # (check_the_null_page_faults_through_the_jit).
    arm = handler[handler.rindex("#if IOS32_JIT && defined(__aarch64__)\n"):]
    arm = arm[:arm.index("#endif\n")]
    check("the fault handler keeps the host's registers and the flags where the pc is a block's, and jumps to the "
          "pad as for any armed fault",
          ("            if (host_pc - g_jit_code < g_jit_code_size) {\n" in arm,
           "                for (int i = 0; i < 29; ++i) fault.x[i] = uc->uc_mcontext->__ss.__x[i];\n" in arm,
           "                fault.cpsr = uc->uc_mcontext->__ss.__cpsr;\n                g_jit_faulted = 1;\n" in arm,
           handler.count("#if IOS32_JIT"), handler.index("#endif\n", handler.index("g_jit_faulted = 1;"))
           < handler.index("        _longjmp(g_fault_jmp, 1);\n")), (True, True, True, 2, True))
    inner = interp[interp.index("StopReason Interpreter::runInner(uint64_t max_steps) {"):]
    pad = inner[:inner.index("    g_fault_armed = 1;\n")]
    check("the pad has the JIT put the guest's state back and the interpreter run the record, and lands what that "
          "comes to as it lands a fault of the interpreter's own",
          # The record run again under the guest's FPSCR mode, which it puts in itself if it answers under it, and
          # the host's FPCR back after it (ios32/fp_mode.h).
          ("        if (g_jit_faulted) {\n"
           "            // The record is run again, by the interpreter, as the guest's:\n"
           "            // under its mode, which the record puts in if it answers under it.\n"
           "            const uint32_t r = recoverFaultInBlock(g_jits[jit_].jit.load(std::memory_order_relaxed), core());\n"
           "            if (fpMutation() != FpMutation::Pad) fp.host();\n"
           "            if (r == IOS32_JIT_RECOVERED_RAN) return runInner(max_steps);\n" in pad,
           pad.index("recoverFaultInBlock(g_jits[jit_]") < pad.index("        fault_addr_ = g_fault_addr;\n")
           < pad.index("        if (!answerGuardFault()) return StopReason::MemoryFault;\n"),
           "    const uint32_t r = ios32_jit_recover(jit, core, &fault);\n" in interp,
           interp.count("ios32_jit_recover(")), (True, True, True, 1))
    abi_h = (ROOT / "core/include/ios32/rust/jit.h").read_text()
    abi = (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()
    check("ios32_jit_recover is the library's, over the interpreter the fault left",
          ("uint32_t ios32_jit_recover(const Ios32Jit* jit, Ios32Interpreter* cx, const Ios32JitFault* fault);" in abi_h,
           "pub unsafe extern \"C\" fn ios32_jit_recover(\n" in abi,
           "enum { IOS32_JIT_RECOVERED_RAN = 0x200, IOS32_JIT_NOT_RECOVERED = 0x201 };" in abi_h,
           "pub const RECOVERED_RAN: u32 = 0x200;" in abi and "pub const NOT_RECOVERED: u32 = 0x201;" in abi),
          (True, True, True, True))
    emit = (_CRATE / "src/emit.rs").read_text().split("#[cfg(test)]")[0]
    check("the emitter makes a guest access in one place, which writes its line",
          (emit.count("A64::Guest {"), "    fn guest(&mut self, access: Access, rt: X, addr: X) {\n" in emit,
           "        self.accesses.push(AccessLine { word, bytes, written, before, flags });\n"
           "        self.push(A64::Guest { access, rt, addr });\n" in emit,
           emit.count("self.guest(access, rt, addr);"), emit.count("self.guest(access, rt, X::S0);")),
          (1, True, True, 1, 1))
    check("...a refused record leaves none, and the lines move with the words that go in front of the body",
          ("                    self.accesses.truncate(accesses);\n" in emit,
           "            line.word = line.word.saturating_add(moved);\n" in emit), (True, True))
    check("...a write-back is after its access, and a block load keeps its own base until the last word is in",
          (emit.index("        self.guest(access, rt, addr);\n") < emit.index("        if let Some(value) = written_back {\n"),
           "                _ if load && r == rec.rn && Some(r) != last => {\n"
           "                    held_base = Some(r);\n                    X::S1\n" in emit,
           "        if let Some(r) = held_base {\n            let base = self.write(r)?;\n"
           "            self.push(A64::mov(base, X::S1));\n" in emit), (True, True, True))
    loop = (_CRATE / "src/run.rs").read_text().split("#[cfg(test)]")[0]
    check("the JIT puts back the registers a line says were written -- every one, out of its home -- the flags "
          "and the pc, counts the records before, and has the interpreter's own walk run the one record",
          ("    pub unsafe fn recover(&self, cxp: *mut Interpreter, frame: &Frame) -> Recovered {\n" in loop,
           "        for guest in Guest::all().filter(|guest| line.written & (1u16 << guest.number()) != 0) {\n" in loop
           and "                written: cache::ALL,\n" in (_CRATE / "src/emit.rs").read_text(),
           "        cx.steps = cx.steps.wrapping_add(u64::from(line.before));\n" in loop,
           loop.count("walk_line::<false>(cxp, record, 1)"),
           "    pub(crate) fn faulted(&self, host_pc: usize) -> Option<Faulted> {\n"
           in (_CRATE / "src/blocks.rs").read_text()), (True, True, True, 1, True))
    tests = (_CRATE / "src/tests.rs").read_text() + (_CRATE / "src/run.rs").read_text()
    check("the crate's own tests say so of the lines, the order and the putting back",
          [name for name in ("every_guest_access_has_a_line_with_what_its_record_began_with",
                             "a_write_back_lands_after_the_access_it_goes_with",
                             "a_block_load_of_its_own_base_keeps_the_base_until_the_last_word_is_in",
                             "a_refused_record_leaves_no_line",
                             "a_fault_in_a_block_is_put_back_to_the_start_of_its_record_and_the_interpreter_runs_"
                             "the_record")
           if f"fn {name}()" not in tests], [])
    slices = (ROOT / "core/host/m32run/probe_jitslices.cpp").read_text()
    check("--jit-slices compares a slice that ends in a fault as any other, with the fault's address",
          ("if (stop == StopReason::MemoryFault) return h;" in slices,
           "        h = frozen::fnvOf(h, fault_addr);\n" in slices,
           "        left.fault_addr = r == StopReason::MemoryFault ? probe.faultAddr() : 0;\n" in slices),
          (False, True, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say what is made of a fault in a block and what holds it",
          ("`ios32_jit_recover`" in notes, "--jit-faults" in notes, "`AccessLine`" in notes), (True, True, True))
    check("...and the debugging note has the probe",
          "--jit-faults" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("local")
def check_the_null_page_faults_through_the_jit() -> None:
    """A load from the null page is the fault a device takes, in a compiled block as in the interpreter.

    A device never maps the null page, and a load from it faults at the load
    (setNullPageFaults, on for every guest: it was only a guest whose runtime
    installs handlers for SIGSEGV and SIGQUIT, which makes its
    null-reference exception of the fault). The host can read that page
    wherever the image's first segment shares a host page with it, so the
    interpreter asks before every load, of the lowest address it reads
    (transfer.rs, null_page_fault). A compiled load asked nothing, and the
    JIT declined every slice for as long as the switch was on: such a guest
    -- every Mono one -- ran interpreted whatever the engine.

    Now a block made while the switch is on has a guard in front of every
    load it takes -- of one register or two, a block load, VLDR, VLDM, VLD1,
    VLD2, TBB, TBH: `lsr w4, <address>, #12 ; cbz w4, <a word behind the
    return>`, which touch no flag, and behind the return `ldrb w4, [x4]`,
    a load from the host's own address nought with a line of its own that
    says what the load's line says. The guard so leaves by a fault, which
    is landed and put back like any fault in a block
    (check_a_fault_in_a_block_is_the_interpreters), and the interpreter
    runs the load and gives the fault its own way: the address, r15, the
    stop's pc, and what the guest's handler is told. The handler knows the
    word by its pc being a block's and its address the host's nought. A
    block made with the switch off has no guard, so the JIT's loop asks on
    its way to every block whether the switch is as it was when its blocks
    were made, and drops them all when it is not: each record is asked
    about again and compiled the other way.

    `m32run-jit IMAGE --jit-faults` runs its forms two ways more, with the
    address in the null page -- mapped and readable for the run -- and the
    switch on: nobody answering, and a handler; and one load under one JIT
    with the switch thrown four times. `--jit-slices`, with the switch on as
    a process has it, holds the profile's functions the same way.
    """
    print("\nthe null page faults through the JIT")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return

    rc, out = _jit_faults()
    t = _fault_tallies(out)
    asked, answered = (t.get(k, ()) for k in ("the null page, its fault asked for",
                                              "the null page, answered by a handler"))
    forms = re.search(r"(?m)^    (\d+) of the forms are a load, which is what the fault is of; the handler's answer "
                      r"let (\d+) of the runs return$", out)
    loads = int(forms[1]) if forms else -1
    check("the null page is readable for the run, so that what a load there finds is the switch's to say",
          re.findall(r"(?m)^  the guest's null page: (.*)$", out),
          ["mapped for the run, readable"])
    check("every form with its address in the null page and the switch on is alike by the interpreter and by the "
          "JIT, each load a fault at that address",
          (rc, len(asked) == 6 and (asked[0] > 80, asked[2] == asked[0], asked[3]), loads > 30),
          (0, (True, True, 0), True))
    check("...the fault of each load the emitter takes left its block by the guard and was put back -- a load of "
          "two registers, a block load and the floating point's and NEON's among them, each of its lowest address "
          "-- and the loads the emitter declines are the interpreter's own records'",
          len(asked) == 6 and (asked[4] + asked[5] == loads, asked[5], loads), (True, 1, 87))
    check("...and alike where the guest's handler answers it: the handler moves the base and every run returns",
          (len(answered) == 6 and (answered[2] == answered[0], answered[3], answered[4] + answered[5] == loads),
           forms is not None and int(forms[2]) == (answered[0] if answered else -1)), ((True, 0, True), True))
    thrown = re.search(r"(?m)^  jit-faults, the switch thrown under one JIT: 4 runs of one load, off and on by "
                       r"turns, (\d+) agree; (\d+) fault; blocks made by the end of each: (.*)$", out)
    check("one JIT with the switch thrown and thrown back: the same load reads the page, faults, reads it, faults "
          "-- and its block is made again each time, with the guard and without",
          thrown is not None and (thrown[1], thrown[2], thrown[3]), ("4", "2", "1, 2, 3, 4"))

    # ---- an image's functions, with the switch on for the process
    def slices(*args: str) -> dict:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--jit-slices", *args],
                           capture_output=True, text=True, timeout=1800,
                           env={k: v for k, v in os.environ.items() if k != "IOS32_NULL_PAGE_FAULTS"})
        return _slice_tallies(re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)) if r.returncode == 0 else {}
    for n, seed in (("7", "0"), ("7", "1")) if _mix() else ():
        said = slices(n, seed, "mix")
        check(f"--jit-slices {n} {seed} of the profile with the null page's switch on, as a process has it: the "
              f"JIT takes the slices it used to decline, and nothing differs",
              (sorted(said), [v[3] for v in said.values()], all(v[1] + v[4] == v[0] for v in said.values())),
              (["all", "served"], [0, 0], True))

    # ---- as it is written
    emit = (_CRATE / "src/emit.rs").read_text().split("#[cfg(test)]")[0]
    a64 = (_CRATE / "src/a64.rs").read_text()
    check("the guard is two words in front of every load the emitter takes, of its lowest address, which touch no "
          "flag, and a word behind the block's ways out with the load's own line",
          ("        self.push(A64::lsr(X::S2, addr, NULL_PAGE.trailing_zeros() as u8));\n"
           "        self.guards.push((self.body.len(), self.began));\n" in emit,
           "        if access.is_load() {\n            self.null_page_guard(addr, known);\n        }\n"
           "        self.guest(access, rt, addr);\n" in emit,
           emit.count("self.null_page_guard("), "pub const NULL_PAGE: u32 = 0x1000;" in emit,
           emit.index("            Exit::To(next) => leaves[0] = Some(self.way(next, goes_on, own)),\n")
           < emit.index("            self.push(A64::HostNull { rt: X::S2 });\n"),
           "            A64::BranchIfZero { rt, words } => 0x3400_0000 | ((words & 0x7_FFFF) << 5) | d(rt),\n" in a64,
           "            A64::HostNull { rt } => 0x3940_0000 | n(rt) | d(rt),\n" in a64),
          (True, True, 8, True, True, True, True))
    check("...only in a block made with the switch on, and a refused record leaves none",
          ("        if !self.null_page || known.is_some_and(|address| address >= NULL_PAGE) {\n            return;\n"
           in emit, "                    self.guards.truncate(guards);\n" in emit,
           "            null_page: false,\n" in emit), (True, True, True))
    transfer = read_source("rust/crates/ios32-interpreter/src/transfer.rs")
    interp = {name: (_CRATE.parent / "ios32-interpreter/src" / name).read_text()
              for name in ("execute.rs", "branch.rs", "vfp.rs", "neon.rs")}
    # The places that ask: a load of the ten, a word's load in the form decoded first (docs/architecture.md, "An
    # arm's commonest form first"), which is answered before the ten's addressing is read, and through
    # `null_page` every other load: LDM and LDREX here, LDREXD, TBB and TBH, VLDR and VLDM, and NEON's four (whole
    # registers, a lane, one element to every lane, and structures).
    check("...the interpreter's own bound, and every place that asks: a load of the ten, a word's load decoded "
          "first, and every other form of load",
          ("    addr < 0x1000 && unsafe { cx.null_page_faults.read_volatile() } != 0\n" in transfer,
           transfer.count("null_page_fault(cx, addr)"),
           "    let addr = cx.cpu.reg(rn).wrapping_add(offset);\n    if null_page_fault(cx, addr) {\n" in transfer,
           transfer.count("null_page(cx, addr)?;"),
           [interp[name].count("null_page(cx, ") for name in ("execute.rs", "branch.rs", "vfp.rs", "neon.rs")]),
          (True, 3, True, 2, [1, 1, 2, 4]))
    loop = (_CRATE / "src/run.rs").read_text().split("#[cfg(test)]")[0]
    blocks = (_CRATE / "src/blocks.rs").read_text()
    check("the loop asks on its way to every block whether the switch is as its blocks were made with, and drops "
          "what it has when it is not, under the JIT's lock; the links between the blocks dropped are undone, and "
          "none is made from one or to one again",
          ("            let asked = unsafe { null_page_asked(null_page) };\n"
           "            if asked != self.guarded.load(Ordering::Relaxed) {\n"
           "                self.regard_null_page(asked);\n            }\n" in loop,
           loop.index("self.regard_null_page(asked);") < loop.index("let found = match self.blocks.find("),
           "        self.blocks.forget(ledger, self.mutated(Mutation::CacheKept));\n        emitter.guard_null_page(on);\n"
           "        self.guarded.store(on, Ordering::Release);\n" in loop,
           "    pub(crate) fn forget(&self, ledger: &mut Ledger, cache_kept: bool) {\n        ledger.by_key.clear();\n"
           "        if !cache_kept {\n            self.made.show_nothing();\n" in blocks,
           "        if !self.mutated(Mutation::LinkKept) {\n"
           "            ledger.undo_links(|at, word| host.patch(at, word));\n"
           "            ledger.turn_each(false, |at, word| host.patch(at, word));\n" in loop
           and loop.index("        if !self.mutated(Mutation::LinkKept) {\n")
           < loop.index("        self.blocks.forget(ledger, self.mutated(Mutation::CacheKept));\n"),
           "            if let Some(tail) = info.tail() {\n                tail.forgotten();\n" in blocks),
          (True, True, True, True, True, True))
    check("...and what was installed stays in the ledger by where its words are: a thread in a dropped block runs "
          "it out, and its fault is put back",
          "installed.clear()" in blocks or "lines.clear()" in blocks, False)
    interp = read_source("core/src/interpreter.cpp")
    handler = interp[interp.index("void faultHandler(int sig, siginfo_t* info, void* uctx) {"):]
    handler = handler[:handler.index("\n}\n")]
    check("the fault handler takes a fault at the host's address nought for a block's where its pc is in the code "
          "buffer and a pad is armed, and for nothing else; a build without the JIT has the test it had",
          ("    const bool guard =\n        g_fault_armed && addr == nullptr &&\n" in handler,
           "                g_jit_code < g_jit_code_size;\n"
           "    if (guard || (g_fault_armed && g_guest_base && addr >= g_guest_base &&\n" in handler,
           "#else\n    if (g_fault_armed && g_guest_base && addr >= g_guest_base &&\n"
           "        addr < g_guest_base + GuestMemory::kAddressSpace) {\n#endif\n" in handler,
           "        g_fault_addr = guard ? 0 : static_cast<uint32_t>(addr - g_guest_base);\n#else\n"
           "        g_fault_addr = static_cast<uint32_t>(addr - g_guest_base);\n#endif\n" in handler),
          (True, True, True, True))
    tests = (_CRATE / "src/tests.rs").read_text() + (_CRATE / "src/run.rs").read_text() \
        + (_CRATE / "src/shelf.rs").read_text()
    check("the crate's own tests say so of the guard's words and lines and of the table dropped",
          [name for name in ("every_load_is_guarded_where_the_null_page_faults_and_no_store_is",
                             "every_form_of_load_a_block_takes_has_one_guard_and_a_store_of_it_none",
                             "a_guarded_load_of_the_pc_and_one_under_a_condition_keep_their_ways_out",
                             "a_refused_record_leaves_no_guard",
                             "what_was_compiled_is_dropped_and_made_again_when_the_null_page_switch_changes")
           if f"fn {name}()" not in tests] + ['"cbz w4, .+36"' in tests, '"ldrb w4, [x4]"' in tests,
                                              "shelf.show_nothing();" in tests], [True, True, True])
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say how a compiled load gives the null page's fault, and what the guard costs",
          ("`cbz`" in notes, "null-page guard" in notes, "`a_guard_costs`" in notes), (True, True, True))


@tier("anywhere")
def check_a_memory_watch_armed_inside_a_slice_ends_the_blocks() -> None:
    """A memory watch armed in the middle of a slice is told of the stores after it, through the JIT too.

    The interpreter's plain loop compiles no report of a store, so it asks
    at every store whether a watch has been armed since the slice began, and
    hands the record to the loop that reports if one has. A compiled block
    asks nothing: a watch armed part of the way through a slice, by
    something an arrival ran, saw none of the stores of the blocks that ran
    after it in that slice. The slice after it is the facilities' loop
    either way (Interpreter::runInner).

    The JIT's loop asked where the interpreter's cannot have missed it:
    after an arrival that charged the slice anything, which is an arrival
    that ran something of the host's -- an import answered in the loop, a
    stand-in. That was all there was to ask while a JIT was one thread's.
    A session's JIT is run by every thread of the session, and a watch is
    the process's: another thread may arm one while this one is in a block,
    with no arrival of this slice having run anything. So the loop asks on
    its way to every block, and where a watch is armed by then, what is left
    of the slice is the interpreter's own loop, with no block entered: the
    stores of the block that was running when it was armed are the last
    that go untold. Nothing in the harness arms a watch from inside a slice,
    so what holds it is the crate's tests, over the interpreter's real loop:
    an import that arms one, and a block during which one is armed with no
    import near, and each time the store after it handed to the host.
    """
    print("\na memory watch armed inside a slice ends the blocks")
    loop = (_CRATE / "src/run.rs").read_text()
    code, tests = loop.split("#[cfg(test)]")
    check("the JIT's loop asks on its way to every block, whatever the arrival charged, and hands the rest to the "
          "interpreter",
          ("            if unsafe { watch_armed(watch) } {\n"
           "                let Place { at, index, pc } = place;\n" in code,
           "                    self.interpreted_from(cxp, at, index, pc, left, arrived)\n" in code,
           "        let watch = unsafe { (*cxp).mwatch_hi };\n" in code
           and "    unsafe { watch.read_volatile() != 0 }\n" in code,
           code.count("watch_armed(watch)"), "charged != 0" in code,
           code.index("            if unsafe { watch_armed(watch) } {\n")
           < code.index("            let found = match self.blocks.find(key, any_tag, Self::MASK) {\n")),
          (True, True, True, 1, False, True))
    rest = code[code.index("    unsafe fn interpreted_from(\n"):]
    rest = rest[:rest.index("\n    }\n")]
    check("...which walks the line from the record the pc is on and then runs as a run does, to the "
          "slice's end",
          ("walk_line::<false>(cxp, place, left)" in rest,
           "run_loop::<false>(cxp, left.saturating_sub(charged))" in rest, "entry.call(" in rest),
          (True, True, False))
    check("the crate's test arms a watch from an import inside a slice and sees the store after it handed over",
          ("    fn a_memory_watch_armed_by_an_arrival_has_the_rest_of_the_slice_interpreted() {\n" in tests,
           "                (*cx).mwatch_hi.cast_mut().write(u32::MAX);\n" in tests,
           "        for (arms, entries, interpreted, told) in [(0u32, 1u64, 0u64, vec![]), (1, 0, 4, vec![BASE + 4])] {\n"
           in tests), (True, True, True))
    check("...and another has one armed while a block runs, as another thread arms one, with no import and no "
          "stand-in near: the next block is not entered, and the store is handed over",
          ("    fn a_memory_watch_armed_while_a_block_runs_is_seen_before_the_next_block_is_entered() {\n" in tests,
           "    unsafe extern \"C\" fn armed_meanwhile(state: *mut Interpreter, left: u64, _base: *mut u8) -> Answer {\n"
           in tests,
           "        InterpreterHost { arrive: no_arrival, host_op: handed, unverified: verify, stored };\n" in tests,
           "        for (arms, entries, interpreted, told) in [(0u32, 2u64, 0u64, vec![]), (1, 1, 4, vec![BASE + 8])] {\n"
           in tests), (True, True, True, True))
    transfer = (ROOT / "rust/crates/ios32-interpreter/src/transfer.rs").read_text()
    check("...by the question the interpreter's own stores ask",
          "    CHECK || unsafe { cx.mwatch_hi.read_volatile() == 0 }\n" in transfer, True)


def _bench_jit(function: str, **env: str) -> tuple[int, str]:
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench-jit", function], capture_output=True,
                       text=True, timeout=600, env={**os.environ, **env})
    return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)


@tier("local")
def check_the_code_buffer_is_backed_two_ways() -> None:
    """The JIT's code is in a MAP_JIT region under the thread's toggle, or in two views of the same pages.

    The code buffer was one MAP_JIT region, opened for writing a thread at a
    time by pthread_jit_write_protect_np. Both iOS SDKs declare that call
    unavailable -- the simulator's too -- so the buffer could be no build's
    but the Mac's; its fallback, plain memory flipped whole to read-write
    around each block, took the code away from any other thread running it;
    and a mapping that came back from mmap with MAP_JIT was believed to be
    a JIT region without being asked about.

    There are two ways now and a process uses one (core/src/jit_host.cpp).
    The toggle is as it was, macOS only, with the region read back
    (vm_region_recurse_64: a JIT entry, readable, writable and executable).
    Two views is an anonymous mapping mapped a second time by vm_remap --
    of mach/vm_map.h, which both iOS SDKs have, where mach_vm.h's says
    "unsupported" -- with the first made read-execute and the second left
    read-write: written through one, run through the other, both
    protections read back, and a word written through the one read through
    the other before either is believed. macOS takes the toggle unless
    IOS32_JIT_CODE_MEMORY says two-views, so that what is checked of the JIT
    is checked on both; the simulator and a device have only the second.

    128 MB are reserved and filled as blocks come. Full, install answers
    null, the JIT interprets what has no block yet, and one line says so;
    IOS32_JIT_CODE_MEMORY_BYTES makes the buffer small enough to fill.
    """
    print("\nthe code buffer is backed two ways")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    said = {"toggle": "MAP_JIT rwx, written under the thread's toggle",
            "two-views": "two views of the same pages, r-x to run and rw- to write"}

    def compiled(out: str):
        m = re.search(r"compiled (\d+) blocks, .*\n    (\d+) block entries a call, (\d+) instructions interpreted", out)
        return tuple(int(m[i]) for i in (1, 2, 3)) if m else None
    # The image's functions it runs, and what they come to, are the overlay's (tools/fixtures.py's values()).
    known = fixture_values("check_the_code_buffer_is_backed_two_ways")
    fn = known and _functions("dct", "doubles")
    if fn:
        rc, out = _bench_jit(f"{fn['dct']}:200", IOS32_JIT_CODE_MEMORY="")
        check("with nothing asked the Mac takes the toggle", (rc, f"  jit code buffer: {said['toggle']}\n" in out), (0, True))
        for backend, text in said.items():
            rc, out = _bench_jit(f"{fn['dct']}:200", IOS32_JIT_CODE_MEMORY=backend)
            check(f"IOS32_JIT_CODE_MEMORY={backend}: the harness says which, and the function runs compiled and equal",
                  (rc, f"  jit code buffer: {text}\n" in out, "differential: interpreter == JIT" in out,
                   (compiled(out) or (0, 0, 1))[2]), (0, True, True, 0))
            rc, out = _bench_jit(f"{fn['doubles']}:20", IOS32_JIT_CODE_MEMORY=backend, IOS32_JIT_CODE_MEMORY_BYTES="2048")
            full = re.findall(r"(?m)^ios32: the JIT's code buffer is full at (\d+) of 2048 bytes: what has no block yet is "
                              r"interpreted$", out)
            c = compiled(out) or (0, 0, 0)
            # It says so the first time a block does not fit, which is a long one, early; the blocks that fit
            # after it fill what is left, to within a block's length of the end.
            words = re.search(r"compiled \d+ blocks, \d+ guest instructions -> (\d+) host ", out)
            check("...and with room for 2,048 bytes of blocks it fills, says so once, and what has no block is "
                  "interpreted, to the same answer",
                  (rc, len(full), bool(full) and 0 < int(full[0]) <= 2048 and words is not None
                   and 1500 < 4 * int(words[1]) <= 2048, "differential: interpreter == JIT" in out,
                   0 < c[0] < known["blocks_under"] and c[2] > known["interpreted_over"]),
                  (0, 1, True, True, True))
        rc, out = _bench_jit(f"{fn['dct']}:200", IOS32_JIT_CODE_MEMORY="rwx")
        check("a name that is neither is no backend: no JIT, said, and the interpreter runs the slices",
              (rc, "  jit code buffer: unavailable: IOS32_JIT_CODE_MEMORY is neither two-views nor toggle nor "
                   "prepared\n" in out,
               compiled(out)), (0, True, (0, 0, 0)))

    # ---- the JIT's own differentials through the two views
    two = {**os.environ, "IOS32_JIT_CODE_MEMORY": "two-views"}
    rc, out = _jit_faults(env=two)
    t = _fault_tallies(out)
    check("through the two views every form of guest access faults as the interpreter's, out of a block",
          (rc, "  jit code buffer: " + said["two-views"] + "\n" in out,
           [v[3] for v in t.values()], t.get("unmapped", (0,) * 6)[4] > 130), (0, True, [0] * 5, True))
    if known and _mix():
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--jit-slices", "131072", "1"],
                           capture_output=True, text=True, timeout=1800, env=two)
        every = _slice_tallies(re.sub(r"\033\[[0-9;]*m", "", r.stdout)).get("all", ())
        check("...and no function of the image differs from the interpreter in slices as a thread's are, the ones "
              "that fault among them",
              (r.returncode, every[3:4], len(every) == 5 and every[1] > known["every_over"][0]
               and every[2] > known["every_over"][1]), (0, (0,), True))
    from tools import frozen
    part = frozen.PARTS["jit"]
    held = []
    for run in part.runs:
        if run.inputs and not (frozen.RECORDED_IMAGE.exists() and part.record(run).exists()):
            continue
        r = subprocess.run(run.argv(str(part.record(run)), frozen.RECORDED_IMAGE), capture_output=True, text=True,
                           timeout=900, env=two)
        held.append(r.returncode)
    check("...and the record of the JIT's words and runs holds through them as through the toggle",
          (len(held) >= 3, set(held)), (True, {0}))

    # ---- as it is written
    host_cpp = (ROOT / "core/src/jit_host.cpp").read_text()
    code = re.sub(r"//[^\n]*", "", host_cpp)
    views = host_cpp[host_cpp.index("bool JitCode::mapTwoViews(const Debugger* debugger) {"):
                     host_cpp.index("JitCode::JitCode(const Plan& plan) {")]
    check("two views: read-write, mapped again by vm_remap, the first made read-execute, and never all three",
          (views.index("mmap(nullptr, size_, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)")
           < views.index("        return vm_remap(mach_task_self(), &second, size_, 0, VM_FLAGS_ANYWHERE, mach_task_self(),\n")
           < views.index("    const bool views_first = !debugger || viewsFirst();\n"
                         "    if (views_first && !view_again()) {\n")
           < views.index("    if (mprotect(first, size_, PROT_READ | PROT_EXEC) != 0)\n"),
           "PROT_WRITE | PROT_EXEC" in views, "mach_vm" in code, "#include <mach/vm_map.h>\n" in host_cpp),
          (True, False, False, True))
    check("...both protections read back, and a word written through the one read through the other",
          ("    if (!granted(first, &run_prot, &jit) || (run_prot & all) != (VM_PROT_READ | VM_PROT_EXECUTE))\n" in views,
           "        (write_prot & all) != (VM_PROT_READ | VM_PROT_WRITE))\n" in views,
           "    *through = 0x600DF00Du;\n    if (*seen != 0x600DF00Du) return give_up(" in views,
           "    if (vm_region_recurse_64(mach_task_self(), &a, &size, &depth,\n" in host_cpp), (True, True, True, True))
    toggled = host_cpp[host_cpp.index("bool JitCode::mapToggled() {"):host_cpp.index("// The same pages twice.")]
    check("the toggle: a MAP_JIT mapping is read back, and is the buffer only if it is a JIT region with all three",
          ("#if defined(__aarch64__) && defined(__APPLE__) && TARGET_OS_OSX\n" in toggled,
           "    if (!granted(p, &prot, &jit) || !jit || (prot & all) != all) {\n        munmap(p, size_);\n" in toggled,
           "    *jit = (info.flags & VM_REGION_FLAG_JIT_ENABLED) != 0;\n" in host_cpp), (True, True, True))
    check("...and the call both iOS SDKs leave out is made only where the file is compiled for macOS: around the "
          "copy of a block, and around the one word of a link",
          (code.count("pthread_jit_write_protect_np("),
           "#if TARGET_OS_OSX\n    if (toggled_) {\n        pthread_jit_write_protect_np(0);\n"
           "        memcpy(dst, words, bytes);\n        pthread_jit_write_protect_np(1);\n    } else\n#endif\n"
           in host_cpp,
           "#if TARGET_OS_OSX\n    if (toggled_) {\n        pthread_jit_write_protect_np(0);\n"
           "        __atomic_store_n(dst, word, __ATOMIC_RELAXED);\n        pthread_jit_write_protect_np(1);\n"
           "    } else\n#endif\n" in host_cpp), (4, True, True))
    made = host_cpp[host_cpp.index("JitCode::JitCode(const Plan& plan) {"):
                    host_cpp.index("JitCode& JitCode::ofProcess(const Plan& plan) {")]
    check("which one is asked once a process, and with nothing asked -- by the variable or by whoever maps the "
          "buffer -- the toggle comes first",
          ("    static const Asked a = [] {\n        const char* v = getenv(\"IOS32_JIT_CODE_MEMORY\");\n" in host_cpp,
           "        case Backing::AsAsked:\n" in made
           and "            mapped = mapToggled() || mapTwoViews(nullptr);\n" in made,
           "    static constexpr size_t kReserved = size_t(128) << 20;\n"
           in (ROOT / "core/include/ios32/jit_host.h").read_text()), (True, True, True))
    sdks = {}
    for sdk, target in (("iphonesimulator", "arm64-apple-ios16.0-simulator"), ("iphoneos", "arm64-apple-ios16.0")):
        if subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"], capture_output=True).returncode != 0:
            continue
        r = subprocess.run(["xcrun", "--sdk", sdk, "clang++", "-std=c++17", "-fsyntax-only", "-Wall", "-Wextra",
                            "-Werror", "-target", target, "-DIOS32_JIT=1", "-Icore/include",
                            "core/src/jit_host.cpp"],
                           cwd=ROOT, capture_output=True, text=True)
        sdks[sdk] = (r.returncode, r.stderr)
    check("the file is one both iOS SDKs compile, with the macro that has anything of it compiled, where an SDK is "
          "installed: nothing in it is macOS's alone but what TARGET_OS_OSX keeps",
          sdks, {sdk: (0, "") for sdk in sdks})
    probe = (ROOT / "core/host/jit_probe.c").read_text()
    check("the app's probe says of the MAP_JIT region it asks about what it does with it: it is given back",
          ("It is asked about and given back." in " ".join(probe.split()), "the region is kept" in probe,
           "        // Real or ordinary memory wearing the flag's name, it goes back.\n"
           "        munmap(j, pg * 4);\n" in probe), (True, False, True))
    debugging = (ROOT / "docs/debugging.md").read_text()
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes name the two ways and the two variables",
          ("IOS32_JIT_CODE_MEMORY=two-views" in debugging, "IOS32_JIT_CODE_MEMORY_BYTES" in debugging,
           "`vm_remap`" in notes and "IOS32_JIT_CODE_MEMORY" in notes), (True, True, True))


def _jit_threads(*args: str, env: dict[str, str] | None = None) -> tuple[int, str]:
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--lib", str(shipped_libxml2()), "--classes", "0",
                        *_mix(), "--jit-threads", *args],
                       capture_output=True, text=True, env={**os.environ, **(env or {})})
    return r.returncode, r.stdout


def _thread_tallies(out: str) -> dict:
    """What `--jit-threads` said of each of its two rounds: the functions, and what the JIT they shared made."""
    said = {}
    for m in re.finditer(r"(?m)^  jit-threads: (\d+) threads (in turn|at once), (\d+) functions each in slices of "
                         r"1 to \d+ instructions, seed \d+: (\d+) agree, (\d+) of them to a fault and in it, "
                         r"(\d+) differ, (\d+) not reproducible\n    (\d+) slices compared over (\d+) instructions\n"
                         r"    the JIT they shared: (\d+) blocks of (\d+) records in (\d+) words \((\d+) bytes of "
                         r"code\), entered (\d+) times for (\d+) instructions, (\d+) instructions interpreted, "
                         r"(\d+) faults put back from inside a block$", out):
        said[m[2]] = tuple(int(m[i]) for i in (1, *range(3, 18)))
    return said


@tier("local")
def check_a_session_with_several_stand_ins_runs_in_its_jit() -> None:
    """Any number of stand-ins is the Rust loop's to be told of, and so the JIT's; and a JIT says what it ran.

    A session run on a phone with the setting at JIT, of an image with two
    stand-ins, said `engine: the JIT` at the launch and `it compiled 0 blocks
    of 0 guest instructions` at the end. The Rust loop was told
    of one address whose arrival is the host's (`host_pc`), and an
    interpreter with two was told of none: its arrivals were not plain, so
    every one of them went through the C++ loop's whole arrival, and
    Interpreter::runRust handed no slice of it to the JIT. Nothing said so.

    The loop is told of all of them: the interpreter's table, in the order
    of its addresses, and one word that is the table's span, asked with one
    load and one compare before the table is read. `plain` no longer has
    the number of stand-ins in it. `m32run-jit IMAGE --classes 0
    --jit-standins` runs interpreters with one, two and three stand-ins that
    are not neighbours through the interpreter and through a JIT.

    And nothing is silent. A slice of an interpreter that has a JIT and is
    not the JIT's is counted by why, and the line a session's JIT ends with
    says the counts; it says too how many guest instructions its slices ran
    inside blocks and how many the interpreter walked for it, which is what
    tells a session whose blocks run the guest from one whose guest is
    floating point the emitter takes no form of.
    """
    print("\na session with several stand-ins runs in its JIT")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    # The function of the image's between the stand-ins is the overlay's mix's compute-only one.
    if mix_args() is None:
        return
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--jit-standins"],
                       capture_output=True, text=True)
    said = re.findall(r"(?m)^  (.+): (yes|.*NO.*)$", r.stdout)
    check("--jit-standins: with one stand-in, two and three, each of three calls and a branch that is no call is "
          "answered by the stand-in, by the interpreter and by the JIT alike; a function between two stand-ins runs "
          "as with one; a call that arrives on a record of the cached table is the host's where the function has "
          "a stand-in; a function fallen into runs its own body",
          (r.returncode, len(said), [what for what, answer in said if answer != "yes"],
           "jit-standins: \033[32mall as said\033[0m" in r.stdout), (0, 31, [], True))
    two = re.search(r"(?m)^  two interpreters of one JIT, the second with a stand-in at a block that goes round: the "
                    r"first took (\d+) turns inside it and returned (\d+) after (\d+) instructions; the second then "
                    r"took (\d+), (\d+) calls answered by its stand-in by the interpreter and (\d+) by the JIT; the "
                    r"first after it took (\d+), in (\d+) blocks of which (\d+) go round$", r.stdout)
    check("...and two interpreters of one JIT whose tables differ: a block that goes round for the one with no "
          "stand-in at its first record does not for the one that has, which is answered by its stand-in at the "
          "second turn as the interpreter answers it, and goes round for neither from then on",
          two is not None and [int(n) for n in two.groups()], [4, 5, 51, 0, 1, 1, 0, 8, 1])
    by = re.search(r"(?m)^  two interpreters of one JIT, the second with a stand-in at a function called 5 times "
                   r"through a register: of the first one's calls and returns (\d+) were answered by the JIT's table "
                   r"of arrivals, (\d+) of them to the block that left, which went on into the block it found, and "
                   r"an answer was put there (\d+) times; the second had (\d+) calls answered by its stand-in by "
                   r"the interpreter and (\d+) by the JIT$", r.stdout)
    check("...and a function they call through a register: the JIT's table of arrivals answers the first one's "
          "calls and returns once the two blocks are made -- six of the ten, each to the block that left -- and "
          "none of the second's, which has a stand-in at the function: all five of its calls are the host's",
          by is not None and [int(n) for n in by.groups()], [6, 6, 2, 5, 5])
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--mutate", "probe-standin", "--jit-standins"],
                       capture_output=True, text=True, timeout=600)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    check("--mutate probe-standin: the table's answers left where an interpreter with a stand-in comes, its calls "
          "through a register are answered with the function's own block: none of the five by the stand-in",
          (r.returncode, "the JIT is told to commit probe-standin" in out,
           re.findall(r"the second had (\d+) calls answered by its stand-in by the interpreter and (\d+) by the JIT",
                      out),
           [what for what, answer in re.findall(r"(?m)^  (two tables: .+): (yes|NO)$", out) if answer != "yes"]),
          (1, True, [("5", "0")],
           ["two tables: with a stand-in there every call is answered by the stand-in, by the interpreter and by "
            "the JIT whose table had answered the first one's"]))
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--mutate", "turn-standin", "--jit-standins"],
                       capture_output=True, text=True, timeout=600)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    check("--mutate turn-standin: whether a block goes round asked of the one interpreter it was made for, the "
          "second goes round past its stand-in: five turns of its own body where the interpreter's second is the "
          "stand-in's",
          (r.returncode, "the JIT is told to commit turn-standin" in out,
           re.findall(r"the second then took (\d+), (\d+) calls answered by its stand-in by the interpreter and "
                      r"(\d+) by the JIT", out),
           [what for what, answer in re.findall(r"(?m)^  (two tables: .+): (yes|NO)$", out) if answer != "yes"]),
          (1, True, [("4", "1", "0")],
           ["two tables: with a stand-in there the body runs once and the second turn is answered by the stand-in, "
            "by the interpreter and by the JIT the first made the block in",
            "two tables: ...and the first runs its body five times after it as before, by an arrival a turn"]))
    ran = re.findall(r"(?m)^  (one|two|three) stand-ins?: the interpreter returned after (\d+) instructions, (\d+) calls "
                     r"answered by the stand-in; the JIT returned after (\d+), (\d+) answered, in (\d+) blocks of (\d+) "
                     r"records entered (\d+) times, (\d+) instructions inside blocks and (\d+) walked$", r.stdout)
    check("...and with each the JIT compiled blocks and ran what it ran in them: a session with two stand-ins "
          "compiled none",
          ([row[0] for row in ran], [row[1] == row[3] and row[2] == row[4] == "4" for row in ran],
           all(int(row[5]) > 10 and int(row[7]) > 30 and int(row[8]) > 1500 and row[9] == "0" for row in ran)),
          (["one", "two", "three"], [True] * 3, True))
    where = re.search(r"(?m)^  stand-ins: the image's own at (0x[0-9a-f]+), one put at (0x[0-9a-f]+) of the image, one "
                      r"at (0x[0-9a-f]+) written here; (0x[0-9a-f]+) between them has none$", r.stdout)
    at = [int(a, 16) & ~1 for a in where.groups()] if where else []
    check("...the three stand-ins apart from one another, and the function with none between two of them",
          len(at) == 4 and at[0] + 0x1000 < at[1] < at[3] - 0x1000 and at[3] < at[2] - 0x1000000, True)
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--jit-standins"], capture_output=True, text=True)
    check("m32run --jit-standins says the arm is m32run-jit's",
          (r.returncode, "m32run: --jit-standins is the JIT's, and this binary is built without it: "
           "make build/m32run-jit" in r.stderr), (2, True))

    # ---- what a session's JIT says when it ends
    def ended(*bench: str, **env: str) -> str:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *bench], capture_output=True, text=True,
                           errors="replace", env={**os.environ, "IOS32_ENGINE": "jit", **env})
        lines = [line for line in r.stderr.splitlines() if line.startswith("ios32: the session's JIT compiled ")]
        return lines[-1] if lines else ""
    # The image's functions it runs, and what the one of doubles comes to, are the overlay's.
    known = fixture_values("check_a_session_with_several_stand_ins_runs_in_its_jit")
    fn = known and _functions("doubles", "dct")
    if fn:
        line = ended("--bench", f"{fn['doubles']}:5")
        m = re.search(r"compiled (\d+) blocks of (\d+) guest instructions into (\d+) bytes of code, and put 0 faults inside "
                      r"a block back to their instruction(?:; beside its code it held [^;]*)?; of the (\d+) guest "
                      r"instructions its \d+ slices ran, (\d+) ran "
                      r"inside blocks \((\d+\.\d)%\) and (\d+) were interpreted \((\d+\.\d)%\); ", line)
        n = [int(m[i]) for i in (1, 4, 5, 7)] if m else []
        check("a session's JIT says, when it ends, how many guest instructions its slices ran inside blocks and how "
              "many the interpreter walked for it, and the two are all of them: of a function of doubles, which was "
              "walked for most of it until the emitter took scalar floating point, and then one instruction until it "
              "took the doubleword transfers, none",
              (len(n) == 4 and n[0] > known["blocks_over"] and n[1] == n[2] + n[3] and n[2] > known["inside_over"],
               n[3] if n else -1,
               m is not None and abs(float(m[6]) + float(m[8]) - 100.0) < 0.11), (True, 0, True))
        check("...and the slices it was not handed, by why: the harness's own count of opcodes is a debug facility",
              re.search(r"; \d+ slices? (?:was|were) interpreted because a debug facility was armed \(a trace, a count "
                        r"of opcodes, a watch or the self-armed profile\)$", line) is not None, True)
        line = ended("--bench", f"{fn['dct']}:5", IOS32_NOFUSE="1")
        check("a session's JIT that was handed no slice says so and why: with IOS32_NOFUSE it compiled 0 blocks, and the "
              "line names the slices the interpreter ran for it",
              ("compiled 0 blocks of 0 guest instructions into 0 bytes of code" in line, "; no slice was run in it; " in line,
               re.search(r"; \d+ slices were interpreted because a compare and its branch were not to be run as one "
                         r"\(IOS32_NOFUSE\)$", line) is not None), (True, True, True))

    # ---- as it is written
    run_cpp = (ROOT / "core/src/interpreter/run.cpp").read_text()
    interp = (ROOT / "core/src/interpreter.cpp").read_text()
    cpu_h = (ROOT / "core/include/ios32/cpu.h").read_text()
    abi = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    layout = (ROOT / "core/include/ios32/rust/interpreter_layout.def").read_text()
    rust = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    code, tests = rust.split("#[cfg(test)]")
    check("whether a run's arrivals are plain has no number of stand-ins in it",
          ("    const bool plain = !probing && !gate_open;\n" in run_cpp,
           re.findall(r"one_standin|host_pc_|\bhost_pc\b(?!\s*=\s*__darwin)(?! - g_jit_code)(?!\))", run_cpp + cpu_h + abi + layout + code)),
          (True, []))
    check("the loop is told of every stand-in: the table in the order of its addresses, and its span in one word",
          ("    uint32_t standin_count;\n    uint64_t standin_range;\n    const Ios32Standin* standins;\n" in abi,
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, standin_count, 524, 4)\n"
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, standin_range, 528, 8)\n"
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, standins, 536, 8)\n" in layout,
           "IOS32_LAYOUT_SIZE(Ios32Standin, 8)\n" in layout,
           "    const uint64_t span = uint64_t(standin_entries_.back().addr - standin_entries_.front().addr) + 2;\n"
           "    standin_range_ = (span << 32) | standin_entries_.front().addr;\n" in interp,
           "    if (standin_entries_.empty()) return;\n    have_standins_ = ios32_standins_enabled();\n"
           "    if (!have_standins_) return;\n" in interp),
          (True, True, True, True, True))
    add = interp[interp.index("void Interpreter::addImage(const Image& img, uint32_t slide) {"):]
    add = add[:add.index("\n}\n")]
    check("...made whole as each image is added, which is before the interpreter runs: nothing else settles it but "
          "a harness's own entry",
          (add.count("    settleStandins();\n"), interp.count("settleStandins();"),
           "void Interpreter::addStandin(uint32_t addr, StandinId id) {\n"
           "    takeStandin(addr, static_cast<uint32_t>(id));\n    settleStandins();\n}\n" in interp),
          (1, 2, True))
    check("an arrival is asked with one load and one compare, and the table read only inside the span; the C++ "
          "asks the same of the same word",
          ("    let range = cx.standin_range;\n"
           "    if u64::from(pc.wrapping_sub(low_word(range))) >= range >> 32 {\n        return false;\n    }\n" in code,
           "        || pc < cx.pcmap_base\n"
           "        // SAFETY: the table is the interpreter's, by the contract above.\n"
           "        || unsafe { at_standin(cx, pc) }\n" in code,
           "        if (uint64_t(pc - uint32_t(standin_range_)) >= (standin_range_ >> 32)) return false;\n" in cpu_h,
           "    if (!Loader::isTrap(pc) || pc - stub_lo_ < stub_span_ || atStandin(pc))\n" in run_cpp),
          (True, True, True, True))
    jit_tests = (_CRATE / "src/run.rs").read_text()
    check("the crates' own tests hold the table: none, one, two and three, the span's edges, a stand-in fallen into, "
          "and the arrival through the JIT; and what a JIT that counts nothing on the way says its slices ran",
          [name for name, text in (
              ("an_arrival_at_a_stand_in_is_the_hosts_however_many_there_are", tests),
              ("the_span_of_the_stand_ins_is_what_the_table_is_read_within", tests),
              ("a_stand_ins_address_fallen_into_is_run_and_one_arrived_at_is_the_hosts", tests),
              ("an_arrival_at_a_stand_in_is_the_hosts_through_the_jit_however_many_there_are", jit_tests),
              ("a_jit_that_counts_nothing_on_the_way_to_a_block_says_what_its_slices_ran", jit_tests))
           if f"fn {name}()" not in text], [])
    jit_run = jit_tests.split("#[cfg(test)]")[0]
    on_the_way = jit_run[jit_run.index("let Answer { next: answer, left: after } = unsafe { entry.call(cxp, left, base) };"):
                         jit_run.index("// A walk, from here on")]
    # But for the one arm that is no block's way: a block that answered it was not entered, whose walk is
    # counted as any walk is, out of the loop's own words.
    i = on_the_way.index("if answer & NOT_ENTERED != 0 {")
    j = on_the_way.index("// SAFETY: the block has returned, and said which way out it left by.")
    not_entered, on_the_way = on_the_way[i:j], on_the_way[:i] + on_the_way[j:]
    # What the loop keeps in its frame on the way is no count: the way out the block left by, for the link
    # it makes where it next comes to a block -- the one, or that there is none.
    on_the_way = re.sub(r"//[^\n]*", "", on_the_way)
    check("what a block pays for the counts is one, in the state its slice runs over and nowhere a second thread "
          "writes: an arrival that answered a record, or the line going on; what the blocks ran is what the slices "
          "ran less what was walked (check_what_a_jits_slices_did_is_counted_in_each_interpreters_own_state)",
          ("                            one_more(&raw mut (*cxp).tally.arrived);\n" in jit_run,
           on_the_way.count("cx.tally.fell = cx.tally.fell.wrapping_add(1);"),
           re.findall(r"fetch_add|in_blocks|\bkept\b[^\n]*", on_the_way),
           "            in_blocks: tally.steps.saturating_sub(walked),\n" in (_CRATE / "src/blocks.rs").read_text(),
           not_entered.count("self.unentered(cxp, kept, at, index, pc, records, left)")),
          (True, 1, ["kept).from).write_volatile(way) };", "kept).from).write_volatile(self.no_way()) };"], True, 1))
    jit_cpp = (ROOT / "core/src/jit.cpp").read_text()
    jit_h = (ROOT / "core/include/ios32/jit.h").read_text()
    reasons = re.findall(r'(?m)^    R\((\w+), "', jit_h)
    i = run_cpp.index("StopReason Interpreter::runRust(uint64_t max_steps, bool gate_open, bool probing,")
    slice_ = run_cpp[i:run_cpp.index("const Ios32InterpreterHost Interpreter::kRustHost", i)]
    check("a slice of an interpreter with a JIT that the interpreter runs is counted by why, off the plain path, "
          "and every reason there is has its count said",
          (reasons, sorted(set(re.findall(r"JitSliceReason::(\w+)", run_cpp)) - {"Count"}) == sorted(reasons),
           slice_.index("        return static_cast<StopReason>(r);\n    }\n") < slice_.index("noteSliceElsewhere(jit_, "),
           "__attribute__((noinline, cold)) void noteSliceElsewhere(uint32_t number, JitSliceReason why) {\n" in run_cpp,
           "    for (size_t k = 0; k < size_t(JitSliceReason::Count); ++k) {\n"
           "        if (!st.slices_elsewhere[k]) continue;\n" in jit_cpp),
          (["Facility", "Probe", "Gate", "Check", "NoFuse", "FpWatch"], True, True, True, True))
    runtime = (ROOT / "core/host/guest_runtime.mm").read_text()
    check("the app's line of a JIT that is gone with its image ends with the same words, what the JIT held "
          "between what it compiled and what it ran",
          ('         "faults inside a block back to their instruction%s%s",\n' in runtime,
           "         st.emit_ns / 1e6, (unsigned long long)st.faults, Jit::heldSaid(held).c_str(),\n"
           "         Jit::ranSaid(st).c_str());\n" in runtime),
          (True, True))
    notes = (ROOT / "docs/architecture.md").read_text()
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: the table and why not a mark on the record, the probe, and the words of the line",
          ("**The stand-ins the loop is told of.**" in notes, "--jit-standins" in notes, "--jit-standins" in debugging,
           "ran inside blocks" in debugging, "slices were interpreted because" in debugging,
           "*What a session's JIT says it ran.*" in notes), (True,) * 6)


def _bench_counts(out: str) -> dict[str, dict]:
    """What --bench-jit said each function's calls did, by the counts every JIT keeps: per call, the guest
    instructions, those interpreted, the blocks entered with those arrived at and those fallen into, the mean
    length of a block, the walks with those begun at an arrival, what was interpreted by why, the arrivals the host
    was asked about with the imports answered in the loop and the stops at one, and what the harness's own count
    of entries says ran inside blocks."""
    said = {}
    for part in re.split(r"(?m)^  (?=0x[0-9a-f]+ x\d+, )", out)[1:]:
        head = re.match(r"(0x[0-9a-f]+) x\d+, (\d+) guest instructions a call", part)
        entries = re.search(r"(?m)^    (\d+) block entries a call, (\d+) instructions interpreted", part)
        # The turns a block took inside itself are among the blocks entered, and said apart: "turns". And so
        # are those entered from another block by a link: "linked".
        blocks = re.search(r"(?m)^    a call enters ([\d.]+) blocks, ([\d.]+) arrived at, ([\d.]+) fallen into, "
                           r"(?P<turns>[\d.]+) a turn inside a block and (?P<linked>[\d.]+) from another block by "
                           r"a link, ([\d.]+) instructions a block; and walks "
                           r"([\d.]+) times, ([\d.]+) of them from an arrival$", part)
        # And those entered from another block's way out by a register, by the table of arrivals:
        # "probed"; with the arrivals the table answered and the ways out that found no block.
        table = re.search(r"(?m)^    \.\.\.([\d.]+) more from another block's way out by a register, by the table of "
                          r"arrivals, which answered ([\d.]+) of the arrivals; ([\d.]+) ways out by a register found "
                          r"no block there$", part)
        why = re.search(r"(?m)^    interpreted a call, by why: (.*)$", part)
        host = re.search(r"(?m)^    a call asks the host about ([\d.]+) arrivals, has ([\d.]+) imports answered without "
                         r"leaving the loop and stops at an import ([\d.]+) times, in ([\d.]+) slices$", part)
        counted = re.search(r"(?m)^    a call runs \d+ host instructions for (\d+) guest ", part)
        if not (head and entries and host):
            continue
        said[head[1]] = {
            "guest": int(head[2]), "entries": int(entries[1]), "interpreted": int(entries[2]),
            "blocks": tuple(float(blocks[k]) for k in (1, 2, 3, 6, 7, 8)) if blocks else (),
            "turns": float(blocks["turns"]) if blocks else 0.0,
            "linked": float(blocks["linked"]) if blocks else 0.0,
            "probed": float(table[1]) if table else 0.0,
            "tabled": float(table[2]) if table else 0.0,
            "probes_missed": float(table[3]) if table else 0.0,
            "why": {cause: float(n) for n, cause in re.findall(r"(?:^|, )([\d.]+) for ([^(]+) \(", why[1])}
            if why else {},
            "host": tuple(float(x) for x in host.groups()),
            "counted": int(counted[1]) if counted else 0,
        }
    return said


def _what_the_image_s_slices_did(known: dict, fn: dict) -> None:
    """What check_what_a_jits_slices_did_is_counted_in_each_interpreters_own_state asks of the staged image's
    functions, with what the overlay's table of it says they come to and the functions by what they are."""
    functions = (f"{fn['doubles']}:20", f"{fn['neon_sixth']}:200", f"{fn['neon_quarter']}:200",
                 f"{fn['doubleword']}:200", f"{fn['integer']}:200", f"{fn['dct']}:200")
    argv = [str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0"]
    for f in functions:
        argv += ["--bench-jit", f]
    r = subprocess.run(argv, capture_output=True, text=True, timeout=900)
    said = _bench_counts(re.sub(r"\033\[[0-9;]*m", "", r.stdout))
    check("--bench-jit says of each function what its timed calls did", (r.returncode, sorted(said)),
          (0, sorted(f.split(":")[0] for f in functions)))
    # What the overlay's table says of the four functions, a call, is what the plan of stage 7 measured with a JIT
    # that counted on the way, and what is left of it since the emitter took scalar floating point, the NEON a
    # compiler writes for scalars and doubleword transfers: the instructions, those interpreted, the blocks
    # entered -- arrived at and fallen into -- and their length, the walks and those begun at an arrival, and the
    # arrivals the host was asked about. (One arrival more a call than before FPSCR's mode went in where a run
    # first needs it: the first block of floats a link comes to answers as the block before it, the mode being
    # pending, and the loop arrives at it, puts the mode in and enters it.)
    wanted = {fn[name]: (guest, interpreted, tuple(blocks), tuple(host))
              for name, (guest, interpreted, blocks, host) in known["wanted"].items()}
    check("a function of doubles, two of NEON written for scalars and one of doubleword transfers, a call: the "
          "instructions, those interpreted, the blocks entered -- arrived at and fallen into -- and their length, "
          "the walks and those begun at an arrival, and the arrivals the host was asked about",
          {f: (s["guest"], s["interpreted"], s["blocks"], s["host"]) for f, s in said.items() if f in wanted}, wanted)
    pc, form = "the pc where no form takes it", "another form of an opcode the emitter takes"
    move, arithmetic = "a VFP load, store or move", "VFP arithmetic, a compare or a conversion"
    neon, fields = "NEON arithmetic on whole registers, a load, a store or a duplicate", \
        "a bit field, a doubleword transfer or a long multiply"
    check("...and what was interpreted, by why: of the doubles nothing, where it was a load, a store or a move "
          "and arithmetic; of the two of NEON nothing of NEON, where it was hundreds of instructions a call and "
          "dozens, and nothing of VFP, nor anything since unit 7k took the first's shift with the flags and the "
          "second's table branch; and of the fourth, whose doubleword transfers were what it walked, nothing",
          {f: s["why"] for f, s in said.items() if f in wanted},
          {f: {} for f in wanted})
    check("every instruction interpreted has one cause; the blocks entered are those arrived at, those fallen "
          "into, the turns taken inside a block, those entered from another block by a link and those from a way "
          "out by a register; and what ran inside blocks is what the harness's own count of entries says did, a "
          "turn an entry and a link one",
          [f for f, s in said.items()
           if abs(sum(s["why"].values()) - s["interpreted"]) > 1.0
           or (s["blocks"] and abs(s["blocks"][0] - s["blocks"][1] - s["blocks"][2] - s["turns"] - s["linked"]
                                   - s["probed"]) > 0.21)
           or abs(s["guest"] - s["interpreted"] - s["counted"]) > 1], [])
    check("...of which the function of doubles has some thousands a call and the transform a few, and no other "
          "any",
          {f: s["turns"] for f, s in said.items() if s["turns"]},
          {fn[name]: turns for name, turns in known["turns"].items()})
    whole = said.get(fn["dct"], {})
    check("a function that compiles whole is interpreted nowhere and walked never",
          (whole.get("interpreted"), whole.get("why"), whole.get("blocks", (0,) * 6)[4:]), (0, {}, (0.0, 0.0)))
    integer = said.get(fn["integer"], {})
    check("...and so is one of the profile's whose blocks ended where it adds the pc, many times a call: no "
          "instruction of any of them is walked for the pc",
          (integer.get("interpreted"), integer.get("blocks", (1,) * 6)[4],
           [f for f, s in said.items() if pc in s["why"]]), (0, 0.0, []))

    # ---- a session's line
    # Of a function that walks: one whose most-significant-word multiplies are the interpreter's, some
    # thousands of times a call. (One of NEON was this function until unit 7k took the last it walked.)
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench", f"{fn['msw_multiplies']}:3"],
                       capture_output=True,
                       text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"})
    line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
    m = re.search(r"; of the (\d+) guest instructions its (\d+) slices ran, (\d+) ran inside blocks \(\d+\.\d%\) and "
                  r"(\d+) were interpreted \(\d+\.\d%\); (\d+) blocks were entered, (\d+) of them fallen into from the "
                  r"instruction before, (\d+) arrived at, (?P<turns>\d+) a turn taken inside a block that branched to "
                  r"its own start, (?P<linked>\d+) entered from another block by a link and (?P<probed>\d+) from another "
                  r"block's way out by a register, (\d+\.\d) instructions a "
                  r"block; (?P<links>\d+) links were made between blocks; (?P<tabled>\d+) of the arrivals were "
                  r"answered by the table of arrivals, in which an answer was put (?P<doors>\d+) times, in "
                  r"(?P<slots>\d+) slots, and (?P<missed>\d+) ways out by a register found no block in it to "
                  r"enter; the cache in front of the blocks missed \d+ times in \d+ slots, \d+ of them where something "
                  r"had been made of the record before; the interpreter walked "
                  r"(\d+) times, (\d+) of them from where the pc arrived, and of the instructions it ran (.*?); the "
                  r"loop asked the host about (\d+) arrivals, (\d+) imports were answered without leaving the loop and "
                  r"(\d+) arrivals were the stop at an import", line)
    # The groups by their order, the two that have names apart: of the blocks entered, those entered from
    # another block by a link, which the loop neither arrived at nor fell into; and the links made.
    n = [int(m[i]) for i in (1, 2, 3, 4, 5, 6, 7, 17, 18, 20, 21, 22)] if m else [0] * 12
    linked, links = (int(m["linked"]), int(m["links"])) if m else (0, 0)
    probed, tabled, doors, slots, missed = ([int(m[k]) for k in ("probed", "tabled", "doors", "slots", "missed")]
                                            if m else [0] * 5)
    by_why = {cause: int(count) for count, cause in re.findall(r"(\d+) were for ([^(]+) \(\d+\.\d%\)", m[19])} if m else {}
    # Fewer slices for the three calls than before the library answered its imports at the host's door: such an
    # import no longer ends a slice.
    check("the line a session's JIT ends with says the same of the session: the slices and their instructions, the "
          "blocks entered and how, their length, the walks, what was interpreted by why, and the arrivals",
          (m is not None, n[0] == n[2] + n[3],
           n[4] == n[5] + n[6] + int(m["turns"] if m else 0) + linked + probed and linked > 0 and links > 0
           and probed > 0
           and 0 < tabled <= n[6] and 0 < doors and slots >= 4096 and slots & (slots - 1) == 0 and missed > 0,
           n[1] > known["slices_over"], n[8] <= n[7],
           sum(by_why.values()) == n[3], move not in by_why and arithmetic not in by_why,
           neon not in by_why and fields not in by_why and by_why.get("another opcode the emitter leaves", 0) > 0,
           m is not None and abs(float(m[11]) - n[2] / max(n[4], 1)) < 0.06, n[9] > 0 and n[11] > 0),
          (True,) * 10)
    cache = re.search(r"; the cache in front of the blocks missed (\d+) times in (\d+) slots, (\d+) of them where "
                      r"something had been made of the record before", line)
    check("...and how often the loop's lookup missed the cache in front of the blocks, in how many slots, and how "
          "often something made was found behind it: a miss a record of its first time, in a slot no other record "
          "of the image has",
          (cache is not None and 0 < int(cache[1]) <= n[4], cache and int(cache[2]), cache and int(cache[3])),
          (True, 8_388_608, 0))


@tier("local")
def check_what_a_jits_slices_did_is_counted_in_each_interpreters_own_state() -> None:
    """A JIT says what ran in it -- how the loop came to each block, how long the blocks were, what was interpreted
    and why -- from counts each interpreter keeps in its own state.

    Guests run on a phone with the JIT did not feel faster. What a
    session's JIT said when it ended was how many blocks it compiled and
    what share of the guest's instructions ran inside them, and that share
    is not what decides: a block of three records costs the loop a hundred
    and twenty host instructions to come to and eight to run, and a function
    of doubles is walked by the interpreter two instructions in three. What
    decides is how many blocks were entered and how -- arrived at, or fallen
    into from the instruction before -- how long they were, how often the
    interpreter walked between them, and what it walked: the pc as an
    operand, floating point, NEON. The plan of what to build next
    is ranked by those, measured here with a JIT that
    counts what runs; a session's counted none of it, because a count in the
    JIT is a write to memory every thread of the session shares, on the way
    into every block.

    So each interpreter counts, in its own state (Ios32Tally, at the end of
    the Ios32Interpreter the Rust loop is handed): an arrival that answered a
    record, the line going on from a block or a walk, a walk and whether it
    began at an arrival, what a walk ran by why, and the slices and their
    instructions. An interpreter hands what it has to its JIT when it ends
    (Interpreter::handInTally), the JIT's loop does at the end of a slice of
    one that has counted 65,536 instructions, and a harness's JIT asks its
    one interpreter whenever its counts are read. The blocks entered are the
    arrivals and the falls less the walks, and what they ran is what the
    slices ran less what was walked. A block pays one count, where the loop
    already knows how it came there; `cargo test --release -p ios32-jit
    what_the_loop_costs`, which `make rust-check` runs, holds a block entry
    to four host instructions over what it cost with nothing counted.

    An instruction that was interpreted has one cause of thirteen: eight of
    the record -- what the emitter would not take of it, by what would have
    to be built for it to -- and five of the walk. `m32run-jit --bench-jit`
    says the counts of the calls it timed, and the line a session's JIT ends
    with says them of the session.
    """
    print("\nwhat a JIT's slices did is counted in each interpreter's own state")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    # The image's functions it times, and what each of their calls comes to, are the overlay's.
    known = fixture_values("check_what_a_jits_slices_did_is_counted_in_each_interpreters_own_state")
    fn = known and _functions("doubles", "neon_sixth", "neon_quarter", "doubleword", "integer", "dct",
                              "msw_multiplies")
    if fn:
        _what_the_image_s_slices_did(known, fn)

    # ---- as it is written
    rust = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    loop = rust["run.rs"].split("#[cfg(test)]")[0]
    state = (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text()
    abi = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    layout = (ROOT / "core/include/ios32/rust/interpreter_layout.def").read_text()
    cpu_h = (ROOT / "core/include/ios32/cpu.h").read_text()
    interp = (ROOT / "core/src/interpreter.cpp").read_text()
    run_cpp = (ROOT / "core/src/interpreter/run.cpp").read_text()
    jit_cpp = (ROOT / "core/src/jit.cpp").read_text()
    # After the counts, the word that says which JIT has noted the interpreter's kind (unit 7f's leftover, a word
    # of the state so that a slice's first question is a load and a compare); after that, and only after it, the
    # imports the loop answers itself (item 5), so that nothing a block reads by its offset moved for either.
    check("the counts are in the state the loop is handed, in every build, and after them the word that says which "
          "JIT has seen the interpreter's kind: one layout, with a JIT built in or not",
          ("    pub tally: Tally,\n" in state and "    pub jit_seen: u64,\n    /// The imports the loop" in state,
           "    Ios32Tally tally;\n" in abi and "    uint64_t jit_seen;\n    // The imports the loop" in abi,
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, tally, 608, 264)\n"
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, jit_seen, 872, 8)\n"
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, imports, 880, 8)\n" in layout,
           "IOS32_LAYOUT_SIZE(Ios32Tally, 264)\n" in layout,
           "    Ios32Tally tally_ = {};\n" in cpu_h
           and "    uint64_t jit_seen_ = 0;\n    // The imports the Rust loop" in cpu_h
           and "&Interpreter::rustArrive;\n    // ---- the end of the shared state" in cpu_h,
           "    static_assert(offsetof(Interpreter, arrive_host_) + sizeof(arrive_host_) == sizeof(Ios32Interpreter),\n"
           in interp),
          (True,) * 6)
    check("...which the loop asks as a slice begins, and asks the kind only where the word is another JIT's; and "
          "the host makes the word nought where it hands the interpreter another JIT or settles its stand-ins again",
          ("            if (*cxp).jit_seen != self.mark() {\n                if !self.seen.has(kind_of(&*cxp)) {\n"
           "                    self.seen_anew(cxp);\n                }\n                (*cxp).jit_seen = self.mark();\n"
           in loop, "        (&raw const self.seen).addr() as u64\n" in loop,
           "    void setJit(uint32_t jit) {\n        jit_ = jit;\n        jit_seen_ = 0;\n    }" in cpu_h,
           "    standin_range_ = (span << 32) | standin_entries_.front().addr;\n"
           "    // What a JIT noted of this interpreter's kind is of the table before this.\n    jit_seen_ = 0;\n"
           in interp,
           "    fn a_state_says_which_jit_has_seen_its_kind_and_a_slice_of_it_asks_no_more() {\n"
           in (_CRATE / "src/run.rs").read_text()), (True,) * 5)
    check("a slice is opened and ended in the state, and a walk is counted when it has ended, out of the loop's "
          "own words: what it reads is the frame's note of the walk and the state",
          ("            (*cxp).tally.from = (*cxp).steps;\n            (*cxp).tally.open = 1;\n" in loop,
           "        cx.tally.steps = cx.tally.steps.wrapping_add(cx.steps.wrapping_sub(cx.tally.from));\n" in loop,
           "#[inline(never)]\nunsafe fn walked(cxp: *mut Interpreter, kept: *const Kept, from: u64, left: u64) -> u64 {\n"
           in loop,
           "        if left == left_at_arrival {\n            one_more(&raw mut (*tally).walks_arrived);\n" in loop,
           "                            (&raw mut (*kept).left_at_arrival).write_volatile(left);\n" in loop),
          (True,) * 5)
    check("...and the loop un-counts what it counted on its way where neither a block nor a walk came of it: the "
          "end of a slice on a record the line went on to, and a memory watch",
          ("                if on.is_some() {\n                    cx.tally.fell = cx.tally.fell.wrapping_sub(1);\n"
           in loop,
           "        unsafe { one_fewer(if arrived { &raw mut (*cxp).tally.arrived } else { &raw mut (*cxp).tally.fell }) };\n"
           in loop,
           "        let by_the_loop = tally.arrived.wrapping_add(tally.fell).wrapping_sub(tally.walks);\n" in rust["blocks.rs"]
           and "            entered: by_the_loop.wrapping_add(tally.turns).wrapping_add(tally.linked),\n"
           in rust["blocks.rs"],
           "            fallen_into: tally.fell.wrapping_sub(walks_fallen),\n" in rust["blocks.rs"]), (True,) * 4)
    check("an interpreter hands what it counted to its session's JIT when it ends, into what the process keeps of "
          "the JIT and not the JIT itself, which may be gone; the loop does at the end of a slice of one that has "
          "counted 65,536 instructions; and a harness's JIT asks its interpreter when its counts are read",
          ("    if (jit_ != 0 && g_jits[jit_].session.load(std::memory_order_acquire) == &loader_) handInTally();\n"
           in interp,
           "        if (counts[k]) g_jits[jit_].handed[k].fetch_add(counts[k], std::memory_order_relaxed);\n" in interp,
           "    ios32_jit_take(jit, &tally);\n" in interp,
           "pub(crate) const HAND_IN: u64 = 1 << 16;\n" in rust["tally.rs"],
           "        if cx.tally.steps >= HAND_IN {\n            self.blocks.take(&mut cx.tally);\n" in loop,
           "    if (interpreter_) interpreter_->handInTally();\n    Stats s = statsOf(number_);\n" in jit_cpp),
          (True,) * 6)
    check("a slice a fault ends is ended too: by the JIT where the fault was in a block, and at the landing pad "
          "where it was taken in C++, under an arrival",
          ("            count_walk(&raw mut (*cxp).tally, record.at, &Why::All(Cause::Fault), stepped);\n"
           "            self.ended(cxp);\n" in loop,
           "        endTallySlice();\n#endif\n        fault_addr_ = g_fault_addr;\n" in run_cpp), (True, True))
    check("the host counts what only it sees, in the same state: an arrival it is asked about, an import answered "
          "without leaving the loop, and the stop at one",
          ("#if IOS32_JIT\n    ++self->tally_.host_arrivals;\n#endif\n" in run_cpp,
           "    ++fast_answered_;\n#if IOS32_JIT\n    ++tally_.imports_answered;\n#endif\n" in run_cpp,
           "#if IOS32_JIT\n    ++tally_.import_stops;\n#endif\n    return StopReason::ImportTrap;\n" in run_cpp),
          (True, True, True))
    causes = re.findall(r"(?m)^        Cause::(\w+),$", rust["tally.rs"])
    check("fourteen causes, eight of the record and six of the walk, each with its words",
          (causes, "pub const OF_A_RECORD: usize = 8;\n" in rust["tally.rs"],
           "pub const TALLY_WALKED: usize = 14;\n" in state, "#define IOS32_TALLY_WALKED 14\n" in abi,
           "#define IOS32_JIT_WALKED_OF_A_RECORD 8\n" in (ROOT / "core/include/ios32/rust/jit.h").read_text()),
          (["Pc", "Form", "VfpMove", "VfpArithmetic", "Neon", "NeonRest", "Fields", "Rest", "SliceEnd", "Unverified",
            "Watch", "Fault", "NoRoom", "NotEntered"], True, True, True, True))
    check("...a stretch of one cause adds to that count, and one of several adds its counts two words at a time",
          ("        Why::All(cause) => {\n            if let Some(count) = walked.get_mut(cause.number()) {\n"
           "                *count = count.wrapping_add(stepped);\n" in loop,
           "        Why::Mixed { records, ref by_cause, .. } if u64::from(records) == stepped => {\n" in loop,
           "vst1q_u64(pair.as_mut_ptr(), vaddq_u64(vld1q_u64(pair.as_ptr()), vld1q_u64(more.as_ptr())))" in loop),
          (True, True, True))
    tests = rust["run.rs"].split("#[cfg(test)]")[1]
    # Held to two over what it is now that a block answers where its way out is kept: 131.03 and 85.01,
    # where it was 118.03 and 70.83 -- eleven or twelve of the thirteen being what stands in for a block
    # finding its way out in a table, where a block's words load theirs in one, and two the loop's own,
    # the way out noted for a link and asked about on the way to the next block (two blocks of real words
    # that branch to each other are 119.03 a block with no link made, for 117.03). Before a block counted
    # itself it was held to four over what it cost with nothing counted.
    check("what a block costs the loop is held by a test of the crate: two host instructions over what it costs "
          "with a block answering where its way out is kept, which the test says is the loop's two and the "
          "stand-in's eleven over what it was held to before, and it counts what it measures; an arrival the "
          "table of arrivals answers is held likewise, and is sixteen fewer",
          ("    fn what_the_loop_costs_between_blocks_is_held() {\n" in tests,
           # Counted on a Mac alone: the count is Darwin's, and the bounds the Apple build's.
           "    #[cfg(target_os = \"macos\")]\n    const ARRIVED_AT: f64 = 133.1;\n"
           "    #[cfg(target_os = \"macos\")]\n    const FALLEN_INTO: f64 = 87.1;\n" in tests
           and "    #[cfg(target_os = \"macos\")]\n    const TABLED: f64 = 117.1;\n" in tests,
           "a block arrived at 121.03 and 121.03, a block fallen into 74.54 and 75.79" in tests
           and "a block arrived at 118.03 and 131.03, a block fallen into 70.83 and 85.01" in tests
           and "cost with no link made, 119.03 for 117.03" in " ".join(tests.replace("///", "").split())
           and "a block arrived at 131.03 and 131.03 where the arrival is made" in " ".join(tests.replace("///", "").split())
           and "and 115.03 where the table answers it, sixteen fewer" in " ".join(tests.replace("///", "").split()),
           "        assert_eq!((st.entered, st.fallen_into, st.walks, st.slices, st.tabled), (BLOCKS, 0, 0, 1, 0));\n"
           in tests
           and "        assert_eq!((st.entered, st.fallen_into, st.walks, st.slices, st.tabled), (BLOCKS, 0, 0, 1, BLOCKS));\n"
           in tests),
          (True,) * 4)
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: where the counts are and why, and how the line is read",
          ("**What a session's JIT did, counted in each interpreter's own state.**" in notes,
           "`Ios32Tally`" in notes, "blocks were entered" in debugging, "instructions a block" in debugging,
           "of them from where the pc arrived" in debugging,
           "JIT is gone with its image" in " ".join((ROOT / "docs/using.md").read_text().split())), (True,) * 6)
    check("a number that is given to another JIT begins with nothing handed in",
          "        for (auto& count : g_jits[n].handed) count.store(0, std::memory_order_relaxed);\n" in run_cpp, True)
    check("the same is said beside the profile's roll-up of a session that has a JIT, so that a log has it before "
          "the session is given back",
          ("        const std::string ran = Jit::ranSaid(Jit::statsOf(jit_));\n" in interp,
           'fprintf(stderr, "ios32: hot: the session\'s JIT so far:%s\\n", ran.c_str() + (ran.empty() ? 0 : 1));'
           in interp), (True, True))


@tier("local")
def check_the_pc_as_an_operand_is_a_number_a_block_is_made_with() -> None:
    """A record that reads r15 does not end a block: what it reads is known when the block is made.

    Of what the interpreter walked for a session's JIT in integer code, most
    was one thing: a record with the pc as an operand. Thumb code adds the pc
    to reach every global (`add r0, pc`), ARM code loads through it with an
    index (`ldr r0, [pc, r1]`) and jumps through a table by adding to it
    (`add pc, pc, r0, lsl #2`), and the emitter refused each: the pc is no
    register of a block's. In the staged image a quarter of the block starts
    ended at such a record, and in the profile's mix a share of the
    instructions were walked for it, in millions of walks of one record each,
    each of which cut a block in two.

    But the pc a record reads is a number: the interpreter writes r15 before
    each record it runs (`pc_operand`: the record's address, even, and eight
    more in ARM or four in Thumb), and a block is made at the address its
    records run at. So the emitter puts that number in a scratch register
    wherever a record reads the pc as an operand of a sum, a bitwise
    operation, a test, a move or a shift, as the base of a load or a store,
    as the value stored, and as the register `bx` leaves by. A base that is
    the pc and a constant is one number, with no guard in front of it where
    it is outside the null page. And a sum or a bitwise operation into the
    pc, under no condition and setting no flag, ends its block by the value,
    as `mov pc` does.

    What is still refused for the pc is the pc written by anything else, or
    with the flags; read by a multiply, a divide, an extension or a `cbz`;
    the base of a block move or of an access that writes it back; and
    called through. No record of the staged image is.
    """
    print("\nthe pc as an operand is a number a block is made with")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    # ---- the profile's mix, by what the session's JIT says of itself
    known = fixture_values("check_the_pc_as_an_operand_is_a_number_a_block_is_made_with")
    if known is not None and mix_args() is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--bench-mix"], capture_output=True,
                           text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"}, timeout=900)
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        m = re.search(r"; of the (\d+) guest instructions its \d+ slices ran, \d+ ran inside blocks \(\d+\.\d%\) and "
                      r"(\d+) were interpreted \((\d+\.\d)%\); (\d+) blocks were entered, .*?, (\d+\.\d) instructions "
                      r"a block; \d+ links were made between blocks; \d+ of the arrivals were answered by the table of "
                      r"arrivals, [^;]*;(?: the cache in front of the blocks [^;]*;)?(?: the interpreter walked (\d+) "
                      r"times)?", line)
        # (Since unit 7g took a shift by a register and the long forms, the mix walks nothing at all, and the line
        # has no part for the walks.)
        check("the profile's mix through a session's JIT: fewer of its instructions are interpreted than were, in "
              "fewer walks, and its blocks are longer, by what the overlay says they come to",
              (m is not None and int(m[1]) > known["instructions_over"],
               m is not None and float(m[3]) < known["interpreted_percent_under"],
               m is not None and int(m[6] or 0) < known["walks_under"],
               m is not None and float(m[5]) >= known["block_length_at_least"],
               "the pc where no form takes it" in line),
              (True, True, True, True, False))

    # ---- every form of access with the pc in it, faulting
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--jit-faults"], capture_output=True, text=True,
                       timeout=900)
    forms = dict(re.findall(r"(?m)^  arm +((?:ldr|ldrb|str)[^\n]*?pc[^\n]*?) +guest memory fault at 0x[0-9a-f]+, "
                            r"\d+ instruction\(s\) in; (in a block|the interpreter's record)", r.stdout))
    check("an access from the pc and an index, a load of the pc through it and the pc stored are accesses of a "
          "block's: each faults in its block and is put back to its record, as --jit-faults runs them",
          (r.returncode, {f: forms.get(f) for f in ("ldr r0, [pc, r3]", "ldrb r0, [pc, r3]", "str r0, [pc, r3]",
                                                    "ldr pc, [pc, r3]", "str pc, [r1]", "str pc, [r1, #4]!")},
           re.findall(r"(\d+) differ", r.stdout)),
          (0, {f: "in a block" for f in ("ldr r0, [pc, r3]", "ldrb r0, [pc, r3]", "str r0, [pc, r3]",
                                         "ldr pc, [pc, r3]", "str pc, [r1]", "str pc, [r1, #4]!")}, ["0"] * 5))

    # ---- the mistake, on the overlay's mix
    if _mix():
        rc, out = _jit_slices("7", "1", "mix", mutate="thumb-pc")
        check("the pc read eight ahead in Thumb shows on the profile's functions, a slice at a time",
              (rc, "JIT differs in slice" in out, "the JIT is told to commit thumb-pc" in out), (1, True, True))

    # ---- as it is written
    emit = (_CRATE / "src/emit.rs").read_text()
    interpreter = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    check("what a record reads of the pc is the interpreter's own number, worked out as it works it out",
          ("    let ahead = if thumb && !mutated::<CHECK>(cx, Mutation::ThumbPc) { 4 } else { 8 };\n"
           "    (pc & !1).wrapping_add(ahead)\n" in interpreter,
           "        cx.cpu.r[15] = pc_operand::<CHECK>(cx, pc, thumb);\n" in interpreter,
           "        let ahead = if thumb && !self.mutated(Mutation::ThumbPc) { 4 } else { 8 };\n"
           "        (pc & !1).wrapping_add(ahead)\n" in emit,
           "            self.pc_read = self.pc_as_read(pc, rec.flags.thumb());\n" in emit), (True,) * 4)
    check("...put in a scratch register where a record names r15, and nowhere a guest register's",
          ("    fn reads(&mut self, number: u8, scratch: X) -> Result<X, Refused> {\n"
           "        if number != REG_PC {\n            return self.read(number);\n        }\n"
           "        self.mov_imm(scratch, self.pc_read);\n        Ok(scratch)\n" in emit,
           "        let guest = Guest::new(number).ok_or(Refused::Pc)?;\n"
           in (_CRATE / "src/cache.rs").read_text() and "        Homes::of(number)\n" in emit,
           sorted(re.findall(r"self\.reads\(rec\.(\w+), X::(\w+)\)", emit)),
           "        let rm = self.reads(rec.rm, scratch)?;\n" in emit),
          (True, True, [("rd", "S2"), ("rm", "S0"), ("rm", "S0"), ("rn", "S0"), ("rn", "S0"), ("rn", "S0"),
                        ("rn", "S1"), ("rn", "S1"), ("rn", "S1"), ("rn", "S1"), ("rn", "S1"), ("rn", "S1")], True))
    check("...a sum's flags are brought to the host's before rn is read, since bringing them takes the scratch "
          "registers the pc would be in",
          emit.index("        if arith.carry_in() {\n            self.flags_to_host();\n        }\n"
                     "        let rn = self.reads(rec.rn, X::S1)?;\n") > 0, True)
    check("a base that is the pc and a constant is one number, and one outside the null page has no guard",
          ("        let from_pc = rec.rn == REG_PC && !flags.reg_operand() && !flags.writeback();\n" in emit,
           "            (false, true) if flags.subtract() => Some(self.pc_read.wrapping_sub(rec.imm)),\n" in emit,
           "            if writeback && rec.rn == REG_PC {\n                return Err(Refused::Pc);\n" in emit),
          (True, True, True))
    check("a sum or a bitwise operation into the pc ends its block by the value, as a move does, under no "
          "condition and with no flag",
          ("    fn computes_the_pc(&self, rec: &Record, predicate: Predicate) -> Result<(), Refused> {\n"
           "        if predicate != Predicate::Always {\n            return Err(Refused::PredicatedPcWrite);\n"
           "        }\n        if rec.flags.sets_flags() { Err(Refused::Pc) } else { Ok(()) }\n" in emit,
           emit.count("self.leaves_by(rec, "), "        Ok(to_pc.then(|| self.leaves_by(rec, rd)))\n" in emit,
           "            Set::Arm => Exit::Reg(value, Interwork::ByValue),\n" in emit), (True, 3, True, True))
    tests = (_CRATE / "src/tests.rs").read_text()
    check("the crate's tests: the number in ARM, in Thumb and at a slide; an access from the pc with its line; a "
          "sum into the pc; and each thing still refused for the pc, with what it is refused for",
          ("fn a_record_that_reads_the_pc_reads_the_number_the_interpreter_leaves_there() {\n" in tests,
           "fn the_pc_as_a_base_is_an_access_with_a_line_and_the_pc_stored_is_what_is_read() {\n" in tests,
           "fn a_sum_into_the_pc_leaves_by_its_value_as_a_move_does_and_what_is_left_of_the_pc_is_refused() {\n"
           in tests, tests.count(", Refused::Pc),\n")), (True, True, True, 16))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say it: what a record reads of the pc, where, and what is still refused",
          ("**The pc as an operand.**" in notes, "`Emitter::reads`" in notes,
           "the pc where no form takes it" in " ".join((ROOT / "docs/debugging.md").read_text().split())),
          (True, True, True))


@tier("local")
def check_scalar_floating_point_runs_in_blocks() -> None:
    """The scalar floating point is the host's own in a block, in the interpreter's operand order.

    A function of doubles ran no faster through the JIT than interpreted: the
    emitter took no form of VFP, so a function of doubles of the staged image
    was walked for three instructions in five -- a load of a double, an add, a
    multiply, a store -- with a block of a record or two between two walks,
    and each walk costs what its records cost the interpreter and eighty host
    instructions more. A guest's hot places are often made of that.

    The emitter takes it now: VLDR and VSTR, a guest access each with its
    line; VLDM and VSTM; the six moves between core and float registers and
    the two between float registers; the thirteen of arithmetic; VNEG, VABS
    and VSQRT; VCVT between the precisions and to and from a word; VCMP into
    FPSCR's flags and VMRS from them into the guest's. A float register is
    written to the state at each record, and read from the float cache's host
    register where a record before in the block left it (unit 7m). What decides a
    NaN's payload is which operand the host instruction is given first, and
    `tests/vfp_oracle.txt` is the record of what the interpreter answers for
    that, group by group; so the same cases are run with each record as a
    block of the emitter's (`--interpreter-diff --blocks vfp`), and answer
    the record's digests.

    A block is emitted for the scalar case. FPSCR's length and stride make
    one record of arithmetic several, so a block that holds one asks FPSCR
    before its first word and answers that it was not entered where either
    is set: the loop walks its records, and counts them under a cause of
    their own. `IOS32_FPWATCH`, the interpreter's report of a single that
    leaves any sane range, keeps a slice from the JIT.

    Left to the interpreter: a conversion to or from fixed point, the one
    that rounds by FPSCR's mode, and FPSCR read into a core register or
    written from one.

    Held here with `IOS32_FP_MODE=0`, to the record as it was before FPSCR's mode was the host's
    FPCR's (tests/vfp_oracle_mode_off.txt); what the blocks answer under the mode is held by
    tests/checks/fp_mode.py.
    """
    print("\nthe scalar floating point runs in blocks")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    oracle = str(ROOT / "tests/vfp_oracle_mode_off.txt")
    off = dict(os.environ, IOS32_FP_MODE="0")

    # ---- the oracle, through blocks
    def through_blocks(*before: str) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN_JIT), "--interpreter-diff", "--blocks", *before, "vfp", oracle],
                           capture_output=True, text=True, timeout=600, env=off)
        return r.returncode, r.stdout + r.stderr
    rc, out = through_blocks()
    groups = re.findall(r"(?m)^vfp (.+?): (\d+) cases, [0-9a-f]{16} \(\d+ the Rust's own\): (.*)$", out)
    m = re.search(r"interpreter-diff vfp: (\d+) groups, 0 encodings the lowering would not take, through blocks: "
                  r"(\d+) cases ran as a compiled block, (\d+) were walked because the block was not entered "
                  r"\(FPSCR's length or stride[^)]*\), (\d+) were the interpreter's because the emitter takes no form of "
                  r"the record \(([^)]*)\), all as the record holds; (\d+) runs", out)
    check("every case of tests/vfp_oracle.txt, its record run as a block the emitter makes of it alone, answers "
          "the record's 158 digests",
          (rc, len(groups), {said for _, _, said in groups}), (0, 158, {"the record's"}))
    check("...174,555 of the 179,217 as a compiled block; 2,100 walked because the block asked FPSCR and was not "
          "entered; and 2,562 the interpreter's, by opcode: fixed point, the conversion that rounds by FPSCR's "
          "mode, and FPSCR as a word",
          m is not None and (int(m[1]), int(m[2]), int(m[3]), int(m[4]), m[5], int(m[6])),
          (158, 174555, 2100, 2562, "VCVT 648, VCVT_FIX 1894, VMRS_CORE 10, VMSR 10", 179217))
    record = [l for l in (ROOT / "tests/vfp_oracle_mode_off.txt").read_text().splitlines()
              if l and not l.startswith("#")]
    check("...the record's last line, of what a memory watch was told, is not made through blocks, which tell "
          "none: the 158 are the groups",
          (len(record), record[-1].startswith("what else two engines were compared by "),
           any(name.startswith("what else") for name, _, _ in groups)), (159, True, False))
    under = [(name, int(cases)) for name, cases, _ in groups if name.endswith("under a length")]
    asking = [name for name, _ in under
              if re.match(r"V(ADD|SUB|MUL|NMUL|DIV|MLA|MLS|NMLA|NMLS|NEG|ABS|SQRT|MOV_REG|MOV_IMM)\.", name)]
    check("...the groups under a length among them, 47 of 75 cases each: the 28 of arithmetic that is not fused, "
          "of the moves between float registers and of the unaries are the 2,100 not entered, and the other 19 "
          "are compiled or the interpreter's as they are with no length",
          (len(under), {cases for _, cases in under}, len(asking), len(asking) * 75), (47, {75}, 28, 2100))
    for mutation, moved in (("vadd-order", "VADD"), ("vmla-fused", "VMLA"), ("vcmp-unordered", "VCMP")):
        rc, out = through_blocks("--jit-mutate", mutation)
        wrong = [name for name, _, said in
                 re.findall(r"(?m)^vfp (.+?): (\d+) cases, [0-9a-f]{16} \(\d+ the Rust's own\): (.*)$", out)
                 if said != "the record's"]
        check(f"the emitter told to commit {mutation} answers other digests for {moved}'s groups, not under a "
              "length, and for no other",
              (rc, len(wrong) >= 4, {name.split(".")[0] for name in wrong},
               [name for name in wrong if "under a length" in name]), (1, True, {moved}, []))
    r = subprocess.run([str(M32RUN), "--interpreter-diff", "--blocks", "vfp", oracle], capture_output=True, text=True)
    check("m32run --interpreter-diff --blocks says the mode is m32run-jit's",
          (r.returncode, "interpreter-diff: --blocks is build/m32run-jit's: this binary has no JIT" in r.stderr),
          (2, True))
    r = subprocess.run([str(M32RUN_JIT), "--interpreter-diff", "--blocks", "--jit-mutate", "no-such", "vfp"],
                       capture_output=True, text=True)
    check("a name that is no mistake of the JIT's is refused",
          (r.returncode, "--jit-mutate does not know no-such" in r.stderr), (2, True))

    # ---- what runs
    # The image's functions it runs, and what they and the profile's mix come to, are the overlay's.
    known = fixture_values("check_scalar_floating_point_runs_in_blocks")
    fn = known and _functions("doubles", "neon_sixth", "neon_quarter")
    if fn:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench-jit", f"{fn['doubles']}:20",
                            "--bench-jit", f"{fn['neon_sixth']}:20", "--bench-jit", f"{fn['neon_quarter']}:20"],
                           capture_output=True, text=True, timeout=600)
        said = _bench_counts(re.sub(r"\033\[[0-9;]*m", "", r.stdout))
        doubles = said.get(fn["doubles"], {})
        guest, interpreted, blocks = known["doubles"]
        check("a function of doubles: nothing of its instructions a call is interpreted where most were, in no walk "
              "where there were thousands, and its blocks are long where they were two records",
              (doubles.get("guest"), doubles.get("interpreted"), doubles.get("blocks", ())[:1], doubles.get("why"),
               len(doubles.get("blocks", ())) == 6 and doubles["blocks"][3] >= known["doubles_block_length_at_least"]
               and doubles["blocks"][4] == 0.0),
              (guest, interpreted, (blocks,), {}, True))
        # What these two were left with was their NEON, which the emitter takes since
        # (check_the_neon_a_compiler_writes_for_scalars_runs_in_blocks).
        for name, (guest, interpreted) in known["neon"].items():
            got = said.get(fn[name], {})
            check(f"{name}: nothing of VFP is left to the interpreter, of the {interpreted} of its {guest} instructions "
                  "a call that are",
                  (got.get("guest"), got.get("interpreted"),
                   [cause for cause in got.get("why", {}) if "VFP" in cause]), (guest, interpreted, []))
        if mix_args() is not None:
            r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--bench-mix"], capture_output=True,
                               text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"}, timeout=900)
            line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
            m = re.search(r"; of the (\d+) guest instructions its \d+ slices ran, \d+ ran inside blocks \(\d+\.\d%\) and "
                          r"(\d+) were interpreted \((\d+\.\d)%\); .*?(?:the interpreter walked (\d+) times|the loop asked)",
                          line)
            check("the profile's mix through a session's JIT: hardly any of its instructions are interpreted (none since "
                  "7g), none of them for VFP, and the line says nothing of a block not entered, there being none",
                  (m is not None and int(m[1]) > known["mix_instructions_over"],
                   m is not None and float(m[3]) <= known["mix_interpreted_percent_at_most"],
                   m is not None and int(m[4] or 0) < known["mix_walks_under"], "VFP" in line, "not entered" in line),
                  (True, True, True, False, False))

        # ---- a slice the JIT is not handed, and a block not entered
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench", f"{fn['doubles']}:2"],
                           capture_output=True, text=True, errors="replace", timeout=600,
                           env={**os.environ, "IOS32_ENGINE": "jit", "IOS32_FPWATCH": "1"})
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        check("with IOS32_FPWATCH a session's slices are the interpreter's, and its JIT says how many and why",
              (r.returncode, "compiled 0 blocks" in line, "no slice was run in it" in line,
               re.search(r"; \d+ slices were interpreted because the floats made were watched \(IOS32_FPWATCH\)$",
                         line) is not None), (0, True, True, True))
    rc, out = _jit_faults()
    m = re.search(r"(?m)^  jit-faults, a block not entered: 4 runs of four records of arithmetic on doubles under one "
                  r"JIT, FPSCR's length and stride nought, set, set and nought, (\d+) agree(.*?); instructions walked "
                  r"for a block not entered in each: ([\d, ]+); blocks made by the end of each: ([\d, ]+)$", out)
    check("a block of arithmetic on doubles under one JIT, with FPSCR's length and stride nought, set, set and "
          "nought: entered, not entered and walked -- its four records, counted for that -- twice, and entered "
          "again; one block, made once, and what the two engines leave the same each time",
          (rc, m is not None and (int(m[1]), m[2], m[3], m[4])), (0, (4, "", "0, 4, 4, 0", "1, 1, 1, 1")))
    forms = dict(re.findall(r"(?m)^  arm +(v[a-z]+ [^\n]*?) +guest memory fault at 0x[0-9a-f]+, "
                            r"\d+ instruction\(s\) in; (in a block|the interpreter's record)", out))
    check("a load and a store of a float register and of a run of them are accesses of a block's: eighteen forms, "
          "each faulting in its block and put back to its record, a run of doubles with each word of it the first "
          "over the edge",
          (len(forms), set(forms.values()), sorted(f.split()[0] for f in forms).count("vldr"),
           re.findall(r"(\d+) differ", out)), (18, {"in a block"}, 4, ["0"] * 5))

    # ---- as it is written
    src = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    emit, a64, form = src["emit.rs"], src["a64.rs"], src["form.rs"]
    interp = (ROOT / "rust/crates/ios32-interpreter/src/vfp.rs").read_text()
    # ARMv7's order where the answers are the iPhone's (ios32_ir::answers), and the C++'s, execute()'s,
    # where they are its: the records of --jit-diff and --interpreter-diff are made against it.
    check("each host instruction has its operands where the interpreter has them: a negated product is of rn by "
          "rm, an accumulate the product and then d plus it, VMLS d plus the negated product, VNMLA and VNMLS "
          "the negated d plus the negated product or the product; and where the answers are execute()'s, its "
          "orders -- the product of rm by rn, the product first, VMLS from d",
          ("        FloatArith::Nmul => floating_point::nmul32(a, b),\n" in interp,
           "            FloatArith::Nmul => self.push(two(FloatTwo::Nmul, a, b)),\n" in emit,
           "                floating_point::add32(d, floating_point::mul32(a, b))\n" in interp,
           "            FloatArith::Mla => {\n                self.push(two(FloatTwo::Mul, a, b));\n"
           "                self.push(two(FloatTwo::Add, d, t));\n" in emit,
           "        FloatArith::Mls => floating_point::add32(d, floating_point::nmul32(a, b)),\n" in interp,
           "            FloatArith::Mls => {\n                self.push(two(FloatTwo::Nmul, a, b));\n"
           "                self.push(two(FloatTwo::Add, d, t));\n" in emit,
           "                floating_point::add32(negated32(d), floating_point::nmul32(a, b))\n" in interp,
           "                self.push(A64::FloatOne { op: FloatOne::Neg, size, rd: negated, rn: d });\n"
           "                self.push(two(FloatTwo::Add, negated, t));\n" in emit,
           "        FloatArith::Nmul if !answers::iphone() => floating_point::nmul32(b, a),\n" in interp,
           "            FloatArith::Nmul if !answers::iphone() => self.push(two(FloatTwo::Nmul, b, a)),\n" in emit,
           "        FloatArith::Mls if !answers::iphone() => floating_point::sub32(d, floating_point::mul32(a, b)),\n"
           in interp,
           "            FloatArith::Mls if !answers::iphone() => {\n                self.push(two(FloatTwo::Mul, a, b));\n"
           "                self.push(two(FloatTwo::Sub, d, t));\n" in emit), (True,) * 12)
    check("...the four fused ones are one instruction each, and the three mistakes are the checked emitter's",
          ("            FloatArith::Fma => self.push(three(FloatThree::Madd)),\n" in emit,
           "            FloatArith::Fnms => self.push(three(FloatThree::Nmsub)),\n" in emit,
           "            FloatArith::Add if self.mutated(Mutation::VaddOrder) => self.push(two(FloatTwo::Add, b, a)),\n"
           in emit,
           "            FloatArith::Mla if self.mutated(Mutation::VmlaFused) => self.push(three(FloatThree::Madd)),\n"
           in emit, "        let ordered = self.mutated(Mutation::VcmpUnordered);\n" in emit), (True,) * 5)
    floats = src["floats.rs"]
    check("a float register is a place in the state, written there by every record that writes it; the float "
          "cache keeps beside it which host register holds what a record before left, from v16 up and v4 to v7, "
          "none of them the caller's, and writes nothing back",
          ("pub const D_OFFSET: u32 = offset_of!(Cpu, d) as u32;\n" in a64,
           "pub const fn s_offset(number: u8) -> u32 {\n    D_OFFSET.wrapping_add(((number & 31) as u32) << 2)\n"
           in a64,
           "pub const fn d_offset(number: u8) -> u32 {\n    D_OFFSET.wrapping_add(((number & 31) as u32) << 3)\n"
           in a64, "    pub const F2: V = V(2);\n" in a64,
           "pub const POOL: [u8; 20] = [16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 4, 5, 6, 7];\n"
           in floats,
           "        self.push(A64::StoreFloat { size: Precision::Double, rt: host, offset: d_offset(number) });\n"
           "        self.state.floats.set_d(number, host);\n" in emit,
           "        self.push(A64::StoreFloat { size: Precision::Single, rt: host, offset: s_offset(number) });\n"
           in emit, "RegCache" in a64 or "RegCache" in floats,
           # A load of whole registers is of four at most, and no register the cache follows is v0 to v3.
           "V::F3" in emit, emit.count("V::ALL")), (True,) * 7 + (False,) * 2 + (1,))
    check("a compare leaves FPSCR's flags a byte each and parks the guest's own, which are the host's; the vmrs "
          "after it takes the host's with no word, any other record puts the guest's back first and gathers "
          "FPSCR's four bytes, and so does the block's end",
          ("        let kept = self.state.flags == Flags::InHost;\n        if kept {\n"
           "            self.push(A64::MrsNzcv { rt: X::S2 });\n" in emit,
           "            self.push(A64::StoreByte { rt: X::S0, offset: fp_flag_offset(flag) });\n" in emit,
           "        self.state.parked = kept;\n        self.state.compared = !ordered;\n" in emit,
           "            Flags::InHost if compared => {}\n" in emit,
           "        let takes_them = compared && form == Form::FloatFlags && predicate == Predicate::Always;\n"
           "        if core::mem::take(&mut self.state.parked) && !takes_them {\n"
           "            self.push(A64::MsrNzcv { rt: X::S2 });\n" in emit,
           "        let compared = core::mem::take(&mut self.state.compared);\n" in emit), (True,) * 6)
    check("a block that holds a record FPSCR's length makes several asks before its first word, and answers "
          "that it was not entered: the same records the interpreter steps under a length",
          ("            Vfp::MoveRegister\n            | Vfp::MoveImmediate\n            | Vfp::Add\n" in interp,
           "            Form::FloatMove { .. } | Form::FloatUnary(_) => true,\n"
           "            Form::FloatArith(arith) => arith.steps_under_a_length(),\n" in form,
           "            FloatArith::Fma | FloatArith::Fms | FloatArith::Fnma | FloatArith::Fnms => false,\n" in form,
           "        if form.steps_under_a_length() {\n            self.state.asks = true;\n        }\n" in emit,
           "pub const NOT_ENTERED: u64 = 1 << 33;" in emit, "const LENGTH_AND_STRIDE: u16 = 0x37;" in emit,
           "    cpu.fpscr & 0x0037_0000 != 0\n" in interp,
           # One question of whatever the block asks of FPSCR: its length and stride, its mode, and that the mode
           # is in the host's FPCR.
           emit.index("[A64::BranchIfZero { rt: X::S0, words: 3 }, A64::AnswerNotEntered, A64::Ret].map(A64::encode)")
           < emit.index("        front.extend(SAVED.chunks(2).filter_map(|pair| match *pair {\n")),
          (True,) * 8)
    loop = src["run.rs"].split("#[cfg(test)]")[0]
    check("...which the loop reads only where the answer is already known to be no address, and walks the "
          "block's records for, out of its own words",
          ("                    if answer & A_WAY != 0 {\n" in loop
           and "                    if answer & (NOT_ENTERED | SEE_WAY) == 0 {\n" in loop
           and "                    if answer & NOT_ENTERED != 0 {\n" in loop,
           loop.index("if answer & A_WAY != 0 {") < loop.index("if answer & (NOT_ENTERED | SEE_WAY) == 0 {")
           < loop.index("if answer & NOT_ENTERED != 0 {"),
           "    #[cold]\n    #[inline(never)]\n    #[allow(clippy::too_many_arguments)]\n    unsafe fn unentered(\n"
           in loop, "        unsafe { kept_for_walk(kept, at, LENGTH_SET) };\n" in loop
           # ...unless what it asked was that FPSCR's mode be in the host's FPCR, which is put in there, out of the
           # loop's own words, and the block entered again from the same record with nothing walked.
           and "        if unsafe { fp_mode::pending((*cxp).cpu.fpscr) } {\n"
               "            // SAFETY: as above.\n"
               "            unsafe { fp_mode::live(&mut (*cxp).cpu.fpscr) };\n"
               "            return Ok(Unentered { on: Some(place), left });\n        }\n" in loop,
           "const LENGTH_SET: &Why = &Why::All(Cause::NotEntered);" in loop,
           "        let line = unsafe { walk_line::<false>(cxp, place, u64::from(records)) };\n" in loop),
          (True,) * 6)
    tally = src["tally.rs"]
    state = (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text()
    abi = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    check("a block not entered is a cause of its own, the fourteenth, said only where it is not nought",
          ("        Cause::NotEntered,\n    ];" in tally,
           '            Cause::NotEntered => "a block not entered, with FPSCR\'s length or stride set or its mode not '
           'iOS\'s default",\n' in tally,
           "pub const TALLY_WALKED: usize = 14;\n" in state, "#define IOS32_TALLY_WALKED 14\n" in abi,
           "                if (!st.walked_by[k]) continue;\n" in (ROOT / "core/src/jit.cpp").read_text()),
          (True,) * 5)
    check("what is left of the scalar floating point is a family of five opcodes and one reason",
          ("        Op::VfpTodo | Op::VmrsCore | Op::Vmsr | Op::VcvtFix | Op::VcvtF16 => Form::Interpreter(Family::VfpArithmetic),\n"
           in form,
           "        if rounds_by_fpscr(rec) {\n            return Err(Refused::FpscrRounding);\n        }\n" in emit,
           "            Refused::FpscrRounding => Cause::VfpArithmetic,\n" in tally, "VfpMove" in form),
          (True, True, True, False))
    run_cpp = (ROOT / "core/src/interpreter/run.cpp").read_text()
    hdr = (ROOT / "core/include/ios32/jit.h").read_text()
    check("a slice with the floats watched is not handed to the JIT, and is counted by that",
          ("        !(run_flags_ & IOS32_INTERPRETER_FPWATCH)) {\n" in run_cpp,
           "                                 : !kFuseCmpBranch   ? JitSliceReason::NoFuse\n"
           "                                                     : JitSliceReason::FpWatch);\n" in run_cpp,
           '    R(FpWatch, "the floats made were watched (IOS32_FPWATCH)")\n' in hdr), (True, True, True))
    tests = src["tests.rs"]
    table = tests[tests.index("fn each_floating_point_form_is_the_word_an_assembler_gives() {"):]
    table = table[:table.index("\n}\n")]
    forms = set(re.findall(r"A64::(\w+) \{", a64[a64.index("    LoadWord {") - 200:a64.index("    MrsNzcv {")]))
    forms |= {"AnswerNotEntered"}
    held = set(re.findall(r"A64::(\w+)", table)) | \
        {"FloatTwo" if "two(FloatTwo::" in table else "", "FloatThree" if "three(FloatThree::" in table else "",
         "FloatOne" if "one(FloatOne::" in table else ""}
    check("each floating-point form of a64.rs is held to the word an assembler gives, in both precisions",
          (sorted(forms - held), len(re.findall(r'(?m)^        \(.*, 0x[0-9A-F]{4}_[0-9A-F]{4}, "', table)),
           table.count("assert_eq!(A64::FloatCompareZero {"), table.count("assert_eq!(A64::FloatCompare")),
          ([], 49, 2, 4))
    check("the crate's tests: the operand order of each of the thirteen, in singles and doubles, with the "
          "question in front where the length applies; the moves, the unaries, the conversions and what is "
          "refused; the compare and its vmrs; the accesses with their lines; and the loop's walk of a block not "
          "entered",
          [name in tests + src["run.rs"] for name in (
              "fn floating_point_arithmetic_is_the_hosts_instructions_in_the_interpreters_operand_order() {\n",
              "fn the_moves_the_unaries_and_the_conversions_read_and_write_the_state() {\n",
              "fn a_compare_leaves_fpscrs_flags_and_the_vmrs_after_it_takes_the_hosts() {\n",
              "fn a_float_load_and_store_is_an_access_with_a_line_and_a_block_move_writes_back_last() {\n",
              "fn a_block_that_answers_it_was_not_entered_is_walked_and_counted_for_that() {\n")], [True] * 5)
    probe = (ROOT / "core/host/m32run/probe_interpreter_diff.cpp").read_text()
    check("the oracle's mode calls the block as the loop calls one, and steps what is no block's",
          ("        if (!opt.blocks || !asBlock(rec, &o)) step(*p.in, rec, kAt, &o, &p.check);\n" in probe,
           "        if (answer & IOS32_JIT_NOT_ENTERED) {\n            ++blocks.not_entered;\n            return false;\n"
           in probe, "            const Ios32JitBlock b = ios32_jit_emit(\n" in probe,
           "#define IOS32_JIT_NOT_ENTERED (UINT64_C(1) << 33)\n" in (ROOT / "core/include/ios32/rust/jit.h").read_text()),
          (True,) * 4)
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: the forms, the order, the question a block asks, and how the line reads",
          ("**The scalar floating point.**" in notes, "`NOT_ENTERED`" in notes, "--interpreter-diff --blocks vfp" in notes,
           "a block not entered, with FPSCR's length or stride set" in debugging,
           "the floats made were watched (IOS32_FPWATCH)" in debugging,
           "--interpreter-diff --blocks" in debugging), (True,) * 6)


@tier("local")
def check_the_neon_a_compiler_writes_for_scalars_runs_in_blocks() -> None:
    """The NEON a compiler writes for scalars is the host's own vector instructions in a block, in the interpreter's order.

    With the scalar floating point taken, what a function of singles still
    walked was its NEON: a compiler writes `vadd.f32 d0, d1, d2` for a sum
    of singles as readily as `vadd.f32 s0, s1, s2`, a decoder's transform is
    `vmul.f32` on Q registers, and a matrix's rows are `vld1.32` and
    `vst1.32`. Two functions of the staged image walked a fifth of their
    instructions a call for it, and another a quarter, in a walk every five
    instructions, each of which costs what its records cost the interpreter
    and eighty host instructions more.

    The emitter takes it now, on the host's vector registers: add, subtract
    and multiply of singles on a whole D or Q register; the two accumulates
    as two instructions and the fused pair as one; minimum and maximum as a
    compare and a select; the bits; the sign; the conversions between
    singles and words; VLD1 and VST1 of whole registers, a guest access a
    register with a line; the duplicates, an immediate, a lane to and from
    a core register; and integer lanes of the arithmetic where the record
    is one host instruction however a lane is read. What a NEON instruction
    answers for a NaN, and which, is by the host instruction and the order
    it is given its operands in, and `tests/neon_oracle.txt` is the record
    of what the interpreter answers; so the same cases are run with each
    record as a block of the emitter's (`--interpreter-diff --blocks neon`),
    and answer the record's digests.

    A load of whole registers reads every one before it writes any, as the
    interpreter's does, so a fault at the last has changed none.

    Left to the interpreter: a minimum and a maximum of integer lanes and
    what else the host has no one instruction for; one element loaded or
    stored, and structures of several; and the rest of NEON.

    Held here with `IOS32_FP_MODE=0`, to the record as it was before FPSCR's mode was the host's
    FPCR's (tests/neon_oracle_mode_off.txt): a float lane's NaN is then the one the host
    instruction answers for its operands' order. Under the mode NEON answers ARMv7's standard
    value's and a block with its float arithmetic asks the mode, which tests/checks/fp_mode.py
    holds.
    """
    print("\nthe NEON a compiler writes for scalars runs in blocks")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    oracle = str(ROOT / "tests/neon_oracle_mode_off.txt")
    off = dict(os.environ, IOS32_FP_MODE="0")
    a_group = r"(?m)^neon (.+?): (\d+) cases, [0-9a-f]{16} \(\d+ the Rust's own\): (.*)$"

    # ---- the oracle, through blocks
    def through_blocks(*before: str) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN_JIT), "--interpreter-diff", "--blocks", *before, "neon", oracle],
                           capture_output=True, text=True, timeout=600, env=off)
        return r.returncode, r.stdout + r.stderr
    rc, out = through_blocks()
    groups = re.findall(a_group, out)
    m = re.search(r"interpreter-diff neon: (\d+) groups, 0 encodings the lowering would not take, \d+ of the cases "
                  r"from the Thumb encoding, 0 of whose records are not the ARM one's, through blocks: (\d+) cases "
                  r"ran as a compiled block, (\d+) were walked because the block was not entered \(FPSCR's length or "
                  r"stride[^)]*\), (\d+) were the interpreter's because the emitter takes no form of the record "
                  r"\(([^)]*)\), all as the record holds; (\d+) runs", out)
    check("every case of tests/neon_oracle.txt, its record run as a block the emitter makes of it alone, answers "
          "the record's 484 digests",
          (rc, len(groups), {said for _, _, said in groups}), (0, 484, {"the record's"}))
    check("...294,186 of the 729,615 as a compiled block (204,386 until unit 7j took the rest of NEON a guest on a "
          "phone was counted walking for), none walked for FPSCR's length, which no NEON record asks about, and "
          "435,429 the interpreter's",
          m is not None and (int(m[1]), int(m[2]), int(m[3]), int(m[4]), int(m[6])),
          (484, 294186, 0, 435429, 729615))
    left = {op: int(n) for op, n in re.findall(r"(\w+) (\d+)", m[5])} if m else {}
    taken = ("VN_ADD", "VN_SUB", "VN_MUL", "VN_MLA", "VN_MLS", "VN_FMA", "VN_FMS", "VN_MIN", "VN_MAX", "VN_MOV",
             "VN_AND", "VN_ORR", "VN_EOR", "VN_BIC", "VN_NEG", "VN_ABS", "VN_CVT", "VN_LD1", "VN_ST1", "VN_MOVI",
             "VN_DUP", "VN_DUP_LANE", "VN_TO_CORE", "VN_FROM_CORE") + _NEON_REST_TAKEN
    elements = ("VN_LD1_DUP", "VN_LD1_LANE", "VN_ST1_LANE")
    check("...by opcode: of the forty-one the emitter takes, the minimum and the maximum of integer lanes, "
          "12,320 cases, structures of three and four, 2,332, and a transpose of registers that overlap, 136; of "
          "NEON's loads and stores the three that move one element, 540; and the rest of NEON, 420,101 -- so a "
          "form that stopped being compiled does not pass as compiled",
          ({op: left[op] for op in taken if op in left}, sum(left.get(op, 0) for op in elements),
           sum(n for op, n in left.items() if op not in taken and op not in elements), len(left)),
          ({"VN_MIN": 6160, "VN_MAX": 6160, "VN_LDN": 1166, "VN_STN": 1166, "VN_TRN": 136}, 540, 420101, 70))
    record = [l for l in (ROOT / "tests/neon_oracle_mode_off.txt").read_text().splitlines()
              if l and not l.startswith("#")]
    check("...the record's last line, of what a memory watch was told, is not made through blocks: the 484 are "
          "the groups",
          (len(record), record[-1].startswith("what else two engines were compared by "),
           any(name.startswith("what else") for name, _, _ in groups)), (485, True, False))
    whole = {name: int(cases) for name, cases, _ in groups}
    check("...and the groups of singles on whole registers, of the bits, of the conversions, of whole registers "
          "to and from memory and of the duplicates are all among what ran as a block",
          [name for name in ("VN_ADD.f32", "VN_SUB.f32", "VN_MUL.f32", "VN_MLA.f32", "VN_MLS.f32", "VN_FMA.f32",
                             "VN_MAX.f32", "VN_MIN.f32", "VN_MLA.f32 by scalar", "VN_ADD.i64", "VN_MLA.i8")
           if name not in whole], [])
    for mutation, moved in (("vn-lane-kind", {"VN_ADD.f32"}), ("vn-mla-fused", {"VN_MLA.f32", "VN_MLA.f32 by scalar"}),
                            ("vn-max-nan", {"VN_MAX.f32"})):
        rc, out = through_blocks("--jit-mutate", mutation)
        wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
        check(f"the emitter told to commit {mutation} answers other digests for {' and '.join(sorted(moved))}, and "
              "for no other group", (rc, wrong), (1, moved))
    for mutation in _FLOAT_MUTATIONS:
        rc, out = through_blocks("--jit-mutate", mutation)
        check(f"...and a mistake of the scalar forms, {mutation}, moves no group of NEON's",
              (rc, [name for name, _, said in re.findall(a_group, out) if said != "the record's"]), (0, []))

    # ---- what runs
    # The image's two functions of NEON on D registers, and what they and the profile's mix come to, are the
    # overlay's.
    known = fixture_values("check_the_neon_a_compiler_writes_for_scalars_runs_in_blocks")
    fn = known and _functions("neon_sixth", "neon_quarter")
    if fn:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench-jit", f"{fn['neon_sixth']}:20",
                            "--bench-jit", f"{fn['neon_quarter']}:20"], capture_output=True, text=True, timeout=600)
        said = _bench_counts(re.sub(r"\033\[[0-9;]*m", "", r.stdout))
        form, fields = "another form of an opcode the emitter takes", "a bit field, a doubleword transfer or a long multiply"
        wanted = {fn[name]: (guest, interpreted, {}, tuple(blocks))
                  for name, (guest, interpreted, blocks) in known["wanted"].items()}
        check("two functions whose arithmetic is NEON on D registers: none of their instructions a call are "
              "interpreted where a fifth and a quarter were, in fewer and longer blocks than they were walked between "
              "(and fewer still since unit 7g took the first's long multiply, and unit 7k its shift with the flags "
              "and the second's table branch)",
              {f: (s["guest"], s["interpreted"], s["why"], s["blocks"]) for f, s in said.items()}, wanted)
        if mix_args() is not None:
            r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--bench-mix"], capture_output=True,
                               text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"}, timeout=900)
            line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
            m = re.search(r"; of the (\d+) guest instructions its \d+ slices ran, \d+ ran inside blocks \(\d+\.\d%\) and "
                          r"(\d+) were interpreted \((\d+\.\d)%\); ", line)
            check("the profile's mix through a session's JIT: nothing is interpreted, where a shift by a register and the "
                  "long forms were until unit 7g took them; and the line says nothing of a walk, of NEON or of VFP, "
                  "there being none walked",
                  (m is not None and int(m[1]) > known["mix_instructions_over"], m is not None and (int(m[2]), m[3]),
                   "the interpreter walked" in line, "NEON" in line, "VFP" in line), (True, (0, "0.0"), False, False, False))

    # ---- the accesses
    rc, out = _jit_faults()
    forms = dict(re.findall(r"(?m)^  arm +(v(?:ld|st)1\.\d+ [^\n]*?) +guest memory fault at 0x[0-9a-f]+, "
                            r"\d+ instruction\(s\) in; (in a block|the interpreter's record)", out))
    check("a load and a store of whole NEON registers are accesses of a block's: nine forms -- one to four "
          "registers, the base alone, moved past them and moved by a register, from a base the block wrote and "
          "with no compare before -- each faulting in its block and put back to its record, with each word of "
          "it the first over the edge",
          (rc, len(forms), set(forms.values()), sorted(f.split()[0][:4] for f in forms).count("vld1"),
           re.findall(r"(\d+) differ", out)), (0, 9, {"in a block"}, 5, ["0"] * 5))
    check("...139 forms in all, 1,045 runs, and none differs",
          (re.findall(r"runs of (\d+) forms", out), sum(int(n) for n in re.findall(r": (\d+) runs of \d+ forms", out))),
          (["139"] * 5, 1045))

    # ---- as it is written
    src = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    emit, a64, form_rs, tally = src["emit.rs"], src["a64.rs"], src["form.rs"], src["tally.rs"]
    interp = (ROOT / "rust/crates/ios32-interpreter/src/neon.rs").read_text()
    check("each host instruction has its operands where the interpreter has them: a sum and a product the first "
          "operand first, an accumulate the product and then the accumulator plus it or less it, the fused pair "
          "the second factor first",
          ("        Arith::Add => simd::fadd(n, m),\n" in interp,
           "                self.push(two(VectorTwo::Fadd, t, n, m));\n" in emit,
           "        Arith::Mla => simd::fadd(cx.cpu.vector(rec.rd, width)?, simd::fmul(n, m)),\n" in interp,
           "                self.push(two(VectorTwo::Fmul, t, n, m));\n"
           "                self.push(two(VectorTwo::Fadd, t, d, t));\n" in emit,
           "        Arith::Mls => simd::fsub(cx.cpu.vector(rec.rd, width)?, simd::fmul(n, m)),\n" in interp,
           "                self.push(two(VectorTwo::Fmul, t, n, m));\n"
           "                self.push(two(VectorTwo::Fsub, t, d, t));\n" in emit,
           "        Arith::Fma => simd::fmla(cx.cpu.vector(rec.rd, width)?, m, n),\n" in interp,
           "                self.push(copy(d));\n                self.push(two(VectorTwo::Fmla, t, m, n));\n" in emit,
           "                self.push(copy(d));\n                self.push(two(VectorTwo::Fmls, t, m, n));\n" in emit),
          (True,) * 9)
    check("...a maximum and a minimum the host's fmax and fmin, ARM's FPMax and FPMin, where the answers are the "
          "iPhone's, and where they are execute()'s a compare and a select that answer the second operand unless "
          "the first is greater, or less; and the three mistakes are the checked emitter's",
          ("        Arith::Max if ios32_ir::answers::iphone() => simd::fmax(n, m),\n" in interp
           and "            (true, VectorArith::Max) if answers::iphone() => {\n"
           "                self.push(two(VectorTwo::Fmax, t, n, m));\n" in emit,
           "        Arith::Max => simd::select(simd::fcmgt(n, m), n, m),\n" in interp,
           "        Arith::Min => simd::select(simd::fcmgt(m, n), n, m),\n" in interp,
           "            (true, VectorArith::Max) => {\n                self.push(two(VectorTwo::Fcmgt, t, n, m));\n"
           "                self.push(two(VectorTwo::Bsl, t, n, m));\n" in emit,
           "            (true, VectorArith::Min) => {\n                self.push(two(VectorTwo::Fcmgt, t, m, n));\n"
           "                self.push(two(VectorTwo::Bsl, t, n, m));\n" in emit,
           "            (true, VectorArith::Add) if self.mutated(Mutation::VnLaneKind) => {\n" in emit,
           "            (true, VectorArith::Mla) if self.mutated(Mutation::VnMlaFused) => {\n"
           "                self.push(copy(d));\n"
           "                self.push(two(VectorTwo::Fmla, t, n, m));\n" in emit,
           "            (true, VectorArith::Max) if self.mutated(Mutation::VnMaxNan) => {\n"
           "                self.push(two(VectorTwo::Fcmgt, t, m, n));\n"
           "                self.push(two(VectorTwo::Bsl, t, m, n));\n" in emit), (True,) * 8)
    check("a D operand is loaded with nought above it and its low half stored, a Q operand is sixteen bytes of "
          "the state by the unscaled form where that reaches, and one named by the last D register is refused",
          ("            Span::D => self.push(A64::LoadFloat { size: Precision::Double, rt, offset }),\n"
           "            Span::Q if offset < 256 => self.push(A64::LoadQ { rt, offset }),\n" in emit,
           "            Span::D => self.push(A64::StoreFloat { size: Precision::Double, rt, offset }),\n"
           "            Span::Q if offset < 256 => self.push(A64::StoreQ { rt, offset }),\n" in emit,
           "            Span::Q if number & 31 == 31 => Err(Refused::Vector),\n" in emit,
           "        self.d.get(index(r)..).and_then(|rest| rest.first_chunk()).ok_or(Leave::Unmade)\n"
           in (ROOT / "rust/crates/ios32-interpreter/src/vector.rs").read_text()), (True,) * 4)
    check("a load of whole registers makes every access before it writes a register of the state, as the "
          "interpreter's reads everything before it writes any; and the base is written after them",
          ("                (Transfer::Load, true) => {\n                    let mut held = [0u64; 32];\n" in interp,
           "                self.guest_float(true, Precision::Double, *slot, addr);\n" in emit,
           emit.index("                self.guest_float(true, Precision::Double, *slot, addr);\n")
           < emit.index("                self.fp_set_d(first.wrapping_add(i), host);\n")
           < emit.index("                None => self.add_const(base, rn, i64::from(rec.shift_amt).wrapping_mul(8)),\n"),
           "    pub const F3: V = V(3);\n" in a64, "V(4)" in a64, "RegCache" in a64),
          (True, True, True, True, False, False))
    body = form_rs[form_rs.index("pub const fn form(op: Op) -> Form {"):]
    body = body[:body.index("\n}\n")]
    check("forty-one opcodes of NEON have a form of their own (twenty-four until unit 7j), three of its loads and "
          "stores are a family the interpreter keeps, and what is refused for its lanes is counted by the opcode's "
          "family: as NEON's, or as other NEON for what unit 7j took",
          (len(re.findall(r"Op::Vn\w+ => Form::(?:Vector\w+|LaneToCore|CoreToLane)", body)),
           "        Op::VnLd1Dup | Op::VnLd1Lane | Op::VnSt1Lane => Form::Interpreter(Family::Neon),\n" in body,
           "            Refused::Vector => Cause::of_opcode(op),\n" in tally,
           "            | Form::VectorStructures { .. } => Cause::NeonRest,\n" in tally,
           '            Refused::Vector => "NEON lanes or operands the host has no one instruction for",\n' in emit),
          (41, True, True, True, True))
    tests = src["tests.rs"]
    table = tests[tests.index("fn each_neon_form_is_the_word_an_assembler_gives() {"):]
    table = table[:table.index("\n}\n")]
    forms = set(re.findall(r"(?m)^    (\w+) \{", a64[a64.index("    LoadQ {"):a64.index("    /// `movz x0, #3, lsl #32`")]))
    held = set(re.findall(r"A64::(\w+)", table)) | {"Vector" if "two(VectorTwo::" in table else "",
                                                     "VectorInt" if "int(VectorInt::" in table else "",
                                                     "VectorOne" if "one(VectorOne::" in table else "",
                                                     "VectorSign" if "sign(VectorSign::" in table else "",
                                                     "DupLane" if "lane(Lanes::" in table else ""}
    kinds = ("VectorTwo", "VectorInt", "VectorOne", "VectorSign", "Permute", "Reverse", "Widen", "Narrow", "NarrowShift")
    ops = {kind: set(re.findall(r"(?m)^    (\w+),$", a64[a64.index(f"pub enum {kind} {{"):].split("\n}\n")[0]))
           for kind in kinds}
    # Twenty-two forms: the five the float cache added (unit 7m) are among them, and three of their cases are
    # written over several lines, which the count of one-line cases leaves out.
    check("each NEON form of a64.rs is held to the word an assembler gives, every operation of each among them",
          (sorted(forms - held), len(forms),
           {kind: sorted(names - set(re.findall(kind + r"::(\w+)", table))) for kind, names in ops.items()},
           len(re.findall(r'(?m)^        \(.*, 0x[0-9A-F]{4}_[0-9A-F]{4}, "', table))),
          ([], 22, {kind: [] for kind in kinds}, 119))
    check("the crate's tests: the order of each of the nine on singles, on D and on Q registers; integer lanes "
          "where they are one host instruction and what is refused; the bits, the sign and the conversions; a "
          "load that reads every register before it writes any, with its lines; and what is spread and a lane "
          "to and from a core register",
          [name in tests for name in (
              "fn neon_arithmetic_on_singles_is_the_hosts_instructions_in_the_interpreters_order() {\n",
              "fn neon_on_integer_lanes_is_taken_where_it_is_one_host_instruction() {\n",
              "fn the_bits_the_sign_and_the_conversions_of_neon_read_and_write_the_state() {\n",
              "fn a_neon_load_reads_every_register_before_it_writes_any_and_each_is_an_access_with_a_line() {\n",
              "fn what_neon_spreads_to_every_lane_and_a_lane_to_and_from_a_core_register() {\n")], [True] * 5)
    probe = (ROOT / "core/host/m32run/probe_interpreter_neon.cpp").read_text()
    check("the NEON oracle's mode runs its cases as the scalar one's are run, and says what its blocks came to",
          ("struct Run : vfpcases::Run {\n" in probe, "        return std::string(b) + run.blocksSaid();\n" in probe),
          (True, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: the forms, the order, the load that reads before it writes, and how to run the oracle",
          ("**The NEON a compiler writes for scalars.**" in notes, "`Refused::Vector`" in notes,
           "*A load reads every register before it writes any.*" in notes,
           "--interpreter-diff --blocks neon" in notes, "--interpreter-diff --blocks neon" in debugging),
          (True,) * 5)


@tier("local")
def check_the_rest_of_neon_by_census_runs_in_blocks() -> None:
    """What a guest on a phone still walked for other NEON is the host's own instructions in a block, held to what the interpreter answered before it changed.

    A session on a phone walked some per cent of its instructions for NEON the
    emitter took no form of: a video decoder's motion compensation and inverse
    transform and an audio decoder's transform, by the census of unit 7j --
    the rounding halving add, the widening adds and multiplies, the rounding
    and saturating narrows, the rounding shift, the permutes and structures
    of two. The interpreter answers each with the host's own instructions now,
    and a block takes each with the same ones. tests/neon_edges_oracle.txt
    is what the interpreter answered at their edges before any arm changed
    (check_what_the_neon_edges_answer_is_on_record); here every case of it is
    run with its record as a block of the emitter's, alone, and held to the
    same digests, with what the emitter takes no form of stepped and said by
    opcode.
    """
    print("\nthe rest of NEON, by census, runs in blocks")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    oracle = str(ROOT / "tests/neon_edges_oracle.txt")
    a_group = r"(?m)^neon-edges (.+?): (\d+) cases, [0-9a-f]{16} \(\d+ the Rust's own\): (.*)$"

    def through_blocks(*before: str, mode: str = "neon-edges", record: str = oracle) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN_JIT), "--interpreter-diff", "--blocks", *before, mode, record],
                           capture_output=True, text=True, timeout=600)
        return r.returncode, r.stdout + r.stderr
    rc, out = through_blocks()
    groups = re.findall(a_group, out)
    m = re.search(r"through blocks: (\d+) cases ran as a compiled block, (\d+) were walked because the block was "
                  r"not entered \(FPSCR's length or stride[^)]*\), (\d+) were the interpreter's because the emitter takes "
                  r"no form of the record \(([^)]*)\), all as the record holds; (\d+) runs", out)
    check("every case of tests/neon_edges_oracle.txt, its record run as a block the emitter makes of it alone, "
          "answers the record's 233 digests: 24,907 of the 25,225 as a compiled block, and 318 the interpreter's -- "
          "one element loaded or stored, and the transposes of one register with itself",
          (rc, len(groups), {said for _, _, said in groups},
           m is not None and (int(m[1]), int(m[2]), int(m[3]), int(m[5])),
           m is not None and dict((op, int(n)) for op, n in re.findall(r"(\w+) (\d+)", m[4]))),
          (0, 233, {"the record's"}, (24907, 0, 318, 25225), {"VN_LD1_DUP": 87, "VN_ST1_LANE": 201, "VN_TRN": 30}))
    moves = {"vn-rhadd-sign": {"VN_RHADD"}, "vn-permute-halves": {"VN_UZP", "VN_ZIP", "VN_TRN"},
             "vn-widen-sign": {"VN_ADDL", "VN_ADDW", "VN_MULL", "VN_MLAL", "VN_MLSL"},
             "vn-narrow-round": {"VN_RSHR", "VN_RSHRN", "VN_QRSHRN"}, "vn-structure-members": {"VN_LDN", "VN_STN"}}
    moved = {}
    for mutation in _NEON_REST_MUTATIONS:
        for mode, record in (("neon-edges", oracle), ("neon", str(ROOT / "tests/neon_oracle.txt"))):
            rc, said = through_blocks("--jit-mutate", mutation, mode=mode, record=record)
            wrong = {l.split(":")[0].split()[1].split(".")[0] for l in said.splitlines()
                     if l.startswith(mode + " ") and l.endswith(": NOT THE RECORD'S ANSWER")}
            moved[(mutation, mode)] = (rc, wrong == moves[mutation])
    check("each of the five mistakes of the emitter's forms of unit 7j answers other digests in the groups of its own "
          "opcodes, and of no other, in the edges' record and in NEON's own",
          moved, {key: (1, True) for key in moved})
    for mutation in _NEON_MUTATIONS + _FLOAT_MUTATIONS:
        rc, said = through_blocks("--jit-mutate", mutation)
        check(f"...and a mistake of the forms before, {mutation}, moves no group of the edges'", rc, 0)

    rc, out = _jit_faults()
    forms = dict(re.findall(r"(?m)^  arm +(v(?:ld|st)2\.\d+ [^\n]*?) +guest memory fault at 0x[0-9a-f]+, "
                            r"\d+ instruction\(s\) in; (in a block|the interpreter's record)", out))
    check("structures of two are accesses of a block's: five forms -- two registers and four, the base alone, "
          "moved past them and moved by a register -- each faulting in its block and put back to its record",
          (rc, len(forms), set(forms.values())), (0, 5, {"in a block"}))

    src = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    emit, tests = src["emit.rs"], src["tests.rs"]
    structures = emit[emit.index("    fn vector_structures("):]
    structures = structures[:structures.index("\n    }\n")]
    check("a permute reads both registers before it writes either, the first first; a pass of a structure load "
          "makes its two accesses before it writes a register",
          ("        self.load_vector(span, a, rec.rd);\n        self.load_vector(span, b, rec.rm);\n" in emit,
           "        self.store_vector(span, made, rec.rd);\n        self.push(A64::Permute { op: second," in emit,
           structures.index("self.guest_float(true, Precision::Double, high, addr);")
           < structures.index("self.store_vector(Span::D, made, one);")), (True, True, True))
    check("the crate's tests: each form's words in the interpreter's order, and what is refused",
          "fn the_rest_of_neon_a_phone_game_walked_is_the_hosts_instructions_in_the_interpreters_order() {\n" in tests,
          True)
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say it: the census, the forms, what is held to and where",
          ("**The rest of NEON, by census (unit 7j).**" in notes, "`tests/neon_edges_oracle.txt`" in notes,
           "`vn-structure-members`" in notes), (True, True, True))


@tier("local")
def check_the_forms_a_managed_runtimes_code_is_made_of_run_in_blocks() -> None:
    """What tests/integer_oracle.txt holds of the integer forms a block JIT makes by hand, through blocks.

    A managed runtime's code -- Mono's, which a Unity game of the era is --
    is made of what a compiler for C seldom writes: a shift by a register,
    as an instruction (`lsr r0, r1, r2`) and as operand two (`and r0, r1,
    r2, lsl r3`), the bit fields, a load and a store of two words, a call
    under a condition (`blne`), the long multiplies. The record of what the
    interpreter answers for each of them, at its edges, is
    tests/integer_oracle.txt (check_what_the_integer_forms_a_block_jit_
    makes_by_hand_answer_is_on_record); here every case of it is run with
    its record as a block of the emitter's, alone, and held to the same
    digests, and what the emitter takes no form of is stepped and said by
    opcode -- so that a form that stopped being compiled does not pass as
    one compiled.

    The first thing it showed was a mistake of a form the emitter already
    took: `bxne pc` -- a branch under a condition that leaves by the pc's
    value -- left for the flags' word, which the block's end gathers through
    the register the pc was in. The flags are brought to the host's before
    the pc is read now, as an ADC's are.
    """
    print("\nthe forms a managed runtime's code is made of run in blocks")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    oracle = str(ROOT / "tests/integer_oracle.txt")
    a_group = r"(?m)^integer (.+?): (\d+) cases, [0-9a-f]{16} \(\d+ the Rust's own\): (.*)$"

    def through_blocks(*before: str) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN_JIT), "--interpreter-diff", "--blocks", *before, "integer", oracle],
                           capture_output=True, text=True, timeout=600)
        return r.returncode, r.stdout + r.stderr
    rc, out = through_blocks()
    groups = re.findall(a_group, out)
    m = re.search(r"interpreter-diff integer: (\d+) groups, 0 encodings the lowering would not take, \d+ of the "
                  r"cases from the Thumb encoding, \d+ of records made here, through blocks: (\d+) cases ran as a "
                  r"compiled block, (\d+) were walked because the block was not entered \(FPSCR's length or "
                  r"stride[^)]*\), (\d+) were the interpreter's because the emitter takes no form of the record "
                  r"\(([^)]*)\), all as the record holds; (\d+) runs", out)
    check("every case of tests/integer_oracle.txt, its record run as a block the emitter makes of it alone, "
          "answers the record's 240 digests",
          (rc, len(groups), {said for _, _, said in groups}), (0, 240, {"the record's"}))
    left = {op: int(n) for op, n in re.findall(r"(\w+) (\d+)", m[5])} if m else {}
    check("...157,119 of the 157,611 as a compiled block -- the shifts by a register, as instructions and as "
          "operand two, every bit field, the transfers of two words but of registers that are no pair, the calls "
          "and the branches by a register under every condition and none, the long multiplies but into one "
          "register, the shifts with the flags by a constant and by a register, the logical operations and the "
          "tests with the flags whose carry is the shifter's, the sums of a rotated register, and the table "
          "branches under no condition -- and the rest the interpreter's, by opcode",
          m is not None and (int(m[2]), int(m[3]), int(m[4]), int(m[6])), (157119, 0, 492, 157611))
    check("...which is every form of the record but those: the pairs and the long multiplies the encodings have "
          "no word for, and the table branches under a condition, which leave by a value the block takes under "
          "none, 492 cases",
          left, {"LDRD": 16, "SMLAL": 6, "SMULL": 6, "STRD": 4, "TBB": 224, "TBH": 224, "UMLAL": 6, "UMULL": 6})
    rc, out = through_blocks("--jit-mutate", "table-entry")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("the emitter told to commit table-entry -- a table branch that goes past the record by its entry, not "
          "twice it -- answers other digests for the four groups of the two by a register and of the pc, and for "
          "no other",
          (rc, wrong), (1, {f"{op} {how}" for op in ("TBB", "TBH") for how in ("by a register", "of the pc")}))
    record = [l for l in (ROOT / "tests/integer_oracle.txt").read_text().splitlines() if l and not l.startswith("#")]
    check("...the record's last line, of what a memory watch was told, is not made through blocks: the 240 are "
          "the groups",
          (len(record), record[-1].startswith("what else two engines were compared by "),
           any(name.startswith("what else") for name, _, _ in groups)), (241, True, False))
    # The groups a shift by a register that is no rotation is run in as a block: a shift with no flags, as an
    # instruction and as operand two of anything but a logical operation or a test with them.
    names = [name for name, _, _ in groups]
    shifted = {g for g in names if re.search(r"(?i)\b(lsl|lsr|asr) by a register", g)}
    shifted |= {g for g in names if "another operand's" in g or g == "AND, by a register, under a condition"}
    rc, out = through_blocks("--jit-mutate", "shift-32")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("the emitter told to commit shift-32 -- a shift by a register left as the host makes it, by thirty-two "
          "the value back -- answers other digests for the 94 groups such a shift is compiled in, with the flags "
          "since unit 7k, and for no other",
          (rc, len(wrong), wrong == shifted), (1, 94, True))
    rc, out = through_blocks("--jit-mutate", "shift-carry")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("the emitter told to commit shift-carry -- a shift with the flags that leaves C as it was -- answers "
          "other digests for the sixteen groups of a shift with the flags, by a constant and by a register, and "
          "for no other",
          (rc, wrong), (1, {f"{op} by a {by}, with the flags{s}" for op in ("LSL", "LSR", "ASR", "ROR")
                            for by in ("constant", "register") for s in ("", ", under a condition")}))
    shifts = ("lsl", "lsr", "asr", "ror")
    rc, out = through_blocks("--jit-mutate", "logic-carry")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("the emitter told to commit logic-carry -- a logical operation or a test with the flags that leaves C "
          "as it was, its operand two a shifted register -- answers other digests for the 58 groups of such an "
          "operand, by a constant and by a register, and for no other",
          (rc, wrong),
          (1, {f"{op}, {kind} by a {by}, with the flags" for op in ("AND", "EOR", "ORR", "BIC", "MVN")
               for kind in shifts for by in ("constant", "register")}
              | {f"{op}, {kind} by a constant, with the flags" for op in ("TST", "TEQ") for kind in shifts}
              | {f"{op}, {kind} by a register" for op in ("TST", "TEQ") for kind in shifts}
              | {"AND, with the flags, under a condition", "TST, with the flags, under a condition"}))
    rc, out = through_blocks("--jit-mutate", "rotated-imm")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("...rotated-imm -- a rotated constant's carry forgotten -- for the constants' eight groups and the one "
          "under a condition, and for no other",
          (rc, wrong), (1, {f"{op}, a constant, with the flags" for op in ("AND", "EOR", "TST", "TEQ", "ORR", "BIC",
                                                                          "MVN", "MOV")}
                        | {"EOR, with the flags, under a condition"}))
    rc, out = through_blocks("--jit-mutate", "sum-ror")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("...and sum-ror -- a sum of a rotated register made of the register as it was -- for the sums, the "
          "differences and the compares that fold their operand, and not the four that take it flattened",
          (rc, wrong), (1, {"ADD, ror by a constant", "ADD, ror by a constant, with the flags",
                            "SUB, ror by a constant", "SUB, ror by a constant, with the flags",
                            "CMP, ror by a constant", "CMN, ror by a constant"}))

    rc, out = through_blocks("--jit-mutate", "call-links")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("the emitter told to commit call-links -- lr written by a call under a condition whether or not it is "
          "made -- answers other digests for the calls under a condition, to an address and through a register, "
          "and for no other group",
          (rc, wrong), (1, {"BL under a condition", "BLX_REG under a condition"}))
    rc, out = through_blocks("--jit-mutate", "long-high")
    wrong = {name for name, _, said in re.findall(a_group, out) if said != "the record's"}
    check("the emitter told to commit long-high -- a long multiply's second register given the low word -- "
          "answers other digests for the four's twelve groups that are compiled, and for no other",
          (rc, wrong), (1, {f"{op}{s}" for op in ("UMULL", "UMLAL", "SMULL", "SMLAL")
                            for s in ("", ", with the flags", " under a condition")}))

    # ---- two words, faulting: each word of the twenty forms the first over the edge in turn
    rc, out = _jit_faults()
    pairs = dict(re.findall(r"(?m)^  arm +((?:ld|st)rd\S* [^\n]*?) +guest memory fault at 0x[0-9a-f]+, \d+ "
                            r"instruction\(s\) in; (in a block|the interpreter's record)", out))
    check("a load and a store of two words are two accesses of a block's, each with the record's line: twenty forms "
          "-- each way of addressing them, the base or the index one of the pair, a base the block wrote, under a "
          "condition and with no compare before -- each faulting in its block with each word the first over the "
          "edge, and nothing differs",
          (rc, len(pairs), set(pairs.values()), re.findall(r"(\d+) differ", out)),
          (0, 20, {"in a block"}, ["0"] * 5))

    def faults_by(mutation: str) -> tuple[int, list[str]]:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--mutate", mutation, "--jit-faults"],
                           capture_output=True, text=True, timeout=900)
        said = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return r.returncode, sorted({m.split("  ")[0] for m in re.findall(r"(?m)^  arm +(.*?); DIFFERS$", said)})
    check("the emitter told to commit ldrd-base -- the first word put straight in the base -- differs wherever the "
          "base is the first of the pair, at the second word over the edge: the base's home is what a fault there "
          "is put back from, whoever wrote it",
          faults_by("ldrd-base"), (1, ["ldrd r0, r1, [r0]", "ldrd r8, r9, [r8, #8]", "ldrd r8, r9, [r8]"]))
    rc, differ = faults_by("ldrd-second")
    check("...and ldrd-second -- the second access given the line of the record after it -- in all twenty, the "
          "record going on with its second word not moved",
          (rc, len(differ), all(f.startswith(("ldrd", "strd")) for f in differ)), (1, 20, True))


@tier("local")
def check_a_block_counts_itself_and_one_that_branches_to_its_own_start_goes_round() -> None:
    """A block counts itself, and one whose last record branches to its first goes round inside itself.

    What a block costs is the way to it: the loop pays some 120 host
    instructions around a block it arrives at. A loop of the guest's that is
    one block -- a byte copy of six instructions whose last branches to its
    first -- paid that a turn: the block left, the loop arrived where it had
    just left for, found the same block and entered it.

    A block is handed what is left of the slice in a register (x1) and hands
    it back less what it ran, beside where the guest goes next; and it adds
    its records to the state's count of instructions and its compares
    answered with their branch to the count of those, in its own words. The
    loop asks one thing of a block, before it enters it: that what is left
    is enough. That is what a block that goes to another will ask of the
    other, and here the other is itself: after its last record such a block
    takes a turn off what is left and branches back to its first unless that
    is less than nought -- three words, with the guest's registers and flags
    in the host's from turn to turn and nothing written to memory. On its
    way out it counts what its turns ran, by what is left.

    It goes round only where the arrival the branch would make is one the
    loop takes itself and answers with the block's own first record, which
    is asked of the state when the block is made. A fault in a later turn
    puts back every register the block writes, a turn before having written
    it, and counts the turns before: how many is read off what is left. And
    a turn is a block entered in what a JIT says of itself, said apart.
    """
    print("\na block counts itself, and one that branches to its own start goes round inside")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    rust = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    loop, tests = rust["run.rs"].split("#[cfg(test)]")[0], rust["run.rs"].split("#[cfg(test)]")[1]
    emit, a64 = rust["emit.rs"], rust["a64.rs"]
    abi_h = (ROOT / "core/include/ios32/rust/jit.h").read_text()
    interp = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    state = (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text()
    layout = (ROOT / "core/include/ios32/rust/interpreter_layout.def").read_text()

    # ---- as it is written
    check("a block is a function of the state, what is left of the slice and the window's base, and answers where "
          "the guest goes next and what is left then: on both sides of the ABI",
          ("pub struct Entry(unsafe extern \"C\" fn(state: *mut Interpreter, left: u64, base: *mut u8) -> Answer);\n"
           in loop, "#[repr(C)]\n#[derive(Clone, Copy, PartialEq, Eq, Debug)]\npub struct Answer {\n    pub next: u64,\n"
           "    pub left: u64,\n}\n" in loop,
           "typedef struct Ios32JitAnswer {\n    uint64_t next;\n    uint64_t left;\n} Ios32JitAnswer;\n" in abi_h,
           "typedef Ios32JitAnswer (*Ios32JitEntry)(Ios32Interpreter* state, uint64_t left, uint8_t* base);\n" in abi_h,
           "reinterpret_cast<Ios32JitEntry>(" in (ROOT / "core/host/m32run/probe_interpreter_diff.cpp").read_text()),
          (True,) * 5)
    check("what is left has a register of its own, the second argument, so that it is handed back where it lies; "
          "the window's base is the third, and the guest's registers begin after the three a block computes in",
          ("    pub const LEFT: X = X(1);\n" in a64, "    pub const BASE: X = X(2);\n" in a64,
           "    pub const S0: X = X(3);\n    pub const S1: X = X(4);\n    pub const S2: X = X(5);\n" in a64,
           "    [x(6), x(7), x(8), x(9), x(10), x(11), x(12), x(13), x(14), x(15), x(16), x(17), x(19), x(20), x(21)]\n"
           in rust["cache.rs"],
           "pub const SAVED: [X; 4] = [X::pool(19), X::pool(20), X::pool(21), X::P0];\n" in rust["cache.rs"]),
          (True,) * 5)
    check("the counts a block keeps are words of the state, each at its offset, and the forms that touch them are "
          "of sixty-four bits and touch no flag",
          ("pub enum Count {\n    Steps,\n    FusedPairs,\n    TurnsFrom,\n    Turns,\n    TurnsCut,\n" in a64,
           "            Count::Turns => offset_of!(Interpreter, tally).wrapping_add(offset_of!(Tally, turns)),\n" in a64,
           "            A64::LoadCount { rt, count } => 0xF940_0000 | ((count.offset() / 8) << 10) | n(X::CPU) | d(rt),\n"
           in a64, "            A64::LeaveIfNegative { rt, words } => 0xB7F8_0000 | (((words as u32) & 0x3FFF) << 5)"
           " | d(rt),\n" in a64,
           re.findall(r"A64::Count\w+ \{[^}]*flags", a64)), (True, True, True, True, []))
    check("the state has where a block that goes round puts what it was entered with, and the tally the turns and "
          "the turns cut short: one layout, 936 bytes with the tally's counts of the blocks entered by a link, of "
          "the arrivals the table of arrivals answered, of what a way out by a register found there and of the "
          "misses of the cache in front of the blocks",
          ("    pub turns_from: u64,\n" in state, "    pub turns: u64,\n    pub turns_cut: u64,\n" in state,
           "IOS32_LAYOUT_SIZE(Ios32Interpreter, 936)\n" in layout,
           "IOS32_LAYOUT_FIELD(Ios32Interpreter, turns_from, 600, 8)\n" in layout,
           "IOS32_LAYOUT_FIELD(Ios32Tally, turns, 176, 8)\nIOS32_LAYOUT_FIELD(Ios32Tally, turns_cut, 184, 8)\n" in layout,
           "    uint64_t turns_from_ = 0;\n" in (ROOT / "core/include/ios32/cpu.h").read_text()), (True,) * 6)
    check("a block goes round where its last record branches to its first by an address, in its own set, and "
          "whoever has it made says the arrival is the loop's own; made once, the flags being in the host's from "
          "every block's first word as a turn ends with them",
          ("pub enum Turns {\n" in emit and "    Inside,\n" in emit and "    Asked,\n}\n" in emit,
           "            Exit::To(to) | Exit::If { taken: to, .. } => to == start,\n" in emit,
           "        let turning = (back && turns == Turns::Inside && self.names.is_none() && self.body.len() < MAX_TURN_WORDS)\n"
           in emit,
           "        let made = self.stretch(line, start);\n" in emit,
           "    const START: State = State {\n        flags: Flags::InHost,\n        compared: false,\n        parked: false,\n"
           "        asks: false,\n        asks_mode: false,\n        asks_live: false,\n        floats: Floats::EMPTY,\n    };\n" in emit), (True,) * 5)
    turn = emit[emit.index("    fn turn(&mut self, exit: Exit, turn: Turning) -> Turned {\n"):]
    turn = turn[:turn.index("\n    }\n")]
    # The branch back is a `b` and nothing else, behind the test of what is left: it is the one word of the
    # turn that is written over, where the turn is undone, and only a `b` may be written while a thread is
    # executing it (check_blocks_go_to_each_other_by_links_the_two_switches_undo). Undone, it goes to where
    # what is left is put back, past the count of a turn cut short, which that is not.
    check("the turn is the branch's own condition, what is left less a turn, over the branch back where that is "
          "less than nought, and the branch back; with less left the block leaves for its own start and says so; "
          "and on the way out the turns' instructions are what was left as it was entered less what is left",
          ("                self.push(A64::BranchIf { cond: cond.inverted(), words: 0 });\n" in turn,
           turn.index("self.push(A64::CountImm { op: Sum::Sub, rd: X::LEFT, rn: X::LEFT, imm12: length });")
           < turn.index("self.push(A64::LeaveIfNegative { rt: X::LEFT, words: 2 });")
           < turn.index("self.push(A64::B { words: i32::try_from(back).unwrap_or(i32::MAX).wrapping_neg() });")
           < turn.index("self.counted(Count::TurnsCut, 1);")
           < turn.index("let undone = self.body.len();")
           < turn.index("self.push(A64::CountImm { op: Sum::Add, rd: X::LEFT, rn: X::LEFT, imm12: length });")
           < turn.index("self.push(A64::LoadCount { rt: X::S0, count: Count::TurnsFrom });")
           < turn.index("self.push(A64::CountDiv { rd: X::S0, rn: X::S0, rm: X::S1 });"),
           "            front.push(A64::StoreCount { rt: X::LEFT, count: Count::TurnsFrom }.encode());\n" in emit,
           "            let short = u16::from(self.mutated(Mutation::TurnLeft));\n" in emit,
           re.findall(r"SumImm|SetFlags::Yes|cmp_zero|Tst", turn)), (True, True, True, True, []))
    check("the loop asks the arrival's own question when it makes a block, of a state it does not change and of "
          "every interpreter that has run a slice in the JIT, and the arrival's words are what they were",
          ("        let own = match self.mutated(Mutation::TurnStandin) {\n"
           "            // SAFETY: the contract above is the question's.\n"
           "            false => unsafe { loops_own(ledger, cx, place) },\n"
           "            // SAFETY: as above.\n"
           "            true => unsafe { place.is_its_own_arrival(cx) },\n        };\n"
           "        let turns = if own { Turns::Inside } else { Turns::Asked };\n"
           in loop, "    pub unsafe fn is_its_own_arrival(self, cx: &Interpreter) -> bool {\n" in interp,
           "unsafe fn plain_arrival(cx: &mut Interpreter, pc: u32) -> Option<(*const Record, u32)> {\n"
           "    if pc.wrapping_sub(cx.stub_lo) < cx.stub_span\n" in interp,
           "    fn an_arrival_a_place_says_is_its_own_is_one_the_loop_takes() {\n" in interp,
           "            let emitted = emitter.block(line, pc, 0, Turns::Inside);\n"
           in (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()), (True,) * 5)
    check("a fault in a later turn counts the turns before by what is left and puts back every register, as a "
          "fault in the first does; the mistake is to put it back as one in the first, the turns before uncounted",
          ("            let after = frame.x.get(usize::from(X::LEFT.number())).copied().unwrap_or(0);\n"
           "            let ran = cx.turns_from.wrapping_sub(after).wrapping_sub(u64::from(records));\n" in loop,
           "            cx.tally.turns = cx.tally.turns.wrapping_add(turns);\n" in loop,
           "        let turns = turn.filter(|_| !self.mutated(Mutation::TurnFault)).map_or(0, |Turn { records, pairs }| {\n"
           in loop,
           "                turn: emitted.round.map(|_| Turn { records: emitted.records, pairs: emitted.shape.pairs }),\n"
           in rust["blocks.rs"],
           "    pub(crate) fn turn_each(&mut self, round: bool, mut patch: impl FnMut(usize, u32) -> bool) {\n"
           in rust["blocks.rs"]),
          (True,) * 5)
    all_tests = rust["tests.rs"] + tests
    check("the crate's tests say so: of the words, of the lines, of a fault in a later turn, and -- running the "
          "words -- of what a block that goes round leaves beside the interpreter and of the turn's mistake and "
          "the loop's entry's",
          [name for name in ("a_block_whose_last_record_branches_to_its_first_goes_round_inside_itself",
                             "the_lines_of_a_block_that_goes_round_say_what_every_turn_begins_with",
                             "a_fault_in_a_later_turn_puts_back_every_register_from_its_home_and_counts_the_"
                             "turns_before",
                             "a_block_that_goes_round_leaves_what_the_interpreter_leaves_wherever_a_slice_ends",
                             "the_mistake_of_the_turn_and_the_entrys_show_beside_the_interpreter")
           if f"fn {name}()" not in all_tests], [])
    check("...and what a turn costs is held with what the loop costs: six host instructions over the words of "
          "its records at most, where the crate measured four -- three, until the branch back was made a `b` that "
          "may be written over -- and an arrival a turn was a hundred and more",
          ("        words::a_turn_costs();\n" in tests, "    const A_TURN: f64 = 6.0;\n" in tests,
           "            assert!(over <= A_TURN, " in tests,
           "Measured: 9.03 a turn, 4.03 over the 5 words of its records" in tests), (True,) * 4)

    # ---- as it runs
    # The image's transform and a loop of its that is one block, and what they come to, are the overlay's.
    known = fixture_values("check_a_block_counts_itself_and_one_that_branches_to_its_own_start_goes_round")
    fn = known and _functions("dct", "one_block_loop")
    if fn:
        rc, out = _bench_jit(f"{fn['dct']}:2000")
        said = _bench_counts(out).get(fn["dct"], {})
        entered = said.get("blocks", (0,) * 6)
        check("the transform, whose two loops are a block each: some of the blocks a call enters are a turn taken "
              "inside, and the JIT leaves what the interpreter leaves",
              (rc, "differential: interpreter == JIT" in out, said.get("interpreted"), entered[0], said.get("turns"),
               abs(entered[1] + entered[2] + said.get("turns", 0) + said.get("linked", 0) + said.get("probed", 0)
                   - entered[0]) < 0.11),
              (0, True, 0, known["dct_blocks"], known["dct_turns"], True))
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench", f"{fn['dct']}:1000"],
                           capture_output=True, text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"})
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        m = re.search(r"; (\d+) blocks were entered, (\d+) of them fallen into from the instruction before, (\d+) "
                      r"arrived at, (\d+) a turn taken inside a block that branched to its own start, (\d+) entered from "
                      r"another block by a link and (\d+) from another block's way out by a register, (\d+\.\d) "
                      r"instructions a block", line)
        n = [int(m[k]) for k in (1, 2, 3, 4, 5, 6)] if m else [0] * 6
        check("a session's line says the turns apart, among the blocks entered: fallen into, arrived at, a turn, "
              "entered by a link, entered from a way out by a register",
              (m is not None, n[0] == n[1] + n[2] + n[3] + n[4] + n[5], n[3] >= known["session_turns_at_least"]),
              (True, True, True))
        # A loop of the image's that is one block of five records, run from its first record: it goes round to
        # the end of the budget, two million instructions. In slices of one to seven nothing is left for a second
        # turn and no turn is taken; in slices of one to twelve some are, and many a slice ends inside the loop;
        # in slices of up to 131,072 every block entered but a handful is a turn.
        for n_, turns in known["loop_turns"].items():
            wanted = (turns, True)
            rc, out = _jit_slices(n_, "1", fn["one_block_loop"])
            m = re.search(r"(?m)^    of the (\d+) blocks the JIT entered in those, (\d+) were a turn taken inside one "
                          r"of the (\d+) it made that branch to their own start; (\d+) times such a block left with less "
                          r"of the slice left than a turn$", out)
            got = [int(x) for x in m.groups()] if m else [0] * 4
            check(f"--jit-slices {n_} over a loop of one block: nothing differs, and it says how many of the blocks "
                  "entered were a turn inside and how often a slice ended inside the loop",
                  (rc, " 0 differ, " in out, got[2], (got[1], got[3] > 0)), (0, True, 1, wanted))
    rc, out = _jit_faults()
    # (With them, since blocks go to each other, a third routine: two blocks, the fault in one entered by a
    # link. See check_blocks_go_to_each_other_by_links_the_two_switches_undo.)
    m = re.search(r"(?m)^  jit-faults, a fault in a later turn of a block that goes round, and in a block entered by a "
                  r"link: (\d+) runs of (\d+) routines "
                  r"-- unmapped, answered by a handler, nothing faults -- (\d+) agree; (\d+) fault\(s\) put back to their "
                  r"record from inside a block, (\d+) turn\(s\) taken inside, \d+ block\(s\) entered by a link, \d+ from a "
                  r"way out by a register$", out)
    check("--jit-faults: two routines that go round, each with its third turn's load over the edge -- in one a "
          "move under a condition writes a register in the second turn alone -- agree with the interpreter three "
          "ways, with two turns taken inside before each fault",
          (rc, tuple(int(x) for x in m.groups()) if m else (), out.count("the fault in its third turn, 2 turn(s) "
                                                                       "taken inside before it\n")),
          (0, (12, 4, 12, 8, 40), 2))
    shown = {}
    for mutation in _TURN_MUTATIONS + ("turn-fault",):
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--mutate", mutation, "--jit-faults"],
                           capture_output=True, text=True, timeout=900)
        said = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        m = re.search(r"nothing faults -- (\d+) agree", said)
        shown[mutation] = (r.returncode, f"the JIT is told to commit {mutation}" in said, int(m[1]) if m else -1)
    # Of the twelve runs, the six of the two routines that do not go round agree whatever the turn's mistake.
    check("...and each of the turn's two mistakes shows there: a turn taken with one instruction less left than "
          "it runs in every run of a routine that goes round, and a later turn's fault put back as the first's, "
          "the turns before it uncounted, wherever one faults",
          shown, {"turn-left": (1, True, 6), "turn-fault": (1, True, 8)})
    if fn:
        rc, out = _jit_slices("12", "1", fn["one_block_loop"], mutate="turn-left")
        check("a turn taken with too little left shows in that loop run a slice at a time",
              (rc, "JIT differs in slice" in out), (1, True))
    from tools import frozen
    # The image's lines are the private overlay's record (tools/frozen.py), and how many of its blocks go round,
    # and what their turns come to, are the overlay's to say.
    record = frozen.PARTS["jit"].overlay
    if known and frozen.RECORDED_IMAGE.exists() and record.exists():
        r = subprocess.run([str(M32RUN_JIT), "--jit-diff", "words", str(frozen.RECORDED_IMAGE), str(record)],
                           capture_output=True, text=True, timeout=900)
        m = re.search(r"(?m)^  blocks that go round inside themselves: (\d+), a turn of which is (\d+) records in "
                      r"(\d+) words$", r.stdout)
        check("the image the record is of has the blocks that go round the overlay says, a turn of which is four "
              "words over its records' own",
              (r.returncode, tuple(int(x) for x in m.groups()) if m else ()), (0, tuple(known["record_rounds"])))
    elif known:
        print(f"  \033[33mskip\033[0m no image the record is of, or no {record.name} in the private overlay's frozen/")
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: what a block counts and where, when it goes round, what a turn does not ask, and how "
          "the line counts a turn",
          ("**A block counts itself, and one that branches to its own start goes round inside.**" in notes,
           "`Place::is_its_own_arrival`" in notes, "*What a turn does not ask.*" in notes,
           "a turn taken inside a block that branched to its own start" in debugging,
           "times such a block left with less of the slice left than a turn" in debugging),
          (True,) * 5)


def _jit_links(*args: str, env: dict[str, str] | None = None) -> tuple[int, str, str]:
    """`m32run-jit IMAGE --classes 0 [ARGS] --jit-links`: its status, what it said and what the watch was told."""
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *args, "--jit-links"], capture_output=True,
                       text=True, errors="replace", timeout=900, env={**os.environ, **(env or {})})
    return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout), r.stderr


@tier("local")
def check_blocks_go_to_each_other_by_links_the_two_switches_undo() -> None:
    """A block's way out to an address is linked to the block there, and a thread among linked blocks comes back.

    What a block costs is the way to it, and a block that left for an
    address went the long way: back to the loop, an arrival, the table, an
    entry -- some 120 host instructions between two blocks of four or five
    guest instructions each. The loop does that once for a pair now, and has
    the host write a branch from the one block's way out to the other's
    words (Jit::link, JitCode::patch). A way out is a `b` to the word after
    it as made, with a branch to the way back to the loop behind it, and by
    the time a block reaches it everything is where the next record finds
    it -- the guest's registers in their homes, the flags in the host's, the
    block counted; a link is that one word written over with a `b` to the
    next block's entry for links, which asks what the loop asks before it
    enters a block -- that what is left of the slice is enough -- and
    otherwise goes back to the loop with the way out the block before left
    by, as if nothing had been linked.

    A link stands for an arrival, so it is made only where the arrival would
    always have been the loop's own, for every interpreter of the session:
    to the address the branch names, in the set it names, on a verified
    record of the image the block is of, that no interpreter seen has a
    stub or a stand-in at; or it is a fall into the next record, which is no
    arrival. And the loop is where a memory watch and the null page's switch
    are asked about, on the way to every block; a thread among linked
    blocks, or going round inside one, asks neither. So whoever throws
    either says so to every JIT, and the links are undone -- each word
    written back -- with the turns: the thread comes back to the loop at
    the end of the block it is in.

    One word of a block may be written while another thread is executing it
    because it is a `b` written over a `b`, which is what the architecture
    says a thread executes one or the other of; so that is all JitCode::patch
    writes, on both backings of the code buffer, and the turn's branch back
    is a `b` too. IOS32_JIT_LINKS=0 has no JIT link anything.
    """
    print("\nblocks go to each other by links, which the two switches undo")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    rust = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    emit, loop, ways, blocks = rust["emit.rs"], rust["run.rs"].split("#[cfg(test)]")[0], rust["ways.rs"], rust["blocks.rs"]
    tests = rust["run.rs"].split("#[cfg(test)]")[1]
    host_cpp = (ROOT / "core/src/jit_host.cpp").read_text()
    host_h = (ROOT / "core/include/ios32/jit_host.h").read_text()
    memory_cpp = (ROOT / "core/src/guest_memory.cpp").read_text()
    run_cpp = (ROOT / "core/src/interpreter/run.cpp").read_text()

    # ---- as it is written: the way out, and the way in
    check("a way out to an address answers what it loads from behind the block's words, and goes by a `b` to the "
          "word after it, which is a branch to the way back to the loop; a branch's way out leaves the state's note "
          "of the set at nought, as the arrival it stands for would",
          ("        if links && !falls {\n            self.push(A64::StoreByte { rt: X::ZR, offset: WANT_OFFSET });\n"
           "        }\n        let literal = self.literal(X::S0, u64::from(next));\n" in emit,
           "            self.push(A64::B { words: 1 });\n" in emit,
           "            at\n        });\n        self.back_to_the_loop();\n"
           "        Leave { how: Leaves::To { next, falls }, literal, branch }\n" in emit,
           "        let links = own != Some(next);\n" in emit), (True,) * 4)
    check("...with the block's count of itself in front of it and the way back behind: the guest's registers stay "
          "in their homes and the flags in the host's, so that the branch may go into another block; the way back "
          "stores them all, writes the flags and pops what the loop's entry pushed",
          (emit.index("            self.counted(Count::Steps, length);\n")
           < emit.index("            Exit::To(next) => leaves[0] = Some(self.way(next, goes_on, own)),\n")
           < emit.index("        self.way_back();\n"),
           emit.count("A64::PopPair"), emit.count("A64::PushPair"),
           "A64::StoreReg {" in emit[:emit.index("    fn way_back(&mut self) {")]), (True, 2, 1, False))
    check("the way in by a link is in front of the words the loop enters at: what is left against the block's "
          "records, FPSCR's question where the block has one, and the entry counted; not to be entered, the block "
          "answers what the block before left in the register",
          ("        let mut front = vec![A64::B { words: 0 }.encode()];\n" in emit,
           "        front.push(A64::LeaveIfNegative { rt: X::S1, words: back(front.len()) }.encode());\n" in emit,
           "            front.push(A64::BranchIfNotZero { rt: X::S1, words: back(front.len()) }.encode());\n" in emit,
           "                A64::LoadCount { rt: X::S1, count: Count::Linked },\n"
           "                A64::CountImm { op: Sum::Add, rd: X::S1, rn: X::S1, imm12: 1 },\n"
           "                A64::StoreCount { rt: X::S1, count: Count::Linked },\n" in emit,
           "        let short = u16::from(self.mutated(Mutation::LinkLeft));\n" in emit,
           "            *word = A64::B { words: i32::from(further(leave)) }.encode();\n" in emit), (True,) * 6)
    check("a block's ways out are kept where its words say, made before the host has the words and there while "
          "the JIT lives; what the loop does after a block it reads there",
          ("        let mut tail = unsafe { Held::of(place, emitted, self.links) };\n" in loop,
           "                    Leaves::To { .. } => at | A_WAY,\n" in loop,
           loop.index("            emitter.keep(\n")
           < loop.index("        let (start, entry) = host.install(emitter.words(), usize::from(emitted.layout.entry))?;\n"),
           "pub const A_WAY: u64 = 1 << 63;" in emit and "pub const SEE_WAY: u64 = 1 << 34;" in emit,
           "impl Drop for Held {\n" in ways and ways.count("Box::from_raw(") == 1), (True,) * 5)

    # ---- when a link is made
    link = loop[loop.index("    unsafe fn link(\n"):]
    link = link[:link.index("\n    }\n")]
    check("the loop makes a link where it next comes from a way out to something made, once: one byte of the way "
          "out says whether it is still to be",
          ("                if let Some(info) = found\n                    && (*from).unlinked()\n" in loop,
           "                    self.link(cxp, from, at, index, pc, info);\n" in loop,
           "        self.state.load(Ordering::Relaxed) == UNLINKED\n" in ways,
           "                        unsafe { (&raw mut (*kept).from).write_volatile(way) };\n" in loop),
          (True,) * 4)
    check("...a fall into the next record as it is, and a branch only where the arrival is the loop's own for "
          "every interpreter: at the address named, in the set named, plain, in the block's own image, no stub's, "
          "trap's or stand-in's -- this interpreter's, or any that has run a slice here",
          ("            core::ptr::eq(way.after.at, at)\n" in link,
           "            let own = pc == way.next\n                && set == named\n"
           "                && image.contains(&way.begun.addr())\n" in link,
           "                && unsafe { loops_own(ledger, cx, place) };\n" in link,
           "            if (*cxp).jit_seen != self.mark() {\n                if !self.seen.has(kind_of(&*cxp)) {\n"
           "                    self.seen_anew(cxp);\n" in loop,
           "        ledger.host_answers_at((cx.stub_lo, cx.stub_span), standins);\n"
           "        ledger.undo_links(|at, word| host.patch(at, word));\n" in loop), (True,) * 5)
    check("...which is one question, asked the same way of a link, of a block that goes round and of an answer "
          "put in the table of arrivals: the arrival is plain for this interpreter, the place says it is its own, "
          "and no interpreter seen has a stub or a stand-in there, nor has an image's map given the address up",
          ("unsafe fn loops_own(ledger: &Ledger, cx: &Interpreter, place: Place) -> bool {\n"
           "    !ledger.no_links\n        && cx.run_flags & RUN_PLAIN_ARRIVAL != 0\n"
           "        // SAFETY: the contract above is the question's.\n"
           "        && unsafe { place.is_its_own_arrival(cx) }\n        && !ledger.host_answers(place.pc)\n}\n" in loop,
           loop.split("#[cfg(test)]")[0].count("loops_own(ledger, cx, place)"),
           loop.split("#[cfg(test)]")[0].count(".is_its_own_arrival(cx)"),
           "        self.stubs.iter().chain(&self.gone).any(|&(lo, span)| pc.wrapping_sub(lo) < span)\n"
           "            || self.standins.binary_search(&(pc & !1)).is_ok()\n" in blocks), (True, 3, 3, True))
    check("...an interpreter of a kind not seen is seen before it runs a block, whether or not the JIT links, and "
          "has the turn of a block that goes round where its arrival is the host's undone for good; so has an "
          "address an image's map gives up, which the host says once it has written the map",
          ("        if !self.mutated(Mutation::TurnStandin) {\n            ledger.unturn(|at, word| host.patch(at, word));\n"
           "        }\n" in loop
           and "        if !self.mutated(Mutation::ProbeStandin) {\n            self.arrivals.empty(&mut ledger.tables);\n"
           "        }\n        self.seen.kinds.store(kinds.saturating_add(1), Ordering::Release);\n" in loop,
           "            if !self.no_links && !self.host_answers(begun.0.pc) {\n                continue;\n" in blocks,
           "        for block in self.installed.iter().filter(|block| block.start >= self.live_from && !block.unturned) {\n"
           in blocks,
           "        ledger.given_up(lo, span);\n        ledger.undo_links(|at, word| host.patch(at, word));\n"
           "        ledger.unturn(|at, word| host.patch(at, word));\n        self.arrivals.empty(&mut ledger.tables);\n"
           in loop,
           "    if (was_verified) tellJitsOfAddressesGivenUp(pc, a - pc);\n"
           in (ROOT / "core/src/interpreter.cpp").read_text(),
           "            ios32_jit_given_up(jit, lo, span);\n" in run_cpp), (True,) * 6)
    check("...and not while a switch stands in the way, asked under the lock the undoing takes; the mistake is a "
          "link where the host answered the arrival",
          ("        if watch || null_page != emitter.guards_null_page() {\n            return;\n        }\n" in link,
           "            own || (self.mutated(Mutation::LinkStandin)\n" in link,
           "            Some(words) if settled && way.branch != 0 && host.patch(way.branch, A64::B { words }.encode()) "
           "=> {\n                ledger.linked(way.branch, way);\n" in link), (True,) * 3)

    # ---- what is written, and by whom
    patch = host_cpp[host_cpp.index("bool JitCode::patch(const void* at, uint32_t word) {"):]
    patch = patch[:patch.index("\n}\n")]
    check("the host writes one word, a `b` over a `b` and nothing else, in one store, where it writes a block, "
          "and tells the instruction cache; the header says why that may be done under a thread",
          ("    if (!run_ || !is_b(word)) return false;\n" in patch, "    if (!is_b(was)) return false;\n" in patch,
           patch.count("__atomic_store_n(dst, word, __ATOMIC_RELAXED);"),
           "    sys_icache_invalidate(const_cast<void*>(at), 4);\n" in patch,
           "a thread executing there executes one or the other, whole" in " ".join(host_h.replace("//", "").split()),
           "        return static_cast<Jit*>(self)->code_.patch(at, word) ? 1u : 0u;\n"
           in (ROOT / "core/src/jit.cpp").read_text()), (True, True, 2, True, True, True))
    check("the turn's branch back is a `b` too, behind the test of what is left, and the undoing points it at "
          "where the block leaves",
          ("        self.push(A64::LeaveIfNegative { rt: X::LEFT, words: 2 });\n        let back = self.body.len();\n"
           "        self.push(A64::B { words: i32::try_from(back).unwrap_or(i32::MAX).wrapping_neg() });\n" in emit,
           "            let to = if round { top } else { undone };\n" in blocks,
           "BackUnlessNegative" in emit + rust["a64.rs"]), (True, True, False))
    check("whoever throws a switch says so to every JIT, once the switch is as it is to be: a watch armed, a "
          "store log set, the null page's fault asked for or not",
          ("    if (hi != 0 && detail::g_switch_thrown) detail::g_switch_thrown();\n" in memory_cpp,
           "        detail::g_mwatch_hi = ios32_mwatch_hi = 0xFFFFFFFFu;\n"
           "        if (detail::g_switch_thrown) detail::g_switch_thrown();\n" in memory_cpp,
           "    if (detail::g_null_page_faults != was && detail::g_switch_thrown) detail::g_switch_thrown();\n"
           in memory_cpp,
           "    detail::g_switch_thrown = &tellJitsOfSwitches;\n" in run_cpp,
           "            ios32_jit_switched(jit, detail::g_mwatch_hi != 0, detail::g_null_page_faults);\n" in run_cpp,
           run_cpp.count("std::lock_guard<std::mutex> hold(g_jits_told);")), (True, True, True, True, True, 3))
    check("...and the JIT undoes its links and its turns for a watch, and forgets what it compiled, links and "
          "all, for the null page; the loop does the same where it finds a watch itself; and the first slice "
          "with no watch has the blocks go round again",
          ("    pub fn switched(&self, watch_armed: bool, null_page: bool) {\n"
           "        if null_page != self.guarded.load(Ordering::Acquire) {\n"
           "            self.regard_null_page(null_page);\n        }\n        if watch_armed {\n"
           "            self.watched();\n" in loop,
           "        if !ledger.turns_undone {\n            ledger.turn_each(false, |at, word| host.patch(at, word));\n"
           "        }\n" in loop
           and "        self.turns_undone.store(true, Ordering::Release);\n    }\n" in loop,
           "                self.watched();\n" in loop[loop.index("            if unsafe { watch_armed(watch) } {\n"):],
           "            if self.turns_undone.load(Ordering::Relaxed) {\n                self.turn_again(cxp);\n" in loop,
           "        if !self.mutated(Mutation::LinkKept) {\n" in loop), (True,) * 5)
    check("a link is counted where it is followed, by the block entered, in the state the slice runs over; and "
          "IOS32_JIT_LINKS=0, read once, has no JIT make one",
          ("    pub linked: u64,\n" in (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text(),
           "IOS32_LAYOUT_FIELD(Ios32Tally, linked, 216, 8)\n"
           in (ROOT / "core/include/ios32/rust/interpreter_layout.def").read_text(),
           '        const char* v = getenv("IOS32_JIT_LINKS");\n        return !(v && !strcmp(v, "0"));\n' in host_cpp,
           "    pub fn without_links(mut self) -> Self {\n" in loop
           and "emitter.probe_arrivals(None);\n        Jit { links: false, ..self }\n" in loop),
          (True,) * 4)
    check("the crate's tests run the words: linked blocks beside the interpreter wherever a slice ends, a link's "
          "own test of what is left, the links undone where what was compiled is forgotten, a watch armed by "
          "another thread with a thread among linked blocks and with one going round, a block not to be entered "
          "by a link, two kinds of interpreter in one JIT, and what a link costs",
          [name for name in (
              "blocks_that_go_to_each_other_by_links_leave_what_the_interpreter_leaves_wherever_a_slice_ends",
              "a_block_entered_by_a_link_with_less_left_than_it_runs_shows_beside_the_interpreter",
              "what_was_compiled_being_forgotten_undoes_the_links",
              "a_memory_watch_armed_by_another_thread_brings_a_thread_out_of_a_chain_and_out_of_a_turn",
              "a_block_a_link_comes_to_and_is_not_to_enter_answers_as_the_block_before_it_would_have",
              "a_link_is_made_only_where_every_interpreter_seen_would_arrive_by_itself")
           if f"        fn {name}() {{\n" not in tests]
          + [text for text in ("    const A_LINK: f64 = 15.6;\n", "assert!(over <= A_LINK, ",
                               "jit.switched(true, false);") if text not in tests], [])

    # ---- as it runs
    rc, out, err = _jit_links()
    said = re.findall(r"(?m)^  (.+): (yes|.*NO.*)$", out)
    check("--jit-links: blocks linked every way a branch goes, and a block that goes round, leave what the "
          "interpreter leaves; a thread among them, and one going round, comes back when another thread arms a "
          "memory watch; and one among them comes back when another throws the null page's switch, to the fault "
          "a device takes",
          (rc, len(said), [what for what, answer in said if answer != "yes"],
           "jit-links: all as said" in out, "  links: made\n" in out), (0, 28, [], True, True))
    made = re.findall(r"(?m)^  (.+?), 1000 times round: .* in (\d+) blocks \((\d+) of them go round\) of (\d+) bytes "
                      r"of code, entered (\d+) times: (\d+) from another block by one of the (\d+) links it made, "
                      r"(\d+) as a turn inside, \d+ from another block's way out by a register, where \d+ more found "
                      r"no block$", out)[:2]
    check("...the first in four blocks and five links, all but six of its 2,001 entries by one -- the loop comes "
          "once to each way a block is first come to -- and the second in two blocks, 999 turns inside and the "
          "one link out",
          [(m[0], *(int(x) for x in (m[1], m[2], m[4], m[5], m[6], m[7]))) for m in made],
          [("blocks that go to each other", 4, 0, 2001, 1995, 5, 0),
           ("a block that branches to its own start", 2, 1, 1001, 0, 1, 999)])
    # The watch was armed when the count was so much, by the probe's own reading; what the interpreter
    # told it of is the next store, with a count that is past that and nowhere near where the routine
    # would have got to had the thread stayed among its blocks to the end of its slice.
    armed = [int(n) for n in re.findall(r"a memory watch armed by another thread: the routine's count was (\d+) when "
                                        r"it was; the thread came back", out)]
    told = [int(v, 16) for v in re.findall(r"(?m)^ios32: mw b6008000 <- ([0-9a-f]{8}) \(4 bytes\)", err)]
    check("...and the watch was told of the store after it was armed, each time: a count past the one the "
          "probe read, and not by what a thread that stayed among its blocks would have run on",
          (len(armed), len(told), [a <= t < a + 20_000_000 for a, t in zip(armed, told)]), (3, 3, [True] * 3))
    rc, out, err = _jit_links(env={"IOS32_JIT_CODE_MEMORY": "two-views"})
    said = re.findall(r"(?m)^  (.+): (yes|.*NO.*)$", out)
    check("...and all of it through two views of the code buffer, where the word is written through the second",
          (rc, "  jit code buffer: two views of the same pages, r-x to run and rw- to write\n" in out,
           len(said), [what for what, answer in said if answer != "yes"]), (0, True, 28, []))
    rc, out, err = _jit_links(env={"IOS32_JIT_LINKS": "0"})
    said = re.findall(r"(?m)^  (.+): (yes|.*NO.*)$", out)
    check("IOS32_JIT_LINKS=0: no link is made and nothing else changes; the threads come back as they did",
          (rc, "  links: refused (IOS32_JIT_LINKS=0)\n" in out, len(said),
           [what for what, answer in said if answer != "yes"],
           re.findall(r"by one of the (\d+) links it made", out)), (0, True, 28, [], ["0", "0", "0"]))
    # A code buffer one word short of the first routine's four blocks: the last of them, the return, has
    # no block, and the way out to it stays a way out. The routine still leaves what the interpreter left,
    # with its last instruction walked.
    room = int(made[0][3]) - 4 if made else 0
    rc, out, err = _jit_links(env={"IOS32_JIT_CODE_MEMORY_BYTES": str(room)})
    short = re.search(r"(?m)^  blocks that go to each other, 1000 times round: .* in (\d+) blocks .* by one of the "
                      r"(\d+) links it made", out)
    check("a code buffer with no room for the last block leaves the way out to it a way out: one block and one "
          "link fewer, the same registers and memory, and the buffer says it is full",
          (short is not None and (int(short[1]), int(short[2])),
           "  blocks that go to each other: the JIT leaves what the interpreter left: yes\n" in out,
           "ios32: the JIT's code buffer is full at " in err), ((3, 4), True, True))
    # ---- the three mistakes
    rc, out, err = _jit_links("--mutate", "link-kept")
    check("--mutate link-kept: the links left where what was compiled is forgotten, a thread among the blocks "
          "made before the null page's switch does not come back",
          (rc, "the JIT is told to commit link-kept" in out,
           "the null page's switch thrown by another thread: it came back to the loop: NO" in out,
           "a memory watch armed by another thread: it came back to the loop: NO" in out), (1, True, True, False))
    # The two that run the image's own functions, the overlay's mix.
    if mix_args() is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--mutate", "link-standin",
                            "--jit-standins"], capture_output=True, text=True, timeout=600)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        check("--mutate link-standin: a way out linked where a stand-in answered the arrival, the stand-in answers "
              "two of five calls and the rest are not made",
              (r.returncode, re.findall(r"stand-ins: the function called 5 times from a loop: 5 calls answered by the "
                                        r"stand-in by the interpreter and (\d) by the JIT", out),
               out.count("called five times from a loop, every call is answered by the stand-in, by both: NO")),
              (1, ["2", "2"], 2))
        rc, out = _jit_slices("7", "1", "mix", mutate="link-left")
        check("--mutate link-left: a block entered by a link with one instruction less left than it runs shows on "
              "the profile's functions a slice at a time",
              (rc, "JIT differs in slice" in out, "the JIT is told to commit link-left" in out), (1, True, True))
    # ---- the profile's mix: how the blocks are come to
    known = fixture_values("check_blocks_go_to_each_other_by_links_the_two_switches_undo")
    if known is not None and mix_args() is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--bench-mix"], capture_output=True,
                           text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"}, timeout=900)
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        m = re.search(r"; (\d+) blocks were entered, (\d+) of them fallen into from the instruction before, (\d+) "
                      r"arrived at, (\d+) a turn taken inside a block that branched to its own start, (\d+) entered from "
                      r"another block by a link and (\d+) from another block's way out by a register, \d+\.\d "
                      r"instructions a block; (\d+) links were made between blocks;", line)
        n = [int(x) for x in m.groups()] if m else [0] * 7
        links_over, links_under = known["links_between"]
        check("the profile's mix through a session's JIT: of its blocks the loop comes to some, where it came to all "
              "of them, and the most of the rest are entered by a link",
              (m is not None, n[0] > known["blocks_over"], n[1] + n[2] < known["come_to_under"],
               n[4] > known["linked_over"], n[0] == n[1] + n[2] + n[3] + n[4] + n[5], links_over < n[6] < links_under),
              (True,) * 6)
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: what a link is and when it is made, why one word may be written under a thread, "
          "what brings a thread back, how the line reads and how to refuse links",
          ("**Blocks that go to each other.**" in notes, "Concurrent modification and execution of instructions" in notes,
           "`tellJitsOfSwitches`" in notes, "entered from another block by a link" in debugging,
           "`IOS32_JIT_LINKS=0`" in debugging, "--jit-links" in debugging),
          (True,) * 6)


@tier("local")
def check_a_way_out_by_a_register_asks_a_table_of_arrivals() -> None:
    """A return and a call through a pointer cost no arrival: the JIT keeps the arrivals it has an answer for.

    After links (check_blocks_go_to_each_other_by_links_the_two_switches_undo)
    what was left of the loop between blocks was the ways out that have no
    address to link to: a block that leaves by `bx lr`, `pop {..., pc}`, `blx
    rN`, `ldr pc, ...` or `mov pc, rN` came back to the loop every time, which
    made an arrival -- the stub range, the trap range, the stand-ins, the
    image's map, verified, the set named: some fifty host instructions -- and
    then looked the block up. This is unit 7f of the plan for the JIT's speed.

    The JIT keeps a table of the arrivals it has an answer for, by the
    address and the instruction set (rust/crates/ios32-jit/src/arrivals.rs).
    An answer is put there by the loop, when an arrival it made the long way
    has answered a record a block is made of, and only where that arrival is
    the loop's own for every interpreter that has run a slice in the JIT:
    the one question a link and a turn ask (loops_own). The loop asks the
    table before it makes an arrival, and a block that leaves by a register
    asks it in its own words and goes on into the block it finds, entered as
    a link enters it. Either follows an answer only for an interpreter whose
    cached image is the one the answer's record is of, since the arrival
    reads that image's map and no other.

    What reads the table takes no lock: a cell that names the table, the
    table's mask, a slot, each one word, and what a slot names is whole
    before the slot names it and kept while the JIT lives. So a reader finds
    an answer that was right when it was put there, or nothing; and whoever
    throws one of the process's two switches has the cell name a table with
    nothing in it (a memory watch) or every answer taken out (the null
    page), as it has the links undone. IOS32_JIT_LINKS=0 has no JIT keep a
    table, and no block ask one.
    """
    print("\na way out by a register asks a table of arrivals")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    rust = {p.name: p.read_text() for p in sorted((_CRATE / "src").glob("*.rs"))}
    table, emit, a64, blocks = rust["arrivals.rs"], rust["emit.rs"], rust["a64.rs"], rust["blocks.rs"]
    loop, tests = rust["run.rs"].split("#[cfg(test)]")[0], rust["run.rs"].split("#[cfg(test)]")[1]

    # ---- as it is written: the table
    check("an answer is the first three words of what was made of a record, laid out as written: the address "
          "with the set in bit 0, the image, and the block's entry for links",
          ("#[repr(C)]\npub(crate) struct Door {\n" in table,
           "const _: () = assert!(Door::KEY == 0 && Door::IMAGE == 8 && Door::LINKED == 16, " in table,
           "#[repr(C)]\npub(crate) struct Info {\n" in blocks and "    pub(crate) door: Door,\n    key: Key,\n" in blocks,
           "                let door = Door::of(place.at, place.index, place.pc, thumb, image, linked);\n" in blocks),
          (True,) * 4)
    find = table[table.index("    pub(crate) fn find(&self, pc: u32) -> Option<&Info> {"):]
    find = find[:find.index("\n    }\n")]
    check("a reader takes no lock: the cell, the table's mask in its first word, the slot of the address by two, "
          "and what the slot names if it is for that address",
          ("        let table = self.cell.load(Ordering::Acquire);\n" in find,
           "            let mask = (*table).load(Ordering::Relaxed);\n"
           "            let slot = table.add(1).add((key >> 1) as usize & mask);\n" in find,
           "        (info.door.key & !1 == key).then_some(info)" in find, re.findall(r"lock|making", find)),
          (True, True, True, []))
    check("the table is sized from the image, a slot to four bytes of the largest a block was made of, and is "
          "memory asked for as noughts; a door is taken out where it is, and the cell names a table with nothing "
          "in it while none is to be read",
          ("        let wanted = (pcmap_count as usize / 2).clamp(FEWEST, MOST).next_power_of_two();\n" in table,
           "const FEWEST: usize = 1 << 12;\nconst MOST: usize = 1 << 23;\n" in table,
           "    let words: Box<[usize]> = vec![0usize; slots.saturating_add(1)].into_boxed_slice();\n" in table,
           "            for slot in tables.shown.drain(..) {\n" in table,
           "            (Some(_) | None, true) | (None, false) => self.nothing.as_ptr(),\n" in table,
           "            self.arrivals.fit(&mut ledger.tables, cx.pcmap_count);\n" in loop), (True,) * 6)

    # ---- as it is written: the loop
    tabled = loop[loop.index("    unsafe fn tabled(&self, cxp: *const Interpreter, kept: *mut Kept) -> Option<&Door> {"):]
    tabled = tabled[:tabled.index("\n    }\n")]
    check("the loop asks the table before it arrives, and takes its answer only where the arrival would have "
          "answered the same: an even pc, the record in the set the branch named or no set named, the image this "
          "interpreter has cached",
          ("        if pc & 1 != 0 {\n            return None;\n        }\n" in tabled,
           "        let door = &self.arrivals.find(pc)?.door;\n" in tabled,
           "            Some(set) => (set == Set::Thumb) == door.thumb(),\n            None => true,\n" in tabled,
           "        (in_the_set && core::ptr::eq(door.image, cx.code)).then_some(door)" in tabled,
           "                None => match if TABLE { unsafe { self.tabled(cxp, kept) } } else { None } {\n" in loop),
          (True,) * 5)
    check("...leaving the state as the arrival leaves it, and counting it as an arrival and as the table's",
          ("                            cx.stop_pc = pc;\n                            cx.taken();\n"
           "                            one_more(&raw mut cx.tally.arrived);\n"
           "                            one_more(&raw mut cx.tally.tabled);\n" in loop,
           "    pub const fn taken(&mut self) {\n        self.want_mode = 0;\n"
           in (ROOT / "rust/crates/ios32-interpreter/src/branch.rs").read_text(),
           "        true => unsafe { self.run_as::<true>(cxp, max_steps) },\n" in loop
           and "        false => unsafe { self.run_as::<false>(cxp, max_steps) },\n" in loop), (True,) * 3)
    arrived = loop[loop.index("    unsafe fn arrived("):]
    arrived = arrived[:arrived.index("\n    }\n")]
    check("an answer is put there by the loop after an arrival it made that answered a record at the address "
          "asked about, under the JIT's lock, where the one question says yes and no switch stands in the way; "
          "the mistake is to put it where the host answers the arrival for an interpreter seen",
          ("                            if TABLE {\n"
           "                                // SAFETY: `kept` is the caller's frame's.\n"
           "                                let asked = unsafe { (&raw const (*kept).asked).read_volatile() };\n"
           "                                if asked == place.pc\n" in loop,
           "        if watch || null_page != emitter.guards_null_page() {\n            return;\n        }\n" in arrived,
           "            false => unsafe { loops_own(ledger, cx, place) },\n" in arrived,
           "        let own = match self.mutated(Mutation::ProbeStandin) {\n" in arrived,
           "            self.arrivals.show(&mut ledger.tables, found);\n        } else {\n"
           "            found.door.never();\n" in arrived), (True,) * 5)
    check("whoever throws a switch has the table answer nothing, or empties it; so does an interpreter of a kind "
          "not seen and an address a map gives up; the mistake is to leave it",
          ("        if !self.mutated(Mutation::ProbeKept) {\n            self.arrivals.read(&mut ledger.tables, false);\n"
           in loop,
           "        if !self.mutated(Mutation::ProbeKept) {\n            self.arrivals.empty(&mut ledger.tables);\n" in loop,
           "        self.arrivals.read(&mut ledger.tables, true);\n" in loop,
           loop.count("self.arrivals.empty(&mut ledger.tables);")), (True, True, True, 3))

    # ---- as it is written: the block
    probe = emit[emit.index("    fn probe(&mut self, reg: X, cell: u64) {"):]
    probe = probe[:probe.index("\n    }\n")]
    words = re.findall(r"self\.push\(A64::(\w+)", probe)
    check("a block that leaves by a register's value, where the value is all the loop would need, asks the table "
          "in its own words: the answer it would give the loop, the cell, the mask, the slot, the address and set, "
          "the image; then the set's note at nought, the count, the mark, and into the block at its entry for links",
          ("        if let (true, false, Some(cell)) = (interworks, goes_on, self.probes) {\n"
           "            self.probe(reg, cell);\n            return None;\n" in emit,
           words,
           "        self.literal(X::P0, cell);\n" in probe,
           "        self.push(A64::LoadAt { rt: X::S2, rn: X::CPU, offset: CODE_OFFSET });\n" in probe,
           "pub const PROBED: u64 = 1 << 35;" in emit and "pub const PROBE_HIT: u64 = 1 << 36;" in emit,
           "        emitter.probe_arrivals(Some(arrivals.cell()));\n" in loop),
          (True,
           ["mov", "mov", "MarkByValue", "MarkProbed", "LoadAt", "LoadAt", "AndHalved", "AddScaled", "LoadAt",
            "BranchIfNought", "LoadAt", "EorWhole", "BranchIfSome", "LoadAt", "LoadAt", "EorWhole", "BranchIfSome",
            "StoreByte", "LoadCount", "CountImm", "StoreCount", "MarkHit", "LoadAt", "BranchTo"],
           True, True, True, True))
    check("...its forms held to an assembler's words, and the loop counts a way out that came back, taking back "
          "the count of a block found that was not to be entered",
          ('(A64::AndHalved { rd: x(5), rn: x(5), rm: x(4) }, 0x8A44_04A5, "and x5, x5, x4, lsr #1"),\n' in rust["tests.rs"],
           '(A64::BranchTo { rn: x(4) }, 0xD61F_0080, "br x4"),\n' in rust["tests.rs"],
           "            A64::MarkProbed { rd } => 0xB25D_0000 | n(rd) | d(rd),\n" in a64,
           "                        if answer & PROBED != 0 {\n"
           "                            cx.tally.probes_missed = cx.tally.probes_missed.wrapping_add(1);\n"
           "                            cx.tally.probed = cx.tally.probed.wrapping_sub((answer & PROBE_HIT != 0) as u64);\n"
           in loop,
           "            linked: tally.linked.wrapping_sub(tally.probed),\n            probed: tally.probed,\n" in blocks),
          (True,) * 5)
    check("the crate's tests run the words: an arrival the table answers beside the interpreter wherever a slice "
          "ends, two kinds of interpreter in one JIT, the two switches and a map that gives an address up, a "
          "thread going from block to block by the table while another throws a switch, and what it costs",
          [name for name in (
              "an_arrival_the_table_answers_is_the_arrival_the_loop_would_have_made_wherever_a_slice_ends",
              "the_table_answers_only_where_every_interpreter_seen_would_arrive_by_itself",
              "the_two_switches_and_a_map_that_gives_an_address_up_take_the_doors_out_of_the_table",
              "the_two_switches_bring_a_thread_back_that_goes_from_block_to_block_by_the_table")
           if f"        fn {name}() {{\n" not in tests]
          + [text for text in ("    const A_PROBE: f64 = 40.0;\n", "assert!(\n                probed <= A_PROBE,")
             if text not in tests], [])

    # ---- as it runs
    rc, out, err = _jit_links()
    whole = re.search(r"(?m)^  blocks that go to each other by a register, 1000 times round: the interpreter returned "
                      r"after (\d+) instructions; the JIT returned after (\d+), in (\d+) blocks \(0 of them go round\) "
                      r"of \d+ bytes of code, entered (\d+) times: 0 from another block by one of the (\d+) links it "
                      r"made, 0 as a turn inside, (\d+) from another block's way out by a register, where (\d+) more "
                      r"found no block$", out)
    check("--jit-links: two blocks that go to each other by a register leave what the interpreter leaves, and but "
          "for two arrivals at each and one at the return every block is entered from the other's way out",
          (rc, whole is not None and tuple(int(x) for x in whole.groups()),
           "  blocks that go to each other by a register: ...each entered from the other's way out, which found it "
           "in the table of arrivals: yes\n" in out,
           "  blocks that go to each other by a register: the JIT leaves what the interpreter left: yes\n" in out),
          (0, (8998, 8998, 3, 2000, 1, 1995, 4), True, True))
    back = re.findall(r"(?m)^  blocks that go to each other by a register, (a memory watch armed|the null page's "
                      r"switch thrown) by another thread: the routine's count was (\d+) when it was; the thread "
                      r"(came back|did NOT come back), and the call ended (.+?) with the count at \d+; the JIT made "
                      r"0 links and undid 0, 0 of its \d+ blocks go round, 0 were entered by a link, (\d+) from a "
                      r"way out by a register and 0 were a turn inside", out)
    check("...and a thread going from the one to the other by the table comes back to the loop when another "
          "thread arms a memory watch, which is told of its next store, and when another throws the null page's "
          "switch, where its next load is the fault a device takes",
          ([(what, came, how) for what, _, came, how, _ in back],
           all(int(at) >= 1_000_000 and int(by) >= 500_000 for _, at, _, _, by in back),
           len(re.findall(r"(?m)^ios32: mw b6008000 <- [0-9a-f]{8} \(4 bytes\)", err))),
          ([("a memory watch armed", "came back", "returned"),
            ("the null page's switch thrown", "came back", "guest memory fault")], True, 3))
    rc, out, err = _jit_links("--mutate", "probe-kept")
    check("--mutate probe-kept: the table left as it is by the two switches, the thread stays among its blocks "
          "for either",
          (rc, "the JIT is told to commit probe-kept" in out,
           [line.split(": ", 1)[0].split(", ", 1)[1] for line in out.splitlines()
            if line.startswith("  blocks that go to each other by a register, ") and line.endswith("it came back to "
                                                                                                    "the loop: NO")],
           out.count("it came back to the loop: yes")),
          (1, True, ["a memory watch armed by another thread", "the null page's switch thrown by another thread"], 3))
    # The cache in front of the blocks is the third thing the null page's switch takes away, after the links and
    # the table: left showing what it showed, the loop's own lookup finds a block made without the guard.
    rc, out, err = _jit_links("--mutate", "cache-kept")
    check("--mutate cache-kept: the cache in front of the blocks left showing what it showed where they are "
          "forgotten, a thread finds the blocks made before the null page's switch again and takes no fault",
          (rc, "the JIT is told to commit cache-kept" in out,
           [line.split(": ", 1)[0].strip() for line in out.splitlines() if line.endswith("it came back to the loop: NO")],
           out.count("it came back to the loop: yes")),
          (1, True, ["blocks that go to each other, the null page's switch thrown by another thread",
                     "blocks that go to each other by a register, the null page's switch thrown by another thread"], 3))
    rc, out, err = _jit_links(env={"IOS32_JIT_LINKS": "0"})
    check("IOS32_JIT_LINKS=0: no table is kept and no block asks one; the routine leaves the same, every block "
          "arrived at",
          (rc, "  blocks that go to each other by a register: ...each entered from the other's way out, which found "
               "it in the table of arrivals: yes\n" in out,
           re.findall(r"blocks that go to each other by a register, 1000 times round: .* entered 2000 times: 0 from "
                      r"another block by one of the 0 links it made, 0 as a turn inside, (\d+) from another block's "
                      r"way out by a register, where (\d+) more found no block", out)),
          (0, True, [("0", "0")]))
    rc, out = _jit_faults()
    check("--jit-faults: a fault in a block entered from a way out by a register is put back as any is, the "
          "blocks before it having counted themselves as they left",
          (rc, re.findall(r"(?m)^  round add r5, pc, #20 .* bxne r6 the fault in its fourth turn, (\d+) block\(s\) "
                          r"entered from a way out by a register before it$", out),
           re.findall(r"(\d+) runs of (\d+) routines -- unmapped, answered by a handler, nothing faults -- (\d+) "
                      r"agree; (\d+) fault\(s\) put back to their record from inside a block, (\d+) turn\(s\) taken "
                      r"inside, (\d+) block\(s\) entered by a link, (\d+) from a way out by a register", out)),
          (0, ["2"], [("12", "4", "12", "8", "40", "36", "32")]))

    # ---- the profile's mix, and what a session says
    # The mix is the profile's functions called one at a time: millions of short slices, each of which begins
    # with an arrival and ends with a return to nobody. So most of its ways out by a register find no block --
    # there is none at the sentinel -- and most of its arrivals are a slice's first, which the table answers; the
    # blocks entered from a way out by a register are the returns inside a call. An import the loop answers
    # itself does not end its slice, so the return from it is an arrival of the loop's inside the slice and not
    # the next slice's first. What the mix comes to is the overlay's.
    known = fixture_values("check_a_way_out_by_a_register_asks_a_table_of_arrivals")
    dct = known and _function("dct")
    if dct and mix_args() is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--bench-mix"], capture_output=True,
                           text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"}, timeout=900)
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        m = re.search(r"; (\d+) blocks were entered, (\d+) of them fallen into from the instruction before, (\d+) "
                      r"arrived at, \d+ a turn taken inside a block that branched to its own start, \d+ entered from "
                      r"another block by a link and (\d+) from another block's way out by a register, \d+\.\d "
                      r"instructions a block; \d+ links were made between blocks; (\d+) of the arrivals were answered by "
                      r"the table of arrivals, in which an answer was put (\d+) times, in (\d+) slots, and (\d+) ways "
                      r"out by a register found no block in it to enter;", line)
        n = [int(x) for x in m.groups()] if m else [0] * 8
        check("the profile's mix through a session's JIT: fewer of its blocks are arrived at than were, most of "
              "those arrivals answered by the table; many blocks are entered from another's way out by a register; "
              "the table is a slot to four bytes of the image",
              (m is not None, n[0] > known["blocks_over"], n[2] < known["arrived_under"],
               n[4] > known["tabled_over"] and n[4] <= n[2], n[3] > known["probed_over"],
               n[5] < known["doors_under"], n[6], n[7] > known["missed_over"]),
              (True, True, True, True, True, True, known["slots"], True))
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench", f"{dct}:1000"],
                           capture_output=True, text=True, errors="replace",
                           env={**os.environ, "IOS32_ENGINE": "jit", "IOS32_JIT_LINKS": "0"})
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        check("a session whose JIT links nothing says so of its table too, and counts nothing by it",
              ("; no link was made between blocks, no arrival answered from a table and no table asked at a way out "
               "by a register, IOS32_JIT_LINKS being 0" in line, "of the arrivals were answered by the table" in line,
               re.findall(r"and (\d+) from another block's way out by a register", line)), (True, False, ["0"]))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say it: what the table is and who puts an answer there, why a reader finds an old answer "
          "that is still right or nothing, what the two switches do to it, the counting, and the line",
          ("**Ways out by a register.**" in notes, "*What a reader can see.*" in notes, "`loops_own`" in notes,
           "`Jit::tabled`" in notes and "`Emitter::probe`" in notes, "`probe-standin`" in notes and "`probe-kept`" in notes,
           "of the arrivals were answered by the table of arrivals" in debugging,
           "from another block's way out by a register" in debugging),
          (True,) * 7)


@tier("local")
def check_one_jit_is_a_sessions_and_its_threads_run_in_it_at_once() -> None:
    """A session has one JIT, which every interpreter of the session runs in, on whatever thread, at the same time.

    The JIT was one interpreter's: an object over one Interpreter, hung on
    the process by a pair of pointers (attachJit), with a table only that
    interpreter's thread read or wrote. The app makes an interpreter for
    every callback into the guest and one for each guest thread, on many
    host threads, and sessions end and begin in one process.

    A JIT is a session's now (ios32::Jit over the session's Loader). Every
    Interpreter made over that loader while it lives takes its number
    (Interpreter::jit_, which fills four bytes that are padding in a build
    with no JIT, so that an interpreter is the same object either way) and
    runs its plain slices in it. What was made of each record is written
    once and kept where it is, and the cache in front is atomic words that
    each name one such entry: a thread on its way from block to block
    takes no lock. A record nothing was made of yet is compiled under the
    JIT's lock, which a thread that came to the same record meanwhile waits
    for and then finds the block made. A block's words are where they run,
    and the instruction cache told, before the table names it.

    The code buffer is one a process (JitCode::ofProcess), which every JIT
    puts its blocks in one after another, and is begun again only when no
    JIT holds it. A JIT is found by its number among the process's
    (addJit), sixteen at most: a session held back at its stop has its own
    yet, beside the next session's.

    `m32run-jit IMAGE --jit-threads THREADS N SEED` runs one such JIT from
    several host threads: each thread takes every function, by the
    interpreter and then by the JIT, a slice at a time as --jit-slices does,
    in 64 KB of its own with everything else the guest could write made
    read-only -- so a function is the same function whoever else is running
    -- first a thread's worth after another and then all at once. Every
    slice agrees, and the JIT the threads shared at once compiled the same
    blocks, entered them as often and put as many faults back as the one
    they took in turn: nothing was compiled twice, and nothing lost.
    """
    print("\none JIT is a session's, and its threads run in it at once")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    # Every function of the image and of the library beside it, in slices as a thread's are, through the
    # toggle; and the profile's with six hundred of the table's, in slices of one to seven, through the two
    # views. (A block that is longer is more often longer than what is left of a slice of one to seven, so
    # through the two views the blocks are entered fewer times as the emitter takes more.) How many functions
    # each is, and what "a good many" is, are the overlay's.
    known = fixture_values("check_one_jit_is_a_sessions_and_its_threads_run_in_it_at_once")
    if mix_args() is None:
        known = None
    for backend, args in (("toggle", ("4", "131072", "1")), ("two-views", ("4", "7", "1", "600"))):
        if known is None:
            break
        functions = known["functions"][backend]
        rc, out = _jit_threads(*args, env={"IOS32_JIT_CODE_MEMORY": backend})
        said = _thread_tallies(out)
        turn, once = said.get("in turn"), said.get("at once")
        check(f"--jit-threads {' '.join(args)} through {backend}: four threads at once, {functions} functions "
              "each, every slice of every thread as the interpreter left it, and no function another thread's "
              "running changed",
              (rc, once is not None and (once[0], once[1], once[2], once[4], once[5])),
              (0, (4, functions, 4 * functions, 0, 0)))
        check("...a good many of them to a fault, and of those inside a block every one landed, on four threads "
              "at once", once is not None and once[3] > known["faults_over"] and once[15] >= known["landed_at_least"],
              True)
        check("...and the JIT they shared compiled the blocks it compiled for the four in turn, in as many words, "
              "entered them as often and put as many faults back: none made twice, none lost",
              (turn is not None and turn == once,
               turn is not None and turn[8] > known["compiled_over"] and turn[12] > known["entered_over"],
               "what the JIT compiled and ran at once is \033[32mexactly\033[0m what it did in turn\n" in out),
              (True, True, True))
    rc, out = _jit_threads("17", "7", "1", "mix")
    check("seventeen threads is more than it runs", rc, 2)
    # ---- sessions that end and begin in one process, held to the overlay's mix's compute-only function
    if mix_args() is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--jit-sessions"],
                           capture_output=True, text=True)
        said = re.findall(r"(?m)^  (.+): (yes|.*NO.*)$", r.stdout)
        check("--jit-sessions: a second JIT's blocks go after the first's and the first runs on; with the first gone "
              "a third's go after the second's; with all gone the buffer is begun again; sixteen at once and no "
              "seventeenth; and a session's JIT is every interpreter's that is made over its loader while it lives",
              (r.returncode, len(said), [what for what, answer in said if answer != "yes"],
               "jit-sessions: \033[32mall as said\033[0m" in r.stdout), (0, 15, [], True))
        check("...the seventeenth is refused with the reason",
              "    the seventeenth: the process has as many JITs as it keeps: the sessions held back at their stop "
              "have theirs yet\n" in r.stdout, True)
    for arm in (["--jit-threads", "4", "7", "1"], ["--jit-sessions"]):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *arm], capture_output=True, text=True)
        check(f"m32run {arm[0]} says the arm is m32run-jit's",
              (r.returncode, f"m32run: {arm[0]} is the JIT's, and this binary is built without it: "
               "make build/m32run-jit" in r.stderr), (2, True))

    # ---- as it is written
    interp = read_source("core/src/interpreter.cpp")
    hdr = (ROOT / "core/include/ios32/cpu.h").read_text()
    check("an interpreter says which JIT by a number, in four bytes that are padding without it: the object is "
          "laid out alike in a build with a JIT and in one without, and the constructor holds that in both",
          ("#if IOS32_JIT\n    // Which of the process's JITs this interpreter's plain slices run in" in hdr,
           "    uint32_t jit_ = 0;\n#endif\n    // What an arrival run for the Rust loop found" in hdr,
           "    static_assert(sizeof(settled_) == 4 &&\n"
           "                      offsetof(Interpreter, arrived_) == offsetof(Interpreter, settled_) + 8,\n" in interp,
           "#if IOS32_JIT\n    static_assert(offsetof(Interpreter, jit_) == offsetof(Interpreter, settled_) + 4 &&\n"
           in interp), (True, True, True, True))
    check("...which it takes from its session when it is made: the JIT that was made over its loader",
          ("#if IOS32_JIT\n    // The session's JIT, if it has one: every interpreter of a session is\n"
           "    // made over the session's loader, and a JIT is a session's by that.\n"
           "    jit_ = jitOfSession(&loader_);\n#endif\n" in interp,
           "        if (g_jits[n].session.load(std::memory_order_acquire) == loader) return n;\n" in interp,
           "SessionJit g_jits[kMaxJits + 1];\n" in interp, "constexpr uint32_t kMaxJits = 16;\n" in interp,
           "    const uint32_t used = g_jits_used.load(std::memory_order_acquire);\n"
           "    for (uint32_t n = 1; n <= used; ++n) {\n" in interp,
           re.findall(r"\bg_jit_interpreter\b|\bg_jit\b|\battachJit\b|\bdetachJit\b",
                      interp + (ROOT / "core/src/jit.cpp").read_text()
                      + (ROOT / "core/include/ios32/jit.h").read_text())), (True, True, True, True, True, []))
    hdr = (ROOT / "core/include/ios32/jit.h").read_text()
    cxx = (ROOT / "core/src/jit.cpp").read_text()
    check("a JIT is a session's, by its loader, or one interpreter's for a harness; and the session's counts "
          "nothing of what runs unless it is asked to",
          ("    explicit Jit(const Loader& session, bool counted = false);\n" in hdr,
           "    explicit Jit(Interpreter& interpreter, JitMutation mutation = JitMutation::None);\n" in hdr,
           "    rust_ = ios32_jit_new(&host, uint32_t(mutation),\n"
           "                          (counted ? IOS32_JIT_COUNTED : 0) | (links() ? 0 : IOS32_JIT_NO_LINKS));\n" in cxx,
           "        (None, false, true) => Ios32Jit::Plain(Jit::new(host).uncounted()),\n"
           in (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()), (True, True, True, True))
    host_h = (ROOT / "core/include/ios32/jit_host.h").read_text()
    host_cpp = (ROOT / "core/src/jit_host.cpp").read_text()
    install = host_cpp[host_cpp.index("const void* JitCode::install(const uint32_t* words, size_t count) {"):]
    back = host_cpp[host_cpp.index("void JitCode::giveBack() {"):]
    back = back[:back.index("\n}\n")]
    check("the code buffer is the process's one, never unmapped, written a block at a time under a lock, and begun "
          "again only when no JIT holds it",
          ("    static JitCode& ofProcess();\n" in host_h, "    ~JitCode() = delete;\n" in host_h,
           "    static JitCode* const code = [&plan] {\n        JitCode* made = new JitCode(plan);\n"
           "        if (made->available()) noteJitCode(made->begin(), made->size());\n" in host_cpp,
           "munmap(run_" in host_cpp,
           install.index("    std::lock_guard<std::mutex> hold(lock_);\n") < install.index("    if (used_ + bytes > room_) {\n"),
           "    if (holders_ == 0 || --holders_ != 0) return;\n    used_ = 0;\n    full_ = false;" in back,
           "    code_.take();\n" in cxx, "    ios32_jit_free(rust_);\n    code_.giveBack();\n" in cxx,
           cxx.count("JitCode::ofProcess()")), (True, True, True, False, True, True, True, True, 2))
    abi = (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()
    loop = (_CRATE / "src/run.rs").read_text()
    check("the library keeps no JIT of its own: the object is the host's, shared, and handed to each call",
          ("    const fn shared<T: Send + Sync>() {}\n    shared::<Ios32Jit>();\n" in abi,
           re.findall(r"(?m)^(?:pub )?static\b.*", abi + loop.split("#[cfg(test)]")[0]
                      + (_CRATE / "src/blocks.rs").read_text() + (_CRATE / "src/ways.rs").read_text()
                      + (_CRATE / "src/shelf.rs").read_text().split("#[cfg(test)]")[0]),
           "pub unsafe extern \"C\" fn ios32_jit_run(jit: *const Ios32Jit, cx: *mut Interpreter, max_steps: u64) -> u32 {\n"
           in abi, "    pub unsafe fn run(&self, cxp: *mut Interpreter, max_steps: u64) -> Stop {\n" in loop,
           "    making: Mutex<Making<H, CHECK>>,\n" in loop), (True, [], True, True, True))
    tests = loop + (_CRATE / "src/shelf.rs").read_text()
    check("the crate's own tests have four threads in one JIT, each block compiled once; a session's JIT counting "
          "nothing of what ran; and readers of the shelf finding whole entries while a writer keeps more",
          [name for name in ("four_threads_in_one_jit_compile_each_block_once_and_each_ends_where_the_interpreter_does",
                             "a_session_counts_what_it_compiled_and_nothing_of_what_ran",
                             "readers_find_whole_entries_while_a_writer_keeps_and_shows_more",
                             "every_entry_is_dropped_with_the_shelf_once",
                             "an_entry_is_kept_by_its_number_and_shown_by_a_slot_until_another_is")
           if f"fn {name}()" not in tests], [])
    probe = (ROOT / "core/host/m32run/probe_jitthreads.cpp").read_text()
    check("the probe makes one JIT over the session's loader, and what its threads may not write is read-only",
          (probe.count("        Jit jit(loader, /*counted=*/true);\n"),
           "        if (mprotect(memory.host(uint32_t(lo)), size_t(hi - lo), PROT_READ) != 0) {\n" in probe,
           "        env.of_session = true;\n" in probe,
           "        for (uint32_t t = 0; t < threads; ++t) hosts.emplace_back([&, t] { work(t, &at_once[t]); });\n"
           in probe), (2, True, True, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say whose a JIT is and what holds it",
          ("--jit-threads" in notes, "`Interpreter::jit_`" in notes, "`JitCode::ofProcess`" in notes,
           "--jit-threads" in (ROOT / "docs/debugging.md").read_text(), "--jit-sessions" in notes,
           "--jit-sessions" in (ROOT / "docs/debugging.md").read_text()), (True, True, True, True, True, True))


# The checks of tests/checks/objc_threads.py that run a probe of m32run's: the guest's threads, on host
# threads of their own and by the pump, their mutexes, semaphores, sleeps and stops, the callback budget
# and the stall watch. check_the_session_jit_is_chosen_by_ios32_engine runs each a second time through
# m32run-jit with IOS32_ENGINE=jit, where every interpreter of the run has the session's one JIT.
_THREAD_CHECKS = (
    "check_a_block_wait_waits_for_the_block",
    "check_a_cpu_census_says_which_host_thread_spent_the_processor",
    "check_a_framework_call_that_waits_is_made_outside_the_bridge",
    "check_a_future_is_set_under_its_states_mutex",
    "check_a_holder_whose_calls_are_slow_lends_the_turn",
    "check_a_loop_answered_trap_restarts_the_callback_budget",
    "check_a_main_of_the_guests_own_thread_class_is_a_body",
    "check_a_main_sleep_is_waited_out",
    "check_a_main_wait_takes_a_workers_ui_send",
    "check_a_perform_the_guest_asked_for_once_waits",
    "check_a_real_time_thread_has_the_core_to_itself",
    "check_a_second_thread_waits_at_each_gate_the_first_is_inside",
    "check_a_semaphore_park_ends_on_its_post",
    "check_a_signal_between_two_passes_is_owed",
    "check_a_stop_is_bounded_by_its_askers_absence",
    "check_a_thread_body_is_not_cut_by_the_callback_budget",
    "check_a_thread_is_asked_after_and_cancelled",
    "check_a_thread_the_guest_did_not_make_keeps_its_word",
    "check_a_turn_lent_from_inside_a_pump_comes_back",
    "check_a_unified_thread_state_has_its_header",
    "check_a_wait_lasts_until_the_work_is_done",
    "check_each_thread_has_a_name_of_its_own",
    "check_guest_thread_stacks_are_below_the_main_stack",
    "check_synchronized_keeps_a_second_thread_out",
    "check_the_main_queue_is_served_at_the_run_loop",
    "check_the_stall_watch_sees_a_call_still_running",
    "check_the_stall_watch_takes_the_turn_from_a_gone_thread_only",
)


def _jit_fences(*before: str) -> tuple[int, str]:
    r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *before, "--jit-fences"],
                       capture_output=True, text=True, timeout=600)
    return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)


# The words of a guest access a block makes: `ldr wT, [x2, wA, uxtw]` and `str wT, [x2, wA, uxtw]`.
def _guest_load(word: int) -> bool:
    return word & 0xFFE0FFE0 == 0xB8604840


def _guest_store(word: int) -> bool:
    return word & 0xFFE0FFE0 == 0xB8204840


@tier("local")
def check_a_guest_barrier_is_a_host_barrier_in_a_block() -> None:
    """A guest's DMB, DSB and ISB are a `dmb ish` where a block runs them, and its CLREX clears the reservation.

    The emitter made no word of a guest's barriers: Op::Barrier and Op::Clrex
    were Form::Nothing, as a NOP is, while the interpreter made each barrier
    a sequentially consistent fence (`fence(SeqCst)`, which is `dmb ish` on
    this host). A session's threads run their blocks at once, on host threads
    of their own, and the host orders memory weakly; so a guest that hands
    data to another thread with no lock -- the data, a barrier, the pointer
    that publishes it; the pointer, a barrier, the data -- lost the order it
    had written, and a guest's ring of render commands crashed under the JIT
    and never under the interpreter. A block makes each of the three a
    `dmb ish` now (Form::Fence), and the barriers ARMv6 wrote to CP15 are
    the same record; CLREX clears the reservation's byte of the state
    (Form::ClearExclusive), where the interpreter's LDREX and STREX keep it.

    `m32run-jit IMAGE --jit-fences` shows both. The words: each barrier and
    CLREX lowered from its bytes between a load and a store, and the block
    the emitter makes of the four, whose `dmb ish` (d5033bbf) is between the
    load's word and the store's. The order: a writer (the data, a barrier,
    the flag) and a reader (the flag, a barrier, the data) on two host
    threads in one JIT, which count no stale read. With `--mutate
    barrier-dropped` the block makes no word of a barrier, as it did: the
    words lose it, and the host reorders what the guest ordered.
    """
    print("\na guest's barrier is a host barrier in a block")
    src = {n: (_CRATE / "src" / n).read_text() for n in ("form.rs", "emit.rs", "a64.rs")}
    form = src["form.rs"]
    body = form[form.index("pub const fn form(op: Op) -> Form {"):]
    nothing = re.findall(r"(?m)^\s*(.*)=> Form::Nothing,$", body)
    check("form() gives a barrier a form of its own, and CLREX one, where both were Form::Nothing as a NOP is",
          (nothing, "        Op::Barrier => Form::Fence,\n" in body, "        Op::Clrex => Form::ClearExclusive,\n" in body),
          (["Op::Nop | Op::Pld "], True, True))
    check("...which is `dmb ish`, and a store of nought to the reservation's byte of the state",
          ("            A64::DmbIsh => 0xD503_3BBF,\n" in src["a64.rs"],
           "                    self.push(A64::DmbIsh);\n" in src["emit.rs"],
           "            Form::ClearExclusive => self.push(A64::StoreByte { rt: X::ZR, offset: EXCL_VALID_OFFSET }),\n"
           in src["emit.rs"],
           "pub const EXCL_VALID_OFFSET: u32 = offset_of!(Cpu, excl_valid) as u32;\n" in src["a64.rs"]),
          (True, True, True, True))
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    layout = (ROOT / "core/include/ios32/rust/interpreter_layout.def").read_text()
    reservation = int(re.search(r"IOS32_LAYOUT_FIELD\(Ios32Cpu, excl_valid, (\d+), 1\)", layout)[1])
    clear = 0x3900001F | (reservation << 10)

    def blocks(out: str) -> dict[str, list[int]]:
        said = re.findall(r"(?m)^  jit-fences: (.+), between a load and a store: a block, \d+ words, 4 records, "
                          r"\d+ loads, \d+ stores, nothing declined\n    ([0-9a-f ]+)$", out)
        return {what: [int(w, 16) for w in words.split()] for what, words in said}

    def between(words: list[int], wanted: int) -> bool:
        loads = [i for i, w in enumerate(words) if _guest_load(w)]
        stores = [i for i, w in enumerate(words) if _guest_store(w)]
        at = [i for i, w in enumerate(words) if w == wanted]
        return len(loads) == 1 and len(stores) == 1 and len(at) == 1 and loads[0] < at[0] < stores[0]

    rc, out = _jit_fences()
    made = blocks(out)
    barriers = [what for what in made if "clrex" not in what]
    check("--jit-fences: DMB, DSB and ISB in ARM and in Thumb and the three CP15 writes of ARMv6, each lowered "
          "from its bytes between a load and a store, are each one block of the four, with a `dmb ish` "
          "(d5033bbf) between the load's word and the store's",
          (len(barriers), [what for what in barriers if not between(made[what], 0xD5033BBF)]), (9, []))
    check(f"...and CLREX in either set a store of nought to byte {reservation} of the state, where the "
          "interpreter's LDREX and STREX keep the reservation, and no barrier",
          [(what, between(made[what], clear), 0xD5033BBF in made[what]) for what in made if "clrex" in what],
          [("ARM clrex", True, False), ("Thumb clrex", True, False)])

    def raced(out: str, by: str) -> tuple[int, int, int] | None:
        m = re.search(rf"(?m)^  jit-fences: by the {by}, (\d+) rounds of (\d+) turns, the writer and the reader on two "
                      r"host threads at once: (\d+) stale reads of (\d+), in (\d+) of the rounds$", out)
        return (int(m[1]), int(m[2]), int(m[3])) if m else None

    st = re.search(r"(?m)^    \.\.\.(\d+) blocks, (\d+) of which go round inside themselves; (\d+) instructions in "
                   r"blocks and (\d+) walked between them; (\d+) turns$", out)
    check("...and a writer and a reader on two host threads at once, by the interpreter and by one JIT, the data "
          "and then the flag, the flag and then the data: no read of the data older than the flag",
          (rc, raced(out, "interpreter"), raced(out, "JIT")), (0, (5, 100000, 0), (20, 1000000, 0)))
    check("...the two loops each a block that goes round inside itself, and nearly every instruction a block's",
          st is not None and int(st[2]) >= 2 and int(st[3]) > 100 * int(st[4]) and int(st[5]) > 30000000, True)
    rc, dropped = _jit_fences("--mutate", "barrier-dropped")
    made = blocks(dropped)
    lost = raced(dropped, "JIT")
    check("--mutate barrier-dropped: the block makes no word of a barrier, as it did, and CLREX's is as it is",
          ([what for what in made if 0xD5033BBF in made[what]], len(made),
           [what for what in made if "clrex" in what and not between(made[what], clear)]), ([], 11, []))
    check("...and the host reorders what the guest ordered: reads of the data older than the flag, which the "
          "probe answers 1 for, and none by the interpreter",
          (rc, raced(dropped, "interpreter"), lost is not None and lost[2] > 0), (1, (5, 100000, 0), True))
    print(f"  (by the JIT with no barrier: {lost[2] if lost else '?'} stale reads in 20 rounds of a million turns)")


def _engine_said(binary, value: str | None, *probe: str, **env: str) -> tuple[int, list[str], str]:
    """What a harness says of its engine with IOS32_ENGINE as given: its status, its `ios32: engine:` lines
    and what its session's JIT came to, if it said: what it compiled, and after that what it ran."""
    environ = {k: v for k, v in os.environ.items() if k != "IOS32_ENGINE"}
    if value is not None:
        environ["IOS32_ENGINE"] = value
    r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--classes", "0", *probe], capture_output=True, text=True,
                       env={**environ, **env})
    lines = [line[len("ios32: engine: "):] for line in r.stderr.splitlines() if line.startswith("ios32: engine: ")]
    came_to = re.search(r"(?m)^ios32: the session's JIT compiled (\d+) blocks of (\d+) guest instructions into "
                        r"(\d+) bytes of code, and put (\d+) faults inside a block back to their instruction; .+$",
                        r.stderr)
    return r.returncode, lines, came_to[0] if came_to else ""


@tier("local")
def check_the_session_jit_is_chosen_by_ios32_engine() -> None:
    """IOS32_ENGINE=jit|interpreter chooses a session's engine in a build with a JIT, and is said to be ignored in one without.

    Which engine runs a session's guest code is settled where the session
    is made (core/include/ios32/engine.h, chooseEngine): the launcher's
    +launch: and the harness's main, in the same words. In a build with a
    JIT, `jit` gives the session one JIT -- made over its loader before any
    interpreter is, so that every interpreter of it runs in the one -- if
    the process is given memory to run code from, and says which way the
    code buffer is backed; `interpreter`, anything else and nothing at all
    are the interpreter, each with its reason. A build without a JIT ignores
    the variable and says that it did, so that nobody reads an interpreted
    run's log as a JIT's.

    The launcher destroys a session's JIT where it gives the session's
    image back and not before (reclaimSession): a block is of the image's
    records, and the test that lets the image go is that nothing of the
    session can run again.

    With the variable, m32run-jit is how the suite's thread probes are run
    through the JIT: the guest's threads on host threads of their own and
    by the pump, their mutexes, semaphores and sleeps, the stop, the
    callback budget and the stall watch -- each interpreter the bridge
    makes, on whatever thread, in the session's one JIT. Every check of
    tests/checks/objc_threads.py that runs a probe passes a second time
    that way, assertion for assertion.
    """
    print("\nIOS32_ENGINE chooses a session's engine")
    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    toggle = "MAP_JIT rwx, written under the thread's toggle"
    views = "two views of the same pages, r-x to run and rw- to write"
    rc, said, came_to = _engine_said(M32RUN_JIT, "jit", "--hthreads")
    check("m32run-jit with IOS32_ENGINE=jit says the JIT runs, and how its code buffer is backed",
          (rc, said), (0, [f"the JIT (IOS32_ENGINE=jit; code buffer: {toggle})"]))
    blocks = re.search(r"compiled (\d+) blocks", came_to)
    check("...and at its end what the session's JIT compiled: the probe's guest threads ran in it",
          blocks is not None and int(blocks[1]) > 20, True)
    rc, said, came_to = _engine_said(M32RUN_JIT, "jit", "--hthreads", IOS32_JIT_CODE_MEMORY="two-views")
    check("...through the two views where those are asked for",
          (rc, said, came_to != ""), (0, [f"the JIT (IOS32_ENGINE=jit; code buffer: {views})"], True))
    rc, said, came_to = _engine_said(M32RUN_JIT, "jit", "--hthreads", IOS32_JIT_CODE_MEMORY="neither")
    check("a process that is given no memory to run code from is interpreted, with the step that refused",
          (rc, said, came_to),
          (0, ["the interpreter (IOS32_ENGINE=jit, and this process has no memory to run code from: "
               "IOS32_JIT_CODE_MEMORY is neither two-views nor toggle nor prepared)"], ""))
    for value, why in (("interpreter", "IOS32_ENGINE=interpreter"),
                       ("JIT", "IOS32_ENGINE=JIT is neither jit nor interpreter"),
                       ("", "IOS32_ENGINE is not set, and without it the interpreter runs")):
        rc, said, came_to = _engine_said(M32RUN_JIT, value, "--hthreads")
        check(f"IOS32_ENGINE={value or '(empty)'} is the interpreter, and says why",
              (rc, said, came_to), (0, [f"the interpreter ({why})"], ""))
    rc, said, came_to = _engine_said(M32RUN_JIT, None, "--hthreads")
    check("with no IOS32_ENGINE a harness says nothing of its engine, and has no JIT", (rc, said, came_to), (0, [], ""))
    rc, said, came_to = _engine_said(M32RUN, "jit", "--hthreads")
    check("m32run has no JIT, and says the variable is ignored",
          (rc, said, came_to),
          (0, ["the interpreter (this build has no JIT, and IOS32_ENGINE=jit is ignored)"], ""))

    # ---- the thread probes, through the JIT
    from tests import harness  # noqa: PLC0415
    from tests.checks import objc_threads  # noqa: PLC0415
    named = sorted(name for name in dir(objc_threads)
                   if name.startswith("check_") and getattr(objc_threads, name).__module__ == objc_threads.__name__
                   and "M32RUN" in _reaches(objc_threads, name))
    check("the checks of objc_threads.py that run a probe are the ones run again here", tuple(named), _THREAD_CHECKS)
    before = (harness._checks, len(harness._failures))
    had = (objc_threads.M32RUN, os.environ.get("IOS32_ENGINE"))
    objc_threads.M32RUN = M32RUN_JIT
    os.environ["IOS32_ENGINE"] = "jit"
    print("  -- the thread checks of objc_threads.py, through m32run-jit with IOS32_ENGINE=jit --")
    try:
        for name in _THREAD_CHECKS:
            getattr(objc_threads, name)()
    finally:
        objc_threads.M32RUN = had[0]
        if had[1] is None:
            del os.environ["IOS32_ENGINE"]
        else:
            os.environ["IOS32_ENGINE"] = had[1]
    print("  -- --")
    ran, failed = harness._checks - before[0], len(harness._failures) - before[1]
    check("every assertion of those checks passes through the JIT as it does interpreted", (ran > 100, failed),
          (True, 0))

    # ---- as it is written
    engine = (ROOT / "core/include/ios32/engine.h").read_text()
    check("the choice is one function, which names nothing of the JIT: a build without one reads it too",
          ("inline EngineChoice chooseEngine(bool built_with_jit, const char* (*code_buffer)(const char** why_not)) {\n"
           in engine, "    const char* asked = getenv(\"IOS32_ENGINE\");\n" in engine,
           re.findall(r"\bJit\b|jit\.h|JitCode", re.sub(r"//[^\n]*", "", engine)),
           engine.index("    if (!built_with_jit) {\n") < engine.index("    const char* backing = code_buffer(&why_not);\n")),
          (True, True, [], True))
    host = (ROOT / "core/host/m32run.cpp").read_text()
    launch = read_source("core/host/guest_runtime.mm")
    for who, text, asks in (("the harness", host, "chooseEngine(IOS32_JIT, [](const char** why_not) -> const char* {\n"),
                            ("the launcher", launch,
                             "chooseEngine(IOS32_JIT, asked, [](const char** why_not) -> const char* {\n")):
        check(f"{who} asks it where its session is made, with whether it was built with a JIT, and makes the "
              "session's JIT over the loader only in a build that has one",
              (asks in text,
               text.count("chooseEngine("), text.count("getenv(\"IOS32_ENGINE\")") <= 1,
               re.search(r"#if IOS32_JIT\n(?:.*\n){0,6}?.*new Jit\(\*?(?:s->)?loader\)", text) is not None),
              (True, 1, True, True))
    check("the launcher asks with what its setting says, and the variable beats the setting: with it set the "
          "answer is the harness's own",
          ("inline EngineChoice chooseEngine(bool built_with_jit, EngineAsked asked,\n" in engine,
           "    const char* variable = getenv(\"IOS32_ENGINE\");\n"
           "    if (variable && *variable) return chooseEngine(built_with_jit, code_buffer);\n" in engine,
           "enum class EngineAsked { JIT, Interpreter };" in engine,
           "    case Ios32EngineJIT:\n        asked = EngineAsked::JIT;\n        break;\n" in launch),
          (True, True, True, True))
    check("the launcher's launch line names the engine that runs, and the line after it says why",
          ("         chosen.jit ? \"jit\" : \"interpreter\",\n" in launch,
           "    logf(\"ios32: engine: %s\", chosen.said().c_str());\n" in launch,
           "Ios32EngineInterpreter ? \"interpreter\" : \"recompiler\"" in launch), (True, True, False))
    made = launch.index("        s->jit = new Jit(*s->loader);\n")
    check("...its JIT is made after the loader and before the bridge and the first interpreter",
          launch.index("    s->loader = new Loader();\n") < made < launch.index("    s->bridge = new ObjCBridge(*s->memory, *s->loader);\n")
          < launch.index("    s->interpreter = new Interpreter(*s->image, *s->memory, *s->loader);\n"), True)
    reclaim = launch[launch.index("bool reclaimSession(Session* s) {"):]
    reclaim = reclaim[:reclaim.index("\n}\n")]
    check("...and destroyed where the image is given back: after the bridge has said nothing of the session can "
          "run again, and before the image is unmapped",
          (reclaim.index("    if (s->bridge && !s->bridge->releaseGuestCode()) return false;\n")
           < reclaim.index("    retireJit(s);\n") < reclaim.index("    delete s->image;\n"),
           "    delete s->jit;\n    s->jit = nullptr;\n" in launch, launch.count("retireJit(s);")), (True, True, 2))
    debugging = (ROOT / "docs/debugging.md").read_text()
    check("the debugging note has the variable and the two lines",
          ("IOS32_ENGINE=jit" in debugging, "ios32: engine:" in debugging), (True, True))


def _reaches(mod, name: str) -> str:
    """The source of a module's function with that of every function of the module it names, and theirs."""
    import inspect  # noqa: PLC0415
    own = {n: f for n, f in vars(mod).items() if inspect.isfunction(f) and f.__module__ == mod.__name__}
    seen: set[str] = set()

    def reach(n: str) -> None:
        if n in seen:
            return
        seen.add(n)
        for other in own:
            if other != n and re.search(r"\b" + re.escape(other) + r"\b", inspect.getsource(own[n])):
                reach(other)
    reach(name)
    return "\n".join(inspect.getsource(own[n]) for n in sorted(seen))


def _project_script(name: str) -> str:
    """The shell script of one of the Xcode project's build phases, as the shell reads it."""
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    m = re.search(r'name = "' + re.escape(name) + r'";.*?shellScript = "((?:[^"\\]|\\.)*)";\n', project, re.S)
    if not m:
        return ""
    return re.sub(r"\\(.)", lambda c: "\n" if c[1] == "n" else c[1], m[1])


def _project_settings(project: str) -> dict:
    """The project's build configurations as {(level, name): {setting: value as written}}: `project` for the
    project's own list and `target` for the app's. A value of several lines is kept whole."""
    lists = {}
    for level, title in (("project", 'PBXProject "ios32"'), ("target", 'PBXNativeTarget "ios32"')):
        m = re.search(r"/\* Build configuration list for " + re.escape(title) + r" \*/ = \{\n"
                      r"\t\t\tisa = XCConfigurationList;\n\t\t\tbuildConfigurations = \(\n((?:\t\t\t\t.*\n)*?)"
                      r"\t\t\t\);", project)
        for ident, name in re.findall(r"(\w+) /\* (.*?) \*/,", m[1] if m else ""):
            lists[ident] = (level, name)
    out = {}
    for ident, name, body in re.findall(r"(?m)^\t\t(\w+) /\* (.*?) \*/ = \{\n\t\t\tisa = XCBuildConfiguration;\n"
                                        r"(?:\t\t\tbaseConfigurationReference = \w+ /\* [^*]+ \*/;\n)?"
                                        r"\t\t\tbuildSettings = \{\n((?:\t\t\t\t.*\n)*?)\t\t\t\};\n"
                                        r"\t\t\tname = (?:\"[^\"]*\"|\S+);\n\t\t\};\n", project):
        block = {}
        for m in re.finditer(r"(?m)^\t\t\t\t(\"[^\"]*\"|[\w.]+) = (\((?:\n\t\t\t\t\t.*)*\n\t\t\t\t\)|.*);$", body):
            block[m[1]] = m[2]
        if ident in lists and lists[ident][1] == name:
            out[lists[ident]] = block
    return out


def _scheme(name: str) -> dict:
    """A shared scheme of the project: the configuration of each of its actions, what each builds, and of Run
    its debugger, its launcher and the words of its pre-actions."""
    import xml.etree.ElementTree as ET
    path = ROOT / "ios32.xcodeproj/xcshareddata/xcschemes" / f"{name}.xcscheme"
    if not path.exists():
        return {}
    root = ET.parse(path).getroot()
    launch = root.find("LaunchAction")
    return {
        "configurations": {a.tag: a.get("buildConfiguration") for a in root if a.get("buildConfiguration")},
        "builds": sorted({(r.get("BlueprintIdentifier"), r.get("BuildableName"), r.get("ReferencedContainer"))
                          for r in root.iter("BuildableReference")}),
        "debugger": launch.get("selectedDebuggerIdentifier") if launch is not None else None,
        "launcher": launch.get("selectedLauncherIdentifier") if launch is not None else None,
        "words": " ".join(" ".join(line.lstrip("# ") for c in root.iter("ActionContent")
                                   for line in c.get("scriptText", "").splitlines()).split()),
        "runs": [(c.get("title"), [line for line in c.get("scriptText", "").splitlines()
                                   if line.strip() and not line.startswith("#")])
                 for c in root.iter("ActionContent")],
    }


@tier("anywhere")
def check_the_app_is_built_two_ways() -> None:
    """The project has a configuration and a scheme for the build with the JIT, and one command makes its unsigned .ipa; the scheme `ios32` builds what it built.

    The app is built two ways: for the App Store without the JIT, which is
    not submitted for now, and as an unsigned .ipa with it, which is what
    is published, for whoever signs it themselves. The build with the JIT
    was a setting on the command line
    (`xcodebuild ... IOS32_JIT=1`), which Xcode itself could make only by
    editing the project.

    The project has a third configuration, Release-JIT, at both of its
    levels: Release with IOS32_JIT = 1 and not one other difference, held
    here setting by setting so that the two cannot drift. And a second
    shared scheme, `ios32 JIT`, every action of which uses it. The scheme
    `ios32` and the configurations Debug and Release are as they were, and
    Release is what an archive of `ios32` builds: the App Store's build
    has no JIT because the project's number is still 0 there.

    The JIT scheme's Run has no debugger. On a phone whose code signing
    TXM guards, the app asks the debugger that is attached to prepare its
    JIT's memory with a breakpoint the debugger's script answers; Xcode's
    own debugger is a debugger attached and has no such script, so the
    app would stop there with nothing to answer it. A scheme has no place
    for a comment, so the words are a Run pre-action whose script is only
    comments.

    tools/make_ipa.sh is the one command: the JIT scheme built for
    generic/platform=iOS with code signing off, its ios32.app under
    Payload, zipped, under build/ and named after the version and the
    build number the bundle carries and the commit, with its SHA-256
    beside it. Nothing in
    the project's script phases names a configuration, so each is right
    for the third as it was for the two.
    """
    print("\nthe app is built two ways")
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    settings = _project_settings(project)
    check("the project and its target have three configurations each, by the same names, and Release is what a "
          "build is given when it names none",
          (sorted(settings), re.findall(r"defaultConfigurationName = (\S+);", project)),
          (sorted((level, name) for level in ("project", "target") for name in ("Debug", "Release", "Release-JIT")),
           ["Release", "Release"]))
    for level in ("project", "target"):
        plain, jit = settings.get((level, "Release"), {}), settings.get((level, "Release-JIT"), {})
        check(f"Release-JIT is Release with IOS32_JIT = 1 and no other difference: the {level}'s settings, one by one",
              ({k: (plain.get(k), jit.get(k)) for k in sorted(set(plain) | set(jit)) if plain.get(k) != jit.get(k)},
               len(plain) > 20),
              ({"IOS32_JIT": ("0", "1")} if level == "project" else {}, True))
    for name in ("Check the bridge tables", "Build capstone and libffi", "Build the Rust core",
                 "List the licences", "Stamp the commit"):
        script = _project_script(name)
        check(f"the phase \"{name}\" names no configuration and no products directory by one: it is right for "
              "whichever is built",
              (bool(script), re.findall(r"CONFIGURATION\b|Release|Debug|iphoneos/|iphonesimulator/", script)),
              (True, ["Release", "Debug"] if name == "Build the Rust core" else []))
    rust = _project_script("Build the Rust core")
    check("...the Rust core's two words are of cargo's profile, which is release whatever the configuration, "
          "and says so",
          ("# whatever the configuration: a Debug build of the app still wants the\n" in rust,
           rust.count("--release"), rust.count("/release/")), (True, 1, 1))

    plain, jit = _scheme("ios32"), _scheme("ios32 JIT")
    check("the scheme `ios32` is as it was: Debug to run, test and analyze, Release to profile and archive, with "
          "the debugger",
          (plain.get("configurations"), plain.get("debugger"), plain.get("launcher")),
          ({"TestAction": "Debug", "LaunchAction": "Debug", "ProfileAction": "Release", "AnalyzeAction": "Debug",
            "ArchiveAction": "Release"}, "Xcode.DebuggerFoundation.Debugger.LLDB",
           "Xcode.DebuggerFoundation.Launcher.LLDB"))
    check("the scheme `ios32 JIT` uses Release-JIT for every action it has, and builds the same target",
          (jit.get("configurations"), jit.get("builds") == plain.get("builds"), jit.get("builds")),
          ({action: "Release-JIT" for action in ("TestAction", "LaunchAction", "ProfileAction", "AnalyzeAction",
                                                 "ArchiveAction")}, True,
           [("5185AFF33021B991002D7EF2", "ios32.app", "container:ios32.xcodeproj")]))
    check("...and its Run attaches no debugger: none is chosen, and the launcher is the one that only starts "
          "the process",
          (jit.get("debugger"), jit.get("launcher")), ("", "Xcode.IDEFoundation.Launcher.PosixSpawn"))
    words = jit.get("words", "")
    check("...which the scheme says why in the only words it has, a Run pre-action that runs nothing: the "
          "breakpoint a debugger's script answers, and Xcode's own with no script",
          ([w for w in ("\"Debug executable\" off", "brk #0xf00d", "Xcode's own debugger is a debugger attached",
                        "nothing answers", "Release-JIT", "tools/make_ipa.sh") if w not in words],
           jit.get("runs")), ([], [("Why this scheme runs with no debugger", ["exit 0"])]))

    ipa = (ROOT / "tools/make_ipa.sh")
    script = ipa.read_text() if ipa.exists() else ""
    code = "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))
    check("tools/make_ipa.sh builds that scheme and configuration for a device in general with nothing signing "
          "it, and zips the app under Payload",
          ([w for w in ('SCHEME="ios32 JIT"\n', "CONFIGURATION=Release-JIT\n",
                        'xcodebuild -project ios32.xcodeproj -scheme "$SCHEME" -configuration "$CONFIGURATION" \\\n'
                        "  -destination 'generic/platform=iOS' -derivedDataPath \"$DERIVED\" \\\n"
                        "  CODE_SIGNING_ALLOWED=NO build\n",
                        "APP=$DERIVED/Build/Products/$CONFIGURATION-iphoneos/ios32.app\n",
                        'cp -R "$APP" "$STAGE/Payload/ios32.app"\n',
                        '(cd "$STAGE" && zip -qry "../$NAME.ipa" Payload)\n') if w not in script],
           subprocess.run(["/bin/sh", "-n", str(ipa)], capture_output=True, text=True).returncode,
           os.access(ipa, os.X_OK)), ([], 0, True))
    check("...under build/ and nowhere in the tree, named after the version, the build number and the commit, "
          "and after a tree that is not the commit as that",
          ("OUT=build/ipa\nDERIVED=$OUT/derived\nSTAGE=$OUT/stage\n" in script,
           "NAME=PurpleEmulator-$VERSION-build$NUMBER-jit-$COMMIT\nIPA=$OUT/$NAME.ipa\n" in script,
           'H=$(git rev-parse --short=7 HEAD)\nSTAMP=$H\nCOMMIT=$H\nif [ -n "$(git status --porcelain)" ]; then\n'
           '  STAMP="$H+"\n  COMMIT="$H-dirty"\nfi\n' in script,
           re.findall(r"(?m)^\s*(?:rm -rf|mkdir -p) (.*)$", code)),
          (True, True, True, ['"$OUT"', '"$STAGE" "$IPA" "$IPA.sha256"', '"$STAGE/Payload"', '"$STAGE"']))
    check("...the version and the build number being the bundle's own, numbers and dots or refused, and the "
          "SHA-256 written beside the .ipa under its name",
          ('VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Info.plist" '
           '2>/dev/null || true)\n' in script,
           'NUMBER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Info.plist" 2>/dev/null || true)\n'
           in script,
           'case "$VERSION:$NUMBER" in\n  [0-9]*.[0-9]*:[0-9]*) ;;\n' in script,
           'case "$VERSION$NUMBER" in\n  *[!0-9.]*) echo' in script,
           '(cd "$OUT" && shasum -a 256 "$NAME.ipa" > "$NAME.ipa.sha256")\n' in script,
           script.find("grep -q ' T _ios32_jit_run$'") < script.find("VERSION=$(") < script.find("NAME=Purple")
           < script.find('mkdir -p "$STAGE/Payload"')), (True, True, True, True, True, True))
    check("...and refuses to pack what is not this tree's build with the JIT: the bundle's own stamp, and the "
          "Rust JIT's entry among the executable's symbols",
          ('BUILT=$(cat "$APP/ios32-commit.txt" 2>/dev/null || true)\nif [ "$BUILT" != "$STAMP" ]; then\n' in script,
           "if ! nm \"$APP/ios32\" 2>/dev/null | grep -q ' T _ios32_jit_run$'; then\n" in script,
           script.index('if [ "$BUILT" != "$STAMP" ]') < script.index("grep -q ' T _ios32_jit_run$'")
           < script.index('mkdir -p "$STAGE/Payload"')), (True, True, True))
    stamp = _project_script("Stamp the commit")
    check("...the stamp being what the project's last phase writes into every build's bundle, with the same + "
          "for a tree with edits",
          ("H=$(git rev-parse --short=7 HEAD 2>/dev/null || echo unknown)\n" in stamp,
           'if [ -n "$(git status --porcelain 2>/dev/null)" ]; then H="$H+"; fi\n' in stamp,
           "  printf '%s' \"$H\" > \"$D/ios32-commit.txt\"\n" in stamp), (True, True, True))
    building, using = (" ".join((ROOT / "docs" / n).read_text().split()) for n in ("building.md", "using.md"))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say how each of the two is made, and what whoever installs the .ipa needs",
          ([w for w in ("tools/make_ipa.sh", "`ios32 JIT`", "Release-JIT", "Debug executable") if w not in building]
           + [w for w in ("get-task-allow", "universal.js") if w not in using],
           [w for w in ("Release-JIT", "`ios32 JIT`", "tools/make_ipa.sh") if w not in notes]), ([], []))



def _workflow_jobs(text: str) -> dict[str, str]:
    """A workflow's jobs by their keys, each the lines under its key: what follows `jobs:`, cut where a line is
    a key indented by two."""
    out: dict[str, str] = {}
    key = None
    for line in text.split("\njobs:\n", 1)[1].splitlines() if "\njobs:\n" in text else []:
        found = re.match(r"^  ([\w-]+):$", line)
        if found:
            key = found[1]
            out[key] = ""
        elif key:
            out[key] += line + "\n"
    return out


@tier("anywhere")
def check_what_a_release_has_is_built_by_continuous_integration() -> None:
    """Continuous integration makes the .ipa with tools/make_ipa.sh and the add-on's packages with tools/make_addon.sh, one for each kind of jailbreak, for a tag of a version and when asked, and puts them into a draft release of the tag; every action a workflow uses is a commit.

    They are what is published, so a release has ones that a person did
    not build on their own Mac: .github/workflows/release.yml runs on Apple's
    runner for a tag v<major>.<minor>.<patch> and for a run somebody asks
    for, and on nothing else, a minute of that runner costing about ten of
    Linux's. It runs the one command a developer runs for each, and refuses
    what that makes unless it is one file of each, of the commit (no -dirty) and with
    its SHA-256; the name the workflow looks for is the name the script gives.
    A tag is held to the version the project gives the app before the .ipa is
    built, so a release's name and its bundle cannot disagree; the package has
    the version from there too (tests/checks/addon.py).

    The builds run the tree's code, and its dependencies', with a token that
    reads and nothing more, and each on a runner of its own: Theos and what
    else the package alone is made with are not beside the .ipa. Only the
    release's job may write, and it runs nothing of the tree -- no checkout,
    and no action but the one that takes an artifact -- before `gh` makes a
    draft release of the tag from them, which a person reads and publishes.

    Every action any workflow uses is named by its commit, 40 hex digits,
    with the release it is beside it as a comment (Renovate keeps both), so
    that a tag moved after the fact runs nothing new; and one action is the
    same commit in every workflow. Another repository checked out is named by
    its commit as well.
    """
    print("\nwhat a release has is built by continuous integration")
    workflows = ROOT / ".github/workflows"
    text = (workflows / "release.yml").read_text() if (workflows / "release.yml").exists() else ""
    head = text.split("\njobs:\n", 1)[0]
    on = re.search(r"(?ms)^on:\n(.*?)^\S", head)
    check("it runs for a tag v<major>.<minor>.<patch> and when somebody asks, and on nothing else, and its token "
          "reads and does nothing more where a job does not say otherwise",
          (on[1] if on else None, re.findall(r"(?m)^permissions:\n((?:  .*\n)+)", head)),
          ("  push:\n    tags: ['v[0-9]*.[0-9]*.[0-9]*']\n  workflow_dispatch:\n\n", ["  contents: read\n"]))
    jobs = _workflow_jobs(text)
    build, addon, release = jobs.get("ipa", ""), jobs.get("addon", ""), jobs.get("release", "")
    check("...three jobs: the two builds on Apple's runner, neither after the other, and after both the release's, "
          "for a pushed tag alone",
          (sorted(jobs), ["    runs-on: xcode-27\n" in job and "    needs:" not in job for job in (build, addon)],
           "    needs: [ipa, addon]\n" in release,
           "    if: github.event_name == 'push' && github.ref_type == 'tag'\n" in release),
          (["addon", "ipa", "release"], [True, True], True, True))
    check("...the builds have no permissions of their own, and the release's job writes contents and runs nothing "
          "of the tree: no checkout, and no action but the one that takes an artifact",
          ("permissions:" in build + addon, re.findall(r"(?m)^    permissions:\n((?:      .*\n)+)", release),
           re.findall(r"(?m)^\s+uses: ([\w-]+/[\w-]+)@", release)),
          (False, ["      contents: write\n"], ["actions/download-artifact"] * 2))
    script = (ROOT / "tools/make_ipa.sh").read_text() if (ROOT / "tools/make_ipa.sh").exists() else ""
    check("...the build holds a tag to the project's MARKETING_VERSION before it builds, runs tools/make_ipa.sh, "
          "takes the one .ipa of the name the script gives, refuses one not of the commit, and keeps it with its "
          "SHA-256 under its own name",
          ("awk '$1 == \"MARKETING_VERSION\" { print $3; exit }'" in build,
           '          test "v$version" = "$GITHUB_REF_NAME"\n' in build,
           -1 < build.find("Hold the tag to the app's version") < build.find("          tools/make_ipa.sh\n"),
           "          set -- build/ipa/PurpleEmulator-*.ipa\n" in build, "NAME=PurpleEmulator-$VERSION-" in script,
           '          case "$1" in *-dirty.ipa) echo' in build,
           "          name: ${{ steps.pack.outputs.name }}\n" in build,
           "            build/ipa/${{ steps.pack.outputs.name }}.ipa.sha256\n" in build),
          (True, True, True, True, True, True, True, True))
    script = (ROOT / "tools/make_addon.sh").read_text()
    check("...the packages' build runs tools/make_addon.sh for each kind of jailbreak with the two Theos it checked "
          "out, takes the one package of each of the name the script gives, refuses one not of the commit, and keeps "
          "them with their SHA-256",
          (-1 < addon.find("          THEOS: ${{ github.workspace }}/build/theos\n")
           < addon.find("          ROOTHIDE_THEOS: ${{ github.workspace }}/build/roothide-theos\n")
           < addon.find("          tools/make_addon.sh rootless rootful roothide\n")
           < addon.find("          for kind in rootless rootful roothide; do\n"),
           '            set -- build/addon/PurpleAddon-*-"$kind"-*.deb\n' in addon,
           'name="PurpleAddon-$version-build$number-$kind-$commit"' in script,
           '            case "$1" in *-dirty.deb) echo' in addon,
           "          name: ${{ steps.pack.outputs.name }}\n" in addon,
           "            build/addon/PurpleAddon-*.deb\n            build/addon/PurpleAddon-*.deb.sha256\n" in addon),
          (True, True, True, True, True, True))
    others = re.findall(r"(?m)^          repository: (\S+)\n          ref: (\S+)\n((?:          .*\n)*)", addon)
    check("...Theos, its SDK and roothide's Theos being each a commit of theirs, checked out where the tree has no "
          "edits by them, and in no other job",
          ([name for name, _, _ in others], [bool(re.fullmatch("[0-9a-f]{40}", ref)) for _, ref, _ in others],
           [re.findall(r"path: (\S+)", said) for _, _, said in others], text.count("repository:"),
           "build/" in (ROOT / ".gitignore").read_text().splitlines()),
          (["theos/theos", "theos/sdks", "roothide/theos"], [True] * 3,
           [["build/theos"], ["build/theos/sdks"], ["build/roothide-theos"]], 3, True))
    # What the job says, with a `gh` that says what it was given.
    said = release[release.index("        run: |\n          cd release\n"):].split("\n", 1)[1]
    kinds = ("rootless", "rootful", "roothide")
    given = {}
    for missing in ("", "roothide"):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "release").mkdir()
            files = ["App-1-jit-abc.ipa", *(f"PurpleAddon-1-build2-{k}-abc.deb" for k in kinds if k != missing)]
            for name in files:
                (Path(tmp) / "release" / name).write_text(name)
                (Path(tmp) / "release" / f"{name}.sha256").write_text(
                    f"{hashlib.sha256(name.encode()).hexdigest()}  {name}\n")
            (Path(tmp) / "gh").write_text('#!/bin/sh\necho "$@"\n')
            (Path(tmp) / "gh").chmod(0o755)
            r = subprocess.run(["bash", "-e", "-c", textwrap.dedent(said)], cwd=tmp, capture_output=True, text=True, timeout=60,
                               env={"PATH": f"{tmp}:/usr/bin:/bin", "IPA": files[0], "GITHUB_REF_NAME": "v1.0.0",
                                    "GITHUB_REPOSITORY": "a/b"})
            given[missing] = (r.returncode == 0, [line for line in r.stdout.splitlines() if line.startswith("release ")])
    names = ["App-1-jit-abc.ipa", *(f"PurpleAddon-1-build2-{k}-abc.deb" for k in kinds)]
    check("...and the release is a draft of the tag, of the .ipa and the three packages and the SHA-256 of each, which "
          "are checked first, or there is none", given,
          {"": (True, [" ".join(["release create v1.0.0 --repo a/b --verify-tag --draft --title Purple Emulator 1.0.0",
                              "--generate-notes", names[0], f"{names[0]}.sha256", *sorted(names[1:]),
                              *sorted(f"{n}.sha256" for n in names[1:])])]), "roothide": (False, [])})
    pins: dict[str, list[tuple[str, str]]] = {}
    for path in sorted(workflows.glob("*.yml")):
        for line in path.read_text().splitlines():
            found = re.match(r"^\s+(?:- )?uses: (\S+)(.*)$", line)
            if found:
                pins.setdefault(path.name, []).append((found[1], found[2]))
    loose = [(name, used, said) for name, found in pins.items() for used, said in found
             if not re.fullmatch(r"[\w.-]+/[\w./-]+@[0-9a-f]{40}", used)
             or not re.fullmatch(r" # v\d+(?:\.\d+){0,2}", said)]
    commits: dict[str, set[tuple[str, str]]] = {}
    for found in pins.values():
        for used, said in found:
            action, _, commit = used.partition("@")
            commits.setdefault(action, set()).add((commit, said.strip()))
    check("every action a workflow uses is a commit's 40 hex digits with its release beside it, and one action is "
          "one commit in every workflow",
          (sorted(pins), loose, {action: sorted(c) for action, c in commits.items() if len(c) > 1}),
          (["release.yml", "tests.yml"], [], {}))
    # pip runs `rustc --version` and ends it after half a second, which in this
    # tree is an installation of rust-toolchain.toml's release, cut off.
    jobs = [job for path in sorted(workflows.glob("*.yml"))
            for job in re.split(r"(?m)^  (?=[\w-]+:$)", path.read_text().partition("\njobs:\n")[2]) if "pip install" in job]
    check("a job that uses pip has installed the Rust toolchain before it",
          [0 <= job.find("rustup toolchain install") < job.find("pip install") for job in jobs], [True, True])


def _built_apps() -> list:
    """Every ios32.app a build has left under build/ that was built from the tree as it stands.

    A derived data directory keeps its products until somebody builds there
    again -- build/xcode is the person's own, and a product of last week's
    commit is still in it -- and a product of another tree says nothing of
    this one. Which tree an app was built from is its stamp: the
    commit-stamp phase writes the commit into ios32-commit.txt in the
    bundle, with a `+` where the tree had edits. An app is read here when
    its stamp is this tree's HEAD and this tree has no edits; any other is
    named and passed over, so that a suite run in a tree with edits reads
    none.
    """
    head = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--short=7", "HEAD"],
                          capture_output=True, text=True).stdout.strip()
    edited = bool(subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain"],
                                 capture_output=True, text=True).stdout.strip())
    found = set()
    for pattern in ("*/Build/Products/*/ios32.app", "*/*/Build/Products/*/ios32.app"):
        found.update(p for p in (ROOT / "build").glob(pattern) if (p / "ios32").is_file())
    this_tree = []
    for app in sorted(found):
        stamp_file = app / "ios32-commit.txt"
        stamp = stamp_file.read_text().strip() if stamp_file.is_file() else ""
        if stamp == head and not edited:
            this_tree.append(app)
        else:
            print(f"  \033[33mpassed over\033[0m {app.relative_to(ROOT / 'build')}: built from "
                  f"{stamp or 'a tree it does not name'}, and this tree is {head}{'+' if edited else ''}")
    return this_tree


def _text_words(binary) -> list[int]:
    """The offsets of `brk #0xf00d` among the instructions of a Mach-O's __TEXT,__text."""
    out = subprocess.run(["xcrun", "otool", "-l", str(binary)], capture_output=True, text=True).stdout
    m = re.search(r"sectname __text\n\s+segname __TEXT\n\s+addr \S+\n\s+size (0x[0-9a-f]+)\n\s+offset (\d+)\n", out)
    if not m:
        return []
    size, offset = int(m[1], 16), int(m[2])
    with open(binary, "rb") as fh:
        fh.seek(offset)
        text = fh.read(size)
    hits, at = [], text.find(b"\xa0\x01\x3e\xd4")
    while at >= 0:
        if at % 4 == 0:
            hits.append(at)
        at = text.find(b"\xa0\x01\x3e\xd4", at + 1)
    return hits


def _what_a_built_app_has(app) -> dict:
    """What of the JIT is in a built ios32.app, each as a count or a list: see
    check_a_built_app_is_one_build_or_the_other."""
    binary = app / "ios32"
    names = [line.split()[-1] for line in
             subprocess.run(["xcrun", "nm", str(binary)], capture_output=True, text=True).stdout.splitlines() if line]
    data = binary.read_bytes()
    return {
        "the Rust JIT's symbols": sum(n.startswith("_ios32_jit_") for n in names) > 0,
        "ios32::Jit's and ios32::JitCode's": sum(re.match(r"__ZNK?5ios32(3Jit|7JitCode)", n) is not None
                                                 for n in names) > 0,
        "the making of the state": sorted({n for n in names if n in ("_jitSignalsRead", "_jitGate",
                                                                     "_ios32_jit_code_map", "_ios32_jit_code_test")}),
        "brk #0xf00d": len(_text_words(binary)),
        "the state's line with its signals": data.count(b"ios32: JIT on this %s: "),
        "the probe of memory to run code from, in that line": data.count(
            b"anon maxprot %c%c%c mprotect r-x took effect %d | MAP_JIT %s"),
        "the line of a build without": data.count(b"ios32: JIT: not built: this build has no JIT in it"),
    }


_WITHOUT_THE_JIT = {
    "the Rust JIT's symbols": False, "ios32::Jit's and ios32::JitCode's": False, "the making of the state": [],
    "brk #0xf00d": 0, "the state's line with its signals": 0,
    "the probe of memory to run code from, in that line": 0,
    "the line of a build without": 1,
}
_WITH_THE_JIT = {
    "the Rust JIT's symbols": True, "ios32::Jit's and ios32::JitCode's": True,
    "the making of the state": ["_ios32_jit_code_map", "_ios32_jit_code_test", "_jitGate", "_jitSignalsRead"],
    "brk #0xf00d": 1, "the state's line with its signals": 1,
    "the probe of memory to run code from, in that line": 1,
    "the line of a build without": 0,
}


@tier("local")
def check_a_built_app_is_one_build_or_the_other() -> None:
    """Whatever ios32.app a build has left under build/ is the build without the JIT with nothing of it, or the build with the JIT with all of it.

    The suite builds no app: xcodebuild does, into a derived data
    directory somebody chose, and tools/make_ipa.sh into build/ipa. This
    reads whichever products are there and were built from this tree -- any
    build/*/Build/Products/*/ios32.app, one directory deeper too, whose
    stamp is this commit with no edits (_built_apps) -- and holds each to
    one of two lists, whole.

    Which list is not the product's to say. It is the library the build
    was handed: the phase that builds the Rust core leaves
    libios32_core.a beside the app, made with the Cargo feature `jit` or
    without it by the build's IOS32_JIT. And a product of the
    configuration Release-JIT is the build with the JIT whatever is
    beside it.

    Without the JIT, the executable has no symbol of the Rust JIT, none of
    ios32::Jit or ios32::JitCode, none of the functions the state is made
    by; no `brk #0xf00d` among its instructions; and neither the state's
    line nor what that line says of memory to run code from, which is
    the probe's: what it has is the one line that says the build has no
    JIT. With the JIT it has each of
    those, the breakpoint once, and not that line.

    (The names that say *whether* there is a JIT are in both, and are not
    the JIT: jitState and its three, the runtime's Ios32JitState and the
    launcher's JitState.)
    """
    print("\na built app is one build or the other")
    apps = _built_apps()
    if not apps:
        print("  \033[33mskip\033[0m no app under build/ was built from this tree (xcodebuild -derivedDataPath "
              "build/... of this commit with no edits, or tools/make_ipa.sh)")
        return
    kinds = {}
    for app in apps:
        where = str(app.relative_to(ROOT / "build"))
        configuration = app.parent.name
        library = app.parent / "libios32_core.a"
        handed = None
        if library.exists():
            out = subprocess.run(["xcrun", "nm", str(library)], capture_output=True, text=True).stdout
            handed = " T _ios32_jit_run\n" in out
        with_jit = handed if handed is not None else configuration.startswith("Release-JIT-")
        check(f"{where}: a product of Release-JIT was handed the library with the JIT, and one of Debug or Release "
              "the library its IOS32_JIT asked for",
              (configuration.startswith("Release-JIT-") and not with_jit, handed is not None), (False, True))
        kinds[where] = with_jit
        check(f"{where}: {'the build with the JIT has all of it' if with_jit else 'the build without the JIT has nothing of it'}",
              _what_a_built_app_has(app), _WITH_THE_JIT if with_jit else _WITHOUT_THE_JIT)
    print(f"  ({len(apps)} built here: {sum(not k for k in kinds.values())} without the JIT, "
          f"{sum(kinds.values())} with)")


_LOG_CHECK = ROOT / "build/log_under_debugger_check"


@tier("mac")
def check_a_jit_builds_log_is_its_file_under_a_debugger() -> None:
    """In a build with the JIT a line said while a debugger is attached is in the log's file, and the file is the log from before main.

    A phone's log of a run whose JIT became ready began at the test
    block: no "log at" line, no "linked" line, and none of the lines of
    the preparation -- the debugger asked, its answer, the seconds, the
    bytes charged, the debugger sent away. The process had been launched
    under StikDebug.

    The log is a file because stderr is pointed at one, and NSLog writes
    each line to stderr as well as to the system's log. It does the
    second only while no debugger is attached: for a process that is
    being traced CoreFoundation leaves stderr to the system's log, which
    copies its lines there only where the environment asks it to
    (OS_ACTIVITY_DT_MODE, which Xcode sets, or CFLOG_FORCE_STDERR). Under
    any other debugger a line reaches the system's log and no file -- and
    the first line said after the debugger had been sent away was the
    test block's.

    So a build with the JIT has an NSLog of its own
    (core/host/log_under_debugger.h), which this
    executable's calls are bound to in place of Foundation's, and the
    launcher's Swift a function of the same name that comes to it
    (ios32/JitLog.swift). It says the line to the system's log as
    Foundation's does, and while a debugger is attached and nothing
    copies that log to stderr it writes the line to stderr itself, in
    NSLog's form. And the file is opened before main in such a build
    (logFromTheStart), not at the first question of the JIT's state.

    Held on the Mac, whose CoreFoundation is the phone's in this: the
    part compiled as the app compiles it, in a process that marks itself
    traced (PT_TRACE_ME; P_TRACED is what both ask after). With
    Foundation's NSLog alone the line said under the debugger is not in
    the file, which is the fault; with the app's it is there once, and
    once still where the environment has the system's log copy it.

    A build without the JIT has none of this. The one debugger it meets
    is Xcode's, which asks for the copy.
    """
    print("\na JIT build's log is its file under a debugger")
    part = ROOT / "core/host/log_under_debugger.h"
    sources = [ROOT / "tools/log_under_debugger_check.mm", part]
    plain = _LOG_CHECK.with_name(_LOG_CHECK.name + "-foundation")
    fresh = all(b.exists() and all(b.stat().st_mtime >= p.stat().st_mtime for p in sources)
                for b in (_LOG_CHECK, plain))
    check("build/log_under_debugger_check and its -foundation are there and no older than what they are built from",
          fresh, True)
    if not fresh:
        return
    tmp = ROOT / "build/tmp"
    tmp.mkdir(parents=True, exist_ok=True)

    def said(binary, **env) -> tuple:
        log = tmp / f"{binary.name}.log"
        had = {k: v for k, v in os.environ.items() if k not in ("OS_ACTIVITY_DT_MODE", "CFLOG_FORCE_STDERR")}
        r = subprocess.run([str(binary), str(log)], capture_output=True, text=True, timeout=60, env={**had, **env})
        lines = log.read_text().splitlines() if log.exists() else []
        # A line as NSLog writes it to stderr, or as the system's log copies it there (with the zone).
        form = re.compile(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}(?:\d{3}[+-]\d{4})? "
                          + re.escape(binary.name) + r"\[\d+:\d+\] (.*)")
        words = [form.fullmatch(line)[1] if form.fullmatch(line) else "NOT A LINE OF NSLOG'S: " + line
                 for line in lines]
        return r.returncode, r.stdout.split(), words

    traced = ["traced", "before:", "0", "traced", "after:", "1"]
    before, under = "with no debugger: an object and 1", "under a debugger: an object and 2"
    check("the fault, with Foundation's NSLog alone: a process that is being traced leaves the line out of the "
          "file its stderr is", said(plain), (0, traced, [before]))
    check("with the app's NSLog the line is in the file, once, in NSLog's own form, and so is one that came from "
          "the launcher's Swift; a line with no debugger is Foundation's to write, once, as it was",
          said(_LOG_CHECK),
          (0, traced, ["said before the log is the file", before, under,
                       "under a debugger, from Swift: an object and 3"]))
    for variable in ("OS_ACTIVITY_DT_MODE", "CFLOG_FORCE_STDERR"):
        run = said(_LOG_CHECK, **{variable: "YES"})
        check(f"...and where {variable} has the system's log copy its lines to stderr, the line under the debugger "
              "is the copy alone: once, and not again from here",
              (run[0], run[2].count(under), run[2].count("under a debugger, from Swift: an object and 3")),
              (0, 1, 1))

    text = part.read_text()
    code = re.sub(r"//[^\n]*", "", text)
    check("the app's NSLog is one definition, in C, which Foundation's own NSLogv says the line to the system's "
          "log through; it writes to stderr only once stderr is the log's file, while a debugger is attached, and "
          "where nothing copies the system's log there",
          ('extern "C" {\n' in code and "void NSLog(NSString* format, ...) {\n" in code,
           "void Ios32LogV(NSString* format, va_list arguments) {\n"
           "    if (!g_log_is_the_file.load(std::memory_order_acquire) || !debuggerAttachedNow() || "
           "systemLogCopiesToStderr()) {\n        NSLogv(format, arguments);\n        return;\n    }\n" in code,
           "    writeLogLine(text);\n    systemLog(@\"%@\", text);\n" in code,
           'getenv("OS_ACTIVITY_DT_MODE") || getenv("CFLOG_FORCE_STDERR")' in code,
           "    return (info.kp_proc.p_flag & P_TRACED) != 0;\n" in code, len(re.findall(r"\bNSLog\(", code))),
          (True, True, True, True, True, 1))
    launch = (ROOT / "core/host/guest_runtime.mm").read_text()
    check("the runtime includes it only in a build with the JIT, before anything of it calls NSLog",
          ('#if IOS32_JIT\n#include "log_under_debugger.h"\n#endif\n' in launch,
           launch.count('#include "log_under_debugger.h"'),
           launch.index('#include "log_under_debugger.h"') < launch.index("NSLog(")),
          (True, 1, True))
    unit = read_source("core/host/guest_runtime.mm")
    opened = unit[unit.index("void openLogFile() {\n"):unit.index("void redirectLogToFile() {\n")]
    redirect = unit[unit.index("void redirectLogToFile() {\n"):]
    redirect = redirect[:redirect.index("\n}\n")]
    check("the file is opened in one function, which says so to that NSLog as soon as stderr is the file, before "
          "its own first line",
          (opened.index('    freopen(path.UTF8String, "w", stderr);\n')
           < opened.index("#if IOS32_JIT\n") < opened.index("    g_log_is_the_file.store(true, std::memory_order_release);\n#endif\n")
           < opened.index('    NSLog(@"ios32: log at %@ (the %d runs before this one are in %@)"')
           < opened.index('    NSLog(@"ios32: linked %@ (this file compiled "'), opened.count("freopen(")), (True, 1))
    check("...before main in a build with the JIT, by a constructor that does that and no more -- the state is "
          "made where it was, at the launcher's first question -- and in a build without, where it was",
          ("#if IOS32_JIT\n" in opened
           and "__attribute__((constructor)) void logFromTheStart() {\n    @autoreleasepool {\n"
               "        openLogFile();\n    }\n}\n#endif\n" in opened,
           "    static bool done = false;\n    if (done) return;\n    done = true;\n    openLogFile();\n" in redirect,
           redirect.index("    openLogFile();\n") < redirect.index("    jitStateLog(["),
           len(re.findall(r"\blogFromTheStart\(\) \{", unit)),
           "jitState" in opened.split("__attribute__((constructor))")[1]),
          (True, True, True, 1, False))
    swift = (ROOT / "ios32/JitLog.swift").read_text()
    header = (ROOT / "core/host/guest_runtime.h").read_text()
    check("the launcher's Swift has its NSLog in a build with the JIT and in no other: a file whole under the "
          "condition, which hands the line to the same function",
          (swift.startswith("#if IOS32_JIT\n"), swift.rstrip().endswith("#endif"), swift.count("#if "),
           "func NSLog(_ format: String, _ arguments: CVarArg...) {\n"
           "    withVaList(arguments) { Ios32LogV(format, $0) }\n}\n" in swift,
           "FOUNDATION_EXPORT void Ios32LogV(NSString *format, va_list arguments) NS_FORMAT_FUNCTION(1, 0);\n"
           in header), (True, True, 1, True, True))
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the debugging note says what a log under a debugger has in it",
          ([w for w in ("OS_ACTIVITY_DT_MODE", "log_under_debugger.h", "before main") if w not in debugging]), [])


@tier("mac")
def check_the_apps_build_has_the_jit_under_one_number() -> None:
    """The app is built with the JIT or without it by one build setting, IOS32_JIT, which is 0 in the project.

    The app could not be built with the JIT at all: the project listed
    neither of the JIT's two C++ files, its library was the one without the
    Cargo feature, and no file of it was compiled with the macro.

    A build with the JIT differs by one number now. `IOS32_JIT = 0` is a
    build setting of the project, in Debug and in Release, and 1 in
    Release-JIT, which is Release with that number and nothing else
    (check_the_app_is_built_two_ways); `xcodebuild ... IOS32_JIT=1` is a
    build with the JIT too, whatever the configuration. The setting is
    handed to every C, C++ and Objective-C++ file as the macro of the same
    name. core/src/jit.cpp and core/src/jit_host.cpp are in the project's
    sources, each whole file under `#if IOS32_JIT`, so the list of sources
    is one list and a build without the JIT compiles them to nothing. And
    the phase that builds the Rust core builds the library with the Cargo
    feature `jit`, into build/rust-jit, where the setting is 1 -- and into
    build/rust without it, as before, so neither library ever stands where
    the other is expected.

    So a build without the JIT has none of it: no symbol of the Rust JIT in
    its library, nothing of the two files in its objects, and in its
    interpreter neither the member that says which JIT nor the test of it.
    Which engine a session of a build with the JIT runs in is the
    launcher's setting's to say where the process's JIT is ready, and
    IOS32_ENGINE's over it (check_the_session_jit_is_chosen_by_ios32_engine,
    check_the_jit_state_is_one_answer_of_the_process).
    """
    print("\nthe app's build has the JIT under one number")
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    settings = _project_settings(project)
    check("the project has one setting for it: 0 in Debug and in Release, and 1 in Release-JIT",
          ({name: block.get("IOS32_JIT") for (level, name), block in settings.items() if level == "project"},
           len(re.findall(r"(?m)^\t\t\t\tIOS32_JIT = ", project)),
           [name for (level, name), block in settings.items() if level == "target" and "IOS32_JIT" in block]),
          ({"Debug": "0", "Release": "0", "Release-JIT": "1"}, 3, []))
    check("...which every C, C++ and Objective-C++ file is handed as the macro, in each",
          (project.count('\t\t\t\t\t"IOS32_JIT=$(IOS32_JIT)",\n'),
           len(re.findall(r"GCC_PREPROCESSOR_DEFINITIONS = \(\n(?:\t\t\t\t\t.*\n)*?\t\t\t\t\t\"IOS32_JIT=\$\(IOS32_JIT\)\",\n",
                          project)), project.count("GCC_PREPROCESSOR_DEFINITIONS")), (3, 3, 3))
    check("...and the Swift as a compilation condition of the same name, only where it is 1: the condition is "
          "made of the number, in each configuration, so a build has the one with the other however it was asked for",
          ({name: (block.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS"), block.get("IOS32_JIT_SWIFT_1"),
                   "IOS32_JIT_SWIFT_0" in block)
            for (level, name), block in settings.items() if level == "project"},
           [name for (level, name), block in settings.items()
            if level == "target" and "SWIFT_ACTIVE_COMPILATION_CONDITIONS" in block]),
          ({name: ('"$(inherited) $(IOS32_JIT_SWIFT_$(IOS32_JIT)) $(IOS32_CRAWLER_SWIFT_$(IOS32_CRAWLER))"', "IOS32_JIT", False)
            for name in ("Debug", "Release", "Release-JIT")}, []))
    for name in ("jit.cpp", "jit_host.cpp"):
        refs = re.findall(r"/\* " + re.escape(name) + r" \*/ = \{isa = PBXFileReference; lastKnownFileType = "
                          r"sourcecode\.cpp\.cpp; name = " + re.escape(name) + r"; path = core/src/"
                          + re.escape(name) + r"; sourceTree = \"<group>\"; \};", project)
        builds = re.findall(r"/\* " + re.escape(name) + r" in Sources \*/ = \{isa = PBXBuildFile; fileRef = \w+ /\* "
                            + re.escape(name) + r" \*/; \};", project)
        check(f"core/src/{name} is a source of the app: a file, a build file, a line in its group and one in "
              "Sources",
              (len(refs), len(builds), len(re.findall(r"(?m)^\t\t\t\t\w+ /\* " + re.escape(name) + r" \*/,$", project)),
               len(re.findall(r"(?m)^\t\t\t\t\w+ /\* " + re.escape(name) + r" in Sources \*/,$", project))),
              (1, 1, 1, 1))
        text = (ROOT / "core/src" / name).read_text()
        body = re.sub(r"(?m)^//.*\n", "", text).strip()
        check(f"...and the whole of it is under the macro: a build without the JIT compiles it to nothing",
              (body.startswith("#if IOS32_JIT\n"), body.endswith("\n#endif  // IOS32_JIT"),
               body.count("#if IOS32_JIT")), (True, True, 1))
        r = subprocess.run(["clang++", "-std=c++17", "-E", "-P", "-Icore/include", f"core/src/{name}"],
                           cwd=ROOT, capture_output=True, text=True)
        check("...by the preprocessor's own word, with the macro not defined and with it nought",
              (r.returncode, r.stdout.strip(),
               subprocess.run(["clang++", "-std=c++17", "-E", "-P", "-DIOS32_JIT=0", "-Icore/include",
                               f"core/src/{name}"], cwd=ROOT, capture_output=True, text=True).stdout.strip()),
              (0, "", ""))
    script = _project_script("Build the Rust core")
    check("the phase that builds the Rust core names the feature only where the setting is 1, and builds that "
          "library apart",
          ('case "$IOS32_JIT" in\n  0) D=build/rust; F= ;;\n  1) D=build/rust-jit; F="--features jit" ;;\n'
           '  *) echo "error: IOS32_JIT is 0 or 1, and it is $IOS32_JIT" >&2; exit 1 ;;\nesac\n' in script,
           script.count("--features"), script.count("build/rust-jit"), len(re.findall(r"build/rust\b(?!-)", script)),
           '  --manifest-path rust/Cargo.toml -p ios32-core $F --target-dir "$D"\n'
           'A="$D/$T/release/libios32_core.a"\n' in script), (True, 1, 1, 1, True))
    choice = script[script.index('case "$IOS32_JIT" in\n'):] if 'case "$IOS32_JIT" in\n' in script else ""
    choice = choice[:choice.index("esac\n") + 5] if "esac\n" in choice else ""
    for setting, wanted in (("0", (0, "build/rust|")), ("1", (0, "build/rust-jit|--features jit")),
                            ("2", (1, "error: IOS32_JIT is 0 or 1, and it is 2")),
                            ("", (1, "error: IOS32_JIT is 0 or 1, and it is"))):
        r = subprocess.run(["/bin/sh", "-c", choice + 'printf "%s|%s" "$D" "$F"\n'], capture_output=True, text=True,
                           env={**os.environ, "IOS32_JIT": setting})
        check(f"...run with IOS32_JIT={setting or '(nothing)'}, its choice is the directory and the feature it "
              "should be, or a refusal", (r.returncode, (r.stdout + r.stderr).strip()), wanted)

    # ---- what was built, where anything was
    def symbols(lib) -> list[str]:
        out = subprocess.run(["nm", str(lib)], capture_output=True, text=True).stdout
        return sorted({line.split()[-1] for line in out.splitlines() if " T _ios32_jit_" in line})
    plain = sorted((ROOT / "build/rust").glob("aarch64-apple-ios*/release/libios32_core.a"))
    with_jit = sorted((ROOT / "build/rust-jit").glob("aarch64-apple-ios*/release/libios32_core.a"))
    check("the app's library built without the JIT has no symbol of it, for whichever SDKs it has been built "
          f"({len(plain)} here)", {p.parent.parent.name: symbols(p) for p in plain},
          {p.parent.parent.name: [] for p in plain})
    check(f"...and the one built with it has ({len(with_jit)} here)",
          {p.parent.parent.name: "_ios32_jit_run" in symbols(p) and "_ios32_jit_recover" in symbols(p)
           for p in with_jit}, {p.parent.parent.name: True for p in with_jit})

    # ---- as it is written
    mk = (ROOT / "Makefile").read_text()
    check("the harness's JIT is built as it was: m32run-jit's own objects with the macro, m32run's without",
          ("$(BUILD)/jit/%.o: %.cpp\n\t@mkdir -p $(@D)\n"
           "\t$(CXX) $(CXXFLAGS) -DIOS32_JIT=1 $(INCLUDES) -MMD -MP -c -o $@ $<\n" in mk,
           # ...and the check of the app's answer of its JIT, whose two compiles are the other two.
           len(re.findall(r"(?m)^\t.*-DIOS32_JIT", mk)),
           len(re.findall(r"(?m)^\t\$\(C(?:C|XX)\) .*-DIOS32_JIT=1 .*(?:-c -o \$\(BUILD\)/jit_state/jit_probe\.o|"
                          r"tools/jit_state_check\.cpp)", mk))), (True, 3, 2))
    launch = read_source("core/host/guest_runtime.mm")
    check("the launcher's session reads the macro the project hands it, and has the JIT only under it",
          ("#ifndef IOS32_JIT\n#define IOS32_JIT 0\n#endif\n#if IOS32_JIT\n#include \"ios32/jit.h\"\n#endif\n" in launch,
           launch.count('#include "ios32/jit.h"')), (True, 1))
    swift = "".join(p.read_text() for p in sorted((ROOT / "ios32").glob("*.swift")))
    check("the launcher's Swift names the build's setting only as the compilation condition over what a build "
          "without the JIT is not to contain, and the variable never: its row asks the runtime's state",
          (sorted({line.strip() for line in re.sub(r"//[^\n]*", "", swift).splitlines() if "IOS32_JIT" in line}),
           re.findall(r"IOS32_ENGINE", swift)), (["#if IOS32_JIT"], []))
    building = " ".join((ROOT / "docs/building.md").read_text().split())
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say how a build with the JIT is made",
          ("IOS32_JIT=1" in building, "IOS32_JIT=1" in notes, "build/rust-jit" in notes), (True, True, True))


_JIT_STATE_CHECK = ROOT / "build/jit_state_check"
_TOGGLE = "MAP_JIT rwx, written under the thread's toggle"
_VIEWS = "two views of the same pages, r-x to run and rw- to write"
_PREPARED = "two views of the same pages, prepared through the debugger, r-x to run and rw- to write"
_NO_DEBUGGER_YET = "no debugger has attached yet"
_DEBUGGER_GONE = "a debugger attached and has gone, and the code buffer is prepared through one that is here"
_BEING_MADE = "a debugger is attached, and the code buffer is being made"

# What follows from each set of signals (`jit_state_check gate`).
_GATES = {
    "a build without the JIT, on a device with a debugger attached": "not built",
    "a build without the JIT, on a simulator": "not built",
    "macOS": "try: as asked",
    "a simulator": "try: two views",
    "a device, csops refused": "never: csops did not answer, so nothing is known of how this copy was signed",
    "a device, no get-task-allow":
        "never: this copy is signed without get-task-allow, so no debugger can attach to it",
    "a device, no get-task-allow, with TXM":
        "never: this copy is signed without get-task-allow, so no debugger can attach to it",
    "a device, get-task-allow, no debugger yet": "wait: " + _NO_DEBUGGER_YET,
    "a device with TXM, get-task-allow, no debugger yet": "wait: " + _NO_DEBUGGER_YET,
    "a device, a debugger attached and still there": "try: two views",
    "a device, a debugger attached and gone": "try: two views",
    "a device with TXM, a debugger attached and still there": "try: prepared",
    "a device with TXM, a debugger attached and gone": "wait: " + _DEBUGGER_GONE,
    "a device with TXM, a debugger attached, the kernel will not say whether it is there": "try: prepared",
    "a device, debugged with no get-task-allow": "try: two views",
}

# A phone played for the state (`jit_state_check SCENARIO`): what the state is when it is made, what it is in
# the end, how often the listener was told of a change, and the breakpoints the debugger was stopped at, by
# their x16.
_WAITING = "waiting for a debugger: "
_STATES = {
    "mac": ("ready: " + _TOGGLE, "ready: " + _TOGGLE, 0, []),
    "simulator": ("ready: " + _VIEWS, "ready: " + _VIEWS, 0, []),
    "device-unsigned": ("never: this copy is signed without get-task-allow, so no debugger can attach to it",) * 2
    + (0, []),
    "device-waits": (_WAITING + _NO_DEBUGGER_YET, _WAITING + _NO_DEBUGGER_YET, 0, []),
    "device-debugged": (_WAITING + _NO_DEBUGGER_YET, "ready: " + _VIEWS, 1, []),
    "txm-prepared": (_WAITING + _NO_DEBUGGER_YET, "ready: " + _PREPARED, 1, [1, 0]),
    # A device is never tried on the thread that asks first, which is the app's main thread: it is said
    # to be waiting, and the thread that waits tries at once.
    "txm-launched-under": (_WAITING + _BEING_MADE, "ready: " + _PREPARED, 1, [1, 0]),
    "txm-gone": (_WAITING + _NO_DEBUGGER_YET, _WAITING + _DEBUGGER_GONE, 0, []),
    "txm-comes-back": (_WAITING + _NO_DEBUGGER_YET, "ready: " + _PREPARED, 1, [1, 0]),
    "txm-unanswered": (_WAITING + _BEING_MADE, "failed: no debugger prepared the code buffer", 1, [1, 0]),
    "txm-elsewhere": (_WAITING + _BEING_MADE, "failed: the debugger answered another address than the code "
                      "buffer's when asked to prepare it", 1, [1, 0]),
    "txm-untold": (_WAITING + _NO_DEBUGGER_YET, "ready: " + _PREPARED, 1, [1, 0]),
}


def _jit_state(scenario: str, **env: str) -> dict:
    """What `jit_state_check SCENARIO` said: the state made, the state in the end with the test block's answer
    and the count of changes told, the breakpoints, the buffer, and the lines said on the way."""
    had = {k: v for k, v in os.environ.items() if not k.startswith("IOS32_JIT")}
    r = subprocess.run([str(_JIT_STATE_CHECK), scenario], capture_output=True, text=True, timeout=120,
                       env={**had, **env})
    out = r.stdout
    made = re.search(r"(?m)^  made: (.*); the test block (.*)$", out)
    then = re.search(r"(?m)^  then: (.*); the test block (.*); told of a change (\d+) time\(s\)$", out)
    stops = re.findall(r"(?m)^    \d+: (.*), x16 = (\d+)(.*)$", out)
    wanted = re.search(r"(?m)^  wanted: (.*); then: (.*)$", out)
    buffer = re.search(r"(?m)^  the code buffer: (.*), (\d+) bytes, (\d+) of them used$", out)
    said = out[out.index("  said:\n") + len("  said:\n"):].splitlines() if "  said:\n" in out else []
    return {"rc": r.returncode, "made": made.groups() if made else (), "then": then.groups() if then else (),
            "stops": stops, "buffer": buffer.groups() if buffer else (), "said": [line.strip() for line in said],
            "wanted": wanted.groups() if wanted else (),
            "out": out}


@tier("mac")
def check_the_jit_state_is_one_answer_of_the_process() -> None:
    """The app says one thing of its JIT -- not built, never, waiting for a debugger, ready, failed -- and runs nothing generated before it may.

    Whether a process may run code it generates is a property of how this
    copy was signed and launched, and on a phone it changes while the
    process runs: a debugger attaches. The app had a probe that printed
    what the syscalls said and a JIT that mapped its buffer when a session
    first asked; nothing was the answer, nothing waited, and nothing knew
    of TXM, where a region code runs from is prepared by the debugger.

    core/host/jit_probe.c is the one place the answer is made now, in
    three steps. The signals: the code-signing flags, whether a debugger
    is attached now, the system's version and what guards its code
    signing -- syscalls, all of them. The gate, which reads nothing else:
    no JIT in this build; never; wait; or try to make the buffer one of
    three ways. And the try: core/src/jit_host.cpp maps the process's
    buffer that way with what the kernel granted read back, and a block of
    two instructions is run from it. Ready is said after that block
    answered 42.

    A device waits: one thread asks csops twice a second, and nothing
    generated runs before CS_DEBUGGED is seen. With TXM the buffer is
    prepared through the debugger -- `brk #0xf00d` with x16 = 1, x0 the
    address and x1 the size, then the second view, then `brk #0xf00d` with
    x16 = 0 -- once, whole. A `brk` nobody answers kills the process, so
    one function executes one (throughDebugger), and it reads the flags
    itself first.

    A suite that touches no device holds this by playing the phone
    (tools/jit_state_check.cpp): the file as the app compiles it and the
    real code buffer, with the process's flags and its debugger what a
    scenario says, and a SIGTRAP handler for the debugger's script, which
    checks the instruction it was stopped at and reads x16, x0 and x1
    there. And by the file's own shape, compiled for both iOS SDKs: one
    `brk` in a build with the JIT, in that one function, and none in a
    build without.

    A build without the JIT asked all the same questions to say "not
    built": its flags, its debugger, and a page of anonymous memory made
    read-execute and a MAP_JIT region mapped, to print what the kernel
    made of them. A build that will never generate code has no business
    asking for memory to run code from. The signals, the gate, the wait
    and all they call are compiled only with the JIT now; without it the
    file is three functions and a word -- a constant state, a listener
    nobody calls, one line that says the build has no JIT -- and its
    object asks the system for nothing: it has no undefined symbol at all.
    """
    print("\nthe JIT's state is one answer of the process")
    sources = [ROOT / p for p in ("tools/jit_state_check.cpp", "core/host/jit_probe.c", "core/host/jit_probe.h",
                                  "core/src/jit_host.cpp", "core/include/ios32/jit_host.h")]
    fresh = _JIT_STATE_CHECK.exists() and all(_JIT_STATE_CHECK.stat().st_mtime >= p.stat().st_mtime for p in sources)
    check("build/jit_state_check is there and no older than what it is built from", fresh, True)
    if not fresh:
        return

    # ---- what follows from the signals
    r = subprocess.run([str(_JIT_STATE_CHECK), "gate"], capture_output=True, text=True, timeout=60)
    gates = {m[1].strip(): m[2] for m in re.finditer(r"(?m)^  (.{84}) (.*)$", r.stdout)}
    check("the gate: no JIT in a build without one whatever else is so; the Mac and the simulator try; a device "
          "without get-task-allow never; with it, it waits; and once a debugger has attached it tries the two views, "
          "or with TXM the prepared buffer -- through a debugger that is there, and it waits for one that is",
          (r.returncode, gates), (0, _GATES))

    # ---- the state, with a phone played for it
    runs = {name: _jit_state(name) for name in _STATES}
    check("each scenario's state as it is made and as it ends, and how often a listener is told of a change",
          {name: (run["rc"], run["made"][:1], run["then"][:1], int(run["then"][2]) if run["then"] else -1)
           for name, run in runs.items()},
          {name: (0, (want[0],), (want[1],), want[2]) for name, want in _STATES.items()})
    check("ready is said only of a buffer the two-instruction block was run from and answered 42, and of no other "
          "state was it run",
          {name: run["then"][1] if run["then"] else "?" for name, run in runs.items()},
          {name: "42" if want[1].startswith("ready") else "was not run" for name, want in _STATES.items()})
    check("the debugger is stopped at a breakpoint only where the buffer is prepared: `brk #0xf00d` with x16 = 1 "
          "and the buffer's address and size in x0 and x1, and then with x16 = 0 -- also where it prepared nothing",
          {name: [(what, int(x16), rest) for what, x16, rest in run["stops"]] for name, run in runs.items()},
          {name: [("brk #0xf00d", x16, ", x0 and x1 the code buffer's address and size" if x16 == 1 else "")
                  for x16 in want[3]] for name, want in _STATES.items()})
    check("...and never while it waits: with no debugger, and with one that came and went before it was asked",
          [len(runs[name]["stops"]) for name in ("device-waits", "device-unsigned", "txm-gone", "device-debugged")],
          [0, 0, 0, 0])
    a_debugger, one_that_prepares = "a debugger", "a debugger that prepares the buffer"
    check("a state that waits says what for, which is what a person can do about it -- a debugger, or with TXM "
          "one that prepares the buffer -- and every other state, and one waiting with its debugger there while "
          "the buffer is made, wants nothing",
          {name: run["wanted"] for name, run in runs.items()},
          {"mac": ("nothing", "nothing"), "simulator": ("nothing", "nothing"),
           "device-unsigned": ("nothing", "nothing"), "device-waits": (a_debugger, a_debugger),
           "device-debugged": (a_debugger, "nothing"), "txm-prepared": (one_that_prepares, "nothing"),
           "txm-launched-under": ("nothing", "nothing"), "txm-gone": (one_that_prepares, one_that_prepares),
           "txm-comes-back": (one_that_prepares, "nothing"), "txm-unanswered": ("nothing", "nothing"),
           "txm-elsewhere": ("nothing", "nothing"), "txm-untold": (one_that_prepares, "nothing")})
    probe = (ROOT / "core/host/jit_probe.c").read_text()
    check("...set aside before the buffer is tried, under the lock, so that nobody is told to bring a debugger "
          "that is already there",
          (probe.index("        g_state.wants = JitWantsNothing;\n        pthread_mutex_unlock(&g_lock);\n"
                       "        const JitState st = stateOf(&gate, wantsOf(&s));\n")
           > probe.index('        say("ios32: JIT: the wait is over: %s'),
           "    return s->txm ? JitWantsDebuggerToPrepare : JitWantsDebugger;\n" in probe), (True, True))
    check("a buffer that is ready is the process's whole one, with nothing of the test block left in it",
          {name: run["buffer"] for name, run in runs.items() if run["buffer"]},
          {name: (want[1][len("ready: "):], str(128 << 20), "0") for name, want in _STATES.items()
           if want[1].startswith("ready")})
    said = runs["txm-prepared"]["said"]
    order = ["ios32: JIT on this device: waiting for a debugger: " + _NO_DEBUGGER_YET + " | test block not run | "
             "built 1 | csflags 0x5 debugged 0 kill 0 task-allow 1 traced-now 0",
             "ios32: JIT: waiting: " + _NO_DEBUGGER_YET + " (csflags 0x5, traced-now 0)",
             "ios32: JIT: waiting: " + _DEBUGGER_GONE + " (csflags 0x10000005, traced-now 0)",
             "ios32: JIT: the wait is over: a debugger is attached (csflags 0x10000005, traced-now 1)",
             "ios32: JIT: making the code buffer: two views, prepared through the debugger",
             "ios32: JIT: asking the debugger to prepare 134217728 bytes at ADDR (brk #0xf00d, x16 = 1)",
             "ios32: JIT: the debugger answered x0 = X0 in T s; the process is charged N bytes more than before",
             "ios32: JIT: sending the debugger away (brk #0xf00d, x16 = 0)",
             "ios32: JIT: the debugger has gone",
             "ios32: JIT: the code buffer is " + _PREPARED + "; running the test block from it (mov w0, #42; ret)",
             "ios32: JIT on this device: ready: " + _PREPARED + " | test block answered 42 | built 1 | csflags "
             "0x10000005 debugged 1 kill 0 task-allow 1 traced-now 1"]
    check("what is said on the way is a line a step, each said before the step is taken: the state with its "
          "signals, what is waited for when that changes, the breakpoint before it is executed and its answer "
          "after, the test block before it is run, and the state again",
          said, order)
    line = "\n".join(runs["mac"]["out"].splitlines())
    check("the state's line says the state, the backend, the test block's answer and every signal that was read",
          re.search(r"(?m)^    ios32: JIT on this macOS: ready: " + re.escape(_TOGGLE) + r" \| test block answered 42 "
                    r"\| built 1 \| csflags 0x[0-9a-f]+ debugged [01] kill [01] task-allow [01] traced-now -?[01]$",
                    line) is not None, True)
    probe = (ROOT / "core/host/jit_probe.c").read_text()
    check("...the system's version, whether it is 26 or later, the kernel's word on its monitor, the variable "
          "and what was made of them, and the older questions",
          ('"task-allow %d traced-now %d | system %s, 26 or later %d, monitor %s, IOS32_JIT_TXM %s, prepared "\n'
           '        "through the debugger %d | anon maxprot %c%c%c mprotect r-x took effect %d | MAP_JIT %s",\n'
           in probe, 'sysctlbyname("kern.osproductversion"' in probe,
           'sysctlbyname("security.codesigning.monitor"' in probe, "__builtin_available(iOS 26.0, *)" in probe,
           'getenv("IOS32_JIT_TXM")' in probe), (True, True, True, True, True))

    # ---- the other ways a buffer is asked for
    for what, scenario, env, want in (
            ("the Mac's buffer as two views", "mac", {"IOS32_JIT_CODE_MEMORY": "two-views"}, "ready: " + _VIEWS),
            ("a prepared buffer on a host with no debugger to prepare it: nothing is executed, and it is not ready",
             "mac", {"IOS32_JIT_CODE_MEMORY": "prepared"}, "never: no debugger prepared the code buffer"),
            ("a prepared buffer with its second view made before the debugger is asked", "txm-prepared",
             {"IOS32_JIT_PREPARE_VIEWS": "first"}, "ready: " + _PREPARED),
            ("a prepared buffer of 64 KB", "txm-prepared", {"IOS32_JIT_CODE_MEMORY_BYTES": "65536"},
             "ready: " + _PREPARED)):
        run = _jit_state(scenario, **env)
        check(f"{what}", (run["rc"], run["then"][:1], [int(x16) for _, x16, _ in run["stops"]],
                          run["buffer"][1:2] if "BYTES" in "".join(env) else ()),
              (0, (want,), [1, 0] if scenario == "txm-prepared" else [],
               ("65536",) if "BYTES" in "".join(env) else ()))

    # ---- one `brk`, in one function, which has seen CS_DEBUGGED
    code = re.sub(r"//[^\n]*", "", probe)
    i = code.index("__attribute__((noinline)) static int throughDebugger(uint64_t op, uint64_t a, uint64_t b, "
                   "uint64_t* answer) {")
    through = code[i:code.index("\n}\n", i)]
    check("the file writes one `brk`, in the function that reads the process's flags first and executes nothing "
          "unless CS_DEBUGGED is among them and no debugger is known to have gone",
          (len(re.findall(r"\bbrk\b", re.sub(r'"[^"\n]*%[^"\n]*"', "", code))),
           '    __asm__ volatile("brk #0xf00d" : "+r"(x0), "+r"(x1), "+r"(x16) : : "memory");\n' in through,
           through.index("    if (g_cs_status(&flags) != 0 || !(flags & CS_DEBUGGED)) return 0;\n")
           < through.index("    if (g_traced_now() == 0) return 0;\n") < through.index("__asm__ volatile("),
           '    register uint64_t x16 __asm__("x16") = op;\n' in through), (1, True, True, True))
    check("...which two functions call, with x16 = 1 to prepare and x16 = 0 to send the debugger away, and each "
          "says what it is about to do first",
          (len(re.findall(r"throughDebugger\(", code)), "enum { kDebuggerDetach = 0, kDebuggerPrepare = 1 };" in code,
           "    if (!throughDebugger(kDebuggerPrepare, (uint64_t)(uintptr_t)addr, size, &answer)) {\n" in code,
           "    if (throughDebugger(kDebuggerDetach, 0, 0, &answer)) say(" in code,
           code.index('    say("ios32: JIT: asking the debugger to prepare %zu bytes at %p (brk #0xf00d, x16 = %d)"')
           < code.index("    if (!throughDebugger(kDebuggerPrepare,"),
           code.index('    say("ios32: JIT: sending the debugger away (brk #0xf00d, x16 = %d)", kDebuggerDetach);\n')
           < code.index("    if (throughDebugger(kDebuggerDetach,")), (3, True, True, True, True, True))
    elsewhere = {}
    for path in sorted((ROOT / "core").rglob("*")) + sorted((ROOT / "ios32").glob("*")):
        if path.suffix not in (".c", ".cpp", ".mm", ".m", ".h", ".swift") or path.name == "jit_probe.c":
            continue
        text = re.sub(r"//[^\n]*", "", path.read_text(errors="replace"))
        if re.search(r"\bbrk\s+#|0xd43e01a0|__builtin_debugtrap|__builtin_trap\(\)", text, re.I) \
                and "jit" in path.name.lower():
            elsewhere[str(path.relative_to(ROOT))] = True
    check("...and nothing else of the JIT's host side or the launcher writes a breakpoint", elsewhere, {})
    built, asks = {}, {}
    for sdk, target in (("iphonesimulator", "arm64-apple-ios16.0-simulator"), ("iphoneos", "arm64-apple-ios16.0")):
        if subprocess.run(["xcrun", "--sdk", sdk, "--show-sdk-path"], capture_output=True).returncode != 0:
            continue
        for jit in (0, 1):
            obj = ROOT / f"build/tmp/jit_probe-{sdk}-{jit}.o"
            obj.parent.mkdir(parents=True, exist_ok=True)
            r = subprocess.run(["xcrun", "--sdk", sdk, "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                                "-Wno-unguarded-availability-new", "-target", target, f"-DIOS32_JIT={jit}", "-c",
                                "core/host/jit_probe.c", "-o", str(obj)], cwd=ROOT, capture_output=True, text=True)
            asm = subprocess.run(["xcrun", "llvm-objdump", "-dr", "--no-show-raw-insn", str(obj)],
                                 capture_output=True, text=True).stdout
            inside, brks, callers = "", [], set()
            for text in asm.splitlines():
                label = re.fullmatch(r"[0-9a-f]+ <(\w+)>:", text)
                if label:
                    inside = label[1]
                elif re.search(r"\tbrk\t", text):
                    brks.append((inside, text.split("\t")[-1]))
                elif re.search(r"ARM64_RELOC_BRANCH26\t_throughDebugger$", text):
                    callers.add(inside)
            built[(sdk, jit)] = (r.returncode, r.stderr, brks, sorted(callers))
            names = subprocess.run(["xcrun", "nm", str(obj)], capture_output=True, text=True).stdout
            asks[(sdk, jit)] = (sorted(line.split()[-1] for line in names.splitlines() if " U " in f" {line}"),
                                sorted(line.split()[-1] for line in names.splitlines() if " T " in line))
    check("compiled for each iOS SDK that is installed: a build with the JIT has one breakpoint, `brk #0xf00d`, "
          "in that function, reached from the two; a build without has none, and neither function",
          built, {(sdk, jit): (0, "", [("_throughDebugger", "#0xf00d")] if jit else [],
                               ["_debuggerDetach", "_debuggerPrepare"] if jit else []) for sdk, jit in built})
    asked_for = ("_csops", "_sysctl", "_sysctlbyname", "_mmap", "_mprotect", "_munmap", "_vm_region_recurse_64",
                 "_pthread_create")
    check("...and a build without asks the system nothing to say it has no JIT: its object has no undefined "
          "symbol at all -- no flags read, no debugger asked after, no page made read-execute, no MAP_JIT region, "
          "no thread -- where a build with the JIT has each of those",
          {key: (undefined if not key[1] else [n for n in asked_for if n not in undefined])
           for key, (undefined, _) in asks.items()}, {key: [] for key in asks})
    check("...it defines the state, its listener, its line and the kind's word, and nothing else of the file",
          {key: defined for key, (_, defined) in asks.items() if not key[1]},
          {key: ["_jitState", "_jitStateKindName", "_jitStateLog", "_jitStateOnChange"]
           for key in asks if not key[1]})
    without = probe[probe.index("#else  // IOS32_JIT\n"):probe.index("#endif  // IOS32_JIT\n")]
    check("as it is written: one conditional over the whole of the file, and under its other arm a constant "
          "state, a listener that keeps nothing and one line",
          (probe.count("#if IOS32_JIT\n"), probe.count("#else  // IOS32_JIT\n"),
           probe.index('#include "jit_probe.h"\n') < probe.index("#if IOS32_JIT\n") < probe.index("#include <errno.h>\n"),
           "    const JitState st = {.kind = JitNotBuilt, .wants = JitWantsNothing, .said = \"\", .answered = -1};\n"
           "    return st;\n" in without,
           '    sink("ios32: JIT: not built: this build has no JIT in it (IOS32_JIT is 0), and asked the system '
           'nothing about one");\n' in without,
           re.findall(r"\b(?:csops|sysctl\w*|mmap|mprotect|pthread_\w+|getenv)\(", re.sub(r"//[^\n]*", "", without))),
          (1, 1, True, True, True, []))
    check("no switch of the file has a default: each reads every kind, backend, host and gate by name",
          (len(re.findall(r"\bdefault\s*:", code)), len(re.findall(r"\bswitch \(", code))), (0, 5))

    # ---- the buffer's side, and the launcher's
    host_cpp = (ROOT / "core/src/jit_host.cpp").read_text()
    views = host_cpp[host_cpp.index("bool JitCode::mapTwoViews(const Debugger* debugger) {"):
                     host_cpp.index("JitCode::JitCode(const Plan& plan) {")]
    check("a prepared buffer is the two views with the debugger asked between them: the first view read-execute "
          "and read back, then the debugger, then the second view, both read back and found the same pages, and "
          "then the debugger sent away -- as it is whatever went wrong after it was asked",
          (views.index("    if (!granted(first, &run_prot, &jit) || (run_prot & all) != (VM_PROT_READ | VM_PROT_EXECUTE))\n")
           < views.index("        const uint64_t answer = debugger->prepare(first, size_);\n")
           < views.index("    if (!views_first) {\n        if (!view_again()) {\n")
           < views.index("    *through = 0x600DF00Du;\n")
           < views.index("    if (asked_debugger) debugger->detach();\n    run_ = static_cast<uint8_t*>(first);\n"),
           "        if (asked_debugger) debugger->detach();\n        munmap(first, size_);\n" in views,
           "        if (answer != reinterpret_cast<uint64_t>(first))\n" in views,
           re.findall(r"\bbrk\b", re.sub(r"//[^\n]*", "", host_cpp))), (True, True, True, []))
    check("...the test block is two words, installed as a block is and taken out again where no JIT holds the "
          "buffer",
          ("    static const uint32_t kBlock[] = {0x52800540u, 0xD65F03C0u};\n" in host_cpp,
           "    const int answered = reinterpret_cast<int (*)()>(const_cast<void*>(at))();\n" in host_cpp,
           "    if (holders_ == 0) {\n        used_ = 0;\n        full_ = false;\n    }\n    return answered;\n"
           in host_cpp), (True, True, True))
    check("...and the answer's file asks for the buffer through two functions of C, which a build without the JIT "
          "does not name",
          ('extern "C" const char* ios32_jit_code_map(JitBackend backend, const JitDebugger* debugger, '
           'const char** why_not) {\n' in host_cpp, 'extern "C" int ios32_jit_code_test(void) {\n' in host_cpp,
           code.index("#if IOS32_JIT\n") < code.index("ios32_jit_code_map(backend, &kDebugger, &why_not)")
           < code.index("st.answered = ios32_jit_code_test();") < code.index("static JitState stateOf(")),
          (True, True, True))
    launch = read_source("core/host/guest_runtime.mm")
    header = (ROOT / "core/host/guest_runtime.h").read_text()
    check("the launcher's runtime answers the state as an object of a closed kind, and posts a notification on the "
          "main thread when the wait's thread says it has changed",
          ("typedef NS_CLOSED_ENUM(NSInteger, Ios32JitStateKind) {\n" in header,
           "+ (Ios32JitState *)jitState;\n" in header,
           "extern NSNotificationName const Ios32JitStateDidChangeNotification;\n" in header,
           "        jitStateOnChange([] {\n            dispatch_async(dispatch_get_main_queue(), ^{\n"
           "                [NSNotificationCenter.defaultCenter postNotificationName:"
           "Ios32JitStateDidChangeNotification\n" in launch,
           [k for k in ("JitNotBuilt", "JitNever", "JitWaitingForDebugger", "JitReady", "JitFailed")
            if f"        case {k}:\n            _kind = Ios32JitStateKind{k[3:]};\n" not in launch],
           # ...and what a waiting one wants, closed the same way.
           [k for k in ("JitWantsNothing", "JitWantsDebugger", "JitWantsDebuggerToPrepare")
            if f"        case {k}:\n            _waitsFor = Ios32{k};\n" not in launch],
           "typedef NS_CLOSED_ENUM(NSInteger, Ios32JitWants) {\n" in header),
          (True, True, True, True, [], [], True))
    asked = launch[launch.index("+ (Ios32JitState*)jitState {"):]
    asked = asked[:asked.index("\n}\n")]
    check("...the listener is there before the state is made, which is what starts the thread that tells it; and "
          "a device with its debugger there already is tried on that thread and not on the one that asks, which "
          "is the app's main thread as it starts",
          (asked.index("        jitStateOnChange([] {\n") < asked.index("        redirectLogToFile();\n")
           < asked.index("    const JitState state = jitState();\n"),
           "    const int at_once = gate.kind == JitGateTry && s.host == JitHostDevice;\n" in probe,
           "        if (at_once) at_once = NULL;\n        else usleep(g_wait_us);\n" in probe), (True, True, True))
    check("...in a build with the JIT the state's lines go to the log from the first question of the state, so "
          "that the line before a step that kills the process is in it; a build without one redirects where it did",
          ("#if IOS32_JIT\n" in asked and "        redirectLogToFile();\n#endif\n" in asked,
           '    jitStateLog([](const char* line) { NSLog(@"%s", line); });\n' in launch,
           "jitProbeLog" in launch + probe), (True, True, False))
    choice = launch[launch.index("    const EngineChoice chosen = chooseEngine(IOS32_JIT, asked,"):]
    choice = choice[:choice.index("    });\n")]
    check("a session has the JIT only where the state is ready, whoever asked: the launch reads the state and "
          "maps nothing itself",
          ("        case JitReady:\n            snprintf(said, sizeof said, \"%s\", state.said);\n"
           "            return said;\n" in choice,
           "        case JitNotBuilt:\n        case JitNever:\n        case JitWaitingForDebugger:\n"
           "        case JitFailed:\n" in choice, "JitCode::ofProcess" in launch, "default:" in choice),
          (True, True, False, False))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say what the state is and how a device comes to ready, and the debugging note has the line "
          "and the variables",
          ("`core/host/jit_probe.c`" in notes, "`brk #0xf00d`" in notes, "tools/jit_state_check.cpp" in notes,
           "ios32: JIT on this" in debugging, "IOS32_JIT_TXM" in debugging,
           "IOS32_JIT_PREPARE_VIEWS" in debugging), (True, True, True, True, True, True))


def _held(text: str) -> dict | None:
    """The clause a JIT says what it held with (Jit::heldSaid), in bytes as the line rounds them."""
    size = r"(\d+\.\d) (MB|KB)"
    m = re.search(r"beside its code it held " + size + r", the allocator counting " + size + r" of what it asked "
                  r"for as in use: the cache in front of the blocks " + size + r" of pages written of the " + size +
                  r" its slots span, the table of arrivals " + size + r" of pages written of the " + size +
                  r" asked of the allocator, what was made of (\d+) records " + size + r" \((\d+) bytes each\), "
                  r"the ways out and counts of (\d+) blocks " + size + r" \((\d+) bytes each\), the map behind the "
                  r"cache " + size + r", the blocks by where their words are " + size + r", the lines of their guest "
                  r"accesses " + size + r", the links " + size + r" and its other lists " + size, text)
    if not m:
        return None
    g = list(m.groups())
    def take() -> float:
        number, unit = float(g.pop(0)), g.pop(0)
        return number * (1 << 20 if unit == "MB" else 1 << 10)
    held = {"charged": take(), "allocated": take(), "cache": take(), "cache_span": take(), "arrivals": take(),
            "arrivals_asked": take()}
    held["made"] = int(g.pop(0))
    held["made_bytes"] = take()
    held["made_each"] = int(g.pop(0))
    held["tails"] = int(g.pop(0))
    held["tail_bytes"] = take()
    held["tail_each"] = int(g.pop(0))
    for part in ("by_key", "installed", "lines", "links", "lists"):
        held[part] = take()
    return held


@tier("local")
def check_what_a_jit_holds_is_said_by_part() -> None:
    """What a session's JIT holds of the process's memory beside its code is said by part where it says what it did.

    A session on a phone weighed a hundred megabytes and more of host heap
    more under the JIT than interpreted, for a hundred thousand blocks and
    more, and the log could not say which of the JIT's structures that was.
    Unit 7l:
    the JIT works each part out from the structure where it is asked, under
    its lock, and nothing of it is on the loop's way -- the two tables of
    slots by their pages ever written, noted a bit a page as a slot is given
    something (the shelf's `show`, the table's `show`, both under a lock
    already; `Shelf::shown`, the loop's lookup, is as it was), the boxes by
    their count and `malloc_size` of one, the rest by capacity. The app's
    line, m32run-jit's session line, --bench-jit and --jit-threads say it;
    over every function of a guest in one JIT the parts came to the host
    heap's growth to within a few megabytes and to the footprint's but for
    the code and what is the allocator's own, no part most of it, and
    nothing was made smaller (docs/architecture.md, "What a JIT holds").
    """
    print("\nwhat a JIT holds is said by part")
    crate = {name: (_CRATE / "src" / name).read_text() for name in ("shelf.rs", "arrivals.rs", "blocks.rs", "run.rs")}
    shelf = crate["shelf.rs"]
    i = shelf.index("    pub fn shown(&self, slot: usize) -> Option<&T> {")
    lookup = shelf[i:shelf.index("\n    }\n", i)]
    check("the pages a slot is shown on are noted under the shelf's lock as it is shown, and the loop's lookup is "
          "the one load it was",
          ("            kept.written.wrote(ptr::from_ref(front).addr());\n" in shelf,
           "written" in lookup or "Pages" in lookup, lookup.count("load(")),
          (True, False, 1))
    check("...and the table of arrivals' likewise, with what a table it outgrew had written kept",
          ("                written.wrote(core::ptr::from_ref(word).addr());\n" in crate["arrivals.rs"],
           "tables.outgrown_written = tables.outgrown_written.saturating_add(old.bytes());" in crate["arrivals.rs"]),
          (True, True))
    check("what is held is worked out under the JIT's lock where it is asked, and the boxes by malloc_size of one",
          ("        self.blocks.holding(&self.making().ledger)\n" in crate["run.rs"],
           "unsafe { malloc_size(entry.as_ptr().cast_const().cast()) }" in shelf,
           "unsafe { crate::shelf::malloc_size(self.0.as_ptr().cast_const().cast()) as u64 }"
           in (_CRATE / "src/ways.rs").read_text()),
          (True, True, True))
    check("the crate's tests hold it: the pages counted once each, eight million slots' two, and a JIT's parts",
          ("fn the_pages_written_are_counted_once_each_wherever_the_span_begins()" in shelf,
           "assert_eq!((page, held.written, held.span), (PAGE, 2 * PAGE as u64, (SLOTS * 8) as u64));" in shelf,
           "fn what_a_jit_holds_is_said_by_part_from_what_it_made()" in crate["run.rs"]),
          (True, True, True))
    header = read_source("core/include/ios32/rust/jit.h")
    abi = (ROOT / "rust/crates/ios32-core/src/jit.rs").read_text()
    fields = re.findall(r"    uint64_t (\w+);\n", header[header.index("typedef struct Ios32JitHolding {"):
                                                              header.index("} Ios32JitHolding;")])
    check("the C ABI has it as the crate does, field for field",
          (fields, "pub unsafe extern \"C\" fn ios32_jit_holding(jit: *const Ios32Jit) -> Ios32JitHolding {" in abi),
          (["cache_written", "cache_span", "arrivals_written", "arrivals_asked", "made", "made_each", "tails",
            "tail_each", "by_key", "installed", "lines", "links", "lists"], True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    debugging = " ".join((ROOT / "docs/debugging.md").read_text().split())
    check("the notes say what is counted and what it came to, and how to read the clause",
          ("**What a JIT holds.**" in notes, "*Nothing was made smaller.*" in notes,
           "beside its code it held T, the allocator counting A" in debugging), (True, True, True))

    stale = m32run_jit_is_stale()
    check("build/m32run-jit is there and no older than what it is built from", stale, "")
    if stale:
        return
    # ---- a session's line, over the overlay's mix
    if mix_args() is not None:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", *_mix(), "--bench-mix"], capture_output=True,
                           text=True, errors="replace", env={**os.environ, "IOS32_ENGINE": "jit"}, timeout=900)
        line = ([l for l in r.stderr.splitlines() if l.startswith("ios32: the session's JIT compiled ")] or [""])[-1]
        held = _held(line)
        blocks = re.match(r"ios32: the session's JIT compiled (\d+) blocks", line)
        parts = held and (held["cache"] + held["arrivals"] + held["made_bytes"] + held["tail_bytes"] + held["by_key"]
                          + held["installed"] + held["lines"] + held["links"] + held["lists"])
        check("the line a session's JIT ends with says what it held, between what it compiled and what it ran",
              (r.returncode, held is not None, line.index("; beside its code it held") < line.index("; of the ")
               if held else None),
              (0, True, True))
        check("...whose parts are its whole as the system charges it, to the rounding of each, and of which the cache "
              "spans sixty-four megabytes and is the system's, and the boxes are of a size the allocator gives",
              (held is not None and abs(parts - held["charged"]) <= 12 * 52 * 1024 + 0.05 * (1 << 20),
               held and held["cache_span"], held and held["made"] >= int(blocks[1]) if blocks else None,
               held and held["tails"] == int(blocks[1]) if blocks else None,
               held and (held["made_each"] % 16, held["tail_each"] % 16),
               held is not None and held["allocated"] + held["cache"] >= held["charged"] - 0.06 * (1 << 20)),
              (True, 64.0 * (1 << 20), True, True, (0, 0), True))
    # ---- --bench-jit, of the JIT of its timed calls
    dct = _function("dct")
    if dct:
        r = subprocess.run([str(M32RUN_JIT), str(PRIMARY_IMAGE), "--classes", "0", "--bench-jit", f"{dct}:20"],
                           capture_output=True, text=True, timeout=600)
        check("--bench-jit says it of the JIT of its timed calls, last of what it says of that JIT",
              (r.returncode, _held(r.stdout) is not None,
               re.search(r"\n    blocks ended by a form the emitter declined:[^\n]*\n    beside its code it held |"
                         r"\n    a call runs [^\n]*\n    beside its code it held ", r.stdout) is not None),
              (0, True, True))

"""The interpreter: instructions one at a time, the NEON and VFP census, and the code a guest generates."""

from __future__ import annotations

from pathlib import Path
import inspect
import json
import os
import re
import struct
import subprocess
import sys
import tempfile

from tests.checks.lowering import lower_one
from tests.harness import (M32RUN, M32RUN_JIT, PRIMARY_IMAGE, ROOT, _NEON_LANE_CASES, _s3e_code_macho, _s3e_code_macho_with,
                           check, fixture, fixture_image, frozen_record_holds, m32run_jit_is_stale, read_source)
from tests.harness import asm_image, fixture_values, mix_args, tier  # noqa: E402
from tools import fixtures  # noqa: E402
from tools.m32 import ir as irmod
from tools.m32 import MachO


def _functions(*names: str) -> dict[str, str] | None:
    """The addresses of the staged image's functions the checks run, by what each is (the overlay's
    primary_functions), as m32run's arguments write them; None, said as a skip, when it does not name them all."""
    found = fixtures.values("primary_functions") or {}
    missing = [name for name in names if name not in found]
    if missing:
        print(f"  \033[33mskip\033[0m the private overlay's primary_functions does not name {', '.join(missing)}")
        return None
    return {name: f"{found[name]:#x}" for name in names}


def _staged_lockstep() -> dict | None:
    """What the overlay knows of the staged lines of the interpreter's record -- how many functions the binary
    has, how many lines they are, what its runs come to (its staged_lockstep) -- when the overlay also has the
    record those lines are in (tools/frozen.py's Part.overlay); None, said as a skip, when either is not there."""
    from tools import frozen  # noqa: PLC0415
    record = frozen.PARTS["interpreter"].overlay
    if not record.exists():
        print(f"  \033[33mskip\033[0m no {record.name} in the private overlay's frozen/, where the record's staged "
              "lines are")
        return None
    return fixture_values("staged_lockstep")


@tier("anywhere")
def check_the_hot_path_is_inlined_where_it_is_declared() -> None:
    """Each attribute that puts a function of the interpreter in line is the line above its own function.

    An attribute binds to the next declaration, whatever comment lies between.
    A helper added between the attribute and the C++ interpreter's execute()
    took it, execute went out of line, and the interpreter ran 10% slower on
    every app for two weeks (--bench-mix 165 -> 148 M instructions/s) before anyone
    measured it.

    execute() is deleted, and what it was is rust/crates/ios32-interpreter, where
    the hazard is the same: `#[inline(always)]` is the next item's, and a
    function put between it and its own would take it. So the check reads
    both: the C++ that is left -- the call into the library a record at a
    time, and the two halves of an import's arrival -- and the Rust's
    dispatch with the helpers it is written in. That the families a compiler
    seldom writes are calls, that NEON's float lanes are in the loop's own
    path and the order their sums are made in, are
    check_the_interpreters_plain_loop_is_rust_and_there_is_no_other's.
    """
    print("\nthe hot path is inlined where it is declared")
    src = read_source("core/src/interpreter.cpp")
    lines = src.split("\n")
    marked = [lines[i + 1] if line.strip() == "__attribute__((always_inline))" else line
              for i, line in enumerate(lines)
              if line.strip().startswith("__attribute__((always_inline))") and i + 1 < len(lines)]
    check("what is left of the C++ around a record is put in line: the call into the library, and the two "
          "halves of an import's arrival",
          sorted(name for name in ("Interpreter::stepGuest(", "Interpreter::takeStub(", "Interpreter::takeTrap(")
                 if any(name in following for following in marked)),
          ["Interpreter::stepGuest(", "Interpreter::takeStub(", "Interpreter::takeTrap("])
    check("...and no always_inline is followed by anything but a definition",
          [f for f in marked if not re.search(r"(?:^|\) )(?:static |inline )*[A-Za-z_][\w:<>,\s*&]*\(", f)], [])
    cold = [lines[i + 1] for i, line in enumerate(lines)
            if line.strip() == "__attribute__((noinline, cold))" and i + 1 < len(lines)]
    check("...everything a step answers but \"it ran\" is kept out of the loop",
          any("Interpreter::stepLeft(" in following for following in cold), True)

    crate = ROOT / "rust/crates/ios32-interpreter/src"
    rust = {name: (crate / f"{name}.rs").read_text() for name in ("execute", "integer", "transfer", "vfp")}

    def attributes(module: str, fn: str) -> list[str]:
        """The attributes on the lines directly above a function, nearest last; doc lines do not part them."""
        text = rust[module].split("\n")
        at = next((i for i, l in enumerate(text) if re.match(r"(?:pub\(crate\) )?(?:unsafe )?fn %s[<(]" % fn, l)), None)
        if at is None:
            return ["no such function"]
        found = []
        while at > 0 and text[at - 1].startswith(("#[", "///")):
            at -= 1
            if text[at].startswith("#["):
                found.insert(0, text[at])
        return found

    check("the Rust's dispatch and the helpers it is written in each carry #[inline(always)] on their own line: "
          "execute, the second operand and the shifter, the loads and stores",
          [(m, f, attributes(m, f)) for m, f in (("execute", "execute"), ("integer", "operand2"),
                                                 ("integer", "shift_value"), ("transfer", "memory_op"))
           if attributes(m, f) != ["#[inline(always)]"]], [])
    # The VFP short-vector test is in the loop too, and its loop is not: the
    # two were one function in the C++, and the loop's ten saved registers
    # were pushed and popped in front of every VFP instruction of every app.
    check("fp_op, the short-vector test, is inlined beside the dispatch, and the loop over a vector's registers "
          "is kept out of it, cold",
          (attributes("vfp", "fp_op"), attributes("vfp", "fp_op_vector"),
           # One test of FPSCR: a length or a stride, or the mode still to be put in the host's FPCR.
           "    unsafe {\n        if fp_vectors_or_pending(&cx.cpu) {\n            fp_op_vector::<CHECK>(cx, rec, vfp)\n"
           "        } else {\n            fp_scalar::<CHECK>(cx, rec, vfp)\n        }\n    }\n" in rust["vfp"]),
          (["#[inline(always)]"], ["#[cold]", "#[inline(never)]"], True))
    # What the dispatch answers by calling a helper is only in the loop if
    # the helper is: one of these left as a call is the frame and the saved
    # registers back, for a body of four instructions.
    check("the VFP forms the dispatch answers itself are inlined into it: the loads and stores, the moves "
          "between VFP registers, the compares",
          [attributes("vfp", f) for f in ("fp_load_store", "fp_move", "fp_compare")], [["#[inline(always)]"]] * 3)
    execute = rust["execute"][rust["execute"].index("pub(crate) unsafe fn execute<const CHECK: bool>("):]
    own = execute[execute.index("        // ---- scalar floating point: loads, stores, moves and compares ----\n"):]
    own = own[:own.index("        // ----", 20)]
    arms = re.findall(r"^        Op::(\w+) => (vfp!\()?", own, re.M)
    # Out of line, by name: the twenty-one the C++ sent through fp_op, and VCVTB and VCVTT's half precision,
    # which an iPhone 5 answers and came after it -- a conversion, and through fp_op as the others are.
    check("...thirteen opcodes -- the eleven the C++ switch answered and the two reads of FPSCR -- and nothing "
          "sends one of them out of line but a short vector, for the two moves a length applies to; the "
          "arithmetic, the conversions and the block moves go through fp_op",
          (sorted(name for name, out in arms if not out), sorted(name for name, out in arms if out),
           own.count("fp_vectors(&cx.cpu)"), own.count("fp_op_vector::<CHECK>(cx, rec, Vfp::Move")),
          (["Vcmp", "Vldr", "VmovCoreToS", "VmovCoresToD", "VmovCoresToSs", "VmovDToCores", "VmovImm", "VmovReg",
            "VmovSToCore", "VmovSsToCores", "Vmrs", "VmrsCore", "Vstr"],
           ["Vabs", "Vadd", "Vcvt", "VcvtF16", "VcvtFix", "Vdiv", "Vfma", "Vfms", "Vfnma", "Vfnms", "Vldm", "Vmla",
            "Vmls", "Vmsr", "Vmul", "Vneg", "Vnmla", "Vnmls", "Vnmul", "Vsqrt", "Vstm", "Vsub"], 2, 2))
    check("IOS32_FPWATCH is asked once a process, where a run is set up, and not in front of any instruction",
          (src.count("getenv(\"IOS32_FPWATCH\")"), "kFpWatch" in src,
           sum("IOS32_FPWATCH" in text and "getenv" in text for text in rust.values())),
          (1, False, 0))

@tier("local")
def check_self_profile() -> None:
    """A stall names the instructions it is running, without an env var.

    Everything found on the device today was found by making the emulator say,
    in its own log, what it was doing -- the symbol behind a trap address, the
    trap behind a stall. This is the same thing one level down: a guest call
    that runs longer than a person would wait starts counting per IR record and
    reports the busiest ones. It has to, because IOS32_PC_PROFILE answers the same
    question and cannot be set on a phone.

    Watched working rather than assumed: IOS32_HOTARM lowers the trigger so
    that something offline can reach it, and --slices is a probe that drives
    the same interpreter through several runs, which is what a device does
    every 131072 instructions and what nothing else here does.
    """
    if not M32RUN.exists() or not PRIMARY_IMAGE.exists():
        return
    mix = mix_args()
    if mix is None:
        return
    env = dict(os.environ, IOS32_HOTARM="300")
    out = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), *mix, "--slices"],
                         capture_output=True, text=True, env=env,
                         timeout=300).stderr
    armed = [l for l in out.splitlines() if "counting where they go" in l]
    named = [l for l in out.splitlines() if "busiest records are" in l]
    check("a long guest call arms the instruction profiler", len(armed), 1)
    check("...and then names where the instructions went", len(named) >= 1, True)
    # The report is only worth having if it points somewhere: an address in the
    # image and an opcode this build knows, not a blank or a number.
    if named:
        first = named[0].split("busiest records are", 1)[1]
        entries = [e.strip().split() for e in first.split(",")]
        check("every record it names has an address and an opcode",
              all(len(e) >= 3 and e[0].startswith("0x")
                  and re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", e[1])
                  and e[2].endswith("%")
                  for e in entries[:3]), True)


@tier("mac")
def check_the_self_armed_profile_counts_a_window() -> None:
    """A call long enough to be profiled is not slowed for the rest of its life.

    A guest call that has run two hundred million instructions arms a profile
    of itself, and the thread is moved into the instrumented loop to count
    where they go. That loop is the plain one with room made for every debug
    facility, and it is slower by a quarter on integer code and by more than
    a third on float code. The arming was
    written for a stall, where nothing is lost by measuring; the calls that
    reach it are as often a load -- a guest may decode its level's audio on a
    loader thread for minutes on end -- and such a call then ran that
    much slower from its first second to its last, to feed a report every
    four hundred million instructions with every one of them counted.

    So the count is a window, the first two hundred and fifty-sixth of each
    report period, and the plain loop or the JIT has the rest. (A sixteenth, as
    it was, is most of the time of a call the JIT runs, whose instructions
    cost a thirteenth of one that is counted.) A report says so: "counted over the first N
    of its last M instructions".

    m32run --hotwindow runs one long call in slices and prints how many
    instructions the instrumented loop ran on the profile's account. The call
    is a loop inside a loop, so that there is a right answer to compare two
    reports by: the five instructions of the inner one are a fifth of the
    whole each and nothing else is a hundredth. IOS32_HOTWINDOW=1 is the arm
    that counts the whole period, as it was, and the two have to name the same
    records.
    """
    print("\nthe self-armed profile counts a window")
    src = read_source("core/src/interpreter.cpp")
    note = src[src.index("void Interpreter::noteSelfProfile() {"):]
    note = note[:note.index("\n}\n")]
    # The array is the arming thread's. A second thread whose own call ran as
    # long used to print the first one's records under its own stack pointer
    # and clear them, which with a window could cost the owner a whole report.
    check("a thread that did not arm the count neither reports nor clears it",
          "if (g_self_profile_mine != session) {\n"
          "        self_profile_next_ = steps_ + kSelfProfileEvery;\n"
          "        return;" in note, True)
    # Asked first of a slice, before the thread's own profile and its window;
    # and the frame's arming leaves that window alone, which it used to
    # overwrite with "none" on a thread that had both.
    share = src[src.index("ProfileShare profileShareHere(uint64_t** into) {"):]
    share = share[:share.index("\n}\n")]
    frame = src[src.index("void armFrameProfile("):src.index("void Interpreter::noteSelfProfile() {")]
    check("the frame profile comes before a call's own, whose window it leaves alone",
          ("    if (frameProfileIsMine() && frame_profile_counts) {\n"
           "        *into = frame_profile_counts;\n"
           "        return ProfileShare::Frame;\n" in share,
           share.index("return ProfileShare::Frame;\n    }\n    if (g_self_profile_mine != g_pc_profile_session")
           < share.index("return ProfileShare::Window;"),
           "g_pc_profile_window_left" in frame), (True, True, False))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"],
                         capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    src = r"""
    .syntax unified
    .text
    .arm
    .globl _spin
    .align 2
_spin:
    push {r4-r7, lr}
    movw r4, #0x3880
    movt r4, #0x1
1:
    mov r5, #100
2:
    add r6, r6, r5
    eor r6, r6, r6, lsr #3
    str r6, [r0]
    subs r5, r5, #1
    bne 2b
    add r7, r7, #1
    str r7, [r0, #4]
    subs r4, r4, #1
    bne 1b
    pop {r4-r7, pc}
"""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "h.s").write_text(src)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7",
             "-miphoneos-version-min=8.0", "-dynamiclib", "-nostdlib",
             "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/h.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "h.s"),
             "-o", str(tmp / "h.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the armv7 probe builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "h.dylib"),
                            str(tmp / "h.i32")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the probe lowers", r.stderr.strip()[-800:], "")
            return
        spin = next((int(l.split()[0], 16) for l in subprocess.run(
            ["nm", str(tmp / "h.dylib")], capture_output=True, text=True).stdout.splitlines()
            if l.endswith(" T _spin")), 0)
        # push, movw, movt, mov; then the inner loop's five.
        inner = range(spin + 16, spin + 36)
        arm = 2_000_000

        def run(extra: dict) -> tuple[dict, list[list[int]], list[str]]:
            env = dict(os.environ, IOS32_HOTARM=str(arm))
            env.pop("IOS32_HOTWINDOW", None)
            env.update(extra)
            out = subprocess.run(
                [str(M32RUN), str(tmp / "h.i32"), "--classes", "0",
                 "--hotwindow", f"{spin:#x}"],
                capture_output=True, text=True, env=env, timeout=300)
            said = {}
            for line in out.stdout.splitlines():
                m = re.match(r"  (\S.*?)\s{2,}(\S.*)$", line)
                if m:
                    said[m.group(1)] = m.group(2)
            reports = []
            for line in out.stderr.splitlines():
                if "busiest records are" in line:
                    reports.append([int(e.split()[0], 16) for e in
                                    line.split("busiest records are", 1)[1].split(",")
                                    if e.strip().startswith("0x")])
            whose = [l for l in out.stderr.splitlines() if "the call below is the one on sp" in l]
            return said, reports, whose

        said, reports, whose = run({})
        total = int(said.get("instructions", "0"))
        period = int(said.get("report period", "0"))
        window = int(said.get("window of each period", "0"))
        counted = int(said.get("run in the instrumented loop", "0"))
        check("the call returns, some forty million instructions on",
              (said.get("the call"), total > 40_000_000), ("returned", True))
        check("the period is twice the trigger and the window a two hundred and fifty-sixth of it",
              (period, window), (2 * arm, 2 * arm // 256))
        # One window at the arming and one at each report after it. The last
        # may be cut short by the return, so the floor is a window fewer.
        check("it reports every period", len(reports) >= 8, True)
        check("...and the instrumented loop ran a window of each, not the rest",
              (len(reports) * window <= counted <= (len(reports) + 1) * window,
               counted * 100 < total), (True, True))
        check("...which each report says",
              all(re.search(rf"counted over the first {window} of its last {period} "
                            r"instructions$", l) for l in whose) and len(whose) == len(reports),
              True)
        check("every report's five busiest records are the inner loop's five",
              all(sorted(rep[:5]) == list(inner)[::4] for rep in reports), True)

        whole_said, whole_reports, _ = run({"IOS32_HOTWINDOW": "1"})
        whole = int(whole_said.get("run in the instrumented loop", "0"))
        # All of it but the slice each period ends in, and what ran before the
        # arming.
        check("IOS32_HOTWINDOW=1 counts the whole period, as it was",
              (int(whole_said.get("window of each period", "0")),
               whole * 10 >= (total - arm) * 9), (period, True))
        check("...and names the same records the window named",
              bool(whole_reports) and all(sorted(rep[:5]) == list(inner)[::4]
                                          for rep in whole_reports), True)


@tier("mac")
def check_a_profile_counts_the_thread_that_armed_it() -> None:
    """A frame's profile, once reported, leaves every thread in the plain loop or the JIT.

    Two profiles count where instructions go: the one a call arms for itself
    once it has run two hundred million instructions, and the one the bridge
    arms over a slow frame at one present and reports at the next. Each is
    one thread's. What said so was a flag of the process's -- "somebody has
    one" -- beside a flag of the thread's, and a thread counted when the
    array was there and the process's flag was clear or its own was set.
    Clear was meant to be IOS32_PC_PROFILE's state, which wants every thread.
    It was also the state the frame's report left: the array stays for the
    next frame. So from the first slow frame's report on, every interpreter
    on every thread ran every slice in the loop the debug facilities have,
    counting into an array nobody would read: no slice was the JIT's or the
    plain loop's again. A game with the JIT went from frames of 17 ms to
    frames of 117 to 457, with five million slices "interpreted because a
    debug facility was armed" two minutes on.

    The same report cleared the arming of a call's own profile under the
    thread that had it, so the next long call armed beside it; a frame armed
    on a thread that had a call's profile took its window away; the two
    shared an array, and each cleared what the other had counted; and a claim
    was dropped at the session's end by the thread that ended it and by no
    other.

    A claim is the thread's now and there is no flag beside it, the frame's
    profile has an array of its own, and a claim holds its session's number.
    m32run --hotthreads runs a function on two host threads, an interpreter
    each, arms and reports the frame's profile on one across a call that arms
    its own on the other, in each order, and says how many instructions each
    thread ran in the instrumented loop on a profile's account at each step.
    """
    print("\na profile counts the thread that armed it")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"],
                         capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    # A loop inside a loop, as --hotwindow's is, with the outer count the
    # caller's: five hundred and four instructions a turn, so a thousand
    # turns arm nothing and sixty thousand are seven periods and a half.
    src = r"""
    .syntax unified
    .text
    .arm
    .globl _spin
    .align 2
_spin:
    push {r4-r7, lr}
    mov r4, r1
1:
    mov r5, #100
2:
    add r6, r6, r5
    eor r6, r6, r6, lsr #3
    str r6, [r0]
    subs r5, r5, #1
    bne 2b
    add r7, r7, #1
    str r7, [r0, #4]
    subs r4, r4, #1
    bne 1b
    pop {r4-r7, pc}
"""
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "h.s").write_text(src)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7",
             "-miphoneos-version-min=8.0", "-dynamiclib", "-nostdlib",
             "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/h.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "h.s"),
             "-o", str(tmp / "h.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the armv7 probe builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "h.dylib"),
                            str(tmp / "h.i32")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the probe lowers", r.stderr.strip()[-800:], "")
            return
        spin = next((int(l.split()[0], 16) for l in subprocess.run(
            ["nm", str(tmp / "h.dylib")], capture_output=True, text=True).stdout.splitlines()
            if l.endswith(" T _spin")), 0)
        arm = 2_000_000

        def run(runner: Path, **extra: str) -> tuple[int, dict, dict]:
            env = dict(os.environ, IOS32_HOTARM=str(arm))
            for name in ("IOS32_HOTWINDOW", "IOS32_PC_PROFILE", "IOS32_ENGINE"):
                env.pop(name, None)
            env.update(extra)
            out = subprocess.run(
                [str(runner), str(tmp / "h.i32"), "--classes", "0", "--hotthreads", f"{spin:#x}"],
                capture_output=True, text=True, env=env, timeout=600)
            said = {m.group(1): int(m.group(2)) for m in
                    (re.match(r"  (\S.*?)\s{2,}(\d+)$", line) for line in out.stdout.splitlines()) if m}
            # The profiles' own lines, by the step of the probe's they were said in.
            steps: dict = {}
            at = None
            for line in out.stderr.splitlines():
                if line.startswith("m32run: hotthreads: "):
                    at = line.split(": ", 2)[2]
                    steps[at] = []
                elif at is not None and line.startswith("ios32: hot: "):
                    steps[at].append(line)
            return out.returncode, said, steps

        rc, said, steps = run(M32RUN)
        period, window = said.get("report period", 0), said.get("window of each period", 0)
        short = said.get("a short call, instructions", 0)
        check("the probe runs: a short call arms nothing, and the window is a two hundred and fifty-sixth of a "
              "period of twice the trigger",
              (rc, 0 < short < arm, period, window), (0, True, 2 * arm, 2 * arm // 256))
        check("a frame's profile counts the whole of the frame on the thread that armed it",
              [said.get(f"frame {n}: counted on its thread") for n in (1, 2, 3)], [short] * 3)
        check("...and after its report that thread counts nothing: its slices are the plain loop's",
              [said.get(f"after frame {n}'s report: counted on its thread") for n in (1, 2, 3)], [0, 0, 0])
        check("...and no other thread does, which was every thread of the process for the rest of the session",
              said.get("after frame 1's report: counted on another thread"), 0)

        # A long frame used to be counted whole as well, and under the JIT an
        # instruction counted takes thirteen times as long as one that is not:
        # a game's loading frame of one second took eleven.
        def long_frame(said: dict, steps: dict) -> tuple:
            """How little of the long frame was counted, and how near its report comes to the whole."""
            ran, counted = (said.get(f"a long frame: {what}", 0) for what in
                            ("instructions", "counted on its thread"))
            lines = steps.get("a long frame", [])
            told = [int(m.group(1)) for l in lines for m in
                    [re.match(r"ios32: hot: (\d+) instructions in this call; ", l)] if m]
            busiest = [sorted(int(e.split()[0], 16) for e in
                              l.split("records are", 1)[1].split(",")[:5])
                       for l in lines if "busiest records are" in l]
            return (1 << 20 <= counted <= (1 << 20) + (ran >> 8) + 4096,
                    bool(told) and abs(told[-1] - ran) * 20 < ran,
                    busiest[-1:] == [list(range(spin + 12, spin + 32, 4))],
                    any("the frame below" in l and "counted by one in 256 after its first 1048576 instructions" in l
                        for l in lines),
                    said.get("after the long frame's report: counted on its thread"))
        check("a long frame is counted by samples past its first million instructions, and its report is of the "
              "whole: its length, its busiest records, and that it was sampled",
              long_frame(said, steps), (True, True, True, True, 0))
        check("...which a short frame's report, counted whole, does not say",
              [("the frame below" in l, "counted by" in l) for l in steps.get("frame 1", [])
               if "the frame below" in l], [(True, False)])

        def windows(counted, instructions: int) -> bool:
            """A window of each period begun, give or take the one the count starts or ends inside."""
            return counted is not None and counted <= (instructions // period + 2) * window \
                and counted * 8 < instructions

        # A call's own profile, armed on the other thread while the frame's is
        # out on this one: it counts its first window there, into an array of
        # its own, and after the frame's report it is still a window a period.
        # That report used to clear the process's flag, and from it on the
        # call was counted whole; it also cleared the arming, and the call
        # armed a second time.
        after2 = said.get("the long call after frame 2: instructions", 0)
        check("a call arms its own profile on another thread while a frame's is out, and counts its window",
              (said.get("a long call under frame 2: counted on its thread"),
               [l for l in steps.get("frame 2", []) if "counting where they go" in l] != []),
              (window, True))
        check("...the frame's report names the frame's thread and the call's its own, each of its own count",
              ([short if f"; the ten busiest" in l else None for l in steps.get("frame 2", [])
                if re.search(rf"^ios32: hot: {short} instructions in this call; the ten busiest", l)],
               len({m.group(1) for l in steps.get("frame 2", []) + steps.get("after frame 2", [])
                    for m in [re.search(r"the (?:call|frame) below is the one on sp (0x[0-9a-f]+)", l)] if m})),
              ([short], 2))
        check("...and after the frame's report the call is still counted a window a period, and armed once",
              (windows(said.get("the long call after frame 2: counted on its thread"), after2),
               sum("counting where they go" in l for name in ("frame 2", "after frame 2", "before frame 3",
                                                               "frame 3", "after frame 3", "frame 3b", "frame 4")
                   for l in steps.get(name, []))),
              (True, 1))
        # The other way round: the call's profile is counting its windows when
        # a frame's is armed and reported.
        after3 = said.get("the second long call after frame 3: instructions", 0)
        whose = [l for l in steps.get("after frame 3", []) if "the call below is the one on sp" in l]
        check("a frame's profile armed and reported in the middle of a call's own leaves the call its windows",
              (said.get("a second long call before frame 3: counted on its thread", 0) > 0,
               windows(said.get("the second long call after frame 3: counted on its thread"), after3)),
              (True, True))
        check("...whose reports go on saying so, each with the window's count in it",
              (len(whose) >= 4,
               all(re.search(rf"counted over the first {window} of its last {period} instructions$", l)
                   for l in whose[1:]),
               [l for l in steps.get("after frame 3", [])
                if " instructions in this call; " in l][1:] != [],
               all(l.startswith(f"ios32: hot: {window} instructions in this call; ")
                   for l in steps.get("after frame 3", [])[1:] if " instructions in this call; " in l)),
              (True, True, True, True))
        # Armed at a present on one thread and reported at the next on
        # another: a claim only its own thread could drop left that thread
        # counting every frame from then on.
        check("a frame reported from a thread that did not arm it says nothing and is over: neither thread "
              "counts after it",
              (said.get("frame 3b: counted on its thread"),
               said.get("after frame 3b's report from another thread: counted on its thread"),
               said.get("after frame 3b's report from another thread: counted on that thread"),
               [l for l in steps.get("frame 3b", []) if "the frame below" in l]),
              (short, 0, 0, []))
        long_call = 60_000 * 504
        check("a frame that is never reported does not silence a call's own profile on another thread",
              (windows(said.get("a third long call under a frame that does not end: counted"), long_call),
               sum("the call below is the one on sp" in l for l in steps.get("frame 4", [])) >= 6),
              (True, True))
        # The session ends with the frame's profile still out; in the next a
        # call arms itself on the other thread. The claim the frame left on
        # this thread was cleared only by a report it will never make.
        check("a claim left at the session's end is no claim in the next: a call arms anew there, and the "
              "thread a frame was left armed on counts nothing",
              (windows(said.get("the next session's long call: counted on its thread"), long_call),
               sum("counting where they go" in l for l in steps.get("the next session", [])),
               said.get("the next session: counted on the thread the frame was left on"),
               said.get("...and after the report it owed"),
               [l for l in steps.get("the next session", []) if "the frame below" in l]),
              (True, 1, 0, 0, []))

        # IOS32_PC_PROFILE is the one that wants every thread, and keeps them.
        rc, said, steps = run(M32RUN, IOS32_PC_PROFILE=str(tmp / "prof"))
        check("IOS32_PC_PROFILE still counts every thread, the whole of every call, and neither profile arms "
              "over it",
              (rc, said.get("after frame 1's report: counted on its thread"),
               said.get("after frame 1's report: counted on another thread"),
               said.get("the long call after frame 2: counted on its thread")
               == said.get("the long call after frame 2: instructions"),
               [l for ls in steps.values() for l in ls]),
              (0, short, short, True, []))

        # And what it was found by: a session with the JIT.
        stale = m32run_jit_is_stale()
        check("build/m32run-jit is there and no older than what it is built from", stale, "")
        if not stale:
            rc, said, steps = run(M32RUN_JIT, IOS32_ENGINE="jit")
            check("with the JIT, the slices after a frame's report are the JIT's: none kept from it for a "
                  "facility, on either thread, and the calls run inside blocks",
                  (rc, said.get("after frame 1's report: slices kept from the JIT for a facility"),
                   said.get("after frame 1's report: instructions run inside blocks", 0) * 10 >= short * 2 * 9,
                   [said.get(f"after frame {n}'s report: counted on its thread") for n in (1, 2, 3)]),
                  (0, 0, True, [0, 0, 0]))
            check("...and a long frame is the JIT's too but for its samples",
                  long_frame(said, steps), (True, True, True, True, 0))
    notes = " ".join(read_source("docs/debugging.md").split())
    check("the notes say whose a profile is, and name the probe",
          ("A frame's profile and a call's own are each the thread's that armed it" in notes,
           "`m32run --hotthreads <addr>`" in notes), (True, True))


@tier("anywhere")
def check_profile_array_is_per_image() -> None:
    """The instruction profile is sized for the image it counts.

    One array for the process is right within a session -- the guest threads
    are separate Interpreters over one Image -- and wrong across one. Two apps
    in one launcher process are two Images, one with six million IR records
    where another has fewer, so an array left over from the app before is one
    the next app writes past the end of. That is what it did: a fault outside
    the guest, inside runLoop<true>, on the first launch after a session that
    had armed the counting.

    No harness here runs two images in one process -- m32run is one image per
    run and the launcher is the only thing that is not -- so this is asserted
    against the source rather than measured. What it asks is that the array
    remembers what it was sized for, that a change re-sizes it, and that the
    increment is bounded by that remembered size and not by trust.
    """
    src = read_source("core/src/interpreter.cpp")
    check("the profile array remembers the record count it was sized for",
          "pc_profile_for = code_count_;" in src, True)
    # Not re-sized mid-session: one thread in a library freed it under another.
    # Counted only when it is this image's, freed at the end.
    rel = src[src.index("void releaseProfileCounts(uint32_t code_count) {"):]
    rel = rel[:rel.index("\n}\n")]
    # The frame's profile has an array of its own, of the same records or not
    # made: the loop has one bound for whichever it counts into.
    check("...is counted into only when sized for the running image",
          ("    const ProfileShare share = pc_profile_for == code_count_\n"
           "                                   ? profileShareHere(&pc_profile_into_)\n"
           "                                   : ProfileShare::None;\n"
           "    pc_profile_mine_ = share != ProfileShare::None;\n" in src,
           "if (!pc_profile_counts && !frame_profile_counts) return;" in rel,
           "free(pc_profile_counts);" in rel, "free(frame_profile_counts);" in rel,
           "    if (!frame_profile_counts && (!pc_profile_counts || pc_profile_for == who->codeCount())) {\n"
           in src,
           "    if (__builtin_expect(self_profiling, 0) && !pc_profile_counts &&\n"
           "        (!frame_profile_counts || pc_profile_for == code_count_)) {\n" in src),
          (True, True, True, True, True, True))
    # At full width: in and code_ can name different images for a moment, and
    # a negative difference cut to 32 bits passed as a small index.
    check("...and the increment is bounded by it, at full width",
          "static_cast<size_t>(in - code_) < pc_profile_for" in src, True)
    check("...and a new image disarms the counting it armed",
          "self_profiling = false;" in src, True)


@tier("anywhere")
def check_a_remapped_text_page_runs_where_it_was_put() -> None:
    """vm_remap of an image's own text is a copy, lowered where it is entered.

    A guest's Mono runtime takes two pages, gives back the upper one and has
    vm_remap put its image's trampoline page there; each trampoline reads its
    data a page below itself, pc-relative. Refused, the runtime aborts with
    "Cannot allocate more trampoline pages".
    """
    print("\na remapped text page runs where it was put")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    remap = libc[libc.index('    if (sym == "_vm_remap") {'):]
    remap = remap[:remap.index("    // The kernel's own name for a kern_return_t.")]
    check("vm_remap copies a range inside an image's __TEXT, which nothing writes",
          ('img->str(seg[k].name_off) != "__TEXT"' in remap,
           "const bool text = inText(from, size);" in remap,
           "const bool sharing = !text && !copy;" in remap),
          (True, True, True))
    check("...at the address asked for, or none, and as a copy noted as code",
          ("got = mappings_.map(at, size, /*zeroed=*/!sharing);" in remap,
           "if (got && at && got != at) {" in remap,
           "memcpy(memory.host(got), memory.host(from), size);" in remap,
           "if (text) noteCodeCopiedOutOfAnImage(got, size);" in remap,
           "memory.write<uint32_t>(out, got);" in remap),
          (True, True, True, True, True))
    check("...and anything else asked for with copy FALSE shares the pages, or is refused",
          ("if (!mappings_.share(got, from, size)) {" in remap,
           "ret32(cpu, kKernInvalidArgument);" in remap),
          (True, True))
    interpreter = read_source("core/src/interpreter.cpp")
    low = interpreter[interpreter.index("const Record* Interpreter::lowerOnDemand("):]
    low = low[:low.index("\nnamespace {")]
    check("lowerOnDemand lowers in such a copy, bounded by it, with no image map to consult",
          ("for (const CodeCopy& c : g_code_copies) {" in low,
           "if ((!owner && !copy_hi) ||" in low,
           "if (!owner || a < owner->pcmap_base) return nullptr;" in low,
           "if (!owner) return a < copy_lo || a >= copy_hi;" in low,
           "owner ? static_cast<uint64_t>(owner->pcmap_base) + owner->pcmap_count * 2 : copy_hi;"
           in low),
          (True, True, True, True, True))
    forget = interpreter[interpreter.index("void forgetCodeLoweredOnDemand() {"):]
    forget = forget[:forget.index("\n}\n")]
    check("...and the copies are forgotten with the runs as a session starts",
          "g_code_copies.clear();" in forget, True)


@tier("local")
def check_the_profile_reader() -> None:
    """The self-armed profile has a reader, so reading one is not retyping.

    IOS32_PC_PROFILE counts executions per IR record and writes them out every
    quarter of a billion instructions; cumulative, so two snapshots subtract
    into a window of steady-state play read clear of the launch. Turning those
    indices back into function names -- through the image's own pc map and the
    app's symbol table -- was being retyped by hand every time it was wanted,
    which is how a measurement stops being made.

    Read, a profile says where a guest's time goes: a guest reported as
    heavy, "maybe the interpreter's limit", can turn out to spend most of
    its instructions in a sound middleware's decoding and mixing in
    software, and only a quarter in its own code.
    """
    reader = ROOT / "tools/pc_profile.py"
    check("the profile has a reader", reader.exists(), True)
    if not reader.exists():
        return
    src = reader.read_text()
    check("...that subtracts two snapshots, because they are cumulative",
          "c - earlier.get(i, 0)" in src, True)
    check("...and inverts the image's own pc map rather than guessing",
          "index_to_address" in src and "off_pcmap" in src, True)
    check("...and reads the header where the image writes it",
          '"<5I", image, 8 + 17 * 4' in src, True)
    # Boundaries and names are different questions with different sources, and
    # asking either one for both is how this tool lied twice. `nm` alone:
    # a stripped app keeps exactly one symbol, so its whole profile reads
    # `100.00% __mh_execute_header`. The image's function starts alone: no names
    # at all for an app that kept them. Boundaries from the image, and a symbol
    # lends its name only where its address *is* one of those boundaries.
    check("...taking function boundaries from the image, which stripping keeps",
          "def function_starts(" in src and '"<2I", image, 8 + 11 * 4' in src, True)
    check("...and a symbol's name only where it lands on one",
          "by_address.get(a) or f\"fn_{a:06x}\"" in src, True)
    rc = subprocess.run([sys.executable, str(reader), "--help"],
                        capture_output=True, text=True)
    check("...and it runs", rc.returncode, 0)
    # Against a real image rather than a made-up one, because what is under
    # test is whether the header offsets are the header's -- and a fixture
    # built from this file's own idea of the format would agree with it
    # whatever either of them said.
    if PRIMARY_IMAGE.exists():
        sys.path.insert(0, str(ROOT / "tools"))
        try:
            import importlib
            pc_profile = importlib.import_module("pc_profile")
            importlib.reload(pc_profile)
            blob = PRIMARY_IMAGE.read_bytes()
            starts = pc_profile.function_starts(blob)
            addrs = set(pc_profile.index_to_address(blob).values())
            check("...and the boundaries it reads are real functions",
                  len(starts) > 1000 and len(set(starts)) == len(starts), True)
            # Every boundary that the converter also lowered is a record's own
            # address, which is the one place the two tables have to agree.
            hit = sum(1 for a in starts if a in addrs)
            check("...that the pc map agrees are record entry points",
                  hit > len(starts) // 2, True)
        finally:
            sys.path.pop(0)


@tier("anywhere")
def check_the_pc_an_instruction_reads_is_even() -> None:
    """r15 read as an operand is the instruction's own address, and even.

    A Thumb function entered through a *pointer* -- a bind, a vtable slot, a
    block's invoke -- is branched to with the Thumb bit set, and the pc keeps
    it: every lookup masks it, so nothing minds, and `pc + 4` masks nothing at
    all. Every `add rX, pc` and `mov rX, pc` in such a function then computes
    an address one byte too high, and the load that follows comes back shifted
    by a byte.

    Where that shows is three instructions long. libswiftCore's
    swift_getInitializedObjCClass is `movw/movt r1` then `add r1, pc` then `ldr
    r1, [r1]` then a *tail call* into objc_msgSend, and an app reaches it
    through a lazy pointer. The add lands a byte high, the load returns the
    selector's address shifted by a byte, and objc_msgSend arrives with a word
    that is not the address of any name. The tail call is why the report blames
    a return address in the main executable.

    The recompiler folds the same value at build time from a record's address,
    which is even by construction; the rule is written here so both stay
    answerable to it.
    """
    src = read_source("core/src/interpreter.cpp")
    # The loop of the debug facilities, stepOne and stepRecord each wrote r15 for the C++
    # interpreter's execute(), and so did the door --interpreter-diff ran execute() through. Each runs
    # a record by a step of the Rust side's, and the C++ has no line that says what r15 reads as.
    check("nothing in the C++ writes what r15 reads as: a record is a step of the Rust side's wherever it is run",
          re.findall(r"cpu_\.r\[kRegPC\] = ([^;]+);", src), [])
    loop = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    check("the Rust writes it in one place, which its loop and its single step both go through: the Thumb bit "
          "masked off, and ARM's own +8 and Thumb's +4",
          ("    let ahead = if thumb && !mutated::<CHECK>(cx, Mutation::ThumbPc) { 4 } else { 8 };\n"
           "    (pc & !1).wrapping_add(ahead)\n" in loop,
           loop.count("cx.cpu.r[15] = pc_operand::<CHECK>(cx, pc,")), (True, 2))
    recompiler = read_source("tools/m32/recompiler.py")
    body = recompiler[recompiler.index("def _pcval("):]
    body = body[:body.index("\ndef ")]
    check("the recompiler folds the same value from a record's address",
          "return addr + (4 if thumb else 8)" in body, True)


@tier("local")
def check_cmp_branch_fusion() -> None:
    """Two instructions answered as one, and still the same two.

    A compare followed by a conditional branch on its flags is the back edge
    of a loop, so it runs every iteration where a static count of the corpus
    sees it once: over the whole of build/apps the pair is 2.91% of the
    instructions the binaries contain, and over --bench-mix it is 10.04% of
    every adjacent pair the guest actually runs. The dynamic list is the one
    a superinstruction is chosen from, and nothing but measuring gives it --
    LDR->LDR leads the static count and is not in the dynamic top fourteen.

    Fusing costs the branch one trip through the head of the loop, one
    condition test in execute's prologue and one switch. The compare still
    goes through execute: its arithmetic is shared with SUB, RSB, RSC and CMN
    and has the shifter behind it, and a second copy of that is the kind of
    divergence found years later. NZCV are written exactly as the compare
    would write them, so predicated code after the branch reads what it
    always read.

    Which means the whole claim is "the same instructions, fewer trips", and
    that is what this checks: the two arms of IOS32_NOFUSE must agree on the
    instruction count and on the opcode histogram to the decimal, and the
    fused arm must be able to say how often it fired.
    """
    runner = ROOT / "build/m32run"
    image = PRIMARY_IMAGE
    if not runner.exists() or not image.exists():
        return
    functions = mix_args()
    if functions is None:
        return

    def mix(env_extra: dict) -> tuple[str, str, int]:
        env = dict(os.environ)
        env.update(env_extra)
        r = subprocess.run([str(runner), str(image), *functions, "--bench-mix"],
                           capture_output=True, text=True, env=env)
        instruction = re.search(r"entries, (\d+) instructions, (\d+) calls, (\d+) bridge",
                         r.stdout)
        ops = re.search(r"^    ops:(.*)$", r.stdout, re.M)
        fused = re.search(r"(\d+) cmp\+branch pairs answered as one", r.stdout)
        return (instruction.group(0) if instruction else "",
                ops.group(1) if ops else "",
                int(fused.group(1)) if fused else 0)

    on_instructions, on_ops, on_fused = mix({})
    off_instructions, off_ops, off_fused = mix({"IOS32_NOFUSE": "1"})

    check("the same instructions run either way", on_instructions, off_instructions)
    check("...and the same opcodes, to the decimal", on_ops, off_ops)
    check("the losing arm fuses nothing", off_fused, 0)
    # How many pairs the mix's are is the overlay's.
    known = fixture_values("check_cmp_branch_fusion")
    if known is not None:
        check("and the winning one fuses a useful share", on_fused > known["fused_over"], True)


@tier("local")
def check_import_stubs() -> None:
    """An import is called through a stub, and the stub can be skipped.

    A PIC stub is four words -- load an offset, add pc, load pc through the
    pointer that offset names -- and the pointer holds the import's trap
    address, which the loader wrote before the app started. The three that
    execute are interpreted on the way into every import call.
    One measured profile has them at a per cent or more each: six records, two
    stubs, several per cent of the call, for a hop decided at load.

    The interpreter now reads the pointer instead. Two things are checked
    here, and both were wrong first.

    The form. Only the sixteen-byte PIC stub is taken, word for word;
    another image's __symbolstub1 entries are four bytes and one instruction
    each and have nothing to give back, and reading them as sixteen would fold
    three stubs into one.

    That it fires. The measured image's __picsymbolstub4 begins eight past a
    sixteen-byte boundary, so every stub in it starts there too -- and the
    first cut tested the alignment of the address rather than of its offset
    into the section, which refused all of them, over a thousand, while the
    table sat there fully built. Nothing said so. The instruction count was
    identical either way, which is exactly what a working optimisation and an
    inert one both look like from the outside, so the count is what this
    compares. The image is the private overlay's picsymbolstub4_off_boundary
    part (tools/fixtures.py), and the initialiser it runs the overlay's.
    """
    src = read_source("core/src/interpreter.cpp")
    # Every form the corpus uses, not the one the app that started this had.
    # Of twenty-eight staged apps: twelve __symbolstub1, eight
    # __picsymbolstub4, one __symbol_stub4, seven with no stubs. Taking only
    # the sixteen-byte form is an optimisation for eight apps wearing a
    # general one's clothes.
    for name, stride in (("__symbolstub1", 4), ("__picsymbolstub4", 16),
                         ("__symbol_stub4", 12)):
        check(f"{name} is taken, at {stride} bytes a stub",
              f'{{"{name}", {stride}}}' in src, True)
    check("each form's encoding is matched exactly, not loosely",
          all(w in src for w in ("0xe59ff000u", "0xe59fc004u", "0xe08fc00cu",
                                 "0xe59cf000u", "0xe59fc000u")), True)
    check("the stride comes from the section rather than being assumed",
          "off % s.stride != 0" in src, True)

    # And the decoding happens once for a session, not once per interpreter.
    #
    # callGuest builds an Interpreter for every callback into the guest, and
    # the first version of this decoded every stub in every image in that
    # constructor -- over a thousand of them for one image, with a vector
    # allocation, before the callback ran an instruction. It does not fail; it
    # starves. The share
    # harness had a guest thread beside a computing callback keeping 12.8% of
    # its solo rate where it used to keep 78%, and beside a polling one 0.5%
    # against 47%.
    #
    # Everything the tables depend on -- which images, at which slides, and
    # their bytes -- is the same for every interpreter of one loader, so they
    # are built once and pointed at.
    check("the tables are built once for a loader, not once per interpreter",
          "stubs_ = cachedStubTables(loader," in src, True)
    # And asked for with nothing allocated: the builder was a std::function
    # whose lambda did not fit its small buffer, so every interpreter -- one
    # for every call into the guest -- allocated a block and freed it, and
    # where the allocator's free took its slow path a call cost 15% more.
    check("...and asked for with no builder handed in, which allocated for every interpreter",
          ("stubs_ = cachedStubTables(loader, *this, img);" in src,
           "std::function<StubTables()>" in read_source("core/include/ios32/cpu.h")),
          (True, False))
    check("...and the interpreter points at them rather than owning them",
          "const StubTables* stubs_ = nullptr;" in
          read_source("core/include/ios32/cpu.h"), True)
    check("...with the common lookup off the lock",
          "hot_key.load(std::memory_order_acquire) == loader.serial()" in src,
          True)
    # And keyed on a number, never on the address of the loader or of anything
    # inside the image. A map that outlives what it describes is a map the
    # allocator reissues keys for: the session after this one is allocated
    # where this one was freed, and its first guest instruction then branches
    # through the previous app's stub table. See Image::serial.
    check("...and on a serial, so a reused address cannot answer for it",
          "std::map<uint64_t," in src
          and "cachedStubs(img.serial(), sec->addr, slide," in src, True)
    check("addStubs is not called from addImage any more",
          "addStubs(img, slide);" in src, False)
    # The pointer, never the value it held: a guest that rebinds a symbol
    # writes that word, and a cached target would be one it had replaced.
    check("the pointer is read on every hop rather than its value cached",
          "cpu_.pc() = memory_.read<uint32_t>(ptr);" in src, True)
    check("the alignment is measured from the section, not from zero",
          "const uint32_t off = pc - s.lo;" in src, True)

    runner = ROOT / "build/m32run"
    image = fixture_image("picsymbolstub4_off_boundary")
    if not runner.exists() or not image.exists():
        return
    known = fixture_values("check_import_stubs")
    if known is None:
        return

    def initialiser_steps(env_extra: dict) -> tuple[int, int]:
        env = dict(os.environ)
        env.update(env_extra)
        r = subprocess.run([str(runner), str(image), "--bench", f"{known['initialiser']:#x}:1"],
                           capture_output=True, text=True, env=env)
        m = re.search(r"(\d+)/(\d+) initialisers ran to completion, "
                      r"(\d+) instructions", r.stdout)
        return (int(m.group(1)), int(m.group(3))) if m else (-1, -1)

    done_with, steps_with = initialiser_steps({})
    done_without, steps_without = initialiser_steps({"IOS32_NOSTUBS": "1"})
    check("the same initialisers run either way", done_with, done_without)
    check("and fewer instructions do", steps_with < steps_without, True)
    # Three per hop, and nothing else moves, so the difference divides.
    check("the difference is exactly three instructions a stub",
          (steps_without - steps_with) % 3, 0)


@tier("mac")
def check_an_import_stub_leaves_ip_at_its_pointer() -> None:
    """A stub taken by the shortcut leaves ip where the stub would have.

    `ldr ip, [pc]; ldr pc, [ip]` branches through a pointer and leaves ip
    holding that pointer's address, and so does the four-word PIC form. A
    lazy pointer the loader did not bind -- one that starts at a binder inside
    the image, as every lazy pointer started at dyld_stub_binding_helper --
    is told by ip which pointer it came through: the binder resolves the
    symbol, stores the answer at [ip] and goes there. The shortcut read the
    pointer and went, with ip whatever the caller had last, and the binder
    resolved nothing.

    An image is made for each form: an initialiser that zeroes ip, calls the
    stub, and stops on an undefined instruction unless r0 is what it expects;
    the stub's pointer names `mov r0, ip; bx lr`. The two indirect forms answer
    the pointer's address; the one-instruction `ldr pc, [pc, #imm]` loads
    nothing but pc and leaves ip alone.
    """
    print("\nan import stub leaves ip at its pointer")
    src = read_source("core/src/interpreter/run.cpp")
    hop = src[src.index("if (const uint32_t ptr = stubPointerFor(pc)) {"):]
    hop = hop[:hop.index("++stubs_taken_;")]
    check("the shortcut sets ip for the forms that load it, and only those",
          "if (instructions > 1) cpu_.r[12] = ptr;" in hop, True)
    if not M32RUN.exists():
        return
    kPtr = 0x2008
    forms = (
        ("__symbol_stub4", "00c09fe5" "00f09ce5" + struct.pack("<I", kPtr).hex(), kPtr),
        ("__picsymbolstub4", "04c09fe5" "0cc08fe0" "00f09ce5"
         + struct.pack("<I", kPtr - 0x190c).hex(), kPtr),
        ("__symbolstub1", struct.pack("<I", 0xe59ff000 | (kPtr - 0x1908)).hex(), 0),
    )
    for name, stub, want in forms:
        code = bytes.fromhex(
            "10402de9"      # 0x1810 push {r4, lr}
            "00c0a0e3"      # 0x1814 mov ip, #0
            "380000eb"      # 0x1818 bl 0x1900       -- the stub
            "08109fe5"      # 0x181c ldr r1, [pc, #8] -> 0x182c
            "010050e1"      # 0x1820 cmp r0, r1
            "1080bd08"      # 0x1824 popeq {r4, pc}
            "f000f0e7"      # 0x1828 udf
            + struct.pack("<I", want).hex() +   # 0x182c what r0 has to be
            "0c00a0e1"      # 0x1830 the binder: mov r0, ip
            "1eff2fe1")     # 0x1834 bx lr
        blob = bytearray(_s3e_code_macho(mod_init=0x1810))
        struct.pack_into("<I", blob, blob.index(b"__text\0") + 36, 0x10 + len(code))
        blob[0x810:0x810 + len(code)] = code
        at = blob.index(b"s3e_code")
        blob[at:at + 16] = name.encode().ljust(16, b"\0")
        raw = bytes.fromhex(stub)
        struct.pack_into("<I", blob, at + 36, len(raw))
        blob[0x900:0x920] = b"\0" * 0x20
        blob[0x900:0x900 + len(raw)] = raw
        struct.pack_into("<I", blob, 0x1008, 0x1830)    # the pointer: the binder
        with tempfile.TemporaryDirectory() as tmp:
            binary, img = Path(tmp) / "stub.bin", Path(tmp) / "stub.i32"
            binary.write_bytes(bytes(blob))
            built = subprocess.run([str(M32RUN), "--build-image", str(binary), str(img)],
                                   capture_output=True, text=True)
            ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                                 capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001810  (\S.*?)\s{2,}", out)
        check(f"a {name} stub is taken and its binder reads "
              + ("the pointer's address in ip" if want else "ip as the caller left it"),
              (built.returncode, m.group(1) if m else out[-400:],
               "1 import stubs answered from their pointer" in out),
              (0, "returned", True))


@tier("local")
def check_the_hot_profile_is_one_thread_s() -> None:
    """The self-armed profile named the wrong thread three times running.

    The per-record array is one for the process. Once any interpreter armed the
    count, every interpreter wrote into it -- so the report was every thread's
    at once, and on a guest whose workers do ten times the main context's work
    the ten busiest records are a worker's whatever the reader was asking
    about.

    A guest cost three rounds of exactly that. The report named a cascade
    classifier's evaluation, and a stand-in for it removed tens of millions of
    calls and moved the frame rate not at all. Then it named a spinlock's
    lock, and giving way at the yields doubled the workers' throughput and
    moved the frame rate not at all. Neither was ever on the path that sets
    the frame rate: the main context's instructions a frame did not change by
    a tenth of a per cent through either.

    So the profile has an owner. One interpreter arms it, one interpreter is
    counted, and the report says which by printing its stack pointer -- the
    main context's guest stack and a guest thread's come from different regions
    of the map, so one number tells them apart. IOS32_PC_PROFILE leaves the owner
    null and still gets every thread, which is what that one is for.

    It is also eleven per cent off every thread that is not being asked about,
    because only the owner runs the instrumented loop.
    """
    print("\nthe hot profile is one thread's")
    src = read_source("core/src/interpreter.cpp")
    hdr = read_source("core/include/ios32/cpu.h")
    # A thread, not an interpreter: Interpreter is a stack local that callGuest
    # builds fresh for every host-to-guest call, so a pointer to the one that
    # armed the count dangles the moment that call returns -- and the next
    # callback's lands at the same stack address and is counted as if it were
    # the same one. The frame profile did exactly that and reported 17.9, 38,
    # 87.8, 134 and 248 million instructions for frames measured at 88.2
    # million each.
    # The thread's own claim, holding the number of the session it was made
    # in, and no flag of the process's beside it that says somebody has one:
    # there was one, and the state it was left in by a frame's report had
    # every thread counting. check_a_profile_counts_the_thread_that_armed_it
    # runs it.
    check("the self-armed profile belongs to a thread",
          "thread_local uint32_t g_self_profile_mine = 0;" in src
          and "thread_local uint32_t g_frame_profile_mine = 0;" in src
          and "        g_self_profile_mine = session;\n" in src
          and "g_pc_profile_selective = " not in src, True)
    # Every thread's claim at once, which a thread_local cleared by the thread
    # that happened to end the session was not.
    check("...cleared when the arming is dropped",
          "    self_profiling = false;\n    g_frame_profile_out = 0;\n"
          "    ++g_pc_profile_session;\n" in src, True)
    # The gate, and the reason it is a member: the loop that reads it is a
    # template compiled as its own function.
    share = src[src.index("ProfileShare profileShareHere(uint64_t** into) {"):]
    share = share[:share.index("\n}\n")]
    check("...and only that thread counts, or runs the instrumented loop",
          "    if (g_self_profile_mine != g_pc_profile_session || !pc_profile_counts) return ProfileShare::None;\n"
          "    *into = pc_profile_counts;\n    return ProfileShare::Window;" in share
          and "    pc_profile_mine_ = share != ProfileShare::None;\n" in src
          and "const bool instrumented = other_facility || pc_profile_mine_;" in src
          and "if (pc_profile_mine_ && static_cast<size_t>(in - code_) < pc_profile_for) {" in src
          and "bool pc_profile_mine_ = false;" in hdr, True)
    # IOS32_PC_PROFILE wants every thread and must keep getting them.
    check("...while IOS32_PC_PROFILE leaves it off and still gets everybody",
          "    if (pc_profile_path) {\n        *into = pc_profile_counts;\n"
          "        return pc_profile_counts ? ProfileShare::Whole : ProfileShare::None;\n    }\n" in share
          and share.index("if (pc_profile_path) {") < share.index("frameProfileIsMine()"), True)
    # A flat list of records says "lots of different code" and nothing else:
    # a guest's frame can be tens of millions of instructions whose ten busiest
    # records are a few per cent of it. Rolled up by the image's own function starts the
    # same counts name the functions, which is the answer -- what
    # tools/pc_profile.py does offline, done here because a phone has no offline.
    check("the report rolls the records up by function too",
          "void Interpreter::reportHotFunctions(const uint64_t* counts) const {" in src
          and "img_.functionStarts()" in src
          and "instructions over %zu functions (rolled up in " in src, True)
    # The first version of this built and sorted a hundred and thirty-five
    # thousand function starts on every report and binary-searched them for
    # each of fourteen million map slots. That is seconds of the main thread
    # every ten seconds, and it stopped a guest reaching the screen it was there
    # to measure -- a diagnostic that changes the thing it measures. The table
    # is built once and the walk is a cursor.
    fns = src[src.index("void Interpreter::reportHotFunctions(const uint64_t* counts) const {"):]
    fns = fns[:fns.index("\n}\n")]
    check("...with the function table built once, not per report",
          "static std::vector<uint32_t> starts;" in fns
          and "if (starts_for != funcs) {" in fns, True)
    check("...and walked with a cursor, not searched per slot",
          "while (fn + 1 < starts.size() && starts[fn + 1] <= addr) ++fn;" in fns
          and "upper_bound" not in fns and "std::map" not in fns, True)
    # And it says what it cost, so the next version of that mistake announces
    # itself instead of being rediscovered from a device run.
    check("...and says how long it took",
          "rolled up in \"\n            \"%.1f ms); the busiest are %s" in src
          or "(rolled up in " in src, True)
    check("...and the frame report prints both",
          "reportHotFunctions(frame_profile_counts);\n    reportHotRecords(frame_profile_counts, " in src, True)
    # And the report has to say whose call it is, or the reader is back where
    # they started.
    check("the report names the stack it is about",
          "counting where they go (sp %#x)" in src
          and "the call below is the one on sp %#x" in src, True)

    # End to end: one long call, a threshold low enough to reach, and a stack
    # pointer in the answer.
    runner, image = ROOT / "build/m32run", PRIMARY_IMAGE
    if runner.exists() and image.exists():
        blob = image.read_bytes()
        off = struct.unpack_from("<I", blob, 124)[0]
        entry = (struct.unpack_from("<2I", blob, off + 4)[0]
                 if off and struct.unpack_from("<I", blob, off)[0] else 0)
        if entry:
            env = dict(os.environ)
            env.update({"IOS32_NO_STANDINS": "1", "IOS32_HOTARM": "50000"})
            r = subprocess.run([str(runner), str(image), "--bench",
                                f"{entry:#x}:1"],
                               capture_output=True, text=True, env=env)
            m = re.search(r"counting where they go \(sp (0x[0-9a-f]+)\)",
                          r.stdout + r.stderr)
            check("a real run's report carries the stack pointer",
                  bool(m), True)
            # The harness runs on the guest's main stack, which is where the
            # main context runs too -- so this is the answer that says "the
            # main context" and not "a worker", which is the distinction the
            # whole change exists to make. Where that stack is comes from the
            # header: it moved to sit under the callback slices and then above
            # them, and a literal here is what broke the first time.
            hdr = read_source("core/include/ios32/objc_bridge.h")
            top = int(re.search(r"constexpr uint32_t kGuestStackTop = "
                                r"(0x[0-9a-fA-F]+)u;", hdr).group(1), 16)
            check("...and it is the main stack, not a worker's arena block",
                  int(m.group(1), 16) >> 24 if m else 0, (top - 1) >> 24)


@tier("mac")
def check_code_is_lowered_where_the_guest_arrives() -> None:
    """Code the image has in the wrong instruction set is lowered again on arrival.

    Marmalade's games call Thumb functions from ARM through pointers they
    compute or decrypt, which no offline walk can follow, so the sweep reads
    them in the section's mode: a guest stops on "unsupported IR op" or on "no
    IR at pc", with the Thumb address plus one in the register it has just
    branched through.
    """
    print("\nCode lowered where the guest arrives")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x30)
    blob[0x900:0x930] = b"\0" * 0x30
    blob[0x900:0x92c] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "190ca0e3"      # 0x1904 mov r0, #0x1900
        "290080e3"      # 0x1908 orr r0, r0, #0x29
        "04002de5"      # 0x190c str r0, [sp, #-4]!
        "04409de4"      # 0x1910 pop {r4}        -- through memory, past the walk
        "34ff2fe1"      # 0x1914 blx r4
        "2a0050e3"      # 0x1918 cmp r0, #42
        "1080bd08"      # 0x191c popeq {r4, pc}
        "f000f0e7"      # 0x1920 udf
        "00f020e3"      # 0x1924 nop
        "2a207047")     # 0x1928 movs r0, #42; bx lr (Thumb; as ARM, an ldrbmi)
    blob = bytes(blob)
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the Thumb function a computed pointer names is the sweep's ARM guess",
          (0x1900 in cm.unverified, cm.thumb_at.get(0x1928), 0x1928 in cm.unverified),
          (False, False, True))
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "arrive.bin", Path(tmp) / "arrive.i32"
        src.write_bytes(blob)
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and runs as Thumb when an ARM `blx r4` arrives there with bit 0 set",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 2 Thumb instructions at 0x1928" in out),
              (0, "returned", True))
    # And where the walk reached the address itself, in the other mode, and
    # could not decode it: ARM falls into a Thumb function whose `push {r4,
    # lr}; mov r4, r0` is no ARM instruction. What the walk reached in the
    # other set is given up to a branch that names this one.
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x30)
    blob[0x900:0x930] = b"\0" * 0x30
    blob[0x900:0x930] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "190ca0e3"      # 0x1904 mov r0, #0x1900
        "290080e3"      # 0x1908 orr r0, r0, #0x29
        "04002de5"      # 0x190c str r0, [sp, #-4]!
        "04409de4"      # 0x1910 pop {r4}
        "34ff2fe1"      # 0x1914 blx r4
        "2a0050e3"      # 0x1918 cmp r0, #42
        "1080bd08"      # 0x191c popeq {r4, pc}
        "00f020e3"      # 0x1920 nop
        "00f020e3"      # 0x1924 nop, and on into 0x1928 as ARM
        "10b50446"      # 0x1928 push {r4, lr}; mov r4, r0 (Thumb)
        "2a2010bd")     # 0x192c movs r0, #42; pop {r4, pc}
    blob = bytes(blob)
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("a Thumb function ARM falls into is the walk's undefined ARM word",
          (cm.thumb_at.get(0x1928), 0x1928 in cm.undefined, 0x1928 in cm.unverified),
          (False, True, False))
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "unrunnable.bin", Path(tmp) / "unrunnable.i32"
        src.write_bytes(blob)
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and is given up to the `blx` that names it in Thumb",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 4 Thumb instructions at 0x1928" in out),
              (0, "returned", True))
    # And the same when the walk's reading runs: a Thumb `bl` the guest never
    # takes names an ARM function, so the walk reads it as Thumb, and the
    # `blx r4` that does reach it names ARM. A start-up `bx ip` arrives at an
    # ARM constructor read that way.
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x50)
    blob[0x900:0x950] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "0000a0e3"      # 0x1904 mov r0, #0
        "0c0000fa"      # 0x1908 blx #0x1940       -> T, which returns at once
        "190ca0e3"      # 0x190c mov r0, #0x1900
        "300080e3"      # 0x1910 orr r0, r0, #0x30  -> 0x1930, even
        "04002de5"      # 0x1914 str r0, [sp, #-4]!
        "04409de4"      # 0x1918 pop {r4}
        "34ff2fe1"      # 0x191c blx r4
        "2a0050e3"      # 0x1920 cmp r0, #42
        "1080bd08"      # 0x1924 popeq {r4, pc}
        "f000f0e7"      # 0x1928 udf
        "00f020e3"      # 0x192c nop
        "10402de9"      # 0x1930 X: push {r4, lr} (ARM; as Thumb, ands and on)
        "2a00a0e3"      # 0x1934 mov r0, #42
        "1080bde8"      # 0x1938 pop {r4, pc}
        "00f020e3"      # 0x193c nop
        "0028" "01d0"   # 0x1940 T: cmp r0, #0; beq 0x1948 (Thumb)
        "fff7f4ff"      # 0x1944 bl X              -- never taken
        "7047" "00bf"   # 0x1948 bx lr; nop
        "00000000")
    blob = bytes(blob)
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("an ARM function a Thumb `bl` names is the walk's Thumb",
          (cm.thumb_at.get(0x1930), 0x1930 in cm.unverified), (True, False))
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "named.bin", Path(tmp) / "named.i32"
        src.write_bytes(blob)
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and is given up to the `blx r4` that names ARM, being a function",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 3 ARM instructions at 0x1930" in out),
              (0, "returned", True))
    # And to a C++ this-adjusting thunk, which is not a frame and pushes
    # nothing: `ldr ip, [pc]; add ip, pc, ip; bx ip`. Read as Thumb by the walk
    # and run that way, one branches into another function's landing pad.
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x58)
    blob[0x900:0x958] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "0000a0e3"      # 0x1904 mov r0, #0
        "0c0000fa"      # 0x1908 blx #0x1940       -> T, which returns at once
        "190ca0e3"      # 0x190c mov r0, #0x1900
        "300080e3"      # 0x1910 orr r0, r0, #0x30  -> 0x1930, even
        "04002de5"      # 0x1914 str r0, [sp, #-4]!
        "04409de4"      # 0x1918 pop {r4}
        "34ff2fe1"      # 0x191c blx r4
        "2a0050e3"      # 0x1920 cmp r0, #42
        "1080bd08"      # 0x1924 popeq {r4, pc}
        "f000f0e7"      # 0x1928 udf
        "00f020e3"      # 0x192c nop
        "04c09fe5"      # 0x1930 X: ldr ip, [pc, #4]   (as Thumb: stmia; b)
        "0cc08fe0"      # 0x1934 add ip, pc, ip
        "1cff2fe1"      # 0x1938 bx ip
        "15000000"      # 0x193c Y|1 - 0x193c
        "0028" "01d0"   # 0x1940 T: cmp r0, #0; beq 0x1948 (Thumb)
        "fff7f4ff"      # 0x1944 bl X              -- never taken
        "7047" "00bf"   # 0x1948 bx lr; nop
        "00bf" "00bf"   # 0x194c nop; nop
        "2a20" "7047"   # 0x1950 Y: movs r0, #42; bx lr (Thumb)
        "00bf" "00bf")  # 0x1954 nop; nop
    blob = bytes(blob)
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("an ARM thunk a Thumb `bl` names is the walk's Thumb",
          (cm.thumb_at.get(0x1930), 0x1930 in cm.unverified), (True, False))
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "thunk.bin", Path(tmp) / "thunk.i32"
        src.write_bytes(blob)
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and is given up to the `blx r4` that names ARM, being a thunk",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 3 ARM instructions at 0x1930" in out),
              (0, "returned", True))
    # But not to a pointer whose bit 0 is all there is to say so: the walk's
    # Thumb `b.w` the shipped libxml2 reaches through an even pointer reads as
    # `mrclt` in ARM, and it is the walk that is right.
    src_interpreter = read_source("core/src/interpreter.cpp")
    at = src_interpreter.index("if (takes_walked && trust == OnDemandTrust::kValue && !returnsHere()) {")
    saves = src_interpreter.index("auto savesLr = [&](const Record* run, size_t count) {")
    check("...and only a run that saves lr first takes the walk's reading on a pointer's word",
          ("entry = in.op == OP_STM && in.rn == kRegSP && (in.imm & (1u << kRegLR));"
           in src_interpreter[saves:at],
           "bool entry = savesLr(got.data(), keep);" in src_interpreter[at:at + 200]),
          (True, True))
    # And the linker's own ARM-to-Thumb veneer, `add ip, pc, #1; bx ip`,
    # whose target is the very next address in the other set. Taken as a
    # straight-line fall-through, the Thumb function behind it ran as the
    # sweep's ARM.
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x30)
    blob[0x900:0x930] = b"\0" * 0x30
    blob[0x900:0x91c] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "010000eb"      # 0x1904 bl 0x1910
        "2a0050e3"      # 0x1908 cmp r0, #42
        "1080bd08"      # 0x190c popeq {r4, pc}
        "01c08fe2"      # 0x1910 add ip, pc, #1   -> 0x1919
        "1cff2fe1"      # 0x1914 bx ip
        "2a207047")     # 0x1918 movs r0, #42; bx lr (Thumb, the sweep's ARM)
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "veneer.bin", Path(tmp) / "veneer.i32"
        src.write_bytes(bytes(blob))
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("a `bx` to the next address in the other set is a branch, not a fall-through",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 2 Thumb instructions at 0x1918" in out),
              (0, "returned", True))
    # And a leaf the walk read in the other set, reached through a pointer:
    # it saves no lr, so it is no function entry by that test -- but the
    # walk's reading of its bytes reaches an undefined instruction where this
    # reading reaches its return. An s3e_code `bx ip` to a Thumb `push {r4}` ...
    # `pop {r4}; bx lr`, whose last word is undefined as ARM. A never-taken
    # `bne` makes the walk read it as ARM.
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x30)
    blob[0x900:0x930] = b"\0" * 0x30
    blob[0x900:0x928] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "000050e1"      # 0x1904 cmp r0, r0
        "0400001a"      # 0x1908 bne 0x1920 (never taken; the walk follows it as ARM)
        "000000eb"      # 0x190c bl 0x1914
        "1080bde8"      # 0x1910 pop {r4, pc}
        "00c09fe5"      # 0x1914 ldr ip, [pc]  -> 0x1921
        "1cff2fe1"      # 0x1918 bx ip
        "21190000"      # 0x191c .word 0x1921
        "10b42a20"      # 0x1920 push {r4}; movs r0, #42 (Thumb)
        "10bc7047")     # 0x1924 pop {r4}; bx lr -- undefined as ARM
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "leaf.bin", Path(tmp) / "leaf.i32"
        src.write_bytes(bytes(blob))
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("a leaf the walk read as undefined in the other set is lowered as the pointer says",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 4 Thumb instructions at 0x1920" in out),
              (0, "returned", True))
    # The same where the walk's reading of the leaf itself decodes and only its
    # straight line on runs into the undefined word: a getter reached through
    # libgcc's `_call_via_r2`. `movs r0, #42; bx lr` is a `strmi` as ARM; the
    # `pop {r4}; bx lr` after it is not anything.
    blob[0x920:0x928] = bytes.fromhex(
        "2a207047"      # 0x1920 movs r0, #42; bx lr (Thumb) -- strmi as ARM
        "10bc7047")     # 0x1924 pop {r4}; bx lr -- undefined as ARM
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "leaf2.bin", Path(tmp) / "leaf2.i32"
        src.write_bytes(bytes(blob))
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and one whose walk only runs into the undefined word past its return",
              (built.returncode, m.group(1) if m else out[-400:],
               "lowered 2 Thumb instructions at 0x1920" in out),
              (0, "returned", True))
    # And the instruction the guest is at, where the walk has a record starting
    # in its middle. H's `ldr r1, [pc, #16]` is the walk's own misreading in
    # miniature: it names two words of T as a literal, so the walk takes the
    # word after them -- the second half of T's `bl` -- for the pool's exit and
    # reads on from there. T is reached through a pointer, so its run is lowered
    # on arrival, stops in front of that `bl`, and the guest falls through to
    # it: the run from there starts on the `bl` itself, whole.
    def middle(t_code: str, h_ldr: str) -> bytes:
        code = bytes.fromhex(
            "10402de9"      # 0x1900 push {r4, lr}
            "090000fa"      # 0x1904 blx #0x1930 -> H (Thumb; the walk follows it)
            "190ca0e3"      # 0x1908 mov r0, #0x1900
            "410080e3"      # 0x190c orr r0, r0, #0x41 -> 0x1941
            "04002de5"      # 0x1910 str r0, [sp, #-4]!
            "04409de4"      # 0x1914 pop {r4}        -- through memory, past the walk
            "34ff2fe1"      # 0x1918 blx r4          -> T, Thumb by the pointer's bit 0
            "2a0050e3"      # 0x191c cmp r0, #42
            "1080bd08"      # 0x1920 popeq {r4, pc}
            "f000f0e7"      # 0x1924 udf
            "00f020e3"      # 0x1928 nop
            "00f020e3"      # 0x192c nop
            + h_ldr +       # 0x1930 H: ldr r1, [pc, #k] -- a "literal" in T's code
            "7047"          # 0x1932 bx lr
            "00bf" "00bf"   # 0x1934 nop; nop
            "00f020e3"      # 0x1938 nop
            "00f020e3"      # 0x193c nop
            + t_code)       # 0x1940 T
        blob = bytearray(_s3e_code_macho(mod_init=0x1900))
        struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, len(code))
        blob[0x900:0x900 + len(code)] = code
        return bytes(blob)

    def arrive(name: str, blob: bytes, env: dict | None = None) -> tuple:
        with tempfile.TemporaryDirectory() as tmp:
            src, img = Path(tmp) / f"{name}.bin", Path(tmp) / f"{name}.i32"
            src.write_bytes(blob)
            built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                                   capture_output=True, text=True)
            ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                                 capture_output=True, text=True,
                                 env={**os.environ, **(env or {})})
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        return built.returncode, m.group(1) if m else out[-400:], out

    fall = (
        "10b5"          # 0x1940 T: push {r4, lr}
        "0020"          # 0x1942 movs r0, #0
        "0121"          # 0x1944 movs r1, #1     (H's "literal" is 0x1944..0x1947)
        "00f003f8"      # 0x1946 bl 0x1950       -- its second half is the "exit"
        "10bd"          # 0x194a pop {r4, pc}
        "7047"          # 0x194c bx lr           (ends the walk's misreading)
        "00bf"          # 0x194e nop
        "2a20" "7047")  # 0x1950 L: movs r0, #42; bx lr
    blob = middle(fall, "0449")          # ldr r1, [pc, #16] -> 0x1944
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the walk reads the second half of a `bl` as the exit of a pool that is not one",
          (cm.thumb_at.get(0x1948), 0x1948 in cm.unverified, 0x1946 in cm.thumb_at,
           0x1940 in cm.unverified),
          (True, False, False, True))
    built, said, out = arrive("fall-in", blob)
    check("...and a guest that falls through to that `bl` runs it whole",
          (built, said, "lowered 3 Thumb instructions at 0x1940" in out,
           bool(re.search(r"lowered \d+ Thumb instructions at 0x1946", out))),
          (0, "returned", True, True))
    built, said, out = arrive("fall-in-off", blob, {"IOS32_ARRIVAL_WHOLE": "0"})
    check("...which IOS32_ARRIVAL_WHOLE=0 refuses again, leaving no instruction there",
          (built, "no IR at pc" in out, "returned" in said), (0, True, False))
    # The same `bl` as the address a call returns to: `blx r2` to a leaf, whose
    # `bx lr` arrives on the `bl` with nothing lowered there yet.
    ret = (
        "10b5"          # 0x1940 T: push {r4, lr}
        "03a2"          # 0x1942 adr r2, L (0x1950)
        "0132"          # 0x1944 adds r2, #1
        "0020"          # 0x1946 movs r0, #0
        "9047"          # 0x1948 blx r2          (H's "literal" is 0x1948..0x194b)
        "00f001f8"      # 0x194a bl L            -- its second half is the "exit"
        "10bd"          # 0x194e pop {r4, pc}
        "2a20" "7047")  # 0x1950 L: movs r0, #42; bx lr
    blob = middle(ret, "0549")           # ldr r1, [pc, #20] -> 0x1948
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    built, said, out = arrive("return-in", blob)
    check("...and so does one that returns to it",
          (cm.thumb_at.get(0x194c), 0x194c in cm.unverified, built, said,
           bool(re.search(r"lowered \d+ Thumb instructions at 0x194a", out))),
          (True, False, 0, "returned", True))
    # The control: with H's load inside its own function the pool's exit is in
    # front of T, the walk reads T in step from its first instruction, and
    # nothing is left to lower.
    blob = middle(fall, "0049")          # ldr r1, [pc, #0] -> 0x1934
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    built, said, out = arrive("fall-in-control", blob)
    check("...where a `bl` the walk read in step is run as the image has it",
          (cm.thumb_at.get(0x1946), 0x1946 in cm.unverified, built, said,
           re.findall(r"lowered (\d+) Thumb instructions at (0x19\w+)", out)),
          (True, False, 0, "returned", []))
    # And a four-byte stub section that is not stubs -- the last page of a crypt
    # range a cracker left encrypted -- answers each stub from the lazy pointer
    # at its index.
    interpreter_src = read_source("core/src/interpreter.cpp")
    stubs = interpreter_src[interpreter_src.index("void Interpreter::addStubs("):]
    stubs = stubs[:stubs.index("uint32_t Interpreter::stubInstructionsAt(")]
    check("undecrypted four-byte stubs are answered from the lazy pointers by position",
          ('img.findSection("__DATA", "__la_symbol_ptr")' in stubs,
           'img.findSection("__DATA", "__lazy_symbol")' in stubs,
           "lazy->size / 4 == ptrs.size()" in stubs), (True, True, True))
    # And a fall-through never changes the set, so a neighbour in the other one
    # is the sweep's guess and is left to the cold fetch: walked Thumb that runs
    # on into the sweep's ARM faults.
    check_rs = read_source("rust/crates/ios32-image/src/check.rs")
    check("...and a record is never linear into a neighbour of the other set",
          ("            && !was.interworks()\n" in check_rs,
           "            && here.flags.thumb() == was.flags.thumb()\n" in check_rs,
           "ios32_image_linear_next(data_ + hdr_->off_code, hdr_->n_code, data_ + hdr_->off_pcmap,"
           in read_source("core/src/image.cpp")), (True, True, True))
    # And the walk no longer makes such a word for a pool's exit: the word past
    # an ARM function's constant pool is code in the pool's mode only if it
    # decodes in it. Here it is a Thumb function, left for whatever names it.
    blob = _s3e_code_macho_with(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "04009fe5"      # 0x1904 ldr r0, [pc, #4]  -> 0x1910
        "000090e5"      # 0x1908 ldr r0, [r0]
        "1080bde8"      # 0x190c pop {r4, pc}
        "00200000"      # 0x1910 .word 0x2000
        "10b50446"      # 0x1914 push {r4, lr}; mov r4, r0 (Thumb; no ARM instruction)
        "2a2010bd"))    # 0x1918 movs r0, #42; pop {r4, pc}
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the word past an ARM pool that is no ARM instruction is not the pool's code",
          (cm.thumb_at.get(0x1914) is False, 0x1914 in cm.undefined), (False, False))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "pool-exit.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))


def _s3e_code_of(code: bytes) -> bytes:
    """_s3e_code_macho with `code` as the whole of s3e_code, entered at its
    first word by the initialiser m32run runs."""
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, len(code))
    blob[0x900:0x900 + len(code)] = code
    return bytes(blob)


def _arrival(name: str, blob: bytes) -> tuple:
    """`blob` built and run: the builder's exit code, what the initialiser at
    0x1900 came to, and everything said."""
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / f"{name}.bin", Path(tmp) / f"{name}.i32"
        src.write_bytes(blob)
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
    out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
    m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
    return built.returncode, m.group(1) if m else out[-400:], out


@tier("mac")
def check_a_thumb_load_of_the_pc_is_an_arrival() -> None:
    """A Thumb `ldr pc` that loads the next address, with bit 0 clear, arrives there in ARM.

    A word loaded into pc names its instruction set by bit 0 in Thumb as in
    ARM, and execute() has always taken the set from it. What follows a
    record on its straight line is another matter: a bit a record, worked out
    as the image is opened, says the record after it is the instruction after
    it, and it is not set after a record that can change the set. The rule
    that says which can (`recordInterworks`, and `Record::interworks` in the
    Rust) asked a Thumb load of pc what it asks a Thumb `mov pc`, which stays
    in Thumb. So where such a load came to exactly the next address, the loop
    stepped to the record there -- a Thumb record, the walk's reading of
    those bytes -- and ran it as Thumb, whatever bit 0 had said.

    Here T is Thumb and ends in `ldr.w pc, [pc, #12]`, the word it loads is
    the address after it, even, and what is there is an ARM function. A `bne`
    that is never taken makes the walk read those bytes as Thumb, so the
    image has Thumb records there, the first of them the record after the
    load. Run as Thumb they are `ands r0, r2; push.w {r1, r3, r5}` and worse.
    Arrived at, they are ARM by the pointer, a function by its `push {r4,
    lr}`, and lowered where they stand.
    """
    print("\na Thumb load of the pc is an arrival, not a step")
    from tools.m32 import ir as IR  # noqa: PLC0415
    from tools.m32 import image as m32image  # noqa: PLC0415
    blob = _s3e_code_of(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "050000fa"      # 0x1904 blx 0x1920 -> T (Thumb)
        "2a0050e3"      # 0x1908 cmp r0, #42
        "1080bd08"      # 0x190c popeq {r4, pc}
        "f000f0e7"      # 0x1910 udf
        "00f020e3"      # 0x1914 nop
        "00f020e3"      # 0x1918 nop
        "00f020e3"      # 0x191c nop
        "8042"          # 0x1920 T: cmp r0, r0
        "01d1"          # 0x1922 bne 0x1928 (never taken; the walk follows it as Thumb)
        "dff80cf0"      # 0x1924 ldr.w pc, [pc, #12] -> the word at 0x1934
        "10402de9"      # 0x1928 A: push {r4, lr} (ARM)
        "2a00a0e3"      # 0x192c mov r0, #42
        "1080bde8"      # 0x1930 pop {r4, pc}
        "28190000"))    # 0x1934 .word 0x1928: A, with bit 0 clear
    img, _stats = m32image.build(MachO(blob))
    n_code, off_code, pcmap_base, n_pcmap, off_pcmap = struct.unpack_from("<5I", img, 8 + 17 * 4)
    recs = {}
    for slot in range(n_pcmap):
        idx = struct.unpack_from("<I", img, off_pcmap + slot * 4)[0]
        if idx < n_code:
            op, _cond, flags, rd = struct.unpack_from("<HBBB", img, off_code + idx * IR.RECORD_SIZE)
            recs[pcmap_base + slot * 2] = (idx, IR.OP_NAMES[op], bool(flags & IR.IF_THUMB), rd)
    load, after = recs.get(0x1924), recs.get(0x1928)
    check("the image has the load as Thumb and the walk's Thumb reading as the record after it",
          (load and load[1:], after and (after[0] - load[0], after[2])),
          (("LDR", True, 15), (1, True)))
    built, said, out = _arrival("thumb-ldr-pc", blob)
    check("the load is an arrival in ARM, where the function is lowered and returns 42",
          (built, said, "lowered 3 ARM instructions at 0x1928" in out),
          (0, "returned", True))
    ir_h = read_source("core/include/ios32/ir.h")
    check("a load of pc is asked by itself in the C++, in either set, and in the Rust",
          ("        case OP_LDR:\n            return in.rd == kRegPC;\n" in ir_h,
           "            Op::Ldr => self.rd == REG_PC,\n" in read_source("rust/crates/ios32-ir/src/record.rs")),
          (True, True))


@tier("mac")
def check_a_return_is_no_entry() -> None:
    """The return of a call is taken in the caller's set, whatever the walk read there.

    An arrival through a pointer, where the walk has records of the other set,
    is taken in the pointer's set only if the code there starts the way a
    function does. A callee's `bx lr` is such an arrival, and what follows a
    call never starts like a function. A Marmalade game's ARM `blx` to a Thumb
    function came back to the walk's Thumb reading of the `ldr` after it.
    """
    print("\na return is no entry")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415

    def image(before: str) -> bytes:
        return _s3e_code_of(bytes.fromhex(
            "10402de9"      # 0x1900 push {r4, lr}
            "050000fa"      # 0x1904 blx #0x1920 -> H (Thumb; the walk follows it)
            "190ca0e3"      # 0x1908 mov r0, #0x1900
            "400080e3"      # 0x190c orr r0, r0, #0x40 -> 0x1940, even
            "04002de5"      # 0x1910 str r0, [sp, #-4]!
            "04409de4"      # 0x1914 pop {r4}        -- through memory, past the walk
            "34ff2fe1"      # 0x1918 blx r4          -> F, ARM by the pointer's bit 0
            "1080bde8"      # 0x191c pop {r4, pc}
            "0949"          # 0x1920 H: ldr r1, [pc, #36] -> 0x1948, the call in F
            "7047"          # 0x1922 bx lr
            "0120"          # 0x1924 K: movs r0, #1
            "7047"          # 0x1926 bx lr
            + "00f020e3" * 6 +
            "10402de9"      # 0x1940 F: push {r4, lr}
            "00e08fe2"      # 0x1944 add lr, pc, #0 -> 0x194c, for the control below
            + before +      # 0x1948 the word H loads; its exit is 0x194c, as Thumb
            "010050e3"      # 0x194c cmp r0, #1      -- as Thumb, `movs r1, r0; b`
            "2a00a003"      # 0x1950 moveq r0, #42
            "1080bd08"      # 0x1954 popeq {r4, pc}
            "f000f0e7"      # 0x1958 udf
            "00f020e3"))    # 0x195c nop

    blob = image("f5fffffa")    # 0x1948 blx #0x1924 -> K
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the walk reads the instruction after an ARM call as Thumb",
          (cm.thumb_at.get(0x1948), cm.thumb_at.get(0x194c), 0x194c in cm.unverified,
           cm.full(0x194c).mnemonic), (False, True, False, "movs"))
    built, said, out = _arrival("return", blob)
    # Before: "no IR at pc", behind the Thumb reading's `b`.
    check("...and the callee's `bx lr` goes on in ARM",
          (built, said, "ARM instructions at 0x194c" in out), (0, "returned", True))
    # The control: the same arrival with no call in front of it is an entry
    # that does not read as one, and is left to the walk.
    built, said, out = _arrival("no-return", image("1eff2fe1"))    # bx lr
    check("...where an arrival with no call in front of it is still asked for a function",
          (built, "ARM instructions at 0x194c" in out), (0, False))


# The C++ runtime's functions a guest of _LANDING_PAD throws and catches with.
_CXX_RUNTIME_STUB = """--- !tapi-tbd
tbd-version:     4
targets:         [ armv7-ios ]
install-name:    '/usr/lib/libstdc++.6.dylib'
exports:
  - targets:         [ armv7-ios ]
    symbols:         [ __Unwind_SjLj_Register, __Unwind_SjLj_Unregister, ___cxa_allocate_exception,
                       ___cxa_begin_catch, ___cxa_end_catch, ___cxa_throw, ___gxx_personality_sj0, __ZTIi ]
...
"""

# _throws makes an SjLj frame as clang's prologue does, throws an int of 77 and
# answers what its landing pad caught. The pad is Thumb, the only word that
# names it is the frame's jump buffer, and it lies behind an ARM function whose
# last instruction is ARM_END.
_LANDING_PAD = """
    .globl _start
_start:
    push {r4, lr}
    blx _throws
    pop {r4, pc}
_arm:
    push {r4, lr}
    movs r0, #0
    ARM_END

    .code 16
    .align 2
L_landing:
    mov r4, sp
    mov r0, r4
    blx __Unwind_SjLj_Unregister
    ldr r0, [r4, #8]
    blx ___cxa_begin_catch
    ldr r5, [r0]
    blx ___cxa_end_catch
    mov r0, r5
    add sp, #64
    pop {r4, r5, r6, r7, pc}
    .align 2
    .code 32
_arm_too:
    push {r4, lr}
    bl _arm
    pop {r4, pc}

    .code 16
    .thumb_func _throws
    .align 2
_throws:
    push {r4, r5, r6, r7, lr}
    add r7, sp, #12
    sub sp, #64
    mov r4, sp
    movs r0, #1
    str r0, [r4, #4]            @ the call site
    ldr r1, L_person
L_p:
    add r1, pc
    ldr r1, [r1]
    str r1, [r4, #24]           @ the personality routine
    ldr r1, L_table
L_t:
    add r1, pc
    str r1, [r4, #28]           @ the language-specific data
    str r7, [r4, #32]           @ the jump buffer: r7, the landing pad, sp
    ldr r1, L_back
L_b:
    add r1, pc
    adds r1, #1
    str r1, [r4, #36]
    str r4, [r4, #40]
    mov r0, r4
    blx __Unwind_SjLj_Register
    movs r0, #4
    blx ___cxa_allocate_exception
    movs r1, #77
    str r1, [r0]
    ldr r1, L_type
L_y:
    add r1, pc
    ldr r1, [r1]
    movs r2, #0
    blx ___cxa_throw
    udf #1
    .align 2
L_person:
    .long L_personality - (L_p + 4)
L_table:
    .long L_lsda - (L_t + 4)
L_back:
    .long L_landing - (L_b + 4)
L_type:
    .long L_int - (L_y + 4)

    .section __TEXT,__gcc_except_tab
    .align 2
L_lsda:
    .byte 0xff, 0x00, 13, 0x03, 2, 0, 1, 1, 0, 0, 0, 0
    .long 0

    .section __DATA,__nl_symbol_ptr,non_lazy_symbol_pointers
    .align 2
L_personality:
    .indirect_symbol ___gxx_personality_sj0
    .long 0
L_int:
    .indirect_symbol __ZTIi
    .long 0
"""


@tier("mac")
def check_a_landing_pad_is_in_the_frames_set() -> None:
    """A thrown exception lands in the instruction set the frame's jump buffer names.

    No branch leads to the landing-pad dispatch of an SjLj frame: the prologue
    stores its address, bit 0 set for Thumb, and the unwinder jumps there. The
    raise took the bit off and left the set to the image's map, which has read
    the bytes as whatever lies in front of them: the sweep's guess, or the ARM
    an ARM function's walk ran on into. A game's own exception, caught two
    frames up, came to a pad read as ARM and went on from it to nowhere.

    So here a pad behind an ARM function that returns, which the sweep reads
    as ARM, and one behind an ARM function that returns on a condition, which
    the walk does."""
    print("\na landing pad is in the set its frame names")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    for title, end, guessed in (("the sweep's guess", "pop {r4, pc}", True), ("the walk's ARM", "popne {r4, pc}", False)):
        with tempfile.TemporaryDirectory() as tmp:
            image = asm_image(Path(tmp), _LANDING_PAD.replace("ARM_END", end), _CXX_RUNTIME_STUB)
            macho = MachO((Path(tmp) / "a.dylib").read_bytes())
            cm = CodeMap(Disassembler(macho))
            cm.sweep_unreached()
            names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
            at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . (\w+)$", names, re.M)}
            pad = at["_arm"] + 12
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", hex(at["_start"])],
                               capture_output=True, text=True, env={**os.environ, "IOS32_UNWINDWATCH": "1"}, timeout=120)
        out = r.stdout + r.stderr
        check(f"the image's map has the pad as ARM, {title}",
              (cm.thumb_at.get(pad), pad in cm.unverified,
               f"resume {pad | 1:#x} (the map has ARM{', a guess' if guessed else ''} there)" in out),
              (False, guessed, True))
        check("...and the exception is caught there, in Thumb",
              (r.returncode, re.findall(rf"^  call {at['_start']:#x}  (.*)$", out, re.M)), (0, ["returned guest memory 0x4d"]))
    unwind = read_source("core/src/bridge/libc_bridge.mm")
    check("...as is one that waited for its frame's stack, and a longjmp",
          (unwind.count("interpreter.enterWhereAFrameSaid(landing);"),
           unwind.count("interpreter.enterWhereAFrameSaid(cpu.lr());")), (2, 1))


@tier("mac")
def check_a_frame_without_a_push_is_an_entry() -> None:
    """An ARM function that makes its frame with `sub sp` and stores lr into it
    is taken as one where the walk read it as Thumb.

    A call through an even pointer arrives in ARM, and where the walk has
    Thumb records there the ARM reading is taken only if it starts the way a
    function does. That was a push of lr, a thunk, or a leaf. Code compiled
    ahead of time from ActionScript begins `sub sp, sp, #20; str lr, [sp,
    #16]`, and one such method the walk had read as Thumb ran as Thumb.
    """
    print("\na frame without a push is an entry")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415

    def image(f_code: str) -> bytes:
        return _s3e_code_of(bytes.fromhex(
            "10402de9"      # 0x1900 push {r4, lr}
            "090000fa"      # 0x1904 blx #0x1930 -> H (Thumb; the walk follows it)
            "190ca0e3"      # 0x1908 mov r0, #0x1900
            "400080e3"      # 0x190c orr r0, r0, #0x40 -> 0x1940, even
            "04002de5"      # 0x1910 str r0, [sp, #-4]!
            "04409de4"      # 0x1914 pop {r4}        -- through memory, past the walk
            "34ff2fe1"      # 0x1918 blx r4          -> F, ARM by the pointer's bit 0
            "2a0050e3"      # 0x191c cmp r0, #42
            "1080bd08"      # 0x1920 popeq {r4, pc}
            "f000f0e7"      # 0x1924 udf
            "00f020e3"      # 0x1928 nop
            "00f020e3"      # 0x192c nop
            "0249"          # 0x1930 H: ldr r1, [pc, #8] -> 0x193c, the word before F
            "7047"          # 0x1932 bx lr
            "00bf" "00bf"   # 0x1934 nop; nop
            "00f020e3"      # 0x1938 nop
            "00000000"      # 0x193c .word 0 -- H's literal; its exit is F, as Thumb
            + f_code))      # 0x1940 F

    frame = (
        "14d04de2"      # 0x1940 F: sub sp, sp, #20  -- as Thumb, `beq; b`
        "10e08de5"      # 0x1944 str lr, [sp, #16]
        "2a00a0e3"      # 0x1948 mov r0, #42
        "10e09de5"      # 0x194c ldr lr, [sp, #16]
        "14d08de2"      # 0x1950 add sp, sp, #20
        "1eff2fe1")     # 0x1954 bx lr
    blob = image(frame)
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the walk reads a function behind a Thumb pool as Thumb, and it decodes",
          (cm.thumb_at.get(0x1940), 0x1940 in cm.unverified, cm.full(0x1940).mnemonic),
          (True, False, "beq"))
    built, said, out = _arrival("frame", blob)
    check("...and a call through an even pointer runs its `sub sp; str lr` frame as ARM",
          (built, said, "lowered 6 ARM instructions at 0x1940" in out),
          (0, "returned", True))
    # The control: the same function with lr kept in a register is no frame
    # and no leaf the walk's reading breaks on, and stays as the walk has it.
    kept = (
        "14d04de2"      # 0x1940 sub sp, sp, #20
        "0ec0a0e1"      # 0x1944 mov ip, lr
        "2a00a0e3"      # 0x1948 mov r0, #42
        "14d08de2"      # 0x194c add sp, sp, #20
        "1cff2fe1"      # 0x1950 bx ip
        "00f020e3")     # 0x1954 nop
    built, said, out = _arrival("no-frame", image(kept))
    check("...where one that stores no lr is left to the walk's reading",
          (built, "lowered" in out and "ARM instructions at 0x1940" in out,
           said == "returned"),
          (0, False, False))
    check("...and the log says which arrival was refused, with the words it is about",
          "ios32: a pointer names ARM at 0x1940, where the image has Thumb; the ARM there "
          "does not read as a function, and the image's record runs: "
          "e24dd014 e1a0c00e e3a0002a e28dd014 e12fff1c" in out, True)
    # And a leaf that returns by the word for `bx lr`, which no Thumb code reads
    # as: its Thumb reading, `movs r2, r5; b` ahead, breaks on nothing.
    leaf = (
        "2a00a0e3"      # 0x1940 mov r0, #42
        "1eff2fe1"      # 0x1944 bx lr
        "80402de9"      # 0x1948 push {r7, lr}  -- the next function
        "8080bde8")     # 0x194c pop {r7, pc}
    built, said, out = _arrival("leaf", image(leaf))
    check("...while a leaf that ends in ARM's `bx lr` is entered as ARM, whatever Thumb makes of it",
          (built, said, "lowered 2 ARM instructions at 0x1940" in out),
          (0, "returned", True))
    # And one that sets an argument and branches on into a function that saves
    # lr. The words after the `b` are what the walk's Thumb reading goes on in.
    def forwarder(target: str) -> bytes:
        return image(
            "2a00a0e3"      # 0x1940 mov r0, #42
            "010000ea"      # 0x1944 b 0x1950
            "00f020e3"      # 0x1948 nop
            "00f020e3"      # 0x194c nop
            + target +      # 0x1950
            "8080bde8")     # 0x1954 pop {r7, pc}
    built, said, out = _arrival("forwarder", forwarder("80402de9"))    # push {r7, lr}
    check("...and one that goes on into a function that saves lr, by an ARM `b`",
          (built, said, "lowered 2 ARM instructions at 0x1940" in out),
          (0, "returned", True))
    built, said, out = _arrival("no-forwarder", forwarder("80002de9"))    # push {r7}
    check("...where a `b` to what saves none is left to the walk's reading",
          (built, "lowered 2 ARM instructions at 0x1940" in out), (0, False))
    src = read_source("core/src/interpreter.cpp")
    check("...and the store counts only behind the `sub sp`, in ARM, unconditional",
          ("entry |= frame && in.op == OP_STR && in.rd == kRegLR && in.rn == kRegSP &&" in src,
           "frame |= in.op == OP_SUB && in.rd == kRegSP && in.rn == kRegSP &&" in src,
           "if (!thumb && (in.cond & kCondMask) == COND_AL) {" in src), (True, True, True))


@tier("mac")
def check_what_an_adr_names_is_no_pool_exit() -> None:
    """The word behind a literal pool that the function's own `adr` names is data.

    The word past a pool's last constant is taken for code in the pool's
    mode. ARM's compiler puts a function's strings there, and the function
    reaches them with `adr`: read as Thumb they branch anywhere, and one such
    branch landed on the word after a `bl` in an ARM function nothing else
    had named. The callee's `pop {..., pc}` came back to a walked Thumb
    record, which the arrival kept because the ARM there is no function's
    start.
    """
    print("\nwhat an adr names is no pool exit")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    blob = _s3e_code_of(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "050000fa"      # 0x1904 blx #0x1920 -> T (Thumb; the walk follows it)
        "190ca0e3"      # 0x1908 mov r0, #0x1900
        "400080e3"      # 0x190c orr r0, r0, #0x40 -> 0x1940
        "04002de5"      # 0x1910 str r0, [sp, #-4]!
        "04409de4"      # 0x1914 pop {r4}        -- through memory, past the walk
        "34ff2fe1"      # 0x1918 blx r4          -> G, which nothing else names
        "0f0000ea"      # 0x191c b 0x1960
        "10b5"          # 0x1920 T: push {r4, lr}
        "03a1"          # 0x1922 adr r1, 0x1930  -- the data behind the pool
        "0148"          # 0x1924 ldr r0, [pc, #4] -> 0x192c
        "10bd"          # 0x1926 pop {r4, pc}
        "00bf" "00bf"   # 0x1928 nop; nop
        "78563412"      # 0x192c .word 0x12345678 -- the pool
        "0ae0" "0000"   # 0x1930 data; as Thumb, `b 0x1948`
        "00000000" "00000000" "00000000"
        "10402de9"      # 0x1940 G: push {r4, lr}
        "010000eb"      # 0x1944 bl 0x1950
        "010080e2"      # 0x1948 add r0, r0, #1  -- as Thumb, `movs r1, r0; b`
        "1080bde8"      # 0x194c pop {r4, pc}
        "10402de9"      # 0x1950 L: push {r4, lr}
        "2900a0e3"      # 0x1954 mov r0, #41
        "1080bde8"      # 0x1958 pop {r4, pc}    -- back to 0x1948, by value
        "00f020e3"      # 0x195c nop
        "2a0050e3"      # 0x1960 cmp r0, #42
        "1080bd08"      # 0x1964 popeq {r4, pc}
        "f000f0e7"))    # 0x1968 udf
    cm = CodeMap(Disassembler(MachO(blob)))
    check("the walk knows what the function's `adr` names, and its pool",
          (sorted(cm.adr_named), sorted(cm.literal_words)), ([0x1930], [0x192c]))
    cm.sweep_unreached()
    check("...and does not walk it as the pool's exit, nor on to where it would branch",
          (0x1930 in cm.unverified, cm.thumb_at.get(0x1930),
           cm.thumb_at.get(0x1948), 0x1948 in cm.unverified),
          (True, False, False, True))
    built, said, out = _arrival("adr-named", blob)
    check("...so a call that returns behind a `bl` there runs the ARM the sweep read",
          (built, said, "no IR at pc" in out), (0, "returned", False))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "adr-named.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))
    # The control: with no `adr` the word behind the pool is the pool's exit
    # as before.
    plain = bytearray(blob)
    plain[0x922:0x924] = bytes.fromhex("00bf")      # nop
    cm = CodeMap(Disassembler(MachO(bytes(plain))))
    cm.sweep_unreached()
    check("a word behind a pool that nothing takes the address of is still its exit",
          (sorted(cm.adr_named), cm.thumb_at.get(0x1930), 0x1930 in cm.unverified,
           cm.thumb_at.get(0x1948)),
          ([], True, False, True))
    # The encodings, each read off its bytes: ARM's add and sub from pc, and
    # Thumb's narrow and wide forms. Into lr it is a return address, which is
    # code, and is not recorded.
    def named(code: str, thumb: bool) -> list[int]:
        raw = bytes.fromhex(code)
        b = bytearray(_s3e_code_macho_with(b""))
        if thumb:
            b[0x900:0x908] = bytes.fromhex("10402de9" "010000fa")   # push; blx 0x1910
            b[0x90c:0x910] = bytes.fromhex("1080bde8")              # pop {r4, pc}
            b[0x910:0x910 + len(raw)] = raw
            b[0x910 + len(raw):0x912 + len(raw)] = bytes.fromhex("7047")
        else:
            b[0x900:0x904] = bytes.fromhex("10402de9")
            b[0x904:0x908] = raw
            b[0x908:0x90c] = bytes.fromhex("1080bde8")
        return sorted(CodeMap(Disassembler(MachO(bytes(b)))).adr_named)

    check("add and sub from pc in ARM, adr and adr.w and its backward form in Thumb",
          (named("08008fe2", False),    # add r0, pc, #8    at 0x1904 -> 0x1914
           named("04104fe2", False),    # sub r1, pc, #4    at 0x1904 -> 0x1908
           named("02a1", True),         # adr r1, #8        at 0x1910 -> 0x191c
           named("0ff20803", True),     # adr.w r3, #8      at 0x1910 -> 0x191c
           named("aff20403", True)),    # subw r3, pc, #4   at 0x1910 -> 0x1910
          ([0x1914], [0x1908], [0x191c], [0x191c], [0x1910]))
    check("...and never one into lr, nor a plain add",
          (named("04e08fe2", False),    # add lr, pc, #4
           named("080080e2", False)),   # add r0, r0, #8
          ([], []))
    walk = read_source("rust/crates/ios32-lower/src/map/walk.rs")
    rexits = walk[walk.index("    fn pool_exits(&mut self) {"):]
    check("...and the Rust reads the same encodings and skips the same exits",
          ("            if self.adr_named.test(end) {\n                continue;\n            }" in rexits,
           "if word >> 28 == 0xF || (form != 0x028F_0000 && form != 0x024F_0000) {" in walk,
           "if (form != 0xF20F && form != 0xF2AF) || hw2 & 0x8000 != 0 {" in walk,
           "        if rd >= 14 {\n            return;\n        }" in walk), (True, True, True, True))


@tier("local")
def check_the_fault_stacks_are_reused() -> None:
    """Half a megabyte per host thread, and who gives it back.

    Every host thread that runs guest code arms an alternate signal stack, or
    a stack overflow on it runs the handler on the stack that just overflowed
    and the kernel takes the process with nothing said. Those are SIGSTKSZ * 4
    -- 512 KB here -- and they used to be allocated one per thread and never
    freed, on the argument that a signal can arrive after a thread's cleanup
    has begun.

    The argument was right and the conclusion was not, because a host thread
    is not always a long-lived thing. A block dispatched onto a queue of the
    guest's own is handed a host thread of its own, and a guest whose camera
    filter chain dispatches one per frame makes thirty threads a second, each
    taking 512 KB that nothing ever gave back. The launcher reached 4 GB in six
    minutes and died in std::bad_alloc inside GuestHeap::allocLocked -- with
    the guest arena 205 MB of 768 used, which is what made it look like
    anything but this.

    So they are pooled: handed back at the end of hostedThreadMain and given
    to the next thread that asks. Nothing is freed, which is what keeps the
    original argument true -- a late signal still lands in memory this process
    owns -- and the stack is taken out of service with SS_DISABLE before it
    goes on the spare list, so it cannot land in one another thread is using.

    **m32run --faultstacks** makes 64 threads one after another and reports how
    many alternate stacks the process ever allocated. The two arms differ by
    the whole leak and need no threshold: pooled it is one, and with
    IOS32_FAULTSTACK_POOL=0 -- the old behaviour, which has to lose -- it is
    one per thread.
    """
    print("\nalternate signal stacks")
    if not PRIMARY_IMAGE.exists():
        check("the fault-stack probe's app is staged", False, True)
        return

    def run(pooled: bool) -> str:
        env = dict(os.environ)
        if not pooled:
            env["IOS32_FAULTSTACK_POOL"] = "0"
        r = subprocess.run(
            [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--faultstacks"],
            capture_output=True, text=True, env=env,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run --faultstacks failed:\n{r.stdout}\n{r.stderr}")
        return re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    on, off = run(True), run(False)

    ran = re.compile(r"(\d+) threads one after another: (\d+) finished")
    made = re.compile(r"alternate stacks allocated: (\d+) before, (\d+) after "
                      r"\((\d+) new, (\d+) KB\)")
    m = ran.search(on)
    check("every thread of the probe ran and ended", m and m.group(2), m and m.group(1))
    a = made.search(on)
    # One, because the threads run one at a time: each is joined before the
    # next is made, so one stack serves all 64. Two would mean a thread handed
    # its stack back later than the next one asked for it, which is not wrong
    # but is not what this is for; more than that is the leak.
    check("...and one alternate stack served all of them",
          a and int(a.group(3)) <= 2, True)
    # The falsification, and it is the leak itself rather than a proxy for it:
    # the old code allocated one per thread, so this is 64 and 32 MB.
    b = made.search(off)
    n = ran.search(off)
    check("...while unpooled, every one of them took a stack of its own",
          b and b.group(3), n and n.group(2))
    check("...which is the 32 MB that 64 camera frames used to cost",
          b and int(b.group(4)), 64 * 512)


# One Mono ahead-of-time interface thunk, laid out as the compiler emits it.
# The walk searches a table for the interface id in r8: on a hit it loads the
# method address and returns through `pop`, and on running off the end it
# branches to a word ARM leaves permanently undefined, which is where a
# compiler puts a trap. The constant the first load reads sits behind both.
_MONO_IMT_THUNK = (
    0xE92D0007,  # push {r0, r1, r2}
    0xE59F0030,  # ldr  r0, [pc, #0x30]   -- names the constant at +0x3c
    0xE79F0000,  # ldr  r0, [pc, r0]
    0xE5901000,  # ldr  r1, [r0]
    0xE1510008,  # cmp  r1, r8
    0x0A000003,  # beq  +0x28
    0xE3510000,  # cmp  r1, #0
    0x0A000005,  # beq  +0x38             -- the trap
    0xE2800008,  # add  r0, r0, #8
    0xEAFFFFF8,  # b    +0x0c
    0xE5900004,  # ldr  r0, [r0, #4]
    0xE5900000,  # ldr  r0, [r0]
    0xE58D0008,  # str  r0, [sp, #8]
    0xE8BD8003,  # pop  {r0, r1, pc}
    0xE6000010,  # the undefined encoding the miss lands on
    0x00A35C98,  # the constant
)


def walk_page(base: int, page: bytes):
    """The descent run over a bare run of ARM words, as one function.

    Everything these checks are about is a layout the walk has to get through
    on its own, so the input is the words and nothing else: no data-in-code, no
    symbols, one function start at the top. What comes back is the CodeMap.
    """
    from tools.m32 import disassembler as dismod  # noqa: PLC0415
    from tools.m32.macho import Section, Segment  # noqa: PLC0415

    class Page:
        """The least Mach-O the descent reads: one __text run, one start."""

        dice: list = []
        thumb_functions: set = set()
        function_starts = [base]

        def section(self, segname, sectname):
            return Section("__text", "__TEXT", base, len(page), 0, 2, 0, 0, 0)

        def segment(self, name):
            return Segment("__TEXT", base, len(page), 0, len(page), 0, 0, 0)

        def stub_sections(self):
            return []

        def symbol_map(self):
            return {}

        def read(self, addr, size):
            off = addr - base
            if off < 0 or off + size > len(page):
                raise ValueError(hex(addr))
            return page[off:off + size]

    return dismod.CodeMap(dismod.Disassembler(Page()))


@tier("anywhere")
def check_mono_thunks() -> None:
    """A page of these has to come out of the descent whole.

    LC_FUNCTION_STARTS calls the whole page one function, and the guest only
    ever arrives at a thunk through a computed branch, so no thunk names the
    one behind it. Neither does the layout hand the walk anything: a thunk
    either returns through `pop` or traps, so nothing falls out the bottom,
    and the trap is an encoding capstone cannot name, so a walk that treats
    "no decode" as "stop" ends on the first one. That left every thunk but the
    first reachable only by the linear sweep, and the interpreter refuses to
    run swept code: the frame loop stops on an unverified address the moment C#
    makes an interface call.
    """
    print("\nMono AOT interface thunks")
    from tools.m32 import ir as irmod  # noqa: PLC0415

    base = 0x439B90
    thunks = 4
    page = struct.pack(f"<{len(_MONO_IMT_THUNK) * thunks}I",
                       *(_MONO_IMT_THUNK * thunks))
    cm = walk_page(base, page)
    reached = sum(1 for off in range(0, len(page), 4) if base + off in cm.instructions)
    # Everything but each thunk's trailing constant, which is the one word the
    # walk is entitled to call data.
    check("every instruction of a page of thunks is reached",
          reached, len(page) // 4 - thunks)
    check("each thunk after the first is reached",
          [base + i * 0x40 in cm.instructions for i in range(thunks)], [True] * thunks)
    trap = cm.instructions[base + 0x38]
    check("the trap the walk misses on becomes a record, not an exception",
          (irmod.OP_NAMES[irmod.lower(trap, False).op], trap.size),
          ("UNSUPPORTED", 4))


# One Mono ahead-of-time switch, word for word as a staged app has it. The
# dispatch reads the arm's address out of the GOT the Mono runtime fills at
# startup, so on disk the table is a run of zeros and no arm is named by
# anything; each of them ends by branching to the join, so no arm leads to the
# next either. The range check in front is the only thing left that says where
# they stop.
_MONO_SWITCH = (
    0xE1A0500A,  # mov  r5, r10
    0xE24A4001,  # sub  r4, r10, #1
    0xE3540004,  # cmp  r4, #4           -- four arms
    0x2A00000E,  # bhs  join             -- and where an index past them goes
    0xE1A01104,  # lsl  r1, r4, #2
    0xE59F0000,  # ldr  r0, [pc]         -- names the constant at +0x1c
    0xEA000000,  # b    +0x10
    0x00AA31D8,  # the table's offset into a GOT that is zero until Mono runs
    0xE79F0000,  # ldr  r0, [pc, r0]
    0xE0800001,  # add  r0, r0, r1
    0xE5900000,  # ldr  r0, [r0]
    0xE1A0F000,  # mov  pc, r0
    0xE58B6008,  # str  r6, [r11, #8]    -- the arm the fall-through used to find
    0xEA000004,  # b    join
    0xE58B600C,  # str  r6, [r11, #0xc]  -- 0x3c8028, the address that went black
    0xEA000002,  # b    join
    0xE58B6010,  # str  r6, [r11, #0x10]
    0xEA000000,  # b    join
    0xE58B6014,  # str  r6, [r11, #0x14]
    0xE3E06000,  # mvn  r6, #0           -- join
    0xE12FFF1E,  # bx   lr
)


@tier("anywhere")
def check_mono_switch() -> None:
    """Every arm of one has to come out of the descent.

    Reading the dispatch as an instruction control falls out of finds the arm
    behind it and calls the other three data, which is what left the guest's
    frame loop stopped on an unverified 0x3c8028 with its stage black. The
    arms are recoverable all the same, because the range check proves the
    branch is a switch and names the label the arms stop at, and they tile the
    span in between -- constant pools and all.
    """
    print("\nMono AOT switch arms")
    base = 0x3C7FF0
    page = struct.pack(f"<{len(_MONO_SWITCH)}I", *_MONO_SWITCH)
    cm = walk_page(base, page)
    reached = sum(1 for off in range(0, len(page), 4) if base + off in cm.instructions)
    # Everything but the constant, which is the one word of the page that is
    # data and stays data.
    check("every instruction of a switch is reached", reached,
          len(page) // 4 - 1)
    check("the constant the dispatch reads is not decoded",
          base + 0x1C in cm.instructions, False)
    check("each arm is reached, not just the one behind the dispatch",
          [base + off in cm.instructions for off in (0x30, 0x38, 0x40, 0x48)],
          [True] * 4)
    check("the dispatch is read as a table the image does not hold",
          cm.absent_tables, 1)


# The same dispatch, laid out as a JSON tokenizer in the same app has it: the
# compiler put the default at the dispatch's own fall-through and the arms past
# the character comparisons that follow, so the out-of-range label sits in front
# of the arms instead of behind them.
_MONO_SWITCH_DEFAULT_AHEAD = (
    0xE1A00006,  # mov  r0, r6
    0xE2405027,  # sub  r5, r0, #39
    0xE355000A,  # cmp  r5, #10          -- eleven arms
    0x2A000007,  # bhs  default          -- which is the dispatch's fall-through
    0xE1A01105,  # lsl  r1, r5, #2
    0xE59F0000,  # ldr  r0, [pc]         -- names the constant at +0x1c
    0xEA000000,  # b    +0x20
    0x00E44238,  # the table's offset into a GOT that is zero until Mono runs
    0xE79F0000,  # ldr  r0, [pc, r0]
    0xE0800001,  # add  r0, r0, r1
    0xE5900000,  # ldr  r0, [r0]
    0xE1A0F000,  # mov  pc, r0
    0xE3560066,  # cmp  r6, #102         -- the default, at +0x30
    0x0A000005,  # beq  +0x50            -- the one arm anything else names
    0xEA000007,  # b    join
    0xE58A0010,  # str  r0, [r10, #0x10] -- +0x3c, named by the table alone
    0xE3A00001,  # mov  r0, #1
    0xEA000004,  # b    join
    0xE3A00004,  # mov  r0, #4           -- +0x48, and so is this
    0xEA000002,  # b    join
    0xE3A0000C,  # mov  r0, #12          -- +0x50
    0xE58A0010,  # str  r0, [r10, #0x10]
    0xE3A00001,  # mov  r0, #1
    0xE12FFF1E,  # bx   lr               -- join
)


@tier("anywhere")
def check_mono_switch_default_ahead() -> None:
    """Arms the out-of-range label cannot bound.

    Reading that label as the back of the arms works only where the compiler
    put the join behind them. Where the default is the dispatch's own
    fall-through the span between the two is empty, and every arm went to the
    linear sweep instead, which the interpreter refuses to run. All the label
    says there is that the arms are somewhere further into the function, and
    they still tile the gaps nothing else in the walk can reach.
    """
    print("\nMono AOT switch, default at the dispatch")
    base = 0x1B2B0
    page = struct.pack(f"<{len(_MONO_SWITCH_DEFAULT_AHEAD)}I",
                       *_MONO_SWITCH_DEFAULT_AHEAD)
    cm = walk_page(base, page)
    reached = sum(1 for off in range(0, len(page), 4) if base + off in cm.instructions)
    check("every instruction of the switch is reached", reached,
          len(page) // 4 - 1)
    check("the arms only the table names are reached",
          [base + off in cm.instructions for off in (0x3C, 0x48)], [True, True])
    check("the constant the dispatch reads is not decoded",
          base + 0x1C in cm.instructions, False)
    check("the dispatch is read as a table the image does not hold",
          cm.absent_tables, 1)


def _listed_modes_macho() -> bytes:
    """An executable whose LC_FUNCTION_STARTS lists three ARM functions and a
    Thumb one, and whose Thumb one reads, past its end, as a call into the
    middle of an ARM one.

    A at 0x1800 calls L and comes back to 0x1808. L at 0x1810 is a `bx lr`, and
    the entry. T at 0x1820 is Thumb, and branches past its last instruction to
    the constant behind it, which a load later in T names -- the shape of a
    branch to a block the compiler left empty at the end of a function. Read as
    Thumb, that constant is `bl 0x1808`. E at 0x1830 is the one initialiser,
    and calls A. Seeds come off the stack from the top, so T is walked before
    A is.
    """
    from tools.m32 import constants as C  # noqa: PLC0415

    def sect(name, seg, addr, size, off, flags, r1=0):
        return struct.pack("<16s16s9I", name, seg, addr, size, off, 2, 0, 0, flags, r1, 0)

    def segcmd(name, vm, vs, fo, fs, sects, prot):
        body = b"".join(sects)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vm, vs, fo, fs,
                           prot, prot, len(sects), 0) + body

    text = segcmd(b"__TEXT", 0x1000, 0x1000, 0, 0x1000,
                  [sect(b"__text", b"__TEXT", 0x1800, 0x3c, 0x800, 0x80000400)], 5)
    data = segcmd(b"__DATA", 0x2000, 0x1000, 0x1000, 0x1000,
                  [sect(b"__nl_symbol_ptr", b"__DATA", 0x2000, 4, 0x1000, 6, 0),
                   sect(b"__mod_init_func", b"__DATA", 0x2004, 4, 0x1004, 9)], 3)
    symoff, stroff, indoff, startsoff = 0x1100, 0x1110, 0x1120, 0x1130
    symtab = struct.pack("<6I", 2, 24, symoff, 1, stroff, 8)
    dysym = struct.pack("<20I", 0xb, 80, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                        indoff, 1, 0, 0, 0, 0)
    starts = struct.pack("<4I", C.LC_FUNCTION_STARTS, 16, startsoff, 8)
    regs = [0] * 17
    regs[15] = 0x1810
    thread = struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs)
    cmds = text + data + symtab + dysym + starts + thread
    hdr = struct.pack("<7I", 0xfeedface, 12, 6, 2, 6, len(cmds), 0x85)
    out = bytearray(0x2000)
    out[:len(hdr) + len(cmds)] = hdr + cmds
    out[0x800:0x83c] = bytes.fromhex(
        "10402de9"      # 0x1800 A: push {r4, lr}
        "010000eb"      # 0x1804    bl 0x1810
        "2a00a0e3"      # 0x1808    mov r0, #42       -- where L comes back to
        "1080bde8"      # 0x180c    pop {r4, pc}
        "1eff2fe1"      # 0x1810 L: bx lr              -- the entry
        "00f020e3" "00f020e3" "00f020e3"
        "0328"          # 0x1820 T: cmp r0, #3         (Thumb)
        "00d1"          # 0x1822    bne 0x1826
        "02e0"          # 0x1824    b 0x182c           -- past its last instruction
        "0149"          # 0x1826    ldr r1, [pc, #4]   -> 0x182c
        "0800"          # 0x1828    movs r0, r1
        "7047"          # 0x182a    bx lr
        "fff7ecff"      # 0x182c    .word, as Thumb `bl 0x1808`
        "10402de9"      # 0x1830 E: push {r4, lr}      -- the initialiser
        "f1ffffeb"      # 0x1834    bl 0x1800
        "1080bde8")     # 0x1838    pop {r4, pc}
    struct.pack_into("<2I", out, 0x1000, 0x1810, 0x1830)
    struct.pack_into("<IBBhI", out, symoff, 1, 1, 0, 0, 0)
    out[stroff:stroff + 8] = b"\0_f\0\0\0\0\0"
    struct.pack_into("<I", out, indoff, C.INDIRECT_SYMBOL_LOCAL)
    # ULEB128 deltas from __TEXT, each start with its Thumb bit: 0x1800,
    # 0x1810, 0x1821, 0x1830.
    out[startsoff:startsoff + 8] = bytes([0x80, 0x10, 0x10, 0x11, 0x0f, 0, 0, 0])
    return bytes(out)


@tier("mac")
def check_a_listed_function_keeps_its_instruction_set() -> None:
    """A walk in the other set never takes the bytes of a listed function.

    LC_FUNCTION_STARTS names every function and its instruction set, and no
    branch that names its target in its encoding reaches the middle of one in
    the other set. A Thumb function compiled without optimisation branched
    past its own end into its constant pool, whose words read as Thumb calls
    into ARM methods; walked first, those bytes kept the Thumb reading. A
    method came back from a call into a Thumb `movs`, ran on through other
    methods' bytes and stopped on an undefined word in a pool.
    """
    print("\na listed function's instruction set")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415

    blob = _listed_modes_macho()
    mo = MachO(blob)
    check("the image lists four functions, one of them Thumb",
          (mo.function_starts_source, sorted(mo.function_starts), sorted(mo.thumb_functions)),
          ("LC_FUNCTION_STARTS", [0x1800, 0x1810, 0x1820, 0x1830], [0x1820]))
    cm = CodeMap(Disassembler(mo))
    check("an ARM function's return address stays ARM where a Thumb pool's `bl` names it",
          (cm.thumb_at.get(0x1808), cm.mode_conflicts), (False, []))
    # The control: the same bytes with the list taken for something rebuilt
    # from a symbol table, which says nothing about functions it does not
    # name. The walk falls back to first come, first kept -- and the Thumb
    # reading is first.
    mo.function_starts_source = "LC_SYMTAB"
    cm = CodeMap(Disassembler(mo))
    check("...and only where the list is LC_FUNCTION_STARTS's",
          (cm.thumb_at.get(0x1808), 0x1808 in cm.mode_conflicts), (True, True))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "listed.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))
        # Run: E calls A, A calls L and comes back to its own `mov`. With the
        # Thumb reading there it ran on through the pool and stopped on no IR.
        ran = subprocess.run([str(M32RUN), str(Path(tmp) / "cxx.i32"), "--classes", "0",
                              "--no-bridge"], capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001830  (\S.*?)\s{2,}", out)
        check("...and the call comes back to the ARM it left",
              m.group(1) if m else out[-400:], "returned")


# The register file each case below starts from, and the guest bytes at
# address 0x100. Chosen to have a sign bit set in every element size and a
# value that saturates in both directions, because the whole point of the
# saturating forms is what they do at the ends.
_NEON_EXEC_D = [
    0x8000_7FFF_0002_FFFF, 0x0004_C000_1234_0001,
    0x0000_0010_FFFF_FFF0, 0x7FFF_FFFF_8000_0000,
]


_NEON_EXEC_MEMORY = bytes(range(0x10, 0x30))


# The register file for the census set's execution check, and a separate one
# because the four repeating patterns above collapse half of it: `vabd.u8 q2,
# q14, q2` over a file that repeats every four registers subtracts a value from
# itself, and a case whose answer is zero proves nothing. These are splitmix64
# from a fixed seed with the first four slots pinned at the ends that matter --
# zero, all-ones, the signed boundary -- and two more replaced by index-shaped
# bytes so the table lookups have hits as well as misses.
_NEON_CENSUS_D = [
    0x00000000FFFFFFFF, 0x800000007FFFFFFF, 0x00FF01007F808081, 0xFFFFFFFF00000000,
    0x922BA049BB0DBC74, 0x7858F23A46145BA1, 0x47FD7EA112974FB1, 0xFBE0B4D916DF9902,
    0x44E877E5DA0A836E, 0x1F0E070312800105, 0x78FF35D49C2C70B0, 0x116C2FD84ACF4769,
    0x36948B159BAFAC29, 0xDE2F29431BFA389C, 0x64F1E5A23D5D8340, 0x1432A68059D32C56,
    0x0F10080317800102, 0xF317CDB451447BDD, 0xE5375570C4F7121F, 0xE43412426EC0A792,
    0x39282C5E7061A9E0, 0x695140E4FB189104, 0xDE3B8845441D2035, 0x3675E3C06D7C8CB4,
    0x2FC56BE0926A93A4, 0xD8CBA8C1C58F8DA0, 0x5C11F13815C6C3EF, 0xAD9626F7F09EA513,
    0x2C0F7182EEF6E1CB, 0x21F7404298AB6887, 0xBA9A319C2F1EC3B5, 0x476FE6443C869377,
]


# Two f32 lanes per register, for the cases whose datatype is a float: random
# bits read as floats are almost all NaN or astronomical, and a conversion
# whose every lane saturates says nothing about the arithmetic in between.
_NEON_CENSUS_F = [
    0x3F800000BF800000, 0xBF00000000000000, 0xC480180040500000, 0x478000003A83126F,
    0x4640E6B680000000, 0xC0F000003E000000, 0xCE6E6B284E6E6B28, 0xC060000040200000,
    0x4CBEBC20322BCC77, 0x3F400000C0C80000, 0xC2C9000042C90000, 0xBE80000042040000,
    0xB727C5AC40E40000, 0xC580000045800000, 0xBF6000003EC00000, 0xC37F0000437F0000,
    0xC184000041840000, 0xBFC000003FC00000, 0xC100000041000000, 0xC1F8000041F80000,
    0xC500040045000400, 0xBD8000003D800000, 0xC0B0000040B00000, 0xC11C0000411C0000,
    0xC416000044160000, 0xBB0000003B000000, 0xC234000042340000, 0xC040000040400000,
    0xC29B0000429B0000, 0xBF0000003F000000, 0xBFE000003FE00000, 0xC1A0000041A00000,
]


# (name, encoding, thumb, float register file?, registers to print, expected).
#
# Every expected value was produced by running this machine's own arm64 NEON
# over the same register file -- vshlq_u32 for the register shift, vmovl_u16
# for the widening move, vtbx2_u8 for the table lookup, and so on for all
# thirty-four. That is the only reference for these that is not another
# reading of the manual, and the same method settled the estimates and the
# by-scalar forms above.
_NEON_CENSUS_CASES = [
    ("vshl.i32 #4", "7665e4f2", False, False, (22, 23),
     "e3b8845041d20350 675e3c00d7c8cb40"),
    ("vshl.u32 by register", "64ffca44", True, False, (20, 21),
     "0000000000000000 00000001acf47690"),
    ("vshl.s16 by register", "53efacc4", True, False, (28,),
     "00000000ffffffff"),
    ("vsra.s32 #8", "f8ef7e01", True, False, (16, 17),
     "0ecaa23417af1fc5 f35f3d9a51810270"),
    ("vmovl.u16", "d0ff366a", True, False, (22, 23),
     "0000441d00002035 0000de3b00008845"),
    ("vmovl.s16", "d0ef300a", True, False, (16, 17),
     "0000178000000102 00000f1000000803"),
    ("vshrn.i16 #2", "ceef3678", True, False, (23,), "9df05f2d8e11070d"),
    ("vshll.i32 #32", "2363faf3", False, False, (22, 23),
     "6ec0a79200000000 e434124200000000"),
    ("vsubl.u8", "c9ff81e2", True, False, (30, 31),
     "0046ff90ff8effa1 005800cb00a800c1"),
    ("vsubw.u16", "d8ffa783", True, False, (24, 25),
     "2fc4fe64926a06f0 d8cb724cc58ea9e0"),
    ("vaddhn.i16", "c0ef0494", True, False, (25,), "f8f2c65b92a0bbbc"),
    ("vsubhn.i16", "023680f2", False, False, (3,), "80007fffffff807f"),
    ("vpaddl.u16", "f4ffe002", True, False, (16, 17),
     "0000171300001882 0001c0cb0000cd21"),
    ("vpadal.u16", "b4ffec46", True, False, (4, 5),
     "922c3ddabb0f8d35 7859547346155cd3"),
    ("vpmax.u32", "020a21f3", False, False, (0,), "7f80808180000000"),
    ("vpmin.u32", "120a21f3", False, False, (0,), "00ff01007fffffff"),
    ("vabd.u8", "0cffc447", True, False, (4, 5),
     "661c2f3933e92557 579fb20852970d1a"),
    ("vabd.s32", "e8c76af2", False, False, (28, 29),
     "2c4c8558835c304b 2b3581ca2b0f1773"),
    ("vabd.f32", "440d22f3", False, True, (0, 1),
     "4650e9b640500000 478003c03dfdf3b6"),
    ("vorn", "78effa81", True, False, (24, 25),
     "afef6fe7fa7bbfb4 daebf9c9cfefdfec"),
    ("vbit", "d24126f3", False, False, (4, 5),
     "923ba049c40d3c75 3675e3c046145ba1"),
    ("vbif", "540132f3", False, False, (0, 1),
     "00d40100ff8dbcf5 87a70dc546145ba1"),
    ("vsli.64 #8", "c8ffb105", True, False, (16,), "17cdb451447bdd02"),
    ("vsri.32 #7", "1544b9f3", False, False, (4,), "92f0b1e4ba8c28b7"),
    ("vtbl.8 one register", "b3ffa058", True, False, (5,), "0000006e0000a7c0"),
    ("vtbx.8 two registers", "4969b7f3", False, False, (6,), "47e8fb16129799b4"),
    ("vcvt.s32.f32 #4", "bcef522f", True, True, (2, 3),
     "ffffbff400000034 0010000000000000"),
    ("vcvt.f32.s32 #4", "520ebcf2", False, False, (0, 1),
     "497f01004cff0101 bd80000000000000"),
    # The halving pair the re-census found, against vhaddq_u32, vhadd_u8,
    # vhadd_s8, vhadd_s16, vhsubq_s32 and vhsub_u8 over the same registers.
    # The first five are encodings the re-census found in apps; nothing in the
    # tree writes an unsigned vhsub, so that one is assembled here -- and it is
    # the one a lane-wide subtraction gets wrong: 0 - 255 halves to 0x80, the
    # low byte of -128, where a byte-wide difference would be 1 and halve to 0.
    # The adds are the mirror of that: most of their lanes carry out of the
    # lane's width, which a lane-wide sum would drop before halving.
    ("vhadd.u32", "20ff4600", True, False, (0, 1),
     "23febf50894ba7d8 bdf05a6c4b6fcc80"),
    ("vhadd.u8", "48ff0d00", True, False, (16,), "918b50947a825d85"),
    ("vhadd.s8", "46ef0100", True, False, (16,), "e3fe3fd048cb27d8"),
    ("vhadd.s16", "1cef2100", True, False, (0,), "14d5ac64f6791403"),
    ("vhsub.s32", "c00224f2", False, False, (0, 1),
     "1c94162f3830d4f0 74a8a072bd8c4882"),
    ("vhsub.u8", "012203f3", False, False, (2,), "3f7f7f7fc0808080"),
    # The shifts a census of 191 apps found refused, against vqshrn_n_s32,
    # vqshrun_n_s16, vqshrn_n_u32, vrsra_n_u32, vrsraq_n_s16, vrsraq_n_u64,
    # vrshlq_s16, vrshlq_s32, vqshlq_n_u32, vqshlu_n_s32, vqshl_s8 and
    # vqshl_n_u64 over the same registers. The saturating lefts are given a
    # register whose lanes land both sides of the clamp.
    ("vqshrn.s32 #8", "3209d8f2", False, False, (16,), "80007fff80008000"),
    ("vqshrun.s16 #3", "38088df3", False, False, (0,), "00000000ffff0000"),
    ("vqshrn.u32 #12", "301994f3", False, False, (1,), "fffffffff100ffff"),
    ("vrsra.u32 #7", "3b23b9f3", False, False, (2,), "025a2d4e8161bdcb"),
    ("vrsra.s16 #3", "7803ddf2", False, False, (16, 17),
     "1509157f09cdf377 ee30c2cc49f66d91"),
    ("vrsra.u64 #20", "f243acf3", False, False, (4, 5),
     "922bae9d3064c8c3 7859007d8738828d"),
    ("vrshl.s16 by register", "664558f2", False, False, (20, 21),
     "0000000074000000 40001e0000009680"),
    ("vrshl.s32 by register", "ee0522f2", False, False, (0, 1),
     "0000000080000000 0000000000000000"),
    ("vqshl.u32 #3", "7027a3f3", False, False, (2, 3),
     "78804018bc000810 ffffffffffffffff"),
    ("vqshlu.s32 #2", "3136a2f3", False, False, (3,), "00000000ffffffff"),
    ("vqshl.s8 by register", "364406f2", False, False, (4,), "800780007f007f00"),
    ("vqshl.u64 #3", "b05783f3", False, False, (5,), "78804018bc000810"),
    # The doubling multiplies, the absolute differences and the counts, against
    # the arm64 intrinsic of each name -- vqdmulhq_lane_s16 for the first, and
    # so on -- over the same registers. d0 and d1 hold the signed ends, which
    # is where vqdmulh.s32 and vqneg.s32 clamp.
    ("vqdmulh.s16 by lane", "e50cd2f3", False, False, (16, 17),
     "02e1f6ce065afe0c 02fdfe09f4150983"),
    ("vqdmulh.s16", "6a4b54f2", False, False, (20, 21),
     "b1000b0df4451fb2 b283fbcef794bee9"),
    ("vqdmulh.s32", "4e0b20f2", False, False, (0, 1),
     "00000000ffffffff ebcd598059d32c55"),
    ("vqrdmulh.s16", "c68b5cf3", False, False, (24, 25),
     "18c7704bfd86ed32 fee8da46ed89abe5"),
    ("vqrdmulh.s16 by lane", "cf6d96f2", False, False, (6,),
     "f9f7ea9b0c2c05c1"),
    ("vqdmull.s16", "094d91f2", False, False, (4, 5),
     "127fdb00fffffdf6 e0f2000000000000"),
    ("vqdmlal.s16 by lane", "eb03d8f2", False, False, (16, 17),
     "0f10e32f1780d9ba f3176e2a5143a41d"),
    ("vqdmlsl.s32", "80cbaaf2", False, False, (12, 13),
     "36948b15c73d3407 de2f29431bfa389c"),
    ("vabdl.u8", "2167c4f3", False, False, (22, 23),
     "006a003700410069 00610014002d006b"),
    ("vabdl.u16", "ae2794f3", False, False, (2, 3),
     "00004143000019d5 000081720000053e"),
    ("vabal.u8", "09c5c8f3", False, False, (28, 29),
     "2cd771f8ef78e234 221c411c991b6969"),
    ("vaba.s16", "fe8718f2", False, False, (8, 9),
     "ba13b22976beb37f 8db24486897706dc"),
    ("vaba.u8", "3d370af3", False, False, (3,),
     "56070a91047f0829"),
    ("vclz.i32", "a074b8f3", False, False, (7,),
     "0000000400000003"),
    ("vclz.i8", "c4a4f0f3", False, False, (26, 27),
     "0002000100040001 0101000201030100"),
    ("vcls.s8", "2b24b0f3", False, False, (2,),
     "0000010303000002"),
    ("vcls.s32", "40a4b8f3", False, False, (10, 11),
     "0000001f0000001f 0000000000000000"),
    ("vcnt.8", "6625f0f3", False, False, (18, 19),
     "0605020302040104 0405050205050304"),
    ("vqabs.s8", "42e7b0f3", False, False, (14, 15),
     "000101007f7f7f7f 0101010100000000"),
    ("vqneg.s32", "8177f8f3", False, False, (23,),
     "7fffffff80000001"),
    # The rounding high halves and the half-float pair against vraddhn_u64,
    # vrsubhn_u64, vraddhn_u16, vcvt_f32_f16 and vcvt_f16_f32; vcvtr against
    # rint and ARM's saturation, which is what it is with FPSCR's mode at
    # round-to-nearest. The float ones read the float register file.
    ("vraddhn.i64", "0a74a8f3", False, False, (7,), "307a36dbbde7adba"),
    ("vrsubhn.i64", "0e86acf3", False, False, (8,), "c9fc82c3d1a2a573"),
    ("vraddhn.i16", "a89480f3", False, False, (9,), "cc7617093f74aa95"),
    ("vcvt.f32.f16", "0347b6f3", False, True, (4, 5),
     "3f5060003a4de000 40f0000000000000"),
    ("vcvt.f16.f32", "22b6b6f3", False, True, (11,), "cfc04fc0c8004800"),
    ("vcvtr.s32.f32", "620abdee", False, True, (0,), "3f800000fffffbff"),
    ("vcvtr.u32.f32", "420afcee", False, True, (0,), "00000003bf800000"),
    ("vcvtr.u32.f64", "431bbcee", False, True, (1,), "bf000000ffffffff"),
    # The 64-bit element forms the census found, which take every shift and
    # clamp through a 128-bit intermediate, and the last sizes the census
    # names that no case above reaches. The register shifts read the low byte
    # of d17 (-35), d26 (-17), d27 (19), d12 (41), d13 (-100) and d7 (2).
    ("vqshlu.s64 d #9", "9c6689f3", False, False, (6,), "ffffffffffffffff"),
    ("vqshlu.s64 q #9", "d04689f3", False, False, (4, 5),
     "000001fffffffe00 0000000000000000"),
    ("vqshrn.u64 #4", "1089bcf3", False, False, (8,), "ffffffff0fffffff"),
    ("vqshrn.s64 #30", "3299a2f2", False, False, (9,), "90d0490994dd55c3"),
    ("vqshrun.s64 #3", "10a8bdf3", False, False, (10,), "000000001fffffff"),
    ("vrsra.s64 #61", "fc0383f2", False, False, (0, 1),
     "0000000100000000 8000000080000000"),
    ("vrshl.u64 by register", "850531f3", False, False, (0,), "000000000f0b1e47"),
    ("vrshl.s64 by register", "c4253af2", False, False, (2, 3),
     "ffffc915d024dd87 91d230a2dd080000"),
    ("vqshl.s64 by register", "70643cf2", False, False, (6, 7),
     "7fffffffffffffff ffffffffffffffff"),
    ("vqshl.u64 by register", "36b437f3", False, False, (11,), "ffffffffffffffff"),
    ("vqshl.s32 #5", "1dc7a5f2", False, False, (12,), "800000007fffffff"),
    ("vqshlu.s16 #4", "7ee694f3", False, False, (14, 15),
     "0000ffffffff0000 ffff0000ffff0000"),
    ("vqdmulh.s32 by lane", "e10ce2f3", False, False, (16, 17),
     "1ac8aa903b08ede1 1bcbedbe913f586e"),
    ("vabal.u32", "0525e4f3", False, False, (18, 19),
     "e537557139f072f2 e4341242889355a1"),
    ("vabdl.u32", "0747e6f3", False, False, (20, 21),
     "0000000004484951 00000000b3e33638"),
    ("vqabs.s32", "01b7b8f3", False, False, (11,), "7fffffff7fffffff"),
    ("vclz.i16", "82c4b4f3", False, False, (12,), "0008000700010000"),
]


# ARMv7's VFP multiply-accumulates are chained, not fused: VMLA, VMLS, VNMLA
# and VNMLS round the product and then round the sum (ARM ARM: FPAdd of
# FPMul's result), and only VFPv4's VFMA family, which no armv7 slice holds,
# rounds once. Written as `d + n * m` in C++ the host compiler is free to fuse
# the two into one fmadd -- clang does, at -O2, for arm64 -- and the interpreter
# then hands the guest the other instruction. The values make the difference
# visible: (1 + 2^-12)^2 is 1 + 2^-11 + 2^-24, whose last term is exactly half
# a single's ulp at 1 and is rounded away; against -(1 + 2^-11) the chained sum
# is exactly zero and the fused one 2^-24. 1 + 2^-27 does the same for a
# double at 2^-54. The negated forms are ARM's (-d) + (-p) and (-d) + p, whose
# exact cancellation is +0 where -(d + p) would be -0.
#
# A racing game tests a point against its track's triangles with three vmls.f32
# cross products, and a race start that finds no triangle goes on to index the
# grid with a cell it never wrote.
_VFP_CHAINED_D = [
    0x3F801000BF801000,   # s1 = 1 + 2^-11, s0 = -(1 + 2^-11)
    0x3F8008003F800800,   # s3, s2 = 1 + 2^-12
    0x3F8008003F800800,   # s5, s4 = 1 + 2^-12
    0xBFF0000004000000,   # d3 = -(1 + 2^-26)
    0x3FF0000002000000,   # d4 = 1 + 2^-27
    0x3FF0000002000000,   # d5 = 1 + 2^-27
    0x3FF0000004000000,   # d6 = 1 + 2^-26
] + [0] * 25


_VFP_CHAINED_CASES = [
    ("vmla.f32 s0, s2, s4", "020a01ee", False, _VFP_CHAINED_D, (0,),
     "3f80100000000000"),
    ("vmls.f32 s1, s2, s4", "420a41ee", False, _VFP_CHAINED_D, (0,),
     "00000000bf801000"),
    ("vnmla.f32 s0, s2, s4", "420a11ee", False, _VFP_CHAINED_D, (0,),
     "3f80100000000000"),
    ("vnmls.f32 s1, s2, s4", "020a51ee", False, _VFP_CHAINED_D, (0,),
     "00000000bf801000"),
    ("vmla.f64 d3, d4, d5", "053b04ee", False, _VFP_CHAINED_D, (3,),
     "0000000000000000"),
    ("vmls.f64 d6, d4, d5", "456b04ee", False, _VFP_CHAINED_D, (6,),
     "0000000000000000"),
    ("vnmla.f64 d3, d4, d5", "453b14ee", False, _VFP_CHAINED_D, (3,),
     "0000000000000000"),
    # NEON's vmla was already chained; held here so it stays that way.
    ("vmla.f32 d0, d1, d2 (NEON)", "120d01f2", False, _VFP_CHAINED_D, (0,),
     "4000100000000000"),
]


@tier("mac")
def check_vfp_multiply_accumulate_is_chained() -> None:
    """The interpreter's VMLA family rounds the product before the sum."""
    _neon_cases_interpreted(_VFP_CHAINED_CASES, "VFP multiply-accumulate, chained as armv7's is")
    # And the reason it is: no fused multiply-add anywhere a guest's float
    # arithmetic is done on the host, unless it is written as one. The
    # interpreter is Rust and writes each operation as the host instruction
    # it is, and so are the stand-ins that do a guest's float arithmetic
    # (standin.rs: Rust never contracts, and nothing there asks for a fused
    # one); the C++ that does -- what the recompiler writes -- turns
    # contraction off for the whole file.
    src = (ROOT / "rust/crates/ios32-interpreter/src/standin.rs").read_text()
    check("the cascade's stand-in is a product and then a sum, never a fused one",
          ("mul_add" in src, "fma" in src.lower(), "            acc += weighted(base, node.wrapping_add(RECT[1]), off)?;\n" in src,
           "        Ok(w * rect_sum(base, rect, off)? as f32)\n" in src),
          (False, False, True, True))
    check("...and core/src/standins.cpp, which the inflate is all that is left of, does no float arithmetic",
          re.findall(r"\bfloat\b|\bdouble\b", read_source("core/src/standins.cpp")), [])
    rc = read_source("tools/m32/recompiler.py")
    check("...and so does every file the recompiler writes",
          'em.w("#pragma clang fp contract(off)")' in rc, True)
    interpreter = read_source("core/src/interpreter.cpp")
    check("core/src/interpreter.cpp does none of a guest's arithmetic, and no longer says how it is compiled",
          ("#pragma clang fp contract" in interpreter, "arm_neon.h" in interpreter,
           re.findall(r"cpu_\.(?:s|dbl|setS|setDbl)\(", interpreter)), (False, False, []))
    vfp = (ROOT / "rust/crates/ios32-interpreter/src/vfp.rs").read_text()
    fp = (ROOT / "rust/crates/ios32-interpreter/src/floating_point.rs").read_text()
    check("the interpreter's VMLA is a multiply and then an add, two host instructions, in both widths: d plus the "
          "product, and where the answers are execute()'s the product plus d",
          ("        // The product is rounded, and then the sum: two instructions, never one.\n" in vfp,
           "                floating_point::add32(d, floating_point::mul32(a, b))\n" in vfp,
           "                floating_point::add64(d, floating_point::mul64(a, b))\n" in vfp,
           "                floating_point::add32(floating_point::mul32(a, b), d)\n" in vfp,
           "                floating_point::add64(floating_point::mul64(a, b), d)\n" in vfp,
           "        FloatArith::Mls => floating_point::add32(d, floating_point::nmul32(a, b)),\n" in vfp,
           "        FloatArith::Mls => floating_point::add64(d, floating_point::nmul64(a, b)),\n" in vfp,
           len(re.findall(r'"fmul \{r:[sd]\}, \{a:[sd]\}, \{b:[sd]\}"', fp)) >= 2), (True,) * 8)
    check("VNMLA and VNMLS are ARM's (-d) + (-p) and (-d) + p, each negation a turn of the sign; where the answers "
          "are execute()'s, the negated product less d, and the product less d",
          ("                floating_point::add32(negated32(d), floating_point::nmul32(a, b))\n" in vfp,
           "        FloatArith::Nmls => floating_point::add32(negated32(d), floating_point::mul32(a, b)),\n" in vfp,
           "                floating_point::add64(negated64(d), floating_point::nmul64(a, b))\n" in vfp,
           "        FloatArith::Nmls => floating_point::add64(negated64(d), floating_point::mul64(a, b)),\n" in vfp,
           "                floating_point::sub32(floating_point::nmul32(b, a), d)\n" in vfp,
           "        FloatArith::Nmls if !answers::iphone() => floating_point::sub32(floating_point::mul32(a, b), d),\n"
           in vfp),
          (True,) * 6)


@tier("anywhere")
def check_vfp_short_vectors() -> None:
    """FPSCR's length, and the two instructions that read and write it.

    Every encoding below is copied out of a staged app rather than assembled
    here: the four that matter come from two of them and are the same idiom --
    read FPSCR, or a length of four into it, write it back, run a matrix
    multiply as four instructions instead of sixteen, and clear it before
    returning.

    Two failures were behind this. `vmsr fpscr, r0` had no lowering at all, so
    the guest thread stopped on it; and `vmrs r0, fpscr` was lowered as the
    APSR form, which left r0 holding whatever it held and moved four flags
    nobody asked for -- so even with the stop removed the length written back
    would have been garbage. They are the same three lines of assembly, and
    an app can have dozens of copies of it.
    """
    print("\nVFP short vectors")
    OP = irmod.OP_NAMES

    _, rec = lower_one("100af1ee", thumb=False)   # vmrs r0, fpscr
    check("vmrs with a core destination reads the whole register",
          (OP[rec.op], rec.rd), ("VMRS_CORE", 0))
    _, rec = lower_one("10faf1ee", thumb=False)   # vmrs apsr_nzcv, fpscr
    check("...and the APSR form is still the four flags",
          OP[rec.op], "VMRS")
    _, rec = lower_one("100ae1ee", thumb=False)   # vmsr fpscr, r0
    check("vmsr writes it, rather than stopping the thread",
          (OP[rec.op], rec.rm), ("VMSR", 0))
    _, rec = lower_one("1c6a48ec", thumb=False)   # vmov s24, s25, r6, r8
    check("two cores into two consecutive singles",
          (OP[rec.op], rec.rd, rec.rn, rec.rm), ("VMOV_CORES_TO_SS", 24, 6, 8))
    _, rec = lower_one("1c6a58ec", thumb=False)   # vmov r6, r8, s24, s25
    check("...and back out of them",
          (OP[rec.op], rec.rd, rec.rs, rec.rm), ("VMOV_SS_TO_CORES", 6, 8, 24))

    # The rules the expansion follows, read out of the interpreter. A vector
    # whose registers ran on into the next bank instead of wrapping inside
    # this one would compute plausible numbers out of the wrong registers,
    # which is the failure no census and no lowering check can see.
    src = (ROOT / "rust/crates/ios32-interpreter/src/vfp.rs").read_text()
    body = src[src.index("pub(crate) fn fp_vectors("):src.index("pub(crate) fn fp_arith32<")]
    check("bank zero is the scalar bank, four doubles or eight singles",
          "    if double { r < 4 } else { r < 8 }\n" in body, True)
    check("...and a vector wraps inside its bank rather than running on",
          "    let wrap: u8 = if double { 3 } else { 7 };\n"
          "    (r & !wrap) | ((u32::from(r).wrapping_add(stride) as u8) & wrap)\n" in body, True)
    check("a second operand in bank zero does not advance",
          ("    let m_fixed = fp_bank_zero(rec.rm, double);\n" in body,
           "        if !m_fixed {\n            e.rm = fp_step::<CHECK>(cx, e.rm, stride, double);\n" in body),
          (True, True))
    check("nothing is expanded when no length is set, or for a destination in the scalar bank",
          ("    cpu.fpscr & 0x0037_0000 != 0\n" in body,
           "    if !fp_vectors(&cx.cpu) || !vfp.steps_under_a_length() || fp_bank_zero(rec.rd, double) {\n" in body),
          (True, True))

    # The interpreter and the emitter have to agree about which instructions a
    # length applies to: the emitter defers exactly those to the interpreter
    # inside a function that writes FPSCR, and anything it kept that the
    # interpreter would have expanded is a scalar answer to a vector question.
    steps = src[src.index("    pub(crate) const fn steps_under_a_length(self) -> bool {"):]
    steps = steps[:steps.index("=> true,")]
    # A kind of VFP instruction by the opcode the dispatch names it for.
    exe = (ROOT / "rust/crates/ios32-interpreter/src/execute.rs").read_text()
    named = {kind: op for op, kind in re.findall(r"Op::(\w+) => vfp!\(Vfp::(\w+)\)", exe)}
    named.update({kind: op for op, kind in
                  re.findall(r"Op::(\w+) => \{\n            if fp_vectors\(&cx\.cpu\) \{\n[^\n]*\n"
                             r"                return unsafe \{ fp_op_vector::<CHECK>\(cx, rec, Vfp::(\w+)\)", exe)})
    ops = (ROOT / "rust/crates/ios32-ir/src/opcodes.rs").read_text()
    spelt = dict(re.findall(r'^    (\w+) = "(\w+)",$', ops, re.M))
    expands = {spelt.get(named.get(kind, ""), kind) for kind in re.findall(r"Vfp::(\w+)", steps)}
    from tools.m32.recompiler import Emitter  # noqa: PLC0415
    check("the emitter defers the same instructions the interpreter expands",
          sorted(expands), sorted(Emitter._FP_VECTORISABLE))
    rc = read_source("tools/m32/recompiler.py")
    check("...in any function that writes FPSCR",
          'any(IR.OP_NAMES[r.op] == "VMSR" for _, r in records)' in rc, True)

    # And the state itself, which compiled code never reads but shares.
    cpu = read_source("core/include/ios32/cpu.h")
    check("the length and stride fields are read where ARM puts them",
          ("((fpscr >> 16) & 7) + 1" in cpu,
           "((fpscr >> 20) & 3) == 3 ? 2u : 1u" in cpu), (True, True))
    check("FPSCR is in both halves of the shared register file",
          "uint32_t fpscr;" in read_source("core/include/ios32/recompiler_runtime.h"),
          True)


@tier("mac")
def check_neon_census_execution() -> None:
    """The emitted C for the census set, against this machine's own NEON.

    The sibling of check_neon_execution and separate from it only because the
    register file is: see _NEON_CENSUS_D. Same reasoning otherwise -- the
    lowering checks pin what the record says and would not notice a per-element
    loop that computes the wrong number, and arm64 has an instruction for every
    one of these, so there is a reference that is not a second reading of the
    manual.
    """
    print("\nNEON execution: the census set")
    from tools.m32.recompiler import Emitter  # noqa: PLC0415

    src = ['#include <stdio.h>', '#include "ios32/recompiler_runtime.h"', "",
           "uint8_t* ios32_guest_base;",
           "uint32_t ios32_mwatch_lo, ios32_mwatch_hi;",
           "unsigned long long ios32_fuel_outs;",
           "void ios32_mwatch_note(uint32_t a, unsigned n, uint64_t v) "
           "{ (void)a; (void)n; (void)v; }", ""]
    for i, (_n, enc, thumb, _f, _r, _w) in enumerate(_NEON_CENSUS_CASES):
        _instruction, rec = lower_one(enc, thumb)
        em = Emitter.__new__(Emitter)
        lines = em._body(0x1000, rec, 0, 0x10000, set()) or []
        src.append(f"static void t{i}(RecompilerCpu* c) {{")
        src += [f"  {ln}" for ln in lines]
        src.append("}")
    for name, values in (("FI", _NEON_CENSUS_D), ("FF", _NEON_CENSUS_F)):
        body = ", ".join(f"0x{v:x}ull" for v in values)
        src.append(f"static const uint64_t {name}[32] = {{{body}}};")
    src.append("int main(void) {")
    for i, (_n, _e, _t, use_f, regs, _w) in enumerate(_NEON_CENSUS_CASES):
        src.append("  {")
        src.append("    RecompilerCpu c; memset(&c, 0, sizeof c);")
        src.append(f"    memcpy(c.d, {'FF' if use_f else 'FI'}, sizeof c.d);")
        src.append(f"    t{i}(&c);")
        src.append(f'    printf("{i}");')
        for r in regs:
            src.append(f'    printf(" %016llx", (unsigned long long)c.d[{r}]);')
        src.append(r'    printf("\n");')
        src.append("  }")
    src.append("  return 0;")
    src.append("}")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "neon2.c").write_text("\n".join(src) + "\n")
        r = subprocess.run(["cc", "-std=c11", "-O1", "-I", str(ROOT / "core/include"),
                            "-o", str(tmp / "neon2"), str(tmp / "neon2.c")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the emitted census NEON compiles", r.stderr.strip()[-2000:], "")
            return
        out = subprocess.run([str(tmp / "neon2")], capture_output=True, text=True)
        got = dict(line.split(" ", 1) for line in out.stdout.splitlines())

    for i, (name, _e, _t, _f, _r, want) in enumerate(_NEON_CENSUS_CASES):
        check(f"{name} computes what arm64 does", got.get(str(i)), want)


@tier("mac")
def check_neon_census_interpreter() -> None:
    """The census set again, on the engines a phone actually runs, and the forms that move one lane or fill every
    lane from one.

    check_neon_census_execution holds the *emitted C* to arm64's answers, and
    that was all that held anything: the interpreter's arms for the same
    opcodes, and the C++ lowering that writes the records they read, were
    compared against those values once, by hand, when they were written. No
    app carries recompiled C any more -- every guest on a phone is converted by
    the C++ builder and run by the interpreter -- so that pair is the one that
    decides whether a screen draws (one `vshl.u32 q10, q5, q10` counts the bits
    of a collection mask), and it was the pair left unpinned.

    Each case becomes a naked armv7 function in the instruction set its
    encoding was taken from: load d0-d31 from a table placed right behind it,
    run the instruction's own bytes, return. The dylib goes through the C++
    image builder, and m32run --neon-registers calls each function through the
    interpreter and prints the register file it came back with.
    The expected values are the arm64 ones the emitted C is held to. The
    structure forms of one lane and of every lane are tests/harness.py's
    _NEON_LANE_CASES, run the same way.
    """
    _neon_cases_interpreted(_NEON_CENSUS_CASES, "NEON execution: the census set, interpreted")
    _neon_cases_interpreted(_NEON_LANE_CASES, "NEON execution: the forms of one lane and of every lane, interpreted")


def _neon_cases_interpreted(cases, title: str) -> None:
    """Each case of `cases` built into an armv7 dylib, lowered by the C++ builder and run by the interpreter, and
    the register it names held to arm64's answer: for check_neon_census_interpreter and
    check_vfp_multiply_accumulate_is_chained."""
    print("\n" + title)
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"],
                         capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return

    src = []
    for i, (_n, enc, thumb, use_f, _r, _w) in enumerate(cases):
        table = (use_f if isinstance(use_f, list)
                 else _NEON_CENSUS_F if use_f else _NEON_CENSUS_D)
        raw = ", ".join(f"0x{b:02x}" for b in bytes.fromhex(enc))
        quads = ", ".join(f"0x{v:016x}" for v in table)
        # The instruction goes in as bytes rather than as assembly: the point
        # is the encoding an app was found holding, not whatever this
        # assembler would choose for the same spelling.
        src.append(
            f'__attribute__((naked, target("{"thumb" if thumb else "arm"}")))\n'
            f"void t{i}(void) {{\n"
            '    __asm__ volatile(\n'
            '        "adr r1, 1f\\n\\t"\n'
            '        "vldmia r1!, {d0-d15}\\n\\t"\n'
            '        "vldmia r1, {d16-d31}\\n\\t"\n'
            f'        ".byte {raw}\\n\\t"\n'
            '        "bx lr\\n\\t"\n'
            '        ".p2align 3\\n"\n'
            '        "1:\\n\\t"\n'
            f'        ".quad {quads}\\n");\n'
            "}\n")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "c.c").write_text("\n".join(src))
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7",
             "-miphoneos-version-min=8.0", "-O1", "-dynamiclib", "-nostdlib",
             "-fno-stack-protector", "-Wl,-no_adhoc_codesign",
             "-install_name", "@executable_path/c.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "c.c"),
             "-o", str(tmp / "c.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the census probe builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "c.dylib"),
                            str(tmp / "c.i32")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the census probe lowers", r.stderr.strip()[-800:], "")
            return
        # The same file through the Python builder. The real apps compared in
        # check_build_image hold most of these forms only as swept data, if at
        # all; here every one is a reached instruction, so a record the two
        # lowerings disagree on cannot hide behind a verified neighbour.
        r = subprocess.run([sys.executable, "-m", "tools.m32.image",
                            str(tmp / "c.dylib"), "-o", str(tmp / "c.py.i32")],
                           capture_output=True, text=True, cwd=ROOT)
        check("the census probe is byte-identical from both builders",
              r.returncode == 0 and (tmp / "c.py.i32").exists()
              and (tmp / "c.py.i32").read_bytes() == (tmp / "c.i32").read_bytes(),
              True)
        addrs = {}
        for line in subprocess.run(["nm", str(tmp / "c.dylib")],
                                   capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                addrs[parts[2].lstrip("_")] = int(parts[0], 16)
        argv = [str(M32RUN), str(tmp / "c.i32"), "--classes", "0"]
        calls = {}
        for i, (_n, _e, thumb, _f, _r, _w) in enumerate(cases):
            if f"t{i}" not in addrs:
                continue
            # A Thumb function is entered with the low bit set, as a call
            # through a pointer would.
            calls[i] = addrs[f"t{i}"] | (1 if thumb else 0)
            argv += ["--neon-registers", f"{calls[i]:#x}"]
        out = subprocess.run(argv, capture_output=True, text=True).stdout

    seen: dict = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 36 and parts[0] == "neon-regs":
            seen[(int(parts[1], 16), parts[2])] = (parts[3], parts[4:])
    for i, (name, _e, _t, _f, regs, want) in enumerate(cases):
        stop, d = seen.get((calls.get(i, -1), "interpreted"), ("absent", ["?"] * 32))
        check(f"{name} interprets to what arm64 computes",
              (stop, " ".join(d[r] for r in regs)), ("returned", want))


@tier("local")
def check_simd_census() -> None:
    """What tools/simd_census.py says is owed, and what it sets apart.

    The census is the inventory the lowering is held to, so both of its
    judgements are pinned. One is which decodings are not armv7 instructions
    at all: capstone decodes for ARMv8's AArch32, whose half-precision
    arithmetic and v8 forms no processor these apps shipped for executes, so
    one of those reached by the walk is bytes taken for code, not a form owed.
    The other is the two apps the census was last asked about: one whose screen
    was black on `vshl.u32 q10, q5, q10` and which owes nothing now, and one
    whose four `vmul.f16` were the float 1/(2*pi) four times over -- a vector
    constant the walk entered because a literal pool ends just in front of it,
    and enters no more: the function's `adr` names it, and what an `adr` names
    is no pool's exit. The two are the private overlay's parts vshl_owed and
    adr_named_constant (tools/fixtures.py).
    """
    print("\nSIMD census")
    import capstone as cs  # noqa: PLC0415
    sys.path.insert(0, str(ROOT / "tools"))
    import simd_census as sc  # noqa: PLC0415

    def decode(hexbytes: str, thumb: bool):
        md = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB if thumb else cs.CS_MODE_ARM)
        md.detail = True
        return next(iter(md.disasm(bytes.fromhex(hexbytes), 0x1000)))

    # An exception string's vnmla.f16, a vector constant's vmul.f16, a vmaxnm, a
    # fixed-point f16 conversion -- and two that armv7 does have: the f32-to-f16
    # narrowing of NEON's half-precision extension, and the halving add the
    # re-census found. And the last four the 191-app census listed: a vst4.16
    # whose list wraps from d31 back to d0, and a vtbl whose table runs past d31
    # into names capstone borrows from the system registers. A spaced list and a
    # full bank of sixteen are lists an armv7 core does execute.
    half = "half precision beyond a conversion to f32"
    past = "a register list past d31, which ARM leaves UNPREDICTABLE"
    for hexbytes, thumb, want in (("62795f6e", False, half),
                                  ("83f9223e", False, half),
                                  ("818a80fe", False, "ARMv8"),
                                  ("ffff18fc", True, half),
                                  ("0006b6f3", False, "armv7"),
                                  ("20ff4600", True, "armv7"),
                                  ("47f94de0", True, past),
                                  ("810abef3", False, past),
                                  ("8d0120f4", False, "armv7"),
                                  ("200bd1ec", False, "armv7")):
        instruction = decode(hexbytes, thumb)
        check(f"`{instruction.mnemonic} {instruction.op_str}` is", sc.not_armv7(instruction) or "armv7",
              want)

    owed = fixture("vshl_owed")
    if owed.exists():
        s = sc.scan(owed)
        check("the app whose screen was black on a vshl.u32 owes the lowering nothing",
              (dict(s.gaps), dict(s.foreign)), ({}, {}))
        check("...with the form its screen was black on among what it lowers",
              s.lowered[("vshl", "u32", "q,q,q")] > 0, True)
    constant = fixture("adr_named_constant")
    if constant.exists():
        s = sc.scan(constant)
        check("a vector constant an `adr` names, just after a literal pool, is not walked at all",
              (dict(s.gaps), dict(s.foreign)), ({}, {}))


@tier("mac")
def check_neon_host_path() -> None:
    """The host-NEON fast path against the per-lane loop it stands in front of.

    The interpreter runs NEON on the host's own NEON, because a guest Q
    register is sixteen contiguous little-endian bytes and this host is arm64
    -- so four lanes are one instruction rather than four trips through
    readLane, a switch and writeLane. That is an optimisation and nothing else:
    the per-lane loop is the reference, exactly as the interpreter is the
    reference for the JIT, and anything the fast path computes differently is a
    bug in the fast path.

    Or almost. Once, it was the other way round, and the probes below are why:
    the loop's rounding shift added half a unit in 64 bits where a 64-bit lane
    needs 65, so `vrshr.s64` disagreed with the hardware instruction that
    defines it. The loop was fixed. A differential names the pair that differ,
    not which of them is wrong, and that still has to be reasoned out.

    m32run --neon-diff ran the same guest function twice, once each way, and
    compared r0-r14, NZCV, d0-d31 and the scratch memory: the C++ interpreter's
    two halves, until the loop was Rust, and from then the Rust's NEON against
    the C++'s per-lane loop. It went with IOS32_NEON_GENERIC, the switch that
    chose the loop. The functions are still run: `--interpreter-diff lockstep` puts
    each through the C++ interpreter and through the Rust loop and compares
    every register, the flags, where control goes and the bytes stored after
    each run of instructions, which is nearer than a function's end; and what
    either answers for each form over chosen lanes is tests/neon_oracle.txt.
    The values below are
    chosen to be the ones that tell two paths apart if anything is going to: the
    NaNs and their payloads, both infinities, both zeros, denormals, the
    saturation edges of the two conversions, and -- the subtlest of them --
    four triples where a fused multiply-add lands a different last bit from a
    rounded multiply and an add, because ARMv7's VMLA is *not* fused and a host
    instruction that quietly fused it would be wrong in a way nothing else
    here would catch.
    """
    print("\nNEON on the host's own NEON")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"],
                         capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7s with")
        return

    src = r"""
#include <arm_neon.h>
static const unsigned kEdge[16] = {
    0x7fc00000u, 0x7fa5a5a5u, 0xffc00001u, 0x7f800000u, 0xff800000u,
    0x00000000u, 0x80000000u, 0x00000001u, 0x807fffffu, 0x00800000u,
    0x7f7fffffu, 0xff7fffffu, 0x3f800000u, 0xbf800000u, 0x4b7fffffu,
    0x40490fdbu };
static float32x4_t take(unsigned i) {
    unsigned b[4] = {kEdge[i & 15], kEdge[(i + 5) & 15], kEdge[(i + 9) & 15],
                     kEdge[(i + 13) & 15]};
    return vld1q_f32((const float*)b);
}
float arith(int seed) {
    float32x4_t acc = vdupq_n_f32((float)(seed & 1));
    for (unsigned i = 0; i < 16; ++i) {
        float32x4_t a = take(i), b = take(i + 3), c = take(i + 7);
        acc = vaddq_f32(acc, vaddq_f32(a, b));
        acc = vaddq_f32(acc, vsubq_f32(a, b));
        acc = vaddq_f32(acc, vmulq_f32(a, b));
        acc = vaddq_f32(acc, vfmaq_f32(c, a, b));
        acc = vaddq_f32(acc, vfmsq_f32(c, a, b));
        acc = vaddq_f32(acc, vmlaq_f32(c, a, b));
        acc = vaddq_f32(acc, vmlsq_f32(c, a, b));
        float32x2_t la = vget_low_f32(a), lb = vget_high_f32(b);
        float32x2_t lc = vget_low_f32(c);
        float32x2_t l = vadd_f32(la, lb);
        l = vadd_f32(l, vsub_f32(la, lb));
        l = vadd_f32(l, vmul_f32(la, lb));
        l = vadd_f32(l, vfma_f32(lc, la, lb));
        l = vadd_f32(l, vfms_f32(lc, la, lb));
        l = vadd_f32(l, vmla_f32(lc, la, lb));
        l = vadd_f32(l, vmls_f32(lc, la, lb));
        acc = vaddq_f32(acc, vcombine_f32(l, l));
    }
    return vgetq_lane_f32(acc, 0) + vgetq_lane_f32(acc, 1) +
           vgetq_lane_f32(acc, 2) + vgetq_lane_f32(acc, 3);
}
static const unsigned kCvt[8] = {
    0x7fc00000u, 0x7f800000u, 0xff800000u, 0x4f000000u,
    0xcf000000u, 0x4f800000u, 0xbf800000u, 0x461c4000u };
float cvt(int seed) {
    float32x4_t acc = vdupq_n_f32((float)(seed & 1));
    for (unsigned i = 0; i < 8; ++i) {
        unsigned b[4] = {kCvt[i & 7], kCvt[(i + 2) & 7], kCvt[(i + 5) & 7],
                         kCvt[(i + 7) & 7]};
        float32x4_t f = vld1q_f32((const float*)b);
        int32x4_t s = vcvtq_s32_f32(f);
        uint32x4_t u = vcvtq_u32_f32(f);
        acc = vaddq_f32(acc, vcvtq_f32_s32(s));
        acc = vaddq_f32(acc, vcvtq_f32_u32(u));
        float32x2_t lf = vget_low_f32(f);
        acc = vaddq_f32(acc, vcombine_f32(vcvt_f32_s32(vcvt_s32_f32(lf)),
                                          vcvt_f32_u32(vcvt_u32_f32(lf))));
    }
    return vgetq_lane_f32(acc, 0) + vgetq_lane_f32(acc, 1) +
           vgetq_lane_f32(acc, 2) + vgetq_lane_f32(acc, 3);
}
float mla(int seed) {
    unsigned ab[4] = {0x3f0daa96u, 0x3f2fe533u, 0x3f44fde8u, 0x3f5a1900u};
    unsigned bb[4] = {0x3f421f1cu, 0x3f69acc4u, 0x3f501027u, 0x3f5baf2eu};
    unsigned cb[4] = {0xbe3ead62u, 0xbe161bafu, 0xbe1fffbcu, 0xbe7d60d4u};
    float32x4_t a = vld1q_f32((const float*)ab);
    float32x4_t b = vld1q_f32((const float*)bb);
    float32x4_t c = vld1q_f32((const float*)cb);
    float32x4_t acc = vdupq_n_f32((float)(seed & 1));
    for (int i = 0; i < 8; ++i) {
        acc = vaddq_f32(acc, vmlaq_f32(c, a, b));
        acc = vaddq_f32(acc, vmlsq_f32(c, a, b));
        acc = vaddq_f32(acc, vfmaq_f32(c, a, b));
        acc = vaddq_f32(acc, vfmsq_f32(c, a, b));
        float32x2_t la = vget_low_f32(a), lb = vget_low_f32(b),
                    lc = vget_low_f32(c);
        acc = vaddq_f32(acc, vcombine_f32(vmla_f32(lc, la, lb),
                                          vmls_f32(lc, la, lb)));
        acc = vaddq_f32(acc, vcombine_f32(vfma_f32(lc, la, lb),
                                          vfms_f32(lc, la, lb)));
    }
    return vgetq_lane_f32(acc, 0) + vgetq_lane_f32(acc, 1) +
           vgetq_lane_f32(acc, 2) + vgetq_lane_f32(acc, 3);
}

/* The integer half of the same question. The float forms above are what the
   census counts; these are what a software video decoder runs.

   Each function is handed the 64 KB scratch --neon-diff hashes, reads its
   operands out of the pseudo-random kilobyte at the bottom of it mixed with a
   table of the edges these forms are decided at, and writes every result back
   into it. A single wrong lane changes the hash, which is what makes this a
   differential rather than a smoke test. `ints` is the arithmetic in every
   width, `bits` the logical family with negate and absolute value, `idct` the
   widening, narrowing and transposing set a Sofdec video's transform is
   made of, and `lanes` the by-scalar, broadcast and window forms.

   Running `idct` is how the per-lane loop's own defect was found: rounding a
   64-bit lane needs 65 bits of intermediate and the loop had 64. */
static const unsigned kInt[16] = {
    0x00000000u, 0xFFFFFFFFu, 0x80000000u, 0x7FFFFFFFu,
    0x00008000u, 0x00007FFFu, 0x80808080u, 0x7F7F7F7Fu,
    0x00010001u, 0xFFFEFFFEu, 0x01010101u, 0xFEFEFEFEu,
    0x55555555u, 0xAAAAAAAAu, 0x00000001u, 0xFFFF0000u };

static uint8x16_t qat(const unsigned char *p, unsigned i) {
    const unsigned *w = (const unsigned *)p;
    unsigned b[4];
    b[0] = kInt[i & 15];
    b[1] = w[(i * 3 + 1) & 63];
    b[2] = kInt[(i + 7) & 15] ^ w[(i * 5 + 2) & 63];
    b[3] = w[(i * 7 + 3) & 63];
    return vld1q_u8((const unsigned char *)b);
}

unsigned ints(unsigned char *p) {
    unsigned char *o = p + 0x1000;
    for (unsigned i = 0; i < 16; ++i) {
        uint8x16_t a = qat(p, i), b = qat(p, i + 5), c = qat(p, i + 11);
        uint16x8_t a2 = vreinterpretq_u16_u8(a), b2 = vreinterpretq_u16_u8(b),
                   c2 = vreinterpretq_u16_u8(c);
        uint32x4_t a4 = vreinterpretq_u32_u8(a), b4 = vreinterpretq_u32_u8(b),
                   c4 = vreinterpretq_u32_u8(c);
        uint64x2_t a8 = vreinterpretq_u64_u8(a), b8 = vreinterpretq_u64_u8(b);
        vst1q_u8(o, vaddq_u8(a, b)); o += 16;
        vst1q_u8(o, vsubq_u8(a, b)); o += 16;
        vst1q_u8(o, vmulq_u8(a, b)); o += 16;
        vst1q_u8(o, vmlaq_u8(c, a, b)); o += 16;
        vst1q_u8(o, vmlsq_u8(c, a, b)); o += 16;
        vst1q_u16((unsigned short *)o, vaddq_u16(a2, b2)); o += 16;
        vst1q_u16((unsigned short *)o, vsubq_u16(a2, b2)); o += 16;
        vst1q_u16((unsigned short *)o, vmulq_u16(a2, b2)); o += 16;
        vst1q_u16((unsigned short *)o, vmlaq_u16(c2, a2, b2)); o += 16;
        vst1q_u16((unsigned short *)o, vmlsq_u16(c2, a2, b2)); o += 16;
        vst1q_u32((unsigned *)o, vaddq_u32(a4, b4)); o += 16;
        vst1q_u32((unsigned *)o, vsubq_u32(a4, b4)); o += 16;
        vst1q_u32((unsigned *)o, vmulq_u32(a4, b4)); o += 16;
        vst1q_u32((unsigned *)o, vmlaq_u32(c4, a4, b4)); o += 16;
        vst1q_u32((unsigned *)o, vmlsq_u32(c4, a4, b4)); o += 16;
        vst1q_u64((unsigned long long *)o, vaddq_u64(a8, b8)); o += 16;
        vst1q_u64((unsigned long long *)o, vsubq_u64(a8, b8)); o += 16;
        {
            uint8x8_t la = vget_low_u8(a), lb = vget_high_u8(b),
                      lc = vget_low_u8(c);
            uint16x4_t m2 = vget_low_u16(a2), n2 = vget_high_u16(b2),
                       o2 = vget_low_u16(c2);
            uint32x2_t m4 = vget_low_u32(a4), n4 = vget_high_u32(b4),
                       o4 = vget_low_u32(c4);
            uint64x1_t m8 = vget_low_u64(a8), n8 = vget_high_u64(b8);
            vst1_u8(o, vadd_u8(la, lb)); o += 8;
            vst1_u8(o, vsub_u8(la, lb)); o += 8;
            vst1_u8(o, vmul_u8(la, lb)); o += 8;
            vst1_u8(o, vmla_u8(lc, la, lb)); o += 8;
            vst1_u8(o, vmls_u8(lc, la, lb)); o += 8;
            vst1_u16((unsigned short *)o, vadd_u16(m2, n2)); o += 8;
            vst1_u16((unsigned short *)o, vsub_u16(m2, n2)); o += 8;
            vst1_u16((unsigned short *)o, vmul_u16(m2, n2)); o += 8;
            vst1_u16((unsigned short *)o, vmla_u16(o2, m2, n2)); o += 8;
            vst1_u16((unsigned short *)o, vmls_u16(o2, m2, n2)); o += 8;
            vst1_u32((unsigned *)o, vadd_u32(m4, n4)); o += 8;
            vst1_u32((unsigned *)o, vsub_u32(m4, n4)); o += 8;
            vst1_u32((unsigned *)o, vmul_u32(m4, n4)); o += 8;
            vst1_u32((unsigned *)o, vmla_u32(o4, m4, n4)); o += 8;
            vst1_u32((unsigned *)o, vmls_u32(o4, m4, n4)); o += 8;
            vst1_u64((unsigned long long *)o, vadd_u64(m8, n8)); o += 8;
            vst1_u64((unsigned long long *)o, vsub_u64(m8, n8)); o += 8;
        }
    }
    return (unsigned)(o - p);
}

unsigned bits(unsigned char *p) {
    unsigned char *o = p + 0x1000;
    for (unsigned i = 0; i < 16; ++i) {
        uint8x16_t a = qat(p, i), b = qat(p, i + 3), c = qat(p, i + 9);
        vst1q_u8(o, vandq_u8(a, b)); o += 16;
        vst1q_u8(o, vorrq_u8(a, b)); o += 16;
        vst1q_u8(o, veorq_u8(a, b)); o += 16;
        vst1q_u8(o, vbicq_u8(a, b)); o += 16;
        vst1q_u8(o, vmvnq_u8(b)); o += 16;
        vst1q_u8(o, vbslq_u8(c, a, b)); o += 16;
        vst1q_u8(o, veorq_u8(a, vdupq_n_u8(0xAA))); o += 16;
        vst1q_u16((unsigned short *)o,
                  veorq_u16(vreinterpretq_u16_u8(a), vdupq_n_u16(0xFF00))); o += 16;
        vst1q_u32((unsigned *)o,
                  veorq_u32(vreinterpretq_u32_u8(a), vdupq_n_u32(0x00FF0000))); o += 16;
        vst1q_s8((signed char *)o, vnegq_s8(vreinterpretq_s8_u8(a))); o += 16;
        vst1q_s8((signed char *)o, vabsq_s8(vreinterpretq_s8_u8(a))); o += 16;
        vst1q_s16((short *)o, vnegq_s16(vreinterpretq_s16_u8(a))); o += 16;
        vst1q_s16((short *)o, vabsq_s16(vreinterpretq_s16_u8(a))); o += 16;
        vst1q_s32((int *)o, vnegq_s32(vreinterpretq_s32_u8(a))); o += 16;
        vst1q_s32((int *)o, vabsq_s32(vreinterpretq_s32_u8(a))); o += 16;
        vst1q_f32((float *)o, vnegq_f32(vreinterpretq_f32_u8(a))); o += 16;
        vst1q_f32((float *)o, vabsq_f32(vreinterpretq_f32_u8(a))); o += 16;
        {
            uint8x8_t la = vget_low_u8(a), lb = vget_high_u8(b),
                      lc = vget_low_u8(c);
            vst1_u8(o, vand_u8(la, lb)); o += 8;
            vst1_u8(o, vorr_u8(la, lb)); o += 8;
            vst1_u8(o, veor_u8(la, lb)); o += 8;
            vst1_u8(o, vbic_u8(la, lb)); o += 8;
            vst1_u8(o, vmvn_u8(lb)); o += 8;
            vst1_u8(o, vbsl_u8(lc, la, lb)); o += 8;
            vst1_u8(o, veor_u8(la, vdup_n_u8(0x5A))); o += 8;
            vst1_s8((signed char *)o, vneg_s8(vreinterpret_s8_u8(la))); o += 8;
            vst1_s8((signed char *)o, vabs_s8(vreinterpret_s8_u8(la))); o += 8;
            vst1_s16((short *)o, vneg_s16(vreinterpret_s16_u8(la))); o += 8;
            vst1_s16((short *)o, vabs_s16(vreinterpret_s16_u8(la))); o += 8;
            vst1_s32((int *)o, vneg_s32(vreinterpret_s32_u8(la))); o += 8;
            vst1_s32((int *)o, vabs_s32(vreinterpret_s32_u8(la))); o += 8;
            vst1_f32((float *)o, vneg_f32(vreinterpret_f32_u8(la))); o += 8;
            vst1_f32((float *)o, vabs_f32(vreinterpret_f32_u8(la))); o += 8;
        }
    }
    return (unsigned)(o - p);
}

unsigned idct(unsigned char *p) {
    unsigned char *o = p + 0x1000;
    for (unsigned i = 0; i < 16; ++i) {
        uint8x16_t a = qat(p, i), b = qat(p, i + 4);
        int8x16_t s1 = vreinterpretq_s8_u8(a);
        int16x8_t s2 = vreinterpretq_s16_u8(a);
        int32x4_t s4 = vreinterpretq_s32_u8(a);
        int64x2_t s8 = vreinterpretq_s64_u8(a);
        uint16x8_t u2 = vreinterpretq_u16_u8(a);
        uint32x4_t u4 = vreinterpretq_u32_u8(a);
        uint64x2_t u8v = vreinterpretq_u64_u8(a);
        /* rounding shift right, both signednesses, every width */
        vst1q_s8((signed char *)o, vrshrq_n_s8(s1, 1)); o += 16;
        vst1q_s8((signed char *)o, vrshrq_n_s8(s1, 8)); o += 16;
        vst1q_u8(o, vrshrq_n_u8(a, 3)); o += 16;
        vst1q_s16((short *)o, vrshrq_n_s16(s2, 6)); o += 16;
        vst1q_s16((short *)o, vrshrq_n_s16(s2, 16)); o += 16;
        vst1q_u16((unsigned short *)o, vrshrq_n_u16(u2, 9)); o += 16;
        vst1q_s32((int *)o, vrshrq_n_s32(s4, 13)); o += 16;
        vst1q_s32((int *)o, vrshrq_n_s32(s4, 32)); o += 16;
        vst1q_u32((unsigned *)o, vrshrq_n_u32(u4, 1)); o += 16;
        vst1q_s64((long long *)o, vrshrq_n_s64(s8, 33)); o += 16;
        vst1q_s64((long long *)o, vrshrq_n_s64(s8, 64)); o += 16;
        vst1q_u64((unsigned long long *)o, vrshrq_n_u64(u8v, 63)); o += 16;
        vst1_s16((short *)o, vrshr_n_s16(vget_low_s16(s2), 4)); o += 8;
        vst1_u32((unsigned *)o, vrshr_n_u32(vget_low_u32(u4), 7)); o += 8;
        /* round, narrow and saturate: all three pairs of ends, every width */
        vst1_s8((signed char *)o, vqrshrn_n_s16(s2, 1)); o += 8;
        vst1_s8((signed char *)o, vqrshrn_n_s16(s2, 8)); o += 8;
        vst1_u8(o, vqrshrun_n_s16(s2, 3)); o += 8;
        vst1_u8(o, vqrshrn_n_u16(u2, 5)); o += 8;
        vst1_s16((short *)o, vqrshrn_n_s32(s4, 13)); o += 8;
        vst1_s16((short *)o, vqrshrn_n_s32(s4, 16)); o += 8;
        vst1_u16((unsigned short *)o, vqrshrun_n_s32(s4, 1)); o += 8;
        vst1_u16((unsigned short *)o, vqrshrn_n_u32(u4, 9)); o += 8;
        vst1_s32((int *)o, vqrshrn_n_s64(s8, 20)); o += 8;
        vst1_u32((unsigned *)o, vqrshrun_n_s64(s8, 1)); o += 8;
        vst1_u32((unsigned *)o, vqrshrn_n_u64(u8v, 32)); o += 8;
        /* the same narrow with no shift at all */
        vst1_s8((signed char *)o, vqmovn_s16(s2)); o += 8;
        vst1_u8(o, vqmovun_s16(s2)); o += 8;
        vst1_u8(o, vqmovn_u16(u2)); o += 8;
        vst1_s16((short *)o, vqmovn_s32(s4)); o += 8;
        vst1_u16((unsigned short *)o, vqmovun_s32(s4)); o += 8;
        vst1_u16((unsigned short *)o, vqmovn_u32(u4)); o += 8;
        vst1_s32((int *)o, vqmovn_s64(s8)); o += 8;
        vst1_u32((unsigned *)o, vqmovun_s64(s8)); o += 8;
        vst1_u32((unsigned *)o, vqmovn_u64(u8v)); o += 8;
        /* widening multiply and multiply-accumulate, plain and by-scalar */
        {
            int8x8_t x1 = vget_low_s8(s1), y1 = vget_high_s8(vreinterpretq_s8_u8(b));
            int16x4_t x2 = vget_low_s16(s2), y2 = vget_high_s16(vreinterpretq_s16_u8(b));
            int32x2_t x4 = vget_low_s32(s4), y4 = vget_high_s32(vreinterpretq_s32_u8(b));
            uint8x8_t p1 = vget_low_u8(a), q1 = vget_high_u8(b);
            uint16x4_t p2 = vget_low_u16(u2), q2 = vget_high_u16(vreinterpretq_u16_u8(b));
            uint32x2_t p4 = vget_low_u32(u4), q4 = vget_high_u32(vreinterpretq_u32_u8(b));
            vst1q_s16((short *)o, vmull_s8(x1, y1)); o += 16;
            vst1q_s16((short *)o, vmlal_s8(s2, x1, y1)); o += 16;
            vst1q_s16((short *)o, vmlsl_s8(s2, x1, y1)); o += 16;
            vst1q_u16((unsigned short *)o, vmull_u8(p1, q1)); o += 16;
            vst1q_u16((unsigned short *)o, vmlal_u8(u2, p1, q1)); o += 16;
            vst1q_u16((unsigned short *)o, vmlsl_u8(u2, p1, q1)); o += 16;
            vst1q_s32((int *)o, vmull_s16(x2, y2)); o += 16;
            vst1q_s32((int *)o, vmlal_s16(s4, x2, y2)); o += 16;
            vst1q_s32((int *)o, vmlsl_s16(s4, x2, y2)); o += 16;
            vst1q_u32((unsigned *)o, vmull_u16(p2, q2)); o += 16;
            vst1q_u32((unsigned *)o, vmlal_u16(u4, p2, q2)); o += 16;
            vst1q_u32((unsigned *)o, vmlsl_u16(u4, p2, q2)); o += 16;
            vst1q_s64((long long *)o, vmull_s32(x4, y4)); o += 16;
            vst1q_s64((long long *)o, vmlal_s32(s8, x4, y4)); o += 16;
            vst1q_s64((long long *)o, vmlsl_s32(s8, x4, y4)); o += 16;
            vst1q_u64((unsigned long long *)o, vmull_u32(p4, q4)); o += 16;
            vst1q_u64((unsigned long long *)o, vmlal_u32(u8v, p4, q4)); o += 16;
            vst1q_u64((unsigned long long *)o, vmlsl_u32(u8v, p4, q4)); o += 16;
            /* the by-scalar forms the IDCT's transform matrix is made of */
            vst1q_s32((int *)o, vmull_lane_s16(x2, y2, 0)); o += 16;
            vst1q_s32((int *)o, vmull_lane_s16(x2, y2, 3)); o += 16;
            vst1q_s32((int *)o, vmlal_lane_s16(s4, x2, y2, 2)); o += 16;
            vst1q_s32((int *)o, vmlsl_lane_s16(s4, x2, y2, 1)); o += 16;
            vst1q_u32((unsigned *)o, vmull_lane_u16(p2, q2, 1)); o += 16;
            vst1q_s64((long long *)o, vmull_lane_s32(x4, y4, 1)); o += 16;
        }
        /* transpose, every width and both register sizes */
        {
            uint8x16x2_t t1 = vtrnq_u8(a, b);
            uint16x8x2_t t2 = vtrnq_u16(u2, vreinterpretq_u16_u8(b));
            uint32x4x2_t t4 = vtrnq_u32(u4, vreinterpretq_u32_u8(b));
            uint8x8x2_t d1 = vtrn_u8(vget_low_u8(a), vget_high_u8(b));
            uint16x4x2_t d2 = vtrn_u16(vget_low_u16(u2),
                                       vget_high_u16(vreinterpretq_u16_u8(b)));
            uint32x2x2_t d4 = vtrn_u32(vget_low_u32(u4),
                                       vget_high_u32(vreinterpretq_u32_u8(b)));
            vst1q_u8(o, t1.val[0]); o += 16;
            vst1q_u8(o, t1.val[1]); o += 16;
            vst1q_u16((unsigned short *)o, t2.val[0]); o += 16;
            vst1q_u16((unsigned short *)o, t2.val[1]); o += 16;
            vst1q_u32((unsigned *)o, t4.val[0]); o += 16;
            vst1q_u32((unsigned *)o, t4.val[1]); o += 16;
            vst1_u8(o, d1.val[0]); o += 8;
            vst1_u8(o, d1.val[1]); o += 8;
            vst1_u16((unsigned short *)o, d2.val[0]); o += 8;
            vst1_u16((unsigned short *)o, d2.val[1]); o += 8;
            vst1_u32((unsigned *)o, d4.val[0]); o += 8;
            vst1_u32((unsigned *)o, d4.val[1]); o += 8;
        }
    }
    return (unsigned)(o - p);
}

unsigned lanes(unsigned char *p) {
    unsigned char *o = p + 0x1000;
    const unsigned *w = (const unsigned *)p;
    for (unsigned i = 0; i < 16; ++i) {
        uint8x16_t a = qat(p, i), b = qat(p, i + 6);
        float32x4_t f = vreinterpretq_f32_u8(a);
        /* The by-scalar operand is computed rather than loaded: handed a
           value straight out of memory, clang hoists the lane into a core
           register and writes `vdup.32 q, r` plus a plain multiply, which is
           a different encoding and not the one under test. */
        float32x2_t g = vadd_f32(vget_low_f32(vreinterpretq_f32_u8(b)),
                                 vget_high_f32(vreinterpretq_f32_u8(b)));
        int16x8_t s2 = vreinterpretq_s16_u8(a);
        int16x4_t h2 = vadd_s16(vget_low_s16(vreinterpretq_s16_u8(b)),
                                vget_high_s16(vreinterpretq_s16_u8(b)));
        int32x4_t s4 = vreinterpretq_s32_u8(a);
        int32x2_t h4 = vadd_s32(vget_low_s32(vreinterpretq_s32_u8(b)),
                                vget_high_s32(vreinterpretq_s32_u8(b)));
        /* by-scalar arithmetic: one lane of the second operand, broadcast */
        vst1q_f32((float *)o, vmulq_lane_f32(f, g, 0)); o += 16;
        vst1q_f32((float *)o, vmulq_lane_f32(f, g, 1)); o += 16;
        vst1q_f32((float *)o, vmlaq_lane_f32(f, f, g, 1)); o += 16;
        vst1q_f32((float *)o, vmlsq_lane_f32(f, f, g, 0)); o += 16;
        vst1_f32((float *)o, vmul_lane_f32(g, g, 1)); o += 8;
        vst1_f32((float *)o, vmla_lane_f32(g, g, g, 0)); o += 8;
        vst1q_s16((short *)o, vmulq_lane_s16(s2, h2, 2)); o += 16;
        vst1q_s16((short *)o, vmlaq_lane_s16(s2, s2, h2, 3)); o += 16;
        vst1q_s32((int *)o, vmulq_lane_s32(s4, h4, 1)); o += 16;
        vst1q_s32((int *)o, vmlsq_lane_s32(s4, s4, h4, 0)); o += 16;
        /* broadcast from a lane, and from a core register */
        vst1q_s16((short *)o, vdupq_lane_s16(h2, 1)); o += 16;
        vst1q_s32((int *)o, vdupq_lane_s32(h4, 0)); o += 16;
        vst1_u8(o, vdup_lane_u8(vget_low_u8(a), 5)); o += 8;
        vst1q_u8(o, vdupq_n_u8((unsigned char)w[i & 63])); o += 16;
        vst1q_u16((unsigned short *)o, vdupq_n_u16((unsigned short)w[(i + 1) & 63])); o += 16;
        vst1q_u32((unsigned *)o, vdupq_n_u32(w[(i + 2) & 63])); o += 16;
        vst1_u32((unsigned *)o, vdup_n_u32(w[(i + 3) & 63])); o += 8;
        /* a window into the pair, at every offset the field can hold */
        vst1q_u8(o, vextq_u8(a, b, 1)); o += 16;
        vst1q_u8(o, vextq_u8(a, b, 7)); o += 16;
        vst1q_u8(o, vextq_u8(a, b, 15)); o += 16;
        vst1_u8(o, vext_u8(vget_low_u8(a), vget_high_u8(b), 3)); o += 8;
        vst1_u8(o, vext_u8(vget_low_u8(a), vget_high_u8(b), 7)); o += 8;
    }
    return (unsigned)(o - p);
}
"""

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "n.c").write_text(src)
        # The same stand-in libSystem tools/inject/build.sh uses: no SDK ships
        # armv7 libraries any more and ld will not make a dylib without one.
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7s",
             "-miphoneos-version-min=8.0", "-O1", "-dynamiclib", "-nostdlib",
             "-fno-stack-protector", "-Wl,-no_adhoc_codesign",
             "-install_name", "@executable_path/n.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "n.c"),
             "-o", str(tmp / "n.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the armv7s probe builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "n.dylib"),
                            str(tmp / "n.i32")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the probe lowers", r.stderr.strip()[-800:], "")
            return
        addrs = {}
        for line in subprocess.run(["nm", str(tmp / "n.dylib")],
                                   capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                # Thumb, so the low bit is set at the call.
                addrs[parts[2].lstrip("_")] = int(parts[0], 16) | 1
        names = ("arith", "cvt", "mla", "ints", "bits", "idct", "lanes")
        check("the probe exports its seven functions", [n for n in names if n not in addrs], [])
        # From twelve sets of made-up arguments: a function handed a number where it wants a
        # pointer faults, and under some set each runs to its return. The runs are on record as
        # the C++ interpreter made them, in step with the Rust loop.
        got = [_held_to_its_end("neon-host-path", 3_000_000, seed, built=tmp / "n.dylib" if seed == 1 else None)
               for seed in range(1, 13)]
        print(f"       lockstep, by seed: {got}")
        check("the seven run through the Rust loop as the record has them, a run at a time, from twelve sets of "
              "arguments: all seven to their return under some set, a hundred thousand instructions through "
              "the loop, every line the record's",
              ([g[0] for g in got], {g[1] for g in got}, max(g[2] for g in got), sum(g[3] for g in got) > 100_000,
               [g[4] for g in got]) if all(len(g) == 5 for g in got) else got,
              ([0] * 12, {7}, 7, True, [2] * 12))


@tier("mac")
def check_vfp_inline_forms() -> None:
    """The VFP and NEON forms answered the short way, against the long.

    A guest's scalar float code is loads, stores, moves and compares around
    the arithmetic, and on armv7 the arithmetic is as often NEON on a D
    register as it is VFP: `vldr s0; vldr s2; vmul.f32 d0, d1, d0; vstr s0`.
    Each of those was a call out of the interpreter's loop -- two for VFP,
    with ten registers saved on the way -- for work that is a load and a
    store, so an audio decoder's inner loops ran at two thirds of the speed of
    the same loops with integer instructions in their place.

    (This was written of the C++ interpreter, which is deleted; the Rust that
    replaced it has the same two short ways, for the same reason, and the
    probe below is what both were measured and are held by.)

    The short way, for VFP, is execute()'s own switch: VLDR and VSTR, the
    moves between the core and the VFP registers in all six pairings, VMRS in
    both its forms, VCMP and VCMPE, and VMOV between registers or of an
    immediate -- those last two only while FPSCR's length and stride are zero,
    because with either set they are short vectors and fpOp's loop is the one
    that knows how. For NEON it is neonOp's door, a function with no frame in
    front of the one with a hundred cases: the f32 add, subtract,
    multiply, the four multiply-accumulates and min and max on whole D and Q
    registers, the four bit operations and the register move. Integer lanes
    and the by-scalar spellings share those opcodes and are not answered
    there, so each is here once to show it still goes where it went. The last
    function sets a length of four and then a stride of two and runs the same
    code, so that route is watched as well.

    (NEON was in the switch too, for a day, and 0.9 ns an instruction faster
    for it. The eleven cases changed how the compiler laid out the loop every
    instruction runs and an integer MOV measured 7% slower, so they are at
    the door and the switch is as it was.)

    m32run --vfp-diff ran one guest function both ways, ios32_vfp_slow clear
    and then set -- the short way and the long way -- and compared r0-r14,
    NZCV, FPSCR, d0-d31 and the scratch memory. It went with IOS32_VFP_SLOW:
    the long way is no way a guest's instruction goes, and what the two were
    held to each other for is held by `--interpreter-diff lockstep` of the same
    functions -- the C++ interpreter and the Rust loop, compared after each
    run of instructions -- and by tests/vfp_oracle.txt for each form over
    chosen operands. The loops are shaped like the ones a transform codec spends its
    time in -- a butterfly, a windowed overlap clamped and written as sixteen
    bits, a residue added in, a line drawn across a row -- and are fed the
    values that tell two float paths apart if anything will: quiet and
    signalling NaNs of both signs with payloads, both infinities, both zeros,
    denormals, FLT_MAX, 2^23 - 0.5, among ordinary numbers of either sign.

    `forms` is each of them alone, where a loop would let one hide behind
    another: a load below its base and one off the pc, both widths, a load and
    a store and a move that the condition does not take, a compare of every
    edge value with every other in both spellings and against zero, and the
    flags of each read back through both VMRS forms and kept; then the larger
    and the smaller of every pair -- which answer with the second operand for
    a NaN and for two zeros of different sign, on either path, because that is
    what `x > y ? x : y` does and the host instruction that replaced the loop
    was chosen to do the same -- and every three-register form on D and on Q.

    That last part found something on its first run. The arithmetic helper is
    now compiled twice, once for the door and once behind it, and the two
    copies disagreed about VMLA of two NaNs: an add is commutative to a
    compiler and not to the hardware, which answers with its first operand's
    NaN, and the compiler had ordered the two copies differently. So the
    helper spells its adds, multiplies and fused forms as instructions, in the
    order the one copy had always been compiled to, and this is what holds
    the two to each other.
    """
    print("\nVFP and NEON forms answered the short way")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m m32run is not built")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"],
                         capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return

    src = r"""
    .syntax unified
    .text
    .arm

@ Every function takes r0 = a 64 KB scratch buffer whose first kilobyte the
@ harness has filled with pseudo-random words and whose top holds the stack.

    .align 2
Ledge:
    .long 0x7fc00000, 0x7fa5a5a5, 0xffc00001, 0xffa00001   @ quiet and signalling NaNs
    .long 0x7f800000, 0xff800000, 0x00000000, 0x80000000   @ infinities, zeros
    .long 0x00000001, 0x807fffff, 0x00800000, 0x7f7fffff   @ denormals, FLT_MIN, FLT_MAX
    .long 0xff7fffff, 0x4b7fffff, 0x3f800000, 0xbf000000   @ 2^23 - 0.5 and two plain ones
    .long 0x7fc00000, 0x7fa5a5a5, 0xffc00001, 0xffa00001   @ the first four again: a Q load wraps

@ r0 = where, r1 = how many words, r2 = the generator's state (kept in r2).
@ Three words in four are floats in [0.5, 1) of either sign; the fourth is
@ one of the edge values above.
Lseed:
    push {r4-r6, lr}
    adr r4, Ledge
    movw r5, #0x660d
    movt r5, #0x0019
    movw r6, #0xf35f
    movt r6, #0x3c6e
1:
    mul r2, r5, r2
    add r2, r2, r6
    tst r1, #3
    lsreq r3, r2, #28
    ldreq r3, [r4, r3, lsl #2]
    lsrne r3, r2, #9
    orrne r3, r3, #0x3f000000
    andne r12, r2, #0x100
    orrne r3, r3, r12, lsl #23
    str r3, [r0], #4
    subs r1, r1, #1
    bne 1b
    pop {r4-r6, pc}

@ ---- the larger and the smaller of every pair of edge values, D and Q -----
    .globl _minmax
    .align 2
_minmax:
    push {r4-r11, lr}
    vpush {d8-d15}
    add r5, r0, #0x8000
    adr r6, Ledge
    mov r7, #0
1:
    mov r8, #0
2:
    add r0, r6, r7, lsl #2
    add r1, r6, r8, lsl #2
    vld1.32 {d0, d1}, [r0]
    vld1.32 {d2, d3}, [r1]
    vmax.f32 q8, q0, q1
    vmin.f32 q9, q0, q1
    vmax.f32 d20, d1, d2
    vmin.f32 d21, d3, d0
    vstmia r5!, {d16-d21}
    add r8, r8, #1
    cmp r8, #16
    blt 2b
    add r7, r7, #1
    cmp r7, #16
    blt 1b
    vpop {d8-d15}
    pop {r4-r11, pc}

@ ---- a butterfly: two points and a rotation, four pairs a turn ------------
    .macro BFLY_PAIR lo, hi, tw
    vldr       s0, [r4, #\lo]
    vldr       s4, [r0, #\lo - 0x10]
    vldr       s2, [r4, #\hi]
    vadd.f32   d4, d2, d0
    vldr       s6, [r0, #\hi - 0x10]
    vsub.f32   d16, d2, d0
    vldr       s10, [\tw, #4]
    vsub.f32   d18, d3, d1
    vstr       s8, [r0, #\lo - 0x10]
    vldr       s8, [r4, #\hi]
    vmul.f32   d22, d18, d5
    vadd.f32   d4, d3, d4
    vstr       s8, [r0, #\hi - 0x10]
    vldr       s8, [\tw]
    vmul.f32   d20, d16, d4
    vmul.f32   d16, d16, d5
    vmul.f32   d18, d18, d4
    vadd.f32   d0, d22, d20
    vsub.f32   d1, d18, d16
    vstr       s0, [r4, #\lo]
    vstr       s2, [r4, #\hi]
    .endm

    .globl _bfly
    .align 2
_bfly:
    push {r4-r11, lr}
    vpush {d8-d15}
    mov r6, r0
    movw r2, #0x4321
    add r0, r6, #0x800
    mov r1, #0x200
    bl Lseed
    add r0, r6, #0x3800
    mov r1, #0x204
    bl Lseed
    add r0, r6, #0x6000
    mov r1, #0x200
    bl Lseed
    mov r7, #16
2:
    add r4, r6, #0x800
    add r4, r4, #0x7e0
    add r2, r6, #0x800
    add r0, r6, #0x4000
    add r8, r6, #0x6000
    mov r9, #8
    mov r12, #16
    mov r10, #24
    mov lr, #32
3:
    add r1, r8, r9
    BFLY_PAIR 0x18, 0x1c, r8
    add r3, r8, r12
    BFLY_PAIR 0x10, 0x14, r1
    add r1, r8, r10
    BFLY_PAIR 0x8, 0xc, r3
    add r8, r8, lr
    BFLY_PAIR 0x0, 0x4, r1
    sub r0, r0, #0x20
    sub r4, r4, #0x20
    vorr d0, d0, d0
    cmp r4, r2
    bhs 3b
    subs r7, r7, #1
    bne 2b
    vpop {d8-d15}
    pop {r4-r11, pc}

@ ---- a windowed overlap, clamped to [-1, 1] and written as 16 bits ---------
@ r7 = scratch; clobbers r0-r6, r8, r9, r11 and the low D registers.
    .macro PCM_BODY
    mov r8, #5
2:
    add r4, r7, #0x1000
    add r1, r7, #0x2000
    add r11, r7, #0x2000
    add r6, r7, #0x4000
    add r0, r7, #0x6000
    mov r5, #2
    mov r9, #200
    vmov.f32 d0, #-1.0
    vmov.f32 d1, #1.0
    vmov.f32 d2, #1.0
3:
    vldr       s6, [r4]
    add        r4, r4, #4
    vldr       s12, [r1]
    sub        r1, r1, #4
    vldr       s8, [r11]
    add        r11, r11, #4
    vldr       s10, [r6]
    vmul.f32   d18, d6, d3
    sub        r6, r6, #4
    vmul.f32   d16, d5, d4
    vsub.f32   d3, d18, d16
    vmax.f32   d4, d0, d3
    vcmpe.f32  s8, s2
    vmrs       APSR_nzcv, fpscr
    vmov.f32   s8, s0
    vcmpe.f32  s6, s0
    vmovpl.f32 s8, s2
    vmovpl.f32 s6, s8
    vmrs       APSR_nzcv, fpscr
    vmovmi.f32 s6, s8
    subs       r9, r9, #1
    vmul.f32   d16, d3, d2
    vcvt.s32.f32 d3, d16
    vmov       r2, s6
    strh       r2, [r0], r5
    bne        3b
    subs r8, r8, #1
    bne 2b
    .endm

    .macro PCM_SEED
    movw r2, #0x1357
    add r0, r7, #0x1000
    mov r1, #0x100
    bl Lseed
    add r0, r7, #0x1c00
    mov r1, #0x200
    bl Lseed
    add r0, r7, #0x3c00
    mov r1, #0x104
    bl Lseed
    .endm

    .globl _pcm
    .align 2
_pcm:
    push {r4-r11, lr}
    vpush {d8-d15}
    mov r7, r0
    PCM_SEED
    PCM_BODY
    vpop {d8-d15}
    pop {r4-r11, pc}

@ ---- a residue: an integer to a magnitude, scaled and added ---------------
    .globl _resid
    .align 2
_resid:
    push {r4-r11, lr}
    vpush {d8-d15}
    mov r7, r0
    movw r2, #0x2468
    add r0, r7, #0x1000
    mov r1, #0x100
    bl Lseed
    mov r8, #5
    mov r11, r7
2:
    add r9, r7, #0x1000
    add r4, r7, #0x4000
    mov r3, #0
    mov r12, #250
3:
    add r1, r9, r3, lsl #2
    vldr s4, [r11, #4]
    vldr s2, [r11]
    add r3, r3, #1
    vldr s0, [r1]
    cmp r3, r12
    vcvt.f64.s32 d16, s0
    vabs.f64 d16, d16
    vcvt.f32.f64 s0, d16
    vmul.f32 d16, d0, d2
    vadd.f32 d0, d16, d1
    vstmia r4!, {s0}
    blt 3b
    add r11, r11, #8
    subs r8, r8, #1
    bne 2b
    vpop {d8-d15}
    pop {r4-r11, pc}

@ ---- a line: every point of a row scaled by a value read along a slope ----
    .globl _line
    .align 2
_line:
    push {r4-r11, lr}
    vpush {d8-d15}
    mov r7, r0
    movw r2, #0x9bdf
    add r0, r7, #0x1000
    mov r1, #0x100
    bl Lseed
    mov r0, r7
    mov r8, #5
2:
    mov r11, r0
    add r6, r0, #0x1000
    mov r10, #0
    mov r1, #0
    mov r5, #0
    mov r9, #3
    mov r4, #7
    mov r2, #1
    mov r3, #200
    push {r0}
    mov r0, #0
3:
    add r1, r5, r9
    add r10, r10, r0
    cmp r1, r4
    vldr s0, [r6]
    addge r10, r10, r2
    add r5, r11, r10, lsl #2
    vldr s2, [r5]
    subs r5, r1, r4
    movlt r5, r1
    subs r3, r3, #1
    vmul.f32 d0, d1, d0
    vstr s0, [r6]
    add r6, r6, #4
    vorr d0, d0, d0
    bne 3b
    pop {r0}
    subs r8, r8, #1
    bne 2b
    vpop {d8-d15}
    pop {r4-r11, pc}

@ ---- every scalar form on its own -----------------------------------------
@ r4 = scratch; results go to scratch + 0x8000 on, and r5 is left after the
@ last of them. Clobbers everything else.
    .macro FORMS_VFP
    add r5, r4, #0x8000
    add r0, r4, #0x400
    @ loads and stores: below the base, off the pc, both widths, and not taken
    vldr s0, [r0, #-8]
    vldr d1, [r0, #-16]
    vldr s4, Llit32\@
    vldr d3, Llit64\@
    cmp r0, r0
    vldrne s0, [r0, #-12]
    vldreq s5, [r0, #-20]
    vldrne d1, [r0, #-32]
    add r1, r5, #64
    vstr s0, [r5]
    vstr d1, [r5, #8]
    vstr s4, [r1, #-4]
    vstr d3, [r1, #-16]
    vstrne s4, [r5]
    vstreq s5, [r1, #-20]
    @ to and from the core registers, every pairing
    vmov r2, s4
    vmov s6, r2
    vmov r2, r3, d3
    vmov d4, r3, r2
    vmov r2, r3, s0, s1
    vmov s10, s11, r3, r2
    vmovne r2, s5
    vmoveq s7, r0
    vmovne s7, r5
    str r2, [r5, #24]
    str r3, [r5, #28]
    @ register and immediate moves, taken and not
    vmov.f32 s14, #-1.0
    vmov.f64 d8, #0.5
    vmovne.f32 s14, #2.0
    vmov.f32 s15, s14
    vmovne.f64 d8, d1
    vmov.f64 d9, d8
    vmoveq.f32 s16, s4
    vmoveq.f64 d10, #-3.0
    vmrs r2, fpscr
    str r2, [r5, #32]
    add r5, r5, #64
    b Lover\@
    .align 3
Llit64\@:
    .quad 0x400921fb54442d18
Llit32\@:
    .long 0x7fa00001
    .align 2
Ledge\@:
    .long 0x7fc00000, 0x7fa5a5a5, 0xffc00001, 0xffa00001
    .long 0x7f800000, 0xff800000, 0x00000000, 0x80000000
    .long 0x00000001, 0x807fffff, 0x00800000, 0x7f7fffff
    .long 0xff7fffff, 0x4b7fffff, 0x3f800000, 0xbf000000
    .long 0x7fc00000, 0x7fa5a5a5, 0xffc00001, 0xffa00001
Lover\@:
    adr r6, Ledge\@
    @ every edge value against every other: the compares of both spellings,
    @ the flags they leave, and the moves that hang on them
    mov r7, #0
1:
    mov r8, #0
2:
    add r0, r6, r7, lsl #2
    add r1, r6, r8, lsl #2
    vldr d0, [r0]
    vldr d1, [r1]
    vcmpe.f32 s0, s2
    vmrs APSR_nzcv, fpscr
    mrs r3, apsr
    str r3, [r5], #4
    vmov.f32 s8, s0
    vmovpl.f32 s8, s2
    vmovmi.f32 s9, s2
    vmovvs.f64 d5, d1
    vcmp.f32 s1, s3
    vmrs r3, fpscr
    str r3, [r5], #4
    vcmp.f64 d0, d1
    vmrs APSR_nzcv, fpscr
    mrs r3, apsr
    str r3, [r5], #4
    vmovgt.f32 s12, #1.0
    vmovle.f32 s12, s3
    vcmpe.f32 s0, #0
    vmrs APSR_nzcv, fpscr
    mrs r3, apsr
    str r3, [r5], #4
    vcmp.f64 d1, #0
    vmrs APSR_nzcv, fpscr
    mrs r3, apsr
    str r3, [r5], #4
    vstmia r5!, {d4-d6}
    add r8, r8, #1
    cmp r8, #16
    blt 2b
    add r7, r7, #1
    cmp r7, #16
    blt 1b
    .endm

@ ---- and every NEON form that is answered beside them ---------------------
@ r5 = where the results go on from, r6 = the edge values, as FORMS_VFP
@ leaves them.
    .macro FORMS_NEON
    @ the larger and the smaller of every pair, NaNs and both zeros included
    mov r7, #0
1:
    mov r8, #0
2:
    add r0, r6, r7, lsl #2
    add r1, r6, r8, lsl #2
    vldr d0, [r0]
    vldr d1, [r1]
    vmax.f32 d6, d0, d1
    vmin.f32 d7, d0, d1
    vstmia r5!, {d6-d7}
    add r8, r8, #1
    cmp r8, #16
    blt 2b
    add r7, r7, #1
    cmp r7, #16
    blt 1b
    @ the three-register arithmetic and the bit operations, on D and on Q,
    @ with the integer and by-scalar spellings that must not be taken for them
    mov r7, #0
1:
    mov r8, #1
2:
    add r0, r6, r7, lsl #2
    add r1, r7, r8
    and r1, r1, #15
    add r2, r1, r8
    and r2, r2, #15
    add r1, r6, r1, lsl #2
    add r2, r6, r2, lsl #2
    vld1.32 {d0, d1}, [r0]
    vld1.32 {d2, d3}, [r1]
    vld1.32 {d4, d5}, [r2]
    vadd.f32 d16, d0, d2
    vsub.f32 d17, d0, d2
    vmul.f32 d18, d0, d2
    vmov d19, d4
    vmla.f32 d19, d0, d2
    vmov d20, d4
    vmls.f32 d20, d0, d2
    vmov d21, d4
    vfma.f32 d21, d0, d2
    vmov d22, d4
    vfms.f32 d22, d0, d2
    vand d23, d0, d2
    vorr d24, d0, d2
    veor d25, d0, d2
    vbic d26, d0, d2
    vorr d27, d5, d5
    vmax.f32 d28, d1, d3
    vmin.f32 d29, d1, d3
    vadd.i32 d30, d0, d2
    vmul.i16 d31, d0, d2
    vstmia r5!, {d16-d31}
    vadd.f32 q8, q0, q1
    vsub.f32 q9, q0, q1
    vmul.f32 q10, q0, q1
    vmov q11, q2
    vmla.f32 q11, q0, q1
    vmov q12, q2
    vmls.f32 q12, q0, q1
    vmov q13, q2
    vfma.f32 q13, q0, q1
    vmov q14, q2
    vfms.f32 q14, q0, q1
    vmax.f32 q15, q0, q1
    vstmia r5!, {d16-d31}
    vand q8, q0, q1
    vorr q9, q0, q1
    veor q10, q0, q1
    vbic q11, q0, q1
    vmin.f32 q12, q0, q1
    vmul.f32 q13, q0, d2[1]
    vmla.f32 q14, q1, d0[0]
    vsub.i16 q15, q0, q1
    vadd.f32 q15, q15, q15
    vstmia r5!, {d16-d31}
    add r8, r8, #8
    cmp r8, #16
    blt 2b
    add r7, r7, #1
    cmp r7, #16
    blt 1b
    .endm

    .globl _forms
    .align 2
_forms:
    push {r4-r11, lr}
    vpush {d8-d15}
    mov r4, r0
    FORMS_VFP
    FORMS_NEON
    vpop {d8-d15}
    pop {r4-r11, pc}

@ ---- the same under a vector length, where a move is several --------------
    .globl _len4
    .align 2
_len4:
    push {r4-r11, lr}
    vpush {d8-d15}
    mov r4, r0
    mov r7, r0
    PCM_SEED
    vmrs r1, fpscr
    orr r1, r1, #0x30000
    vmsr fpscr, r1
    FORMS_VFP
    FORMS_NEON
    mov r7, r4
    PCM_BODY
    @ and with a stride of two
    vmrs r1, fpscr
    bic r1, r1, #0x370000
    orr r1, r1, #0x310000
    vmsr fpscr, r1
    vmov.f32 s16, s1
    vmov.f32 s24, #0.5
    vmov.f64 d6, d1
    vadd.f32 s8, s16, s24
    vmrs r1, fpscr
    bic r1, r1, #0x370000
    vmsr fpscr, r1
    vpop {d8-d15}
    pop {r4-r11, pc}
"""

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "v.s").write_text(src)
        # armv7, with VFPv4 named so that the fused pair assembles; the
        # stand-in libSystem is the one check_neon_host_path explains.
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7",
             "-mfpu=neon-vfpv4", "-miphoneos-version-min=8.0", "-dynamiclib",
             "-nostdlib", "-Wl,-no_adhoc_codesign",
             "-install_name", "@executable_path/v.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "v.s"),
             "-o", str(tmp / "v.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the armv7 probe builds", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "v.dylib"),
                            str(tmp / "v.i32")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the probe lowers", r.stderr.strip()[-800:], "")
            return
        addrs = {}
        for line in subprocess.run(["nm", str(tmp / "v.dylib")],
                                   capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                addrs[parts[2].lstrip("_")] = int(parts[0], 16)  # ARM, not Thumb
        names = ("bfly", "pcm", "resid", "line", "forms", "minmax", "len4")
        check("the probe exports its seven functions", [n for n in names if n not in addrs], [])
        # `forms` and `len4` multiply-accumulate two and three NaNs at once, which the C++'s
        # per-lane loop and the host's NEON never agreed on; the C++ interpreter and the Rust both
        # answered as the host's NEON does, so the record is of that.
        # The image has an eighth function, the table the seven share. Each takes pointers, and
        # of twelve sets of made-up arguments none gives every one of them all it wants.
        got = [_held_to_its_end("vfp-inline-forms", 3_000_000, seed, built=tmp / "v.dylib" if seed == 1 else None)
               for seed in range(1, 13)]
        print(f"       lockstep, by seed: {got}")
        check("the seven run through the Rust loop as the record has them, a run at a time, from twelve sets of "
              "arguments, the short-vector one among them: two million instructions through the loop, five to "
              "their return under one set, every line the record's",
              ([g[0] for g in got], {g[1] for g in got}, max(g[2] for g in got) >= 5,
               sum(g[3] for g in got) > 2_000_000, [g[4] for g in got]) if all(len(g) == 5 for g in got)
              else got,
              ([0] * 12, {8}, True, True, [2] * 12))


@tier("mac")
def check_neon_execution() -> None:
    """The emitted C for each new op, run against values worked out by hand.

    The lowering tests above pin what the record says; nothing there would
    notice a per-element loop that lowers correctly and then computes the wrong
    number. These compile the recompiler's own output and run it, because the
    emitters are a second implementation of every case in the interpreter and
    two implementations that are never compared are one implementation and a
    guess.

    The expected values were derived from the ARM ARM and then checked against
    this machine's own NEON, which has an arm64 instruction for every form
    here.
    """
    print("\nNEON execution")
    from tools.m32.recompiler import Emitter  # noqa: PLC0415

    cases = [
        # (name, encoding, thumb, D registers to print after)
        # vmull.s16 q14, d22, d0[0] -- d22 = lanes -1, 2, 0x7fff, -0x8000
        # against the broadcast 1, so the products are those values widened.
        ("vmull.s16 by scalar", "d6efc0ca", True, (28, 29)),
        # vmlsl.s16 q13, d24, d0[1]: q13 arrives holding the previous product.
        ("vmlsl.s16 by scalar", "d8efc8a6", True, (26, 27)),
        # vqrshrn.s32 d8, q14, #0xd
        ("vqrshrn.s32 #13", "93ef7c89", True, (8,)),
        # vqsub.u8 q11, q12, q11
        ("vqsub.u8", "f66248f3", False, (22, 23)),
        # vtst.32 q12, q13, q12
        ("vtst.32", "f8886af2", False, (24, 25)),
        # vshr.s32 q8, q8, #0x1f
        ("vshr.s32 #31", "7000e1f2", False, (16, 17)),
        # vorr.i32 q9, #0x3f000000
        ("vorr.i32 imm", "c3ef5f27", True, (18, 19)),
        # vst1.32 {d3[0]}, [r4]! then the memory it wrote
        ("vst1.32 one lane", "0d3884f4", False, (3,)),
        # vld2.32 {d2,d3,d4,d5}, [r5] -- the two-pass pairing
        ("vld2.32 four registers", "af2325f4", False, (2, 3, 4, 5)),
        # vld4.32 {d0,d2,d4,d6}, [r0]!
        ("vld4.32 strided", "8d0120f4", False, (0, 2, 4, 6)),
        # The structure forms that move one element per register, and the
        # ones that fill every lane from one. A fifth field names the base
        # register to print and how many bytes of memory, because the address
        # each leaves behind is half of what it does.
        # vst2.8 {d0[1],d1[1]}, [r0], r1
        ("vst2.8 one lane", "210180f4", False, (), (0, 8)),
        # vst4.32 {d4[1],d5[1],d6[1],d7[1]}, [r0]!
        ("vst4.32 one lane", "8d4b80f4", False, (), (0, 16)),
        # vld4.8 {d0[2],d1[2],d2[2],d3[2]}, [r0], r1
        ("vld4.8 one lane", "4103a0f4", False, (0, 1, 2, 3), (0, 8)),
        # vld2.32 {d0[],d1[]}, [r0]!
        ("vld2.32 to all lanes", "8d0da0f4", False, (0, 1), (0, 8)),
        # vld4.16 {d0[],d1[],d2[],d3[]}, [r0], r1
        ("vld4.16 to all lanes", "410fa0f4", False, (0, 1, 2, 3), (0, 8)),
        # vld3.32 {d0[1],d1[1],d2[1]}, [r0]
        ("vld3.32 one lane", "8f0aa0f4", False, (0, 1, 2), (0, 8)),
        # vld2.8 {d4[3],d5[3]}, [r0]
        ("vld2.8 one lane", "6f41a0f4", False, (4, 5), (0, 8)),
        # vst4.16 {d0,d1,d2,d3}, [r0]!
        ("vst4.16 interleaves", "4d0000f4", False, (), (0, 32)),
        # vst2.32 {d8[0],d10[0]}, [r0] -- every other register
        ("vst2.32 one lane spaced", "4f8980f4", False, (), (0, 8)),
    ]

    src = ['#include <stdio.h>', '#include "ios32/recompiler_runtime.h"', "",
           "uint8_t* ios32_guest_base;",
           "uint32_t ios32_mwatch_lo, ios32_mwatch_hi;",
           "unsigned long long ios32_fuel_outs;",
           "void ios32_mwatch_note(uint32_t a, unsigned n, uint64_t v) "
           "{ (void)a; (void)n; (void)v; }", ""]
    for i, (_name, enc, thumb, *_rest) in enumerate(cases):
        _instruction, rec = lower_one(enc, thumb)
        em = Emitter.__new__(Emitter)
        lines = em._body(0x1000, rec, 0, 0x10000, set()) or []
        src.append(f"static void t{i}(RecompilerCpu* c) {{")
        src += [f"  {ln}" for ln in lines]
        src.append("}")
    src.append("")
    src.append("int main(void) {")
    src.append("  static uint8_t memory[0x200];")
    src.append("  ios32_guest_base = memory;")
    for i, (_name, _enc, _thumb, regs, *extra) in enumerate(cases):
        base, nbytes = extra[0] if extra else (None, 8)
        src.append("  {")
        src.append("    RecompilerCpu c; memset(&c, 0, sizeof c);")
        # Every D register gets one of four patterns, so a case that reads the
        # wrong one reads something rather than zero.
        for k in range(32):
            src.append(f"    c.d[{k}] = 0x{_NEON_EXEC_D[k % 4]:016x}ull;")
        src.append("    for (int k = 0; k < 16; ++k) c.r[k] = 0x100;")
        src.append("    memset(memory, 0, sizeof memory);")
        for j, b in enumerate(_NEON_EXEC_MEMORY):
            src.append(f"    memory[0x100 + {j}] = 0x{b:02x};")
        src.append(f"    t{i}(&c);")
        src.append(f'    printf("{i}");')
        for r in regs:
            src.append(f'    printf(" %016llx", (unsigned long long)c.d[{r}]);')
        src.append('    printf(" |");')
        src.append(f"    for (int k = 0; k < {nbytes}; ++k) "
                   'printf(" %02x", memory[0x100 + k]);')
        if base is not None:
            src.append(f'    printf(" | r{base}=%x", c.r[{base}]);')
        src.append(r'    printf("\n");')
        src.append("  }")
    src.append("  return 0;")
    src.append("}")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "neon.c").write_text("\n".join(src) + "\n")
        r = subprocess.run(["cc", "-std=c11", "-O1", "-I", str(ROOT / "core/include"),
                            "-o", str(tmp / "neon"), str(tmp / "neon.c")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the emitted NEON compiles", r.stderr.strip()[-2000:], "")
            return
        out = subprocess.run([str(tmp / "neon")], capture_output=True, text=True)
        got = dict(line.split(" ", 1) for line in out.stdout.splitlines())

    def want(i, regs, memory="10 11 12 13 14 15 16 17", base=None):
        head = " ".join(f"{v:016x}" for v in regs)
        tail = (" " if head else "") + "| " + memory
        return head + tail + (f" | {base}" if base else "")

    # d22 is 0x00000010_fffffff0, i.e. the signed halfwords -16, -1, 16, 0,
    # and lane 0 of d0 is 0xffff, i.e. -1. Every product therefore fits a
    # halfword and the widening is invisible unless it is missing -- which is
    # the point of the next case.
    check("vmull.s16 by scalar widens every product",
          got["0"], want(0, [0x0000_0001_0000_0010, 0x0000_0000_FFFF_FFF0]))
    # d24 holds 0x7fff and -0x8000 against lane 1 of d0, which is 2, so two of
    # the four products need more than sixteen bits: 0xfffe and -0x10000. The
    # accumulator they are subtracted from is q13's arriving contents.
    check("vmlsl.s16 by scalar subtracts the widened product",
          got["1"], want(1, [0x0000_000C_FFFF_FFF2, 0x8000_FFFF_7FFF_0002]))
    # The four words of q14 rounded right thirteen places: 24 and 38 fit, while
    # -262140 and 37287 do not and clamp to the ends of a signed halfword.
    # Truncating instead of rounding would make the first 24 and the last 38
    # too, so the clamped pair is what proves the rounding term is there.
    check("vqrshrn.s32 #13 rounds, narrows and clamps",
          got["2"], want(2, [0x0026_7FFF_8000_0018]))
    # Byte by byte, six of the sixteen differences go under zero and stay
    # there. Wrapping would return 0x03, 0x01, 0xc1 and so on -- larger than
    # either input, which in a blend is a pixel brighter than both.
    check("vqsub.u8 clamps at zero",
          got["3"], want(3, [0x8000_7FEF_0000_000F, 0x0000_0000_0034_0001]))
    # 0x80000000 and 0x12340001 have no bit in common, so exactly one of the
    # four lanes comes back clear.
    check("vtst.32 answers with a full mask",
          got["4"], want(4, [0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_0000_0000]))
    # An arithmetic shift by 31 leaves each word as its own sign, so the result
    # is 0 or -1 and never 1.
    check("vshr.s32 #31 is a sign mask",
          got["5"], want(5, [0xFFFF_FFFF_0000_0000, 0x0000_0000_0000_0000]))
    # Three of the four lanes already have bits the immediate would set, and
    # they keep them: a lowering that read this as a move would leave every
    # lane holding 0x3f000000.
    check("vorr.i32 keeps the bits already there",
          got["6"], want(6, [0x3F00_0010_FFFF_FFF0, 0x7FFF_FFFF_BF00_0000]))
    # Lane 0 of d3 is 0x80000000, and it lands in the first four bytes of
    # memory with the four after it untouched.
    check("vst1.32 to one lane writes four bytes and no more",
          got["7"], want(7, [0x7FFF_FFFF_8000_0000], "00 00 00 80 14 15 16 17"))
    # Words 0x13121110, 0x17161514, ... de-interleaved: the first pass fills
    # d2 and d4, the second d3 and d5, so the pairs are not the adjacent ones.
    check("vld2.32 pairs d2 with d4 and d3 with d5",
          got["8"], want(8, [0x1B1A_1918_1312_1110, 0x2B2A_2928_2322_2120,
                             0x1F1E_1D1C_1716_1514, 0x2F2E_2D2C_2726_2524]))
    check("vld4.32 fills every other register",
          got["9"], want(9, [0x2322_2120_1312_1110, 0x2726_2524_1716_1514,
                             0x2B2A_2928_1B1A_1918, 0x2F2E_2D2C_1F1E_1D1C]))
    # Byte 1 of d0 and of d1, and then r1 (0x100) added to the base: the
    # register form of writeback, not the size of what was stored.
    check("vst2.8 to one lane writes a byte from each register",
          got["10"], want(10, [], "ff 00 12 13 14 15 16 17", "r0=200"))
    # The high words of d4 to d7, one after another, and the base moved past
    # all sixteen bytes.
    check("vst4.32 to one lane writes a word from each of four",
          got["11"], want(11, [], "ff 7f 00 80 00 c0 04 00 10 00 00 00 "
                                  "ff ff ff 7f", "r0=110"))
    # Bytes 0x10 to 0x13 land in byte 2 of d0 to d3, and every other byte of
    # those registers is what it was.
    check("vld4.8 to one lane leaves the other lanes alone",
          got["12"], want(12, [0x8000_7FFF_0010_FFFF, 0x0004_C000_1211_0001,
                               0x0000_0010_FF12_FFF0, 0x7FFF_FFFF_8013_0000],
                          base="r0=200"))
    check("vld2.32 to all lanes repeats each word",
          got["13"], want(13, [0x1312_1110_1312_1110, 0x1716_1514_1716_1514],
                          base="r0=108"))
    check("vld4.16 to all lanes repeats each halfword",
          got["14"], want(14, [0x1110_1110_1110_1110, 0x1312_1312_1312_1312,
                               0x1514_1514_1514_1514, 0x1716_1716_1716_1716],
                          base="r0=200"))
    check("vld3.32 to one lane fills the high words",
          got["15"], want(15, [0x1312_1110_0002_FFFF, 0x1716_1514_1234_0001,
                               0x1B1A_1918_FFFF_FFF0], base="r0=100"))
    check("vld2.8 to one lane starts at the register it names",
          got["16"], want(16, [0x8000_7FFF_1002_FFFF, 0x0004_C000_1134_0001],
                          base="r0=100"))
    # Halfword 0 of d0, d1, d2, d3, then halfword 1 of each, and so on.
    check("vst4.16 interleaves four registers",
          got["17"], want(17, [], "ff ff 01 00 f0 ff 00 00 02 00 34 12 ff ff "
                                  "00 80 ff 7f 00 c0 10 00 ff ff 00 80 04 00 "
                                  "00 00 ff 7f", "r0=120"))
    # d8 and then d10: a spacing of two read as one would store d9's word.
    check("vst2.32 to one lane honours the register spacing",
          got["18"], want(18, [], "ff ff 02 00 f0 ff ff ff", "r0=100"))


@tier("mac")
def check_fpwatch_names_the_births_as_it_always_did() -> None:
    """IOS32_FPWATCH's report is the Rust interpreter's, and is the lines the C++ printed, to the byte.

    The switch names the pc of each single that leaves any sane range from
    operands that were in it -- the first forty a scalar instruction makes
    and the first forty NEON makes in lane 0 -- and it was made in the C++
    interpreter: by fpScalar where it rounds a single, and by neonOpAll's
    per-lane loop, which every float instruction was sent down while the
    variable was set. It is made where a guest's records run now
    (rust/crates/ios32-interpreter/src/fpwatch.rs), from one bit of the run's
    flags tested where a single is made, and nothing is sent anywhere.

    **m32run --fpwatch-births** steps the records that decide what the lines
    are through the door one record of a guest goes through: each arithmetic
    instruction, the accumulator named for the forms that have one, the edge
    itself and one unit past it, an operand already out, a NaN made and one
    consumed, doubles, a product in lane 1 alone, a by-scalar operand, integer
    lanes, a pc of nought, and forty-four more of each kind. What it leaves on
    stderr is held to what the C++ left there for the same records, recorded
    when the C++ still made the report: C's %g of each number and %#x of the
    pc are part of that.
    """
    print("\nIOS32_FPWATCH names the births, in the lines it always did")
    watch = (ROOT / "rust/crates/ios32-interpreter/src/fpwatch.rs").read_text()
    vfp = (ROOT / "rust/crates/ios32-interpreter/src/vfp.rs").read_text()
    neon = (ROOT / "rust/crates/ios32-interpreter/src/neon.rs").read_text()
    src = read_source("core/src/interpreter.cpp")
    check("the report is made where a single is made, scalar and vector, behind one bit of the run's flags",
          ("        if fpwatch::watching(cx) {\n"
           "            fpwatch::scalar(cx, rec.opcode_number(), a, b, arith.accumulates().then_some(d), r);\n" in vfp,
           "    if fpwatch::watching(cx) {\n        fpwatch::vector(cx, rec.opcode_number(), simd::first_single(n), "
           "simd::first_single(m), simd::first_single(r));\n" in neon,
           "    cx.run_flags & RUN_FPWATCH != 0\n" in watch, "const RUN_FPWATCH: u8 = 1 << 3;\n" in watch,
           "    IOS32_INTERPRETER_FPWATCH = 1 << 3,\n" in (ROOT / "core/include/ios32/rust/interpreter.h").read_text()),
          (True, True, True, True, True))
    check("...the host asks the environment once a process and tells a run, and the C++ interpreter has no report "
          "of its own left",
          (src.count('getenv("IOS32_FPWATCH")'),
           "    static const bool fpwatch = getenv(\"IOS32_FPWATCH\") != nullptr;\n"
           "    return fpwatch ? IOS32_INTERPRETER_FPWATCH : 0;\n" in src,
           "fpwatch birth" in src, "fpwatch neon-birth" in src, "getenv" in watch + vfp + neon),
          (1, True, False, False, False))
    check("...forty of a kind, the kinds counted apart, a NaN neither a birth nor an operand out of range",
          ("const SAID: u32 = 40;\n" in watch, "const SANE: f32 = 1.0e9;\n" in watch,
           "static SCALAR_BIRTHS: AtomicU32 = AtomicU32::new(0);\nstatic VECTOR_BIRTHS: AtomicU32 = AtomicU32::new(0);\n"
           in watch, "    result.abs() > SANE && a.abs() <= SANE && b.abs() <= SANE\n" in watch),
          (True, True, True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    names = re.findall(r"^IR_OP\((\w+)\)", (ROOT / "core/include/ios32/ir_opcodes.def").read_text(), re.M)
    op = {name: names.index(name) for name in names}
    # What the C++ interpreter printed for the probe's records (2026-12-06, the commit before the
    # report moved), with each opcode's number put where its name is here.
    scalar = [("0x201000", "VMUL", "a=50000 b=40000 acc=0 -> 2e+09"),
              ("0x201000", "VADD", "a=9e+08 b=9e+08 acc=0 -> 1.8e+09"),
              ("0x201000", "VSUB", "a=-1e+09 b=1e+09 acc=0 -> -2e+09"),
              ("0x201abc", "VDIV", "a=1 b=0 acc=0 -> inf"),
              ("0x201abc", "VDIV", "a=-1 b=0 acc=0 -> -inf"),
              ("0x201abc", "VNMUL", "a=100000 b=100000 acc=0 -> -1e+10"),
              ("0x201abc", "VMLA", "a=1e+09 b=3 acc=1.5 -> 3e+09"),
              ("0x201abc", "VMLA", "a=2 b=3 acc=3e+09 -> 3e+09"),
              ("0x201abc", "VMLS", "a=1e+09 b=3 acc=-0.25 -> -3e+09"),
              ("0x201abc", "VNMLA", "a=1e+09 b=3 acc=123457 -> -3.00012e+09"),
              ("0x201abc", "VNMLS", "a=1e+09 b=3 acc=1e-05 -> 3e+09"),
              ("0x201abc", "VFMA", "a=1e+09 b=3 acc=0.0001 -> 3e+09"),
              ("0x201abc", "VFMS", "a=1e+09 b=3 acc=1.23457e+06 -> -2.99877e+09"),
              ("0x201abc", "VFNMA", "a=1e+09 b=3 acc=-0 -> -3e+09"),
              ("0x201abc", "VFNMS", "a=1e+09 b=3 acc=3.40282e+38 -> -3.40282e+38"),
              ("0x201abc", "VMUL", "a=1e+09 b=1e+09 acc=0 -> 1e+18"),
              ("0x201abc", "VMUL", "a=2 b=5e+08 acc=0 -> 1e+09"),
              ("0", "VADD", "a=1e+09 b=9e+08 acc=0 -> 1.9e+09")]
    vector = [("VN_MUL", "x=50000 y=40000 -> 2e+09"), ("VN_ADD", "x=9e+08 y=9e+08 -> 1.8e+09"),
              ("VN_SUB", "x=-1e+09 y=1e+09 -> -2e+09"), ("VN_MLA", "x=1e+09 y=3 -> 3e+09"),
              ("VN_MLS", "x=1e+09 y=3 -> -3e+09"), ("VN_FMA", "x=1e+09 y=3 -> 3e+09"),
              ("VN_FMS", "x=1e+09 y=3 -> -3e+09"), ("VN_MUL", "x=100000 y=100000 -> 1e+10"),
              ("VN_MUL", "x=100000 y=100000 -> 1e+10"), ("VN_MUL", "x=1e+09 y=1e+09 -> 1e+18")]
    # 50000 + i times 40000, as %g prints a single: six digits, and no trailing noughts.
    more = ["2e+09", "2.00004e+09", "2.00008e+09", "2.00012e+09", "2.00016e+09", "2.0002e+09", "2.00024e+09",
            "2.00028e+09", "2.00032e+09", "2.00036e+09", "2.0004e+09", "2.00044e+09", "2.00048e+09", "2.00052e+09",
            "2.00056e+09", "2.0006e+09", "2.00064e+09", "2.00068e+09", "2.00072e+09", "2.00076e+09", "2.0008e+09",
            "2.00084e+09", "2.00088e+09", "2.00092e+09", "2.00096e+09", "2.001e+09", "2.00104e+09", "2.00108e+09",
            "2.00112e+09", "2.00116e+09"]
    want = [f"ios32: fpwatch birth {i + 1} at {pc} op={op[name]} {said}" for i, (pc, name, said) in enumerate(scalar)]
    want += [f"ios32: fpwatch neon-birth {i + 1} at 0x203000 op={op[name]} lane=0 {said}"
             for i, (name, said) in enumerate(vector)]
    want += [f"ios32: fpwatch birth {len(scalar) + 1 + i} at 0x204000 op={op['VMUL']} a={50000 + i} b=40000 acc=0 "
             f"-> {more[i]}" for i in range(40 - len(scalar))]
    want += [f"ios32: fpwatch neon-birth {len(vector) + 1 + i} at 0x204000 op={op['VN_MUL']} lane=0 x={50000 + i} "
             f"y=40000 -> {more[i]}" for i in range(40 - len(vector))]
    r = subprocess.run([str(M32RUN), "--fpwatch-births"], capture_output=True, text=True,
                       env=dict(os.environ, IOS32_FPWATCH="1"))
    got = r.stderr.splitlines()
    check("eighty lines, forty of each kind, each the line the C++ printed for the record",
          (r.returncode, len(got), [(g, w) for g, w in zip(got, want) if g != w][:3], len(want)), (0, 80, [], 80))
    ran = r.stdout.splitlines()
    check("...every record of the probe ran, a hundred and thirty-one of them, and none stopped",
          (len(ran), [l for l in ran if " ran s0=" not in l]), (131, []))
    quiet = subprocess.run([str(M32RUN), "--fpwatch-births"], capture_output=True, text=True,
                           env={k: v for k, v in os.environ.items() if k != "IOS32_FPWATCH"})
    check("...and without the variable the same records leave the same registers and say nothing",
          (quiet.returncode, quiet.stderr, quiet.stdout == r.stdout), (0, "", True))


@tier("mac")
def check_float_comparisons_answer_by_spelling() -> None:
    """The vfp comparison helpers are predicates; libgcc's answer three ways.

    compiler-rt's __gedf2vfp is vcmp then movge r0,#1 / movlt r0,#0. Answered
    three ways, __gedf2vfp(1, 2) was -1 -- non-zero, so 1 >= 2 -- and
    __eqdf2vfp(1, 1) was 0, so no two equal doubles were equal.
    """
    print("\nfloat comparisons answer by spelling")
    cases = [
        ("___gedf2vfp", "1", "2", 0), ("___gedf2vfp", "2", "1", 1),
        ("___gedf2vfp", "2", "2", 1), ("___eqdf2vfp", "1", "1", 1),
        ("___eqdf2vfp", "1", "2", 0), ("___nedf2vfp", "1", "2", 1),
        ("___ltdf2vfp", "2", "1", 0), ("___ltdf2vfp", "1", "2", 1),
        ("___ledf2vfp", "nan", "1", 0), ("___nedf2vfp", "nan", "1", 1),
        ("___gtsf2vfp", "3", "2", 1), ("___unorddf2vfp", "nan", "0", 1),
        ("___gedf2", "1", "2", -1), ("___gedf2", "nan", "1", -1),
        ("___gtdf2", "nan", "1", -1), ("___ltdf2", "nan", "1", 1),
        ("___eqdf2", "1", "1", 0), ("___ledf2", "1", "2", -1),
        ("___unordsf2", "1", "nan", 1), ("___ltsf2", "2", "1", 1),
    ]
    argv = [a for c in cases for a in c[:3]]
    r = subprocess.run([str(M32RUN), "--floatcmp", *argv], capture_output=True, text=True)
    got = {}
    for line in r.stdout.splitlines():
        p = line.split("\t")
        if len(p) == 4:
            got[(p[0], p[1], p[2])] = int(p[3])
    for name, x, y, want in cases:
        check(f"{name}({x}, {y})", got.get((name, x, y)), want)
    src = read_source("core/src/bridge/libc_bridge.mm")
    interpreter_src = read_source("core/src/interpreter.cpp")
    check("...and both the bridge and the loop answer with it",
          ("ret32(cpu, static_cast<uint32_t>(floatCompare(kind, vfp, x, y)));" in src,
           "floatCompare(static_cast<FloatCmp>(at % 7), vfp, x, y));" in interpreter_src),
          (True, True))


@tier("anywhere")
def check_a_null_load_faults_for_a_mono_runtime() -> None:
    """A load from the null page faults for every guest, a runtime that turns faults into exceptions
    (SIGSEGV and SIGQUIT handlers, which is Mono) among them.

    A C# field read out of a null object and answered with the poison is passed
    on into a Unity icall; Mono sees the later fault in native code and aborts
    instead of throwing NullReferenceException. The fault was this runtime's
    alone -- the pair of handlers switched it on -- and a device's for every
    guest: now it is every guest's, from the start, of every form of load.
    """
    print("\na null load faults for a Mono runtime")
    interpreter = read_source("core/src/interpreter.cpp")
    transfer = (ROOT / "rust/crates/ios32-interpreter/src/transfer.rs").read_text()
    check("the load path faults below 0x1000 while the switch is on -- every load, of the lowest address it "
          "reads, before anything is read -- and the fault is landed through the host fault's own jump, with "
          "the address the interpreter said",
          ("    addr < 0x1000 && unsafe { cx.null_page_faults.read_volatile() } != 0\n" in transfer,
           "    if is_load && null_page_fault(cx, addr) {\n        cx.fault_addr = addr;\n"
           "        return Err(Leave::NullPage);\n" in transfer,
           "        if (r == IOS32_RUN_NULL_FAULT) g_fault_addr = fault_addr_;\n        g_fault_armed = 0;\n"
           "        _longjmp(g_fault_jmp, 1);\n" in interpreter,
           "            g_fault_addr = fault_addr_;\n            [[fallthrough]];\n        case IOS32_STEP_FAULT:\n"
           in interpreter,
           "    const bool* null_page_faults_ = &detail::g_null_page_faults;\n"
           in read_source("core/include/ios32/cpu.h")),
          (True, True, True, True, True))


@tier("anywhere")
def check_the_profiler_bounds_what_it_leaves() -> None:
    """643 MB of snapshots filled the phone and failed the next install.

    IOS32_PC_PROFILE writes one line per IR record the guest has reached, which on
    a Unity game is three megabytes and climbing, and nothing ever removed one.
    A long instrumented run left a hundred and forty of them in the app's
    container: `Insufficient storage ... AdditionalDiskSpaceRequired = 2595287'
    on the next install, from a diagnostic, on a device with a quarter of a
    terabyte.

    Two things were missing and both are cheap. The newest cap: past
    IOS32_PC_PROFILE_KEEP snapshots each dump unlinks the oldest that is not the
    baseline, so a run of any length costs the same disk. And the sweep at
    arming: numbering restarts at zero every launch, so without it a short run
    over a long one leaves the long one's tail -- which is the large part --
    in place for ever.

    Snapshot zero survives both, because two snapshots subtract to a window and
    the two that are wanted are almost always the beginning and just now.
    """
    print("\nthe profiler bounds what it leaves")
    src = read_source("core/src/interpreter.cpp")
    check("how many snapshots are kept is a knob with a floor",
          "uint32_t pcProfileKeep() {" in src
          and 'getenv("IOS32_PC_PROFILE_KEEP")' in src
          and "return want >= 2 ? (uint32_t)want : 32u;" in src, True)
    dump = src[src.index("void pcProfileDump(uint32_t n_code) {"):]
    dump = dump[:dump.index("\n}\n")]
    # After the increment, so the arithmetic is over the count of snapshots
    # that exist and not the index just written.
    check("...and a dump drops the oldest once there are more than that",
          "if (pc_profile_seq > keep) {" in dump
          and 'snprintf(path, sizeof path, "%s.%u", pc_profile_path,'
              " pc_profile_seq - keep);" in dump
          and "remove(path);" in dump, True)
    # The baseline: with keep=32, the first removal happens at seq 33 and takes
    # snapshot 1. Nothing ever computes 0.
    check("...never the baseline",
          dump.index("++pc_profile_seq;") < dump.index("if (pc_profile_seq > keep)"), True)
    stale = src[src.index("void pcProfileClearStale() {"):]
    stale = stale[:stale.index("\n}\n")]
    check("a previous run's snapshots are swept when the counting arms",
          "static bool done = false;" in stale
          and "if (done || !pc_profile_path) return;" in stale, True)
    # A run of absences, not the first one: the cap above takes the middle out
    # of the previous run's numbering, so stopping at the first gap would leave
    # everything past it.
    check("...past the holes the cap itself leaves",
          "for (uint32_t i = 0; missing < 16; ++i) {" in stale
          and "if (remove(path) != 0) ++missing;" in stale
          and "else missing = 0;" in stale, True)
    # Both arming sites, because the self-armed profiler writes to the same
    # prefix and would otherwise add to whatever was already there.
    check("...at both of the places the counting can arm",
          src.count("pcProfileClearStale();\n        pc_profile_counts =") == 2, True)


@tier("anywhere")
def check_a_comparator_is_entered_by_its_pointer() -> None:
    """A sort comparator is entered in the instruction set its pointer names.

    A guest can hand qsort an ARM comparator in a Thumb-heavy image;
    entered by address, on the map's guess, it ran as Thumb.
    """
    print("\na comparator is entered by its pointer")
    interpreter = read_source("core/src/interpreter.cpp")
    fn = interpreter[interpreter.index("StopReason Interpreter::callPointer("):]
    fn = fn[:fn.index("\n}\n")]
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("callPointer names the set from bit 0, and the sorts use it",
          ("want_mode_ = modeOfTarget(ptr);" in fn,
           "const bool by_pointer = std::exchange(t_call_by_pointer, false);" in src,
           src.count("GuestCalls calls(*this, compar, /*by_pointer=*/true, &why);"),
           "r = by_pointer ? nested.callPointer(addr, core, kGuestSlice)" in src,
           "callGuest(compar & ~1u" in src),
          (True, True, 2, True, False))


@tier("anywhere")
def check_a_hot_report_reads_its_own_array() -> None:
    """The self-armed hot report reads the counts only at their own length.

    The array is the process's, sized for whichever image armed it; read and
    cleared at another context's code length it ran off its end, and a guest's
    long Swift call took the launcher down in reportHotRecords.
    """
    print("\na hot report reads its own array")
    src = read_source("core/src/interpreter.cpp")
    fn = src[src.index("void Interpreter::noteSelfProfile() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("noteSelfProfile reports and clears only an array made for this code",
          "if (pc_profile_counts && pc_profile_for == code_count_) {" in fn, True)


def _an_arm_leaf_after_a_line(after_a_call: bool):
    """X, an ARM leaf `ldr r0, [pc, #0]; bx lr; .word 42` whose first word is
    `movs r0, r0; b 0x4bc back` as Thumb, into a line of nops; named Thumb by
    a `bl` nothing takes and reached by `blx r4` with an even pointer. With
    `after_a_call` the instruction in front of the `b`'s target is a `bl`.
    Answers the walk's reading of X, of the target and of what is in front of
    it, and what building and running the image said."""

    def thumb_bl(at: int, to: int) -> bytes:
        off = to - (at + 4)
        s = 1 if off < 0 else 0
        v = off & 0x1FFFFFF
        j1 = (~(((v >> 23) & 1) ^ s)) & 1
        j2 = (~(((v >> 22) & 1) ^ s)) & 1
        return struct.pack("<HH", 0xF000 | (s << 10) | ((v >> 12) & 0x3FF),
                           0xD000 | (j1 << 13) | (j2 << 11) | ((v >> 1) & 0x7FF))

    def thumb_beq_w(at: int, to: int) -> bytes:
        off = to - (at + 4)
        return struct.pack("<HH", 0xF000 | ((off >> 12) & 0x3F), 0x8000 | ((off >> 1) & 0x7FF))

    leaf, t_fn = 0x1E0C, 0x1940
    back = leaf - 0x4BC
    code = bytearray(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "0000a0e3"      # 0x1904 mov r0, #0
        "0c0000fa"      # 0x1908 blx T, which returns at once
        "1e0ca0e3"      # 0x190c mov r0, #0x1e00
        "0c0080e3"      # 0x1910 orr r0, r0, #0x0c  -> X, even
        "0040a0e1"      # 0x1914 mov r4, r0
        "34ff2fe1"      # 0x1918 blx r4
        "2a0050e3"      # 0x191c cmp r0, #42
        "1080bd08"      # 0x1920 popeq {r4, pc}
        "f000f0e7"))    # 0x1924 udf
    code += b"\x00\xbf" * ((t_fn - 0x1900 - len(code)) // 2)
    code += bytes.fromhex("0028")                  # T: cmp r0, #0
    code += thumb_beq_w(t_fn + 2, leaf - 4)        # beq.w to its bx lr
    code += thumb_bl(t_fn + 6, leaf)               # bl X -- never taken
    if after_a_call:
        code += b"\x00\xbf" * ((back - 4 - 0x1900 - len(code)) // 2)
        code += thumb_bl(back - 4, leaf - 4)       # bl the bx lr: returns to `back`
    code += b"\x00\xbf" * ((leaf - 4 - 0x1900 - len(code)) // 2)
    code += bytes.fromhex("7047" "00bf")           # bx lr; nop
    code += bytes.fromhex(
        "00009fe5"      # X: ldr r0, [pc, #0] (as Thumb: movs r0, r0; b X-0x4bc)
        "1eff2fe1"      # bx lr
        "2a000000")     # 42
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    blob[0x900:0x900 + len(code)] = code
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, len(code))
    blob = bytes(blob)
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    walked = (cm.thumb_at.get(leaf), leaf in cm.unverified, cm.thumb_at.get(back),
              cm.thumb_at.get(back - 4 if after_a_call else back - 2))
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "leaf.bin", Path(tmp) / "leaf.i32"
        src.write_bytes(blob)
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        return walked, (built.returncode, m.group(1) if m else out[-400:],
                        "lowered 2 ARM instructions at 0x1e0c" in out)


@tier("mac")
def check_an_arm_leaf_the_walk_read_into_a_line_is_given_up() -> None:
    """An ARM leaf reached by pointer, which the walk read as Thumb that
    branches back into the middle of another function, runs as ARM.

    The walk took the word after a Thumb function's literal pool for more
    Thumb. An audio queue property listener there can be an ARM leaf --
    `ldr r3, =k; cmp r2, r3; bxne lr; ...` -- with no `push {..., lr}` and no
    thunk's shape, and the walk's reading of it, `adds; b`, decodes cleanly,
    so neither existing test gave the pointer's word its way: it ran as Thumb
    into the middle of an unzip method and read through a null. A `b` back to
    an instruction the walk's own straight line falls into is no function's
    reading. Here: X is `ldr r0, [pc, #0]; bx lr; .word 42`, its first word
    `b` 0x4bc back as Thumb into a line of nops, named Thumb by a `bl` nothing
    takes and reached by `blx r4` with an even pointer.
    """
    print("\nan ARM leaf the walk read into a line is given up")
    walked, ran = _an_arm_leaf_after_a_line(after_a_call=False)
    check("an ARM leaf a Thumb `bl` names is the walk's Thumb, branching into a line of it",
          walked, (True, False, True, True))
    check("...and is given up to the `blx r4` that names ARM, its reading being no function's",
          ran, (0, "returned", True))


@tier("mac")
def check_an_arm_leaf_the_walk_read_into_a_calls_return_is_given_up() -> None:
    """The same leaf where the walk's `b` lands on the instruction after a
    call, which is the middle of a function as much as any other.

    A sort comparator -- `ldr r0, [r0, #0xb8]; ldr r1, [r1, #0xb8];
    cmp r0, r1; movhs r0, #0; movlo r0, #1; bx lr`, after a Thumb function's
    literal pool and reached only through the sort's `blx r5` -- read as
    `lsls r0, r7, #2; b` to the instruction after a `bl` in another function.
    A record that is a call was counted with the branches and returns nothing
    falls out of, so the leaf was refused and ran as Thumb: the other function
    went on with the comparator's registers and a frame that was not its own,
    and faulted. The instruction after a call is reached by the callee's
    return, and the walk's line goes on through it as through any other. Here
    the nop in front of the `b`'s target is a `bl` of T's own `bx lr`.
    """
    print("\nan ARM leaf the walk read into a call's return is given up")
    walked, ran = _an_arm_leaf_after_a_line(after_a_call=True)
    check("the walk's Thumb reading of an ARM leaf branches to the instruction after a `bl`",
          walked, (True, False, True, True))
    check("...and is given up to the `blx r4` that names ARM all the same",
          ran, (0, "returned", True))


# One load or store, the ARM word and the Thumb-2 pair that spell it, whether
# the record keeps a write-back, and what r0, r1, r2 and the word at +16 are
# afterwards. Entered with every base at B, where the words 0x600df00d,
# 0x8899aaf7, 0x11223344 and 0x55667788 are, 0x0badc0de before them; an index
# register holds four. A number is a value and a string an offset from B.
_LOAD_BASE_CASES = [
    # A load into its own base register: what was loaded, never the base.
    ("ldr r0, [r0], #0",       0xe4900000, 0xf8500b00, False, (0x600df00d, "+0", "+0", 0)),
    ("ldrb r0, [r0], #0",      0xe4d00000, 0xf8100b00, False, (0x0d, "+0", "+0", 0)),
    ("ldr r0, [r0, #0]!",      0xe5b00000, 0xf8500f00, False, (0x600df00d, "+0", "+0", 0)),
    ("ldr r0, [r0], #4",       0xe4900004, 0xf8500b04, False, (0x600df00d, "+0", "+0", 0)),
    ("ldr r0, [r0, #4]!",      0xe5b00004, 0xf8500f04, False, (0x8899aaf7, "+0", "+0", 0)),
    ("ldr r0, [r0], #-4",      0xe4100004, 0xf8500904, False, (0x600df00d, "+0", "+0", 0)),
    ("ldrh r0, [r0], #2",      0xe0d000b2, 0xf8300b02, False, (0xf00d, "+0", "+0", 0)),
    ("ldrsb r0, [r0, #1]!",    0xe1f000d1, 0xf9100f01, False, (0xfffffff0, "+0", "+0", 0)),
    ("ldrsh r0, [r0], #2",     0xe0d000f2, 0xf9300b02, False, (0xfffff00d, "+0", "+0", 0)),
    ("ldr r0, [r0], r1",       0xe6900001, None,       False, (0x600df00d, 4, "+0", 0)),
    ("ldr r0, [r0, r1]!",      0xe7b00001, None,       False, (0x8899aaf7, 4, "+0", 0)),
    ("ldrd r0, r1, [r0], #8",  0xe0c000d8, 0xe8f00102, False, (0x600df00d, 0x8899aaf7, "+0", 0)),
    ("ldrd r0, r1, [r1], #8",  0xe0c100d8, 0xe8f10102, False, (0x600df00d, 0x8899aaf7, "+0", 0)),
    ("ldrd r0, r1, [r1, #8]!", 0xe1e100d8, 0xe9f10102, False, (0x11223344, 0x55667788, "+0", 0)),
    # A base of its own is stepped as it always was.
    ("ldr r0, [r1], #4",       0xe4910004, 0xf8510b04, True, (0x600df00d, "+4", "+0", 0)),
    ("ldr r0, [r1, #4]!",      0xe5b10004, 0xf8510f04, True, (0x8899aaf7, "+4", "+0", 0)),
    ("ldrb r0, [r1], #1",      0xe4d10001, 0xf8110b01, True, (0x0d, "+1", "+0", 0)),
    ("ldrd r0, r1, [r2], #8",  0xe0c200d8, 0xe8f20102, True, (0x600df00d, 0x8899aaf7, "+8", 0)),
    # A store of the base through itself writes the old base and leaves the new.
    ("str r0, [r0, #16]!",     0xe5a00010, 0xf8400f10, True, ("+16", "+0", "+0", "+0")),
    ("str r0, [r0], #16",      0xe4800010, 0xf8400b10, True, ("+16", "+0", "+0", 0)),
]


@tier("local")
def check_a_load_into_its_own_base_keeps_what_it_loaded() -> None:
    """`ldr r0, [r0], #4` leaves the word in r0, not the base plus four.

    A load with write-back names its base register twice when the destination
    is the base: once as where the word goes and once as the pointer to step.
    The architecture leaves the outcome open and compilers wrote it anyway --
    `ldrne r5, [r5], #0` is a conditional dereference in place -- and the
    processors that ran it left the word. Every engine here wrote the base back
    after the load, so the register ended as the address it started with, and
    a pointer the code had just followed read as a pointer to itself.

    The lowering takes the write-back off such a record, so the interpreter,
    the JIT and the recompiler have nothing to order. Checked three ways: what
    both lowerings say of each encoding, what the interpreter and the JIT leave
    in the registers (m32run --loadbase), and what the recompiler's C leaves.
    A load with a base of its own and a store are beside each, unchanged.
    """
    print("\na load into its own base register")
    from tools.m32.recompiler import Emitter  # noqa: PLC0415

    def encodings(arm, thumb):
        out = [("arm", arm.to_bytes(4, "little").hex(), False)]
        if thumb is not None:
            out.append(("thumb", ((thumb >> 16).to_bytes(2, "little") +
                                  (thumb & 0xFFFF).to_bytes(2, "little")).hex(), True))
        return out

    # ---- what the record says, from both lowerings
    def cxx_writeback(hexbytes: str, thumb: bool):
        out = subprocess.run([str(M32RUN), "--lower-bytes", hexbytes,
                              "thumb" if thumb else "arm"],
                             capture_output=True, text=True).stdout
        m = re.search(r"op (\d+) rd (\d+) rn (\d+) .* flags (0x[0-9a-f]+)", out)
        return m and (int(m[1]), int(m[2]), int(m[3]),
                      bool(int(m[4], 16) & irmod.IF_WRITEBACK))

    py_wrong, cxx_wrong, spelled = [], [], []
    for text, arm, thumb, writeback, _after in _LOAD_BASE_CASES:
        for mode, hexbytes, is_thumb in encodings(arm, thumb):
            instruction, rec = lower_one(hexbytes, is_thumb)
            # capstone writes a Thumb displacement in hex where ARM's is decimal.
            said = f"{instruction.mnemonic} {instruction.op_str}"
            if re.sub(r"#(-?)0x([0-9a-f]+)", lambda m: f"#{m[1]}{int(m[2], 16)}", said) != text:
                spelled.append((mode, text, said))
            if bool(rec.flags & irmod.IF_WRITEBACK) != writeback:
                py_wrong.append((mode, text))
            if cxx_writeback(hexbytes, is_thumb) != (rec.op, rec.rd, rec.rn, writeback):
                cxx_wrong.append((mode, text))
    check("each encoding is the instruction it is named as", spelled, [])
    check("the Python lowering keeps a write-back only where the base is not the destination",
          py_wrong, [])
    check("...and the C++ lowering the same", cxx_wrong, [])
    # The conditional form compilers wrote, with nothing to add to the base.
    instruction, rec = lower_one("00509514", thumb=False)
    check("`ldrne r5, [r5], #0` is a load from r5 into r5 and nothing else",
          (f"{instruction.mnemonic} {instruction.op_str}", rec.rd, rec.rn, rec.imm,
           bool(rec.flags & irmod.IF_WRITEBACK), cxx_writeback("00509514", False)),
          ("ldrne r5, [r5], #0", 5, 5, 0, False, (irmod.OP["LDR"], 5, 5, False)))
    # A block load is not this rule: with the base in its list and a
    # write-back the processors did not agree with each other, so what the
    # record says is what it said.
    instruction, rec = lower_one("0300b0e8", thumb=False)  # ldm r0!, {r0, r1}
    check("a block load with its base in the list is lowered as it was",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK)), ("ldm", True))
    instruction, rec = lower_one("03c8", thumb=True)       # ldm r0, {r0, r1}
    check("...and the short Thumb one has no write-back to begin with",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK)), ("ldm", False))

    def after(values, base: int):
        return tuple((base + int(v)) & 0xFFFFFFFF if isinstance(v, str) else v
                     for v in values)

    # ---- the interpreter and the JIT
    if not PRIMARY_IMAGE.exists():
        check("the load probe's app is staged", False, True)
    else:
        # The interpreter's lines are m32run's. The JIT's are m32run-jit's, the
        # one binary the JIT is in, and that binary has to be the tree's.
        check("build/m32run-jit is there and no older than what it is built from",
              m32run_jit_is_stale(), "")
        got = {}
        compiled = {}
        base = 0
        for binary, engine in ((M32RUN, "interpreter"), (M32RUN_JIT, "the JIT")):
            if not binary.exists():
                continue
            r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--classes", "0", "--loadbase"],
                               capture_output=True, text=True)
            if r.returncode != 0:
                raise SystemExit(f"{binary.name} --loadbase failed:\n{r.stdout}\n{r.stderr}")
            out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
            m = re.search(r"(?m)^  the words are at (0x[0-9a-f]+)$", out)
            base = int(m[1], 16) if m else 0
            for m in re.finditer(r"(?m)^  (interpreter|jit) (arm|thumb) (.*): (\S+) r0 (\S+) r1 (\S+) "
                                 r"r2 (\S+), \[\+16\] (\S+)$", out):
                if (m[1] == "interpreter") == (engine == "interpreter"):
                    got[(engine, m[2], m[3])] = (m[4],) + tuple(int(v, 16) for v in m.groups()[4:])
            if engine == "interpreter":
                check("m32run has no JIT to run them by", "  jit " in out, False)
            else:
                check("m32run-jit runs them by its JIT, which is there", ("  jit " in out, "jit unavailable" in out),
                      (True, False))
                m = re.search(r"the jit compiled (\d+) instruction\(s\) and left (\d+) to", out)
                compiled[engine] = m and (int(m[1]), int(m[2]))
        # Each routine is the access and its return, and the JIT compiles both:
        # the doubleword loads too, since unit 7g of its plan took them (they were
        # the interpreter's until then, and their returns were not).
        total = sum(len(encodings(a, t)) for _text, a, t, *_ in _LOAD_BASE_CASES)
        for engine in ("interpreter", "the JIT"):
            name = "the interpreter" if engine == "interpreter" else engine
            wrong = []
            count = 0
            for text, arm, thumb, _wb, values in _LOAD_BASE_CASES:
                for mode, _hex, _t in encodings(arm, thumb):
                    count += 1
                    if got.get((engine, mode, text)) != ("returns",) + after(values, base):
                        wrong.append((mode, text, got.get((engine, mode, text))))
            check(f"{name} leaves what each of {count} instructions should", wrong, [])
            if engine != "interpreter":
                check(f"...and {engine} compiled every one, the doubleword loads among them",
                      compiled.get(engine), (2 * total, 0))

    # ---- the recompiler's C
    src = ['#include <stdio.h>', '#include "ios32/recompiler_runtime.h"', "",
           "uint8_t* ios32_guest_base;",
           "uint32_t ios32_mwatch_lo, ios32_mwatch_hi;",
           "unsigned long long ios32_fuel_outs;",
           "void ios32_mwatch_note(uint32_t a, unsigned n, uint64_t v) "
           "{ (void)a; (void)n; (void)v; }", ""]
    runs = []
    for text, arm, thumb, _wb, values in _LOAD_BASE_CASES:
        for mode, hexbytes, is_thumb in encodings(arm, thumb):
            _instruction, rec = lower_one(hexbytes, is_thumb)
            em = Emitter.__new__(Emitter)
            lines = em._body(0x1000, rec, 0, 0x10000, set()) or []
            src.append(f"static void t{len(runs)}(RecompilerCpu* c) {{")
            src += [f"  {ln}" for ln in lines]
            src.append("}")
            runs.append((mode, text, values, bool(lines)))
    words = (0x0BADC0DE, 0x600DF00D, 0x8899AAF7, 0x11223344, 0x55667788, 0)
    src += ["", "int main(void) {", "  static uint32_t memory[0x80];",
            "  ios32_guest_base = (uint8_t*)memory;"]
    for i, (_mode, _text, values, _emitted) in enumerate(runs):
        src.append("  {")
        src.append("    RecompilerCpu c; memset(&c, 0, sizeof c);")
        src.append("    memset(memory, 0, sizeof memory);")
        for j, w in enumerate(words):
            src.append(f"    memory[0x3f + {j}] = 0x{w:08x}u;")
        # An index register holds four, as the table says; a base holds B.
        r1 = 4 if values[1] == 4 else 0x100
        src.append(f"    c.r[0] = 0x100; c.r[1] = {r1}; c.r[2] = 0x100;")
        src.append(f"    t{i}(&c);")
        src.append(f'    printf("{i} %x %x %x %x\\n", c.r[0], c.r[1], c.r[2], memory[0x44]);')
        src.append("  }")
    src += ["  return 0;", "}"]
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "loads.c").write_text("\n".join(src) + "\n")
        r = subprocess.run(["cc", "-std=c11", "-O1", "-I", str(ROOT / "core/include"),
                            "-o", str(tmp / "loads"), str(tmp / "loads.c")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the emitted loads compile", r.stderr.strip()[-2000:], "")
            return
        out = subprocess.run([str(tmp / "loads")], capture_output=True, text=True)
        got = {int(line.split()[0]): tuple(int(v, 16) for v in line.split()[1:])
               for line in out.stdout.splitlines()}
    check("the recompiler emits every one of them",
          [(mode, text) for mode, text, _v, emitted in runs if not emitted], [])
    check(f"...and its C leaves what each of {len(runs)} instructions should",
          [(mode, text, got.get(i)) for i, (mode, text, values, _e) in enumerate(runs)
           if got.get(i) != after(values, 0x100)], [])


@tier("mac")
def check_the_interpreter_begins_with_the_state_the_rust_loop_shares() -> None:
    """An Interpreter begins with an Ios32Interpreter, and three things hold the two layouts together.

    The interpreter's loop moves to Rust over state both sides read and write
    in place: `Ios32Interpreter` of core/include/ios32/rust/interpreter.h, which is the
    register file -- CpuState, 432 bytes, as compiled code has always shared
    it -- and after it the fetch cache, the counters and the stop. The class
    keeps its shape, so nothing that uses one changes: its members are the
    struct's fields, first in the object and in the struct's order, which the
    constructor holds with a static_assert a field. `rust/crates/ios32-interpreter`
    has the same structs, and **m32run --interpreter-format** prints every size and
    offset the library was built with beside the header's.
    """
    print("\nan interpreter begins with the state the Rust loop shares")
    header = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    body = header[header.index("typedef struct Ios32Interpreter {"):header.index("} Ios32Interpreter;")]
    fields = re.findall(r"^    [^/\n]*?\b(\w+);$", body, re.M)
    check("the header's struct is the register file and forty-one fields after it: what a JIT's slices over "
          "the state came to, the word that says which JIT has seen the interpreter's kind, and after them the "
          "imports the loop answers itself -- the table, the stubs, the counts, the memory's question and the "
          "host's own arrival",
          (fields[0], len(fields), fields[32:34], fields[-2:]),
          ("cpu", 42, ["tally", "jit_seen"], ["region_end", "arrive_host"]))
    cpu_h = read_source("core/include/ios32/cpu.h")
    block = cpu_h[cpu_h.index("class Interpreter {\n"):cpu_h.index("    // ---- the end of the shared state")]
    members = [m for line in re.findall(r"^    (?!//)[^\n]*;$", block, re.M)
               for m in re.findall(r"(\w+_)(?: = [^,;]+)?[,;]", line)]
    check("the class begins with those members, in that order, before anything else",
          ([m.rstrip("_") for m in members],
           cpu_h.index("class Interpreter {\n") < cpu_h.index("    CpuState cpu_;\n") < cpu_h.index("public:")),
          (fields, True))
    src = read_source("core/src/interpreter.cpp")
    held = re.findall(r"^    IOS32_SHARED\((\w+), (\w+)\);$", src, re.M)
    check("the constructor holds every one of them to the header's offset and size",
          ([f for _m, f in held], [m for m, _f in held] == members,
           "offsetof(Interpreter, member) == offsetof(Ios32Interpreter, field) &&" in src,
           "static_assert(offsetof(Interpreter, arrive_host_) + sizeof(arrive_host_) == sizeof(Ios32Interpreter),"
           in src),
          (fields, True, True, True))
    check("...and the register file to Ios32Cpu's",
          ("static_assert(sizeof(CpuState) == sizeof(Ios32Cpu) && alignof(CpuState) == alignof(Ios32Cpu)," in cpu_h,
           len(re.findall(r"offsetof\(CpuState, (\w+)\) == offsetof\(Ios32Cpu, \1\)", cpu_h))),
          (True, 16))
    state = (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text()
    rust = state[state.index("pub struct Interpreter {"):]
    rust = re.findall(r"^    pub (\w+):", rust[:rust.index("}\n")], re.M)
    check("the Rust struct has the same fields in the same order", rust, fields)
    ops = (ROOT / "rust/crates/ios32-ir/src/opcodes.rs").read_text()
    names = re.findall(r"^IR_OP\((\w+)\)", (ROOT / "core/include/ios32/ir_opcodes.def").read_text(), re.M)
    listed = re.findall(r'^    (\w+) = "(\w+)",$', ops[ops.index("ops! {\n"):], re.M)
    check("...and the opcode numbers of ir_opcodes.def, held to the file as the crate that has them is compiled",
          ([name for _variant, name in listed] == names,
           all(variant.lower() == name.replace("_", "").lower() for variant, name in listed),
           "#[repr(u16)]" in ops and "pub enum Op {\n            $($variant,)+\n        }" in ops,
           'const _: () = assert!(list_is_the_files(), "opcodes.rs is not core/include/ios32/ir_opcodes.def");' in ops),
          (True, True, True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    r = subprocess.run([str(M32RUN), "--interpreter-format"], capture_output=True, text=True)
    rows = [line.split("\t") for line in r.stdout.splitlines()]
    check("the library's sizes and offsets are the header's",
          (r.returncode, [row[0] for row in rows],
           [row[0] for row in rows if row[1].split()[1] != row[2].split()[1]]),
          (0, ["cpu_size", "record_size", "interpreter_size", "check_size", "op_count", "cpu.d", "cpu.fpscr", "cpu.ge"]
           + fields[1:], []))
    check("...432 bytes of registers, a record of 16, and the window's base right after the registers",
          [row[1] for row in rows if row[0] in ("cpu_size", "record_size", "base")],
          ["rust 432", "rust 16", "rust 432"])


@tier("mac")
def check_the_two_sides_of_the_interpreter_are_compiled_against_one_layout() -> None:
    """A program and the library it links cannot be of two layouts of the interpreter's state: neither compiles.

    The Rust interpreter runs on the first 880 bytes of an ios32::Interpreter,
    and what said the two sides agreed about those bytes was a question asked
    as a process started (rust_loop_fits_): where the library said another
    layout, every record went to the C++ interpreter instead. There is no
    C++ interpreter to go to. So the layout is said once, in numbers --
    core/include/ios32/rust/interpreter_layout.def, a line a struct's size and a
    line a field's offset and size -- and both sides are compiled against it.
    The header includes the list under macros that make each line a
    static_assert on its own structs. The crate reads the list as text while
    it is compiled and holds it, line for line, to a table made of size_of
    and offset_of over its structs, every field of which is in a pattern that
    names them all. A struct changed on one side alone does not compile
    there; the list changed to match does not compile on the other. A tree
    that builds is one layout.

    What compiling cannot see is a library from another tree linked into
    this program. That is refused as the process starts, in one sentence
    that names both layouts (Interpreter::layoutRefusal), and the process
    ends there.
    """
    print("\nthe two sides of the interpreter are compiled against one layout")
    header = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    listing = (ROOT / "core/include/ios32/rust/interpreter_layout.def").read_text()
    rows = re.findall(r"(?m)^IOS32_LAYOUT_(SIZE|FIELD)\((\w+), (?:(\w+), (\d+), )?(\d+)\)$", listing)
    fields = {}
    for kind, struct, field_name, _offset, _size in rows:
        fields.setdefault(struct, [])
        if kind == "FIELD":
            fields[struct].append(field_name)

    def declared(struct: str) -> list[str]:
        """The members of one of the header's structs, in order."""
        head = "typedef struct %s {" % struct
        body = header[header.index(head) + len(head):header.index("} %s;" % struct)]
        body = re.sub(r"//[^\n]*", "", body)
        body = re.sub(r"(?s)struct \{.*?\}", "struct", body)   # the stores of a check
        names = []
        for decl in body.split(";"):
            decl = " ".join(decl.split())
            if not decl:
                continue
            pointer = re.search(r"\(\*(\w+)\)", decl)
            names += [pointer[1]] if pointer else [re.search(r"(\w+)(?:\[[^\]]*\])?$", piece.strip())[1]
                                                   for piece in decl.split(",")]
        return names

    structs = ("Ios32Cpu", "Ios32Interpreter", "Ios32Tally", "Ios32InterpreterHost", "Ios32Standin",
               "Ios32InterpreterCheck", "Ios32StubSection", "Ios32ImportTable")
    check("the list is every line a macro call the two sides read: eight structs, each with its size and then "
          "every field it has, in the header's order",
          ([l for l in listing.splitlines() if l and not l.startswith("//")
            and not re.fullmatch(r"IOS32_LAYOUT_(?:SIZE\(\w+, \d+|FIELD\(\w+, \w+, \d+, \d+)\)", l)],
           list(fields), [kind for kind, *_ in rows].count("SIZE"),
           {s: fields.get(s) == declared(s) for s in structs}, [len(fields[s]) for s in structs]),
          ([], list(structs), 8, {s: True for s in structs}, [21, 42, 20, 4, 2, 3, 5, 5]))
    check("the header is compiled against it: each line a static_assert on the header's own struct",
          ("#define IOS32_LAYOUT_SIZE(S, BYTES) \\\n"
           '    static_assert(sizeof(S) == BYTES, #S " is not the size ios32/rust/interpreter_layout.def gives it");\n'
           in header,
           "    static_assert(offsetof(S, F) == OFFSET && sizeof(S::F) == BYTES,         \\\n" in header,
           '#include "ios32/rust/interpreter_layout.def"\n#undef IOS32_LAYOUT_SIZE\n#undef IOS32_LAYOUT_FIELD\n' in header,
           header.index("} Ios32InterpreterCheck;") < header.index('#include "ios32/rust/interpreter_layout.def"')),
          (True, True, True, True))
    layout = (ROOT / "rust/crates/ios32-interpreter/src/layout.rs").read_text()
    table = layout[layout.index("laid! {\n"):layout.index("/// What a line of the list says, once read.")]
    said = {name: [c or f for f, c in re.findall(r'(\w+)(?: as "(\w+)")?[,\s]', body)]
            for name, body in re.findall(r'"(\w+)" = \w+ \{([^}]*)\}', table)}
    check("...and so is the crate: the list read as text while it is compiled, and held line for line to a table "
          "of size_of and offset_of that has every field of each struct",
          ('const DEF: &str = include_str!("../../../../core/include/ios32/rust/interpreter_layout.def");\n' in layout,
           "const _: () = assert!(\n    list_is(DEF.as_bytes(), LAID),\n" in layout,
           "                    offset: offset_of!($ty, $field),\n"
           "                    size: size_of_field(|s: &$ty| &s.$field),\n" in layout,
           "            let $ty { $( $field: _ ),+ } = s;\n" in layout,
           said == {s: fields[s] for s in structs},
           "mod layout;\n" in (ROOT / "rust/crates/ios32-interpreter/src/lib.rs").read_text()),
          (True, True, True, True, True, True))
    check("...a list that says otherwise is not that table's: a field moved, a struct resized, a field renamed "
          "or narrowed, a line gone, a line more, two lines the other way round, a number that is no number, "
          "a macro the list does not have -- each tried by the crate's tests",
          ("    fn a_list_that_says_otherwise_is_not_this_layout() {\n" in layout,
           len(re.findall(r'^            \("[^"]+", &\w+\),$', layout, re.M)),
           '            assert!(!list_is(text.as_bytes(), LAID), "{what}");\n' in layout), (True, 9, True))
    probe = "#include <cstddef>\n#include <cstdint>\n#include \"ios32/rust/interpreter.h\"\nint main() { return 0; }\n"
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "ios32/rust").mkdir(parents=True)

        def compiles(text: str | None) -> tuple:
            """Whether a file that includes the header compiles, with the list as it is or as `text`."""
            if text is not None:
                (tmp / "ios32/rust/interpreter_layout.def").write_text(text)
            r = subprocess.run(["c++", "-std=c++17", "-fsyntax-only", *(["-I", str(tmp)] if text is not None else []),
                                "-I", str(ROOT / "core/include"), "-x", "c++", "-"], input=probe,
                               capture_output=True, text=True)
            return r.returncode == 0, re.findall(r"error: static assertion failed[^:]*: (.*)", r.stderr)

        moved = listing.replace("IOS32_LAYOUT_FIELD(Ios32Interpreter, mwatch_lo, 544, 8)",
                                "IOS32_LAYOUT_FIELD(Ios32Interpreter, mwatch_lo, 548, 8)")
        resized = listing.replace("IOS32_LAYOUT_SIZE(Ios32Cpu, 432)", "IOS32_LAYOUT_SIZE(Ios32Cpu, 440)")
        check("a header that is not laid out as the list says does not compile, and the compiler says which "
              "field or struct: tried with the list as it is, with a field moved and with a struct resized",
              (compiles(None), compiles(listing), compiles(moved), compiles(resized),
               moved != listing and resized != listing),
              ((True, []), (True, []),
               (False, ["Ios32Interpreter::mwatch_lo is not where ios32/rust/interpreter_layout.def puts it"]),
               (False, ["Ios32Cpu is not the size ios32/rust/interpreter_layout.def gives it"]), True))
    src = read_source("core/src/interpreter.cpp")
    check("a library from another tree is refused as the process starts: asked before main, said on stderr, and "
          "the process ends -- there is nothing else that could run a record",
          ("[[maybe_unused]] const bool kLibraryIsThisLayout = [] {\n"
           "    const std::string refusal = Interpreter::layoutRefusal(*ios32_interpreter_format());\n"
           "    if (!refusal.empty()) {\n        fprintf(stderr, \"%s\\n\", refusal.c_str());\n        abort();\n"
           in src,
           "        if (row.library != row.program && !apart) apart = &row;\n    if (!apart) return {};\n" in src),
          (True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return

    def refusal(*args):
        r = subprocess.run([str(M32RUN), "--interpreter-format", "refusal", *args], capture_output=True, text=True)
        return r.returncode, r.stdout.strip()

    check("the library m32run links is this program's layout",
          (refusal(), subprocess.run([str(M32RUN), "--interpreter-format"], capture_output=True).returncode),
          ((0, "the library is this program's layout"), 0))
    check("...and the sentence for one that is not names both layouts and the first thing apart: a field's "
          "offset, the state's size, the count of opcodes",
          (refusal("mwatch_lo=552"),
           refusal("interpreter_size=608")[1].split("the library has ", 1)[-1], refusal("op_count=286")[0],
           refusal("check=592"), refusal("no_such=1")[0]),
          ((1, "ios32: the Rust interpreter linked into this program was built for another layout of the state "
               "it shares with it, and no record can be run: the library has a register file of 432 bytes, a "
               "record of 16 and a state of 936, with 289 opcodes; this program 432, 16 and 936, with 289; the "
               "first of them apart is mwatch_lo, 552 in the library and 544 here (m32run --interpreter-format)"),
           "a register file of 432 bytes, a record of 16 and a state of 608, with 289 opcodes; this program 432, "
           "16 and 936, with 289; the first of them apart is interpreter_size, 608 in the library and 936 here (m32run "
           "--interpreter-format)", 1, (0, "the library is this program's layout"), 2))


@tier("local")
def check_the_interpreter_is_run_an_instruction_at_a_time_and_held_to_its_record() -> None:
    """m32run --interpreter-diff runs the interpreter an instruction at a time, three ways, and holds what each left.

    While the interpreter moved to Rust with the C++ kept beside it, what
    held one to the other was this mode: two interpreters over two guest
    windows that started out the same, the same instruction given to each,
    and everything compared after it -- the registers, the flags, the float
    registers, FPSCR, GE, the exclusive monitor, the next pc and the
    instruction set a branch named, a fault and its address, a stop and its
    reason, the bytes stored. The C++ interpreter, execute(), is deleted.
    The mode runs the one interpreter there is -- the Rust, with the three
    records that are the host's answered by the host -- makes the same
    things of each run a digest, and holds the digests to the record of what
    execute() answered (check_the_interpreter_answers_as_on_record). `lockstep`
    runs an image's functions through the interpreter's loop; `corpus` runs
    every distinct record of what it is given; `gen` assembles real ARM and
    Thumb machine code and puts it through the lowering an image is made by,
    so that a constant is what an encoding made it. With no record after its
    arguments a mode says what it ran and what a run showed wrong by itself;
    `--tamper` spoils an answer, which only a record can notice.
    tools/compat/interpreter_corpus.py lists the distinct records of the images
    under a directory for `corpus`.
    """
    print("\nthe interpreter is run an instruction at a time and held to its record")
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  \033[33mskip\033[0m no m32run or no image")
        return
    env = dict(os.environ)
    record = str(ROOT / "tests/frozen/interpreter.txt")

    def diff(*args):
        """A run: its status, what its last line counts -- the runs, the Rust's, the host's, the records no
        lowering makes, the faults, the stops and what was wrong by itself -- and its lines."""
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True, env=env)
        lines = [l for l in r.stdout.splitlines() if l.startswith(("WRONG", "interpreter-diff", "frozen", "file "))]
        total = next((l for l in reversed(lines) if l.startswith("interpreter-diff")), "")
        m = re.search(r"(\d+) runs \((?:(\d+) by the Rust, (\d+) the host's, (\d+) no lowering makes|through the "
                      r"interpreter's loop)\), (\d+) faulted(?: \([^)]*\))?, (\d+) stopped; (\d+) wrong by "
                      r"themselves", total)
        return r.returncode, [int(x or 0) for x in m.groups()] if m else None, lines

    # How many runs the image's functions are, and how many distinct records it has, are the overlay's.
    known = fixture_values("check_the_interpreter_is_run_an_instruction_at_a_time_and_held_to_its_record")
    distinct = None
    if known is not None:
        rc, n, lines = diff("lockstep", str(PRIMARY_IMAGE), "400", "600")
        check("lockstep: six hundred functions through the loop, an instruction or a few at a time",
              (rc, n is not None and n[0] > known["lockstep_runs_over"] and n[4] > 0, n and n[6]), (0, True, 0))
        check("...and it says how each ended, and how often an import was answered for it",
              bool(re.search(r"600 functions through the Rust loop \(\d+ returned, \d+ faulted, \d+ at the step "
                             r"limit, \d+ stopped otherwise\), \d+ import returns, ", lines[-1])), True)
        rc, n, lines = diff("corpus", str(PRIMARY_IMAGE))
        distinct = re.search(r"(\d+) records, (\d+) distinct, 8 register files each", lines[-1])
        check("corpus: every distinct record of the image against eight register files, and no run wrong by itself",
              (rc, bool(distinct) and int(distinct[2]) > known["corpus_distinct_over"],
               n and n[0] == 8 * int(distinct[2]), n and n[6]),
              (0, True, True, 0))
    rc, n, lines = diff("gen", "60000", "11")
    made = re.search(r"(\d+) units assembled \((\d+) the lowering would not take\), (\d+) records of "
                     r"(\d+) opcodes, (\d+) unsupported, (\d+) Thumb byte-pattern constants", lines[-1])
    check("gen: machine code assembled here and lowered as an image's is, and no run wrong by itself",
          (rc, n and n[6], bool(made)), (0, 0, True))
    check("...of more than two hundred and seventy opcodes, NEON's among them, nearly all of it taken by the "
          "lowering",
          (int(made[4]) > 270, int(made[2]) * 100 < int(made[1]), int(made[5]) * 50 < int(made[3])),
          (True, True, True))
    check("...with the Thumb constants that are a byte pattern and not a rotation among them, and faults",
          (int(made[6]) > 500, n[4] > 1000), (True, True))
    check("...and another seed is other code", diff("gen", "60000", "12")[1] != n, True)
    src = read_source("core/host/m32run/probe_interpreter_diff.cpp")
    check("what it runs came through lowerRun, an IT block whole or not at all",
          ("const size_t got = lowerRun(u.bytes.data(), u.bytes.size(), at, u.thumb, out, 8);" in src,
           "if (!got || bytes != u.bytes.size()) {" in src), (True, True))
    spoiled = diff("--tamper", "flag", "gen", "20000", "5")
    held = diff("--tamper", "flag", "gen", "150000", "3", record)
    check("an answer spoiled is nothing a run can see by itself, and is what a record is for: the same flag "
          "spoiled fails the hold, in the lines it was spoiled in",
          (spoiled[0], spoiled[1] and spoiled[1][6], held[0],
           len([l for l in held[2] if l.startswith("frozen interpreter/gen/3/") and "NOT THE RECORD'S ANSWER" in l]) > 50),
          (0, 0, 1, True))
    listed = subprocess.run([str(M32RUN), "--interpreter-diff", "gen", "150000", "3", "list", "interpreter/gen/3/0007"],
                            capture_output=True, text=True, env=env).stdout.splitlines()
    first = [re.match(r"interpreter/gen/3/0007 pc (0x[0-9a-f]+) file (\d): (\w+) cond=[0-9a-f] flags=[0-9a-f]{2} "
                      r"rd=\d+ rn=\d+ rm=\d+ rs=\d+ imm=\S+ shift=\d+/\d+ size=[24] extra=\d+ "
                      r"record=([0-9a-f]{32}) \| from r0=[0-9a-f]+ .* r15=[0-9a-f]+ nzcv=\d{4} ge=[0-9a-f].*\| "
                      r"answered ([0-9a-f]{16})$", l) for l in listed[:3]]
    check("a line of the record is three thousand runs, and `list` says each: where, the record, the registers "
          "it started from, and what it answered",
          (len(listed), all(first), len({m[4] for m in first if m}), [m[2] for m in first if m]),
          (3000, True, 1, ["0", "1", "2"]))
    if all(first):
        rc, n, lines = diff("--seed", "3", "record", first[0][4], first[0][1], "3", "3")
        again = [re.search(r"\| answered ([0-9a-f]{16})$", l) for l in lines if l.startswith("file ")]
        check("...and that record run again by itself answers what the line's runs answered, and says what it "
              "left in words",
              (rc, n and (n[0], n[6]), [m and m[1] for m in again],
               [bool(re.match(r"file \d: ran, next 0x[0-9a-f]+ mode \d \| from r0=.* \| left r0=.* \| answered ", l)
                     or re.match(r"file \d: (?:faulted at 0x[0-9a-f]+|stopped: [\w ]+)(?: \(the host's\))? \| ", l))
                for l in lines if l.startswith("file ")]),
              (0, (3, 0), [m[5] for m in first], [True] * 3))
    cpu = read_source("core/include/ios32/cpu.h")
    run = read_source("core/src/interpreter/run.cpp")
    check("stepRecord is one record as the loop would run it, the next pc out, by a step of the Rust's; and "
          "stepRecordRust the same and no further, which is what the mode steps",
          ("    bool stepRecord(const Record& in, uint32_t pc, uint32_t* next_pc);" in cpu,
           "bool Interpreter::stepRecord(const Record& in, uint32_t pc, uint32_t* next_pc) {\n"
           "    stop_ = StopReason::Running;\n"
           "    if (stepGuest(in, pc, next_pc)) return true;\n" in run,
           "        ios32_interpreter_step_checked(core(), reinterpret_cast<const Ios32Record*>(&in), pc, next_pc);\n" in run,
           "    const uint32_t r = in.stepRecordRust(rec, pc, &out->next);\n" in src,
           "    b->out->ran = b->in->stepRecord(*b->rec, b->pc, &b->out->next);\n" in src),
          (True, True, True, True, True))
    memory = read_source("core/src/guest_memory.cpp")
    check("the stores of a step are told to the watch and written down, with nothing printed and no budget spent",
          ("void reportWrite(uint32_t addr, unsigned size, uint64_t value) {\n"
           "    if (logStore(addr, size, value) || !isOfTheCodeAskedFor()) return;\n" in memory,
           "    setStoreLog(&out->watched);\n    const uint32_t r = in.stepRecordRust(rec, pc, &out->next);\n"
           "    setStoreLog(nullptr);\n" in src), (True, True))
    usage = subprocess.run([str(M32RUN), "--interpreter-diff"], capture_output=True, text=True).stderr
    refused = {mode: subprocess.run([str(M32RUN), "--interpreter-diff", *args, "record"], capture_output=True,
                                    text=True, env=env)
               for mode, args in (("gen", ["gen", "1000", "3"]), ("corpus", ["corpus", str(PRIMARY_IMAGE)]),
                                  ("lockstep", ["lockstep", str(PRIMARY_IMAGE)]), ("vfp", ["vfp"]), ("neon", ["neon"]))}
    # But for the two modes whose record was never execute()'s: `integer` and `neon-edges`, made after it was
    # deleted, of what the Rust interpreter answers (check_what_the_integer_forms_a_block_jit_makes_by_hand_answer_
    # is_on_record, check_what_the_neon_edges_answer_is_on_record).
    check("`record` is no way to make a record of what execute() answered: each such mode says that a record is "
          "what execute() answered, that execute() is deleted, and which commit can make one, with status 2 and "
          "nothing on stdout; the usage offers it of the two modes whose record is the Rust's own answers",
          ({mode: (r.returncode, r.stdout,
                   f"interpreter-diff {mode}: a record is what the C++ interpreter, execute(), answered, and execute() "
                   "is deleted" in r.stderr,
                   "the parent of the commit that deleted core/src/interp/execute.cpp" in r.stderr)
            for mode, r in refused.items()},
           [l.strip() for l in usage.splitlines() if re.search(r"(?<![<\w])record \||\| record\b", l)]),
          ({mode: (2, "", True, True) for mode in refused},
           ["m32run --interpreter-diff [...] neon-edges [<record> | list <group> | record]",
            "m32run --interpreter-diff [...] integer [<record> | list <group> | record]"]))

    # The records of every image under a directory, for `corpus`.
    tool = ROOT / "tools/compat/interpreter_corpus.py"
    # What it must not open is the private overlay's compat.toml to say (tools/compat/denied.py); here, a
    # throwaway overlay of its own says one title by its key.
    if distinct:
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "apps/one").mkdir(parents=True)
            (tmp / "apps/a-title-not-read").mkdir()
            os.symlink(PRIMARY_IMAGE, tmp / "apps/one/a.i32")
            os.symlink(PRIMARY_IMAGE, tmp / "apps/one/again.i32")
            os.symlink(PRIMARY_IMAGE, tmp / "apps/a-title-not-read/b.i32")
            (tmp / "apps/one/short.i32").write_bytes(PRIMARY_IMAGE.read_bytes()[:4096])
            (tmp / "apps/one/notes.txt").write_text("not an image")
            (tmp / "overlay").mkdir()
            (tmp / "overlay/compat.toml").write_text('[denied]\nkeys = ["a-title-not-read"]\n')
            r = subprocess.run([sys.executable, "-I", str(tool), str(tmp / "apps"), "--out", str(tmp / "all.rec")],
                               capture_output=True, text=True,
                               env={**os.environ, "IOS32_PRIVATE": str(tmp / "overlay")})
            rows = [json.loads(l) for l in r.stdout.splitlines()]
            check("interpreter_corpus.py reads each image under a directory once, and not the one title it must not",
                  (r.returncode, [Path(row["image"]).name for row in rows[:-1]],
                   rows[-1]["images"], rows[-1]["skipped"]),
                  (0, ["a.i32", "short.i32"], 1, 1))
            check("...an image cut short is said and skipped, and the records it lists are the image's distinct ones",
                  ("does not fit" in rows[1].get("skipped", ""), rows[-1]["distinct"],
                   (tmp / "all.rec").stat().st_size),
                  (True, int(distinct[2]), 16 * int(distinct[2])))
            rc, n, lines = diff("corpus", "-k", "3", str(tmp / "all.rec"))
            check("...and m32run runs that file as it runs the image",
                  (rc, n and (n[0], n[6])), (0, (3 * int(distinct[2]), 0)))
    text = tool.read_text()
    check("...run with -I on the standard library alone, never opening the directory of bad archives",
          ('DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()' in text,
           'with_name("denied.py")' in text,
           'DENIED_UNDER += denied_list().directories(args.denied_under)' in text,
           sorted(set(re.findall(r"^(?:import|from) (\w+)", text, re.M)))),
          (True, True, True, ["__future__", "argparse", "json", "os", "pathlib", "struct", "subprocess", "sys"]))


# What a group's digest has no part of and two engines were compared by all the same -- the set a
# branch named, GE, the exclusive monitor, and what a memory watch over the whole space was told
# of each case's stores: how many, and the address, width and value of each in order -- is one
# digest over every case, the last line of each oracle.
_ORACLES_REST = "what else two engines were compared by"
_ORACLES_LAST_LINE = ("the record's last line is every case again, by what a group's digest leaves out: what a "
                      "memory watch was told of its stores, GE, the monitor, the set a branch named")


def _an_oracle_said_again(mode: str, said: str, text: str) -> tuple:
    """Whether what `m32run --interpreter-diff MODE` prints of its groups with no record to hold them to is
    the record `text`, group for group in the record's order: the count and the digest of each."""
    made = re.findall(r"(?m)^%s (.+): (\d+) cases, ([0-9a-f]{16}) \(\d+ the Rust's own\)$" % mode, said)
    kept = [tuple(l.rsplit(" ", 2)) for l in text.splitlines() if l and not l.startswith("#")]
    return len(made) > 100, made == kept


def _an_oracles_last_line(groups: dict) -> bool:
    return (list(groups)[-1] == _ORACLES_REST
            and groups[_ORACLES_REST] == sum(n for g, n in groups.items() if g != _ORACLES_REST))


@tier("mac")
def check_what_the_scalar_float_instructions_answer_is_on_record() -> None:
    """m32run --interpreter-diff vfp runs every scalar VFP instruction over chosen inputs, held to tests/vfp_oracle.txt.

    What a NaN comes out of an addition as -- whose payload, with which sign --
    is not something the interpreter's source says. `a + b` is one host
    instruction, the host takes the first operand's NaN before the second's
    and a signalling one before a quiet one, and which operand is first is the
    compiler's choice: it wrote `d + a * b` as the product plus d, and
    `-(a * b)` as one instruction with b before a. The loop that is to replace
    this one has to answer the same bits, so what this one answers is written
    down first. The mode assembles each instruction, puts it through the
    lowering, and runs it from register files that hold quiet and signalling
    NaNs with payloads that tell them apart in every operand position at
    once, the zeros, the infinities, denormals and the ends of the finite
    range; every register, flag and stored byte goes into a digest a group,
    and the C++'s digests are the record.

    That was written of the C++ interpreter, which is deleted. The record is
    what it answered, made while the Rust agreed with it case by case, and
    the Rust -- the loop that replaced it -- is held to the record alone.

    Since 2026-12-16 FPSCR's mode is the host's FPCR's while the guest runs, and two of these
    groups, a word converted to a single, round by FPSCR's mode as an iPhone's VFP does; the record
    as execute() made it is tests/vfp_oracle_mode_off.txt, which is what `IOS32_FP_MODE=0`
    answers, and it is held here with that set. tests/checks/fp_mode.py holds tests/vfp_oracle.txt.
    """
    print("\nwhat the scalar float instructions answer is on record")
    oracle = ROOT / "tests/vfp_oracle_mode_off.txt"
    src = read_source("core/host/m32run/probe_interpreter_diff.cpp")
    check("the inputs are chosen: NaNs of both kinds with their own payloads, zeros, infinities, denormals, the ends",
          [w in src for w in ("0x7FC00001, 0x7FD23456, 0xFFC00ABC, 0x7FE0BEEF,  // quiet, each its own payload",
                              "0x7F800001, 0x7FA54321, 0xFF801111, 0x7F8F00D5,  // signalling, each its own",
                              "0x00000000, 0x80000000,              // the zeros",
                              "0x7F800000, 0xFF800000,              // the infinities",
                              "0x00000001, 0x80000001, 0x007FFFFF,  // denormals",
                              "0x7F7FFFFF, 0xFF7FFFFF,              // the largest finite",
                              "0x3F800001, 0xBF800002,              // 1 + ulp, -(1 + 2 ulp): a product a fused sum "
                              "keeps")], [True] * 7)
    check("...every triple of them for an instruction with three operands, and what it runs came through the lowering",
          ("for (size_t a = 0; a < three; ++a)\n                        for (size_t b = 0; b < three; ++b)\n"
           "                            for (size_t c3 = 0; c3 < three; ++c3) {" in src,
           "if (lowerRun(bytes, 4, kAt, false, out, 8) != 1 || out[0].size != 4 ||" in src), (True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    # The interpreter as an unset variable leaves it: the two engines of this differential are set by
    # the mode itself. FPSCR's mode as execute() had it: no part of the host's FPCR.
    env = dict(os.environ, IOS32_FP_MODE="0")

    def vfp(*args):
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True, env=env)
        return r.returncode, r.stdout

    # The record was made by `vfp record` while there was a C++ interpreter to make it of, and is not
    # made again (check_the_interpreter_is_run_an_instruction_at_a_time_and_held_to_its_record). What
    # the mode prints of a run with nothing to hold it to is the same lines, by the Rust.
    first = oracle.read_text()
    rc, said = vfp("vfp")
    rc2, again = vfp("vfp")
    check("what the interpreter answers is the same run twice, and is the record the tree holds, group for group",
          (rc, rc2, [l for l in said.splitlines() if l.startswith("vfp ")]
           == [l for l in again.splitlines() if l.startswith("vfp ")],
           _an_oracle_said_again("vfp", said, first)), (0, 0, True, (True, True)))
    groups, digests = {}, {}
    for line in first.splitlines():
        if not line.startswith("#"):
            name, count, digest = line.rsplit(" ", 2)
            groups[name] = int(count)
            digests[name] = digest
    check(_ORACLES_LAST_LINE, _an_oracles_last_line(groups), True)
    ops = ("VADD", "VSUB", "VMUL", "VNMUL", "VDIV", "VMLA", "VMLS", "VNMLA", "VNMLS", "VFMA", "VFMS", "VFNMA",
           "VFNMS", "VNEG", "VABS", "VSQRT", "VMOV_REG", "VMOV_IMM", "VCMP", "VLDR", "VSTR", "VLDM", "VSTM")
    check("every arithmetic instruction in both precisions, alone, with its registers shared, and under a length",
          [(op, kind) for op in ops for kind in (".f32", ".f64") if f"{op}{kind}" not in groups]
          + [(op, kind) for op in ops[:13] for kind in (".f32 shared", ".f64 shared", ".f32 under a length",
                                                        ".f64 under a length") if f"{op}{kind}" not in groups], [])
    check("...three NaN-bearing operands at once for the eight that accumulate, two for the rest",
          ([groups.get(f"{op}.f32") for op in ("VMLA", "VNMLS", "VFMA", "VFNMA")],
           groups.get("VADD.f32", 0) > 1300, groups.get("VADD.f64", 0) > 1900), ([19 ** 3] * 4, True, True))
    check("...the compares each way, the conversions between every pair of kinds and by FPSCR's mode, fixed point",
          [n for n in ("VCMP.f32 signalling", "VCMP.f64 with nought", "VCVT f32 to f64", "VCVT f64 to f32",
                       "VCVT f64 to s32 by FPSCR", "VCVT f32 to u32 by FPSCR", "VCVT u32 to f64",
                       "VCVT s32 to f32", "VCVT_FIX f64 to u32 fixed", "VCVT_FIX s32 fixed to f32")
           if n not in groups], [])
    check("...and every move, FPSCR both ways, a literal, and the block moves",
          [n for n in ("VMOV_S_TO_CORE", "VMOV_CORE_TO_S", "VMOV_D_TO_CORES", "VMOV_CORES_TO_D",
                       "VMOV_CORES_TO_SS", "VMOV_SS_TO_CORES", "VMRS", "VMRS_CORE", "VMSR", "VLDR.f64 literal",
                       "VSTM.f32 under a length") if n not in groups], [])
    rc, out = vfp("vfp", str(oracle))
    total = next((l for l in out.splitlines() if l.startswith("interpreter-diff vfp:")), "")
    check("held to the record: every group as it holds, every case the Rust's own answer, nothing unlowered and "
          "no run wrong by itself",
          (rc, bool(re.search(r"^interpreter-diff vfp: 1\d\d groups, 0 encodings the lowering would not take, all as the "
                              r"record holds; (1[5-9]\d{4}) runs \(\1 by the Rust, 0 the host's, 0 no lowering "
                              r"makes\), 0 faulted, 0 stopped; 0 wrong by themselves", total)),
           out.count(": the record's\n"), len(groups) > 150), (0, True, len(groups), True))
    with tempfile.TemporaryDirectory() as tmp:
        spoiled = Path(tmp) / "oracle.txt"
        text = oracle.read_text()
        line = next(l for l in text.splitlines() if l.startswith("VNMUL.f32 "))
        spoiled.write_text(text.replace(line, line[:-1] + ("0" if line[-1] != "0" else "1"))
                           .replace("VSQRT.f64 ", "VSQRT.f65 "))
        rc, out = vfp("vfp", str(spoiled))
        check("a record that says otherwise of one group, and names one that is not run, is said and fails",
              (rc, [l.split(": ")[-1] for l in out.splitlines()
                    if l.startswith(("vfp VNMUL.f32:", "vfp VSQRT.f64:", "vfp VSQRT.f65:"))],
               "NOT what the record holds" in out),
              (1, ["NOT THE RECORD'S ANSWER", "NOT IN THE RECORD", "in the record and not run"], True))
    rc, out = vfp("--tamper", "reg", "vfp", str(oracle))
    wrong = [l for l in out.splitlines() if l.endswith(": NOT THE RECORD'S ANSWER")]
    check("...and an answer spoiled is not the record's: one register in one case in a thousand fails the hold in "
          "the groups it fell in, more than a quarter of them, which a run with no record cannot see",
          (rc, len(groups) // 4 < len(wrong) < len(groups), vfp("--tamper", "reg", "vfp")[0]), (1, True, 0))

    def answers(group, *cases):
        rows = dict(l[len(group) + 2:].split(" -> ") for l in vfp("vfp", "list", group)[1].splitlines()
                    if l.startswith(group + ": "))
        return [rows.get(c) for c in cases]

    # The destination is s5, the high half of d2.
    check("a sum takes its first operand's NaN, and a signalling one before a quiet one, quieted",
          answers("VADD.f32", "n=7fd23456 m=7fc00001", "n=7fc00001 m=7fd23456", "n=7fd23456 m=7fa54321",
                  "n=ff801111 m=7fa54321"),
          ["d2=7fd234563b1ac247", "d2=7fc000013b1ac247", "d2=7fe543213b1ac247", "d2=ffc011113b1ac247"])
    check("VNMUL is the second operand's before the first's, with the sign turned",
          answers("VNMUL.f32", "n=7fc00001 m=7fd23456", "n=7fa54321 m=7f800001"),
          ["d2=ffd234563b1ac247", "d2=ffc000013b1ac247"])
    check("VMLA is the product's NaN before the accumulator's, and VMLS the accumulator's before the product's",
          (answers("VMLA.f32", "n=7fc00001 m=7fd23456 d=7fe0beef"),
           answers("VMLS.f32", "n=7fc00001 m=7fd23456 d=7fe0beef")), (["d2=7fc000013b1ac247"], ["nothing"]))
    check("VNMLA turns the product's sign and not the accumulator's; VFNMA turns both",
          (answers("VNMLA.f32", "n=7fc00001 m=7fd23456 d=7fe0beef", "n=3f800000 m=3f800000 d=7fd23456"),
           answers("VFNMA.f32", "n=7fc00001 m=7fd23456 d=7fe0beef", "n=3f800000 m=3f800000 d=7fd23456")),
          (["d2=ffd234563b1ac247", "nothing"], ["d2=ffe0beef3b1ac247", "d2=ffd234563b1ac247"]))
    check("a product is rounded before it is added, but for the fused four, which keep what the rounding drops",
          (answers("VMLA.f32", "n=3f800001 m=3f800001 d=bf800002"),
           answers("VFMA.f32", "n=3f800001 m=3f800001 d=bf800002")),
          (["d2=000000003b1ac247"], ["d2=288000003b1ac247"]))
    check("VCVTR rounds by FPSCR's mode -- 2.5 is 2, 3, 2, 2 -- and a NaN is nought",
          answers("VCVT f64 to s32 by FPSCR", "mode 0 m=4004000000000000", "mode 1 m=4004000000000000",
                  "mode 2 m=4004000000000000", "mode 3 m=4004000000000000", "mode 1 m=7ff8000000000001"),
          ["d2=000000023b1ac247", "d2=000000033b1ac247", "d2=000000023b1ac247", "d2=000000023b1ac247",
           "d2=000000003b1ac247"])
    check("a widening quiets a signalling NaN and keeps its payload; a move leaves it signalling",
          (answers("VCVT f32 to f64", "m=7fa54321"), answers("VMOV_REG.f32", "m=7fa54321")),
          (["d5=7ffca86420000000"], ["d2=7fa543213b1ac247"]))
    check("VCMP and VCMPE answer the same flags for every pair, NaNs among them: the E raises nothing here",
          (digests.get("VCMP.f32") == digests.get("VCMP.f32 signalling"),
           digests.get("VCMP.f64 with nought") == digests.get("VCMP.f64 signalling with nought"),
           answers("VCMP.f32", "n=0 m=80000000", "n=3f800000 m=40400000", "n=7fa54321 m=0")),
          (True, True, ["fpscr=60000000", "fpscr=80000000", "fpscr=30000000"]))


@tier("mac")
def check_what_the_integer_forms_a_block_jit_makes_by_hand_answer_is_on_record() -> None:
    """m32run --interpreter-diff integer runs the integer forms a block JIT makes by hand over chosen operands, held to tests/integer_oracle.txt.

    A shift by a register takes the low byte of its amount whole: by
    thirty-two a word is nought, or its sign in every bit, where a host's
    variable shift takes the amount by thirty-two and answers the word back.
    A bit field ends at bit 31 at the latest; a load of two words may load
    its own base; a call under a condition writes lr only where it is made; a
    long multiply's flags are of sixty-four bits. None of that is in the
    source of a block's emitter until it is written there by hand, so what
    the interpreter answers at each edge is written down first, as the
    floats' NaNs were: the mode assembles each instruction in ARM, and in
    Thumb where Thumb has it, puts it through the lowering and steps it, a
    digest a group. Unit 7k added the shifter's carry -- a shift with the
    flags, a logical operation and a test with them, whose C is the last bit
    shifted out or a rotated constant's bit 31 and whose V is left -- a sum
    of a rotated register, and the two table branches, before the emitter
    took any of them. The record is the Rust interpreter's own answers --
    there was no other to ask when the mode was made -- and `record` prints
    it; a block of the JIT's is held to it by `--blocks`
    (check_the_forms_a_managed_runtimes_code_is_made_of_run_in_blocks).
    """
    print("\nwhat the integer forms a block JIT makes by hand answer is on record")
    oracle = ROOT / "tests/integer_oracle.txt"
    src = read_source("core/host/m32run/probe_interpreter_integer.cpp")
    check("the operands are chosen: an amount at nought, at the ends of what a host's shift takes as it is, at "
          "thirty-two and beside it, at sixty-four and at the ends of a byte, with and without bits above the byte; "
          "every least bit and width of a field; two words across a page's edge; a call under each condition; C "
          "clear and set, with V and without, under the shifter's carry; every constant amount the encoding has",
          [w in src for w in (
              "constexpr uint32_t kAmounts[] = {0, 1, 2, 5, 15, 16, 30, 31, 32, 33, 34, 63, 64, 65, 96, 127, 128, "
              "129, 254, 255};",
              "                        for (uint32_t above : {0u, 0x5A5A5A00u})\n",
              "            for (uint32_t lsb = 0; lsb < 32; ++lsb)\n"
              "                for (uint32_t width = 1; lsb + width <= 32; ++width) {\n",
              "        constexpr uint32_t kEdge = kScratch + 0x9000 - 4;\n",
              "        for (uint32_t cond = 0; cond <= 14; ++cond) {\n",
              "                for (uint32_t nzcv = 0; nzcv < 16; ++nzcv)\n",
              "    static constexpr uint32_t kCarries[] = {0x0u, 0x2u, 0x9u, 0xFu};\n",
              "                for (uint32_t amount = type == 3 ? 1 : 0; amount < 32; ++amount) {\n")], [True] * 8)
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    env = dict(os.environ)

    def integer(*args):
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True, env=env)
        return r.returncode, r.stdout

    first = oracle.read_text()
    kept = [l for l in first.splitlines() if l and not l.startswith("#")]
    rc, said = integer("integer")
    rc2, made = integer("integer", "record")
    check("what the interpreter answers is the record the tree holds, group for group, and `record` prints the "
          "record's own lines",
          (rc, rc2, _an_oracle_said_again("integer", said, first), made.splitlines() == kept),
          (0, 0, (True, True), True))
    refused = {args: subprocess.run([str(M32RUN), "--interpreter-diff", *args, "integer", "record"],
                                    capture_output=True, text=True, env=env)
               for args in (("--mutate", "asr-carry"), ("--tamper", "reg"))}
    check("...and not of an interpreter told to make a mistake or to spoil an answer",
          {args: (r.returncode, r.stdout, "a record is what the interpreter answers as it is" in r.stderr)
           for args, r in refused.items()}, {args: (2, "", True) for args in refused})
    groups = {}
    for line in kept:
        name, count, _ = line.rsplit(" ", 2)
        groups[name] = int(count)
    check(_ORACLES_LAST_LINE, _an_oracles_last_line(groups), True)
    shifts = ("LSL", "LSR", "ASR", "ROR")
    data = ("AND", "EOR", "SUB", "RSB", "ADD", "ADC", "SBC", "RSC", "ORR", "BIC", "MVN")
    check("a shift by a register: the four as instructions, with the flags and without and under a condition, and "
          "as operand two of every data-processing instruction, each of the four ways",
          [g for g in [f"{op} by a register{s}" for op in shifts
                       for s in ("", ", with the flags", ", under a condition")]
           + [f"{op}, {kind} by a register{s}" for op in data for kind in ("lsl", "lsr", "asr", "ror")
              for s in ("", ", with the flags")]
           + [f"{op}, {kind} by a register" for op in ("TST", "TEQ", "CMP", "CMN")
              for kind in ("lsl", "lsr", "asr", "ror")] if g not in groups], [])
    check("...every field of a register for the four bit-field instructions, 528 of them, and the fields no "
          "encoding names; two words by every way of addressing them, across a page, and of registers ARM has no "
          "pair of; a call under a condition, to an address and through a register; and the four long multiplies "
          "with the flags and without, under a condition and into one register",
          ([groups.get(op, 0) // 528 for op in ("UBFX", "SBFX", "BFI", "BFC")],
           [g for g in [f"{op} of a field no encoding names" for op in ("UBFX", "SBFX", "BFI", "BFC")]
            + [f"{op}{s}" for op in ("LDRD", "STRD")
               for s in ("", ", an index", " under a condition", " across a page",
                         " of registers ARM has no pair of")]
            + ["BL under a condition", "BLX_REG under a condition", "BX under a condition"]
            + [f"{op}{s}" for op in ("UMULL", "SMULL", "UMLAL", "SMLAL")
               for s in ("", ", with the flags", " under a condition", " into one register")] if g not in groups]),
          ([17, 17, 30, 5], []))
    logic = ("AND", "EOR", "TST", "TEQ", "ORR", "BIC", "MVN")
    check("...and the shifter's carry: the four shifts with the flags by a constant and by a register under every "
          "condition; a logical operation and a test with the flags, of a register shifted by a constant each of the "
          "four ways and of a constant, and under a condition; a sum of a rotated register; and the two table "
          "branches, by a register, of the pc and under a condition",
          [g for g in [f"{op} by a constant, with the flags{s}" for op in ("LSL", "LSR", "ASR", "ROR", "MOV")
                       for s in ("", ", under a condition")]
           + [f"{op} by a register, with the flags, under a condition" for op in ("LSL", "LSR", "ASR", "ROR")]
           + [f"{op}, {kind} by a constant, with the flags" for op in logic for kind in ("lsl", "lsr", "asr", "ror")]
           + [f"{op}, a constant, with the flags" for op in logic + ("MOV",)]
           + [f"{op}, with the flags, under a condition" for op in ("AND", "TST", "EOR")]
           + [f"{op}, ror by a constant{s}" for op in ("ADD", "SUB", "RSB", "ADC", "SBC", "RSC")
              for s in ("", ", with the flags")] + ["CMP, ror by a constant", "CMN, ror by a constant"]
           + [f"{op}{s}" for op in ("TBB", "TBH") for s in (" by a register", " of the pc", " under a condition")]
           if g not in groups], [])
    rc, out = integer("integer", str(oracle))
    total = next((l for l in out.splitlines() if l.startswith("interpreter-diff integer:")), "")
    check("held to the record: every group as it holds, every case the Rust's own answer, nothing unlowered and "
          "no run wrong by itself",
          (rc, bool(re.search(r"^interpreter-diff integer: 2\d\d groups, 0 encodings the lowering would not take, "
                              r"\d+ of the cases from the Thumb encoding, \d+ of records made here, all as the "
                              r"record holds; (1[0-9]\d{4}) runs \(\1 by the Rust, 0 the host's, 0 no lowering "
                              r"makes\), 0 faulted, 0 stopped; 0 wrong by themselves", total)),
           out.count(": the record's\n"), len(groups)), (0, True, len(groups), 241))
    with tempfile.TemporaryDirectory() as tmp:
        spoiled = Path(tmp) / "oracle.txt"
        line = next(l for l in kept if l.startswith("ASR by a register "))
        spoiled.write_text(first.replace(line, line[:-1] + ("0" if line[-1] != "0" else "1"))
                           .replace("\nUMULL ", "\nUMULM "))
        rc, out = integer("integer", str(spoiled))
        check("a record that says otherwise of one group, and names one that is not run, is said and fails",
              (rc, [l.split(": ")[-1] for l in out.splitlines()
                    if l.startswith(("integer ASR by a register:", "integer UMULL:", "integer UMULM:"))],
               "NOT what the record holds" in out),
              (1, ["NOT THE RECORD'S ANSWER", "NOT IN THE RECORD", "in the record and not run"], True))
    rc, out = integer("--tamper", "reg", "integer", str(oracle))
    wrong = [l for l in out.splitlines() if l.endswith(": NOT THE RECORD'S ANSWER")]
    check("...and an answer spoiled is not the record's: one register in one case in a thousand fails the hold in "
          "the groups it fell in",
          (rc, len(groups) // 6 < len(wrong) < len(groups)), (1, True))

    def answers(group, *cases):
        rows = [l[len(group) + 2:].split(" -> ") for l in integer("integer", "list", group)[1].splitlines()
                if l.startswith(group + ": ")]
        return [next((left for what, left in rows if what.startswith(case)), None) for case in cases]

    check("a shift left by a register is the word by thirty-one, nought by thirty-two, by a byte of thirty-two "
          "under other bits and by 255, and the word itself by nought",
          answers("LSL by a register", "lsl r0, r1, r2: ffffffff by 0000001f,", "lsl r0, r1, r2: ffffffff by 00000020,",
                  "lsl r0, r1, r2: ffffffff by 5a5a5a20,", "lsl r0, r1, r2: ffffffff by 000000ff,",
                  "lsl r0, r1, r2: ffffffff by 00000000,"),
          ["r0=80000000", "r0=00000000", "r0=00000000", "r0=00000000", "r0=ffffffff"])
    check("...a logical shift right likewise, an arithmetic one the sign in every bit from thirty-two on, and a "
          "rotation by thirty-two the word and by thirty-three the word by one",
          (answers("LSR by a register", "lsr r0, r1, r2: 80000000 by 0000001f,",
                   "lsr r0, r1, r2: 80000000 by 00000020,"),
           answers("ASR by a register", "asr r0, r1, r2: 80000000 by 00000020,", "asr r0, r1, r2: 80000000 by 000000ff,",
                   "asr r0, r1, r2: 7fffffff by 00000021,"),
           answers("ROR by a register", "ror r0, r1, r2: 12345678 by 00000020,",
                   "ror r0, r1, r2: 12345678 by 00000021,")),
          (["r0=00000001", "r0=00000000"], ["r0=ffffffff", "r0=ffffffff", "r0=00000000"],
           ["r0=12345678", "r0=091a2b3c"]))
    check("a field that ends at bit 31 is extracted with nought above it or its sign, and the whole register is "
          "the register; a field cleared and one inserted leave the bits around it; and of a field no encoding "
          "names an extract answers nought and an insert writes nothing",
          (answers("UBFX", "r0 = r1 fedcba98 from bit 28, 4 bits", "r0 = r1 fedcba98 from bit 0, 32 bits"),
           answers("SBFX", "r0 = r1 fedcba98 from bit 28, 4 bits"),
           answers("BFC", "r0 a5a5a5a5, r1 00000001 at bit 31, 1 bits"),
           answers("BFI", "r0 ffffffff, r1 12345678 at bit 4, 8 bits"),
           answers("UBFX of a field no encoding names", "r0 of r1 ffffffff at bit 31, 2 bits"),
           answers("BFI of a field no encoding names", "r0 of r1 ffffffff at bit 31, 2 bits")),
          (["r0=0000000f", "r0=fedcba98"], ["r0=ffffffff"], ["r0=25a5a5a5"], ["r0=fffff78f"], ["r0=00000000"],
           ["nothing"]))
    check("a long multiply is sixty-four bits in two registers, unsigned and signed, an accumulate adds what the "
          "two held, and the flags are of all sixty-four and leave C",
          (answers("UMULL", "umull r0, r1, r2, r3: ffffffff by ffffffff onto"),
           answers("SMULL", "smull r0, r1, r2, r3: ffffffff by ffffffff onto"),
           answers("SMLAL", "smlal r0, r1, r2, r3: 80000000 by 80000000 onto 7fffffff:00000001"),
           answers("UMULL, with the flags", "umull r0, r1, r2, r3: 80000000 by 00000002 onto 00000000:00000000, "
                                              "nzcv a")),
          (["r0=00000001 r1=fffffffe"], ["r0=00000001"], ["r1=bfffffff"], ["r1=00000001 nzcv=0010"]))
    check("a call under a condition writes lr where the condition holds and nothing where it does not; a load of "
          "two words that loads its own base loads both, and two words across a page's edge are the two stored "
          "there by the case before",
          (answers("BL under a condition", "blne: r3 00301000, lr 00901000, nzcv 0",
                   "blne: r3 00301000, lr 00901000, nzcv 4"),
           [a and a.split(" window")[0] for a in answers("LDRD", "r6, r7, [rn, #imm]: rn r6, imm 8")],
           answers("LDRD across a page", "the first word 8 bytes before a page's edge")),
          (["r14=00201004", "nothing"], ["r6=71200001 r7=7ff4151f"], ["r8=c0ffee00 r9=0ddba110"]))
    check("a shift with the flags takes C from the last bit it shifts out and leaves V: left by one the word's bit "
          "31, right by thirty-two its bit 31 with nought left, arithmetically by thirty-two the sign; by nought a "
          "constant leaves C as it was, and so does a register's nought; by a register of thirty-two left, bit 0",
          (answers("LSL by a constant, with the flags", "lsls r0, r1, #1: 80000001, nzcv 9"),
           answers("LSR by a constant, with the flags", "lsrs r0, r1, #32: 80000000, nzcv 0"),
           answers("ASR by a constant, with the flags", "asrs r0, r1, #32: 80000000, nzcv 0"),
           answers("MOV by a constant, with the flags", "lsls r0, r1, #0: 80000001, nzcv 2"),
           answers("LSL by a register, with the flags, under a condition", "lslsne r0, r1, r2: by 0, nzcv 2",
                   "lslsne r0, r1, r2: by 32, nzcv 0"),
           answers("ROR by a register, with the flags, under a condition", "rorseq r0, r1, r2: by 33, nzcv 4",
                   "rorseq r0, r1, r2: by 33, nzcv 0")),
          (["r0=00000002 nzcv=0011"], ["r0=00000000 nzcv=0110"], ["r0=ffffffff nzcv=1010"], ["r0=80000001 nzcv=1010"],
           ["r0=87654321 nzcv=1010", "r0=00000000 nzcv=0110"], ["r0=c3b2a190 nzcv=1010", "nothing"]))
    check("a logical operation or a test with the flags takes C from its shifter, or from a rotated constant's bit "
          "31 -- ARM's and Thumb's alike -- and leaves it for a constant that is not rotated",
          (answers("AND, ror by a constant, with the flags", "r1 0f0f0f0f, r2 80000001 ror #1, nzcv 0"),
           answers("TST, a constant, with the flags", "r1 80000000, #80000000, nzcv 0",
                   "r1 80000000, #80000000, nzcv 0, thumb", "r1 00000001, #7f800000, nzcv f, thumb",
                   "r1 80000000, #000000ff, nzcv 2"),
           answers("EOR, with the flags, under a condition", "eorsne r0, r1, #0x80000000: nzcv 0")),
          (["r0=00000000 nzcv=0110"], ["nzcv=1010", "nzcv=1010", "nzcv=0101", "nzcv=0110"], ["r0=70f0f0f1 nzcv=0010"]))


@tier("mac")
def check_what_the_neon_edges_answer_is_on_record() -> None:
    """m32run --interpreter-diff neon-edges runs the NEON forms unit 7j makes host instructions over each form's edges, held to tests/neon_edges_oracle.txt.

    The permutes, the rounding halving add, the widening and narrowing forms,
    the rounding and saturating shifts, the widening multiplies and two
    registers' worth of structures were answered a lane at a time, or by the
    few host instructions the interpreter had, and a block took none of them.
    Before any arm became the host's own instructions their answers at the
    edges were written down from the interpreter as it was (b82843b2's):
    a rounding's half and the numbers either side of it for each amount, a
    saturation's two ends either side of where the shift puts them, every
    lane of the register a multiply takes one lane of, the registers shared
    every way, and a transfer across the page the window begins. The record
    is the Rust interpreter's own answers, as the integer forms' is, and
    `record` prints it; neon_oracle.txt, the deleted C++'s, is not made again.
    """
    print("\nwhat the NEON forms unit 7j makes host instructions answer at their edges is on record")
    oracle = ROOT / "tests/neon_edges_oracle.txt"
    src = read_source("core/host/m32run/probe_interpreter_neon.cpp")
    check("the lanes are chosen: a rounding's half and either side of it at nought and at each end, a "
          "saturation's two ends either side of where the shift puts them, every lane a multiply takes, and "
          "transfers from inside the window and across the page it begins",
          [w in src for w in (
              "    std::vector<uint64_t> v = {h, h - 1, h + 1, 3 * h, (0 - h) & mask, (0 - h - 1) & mask, "
              "(0 - 3 * h) & mask,\n",
              "    for (int64_t end : {smax, smin, int64_t(umax), int64_t(0)}) {\n",
              "                    for (uint32_t index = 0; index < (s == 1 ? 4u : 2u); ++index) {\n",
              "        static const uint32_t kBases[] = {kWindow + 96, kWindow - 8, kWindow - 3, kWindow - 16};\n",
              "        below = 32;\n")], [True] * 5)
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return

    def edges(*args):
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True)
        return r.returncode, r.stdout

    first = oracle.read_text()
    kept = [l for l in first.splitlines() if l and not l.startswith("#")]
    rc, said = edges("neon-edges")
    rc2, made = edges("neon-edges", "record")
    check("what the interpreter answers is the record the tree holds, group for group, and `record` prints the "
          "record's own lines",
          (rc, rc2, _an_oracle_said_again("neon-edges", said, first), made.splitlines() == kept),
          (0, 0, (True, True), True))
    r = subprocess.run([str(M32RUN), "--interpreter-diff", "--mutate", "vn-rshr-truncates", "neon-edges", "record"],
                       capture_output=True, text=True)
    check("...and not of an interpreter told to make a mistake",
          (r.returncode, r.stdout, "a record is what the interpreter answers as it is" in r.stderr), (2, "", True))
    groups = {}
    for line in kept:
        name, count, _ = line.rsplit(" ", 2)
        groups[name] = int(count)
    check(_ORACLES_LAST_LINE, _an_oracles_last_line(groups), True)
    check("the forms: the rounding halving add, VADDL, VADDW and the widening multiplies of every lane and sign, "
          "the multiplies by each lane of a register, the rounding shifts and the narrowing ones by their amounts, "
          "the permutes of every lane, and structures of two and one element across a page",
          (len(groups), [g for g in ("VN_RHADD.u8 q", "VN_RHADD.s32 d", "VN_ADDL.u8", "VN_ADDW.u16",
                                     "VN_MULL.s16 by scalar", "VN_MLSL.s16 by scalar", "VN_RSHR.u16 by 2",
                                     "VN_RSHR.s16 by 6", "VN_RSHRN.i16 by 2", "VN_QRSHRN.s32 to s16 by 13",
                                     "VN_QMOVN.s16 to u8", "VN_UZP.8 q", "VN_ZIP.32 q", "VN_TRN.16 d",
                                     "VN_REV64.32 q", "VN_SWP d", "VN_LDN.32 type 8", "VN_STN.8 type 3",
                                     "VN_LD1_DUP.32", "VN_ST1_LANE.32") if g not in groups]),
          (234, []))
    rc, out = edges("neon-edges", str(oracle))
    check("held to the record: every group as it holds, every case the Rust's own answer, nothing unlowered and "
          "no run wrong by itself",
          (rc, "neon-edges: 234 groups, 0 encodings the lowering would not take" in out,
           "all as the record holds; 25225 runs (25225 by the Rust, 0 the host's, 0 no lowering makes), 0 faulted, "
           "0 stopped; 0 wrong by themselves" in out, out.count(": the record's\n")), (0, True, True, 234))
    with tempfile.TemporaryDirectory() as tmp:
        spoiled = Path(tmp) / "oracle.txt"
        line = next(l for l in kept if l.startswith("VN_RHADD.u8 q "))
        spoiled.write_text(first.replace(line, line[:-1] + ("0" if line[-1] != "0" else "1")))
        rc, out = edges("neon-edges", str(spoiled))
        check("a record that says otherwise of one group is said and fails",
              (rc, [l.split(": ")[-1] for l in out.splitlines() if l.startswith("neon-edges VN_RHADD.u8 q:")]),
              (1, ["NOT THE RECORD'S ANSWER"]))

    moved = {}
    for mistake in ("vn-rhadd-signed", "vn-zip-halves", "vn-widen-sign", "vn-rshrn-amount"):
        rc, out = edges("--mutate", mistake, "neon-edges", str(oracle))
        moved[mistake] = (rc, sorted({l.split(":")[0].split()[1].split(".")[0] for l in out.splitlines()
                                      if l.endswith(": NOT THE RECORD'S ANSWER")}))
    check("each mistake of the arms unit 7j made the host's own is not what the record holds, in the groups of its "
          "own opcodes and no other",
          moved, {"vn-rhadd-signed": (1, ["VN_RHADD"]), "vn-zip-halves": (1, ["VN_UZP", "VN_ZIP"]),
                  "vn-widen-sign": (1, ["VN_ADDL", "VN_ADDW"]), "vn-rshrn-amount": (1, ["VN_RSHRN"])})

    def answers(group, *cases):
        rows = [l[len(group) + 2:].split(" -> ") for l in edges("neon-edges", "list", group)[1].splitlines()
                if l.startswith(group + ": ")]
        return [next((left for what, left in rows if what.startswith(case)), None) for case in cases]

    check("in lane 0: a rounding halving add of nought and nought is nought and of nought and one is one, the half "
          "rounded up; a rounded narrowing by two takes 2 to 1 and 1 to 0",
          ([a and a[-2:] for a in answers("VN_RHADD.u8 d", "d5 from d3 0, d17 0", "d5 from d3 0, d17 1")],
           [a and a[-2:] for a in answers("VN_RSHRN.i16 by 2", "d5 from d18 lane 0 2 by 2",
                                          "d5 from d18 lane 0 1 by 2")]),
          (["00", "01"], ["01", "00"]))


@tier("mac")
def check_what_the_neon_instructions_answer_is_on_record() -> None:
    """m32run --interpreter-diff neon runs every NEON instruction the lowering takes over chosen lanes, held to tests/neon_oracle.txt.

    The scalar floating point was put on record before a second loop was
    written for it, and the vectors are for the same reason and one more. The
    float lanes answer a NaN by whichever host instruction the compiler chose
    and the order it gave it -- and here the C++ has fixed some of those orders
    by hand and left others, so VMLA on a vector answers the accumulator's NaN
    where the scalar VMLA answers the product's. The integer lanes answer a
    saturation, a rounding and a shift past the lane's width by arithmetic
    that has an edge at every one, and a loop written again would be right
    everywhere else. So each instruction is assembled, in ARM and in Thumb,
    put through the lowering, and run over lanes that hold those edges; every
    register, flag and stored byte goes into a digest a group, and the C++'s
    digests are the record.

    Since 2026-12-16 NEON's float lanes are answered under ARMv7's standard value of FPSCR's mode
    whatever FPSCR says, as an iPhone's are: every NaN the default one and denormals flushed, and
    which operand's NaN comes out no longer anybody's question. The record as execute() made it is
    tests/neon_oracle_mode_off.txt, which is what `IOS32_FP_MODE=0` answers, and it is held here
    with that set. tests/checks/fp_mode.py holds tests/neon_oracle.txt.
    """
    print("\nwhat the NEON instructions answer is on record")
    oracle = ROOT / "tests/neon_oracle_mode_off.txt"
    src = read_source("core/host/m32run/probe_interpreter_neon.cpp")
    check("the lanes are chosen: the ends of each range and what is next to them, what a narrowing clamps, counts "
          "either side of each width",
          [w in src for w in ("0x007F, 0x0080, 0x00FF, 0x0100, 0xFF80, 0xFF7F,  // either side of a byte's ends",
                              "0x00000000, 0x00000001, 0x00000002, 0x7FFFFFFF, 0x80000000, 0x80000001, 0xFFFFFFFE, "
                              "0xFFFFFFFF,",
                              "0xFFFFFFFF80000000ull, 0xFFFFFFFF7FFFFFFFull,  // either side of a word's ends",
                              "    0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127,\n"
                              "    -1, -2, -7, -8, -9, -15, -16, -17, -31, -32, -33, -63, -64, -65, -127, -128,",
                              "            case T_FLT: return kSingles[i];\n"
                              "            case T_FLT3: return kSinglesThree[i];")], [True] * 5)
    check("...each instruction in ARM and in Thumb through the lowering, and the two held to be one record",
          ("            if (lowerRun(bytes, 4, kAt, t != 0, out, 8) != 1 || out[0].size != 4 ||" in src,
           "            same.flags &= ~IF_THUMB;\n            if (memcmp(&same, arm, sizeof same) != 0 || "
           "!(thumb->flags & IF_THUMB)) ++thumb_unlike;" in src), (True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    # The interpreter as an unset variable leaves it: the two engines of this differential are set by
    # the mode itself. FPSCR's mode as execute() had it: no part of the host's FPCR.
    env = dict(os.environ, IOS32_FP_MODE="0")

    def neon(*args):
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True, env=env)
        return r.returncode, r.stdout

    # The record was made by `neon record` while there was a C++ interpreter to make it of, and is not
    # made again (check_the_interpreter_is_run_an_instruction_at_a_time_and_held_to_its_record). What
    # the mode prints of a run with nothing to hold it to is the same lines, by the Rust.
    first = oracle.read_text()
    rc, said = neon("neon")
    rc2, again = neon("neon")
    check("what the interpreter answers is the same run twice, and is the record the tree holds, group for group",
          (rc, rc2, [l for l in said.splitlines() if l.startswith("neon ")]
           == [l for l in again.splitlines() if l.startswith("neon ")],
           _an_oracle_said_again("neon", said, first)), (0, 0, True, (True, True)))
    groups = {}
    for line in first.splitlines():
        if not line.startswith("#"):
            name, count, _ = line.rsplit(" ", 2)
            groups[name] = int(count)
    ops = set(re.findall(r"^IR_OP\((VN_\w+)\)", (ROOT / "core/include/ios32/ir_opcodes.def").read_text(), re.M))
    check(_ORACLES_LAST_LINE, _an_oracles_last_line(groups), True)
    # VN_REV's groups are named for the container: VN_REV16.8 is vrev16.8.
    recorded = {re.split(r"[. ]", g)[0] for g in groups if g != _ORACLES_REST}
    recorded = {"VN_REV" if g.startswith("VN_REV") else g for g in recorded}
    # But VQRSHL's, which came after the record, from what an iPhone 5 answered, and is held to that
    # (check_the_processor_answers_as_the_iphone_did): execute() had no lowering for it.
    check("every NEON opcode there is has a group, the register move by a record made by hand, but VQRSHL's",
          (sorted(ops - recorded), sorted(recorded - ops), len(ops), "VN_MOV made by hand" in groups),
          (["VN_QRSHL_REG"], [], 107, True))
    check("...at every lane size and kind its encoding has",
          [g for g in ("VN_ADD.i8", "VN_ADD.i64", "VN_ADD.f32", "VN_MUL.i32", "VN_MLA.f32", "VN_FMS.f32",
                       "VN_QADD.s64", "VN_QSUB.u8", "VN_SHL_REG.u64", "VN_RSHL_REG.s8", "VN_QSHL_REG.s16",
                       "VN_MAX.u16", "VN_MIN.f32", "VN_ABD.f32", "VN_ABAL.u32", "VN_MULL.s8", "VN_MLSL.u32",
                       "VN_ADDW.s16", "VN_SUBL.u8", "VN_ADDHN.i64", "VN_PADAL.s32", "VN_PMIN.f32", "VN_PADD.f32",
                       "VN_QMOVN.s64 to u32", "VN_QMOVN.u16 to u8", "VN_QRSHRN.s16 to u8", "VN_QSHRN.u64 to u32",
                       "VN_QSHL.s8 to u8", "VN_QSHL.u64", "VN_RSHR.s64", "VN_RSRA.u8", "VN_SRI.64", "VN_SLI.8",
                       "VN_SHLL.i16 by the width", "VN_SHLL.s32", "VN_RSHRN.i64", "VN_CMP.f32 with nought",
                       "VN_CMP.s8 with nought", "VN_CMP.u32", "VN_REV64.8", "VN_REV16.8", "VN_TRN.32", "VN_UZP.8",
                       "VN_QDMULH.s16", "VN_QRDMULH.s32", "VN_QDMLSL.s32", "VN_QABS.s8", "VN_CLS.s32", "VN_CNT.8",
                       "VN_RECPE.f32", "VN_RSQRTS.f32", "VN_CVT f32 to u32", "VN_CVT_FIX s32 to f32",
                       "VN_CVT_F16 f16 to f32", "VN_CVT_F16 f32 to f16", "VN_MOVI.i64", "VN_MOVI.f32",
                       "VN_ORR_IMM.i16", "VN_BIC_IMM.i32", "VN_DUP.8", "VN_DUP_LANE.32", "VN_TO_CORE.s8",
                       "VN_TO_CORE.u16", "VN_FROM_CORE.32", "VN_EXT.8", "VN_TBL", "VN_TBX", "VN_SWP", "VN_BSL")
           if g not in groups], [])
    check("...by one lane of a register for the eleven that take one, at each index",
          [g for g in [f"VN_{op}.{dt} by scalar" for op in ("MUL", "MLA", "MLS") for dt in ("i16", "i32", "f32")]
           + [f"VN_{op}.{dt} by scalar" for op in ("MULL", "MLAL", "MLSL") for dt in ("s16", "u32")]
           + [f"VN_{op}.{dt} by scalar" for op in ("QDMULH", "QRDMULH", "QDMULL", "QDMLAL", "QDMLSL")
              for dt in ("s16", "s32")] if g not in groups], [])
    check("...every pair of some forty singles for a float lane with two operands, every triple of nineteen for one "
          "that accumulates",
          (groups.get("VN_ADD.f32", 0) > 37 * 37 * 2, [groups.get(f"VN_{op}.f32", 0) > 19 ** 3 * 2
                                                       for op in ("MLA", "MLS", "FMA", "FMS")],
           groups.get("VN_MLA.f32 by scalar", 0) > 19 ** 3 * 4), (True, [True] * 4, True))
    check("...and loads and stores of whole registers, of one lane and of one element broadcast, at every size",
          [g for g in [f"VN_{op}.{bits}" for op in ("LD1", "ST1") for bits in (8, 16, 32, 64)]
           + [f"VN_{op}.{bits}" for op in ("LDN", "STN", "LD1_LANE", "ST1_LANE", "LDN_LANE", "STN_LANE", "LD1_DUP",
                                           "LDN_DUP") for bits in (8, 16, 32)] if g not in groups], [])
    rc, out = neon("neon", str(oracle))
    total = next((l for l in out.splitlines() if l.startswith("interpreter-diff neon:")), "")
    check("held to the record: every group as it holds, every case the Rust's own answer, nothing the "
          "lowering would not take, no Thumb record that is not the ARM one, and no run wrong by itself",
          (rc, bool(re.search(r"^interpreter-diff neon: 4\d\d groups, 0 encodings the lowering would not take, 1\d{5} of "
                              r"the cases from the Thumb encoding, 0 of whose records are not the ARM one's, all as "
                              r"the record holds; ([7-9]\d{5}) runs \(\1 by the Rust, 0 the host's, 0 no lowering "
                              r"makes\), 0 faulted, 0 stopped; 0 wrong by themselves", total)),
           out.count(": the record's\n"), len(groups) > 450), (0, True, len(groups), True))
    with tempfile.TemporaryDirectory() as tmp:
        spoiled = Path(tmp) / "oracle.txt"
        text = oracle.read_text()
        line = next(l for l in text.splitlines() if l.startswith("VN_QADD.s8 "))
        spoiled.write_text(text.replace(line, line[:-1] + ("0" if line[-1] != "0" else "1"))
                           .replace("VN_SWP ", "VN_SWAP "))
        rc, out = neon("neon", str(spoiled))
        check("a record that says otherwise of one group, and names one that is not run, is said and fails",
              (rc, [l.split(": ")[-1] for l in out.splitlines()
                    if l.startswith(("neon VN_QADD.s8:", "neon VN_SWP:", "neon VN_SWAP:"))],
               "NOT what the record holds" in out),
              (1, ["NOT IN THE RECORD", "NOT THE RECORD'S ANSWER", "in the record and not run"], True))
    rc, out = neon("--tamper", "reg", "neon", str(oracle))
    wrong = [l for l in out.splitlines() if l.endswith(": NOT THE RECORD'S ANSWER")]
    check("...and an answer spoiled is not the record's: one register in one case in a thousand fails the hold in "
          "the groups it fell in, more than a quarter of them, which a run with no record cannot see",
          (rc, len(groups) // 4 < len(wrong) < len(groups), neon("--tamper", "reg", "neon")[0]), (1, True, 0))

    def answers(group, *cases):
        rows = {}
        for l in neon("neon", "list", group)[1].splitlines():
            if l.startswith(group + ": ") and " -> " in l:
                case, answer = l[len(group) + 2:].split(" -> ")
                rows.setdefault(case, answer)
        return [rows.get(c) for c in cases]

    # Lane 0 is the pair named; lane 1 of n is the table's next value and of m the one three on.
    check("a float lane's sum and product take the first operand's NaN, and a signalling one before a quiet one",
          (answers("VN_ADD.f32", "d5: n=d3:7fc00001 m=d17:7fd23456", "d5: n=d3:7fd23456 m=d17:7fc00001",
                   "d5: n=d3:7fd23456 m=d17:7fa54321"),
           answers("VN_MUL.f32", "d5: n=d3:7fc00001 m=d17:7fd23456")),
          (["d5=7fe543217fc00001", "d5=7fc000017fd23456", "d5=ffc00abc7fe54321"], ["d5=7fe543217fc00001"]))
    check("a vector's VMLA and VMLS answer the accumulator's NaN before the product's, where the scalar VMLA "
          "answers the product's",
          (answers("VN_MLA.f32", "d5: n=d3:7fc00001 m=d17:7fd23456 d=d5:7fe0beef"),
           answers("VN_MLS.f32", "d5: n=d3:7fc00001 m=d17:7fd23456 d=d5:7fe0beef"),
           answers("VN_MLA.f32", "d5: n=d3:7fc00001 m=d17:7fd23456 d=d5:3f800000")),
          (["d5=7fc000017fe0beef"], ["d5=7fc000017fe0beef"], ["d5=7fc000017fc00001"]))
    check("...its product rounded before the sum, and VFMA the one rounding; VFMA takes the second factor's NaN",
          (answers("VN_MLA.f32", "d5: n=d3:3f800001 m=d17:3f800001 d=d5:bf800002"),
           answers("VN_FMA.f32", "d5: n=d3:3f800001 m=d17:3f800001 d=d5:bf800002",
                   "d5: n=d3:7fc00001 m=d17:7fd23456 d=d5:3f800000")),
          (["d5=7f80000000000000"], ["d5=7f80000028800000", "d5=7fc000017fd23456"]))
    check("a float maximum is its second operand unless the first is greater: a NaN either side, and -0 after +0",
          answers("VN_MAX.f32", "d5: n=d3:7fc00001 m=d17:3f800000", "d5: n=d3:3f800000 m=d17:7fc00001",
                  "d5: n=d3:0 m=d17:80000000"),
          ["d5=3dcccccd3f800000", "d5=7f8000017fc00001", "d5=4040000080000000"])
    check("the estimates are the architecture's table and the steps answer infinity against nought with their own "
          "constant",
          (answers("VN_RECPE.f32", "d5: m=d17:3f800000", "d5: m=d17:0", "d5: m=d17:7fa54321"),
           answers("VN_RECPS.f32", "d5: n=d3:0 m=d17:7f800000")),
          (["d5=bf2a80003f7f8000", "d5=ff8000007f800000", "d5=7fc000007fc00000"], ["d5=4000000040000000"]))
    check("a saturating add stops at the end of its range, either end and either kind, and a subtract at nought",
          (answers("VN_QADD.s8", "d5: n=d3:7f m=d17:1", "d5: n=d3:80 m=d17:ff"),
           answers("VN_QADD.u8", "d5: n=d3:ff m=d17:1"), answers("VN_QSUB.u8", "d5: n=d3:0 m=d17:1")),
          (["d5=3e2955f73e80807f", "d5=c8eaa87ffff6c180"], ["d5=ffff08ff80ffd5ff"], ["d5=017f81003f000000"]))
    check("a rounding shift of a 64-bit lane adds its half where the lane cannot hold the sum",
          answers("VN_RSHR.s64", "d5: m=d17:7fffffffffffffff by 1", "d5: m=d17:7fffffffffffffff by 63",
                  "d5: m=d17:7fffffffffffffff by 64"),
          ["d5=4000000000000000", "d5=0000000000000001", "d5=0000000000000000"])
    check("a load of whole registers moves the base by what it read, or by the register named, or not at all",
          answers("VN_LD1.8", "type 7.8 align 0 from d0 at 60", "type 7.8 align 0 from d0 at 60, written back",
                  "type 7.8 align 0 from d0 at 60, moved by r3"),
          [a + " window 00bb3ba737a468e3010020711f15f47f35ce06485475c4b5a6b4cd225334e1370100a06e6ebff57f303c381bf7"
               "9b6b9aa1b3ef6ec46383d50100a07e92ccf67f"
           for a in ("d0=e368a437a73bbb00", "r6=50048068 d0=e368a437a73bbb00", "r6=50048084 d0=e368a437a73bbb00")])


# Three loops of scalar VFP and little else, shaped like the ones a decoder or
# a filter spends its time in. Each takes r0 = a 64 KB scratch buffer.
_SCALAR_FLOAT_LOOPS = r"""
    .syntax unified
    .text
    .arm

@ Scalar VFP loops, for timing. Every function takes r0 = a 64 KB scratch
@ buffer; each fills what it reads itself, with floats in [0.5, 1).

@ r0 = where, r1 = how many words. Leaves r0-r3, r12 used.
Lfill:
    movw r2, #0x660d
    movt r2, #0x0019
    movw r3, #0x4321
1:
    mul r3, r2, r3
    add r3, r3, #0x3c0000
    lsr r12, r3, #9
    orr r12, r12, #0x3f000000
    str r12, [r0], #4
    subs r1, r1, #1
    bne 1b
    bx lr

@ ---- a dot product: load, load, multiply-accumulate -----------------------
    .globl _dot
    .align 2
_dot:
    push {r4-r6, lr}
    mov r4, r0
    mov r1, #512
    bl Lfill
    mov r6, #16
2:
    mov r1, r4
    add r2, r4, #1024
    mov r3, #256
    vmov.f32 s2, #1.0
    vsub.f32 s2, s2, s2
1:
    vldr s0, [r1]
    vldr s1, [r2]
    vmla.f32 s2, s0, s1
    add r1, r1, #4
    add r2, r2, #4
    subs r3, r3, #1
    bne 1b
    subs r6, r6, #1
    bne 2b
    vstr s2, [r4]
    pop {r4-r6, pc}

@ ---- a biquad, transposed direct form II, over 1024 samples ----------------
    .globl _biquad
    .align 2
_biquad:
    push {r4-r6, lr}
    vpush {d8-d11}
    mov r4, r0
    mov r1, #1024
    bl Lfill
    @ b0, b1, b2, a1, a2 out of the first five words, scaled down
    vldr s8, [r4]
    vldr s9, [r4, #4]
    vldr s10, [r4, #8]
    vldr s11, [r4, #12]
    vldr s12, [r4, #16]
    vmov.f32 s15, #0.25
    vmul.f32 s8, s8, s15
    vmul.f32 s9, s9, s15
    vmul.f32 s10, s10, s15
    vmul.f32 s11, s11, s15
    vmul.f32 s12, s12, s15
    vsub.f32 s13, s13, s13          @ z1
    vsub.f32 s14, s14, s14          @ z2
    mov r6, #4
2:
    mov r1, r4
    add r2, r4, #4096
    mov r3, #1024
1:
    vldr s0, [r1]                   @ x
    vmul.f32 s1, s8, s0
    vadd.f32 s1, s1, s13            @ y = b0 x + z1
    vmul.f32 s2, s9, s0
    vadd.f32 s2, s2, s14
    vmls.f32 s2, s11, s1            @ z1 = b1 x + z2 - a1 y
    vmov.f32 s13, s2
    vmul.f32 s3, s10, s0
    vmls.f32 s3, s12, s1            @ z2 = b2 x - a2 y
    vmov.f32 s14, s3
    vstr s1, [r2]
    add r1, r1, #4
    add r2, r2, #4
    subs r3, r3, #1
    bne 1b
    subs r6, r6, #1
    bne 2b
    vpop {d8-d11}
    pop {r4-r6, pc}

@ ---- doubles: a cubic by Horner, a compare, a clamp, a conversion each way -
    .globl _poly
    .align 2
_poly:
    push {r4-r6, lr}
    mov r4, r0
    mov r1, #16
    bl Lfill
    vldr s0, [r4]
    vcvt.f64.f32 d4, s0             @ c0..c3
    vldr s0, [r4, #4]
    vcvt.f64.f32 d5, s0
    vldr s0, [r4, #8]
    vcvt.f64.f32 d6, s0
    vldr s0, [r4, #12]
    vcvt.f64.f32 d7, s0
    vmov.f64 d3, #31.0
    vmul.f64 d3, d3, d3             @ the clamp
    mov r6, #4
2:
    add r2, r4, #4096
    mov r3, #1024
1:
    vmov s0, r3
    vcvt.f64.s32 d0, s0             @ x
    vmov.f64 d1, #0.125
    vmul.f64 d0, d0, d1
    vmul.f64 d1, d7, d0
    vadd.f64 d1, d1, d6
    vmul.f64 d1, d1, d0
    vadd.f64 d1, d1, d5
    vmul.f64 d1, d1, d0
    vadd.f64 d1, d1, d4
    vcmpe.f64 d1, d3
    vmrs APSR_nzcv, fpscr
    vmovgt.f64 d1, d3
    vsqrt.f64 d2, d1
    vcvt.s32.f64 s0, d2
    vmov r12, s0
    str r12, [r2], #4
    subs r3, r3, #1
    bne 1b
    subs r6, r6, #1
    bne 2b
    pop {r4-r6, pc}
"""


def _held_to_its_end(binary, steps: int, seed: int | None = None, built: Path | None = None) -> tuple:
    """`m32run --interpreter-diff [--seed SEED] lockstep BINARY STEPS tests/frozen/interpreter.txt`: its status, the
    functions it ran and how many of them returned, the instructions the interpreter ran in its loop, and
    how many lines of the record it was held to -- nought where one was not the record's.

    `binary` is the staged app's binary or the name of one of the Mach-O binaries kept beside the record
    (tests/frozen/interpreter/), which four checks build from sources of their own: those ran in step in the
    C++ interpreter and the Rust loop while there were two, the runs were written down from the C++, and
    the binaries kept are what the record's lines are named by. `built` is what a check has just built
    from the same source; where the SDK here gives other bytes than the day's, that is said and no more
    -- the record is of the binary kept.
    """
    from tools import frozen
    path = binary if isinstance(binary, Path) else ROOT / "tests/frozen/interpreter" / f"{binary}.dylib"
    if built is not None and built.read_bytes() != path.read_bytes():
        print(f"       (this SDK builds other bytes than tests/frozen/interpreter/{path.name}; the record is of that one)")
    # The staged app's lines are the private overlay's record (tools/frozen.py), the kept binaries' the tree's.
    part = frozen.PARTS["interpreter"]
    record = part.overlay if isinstance(binary, Path) else part.path
    r = subprocess.run([str(M32RUN), "--interpreter-diff", *(["--seed", str(seed)] if seed is not None else []),
                        "lockstep", str(path), str(steps), str(record)],
                       capture_output=True, text=True, timeout=900)
    m = re.search(r"interpreter-diff lockstep: (\d+) functions through the Rust loop \((\d+) returned, .*?(\d+) runs by "
                  r"the Rust and the host", r.stdout)
    held = re.search(r"frozen: (\d+) lines of interpreter/\S+, all as ", r.stdout)
    if not m:
        return (r.returncode, r.stdout[-300:], r.stderr[-300:])
    return (r.returncode, int(m[1]), int(m[2]), int(m[3]), int(held[1]) if held else 0)


@tier("local")
def check_scalar_float_loops_run_to_their_ends_as_on_record() -> None:
    """Functions that are mostly scalar VFP run to their ends in the Rust loop as they did in the C++ interpreter.

    `m32run --loop-diff` held the C++ loop and the Rust loop to each other on
    one function, at its end, and timed them; it went with the plain C++ loop
    it timed. `--interpreter-diff lockstep` then ran every function of an image
    through the C++ interpreter and through the Rust loop and compared the
    state a run at a time, and that went with the C++ interpreter. What it
    compared is on record, made of the C++'s runs while the two were in
    step, and the Rust loop is held to it (tests/frozen/interpreter.txt). The
    functions are the ones --loop-diff had: one of the staged image's own, a
    transform in doubles that is more than half scalar VFP by the
    instructions it runs, with every other function of that image beside it;
    and three loops assembled here that are VFP and their own bookkeeping --
    a dot product (load, load, multiply-accumulate), a biquad over singles,
    and a cubic in doubles with a compare, a square root and a conversion
    each way.
    """
    print("\nscalar float loops run to their ends as on record")
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  \033[33mskip\033[0m no m32run or no image")
        return

    def run(*args, image=PRIMARY_IMAGE):
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", *args], capture_output=True, text=True)
        return re.sub(r"\033\[[0-9;]*m", "", r.stdout)

    # The function of doubles, what it is made of, and what the binary's lockstep comes to, are the overlay's.
    known = fixture_values("check_scalar_float_loops_run_to_their_ends_as_on_record")
    fn = known and _functions("doubles")
    if fn:
        ops = next((l for l in run("--bench", f"{fn['doubles']}:2").splitlines() if l.strip().startswith("ops:")), "")
        shares = {name: float(share) for name, share in re.findall(r"(\w+) ([\d.]+)%", ops)}
        check("the function is mostly scalar floating point: loads, adds and multiplies of doubles",
              (sum(v for k, v in shares.items() if k.startswith("V") and not k.startswith("VN_"))
               > known["vfp_share_over"], [k for k in shares if k.startswith("VN_")],
               sorted(shares, key=shares.get)[-3:]),
              (True, [], known["most_three"]))
    # The record's lockstep is of the binary the image is staged from, and named by it.
    from tools import frozen
    staged = _staged_lockstep()
    if staged is not None and frozen.staged_app():
        got = _held_to_its_end(frozen.staged_app()[0], 600000)
        check("it and every other function of the binary the image is staged from, six hundred thousand "
              "instructions each at most: tens of millions of instructions, every line as the record has it",
              (got[0], got[1] > staged["functions_over"], got[2] > staged["returned_over"],
               got[3] > staged["instructions_over"], got[4]) if len(got) == 5 else got,
              (0, True, True, True, staged["lockstep_lines"]))
    elif staged is not None:
        print("  \033[33mskip\033[0m the binary the record's lockstep is of is not staged")

    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "f.s").write_text(_SCALAR_FLOAT_LOOPS)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-mfpu=neon-vfpv4",
             "-miphoneos-version-min=8.0", "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign",
             "-install_name", "@executable_path/f.dylib", str(ROOT / "tools/inject/libSystem.tbd"),
             str(tmp / "f.s"), "-o", str(tmp / "f.dylib")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the scalar float loops build", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "f.dylib"), str(tmp / "f.i32")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the scalar float loops lower", r.stderr.strip()[-800:], "")
            return
        addrs = {}
        for line in subprocess.run(["nm", str(tmp / "f.dylib")], capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                addrs[parts[2].lstrip("_")] = int(parts[0], 16)
        for name, least, most in (("dot", "VLDR", 30000), ("biquad", "VMUL", 60000), ("poly", "VMUL", 70000)):
            if name not in addrs:
                check(f"the loops export {name}", sorted(addrs), name)
                continue
            text = run("--bench", f"{addrs[name]:#x}:2", image=tmp / "f.i32")
            ops = next((l for l in text.splitlines() if l.strip().startswith("ops:")), "")
            shares = {op: float(share) for op, share in re.findall(r"(\w+) ([\d.]+)%", ops)}
            count = re.search(r"-> returned +(\d+) instructions", text)
            check(f"{name}: scalar VFP and no NEON, and it runs to its return",
                  (least in shares, [k for k in shares if k.startswith("VN_")],
                   bool(count) and int(count[1]) // 2 > most), (True, [], True))
        got = _held_to_its_end("scalar-float-loops", 3_000_000, built=tmp / "f.dylib")
        check("the loops each to its end: two hundred thousand instructions through the loop, as the record "
              "has them", (got[0], got[1], got[2] >= 2, got[3] > 200_000, got[4]) if len(got) == 5 else got,
              (0, 4, True, True, 2))


# Five loops of NEON and their own bookkeeping. Each takes r0 = a 64 KB scratch
# buffer.
_VECTOR_LOOPS = r"""
    .syntax unified
    .text
    .arm
@ r0 = a 64 KB scratch buffer.
@ ---- nd: NEON on D registers and nothing else
    .globl _nd
    .align 2
_nd:
    mov r1, #4096
    vmov.f32 d0, #1.0
    vmov.f32 d1, #0.5
    vmov.f32 d2, #2.0
1:
    vadd.f32 d4, d2, d0
    vsub.f32 d16, d2, d0
    vmul.f32 d22, d16, d1
    vadd.f32 d5, d4, d22
    vmul.f32 d20, d16, d4
    vmul.f32 d17, d16, d5
    vsub.f32 d3, d20, d17
    vadd.f32 d18, d22, d20
    subs r1, r1, #1
    bne 1b
    bx lr
@ ---- nq: the same on Q registers
    .globl _nq
    .align 2
_nq:
    mov r1, #4096
    vmov.f32 q0, #1.0
    vmov.f32 q1, #0.5
    vmov.f32 q2, #2.0
1:
    vadd.f32 q4, q2, q0
    vsub.f32 q8, q2, q0
    vmul.f32 q11, q8, q1
    vadd.f32 q5, q4, q11
    vmul.f32 q10, q8, q4
    vmul.f32 q9, q8, q5
    vsub.f32 q3, q10, q9
    vadd.f32 q12, q11, q10
    subs r1, r1, #1
    bne 1b
    bx lr
@ ---- sd: a single loaded into the low half and the D register read whole
    .globl _sd
    .align 2
_sd:
    mov r1, #4096
    vmov.f32 d0, #1.0
    vmov.f32 d1, #0.5
    vmov.f32 d2, #2.0
1:
    vldr s0, [r0, #16]
    vldr s4, [r0, #20]
    vadd.f32 d4, d2, d0
    vldr s2, [r0, #24]
    vsub.f32 d16, d2, d0
    vmul.f32 d22, d16, d1
    vstr s8, [r0, #32]
    vldr s8, [r0, #28]
    vmul.f32 d20, d16, d4
    subs r1, r1, #1
    bne 1b
    bx lr
@ ---- iq: integer lanes, the shapes of an inverse transform
    .globl _iq
    .align 2
_iq:
    mov r1, #4096
    vmov.i16 q0, #3
    vmov.i16 q1, #5
    vmov.i16 q2, #7
    vmov.i16 d6, #9
1:
    vadd.i16 q4, q2, q0
    vsub.i16 q8, q2, q0
    vmull.s16 q11, d16, d6[0]
    vmlal.s16 q11, d17, d6[1]
    vrshr.s16 q5, q4, #3
    vqrshrn.s32 d18, q11, #4
    vtrn.16 q4, q8
    vmul.i16 q9, q8, q5
    vqmovun.s16 d20, q9
    vst1.8 {d20}, [r0]
    vld1.16 {d24, d25}, [r0]
    vswp d24, d25
    subs r1, r1, #1
    bne 1b
    bx lr
@ ---- gq: the forms that go a lane at a time
    .globl _gq
    .align 2
_gq:
    mov r1, #4096
    vmov.i16 q0, #3
    vmov.i16 q1, #5
    vmov.i16 q2, #7
1:
    vqadd.s16 q4, q2, q0
    vshl.i16 q8, q2, #3
    vmax.s16 q9, q8, q4
    vabd.u8 q10, q8, q4
    vaddl.u8 q11, d16, d17
    vshr.s16 q12, q11, #2
    vceq.i16 q13, q12, q4
    vbsl q13, q8, q9
    vext.8 q14, q13, q4, #3
    vmovn.i16 d6, q14
    vrev32.16 q3, q14
    vcvt.s32.f32 q7, q3
    subs r1, r1, #1
    bne 1b
    bx lr
"""


@tier("local")
def check_vector_loops_run_to_their_ends_as_on_record() -> None:
    """Loops of NEON, and the functions of the staged image that are most NEON, to their ends as on record.

    What check_scalar_float_loops_run_to_their_ends_as_on_record asks
    of scalar floating point is asked of vectors: five loops assembled here
    -- f32 arithmetic on D registers, which is how a compiler writes scalar
    float code for armv7; the same on Q registers; a single loaded into the
    low half of a register that the next instruction reads whole; the integer
    shapes of an inverse transform, each a host instruction; and a dozen
    forms that go a lane at a time -- and two functions of the staged image,
    a quarter and a sixth NEON by the instructions they run. Each has to be
    what it is said to be by its instructions and return, and the loops have
    to run through the Rust loop as the record has them, which is how they
    ran through the C++ interpreter (`--interpreter-diff lockstep`), a run at a
    time; the staged image's two are among the functions the scalar check
    puts through it. `m32run --loop-diff`, which compared two loops at a
    function's end and timed them, went with the plain C++ loop.
    """
    print("\nvector loops run to their ends as on record")
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  \033[33mskip\033[0m no m32run or no image")
        return

    def bench(addr, image):
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--bench", f"{addr:#x}:2"],
                           capture_output=True, text=True)
        text = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        ops = next((l for l in text.splitlines() if l.strip().startswith("ops:")), "")
        count = re.search(r"-> returned +(\d+) instructions", text)
        return ({op: float(share) for op, share in re.findall(r"(\w+) ([\d.]+)%", ops)},
                int(count[1]) // 2 if count else 0)

    # The two functions, and what they come to, are the overlay's.
    known = fixture_values("check_vector_loops_run_to_their_ends_as_on_record")
    fn = known and _functions("neon_quarter", "neon_sixth")
    if fn:
        for name, addr in (("a function of the image that is a quarter NEON", int(fn["neon_quarter"], 16)),
                           ("a function of the image that is a sixth NEON", int(fn["neon_sixth"], 16))):
            shares, count = bench(addr, PRIMARY_IMAGE)
            vector = sum(v for k, v in shares.items() if k.startswith("VN_"))
            check(f"{name}: it is, and it runs to its return",
                  (vector > known["vector_share_over"], "VN_MUL" in shares, count > known["returned_after_over"]),
                  (True, True, True))

    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "n.s").write_text(_VECTOR_LOOPS)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-mfpu=neon-vfpv4",
             "-miphoneos-version-min=8.0", "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign",
             "-install_name", "@executable_path/n.dylib", str(ROOT / "tools/inject/libSystem.tbd"),
             str(tmp / "n.s"), "-o", str(tmp / "n.dylib")], capture_output=True, text=True)
        if r.returncode != 0:
            check("the vector loops build", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "n.dylib"), str(tmp / "n.i32")],
                           capture_output=True, text=True)
        if r.returncode != 0:
            check("the vector loops lower", r.stderr.strip()[-800:], "")
            return
        addrs = {}
        for line in subprocess.run(["nm", str(tmp / "n.dylib")], capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                addrs[parts[2].lstrip("_")] = int(parts[0], 16)
        # The name, the opcodes it has to be made of and how many instructions a call at least.
        for name, made_of, most in (("nd", ("VN_MUL", "VN_ADD", "VN_SUB"), 40000),
                                    ("nq", ("VN_MUL", "VN_ADD", "VN_SUB"), 40000),
                                    ("sd", ("VLDR", "VN_MUL", "VSTR"), 40000),
                                    ("iq", ("VN_MULL", "VN_QRSHRN", "VN_TRN", "VN_RSHR", "VN_QMOVN"), 50000),
                                    ("gq", ("VN_QADD", "VN_SHL", "VN_ABD", "VN_CMP", "VN_EXT", "VN_REV"), 50000)):
            if name not in addrs:
                check(f"the loops export {name}", sorted(addrs), name)
                continue
            shares, count = bench(addrs[name], tmp / "n.i32")
            check(f"{name}: mostly vectors, and it runs to its return",
                  ([op for op in made_of if op not in shares],
                   sum(v for k, v in shares.items() if k.startswith("VN_")) > (25 if name == "sd" else 75),
                   count > most), ([], True, True))
        got = _held_to_its_end("vector-loops", 3_000_000, built=tmp / "n.dylib")
        check("the five each to its return: two hundred thousand instructions through the loop, as the record "
              "has them", (got[0], got[1], got[2], got[3] > 200_000, got[4]) if len(got) == 5 else got,
              (0, 5, 5, True, 2))


@tier("local")
def check_a_guests_record_is_the_rust_interpreters_in_every_loop() -> None:
    """Every record a guest runs is run by the Rust interpreter, in whichever loop, and there is no C++ interpreter.

    The Rust loop was the only loop a slice with no debug facility ran in,
    and execute() -- the C++ interpreter, one instruction of it -- was still
    what ran a guest's record everywhere else: every record of a slice with a
    trace, a watch, the opcode count or the profile armed, the self-armed
    profile's window among them, which real sessions run; a record the Rust
    loop handed back; and stepOne, which compiled code falls back on. Each of
    those became a step of the Rust side's (ios32_interpreter_step, or the
    observing ios32_interpreter_step_checked while a memory watch is armed), and
    execute() was kept for one caller, m32run --interpreter-diff, which held the
    Rust to it.

    execute() is deleted, with everything only it used: the shifter and the
    second operand, the loads and stores, the multiplies' and the block
    moves' C++, the scalar floating point, NEON's door and the lane
    arithmetic behind it (core/src/interp/execute.cpp, neon_op.cpp,
    neon_helpers.cpp and the tail of interpreter.cpp), the door --interpreter-diff ran
    it through (stepRecordCxx), and the switch that told an interpreter to
    use it (setCxxExecute), which was also what a library built for another
    layout fell back on. What the C++ still is: the loop of the facilities
    -- its fetch, its fusion of a compare with its branch, its arrivals, and
    the facilities themselves, which read the registers after a record as
    they did -- and the host's answers to the three records that are its own,
    SVC, BKPT and UDF (core/src/interpreter/host_record.cpp). A record no lowering
    makes, which execute() ran and no guest has, is a stop the Rust gives.

    What held the Rust to execute() through each loop holds it to the record
    of what execute() answered: `lockstep --instrumented` through the loop the
    facilities have, and `lockstep --watched` under a memory watch over the
    whole space, where every store is told to the watch as IOS32_MWATCH has
    it told.
    """
    print("\na guest's record is the Rust interpreter's in every loop")
    run = read_source("core/src/interpreter/run.cpp")
    src = read_source("core/src/interpreter.cpp")
    cpu_h = read_source("core/include/ios32/cpu.h")
    abi = (ROOT / "rust/crates/ios32-core/src/interpreter.rs").read_text()
    header = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    probe = read_source("core/host/m32run/probe_interpreter_diff.cpp")
    check("the loop the debug facilities have runs a record by a step of the Rust side's, and by nothing else",
          ("        // The record itself: the Rust side's, a step.\n"
           "        if (!stepGuest(*in, pc, &next_pc)) {\n" in run,
           "    const bool other_facility = trace_ || count_ops_ || g_watch_budget != 0 ||\n"
           "                                detail::g_mwatch_hi != 0;\n" in run),
          (True, True))
    check("...so do stepRecord and stepOne, and runRecord is stepRecord with r15 put back",
          ("bool Interpreter::stepRecord(const Record& in, uint32_t pc, uint32_t* next_pc) {\n"
           "    stop_ = StopReason::Running;\n"
           "    if (stepGuest(in, pc, next_pc)) return true;\n" in run,
           "    uint32_t next_pc = pc + in->size;\n"
           "    // The Rust side's step, as the loop of the facilities runs a record; a\n"
           "    // fault in it lands on the pad the compiled body's caller armed.\n"
           "    const bool ran = stepGuest(*in, pc, &next_pc);\n" in run,
           "        const bool ran = stepRecord(in, at, &next);\n" in cpu_h),
          (True, True, True))
    # stepOne is what compiled code and the block JIT fall back on, an instruction at a time. It, the
    # loop of the facilities and stepRecord each set the window's base, the door back and a run's one
    # flag before every step (prepareStep): sixteen host instructions of the forty-five stepOne ran
    # around the call. All three are the interpreter's for its whole life.
    check("what a step needs of the interpreter is set when the interpreter is made, and nothing is set before a "
          "step: the window's base, the callbacks, and IOS32_FPWATCH's flag",
          ("    base_ = memory_.base();\n    run_flags_ = floatFlags();\n" in src,
           "    const Ios32InterpreterHost* host_ = &kRustHost;\n" in cpu_h,
           re.findall(r"prepareStep", src + cpu_h),
           "                                      (plain ? IOS32_INTERPRETER_PLAIN_ARRIVAL : 0) | floatFlags());\n" in run),
          (True, True, [], True))
    parts = sorted(p.name for p in (ROOT / "core/src/interpreter").iterdir())
    check("what is left of the C++ interpreter is two parts of interpreter.cpp, the loop of the facilities and the "
          "host's records",
          (parts, re.findall(r'#include "interpreter/(\w+)\.cpp"', (ROOT / "core/src/interpreter.cpp").read_text())),
          (["host_record.cpp", "run.cpp"], ["run", "host_record"]))
    if M32RUN.exists():
        names = subprocess.run(["nm", "-C", str(M32RUN)], capture_output=True, text=True).stdout
        check("...and m32run has the step and the host's records of it",
              ("ios32::Interpreter::stepRecord(" in names, "ios32::Interpreter::hostRecord(" in names),
              (True, True))
    check("a step's answers but \"it ran\" are one function's: a fault is landed on the pad that is armed, the "
          "fault a guest asked for of the null page with the address the Rust said, the three stops go to the "
          "host, and a store the plain step met a watch at is made by the step that tells the watch",
          ("__attribute__((noinline, cold))\nbool Interpreter::stepLeft(uint32_t answer, const Record& in, uint32_t pc, "
           "uint32_t* next_pc) {\n" in run,
           "            if (in.op == OP_SVC || in.op == OP_UDF || in.op == OP_BKPT) return hostRecord(in, pc);\n"
           "            answer = ios32_interpreter_step_checked(core(), rec, pc, next_pc);\n" in run,
           "            g_fault_addr = fault_addr_;\n            [[fallthrough]];\n        case IOS32_STEP_FAULT:\n"
           in run,
           "            if (g_fault_armed) {\n                g_fault_armed = 0;\n"
           "                _longjmp(g_fault_jmp, 1);\n            }\n            fault_addr_ = g_fault_addr;\n"
           "            stop_ = StopReason::MemoryFault;\n            return false;\n" in run,
           "    return self->stepLeft(IOS32_STEP_HOST, *reinterpret_cast<const Record*>(rec), pc, next_pc) ? 1u\n" in run),
          (True, True, True, True, True))
    check("...the step that observes is the one a record is run by while a memory watch is armed, asked a record",
          ("    const uint32_t r = __builtin_expect(check_ != nullptr || *mwatch_hi_ != 0, 0)\n"
           "                           ? ios32_interpreter_step_checked(core(), rec, pc, next_pc)\n"
           "                           : ios32_interpreter_step(core(), rec, pc, next_pc);\n" in run,
           "    unsafe { stepped::<false>(cx, rec, pc, next_pc) }\n" in abi,
           "    unsafe { stepped::<true>(cx, rec, pc, next_pc) }\n" in abi,
           "uint32_t ios32_interpreter_step(Ios32Interpreter* in, const Ios32Record* rec, uint32_t pc, uint32_t* next_pc);\n"
           in header, "uint32_t ios32_interpreter_step_checked(Ios32Interpreter* in, const Ios32Record* rec, uint32_t pc,\n"
           in header),
          (True, True, True, True, True))
    part = (ROOT / "core/src/interpreter/host_record.cpp").read_text()
    check("the host's three have a part of their own: UDF and BKPT stop, and SVC is the kernel's answer or the "
          "stop",
          (part.startswith("// Part of core/src/interpreter.cpp: the three records that are the host's -- SVC, BKPT "
                           "and UDF -- "),
           # Under the host's FPCR, and the guest's mode put in again by the guest's next float instruction and
           # not here (FPSCR's mode, ios32/fp_mode.h).
           "bool Interpreter::hostRecord(const Record& in, uint32_t pc) {\n    FpGuestScope* const fp = fp_scope_;\n"
           "    if (fp && fpMutation() != FpMutation::Svc) fp->host();\n"
           "    fpcrAtDispatch(*this, kFpcrAtSupervisorCall);\n    bool answered = false;\n    switch (in.op) {\n"
           "        case OP_UDF:\n            stop_pc_ = pc;\n            stop_ = StopReason::Undefined;\n            break;\n"
           "        case OP_SVC:\n            answered = supervisorCall(in, pc);\n            break;\n" in part
           and "            break;\n    }\n    // For whoever says what the guest stopped at.\n"
               "    if (!answered) stop_record_ = &in;\n    return answered;\n}\n" in part and "fp->guest()" not in part,
           "bool Interpreter::supervisorCall(const Record& in, uint32_t pc) {\n" in part,
           "    stop_pc_ = pc;\n    stop_ = StopReason::Supervisor;\n    return false;\n}\n" in part,
           len(re.findall(r"supervisorCall\(in, pc\)", src))),
          (True, True, True, True, 1))
    loop = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    check("a record no lowering makes is a stop the Rust gives, as an unsupported one is, with nothing changed: "
          "nothing runs it, and --interpreter-diff counts it and holds no record of it",
          ("        Err(Leave::Unmade) => {\n            cx.stop = Refusal::Unsupported.reason();\n"
           "            cx.stop_pc = pc;\n            Err(Unstepped::Unmade)\n" in loop,
           "            // IOS32_STEP_STOP, IOS32_STEP_UNMADE: the Rust side has said why.\n            return false;\n"
           in run,
           "    const bool stopped = r == IOS32_STEP_STOP || r == IOS32_STEP_UNMADE;\n"
           "    out->unmade = r == IOS32_STEP_UNMADE;\n" in probe,
           "    if (stopped) out->dirty = changed();\n" in probe,
           "    if (t.differences || f.partway || f.unmade) {\n" in probe),
          (True, True, True, True, True))
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  \033[33mskip\033[0m no m32run or no image")
        return
    # The record's lockstep is of the binary the staged image is made from, by whose SHA-256 its
    # lines are named: lockstep builds the image itself. Those lines are the private overlay's record
    # (tools/frozen.py).
    from tools import frozen
    record = str(frozen.PARTS["interpreter"].overlay)
    binary = frozen.staged_app()
    if not binary:
        print("  \033[33mskip\033[0m the binary the record's lockstep is of is not staged")
        return
    # How many functions it has, its lines and its stores, are the overlay's.
    staged = _staged_lockstep()
    if staged is None:
        return

    def lockstep(*args):
        """A hold of lockstep: its status, the loop it says it went through, the stores told to a watch, the
        instructions it ran, and the lines it held."""
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args, "lockstep", str(binary[0]), record],
                           capture_output=True, text=True)
        m = re.search(rf"interpreter-diff lockstep: {staged['functions']} functions through ([^(]+) \(.*?import "
                      r"returns, (?:(\d+) stores told to the memory watch, )?(\d+) runs by the Rust and the host",
                      r.stdout)
        held = re.search(r"frozen: (\d+) lines of interpreter/(?:watched/)?lockstep/", r.stdout)
        return ((r.returncode, m[1], int(m[2] or 0), int(m[3]), int(held[1]) if held else 0) if m
                else (r.returncode, r.stdout[-400:]))

    plain = lockstep()
    inst = lockstep("--instrumented")
    check("lockstep --instrumented: every function of the image through the loop the facilities have with the "
          "Rust's records under it, as the record has it: the lines and the instructions of the Rust loop's own "
          "hold",
          (plain, inst[:2], inst[3:] == plain[3:]),
          ((0, "the Rust loop", 0, plain[3], staged["lockstep_lines"]), (0, "the loop the debug facilities have"),
           True))
    watched = lockstep("--watched")
    check("lockstep --watched: under a memory watch over everything, so each store is told to the watch: tens "
          "of thousands of stores, the address, width, value and order the record has",
          (watched[:2], watched[2] > staged["watched_stores_over"], watched[3:] == plain[3:]),
          ((0, "the loop the debug facilities have, under a memory watch"), True, True))
    r = subprocess.run([str(M32RUN), "--interpreter-diff", "--watched", "--mutate", "strb-wide", "lockstep",
                        str(binary[0]), record], capture_output=True, text=True)
    check("...a byte stored as a word is not what the watch was told on record",
          (r.returncode, len(re.findall(r"(?m)^frozen interpreter/watched/lockstep/\S+: NOT THE RECORD'S ANSWER", r.stdout))
           > 10), (1, True))


@tier("local")
def check_the_interpreter_answers_as_on_record() -> None:
    """tests/frozen/interpreter.txt: gen, corpus and lockstep, held to a record of what the C++ interpreter answered.

    `m32run --interpreter-diff` held the Rust interpreter to the C++ execute() by
    running both, and execute() is deleted. What the three modes drawn from
    a seed ask is on record, as the other parts' differentials are: a digest
    a chunk -- a thousand records of gen against three register files each, a
    thousand distinct records of the staged image against eight, eight of its
    functions through a loop -- of what was asked and of what execute()
    answered, made with both engines running and nothing between them, and a
    path after a mode's arguments holds the Rust alone to it, with the host's
    own answers to the three records that are the host's. The image's lines
    are named by its SHA-256 and are skipped in a tree that has no such
    image.

    The record cannot be made again: there is no execute() to make it of. So
    the check holds three things where it held four: every hold passes, in
    the Rust loop and in the loop the debug facilities have; making the
    record is refused, with the reason and the commit that could; and every
    mistake `--mutate` has the Rust commit, and every kind of `--tamper`,
    fails the hold in the modes whose comparison of two engines caught it --
    the fetch that walks off the straight line in lockstep alone, and there
    only in the Rust loop, whose fetch it is.

    What the comparison of two engines held and those lines did not is on
    record with them. What a memory watch was told: gen and corpus step under a
    watch over the whole space, and how many stores it was told of and the
    address, width and value of each in order, over every run that did not
    fault, is a line of each (`told`); lockstep under `--watched` is a record
    of its own, with what the watch was told in every run's digest, through
    the loop the facilities have and the step that observes. The null-page
    switch: gen and corpus with `--null-page`, the switch on as every
    process has it -- for the ten loads of one or two registers, of which
    alone execute() asked it -- are records of their own. And the
    loops: lockstep's lines are held through the Rust loop as an app runs it
    (`--plain`), through the loop of the facilities by the observing step
    and by the plain one, and with the null-page switch on in either loop --
    the staged image's first page is not mapped, so its lines are the same
    there, and execute() made them the same.

    And where a function runs on. The record's lockstep gives a function two
    thousand steps; four checks ran lockstep live for longer -- every function
    of the staged image at six hundred thousand, and loops and probes they
    build themselves each to its end, two of them from twelve seeds. Those
    runs are on record too: the image's by its SHA-256, and the four
    binaries, which are kept beside the record (tests/frozen/interpreter/) as the
    checks' own sources built them on the day, by theirs. lockstep takes a
    Mach-O binary and builds its image itself, so that what is kept is the
    binary -- and the staged image's lockstep is over the binary that image is
    staged from, by whose SHA-256 its lines are named: a change to the
    lowering moves a staged image and not these lines. corpus alone is named
    by the image, being a census of its lowered records. A transfer of whole registers that faults partway, which a long
    run of the image meets three times, is settled before it is written
    down: what it was moving is put to nought in a record and in a hold.
    """
    print("\nthe interpreter against its record")
    from tools import frozen
    part = frozen.PARTS["interpreter"]
    record = part.path
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    gen3, gen7, gen99, corpus, lockstep, null_gen, null_corpus, watched, far, *kept_runs = [
        r for r in part.runs if not r.again]
    check("lockstep's lines are held five ways more: the Rust loop as an app runs it, the loop the debug "
          "facilities have by the step that observes and by the plain one, and each loop with the null-page "
          "switch on",
          [(r.args[1:-2], r.prefix) for r in part.runs if r.again],
          [(how, "interpreter/lockstep/") for how in (["--plain"], ["--instrumented"], ["--plain", "--instrumented"],
                                                 ["--null-page"], ["--null-page", "--instrumented"])])
    # corpus is named by an image, a census of lowered records, which a change to the lowering would
    # move: it is held over the image the record names, the staged binary as the commit the record
    # was made at lowered it (`make recorded-image`), whatever the lowering is now. lockstep is named
    # by the binary the image is staged from, and builds its image itself.
    binary = frozen.staged_app()
    RECORDED = frozen.RECORDED_IMAGE
    have = bool(binary) and RECORDED.exists() and record.exists() and all(
        any(l.startswith(f"interpreter/{mode}/{frozen.sha256(of)}/") for l in frozen.body(part.text()))
        for mode, of in (("corpus", RECORDED), ("lockstep", binary[0])))
    if not have:
        print("  (the image the record's corpus lines are of, or the binary its lockstep lines are of, is "
              "not in this tree: `make recorded-image` makes the image from the staged app)")
    # How many lines of the record are of that image and that binary, and what they come to, are the overlay's;
    # with none said, the lines of them are passed over as they are where they are not staged.
    staged = _staged_lockstep()
    have = have and staged is not None
    BINARY = binary[0] if binary else RECORDED
    check("the staged image's lockstep is over the binary the image is staged from, found as the Makefile's APP "
          "is, and corpus alone is over an image: the one the record names, made again from that binary by the "
          "lowering of the commit the record was made at",
          ([r.inputs.__name__ for r in part.runs if r.inputs is not None and "lockstep" in r.args
            and "3000000" not in r.args],
           [r.inputs.__name__ for r in part.runs if r.inputs is not None and "corpus" in r.args],
           'fixtures.app("primary")' in inspect.getsource(frozen.staged_app),
           "$(PYTHON) -m tools.fixtures where primary" in (ROOT / "Makefile").read_text(),
           frozen.RECORDED_LOWERING in (ROOT / "tests/frozen/interpreter.txt").read_text(),
           "git archive $(RECORDED_LOWERING) tools core/include/ios32" in (ROOT / "Makefile").read_text()),
          (["staged_app"] * 8, ["recorded_image"] * 2, True, True, True, True))
    if have:
        check("...and that image is the bytes the record's corpus lines name",
              frozen.sha256(RECORDED) in {l.split("/")[2] for l in frozen.body(part.text())
                                          if l.startswith("interpreter/corpus/")}, True)

    frozen_record_holds("interpreter", "the Rust interpreter, and the host for its three records,")
    lines = frozen.body(part.text())
    kinds = {k: [l for l in lines if l.startswith(f"interpreter/{k}/")]
             for k in ("gen", "corpus", "lockstep", "null-page/gen", "null-page/corpus", "watched/lockstep")}
    ends = ("/scratch", "/told")
    check("a thousand records of gen a line, three register files each, with a digest of what was asked beside "
          "the answers', and a line for the scratch block each seed leaves",
          (len(kinds["gen"]), sum(int(l.split()[1]) for l in kinds["gen"] if not l.split()[0].endswith(ends)),
           {len(l.split()) for l in kinds["gen"] if not l.split()[0].endswith(ends)},
           sum(l.split()[0].endswith("/scratch") for l in kinds["gen"])),
          (1157, 3 * 1_150_001, {4}, 3))
    if staged is not None:
        check("...a thousand distinct records of the image a line, eight register files each, and eight of its "
              "functions a line",
              (len(kinds["corpus"]), sum(int(l.split()[1]) for l in kinds["corpus"][:-2]) > staged["corpus_records_over"],
               len(kinds["lockstep"]),
               sum(int(l.split()[1]) for l in kinds["lockstep"][:-1]) > staged["lockstep_counted_over"]),
              (staged["corpus_lines"], True, staged["lockstep_lines"], True))
    def named(prefix: str) -> dict:
        """The record's lines of a prefix: what is after it in the name, and the words after the name."""
        return {l.split()[0][len(prefix):]: l.split()[1:] for l in lines if l.startswith(prefix)}

    told = {name[:-len("/told")].replace(frozen.sha256(RECORDED) if RECORDED.exists() else "no image", "IMAGE"): words
            for name, words in named("interpreter/").items() if name.endswith("/told")}
    check("...and a line for what a memory watch was told over a mode's runs that did not fault, which are most "
          "of them: how many stores, and each one's address, width and value in order",
          (sorted(told), all(390_000 < int(n) for n, _ in told.values()), int(told["gen/3"][0]) < 450_003,
           {len(words) for words in told.values()}),
          (["corpus/IMAGE", "gen/3", "gen/7", "gen/99", "null-page/corpus/IMAGE", "null-page/gen/3"] if have
           else sorted(told), True, True, {2}))
    plain, under = named("interpreter/gen/3/"), named("interpreter/null-page/gen/3/")
    check("gen and corpus with a load from the null page the fault a guest asked for are records of their own: "
          "the same runs asked, and other answers in most lines",
          (len(under), sorted(under) == sorted(plain),
           [k for k in under if under[k][:2] != plain[k][:2] and k not in ("scratch", "told")],
           sum(under[k][-1] != plain[k][-1] for k in under) > 100, len(kinds["null-page/corpus"])),
          (153, True, [], True, staged["corpus_lines"] if have else len(kinds["null-page/corpus"])))
    own, seen = named("interpreter/lockstep/"), named("interpreter/watched/lockstep/")
    if staged is not None:
        check("lockstep under a memory watch is a record of its own: the same functions from the same registers, "
              "the same memory at the end, and what the watch was told in the digest of every run that stores",
              (len(seen), sorted(seen) == sorted(own), [k for k in seen if seen[k][:-1] != own[k][:-1]],
               sum(seen[k][-1] != own[k][-1] for k in seen) > 400,
               [seen[k] == own[k] for k in seen if k.endswith("/end")]),
              (staged["lockstep_lines"], True, [], True, [True]))

    kept = {p.stem: frozen.sha256(p) for p in frozen.kept_loops()}
    by_seed = {seed: {name: named(f"interpreter/lockstep-3000000-{seed}/{digest}/") for name, digest in kept.items()}
               for seed in range(1, 13)}
    functions = {name: int(lines["0000"][0]) for name, lines in by_seed[1].items() if lines}
    check("where a function runs on: the four binaries kept beside the record -- the loops and probes four "
          "checks build -- each function to its end from the first seed, and the two probes from eleven more",
          (functions, {seed: sorted(name for name, lines in by.items() if lines) for seed, by in by_seed.items()
                       if seed > 1},
           len({tuple(by["neon-host-path"]["0000"]) for by in by_seed.values()}),
           [r.args[1:] for r in kept_runs][:2], len(kept_runs)),
          ({"neon-host-path": 7, "scalar-float-loops": 4, "vector-loops": 5, "vfp-inline-forms": 8},
           {seed: ["neon-host-path", "vfp-inline-forms"] for seed in range(2, 13)}, 12,
           [["lockstep", "{input}", "3000000"], ["--seed", "2", "lockstep", "{input}", "3000000"]], 12))
    check("...and every function of the staged image at six hundred thousand steps: the lines of its two "
          "thousand over again, and most of them other answers",
          (len(named("interpreter/lockstep-600000-1/")), far.args[1:]),
          (staged["lockstep_lines"] if have else len(named("interpreter/lockstep-600000-1/")),
           ["lockstep", "{input}", "600000"]))
    if have:
        r = subprocess.run(far.argv(str(part.record(far)), BINARY), capture_output=True, text=True, timeout=900)
        check("...three of whose functions end in a transfer of whole registers that faults partway, where the "
              "C++ does not decide what was moved: put to nought in the record and in the hold, and said",
              (r.returncode, re.findall(r"(\d+) vector transfers that faulted partway with what they were moving "
                                        r"put to nought", r.stdout)), (0, [str(staged["partway"])]))

    def held(run: frozen.Run, *before: str) -> tuple[int, str]:
        argv = run.argv(str(part.record(run)), BINARY if "lockstep" in run.args else RECORDED)
        argv[2:2] = before
        r = subprocess.run(argv, capture_output=True, text=True, timeout=900)
        return r.returncode, r.stdout

    modes = {"g": gen3}
    if have:
        modes = {"l": lockstep, "c": corpus, "g": gen3}
        said = {how: held(lockstep, *how)[1] for how in ((), ("--plain",), ("--instrumented",),
                                                         ("--plain", "--instrumented"), ("--watched",))}
        check("a hold of lockstep says which loop it went through",
              {how: (re.search(r"functions through ([^(]+) \(", out) or [None, out[-200:]])[1]
               for how, out in said.items()},
              {(): "the Rust loop", ("--plain",): "the Rust loop as an app runs it",
               ("--instrumented",): "the loop the debug facilities have",
               ("--plain", "--instrumented"): "the loop the debug facilities have",
               ("--watched",): "the loop the debug facilities have, under a memory watch"})
        rc, out = held(lockstep, "--instrumented", "--mutate", "fused-fall")
        check("...and in the loop the facilities have the Rust loop's own mistake of the fetch is no mistake", rc, 0)
    rc, out = held(gen3)
    check("a hold says how much it ran and by whom, and names no difference",
          (rc, bool(re.search(r"interpreter-diff gen: .* 450003 runs by the Rust and the host", out)),
           bool(re.search(r"frozen: 153 lines of interpreter/gen/3/, all as ", out))), (0, True, True))
    kinds = subprocess.run([str(M32RUN), "--interpreter-diff", "mutations"], capture_output=True, text=True).stdout.split()
    caught = {k: "".join(letter for letter, run in modes.items() if held(run, "--mutate", k)[0] == 1) for k in kinds}
    # The modes that caught each while they compared two engines, by the same letters -- lockstep,
    # corpus, gen -- with the two oracles' left out: those are
    # check_the_interpreters_plain_loop_is_rust_and_there_is_no_other's to run.
    table = {k: "".join(c for c in v if c in "lcg") for k, v in _MISTAKES.items()}
    check("every mistake the Rust can be told to commit fails the hold, in the modes whose comparison of two "
          "engines caught it",
          caught, table if have else {k: v.replace("l", "").replace("c", "") for k, v in table.items()})
    check("...thirty-six of them, each failing gen's hold but the fetch's, which is lockstep's alone",
          (len(kinds), sorted(k for k in kinds if "g" not in caught[k])), (36, ["fused-fall"]))
    if have:
        seen = sorted(k for k in kinds if "l" in table[k])
        loops = {"the facilities' loop": (lockstep, "--instrumented"), "under a watch": (watched,)}
        check("...and what lockstep's hold sees, its hold through the loop the debug facilities have sees, and so "
              "does the hold under a memory watch -- but the fetch's, which is the Rust loop's and not that loop's",
              {name: sorted(k for k in seen if held(run, *how, "--mutate", k)[0] == 1)
               for name, (run, *how) in loops.items()},
              {name: [k for k in seen if k != "fused-fall"] for name in loops})
        modes = {**modes, "w": watched, "n": null_corpus}
    modes = {**modes, "N": null_gen}
    spoiled = {what: [held(run, "--tamper", what)[0] for run in modes.values()]
               for what in ("reg", "flag", "next", "memory")}
    check("...and an answer spoiled after the fact -- a register, a flag, the next pc, a byte of memory -- "
          "fails every hold, the null-page ones and the watched one among them",
          spoiled, {what: [1] * len(modes) for what in spoiled})
    wrong = {letter: sorted({l.split()[1].rstrip(":").rsplit("/", 1)[1] if letter != "w" else "a run's line"
                             for l in held(run, "--tamper", "told")[1].splitlines()
                             if l.startswith("frozen interpreter/") and "NOT THE RECORD'S ANSWER" in l})
             for letter, run in modes.items()}
    check("what a memory watch was told is held by itself: a value it was told spoiled, with every register and "
          "byte as it should be, fails the line that is of what it was told in gen and corpus and no other, "
          "every line of lockstep under a watch that stores, and nothing of lockstep without one",
          wrong, {letter: {"l": [], "w": ["a run's line"]}.get(letter, ["told"]) for letter in modes})
    rc, out = held(gen3, "--mutate", "thumb-pattern")
    named = re.findall(r"(?m)^frozen (interpreter/gen/3/\d+): ([A-Z' ]+)", out)
    check("a hold that fails names the lines that are not the record's, and says it is the answers that are not",
          (rc, len(named) > 0, {why for _, why in named}), (1, True, {"NOT THE RECORD'S ANSWER"}))
    if named:
        r = subprocess.run([str(M32RUN), "--interpreter-diff", "gen", "150000", "3", "list", named[0][0]],
                           capture_output=True, text=True, timeout=900)
        listed = [l for l in r.stdout.splitlines() if l.startswith(named[0][0] + " pc ")]
        check("...and `list` prints such a line's runs, a record and a register file each with what was answered",
              (r.returncode, len(listed), all(" | answered " in l and " | from r0=" in l for l in listed)),
              (0, 3000, True))
    src = read_source("core/host/m32run/probe_interpreter_diff.cpp")
    check("a hold runs the Rust alone, each run's answer into the line being held, and refuses what no record "
          "was made of: a run wrong by itself, a transfer that faults partway in gen or corpus, a record no "
          "lowering makes; and `record` is refused before anything is run",
          ("        step(*e.in, rec, pc, &o, &e.check);\n" in src,
           "        if (f) onRecord(f, rec, pc, j, start, o, *e.in, e.w);\n" in src,
           "    if (t.differences || f.partway || f.unmade) {\n" in src,
           '    if (ask.record) return noRecord("gen");\n' in src,
           '    if (ask.record) return noRecord("corpus");\n' in src,
           '            if (ask.record) return noRecord("lockstep");\n' in src,
           '    if (record && !rust_made) return noRecord(mode);\n' in src,
           re.findall(r"stepCxx|stepOther|outcomeDiff|forgivePartway|\bPair\b|p\.ia\b|setCxxExecute", src)),
          (True, True, True, True, True, True, True, []))


# The watches the private overlay's tests/mwatch_oracle.txt has the lines of, each over `m32run IMAGE
# --no-bridge`: the stack, a page of the image's data with a budget that runs out, a few bytes of it,
# the page the loader writes with no interpreter running, the first stores of all, and every store
# there is -- which, being where the image's data is, are the private overlay's (the table of
# check_a_memory_watch_prints_what_execute_printed). The last is kept as its count and SHA-256.
# IMAGE there is the image the file names, which is the image the interpreter's record names
# (tools/frozen.py's RECORDED_IMAGE, `make recorded-image`): a change to the lowering moves the
# staged image and not that one.


def _mwatch_lines(watch: str, *args: str) -> tuple[int, list[str]]:
    """What IOS32_MWATCH=`watch` prints of `m32run IMAGE args`: the line that says it is armed and a line a
    store, with each thread's number put to the order threads appear in. And the status."""
    from tools import frozen
    r = subprocess.run([str(M32RUN), str(frozen.RECORDED_IMAGE), *args], capture_output=True,
                       env={**os.environ, "IOS32_MWATCH": watch})
    threads: dict[str, int] = {}
    lines = [re.sub(r"on thread (\d+)", lambda m: f"on thread {threads.setdefault(m[1], len(threads) + 1)}", l)
             for l in r.stderr.decode("utf-8", "replace").splitlines()
             if l.startswith(("ios32: mw ", "ios32: watching writes "))]
    return r.returncode, lines


def _mwatch_oracle(watches) -> str:
    """The overlay's tests/mwatch_oracle.txt as `m32run IMAGE --no-bridge` would make it now: the same watches,
    and the words of the file that say what it is. It was made of the C++ interpreter's lines and is not
    made again; this is what the tree's own are held to it by."""
    import hashlib
    from tools import frozen
    out = ["# What IOS32_MWATCH prints of `m32run IMAGE --no-bridge`, the staged image's initialisers and its",
           "# entry as far as the first import, under each of the watches below: the line that says the watch",
           "# is armed, then a line a store -- where, the value at its width, the pc of the instruction that",
           "# made it, the thread (numbered here in the order threads appear), and lr and the return addresses",
           "# up the r7 chain of the interpreter that was running, if one was. Made with every record run by",
           "# execute(), the C++ interpreter (`m32run IMAGE --cxx-execute --no-bridge`), at the last commit",
           "# that had it, while the Rust interpreter printed the same bytes; and held to by",
           "# check_a_memory_watch_prints_what_execute_printed. A watch whose lines are many is their count",
           "# and SHA-256. See docs/debugging.md.",
           f"# image {frozen.sha256(frozen.RECORDED_IMAGE)}"]
    for watch in watches:
        rc, lines = _mwatch_lines(watch, "--no-bridge")
        if rc != 0:
            raise SystemExit(f"IOS32_MWATCH={watch}: status {rc}")
        if len(lines) > 400:
            digest = hashlib.sha256("".join(l + "\n" for l in lines).encode()).hexdigest()
            out.append(f"# watch {watch}: {len(lines)} lines, sha256 {digest}")
        else:
            out += [f"# watch {watch}", *lines]
    return "\n".join(out) + "\n"


@tier("local")
def check_a_memory_watch_prints_what_execute_printed() -> None:
    """IOS32_MWATCH end to end: m32run arms the watch as the app does, and its lines are the record kept of them.

    The watch's lines were never tried end to end. m32run had no way to arm
    one, so what holds what a watch is told -- `--interpreter-diff --watched`, the
    `told` lines of the record -- holds the address, the width and the value
    handed to detail::reportWrite, and nothing held the line that function
    prints: the pc it attributes a store to, the writer it describes, the
    budget that disarms it. m32run reads IOS32_MWATCH now, once it has loaded
    an image, by the function the launcher reads it by as a session starts.

    The lines are held to a record of what they were when execute(), the C++
    interpreter, ran every record: six watches over the staged image's
    initialisers and entry, thousands of stores under the widest. It was made at
    the last commit that had execute() -- `m32run IMAGE --cxx-execute` told
    every interpreter of a process to run its records that way, and went
    with it -- while the Rust printed the same bytes, and is not made again.
    Being of the staged image, it is the private overlay's: tests/mwatch_oracle.txt
    under it (tools/fixtures.py's private_root()).

    The first run under a watch found a fault. The watch says who wrote by
    the interpreter that last ran an instruction on the thread, and that
    pointer outlived its interpreter: a store the host made afterwards was
    described from a frame that had been given back -- another lr in every
    process -- and its r7 was followed as a chain wherever it led, which here
    was out of the guest's window. ~Interpreter takes it out.
    """
    print("\na memory watch prints what execute() printed")
    from tools import frozen
    oracle = fixtures.private_root() / "tests/mwatch_oracle.txt"
    memory = read_source("core/src/guest_memory.cpp")
    diag = read_source("core/host/guest_runtime/diagnostics.mm")
    host = read_source("core/host/m32run.cpp")
    check("the variable is read in one place, asked by the launcher as a session starts and by m32run once it "
          "has loaded an image, and said in the same words",
          (memory.count('getenv("IOS32_MWATCH")'), (diag + host).count('getenv("IOS32_MWATCH")'),
           "        if (armMemoryWatchFromEnvironment(&lo, &hi, &budget))\n"
           '            logf("ios32: watching writes to %#x..%#x for %u writes", lo, hi, '
           "static_cast<unsigned>(budget));\n" in diag,
           "        if (armMemoryWatchFromEnvironment(&lo, &hi, &stores))\n"
           '            fprintf(stderr, "ios32: watching writes to %#x..%#x for %u writes\\n", lo, hi,\n' in host,
           "    if (!w || sscanf(w, \"%x:%x:%u\", &from, &to, &stores) != 3) return false;\n"
           "    setMemoryWatch(from, to, stores);\n" in memory),
          (1, 0, True, True, True))
    check("an interpreter that is going is no longer who the watch says wrote",
          (re.search(r"Interpreter::~Interpreter\(\) \{\n(?:[^}]*\n)?    recompilerForgetWatchInterpreter\(this\);\n\}\n",
                     read_source("core/src/interpreter.cpp")) is not None,
           "void recompilerForgetWatchInterpreter(const Interpreter* interpreter) {\n"
           "    if (g_watch_interpreter == interpreter) g_watch_interpreter = nullptr;\n}\n" in read_source("core/src/recompiler_runtime.cpp")),
          (True, True))
    check("the switch the record was made with went with execute(): no interpreter is told whose its records "
          "are",
          re.findall(r"cxx-execute|setCxxExecute\w*|cxx_execute\w*", host + read_source("core/include/ios32/cpu.h")),
          [])
    if not oracle.exists():
        print("  \033[33mskip\033[0m no tests/mwatch_oracle.txt in the private overlay")
        return
    text = oracle.read_text()
    image = re.search(r"(?m)^# image ([0-9a-f]{64})$", text)
    check("the overlay's tests/mwatch_oracle.txt says which image it is of", bool(image), True)
    if not (M32RUN.exists() and frozen.RECORDED_IMAGE.exists() and image
            and frozen.sha256(frozen.RECORDED_IMAGE) == image[1]):
        print("  \033[33mskip\033[0m no m32run, or not the image the record is of (`make recorded-image`)")
        return
    known = fixture_values("check_a_memory_watch_prints_what_execute_printed")
    if known is None:
        return
    watches = known["watches"]
    check("what the watch prints now, with the Rust interpreter running every record, is the record's bytes",
          _mwatch_oracle(watches) == text, True)
    sections = re.findall(r"(?m)^# watch (\S+?)(?:: (\d+) lines, sha256 [0-9a-f]{64})?\n((?:(?!#).*\n)*)", text)
    by = {watch: body.splitlines() for watch, _count, body in sections}
    check("six watches: the stack, a page of data with a budget that runs out, two byte stores, the page "
          "the loader writes, the first stores of all, and every store, which is its count and a digest",
          ([watch for watch, _c, _b in sections], [int(c) for _w, c, _b in sections if c],
           [len(by[w]) for w in watches[:5]]),
          (list(watches), [known["widest_stores"]], known["lines"]))
    widths = sorted({m for lines in by.values() for l in lines for m in re.findall(r"\((\d) bytes\)", l)})
    check("...stores of one, two, four and eight bytes among the lines kept whole",
          widths, ["1", "2", "4", "8"])
    lo, hi, budget = watches[1].split(":")
    check("a budget that runs out disarms the watch: forty lines and no more of a page that is stored to "
          "thousands of times",
          (by[watches[1]][0], len(by[watches[1]]) - 1),
          (f"ios32: watching writes to {int(lo, 16):#x}..{int(hi, 16):#x} for {budget} writes", int(budget)))
    shape = re.compile(r"ios32: mw [0-9a-f]{8} <- (?:[0-9a-f]{2}){1,8} \(\d bytes\) from pc 0x[0-9a-f]+ on thread 1"
                       r"(?:, lr (?:0x[0-9a-f]+|0), called from(?: 0x[0-9a-f]+)*)?")
    check("a line is where, the value at its width, the pc, the thread, and the writer's lr and callers",
          [l for lines in by.values() for l in lines[1:] if not shape.fullmatch(l)], [])
    check("a store the host makes when no interpreter is running names none: the three the loader makes",
          by[watches[3]][1:],
          [f"ios32: mw {at} <- 000{n} (2 bytes) from pc {known['loader_pc']:#x} on thread 1"
           for n, at in enumerate(known["loader_stores"])])
    rc, bridged = _mwatch_lines("0:ffffffff:1000000", "--run")
    check("...and the whole launch runs under a watch over everything, the bridge's own stores among the "
          "lines: it used to end in a fault outside the guest, on a description read through an interpreter "
          "that had gone",
          (rc, len(bridged) > known["launch_stores_over"],
           sum(l.startswith("ios32: mw 4c00") for l in bridged) > known["bridge_stores_over"]), (0, True, True))
    check("docs/debugging.md says m32run reads the variable too",
          "`IOS32_MWATCH=lo:hi:budget` names whoever writes to a range of guest memory" in
          read_source("docs/debugging.md") and "m32run reads it" in read_source("docs/debugging.md"), True)


@tier("mac")
def check_a_memory_watch_can_be_kept_to_one_function() -> None:
    """IOS32_MWATCH_UNDER=lo:hi keeps the memory watch to the stores of the code in a range and of what it called.

    A watch over the whole heap answers with whoever writes most. What a function did with what it was given --
    where a touch went -- is among those lines and cannot be told from them, and the budget is gone before the
    function is called. Two functions here store to one word, each by a helper they share and each once by
    itself: asked for one's addresses, only what it and the helper called from it stored is said, and a budget
    of two is enough for it although the other has stored first.
    """
    print("\na memory watch can be kept to one function")
    source = """
    .globl _others, _asked, _askedend, _cell
_helper:
    push {r7, lr}
    mov r7, sp
    str r1, [r0]
    pop {r7, pc}
_others:
    push {r7, lr}
    mov r7, sp
    adr r0, 1f
    ldr r1, [r0]
    add r0, r0, r1
    mov r1, #0x11
    str r1, [r0]
    mov r1, #0x12
    bl _helper
    mov r0, #0
    pop {r7, pc}
    .align 2
1:  .long _cell - 1b
_asked:
    push {r7, lr}
    mov r7, sp
    adr r0, 2f
    ldr r1, [r0]
    add r0, r0, r1
    mov r1, #0x21
    str r1, [r0]
    mov r1, #0x22
    bl _helper
    mov r0, #0
    pop {r7, pc}
    .align 2
2:  .long _cell - 2b
_askedend:
    bx lr
    .data
    .align 2
_cell: .long 0
"""
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), source)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {l.split()[-1]: int(l.split()[0], 16) for l in names.splitlines() if len(l.split()) == 3}

        def stored(**env):
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", hex(at["_others"]),
                                "--guestcall", hex(at["_asked"])], capture_output=True, text=True, errors="replace",
                               env={**os.environ, "IOS32_MWATCH": f"{at['_cell']:x}:{at['_cell'] + 4:x}:2", **env})
            return [int(v, 16) for v in re.findall(r"(?m)^ios32: mw [0-9a-f]{8} <- ([0-9a-f]{8}) ", r.stderr)]

        check("with a budget of two, the first function's stores are all that is said", stored(), [0x11, 0x12])
        check("asked for the second's addresses, its own store and the one of the helper it called",
              stored(IOS32_MWATCH_UNDER=f"{at['_asked']:x}:{at['_askedend']:x}"), [0x21, 0x22])
        check("...and for a range no code is in, none", stored(IOS32_MWATCH_UNDER="10:20"), [])


# What `m32run --interpreter-diff --mutate KIND` has the Rust commit, and the modes whose hold fails for
# it: lockstep, corpus, gen 150000 3 (tests/frozen/interpreter.txt), vfp and neon (the two oracles). It is
# the table of the modes that caught each while they compared the Rust with the C++, to the letter.
_MISTAKES = {"asr-carry": "cg", "thumb-pattern": "g", "cond-hi": "lcg", "rsc-carry": "cg", "ldm-db": "lcg",
             "thumb-lr": "lcg", "strex-width": "g", "umlal-high": "g", "extend-rotate": "g", "thumb-pc": "lcgn",
             "fused-fall": "l", "strb-wide": "lcg", "writeback": "lcg", "vadd-order": "cgv", "vmla-order": "gv",
             "vmla-fused": "gv", "vnmla-sign": "gv", "vcmp-unordered": "lcgv", "vcvtr-mode": "gv",
             "vcvt-nan": "lcgv", "vmov-quiet": "lcgv", "fldmx-word": "gv", "vector-wrap": "lcgv",
             "fix-extend": "gv", "vn-add-order": "lcgn", "vn-mla-fused": "gn", "vn-qadd-wrap": "gn",
             "vn-rshr-truncates": "cgn", "vn-recpe-table": "cgn", "vn-narrow-half": "gn", "vn-scalar-lane": "cgn",
             "vn-load-writeback": "lcgn", "vn-rhadd-signed": "lcgn", "vn-zip-halves": "cgn", "vn-widen-sign": "cgn",
             "vn-rshrn-amount": "cgn"}


@tier("local")
def check_the_interpreters_plain_loop_is_rust_and_there_is_no_other() -> None:
    """A slice no debug facility is armed for runs in the Rust loop, and the plain C++ loop it replaced is gone.

    rust/crates/ios32-interpreter has the loop for the integer instructions, the
    scalar floating point and NEON -- what Interpreter::runLoop<false> was,
    and execute() written again over the state the two share in place -- and
    hands the host the three records that are the host's, the stops, one
    instruction at a time over that state. The C++ loop with neither
    template parameter set is no longer made: IOS32_RUST_CORE chooses no
    loop, and the C++ that is left is the loop the debug facilities have
    (runLoop<true>), which runs each record by a step of the Rust's, the
    arrival (runLoop<false, true>), and the host's answers to its three
    records. execute(), the C++ interpreter, is deleted
    (check_a_guests_record_is_the_rust_interpreters_in_every_loop).
    The floating point is not written as arithmetic: each operation is the
    host's instruction inside asm!, with its operands in the order the
    compiled C++ has them, because that order decides which NaN comes out
    and tests/vfp_oracle.txt and tests/neon_oracle.txt are what the C++
    answered. A vector's integer lanes are read out as numbers wide enough
    that no intermediate overflows, or are the host's own instruction on the
    whole register. An opcode is an enum, and no match on one has an arm
    for "the rest": a record's number becomes an Op at one place, every
    opcode is named where it is run, and the few the C++ still runs are
    named in one arm that says why, so an opcode added to ir_opcodes.def is a
    build that fails until somebody has said what it does. What an arrival
    can need is the C++ loop's own arrival, called back; a guest access is one
    host instruction whose address is in a table, and a fault at one is an
    answer the loop returns through its own frames instead of a jump over
    them. **m32run --interpreter-diff** holds the Rust to the record of what the
    C++ answered in every mode, and a hold has to fail for every mistake
    `--mutate` makes the Rust side commit, each in the modes this says -- the
    modes whose comparison of two engines caught it while there were two: a
    constant that Thumb built as a byte pattern is told from a rotated one by
    `gen` alone, a fetch that walks off the straight line by `lockstep`
    alone, and every mistake about a NaN, a rounding or a cancellation by
    `vfp`, and every one about a vector by `neon`, whatever else sees it.
    """
    print("\nthe interpreter's plain loop is Rust, and there is no other")
    lib = (ROOT / "rust/crates/ios32-interpreter/src/lib.rs").read_text()
    # execute() is execute.rs, and what its arms call is a module an instruction family: the text of all of them
    # is what "exe" was when they were one file.
    dispatch = (ROOT / "rust/crates/ios32-interpreter/src/execute.rs").read_text()
    families = {name: (ROOT / f"rust/crates/ios32-interpreter/src/{name}.rs").read_text()
                for name in ("integer", "multiply", "transfer", "branch", "vfp", "registers")}
    exe = dispatch + "".join(families.values())
    loop = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    # The loop's own tests are not the loop.
    loop_tests = loop[loop.index("#[cfg(test)]\nmod tests {"):]
    loop = loop[:loop.index("#[cfg(test)]\nmod tests {")]
    cond = (ROOT / "rust/crates/ios32-interpreter/src/condition.rs").read_text()
    checked = (ROOT / "rust/crates/ios32-interpreter/src/check.rs").read_text()
    abi = (ROOT / "rust/crates/ios32-core/src/interpreter.rs").read_text()
    memory = (ROOT / "rust/crates/ios32-interpreter/src/memory.rs").read_text()
    fp = (ROOT / "rust/crates/ios32-interpreter/src/floating_point.rs").read_text()
    # The record and its opcode are ios32-ir's, which the crate that opens an image reads them through too.
    ops = (ROOT / "rust/crates/ios32-ir/src/opcodes.rs").read_text()
    record_rs = (ROOT / "rust/crates/ios32-ir/src/record.rs").read_text()
    state = (ROOT / "rust/crates/ios32-interpreter/src/state.rs").read_text()
    neon = (ROOT / "rust/crates/ios32-interpreter/src/neon.rs").read_text()
    simd = (ROOT / "rust/crates/ios32-interpreter/src/simd.rs").read_text()
    vector = (ROOT / "rust/crates/ios32-interpreter/src/vector.rs").read_text()
    run = read_source("core/src/interpreter/run.cpp")
    src = read_source("core/src/interpreter.cpp")
    cpu_h = read_source("core/include/ios32/cpu.h")
    check("where no debug facility is armed a run is the Rust loop's, asked once a run",
          ("    if (!instrumented)\n"
           "        return runRust(max_steps, gate_open, probing, have_cntfns, have_skipfns);\n"
           "#if IOS32_JIT\n"
           "    // The loop of the facilities from here: a slice the JIT is not handed,\n"
           "    // which a session that has one counts.\n"
           "    if (jit_ != 0) noteSliceElsewhere(jit_, JitSliceReason::Facility);\n"
           "#endif\n"
           "    if (!(windowed && pc_profile_mine_)) {\n"
           "        if (!pc_profile_mine_)\n"
           "            return runLoop<true>(max_steps, gate_open, probing, have_cntfns,\n" in run,
           "    return other_facility\n"
           "               ? runLoop<true>(max_steps - counted, gate_open, probing, have_cntfns, have_skipfns)\n"
           "               : runRust(max_steps - counted, gate_open, probing, have_cntfns, have_skipfns);\n" in run,
           "    const bool other_facility = trace_ || count_ops_ || g_watch_budget != 0 ||\n"
           "                                detail::g_mwatch_hi != 0;\n" in run),
          (True, True, True))
    if M32RUN.exists():
        made = set(re.findall(r"Interpreter::runLoop<(\w+, \w+)>",
                              subprocess.run(["nm", "-C", str(M32RUN)], capture_output=True, text=True).stdout))
        check("...and of the loop's template the plain one is not made: the facilities' and the arrival's are",
              sorted(made), ["false, true", "true, false"])
    check("an arrival the Rust loop does not take is the C++ loop's own, run to the record and no further",
          ("template <bool kInstr, bool kArrive>\nStopReason Interpreter::runLoop(" in run,
           "        if constexpr (kArrive) {\n            arrived_ = in;\n            arrived_idx_ = in_idx;\n"
           "            arrive_charged_ = i;\n            return StopReason::Running;\n        }\n" in run,
           "self->runLoop<false, true>(left - taken, s.gate_open, s.probing," in run,
           "    *charged = taken + self->arrive_charged_;\n" in run), (True, True, True, True))
    check("...but for the arrival an import's call makes, its stub and then its trap: those are the two pieces "
          "runLoop itself runs, written once and put in line in both, and under a plain arrival they are taken "
          "without runLoop's frame -- and before the Rust loop is entered at all, when a run begins on one",
          ("                if (takeStub(pc)) continue;\n" in run,
           "                if (takeTrap(pc)) continue;\n                return StopReason::ImportTrap;\n" in run,
           run.count("stubPointerFor(pc)"), run.count("fastImport(import)"),
           "__attribute__((always_inline)) inline bool Interpreter::takeStub(uint32_t pc) {\n" in run,
           "__attribute__((always_inline)) inline bool Interpreter::takeTrap(uint32_t pc) {\n" in run,
           "    if (self->run_flags_ & IOS32_INTERPRETER_PLAIN_ARRIVAL) {\n"
           "        const StopReason stop = self->arriveAtImport(left, &taken);\n" in run,
           "    if (plain && (cpu_.pc() - stub_lo_ < stub_span_ || Loader::isTrap(cpu_.pc()))) {\n"
           "        const StopReason stop = arriveAtImport(max_steps, &taken);\n" in run),
          (True, True, 1, 1, True, True, True, True))
    check("...and the C++ loop begins on a 64-byte boundary whatever is put before it: runRust grew, the loop "
          "moved 28 bytes in its cache line with it, and was a thirtieth slower with one instruction changed",
          "    template <bool kInstr, bool kArrive = false>\n    __attribute__((aligned(64)))\n"
          "    StopReason runLoop(" in read_source("core/include/ios32/cpu.h"), True)
    check("...each a turn of runLoop's arrival and no more: a slice too short for both is runLoop's to end, a stub "
          "that is not taken leaves the set the branch named for runLoop to take, and the address with a "
          "stand-in is never answered as a trap",
          ("    if (left < 3) return StopReason::Running;\n" in run,
           "        if (!takeStub(pc)) return StopReason::Running;\n        *taken = 1;\n" in run,
           "    if (!Loader::isTrap(pc) || pc - stub_lo_ < stub_span_ || atStandin(pc))\n"
           "        return StopReason::Running;\n    stop_pc_ = pc;\n    want_mode_ = 0;\n"
           "    if (takeTrap(pc)) {\n        ++*taken;\n        return StopReason::Running;\n    }\n"
           "#if IOS32_JIT\n    ++tally_.import_stops;\n#endif\n    return StopReason::ImportTrap;\n" in run),
          (True, True, True))
    check("a record it does not run is the host's, over the same state: one of the three stops, or a store that "
          "met a memory watch armed in the middle of a slice",
          ("    return self->stepLeft(IOS32_STEP_HOST, *reinterpret_cast<const Record*>(rec), pc, next_pc) ? 1u\n"
           in run,
           "if unsafe { ((*host).host_op)(cxp, inp, pc, &mut next_pc) } == 0 {" in loop), (True, True))
    names = re.findall(r"^IR_OP\((\w+)\)", (ROOT / "core/include/ios32/ir_opcodes.def").read_text(), re.M)
    variants = re.findall(r'^    (\w+) = "(\w+)",$', ops, re.M)
    check("the opcodes are an enum in the file's order, a name in Rust's spelling beside the file's own, and the "
          "crate does not build unless the two lists are the file's",
          ("#[repr(u16)]\n        #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]\n        pub enum Op {"
           in ops, [n for _, n in variants] == names, len(variants),
           all(v.lower() == n.replace("_", "").lower() for v, n in variants),
           "            if n >= COUNT || !names_at(at, NAMES[n].as_bytes()) "
           "|| !spells(VARIANTS[n].as_bytes(), NAMES[n].as_bytes())\n" in ops,
           'const _: () = assert!(list_is_the_files(), "opcodes.rs is not core/include/ios32/ir_opcodes.def");' in ops),
          (True, True, 289, True, True, True))
    check("...a record's number becomes an opcode at one place, which answers none for a number past the end -- a "
          "stop, where the record's condition holds, in the loop and in a step alike -- and nothing else reads the "
          "field or makes an Op of a number",
          ("    pub const fn opcode(&self) -> Option<Op> {\n        Op::from_u16(self.op)\n    }\n" in record_rs,
           ops.split("#[cfg(test)]")[0].count("from_u16("), (record_rs + state + exe + neon + loop).count("from_u16("),
           re.findall(r"\.op\b(?!code)", state + exe + neon + loop),
           "transmute" in ops + record_rs + state + exe + loop,
           re.findall(r"as Op\b", ops + record_rs + state + exe + neon + loop),
           loop.count(" None => unnamed::<CHECK>(cx, rec),\n"),
           "    if !cond.always() && !cond_holds::<CHECK>(cx, cond) { Ok(()) } else { "
           "Err(Leave::Refused(Refusal::Unsupported)) }\n" in loop,
           loop.count("opcode()")),
          (True, 1, 1, [], False, [], 2, True, 3))
    check("...the record is one type for the loop and for the crate that opens an image, and neither has an opcode "
          "number, a flag's bit or a record's layout of its own",
          ("pub struct Record {" in record_rs, "pub struct Record" in state + exe + loop,
           "use ios32_ir::{Op, Record};\n" in dispatch, "use ios32_ir::{NO_RECORD, Op, Record};\n" in loop,
           re.findall(r"\bIF_[A-Z_]+\b|const (?:NO_RECORD|REG_PC)\b", state + exe + neon + loop)),
          (True, False, True, True, []))
    # An arm several opcodes shared asked part of the way down which of them it was running, 34 times in all, and
    # had to ask through a pointer to `==` (SAME) so that the compiler would not split it. Every opcode has an arm
    # of its own now and is asked nothing.
    check("...and no arm of execute asks its opcode what it is a second time: an arm names one opcode, but for "
          "the two that do nothing, the two the lowering put off and the three that are the host's, and what a "
          "family shares is a function the arm hands the difference to",
          ("SAME" in exe + neon + loop, re.findall(r"[=!]= (?:Some\()?Op::\w+", exe + neon + loop),
           re.findall(r"matches!\(o, ", exe + neon),
           [l.split(" =>")[0].strip() for l in re.findall(r"^        Op::\w+ \| Op::[^\n]*", exe, re.M)],
           len(re.findall(r"^        Op::\w+ => (?:return )?(?:access!\()?\w+(?:::<CHECK>)?\(cx, rec", exe, re.M)),
           [f"        Op::{o} => add_sub::<CHECK>(cx, rec, next_pc, Sum::{o}),\n" in exe
            for o in ("Add", "Adc", "Sub", "Sbc", "Rsb", "Rsc", "Cmp", "Cmn")],
           "        Op::Smlsdx => multiply_dual(cx, rec, Halves::Crossed, AddSub::Sub, Accumulate::Yes),\n" in exe,
           "            && matches!(opcode, Some(Op::Cmp))\n" in loop,
           "                    matches!(next, Some(Op::B)) && !Cond::of((*b).cond).always()\n" in loop),
          (False, [], [], ["Op::Nop | Op::Pld", "Op::VfpTodo | Op::NeonTodo", "Op::Svc | Op::Bkpt | Op::Udf"], 108,
           [True] * 8, True, True, True))
    # By measurement (docs/architecture.md): each of these four is what made the loop with an arm an opcode no
    # slower than the loop before it.
    check("...the loop reads a record where it lies and does not copy it out, and asks whether a compare's branch "
          "is next after the compare has run, where the compiler already knows which arm it is in",
          ("        let rec: &Record = unsafe { &*inp };\n" in loop, "let rec: Record" in loop,
           loop.index("execute::<CHECK>(cx, rec, o, pc, &mut next_pc)") < loop.index("        let fuse_branch = fuse_on\n"),
           "        let unconditional = Cond::of(rec.cond).always();\n" in loop,
           re.findall(r"black_box|fn\(&Op, &Op\)", exe + neon + loop)),
          (True, False, True, True, []))
    check("...the families a compiler seldom writes are functions of their own, a call each, and the rest are put "
          "in line where their opcode is named",
          (sorted(re.findall(r"#\[inline\(never\)\]\n(?:pub\(crate\) )?(?:unsafe )?fn (\w+)", exe)),
           [name for name in ("mov", "test", "add_sub", "logical", "shift", "extend", "multiply_long_unsigned",
                              "multiply_long_signed", "accumulate_long", "bit_field_extract", "bit_field_write",
                              "call", "table_branch", "load_exclusive", "store_exclusive", "memory_op", "multi_op")
            if not re.search(r"#\[inline\(always\)\]\n(?:pub\(crate\) )?(?:unsafe )?fn %s[<(]" % name, exe)]),
          (["extend_bytes_to_halves", "fp_op_vector", "fp_scalar", "multiply_dual", "multiply_halves",
            "multiply_most_significant", "multiply_word_by_half", "saturate", "saturating", "sum_of_differences",
            "swap"], []))
    check("...and the numbers a record's fields hold are enums each made at one place, with no arm for the last of "
          "them: a conversion's kinds, FPSCR's rounding mode, an exclusive pair's width, a block move's order, a "
          "vector comparison's predicate, a lane's size and kind",
          ("            3.. => FpKind::U32,\n" in exe, "            3.. => Rounding::Zero,\n" in exe,
           "            Exclusive::Byte => u32::from(memory::ld8(memory, addr)?),\n" in exe,
           "            3 => Some(Block::DecrementBefore),\n            4.. => None,\n" in exe,
           "            6 => Ok(Compare::AbsoluteGt),\n            7.. => Err(Leave::Unmade),\n" in neon,
           "                3.. => Lane::X,\n" in vector, "                3.. => Kind::Float,\n" in vector,
           neon.count("not_a_vector_conversion!() => return Err(Leave::Unmade),"),
           re.findall(r"\b(?:FPK_\w+|LDM_\w+)\b", exe + neon),
           [l.strip() for l in re.findall(r"^ *_ => [^\n]*", exe + vector, re.M)],
           "            WANT_THUMB => Some(Set::Thumb),\n            _ => None,\n" in exe),
          # The one `_ => None,` is Interpreter::named in branch.rs: it reads the interpreter's own want_mode (0 no
          # set named, WANT_ARM, WANT_THUMB), which the loop keeps between records, and not a field of a record.
          (True, True, True, True, True, True, True, 2, [],
           ["_ => None,", "_ => 0,", "_ => self,"], True))
    check("...no match on an opcode has an arm for the rest: the lint that refuses one is on for the crate, and the "
          "opcodes that are the host's are three, the stops, named in one arm that says why; what the lowering "
          "could not name is a stop the Rust gives with its reason, and TPIDRURO is answered through the pointer "
          "the state is handed",
          ("        clippy::wildcard_enum_match_arm\n" in lib,
           "        Op::Svc | Op::Bkpt | Op::Udf => return Err(Leave::Host),\n    }\n    Ok(())\n}\n" in exe,
           [w in exe for w in ("        Op::Unsupported => return Err(Leave::Refused(Refusal::Unsupported)),\n"
                               "        Op::VfpTodo | Op::NeonTodo => return Err(Leave::Refused(Refusal::SimdNotLowered)),\n",
                               "        // SVC, BKPT, UDF: the stops.",
                               "            let base = match unsafe { cx.tls_base.as_ref() } {\n",
                               "                Some(Some(ask)) => unsafe { ask() },\n"
                               "                Some(None) | None => 0,\n")],
           re.findall(r"^ *_ => (?:return )?(?:Exec::Host|Err\(Leave::Host\))", exe, re.M) + re.findall(r"\bExec\b", exe + neon + loop),
           len(set(re.findall(r"\bOp::(\w+)", exe))),
           "uint32_t (*const*" in cpu_h, "    const Ios32TlsBase* tls_base_ = &ios32_guest_tls_base;\n" in cpu_h),
          (True, True, [True] * 4, [], 289, False, True))
    check("...a NEON opcode is sorted where it is named into what it does and which of a family -- the fifteen the "
          "loop can answer itself compiled into it, the ninety-two others a call -- and a scalar VFP one likewise, "
          "so the matches behind are over small lists with none left out",
          (len(re.findall(r"^        Op::Vn\w+ => vector!\(Neon::(?:Arith|Bitwise)\([\w:]+\)\),$", exe, re.M)),
           len(re.findall(r"^        Op::Vn\w+ => behind!\(Neon::\w+(?:\([\w:]+\))?\),$", exe, re.M)),
           len(re.findall(r"^        Op::V\w+ => vfp!\(Vfp::\w+(?:\([\w:]+\))?\),$", exe, re.M)),
           len(re.findall(r"^    /// VN_[A-Z0-9_, ]+\.$", neon, re.M)),
           sorted(set(re.findall(r"^        (?:\| )?Neon::(\w+)", neon, re.M)))[:3]),
          (15, 92, 22, 45, ["Arith", "Bitwise", "Broadcast"]))
    check("a fault at one of the loop's own accesses sets x17 and steps over it, and the pad is jumped to in C++",
          ("        if (ios32_interpreter_ext_has(host_pc)) {\n"
           "            g_fault_addr = static_cast<uint32_t>(addr - g_guest_base);\n"
           "            uc->uc_mcontext->__ss.__x[17] = 1;\n" in src,
           "    if (r == IOS32_RUN_FAULT || r == IOS32_RUN_NULL_FAULT) {\n" in run
           and "        g_fault_armed = 0;\n        _longjmp(g_fault_jmp, 1);\n    }\n    g_fault_armed = 0;\n"
           "    return static_cast<StopReason>(r);\n" in run,
           # The table's section is ext_section!'s, said once a format in the crate's root: Mach-O's on an
           # Apple system, an ELF section on Linux whose bounds the linker names.
           ('#[cfg(target_vendor = "apple")]\nmacro_rules! ext_section {\n    () => {\n'
            '        ".pushsection __DATA,__i32_ext,regular,no_dead_strip"\n' in lib,
            'concat!(ext_section!(), "\\n"),' in memory, memory.count("ext_section!()"),
            '#[link_name = "\\x01section$start$__DATA$__i32_ext"]' in memory,
            '#[link_name = "__start_i32_ext"]' in memory),
           memory.count("asm!("), len(re.findall(r"^(?:load|store|compare_exchange|exchange)!\(", memory, re.M))),
          (True, True, (True, True, 3, True, True), 4, 14))
    check("...a compare-and-swap whose compare fails stores back what it read, listed like the rest, so that a "
          "page that cannot be written faults as it does under the host's own instruction",
          ('"stlxrb {s:w}, {t:w}, [{p}]"' in memory, '"stlxr {s:w}, {t}, [{p}]"' in memory,
           '                    "4:",\n                    $back,\n                    "mov {s:w}, #1",\n' in memory,
           memory.count('".quad 4b",')), (True, True, True, 1))
    check("...every guest access in the crate goes through those, and nothing else derefs the window",
          (sorted(set(re.findall(r"memory::(\w+)\(", exe))), sorted(set(re.findall(r"memory::(\w+)\(", neon))),
           re.findall(r"(?:cx\.base|\bmem)\.(?:add|offset|wrapping_add|read\w*|write\w*)\(", exe + loop + neon)),
          (["cas16", "cas32", "cas64", "cas8", "ld16", "ld32", "ld64", "ld8", "st16", "st32", "st64", "st8",
            "xchg32", "xchg8"], ["ld16", "ld32", "ld64", "ld8", "st16", "st32", "st64", "st8"], []))
    code = fp.split("#[cfg(test)]")[0]
    listed = dict(re.findall(r'^(?:one|two|three|convert|compare|raise)!\((\w+), [^"]*"(\w+) ', code, re.M))
    check("every floating-point operation is one host instruction, written out, and none is left to a compiler",
          (listed,
           re.findall(r"\.(?:mul_add|sqrt|powi|round|ceil|floor|trunc|abs)\(", exe.split("mod tests")[0])
           + re.findall(r"\.(?:mul_add|sqrt|powi|round|ceil|floor|trunc)\(", neon),
           [l for l in code.splitlines() if not l.strip().startswith("//") and re.search(r" [-+*/] ", l)]),
          ({"add32": "fadd", "sub32": "fsub", "mul32": "fmul", "nmul32": "fnmul", "div32": "fdiv",
            "add64": "fadd", "sub64": "fsub", "mul64": "fmul", "nmul64": "fnmul", "div64": "fdiv",
            "madd32": "fmadd", "msub32": "fmsub", "nmadd32": "fnmadd", "nmsub32": "fnmsub",
            "madd64": "fmadd", "msub64": "fmsub", "nmadd64": "fnmadd", "nmsub64": "fnmsub",
            "max32": "fmax", "min32": "fmin", "abd32": "fabd",
            "sqrt32": "fsqrt", "sqrt64": "fsqrt", "widen": "fcvt", "narrow": "fcvt",
            "half_to_single": "fcvt", "single_to_half": "fcvt",
            "round_nearest": "frintn", "round_up": "frintp", "round_down": "frintm", "round_to_zero": "frintz",
            # VCVTR's conversions by each rounding, which raise the inexact flag as the guest's does; NEON's
            # compares of singles, which see a denormal as nought under FZ, the absolute two among them; the
            # estimates' flags; and IOC alone, for a halfword's fixed point past its ends.
            "to_s32_nearest": "fcvtns", "to_s32_up": "fcvtps", "to_s32_down": "fcvtms", "to_s32_zero": "fcvtzs",
            "to_u32_nearest": "fcvtnu", "to_u32_up": "fcvtpu", "to_u32_down": "fcvtmu", "to_u32_zero": "fcvtzu",
            "equal32": "fcmeq", "at_least32": "fcmge", "greater32": "fcmgt",
            "absolute_at_least32": "facge", "absolute_greater32": "facgt",
            "raise_reciprocal_estimate": "frecpe", "raise_root_estimate": "frsqrte", "raise_conversion": "fcvtzs",
            # libm's llrint and lround, as the device's answer them (the loop's imports).
            "to_s64_nearest": "fcvtns", "to_s64_up": "fcvtps", "to_s64_down": "fcvtms", "to_s64_zero": "fcvtzs",
            "to_s32_away": "fcvtas"},
           [], []))
    check("...in ARMv7's order, an iPhone's: rn by rm for VNMUL, d before the product for VMLA, the negated "
          "product for VMLS and VNMLA and the negated d for VNMLA and VNMLS; and where the answers are "
          "execute()'s, the order the compiled C++ had: rm by rn, the product before d, VMLS from d",
          [l in exe for l in ("        FloatArith::Nmul => floating_point::nmul32(a, b),\n",
                              "                floating_point::add32(d, floating_point::mul32(a, b))\n",
                              "        FloatArith::Mls => floating_point::add32(d, floating_point::nmul32(a, b)),\n",
                              "                floating_point::add32(negated32(d), floating_point::nmul32(a, b))\n",
                              "        FloatArith::Nmls => floating_point::add32(negated32(d), floating_point::mul32(a, b)),\n",
                              "        FloatArith::Nmul => floating_point::nmul64(a, b),\n",
                              "        FloatArith::Nmul if !answers::iphone() => floating_point::nmul32(b, a),\n",
                              "                floating_point::add32(floating_point::mul32(a, b), d)\n",
                              "        FloatArith::Mls if !answers::iphone() => floating_point::sub32(d, floating_point::mul32(a, b)),\n",
                              "                floating_point::sub32(floating_point::nmul32(b, a), d)\n",
                              "        FloatArith::Nmul if !answers::iphone() => floating_point::nmul64(b, a),\n",
                              "                floating_point::sub64(floating_point::nmul64(b, a), d)\n")], [True] * 12)
    check("...a product rounded before the sum, and only the four VFPv4 forms the fused instruction",
          (sorted(set(re.findall(r"FloatArith::(\w+) => floating_point::n?m(?:add|sub)(?:32|64)\(a, b, d\)", exe))),
           exe.count("floating_point::madd32(") + exe.count("floating_point::madd64(")),
          (["Fma", "Fms", "Fnma", "Fnms"], 4))
    check("...the loads, stores, moves and compares in execute's own match, the rest one function out of line, "
          "the short-vector loop cold",
          ("        Op::Vldr => {\n            // SAFETY: `cx.base` is the window's base, by this function's "
           "contract.\n            return unsafe { fp_load_store::<CHECK>(cx, rec, true) };\n" in exe,
           "#[inline(never)]\npub(crate) unsafe fn fp_scalar<const CHECK: bool>(" in exe,
           "#[cold]\n#[inline(never)]\npub(crate) unsafe fn fp_op_vector<const CHECK: bool>(" in exe,
           "    unsafe {\n        if fp_vectors_or_pending(&cx.cpu) {\n            fp_op_vector::<CHECK>(cx, rec, vfp)\n"
           "        } else {\n            fp_scalar::<CHECK>(cx, rec, vfp)\n        }\n    }\n" in exe), (True, True, True, True))
    check("...VCVTR by FPSCR's mode and nothing else of FPSCR read, a float to an integer by `as`",
          ("            let mode = |cx: &Interpreter| {\n"
           "                if mutated::<CHECK>(cx, Mutation::VcvtrMode) { Rounding::Nearest } else { "
           "Rounding::of(cx.cpu.fpscr) }\n            };\n" in exe,
           sorted(set(re.findall(r"cpu\.fpscr (?:>> \d+|& 0x[0-9A-Fa-f_]+)",
                                 exe.replace("match (fpscr >> 22) & 3 {", "match (cpu.fpscr >> 22) & 3 {")
                                 + cond.replace("self.fpscr", "cpu.fpscr")))),
           "    v as i32 as u32\n" in exe, "    v as u32\n" in exe),
          (True, ["cpu.fpscr & 0x0037_0000", "cpu.fpscr & 0x0FFF_FFFF", "cpu.fpscr >> 16", "cpu.fpscr >> 20",
                  "cpu.fpscr >> 22"], True, True))
    # IOS32_FPWATCH is a report the Rust makes (check_fpwatch_names_the_births_as_it_always_did), and
    # the one thing of the environment a run of the loop is told.
    check("the loop is told one thing of the environment, a run, and it is that a single made out of range is "
          "to be said",
          ("    static const bool fpwatch = getenv(\"IOS32_FPWATCH\") != nullptr;\n"
           "    return fpwatch ? IOS32_INTERPRETER_FPWATCH : 0;\n" in run,
           # Where it is made, a run, and the interpreter's making -- and its making again, for
           # another call of one GuestCalls (readyForAnotherCall): a step asks nothing.
           run.count("floatFlags()"), (ROOT / "core/src/interpreter.cpp").read_text().count("floatFlags()"),
           run.count("__attribute__((always_inline))\nstatic ")),
          (True, 2, 3, 1))
    listed = (re.findall(r'^(?:binary|accumulating|widening|narrowing|wide|unary|permute)!\(\n(?:\s*///[^\n]*\n)+\s*(\w+),'
                         r'\s*"(\w+)"', simd, re.M)
              + re.findall(r'^(?:singles|in_place)!\(\n(?:\s*///[^\n]*\n)+\s*(\w+)\([^)]*\),\s*"(\w+) ', simd,
                           re.M))
    check("every host vector instruction is one instruction inside asm!, the loads and stores of a register among "
          "them, and the crate reaches the host's vectors no other way",
          (dict(listed), [w in simd for w in ('asm!("ldr {v:q}, [{p}]"', 'asm!("ldr {v:d}, [{p}]"',
                                               'asm!("str {v:q}, [{p}]"', 'asm!("str {v:d}, [{p}]"',
                                               'asm!("dup {r:v}.16b, {x:w}"')],
           re.findall(r"core::arch::aarch64::(\w+)", exe + neon + vector + simd + loop),
           re.findall(r"\bv(?:add|sub|mul|ld1|st1|get|set|combine|create|reinterpret)q?_\w+\(",
                      neon + vector + simd), "transmute" in neon + vector + simd),
          ({"add": "add", "sub": "sub", "mul": "mul", "mla": "mla", "mls": "mls", "urshl": "urshl",
            "srshl": "srshl", "trn1": "trn1", "trn2": "trn2", "smull": "smull", "umull": "umull",
            "smlal": "smlal", "umlal": "umlal", "smlsl": "smlsl", "umlsl": "umlsl", "sqxtn": "sqxtn",
            "uqxtn": "uqxtn", "sqxtun": "sqxtun", "fadd": "fadd", "fsub": "fsub", "fmul": "fmul",
            "fcmgt": "fcmgt", "fcvtzs": "fcvtzs", "fcvtzu": "fcvtzu", "scvtf": "scvtf", "ucvtf": "ucvtf",
            "fmla": "fmla", "fmls": "fmls", "select": "bsl",
            # ARM's FPMax and FPMin, VMAX's and VMIN's where the answers are the iPhone's.
            "fmax": "fmax", "fmin": "fmin",
            # Unit 7j's: the rounding halving add, the widening and narrowing adds, the permutes and the
            # reversals.
            "urhadd": "urhadd", "srhadd": "srhadd", "uaddl": "uaddl", "saddl": "saddl", "xtn": "xtn",
            "uaddw": "uaddw", "saddw": "saddw", "uzp1": "uzp1", "uzp2": "uzp2", "zip1": "zip1", "zip2": "zip2",
            "rev64": "rev64", "rev32": "rev32", "rev16": "rev16"}, [True] * 5, ["uint8x16_t"], [], False))
    check("...a vector's float lanes in the order the C++ wrote out: the accumulator plus the product, the fused "
          "pair with the second factor first, a maximum ARM's FPMax where the answers are the iPhone's and the "
          "second operand unless the first is greater where they are execute()'s",
          [l in neon for l in ("        Arith::Add => simd::fadd(n, m),\n",
                               "        Arith::Mla => simd::fadd(cx.cpu.vector(rec.rd, width)?, simd::fmul(n, m)),\n",
                               "        Arith::Mls => simd::fsub(cx.cpu.vector(rec.rd, width)?, simd::fmul(n, m)),\n",
                               "        Arith::Fma => simd::fmla(cx.cpu.vector(rec.rd, width)?, m, n),\n",
                               "        Arith::Fms => simd::fmls(cx.cpu.vector(rec.rd, width)?, m, n),\n",
                               "        Arith::Max => simd::select(simd::fcmgt(n, m), n, m),\n",
                               "        Arith::Min => simd::select(simd::fcmgt(m, n), n, m),\n",
                               "        Arith::Max if ios32_ir::answers::iphone() => simd::fmax(n, m),\n",
                               "        Arith::Min if ios32_ir::answers::iphone() => simd::fmin(n, m),\n")], [True] * 9)
    check("...a product rounded before the sum but in the fused pair, and the lanes that go one at a time by the "
          "scalar instruction",
          (sorted(set(re.findall(r"Arith::(\w+)(?: if [^=]*)? => simd::fml[as]\(", neon))),
           [l in neon for l in ("(Pairwise::Add, Kind::Float) => lane_of(floating_point::add32(single(a), single(b))),",
                                "let x = floating_point::sub32(single(a), single(b));",
                                "floating_point::sub32(2.0, floating_point::mul32(x, y))",
                                "floating_point::mul32(floating_point::sub32(3.0, floating_point::mul32(x, y)), 0.5)",
                                "floating_point::half_to_single(h.0 as u16)")]),
          (["Fma", "Fms", "Mla"], [True] * 5))
    check("...the integer lanes as numbers no intermediate of which overflows, in arithmetic that cannot trap",
          ("pub(crate) type Num = Wrapping<i128>;\n" in vector,
           "                if wraps { exact } else { read.saturate_noting(exact, &clamped) }\n" in neon,
           "        Some(below) => shifted_right(v + Wrapping(1i128.checked_shl(below).unwrap_or(0)), by),\n" in neon),
          (True, True, True))
    check("...what a compiler's scalar float code is made of in the loop's own path, compiled for the opcode it is "
          "called with, and the rest one function out of line",
          ("#[inline(always)]\npub(crate) unsafe fn run<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, op: Neon) -> "
           "Ran {" in neon,
           # One compare of FPSCR's mode before it, and the cold way round where it is not iOS's default.
           "        Neon::Arith(arith) if singles_whole => {\n" in neon
           and "            if fp_mode::neon_off_standard(cx.cpu.fpscr) {\n"
           "                // SAFETY: the caller's contract, handed on.\n"
           "                return unsafe { off_standard::<CHECK>(cx, rec, op) };\n            }\n"
           "            singles::<CHECK>(cx, rec, arith, width, None)\n        }\n" in neon,
           "        Neon::Bitwise(bits @ (Bitwise::And | Bitwise::Orr | Bitwise::Eor | Bitwise::Bic | Bitwise::Mov)) "
           "=> {\n            bitwise(cx, rec, bits, width)\n" in neon,
           "#[inline(never)]\nunsafe fn rest<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, op: Neon) -> Ran {" in neon,
           "    let singles_whole = rec.extra & (BY_LANE | Form::LANE_AND_KIND) == Form::SINGLES;\n" in neon),
          (True, True, True, True, True))
    check("...and a record no lowering makes is a stop before anything is changed, and nothing the host is asked "
          "about: a Q register at d31, a lane past its register. Two registers of a transpose that overlap are a "
          "record an assembler can make, and are answered as the C++ answered them",
          ("self.d.get(index(r)..).and_then(|rest| rest.first_chunk()).ok_or(Leave::Unmade)" in vector,
           "    if index < lane.lanes_in(64) { Ok(index) } else { Err(Leave::Unmade) }\n" in neon,
           "            if u32::from(rd & 31).abs_diff(u32::from(rm & 31)) < registers {\n"
           "                return transpose_overlapping(&mut cx.cpu, rd, rm, width, lane);\n" in neon,
           neon.count("Leave::Unmade") > 40, neon.count("Leave::Host"),
           "                        Leave::Unmade => return stopped(cx, pc, Stop::Refused(Refusal::Unsupported), "
           "Some(inp)),\n" in loop),
          (True, True, True, True, 3, True))
    items = {name: sorted(set(re.findall(r"^(?:pub\(crate\) )?(?:unsafe )?(?:const )?fn (\w+)", text, re.M)))
             for name, text in families.items()}
    check("execute and what an instruction answers are execute.rs, with every arm in it, and what the arms call is a "
          "module an instruction family: the integer instructions that only compute, the multiplies, the loads "
          "and stores, the branches, the scalar floating point, and the register file",
          (re.findall(r"^(?:pub\(crate\) )?(?:unsafe )?(?:const )?fn (\w+)", dispatch, re.M),
           len(re.findall(r"^        Op::\w+", dispatch, re.M)), sum("        Op::" in t for t in families.values()),
           [name for name, want in (("integer", "add_sub"), ("integer", "operand2"), ("multiply", "multiply_dual"),
                                    ("transfer", "memory_op"), ("transfer", "store_exclusive"),
                                    ("branch", "table_branch"), ("vfp", "fp_scalar"), ("registers", "low16"))
            if want not in items[name]],
           [l for l in lib.splitlines() if l.startswith("mod ")]),
          (["execute"], 285, 0, [],
           ["mod branch;", "mod check;", "mod condition;", "mod execute;", "mod floating_point;", "mod fpwatch;", "mod integer;",
            "mod layout;", "mod memory;", "mod multiply;", "mod neon;", "mod registers;", "mod run;", "mod simd;",
            "mod state;", "mod transfer;", "mod vector;", "mod vfp;"]))
    check("the checked loop says what the straight line rests on -- whatever set a branch has named by the time a "
          "record is stepped to without a fetch is the set that record is in -- and the crate's own tests run "
          "the loop over records made for them, that among them",
          (loop.count("                if CHECK {\n                    debug_assert!(\n"
                      "                        names_no_other_set(cx.want_mode, thumb),\n"
                      '                        "the straight line was walked into another set"\n'
                      "                    );\n                }\n") == 2,
           "    want_mode == 0 || ((want_mode & 3) == WANT_THUMB) == thumb\n" in loop,
           sorted(re.findall(r"    fn (\w+)\(\) \{", loop_tests)),
           '    #[cfg(debug_assertions)]\n    #[test]\n    #[should_panic(expected = "the straight line was walked '
           'into another set")]\n' in loop_tests),
          (True, True, ["a_branch_off_the_line_is_an_arrival_and_the_hosts_stop_is_handed_back",
                        "a_compare_and_the_branch_after_it_are_one_step_of_a_walk_past_its_limit",
                        "a_form_decoded_first_is_what_the_record_answers_undecoded",
                        "a_line_is_walked_for_its_limit_or_until_the_pc_leaves_it_as_a_run_walks_it",
                        "a_long_line_is_walked_as_a_record_at_a_time_walks_it_for_every_budget",
                        "a_null_page_load_is_the_fault_a_guest_asked_for_and_reads_nothing",
                        "a_pending_mode_is_put_in_fpcr_by_the_first_record_that_answers_under_it_and_by_none_before",
                        "a_places_line_is_the_records_the_loop_would_fall_through",
                        "a_set_is_named_three_ways_for_the_arrival_after_a_line",
                        "a_stand_ins_address_fallen_into_is_run_and_one_arrived_at_is_the_hosts",
                        "a_store_under_a_watch_is_told_first_by_the_observed_side_and_is_the_hosts_for_the_plain_one",
                        "a_straight_line_is_walked_to_the_end_of_the_slice",
                        "a_thumb_write_of_the_pc_that_lands_on_the_next_record_walks_on_with_thumb_named",
                        "an_arrival_a_place_says_is_its_own_is_one_the_loop_takes",
                        "an_arrival_answers_the_record_the_pc_is_on_and_runs_none",
                        "an_arrival_at_a_stand_in_is_the_hosts_however_many_there_are",
                        "every_form_of_load_from_the_null_page_is_the_fault_and_reads_nothing",
                        "neons_float_lanes_answer_the_standard_value_whatever_fpscr_says_and_vmsr_puts_the_mode_in_fpcr",
                        "one_step_answers_where_control_goes",
                        "the_checked_loop_refuses_to_walk_the_line_into_another_set",
                        "the_line_ahead_is_the_tables_ones_within_the_slices_room_and_eight_bytes",
                        "the_line_may_be_walked_with_its_own_set_named",
                        "the_span_of_the_stand_ins_is_what_the_table_is_read_within",
                        "the_three_stops_are_the_hosts_and_no_other_opcode_is",
                        "tpidruro_is_what_the_host_says_and_nought_where_nobody_has",
                        "what_the_lowering_could_not_name_is_a_stop_with_its_reason_and_nothing_changed"], True))
    # By measurement (docs/architecture.md, "The straight line, counted at its ends"): the loop that walks the
    # line in stretches was 1.02 to 1.21 times the one before it as the compiler laid it out, and 1.12 to 1.29
    # with its blocks begun on sixteen bytes; a stretch's count and r15 are written where it ends.
    check("the straight line is walked in stretches, its counts written where a stretch ends, and the blocks of "
          "the Rust on the 64-bit Arm targets begin on sixteen bytes",
          ("        let ahead = if PART == LINE { in_idx } else { line_ahead(cx, in_idx, left) };\n" in loop,
           "            if PART != LINE && next_pc == fall && in_idx < fast_below {\n" in loop,
           "            i = i_base.wrapping_add(u64::from(in_idx)).wrapping_add(1);\n" in loop,
           "[target.'cfg(target_arch = \"aarch64\")']\n"
           'rustflags = ["-C", "llvm-args=-align-all-nofallthru-blocks=4"]\n'
           in (ROOT / ".cargo/config.toml").read_text(),
           "                if raw as usize >= COUNT {\n                    return None;\n                }\n" in ops),
          (True, True, True, True, True))
    # By measurement (docs/architecture.md, "An arm's commonest form first"): a move, an addition or a subtraction
    # of a register or a constant with nothing else to it, and a load or store of a word at a constant offset,
    # decoded and answered before the family asks anything, were 2 to 3 % faster on the functions whose lines
    # are short. The decoding is of the record alone and the arms of what it decoded, so that a cache of decoded
    # stretches could call the same.
    check("...a move, an addition or a subtraction in its commonest forms, and a load or store of a word at a "
          "constant offset, is decoded and answered before its family's function asks anything else, by arms that "
          "read nothing more of the record, and the crate's test holds every form to what it answers undecoded",
          ("    if let Some(b) = Operand::of(rec) {\n        return moved(cx, rec.rd, b, map);\n"
           in families["integer"],
           "        Sum::Add => Some(u32::wrapping_add as fn(u32, u32) -> u32),\n"
           "        Sum::Sub => Some(u32::wrapping_sub as fn(u32, u32) -> u32),\n" in families["integer"],
           "    if let (Some(sum), Some(b)) = (plain, Operand::of(rec)) {\n"
           "        return summed(cx, rec.rd, rec.rn, b, sum);\n" in families["integer"],
           "    if let Some(offset) = word_offset(rec, access) {\n" in families["transfer"],
           "        && rec.flags.bits() & !Flags::THUMB.bits() == Flags::PREINDEX.bits())\n"
           in families["transfer"],
           sorted(re.findall(r"pub\(crate\) (?:unsafe )?fn (moved|summed|load_word|store_word)(?:<const CHECK: bool>)?"
                             r"\(cx: &mut Interpreter, "
                             r"rd: u8,", exe)),
           "                decode(decoded);\n" in loop_tests),
          (True, True, True, True, True, ["load_word", "moved", "store_word", "summed"], True))
    check("the crate refuses indexing, unchecked arithmetic, unwrap and panic outside its tests",
          [l in lib for l in ("clippy::indexing_slicing,", "clippy::arithmetic_side_effects,",
                              "clippy::unwrap_used,", "clippy::panic,")], [True] * 4)
    # IOS32_FPWATCH's report makes a line of text, in a function that calls nothing of the host's:
    # no jump passes over it.
    watch = (ROOT / "rust/crates/ios32-interpreter/src/fpwatch.rs").read_text().split("#[cfg(test)]")[0]
    # Five references made between calls out: the loop's four, and the import arrival's at the host's
    # door (arrive_answering_imports), whose reference ends before it hands the C++ the pointer.
    check("...holds no reference to the state across a call out, and owns nothing a jump could skip",
          (loop.count("let cx = unsafe { &mut *cxp };"), re.findall(r"\b(?:Box|Vec|String)\b", loop + exe),
           re.findall(r"cx\.host|\bextern\b|unsafe", watch)),
          (5, [], []))
    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  \033[33mskip\033[0m no m32run or no image")
        return
    # FPSCR's mode no part of the host's FPCR, as execute() had it: the two oracles' mistakes are held to the
    # records as it made them, where a NaN's payload says which operand came first (tests/checks/fp_mode.py
    # holds the records under the mode, where NEON's NaN is the default one whichever it was).
    env = dict(os.environ, IOS32_FP_MODE="0")

    record = str(ROOT / "tests/frozen/interpreter.txt")
    oracles = {"vfp": str(ROOT / "tests/vfp_oracle_mode_off.txt"), "neon": str(ROOT / "tests/neon_oracle_mode_off.txt")}

    def diff(*args):
        """A run of --interpreter-diff: its status, what its last line counts -- the runs, the Rust's, the host's,
        the records no lowering makes, the faults, the stops and what was wrong by itself -- and its lines."""
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True, env=env)
        lines = [l for l in r.stdout.splitlines()
                 if l.startswith(("WRONG", "interpreter-diff", "  the host's", "  no lowering", "file "))]
        total = [l for l in lines if l.startswith("interpreter-diff")]
        m = re.search(r"(\d+) runs \((?:(\d+) by the Rust, (\d+) the host's, (\d+) no lowering makes|through the "
                      r"interpreter's loop)\), (\d+) faulted(?: \([^)]*\))?, (\d+) stopped; (\d+) wrong by "
                      r"themselves", total[-1] if total else "")
        return r.returncode, [int(x or 0) for x in m.groups()] if m else None, lines

    # STREXB with its reservation held, on a byte that has changed, in a page that can be read and
    # not written: file 0 of this record from seed 7.
    rc, n, lines = diff("--seed", "7", "record", "50000e0007040eff00000000ff000400", "0x200350")
    check("a STREX whose reservation is stale faults on a page it may only read, and has stored nothing",
          (rc, n and n[4] >= 1, n and n[6], [l.split(" | ")[0] for l in lines if l.startswith("file 0:")]),
          (0, True, 0, ["file 0: faulted at 0xf008fd6e"]))
    rc, n, lines = diff("vfp", oracles["vfp"])
    said = subprocess.run([str(M32RUN), "--interpreter-diff", "vfp", oracles["vfp"]], capture_output=True, text=True,
                          env=env).stdout.splitlines()
    check("vfp: every case is the Rust's own answer, and every group's digest is the one on record",
          (rc, n and (n[0] == n[1] > 150000, n[2], n[3], n[6]),
           sum("the Rust's own): the record's" in l for l in said) > 150,
           [l for l in said if l.startswith("vfp ") and not l.endswith(": the record's")]),
          (0, (True, 0, 0, 0), True, []))
    rc, n, lines = diff("gen", "150000", "7")
    left = [l for l in lines if l.startswith(("  the host's", "  no lowering"))]
    check("gen: the Rust answers every record assembled -- the integer, scalar float and NEON ones, the "
          "transposes of overlapping registers among them, and what the lowering could not name, which it stops "
          "at -- and hands the host none; none is a record no lowering makes, and no run is wrong by itself",
          (rc, n and n[6], n and (n[1] == n[0], n[2], n[3]), left, n and n[5] > 1000), (0, 0, (True, 0, 0), [], True))
    check("...faults among them by the tens of thousands, each answered and not jumped away from",
          n[4] > 30000, True)
    rc, n, lines = diff("corpus", str(PRIMARY_IMAGE))
    left = [l for l in lines if l.startswith("  the host's")]
    check("corpus: all but a thousandth of an image's records are the Rust's, and what is left is the three "
          "stops that are the host's",
          (rc, n and n[6], n and n[1] * 1000 > n[0] * 999,
           bool(left) and all(name in ("UDF", "SVC", "BKPT") for name in left[0].split()[2::2])),
          (0, 0, True, True))
    rc, n, lines = diff("neon", oracles["neon"])
    said = subprocess.run([str(M32RUN), "--interpreter-diff", "neon", oracles["neon"]], capture_output=True, text=True,
                          env=env).stdout.splitlines()
    check("neon: every case is the Rust's own answer, the transposes of overlapping registers too, and every "
          "group's digest is the one on record",
          (rc, n and (n[1] == n[0] > 700000, n[3], n[6]),
           sum(l.endswith(": the record's") for l in said if l.startswith("neon ")) > 450,
           [l for l in said if l.startswith("neon ") and not l.endswith(": the record's")]),
          (0, (True, 0, 0), True, []))
    from tools import frozen
    # How many functions the binary has, and how many lines of the record they are, are the overlay's.
    staged = _staged_lockstep()
    for label, extra, through in (("the checked loop", [], "the Rust loop"),
                                  ("the loop as an app runs it", ["--plain"], "the Rust loop as an app runs it")):
        if staged is None:
            break
        # Of the binary the image is staged from, which the record's lockstep is named by.
        if not frozen.staged_app():
            print("  \033[33mskip\033[0m the binary the record's lockstep is of is not staged")
            break
        # Its lines are the private overlay's record (tools/frozen.py).
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *extra, "lockstep", str(frozen.staged_app()[0]),
                            str(frozen.PARTS["interpreter"].overlay)], capture_output=True, text=True, env=env)
        check(f"lockstep, {label}: every function of the binary the image is staged from, as the record has it",
              (r.returncode, bool(re.search(rf"{staged['functions']} functions through {through} \(", r.stdout)),
               bool(re.search(rf"frozen: {staged['lockstep_lines']} lines of interpreter/lockstep/[0-9a-f]{{64}}/2000/, "
                              r"all as ", r.stdout))),
              (0, True, True))
    kinds = subprocess.run([str(M32RUN), "--interpreter-diff", "mutations"], capture_output=True, text=True,
                           env=env).stdout.split()
    header = (ROOT / "core/include/ios32/rust/interpreter.h").read_text()
    named = re.findall(r"^    IOS32_MUTATE_(?!NONE|COUNT)(\w+),", header, re.M)
    mistakes = checked[checked.index("pub(crate) enum Mutation {"):]
    mistakes = re.findall(r"^    (\w+)(?: = 1)?,$", mistakes[:mistakes.index("\n}\n")], re.M)
    check("thirty-six mistakes are built into the checked instantiation, one a name in the header, and the Rust "
          "side's are an enum of the same names in the same order, counted from one as the header counts them",
          (len(kinds), len(named), [m.lower() for m in mistakes] == [n.replace("_", "").lower() for n in named],
           "#[repr(u32)]\npub(crate) enum Mutation {\n    /// ASR by 32 or more leaves the carry alone.\n"
           "    AsrCarry = 1,\n" in checked,
           "    IOS32_MUTATE_NONE = 0,\n    IOS32_MUTATE_ASR_CARRY," in header,
           "is_some_and(|c| c.mutate == kind as u32)" in checked, re.findall(r"\bMUTATE_\w+", exe + neon + loop)),
          (36, 36, True, True, True, True, []))
    check("the closed sets the loop reads out of a record are enums, each made of the record's number at one place "
          "by a match that names every number: a condition, with no arm that holds by default, and a shift",
          ("            Cond::Al | Cond::Nv => true,\n" in cond, "            15.. => Cond::Nv,\n" in cond,
           "            4 => Some(Shift::Rrx),\n            5.. => None,\n" in exe,
           "    match Shift::of(shift_type) {\n        Some(shift) => shift.apply::<CHECK>(cx, value, amount),\n"
           "        None => (value, cx.cpu.carry()),\n    }\n" in exe,
           exe.count("Shift::of("), re.findall(r"^ *_ => ", cond + checked + loop, re.M),
           re.findall(r"\b(?:COND_(?:AL|MASK|UNVERIFIED)|SH_[A-Z]+)\b", exe + neon + loop),
           len(re.findall(r"\bcond_holds::<CHECK>\(cx, (?:cond|Cond::of\(b\.cond\))\)", exe + loop))),
          (True, True, True, True, 3, [], [], 3))
    # Shapes kept by measurement (docs/architecture.md): an operand that is not shifted is asked about before
    # the amount is read, and the flags are written a byte each from a bool.
    check("...operand2 asks whether there is a shift at all before it reads the amount, and the flags are "
          "written a byte each from a bool and read nowhere but through the register file's methods",
          ("    if rec.shift_type == Shift::NONE {\n        return (value, c);\n    }\n" in exe,
           "        self.fp_n = u8::from(n);\n" in cond, "        self.c = u8::from(carry);\n" in cond,
           re.findall(r"\bcpu\.(?:fp_)?[nzcv]\b", exe + neon + loop), "fn_" in state + exe + cond),
          (True, True, True, [], False))
    check("...and why a run ended, and what a single step answered, are enums on the Rust side, numbers only where "
          "the C ABI is, which holds the stops the loop gives by itself to ios32::StopReason -- the slice spent, "
          "the return, and the two reasons it stops at a record for",
          ("pub unsafe fn run_loop<const CHECK: bool>(cxp: *mut Interpreter, max_steps: u64) -> Stop {" in loop,
           "pub unsafe fn step<const CHECK: bool>(cx: &mut Interpreter, rec: &Record, pc: u32) -> Result<u32, Unstepped> {"
           in loop,
           re.findall(r"\b(?:STOP_\w+|STEP_\w+|RUN_FAULT)\b", exe + neon + loop + cond + checked),
           "        Stop::StepLimit => RUN_STEP_LIMIT,\n        Stop::Returned => RUN_RETURNED,\n"
           "        Stop::Fault => RUN_FAULT,\n        Stop::NullPage => RUN_NULL_FAULT,\n"
           "        Stop::Refused(why) => why.reason(),\n        Stop::Host(stop) => stop.reason(),\n" in abi,
           [re.search(r"const %s: u32 = (\w+);" % name, where)[1] == re.search(r"IOS32_%s = (\w+)" % said, header)[1]
            for where, name, said in ((loop, "SLICE_SPENT", "RUN_STEP_LIMIT"), (abi, "RUN_RETURNED", "RUN_RETURNED"),
                                      (abi, "RUN_FAULT", "RUN_FAULT"), (abi, "RUN_NULL_FAULT", "RUN_NULL_FAULT"))]
           + ["const RUN_STEP_LIMIT: u32 = SLICE_SPENT;" in abi],
           "        Err(Unstepped::Host) => (Ios32InterpreterStep::Host, after),\n"
           "        Err(Unstepped::Refused(_)) => (Ios32InterpreterStep::Stop, after),\n"
           "        Err(Unstepped::Unmade) => (Ios32InterpreterStep::Unmade, after),\n" in abi,
           "static_cast<uint32_t>(StopReason::StepLimit) == IOS32_RUN_STEP_LIMIT &&" in src,
           "static_cast<uint32_t>(StopReason::Returned) == IOS32_RUN_RETURNED," in src,
           "static_cast<uint32_t>(StopReason::UnsupportedOp) == IOS32_RUN_UNSUPPORTED &&" in src
           and "const _: () = assert!(Refusal::Unsupported.reason() == 3 && Refusal::SimdNotLowered.reason() == 4);"
           in abi and "    IOS32_RUN_UNSUPPORTED = 3,\n    IOS32_RUN_SIMD_NOT_LOWERED = 4,\n" in header,
           "tryf!" in exe + neon + loop, "next_pc: &mut u32" in loop),
          (True, True, [], True, [True] * 5, True, True, True, True, False, False))
    # What lockstep, corpus and gen catch is their holds' table: check_the_interpreter_answers_as_on_record,
    # which runs it. The two oracles' are here.
    caught = {k: "".join(mode[0] for mode, oracle in oracles.items()
                         if diff("--mutate", k, mode, oracle)[0] == 1) for k in kinds}
    check("every one is caught, and by the modes that can see it: by the hold of lockstep (l), corpus (c) or "
          "gen (g), and here by vfp's (v) and neon's (n)",
          {k: "".join(c for c in _MISTAKES[k] if c in "lcg") + caught[k] for k in kinds}, _MISTAKES)
    check("...each mistake about the scalar floating point by vfp and each about a vector by neon, which meet "
          "every case by construction",
          ([k for k in kinds[13:24] if "v" not in caught[k]], [k for k in kinds[24:] if "n" not in caught[k]]),
          ([], []))
    out = subprocess.run([str(M32RUN), "--interpreter-diff", "--mutate", "vn-mla-fused", "neon", oracles["neon"]],
                         capture_output=True, text=True, env=env).stdout
    check("a vector VMLA rounded once is not what the record holds, in the two groups that multiply-accumulate "
          "singles",
          sorted(l.split(":")[0] for l in out.splitlines() if l.endswith("NOT THE RECORD'S ANSWER")),
          ["neon VN_MLA.f32", "neon VN_MLA.f32 by scalar"])
    out = subprocess.run([str(M32RUN), "--interpreter-diff", "--mutate", "vmla-order", "vfp", oracles["vfp"]],
                         capture_output=True, text=True, env=env).stdout
    check("VMLA written as its source reads -- d plus the product, ARM's own order -- is not what the record holds",
          sorted(l.split(":")[0] for l in out.splitlines() if l.endswith("NOT THE RECORD'S ANSWER")),
          ["vfp VMLA.f32", "vfp VMLA.f32 shared", "vfp VMLA.f64", "vfp VMLA.f64 shared"])

    # A mistake down to one record: the hold names a line, `list` prints the line's runs with what each
    # answered, and `record` says of the first run that answers otherwise what it left.
    def gen3(*args):
        r = subprocess.run([str(M32RUN), "--interpreter-diff", *args], capture_output=True, text=True, env=env)
        return r.returncode, r.stdout.splitlines()

    rc, out = gen3("--mutate", "thumb-pattern", "gen", "150000", "3", record)
    named = [l.split()[1].rstrip(":") for l in out if l.startswith("frozen interpreter/gen/3/") and "ANSWER" in l]
    runs = {how: [l for l in gen3(*how, "gen", "150000", "3", "list", named[0])[1] if " | answered " in l]
            for how in ((), ("--mutate", "thumb-pattern"))} if named else {}
    apart = [(a, b) for a, b in zip(runs.get((), []), runs.get(("--mutate", "thumb-pattern"), [])) if a != b]
    one = re.search(r" pc (0x[0-9a-f]+) file (\d): .* record=([0-9a-f]{32}) \| from ", apart[0][0]) if apart else None
    check("a Thumb constant made as a byte pattern and read as rotated fails the hold of gen in the lines it is "
          "in, whose runs `list` prints: the same runs asked, and some answered otherwise",
          (rc, len(named) > 0, bool(runs) and len(runs[()]) == len(runs[("--mutate", "thumb-pattern")]) == 3000,
           len(apart) > 0, bool(one), all(a.split(" | answered ")[0] == b.split(" | answered ")[0] for a, b in apart)),
          (1, True, True, True, True, True))
    if one:
        def left(*how):
            lines = gen3(*how, "--seed", "3", "record", one[3], one[1])[1]
            m = re.search(r"\| left .* nzcv=(\d{4}) ", next((l for l in lines if l.startswith(f"file {one[2]}:")), ""))
            return m[1] if m else None
        ours, theirs = left(), left("--mutate", "thumb-pattern")
        check("...and it is a carry, on one record, which `record` shows with the mistake and without",
              (bool(ours and theirs), ours and theirs and ours[2] != theirs[2],
               ours and theirs and (ours[:2] + ours[3]) == (theirs[:2] + theirs[3])), (True, True, True))

    # The function the mix is asked of -- the image's integer transform, as --bench-mix names it -- is the
    # overlay's.
    known = fixture_values("check_the_interpreters_plain_loop_is_rust_and_there_is_no_other")
    if known is None:
        return

    def mix(calls):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--bench-mix", f"{known['mix_function']:#x}:{calls}"],
                           capture_output=True, text=True, env=env)
        m = re.search(r"(\d+) instructions, (\d+) calls, (\d+) bridge", r.stdout + r.stderr)
        f = re.search(r"(\d+) cmp\+branch pairs answered as one", r.stdout + r.stderr)
        return (int(m[1]), int(m[2]), int(m[3]), int(f[1])) if m and f else None

    # --bench-mix counts the opcodes of a function's first call, which is a debug facility: that
    # call is the loop's that the facilities have -- the C++ fetch and fusion over the Rust's
    # records -- and every later one the Rust loop's.
    one, many = mix(1), mix(200)
    check("a guest function runs the same instructions, the same fused pairs, in either loop: two hundred calls, "
          "all but the first in the Rust loop, are two hundred times the one the facilities' loop ran",
          (one is not None and one[0] > 0 and one[3] > 0, many,
           "                    probe.setOpCounts(true);\n" in read_source("core/host/m32run/bench.cpp"),
           "                        if (it == 1) probe.setOpCounts(false);\n" in read_source("core/host/m32run/bench.cpp")),
          (True, one and (one[0] * 200, 200, one[2] * 200, one[3] * 200), True, True))


@tier("local")
def check_one_step_verifies_a_record_nobody_has() -> None:
    """Interpreter::stepOne takes a record only the linear sweep vouched for as the loop takes one.

    A record the sweep made and nothing has arrived at carries a mark. The
    loop, wherever it comes to one -- arriving there or falling into it --
    verifies it where it lies and names it once, or with IOS32_STRICTCODE
    stops there: that variable is for finding such a record. stepOne, which
    compiled C falls back on for one instruction, did neither: it ran the
    record with its mark on, no line said so, and a strict run went straight
    through. It asks now, before it counts the instruction.

    m32run --step-unverified steps the first marked record of the image
    that only computes, and says what became of the step and of the record.
    """
    print("\none step onto a record nobody has verified")

    def stepped(**env: str) -> tuple[int, dict, str]:
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--step-unverified"],
                           capture_output=True, text=True, env={**os.environ, **env})
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return r.returncode, dict(re.findall(r"(?m)^  (\S.*?)\s\s+(.*?)\s*$", out)), r.stderr
    rc, said, err = stepped()
    at = re.search(r" at (0x[0-9a-f]+)$", said.get("the record stepped", ""))
    check("the staged image has records nobody has verified, and one of them only computes",
          (rc, int(said.get("records nobody has verified", "0")) > 0, at is not None), (0, True, True))
    check("stepOne verifies it, runs it and counts it",
          (said.get("the step"), said.get("instructions counted"), said.get("the record is now")),
          ("ran it", "1", "verified"))
    check("...and names it, as the loop names one it comes to",
          at is not None and re.search(rf"(?m)^ios32: unverified code run at {int(at[1], 16):08x} \(\w+, lr [0-9a-f]{{8}}\)$",
                                       err) is not None, True)
    rc, said, err = stepped(IOS32_STRICTCODE="1")
    check("with IOS32_STRICTCODE it is the stop, with nothing run, nothing counted and the mark where it was",
          (rc, said.get("the step"), said.get("instructions counted"), said.get("the record is now"),
           "unverified code run at" in err), (0, "unverified code", "0", "still marked", False))
    src = read_source("core/src/interpreter/run.cpp")
    i = src.index("uint32_t Interpreter::stepOne(uint32_t pc) {")
    body = src[i:src.index("\n}\n", i)]
    check("the question is asked before the instruction is counted, the two ways the loop asks it",
          ("    if (__builtin_expect((in->cond & kCondUnverified) != 0, 0)) {\n        if (kStrictCode) {\n"
           "            stop_ = StopReason::UnverifiedCode;\n" in body,
           "        verifyOnDemand(in, pc, cpu_.lr());\n    }\n    ++steps_;\n" in body), (True, True))
    notes = " ".join(read_source("docs/debugging.md").split())
    check("the notes say what IOS32_STRICTCODE stops at, and that every way a record is run asks",
          ("`IOS32_STRICTCODE=1` stops at a record only the linear sweep vouched for" in notes,
           "`m32run IMAGE --step-unverified`" in notes), (True, True))


# Two functions to call into: one that answers at once, and one that begins by
# pushing (so a stand-in may be put there) and calls an import.
_CALLBACKS = r"""
    .syntax unified
    .text
    .arm
    .globl _answer
    .align 2
_answer:
    mov r0, #42
    bx lr
    .globl _calls
    .align 2
_calls:
    push {r7, lr}
    mov r0, #0
    bl _free
    mov r0, #7
    pop {r7, pc}
"""


@tier("mac")
def check_a_call_into_the_guest_shares_the_sessions_code() -> None:
    """An interpreter made for a call into the guest points at the session's images and stand-ins.

    callGuest makes an Interpreter for every call into the guest, and each one
    added every image again: a vector grown an image at a time, every entry of
    each image's table of stand-ins read out of guest memory, sorted and told
    to the loop, and an array of 285 opcode counts allocated and zeroed for a
    histogram nobody reads. A guest on the simulator spent a tenth of its
    busy main thread making and dropping them, by a sampled profile of its
    constructor and destructor. The tables are a function of the
    loader's images, their slides and their bytes, none of which moves in a
    session, so the first interpreter of a loader makes them and leaves a copy
    kept by the loader's serial, and every later one points at it -- until a
    harness gives one a stand-in or an image of its own, which takes a copy
    first. Everything else an interpreter holds is still made fresh with it.

    `m32run --bench-callback` on two functions assembled here says the
    sharing and the copy, and that every call answered what the function
    answers; and prices a call, which is not held here.
    """
    print("\na call into the guest shares the session's code")
    src = read_source("core/src/interpreter.cpp")
    ctor = src[src.index("Interpreter::Interpreter(const Image& img, GuestMemory& memory, const Loader& loader)"):]
    ctor = ctor[:ctor.index("\n}\n")]
    check("an interpreter of the loader's own executable points at the session's tables where there are any, "
          "and the first makes them as before and leaves a copy",
          ("if (const SessionCode* code = sessions_own ? sessionCode(loader) : nullptr) {\n"
           "        shareCode(code);\n" in ctor,
           "loader.images()[0].first == &img" in ctor,
           "        addImage(img, 0);\n" in ctor,
           "            sessionCode(loader, std::move(made));\n" in ctor),
          (True, True, True, True))
    kept = src[src.index("const Interpreter::SessionCode* Interpreter::sessionCode("):]
    kept = kept[:kept.index("\n}\n")]
    check("...kept by the loader's serial, and read off the lock through one pointer that holds its own serial",
          ("const uint64_t serial = loader.serial();" in kept,
           "static std::map<uint64_t, Kept> kept;" in kept,
           "h && h->serial == serial" in kept, "&loader" in kept), (True, True, True, False))
    check("...copied before a harness adds a stand-in or an image of its own",
          ("void Interpreter::takeStandin(uint32_t addr, uint32_t id) {\n    ownCode();\n" in src,
           "void Interpreter::addImage(const Image& img, uint32_t slide) {\n    ownCode();\n" in src),
          (True, True))
    share = src[src.index("void Interpreter::shareCode(const SessionCode* code) {"):]
    share = share[:share.index("\n}\n")]
    check("...each stand-in counted as registered by every interpreter that takes it, as takeStandin counts it",
          "    if (!code->standins.empty())\n"
          "        ios32_standins_note_registered(static_cast<uint32_t>(code->standins.size()));\n" in share, True)
    check("...and the opcode counts made where they are asked for, not with every interpreter",
          ("op_counts_.assign" in ctor,
           "    if (on && op_counts_.empty()) op_counts_.assign(OP_COUNT, 0);\n" in src), (False, True))

    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "c.s").write_text(_CALLBACKS)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
             "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/c.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "c.s"), "-o", str(tmp / "c.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the two functions build", r.stderr.strip()[-800:], "")
            return
        images = []
        for name, dylib in (("c", tmp / "c.dylib"),
                            ("l", ROOT / "tests/frozen/interpreter/scalar-float-loops.dylib")):
            r = subprocess.run([str(M32RUN), "--build-image", str(dylib), str(tmp / f"{name}.i32")],
                               capture_output=True, text=True, timeout=120)
            if r.returncode != 0:
                check(f"{dylib.name} lowers", r.stderr.strip()[-800:], "")
                return
            images.append(tmp / f"{name}.i32")
        addrs = {}
        for line in subprocess.run(["nm", str(tmp / "c.dylib")], capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                addrs[parts[2].lstrip("_")] = int(parts[0], 16)
        r = subprocess.run([str(M32RUN), str(images[0]), "--lib", str(images[1]), "--classes", "0",
                            "--bench-callback", f"{addrs['answer']:#x}:200:{addrs['calls']:#x}",
                            "--bench-callback", f"{addrs['calls']:#x}:200"],
                           capture_output=True, text=True, timeout=300)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        check("interpreters made over a session of two images share its tables, one given a stand-in takes a "
              "copy of its own with the stand-in in it, and the next is given the session's without it",
              "interpreters made over the session share its tables: yes; one given a stand-in keeps a copy of "
              "its own: yes, with 1 stand-ins where it had 0; and the next is given the session's: yes, with 0"
              in out, True)
        got = re.findall(r"(0x[0-9a-f]+): an interpreter made and dropped \d+ ns, a call into the guest \d+ ns, "
                         r"the least of 5 rounds of 200; (\d+) answered (\d+), (\d+) did not", out)
        check("...and every call into either function answered what it answers, through the interpreters made "
              "for it", [(int(a, 16), int(n), int(v), int(f)) for a, n, v, f in got],
              [(addrs["answer"], 1000, 42, 0), (addrs["calls"], 1000, 7, 0)])


# The comparators check_the_sorts_compare_little_and_where_the_elements_lie
# sorts with, and the function the sorts are called from; m32run --sorts says
# what each does with the state block at 0xC1200000.
_SORTS = r"""
    .syntax unified
    .text
    .arm
    .globl _via
    .align 2
_via:
    push {r4, r7, lr}
    add r7, sp, #4
    sub sp, sp, #4
    movw r4, #0
    movt r4, #0xC120
    ldr ip, [r4, #24]
    str ip, [sp]
    ldr ip, [r4, #20]
    blx ip
    str r0, [r4, #28]
    add sp, sp, #4
    pop {r4, r7, pc}
    .globl _cmp3
    .align 2
_cmp3:
    movw ip, #0
    movt ip, #0xC120
    str r0, [ip, #16]
    mov r0, r1
    mov r1, r2
    .globl _cmp2
_cmp2:
Lcmp2:
    movw ip, #0
    movt ip, #0xC120
    ldr r2, [ip]
    ldr r3, [ip, #4]
    cmp r2, r3
    ldrlo r3, [ip, #8]
    addlo r3, r3, r2, lsl #3
    stmlo r3, {r0, r1}
    add r2, r2, #1
    str r2, [ip]
    ldr r3, [ip, #12]
    cmp r3, r2
    beq 1f
    ldr r0, [r0]
    ldr r1, [r1]
    cmp r0, r1
    mvnlt r0, #0
    movge r0, #0
    movgt r0, #1
    bx lr
1:
    udf #0
    .globl _nest
    .align 2
_nest:
    push {r4, r5, r7, lr}
    add r7, sp, #8
    mov r4, r0
    mov r5, r1
    movw r0, #0x100
    movt r0, #0xC120
    mov r1, #3
    mov r2, #4
    adr r3, Lplain
    movw ip, #0
    movt ip, #0xC120
    ldr ip, [ip, #32]
    blx ip
    mov r0, r4
    mov r1, r5
    bl Lcmp2
    pop {r4, r5, r7, pc}
    .globl _plain
    .align 2
_plain:
Lplain:
    ldr r0, [r0]
    ldr r1, [r1]
    cmp r0, r1
    mvnlt r0, #0
    movge r0, #0
    movgt r0, #1
    bx lr
    .globl _answer
    .align 2
_answer:
    mov r0, #42
    bx lr
"""


@tier("mac")
def check_the_sorts_compare_little_and_where_the_elements_lie() -> None:
    """qsort is a guarded Bentley-McIlroy quicksort, and every sort compares elements where they lie.

    Every comparison a sort makes is a call into the guest, and on a rhythm
    game's main thread the sorts were a ninth of everything it did: the `_qsort`
    arm's comparison 11.5% of 1075 busy samples, of which the comparator itself
    was about a quarter. The unstable sorts were a heapsort, about 2 n log2 n
    comparisons whatever the input; qsort, qsort_r and qsort_b are now the
    quicksort of Bentley and McIlroy (ios32/guest_sort.h) with two guards, an
    insertion pass after a partition that moved nothing which gives up after n
    moves, and a depth bound past which a range is heapsorted. heapsort stays a
    heapsort and mergesort stays stable.

    `m32run --sorts`, over comparators assembled here, sorts sorted, reversed,
    random, equal, few-key and organ-pipe arrays of 0 to 1000 elements of 4, 8
    and 12 bytes through every one of the sorts' traps, called from guest code:
    each result in order and a permutation; every comparator argument an
    element of the array for the unstable sorts; equal keys kept in order by
    mergesort; qsort_r's thunk and a block's literal handed first. The
    comparisons for 1000 elements are bounded (heapsort's are printed beside
    them, which is what qsort made before), and so are those of McIlroy's
    adversary, with the depth bound and without it. bsearch finds every key in
    ten; a comparator that sorts inside itself works; and one that stops on its
    fifth call stops the sort there.

    And a comparison was about four times what the comparator ran: an
    Interpreter made and dropped, a call slice claimed, the bridge's section
    left and taken back, the bookkeeping, for every one. A sort's comparisons
    and bsearch's probes are now the calls of one ObjCBridge::GuestCalls, which
    does that once and runs each call through the same loop callGuest runs
    (runGuestCall) -- callGuest is a GuestCalls of one call -- with the
    refusals asked again and the interpreter made ready again between two.
    The probe's answers above are the same through it; on the host a
    comparison went from about 250 ns to about 135 (m32run --bench-sorts).
    """
    print("\nthe sorts compare little, and where the elements lie")
    sort = read_source("core/include/ios32/guest_sort.h")
    arm = read_source("core/src/bridge/objc_bridge/dispatch_semaphores_conditions.mm")
    arm = arm[arm.index("    case 82: {"):arm.index("    }  // and on into case 83")]
    # The waiting exception told by the comparator's own call having ended at
    # it, and not by the session's flag, which another thread's raise sets and
    # which is read here with the bridge's section given up.
    check("qsort's family sorts by the guarded quicksort, heapsort by the heapsort, and an exception leaving "
          "the comparator stops a sort and is landed by its return",
          ("if (heap) heapsortGuestRange(0, n, cmp, swap, failed);" in arm,
           "else quicksortGuestRange(0, n, guestSortDepthBound(n), cmp, swap, failed);" in arm,
           "if (calls.ended()) {" in arm, "libc_.hasPendingUnwind()" in arm,
           "returnToGuest(interpreter, cpu.r[0]);" in arm),
          (True, True, True, False, True))
    check("...the insertion pass after a partition that moved nothing gives up after n moves and puts the pivot "
          "back at the boundary",
          ("if (insertion(lo, n, n, &pivot)) return;" in sort, "swap(pivot, b - 1);" in sort), (True, True))
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    guest = read_source("core/src/bridge/objc_bridge/call_guest.mm")
    one = guest[guest.index("bool ObjCBridge::callGuest(uint32_t addr,"):]
    one = one[:one.index("\n}\n")]
    each = guest[guest.index("bool ObjCBridge::makeGuestCall("):]
    each = each[:each.index("\n}\n")]
    check("the sorts and bsearch make their comparisons as the calls of one GuestCalls, and callGuest is a "
          "GuestCalls of one call",
          (bridge.count("GuestCalls calls(*this, compar, /*by_pointer=*/true, &why);"),
           "callGuestPointer(compar" in arm,
           "GuestCalls calls(*this, addr, by_pointer, why);" in one,
           "const bool answered = calls.call(core, stack, result);" in one),
          (2, False, True, True))
    check("...each call asks the door's questions again, puts a stop it left back, makes the interpreter ready "
          "as a new one, and runs the one loop every call runs",
          ("if (shut_down_ || died_ || !session_live_.load(std::memory_order_relaxed)) {" in each,
           "c.asked_->store(c.asked_before_, std::memory_order_release);" in each,
           "nested.readyForAnotherCall();" in each,
           "r = runGuestCall(nested, c.addr_, core, c.by_pointer_, c.slot_, run, c.why_);" in each,
           guest.count("runGuestCall("), "Interpreter nested(" in guest),
          (True, True, True, True, 2, False))
    # The epilogue runs guest code (the render callbacks, the thread pump), so
    # it is made in the open by every user and not in ~GuestCalls, which is
    # noexcept: a throw out of it there is std::terminate. The destructor
    # makes it only for a user that left without, and not while an exception
    # is leaving.
    # Each user's own: from where it makes its GuestCalls to the end of the
    # scope that holds it, the first line less indented than the declaration.
    users = list(re.finditer(r"(?m)^( +)GuestCalls calls\([^;]*\);\n", bridge))
    finished = []
    for m in users:
        rest = bridge[m.end():]
        end = re.search(rf"(?m)^ {{0,{len(m.group(1)) - 1}}}\S", rest)
        finished.append("calls.finish();" in rest[:end.start() if end else len(rest)])
    leave = guest[guest.index("void ObjCBridge::leaveGuestCalls(GuestCalls& c) {"):]
    leave = leave[:leave.index("\n}\n")]
    check("every GuestCalls is finished in the open, and its destructor skips the epilogue while an exception "
          "leaves",
          (len(users), finished,
           "if (c.ready_ && !c.ended_ && std::uncaught_exceptions() <= c.exceptions_) finishGuestCalls(c);" in leave),
          (3, [True, True, True], True))
    # Between two calls the caller's interpreter is the live one again, as it
    # was between two callGuests: a crash in the sort's own host code is then
    # reported with the caller's frames.
    check("...the caller's interpreter is the live one between two calls, and a long sort on a thread in no "
          "other call pumps the audio at a slice's worth",
          ("    current_ = c.saved_;\n    call_slot_ = c.saved_slot_;\n    return true;\n}" in each + "\n}",
           "    current_ = &nested;\n    call_slot_ = c.slot_;\n" in each,
           "if (c.outermost_here_) pumpAudioOnce();" in each),
          (True, True, True))

    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    sdk = subprocess.run(["xcrun", "-sdk", "iphoneos", "--find", "clang"], capture_output=True, text=True)
    if sdk.returncode != 0:
        print("  \033[33mskip\033[0m no iphoneos SDK to build armv7 with")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "s.s").write_text(_SORTS)
        r = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
             "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/s.dylib",
             str(ROOT / "tools/inject/libSystem.tbd"), str(tmp / "s.s"), "-o", str(tmp / "s.dylib")],
            capture_output=True, text=True)
        if r.returncode != 0:
            check("the comparators build", r.stderr.strip()[-800:], "")
            return
        r = subprocess.run([str(M32RUN), "--build-image", str(tmp / "s.dylib"), str(tmp / "s.i32")],
                           capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            check("the comparators lower", r.stderr.strip()[-800:], "")
            return
        at = {}
        for line in subprocess.run(["nm", str(tmp / "s.dylib")], capture_output=True, text=True).stdout.splitlines():
            parts = line.split()
            if len(parts) == 3 and parts[1] == "T":
                at[parts[2].lstrip("_")] = int(parts[0], 16)
        spec = ":".join(f"{at[k]:#x}" for k in ("via", "cmp2", "cmp3", "nest", "plain"))
        r = subprocess.run([str(M32RUN), str(tmp / "s.i32"), "--classes", "0", "--sorts", spec],
                           capture_output=True, text=True, timeout=600)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    print("  " + "\n  ".join(line.strip() for line in out.splitlines()
                              if "comparisons" in line or re.match(r"\s+\w+\s+\d+ \d+ \d+", line)))
    rows = {m[0]: [int(v) for v in m[1:]] for m in re.findall(
        r"(?m)^  (\w+)\s+\d+ sorts: answered (\d+), in order (\d+), a permutation (\d+), every argument an "
        r"element (\d+), equal keys in their order (\d+)$", out)}
    kinds = ["qsort", "qsort_r", "qsort_b", "heapsort", "heapsort_b", "mergesort", "mergesort_b"]
    check("every sort of every input, size and width answers, with its first argument its own where it has one, "
          "and leaves the array in order and a permutation of itself",
          [(k, rows.get(k, [0] * 5)[0:3]) for k in kinds], [(k, [162, 162, 162]) for k in kinds])
    check("...every comparator argument of the unstable sorts an element of the array, where it lies",
          [rows.get(k, [0] * 5)[3] for k in kinds[:5]], [162] * 5)
    check("...and mergesort keeps equal keys in their order", [rows.get(k, [0] * 5)[4] for k in kinds[5:]],
          [162, 162])
    counts = {m[0]: [int(v) for v in m[1].split()] for m in re.findall(r"(?m)^    (\w+)\s+((?:\d+ ?){6})$", out)}
    n, nlog = 1000, 1000 * 9.97
    # sorted, reversed, random, equal, few keys, organ pipe
    bounds = [3.1 * n, 5 * n, 1.3 * nlog, 1.1 * n, 3 * n, 1.3 * nlog]
    check("qsort, qsort_r and qsort_b of 1000 elements make at most 3.1 n comparisons sorted, 5 n reversed, "
          "1.3 n log2 n random and organ-pipe, 1.1 n all equal and 3 n of four keys",
          [(k, [c <= b for c, b in zip(counts.get(k, [10 ** 9] * 6), bounds)]) for k in kinds[:3]],
          [(k, [True] * 6) for k in kinds[:3]])
    check("...where heapsort, which qsort was, makes over 1.5 n log2 n on all but the equal and few-key ones",
          [c > 1.5 * nlog for i, c in enumerate(counts.get("heapsort", [0] * 6)) if i not in (3, 4)],
          [True] * 4)
    adv = re.search(r"an adversary's 1000 elements: (-?\d+) comparisons; with no depth bound, (-?\d+)", out)
    check("McIlroy's adversary is sorted in at most 4 n log2 n comparisons, and with no depth bound would take "
          "over 5 n log2 n",
          bool(adv) and (0 < int(adv[1]) <= 4 * nlog, abs(int(adv[2])) > 5 * nlog), (True, True))
    bs = re.search(r"bsearch of 1000: found (\d+) of 1000 where they lie, at most (\d+) comparisons; one not "
                   r"there answers (\d+)", out)
    check("bsearch finds every one of 1000 keys where it lies in at most ten comparisons, and one not there "
          "is null", bs and (int(bs[1]), int(bs[2]) <= 10, int(bs[3])), (1000, True, 0))
    check("a comparator that sorts an array of its own through qsort, inside the sort, sorts both",
          bool(re.search(r"a comparator that sorts inside itself: answered 1, in order 1, its own array in order 1",
                         out)), True)
    check("a comparator that stops on its fifth call stops each sort and bsearch there, saying so, and the next "
          "sort runs",
          (re.findall(r"(\w+) with a comparator that stops on its fifth call: answered (\d) after (\d+) "
                      r"comparisons: (\w+) comparator: undefined instruction", out),
           "...and the next sort runs: in order 1" in out),
          ([(s, "0", "5", s) for s in ("qsort", "heapsort", "mergesort", "bsearch")], True))


# The lines of tests/data/devprobe_cpu_iphone5.jsonl Purple Emulator does not
# answer as the iPhone did, each on purpose, and why. Every other line is to
# be the iPhone's, by both engines; and each of these is to differ still, so
# that the list says what is so.
_DEVICE_LINES_LEFT = {
    # An LDR, LDRB or LDRD with write-back whose base is its destination: the
    # A6 raises SIGILL (UNDEFINED); Purple Emulator keeps the word it loaded,
    # as the processors of the era did, which a libpng built into games of 2010
    # needs (check_a_load_into_its_own_base_keeps_what_it_loaded). The user
    # chose the era's answer, December 2026.
    **{f"cpu.wb.{n}": "a load into its own base: the A6 raises SIGILL, Purple Emulator keeps the word"
       for n in ("a_ldr_pre_wb_rt_is_rn", "a_ldr_post_rt_is_rn", "a_ldr_reg_pre_wb_rt_is_rn",
                 "a_ldr_reg_post_rt_is_rn", "a_ldrb_pre_wb_rt_is_rn", "a_ldrd_pre_wb_rt_is_rn",
                 "a_ldrd_pre_wb_rt2_is_rn", "a_ldrd_post_rt_is_rn")},
    **{f"cpu.traps.wb.{n}": "a load into its own base: the A6 raises SIGILL, Purple Emulator keeps the word"
       for n in ("t_ldr_pre_wb_rt_is_rn", "t_ldr_post_rt_is_rn", "t_ldrd_pre_wb_rt_is_rn",
                 "t_ldrd_pre_wb_rt2_is_rn", "t_ldrd_post_rt_is_rn")},
    # The same with LDRH, LDRSB and LDRSH, and Thumb's LDRB: the A6 leaves the
    # word plus the offset, Purple Emulator the word; one rule for all of them,
    # as above.
    **{f"cpu.wb.{n}": "a load into its own base: the A6 adds the offset to the word, Purple Emulator keeps the word"
       for n in ("a_ldrh_pre_wb_rt_is_rn", "a_ldrsb_pre_wb_rt_is_rn", "a_ldrsh_post_rt_is_rn")},
    **{f"cpu.traps.wb.{n}": "a load into its own base: the A6 adds the offset to the word, Purple Emulator keeps the word"
       for n in ("t_ldrb_pre_wb_rt_is_rn", "t_ldrh_post_rt_is_rn", "t_ldrsb_pre_wb_rt_is_rn",
                 "t_ldrsh_pre_wb_rt_is_rn")},
    # STRH of its own base stores the base's low halfword: the buffer's
    # address, which is the app's and not the processor's.
    "cpu.wb.a_strh_post_rt_is_rn": "the halfword stored is the low half of an address of the run's own",
    "cpu.traps.wb.t_strh_pre_wb_rt_is_rn": "the halfword stored is the low half of an address of the run's own",
    # TPIDRURW written by one function and read by the next: an iPhone 5 read
    # nought after the case slept and yielded between them, its kernel having
    # cleared the register when the thread was switched out; Purple Emulator keeps it a
    # word of the thread's, as the thread wrote it, and the replay calls the
    # two in one call, with nothing between. No kernel switches a thread out
    # of a Purple Emulator guest, and a word that is the thread's is what the
    # user chose.
    "cpu.tp.tpidrurw_across_a_yield": "a thread's TPIDRURW is kept where the iPhone's kernel cleared it",
}


@tier("mac")
def check_the_processor_answers_as_the_iphone_did() -> None:
    """Every function tools/devprobe asked an iPhone 5 about answers as the iPhone did, by the interpreter and by the JIT.

    The devprobe's CPU cases -- cases/cpu_integer.m, cpu_vfp.m, cpu_memory.m
    and example_generated.m: the integer instructions on 320 inputs, MRS and
    MSR, the reads of the pc and the changes of instruction set, scalar VFP
    and NEON on pools of edge operands under FPSCR's modes, the bits of FPSCR
    a write keeps, the unpredictable write-backs and the exclusive monitor --
    are written again in tools/devprobe/cpu_replay.py: the same functions,
    assembled from the same tables, called on the same frames, each line made
    as the app makes it -- and of cases/cpu_traps.m the CP15 reads and writes,
    VMRS of the registers user code may not read, and TPIDRURW read, written
    and read back. `m32run --guest-frames` runs each function, by the
    interpreter, and in build/m32run-jit by the JIT, three ways: lowered where
    the engine arrives in it; from an image the launcher's converter made of a
    binary that holds the functions as the app's executable does, walked from
    its function starts; and from that image in slices of one step, the host
    raising every cumulative flag between two, as the bridge's own code may
    at the end of each slice of a callback. The app's run went through the
    second and the third, and the first had shown neither what the walk made
    of a change of instruction set by a write to pc nor the flags a slice's
    end left in FPSR. Each line is held to the iPhone's
    (tests/data/devprobe_cpu_iphone5.jsonl: an iPhone 5 on iOS 9.0.2, each
    long line's text left as its FNV, and from the build of traps Thumb's
    write-backs, which ARM's run beside, and those of cpu_traps.m, a death
    where a signal was raised), and the lines that are not the iPhone's on
    purpose are listed with why (`_DEVICE_LINES_LEFT`).
    """
    print("\nthe processor answers as the iPhone did")
    sys.path.insert(0, str(ROOT / "tools/devprobe"))
    import cpu_replay  # noqa: PLC0415

    check("build/m32run-jit is there and no older than what it is built from", m32run_jit_is_stale(), "")
    binary = M32RUN_JIT if M32RUN_JIT.exists() else M32RUN
    device = cpu_replay.device_lines(ROOT / "tests/data/devprobe_cpu_iphone5.jsonl")
    with tempfile.TemporaryDirectory() as tmp:
        engines = cpu_replay.replay(binary, Path(tmp))
    check("both engines ran every function each of the three ways", sorted(engines),
          sorted(engine + way for engine in ("interpreter", "jit") for way, _image, _slices in cpu_replay.WAYS))
    check("every line left on purpose is a line the iPhone wrote", sorted(set(_DEVICE_LINES_LEFT) - set(device)), [])
    check("every line the iPhone wrote is made", sorted(set(device) - set(engines.get("interpreter", {}))), [])
    for engine, mine in engines.items():
        wrong = sorted(n for n in device
                       if cpu_replay.differs(mine.get(n, {"died": True}), device[n]) and n not in _DEVICE_LINES_LEFT)
        check(f"{engine}: the {len(device)} lines are the iPhone's but for those left on purpose",
              wrong[:20], [])
        check(f"...and each line left on purpose differs still, {engine}",
              sorted(n for n in _DEVICE_LINES_LEFT
                     if n in device and not cpu_replay.differs(mine.get(n, {"died": True}), device[n])),
              [])


@tier("local")
def check_an_instruction_the_processor_refuses_goes_to_the_guests_handler() -> None:
    """An undefined instruction is the guest's SIGILL, and a breakpoint its SIGTRAP, where it has a handler.

    A library that asks the processor what it has installs a SIGILL handler,
    sigsetjmp()s, runs an instruction that may not be there, and comes back by
    siglongjmp from the handler where it is not. The interpreter stopped the
    session at every instruction it did not run, so such a library ended the
    app on an iPhone 5's answer of "not here". Now each stop an iPhone 5 has
    a signal for is that signal, handed to the guest's handler for it where it
    installed one (ObjCBridge::guestSignalOf, ios32_interpreter's
    `signal::raised`): SIGILL at UDF, at CP15 and at a floating-point register
    user code may not read, at what ARMv8 added (AESE) and at what no decoder
    names; SIGTRAP at BKPT and at the UDF a compiler makes of
    __builtin_trap. The siginfo is the device's -- si_code 2 for SIGILL and 0
    for SIGTRAP, si_addr the instruction -- and so is the context: the pc on
    the instruction and the set in the CPSR. A handler that returns resumes
    from its context, registers and pc. With no handler, and at an instruction
    the A6 runs and the interpreter does not (WFI), the session stops as it
    did.

    `m32run IMAGE --sigill` runs each instruction behind sigsetjmp with a
    handler that siglongjmp()s back with 0x5a, and again with one that sets r0
    to 0x77 in the context and moves its pc past the instruction; by the
    interpreter, and by m32run-jit with IOS32_ENGINE=jit.
    """
    print("\nan instruction the processor refuses goes to the guest's handler")

    def run(binary, *mode, engine=None):
        env = {k: v for k, v in os.environ.items() if k != "IOS32_ENGINE"}
        if engine:
            env["IOS32_ENGINE"] = engine
        r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--classes", "0", "--sigill", *mode], capture_output=True,
                           text=True, env=env, timeout=600)
        return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.sub(r"\033\[[0-9;]*m", "", r.stderr)

    cases = [("arm udf #0", 4, 2, "ARM"), ("arm trap (udf #0xfdee)", 5, 0, "ARM"), ("arm bkpt #0", 5, 0, "ARM"),
             ("arm mrc p15, 0, r0, c0, c0, 0 (MIDR)", 4, 2, "ARM"),
             ("arm mrrc p15, 1, r0, r1, c14 (CNTVCT)", 4, 2, "ARM"), ("arm vmrs r0, mvfr0", 4, 2, "ARM"),
             ("arm aese.8 q0, q0", 4, 2, "ARM"), ("thumb udf #0", 4, 2, "Thumb"),
             ("thumb udf.w #0", 4, 2, "Thumb"), ("thumb mrc p15, 0, r0, c0, c0, 0 (MIDR)", 4, 2, "Thumb"),
             ("thumb trap (udf #0xfe)", 5, 0, "Thumb")]

    def said(out: str, name: str, way: str):
        m = re.search(r"(?m)^  " + re.escape(f"{name}, {way}: ") + r"(.*)$", out)
        return m.group(1) if m else None

    def want(value: str, signo: int, code: int, state: str) -> str:
        return (f"returns {value}; the handler ran 1 time, told signal {signo} code {code}, si_addr the "
                f"instruction, the pc on the instruction, {state}")

    rc, out, _ = run(M32RUN)
    check("m32run --sigill runs to the end", rc, 0)
    check("each instruction behind sigsetjmp goes to the guest's handler, which is told the signal an iPhone 5 "
          "raises -- SIGILL with ILL_ILLTRP, SIGTRAP at BKPT and at a compiler's trap -- with si_addr and the pc "
          "on the instruction and the set in the CPSR, and comes back by siglongjmp",
          [said(out, name, "sigsetjmp and siglongjmp") for name, _, _, _ in cases],
          [want("0x5a", signo, code, state) for _, signo, code, state in cases])
    check("...and a handler that moves the pc past the instruction and returns is resumed from its context",
          [said(out, name, "a handler that moves the pc and returns") for name, _, _, _ in cases],
          [want("0x77", signo, code, state) for _, signo, code, state in cases])
    check("...every one of them delivered", re.findall(r"(?m)^  signals delivered: (\d+)$", out), [str(2 * len(cases))])
    rc, jit_out, jit_err = run(M32RUN_JIT, engine="jit")
    blocks = re.search(r"the session's JIT compiled (\d+) blocks", jit_err)

    def probe_lines(text: str) -> list[str]:
        at = text.find("== an instruction the processor refuses, handed to the guest's handler ==")
        return [line for line in text[at:].splitlines() if line.startswith("  ")] if at >= 0 else []
    check("m32run-jit with the session's JIT prints the interpreter's lines, with blocks compiled",
          (rc, len(probe_lines(out)) > 20, probe_lines(jit_out) == probe_lines(out),
           blocks is not None and int(blocks[1]) > 0), (0, True, True, True))

    for binary, engine in ((M32RUN, None), (M32RUN_JIT, "jit")):
        rc, out, _ = run(binary, "unhandled", engine=engine)
        stopped = said(out, "arm udf #0", "a handler that moves the pc and returns") or ""
        check(f"{binary.name}: with no handler installed UDF stops the call as it did, and nothing is delivered",
              (rc, stopped.startswith("stopped, 0 signals delivered: undefined instruction at ")), (0, True))
        rc, out, _ = run(binary, "unsupported", engine=engine)
        stopped = said(out, "arm wfi", "a handler that moves the pc and returns") or ""
        check(f"{binary.name}: an instruction the A6 runs and the interpreter does not is the interpreter's own "
              f"stop, with the handler installed, and no signal",
              (rc, stopped.startswith("stopped, 0 signals delivered: unsupported IR op at ")), (0, True))

    turn = read_source("core/src/bridge/objc_bridge.mm")
    signal = (ROOT / "rust/crates/ios32-interpreter/src/signal.rs").read_text()
    check("the bridge asks the interpreter's crate which signal a stop is, of the record and the instruction's "
          "word, and both loops that run guest code deliver it",
          ("int ObjCBridge::guestSignalOf(Interpreter& interpreter, StopReason stop)" in turn,
           turn.count("deliverGuestSignal(nested, guestSignalOf(nested, r))")
           + turn.count("deliverGuestSignal(*t->interpreter, signum)"),
           "pub fn raised(op: Option<Op>, named: u32, word: u32, thumb: bool, size: u8) -> u32 {" in signal),
          (True, 2, True))

"""FPSCR's mode: what a guest's floating point answers under it, and where it is the host's FPCR's.

An armv7 iPhone starts every thread with FPSCR 0x03000000 -- flush to zero, the default NaN, to
nearest -- and NEON's float arithmetic runs under that whatever FPSCR says. While guest code runs
here the host's FPCR carries the guest's rounding mode, FZ, DN and AHP, and wherever control leaves
the guest for the host's code it is the host's own again (core/include/ios32/fp_mode.h,
rust/crates/ios32-interpreter/src/fp_mode.rs). What the device answered is in
tools/devprobe/cases/floating_point.m's lines, the iPhone 5's of which are written down below.
"""

from __future__ import annotations

import os
import re
import subprocess

from tests.harness import M32RUN, M32RUN_JIT, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402

_FLAG_BITS = {"IOC": 0x01, "DZC": 0x02, "OFC": 0x04, "UFC": 0x08, "IXC": 0x10, "IDC": 0x80}

# What an iPhone 5 on iOS 9.0.2 answered (tools/devprobe/cases/floating_point.m), the scalar
# cases: the case, its group here, the operands as the group's listing names them, and what the
# device left -- the destination's bits, or a compare's NZCV -- with the flags it raised.
_DEVICE_SCALAR = [
    # FZ and DN set, to nearest: "launch" and "FZ1DN1" on the device.
    ("fp.vadd.f32:denormal,+0", "VADD.f32 under FZ1DN1 RN", "n=10 m=0", 0x00000000, ["IDC"]),
    ("fp.vadd.f32:denormal,denormal", "VADD.f32 under FZ1DN1 RN", "n=400000 m=400000", 0x00000000, ["IDC"]),
    ("fp.vmul.f32:denormal,1", "VMUL.f32 under FZ1DN1 RN", "n=10 m=3f800000", 0x00000000, ["IDC"]),
    ("fp.vmul.f32:2^-64,2^-64", "VMUL.f32 under FZ1DN1 RN", "n=1f800000 m=1f800000", 0x00000000, ["UFC"]),
    ("fp.vmul.f32:2^-64+ulp,2^-64", "VMUL.f32 under FZ1DN1 RN", "n=1f800001 m=1f800000", 0x00000000, ["UFC"]),
    ("fp.vcmp.f32:denormal,+0", "VCMP.f32 under FZ1DN1 RN", "n=10 m=0", 0x6, ["IDC"]),
    ("fp.vcvt.f64.f32:denormal", "VCVT f32 to f64 under FZ1DN1 RN", "m=10", 0x0, ["IDC"]),
    ("fp.vcvt.f32.f64:2^-140", "VCVT f64 to f32 under FZ1DN1 RN", "m=3730000000000000", 0x00000000, ["UFC"]),
    ("fp.vadd.f64:denormal,+0", "VADD.f64 under FZ1DN1 RN", "n=10 m=0", 0x0, ["IDC"]),
    ("fp.vadd.f64:denormal,denormal", "VADD.f64 under FZ1DN1 RN", "n=8000000000000 m=8000000000000", 0x0, ["IDC"]),
    ("fp.vmul.f64:denormal,1", "VMUL.f64 under FZ1DN1 RN", "n=10 m=3ff0000000000000", 0x0, ["IDC"]),
    ("fp.vmul.f64:2^-512,2^-512", "VMUL.f64 under FZ1DN1 RN", "n=1ff0000000000000 m=1ff0000000000000", 0x0,
     ["UFC"]),
    ("fp.vmul.f64:2^-512+ulp,2^-512", "VMUL.f64 under FZ1DN1 RN", "n=1ff0000000000001 m=1ff0000000000000", 0x0,
     ["UFC"]),
    ("fp.vcmp.f64:denormal,+0", "VCMP.f64 under FZ1DN1 RN", "n=10 m=0", 0x6, ["IDC"]),
    ("fp.vcvt.f32.f64:denormal", "VCVT f64 to f32 under FZ1DN1 RN", "m=10", 0x00000000, ["IDC"]),
    ("fp.vadd.f32:qNaN,-qNaN", "VADD.f32 under FZ1DN1 RN", "n=7fc00001 m=ffc00002", 0x7FC00000, []),
    ("fp.vadd.f32:sNaN,1", "VADD.f32 under FZ1DN1 RN", "n=7f800001 m=3f800000", 0x7FC00000, ["IOC"]),
    ("fp.vadd.f32:qNaN,sNaN", "VADD.f32 under FZ1DN1 RN", "n=7fc00001 m=7f800002", 0x7FC00000, ["IOC"]),
    ("fp.vcvt.f64.f32:qNaN", "VCVT f32 to f64 under FZ1DN1 RN", "m=7fc00001", 0x7FF8000000000000, []),
    ("fp.vadd.f64:qNaN,-qNaN", "VADD.f64 under FZ1DN1 RN", "n=7ff8000000000001 m=fff8000000000002",
     0x7FF8000000000000, []),
    ("fp.vadd.f64:sNaN,1", "VADD.f64 under FZ1DN1 RN", "n=7ff0000000000001 m=3ff0000000000000",
     0x7FF8000000000000, ["IOC"]),
]
# The rounding modes, FZ and DN as the process has them: the four sums of fp.vadd.f32.x4 and the
# four conversions of fp.vcvtr.s32.f32 and fp.vcvt.s32.f32, a lane each.
_SUMS = [("n=3f800000 m=33800000", "n=bf800000 m=b3800000", "n=3f800000 m=33c00000", "n=bf800000 m=b3c00000"),
         {"RN": (0x3F800000, 0xBF800000, 0x3F800001, 0xBF800001), "RP": (0x3F800001, 0xBF800000, 0x3F800001, 0xBF800000),
          "RM": (0x3F800000, 0xBF800001, 0x3F800000, 0xBF800001), "RZ": (0x3F800000, 0xBF800000, 0x3F800000, 0xBF800000)}]
_CONVERSIONS = [("m=40200000", "m=c0200000", "m=3fc00000", "m=bf000000"),
                {"RN": (2, -2, 2, 0), "RP": (3, -2, 2, 0), "RM": (2, -3, 1, -1), "RZ": (2, -2, 1, 0)}]
# NEON's, a lane each: what the device answered under every mode it was asked under.
_DEVICE_VECTOR = [
    ("fp.vadd.f32.q:denormals", "VN_ADD.f32", [("10", "0", 0), ("80000010", "0", 0), ("3f800000", "1", 0x3F800000),
                                              ("400000", "400000", 0)]),
    ("fp.vmul.f32.q:denormals", "VN_MUL.f32", [("10", "3f800000", 0), ("1f800000", "1f800000", 0),
                                              ("1f800001", "1f800000", 0), ("400000", "40000000", 0)]),
    ("fp.vadd.f32.q:NaNs", "VN_ADD.f32", [("7fc00001", "ffc00002", 0x7FC00000), ("7fc00001", "3f800000", 0x7FC00000),
                                         ("3f800000", "ffc00002", 0x7FC00000), ("7f800001", "3f800000", 0x7FC00000)]),
    ("fp.vadd.f32.q:1+2^-24,-1-2^-24,1+3*2^-25,-1-3*2^-25", "VN_ADD.f32",
     [("3f800000", "33800000", 0x3F800000), ("bf800000", "b3800000", 0xBF800000), ("3f800000", "33c00000", 0x3F800001),
      ("bf800000", "b3c00000", 0xBF800001)]),
]
# FZ and DN each set or clear, and the four roundings: every value of FPSCR's mode.
_NEON_MODES = tuple(f"{((m & 1) << 24) | (((m >> 1) & 1) << 25) | ((m >> 2) << 22):08x}" for m in range(16))


def _flags(names) -> int:
    return sum(_FLAG_BITS[n] for n in names)


def _listing(binary, mode: str, group: str, env=None) -> dict:
    """`m32run --interpreter-diff MODE list GROUP`: what each case left, by what the case is called."""
    r = subprocess.run([str(binary), "--interpreter-diff", mode, "list", group], capture_output=True, text=True,
                       env=env)
    rows = {}
    for line in r.stdout.splitlines():
        if line.startswith(group + ": "):
            what, _, left = line[len(group) + 2:].partition(" -> ")
            rows[what] = left
    return rows


def _register(left: str, name: str):
    m = re.search(r"(?:^| )%s=([0-9a-f]+)" % name, left)
    return int(m.group(1), 16) if m else None


def _raised(left: str) -> int:
    m = re.search(r" flags=([0-9a-f]{2})", left)
    return int(m.group(1), 16) if m else -1


@tier("mac")
def check_the_scalar_floating_point_answers_under_fpscrs_mode_as_the_device_did() -> None:
    """VFP under FPSCR's flush to zero, default NaN and four rounding modes, held to an iPhone 5's answers.

    `m32run --interpreter-diff vfp` runs the arithmetic, the compares and the conversions again under
    each of the fifteen modes that are not the one every other group of it runs under (FZ and DN
    clear, to nearest), over operands that include what tools/devprobe/cases/floating_point.m
    asked of the device: the groups `... under FZ1DN1 RN` and the rest. Where the device was asked
    the same operation, the bits it left and the cumulative flags it raised are these groups'.
    """
    print("\nthe scalar floating point under FPSCR's mode, as the device answered")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    cache: dict = {}

    def rows(group):
        if group not in cache:
            cache[group] = _listing(M32RUN, "vfp", group)
        return cache[group]

    wrong = []
    for case, group, what, want, flags in _DEVICE_SCALAR:
        left = rows(group).get(what)
        if left is None:
            wrong.append((case, "no such case"))
            continue
        if group.startswith("VCMP"):
            got = _register(left, "fpscr")
            got = None if got is None else got >> 28
        elif ".f64" in group or "to f64" in group:
            got = _register(left, "d5")
            if got is None and want == 0:
                got = 0 if "nothing" in left else None
        else:
            d2 = _register(left, "d2")
            got = None if d2 is None else d2 >> 32
        if got != want or _raised(left) != _flags(flags):
            wrong.append((case, left))
    for mode, sums in _SUMS[1].items():
        group = f"VADD.f32 under FZ1DN1 {mode}"
        for what, want in zip(_SUMS[0], sums):
            left = rows(group).get(what, "")
            d2 = _register(left, "d2")
            if d2 is None or d2 >> 32 != want or _raised(left) != _flags(["IXC"]):
                wrong.append((group, what, left))
    for mode, values in _CONVERSIONS[1].items():
        for group, want in ((f"VCVT f32 to s32 by FPSCR under FZ1DN1 {mode}", values),
                            (f"VCVT f32 to s32 under FZ1DN1 {mode}", _CONVERSIONS[1]["RZ"])):
            for what, value in zip(_CONVERSIONS[0], want):
                left = rows(group).get(what, "")
                # The destination is s5, the high half of d2.
                d2 = _register(left, "d2")
                if d2 is None or d2 >> 32 != value & 0xFFFFFFFF or _raised(left) != _flags(["IXC"]):
                    wrong.append((group, what, left))
    check("every case the device was asked is the device's answer, its bits and the flags it raised", wrong, [])
    modes = sorted({l.rsplit(" ", 2)[0].split(" under ")[-1]
                    for l in (ROOT / "tests/vfp_oracle.txt").read_text().splitlines()
                    if l and not l.startswith("#") and " under FZ" in l})
    check("...and the arithmetic, the compares and the conversions are on record under the fifteen other modes",
          (len(modes), all(re.fullmatch(r"FZ[01]DN[01] R[NPMZ]", m) for m in modes), "FZ0DN0 RN" in modes),
          (15, True, False))


@tier("mac")
def check_neon_answers_under_the_standard_value_whatever_fpscr_says() -> None:
    """NEON's float arithmetic is ARMv7's standard value's -- flushed, the default NaN, to nearest -- under every FPSCR.

    `m32run --interpreter-diff neon` runs NEON's float forms from FPSCR 0x03000000, which is what
    an iPhone starts a thread with and what a block of the JIT's is entered under, and again under
    each of the sixteen values of FPSCR's mode over the lanes the device was asked about; each lane
    is what the device answered, and each of the sixteen is the same.
    """
    print("\nNEON under the standard value whatever FPSCR says")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    wrong = []
    lanes_of_mode = {}
    listed: dict = {}
    for fpscr in _NEON_MODES:
        for case, op, lanes in _DEVICE_VECTOR:
            group = f"{op} under FPSCR {fpscr}"
            if group not in listed:
                listed[group] = _listing(M32RUN, "neon", group)
            got = listed[group]
            for n, m, want in lanes:
                # A Q register's case whose lane 0 is the pair: lane 0 of what it left is the low half
                # of the first D register it changed.
                what = next((w for w in got if re.match(r"q\d+: n=q\d+:%s m=q\d+:%s$" % (n, m), w)), None)
                left = got.get(what, "") if what else ""
                lane0 = re.search(r"(?:^| )d(\d+)=([0-9a-f]{16})", left)
                value = int(lane0.group(2), 16) & 0xFFFFFFFF if lane0 else None
                lanes_of_mode.setdefault(fpscr, []).append(value)
                if value != want:
                    wrong.append((fpscr, case, n, m, left))
    check("every lane the device was asked is the device's answer under each of the sixteen modes", wrong, [])
    check("...and the sixteen answer alike", len({tuple(v) for v in lanes_of_mode.values()}), 1)


@tier("local")
def check_fpscrs_mode_is_the_hosts_fpcrs_between_the_guest_and_the_host() -> None:
    """While the guest runs the host's FPCR has its mode; wherever control leaves for the host's code, the host's own.

    `m32run IMAGE --fpcr-boundary` (core/host/m32run/probe_fpcrboundary.cpp) gives the main thread a
    host FPCR with FZ set, has a routine of the guest's set DN and toward zero with FZ clear, and
    leaves for the host every way there is -- an SVC the C++ answers inside the run, a trap the
    bridge answers, a callback on the same thread, a pthread, a block on a global queue's worker,
    bsearch calling the guest's comparator back from inside its trap, a fault's landing pad --
    asking on each side, does its arithmetic right after its VMSR, and reads the divide by nought
    its 1/0 raised by VMRS and by fetestexcept, after feclearexcept and after a second 1/0. Each of the mode's mistakes
    (`--fp-mutate`) shows there: a run that leaves the guest's mode in FPCR, a pad that does, an SVC
    answered under the guest's mode, a VMSR that leaves FPCR, NEON's arithmetic under the guest's
    mode, a block of the JIT's that does not ask the mode before NEON's arithmetic, a thread that
    starts at FPSCR 0, a callback inside a trap that does not start at its caller's FPSCR. The mode
    is put in FPCR by the first of a run's instructions that answers under it: a callback that is
    integers alone has the host's FPCR before it, at its trap and after it, and still has with a
    run made to leave the guest's mode in FPCR where it ends; a first float instruction that says
    the mode is in and leaves FPCR the host's fails it, and so, through the JIT, does a block of
    float arithmetic that does not ask whether the mode is in.
    """
    print("\nFPSCR's mode and the host's FPCR, where control crosses")
    if not M32RUN.exists() or not PRIMARY_IMAGE.exists():
        print("  \033[33mskip\033[0m no m32run or no image")
        return

    def boundary(binary, *extra, env=None):
        r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--classes", "0", *extra, "--fpcr-boundary"],
                           capture_output=True, text=True, env=env, timeout=120)
        total = re.search(r"^fpcr-boundary: (\d+) place", r.stdout, re.M)
        wrong = [l.split(":")[0].strip() for l in r.stdout.splitlines() if l.endswith("NOT as it should be")]
        return r.returncode, int(total.group(1)) if total else None, wrong

    binaries = [M32RUN] + ([M32RUN_JIT] if M32RUN_JIT.exists() else [])
    check("every place is as it should be, interpreted and through the JIT",
          [boundary(b) for b in binaries], [(0, 0, [])] * len(binaries))
    off = dict(os.environ, IOS32_FP_MODE="0")
    check("...and with IOS32_FP_MODE=0, where the guest's mode is no part of the host's FPCR", boundary(M32RUN, env=off),
          (0, 0, []))
    shows = {"exit": ["at each of its stops", "a trap the bridge answers", "when the routine has returned"],
             "pad": ["a fault's landing pad"], "start": ["a pthread", "...the guest"],
             "bracket": ["NEON in the guest"], "svc": ["an SVC the C++ answers"],
             "vmsr": ["VFP after the guest's VMSR"], "inherit": ["bsearch's comparator, called back inside the trap"],
             "live": ["...and back in the guest", "VFP in the guest"]}
    for kind, where in shows.items():
        rc, total, wrong = boundary(M32RUN, "--fp-mutate", kind)
        check(f"--fp-mutate {kind} fails it, where it is made", (rc, bool(total), all(w in wrong for w in where)),
              (1, True, True))
    # The mode goes into FPCR where a run first makes a float and not where it begins: a run that
    # leaves it there when it ends leaves nothing where it was integers alone.
    for binary in binaries:
        rc, total, wrong = boundary(binary, "--fp-mutate", "exit")
        check(f"...and a run that is integers alone writes FPCR at neither end ({binary.name})",
              (rc, "a callback that is integers alone" in wrong, "when the routine has returned" in wrong),
              (1, False, True))
    if M32RUN_JIT.exists():
        rc, total, wrong = boundary(M32RUN_JIT, "--fp-mutate", "question")
        check("--fp-mutate question fails it through the JIT", (rc, "NEON in the guest" in wrong), (1, True))
        for kind in ("live", "enter"):
            rc, total, wrong = boundary(M32RUN_JIT, "--fp-mutate", kind)
            check(f"--fp-mutate {kind} fails it through the JIT", (rc, "...and back in the guest" in wrong), (1, True))
    src = read_source("core/src/interpreter/run.cpp")
    check("a run's scope is made before the landing pad is armed and the pad puts the host's FPCR back first",
          ("FpGuestScope fp(*this);" in src, src.index("FpGuestScope fp(*this);") < src.index("_setjmp(g_fault_jmp)")),
          (True, True))


@tier("mac")
def check_the_oracles_under_fpscrs_mode_hold_and_hold_through_blocks() -> None:
    """tests/vfp_oracle.txt and tests/neon_oracle.txt are what the interpreter answers under FPSCR's mode, and the JIT's blocks too.

    The records were made by the Rust interpreter where FPSCR's mode moved them (their headers say
    which groups): run again, interpreted, every group is the record's; run with each record as a
    block of the emitter's (`m32run-jit --interpreter-diff --blocks`), every group is still the
    record's -- a block of scalar VFP runs under the guest's mode in FPCR, and of the groups under a
    mode that is not FZ and DN to nearest, a block with NEON's float arithmetic in it is not entered
    and its records are walked. Under the mode iOS starts a thread with, NEON's float forms run as
    blocks.
    """
    print("\nthe oracles under FPSCR's mode, interpreted and through blocks")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    said = {}
    for mode in ("vfp", "neon"):
        record = ROOT / f"tests/{mode}_oracle.txt"
        groups = [l.rsplit(" ", 2)[0] for l in record.read_text().splitlines() if l and not l.startswith("#")]
        r = subprocess.run([str(M32RUN), "--interpreter-diff", mode, str(record)], capture_output=True, text=True,
                           timeout=900)
        total = next((l for l in r.stdout.splitlines() if l.startswith(f"interpreter-diff {mode}:")), "")
        check(f"{mode}: interpreted, every group is the record's, and nothing is wrong by itself",
              (r.returncode, r.stdout.count(": the record's\n"), "all as the record holds" in total,
               " 0 wrong by themselves" in total), (0, len(groups), True, True))
        if not M32RUN_JIT.exists():
            continue
        r = subprocess.run([str(M32RUN_JIT), "--interpreter-diff", "--blocks", mode, str(record)],
                           capture_output=True, text=True, timeout=900)
        m = re.search(r"through blocks: (\d+) cases ran as a compiled block, (\d+) were walked because the block was "
                      r"not entered \(FPSCR's length or stride, or a mode NEON's float arithmetic is not run under\), "
                      r"(\d+) were the interpreter's", r.stdout)
        said[mode] = (r.returncode, r.stdout.count(": the record's\n") == len(groups) - 1,
                      m is not None and int(m[1]) > 0, m and int(m[2]))
    if said:
        check("...and through blocks, every group but the last line, which blocks do not make, is the record's",
              {mode: v[:3] for mode, v in said.items()}, {mode: (0, True, True) for mode in said})

    # The mode's two mistakes the records see: NEON's float arithmetic under the guest's mode moves
    # the groups of NEON under a mode that is not the standard one, interpreted; a block that asks
    # FPSCR's length and stride alone moves them through blocks, where it is entered under them.
    def moved(binary, *before):
        r = subprocess.run([str(binary), "--interpreter-diff", *before, "neon", str(ROOT / "tests/neon_oracle.txt")],
                           capture_output=True, text=True, timeout=900)
        wrong = [l.split(":")[0][5:] for l in r.stdout.splitlines() if l.endswith(": NOT THE RECORD'S ANSWER")]
        return r.returncode, bool(wrong), all(" under FPSCR " in g and not g.endswith("03000000") for g in wrong)

    check("--fp-mutate bracket moves groups of NEON under a mode that is not the standard one, and no other",
          moved(M32RUN, "--fp-mutate", "bracket"), (1, True, True))

    # The mode goes into FPCR where a record first answers under it, and each case here is stepped
    # with it still to be put in: a record that says it is in and leaves FPCR the host's answers
    # under the host's mode, and moves its groups under every mode but that one -- 625 of the
    # scalar oracle's, none of them under FZ and DN clear to nearest, and NEON's float forms under
    # the standard value, which is not the host's.
    def moved_live(mode):
        r = subprocess.run([str(M32RUN), "--interpreter-diff", "--fp-mutate", "live", mode,
                            str(ROOT / f"tests/{mode}_oracle.txt")], capture_output=True, text=True, timeout=900)
        wrong = [l.split(":")[0][len(mode) + 1:] for l in r.stdout.splitlines() if l.endswith(": NOT THE RECORD'S ANSWER")]
        return r.returncode, len(wrong) > 40, not any(g.endswith(" under FZ0DN0 RN") for g in wrong)

    check("--fp-mutate live, a first float record that leaves FPCR the host's, moves the groups of both oracles "
          "under every mode but the host's own",
          (moved_live("vfp"), moved_live("neon")), ((1, True, True), (1, True, True)))
    if M32RUN_JIT.exists():
        check("...and --fp-mutate question does the same through blocks, and not interpreted",
              (moved(M32RUN_JIT, "--blocks", "--fp-mutate", "question"), moved(M32RUN_JIT, "--fp-mutate", "question")[0]),
              ((1, True, True), 0))


# What an iPhone 5 on iOS 9.0.2 answered (tools/devprobe's libc_numbers.m and libc_math.m), written
# as `m32run --fpanswers` writes the same call made through the bridge: -[NSString floatValue],
# -doubleValue and CFStringGetDoubleValue under the FPSCR a thread starts with, and the libm the
# generated bridges call, which kept a denormal under FZ (libc.math.<fn>.launch, the inputs' [2] and
# [3] and the pairs' [16]).
_FRAMEWORK_FLOATS_DEVICE = {
    "numbers.NSString:1.5e-45":
        "floatValue 0x00000000 doubleValue 0x36a1208141e9900b CFStringGetDoubleValue 0x36a1208141e9900b",
    "numbers.NSString:1e-310":
        "floatValue 0x00000000 doubleValue 0x0000000000000000 CFStringGetDoubleValue 0x0000000000000000",
    "math.asinh.launch": "0x0000000000000001 0x000fffffffffffff",
    "math.atanh.launch": "0x0000000000000001 0x000fffffffffffff",
    "math.expm1.launch": "0x0000000000000001 0x000fffffffffffff",
    "math.expm1f.launch": "0x00000001 0x007fffff",
    "math.log1pf.launch": "0x00000001 0x007fffff",
    "math.sinhf.launch": "0x00000001 0x007fffff",
    "math.nextafter.launch": "0x0000000000000002",
    "math.remainder.launch": "0x0000000000000001",
}

# And where the device was not asked, the rule the bridge keeps (frameworkAnswer, fp_mode.h): under
# FZ a denormal a framework answers is the zero of its sign, with UFC raised; with FZ clear it is
# kept, as the host made it. A float, a double, a CGFloat, and a CGPoint's fields by each path a
# send goes: -pointValue the plain struct path and -transformPoint: libffi's, both NSInvocation's
# under IOS32_NOPLAINSTRUCT; cblas_sdot, CGColorGetAlpha and CGPointApplyAffineTransform the
# generated bridges'. A colour's alpha is handed back as it was stored, which the device's
# CoreGraphics would have kept: the rule cannot tell, and says so.
_FRAMEWORK_FLOATS_RULE = {
    "numbers.NSString:1.5e-45.FZ0DN0":
        "floatValue 0x00000001 doubleValue 0x36a1208141e9900b CFStringGetDoubleValue 0x36a1208141e9900b",
    "numbers.NSString:1e-310.FZ0DN0":
        "floatValue 0x00000000 doubleValue 0x000012688b70e62b CFStringGetDoubleValue 0x000012688b70e62b",
    "numbers.NSString:-1e-310":
        "floatValue 0x80000000 doubleValue 0x8000000000000000 CFStringGetDoubleValue 0x8000000000000000",
    "numbers.NSString:-1e-310.FZ0DN0":
        "floatValue 0x80000000 doubleValue 0x800012688b70e62b CFStringGetDoubleValue 0x800012688b70e62b",
    "NSNumber:5e-324.doubleValue": "0x0000000000000000 UFC",
    "NSNumber:5e-324.doubleValue.FZ0DN0": "0x0000000000000001 no UFC",
    "NSValue.pointValue:1e-40,1": "0xa5a5a5a5 0x00000000 0x3f800000 0xa5a5a5a5",
    "NSValue.pointValue:1e-40,1.FZ0DN0": "0xa5a5a5a5 0x000116c2 0x3f800000 0xa5a5a5a5",
    "NSAffineTransform.transformPoint:1e-20,1e-20": "0xa5a5a5a5 0x00000000 0x00000000 0xa5a5a5a5",
    "NSAffineTransform.transformPoint:1e-20,1e-20.FZ0DN0": "0xa5a5a5a5 0x000116c2 0x000116c2 0xa5a5a5a5",
    "cblas_sdot:1e-20,1e-20": "0x00000000",
    "cblas_sdot:1e-20,1e-20.FZ0DN0": "0x000116c2",
    "CGColorGetAlpha:1e-40": "0x00000000",
    "CGColorGetAlpha:1e-40.FZ0DN0": "0x000116c2",
    "CGPointApplyAffineTransform:1e-20,1e-20,scale1e-20": "0xa5a5a5a5 0x00000000 0x00000000 0xa5a5a5a5",
}


@tier("local")
def check_framework_floats_answer_as_ios_9_left_them() -> None:
    """A denormal a framework answers a guest with is nought under FZ, as the device's frameworks left it.

    The frameworks' armv7 code ran under the caller's FPSCR on the device, and under FZ VFP made the
    zero of its sign of a denormal result: -[NSString floatValue] of "1.5e-45" was 0, and -doubleValue
    and CFStringGetDoubleValue of "1e-310" were. Here they run under the host's FPCR, so the bridge
    flushes the float, double and CGFloat it hands back, and the floats of a struct it answers by
    value, where the caller's FPSCR has FZ -- on every path a send goes (libffi's, the plain
    struct's, NSInvocation's) and in the generated bridges -- and raises UFC as VFP's flush does. But
    not libm's, whose answers the device kept: asinh, atanh, expm1, expm1f, log1pf and sinhf answered
    a denormal with itself under FZ, and nextafter and remainder made one.
    `m32run --fpanswers` (core/host/m32run/probe_fpanswers.cpp) makes the calls, once as sends go and
    once with every send NSInvocation's.
    """
    print("\nframeworks' floats under the caller's FZ, as iOS 9 left them")
    if not M32RUN.exists() or not PRIMARY_IMAGE.exists():
        print("  \033[33mskip\033[0m no m32run or no image")
        return

    def answers(env=None):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--fpanswers"],
                           capture_output=True, text=True, env=env, timeout=300)
        if r.returncode != 0:
            return {"m32run --fpanswers": r.stderr.strip()[-400:]}
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(ln[2:].split("\t", 1) for ln in out.splitlines() if ln.startswith("  ") and "\t" in ln)

    def wrong(got, want):
        return {k: got.get(k) for k in want if got.get(k) != want[k]}

    for how, env in (("as sends go", None), ("with every send NSInvocation's",
                                               dict(os.environ, IOS32_NOPLAINSTRUCT="1"))):
        got = answers(env)
        check(f"what the device answered ({how})", wrong(got, _FRAMEWORK_FLOATS_DEVICE), {})
        check(f"...and the rule where it was not asked ({how})", wrong(got, _FRAMEWORK_FLOATS_RULE), {})

"""The suite: every check of tests/checks, module by module in the order MODULES names them, and each module's in
the order it defines them.

A check is a function of one of those modules whose name begins `check_` and
which says, by one @tier(...) of tests/harness.py, what it needs to run.
The mark registers it, so nothing else lists it: a check written is a check
run. `python3 tests/run_tests.py` runs them all. `--only anywhere`, `--only
mac` or `--only anywhere,mac` runs the checks of those tiers alone -- what
each needs is in tests/harness.py, at TIERS -- says how many of each other
tier it did not run, and fails a check that reaches past its own tier where
it reaches. `--jobs N` runs N checks at a time and prints what each says whole
and in the same order; those of tooling and of the local tier still run one
at a time, after the rest. See docs/architecture.md, "The suite and where it runs".
"""

from __future__ import annotations

import concurrent.futures
import importlib
import multiprocessing
import os
import sys
import tempfile
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from tests import harness  # noqa: E402
from tests.harness import GEN_OBJECT, M32RUN, PRIMARY, PRIMARY_IMAGE, _failures  # noqa: E402
from tools import fixtures  # noqa: E402

# The modules of tests/checks, in the order their checks run; within one, its
# checks run in the order it defines them. tooling is last: two of its checks
# run `make` -- jit-check, and rust-check, which asks cargo for the Rust
# libraries every time -- and make builds again whatever of m32run, m32run-jit
# and the libraries is older than what it is made from, so a check after them
# could run something other than what the checks before them ran.
MODULES = (
    "lowering", "image", "interpreter", "probes_libc", "objc_guest", "probes_bridge", "objc_dispatch",
    "objc_trampolines", "libc", "devprobe_memory", "objc_msgsend", "guest_widths", "number_widths", "objc_objects",
    "runtime", "objc_threads", "objc_classes", "coregraphics", "objc_standins", "audio", "graphics", "launcher",
    "turns", "licenses", "local_network", "system_prompts", "privacy_standins", "glkit", "foundation_text", "blank_screens",
    "guest_paths", "guest_window", "standalone", "from_outside", "addon", "jit", "fp_mode", "libxml2",
    "third_party", "tooling",
)

_modules = [importlib.import_module(f"tests.checks.{name}") for name in MODULES]


def collected() -> list:
    """Every check the suite runs, in the order it runs them."""
    return [run for module in _modules for run in harness.checks_of(module)]


def _run(run) -> None:
    """Run one check. One that raises has failed, and the others are still run."""
    try:
        run()
    except Exception:
        harness.check(f"{run.__name__} runs to its end", traceback.format_exc(), None)


def _run_aside(at: int) -> tuple[bytes, int, list[str], dict[str, set[str]]]:
    """Run a check in a process of its own, by its place among the collected:
    what it and the programs it ran printed, how many checks it made, the names
    of those that failed, and what it passed over."""
    made, failed = harness._checks, len(_failures)
    for names in harness._passed_over.values():
        names.clear()
    with tempfile.TemporaryFile() as said:
        sys.stdout.flush()
        sys.stderr.flush()
        ends = os.dup(1), os.dup(2)
        os.dup2(said.fileno(), 1)
        os.dup2(said.fileno(), 2)
        try:
            _run(collected()[at])
        finally:
            sys.stdout.flush()
            sys.stderr.flush()
            for fd, end in enumerate(ends, 1):
                os.dup2(end, fd)
                os.close(end)
        said.seek(0)
        return said.read(), harness._checks - made, _failures[failed:], harness._passed_over


def _run_beside(places: list[int], jobs: int) -> None:
    """Run the checks at these places, `jobs` at a time, and count and print them in order."""
    # Forked, so that each has what choose() set and what the modules read.
    with concurrent.futures.ProcessPoolExecutor(jobs, multiprocessing.get_context("fork")) as pool:
        for said, made, failed, passed_over in pool.map(_run_aside, places):
            sys.stdout.flush()
            sys.stdout.buffer.write(said)
            harness._checks += made
            _failures.extend(failed)
            for where, names in passed_over.items():
                harness._passed_over[where] |= names


def main(argv: list[str] | None = None) -> int:
    import argparse  # noqa: PLC0415
    parser = argparse.ArgumentParser(description="The suite: every check, or the checks of the tiers --only names "
                                     "(tests/harness.py, TIERS).")
    parser.add_argument("--only", metavar="TIERS",
                        help="run the checks of these tiers alone: anywhere, mac or local, separated by commas")
    parser.add_argument("--jobs", metavar="N", type=int, default=1, help="run N checks at a time (1)")
    args = parser.parse_args(argv)
    only = args.only
    if args.jobs < 1:
        parser.error("--jobs takes a number from 1 on")
    if only is not None:
        harness.choose([t.strip() for t in only.split(",") if t.strip()])

    # GEN_OBJECT is m32run's own, and it is named because one check reads it
    # rather than the binary: the harness links the hand-written bridges
    # beside the generated ones, and a strong reference from those is a
    # different fact about a symbol the two of them share. A run of the
    # anywhere tier alone needs none of the four. PRIMARY and its image are
    # the primary part's (tools/fixtures.py): the app the private overlay's
    # fixtures.toml names for it, and the image `make image` builds of it.
    needed = ((M32RUN, GEN_OBJECT) if harness.chosen("mac") or harness.chosen("local") else ()) \
        + ((PRIMARY, PRIMARY_IMAGE) if harness.chosen("local") else ())
    for p in needed:
        if not p.exists():
            raise SystemExit(f"missing {p} -- run `make image && make` first (the app is the one "
                             f"{fixtures.config_path()} names for the part primary), or name with --only the "
                             "tiers this machine has")

    # A check of tooling may build again what another is running, and one of
    # local measures this Mac: those have nothing beside them.
    checks = collected()
    beside = [at for at, run in enumerate(checks) if args.jobs > 1 and run.tier != "local"
              and run.__module__ != _modules[-1].__name__]
    if beside:
        _run_beside(beside, args.jobs)
    for at in sorted(set(range(len(checks))) - set(beside)):
        _run(checks[at])

    if only is not None:
        print()
        for where, count in harness.passed_over().items():
            print(f"not run: {count} check functions of {where}")
    print(f"\n{harness._checks - len(_failures)}/{harness._checks} checks passed")
    if _failures:
        print("\033[31mfailed:\033[0m " + ", ".join(_failures))
        return 1
    print("\033[32mall good\033[0m")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

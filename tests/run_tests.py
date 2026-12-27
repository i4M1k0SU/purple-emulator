"""The suite: every check of tests/checks, module by module in the order MODULES names them, and each module's in
the order it defines them.

A check is a function of one of those modules whose name begins `check_` and
which says, by one @tier(...) of tests/harness.py, what it needs to run.
The mark registers it, so nothing else lists it: a check written is a check
run. `python3 tests/run_tests.py` runs them all. `--only anywhere`, `--only
mac` or `--only anywhere,mac` runs the checks of those tiers alone -- what
each needs is in tests/harness.py, at TIERS -- says how many of each other
tier it did not run, and fails a check that reaches past its own tier where
it reaches. See docs/architecture.md, "The suite and where it runs".
"""

from __future__ import annotations

import importlib
import sys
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
    "licenses", "local_network", "system_prompts", "privacy_standins", "glkit", "foundation_text", "blank_screens",
    "guest_paths", "guest_window", "standalone", "from_outside", "addon", "jit", "fp_mode", "libxml2",
    "third_party", "tooling",
)

_modules = [importlib.import_module(f"tests.checks.{name}") for name in MODULES]


def collected() -> list:
    """Every check the suite runs, in the order it runs them."""
    return [run for module in _modules for run in harness.checks_of(module)]


def main(argv: list[str] | None = None) -> int:
    import argparse  # noqa: PLC0415
    parser = argparse.ArgumentParser(description="The suite: every check, or the checks of the tiers --only names "
                                     "(tests/harness.py, TIERS).")
    parser.add_argument("--only", metavar="TIERS",
                        help="run the checks of these tiers alone: anywhere, mac or local, separated by commas")
    only = parser.parse_args(argv).only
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

    for run in collected():
        run()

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

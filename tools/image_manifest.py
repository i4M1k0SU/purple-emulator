"""Fingerprints of the built guest images.

The payloads under apps/ are excluded from version control, so a change to the
lowering that moves an image the test suite does not exercise directly leaves
no trace anywhere. These hashes are that trace -- and they are the oracle for
any second implementation of the lowering, which is byte identity with what
the Python produces today. An oracle that exists on one machine only is not an
oracle.

They are fingerprints of apps a person has, so they are kept with what says
which apps those are: in the private overlay (tools/fixtures.py), as
tests/image_manifest.txt under it.
"""

from __future__ import annotations

import hashlib
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from tools import fixtures  # noqa: E402

OUT = fixtures.private_root() / "tests/image_manifest.txt"

HEADER = """\
# sha256  bytes  path
#
# Regenerate with: make image-manifest
# Checked by tests/run_tests.py, which skips any image that is not built.
"""


def rebuildable(image: Path) -> bool:
    """Whether anything in this tree can produce this image again.

    build/apps/<name>.app is built from apps/<name>.app. A directory left over
    from a bundle that is no longer here, or from the layout before it (named
    by the bundle's identifier), is one nothing can rebuild, and recording its
    hash makes the suite compare a fixture nothing can refresh against a fresh
    build, which disagrees the first time anything about the image format
    changes.

    Adding one header word is what showed it: every image moved by a word, the
    debris could not follow, and the failure read as "the two implementations
    disagree" when it meant "this one has no source any more". The files are
    left on disk -- deleting an image that could not be rebuilt has already
    cost an afternoon -- but they are not fixtures.
    """
    return (ROOT / "apps" / image.parent.name).is_dir()


def main() -> int:
    paths = sorted(p for p in ROOT.glob("build/apps/*/guest.i32") if rebuildable(p))
    paths += [fixtures.image("primary")]
    lines = []
    for p in paths:
        if not p.exists():
            continue
        digest = hashlib.sha256(p.read_bytes()).hexdigest()
        lines.append(f"{digest}  {p.stat().st_size}  {p.relative_to(ROOT).as_posix()}")
    if not lines:
        print("no images built; nothing to record")
        return 1
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(HEADER + "\n".join(lines) + "\n")
    print(f"wrote {OUT} ({len(lines)} images)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

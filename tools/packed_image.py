"""The form a device keeps a converted image in, for the tools here.

They read the image itself, which is what `make apps` builds and what a run on
the Mac opens; a launcher keeps it compressed. The two differ by their first
eight bytes. See docs/image-format.md, "The packed form". What packs one and
expands it is the emulator's own code, through `build/m32run`.
"""

from __future__ import annotations

import subprocess
import tempfile
from pathlib import Path

M32RUN = Path(__file__).resolve().parents[1] / "build/m32run"

MAGIC = b"IOS32PAK"
# Where the copy of the image's own header is in a packed file.
IMAGE_HEADER_AT = 32


def is_packed(path: Path) -> bool:
    with open(path, "rb") as fh:
        return fh.read(len(MAGIC)) == MAGIC


def pack(image: Path, dest: Path, m32run: Path = M32RUN) -> None:
    subprocess.run([str(m32run), "--image-pack", str(image), str(dest)], check=True)


def whole(path: Path, m32run: Path = M32RUN) -> bytes:
    """The image a file holds, in either form."""
    if not is_packed(path):
        return path.read_bytes()
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "whole.i32"
        subprocess.run([str(m32run), "--image-unpack", str(path), str(out)], check=True)
        return out.read_bytes()

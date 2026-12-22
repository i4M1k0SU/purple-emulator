"""A source file read as the one text it compiles as.

A file too long to work in is cut into parts. `core/src/bridge/libc_bridge.mm`
keeps its place in the build and its parts go to the directory beside it that
has its name, `core/src/bridge/libc_bridge/`; where a part was, the file has

    #include "libc_bridge/streams.mm"

on a line of its own. A part is a run of the file's lines exactly as they
stood, under one line that says what it is a part of:

    // Part of core/src/bridge/libc_bridge.mm: ...

It is not compiled on its own and may begin and end in the middle of a
function. The compiler sees what it saw before the cut, and so does anything
that reads the source as text -- the checks that find a function by its first
line and read to its last, the tools that collect the symbols a bridge
answers -- as long as it asks here for the file instead of opening it.

    read_unit(path)   the file with every part put back where it was
    parts(path)       the parts, in the order the file includes them
    units(root, glob) the files a pattern finds, parts left out: what to read
                      with read_unit to see every line once
"""

from __future__ import annotations

import functools
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# The line every part starts with. It is the part's and not the file's, so it
# is taken off again when the part is put back.
PART_HEAD = re.compile(r"\A// Part of [^\n]*\n")


def _include(stem: str) -> re.Pattern:
    return re.compile(r'^[ \t]*#include "(' + re.escape(stem) + r'/[^"\n]+)"[ \t]*\n', re.M)


def _resolve(path) -> Path:
    path = Path(path)
    return path if path.is_absolute() else ROOT / path


@functools.lru_cache(maxsize=None)
def _read(path: Path) -> str:
    text = path.read_text()
    if not (path.parent / path.stem).is_dir():
        return text

    def put_back(m: re.Match) -> str:
        return PART_HEAD.sub("", (path.parent / m[1]).read_text(), count=1)

    return _include(path.stem).sub(put_back, text)


def read_unit(path) -> str:
    """The text of `path` (absolute, or relative to the repository) with its
    parts in place. A file that has no parts is read as it is."""
    return _read(_resolve(path))


def parts(path) -> list[Path]:
    """The parts of `path`, in the order it includes them."""
    path = _resolve(path)
    if not (path.parent / path.stem).is_dir():
        return []
    return [path.parent / m[1] for m in _include(path.stem).finditer(path.read_text())]


def is_part(path) -> bool:
    """Whether `path` is a part of some file, going by where it is."""
    path = _resolve(path)
    return any(owner.is_file() for owner in path.parent.parent.glob(path.parent.name + ".*"))


def units(root, pattern: str) -> list[Path]:
    """The files under `root` that `pattern` finds and that are not parts."""
    return sorted(p for p in Path(root).glob(pattern) if p.is_file() and not is_part(p))


if __name__ == "__main__":
    import sys

    sys.stdout.write(read_unit(sys.argv[1]))

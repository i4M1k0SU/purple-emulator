"""What the corpus tools never open, as the private overlay's compat.toml says it.

A corpus can hold archives that must not be opened at all: a directory of
ones known to be bad, and titles that are not to be read, by their key in a
survey and by their bundle identifier. Which they are is a person's corpus,
not the tree's, so nothing in the tree names one; the private overlay says
it, in compat.toml:

    # private/compat.toml
    [denied]
    under = ["/path/to/invalid/"]        # directories whose archives are not opened
    keys = ["a-key-in-the-survey"]        # titles, by their key in a survey
    identifiers = ["com.example.title"]   # and by their bundle identifier

The overlay is the directory the environment's IOS32_PRIVATE names, or else
private/ at the top of the tree when it is there, as tools/fixtures.py finds
it. With no overlay nothing is denied but the directories a tool is given
with --denied-under. An overlay that is there is read, and one that cannot be
-- compat.toml absent, not TOML, with no [denied] table, a name in it that is
not one of the three, a value that is not a list of strings, or no tomllib to
read it with -- stops the tool that asked: a table that was not read must not
read as an empty one, which would open what it is there to keep shut. To deny
nothing, an overlay says so: a [denied] table with nothing in it.

The tools under tools/compat import the standard library alone and are run
with -I, which leaves this directory off sys.path, so each loads this file by
its path; tools/frozen.py imports it.
"""

from __future__ import annotations

import os
from collections.abc import Iterable, Mapping
from pathlib import Path
from typing import NamedTuple

ROOT = Path(__file__).resolve().parent.parent.parent

FILE_NAME = "compat.toml"
TABLE = "denied"
NAMES = ("under", "keys", "identifiers")


class Unreadable(ValueError):
    """An overlay whose compat.toml cannot be read as a table of what is denied."""


class Denied(NamedTuple):
    under: tuple[str, ...] = ()
    keys: frozenset[str] = frozenset()
    identifiers: frozenset[str] = frozenset()


def directory(path: str) -> str:
    """A directory as the tools compare paths with it: as written, ending in one slash, so that it is the
    directory and what is under it, and not another whose name it begins."""
    return path if path.endswith("/") else path + "/"


def overlay(tree: Path = ROOT, environ: Mapping[str, str] = os.environ) -> Path | None:
    """The private overlay: the directory IOS32_PRIVATE names, there or not, else the tree's private/ when it
    is a directory; None when there is neither."""
    named = environ.get("IOS32_PRIVATE")
    if named:
        return Path(named).expanduser()
    mine = tree / "private"
    return mine if mine.is_dir() else None


def load(root: Path | None = None) -> Denied:
    """What the overlay `root` (the one overlay() finds when None) denies: nothing when there is no overlay.
    An overlay whose compat.toml cannot be read as the table is refused with Unreadable, naming the file."""
    if root is None:
        root = overlay()
        if root is None:
            return Denied()
    path = root / FILE_NAME
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        raise Unreadable(f"{path} is not there: the overlay {root} has to say what the corpus tools do not "
                         f"open, with a [{TABLE}] table, an empty one to deny nothing") from None
    except (OSError, UnicodeDecodeError) as e:
        raise Unreadable(f"{path}: {e}") from None
    try:
        import tomllib  # noqa: PLC0415
    except ModuleNotFoundError:
        raise Unreadable(f"{path}: this Python has no tomllib to read it with (3.11 and later have)") from None
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise Unreadable(f"{path}: {e}") from None
    table = data.get(TABLE)
    if not isinstance(table, dict):
        raise Unreadable(f"{path}: no [{TABLE}] table, which says what the corpus tools do not open "
                         "(an empty one denies nothing)")
    stray = sorted(set(table) - set(NAMES))
    if stray:
        raise Unreadable(f"{path}: [{TABLE}] has {', '.join(stray)}, which is none of {', '.join(NAMES)}")
    lists = {}
    for name in NAMES:
        value = table.get(name, [])
        if not isinstance(value, list) or not all(isinstance(v, str) and v for v in value):
            raise Unreadable(f"{path}: [{TABLE}] {name} is not a list of strings that are not empty")
        lists[name] = value
    return Denied(tuple(directory(d) for d in lists["under"]), frozenset(lists["keys"]),
                  frozenset(lists["identifiers"]))


def table(root: Path | None = None) -> tuple[tuple[str, ...], frozenset[str], frozenset[str]]:
    """The directories, the keys and the bundle identifiers the overlay denies, for a tool's DENIED_UNDER,
    DENIED_KEYS and DENIED_IDENTIFIERS; an overlay that cannot be read stops the tool with what is wrong."""
    try:
        found = load(root)
    except Unreadable as e:
        raise SystemExit(f"not opening anything: {e}") from None
    return found.under, found.keys, found.identifiers


def directories(paths: Iterable[str]) -> tuple[str, ...]:
    """The directories --denied-under names, as the tools compare paths with them."""
    return tuple(directory(p) for p in paths)

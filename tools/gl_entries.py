#!/usr/bin/env python3
"""Where GlesBridge::call's switch enters for each GL name, worked out from the chain.

GlesBridge::call answers a GL entry point by a chain of arms, each an `if`
whose condition is the names it answers and nothing else, in the five files
core/src/bridge/gles_bridge/call_*.mm. The chain is inside `switch (entry)`
and every arm has a `case` of its own, numbered from 1 in the order the
compiler reads them; the arms fall through into each other, so entering at an
arm's case is the chain from that arm on. A name enters at the case of the
first arm that names it: every arm before that one names other names only, and
its condition is false for this one, so skipping it changes nothing.

The names the prelude answers -- the EXT and APPLE spellings (kSameAs), ES
1.1's fixed-point forms (kFixedForms) and the fixed-point pointer and getter
forms after them -- enter at kEntryPrelude, the one value besides 0 that runs
the prelude's tables. 0, which is any name not in the table, is the prelude and
the whole chain: exactly what every name did before there was a table.

    tools/gl_entries.py            says whether the source and the table agree
    tools/gl_entries.py --write    numbers the arms' cases again from 1 and
                                   writes the table (core/src/bridge/
                                   gles_bridge/entry_table.mm) from them

The suite holds the two to each other by a reading of its own
(tests/checks/graphics.py, check_a_gl_name_enters_at_its_arm).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UNIT = ROOT / "core/src/bridge/gles_bridge.mm"
TABLE = ROOT / "core/src/bridge/gles_bridge/entry_table.mm"
SWITCH = "    switch (entry) {\n"
LABEL = re.compile(r"^    (?:case \d+|default):\n\Z")
ARM = re.compile(r"^    if \(")
NAME = re.compile(r'sym(?:\.str\(\))? == "([^"]+)"')
PRELUDE = "kPre"
ROWS_BEGIN = "constexpr GlEntry kGlEntry[] = {\n"
ROWS_END = "};\n"


def chain_files() -> list[Path]:
    """The parts GlesBridge::call is made of, in the order it includes them."""
    text = UNIT.read_text()
    body = text[text.index("bool GlesBridge::call(const std::string& sym_name, CpuState&"):]
    return [UNIT.parent / m for m in re.findall(r'^#include "(gles_bridge/call_[^"]+\.mm)"$', body, re.M)]


def condition(text: str, at: int) -> str:
    """What is between the parenthesis at `at` and the one that closes it."""
    depth, j, quoted = 0, at, False
    while j < len(text):
        c = text[j]
        if quoted:
            if c == "\\":
                j += 2
                continue
            quoted = c != '"'
        elif c == '"':
            quoted = True
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return text[at + 1:j]
        j += 1
    raise SystemExit(f"an unclosed condition at {at}")


def read() -> tuple[list[tuple[Path, int, str]], set[str], list[list[str]]]:
    """The arms after the switch, each as (file, line, condition); the names the
    prelude answers; and every file's lines."""
    arms: list[tuple[Path, int, str]] = []
    prelude: set[str] = set()
    lines_of: list[list[str]] = []
    inside = False
    for path in chain_files():
        text = path.read_text()
        lines = text.splitlines(keepends=True)
        lines_of.append(lines)
        # The prelude: every name it compares against, and its two tables by
        # their rows' first names.
        before = "" if inside else text[:text.index(SWITCH)] if SWITCH in text else text
        prelude.update(NAME.findall(before))
        for table in ("kSameAs[] = {", "kFixedForms[] = {"):
            if table in before:
                rows = before[before.index(table):]
                rows = rows[:rows.index("};")]
                prelude.update(re.findall(r'^\s*\{"(_[^"]+)", "', rows, re.M))
        offset = 0
        for n, line in enumerate(lines):
            if line == SWITCH:
                inside = True
            elif inside and ARM.match(line):
                arms.append((path, n, condition(text, offset + line.index("("))))
            offset += len(line)
    return arms, prelude, lines_of


def entries() -> dict[str, int | str]:
    arms, prelude, _ = read()
    got: dict[str, int | str] = {}
    for k, (_, _, cond) in enumerate(arms, 1):
        for name in NAME.findall(cond):
            got.setdefault(name, k)
    for name in prelude:
        got[name] = PRELUDE
    return got


def table_rows() -> dict[str, int | str]:
    text = TABLE.read_text()
    rows = text[text.index(ROWS_BEGIN) + len(ROWS_BEGIN):]
    rows = rows[:rows.index(ROWS_END)]
    return {n: (int(v) if v.isdigit() else v) for n, v in re.findall(r'\{"([^"]+)", (\w+)\},', rows)}


def write() -> None:
    arms, _, lines_of = read()
    # The labels again, one to an arm, right above its `if`, and the first
    # arm's with `default:` beside it: 0, kEntryPrelude and anything else the
    # table does not name is the whole chain.
    k = 0
    inside = False
    for path, lines in zip(chain_files(), lines_of):
        out: list[str] = []
        for line in lines:
            if line == SWITCH:
                inside = True
            elif inside and LABEL.match(line):
                continue
            elif inside and ARM.match(line):
                k += 1
                if k == 1:
                    out.append("    default:\n")
                out.append(f"    case {k}:\n")
            out.append(line)
        path.write_text("".join(out))
    assert k == len(arms), (k, len(arms))
    got = entries()
    text = TABLE.read_text()
    head = text[:text.index(ROWS_BEGIN) + len(ROWS_BEGIN)]
    tail = text[text.index(ROWS_END, len(head)):]
    rows = "".join(f'    {{"{n}", {got[n]}}},\n' for n in sorted(got, key=str.encode))
    TABLE.write_text(head + rows + tail)
    print(f"gl_entries: {k} arms, {len(got)} names written to {TABLE.relative_to(ROOT)}")


def main() -> int:
    if sys.argv[1:] == ["--write"]:
        write()
        return 0
    if sys.argv[1:]:
        print(__doc__)
        return 2
    want, have = entries(), table_rows()
    wrong = sorted(n for n in set(want) | set(have) if want.get(n) != have.get(n))
    for n in wrong[:20]:
        print(f"  {n}: the chain says {want.get(n)}, the table {have.get(n)}")
    print(f"gl_entries: {len(want)} names, {len(wrong)} the table has otherwise")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())

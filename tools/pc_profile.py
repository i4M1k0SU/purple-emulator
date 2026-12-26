#!/usr/bin/env python3
"""Read IOS32_PC_PROFILE snapshots and say where a run's instructions went.

The interpreter can count executions per IR record for a few pence -- recordAt
has already computed the index, so the probe is one increment -- and
IOS32_PC_PROFILE=path writes the counts out every quarter of a billion
instructions as `path.0`, `path.1`, ... Cumulative, so two of them subtract:
what is wanted is almost never the launch but a window of steady-state play,
read clear of it.

What this does with them is the part that was being retyped by hand every
time: turn record indices back into guest addresses through the image's own pc
map, attribute each to the function it falls in, and print the shares. The
symbol table comes from the app's binary, which for an app that was not
stripped is exact and for one that was is nothing -- and a profile with no
names is still worth printing by address, so it is.

    tools/pc_profile.py guest.i32 prof.1 prof.2 --binary Foo.app/Foo

A guest that feels heavy is not always at the interpreter's limit: in a game
that plays its sound through CRI's ADX middleware, most of every instruction
the guest runs can be that middleware decoding and mixing in software, and the
game's own code a quarter of it. That is a different problem from a slow interpreter
and has a different answer -- see ios32/standins.h, which exists for exactly this
shape.
"""

from __future__ import annotations

import argparse
import bisect
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from tools import packed_image  # noqa: E402


def snapshot(path: Path) -> dict[int, int]:
    """One snapshot, as record index -> cumulative count."""
    counts: dict[int, int] = {}
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        index, count = line.split()
        counts[int(index)] = int(count)
    return counts


def index_to_address(image: bytes) -> dict[int, int]:
    """The image's pc map, inverted.

    The map is addressed by halfword from a base and holds a record index, so
    walking it in order gives the first address that reaches each record --
    which is the record's own address, because a record is only ever entered at
    its first halfword.
    """
    _n_code, _off_code, base, n_pcmap, off_pcmap = struct.unpack_from(
        "<5I", image, 8 + 17 * 4
    )
    out: dict[int, int] = {}
    for slot, index in enumerate(struct.unpack_from(f"<{n_pcmap}I", image, off_pcmap)):
        if index != 0xFFFFFFFF and index not in out:
            out[index] = base + slot * 2
    return out


def symbols(binary: Path, arch: str) -> list[tuple[int, str]]:
    """Text symbols from the app's own table, sorted by address.

    Empty when the binary is stripped, which is not an error: an address is
    still an answer, and one that can be looked up in a disassembly.
    """
    try:
        out = subprocess.run(
            ["nm", "-arch", arch, str(binary)],
            capture_output=True, text=True, check=False,
        ).stdout
    except OSError:
        return []
    syms = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[1] in ("t", "T"):
            syms.append((int(parts[0], 16) & ~1, parts[2]))
    syms.sort()
    return syms


def function_starts(image: bytes) -> list[int]:
    """Function boundaries out of the image's own LC_FUNCTION_STARTS copy.

    Stripping removes names, not boundaries: the load command survives it and
    the converter copies it in, so a stripped app still knows where each of its
    functions begins.
    """
    n_func, off_func = struct.unpack_from("<2I", image, 8 + 11 * 4)
    if not n_func:
        return []
    return sorted(
        addr & ~1
        for addr in struct.unpack_from(f"<{n_func}I", image, off_func)
    )


def attribution(image: bytes, named: list[tuple[int, str]]) -> list[tuple[int, str]]:
    """Where each function begins, and what to call it.

    The two questions have different sources and it took getting both of them
    wrong to see that. Boundaries come from the image's own function starts,
    which survive stripping. Names come from the symbol table, which does not.
    Asking one source for both is how a profile lies:

      * `nm` alone. A stripped binary keeps a handful of symbols -- imports,
        stubs, the header -- and every address then resolves to whichever
        unrelated one precedes it, and a boot reads as a tenth of its time
        inside a string copy constructor. Worse and more obvious: where one
        symbol survives, the whole profile reads `100.00%
        __mh_execute_header`, which is true and says nothing.
      * Function starts alone. Fine for an app that kept no names, and a waste
        of the ones that did.

    So: the boundaries decide which function an address is in, and a symbol
    whose address *is* one of those boundaries lends it its name. A symbol that
    matches no boundary is not a function here and names nothing -- which is
    exactly the class `nm` was getting wrong.
    """
    starts = function_starts(image)
    if not starts:
        return named
    by_address = {a: n for a, n in named}
    return [(a, by_address.get(a) or f"fn_{a:06x}") for a in starts]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="pc_profile", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("image", type=Path, help="the guest.i32 the run used")
    ap.add_argument("first", type=Path, help="the earlier snapshot")
    ap.add_argument("second", type=Path, nargs="?",
                    help="the later one; without it the first is read whole")
    ap.add_argument("--binary", type=Path, help="the app's Mach-O, for names")
    ap.add_argument("--arch", default="armv7")
    ap.add_argument("--top", type=int, default=25)
    ap.add_argument("--at", default="",
                    help="comma-separated guest addresses, or lo:hi ranges: "
                         "print how many times each ran, in address order, "
                         "instead of the shares")
    args = ap.parse_args(argv)

    later = snapshot(args.second) if args.second else snapshot(args.first)
    earlier = snapshot(args.first) if args.second else {}
    delta = {i: c - earlier.get(i, 0) for i, c in later.items()
             if c - earlier.get(i, 0) > 0}
    total = sum(delta.values())
    if not total:
        print("nothing ran between those two snapshots")
        return 1

    image = packed_image.whole(args.image)
    addresses = index_to_address(image)

    # --at: the count at named addresses rather than the shares.
    #
    # A profile is usually read for what is heavy, but the same counts answer a
    # different and often better question: which way did this function go? Each
    # arm of a branch is its own records, so a failure path that ran once has a
    # one against it and the arm that did not run is absent -- which identifies
    # the branch a guest took with no logging in it at all, in code nobody can
    # rebuild. An SDK linked into a guest is the case: half a dozen addresses,
    # each the first instruction of one failure message's block, and the run
    # says which.
    if args.at:
        by_address = {a: i for i, a in addresses.items()}
        ordered = sorted(by_address)
        for text in args.at.split(","):
            text = text.strip()
            if ":" in text:
                # A range prints every record in it that ran, in address order,
                # which is the path the guest took through that function.
                lo, hi = (int(p, 0) for p in text.split(":", 1))
                lo_i = bisect.bisect_left(ordered, lo)
                hi_i = bisect.bisect_left(ordered, hi)
                shown = 0
                for address in ordered[lo_i:hi_i]:
                    count = delta.get(by_address[address], 0)
                    if not count:
                        continue
                    print(f"{address:#010x}  {count:,}")
                    shown += 1
                print(f"-- {lo:#x}..{hi:#x}: {shown} of "
                      f"{hi_i - lo_i} records ran")
                continue
            want = int(text, 0)
            index = by_address.get(want)
            if index is None:
                # The nearest record at or below it, which is the one an
                # address inside an instruction belongs to.
                near = bisect.bisect_right(ordered, want) - 1
                if near < 0:
                    print(f"{want:#010x}  no record")
                    continue
                address = ordered[near]
                print(f"{want:#010x}  not a record boundary; "
                      f"{address:#010x} ran {delta.get(by_address[address], 0):,}")
                continue
            print(f"{want:#010x}  {delta.get(index, 0):,}")
        return 0
    # Boundaries from the image, names from the binary where the two agree.
    # See attribution: asking either one for both is how this tool used to lie.
    syms = attribution(image, symbols(args.binary, args.arch) if args.binary else [])
    starts = [a for a, _ in syms]

    per_function: dict[str, int] = {}
    unmapped = 0
    for index, count in delta.items():
        address = addresses.get(index)
        if address is None:
            unmapped += count
            continue
        if syms:
            i = bisect.bisect_right(starts, address) - 1
            name = syms[i][1] if i >= 0 else f"{address:#x}"
        else:
            name = f"{address & ~0xFFF:#x}+"
        per_function[name] = per_function.get(name, 0) + count

    print(f"{total:,} instructions in the window, {len(delta):,} records")
    if unmapped:
        print(f"  ({unmapped:,} in records the pc map does not name)")
    for name, count in sorted(per_function.items(), key=lambda kv: -kv[1])[:args.top]:
        print(f"{100.0 * count / total:6.2f}%  {count:>14,}  {name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

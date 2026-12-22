"""A line an archive: what a corpus driver records of a pass, and holds a later pass to.

The drivers beside this file put every archive of a corpus through a part of
the core. While a part exists twice they compare the two; `--record FILE`
writes down instead what the one that runs answered, a line an archive, and
`--hold FILE` holds a later pass to those lines. See tools/frozen.py and
docs/architecture.md, "Frozen answers", for the records the suite keeps; a
corpus's file is not in the repository (build/compat/frozen/).

A line is `PREFIX/SHA256 COUNT DIGEST...`: the SHA-256 of the archive's bytes
and nothing else that names it, how many things were answered, and one or two
64-bit digests in hexadecimal, of what was asked where the driver makes that
itself and of what was answered. Lines that begin with # are the reader's.

The drivers run with -I and load this by its path. It imports nothing but the
standard library and reads nothing but the files it is given.
"""

from __future__ import annotations

import hashlib

FNV_SEED = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3
MASK = (1 << 64) - 1


def fnv(data: bytes, h: int = FNV_SEED) -> int:
    for b in data:
        h = ((h ^ b) * FNV_PRIME) & MASK
    return h


def sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while block := f.read(1 << 20):
            h.update(block)
    return h.hexdigest()


def collapsed(lines: list[str]) -> tuple[int, str]:
    """Many lines of a record as one line's count and digest: how many, and a digest of their text."""
    return len(lines), f"{fnv(''.join(l + chr(10) for l in lines).encode()):016x}"


class Frozen:
    """What `--record FILE` and `--hold FILE` do with a pass's lines."""

    def __init__(self, prefix: str, record: str | None, hold: str | None, said: str) -> None:
        self.prefix, self.record, self.held_to, self.said = prefix, record, hold, said
        self.lines: dict[str, str] = {}

    @property
    def wanted(self) -> bool:
        return bool(self.record or self.held_to)

    def add(self, digest: str, count: int, *digests: str) -> None:
        self.lines[digest] = " ".join([f"{self.prefix}/{digest}", str(count), *digests])

    def finish(self) -> int:
        """Writes the record, or holds to one and says each line that differs. How many differed."""
        if self.record:
            with open(self.record, "w") as f:
                f.write(f"# {self.said}\n# A line an archive: {self.prefix}/SHA-256 of the archive, how many "
                        "were answered, and digests of what was asked and answered.\n")
                for digest in sorted(self.lines):
                    f.write(self.lines[digest] + "\n")
            print(f"recorded {len(self.lines)} lines in {self.record}")
        if not self.held_to:
            return 0
        kept: dict[str, str] = {}
        with open(self.held_to) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and line.startswith(self.prefix + "/"):
                    kept[line.split()[0][len(self.prefix) + 1:]] = line
        wrong = 0
        for digest in sorted(self.lines):
            if digest in kept and kept[digest] != self.lines[digest]:
                wrong += 1
                print(f"NOT THE RECORD'S {self.lines[digest]} (the record has {kept[digest]})", flush=True)
        new = len(set(self.lines) - set(kept))
        print(f"held to {self.held_to}: {len(set(self.lines) & set(kept))} archives, {wrong} not as the record "
              f"has them, {new} the record has no line for, {len(set(kept) - set(self.lines))} of the "
              "record's not read in this pass")
        return wrong

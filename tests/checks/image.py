"""The converter: Mach-O reading, the code map, lowering, the image file, and unpacking an .ipa."""

from __future__ import annotations

from pathlib import Path
import collections
import contextlib
import hashlib
import io
import json
import os
import plistlib
import re
import stat
import struct
import subprocess
import sys
import tempfile
import warnings
import zipfile

from tests.harness import (ARMV6_SYMTAB_APP, CATEGORIES_APP, CATEGORIES_IMAGE, DISPATCH_APP, DISPATCH_IMAGE, GEN_OBJECT, M32RUN,
                           PRIMARY, PRIMARY_IMAGE, ROOT, _s3e_code_macho, _s3e_code_macho_with, check, damaged_ipa, field,
                           fixture, fixture_image, frozen_record_holds, read_source, staged_image)
from tests.harness import fixture_values, tier  # noqa: E402
from tools import fixtures
from tools.m32 import MachO
from tools.m32 import constants as C


@tier("local")
def check_universal() -> None:
    """A universal container must read as the slice Purple Emulator should have taken.

    Wrapped here rather than found on disk, because what is being pinned is
    the offsets: every file offset in a slice is measured from the slice's own
    start, so a container that puts the wanted image somewhere other than zero
    is what separates a correct reader from one that only ever worked on thin
    files. The armv6 entry comes first and carries the same image under a
    patched subtype, so neither "take the first" nor "take the last" passes by
    accident, and reading the wrong one is visible in the header it reports.
    """
    print("\nuniversal binaries")
    thin = PRIMARY.read_bytes()
    thin_mo = MachO(thin, str(PRIMARY))
    other = bytearray(thin)
    struct.pack_into("<I", other, 8, C.CPU_SUBTYPE_ARM_V6)

    def container(*slices: tuple[int, bytes]) -> bytes:
        head = struct.pack(">2I", C.FAT_MAGIC, len(slices))
        body = b""
        offset = 0x4000  # far enough out that a slice-relative offset is wrong
        for sub, payload in slices:
            head += struct.pack(">2i3I", C.CPU_TYPE_ARM, sub,
                                offset + len(body), len(payload), 14)
            body += payload
        return head.ljust(offset, b"\0") + body

    fat = MachO(container((C.CPU_SUBTYPE_ARM_V6, bytes(other)),
                          (C.CPU_SUBTYPE_ARM_V7, thin)), "<fat>")
    check("both slices are inventoried", fat.fat_archs, ["armv6", "armv7"])
    check("armv7 is preferred over armv6", fat.arch, "armv7")
    check("the slice is read whole", fat.data == thin, True)
    check("load commands still resolve after the shift", fat.entry, thin_mo.entry)
    check("function starts still resolve after the shift",
          len(fat.function_starts), len(thin_mo.function_starts))
    check("a section reads back the bytes the thin file has there",
          fat.read(thin_mo.entry & ~1, 16), thin_mo.read(thin_mo.entry & ~1, 16))

    # An app old enough to ship armv6 alone must still load; the preference is
    # an ordering, not a requirement.
    lone = MachO(container((C.CPU_SUBTYPE_ARM_V6, bytes(other))), "<fat>")
    check("an armv6-only container still loads", lone.arch, "armv6")

    # armv7s is the third subtype and the one nothing staged here has, so it is
    # the one nothing here would notice losing. Both directions matter: an app
    # built in 2012 for an iPhone 5 may carry armv7 and armv7s, where the
    # armv7s slice is the one to take -- it is the one that phone ran -- or
    # armv7s alone, where refusing it would refuse the app. The subtype in the
    # slice's own header is patched to match the fat entry, because `arch`
    # reports what the slice says about itself and reading the wrong one has
    # to be visible. Every order of the three is
    # check_the_slices_are_taken_armv7s_then_armv7_then_armv6's.
    v7s = bytearray(thin)
    struct.pack_into("<I", v7s, 8, C.CPU_SUBTYPE_ARM_V7S)

    pair = MachO(container((C.CPU_SUBTYPE_ARM_V7, thin),
                           (C.CPU_SUBTYPE_ARM_V7S, bytes(v7s))), "<fat>")
    check("both dialects are inventoried", pair.fat_archs, ["armv7", "armv7s"])
    check("armv7s is preferred over armv7", pair.arch, "armv7s")
    check("...and it is the armv7s slice that is read", pair.data == bytes(v7s), True)

    v7s_only = MachO(container((C.CPU_SUBTYPE_ARM_V6, bytes(other)),
                               (C.CPU_SUBTYPE_ARM_V7S, bytes(v7s))), "<fat>")
    check("armv7s is taken when there is no armv7", v7s_only.arch, "armv7s")
    check("...and it is read whole", v7s_only.data == bytes(v7s), True)
    check("...with its load commands still resolving",
          v7s_only.entry, thin_mo.entry)

    # The commonest shape of all: one architecture, no fat header. `ARCHS =
    # armv7s` with no armv7 beside it produces exactly this file.
    check("a thin armv7s binary loads", MachO(bytes(v7s), "<thin>").arch, "armv7s")


@tier("mac")
def check_the_slices_are_taken_armv7s_then_armv7_then_armv6() -> None:
    """A universal binary is read from its armv7s slice, else its armv7 one, else its armv6 one, in whatever order it lists them.

    The slices of one app are the same program compiled for each processor its
    developer named. armv7s is the slice an iPhone 5 chose, and what the
    compiler was allowed in it beyond armv7 -- the hardware divide and VFPv4's
    fused multiply-add -- is lowered as the rest is (tests/checks/lowering.py pins
    both), so it is taken first; armv7 next; armv6, whose floating point
    predates VFPv3, last. It was armv7 first, with armv7s after it.

    Both readers are held to it, over every order of every set of the three
    slices: the Python one, which is the oracle and the census's, and the Rust
    one an image is built by, through m32run. Each slice is the same small
    binary with its own subtype and its own address for __TEXT, so a reader
    that named the right slice and read another one's bytes is seen. And the
    order is said once in each place that ranks the slices -- the two readers
    and the census, which asks nm for the slice the emulator would load.
    """
    print("\nthe slices are taken armv7s, then armv7, then armv6")
    import itertools  # noqa: PLC0415

    def thin(sub: int) -> bytes:
        seg = struct.pack("<2I16s4I2i2I", C.LC_SEGMENT, 56, b"__TEXT", sub << 12, 0x1000, 0, 0, 5, 5, 0, 0)
        return struct.pack("<7I", C.MH_MAGIC, C.CPU_TYPE_ARM, sub, 2, 1, len(seg), 0) + seg

    named = {"armv6": C.CPU_SUBTYPE_ARM_V6, "armv7": C.CPU_SUBTYPE_ARM_V7, "armv7s": C.CPU_SUBTYPE_ARM_V7S}
    cases: dict[str, tuple[bytes, str]] = {}
    for n in (1, 2, 3):
        for names in itertools.permutations(named, n):
            want = next(w for w in ("armv7s", "armv7", "armv6") if w in names)
            cases[", ".join(names)] = (_fat(*((named[a], thin(named[a])) for a in names)), want)
    read = {}
    for key, (blob, want) in cases.items():
        mo = MachO(blob, "<fat>")
        read[key] = (mo.arch, mo.segments[0].vmaddr, mo.data == thin(named[want]))
    check("the Python reader takes armv7s, else armv7, else armv6, and reads that slice's own bytes, in all "
          f"{len(cases)} containers",
          [k for k, (blob, want) in cases.items() if read[k] != (want, named[want] << 12, True)], [])
    check("...as it reads the two an app of 2012 carries, either way round",
          (read["armv7, armv7s"][0], read["armv7s, armv7"][0], read["armv6, armv7"][0], read["armv6, armv7s"][0]),
          ("armv7s", "armv7s", "armv7", "armv7s"))

    from tools import census  # noqa: PLC0415
    from tools.m32 import macho as pymacho  # noqa: PLC0415
    lib = read_source("rust/crates/ios32-macho/src/lib.rs")
    check("the order is the Rust reader's, the Python reader's and the census's, said once in each",
          ("const SLICE_ORDER: [u32; 3] = [CPU_SUBTYPE_ARM_V7S, CPU_SUBTYPE_ARM_V7, CPU_SUBTYPE_ARM_V6];" in lib,
           lib.count("SLICE_ORDER"),
           pymacho._SLICE_ORDER == (C.CPU_SUBTYPE_ARM_V7S, C.CPU_SUBTYPE_ARM_V7, C.CPU_SUBTYPE_ARM_V6),
           census.SLICES,
           "armv7s\n// before armv7 before armv6," in read_source("core/include/ios32/rust/macho.h")),
          (True, 3, True, ["armv7s", "armv7", "armv6"], True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run, so not the Rust reader's own answers")
        return
    from tools import frozen  # noqa: PLC0415
    record = frozen.PARTS["macho"].path
    rust = {}
    with tempfile.TemporaryDirectory() as tmp:
        for i, (key, (blob, _)) in enumerate(cases.items()):
            path = Path(tmp) / f"fat-{i}.bin"
            path.write_bytes(blob)
            r = subprocess.run([str(M32RUN), "--macho-frozen", str(path), str(record)],
                               capture_output=True, text=True, timeout=60)
            m = re.search(r"(?m)^macho-frozen: 1 readings: (\S+) ", r.stdout)
            rust[key] = m[1] if m else (r.stdout + r.stderr)[-200:]
    check("...and the Rust reader, in m32run, takes the same slice in every one of them",
          [k for k, (_, want) in cases.items() if rust[k] != want], [])


# The images' fingerprints are of apps a person has, and are kept in the private overlay with what says which
# apps those are (tools/fixtures.py).
MANIFEST = fixtures.private_root() / "tests/image_manifest.txt"


@tier("local")
def check_image_manifest() -> None:
    """Every built image is still the one the manifest recorded.

    The guest payloads are excluded from version control, so nothing else in
    this suite would notice a change to tools/ that altered the lowering for an
    app it does not exercise directly -- and the images are what both engines
    read. Skipped rather than failed when a payload is absent: a checkout with
    no apps staged is a normal state, and a test that cannot run is not a test
    that failed.
    """
    if not MANIFEST.exists():
        return
    listed = 0
    for line in MANIFEST.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        # Split twice and no further: a bundle's name may have a space in it,
        # and a path with a space in it is still one field.
        want, size, rel = line.split(None, 2)
        path = ROOT / rel
        if not path.exists():
            continue
        listed += 1
        got = hashlib.sha256(path.read_bytes()).hexdigest()
        # The size first, because it is the half of a mismatch that says which
        # way the lowering moved rather than only that it did.
        check(f"{rel} is {size} bytes", str(path.stat().st_size), size)
        check(f"{rel} hashes as recorded", got, want)
    if listed == 0:
        print("  \033[33mskip\033[0m no built images to check against the manifest")


# The four staged apps paired with the image tools/m32 built for each, by the
# part each plays. The C++ builder is checked against these rather than against
# a fresh Python run: they are the exact artifacts the manifest above
# fingerprints, and rebuilding the dispatch app's would add a minute of
# disassembly to every run of this suite.
BUILT_IMAGES = [
    ("primary", PRIMARY, PRIMARY_IMAGE),
    ("categories", CATEGORIES_APP, CATEGORIES_IMAGE),
    ("armv6_symtab", ARMV6_SYMTAB_APP, staged_image(ARMV6_SYMTAB_APP)),
    ("dispatch", DISPATCH_APP, DISPATCH_IMAGE),
]


def _patched_cryptid(data: bytes, value: int) -> bytes:
    out = bytearray(data)
    pos = 28
    for _ in range(struct.unpack_from("<I", out, 16)[0]):
        cmd, size = struct.unpack_from("<2I", out, pos)
        if cmd == C.LC_ENCRYPTION_INFO:
            struct.pack_into("<I", out, pos + 16, value)
            return bytes(out)
        pos += size
    raise SystemExit("no LC_ENCRYPTION_INFO to patch")


@tier("anywhere")
def check_a_swept_it_block_stops_at_a_prologue() -> None:
    """An `it` read out of a constant pool never covers the next function.

    A stripped image with no function starts is mostly the sweep's. A pool word
    that decodes as `ite gt` makes a block of what follows it, and where that
    is the next function's `push {r7, lr}` it comes out `pushle`: entered with
    GT, the push is skipped and its `pop {r7, pc}` returns into a loop that has
    already finished. No compiler puts a prologue in an IT block, so both
    builders stop a swept block before a `push` that saves lr.
    """
    print("\na swept IT block stops at a prologue")
    py = read_source("tools/m32/disassembler.py")
    check("the Python's sweep cuts a block before a push of lr",
          ("if _pushes_lr(block[i], self.dis.cs.arm):" in py,
           "def _pushes_lr(instruction, arm) -> bool:" in py),
          (True, True))
    rust = read_source("rust/crates/ios32-lower/src/map/sweep.rs")
    rsweep = rust[rust.index("    pub fn sweep_unreached(&mut self) {"):rust.index("    fn walk_from_the_sweep(")]
    check("...and the Rust's does the same, before it counts what is left of the block",
          (".find_map(|(at, instruction)| pushes_lr(&instruction).then_some(at))" in rsweep,
           rsweep.index("pushes_lr(&instruction)") < rsweep.index("if n > 1 {"),
           "    instruction.id == InstructionId::PUSH && saves_lr(instruction)\n" in rust), (True, True, True))


@tier("anywhere")
def check_a_swept_it_is_never_a_constant() -> None:
    """A word a load reads as a constant is never swept as an `it`.

    A pool word that reads as `ite le` gives a condition to what sits behind
    the pool. Where that is the head of a loop the loop branches back to with
    LT, lowered as `movgt` it never runs, the counter never reaches its bound,
    and the loop fills the guest heap. The function's own `ldr.w` names the
    word, before the pool.
    """
    print("\na swept IT is never a constant")
    py = read_source("tools/m32/disassembler.py")
    pys = py[py.index("    def sweep_unreached(self) -> None:"):]
    pys = pys[:pys.index("    def _arm_entries_from_sweep(self)")]
    check("the Python's sweep refuses an `it` in a word a load names",
          ("(not self._a_load_names(word) or self._code_runs_into(word, swept=True)):" in pys,
           "swept_literals.update(w for w in literal_targets(self.dis.cs, instruction, fn.thumb)" in pys),
          (True, True))
    rust = read_source("rust/crates/ios32-lower/src/map/sweep.rs")
    check("...and the Rust's does the same, through the walk's literal words",
          ("                    && (!self.a_load_names(word) || self.code_runs_into(word, true))\n" in rust,
           "for named in self.literal_words(&instruction, f.set) {" in rust,
           "if (f.addr..f.end).contains(&named) {\n                            self.swept_literal.set(named);" in rust,
           "        for word in self.literal_words(instruction, set) {" in read_source("rust/crates/ios32-lower/src/map/walk.rs")),
          (True, True, True, True))


@tier("local")
def check_build_image() -> None:
    """The C++ image builder against the Python that is its oracle.

    The builder has to run on a phone, where the Python cannot, so the two are
    separate implementations of one container format -- and the only evidence
    that a port of the binds, the function inventory, the payload placement,
    the code map and the lowering is right is that its output is the same
    bytes. Anything looser passes while a bind sits four bytes off, or while
    one instruction in three million lowers to the wrong opcode.
    """
    print("\non-device image build")
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)

        def build(src: Path, name: str):
            r = subprocess.run(
                [str(M32RUN), "--build-image", str(src), str(tmp / name)],
                capture_output=True, text=True,
            )
            return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

        compared = 0
        for name, binary, ref in BUILT_IMAGES:
            if not binary.exists() or not ref.exists():
                continue
            compared += 1
            rc, out = build(binary, f"{name}.i32")
            if rc != 0:
                check(f"{name} builds", out.strip(), "")
                continue
            check(f"{name} is byte-identical to the Python's",
                  (tmp / f"{name}.i32").read_bytes() == ref.read_bytes(),
                  True)
        if compared == 0:
            print("  \033[33mskip\033[0m no staged app has an image to compare against")

        if not PRIMARY.exists():
            return
        # The two rejections a user will actually meet, because both are things
        # that parse perfectly and then mean nothing. Every modern .ipa is
        # arm64-only, and an App Store binary's __TEXT is ciphertext that
        # disassembles to noise -- so each has to end as its own sentence here
        # rather than as an empty image or a wall of undefined instructions.
        arm64 = struct.pack(">2I", C.FAT_MAGIC, 1)
        arm64 += struct.pack(">2i3I", 0x0100000C, 0, 0x1000, 16, 14)
        (tmp / "arm64.bin").write_bytes(arm64.ljust(0x1000, b"\0") + b"\0" * 16)
        rc, out = build(tmp / "arm64.bin", "arm64.i32")
        check("an arm64-only container is refused by name",
              (rc != 0, "no 32-bit ARM slice" in out and "arm64" in out), (True, True))

        # A thin arm64 file is the other half of that: most binaries built this
        # decade are one architecture, so they never reach the fat path at all.
        (tmp / "thin64.bin").write_bytes(
            struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0))
        rc, out = build(tmp / "thin64.bin", "thin64.i32")
        check("a thin 64-bit binary is refused by name",
              (rc != 0, "64-bit Mach-O (arm64)" in out), (True, True))

        (tmp / "crypt.bin").write_bytes(_patched_cryptid(PRIMARY.read_bytes(), 1))
        rc, out = build(tmp / "crypt.bin", "crypt.i32")
        check("a binary with cryptid set is refused",
              (rc != 0, "still encrypted" in out), (True, True))

        # ...and the same binary with cryptid clear still builds, so the check
        # is on the flag rather than on the command being present at all.
        (tmp / "plain.bin").write_bytes(_patched_cryptid(PRIMARY.read_bytes(), 0))
        rc, _ = build(tmp / "plain.bin", "plain.i32")
        check("clearing it again is enough to let it through", rc, 0)


def _fat(*slices: tuple[int, bytes]) -> bytes:
    """A universal container of 32-bit ARM slices, in the order given."""
    head = struct.pack(">2I", C.FAT_MAGIC, len(slices))
    body = b""
    offset = 0x4000
    for sub, payload in slices:
        head += struct.pack(">2i3I", C.CPU_TYPE_ARM, sub, offset + len(body), len(payload), 14)
        body += payload
    return head.ljust(offset, b"\0") + body


@tier("local")
def check_a_broken_slice_gives_way_to_another() -> None:
    """A universal binary whose preferred slice cannot be used runs from another.

    Cracks of this era were lipo'd together by hand. A container can call a
    slice armv7 that is a copy of its armv6 slice cut short of its own
    __LINKEDIT, with the armv6 slice beside it whole. Taking armv7 because it is
    armv7 refused an app whose other slice is the same program. A slice still
    encrypted is passed over the same way, and kept only when every slice is,
    so that the refusal still names it. Both readers -- the Python that is the
    oracle and the C++ the phone runs -- must take the same slice.
    """
    print("\na broken slice gives way to another")
    if not PRIMARY.exists():
        print("  \033[33mskip\033[0m no staged app to cut up")
        return
    thin = PRIMARY.read_bytes()
    v6 = bytearray(thin)
    struct.pack_into("<I", v6, 8, C.CPU_SUBTYPE_ARM_V6)
    v6 = bytes(v6)
    cut = thin[: len(thin) // 2]
    crypt = _patched_cryptid(thin, 1)
    V7, V6 = C.CPU_SUBTYPE_ARM_V7, C.CPU_SUBTYPE_ARM_V6

    mo = MachO(_fat((V7, cut), (V6, v6)), "<fat>")
    check("the reader passes over a slice cut short", (mo.arch, mo.data == v6), ("armv6", True))
    check("...and says which and why",
          (mo.slice_note.startswith("the armv7 slice cannot be read ("),
           mo.slice_note.endswith("; the armv6 slice is used")), (True, True))
    mo = MachO(_fat((V7, crypt), (V6, v6)), "<fat>")
    check("...and over one still encrypted", (mo.arch, mo.is_encrypted, mo.slice_note),
          ("armv6", False, "the armv7 slice is still encrypted; the armv6 slice is used"))
    mo = MachO(_fat((V7, crypt), (V6, _patched_cryptid(v6, 1))), "<fat>")
    check("with every slice encrypted the best is kept, to be refused",
          (mo.arch, mo.is_encrypted, mo.slice_note), ("armv7", True, ""))
    try:
        MachO(_fat((V7, cut)), "<fat>")
        raised = False
    except (ValueError, struct.error, IndexError):
        raised = True
    check("with no slice readable the reader still refuses", raised, True)
    whole = MachO(_fat((V6, v6), (V7, thin)), "<fat>")
    check("a whole best slice is taken without a note", (whole.arch, whole.slice_note), ("armv7", ""))

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)

        def build(name: str, data: bytes):
            (tmp / f"{name}.bin").write_bytes(data)
            r = subprocess.run([str(M32RUN), "--build-image", str(tmp / f"{name}.bin"),
                                str(tmp / f"{name}.i32")], capture_output=True, text=True)
            out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
            image = tmp / f"{name}.i32"
            return r.returncode, out, image.read_bytes() if image.exists() else b""

        rc, out, ref = build("v6", v6)
        check("the armv6 copy builds on its own", rc, 0)
        rc, out, img = build("cut", _fat((V7, cut), (V6, v6)))
        check("the builder takes the armv6 slice when the armv7 one is cut short",
              (rc, img == ref), (0, True))
        check("...and logs which slice it passed over and why",
              "ios32: the armv7 slice cannot be read (read past end of file" in out
              and "; the armv6 slice is used" in out, True)
        rc, out, img = build("crypt", _fat((V7, crypt), (V6, v6)))
        check("...and when the armv7 one is still encrypted", (rc, img == ref), (0, True))
        rc, out, _ = build("both", _fat((V7, crypt), (V6, _patched_cryptid(v6, 1))))
        check("every slice encrypted is still refused as encrypted",
              (rc != 0, "still encrypted" in out), (True, True))
        rc, out, _ = build("none", _fat((V7, cut)))
        check("no slice readable is still refused", (rc != 0, "read past end of file" in out),
              (True, True))


# A bundle inside an archive, written by the file it is being compared against.
IPA_BUNDLE = ARMV6_SYMTAB_APP.parent


class _Unseekable(io.RawIOBase):
    """A stream that cannot be rewound, so zipfile has to stream.

    An .ipa built straight into a socket or a pipe -- which is how anything
    that produces one on the fly does it -- cannot go back and fill in the
    sizes it did not know when it wrote the local header, so it writes zeroes
    there and a data descriptor after the data. Nothing else makes Python emit
    one, and the extractor is only right about them because it reads the sizes
    from the central directory instead.
    """

    def __init__(self, fh):
        self.fh = fh

    def write(self, b):
        return self.fh.write(b)

    def writable(self):
        return True

    def seekable(self):
        return False


@tier("local")
def check_unzip() -> None:
    """The .ipa unpacker against Python's zipfile, which is its oracle.

    The unpacker has to run on a phone, where the Python cannot, and what it
    has to get right is a property of archives rather than of apps: an entry
    whose path leaves the destination, a zip64 header, a stream that stops
    half way. All of those can be built here, so the whole of it is checked
    without a simulator -- and the check that matters most is the plainest,
    that a real bundle comes back out of an archive byte for byte.
    """
    print("\n.ipa extraction")

    def unzip(ipa: Path, dest: Path) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)],
                           capture_output=True, text=True)
        return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def refused(ipa: Path, dest: Path) -> str:
        """Which refusal, by the name m32run prints, and nothing if it worked."""
        rc, out = unzip(ipa, dest)
        m = re.search(r"unzip failed: (\S+ ?.*)", out)
        return m.group(1).strip() if rc != 0 and m else f"extracted (rc {rc})"

    def files(root: Path) -> dict:
        return {str(p.relative_to(root)): p.read_bytes()
                for p in root.rglob("*") if p.is_file()}

    def dirs(root: Path) -> list:
        return sorted(str(p.relative_to(root)) for p in root.rglob("*") if p.is_dir())

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)

        if IPA_BUNDLE.is_dir():
            ipa = tmp / "real.ipa"
            with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as z:
                for p in sorted(IPA_BUNDLE.rglob("*")):
                    z.write(p, f"Payload/{IPA_BUNDLE.name}/{p.relative_to(IPA_BUNDLE)}")
            rc, out = unzip(ipa, tmp / "real")
            check("a staged bundle survives the round trip",
                  (rc, out.strip()), (0, f"extracted {IPA_BUNDLE.name}"))
            check("...byte for byte, every file",
                  files(tmp / "real") == files(IPA_BUNDLE), True)
        else:
            print("  \033[33mskip\033[0m no staged bundle to round-trip")

        # The shapes a real .ipa mixes: stored beside deflated, directories
        # with and without their own entries, and the watchOS app that lives
        # inside the phone app rather than beside it.
        made = tmp / "made"
        made.mkdir()
        (made / "Info.plist").write_bytes(b"<plist/>")
        (made / "empty").mkdir()
        (made / "Watch/W.app").mkdir(parents=True)
        (made / "Watch/W.app/Info.plist").write_bytes(b"watch")
        (made / "deep/a/b").mkdir(parents=True)
        (made / "deep/a/b/c.bin").write_bytes(bytes(range(256)) * 400)
        (made / "stored.bin").write_bytes(b"\x00" * 4096)
        ipa = tmp / "made.ipa"
        with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as z:
            for p in sorted(made.rglob("*")):
                z.write(p, f"Payload/Made.app/{p.relative_to(made)}",
                        compress_type=zipfile.ZIP_STORED
                        if p.name == "stored.bin" else zipfile.ZIP_DEFLATED)
        rc, out = unzip(ipa, tmp / "out")
        check("stored and deflated entries both come out",
              (rc, files(tmp / "out") == files(made)), (0, True))
        check("...and so do the directories, including the empty one",
              dirs(tmp / "out"), dirs(made))
        check("a Watch app inside the bundle is not a second app",
              out.strip(), "extracted Made.app")

        def one_entry(name: str, path: str, data=b"x" * 64, **kw) -> Path:
            """An archive with one real file and one entry under test."""
            p = tmp / name
            with zipfile.ZipFile(p, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("Payload/X.app/Info.plist", "ok")
                info = zipfile.ZipInfo(path)
                for k, v in kw.items():
                    setattr(info, k, v)
                z.writestr(info, data)
            return p

        # The check the whole extractor exists to get right. The file this
        # reads was obtained from somewhere else, so an entry naming its way
        # out of the destination is refused -- and refused before anything at
        # all is written, which is what the empty directory below says.
        escape = tmp / "escape"
        check("an entry climbing out of the bundle is refused",
              refused(one_entry("escape.ipa", "Payload/X.app/../../../etc/x"), escape),
              "unsafe Payload/X.app/../../../etc/x")
        check("...with nothing written anywhere, not even what came before it",
              (list(escape.rglob("*")), (tmp / "etc").exists()), ([], False))
        check("a deeper climb is refused too",
              refused(one_entry("deep.ipa", "Payload/X.app/a/b/../../../../x"),
                      tmp / "deep"),
              "unsafe Payload/X.app/a/b/../../../../x")
        # A doubled separator is where an absolute path hides: what follows it
        # is a path from the root, and pasting it on is what would honour it.
        check("an empty path component is refused",
              refused(one_entry("abs.ipa", "Payload/X.app//etc/passwd"), tmp / "abs"),
              "unsafe Payload/X.app//etc/passwd")
        # Dropped, not refused: codesign leaves `CodeResources -> _CodeSignature
        # /CodeResources` at the root of every signed bundle of this era, and
        # refusing it declined the first real .ipa anyone tried. What the
        # refusal was protecting against is a link the conversion would write
        # its image through, and a link that leads out of the bundle, as this
        # one does, is still never made. One that stays inside is: see
        # check_a_link_inside_the_bundle_is_made_and_no_other.
        link_dest = tmp / "link"
        rc, _ = unzip(one_entry("link.ipa", "Payload/X.app/guest.i32.part",
                                data=b"/etc/passwd", create_system=3,
                                external_attr=(stat.S_IFLNK | 0o777) << 16),
                      link_dest)
        check("an archive carrying a symlink still extracts", rc, 0)
        # Neither made nor followed: no link in the destination, and nothing
        # written through it to what it named.
        check("...with the link neither made nor followed",
              ((link_dest / "guest.i32.part").exists(),
               (link_dest / "guest.i32.part").is_symlink()), (False, False))
        check("...and the real file beside it kept",
              (link_dest / "Info.plist").read_bytes(), b"ok")

        (tmp / "plain.ipa").write_bytes(b"this is not an archive\n" * 200)
        check("a file that is not a zip is refused by name",
              refused(tmp / "plain.ipa", tmp / "plain"), "not-a-zip")
        # The end of a zip is where its directory is, so a download that
        # stopped early has nothing to read at all.
        (tmp / "short.ipa").write_bytes((tmp / "made.ipa").read_bytes()[:-64])
        check("a truncated archive is refused by name",
              refused(tmp / "short.ipa", tmp / "short"), "not-a-zip")

        # zlib's crc32 is the whole of this: the bytes inflate to something,
        # and only the checksum says it is not what went in. The byte is in
        # stored.bin, a resource, so the bundle installs and the file is named
        # as damaged rather than the archive refused; the rest of that rule is
        # check_a_damaged_member_is_installed_unless_the_app_needs_it.
        bad = bytearray((tmp / "made.ipa").read_bytes())
        bad[len(bad) // 2] ^= 0xFF
        (tmp / "bad.ipa").write_bytes(bytes(bad))
        rc, out = unzip(tmp / "bad.ipa", tmp / "bad")
        check("a flipped bit inside an entry is caught",
              (rc, re.findall(r"^damaged (.+)$", out, re.M)), (0, ["stored.bin"]))

        photos = tmp / "photos.ipa"
        with zipfile.ZipFile(photos, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("photos/IMG_0001.jpg", "x" * 4096)
        check("a zip that is not an .ipa says so",
              refused(photos, tmp / "photos"), "no-payload")

        # The name alone is not a bundle. Extracting this one would succeed at
        # nothing and leave an empty .app that lists and then cannot convert.
        hollow = tmp / "hollow.ipa"
        with zipfile.ZipFile(hollow, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("Payload/Foo.app", "a file, not a directory")
        check("an .app with nothing inside it is refused too",
              refused(hollow, tmp / "hollow"), "no-payload Foo.app")

        two = tmp / "two.ipa"
        with zipfile.ZipFile(two, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("Payload/Alpha.app/Info.plist", "a")
            z.writestr("Payload/Beta.app/Info.plist", "b")
        check("two apps under Payload are named rather than guessed between",
              refused(two, tmp / "two"), "many-apps Alpha.app, Beta.app")

        # Bit 0 of the general-purpose flags, in both copies of the header --
        # which is all that a password-protected entry is from out here.
        enc = bytearray(one_entry("enc.ipa", "Payload/X.app/data.bin").read_bytes())
        for sig, off in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
            at = 0
            while (at := enc.find(sig, at)) >= 0:
                enc[at + off] |= 1
                at += 4
        (tmp / "enc.ipa").write_bytes(bytes(enc))
        check("a password-protected archive is refused",
              refused(tmp / "enc.ipa", tmp / "enc").split()[0], "encrypted")

        bz = tmp / "bz.ipa"
        with zipfile.ZipFile(bz, "w", zipfile.ZIP_BZIP2) as z:
            z.writestr("Payload/X.app/Info.plist", "x" * 2048)
        check("a compression method this does not have is refused by number",
              refused(bz, tmp / "bz"), "unsupported 12")

        # zip64 turns up for the ordinary reason as well as the famous one:
        # more than 65535 entries saturates the count in the classic
        # end-of-central-directory record, and then everything that locates
        # the directory moves into the zip64 one.
        big = tmp / "big.ipa"
        with zipfile.ZipFile(big, "w", zipfile.ZIP_STORED, allowZip64=True) as z:
            with z.open(zipfile.ZipInfo("Payload/X.app/Info.plist"), "w",
                        force_zip64=True) as fh:
                fh.write(b"<plist/>")
            for i in range(70000):
                z.writestr(f"junk/{i}", "j")
        rc, out = unzip(big, tmp / "big")
        check("a zip64 directory is read, and the entry with it",
              (rc, (tmp / "big/Info.plist").read_bytes()), (0, b"<plist/>"))

        # Sizes read from the central directory rather than from the local
        # header, which a streamed archive leaves as zeroes.
        streamed = tmp / "streamed.ipa"
        with open(streamed, "wb") as raw:
            with zipfile.ZipFile(_Unseekable(raw), "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("Payload/X.app/Info.plist", "<plist/>")
                z.writestr("Payload/X.app/big.bin", "streamed" * 5000)
        header = streamed.read_bytes()[:30]
        rc, out = unzip(streamed, tmp / "streamed")
        check("an archive written to a pipe carries data descriptors",
              (struct.unpack_from("<H", header, 6)[0] & 0x08,
               struct.unpack_from("<I", header, 18)[0]), (0x08, 0))
        check("...and its entries still come out whole",
              (rc, (tmp / "streamed/big.bin").read_bytes() == b"streamed" * 5000),
              (0, True))


@tier("mac")
def check_a_damaged_member_is_installed_unless_the_app_needs_it() -> None:
    """A damaged member is installed as far as it decodes, unless the app cannot start without it.

    An archive of this era can carry one damaged file -- a sound, a picture, a
    stray Thumbs.db -- with every other byte intact, and refusing the whole
    archive for it kept the app from being tried at all. The installer now
    writes such a member as far as it decoded, names it and goes on, while a
    damaged Info.plist, executable or library binary still refuses the bundle.
    The damage is made by hand (see damaged_ipa), so what a reader can keep of
    a broken stream is known to the byte.
    """
    import plistlib
    import unicodedata

    print("\na damaged member is installed unless the app needs it")

    def unzip(ipa: Path, dest: Path) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)],
                           capture_output=True, text=True)
        return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def installed(ipa: Path, dest: Path) -> tuple[int, list[str]]:
        """The exit status, and the members named as damaged, in order."""
        rc, out = unzip(ipa, dest)
        return rc, re.findall(r"^damaged (.+)$", out, re.M)

    def refused(ipa: Path, dest: Path) -> str:
        rc, out = unzip(ipa, dest)
        m = re.search(r"unzip failed: (\S+ ?.*)", out)
        return m.group(1).strip() if rc != 0 and m else f"extracted (rc {rc})"

    def files(root: Path) -> dict:
        return {str(p.relative_to(root)): p.read_bytes()
                for p in root.rglob("*") if p.is_file()}

    exe = b"\xce\xfa\xed\xfe" + bytes(range(256)) * 64
    sound = b"".join(b"sample %d of a looping sound\n" % i for i in range(20000))
    members = {
        # The executable and the resources ahead of the Info.plist, so that
        # the executable's name has to be read out of the archive: none of
        # the Info.plist has been written yet when the damage is met.
        "Game": exe,
        "Sounds/theme.caf": sound,
        "art/title.png": bytes(range(256)) * 300,
        "Frameworks/libextra.dylib": b"\xce\xfa\xed\xfe" + bytes(3000),
        "Frameworks/Extra.framework/Extra": b"\xce\xfa\xed\xfe" + bytes(3000),
        "Frameworks/Extra.framework/Info.plist": plistlib.dumps({"CFBundleExecutable": "Extra"}),
        "Info.plist": plistlib.dumps({"CFBundleExecutable": "Game",
                                      "CFBundleIdentifier": "com.example.game"}),
    }
    # Past the first 64 KiB the installer reads and writes at a time, and on
    # no boundary of anything.
    cut = 300_001

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)

        damaged_ipa(tmp / "whole.ipa", "Game.app", members)
        rc, out = unzip(tmp / "whole.ipa", tmp / "whole")
        check("a whole archive installs as before and names nothing",
              (rc, out.strip()), (0, "extracted Game.app"))
        check("...every file byte for byte", files(tmp / "whole") == members, True)

        damaged_ipa(tmp / "crc.ipa", "Game.app", members, bad_crc=("Sounds/theme.caf",))
        check("a resource whose CRC-32 disagrees is installed and named",
              installed(tmp / "crc.ipa", tmp / "crc"), (0, ["Sounds/theme.caf"]))
        check("...with every byte its stream decoded to",
              (tmp / "crc/Sounds/theme.caf").read_bytes() == sound, True)
        check("...and every other file whole", files(tmp / "crc") == members, True)

        damaged_ipa(tmp / "cut.ipa", "Game.app", members, broken={"Sounds/theme.caf": cut})
        check("a resource whose deflate stream breaks is installed and named",
              installed(tmp / "cut.ipa", tmp / "cut"), (0, ["Sounds/theme.caf"]))
        got = (tmp / "cut/Sounds/theme.caf").read_bytes()
        check("...as far as the stream decoded, and no further",
              (len(got), got == sound[:cut]), (cut, True))

        # A framework's Info.plist is a resource of the framework, not the
        # binary dyld loads, so it is one of the files that may be damaged.
        damaged_ipa(tmp / "many.ipa", "Game.app", members,
                    bad_crc=("art/title.png", "Frameworks/Extra.framework/Info.plist"),
                    broken={"Sounds/theme.caf": cut})
        check("several damaged members are all named, in archive order",
              installed(tmp / "many.ipa", tmp / "many"),
              (0, ["Sounds/theme.caf", "art/title.png",
                   "Frameworks/Extra.framework/Info.plist"]))

        for n, rel in enumerate(("Game", "Info.plist", "Frameworks/libextra.dylib",
                                 "Frameworks/Extra.framework/Extra")):
            damaged_ipa(tmp / f"needed{n}.ipa", "Game.app", members, bad_crc=(rel,))
            check(f"a damaged {rel} still refuses the bundle",
                  refused(tmp / f"needed{n}.ipa", tmp / f"needed{n}"),
                  f"corrupt Payload/Game.app/{rel}")
        damaged_ipa(tmp / "exe-cut.ipa", "Game.app", members, broken={"Game": 5000})
        check("...and so does an executable whose stream breaks",
              refused(tmp / "exe-cut.ipa", tmp / "exe-cut"), "corrupt Payload/Game.app/Game")

        # An archive packed on a Mac holds the executable's name decomposed
        # while the Info.plist names it composed; it is the executable all the
        # same, and the Info.plist comes first here, the other way round.
        name = "게임"
        nfd = unicodedata.normalize("NFD", name)
        damaged_ipa(tmp / "nfd.ipa", "Game.app",
                    {"Info.plist": plistlib.dumps({"CFBundleExecutable": name}),
                     nfd: exe, "Sounds/theme.caf": sound}, bad_crc=(nfd,))
        check("an executable named in the other normal form is still the executable",
              refused(tmp / "nfd.ipa", tmp / "nfd"), f"corrupt Payload/Game.app/{nfd}")
        # With no name in the Info.plist the loader takes the file named after
        # the bundle, so that one is the executable.
        damaged_ipa(tmp / "stem.ipa", "Game.app",
                    {"Game": exe, "Info.plist": b"<plist/>"}, bad_crc=("Game",))
        check("...and so is the file named after the bundle when it names none",
              refused(tmp / "stem.ipa", tmp / "stem"), "corrupt Payload/Game.app/Game")

        # The archive's own structure is another matter: a local header that
        # is not one means the directory does not describe the file, and that
        # refuses the bundle whichever member it belongs to.
        with zipfile.ZipFile(tmp / "whole.ipa") as z:
            at = z.getinfo("Payload/Game.app/Sounds/theme.caf").header_offset
        bad = bytearray((tmp / "whole.ipa").read_bytes())
        bad[at] ^= 0xFF
        (tmp / "header.ipa").write_bytes(bytes(bad))
        check("a resource whose local header is broken still refuses the bundle",
              refused(tmp / "header.ipa", tmp / "header"),
              "corrupt Payload/Game.app/Sounds/theme.caf")


def _deflated_member(path: Path, members: dict[str, bytes], rel: str, stream: bytes,
                     says: bytes) -> None:
    """An .ipa of `members` under Payload/Fuzz.app/ plus `rel`, whose data is `stream` as it stands.

    The member is marked deflated and its directory promises `says`, so what
    a reader makes of the stream is the reader's own doing: zipfile has no way
    to take a deflate stream made elsewhere.
    """
    import zlib

    name = "Payload/Fuzz.app/" + rel
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for other, data in members.items():
            z.writestr("Payload/Fuzz.app/" + other, data)
        z.writestr(zipfile.ZipInfo(name), stream, compress_type=zipfile.ZIP_STORED)
    blob = bytearray(path.read_bytes())
    size, at = struct.unpack_from("<II", blob, len(blob) - 22 + 12)
    end = at + size
    while at < end:
        name_len, extra_len, comment_len = struct.unpack_from("<HHH", blob, at + 28)
        if blob[at + 46:at + 46 + name_len] == name.encode():
            local = struct.unpack_from("<I", blob, at + 42)[0]
            for base, method, crc, usize in ((at, 10, 16, 24), (local, 8, 14, 22)):
                struct.pack_into("<H", blob, base + method, zipfile.ZIP_DEFLATED)
                struct.pack_into("<I", blob, base + crc, zlib.crc32(says))
                struct.pack_into("<I", blob, base + usize, len(says))
        at += 46 + name_len + extra_len + comment_len
    path.write_bytes(bytes(blob))


class _Bits:
    """Deflate's bit order: fields from the least significant bit, Huffman codes from the most."""

    def __init__(self):
        self.bits: list[int] = []

    def field(self, value: int, n: int) -> None:
        self.bits.extend((value >> i) & 1 for i in range(n))

    def code(self, value: int, n: int) -> None:
        self.bits.extend((value >> i) & 1 for i in reversed(range(n)))

    def bytes(self) -> bytes:
        padded = self.bits + [0] * (-len(self.bits) % 8)
        return bytes(sum(b << i for i, b in enumerate(padded[at:at + 8]))
                     for at in range(0, len(padded), 8))


def _a_block_with_no_end() -> tuple[bytes, bytes]:
    """A dynamic deflate block whose literal/length code has no end-of-block symbol, and what it spells.

    Two literals, `a` and `b`, a bit each, and nothing else: a code that is
    complete and can never say the block is over. zlib refuses the header;
    miniz_oxide takes it and decodes literals until the input runs out, the
    padding of the last byte included.
    """
    w = _Bits()
    w.field(1, 1), w.field(2, 2)                    # the last block, and dynamic
    w.field(0, 5), w.field(0, 5), w.field(14, 4)    # 257 literal/length, 1 distance, 18 lengths
    for symbol in (16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1):
        w.field({18: 1, 0: 2, 1: 2}.get(symbol, 0), 3)

    def zeros(n: int) -> None:                      # 18 is the code 0, with seven bits of count
        w.code(0, 1), w.field(n - 11, 7)

    zeros(97), w.code(3, 2), w.code(3, 2)           # ...then 1 is 11: `a` and `b`
    zeros(138), zeros(21)                           # the rest, and the one distance length
    text = b"ab" * 2000
    for c in text:
        w.bits.append(c - ord("a"))
    stream = w.bytes()
    return stream, text + b"a" * (-len(w.bits) % 8)


def _a_fixed_block(tail) -> bytes:
    """A fixed-code deflate block: the literal `x`, then what `tail` writes."""
    w = _Bits()
    w.field(1, 1), w.field(1, 2)
    w.code(0x30 + ord("x"), 8)
    tail(w)
    return w.bytes()


@tier("mac")
def check_there_is_one_ipa_reader() -> None:
    """The reader of an .ipa is the Rust one and there is no other: the C++ it was written from is deleted.

    While the reader existed twice, `m32run --unzip-diff` extracted an
    archive with one, wrote down what it answered, every call of the
    progress bar and every path it left with its kind, mode, length and
    SHA-256, and did the same with the other: over two archives that hold
    every shape the readers treat apart -- stored and deflated, a member
    longer than the room inflate works in with matches a window back,
    directories, links that stay inside and one that does not, two spellings
    of one path, a decomposed name, data descriptors -- and each of them
    damaged several hundred ways. Those archives are files now
    (tests/frozen/unzip/), and what both readers left of them and of their
    damaged copies is the record check_the_ipa_reader_answers_as_on_record
    holds the one reader to.

    Held here: that archives of the same shapes, deflated by whatever zlib this machine has, come out
    as Python's own zipfile reads them; and where the reader stops in three
    deflate streams written by hand, which is where zlib and miniz_oxide
    could part. A distance further back than the stream has written and a
    distance symbol deflate does not have stop it at the same byte zlib
    stopped at: the block before and the literal before the fault are kept.
    A block whose code has no end-of-block symbol zlib refused at its header
    and miniz_oxide decodes, so the reader's file has every literal the
    block spells before the data runs out -- the one archive the two were
    known to part on, which is why it is in no record both held to. Each is
    installed with the member called damaged.
    """
    print("\nthere is one .ipa reader, the Rust one")
    import random
    import zlib

    rng = random.Random(20261204)
    noise = lambda n: bytes(rng.getrandbits(8) for _ in range(n))  # noqa: E731

    base = dict(os.environ)

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        info = plistlib.dumps({"CFBundleExecutable": "Fuzz", "CFBundleIdentifier": "t.fuzz"})
        block = noise(30000)
        rich = tmp / "rich.ipa"
        with zipfile.ZipFile(rich, "w", zipfile.ZIP_DEFLATED) as z:
            def put(rel: str, data: bytes, how=zipfile.ZIP_DEFLATED, mode: int = 0) -> None:
                member = zipfile.ZipInfo("Payload/Fuzz.app/" + rel)
                member.create_system = 3
                member.external_attr = (mode or 0o100644) << 16
                z.writestr(member, data, compress_type=how)

            put("Info.plist", info)
            put("Fuzz", b"\xce\xfa\xed\xfe" + bytes(range(256)) * 32)
            # Longer than the room inflate has, every match a window back.
            put("far.bin", block * 40)
            put("stored.bin", noise(70000), zipfile.ZIP_STORED)
            put("Empty/", b"", zipfile.ZIP_STORED, 0o040755)
            put("a/b/c.txt", b"c" * 300)
            put("Frameworks/libfuzz.dylib", bytes(range(200)) * 5)
            put("re\u0301sume\u0301.txt", b"decomposed")
            put("link", b"a/b", zipfile.ZIP_STORED, 0o120777)
        streamed = tmp / "streamed.ipa"
        with open(streamed, "wb") as raw:
            with zipfile.ZipFile(_Unseekable(raw), "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("Payload/Fuzz.app/Info.plist", info)
                z.writestr("Payload/Fuzz.app/Fuzz", b"\xce\xfa\xed\xfe" + b"f" * 5000)
                z.writestr("Payload/Fuzz.app/notes.txt", "streamed " * 900)

        # What the reader leaves of each, against zipfile's own reading of the
        # same bytes: every regular member, and how the link reads.
        for ipa in (rich, streamed):
            dest = tmp / (ipa.stem + "-out")
            r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)], capture_output=True, text=True,
                               env=base)
            wrong, files = [], 0
            with zipfile.ZipFile(ipa) as z:
                for m in z.infolist():
                    rel = m.filename.removeprefix("Payload/Fuzz.app/")
                    kind = (m.external_attr >> 16) & 0o170000
                    if m.filename.endswith("/"):
                        if not (dest / rel).is_dir():
                            wrong.append(rel)
                    elif kind == 0o120000:
                        if not (dest / rel).is_symlink() or os.readlink(dest / rel) != z.read(m).decode():
                            wrong.append(rel)
                    else:
                        files += 1
                        if not (dest / rel).is_file() or (dest / rel).read_bytes() != z.read(m):
                            wrong.append(rel)
            check(f"{ipa.stem}.ipa, deflated here, comes out as zipfile reads it: every file's bytes, the "
                  "directory and the link",
                  (r.returncode, r.stdout.splitlines()[:1], wrong, files),
                  (0, ["extracted Fuzz.app"], [], 7 if ipa is rich else 3))

        # The three streams written by hand, each after a block that is whole.
        members = {"Info.plist": info, "Fuzz": b"\xce\xfa\xed\xfe" + b"f" * 600}
        kept = b"kept " * 100
        deflate = zlib.compressobj(9, zlib.DEFLATED, -zlib.MAX_WBITS)
        head = deflate.compress(kept) + deflate.flush(zlib.Z_FULL_FLUSH)

        def too_far(w: _Bits) -> None:      # length 3, distance 1025: 501 bytes are written
            w.code(1, 7), w.code(20, 5), w.field(0, 9)

        def no_such_distance(w: _Bits) -> None:
            w.code(1, 7), w.code(30, 5)

        endless, spelt = _a_block_with_no_end()
        cases = {"far": _a_fixed_block(too_far), "symbol": _a_fixed_block(no_such_distance),
                 "endless": endless}

        def left(name: str) -> tuple[int, list[str], bytes]:
            dest = tmp / f"{name}-out"
            r = subprocess.run([str(M32RUN), "--unzip", str(tmp / f"{name}.ipa"), str(dest)],
                               capture_output=True, text=True, env=base)
            return (r.returncode, r.stdout.splitlines(),
                    (dest / "hurt.bin").read_bytes() if (dest / "hurt.bin").exists() else b"?")

        for name, stream in cases.items():
            _deflated_member(tmp / f"{name}.ipa", members, "hurt.bin", head + stream, b"promised")
        installed = (0, ["extracted Fuzz.app", "damaged hurt.bin"])
        check("a distance too far back, and one deflate does not have, stop the reader at the byte zlib "
              "stopped at: the block before and the literal before the fault are kept, the member damaged",
              [left(name) for name in ("far", "symbol")], [(*installed, kept + b"x")] * 2)
        got = left("endless")
        check("a block with no end is damaged too, and miniz_oxide keeps every literal it spells, where zlib "
              "kept none",
              (got[:2], got[2] == kept + spelt, len(spelt)), (installed, True, 4005))
        # The fixtures the record is of are archives of these shapes, kept as
        # files: the two this check built while it compared two readers, and
        # the two streams above that both stopped at the same byte of.
        fixtures = ROOT / "tests/frozen/unzip"
        with zipfile.ZipFile(fixtures / "rich.ipa") as z:
            kinds = sorted({(m.external_attr >> 28, m.compress_type) for m in z.infolist()})
        check("the record's archives are there, the first with stored and deflated files, a directory and links",
              (sorted(p.name for p in fixtures.glob("*.ipa")), kinds),
              (["far.ipa", "rich.ipa", "streamed.ipa", "symbol.ipa"], [(4, 0), (8, 0), (8, 8), (10, 0)]))


@tier("mac")
def check_the_ipa_reader_answers_as_on_record() -> None:
    """tests/frozen/unzip.txt: what the reader leaves of four archives and their damaged copies, held to a record.

    --unzip-diff needed two readers. `m32run --unzip-frozen DIR record` is
    the one: every archive in tests/frozen/unzip whole, and then damaged the
    ways the check of the two readers damaged its own -- cut short, a bit
    flipped anywhere and in the directory, the directory's counts and
    lengths made wrong, entries pointed at one another's data, bytes after
    the end -- with what --unzip-diff wrote down of each in a digest: the
    result, every call of the bar bit for bit, and the tree. The archives
    are files and not built here, so that their bytes do not depend on the
    zlib that deflated them: the two archives of that check, and the two
    streams written by hand at which both readers stopped at the same byte.
    The third hand-written stream, a block with no end, is the one archive
    the two were known to part on, and has no place in a record both held
    to (check_there_is_one_ipa_reader says what the reader keeps of it).

    The record was made with no margin, while the C++ reader and the Rust
    one both left exactly this: the bar of every one of the copies was the
    same floats from both. `--tamper tree|bar|result` spoils what is written
    down, a byte more in one file, one call of the bar, the result's detail,
    and each fails every line.
    """
    print("\nthe .ipa reader against its record")
    from tools import frozen
    part = frozen.PARTS["unzip"]
    fixtures = sorted((ROOT / "tests/frozen/unzip").glob("*.ipa"))
    base = dict(os.environ)
    check("the archives the record is of", [p.stem for p in fixtures], ["far", "rich", "streamed", "symbol"])
    with zipfile.ZipFile(ROOT / "tests/frozen/unzip/rich.ipa") as z:
        names = [m.filename.removeprefix("Payload/Fuzz.app/") for m in z.infolist()]
    check("...the first of them with every shape the readers treat apart",
          names, ["Info.plist", "Fuzz", "far.bin", "stored.bin", "Empty/", "a/b/c.txt",
                  "Frameworks/libfuzz.dylib", "Data/x.bin", "data/X.bin", "re\u0301sume\u0301.txt", "link",
                  "a/up", "out"])
    frozen_record_holds("unzip", "the reader")
    record = part.path
    lines = frozen.body(record.read_text())
    kinds = collections.Counter(l.split()[0].split("/")[2] for l in lines)
    check("a line an archive whole and a line every sixteen copies of a kind of damage",
          (dict(kinds), sum(int(l.split()[1]) for l in lines)),
          ({"whole": 4, "cut": 12, "bit": 32, "count": 8, "length": 16, "overlap": 4, "after": 4}, 1100))
    said = subprocess.run(part.runs[0].argv(str(record)), capture_output=True, text=True, env=base).stdout
    m = re.search(r"unzip-frozen: 1100 archives:(.*), (\d+) with a member damaged", said)
    statuses = dict((k, int(v)) for k, v in re.findall(r" ([\w-]+) (\d+),", m[1])) if m else {}
    check("...refused whole, not a zip and installed, each hundreds of times, and many with a member damaged",
          (statuses.get("corrupt", 0) > 200, statuses.get("not-a-zip", 0) > 200, statuses.get("ok", 0) > 200,
           int(m[2]) > 200 if m else None), (True, True, True, True))
    for what in ("tree", "bar", "result"):
        argv = part.runs[0].argv(str(record))
        argv[2:2] = ["--tamper", what]
        r = subprocess.run(argv, capture_output=True, text=True, env=base)
        wrong = re.findall(r"^frozen (\S+): ([A-Z' ]+)", r.stdout, re.M)
        check(f"--tamper {what}: the hold fails on the answers of every line",
              (r.returncode, len(wrong), {w[1] for w in wrong}), (1, len(lines), {"NOT THE RECORD'S ANSWER"}))
    r = subprocess.run(part.runs[0].argv("list")[:-1] + ["list", "unzip/rich/whole"],
                       capture_output=True, text=True, env=base)
    check("`list` prints what was written down of each archive of a line",
          (r.returncode, re.sub(r"[0-9a-f]{16}", "X", r.stdout.strip())),
          (0, 'unzip/rich/whole whole 0: status=ok detail="" name="Fuzz.app" rows=15 bytes=1279809 damaged=0 '
              "shadowed=1 progress=18 answered=X"))
    one = ROOT / "tests/frozen/unzip/streamed.ipa"
    line = subprocess.run([str(M32RUN), "--unzip-frozen", str(one), "record"], capture_output=True, text=True,
                          env=base).stdout.split()
    check("one archive is a line named by the SHA-256 of its bytes: its paths and a digest",
          (line[:2], len(line)), (["unzip/" + hashlib.sha256(one.read_bytes()).hexdigest(), "3"], 3))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is and what makes it",
          ("`tests/frozen/unzip.txt`" in notes, "`m32run --unzip-frozen tests/frozen/unzip record" in notes),
          (True, True))


@tier("mac")
def check_a_backward_adr_reads_the_aligned_pc() -> None:
    """`subw rd, pc, #imm` is ADR's backward form, and folds from Align(PC,4).

    Capstone writes ADR's T2 encoding (an address before the instruction) as
    `subw rd, pc, #imm` and its forward T3 encoding as `addw rd, pc, #imm`.
    Both lowerings folded the add into a constant from the aligned pc and left
    the subtraction to run, where r15 reads as the instruction's address plus
    four -- unaligned. An ADR two bytes past a word therefore pointed two bytes
    past its literal.

    A Unity player builds its GraphicsFormat table in a static initialiser,
    loading each 16-byte row with VLD1 from a literal that such an ADR names. A
    row read two bytes late sends Unity down the format's fallback chain to an
    entry far past the table, where it faults. These are the instructions from
    that initialiser.
    """
    import capstone as cs  # noqa: PLC0415
    from tools.m32 import ir as irmod  # noqa: PLC0415

    def py(hexbytes: str, addr: int):
        dis = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)
        dis.detail = True
        r = irmod.lower(next(iter(dis.disasm(bytes.fromhex(hexbytes), addr))), True)
        return (r.op == irmod.OP["MOV"], r.rn == irmod.NO_REG, hex(r.imm),
                bool(r.flags & irmod.IF_ABSOLUTE))

    def cxx(hexbytes: str, addr: int) -> str:
        out = subprocess.run([str(M32RUN), "--lower-bytes", hexbytes, "thumb", f"{addr:x}"],
                             capture_output=True, text=True).stdout
        m = re.search(r"op (\d+) rd \d+ rn (\d+) .* imm (0x[0-9a-f]+)", out)
        return m and f"op {m[1]} rn {m[2]} imm {m[3]}"

    mov = irmod.OP["MOV"]
    for hexbytes, addr, want, what in (
            ("aff23416", 0xab0e3e, 0xab0d0c, "subw two past a word"),
            ("aff23416", 0xab0e2c, 0xab0cfc, "subw on a word"),
            ("0ff6dc70", 0xaaf75e, 0xab073c, "addw two past a word")):
        check(f"{what}: the Python lowering folds it from the aligned pc",
              py(hexbytes, addr), (True, True, hex(want), True))
        check("...and the lowering the phone converts with the same",
              cxx(hexbytes, addr), f"op {mov} rn {irmod.NO_REG} imm {want:#x}")
    src = read_source("rust/crates/ios32-lower/src/integer.rs")
    check("...and a flag-setting subtract from pc is left to run",
          "        } else if d.op == Op::Sub && !d.flags.sets_flags() && mutation != Mutation::BackwardAdr {\n"
          "            d.is_address(pc.wrapping_sub(d.imm));\n" in src, True)


@tier("anywhere")
def check_both_sweeps_decode_it_blocks() -> None:
    """And both builders do it, because both write images.

    The Rust one is what converts an app on the phone; the Python one is what
    the offline build uses. A fix in one and not the other is an app that
    behaves differently depending on which machine converted it, which is the
    hardest kind of report to act on.
    """
    rust = read_source("rust/crates/ios32-lower/src/map/sweep.rs")
    rsweep = rust[rust.index("    pub fn sweep_unreached(&mut self) {"):rust.index("    fn walk_from_the_sweep(")]
    check("the Rust sweep decodes an IT block as a unit, and names the covered addresses before it records them",
          ("self.reader.it_block(addr)" in rsweep,
           rsweep.index("self.it_cover().cover(") < rsweep.index("self.record(addr, Mode::Thumb, size);")),
          (True, True))

    py = read_source("tools/m32/disassembler.py")
    psweep = py[py.index("def sweep_unreached"):]
    psweep = psweep[:psweep.index("\n    def ")]
    check("the Python sweep decodes an IT block as a unit",
          "_decode_it_block" in psweep, True)
    # Through _park_it_block, which the descent shares and which a compact
    # map answers with the `it` each halfword was covered by instead.
    park = py[py.index("def _park_it_block"):]
    park = park[:park.index("\n    def ")]
    check("...and parks the covered decodings for the halfwords behind it",
          "_park_it_block" in psweep and "_it_decoded" in park
          and "_it_of" in park, True)


@tier("anywhere")
def check_hot_record_addresses() -> None:
    """The self-armed profile names addresses, so they have to be addresses.

    The pc map is dense over __text at halfword granularity -- image.h states
    it as `index = (guest_addr - pcmap_base) / 2`, and image.cpp inverts it
    the same way. The report inverted it without the two, so what it printed
    was a slot number wearing an address's `%#x`, and every instruction it
    named sat about half as far into the binary as the one that was actually
    hot.

    A diagnostic that is believed is worse than one that is not, so the two
    inversions are held to the same shape here rather than left to agree by
    accident.
    """
    hdr = read_source("core/include/ios32/image.h")
    check("the map still says what its index means",
          "index = (guest_addr - pcmap_base) / 2" in hdr, True)
    for who, path in (("the hot-record report", "core/src/interpreter.cpp"),):
        src = read_source(path)
        check(f"{who} turns a slot back into an address the same way",
              "pcmap_base + slot * 2" in src, True)
        check(f"{who} does not use the slot as an address",
              re.search(r"pcmap_base \+ slot\b(?! \* 2)", src) is None, True)
    check("the image reader's walk, which works out the linear bits and is Rust, turns a slot back the same way",
          "let addr = pcmap_base.wrapping_add((slot as u32).wrapping_mul(2));"
          in read_source("rust/crates/ios32-image/src/check.rs"), True)


def _local_pointer_macho() -> bytes:
    """A stripped armv7 executable whose only seeds are its local pointers.

    One Thumb function and two ARM ones in __text, and an entry that is a
    third ARM one. Three non-lazy pointer slots: two marked
    INDIRECT_SYMBOL_LOCAL -- the Thumb function with its low bit set, and an
    ARM one -- and one bound to an undefined symbol, which happens to hold the
    address of the last ARM function and must not make it a seed.
    """
    def sect(name, seg, addr, size, off, flags, r1=0):
        return struct.pack("<16s16s9I", name, seg, addr, size, off, 2, 0, 0, flags, r1, 0)

    def segcmd(name, vm, vs, fo, fs, sects, prot):
        body = b"".join(sects)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vm, vs, fo, fs,
                           prot, prot, len(sects), 0) + body

    text = segcmd(b"__TEXT", 0x1000, 0x1000, 0, 0x1000,
                  [sect(b"__text", b"__TEXT", 0x1800, 0x20, 0x800, 0x80000400)], 5)
    data = segcmd(b"__DATA", 0x2000, 0x1000, 0x1000, 0x1000,
                  [sect(b"__nl_symbol_ptr", b"__DATA", 0x2000, 12, 0x1000, 6, 0)], 3)
    symoff, stroff, indoff = 0x1100, 0x1110, 0x1120
    symtab = struct.pack("<6I", 2, 24, symoff, 1, stroff, 8)
    dysym = struct.pack("<20I", 0xb, 80, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                        indoff, 3, 0, 0, 0, 0)
    regs = [0] * 17
    regs[15] = 0x1818
    thread = struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs)
    cmds = text + data + symtab + dysym + thread
    hdr = struct.pack("<7I", 0xfeedface, 12, 9, 2, 5, len(cmds), 0x85)
    out = bytearray(0x2000)
    out[:len(hdr) + len(cmds)] = hdr + cmds
    out[0x800:0x804] = bytes.fromhex("80b580bd")  # push {r7, lr}; pop {r7, pc}
    out[0x808:0x80c] = bytes.fromhex("1eff2fe1")  # bx lr
    out[0x810:0x814] = bytes.fromhex("1eff2fe1")  # bx lr, named by a bound slot
    out[0x818:0x81c] = bytes.fromhex("1eff2fe1")  # bx lr, the entry
    struct.pack_into("<3I", out, 0x1000, 0x1801, 0x1808, 0x1810)
    struct.pack_into("<IBBhI", out, symoff, 1, 1, 0, 0, 0)
    out[stroff:stroff + 8] = b"\0_f\0\0\0\0\0"
    struct.pack_into("<3I", out, indoff, C.INDIRECT_SYMBOL_LOCAL, C.INDIRECT_SYMBOL_LOCAL, 0)
    return bytes(out)


@tier("mac")
def check_local_pointer_seeds() -> None:
    """A local non-lazy pointer into code is a function start, mode and all.

    crt1's `start` reaches main through one. Where the image is stripped and
    armv6-era with a Thumb main, no other source names it, so main is swept as
    ARM inside `start`'s range and the guest stops at main's first halfword.
    """
    print("\nlocal pointers as seeds")
    blob = _local_pointer_macho()
    mo = MachO(blob)
    check("both local slots seed, and the bound one does not",
          (mo.function_starts_source, sorted(mo.function_starts)),
          ("local pointers", [0x1800, 0x1808]))
    check("...the low bit says which is Thumb", sorted(mo.thumb_functions), [0x1800])
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "local.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder seeds them the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))


@tier("mac")
def check_a_nul_in_a_bundles_name_gathers_no_other_directory() -> None:
    """A member is the bundle's when its name begins with the bundle's, every byte of it.

    The installer compared a member's name with `Payload/<Name>.app/` by
    strncasecmp, which stops at a NUL the two strings share and calls them
    equal. A name is bytes an archive chose and can hold one: for a bundle
    named `A\\0B.app`, every member of any directory under Payload/ whose name
    began `A\\0` and was as long was taken for the bundle's own and written
    into it under what followed -- a file named Info.plist over the bundle's
    Info.plist. The Rust reader was written to answer the same. Both were
    put right, and the reader there is now, the Rust one, compares the whole
    prefix, a NUL like any other byte, and folds only ASCII's letters,
    whatever the locale.
    """
    print("\na NUL in a bundle's name gathers no other directory")
    import zlib

    def archive(members: list[tuple[bytes, bytes]]) -> bytes:
        # By hand: zipfile ends a name at its first NUL.
        out, central = b"", b""
        for name, data in members:
            at, crc = len(out), zlib.crc32(data)
            out += struct.pack("<IHHHHHIIIHH", 0x04034b50, 20, 0, 0, 0, 0, crc, len(data), len(data),
                               len(name), 0) + name + data
            central += struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 20, 20, 0, 0, 0, 0, crc, len(data),
                                   len(data), len(name), 0, 0, 0, 0, 0, at) + name
        return out + central + struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, len(members), len(members),
                                           len(central), len(out), 0)

    own = b"the bundle's own"
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        ipa = tmp / "nul.ipa"
        ipa.write_bytes(archive([(b"Payload/A\0B.app/Info.plist", own),
                                 (b"Payload/A\0ZZZZZ/elsewhere.txt", b"a member of another directory"),
                                 (b"Payload/A\0ZZZZZ/Info.plist", b"written over the bundle's own")]))
        dest = tmp / "installed"
        dest.mkdir()
        r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)], capture_output=True)
        check("the reader writes the bundle's members and no other directory's",
              (r.returncode, {str(p.relative_to(dest)): p.read_bytes() for p in dest.rglob("*") if p.is_file()}),
              (0, {"Info.plist": own}))
    names = (ROOT / "rust/crates/ios32-unzip/src/names.rs").read_text()
    crate = "".join(re.sub(r"//[^\n]*", "", f.read_text())
                    for f in sorted((ROOT / "rust/crates/ios32-unzip/src").glob("*.rs")))
    check("it does not compare as strncasecmp does, to the first NUL and by the locale",
          ("strncasecmp" in crate,
           "name.get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))" in names),
          (False, True))


@tier("mac")
def check_members_that_differ_only_in_case() -> None:
    """Of two members whose paths differ only in case, a volume that folds case keeps the right one.

    A device's volume tells `X.app/GAME` from `X.app/Game`, and an archive may
    hold both: the executable, and sixteen bytes somebody left beside it as a
    signature. A Mac's volume, and so a simulator's, holds one file for the
    two names, and written in archive order the later member replaced the
    earlier -- the sixteen bytes became the executable and the app was
    refused as "file too small to be Mach-O". Where the destination already
    holds the other spelling, the first member written is kept and the later
    one is named, except that the member spelt exactly as the Info.plist
    spells CFBundleExecutable is always the one kept under that name. The
    installer and the corpus's extraction do the same.
    """
    print("\nmembers that differ only in case")
    from tools.compat import corpus  # noqa: PLC0415

    binary = bytes.fromhex("cefaedfe0c000000") + bytes(range(256)) * 16
    note = b"Signed by nobody"
    info = plistlib.dumps({"CFBundleExecutable": "GAME", "CFBundleIdentifier": "t.case",
                           "CFBundleName": "Case"})

    def unzip(ipa: Path, dest: Path) -> tuple[int, list[str]]:
        r = subprocess.run([str(M32RUN), "--unzip", str(ipa), str(dest)],
                           capture_output=True, text=True)
        return r.returncode, re.findall(r"^shadowed (.+)$", r.stdout, re.M)

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "fold").write_bytes(b"")
        folds = (tmp / "FOLD").exists()
        if not folds:
            print("  note: this volume tells case apart; both members are written")

        def archive(name: str, members: list[tuple[str, bytes]]) -> Path:
            p = tmp / name
            with zipfile.ZipFile(p, "w", zipfile.ZIP_DEFLATED) as z, \
                    warnings.catch_warnings():
                warnings.simplefilter("ignore")  # the same name twice is meant
                for rel, data in members:
                    z.writestr("Payload/Case.app/" + rel, data)
            return p

        def both(name: str, members: list[tuple[str, bytes]]):
            """The installer's result and the corpus's, for one archive."""
            ipa = archive(name + ".ipa", members)
            rc, shadowed = unzip(ipa, tmp / (name + "-cxx"))
            app = corpus.App(key=name, path="", source=str(ipa), identifier="t.case",
                             name="Case", version="1", executable="GAME",
                             archive=str(ipa), inner="Payload/Case.app/")
            with contextlib.redirect_stdout(io.StringIO()) as said:
                corpus.extract(app, tmp / (name + "-py"), everything=True)
            return rc, shadowed, tmp / (name + "-cxx"), tmp / (name + "-py"), said.getvalue()

        rc, shadowed, cxx, py, said = both(
            "after", [("Info.plist", info), ("GAME", binary), ("Game", note)])
        check("the executable written first is still the executable, in both extractions",
              (rc, (cxx / "GAME").read_bytes() == binary, (py / "GAME").read_bytes() == binary),
              (0, True, True))
        if folds:
            check("...and the member that would have replaced it is named",
                  (shadowed, "Game" in said and "not kept" in said), (["Game"], True))
        else:
            check("...and the other member is beside it, nothing left out",
                  (shadowed, (cxx / "Game").read_bytes(), (py / "Game").read_bytes()),
                  ([], note, note))

        rc, shadowed, cxx, py, said = both(
            "before", [("Game", note), ("Info.plist", info), ("GAME", binary)])
        check("the executable written second replaces the other spelling, by its exact name",
              (rc, (cxx / "GAME").read_bytes() == binary, (py / "GAME").read_bytes() == binary),
              (0, True, True))
        check("...and is listed under that name, in both",
              ("GAME" in os.listdir(cxx), "GAME" in os.listdir(py)), (True, True))
        if folds:
            check("...the one it replaced named and gone",
                  (shadowed, "Game" in os.listdir(cxx), "Game" in os.listdir(py)),
                  (["Game"], False, False))

        rc, shadowed, cxx, py, said = both(
            "plain", [("Info.plist", info), ("GAME", binary),
                      ("Data/level.bin", b"first"), ("data/Level.bin", b"second"),
                      ("Data/other.bin", b"other"), ("Data/other.bin", b"again")])
        want = b"first"
        check("of two resources the first written is kept, under a folded directory too",
              ((cxx / "Data/level.bin").read_bytes(), (py / "Data/level.bin").read_bytes(),
               shadowed == (["data/Level.bin"] if folds else [])),
              (want, want, True))
        check("...and a member of the very same name written twice is the later, as before",
              ((cxx / "Data/other.bin").read_bytes(), (py / "Data/other.bin").read_bytes()),
              (b"again", b"again"))

    # Where the reader holds the two rules: the volume is asked, so a
    # device's keeps both, and the name that wins is the Info.plist's own,
    # composed.
    rs = (ROOT / "rust/crates/ios32-unzip/src/extract.rs").read_text()
    asked = rs[rs.index("    fn yields_to_another_spelling(&mut self, rel: &[u8], path: &[u8])"):]
    asked = asked[:asked.index("\n    }\n")]
    write = rs[rs.index("    fn write_file(&mut self, e: &Entry<'_>, rel: &[u8])"):]
    check("the installer asks the volume, so a device's keeps both, before it makes the member's file",
          ("let earlier = self.written.get(&folded).filter(|spelling| spelling.as_slice() != rel).cloned();"
           in asked,
           "let Some(earlier) = earlier.filter(|_| fs::symlink_metadata(path_of(path)).is_ok()) "
           "else { return Ok(false) };" in asked,
           0 < write.index("if self.yields_to_another_spelling(rel, &path)? {")
           < write.index("let mut sink = Sink::file(file);")), (True, True, True))
    check("...and the name that wins is the Info.plist's own, composed",
          ("        let chosen = self.executables()?.chosen().to_vec();\n"
           "        if self.host.normalize(rel, false) != chosen {\n"
           "            self.shadowed.push(rel.to_vec());\n            return Ok(true);" in asked,
           "        CFStringNormalize(ms, NORMALIZATION_FORM_C);\n" in
           (ROOT / "rust/crates/ios32-unzip/src/foundation.rs").read_text()),
          (True, True))
    check("...and the name that wins there is the Info.plist's own, composed",
          ("let chosen = self.executables()?.chosen().to_vec();" in asked,
           "if self.host.normalize(rel, false) != chosen {" in asked,
           "    fn chosen(&self) -> &[u8] {\n"
           "        self.named.as_deref().unwrap_or(&self.bundles_own)\n" in rs,
           "let named = self.host.plist_executable(sink.bytes()).map(|named| "
           "self.host.normalize(&named, false));" in rs), (True, True, True, True))


def _self_bound_macho() -> bytes:
    """A classic image that binds against a symbol of its own, six ways.

    `_S` is defined at 0x2030 and `_imp` is not defined at all. Three external
    relocations name `_S` from slots holding 12, 0x44 and 0; one names `_imp`
    from a slot holding 8. The indirect table names `_S` twice more: from a
    non-lazy pointer that already holds 0x2030, as a prebound one would, and
    from a lazy pointer that holds its binding helper, 0x1800.
    """
    def sect(name, seg, addr, size, off, flags, r1=0):
        return struct.pack("<16s16s9I", name, seg, addr, size, off, 2, 0, 0, flags, r1, 0)

    def segcmd(name, vm, vs, fo, fs, sects, prot):
        body = b"".join(sects)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vm, vs, fo, fs,
                           prot, prot, len(sects), 0) + body

    text = segcmd(b"__TEXT", 0x1000, 0x1000, 0, 0x1000,
                  [sect(b"__text", b"__TEXT", 0x1800, 8, 0x800, 0x80000400)], 5)
    data = segcmd(b"__DATA", 0x2000, 0x1000, 0x1000, 0x1000,
                  [sect(b"__nl_symbol_ptr", b"__DATA", 0x2000, 4, 0x1000, 6, 0),
                   sect(b"__la_symbol_ptr", b"__DATA", 0x2004, 4, 0x1004, 7, 1),
                   sect(b"__const", b"__DATA", 0x2010, 0x30, 0x1010, 0)], 3)
    symoff, stroff, indoff, reloff = 0x1100, 0x1120, 0x1140, 0x1150
    symtab = struct.pack("<6I", 2, 24, symoff, 2, stroff, 12)
    dysym = struct.pack("<20I", 0xb, 80, 0, 0, 0, 1, 1, 1, 0, 0, 0, 0, 0, 0,
                        indoff, 2, reloff, 4, 0, 0)
    regs = [0] * 17
    regs[15] = 0x1800
    thread = struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs)
    cmds = text + data + symtab + dysym + thread
    hdr = struct.pack("<7I", 0xfeedface, 12, 6, 2, 5, len(cmds), 0x85)
    out = bytearray(0x2000)
    out[:len(hdr) + len(cmds)] = hdr + cmds
    out[0x800:0x808] = bytes.fromhex("1eff2fe1" "1eff2fe1")   # bx lr, twice
    struct.pack_into("<2I", out, 0x1000, 0x2030, 0x1800)      # prebound; the helper
    struct.pack_into("<4I", out, 0x1010, 12, 0x44, 0, 8)       # the four addends
    struct.pack_into("<IBBhI", out, symoff, 1, 0x0f, 4, 0, 0x2030)
    struct.pack_into("<IBBhI", out, symoff + 12, 4, 0x01, 0, 0, 0)
    out[stroff:stroff + 12] = b"\0_S\0_imp\0\0\0\0"
    struct.pack_into("<2I", out, indoff, 0, 0)
    vanilla = (2 << 25) | (1 << 27)
    struct.pack_into("<8I", out, reloff,
                     0x2010, vanilla | 0, 0x2014, vanilla | 0,
                     0x2018, vanilla | 0, 0x201c, vanilla | 1)
    return bytes(out)


@tier("mac")
def check_a_bind_against_its_own_image_keeps_its_addend() -> None:
    """A relocation against a symbol the image defines is the symbol plus the slot.

    The slot of an external relocation holds an addend and dyld adds the
    symbol to it. The build answers a bind against the image's own definition
    itself, and wrote the bare symbol over the addend. Every entry of a C++
    VTT is such a bind in a classic image whose vtables are weak --
    `construction vtable + 12`, the address point -- so a base constructor of
    a class with a virtual base stored a vptr twelve bytes early, read the
    base's offset out of the vtable before it, and stored the next vptr that
    far from the object: in one image 53 KB up the heap, on every array made.

    An indirect pointer is not such a slot. A prebound one already holds the
    address and a lazy one holds its helper's, and adding either is a pointer
    into nothing; what an import's slot holds is left for the loader, which
    reads the addend out of it when it binds.
    """
    print("\na bind against the image's own symbol keeps its addend")
    from tools.m32 import image as m32image  # noqa: PLC0415

    blob = _self_bound_macho()
    mo = MachO(blob)
    binds = {b.address: (b.symbol, b.addend, b.lazy) for b in mo.binds()}
    check("a relocation's addend is read out of its slot, an indirect pointer's is not",
          binds,
          {0x2000: ("_S", 0, False), 0x2004: ("_S", 0, True),
           0x2010: ("_S", 12, False), 0x2014: ("_S", 0x44, False),
           0x2018: ("_S", 0, False), 0x201c: ("_imp", 8, False)})
    check("the image's own definition goes in with it",
          m32image.local_definitions(mo),
          {0x2000: 0x2030, 0x2004: 0x2030, 0x2010: 0x203c, 0x2014: 0x2074,
           0x2018: 0x2030})

    def slots(img: bytes) -> tuple[dict[int, int], dict[int, int]]:
        f = struct.unpack_from("<8s16I", img, 0)
        n_seg, off_seg, n_bind, off_bind = f[6], f[7], f[10], f[11]
        words = {}
        for i in range(n_seg):
            vm, _vs, doff, dsize, _p, _n = struct.unpack_from(
                "<6I", img, off_seg + i * m32image.SEGMENT_SIZE)
            for a in (0x2000, 0x2004, 0x2010, 0x2014, 0x2018, 0x201c):
                if vm <= a and a + 4 <= vm + dsize:
                    words[a] = struct.unpack_from("<I", img, doff + a - vm)[0]
        flags = {}
        for i in range(n_bind):
            a, _s, _l, fl = struct.unpack_from("<4I", img, off_bind + i * m32image.BIND_SIZE)
            flags[a] = fl & m32image.BIND_FLAG_WEAK_COALESCE
        return words, flags

    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "self.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("both builders take it", (py.returncode, cxx.returncode), (0, 0))
        if py.returncode or cxx.returncode:
            return
        built = (Path(tmp) / "cxx.i32").read_bytes()
        check("...and write the same image",
              built == (Path(tmp) / "py.i32").read_bytes(), True)
        words, flags = slots(built)
        check("the image holds symbol plus addend where a relocation had one",
              (words.get(0x2010), words.get(0x2014), words.get(0x2018)),
              (0x203c, 0x2074, 0x2030))
        check("...the bare symbol in an indirect slot, whatever the slot held",
              (words.get(0x2000), words.get(0x2004)), (0x2030, 0x2030))
        check("...and an import's addend where the loader will look for it",
              words.get(0x201c), 8)
        check("the binds it answered are passed over at load, and the import is not",
              flags,
              {0x2000: 2, 0x2004: 2, 0x2010: 2, 0x2014: 2, 0x2018: 2, 0x201c: 0})

    # The reader is rust/crates/ios32-macho, and the image's writer
    # rust/crates/ios32-image: the rule the C++ of each had (relocBinds and
    # classicBind in lower/macho.cpp, localDefinitions in lower/image.cpp) is
    # held where it now is.
    dyld = read_source("rust/crates/ios32-macho/src/dyld.rs")
    reloc = dyld[dyld.index("    fn reloc_binds(&self, sink: &mut BindSink<'_, 'a>) -> Res<()> {"):]
    reloc = reloc[:reloc.index("\n    }\n")]
    classic = dyld[dyld.index("    fn classic_bind(&self, addr: u32, sym: &Symbol<'a>, kind: BindKind) -> BindEntry<'a> {"):]
    classic = classic[:classic.index("\n    }\n")]
    check("the reader reads the slot in reloc_binds and nowhere an indirect bind is made: nought where a "
          "classic bind is",
          ("if let Ok(slot) = self.read_u32(addr) {" in reloc and "i64::from(slot as i32)" in reloc,
           "        addend: 0,\n" in classic, "read_u32" in classic),
          (True, True, False))
    check("...and the writer adds it to the definition",
          "out.push((b.address, value.wrapping_add(b.addend as u32)));"
          in read_source("rust/crates/ios32-image/src/writer.rs"), True)


@tier("mac")
def check_a_bind_to_a_nameless_symbol_of_its_own() -> None:
    """A bind whose symbol has no name is answered by the symbol its index named.

    A tool for stripping an image zeroes the name of every weak definition and
    leaves the rest of the record: its section, its value, the external bit.
    The indirect table and the external relocations name a symbol by index, so
    dyld bound them without the string. The build looked a definition up by
    name and dropped a bind that had none, so each such slot kept the nought
    the file held: the vtable and type_info pointers of every class with an
    inline virtual, in an image with 882 names gone, and 3 of its 35
    initialisers stopped on them.

    The fixture is the self-bound image of the check above with `_S` zeroed in
    the string table. Every slot has to hold what it held with the name there.
    """
    print("\na bind to a nameless symbol of the image's own")
    from tools.m32 import image as m32image  # noqa: PLC0415

    named = _self_bound_macho()
    blob = bytearray(named)
    at = blob.index(b"\0_S\0_imp\0")
    blob[at + 1:at + 3] = b"\0\0"
    blob = bytes(blob)
    mo = MachO(blob)
    check("the symbol has no name, and is still defined where it was",
          [(sym.name, sym.value) for sym in mo.symbols], [("", 0x2030), ("_imp", 0)])
    check("each bind carries the definition its index named",
          {b.address: (b.symbol, getattr(b, "definition", None)) for b in mo.binds()},
          {0x2000: ("", 0x2030), 0x2004: ("", 0x2030), 0x2010: ("", 0x2030),
           0x2014: ("", 0x2030), 0x2018: ("", 0x2030), 0x201c: ("_imp", None)})
    check("the image's own definition goes in, as it did by name",
          m32image.local_definitions(mo), m32image.local_definitions(MachO(named)))

    def read(img: bytes) -> tuple[dict[int, int], dict[int, int]]:
        f = struct.unpack_from("<8s16I", img, 0)
        n_seg, off_seg, n_bind, off_bind = f[6], f[7], f[10], f[11]
        words = {}
        for i in range(n_seg):
            vm, _vs, doff, dsize, _p, _n = struct.unpack_from(
                "<6I", img, off_seg + i * m32image.SEGMENT_SIZE)
            for a in (0x2000, 0x2004, 0x2010, 0x2014, 0x2018, 0x201c):
                if vm <= a and a + 4 <= vm + dsize:
                    words[a] = struct.unpack_from("<I", img, doff + a - vm)[0]
        flags = {}
        for i in range(n_bind):
            a, _s, _l, fl = struct.unpack_from("<4I", img, off_bind + i * m32image.BIND_SIZE)
            flags[a] = fl & m32image.BIND_FLAG_WEAK_COALESCE
        return words, flags

    with tempfile.TemporaryDirectory() as tmp:
        built = {}
        for name, data in (("named", named), ("nameless", blob)):
            src = Path(tmp) / f"{name}.bin"
            src.write_bytes(data)
            py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                                 str(Path(tmp) / f"{name}-py.i32")], capture_output=True,
                                text=True, cwd=ROOT)
            cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                                  str(Path(tmp) / f"{name}-cxx.i32")], capture_output=True,
                                 text=True)
            check(f"both builders take the {name} image", (py.returncode, cxx.returncode),
                  (0, 0))
            if py.returncode or cxx.returncode:
                return
            built[name] = (Path(tmp) / f"{name}-cxx.i32").read_bytes()
            check("...and write the same image",
                  built[name] == (Path(tmp) / f"{name}-py.i32").read_bytes(), True)
        words, flags = read(built["nameless"])
        check("every slot holds what it held with the name there",
              words, read(built["named"])[0])
        check("...the definition and each relocation's addend",
              (words.get(0x2000), words.get(0x2004), words.get(0x2010), words.get(0x2014),
               words.get(0x2018), words.get(0x201c)),
              (0x2030, 0x2030, 0x203c, 0x2074, 0x2030, 8))
        check("a bind with no name leaves no record for the loader, and the import "
              "keeps its own", flags, {0x201c: 0})

    dyld = read_source("rust/crates/ios32-macho/src/dyld.rs")
    classic = dyld[dyld.index("    fn classic_bind(&self, addr: u32, sym: &Symbol<'a>, kind: BindKind) -> BindEntry<'a> {"):]
    classic = classic[:classic.index("\n    }\n")]
    check("the reader carries the definition in the bind, for a symbol the image defines",
          ("let defined_here = !sym.is_stab() && sym.is_external() && sym.is_here();" in classic,
           "definition: defined_here.then(|| sym.pointer())," in classic,
           "self.value | u32::from(self.is_thumb())" in read_source("rust/crates/ios32-macho/src/lib.rs")),
          (True, True, True))
    check("...and the writer answers a nameless bind with it",
          "let value = if b.symbol.is_empty() { b.definition } else { defined.get(b.symbol).copied() };"
          in read_source("rust/crates/ios32-image/src/writer.rs"), True)


def _top_page_macho(slot: int) -> bytes:
    """A classic image whose last segment is the top page of the address space.

    `__HIGH` is at 0xFFFFF000 with 0x800 bytes behind it, and a non-lazy
    pointer at `slot` names `_S`, which the image defines at 0x2030.
    """
    def sect(name, seg, addr, size, off, flags, r1=0):
        return struct.pack("<16s16s9I", name, seg, addr, size, off, 2, 0, 0, flags, r1, 0)

    def segcmd(name, vm, vs, fo, fs, sects, prot):
        body = b"".join(sects)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vm, vs, fo, fs,
                           prot, prot, len(sects), 0) + body

    text = segcmd(b"__TEXT", 0x1000, 0x1000, 0, 0x1000,
                  [sect(b"__text", b"__TEXT", 0x1800, 8, 0x800, 0x80000400)], 5)
    data = segcmd(b"__DATA", 0x2000, 0x1000, 0x1000, 0x1000,
                  [sect(b"__const", b"__DATA", 0x2010, 0x30, 0x1010, 0)], 3)
    high = segcmd(b"__HIGH", 0xFFFFF000, 0x800, 0x2000, 0x800,
                  [sect(b"__nl_symbol_ptr", b"__HIGH", slot, 4, 0x2000, 6, 0)], 3)
    symoff, stroff, indoff = 0x1100, 0x1120, 0x1140
    symtab = struct.pack("<6I", 2, 24, symoff, 1, stroff, 4)
    dysym = struct.pack("<20I", 0xb, 80, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0,
                        indoff, 1, 0, 0, 0, 0)
    regs = [0] * 17
    regs[15] = 0x1800
    thread = struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs)
    cmds = text + data + high + symtab + dysym + thread
    hdr = struct.pack("<7I", 0xfeedface, 12, 6, 2, 6, len(cmds), 0x85)
    out = bytearray(0x2800)
    out[:len(hdr) + len(cmds)] = hdr + cmds
    out[0x800:0x808] = bytes.fromhex("1eff2fe1" "1eff2fe1")   # bx lr, twice
    struct.pack_into("<IBBhI", out, symoff, 1, 0x0f, 2, 0, 0x2030)
    out[stroff:stroff + 4] = b"\0_S\0"
    struct.pack_into("<I", out, indoff, 0)
    return bytes(out)


@tier("mac")
def check_a_slot_that_hangs_over_the_last_address_has_no_payload() -> None:
    """A bind slot whose four bytes end past 0xFFFFFFFF is in no segment's payload.

    The build answers a bind against the image's own definition by writing
    the address into the slot's place in the payload, and finds the place by
    asking which segment's payload holds all four bytes. Both builders asked
    in 32 bits, `addr + 4 <= vmaddr + data_size`, and of a segment at
    0xFFFFF000 with 0x800 bytes behind it the slot 0xFFFFFFFE ends at 2: it
    was answered 0xFFE, past the payload, and the word was written there --
    past the end of the image being put together when that payload is the
    last, into whatever the host's heap had next. tools/m32/image.py counts
    in integers that do not wrap and always refused it, so the two builders
    being the same could not show it. Each was made to count the end where
    it does not wrap; the C++ answer is deleted since, the Rust one is what
    the build asks, it and the Python refuse in the same words, and the C++
    that lays the image out writes no word it has not first found inside it.
    """
    print("\na slot that hangs over the last address has no payload")
    lower = read_source("rust/crates/ios32-core/src/build.rs")
    writer = read_source("rust/crates/ios32-image/src/writer.rs")
    check("where a slot's payload is is asked of the writer, and no sum of an address and four is made in the build",
          ("let Some(into) = payload_offset(&seg_recs, addr) else {" in lower,
           "addr + 4" in lower, "addr.wrapping_add(4)" in lower), (True, False, False))
    rust = writer[writer.index("pub fn payload_offset(segments: &[SegmentRecord], addr: u32) -> Option<u32> {"):]
    rust = rust[:rust.index("\n}\n")]
    check("...which counts it from the segment's start, where nothing wraps",
          ("let into = addr.checked_sub(s.vmaddr)?;" in rust,
           "(u64::from(into) + 4 <= u64::from(s.data_size)).then(|| s.data_off.wrapping_add(into))" in rust,
           "addr.wrapping_add(4)" in rust), (True, True, False))
    put = lower[lower.index("fn put32_at(out: &mut [u8], at: usize, v: u32) -> Result<(), Failed> {"):]
    put = put[:put.index("\n}\n")]
    check("a word is written over the image only where all four bytes are inside it",
          ("    match at.checked_add(4).and_then(|end| out.get_mut(at..end)) {\n" in put,
           "None => Err(Failed::Refused(format!(\"a word at offset {at} is outside the image's {len} bytes\")))," in put,
           "put32_at(&mut out, off_payload as usize + into as usize, value)?;" in lower,
           lower.count("put32_at(&mut out, ")), (True, True, True, 1))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return

    def built(name: str, blob: bytes) -> list:
        """What the Python and the C++ said of it with the reader each way, and
        whether the images are one."""
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / f"{name}.bin"
            src.write_bytes(blob)
            py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                                 str(Path(tmp) / "py.i32")], capture_output=True, text=True, cwd=ROOT)
            said = [(py.returncode != 0, (py.stderr.strip().splitlines() or [""])[-1])]
            images = [(Path(tmp) / "py.i32").read_bytes()] if py.returncode == 0 else []
            out = Path(tmp) / "app.i32"
            r = subprocess.run([str(M32RUN), "--build-image", str(src), str(out)],
                               capture_output=True, text=True)
            said.append((r.returncode != 0,
                         re.sub(r"\033\[[0-9;]*m", "", r.stderr).strip().splitlines()[-1:]))
            if r.returncode == 0:
                images.append(out.read_bytes())
            return said, images

    refusal = "bind target 0xfffffffe has no segment payload behind it"
    said, images = built("top-over", _top_page_macho(0xFFFFFFFE))
    check("a slot at 0xfffffffe is refused by the Python and by the build the app runs, in the same words",
          (said, len(images)),
          ([(True, f"ValueError: {refusal}"), (True, [f"build-image failed: {refusal}"])], 0))
    # The control: the last slot the payload does hold is written, by both alike.
    said, images = built("top-inside", _top_page_macho(0xFFFFF7FC))
    words = set()
    for img in images:
        n_seg, off_seg = struct.unpack_from("<2I", img, 8 + 5 * 4)
        for i in range(n_seg):
            vm, _vs, doff, dsize, _p, _n = struct.unpack_from("<6I", img, off_seg + i * 24)
            if vm == 0xFFFFF000:
                words.add((dsize, struct.unpack_from("<I", img, doff + 0x7FC)[0], len(img) - doff))
    check("...and the last slot the payload holds is answered, the two images one",
          ([refused for refused, _ in said], len(images), len(set(images)), words),
          ([False, False], 2, 1, {(0x800, 0x2030, 0x800)}))


@tier("mac")
def check_a_library_name_runs_past_its_command() -> None:
    """A dylib command's name is read to its NUL, wherever its cmdsize ends.

    dyld read a library's name as a C string at the command's address plus
    the name's offset and compared its end with nothing. A tool that adds a
    library to a finished binary appends a command with a cmdsize that covers
    the header's count and lets the name run on into the zero padding that
    follows the load commands; the binary ran on a device. Both builders read
    the name inside the command and refused the whole app: "unterminated
    string at 0x18". They read it from the file now, and a name that reaches
    the end of the file without a NUL is still refused.
    """
    print("\na library name runs past its load command")
    name = b"@executable_path/Injected.dylib"
    blob = bytearray(_self_bound_macho())
    ncmds, sizeofcmds = struct.unpack_from("<2I", blob, 16)
    at = 28 + sizeofcmds
    # struct dylib_command, with a cmdsize of 32: eight bytes of a name of
    # thirty-one, and the rest in the padding before __text.
    struct.pack_into("<6I", blob, at, 0xc, 32, 24, 2, 0x10000, 0x10000)
    blob[at + 24:at + 24 + len(name)] = name
    struct.pack_into("<2I", blob, 16, ncmds + 1, sizeofcmds + 32)
    try:
        dylibs = MachO(bytes(blob)).dylibs
    except ValueError as e:
        dylibs = f"refused: {e}"
    check("the name is whole, read to its NUL past cmdsize", dylibs, [name.decode()])
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "injected.bin"
        src.write_bytes(bytes(blob))
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("both builders take it", (py.returncode, cxx.returncode), (0, 0))
        if py.returncode == 0 and cxx.returncode == 0:
            built = (Path(tmp) / "cxx.i32").read_bytes()
            check("...and write the same image, the library named in it",
                  (built == (Path(tmp) / "py.i32").read_bytes(), name in built),
                  (True, True))
        # No NUL between the name and the end of the file.
        tail = bytearray(blob[:at + 24]) + b"x" * 16
        src.write_bytes(bytes(tail))
        try:
            MachO(bytes(tail))
            refused = False
        except ValueError:
            refused = True
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("a name with no NUL before the end of the file is refused by both",
              (refused, cxx.returncode != 0,
               "unterminated string" in cxx.stdout + cxx.stderr), (True, True, True))
    rs = read_source("rust/crates/ios32-macho/src/lib.rs")
    cmds = rs[rs.index("    fn parse_load_commands(&mut self) -> Res<()> {"):]
    cmds = cmds[:cmds.index("\n    }\n")]
    check("the reader reads both kinds of name from the file's view, not the command's",
          ("LC_ID_DYLIB => self.install_name = Some(data.cstr(pos + body.u32(8)? as usize)?)," in cmds,
           "let name = data.cstr(pos + body.u32(8)? as usize)?;" in cmds,
           "body.cstr(" in cmds), (True, True, False))


def _prebound_macho(thumb: bool) -> bytes:
    """_self_bound_macho as a prebound image, with `_S` a weak definition.

    MH_PREBOUND set, `_S` marked N_WEAK_DEF (and N_ARM_THUMB_DEF when `thumb`),
    and the four relocated slots holding what prebinding leaves in them rather
    than addends: `_S` itself, `_S + 12`, an address outside `_S`'s section
    (the addend lost), and `_imp`'s 8 -- an import's n_value is zero, so its
    slot is its addend either way.
    """
    out = bytearray(_self_bound_macho())
    struct.pack_into("<I", out, 24, 0x85 | 0x10)                     # MH_PREBOUND
    struct.pack_into("<h", out, 0x1100 + 6, 0x80 | (0x08 if thumb else 0))
    bit = 1 if thumb else 0
    struct.pack_into("<4I", out, 0x1010, 0x2030 | bit, 0x203c | bit, 0x1800, 8)
    return bytes(out)


@tier("mac")
def check_a_prebound_slot_holds_its_address_not_its_addend() -> None:
    """A prebound image's relocated slot is the symbol plus the addend, already.

    Prebinding leaves the address it worked out in the slot, and dyld, which
    relocates such an image anyway, takes the symbol's n_value back off to get
    the addend. Read as the addend whole, every pointer an iOS 2 app's linker
    put at its own weak definition -- the inline virtuals of its vtables, its
    type_info pointers -- came out at twice its address, and the first virtual
    call went into __LINKEDIT and stopped on "no IR at pc".

    dyld's rule for a weak definition in the image: the slot less n_value (and
    less the Thumb bit) when the slot points into the definition's own section,
    otherwise zero. An import's n_value is zero here, so its slot still reads
    whole. The image of such a binary is flagged, and the launcher converts
    again exactly the images of prebound binaries built without the flag.
    """
    print("\na prebound slot holds its address, not its addend")
    from tools.m32 import image as m32image  # noqa: PLC0415

    for thumb in (False, True):
        blob = _prebound_macho(thumb)
        mo = MachO(blob)
        bit = 1 if thumb else 0
        label = "Thumb" if thumb else "ARM"
        addends = {b.address: b.addend for b in mo.binds() if b.address >= 0x2010}
        check(f"{label}: the addend is what is left after n_value",
              addends, {0x2010: 0, 0x2014: 12, 0x2018: 0, 0x201c: 8})
        check(f"{label}: ...so the definition goes in once, not twice",
              {a: v for a, v in m32image.local_definitions(mo).items() if a >= 0x2010},
              {0x2010: 0x2030 | bit, 0x2014: 0x203c | bit, 0x2018: 0x2030 | bit})
        check(f"{label}: ...three of the four slots read differently than they did",
              mo.prebinding_fixes(), 3)
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "prebound.bin"
            src.write_bytes(blob)
            py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                                 str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                                cwd=ROOT)
            cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                                  str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
            check(f"{label}: both builders take it", (py.returncode, cxx.returncode), (0, 0))
            if py.returncode or cxx.returncode:
                continue
            built = (Path(tmp) / "cxx.i32").read_bytes()
            check(f"{label}: ...write the same image, and flag it",
                  (built == (Path(tmp) / "py.i32").read_bytes(),
                   struct.unpack_from("<I", built, 12)[0] & m32image.FLAG_PREBINDING_ADDENDS),
                  (True, m32image.FLAG_PREBINDING_ADDENDS))

    # The same binary unprebound reads every slot whole, as before, and its
    # image carries no flag -- which is what keeps every other app's image the
    # same bytes and keeps the launcher from converting it again.
    plain = MachO(_self_bound_macho())
    check("an image that is not prebound changes nothing and is not flagged",
          (plain.prebinding_fixes(),
           any(b.addend == 12 for b in plain.binds() if b.address == 0x2010)),
          (0, True))
    rt = read_source("core/host/guest_runtime.mm")
    i = rt.index("BOOL imageIsCurrent(NSString* path, NSString* binary) {")
    current = rt[i:rt.index("\n}\n", i)]
    check("the launcher converts again only a prebound image built without the flag",
          ("if (!(hdr->flags & ios32::kFlagPrebindingAddends) && binary.length) {" in current,
           "ios32_image_prebinding_fixes_for(" in current,
           current.index("kFlagPrebindingAddends") < current.index("if (!hdr->off_standin")),
          (True, True, True))
    wrs = read_source("rust/crates/ios32-image/src/launcher.rs")
    i = wrs.index("pub fn prebinding_fixes_for(file: &[u8]) -> Res<u32> {")
    fixes = wrs[i:wrs.index("\n}\n", i)]
    check("...looking at the headers before it parses anything, and its refusal of a file counts as none",
          (fixes.index("    if !any {\n        return Ok(0);\n    }\n") < fixes.index("MachO::parse(file)"),
           "launcher::prebinding_fixes_for(unsafe { borrowed(macho, len) }).unwrap_or(0)"
           in read_source("rust/crates/ios32-core/src/image.rs")),
          (True, True))


def _arm_island_macho() -> bytes:
    """A stripped image whose ARM function is named only by a swept Thumb `blx`.

    A Thumb function at 0x1800, seeded through a local pointer, returns at
    once; the `blx #0x1810` behind it is reached by nothing but the sweep, and
    0x1810 is an ARM `push {r7, lr}; pop {r7, pc}` inside the Thumb function's
    range. The entry is an ARM `bx lr` at 0x1818, which ends that range.
    """
    def sect(name, seg, addr, size, off, flags, r1=0):
        return struct.pack("<16s16s9I", name, seg, addr, size, off, 2, 0, 0, flags, r1, 0)

    def segcmd(name, vm, vs, fo, fs, sects, prot):
        body = b"".join(sects)
        return struct.pack("<2I16s8I", 1, 56 + len(body), name, vm, vs, fo, fs,
                           prot, prot, len(sects), 0) + body

    text = segcmd(b"__TEXT", 0x1000, 0x1000, 0, 0x1000,
                  [sect(b"__text", b"__TEXT", 0x1800, 0x20, 0x800, 0x80000400)], 5)
    data = segcmd(b"__DATA", 0x2000, 0x1000, 0x1000, 0x1000,
                  [sect(b"__nl_symbol_ptr", b"__DATA", 0x2000, 4, 0x1000, 6, 0)], 3)
    symoff, stroff, indoff = 0x1100, 0x1110, 0x1120
    symtab = struct.pack("<6I", 2, 24, symoff, 1, stroff, 8)
    dysym = struct.pack("<20I", 0xb, 80, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                        indoff, 1, 0, 0, 0, 0)
    regs = [0] * 17
    regs[15] = 0x1818
    thread = struct.pack("<4I17I", 5, 16 + 68, 1, 17, *regs)
    cmds = text + data + symtab + dysym + thread
    hdr = struct.pack("<7I", 0xfeedface, 12, 6, 2, 5, len(cmds), 0x85)
    out = bytearray(0x2000)
    out[:len(hdr) + len(cmds)] = hdr + cmds
    out[0x800:0x804] = bytes.fromhex("7047" "00bf")          # bx lr; nop
    out[0x804:0x808] = bytes.fromhex("00f004e8")            # blx #0x1810
    out[0x808:0x810] = bytes.fromhex("00bf00bf00bf00bf")    # nop x4
    out[0x810:0x818] = bytes.fromhex("80402de98080bde8")    # push {r7, lr}; pop {r7, pc}
    out[0x818:0x81c] = bytes.fromhex("1eff2fe1")            # bx lr, the entry
    struct.pack_into("<I", out, 0x1000, 0x1801)
    struct.pack_into("<IBBhI", out, symoff, 1, 1, 0, 0, 0)
    out[stroff:stroff + 8] = b"\0_f\0\0\0\0\0"
    struct.pack_into("<I", out, indoff, C.INDIRECT_SYMBOL_LOCAL)
    return bytes(out)


@tier("mac")
def check_arm_entries_from_the_sweep() -> None:
    """A swept Thumb `blx` to an ARM entry shape is walked in ARM.

    Swept code is read in the mode of the seed above it, and a stripped image's
    ARM branch islands and VFP functions are named only by such a `blx`: read
    in the seed's mode, the first island is an undefined instruction.
    """
    print("\nARM entries from the sweep")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    blob = _arm_island_macho()
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the blx behind the return is the sweep's, in Thumb",
          (cm.thumb_at.get(0x1804), 0x1804 in cm.unverified), (True, True))
    check("...and what it names is ARM, unverified, and the prologue it is",
          (cm.thumb_at.get(0x1810), 0x1810 in cm.unverified,
           cm.full(0x1810).mnemonic if 0x1810 in cm.instructions else None,
           cm.thumb_at.get(0x1814)),
          (False, True, "push", False))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "island.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))


def _stripped_thumb_macho(size: int, entry: int, code: dict[int, str]) -> bytes:
    """_arm_island_macho's image with a __text of `size` bytes holding `code`.

    A Thumb function at 0x1800 is seeded through the local pointer, the entry
    is `entry`, and nothing else is named: no symbol, no function start.
    `code` is hex by address.
    """
    blob = bytearray(_arm_island_macho())
    blob[0x800:0x820] = b"\0" * 0x20
    struct.pack_into("<I", blob, blob.index(b"__text\0") + 36, size)
    at = blob.index(struct.pack("<4I", 5, 16 + 68, 1, 17))
    struct.pack_into("<I", blob, at + 16 + 15 * 4, entry)
    for addr, hexbytes in code.items():
        raw = bytes.fromhex(hexbytes)
        blob[addr - 0x1000:addr - 0x1000 + len(raw)] = raw
    return bytes(blob)


def _both_builders(name: str, blob: bytes) -> tuple:
    """`blob` through both image builders: their exit codes, whether the two
    images are the same bytes, the C++ image, and what the Python said."""
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / f"{name}.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        ok = py.returncode == 0 and cxx.returncode == 0
        img = (Path(tmp) / "cxx.i32").read_bytes() if ok else b""
        same = (Path(tmp) / "py.i32").read_bytes() == img if ok else None
        return py.returncode, cxx.returncode, same, img, py.stdout + py.stderr


def _image_records(img: bytes) -> dict[int, tuple[int, int, int]]:
    """Guest address -> (op, cond byte, flags) of each record in an image."""
    from tools.m32 import ir as IR  # noqa: PLC0415
    n_code, off_code, pcmap_base, n_pcmap, off_pcmap = struct.unpack_from(
        "<5I", img, 8 + 17 * 4)
    out = {}
    for slot in range(n_pcmap):
        idx = struct.unpack_from("<I", img, off_pcmap + slot * 4)[0]
        if idx >= n_code:
            continue
        out[pcmap_base + slot * 2] = struct.unpack_from(
            "<HBB", img, off_code + idx * IR.RECORD_SIZE)
    return out


@tier("mac")
def check_a_switch_helper_with_no_name() -> None:
    """gcc's switch helpers are known by their code where the image has no name for them.

    `blx ___switch8` is followed by its table, and the helper never returns
    behind the call. A binary whose symbol table kept only its exports has no
    name at the helper, the call read as any other, and the table was walked
    as Thumb: two bytes of one read as a `bl` into an ARM function, and a
    call through a pointer arrived on a Thumb record in the middle of ARM
    code.
    """
    print("\na switch helper with no name")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    switch8 = "e55ec001 e150000c 319e00d0 219e00dc e08ec080 e12fff1c"
    helper = b"".join(struct.pack("<I", int(w, 16)) for w in switch8.split()).hex()
    blob = _stripped_thumb_macho(0x60, 0x1858, {
        0x1800: "80b5" "0120",      # push {r7, lr}; movs r0, #1
        0x1804: "00f01ce8",         # blx #0x1840 -- the helper, which nothing names
        0x1808: "01020400",         # the table: count 1; cases at +2 and +4 halfwords
        0x180c: "0a20" "80bd",      # case 0: movs r0, #10; pop {r7, pc}
        0x1810: "1420" "80bd",      # case 1: movs r0, #20; pop {r7, pc}
        0x1840: helper,             # ___switch8's six ARM words
        0x1858: "1eff2fe1"})        # bx lr, the entry
    dis = Disassembler(MachO(blob))
    cm = CodeMap(dis)
    cm.sweep_unreached()
    check("the helper is found by its words, at a word of __text no symbol names",
          dis.switch_helpers, {0x1840: "switch8"})
    check("...so the table behind the call is a table, and no code",
          (len(cm.jump_tables), cm.jump_tables.get(0x1804),
           all(a in cm.table_bytes for a in range(0x1808, 0x180b)), 0x1808 in cm.instructions),
          (1, [0x180c, 0x1810], True, False))
    check("...and the case nothing else reaches is walked",
          (0x1810 in cm.instructions, 0x1810 in cm.unverified, cm.thumb_at.get(0x1810)),
          (True, False, True))
    py, cxx, same, img, said = _both_builders("switch-helper", blob)
    recs = _image_records(img) if img else {}
    check("...and the C++ builder reads it the same way",
          (py, cxx, same, 0x1808 in recs, 0x180a in recs,
           field(said, r"(\d+) jump tables resolved"),
           field(said, r"jump tables resolved, (\d+) not")),
          (0, 0, True, False, False, 1, 0))
    # The same words where they do not start on a word, or with one of them
    # changed, are not the helper.
    off = bytearray(blob)
    off[0x840:0x85a] = b"\0\0" + bytes.fromhex(helper)
    changed = bytearray(blob)
    struct.pack_into("<I", changed, 0x848, 0x319e00d1)
    check("the words off a word boundary, or one word different, are not it",
          (Disassembler(MachO(bytes(off))).switch_helpers,
           Disassembler(MachO(bytes(changed))).switch_helpers), ({}, {}))
    seeds = read_source("rust/crates/ios32-lower/src/map/seeds.rs")
    check("...and the Rust looks only where no symbol names the address, at the words of __text",
          ("SwitchHelper::ALL.into_iter().find(|helper| helper.is_at(rest))" in seeds,
           "                if !claimed.contains(&at) {\n                    out.insert(at, helper);" in seeds,
           "        if !claimed.insert(at) {\n            continue;\n        }" in seeds), (True, True, True))


@tier("mac")
def check_a_table_of_branches_is_walked_whole() -> None:
    """gcc's Thumb-2 switch through a table of `b.w` has every entry walked,
    and an `it` read out of a constant gives nothing its condition.

    `adr rT, table; add.w rT, rT, rI, lsl #2; mov pc, rT` names nothing, so
    the walk went on into the table's first entry and that arm alone. The
    loads in the other arms were the sweep's, the pool's exit was taken at
    the word behind the first arm's constant, and the constant there read as
    `ittt hs`: the arm behind the pool was lowered with the carry for a
    condition, and entered without it skipped its own first loads.
    """
    print("\na table of branches is walked whole")
    from tools.m32 import ir as IR  # noqa: PLC0415
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415

    def switch(guard: str) -> bytes:
        return _stripped_thumb_macho(0x54, 0x1850, {
            0x1800: "80b5",         # push {r7, lr}
            0x1802: guard,          # cmp r0, #2; bhi 0x1828
            0x1806: "00bf",         # nop
            0x1808: "0ff20803",     # adr.w r3, #8 -> 0x1814
            0x180c: "03eb8003",     # add.w r3, r3, r0, lsl #2
            0x1810: "9f46",         # mov pc, r3
            0x1812: "00bf",         # nop -- padding
            0x1814: "00f004b8",     # b.w 0x1820
            0x1818: "00f004b8",     # b.w 0x1824
            0x181c: "00f00ab8",     # b.w 0x1834
            0x1820: "0248" "80bd",  # arm 0: ldr r0, [pc, #8] -> 0x182c; pop {r7, pc}
            0x1824: "0248" "80bd",  # arm 1: ldr r0, [pc, #8] -> 0x1830; pop {r7, pc}
            0x1828: "0020" "80bd",  # default: movs r0, #0; pop {r7, pc}
            0x182c: "11111111",     # arm 0's constant
            0x1830: "22bf5600",     # arm 1's: 0x0056bf22, `ittt hs; lsls r6, r2, #1`
            0x1834: "dff80c10",     # arm 2: ldr.w r1, [pc, #12] -> 0x1844
            0x1838: "dff80c00",     #        ldr.w r0, [pc, #12] -> 0x1848
            0x183c: "0844" "80bd",  #        add r0, r1; pop {r7, pc}
            0x1840: "00bf" "00bf",  # nop; nop
            0x1844: "05000000",     # .word 5
            0x1848: "07000000",     # .word 7
            0x1850: "1eff2fe1"})    # bx lr, the entry

    def conds(recs: dict) -> tuple:
        return tuple((recs[a][1] & 0x0F) if a in recs else None for a in (0x1834, 0x1838))

    blob = switch("0228" "10d8")
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("each entry of the table is walked, and each arm through its own",
          (cm.jump_tables.get(0x1810),
           [a in cm.instructions and a not in cm.unverified for a in (0x1818, 0x181c, 0x1824, 0x1834)],
           0x1812 in cm.unverified),
          ([0x1814, 0x1818, 0x181c], [True] * 4, True))
    check("...so the second arm's constant is one, and is not read as an `it`",
          (0x1830 in cm.literal_words, 0x1830 in cm.instructions and 0x1830 not in cm.unverified,
           cm.full(0x1834).mnemonic, cm.full(0x1838).mnemonic),
          (True, False, "ldr.w", "ldr.w"))
    py, cxx, same, img, said = _both_builders("branch-table", blob)
    check("...and the arm behind it is unconditional in both builders' image",
          (py, cxx, same, conds(_image_records(img)) if img else None,
           field(said, r"(\d+) jump tables resolved")),
          (0, 0, True, (IR.COND_AL, IR.COND_AL), 1))
    # With no range check in front it is no table anyone can count, and the
    # write to pc ends the walk's straight line (the lowering's revision 14):
    # the entries, the arms and the constant behind it are the sweep's. The
    # swept load names the constant's word, and the arm behind it is read
    # unconditional all the same.
    blob = switch("00bf" "00bf")
    cm = CodeMap(Disassembler(MachO(blob)))
    check("with no guard the walk ends at the write to pc, and takes no entry, no arm and no constant",
          (cm.jump_tables.get(0x1810), 0x1814 in cm.instructions, 0x1818 in cm.instructions,
           0x1830 in cm.instructions, 0x1834 in cm.instructions, 0x1830 in cm.literal_words),
          (None, False, False, False, False, False))
    cm.sweep_unreached()
    check("...and the sweep reads the arms, names the constant's word and leaves the arm behind it unconditional",
          (0x1814 in cm.unverified, 0x1824 in cm.unverified, 0x1830 in cm._swept_literals,
           cm.full(0x1834).mnemonic, cm.full(0x1838).mnemonic),
          (True, True, True, "ldr.w", "ldr.w"))
    slim = CodeMap(Disassembler(MachO(blob)), compact=True)
    slim.sweep_unreached()
    check("...in the compact map too",
          (slim.full(0x1834).mnemonic, slim.full(0x1838).mnemonic), ("ldr.w", "ldr.w"))
    py, cxx, same, img, said = _both_builders("constant-it", blob)
    check("...and in both builders' image",
          (py, cxx, same, conds(_image_records(img)) if img else None),
          (0, 0, True, (IR.COND_AL, IR.COND_AL)))
    rust = read_source("rust/crates/ios32-lower/src/map/sweep.rs")
    rlate = rust[rust.index("    fn constants_are_no_it_blocks(&mut self) {"):]
    rlate = rlate[:rlate.index("\n    }\n")]
    check("the Rust gives up only a walked `it`, in a word a walked or swept load names, in address order",
          (".filter(|&(_, &start)| !self.map.is_unverified(start))" in rlate,
           "self.a_load_names(word) && !self.code_runs_into(word, false)" in rlate,
           "self.map.it_decode.clear(addr);" in rlate,
           "struct ItCover(BTreeMap<u32, u32>);" in read_source("rust/crates/ios32-lower/src/map/mod.rs")),
          (True, True, True, True))


@tier("mac")
def check_a_constant_read_as_a_load_names_nothing() -> None:
    """A swept "load" that is itself a constant, or that names a word of
    another function, takes no `it` its block.

    A walked `it` gives up its block when a load names its word as a constant,
    and the sweep's loads count for that. But the sweep decodes constants too,
    and a constant that reads as `ldr rN, [pc, #k]` names a word like any
    load: one function's constant named the word of the next function's `it
    eq`, the block was taken from it, and the `moveq` behind it ran whatever
    the flags were. A word a walked load reads is a constant, not a load; and
    a function's loads read its own pool, not another function's code.
    """
    print("\na constant read as a load names nothing")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    eq = 0  # the EQ condition, as an image record carries it

    def builders(name: str, blob: bytes) -> tuple:
        py, cxx, same, img, _ = _both_builders(name, blob)
        rec = _image_records(img).get(0x181a) if img else None
        return py, cxx, same, (rec[1] & 0x0F, rec[2]) if rec else None

    tail = {
        0x1810: "0128",          # cmp r0, #1
        0x1812: "00bf00bf00bf",  # nop x3
        0x1818: "08bf",          # it eq
        0x181a: "0520",          # moveq r0, #5
        0x181c: "7047",          # bx lr
        0x1820: "1eff2fe1"}      # bx lr, the entry
    # One function. Its constant at 0x180c, 0x00004a02, reads as `ldr r2, [pc,
    # #8]`, which names 0x1818 -- the word of the `it eq` the walk reaches
    # through the `bl`.
    blob = _stripped_thumb_macho(0x24, 0x1820, {
        0x1800: "80b5",          # push {r7, lr}
        0x1802: "00f005f8",      # bl 0x1810
        0x1806: "0148",          # ldr r0, [pc, #4] -> 0x180c
        0x1808: "80bd",          # pop {r7, pc}
        0x180a: "00bf",          # nop
        0x180c: "024a0000",      # .word 0x00004a02
        **tail})
    for compact in (False, True):
        cm = CodeMap(Disassembler(MachO(blob)), compact=compact)
        cm.sweep_unreached()
        check("a constant a walked load reads names no word when the sweep decodes it"
              + (", in the compact map too" if compact else ""),
              (0x180c in cm.literal_words, 0x180c in cm.unverified,
               cm.full(0x180c).mnemonic, 0x1818 in cm._swept_literals,
               0x1818 in cm.instructions and 0x1818 not in cm.unverified, cm.full(0x181a).mnemonic),
              (True, True, "ldr", False, True, "moveq"))
    check("...and the `it` behind it keeps its block in both builders' image",
          builders("constant-load", blob), (0, 0, True, (eq, 0x80)))
    # Two functions, the second seeded at 0x1810 through a second local
    # pointer. The same word sits in the first, read by no load at all, so it
    # is not known for a constant -- but what it names is the other function's.
    two = bytearray(_stripped_thumb_macho(0x24, 0x1820, {
        0x1800: "80b5",          # push {r7, lr}
        0x1802: "0120",          # movs r0, #1
        0x1804: "80bd",          # pop {r7, pc}
        0x1806: "00bf",          # nop
        0x1808: "00bf00bf",      # nop; nop
        0x180c: "024a0000",      # data no load names
        **tail}))
    struct.pack_into("<I", two, two.index(b"__nl_symbol_ptr\0") + 36, 8)
    dysym = two.index(struct.pack("<2I", 0xb, 80))
    struct.pack_into("<I", two, dysym + 4 * 15, 2)  # nindirectsyms
    indoff = struct.unpack_from("<I", two, dysym + 4 * 14)[0]
    struct.pack_into("<I", two, indoff + 4, C.INDIRECT_SYMBOL_LOCAL)
    struct.pack_into("<I", two, 0x1004, 0x1811)
    blob = bytes(two)
    dis = Disassembler(MachO(blob))
    cm = CodeMap(dis)
    cm.sweep_unreached()
    check("a swept load names nothing in another function",
          ([(f.addr, f.end) for f in dis.functions if f.thumb],
           0x180c in cm.literal_words, 0x180c in cm.unverified, cm.full(0x180c).mnemonic,
           0x1818 in cm._swept_literals, cm.full(0x181a).mnemonic),
          ([(0x1800, 0x1810), (0x1810, 0x1820)], False, True, "ldr", False, "moveq"))
    check("...in both builders' image",
          builders("other-function-load", blob), (0, 0, True, (eq, 0x80)))
    rust = read_source("rust/crates/ios32-lower/src/map/sweep.rs")
    check("the Rust sweep takes a load's word only from a load, and only in its own function",
          ("                let last = addr.wrapping_add(size).wrapping_sub(1);\n"
           "                if !self.literal.test(addr & !3) && !self.literal.test(last & !3) {\n" in rust,
           "if (f.addr..f.end).contains(&named) {" in rust,
           rust.count("self.swept_literal.set("),
           "if (f.addr..f.end).contains(&named) {\n                            self.swept_literal.set(named);" in rust),
          (True, True, 1, True))


def _it_code_runs_into(constant: str = "024a0000", called: bool = True, returns: bool = True) -> bytes:
    """A `cmp r2, #0; it eq; moveq r2, r0` whose word a constant seems to load.

    Walked where the function it is in is called, and the sweep's otherwise. The
    constant is the sweep's where the caller returns, and where it does not the
    walk goes on from the call into it.

    The constant at 0x180c is in the same function and no load names it, so the
    sweep decodes it: `ldr r2, [pc, #8]`, which names 0x1818.
    """
    return _stripped_thumb_macho(0x24, 0x1820, {
        0x1800: "80b5",          # push {r7, lr}
        0x1802: "00f005f8" if called else "00bf00bf",  # bl 0x1810
        0x1806: "0120" + ("80bd" if returns else "0020"),  # movs r0, #1; pop {r7, pc}
        0x180a: "00bf",          # nop
        0x180c: constant,        # .word 0x00004a02
        0x1810: "0446" "0d46",   # mov r4, r0; mov r5, r1
        0x1814: "0948" "7844",   # ldr r0, [pc, #36] -> 0x183c; add r0, pc
        0x1818: "002a" "08bf",   # cmp r2, #0; it eq
        0x181c: "0246" "7047",   # moveq r2, r0; bx lr
        0x1820: "1eff2fe1"})     # bx lr, the entry


@tier("mac")
def check_code_that_runs_into_a_word_keeps_its_it() -> None:
    """A walked `it` that code runs straight into keeps its block, whatever a swept load names.

    What the sweep decodes is a guess, and in a stripped binary a function can
    be a library long: any constant in it that no walked load names and that
    reads as `ldr rN, [pc, #k]` names a word of real code. One named the `cmp
    r2, #0; it eq` of a game's png_set_read_fn, the `moveq` behind it lost its
    condition, and every reader the game set was replaced by the default one,
    which found no file and said "Read Error". No code falls into a pool, so a
    walked instruction that goes on into the word says it is none -- unless it
    is a call, which may never return and have the pool behind it, or the
    padding after one.
    """
    print("\ncode that runs into a word keeps its `it`")
    from tools.m32 import ir as IR  # noqa: PLC0415
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415

    def conds(name: str, blob: bytes, at: int) -> tuple:
        py, cxx, same, img, _ = _both_builders(name, blob)
        rec = _image_records(img).get(at) if img else None
        return py, cxx, same, rec[1] & 0x0F if rec else None

    blob = _it_code_runs_into()
    for compact in (False, True):
        cm = CodeMap(Disassembler(MachO(blob)), compact=compact)
        cm.sweep_unreached()
        check("a swept constant names the word of a walked `it`, which code runs into, and takes nothing"
              + (", in the compact map too" if compact else ""),
              (0x180c in cm.unverified, cm.full(0x180c).mnemonic, 0x1818 in cm._swept_literals,
               0x181a in cm.instructions and 0x181a not in cm.unverified, cm.full(0x181c).mnemonic),
              (True, "ldr", True, True, "moveq"))
    eq = 0  # the EQ condition, as an image record carries it
    check("...in both builders' image", conds("code-runs-in", blob, 0x181c), (0, 0, True, eq))
    # A constant that reads as a load of eight bytes names the word in front too,
    # which code runs into just as well.
    two = _it_code_runs_into("9fed010b")
    cm = CodeMap(Disassembler(MachO(two)))
    cm.sweep_unreached()
    check("...nor does a constant that names the word in front of it with it",
          (cm.full(0x180c).mnemonic, 0x1814 in cm._swept_literals, 0x1818 in cm._swept_literals,
           cm.full(0x181c).mnemonic, conds("code-runs-in-two", two, 0x181c)),
          ("vldr", True, True, "moveq", (0, 0, True, eq)))
    # The constant behind a call that never returns, which the walk goes on into:
    # the load that names the word is the walk's own.
    for constant, load in (("024a0000", "ldr"), ("9fed010b", "vldr")):
        blob = _it_code_runs_into(constant, returns=False)
        cm = CodeMap(Disassembler(MachO(blob)))
        cm.sweep_unreached()
        check(f"nor does one the walk itself takes for a load ({load})",
              (cm.full(0x180c).mnemonic, 0x180c in cm.unverified, 0x1818 in cm.literal_words,
               cm.full(0x181c).mnemonic, conds("walked-constant", blob, 0x181c)),
              (load, False, True, "moveq", (0, 0, True, eq)))
    # The same function where nothing the walk reads calls it, as most of a
    # stripped library: the `it` is the sweep's own.
    for constant, load in (("024a0000", "ldr"), ("9fed010b", "vldr")):
        blob = _it_code_runs_into(constant, called=False)
        for compact in (False, True):
            cm = CodeMap(Disassembler(MachO(blob)), compact=compact)
            cm.sweep_unreached()
            check(f"nor does either take an `it` the sweep reads in a line of code ({load}"
                  + (", the compact map)" if compact else ")"),
                  (cm.full(0x180c).mnemonic, 0x1818 in cm._swept_literals, 0x181a in cm.unverified,
                   cm.full(0x181c).mnemonic), (load, True, True, "moveq"))
        check("...in both builders' image", conds("swept-code-runs-in", blob, 0x181c), (0, 0, True, eq))

    # A pool behind a call that never returns: the walk goes on into it, and
    # its one load is in an arm only the sweep reads. The constant reads as
    # `ittt hs`, over the first two instructions of what lies behind the pool.
    def pool(call: dict[int, str]) -> bytes:
        return _stripped_thumb_macho(0x2c, 0x1828, {
            0x1800: "80b5" "01e0",   # push {r7, lr}; b 0x1808
            0x1804: "0348" "80bd",   # ldr r0, [pc, #12] -> 0x1814; pop {r7, pc}
            0x1808: "0120" "0221",   # movs r0, #1; movs r1, #2
            0x180c: "0322" "0423",   # movs r2, #3; movs r3, #4
            **call,
            0x1814: "22bf5600",      # .word 0x0056bf22
            0x1818: "0520" "0621",   # movs r0, #5; movs r1, #6
            0x181c: "80bd" "00bf",   # pop {r7, pc}; nop
            0x1824: "fee7" "00bf",   # b .; nop
            0x1828: "1eff2fe1"})     # bx lr, the entry

    for name, call in (("a call", {0x1810: "00f008f8"}),                      # bl 0x1824
                       ("a call and a nop", {0x180e: "00f009f8", 0x1812: "00bf"}),
                       ("a call and a nop of old", {0x180e: "00f009f8", 0x1812: "c046"})):
        blob = pool(call)
        # The same with the load in an arm the walk reads: `beq` for the `b`.
        said = blob.replace(bytes.fromhex("80b501e0"), bytes.fromhex("80b501d0"))
        cm = CodeMap(Disassembler(MachO(said)))
        cm.sweep_unreached()
        check(f"a pool behind {name} gives no condition where a walked load names it",
              (said != blob, 0x1814 in cm.literal_words, cm.full(0x1818).mnemonic,
               conds("walked-pool", said, 0x1818)), (True, True, "movs", (0, 0, True, IR.COND_AL)))
        cm = CodeMap(Disassembler(MachO(blob)))
        cm.sweep_unreached()
        check(f"a pool behind {name} that the walk went on into gives no condition",
              (0x1814 in cm._swept_literals, 0x1814 in cm.literal_words, 0x1814 in cm.unverified,
               cm.full(0x1814).mnemonic, cm.full(0x1818).mnemonic, conds("pool-behind-call", blob, 0x1818)),
              (True, False, False, "ittt", "movs", (0, 0, True, IR.COND_AL)))
    # A table in the text behind a function's return, which nothing names but
    # its last word: a load the walk reads. Its words read as a line of code,
    # and the last as an `it` over the function behind it, which nothing calls.
    blob = _stripped_thumb_macho(0x24, 0x1820, {
        0x1800: "80b5" "0348",       # push {r7, lr}; ldr r0, [pc, #12] -> 0x1810
        0x1804: "0121" "80bd",       # movs r1, #1; pop {r7, pc}
        0x1808: "03220423",          # .word 0x23042203
        0x180c: "03220423",          # .word 0x23042203
        0x1810: "032208bf",          # .word 0xbf082203
        0x1814: "0520" "7047",       # movs r0, #5; bx lr
        0x1820: "1eff2fe1"})         # bx lr, the entry
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("...nor does a table the sweep reads as a line of code, whose last word a walked load names",
          (0x1810 in cm.literal_words, 0x180e in cm.unverified, cm.full(0x1812).mnemonic,
           cm.full(0x1814).mnemonic, conds("table-behind-return", blob, 0x1814)),
          (True, True, "it", "movs", (0, 0, True, IR.COND_AL)))
    # A pool of two words, the load in the swept arm one of eight bytes. The first
    # word reads as two moves, which go on into the second.
    blob = _stripped_thumb_macho(0x2c, 0x1828, {
        0x1800: "80b5" "02e0",       # push {r7, lr}; b 0x1808
        0x1804: "9fed020b",          # vldr d0, [pc, #8] -> 0x1810
        0x1808: "0120" "0221",       # movs r0, #1; movs r1, #2
        0x180c: "00f00af8",          # bl 0x1824
        0x1810: "03220423",          # .word 0x23042203
        0x1814: "22bf5600",          # .word 0x0056bf22
        0x1818: "0520" "0621",       # movs r0, #5; movs r1, #6
        0x181c: "80bd" "00bf",       # pop {r7, pc}; nop
        0x1824: "fee7" "00bf",       # b .; nop
        0x1828: "1eff2fe1"})         # bx lr, the entry
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("...nor does a pool of two words, whose first the walk read as code going on into the second",
          (0x1810 in cm._swept_literals, 0x1814 in cm._swept_literals, 0x1810 in cm.unverified,
           cm.full(0x1814).mnemonic, cm.full(0x1818).mnemonic, conds("pool-of-two", blob, 0x1818)),
          (True, True, False, "ittt", "movs", (0, 0, True, IR.COND_AL)))


@tier("mac")
def check_s3e_code_is_lowered() -> None:
    """Marmalade's s3e_code is seeded at its first prologue and swept to its end.

    The engine's loader runs the game linked into __TEXT,s3e_code, entered
    through a pointer at its first instruction. Nothing else describes it, so
    without a seed nothing of it is lowered and the guest stops on "no IR at
    pc" when the loader calls in.
    """
    print("\nMarmalade's s3e_code")
    from tools.m32.disassembler import CodeMap, Disassembler  # noqa: PLC0415
    blob = _s3e_code_macho()
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("the section's first prologue is a function, walked in ARM",
          (0x1900 in cm.instructions, cm.thumb_at.get(0x1900), 0x1900 in cm.unverified),
          (True, False, False))
    check("...and the function nothing calls is swept, in ARM",
          (0x1910 in cm.instructions, cm.thumb_at.get(0x1910)), (True, False))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "s3e.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder lowers it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))
    # And the engine's Thumb functions, which its ARM calls the pre-v5 way:
    # `ldr r0, [pc, #8]; mov lr, pc; bx r0`, the literal 0x1919 -- a Thumb
    # `bx lr` at 0x1918 that nothing else names.
    blob = _s3e_code_macho_with(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "08009fe5"      # 0x1904 ldr r0, [pc, #8]  -> 0x1914
        "0fe0a0e1"      # 0x1908 mov lr, pc
        "10ff2fe1"      # 0x190c bx r0
        "1080bde8"      # 0x1910 pop {r4, pc}
        "19190000"      # 0x1914 .word 0x1919
        "704700bf"))    # 0x1918 bx lr; nop (Thumb)
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("a Thumb function a literal names through `mov lr, pc; bx rN` is walked in Thumb",
          (cm.thumb_at.get(0x1918), 0x1918 in cm.unverified), (True, False))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "s3e-thumb.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))
    # And the ones its ARM calls with `blx #imm`, from code only the sweep
    # read: an ARM function at 0x1908 nothing names, calling a Thumb one at
    # 0x1918 that loads a constant before it pushes. The sweep had read the
    # Thumb function as ARM, and the guest faulted in it.
    blob = _s3e_code_macho_with(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "1080bde8"      # 0x1904 pop {r4, pc}
        "10402de9"      # 0x1908 push {r4, lr}     (swept)
        "010000fa"      # 0x190c blx #0x1918
        "1080bde8"      # 0x1910 pop {r4, pc}
        "00f020e3"      # 0x1914 nop
        "014800b5"      # 0x1918 ldr r0, [pc, #4]; push {lr} (Thumb)
        "00bd00bf"))    # 0x191c pop {pc}; nop
    cm = CodeMap(Disassembler(MachO(blob)))
    cm.sweep_unreached()
    check("a Thumb function a swept ARM `blx #imm` names is walked in Thumb",
          (cm.thumb_at.get(0x1908), cm.thumb_at.get(0x1918), cm.thumb_at.get(0x191a),
           cm.thumb_at.get(0x191c), 0x1918 in cm.unverified),
          (False, True, True, True, True))
    # And the static constructors an RVCT image's start-up walks as offsets:
    # two pc-relative bounds, `ldr r0, [r4]; adds r0, r0, r4`, and a table
    # whose one entry is -0x1b from itself -- the Thumb function at 0x190c,
    # behind an ARM return, which nothing else names and the sweep had read as
    # ARM.
    init_blob = bytearray(_s3e_code_macho())
    struct.pack_into("<I", init_blob, init_blob.index(b"s3e_code") + 36, 0x30)
    init_blob[0x900:0x930] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "010000fa"      # 0x1904 blx #0x1910
        "1080bde8"      # 0x1908 pop {r4, pc}
        "10b5" "10bd"   # 0x190c push {r4, lr}; pop {r4, pc} (Thumb)
        "034c" "7c44"   # 0x1910 ldr r4, [pc, #0xc]; add r4, pc   -> 0x1928
        "034d" "7d44"   # 0x1914 ldr r5, [pc, #0xc]; add r5, pc   -> 0x192c
        "2068" "0019"   # 0x1918 ldr r0, [r4]; adds r0, r0, r4
        "7047" "00bf"   # 0x191c bx lr; nop
        "12000000"      # 0x1920 .word 0x12
        "12000000"      # 0x1924 .word 0x12
        "e5ffffff"      # 0x1928 the table: 0x190d - 0x1928
        "00f020e3")     # 0x192c nop
    init_blob = bytes(init_blob)
    cm = CodeMap(Disassembler(MachO(init_blob)))
    cm.sweep_unreached()
    check("a constructor an RVCT start-up walks by offset is walked in its mode",
          (cm.thumb_at.get(0x1910), 0x1910 in cm.unverified, cm.thumb_at.get(0x190c),
           cm.thumb_at.get(0x190e), 0x190c in cm.unverified),
          (True, False, True, True, True))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "s3e-init.bin"
        src.write_bytes(init_blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))
    # And the Thumb functions handed over as pointers: a literal 0x190d that
    # verified ARM loads and passes on, naming a Thumb function at 0x190c that
    # nothing calls directly and the sweep read as ARM. A static array
    # constructor is handed over this way.
    cm = CodeMap(Disassembler(MachO(_s3e_code_macho_with(bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "04109fe5"      # 0x1904 ldr r1, [pc, #4]   -> 0x1910
        "1080bde8"      # 0x1908 pop {r4, pc}
        "10b5" "10bd"   # 0x190c push {r4, lr}; pop {r4, pc} (Thumb)
        "0d190000"      # 0x1910 .word 0x190d
        "00f020e3")))))  # 0x1914 nop
    cm.sweep_unreached()
    check("a Thumb function a literal's word names is walked in Thumb",
          (cm.thumb_at.get(0x190c), cm.thumb_at.get(0x190e), 0x190c in cm.unverified),
          (True, True, True))
    # And where a later Marmalade put the game: a regular __TEXT section named
    # __symbolstub1, beside an s3e_data, entered at a first word that is a
    # pc-relative load ahead of the push. Unseeded, a guest stops on "no IR" at
    # that word. Without the s3e_data the name is a real armv7 stub section's,
    # and nothing is taken from it.
    def disguised(with_data: bool) -> bytes:
        b = bytearray(_s3e_code_macho_with(bytes.fromhex(
            "00009fe5"      # 0x1900 ldr r0, [pc, #0]
            "10402de9"      # 0x1904 push {r4, lr}
            "1080bde8")))   # 0x1908 pop {r4, pc}
        at = b.index(b"s3e_code")
        b[at:at + 16] = b"__symbolstub1".ljust(16, b"\0")
        if with_data:
            for old, new in ((b"__nl_symbol_ptr\0", b"s3e_data"), (b"__DATA", b"__S3E_DATA")):
                i = 0
                while (i := b.find(old, i)) >= 0:
                    b[i:i + 16] = new.ljust(16, b"\0")
                    i += 16
        return bytes(b)
    seen = []
    for with_data in (True, False):
        cm = CodeMap(Disassembler(MachO(disguised(with_data))))
        cm.sweep_unreached()
        seen.append((0x1900 in cm.instructions, 0x1904 in cm.instructions and 0x1904 not in cm.unverified))
    check("a later Marmalade's regular __symbolstub1 is the game, beside an s3e_data",
          seen, [(True, True), (False, False)])
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "s3e-stub1.bin"
        src.write_bytes(disguised(True))
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder lowers it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))
    # Not where the linker listed the functions: there a target nothing lists
    # is the inside of one, and that may be an ARM function's.
    mo = MachO(blob)
    mo.function_starts.append(0x1900)
    cm = CodeMap(Disassembler(mo))
    cm.sweep_unreached()
    check("...and not in a section the function starts describe",
          (cm.thumb_at.get(0x1908), cm.thumb_at.get(0x1918)), (False, False))
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "s3e-blx.bin"
        src.write_bytes(blob)
        py = subprocess.run([sys.executable, "-m", "tools.m32.image", str(src), "-o",
                             str(Path(tmp) / "py.i32")], capture_output=True, text=True,
                            cwd=ROOT)
        cxx = subprocess.run([str(M32RUN), "--build-image", str(src),
                              str(Path(tmp) / "cxx.i32")], capture_output=True, text=True)
        check("...and the C++ builder walks it the same way",
              (py.returncode, cxx.returncode,
               (Path(tmp) / "py.i32").read_bytes() == (Path(tmp) / "cxx.i32").read_bytes()
               if py.returncode == 0 and cxx.returncode == 0 else None),
              (0, 0, True))


@tier("mac")
def check_a_rotated_immediate_sets_the_carry() -> None:
    """A logical op with S takes C from bit 31 of a rotated immediate.

    ARMExpandImm_C: a constant built with a rotation hands its bit 31 to the
    carry, and one that fits in eight bits leaves C alone. The interpreter
    left C alone every time. Marmalade's word-at-a-time strcmp ends
    `tsteq ip, #0xff0000; rrxne r0, r0`, so two equal strings came back
    0x80000000 apart. Scoreloop never matched its one word-aligned key,
    "identifier".
    """
    print("\nA rotated immediate sets the carry")
    from tools.m32 import ir as irmod  # noqa: PLC0415
    from tools.m32.recompiler import Emitter  # noqa: PLC0415
    rot = irmod.immediate_is_rotated
    check("ARM: rotated exactly when the constant needs more than eight bits",
          [rot(v, False) for v in (0, 0xff, 0x100, 0xff0000, 0x80000000, 0x3fc)],
          [False, False, True, True, True, True])
    check("...and Thumb-2's three byte patterns are not rotations",
          [rot(v, True) for v in (0xab, 0x00ab00ab, 0xab00ab00, 0xabababab,
                                  0xff0000, 0x80000000, 0x00ab00ac)],
          [False, False, False, False, True, True, True])
    hdr = read_source("core/include/ios32/ir.h")
    check("...the same rule as the C++ immediateIsRotated the engines use",
          ("if (imm <= 0xffu) return false;" in hdr and
           "imm != (lo | lo << 16) &&" in hdr and
           "imm != (hi << 8 | hi << 24) &&" in hdr and
           "imm != lo * 0x01010101u;" in hdr), True)
    interpreter = (ROOT / "rust/crates/ios32-interpreter/src/integer.rs").read_text()
    jit = (ROOT / "rust/crates/ios32-jit/src/emit.rs").read_text()
    jit_rule = (ROOT / "rust/crates/ios32-jit/src/record.rs").read_text()
    # And a byte an encoding rotated all the same -- `ands r0, r1, #0x3f, #2` -- which the lowering
    # says as a ROR of the constant where the answers are the iPhone's (ios32_ir::answers).
    check("...asked by the interpreter's operand2 and the JIT's, which hands it back, with a byte the encoding "
          "rotated all the same",
          ("        let carry = if !flags.absolute() && (immediate_is_rotated::<CHECK>(cx, imm, flags.thumb()) || "
           "byte_rotated(rec))\n        {\n            (imm >> 31) != 0\n" in interpreter,
           "fn constant_leaves_a_carry(rec: &Record) -> bool {\n"
           "    !rec.flags.absolute()\n        && (immediate_is_rotated(rec.imm, rec.flags.thumb())\n"
           "            || (rec.shift_type == 3 && rec.shift_amt != 0 && answers::iphone()))\n" in jit,
           "            let carry_changes = !self.mutated(Mutation::RotatedImm) && constant_leaves_a_carry(rec);"
           in jit), (True, True, True))
    check("...the JIT's emitter by the same rule again, in its own crate",
          ("    if imm <= 0xFF {\n        return false;\n    }\n    if !thumb {\n        return true;\n    }\n"
           in jit_rule,
           "    imm != (lo | lo << 16) && imm != (hi << 8 | hi << 24) && imm != lo.wrapping_mul(0x0101_0101)\n"
           in jit_rule), (True, True))
    tst = irmod.Record(op=irmod.OP["TST"], flags=irmod.IF_SETFLAGS, rn=12, imm=0xff0000)
    lsl = irmod.Record(op=irmod.OP["AND"], flags=irmod.IF_SETFLAGS | irmod.IF_REG_OPERAND,
                     rd=0, rn=1, rm=2, shift_type=irmod.SH_LSL, shift_amt=3)
    check("...and by the recompiler, which leaves a shifted register's to the interpreter",
          (Emitter._logic_carry(None, tst),
           Emitter._logic_carry(None, irmod.Record(op=irmod.OP["TST"], imm=0x80000000)),
           Emitter._logic_carry(None, irmod.Record(op=irmod.OP["TST"], imm=0xff)),
           Emitter._logic_carry(None, lsl)),
          (["c->c = 0;"], ["c->c = 1;"], [], None))

    # And run: C set by a compare, then each test. 42 only if every one of
    # them left C where an armv7 core leaves it.
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x48)
    code = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "0215a0e3"      # 0x1904 mov r1, #0x800000
        "010051e1"      # 0x1908 cmp r1, r1            C = 1
        "ff0811e3"      # 0x190c tst r1, #0xff0000     rotated, bit 31 clear: C = 0
        "0100a023"      # 0x1910 movhs r0, #1
        "2a00a033"      # 0x1914 movlo r0, #42
        "2a0050e3"      # 0x1918 cmp r0, #42
        "0800001a"      # 0x191c bne 0x1944
        "0020b0e3"      # 0x1920 movs r2, #0
        "0030a0e3"      # 0x1924 mov r3, #0
        "010053e3"      # 0x1928 cmp r3, #1            C = 0
        "020111e3"      # 0x192c tst r1, #0x80000000   rotated, bit 31 set: C = 1
        "0100a033"      # 0x1930 movlo r0, #1
        "ff4011e2"      # 0x1934 ands r4, r1, #0xff    eight bits: C stays 1
        "0200a033"      # 0x1938 movlo r0, #2
        "2a0050e3"      # 0x193c cmp r0, #42
        "1080bd08"      # 0x1940 popeq {r4, pc}
        "f000f0e7")     # 0x1944 udf
    blob[0x900:0x900 + len(code)] = code
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "carry.bin", Path(tmp) / "carry.i32"
        src.write_bytes(bytes(blob))
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and an interpreted tst leaves C as an armv7 core does",
              (built.returncode, m.group(1) if m else out[-400:]), (0, "returned"))


@tier("local")
def check_pre_ios4() -> None:
    """An image from before LC_FUNCTION_STARTS existed still yields functions.

    Everything downstream is seeded from the function inventory, so an image
    with no source for it disassembles to nothing at all -- and does so
    quietly, because an empty image and an empty translation are both written
    successfully. The app read here (the private overlay's armv6_symtab part)
    is armv6, from before iOS 4, and has only LC_SYMTAB; its switches also go
    through gcc's `blx ___switch8` helpers, whose tables sit in the instruction
    stream where nothing else points at the case bodies. How many of each it
    has is the overlay's.
    """
    print("\npre-iOS 4 images")
    if not ARMV6_SYMTAB_APP.exists():
        check("the armv6 app with only LC_SYMTAB is staged", False, True)
        return
    known = fixture_values("check_pre_ios4")
    if known is None:
        return
    mo = MachO.from_file(str(ARMV6_SYMTAB_APP))
    check("function starts recovered without the load command",
          (mo.function_starts_source, len(mo.function_starts) > known["functions_over"]),
          ("LC_SYMTAB", True))
    check("Thumb is the majority mode, as it was for armv6",
          len(mo.thumb_functions) * 2 > len(mo.function_starts), True)

    out = subprocess.run(
        [sys.executable, "-m", "tools.m32.image", str(ARMV6_SYMTAB_APP), "-o", "/dev/null"],
        capture_output=True, text=True, cwd=ROOT,
    ).stdout
    check("switch-helper tables resolve",
          (field(out, r"(\d+) jump tables resolved"),
           field(out, r"jump tables resolved, (\d+) not")),
          (known["jump_tables"], 0))
    check("most of __text is code",
          field(out, r"(\d+)\.\d% of __text is code") >= known["code_percent_at_least"], True)

    # Imports come from LC_DYSYMTAB here rather than from a bind stream, and
    # from two parts of it: the indirect symbol table for the function and data
    # pointers, and the external relocations for everything that names a class.
    # Miss the second and the guest gets traps for its calls and nothing at all
    # for UIKit, which is most of what an ObjC app does.
    binds = mo.binds()
    sites = collections.Counter(b.symbol for b in binds)
    check("lazy and non-lazy pointers are bound",
          (sum(1 for b in binds if b.lazy), sum(1 for b in binds if not b.lazy)),
          tuple(known["lazy_and_non_lazy"]))
    check("class references are bound",
          (sites["_OBJC_CLASS_$_UIView"], sites["___CFConstantStringClassReference"]),
          tuple(known["uiview_and_cfstring_references"]))
    # The entry point reaches main through a non-lazy pointer whose indirect
    # entry is INDIRECT_SYMBOL_LOCAL: the slot already holds the answer, and
    # writing a trap over it strands the guest before its first instruction.
    main = mo.symbol_map().get(mo.entry)
    check("local indirect entries are left alone",
          [b.symbol for b in binds if b.address == known["local_indirect_entry"]], [])
    check("the entry point is the one in the symbol table",
          main.name if main else None, "start")


@tier("local")
def check_region_spans() -> None:
    """The bound every bridge shim puts on a guest pointer.

    GuestMemory::regionEnd answers with the end of the whole run of regions
    reachable from an address, not the end of the one it is in, because a real
    object straddles two that abut -- __DATA and __BSS. A shim that got the
    short answer would reject that object; one that joined regions separated by
    a hole would follow a pointer into unmapped memory, which kills the host
    outright because bridge code runs with the guest fault handler down.

    Both halves are checked here, and the merge is re-derived in Python from
    the region list m32run prints rather than restated, so the two routes to it
    have to agree the way the rest of this file's checks do.
    """
    print("\nregion spans")
    out = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--regions", "--classes", "0"],
        capture_output=True, text=True,
    ).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    regions = [(int(a, 16), int(n))
               for a, n in re.findall(r"^    (0x[0-9a-f]+) \+ (\d+) ", out, re.M)]
    probes = {int(a, 16): int(b, 16)
              for line in re.findall(r"^  span (.*)$", out, re.M)
              for a, b in re.findall(r"(0x[0-9a-f]+) -> (0x[0-9a-f]+)", line)}
    check("m32run reported regions and probes", bool(regions) and bool(probes), True)

    # Merge overlapping-or-abutting regions, which is the whole definition.
    spans: list[list[int]] = []
    for lo, size in sorted(regions):
        if spans and lo <= spans[-1][1]:
            spans[-1][1] = max(spans[-1][1], lo + size)
        else:
            spans.append([lo, lo + size])

    def want(addr: int) -> int:
        for lo, hi in spans:
            if lo <= addr < hi:
                return min(hi, 0xFFFFFFFF)
        return addr

    check("every probe agrees with the merge derived from the region list",
          [hex(a) for a, got in probes.items() if got != want(a)], [])
    # Not vacuous only if the app really has a seam and really has a hole.
    seams = sum(1 for lo, size in sorted(regions)
                if any(lo + size == o for o, _ in regions))
    check("the app has abutting regions for that to mean anything", seams > 0, True)
    check("an address in the first of a run of abutting regions reaches the last",
          [hex(lo) for lo, size in sorted(regions)
           if probes.get(lo) == lo + size and want(lo) != lo + size], [])
    check("no probe runs past the last region of its span into a hole",
          [hex(a) for a, got in probes.items()
           if got != a and not any(lo <= a < hi and got == min(hi, 0xFFFFFFFF)
                                   for lo, hi in spans)], [])


@tier("mac")
def check_generator() -> None:
    """The generator's three promises: it repeats itself, it stays out of the
    hand-written bridges' way, and nothing it emits can stop the host from
    starting.

    The second is the one with teeth. Several hand-written bridges are
    deliberately not the SDK's behaviour -- _CFSocketCreate answers NULL on
    purpose, every GL entry point is redirected to Metal, _usleep on a worker
    parks the cooperative thread -- so a generated bridge answering to one of
    those names would not be a duplicate, it would be a silent regression.
    Dispatch tries the hand-written ones first, which means an overlap changes
    nothing until somebody reorders the chain, and then it changes everything.

    The first promise is checked without running clang: the file records the
    SDK it was read from, and every entry in the table is in the order lookup()
    binary-searches. A table that is out of order does not fail loudly -- it
    answers "no bridge" for a symbol that has one.
    """
    print("\ngenerated bridge table")
    gen = ROOT / "core/src/bridge/generated_bridges.mm"
    check("the generated source is checked in", gen.exists(), True)
    text = gen.read_text()
    check("it says which SDK it was read from",
          bool(re.search(r"read from : iPhoneOS [\d.]+\.sdk", text)), True)

    entries = re.findall(r'^\s*\{(\d+), (0x[0-9A-F]+)ull, "(_[A-Za-z0-9_]*)"', text, re.M)
    check("the table has entries", len(entries) > 500, True)
    check("every entry's length and word are its symbol's",
          [s for n, w, s in entries
           if int(n) != len(s) or int(w, 16) != _sym_word(s)], [])
    keys = [(int(n), int(w, 16)) for n, w, _ in entries]
    check("the table is sorted for the binary search", keys == sorted(keys), True)
    check("no symbol appears twice", len({s for _, _, s in entries}), len(entries))

    # Nothing from the half of the C library this project answers itself.
    #
    # The generator reads two things out of libSystem -- CommonCrypto and the
    # arithmetic headers, see LIBSYSTEM -- and it takes a header whole, which
    # means it takes what that header includes whole as well. CommonCrypto's
    # umbrella reaches stdlib.h, string.h and signal.h, and naming it put
    # _daemon, _putenv, _mkstemp, _getrlimit and _posix_openpt in this table.
    # daemon() detaches the host. mkstemp answers a descriptor the guest's file
    # shims have never heard of.
    #
    # The generator checks the include chain and stops if it is not clean; this
    # checks the answer, because the two failures look nothing alike from here
    # and only one of them has to be true.
    forbidden = (
        "_malloc", "_calloc", "_realloc", "_free", "_strdup", "_valloc",
        "_open", "_close", "_read", "_write", "_fopen", "_fclose", "_mkstemp",
        "_dup", "_dup2", "_pipe", "_select", "_poll", "_ioctl", "_fcntl",
        "_socket", "_connect", "_bind", "_listen", "_accept", "_send", "_recv",
        "_fork", "_execv", "_daemon", "_exit", "_abort", "_atexit", "_system",
        "_kill", "_raise", "_signal", "_sigaction", "_alarm",
        "_pthread_create", "_pthread_mutex_lock", "_sched_yield",
        "_usleep", "_sleep", "_nanosleep", "_time", "_gettimeofday", "_clock",
        "_getenv", "_setenv", "_putenv", "_unsetenv", "_setlocale",
        "_getrlimit", "_setrlimit", "_getpriority", "_posix_openpt", "_grantpt",
        "_mmap", "_munmap", "_dlopen", "_dlsym", "_printf", "_fprintf",
    )
    named = {s for _, _, s in entries}
    check("the generated table stays out of the C library",
          sorted(f for f in forbidden if f in named), [])

    # The overlap check itself, which is what the build runs.
    r = subprocess.run([sys.executable, str(ROOT / "tools/generate_bridges.py"), "--check"],
                       capture_output=True, text=True)
    check("no generated symbol is also hand-written",
          (r.returncode, r.stdout.strip().split(", ")[-1]), (0, "none hand-written"))

    # And that the build runs it. The rule hangs it on the generated table's
    # object, so the rule has to name the object CORE_OBJ makes: it named
    # build/core/src/generated_bridges.o from the move of the bridges into
    # core/src/bridge/ until a README rewrite noticed, and make had built
    # the table without the check ever since.
    makefile = (ROOT / "Makefile").read_text()
    check("make checks the generated table before it compiles it",
          ("$(BUILD)/core/src/bridge/generated_bridges.o: $(BUILD)/generated_bridges.checked" in makefile,
           "core/src/bridge/generated_bridges.mm" in makefile[makefile.index("CORE_MM   ="):
                                                       makefile.index("CORE_OBJ  =")],
           "$(BUILD)/core/src/generated_bridges.o:" in makefile),
          (True, True, False))

    # And that it would say so. A guard nobody has seen fail is a guard nobody
    # knows the shape of: _usleep is hand-written on purpose -- on a worker it
    # parks the cooperative thread rather than sleeping the host -- so a table
    # claiming it has to stop the build. Fed a table that does, over the real
    # bridge sources.
    import tools.generate_bridges as gb  # noqa: PLC0415

    with tempfile.NamedTemporaryFile("w", suffix=".mm", delete=False) as fh:
        fh.write('    {7, 0x0000000000000000ull, "_usleep", &gen_usleep},\n')
        planted = Path(fh.name)
    real, gb.GEN_SOURCE = gb.GEN_SOURCE, planted
    try:
        check("a generated symbol that shadows a hand-written one fails the build",
              gb.check_overlap(), 1)
    finally:
        gb.GEN_SOURCE = real
        planted.unlink(missing_ok=True)

    # The imports the interpreter's loop answers itself have no arm in any .mm:
    # their names are in one table in the library, and only there. They are as
    # hand-written as any bridge, and the scan of the .mm alone stopped seeing
    # sixty libm names among them when their arms were deleted -- the next
    # --emit would have generated all sixty, and --check let them through. So
    # every name in that table is claimed, and a table that generates one
    # stops the build.
    rs = (ROOT / "rust/crates/ios32-interpreter/src/imports.rs").read_text()
    names = rs[rs.index("pub const NAMES"):]
    names = set(re.findall(r'^    \("(_[A-Za-z0-9_]*)", kind::', names[:names.index("\n];")], re.M))
    exact, _ = gb.claimed(ROOT)
    check("every import the loop answers itself is claimed as hand-written, libm's among them",
          (len(names) > 130, sorted(names - exact), "_sinf" in names and "_pow" in names), (True, [], True))
    with tempfile.NamedTemporaryFile("w", suffix=".mm", delete=False) as fh:
        fh.write('    {5, 0x0000000000000000ull, "_sinf", &gen_sinf},\n')
        planted = Path(fh.name)
    real, gb.GEN_SOURCE = gb.GEN_SOURCE, planted
    try:
        check("...and a generated table that shadows one of them fails the build",
              gb.check_overlap(), 1)
    finally:
        gb.GEN_SOURCE = real
        planted.unlink(missing_ok=True)

    # The third promise, and the one that was not kept until it was: none of
    # these four thousand references may keep the host from starting.
    #
    # The table is read from the newest SDK and the app is built to run on
    # iOS 16, and those are not the same set of functions. Nothing said so.
    # The generator decides what to emit by asking the compiler whether a call
    # would build at the deployment target, which is a question about
    # annotations, and CGPDFContextSetIDTree carries none -- so it read as
    # callable on iOS 16 and got a strong reference to a symbol iOS 16 does not
    # export. dyld will not start such a process at all: three CoreGraphics
    # names, none of which any app here calls, were enough to stop the launcher
    # on an iPad before its first line.
    #
    # Read off the object rather than the source, because what the compiler did
    # with the macro is the fact and the macro is only the intention. Both
    # halves matter: that none of the table's symbols is a strong reference,
    # and that the weak ones are the whole of the macOS-callable table rather
    # than a corner of it -- one entry that missed IOS32_GEN would still be the
    # one that stops everything, and would be invisible in a spot check.
    refs = collections.defaultdict(set)
    for line in subprocess.run(["nm", "-m", "-u", str(GEN_OBJECT)],
                               capture_output=True, text=True).stdout.splitlines():
        m = re.search(r"\(undefined\) (weak )?external (\S+)", line)
        if m:
            refs[bool(m.group(1))].add(m.group(2))
    check("no symbol the table names is a strong reference",
          sorted(named & refs[False]), [])
    check("and every generated reference is one the table names",
          sorted(refs[True] - named), [])
    check("the weak ones are the whole of what this build can call",
          len(named & refs[True]),
          int(re.search(r"generated : \d+ entries, (\d+) of them callable on macOS",
                        text).group(1)))

    # And the tail, which is a deliverable rather than a byproduct: it is the
    # only list this project has ever had of the C entry points it cannot
    # answer, and it is what somebody picking up the next tier would read.
    refused = ROOT / "docs/generated_bridges_refused.txt"
    check("the refusal list is checked in", refused.exists(), True)
    body = refused.read_text()
    for group in ("struct by value", "pointer to pointer", "varargs",
                  "already answered by a hand-written bridge"):
        check(f"the refusal list groups {group!r}", f"\n{group}  (" in body, True)
    # The compiler-runtime helpers are the whole of one staged app's gap and are
    # not in any header, so a list that did not name them would read as
    # coverage.
    check("the refusal list names the softfloat helpers",
          "___adddf3vfp" in body, True)


def _sym_word(sym: str) -> int:
    """The first eight bytes of a name, little-endian -- see bridge_sym.h."""
    w = 0
    for i, b in enumerate(sym.encode()[:8]):
        w |= b << (8 * i)
    return w


@tier("local")
def check_function_starts() -> None:
    """Every staged app has somewhere for the lowering to start.

    An image with no function starts has no seeds for recursive descent, so it
    has no code -- and nothing says so. An armv6-era image has no
    LC_FUNCTION_STARTS, and a stripped one has a symbol table of undefined
    names and __mh_execute_header. Such an image lowers to a fraction of a per
    cent of its __text, the verifier says "verified", and the app stops on its
    own entry point.

    Its Objective-C metadata is untouched all the while -- every method
    carrying its IMP and that IMP's Thumb bit, which is the same pair
    LC_FUNCTION_STARTS carries. So there is now a third source, used only where
    the first is missing, and this asks that every staged app has *some* source
    rather than which one.

    Cheap on purpose: it parses the Mach-O and stops. Lowering all
    twenty-eight images takes over ten minutes and would say no more than this
    does -- the coverage that follows from the seeds was measured once by hand
    and runs from 75.1% to 98.9%, with nothing between that and zero.
    """
    print("\nfunction starts")
    import plistlib
    sys.path.insert(0, str(ROOT / "tools"))
    from m32.macho import MachO  # noqa: E402

    empty, sources, seen = [], {}, 0
    unreadable: list[str] = []
    for d in sorted((ROOT / "apps").glob("*.app")):
        try:
            exe = plistlib.load(open(d / "Info.plist", "rb")).get("CFBundleExecutable")
        except Exception:
            continue
        binary = d / str(exe)
        if not binary.exists():
            continue
        # An image this reader cannot make sense of is a finding and not a
        # traceback. It used to be the second: a newly staged app whose symbol
        # table did not parse ended the whole run here, so a thousand checks
        # about everything else went unreported to say one thing about one app
        # -- and said it in a stack trace rather than in a line anybody reads.
        try:
            mo = MachO(binary.read_bytes())
        except Exception as e:
            unreadable.append(f"{d.name}: {e}")
            continue
        seen += 1
        if not mo.function_starts:
            empty.append(d.name)
        sources[mo.function_starts_source] = sources.get(
            mo.function_starts_source, 0) + 1

    check("every staged app has a readable image", unreadable, [])
    check("every staged app is inventoried", seen >= 20, True)

    # A linkedit that disagrees with its own load commands is a damaged file,
    # and a damaged file is refused whole rather than read in part.
    #
    # This was the other way round for a day. One dump's LC_SYMTAB describes its
    # symbols and their names while its nlist array is not where the command
    # says -- every index lands past the end of the string table -- and its lazy
    # bind stream ends two bytes short of the size it declares. Both readers
    # were made to carry on, the way `nm` carries on, so that the app could be
    # converted at all.
    #
    # It converted, and the image was worthless: the same dump has every
    # __DATA section's content sixteen bytes later than the addresses its code
    # computes, so `main` asks UIApplicationMain for a delegate class by a
    # string that is not its name and dies before a line of the app runs.
    # Tolerating the two symptoms only bought a conversion that cannot run, and
    # hid the damage behind a file that looked converted.
    #
    # So both readers are strict again, on both sides. What a person needs from
    # a dump like that is the refusal.
    macho_src = read_source("tools/m32/macho.py")
    check("a string index outside the string table is refused, not carried on",
          "cstr_or_empty" not in macho_src
          and "name = cstr(self.data, stroff + n_strx)" in macho_src, True)
    check("...and a bind name with no terminator is refused too",
          "symbol = cstr(buf, pos)" in macho_src
          and "truncated_binds" not in macho_src, True)
    # And the on-device side with it, which is the standing hazard: the two
    # builders have to agree, and the on-device converter's reader is
    # rust/crates/ios32-macho.
    rust_macho = (read_source("rust/crates/ios32-macho/src/lib.rs")
                  + read_source("rust/crates/ios32-macho/src/dyld.rs")
                  + read_source("rust/crates/ios32-macho/src/view.rs"))
    check("...and the on-device reader is strict in the same two places, its stream reading a name as the "
          "file's view does",
          "data.cstr(stroff.wrapping_add(n_strx) as usize)?" in rust_macho
          and "symbol = ops.cstr()?;" in rust_macho
          and "let s = self.view.cstr(self.pos)?;" in rust_macho
          and "unwrap_or_default()" not in rust_macho, True)
    # Demonstrated on a real damaged dump where the corpus holds one. It held
    # one, displaced by sixteen bytes; that copy has since been replaced with a
    # sound one, and a dump that reads is a better app to run and a worse one to
    # demonstrate a refusal on. So the demonstration is made only when there is
    # something to make it on -- what has to stay true is the strictness of both
    # readers, and that is asserted about the source above and does not depend
    # on any payload being present. Which dump it is, is the private overlay's
    # damaged_dump part (tools/fixtures.py).
    damaged = fixture("damaged_dump")
    if damaged.exists():
        refused = False
        try:
            MachO(damaged.read_bytes())
        except Exception:
            refused = True
        if refused:
            check("...and the damaged dump in the corpus is refused",
                  refused, True)
    objc_src = read_source("tools/m32/objc32.py")
    check("...a class list entry that is not a class costs one class",
          "self.unreadable_classes.append(f\"{class_addr:#x}: {e}\")" in objc_src
          and 'self.unreadable_classes.append(f"category {cat_addr:#x}: {e}")'
          in objc_src, True)
    # And the last of the three seed sources says when it could not read the
    # metadata, rather than answering "no metadata" from inside a bare except.
    # The entry point is a seed, and it is drained first. Being a seed was not
    # enough: seeds are sorted by address and the entry is usually among the
    # lowest, so it came off the stack last, after every other seed had had its
    # say about the bytes around it. Where an image's only other seeds come from
    # damaged Objective-C metadata, one garbage IMP can claim an address in the
    # middle of start's argv loop as a Thumb function. Those bytes are decoded
    # first, the ARM walk from the entry arrives to find them taken, and the app
    # dies on "unsupported IR op" before running an instruction of its own.
    dis_src = read_source("tools/m32/disassembler.py")
    check("the entry point is drained before every other seed",
          "entry = getattr(self.mo, \"entry\", None)" in dis_src
          and "work.append((f.addr, f.thumb))" in dis_src, True)
    # And the two lowerings agree about it, which is the standing hazard here:
    # they run the same images and a difference between them shows up as an app
    # that works one way and not the other.
    check("...and the Rust lowering seeds and orders it the same way",
          "        inits.insert(entry, Mode::of(mo.entry & 1 != 0));\n"
          in read_source("rust/crates/ios32-lower/src/map/seeds.rs")
          and "            self.work.push(Work { addr: entry & !1, set: Mode::of(entry & 1 != 0) });\n"
          in read_source("rust/crates/ios32-lower/src/map/walk.rs"), True)
    check("...and an unreadable metadata is said rather than swallowed",
          "self.objc_seed_note = f\"Objective-C metadata unreadable: {e}\"" in macho_src
          and "if mo.objc_seed_note:" in read_source("tools/m32/image.py"),
          True)
    check("...and none of them has an image with nowhere to start", empty, [])
    # The third source really is reached. A run in which every app answered
    # from LC_FUNCTION_STARTS would pass the line above while the fallback
    # rotted, which is the shape of the bug this replaced.
    used_objc = sum(n for src, n in sources.items() if "ObjC" in src)
    check("...and the Objective-C fallback is one of the sources in use",
          used_objc >= 1, True)


@tier("local")
def check_a_dump_with_no_code_at_its_entry_is_said_to_be_damaged() -> None:
    """Sixteen zero bytes at an image's entry point are named before it is run.

    One decrypted dump has its __text written 0xa68 bytes later than its
    header says: start and main are zeroes, the code for them is further on.
    Run, the interpreter spends the session translating what follows without
    a call reaching the bridge, the launcher standing still under its progress
    bar. The launcher says what it saw at the entry, to the log and to the one
    who started the app, and does not run it.
    """
    print("\na dump with no code at its entry is said to be damaged")
    blob = bytearray(PRIMARY_IMAGE.read_bytes())
    entry, = struct.unpack_from("<I", blob, 16)
    n_seg, off_seg = struct.unpack_from("<2I", blob, 28)
    at = None
    for i in range(n_seg):
        vmaddr, _vmsize, off, size, _prot, _name = struct.unpack_from("<6I", blob, off_seg + 24 * i)
        if vmaddr <= entry and entry + 16 <= vmaddr + size:
            at = off + (entry - vmaddr)
    said = "this dump looks damaged: the 16 bytes at its entry point are zero"

    def entry_lines(image: Path) -> str:
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0"],
                           capture_output=True, text=True)
        out = r.stdout
        i = out.index("entry point")
        return out[i:out.index("initialisers", i)]

    with tempfile.TemporaryDirectory() as d:
        whole = entry_lines(PRIMARY_IMAGE)
        blob[at:at + 16] = bytes(16)
        (Path(d) / "zeroed.i32").write_bytes(blob)
        zeroed = entry_lines(Path(d) / "zeroed.i32")
        # Fifteen are not sixteen: a function may begin with a word of zeroes.
        blob[at + 15] = 0xe5
        (Path(d) / "nearly.i32").write_bytes(blob)
        nearly = entry_lines(Path(d) / "nearly.i32")
    check("an image whose entry is code is not called anything",
          (said in whole, "first 8 bytes at" in whole), (False, True))
    check("one whose entry is sixteen zero bytes is called damaged",
          (said in zeroed, "00 00 00 00 00 00 00 00" in zeroed), (True, True))
    check("...and fifteen zero bytes are not enough", said in nearly, False)


@tier("anywhere")
def check_a_damaged_dump_is_not_started() -> None:
    """A dump with no code at its entry point is told as damaged, and the launcher is not held by it.

    Run, it kept the launcher's thread for as long as anyone waited: the crawl gave such a launch up as hung.
    """
    print("\na damaged dump is not started")
    launch = read_source("core/host/guest_runtime.mm")
    at = launch.index("if (entryReadsAsDamaged(*s->memory, s->image->entry())) {")
    told = launch[at:launch.index("\n    }\n", at)]
    check("the launcher says so, gives the session up and starts nothing",
          ('NSLog(@"ios32: this dump looks damaged: the %u bytes at its entry point %#x are "' in told,
           told.rstrip().endswith('if (error) *error = @"The file is damaged.";\n'
                                  "        abandonSession(s);\n        return NO;")),
          (True, True))
    check("...with the image in memory, before anything of the bridge or the app is made",
          launch.index("if (!s->loader->load(*s->image, s->libraries.data()") < at
          < launch.index("s->bridge = new ObjCBridge"), True)
    strings = json.loads((ROOT / "ios32/Localizable.xcstrings").read_text())["strings"]
    check("...in words the launcher has in Japanese as well",
          strings["The file is damaged."]["localizations"]["ja"]["stringUnit"]["value"], "ファイルが壊れています。")


@tier("local")
def check_there_is_memory_above_the_image() -> None:
    """A megabyte of zeroes is mapped directly above the main image, where a device had its heap.

    On a device an image was not the last thing before a hole: dyld's data
    and the first malloc regions sat in the megabytes above it. A guest may
    read a byte out of a table of ten-byte records, indexed by a sound's
    number, before it checks that the number is not 0xffff for "none" --
    some hundred kilobytes past its image's end, a byte it then ignores.
    Here nothing was mapped between
    the main image and the libraries at 0x10000000, and the load faulted.

    Loader::load maps kImageSlackSize of read-write zeroes from the host page
    boundary at or above the image's end -- from a boundary so that the
    image's last page keeps its own protection -- and stays below
    kLibraryBase. IOS32_IMAGE_SLACK=0 maps nothing. m32run --imageslack reads
    the byte a quarter of the span past the image's end, many pages past it.
    """
    print("\nthere is memory above the image")
    import os

    def ask(**env: str) -> dict[str, str]:
        base = {k: v for k, v in os.environ.items() if k != "IOS32_IMAGE_SLACK"}
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--imageslack", "--classes", "0"],
                           capture_output=True, text=True, timeout=300,
                           env={**base, "IOS32_TRACE": "0", **env})
        if r.returncode != 0:
            raise SystemExit(f"m32run --imageslack failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("what is above the image"):]
        return dict(re.findall(r'^  (\S.{0,38}?)\s\s+(\S.*)$', out, re.M))

    got = ask()
    check("a megabyte is mapped from the page boundary at the image's end, below the libraries",
          [got.get(k) for k in ("a span is mapped above the image",
                                "...from the page boundary at its end", "...of",
                                "...below the libraries")],
          ["yes", "yes", "0x100000", "yes"])
    check("a byte a quarter of the span past the image reads as zero and can be written",
          [got.get(k) for k in ("the image's end + 0x40000 is mapped", "...reads as",
                                "...and can be written",
                                "...memchr over sixteen bytes of it")],
          ["yes", "0", "yes", "finds nothing"])
    check("...and the image's own last page is not made writable by it",
          got.get("the image's last byte is read-only"), "yes")
    off = ask(IOS32_IMAGE_SLACK="0")
    check("IOS32_IMAGE_SLACK=0: nothing is mapped there, as before",
          [off.get(k) for k in ("a span is mapped above the image",
                                "the image's end + 0x40000 is mapped", "...reads as")],
          ["no", "no", "(a fault)"])
    src = read_source("core/src/image.cpp")
    i = src.index("bool Loader::load(const Image& img, const Image* const* libs, size_t n_libs,")
    load = src[i:src.index("\n}\n", i)]
    check("the span is mapped with the main image, before any library or arena",
          (load.index("from + kImageSlackSize <= kLibraryBase")
           < load.index("uint32_t next = kLibraryBase;"),
           "kProtRead | kProtWrite, err))" in load), (True, True))
    check("...and the switch is written down",
          "`IOS32_IMAGE_SLACK=0`" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_the_watch_sees_bulk_writes() -> None:
    """IOS32_MWATCH reports what the bridge's memcpy and memset wrote.

    The watch checked guest stores and memory.write; a bulk copy or fill made in
    the libc bridge goes through a host pointer and was neither. TiCore keeps
    its bytecode in FastMalloc spans only memcpy fills, and a watch over a word
    in one said nobody had ever written it.
    """
    print("\nthe watch sees bulk writes")
    src = read_source("core/src/bridge/libc_bridge.mm")
    memory = read_source("core/src/guest_memory.cpp")
    body = memory[memory.index("void reportBulkWrite("):]
    body = body[:body.index("\n}\n")]
    check("memcpy, memset, bzero and bcopy each tell the watch",
          tuple(f'wrote(d, n, "{w}");' in src for w in ("memcpy", "memset", "bzero", "bcopy")),
          (True, True, True, True))
    check("a bulk write is reported only where it meets the range, and spends the budget",
          ("addr >= g_mwatch_hi || end <= g_mwatch_lo" in body, "--g_mwatch_budget;" in body),
          (True, True))


@tier("local")
def check_the_resample_stands_in() -> None:
    """Most of a frame, and no name to match it by.

    The first two stand-ins are named: a function's symbol chooses it and, for
    the cascade, its own machine code proves the offsets were read from it.
    Neither reaches the code that actually costs a frame. An app is stripped,
    its hot loops are local symbols, and `nm` answers __mh_execute_header for
    every one of them -- so the name table cannot see the function that is
    the most of an app's displayed frame, measured on the thread that sets the
    frame rate.

    So a function may be named by the hash of its own bytes. That is a stronger
    claim than a name and not a weaker one: a name can be shared by two
    implementations of the same idea, and some hundreds of bytes cannot be
    anything but the code they were taken from. Both builders walk the image's
    function starts, hash each function, and look the hash up. The image the
    differential runs is the private overlay's code_hash_standins part.

    What it stands in for is one scanline of a bilinear resample in 16.16 fixed
    point over a packed-pixel format described by four (shift, shift, mask)
    triples. Every product fits in 32 bits and the arithmetic is truncating
    throughout, and this side does it the same way -- an answer more accurate
    than the guest's is still the wrong answer.

    And it writes nothing but the destination row: the guest keeps the
    destination pointer, the count and the coordinate in stack slots for the
    length of the loop and never stores them back into the caller's struct.
    The first version of this one did, which the harness caught.
    """
    print("\na row resample stands in")
    src = (ROOT / "rust/crates/ios32-interpreter/src/standin.rs").read_text()
    body = src[src.index("pub unsafe fn resample(cpu: &mut Cpu, base: *mut u8, watch: &Watch)"):]
    body = body[:body.index("\n}\n")]
    # The channel order is the one the disassembly reads, which is not the
    # order of the channels: the struct holds 1, 0, 3, 2.
    check("the four channels are read in the order the struct holds them",
          "for (c, at) in chan.iter_mut().zip([0x0c, 0x00, 0x24, 0x18]) {" in body, True)
    check("...and the interpolation is 16.16 and truncating",
          "let nx = 0x10000u32.wrapping_sub(fx);" in body
          and "let v = fy.wrapping_mul(bot).wrapping_add(ny.wrapping_mul(top)) >> 16;" in body, True)
    check("...with a channel normalised the way the guest normalises it",
          "u32::from(px.wrapping_shr(sh_in).wrapping_shl(lo) as u8)" in src, True)
    # The one thing it must not do. The guest never writes the params struct;
    # a stand-in that did would be a change the caller can see.
    check("nothing is written back into the caller's struct",
          (body.count("watch.store("), "watch.store(base, dst, out)?;" in body), (1, True))
    # A row of a million pixels is not a row.
    check("...and a count that is not a scanline is declined",
          "if count > MAX_PIXELS {\n            return Ok(false);" in body, True)

    # The differential, which is the whole of the evidence: the guest's own
    # machine code, run by the interpreter, against this side's C++ over
    # formats a camera pipeline uses and formats chosen to be awkward.
    runner = ROOT / "build/m32run"
    image = fixture_image("code_hash_standins")
    hashed = fixture_values("code_hash_standins") if runner.exists() and image.exists() else None
    if hashed is not None:
        r = subprocess.run([str(runner), str(image), "--resample-diff"],
                           capture_output=True, text=True)
        check("the resample stand-in agrees with the function it replaces",
              r.returncode, 0)
        m = re.search(r"(\d+) cases, (\d+) identical", r.stdout)
        check("...over every case the harness put to it",
              (m.group(1), m.group(2)) if m else None, ("4000", "4000"))
        # It has to find its own entry, because there is no symbol to find it
        # by: the harness hashes the image's functions exactly as the builders
        # do.
        at, length = hashed["resample"]
        check("...found by hashing the image's own functions",
              f"{at:#x}, {length} bytes" in r.stdout, True)
        speed = re.search(r"stand-in\s+[\d.]+ ms, ([\d.]+)x", r.stdout)
        check("...and is worth having", float(speed.group(1)) > 10.0 if speed else 0,
              True)


@tier("local")
def check_the_plane_test_stands_in() -> None:
    """A box against planes: the culling test a renderer asks of every object.

    A renderer's main thread can spend a large share of its guest
    instructions in one short ARM function: whether a box (a centre and half
    extents) lies inside every one of a run of planes, the culling test a
    renderer asks of every object. It is a local symbol of a stripped app, so
    it is matched by the hash of its own bytes, as the row resample is.

    What the stand-in promises is everything the function leaves, not only
    r0. The function does its singles with NEON on D registers, two lanes a
    register, the upper lane whatever was there; |n| is a compare with nought
    and a VNEG of the whole register; it borrows lr as a pointer into the
    planes and does not put it back; and it pushes two words. So the
    stand-in is those instructions one by one over d0-d6 with the loop's own
    host instructions for each product and sum, and the harness compares r0-
    r15, both sets of flags, d0-d31 and the pushed words on every case.

    lr is why an answered stand-in leaves the pc at the return address now:
    the loop made the return from lr, which this function leaves pointing at
    a plane.
    """
    print("\na plane test stands in")
    src = (ROOT / "rust/crates/ios32-interpreter/src/standin.rs").read_text()
    body = src[src.index("pub unsafe fn plane_bounds(cpu: &mut Cpu, base: *mut u8, watch: &Watch)"):]
    body = body[:body.index("\n}\n")]
    check("the singles are the host's instructions, both lanes of each register",
          ("let hi = floating_point::mul32(Self::of(&self.hi, n), Self::of(&self.hi, m));" in src,
           "let lo = floating_point::add32(Self::of(&self.lo, n), Self::of(&self.lo, m));" in src), (True, True))
    check("...with |n| a compare with nought and a negation of the whole register",
          ("if x[0] {\n                d.vneg(6);" in body,
           "let hi = f32::from_bits(Self::of(&self.hi, d).to_bits() ^ 0x8000_0000);" in src), (True, True))
    check("...the two words pushed, and nothing else written",
          body.count("watch.store("), 2)
    check("...the registers written only once every access is made",
          body.index("cpu.r[0] = u32::from(inside);") > body.index("while i < count {"), True)
    # The return is made from where the stand-in left the pc, not from lr.
    run_rs = (ROOT / "rust/crates/ios32-interpreter/src/run.rs").read_text()
    run_cpp = (ROOT / "core/src/interpreter/run.cpp").read_text()
    check("an answered stand-in returns to the pc it left, in both loops",
          ("cx.cpu.r[15] &= !1;" in run_rs, "cx.cpu.r[15] = cx.cpu.r[14] & !1;" in run_rs,
           "cpu_.pc() = cpu_.pc() & ~1u;" in run_cpp), (True, False, True))

    # The differential: the guest's own machine code against the stand-in, on
    # everything either leaves.
    runner = ROOT / "build/m32run"
    image = fixture_image("code_hash_standins")
    hashed = fixture_values("code_hash_standins") if runner.exists() and image.exists() else None
    if hashed is not None:
        r = subprocess.run([str(runner), str(image), "--planes-diff"],
                           capture_output=True, text=True, timeout=600)
        check("the plane test stand-in agrees with the function it replaces",
              r.returncode, 0)
        m = re.search(r"(\d+) cases, (\d+) identical", r.stdout)
        check("...over every case the harness put to it",
              (m.group(1), m.group(2)) if m else None, ("3000", "3000"))
        at, length = hashed["plane_bounds"]
        check("...found by hashing the image's own functions",
              f"{at:#x}, {length} bytes" in r.stdout, True)
        speed = re.search(r"stand-in\s+[\d.]+ ms, ([\d.]+)x", r.stdout)
        check("...and is worth having", float(speed.group(1)) > 10.0 if speed else 0,
              True)


@tier("local")
def check_the_hash_lookup_stands_in() -> None:
    """A hash table's lookup, some thousands of times a frame.

    An engine that keeps its objects by instance ID in a
    google::dense_hash_map<int, ...> asks it some thousands of times a
    frame: find, which calls find_position (Jenkins' integer hash, then
    quadratic probing over eight-byte buckets) and the iterator's advance
    past empty and deleted buckets. The three are ARM and lie end to end;
    find is matched by the hash of its bytes, and because it calls the two
    with relative BLs its hash says where they are and not what they are, so
    the first call at an address hashes them as well.

    What the stand-in promises is everything the three leave: the iterator,
    find_position's pair on find's stack, every word the three push, and
    r0-r3, r9, r12, lr and the flags as their last instructions leave them.
    Every read is made before anything is written, so a call it cannot answer
    to the word -- a read that faults or is in the null page, a read or the
    iterator inside the stack words the call writes, a walk that does not
    end -- is declined with nothing written, and the guest's own code runs.
    The harness compares every register and the whole window the cases live
    in, and holds a decline to those reasons.
    """
    print("\na hash lookup stands in")
    src = (ROOT / "rust/crates/ios32-interpreter/src/standin.rs").read_text()
    body = src[src.index("pub unsafe fn hash_find_walk(cpu: &mut Cpu, base: *mut u8, watch: &Watch)"):]
    body = body[:body.index("\n}\n")]
    check("the reads are made, and may decline, before the first write",
          body.index("let Some((buckets, n, third, probed)) = read else {")
          < body.index("watch.store("), True)
    check("...the writes are the guest's: four pushed, six and a pair, three, and two",
          body.count("watch.store("), 4 + 8 + 1 + 2 + 2 + 2)
    check("...the callees' bytes are checked at the first call at an address",
          ("HASH_OK.load(Ordering::Relaxed) == entry" in src,
           "CALLEES.iter().all(" in src,
           "HASH_FIND => hash_find(cpu, base, watch)?," in src), (True, True, True))
    check("...and the loop answers it where it arrives",
          "id != HAAR_EVAL && id != ROW_RESAMPLE && id != PLANE_BOUNDS && id != HASH_FIND" in src,
          True)

    runner = ROOT / "build/m32run"
    image = fixture_image("code_hash_standins")
    hashed = fixture_values("code_hash_standins") if runner.exists() and image.exists() else None
    if hashed is not None:
        r = subprocess.run([str(runner), str(image), "--hash-diff"],
                           capture_output=True, text=True, timeout=600)
        check("the hash lookup stand-in agrees with the functions it replaces",
              r.returncode, 0)
        m = re.search(r"(\d+) cases, (\d+) identical: (\d+) answered \((\d+) found their key, "
                      r"(\d+) did not", r.stdout)
        check("...over every case the harness put to it",
              (m.group(1), m.group(2)) if m else None, ("4000", "4000"))
        check("...answering nearly all of them, found and not",
              (int(m.group(3)) > 3500, int(m.group(4)) > 500, int(m.group(5)) > 500)
              if m else None, (True, True, True))
        at, length = hashed["hash_find"]
        check("...found by hashing the image's own functions",
              f"{at:#x}, {length} bytes" in r.stdout, True)
        speed = re.search(r"stand-in\s+[\d.]+ ms, ([\d.]+)x", r.stdout)
        check("...and is worth having", float(speed.group(1)) > 5.0 if speed else 0,
              True)


@tier("local")
def check_the_macho_reader_is_rust_behind_the_same_fields() -> None:
    """The Mach-O reader is Rust, and lower::MachO is still what the build reads.

    rust/crates/ios32-macho is the reader that was C++ in
    core/src/lower/macho.cpp, written again: the fat slice chosen the same
    way, the same fields off the same commands, the function starts from the
    same four sources, the rebases, exports and binds from the opcode
    streams or from what stood in their place before them, and the same
    sentence for every binary it refuses. The image build and the
    disassembly go on reading lower::MachO, whose constructor fills the same
    fields from the Rust reader's view and whose four tables ask the Rust
    handle, shared by every copy of the object and freed with the last. The
    C++ reader stood in the same class behind IOS32_RUST_CORE and is
    deleted (check_there_is_one_macho_reader).

    The crate borrows the names it reads from the file, forbids unsafe, and
    has no dependency. Three kinds of input the C++ answered by exhausting
    memory or the stack are refused with a sentence of this reader's own,
    marked as such across the ABI, which is how the comparison knew not to
    ask the C++: a universal binary inside its own slice, an opcode stream that
    names more addresses than the file has bytes, and an export trie that
    points at a node twice or names more than it could hold.
    """
    print("\nthe Mach-O reader is Rust behind the same fields")
    cpp = read_source("core/src/lower/macho.cpp")
    hdr = read_source("core/src/lower/macho.h")
    ctor = cpp[cpp.index("MachO::MachO(const uint8_t* p, size_t n) {"):]
    ctor = ctor[:ctor.index("\n}\n")]
    check("the constructor reads in Rust",
          ctor + "\n}\n", "MachO::MachO(const uint8_t* p, size_t n) {\n    readInRust(p, n);\n}\n")
    fill = cpp[cpp.index("void MachO::readInRust(const uint8_t* p, size_t n) {"):]
    fill = fill[:fill.index("\n}\n")]
    check("the handle is shared by every copy and freed with the last",
          ("rust_.reset(ios32_macho_open(p, n), ios32_macho_free);" in fill,
           "std::shared_ptr<Ios32Macho> rust_;" in hdr),
          (True, True))
    check("a refusal is thrown as a LowerError, as the C++ reader threw its own, with the Rust reader's words",
          "if (v.status != IOS32_MACHO_OK) fail(text(v.error));" in fill, True)
    fields = ["data", "fat_archs", "slice_note", "cputype", "cpusubtype", "filetype", "ncmds",
              "sizeofcmds", "flags", "dylibs", "install_name", "function_starts_source",
              "objc_seed_note", "objc_unreadable_classes", "has_uuid", "entry", "min_os", "sdk",
              "has_symtab_", "has_dysymtab_", "has_dyld_info_", "has_dice_cmd_", "has_encryption_",
              "cryptid_"]
    check("every field is filled from the view",
          [f for f in fields if not re.search(rf"\n    {f} = ", fill)]
          + [f for f in ("segments", "sections", "symbols", "dice") if f"{f}.push_back(" not in fill]
          + [f for f in ("indirect_symbols", "function_starts") if f"{f}.assign(v.{f}," not in fill]
          + [f for f in ("uuid", "symtab_", "dysymtab_", "dyld_info_", "func_starts_cmd_", "dice_cmd_")
             if f"memcpy({f}, v." not in fill]
          + ([] if "thumb_functions.insert(v.thumb_functions," in fill else ["thumb_functions"]), [])
    tables = {"exports": "ios32_macho_exports", "rebases": "ios32_macho_rebases",
              "binds": "ios32_macho_binds", "prebindingFixes": "ios32_macho_prebinding_fixes"}
    asked = []
    for method, fn in tables.items():
        i = cpp.index(f"MachO::{method}() const {{")
        body = cpp[i:cpp.index("\n}\n", i)]
        asked.append(("if (rust_)" not in body and f"*{fn}(rust_.get());" in body
                      and "if (t.status != IOS32_MACHO_OK) fail(text(t.error));" in body
                      and len(body.splitlines()) <= 24))
    check("each of the four tables asks the handle, and does nothing else", asked, [True] * 4)
    check("the helpers over the same bytes are still C++, with no word of the switch",
          [("rust" in cpp[cpp.index(sig):cpp.index("\n}\n", cpp.index(sig))])
           for sig in ("const Segment* MachO::segment(", "const Section* MachO::section(",
                       "std::vector<uint8_t> MachO::sectionData(",
                       "std::vector<const Section*> MachO::stubSections() const {",
                       "bool MachO::read(uint32_t addr, uint32_t size, uint8_t* dst) const {")],
          [False] * 5)

    crate = ROOT / "rust/crates/ios32-macho"
    lib = (crate / "src/lib.rs").read_text()
    manifest = (crate / "Cargo.toml").read_text()
    sources = {f.name: f.read_text() for f in sorted((crate / "src").glob("*.rs"))}
    check("the crate has no dependency and forbids unsafe",
          (manifest[manifest.index("[dependencies]"):].strip(), "#![forbid(unsafe_code)]" in lib,
           [n for n, t in sources.items()
            if re.search(r"\bunsafe\b", re.sub(r"//[^\n]*", "", t).replace("#![forbid(unsafe_code)]", ""))]),
          ("[dependencies]", True, []))
    read = "".join(t for n, t in sources.items() if n != "tests.rs")
    check("nothing in it unwraps, panics on purpose or indexes with a number the file gave",
          (re.findall(r"\.unwrap\(\)|\.expect\(|panic!|unreachable!|todo!", read),
           re.findall(r"\[(?:off|pos|at|idx|i|slot)\b[^\]]*\]", read)), ([], []))
    check("a list whose length the file decides is allowed to fail to grow",
          ("list.try_reserve(1)?;" in sources["view.rs"],
           "self.symbols.try_reserve((nsyms as usize).min(data.len() / 12))?;" in lib), (True, True))
    check("the slices are tried armv7s, armv7, armv6, and a slice's own container is refused",
          ("const SLICE_ORDER: [u32; 3] = [CPU_SUBTYPE_ARM_V7S, CPU_SUBTYPE_ARM_V7, CPU_SUBTYPE_ARM_V6];"
           in lib,
           "            if in_fat {\n                return guard(NESTED_FAT);\n            }\n" in lib),
          (True, True))
    dyld = sources["dyld.rs"]
    check("the three guards of the streams and the trie are this reader's own",
          ("return guard(too_many(\"rebase\"));" in dyld, "return guard(too_many(\"bind\"));" in dyld,
           "return guard(\"export trie does not end\");" in dyld,
           "return guard(\"the export trie names more than it could hold\");" in dyld),
          (True, True, True, True))
    check("...and a guard is said apart from a refusal across the ABI",
          ("IOS32_MACHO_GUARDED = 2," in read_source("core/include/ios32/rust/macho.h"),
           "        Error::Refused(_) => Ios32MachoStatus::Refused,\n"
           "        Error::Guarded(_) => Ios32MachoStatus::Guarded,\n" in read_source("rust/crates/ios32-core/src/macho.rs"),
           "    Guarded = 2,\n" in read_source("rust/crates/ios32-core/src/macho.rs")), (True, True, True))
    abi = read_source("rust/crates/ios32-core/src/macho.rs")
    sizes = re.search(r"sizeof\(Ios32MachoView\) == (\d+)", cpp)
    check("both sides assert the size of the view they share",
          (sizes is not None and f"size_of::<Ios32MachoView>() == {sizes[1]}" in abi,
           "sizeof(Ios32MachoBind) == 48" in cpp and "size_of::<Ios32MachoBind>() == 48" in abi),
          (True, True))
    # Where the starts came from is an enum in the crate, which the ABI writes as the header's bits:
    # each bit's number in the header, in the Rust that writes it, and in the assert beside that.
    bits = re.search(r"enum StartsBit \{\n(.*?)\n\}\n", abi, re.S)
    header_bits = re.findall(r"\bIOS32_MACHO_STARTS_(\w+) = (\d+),",
                             re.sub(r"//[^\n]*", "", read_source("core/include/ios32/rust/macho.h")))
    check("where the starts came from crosses the ABI as the header's bits, name for name and number for number",
          ([(re.sub(r"(?<!^)(?=[A-Z])", "_", v).upper(), n) for v, n in re.findall(r"^    (\w+) = (\d+),$", bits[1], re.M)]
           if bits else None,
           [f"StartsBit::{v} as u32 == {n}" in abi for v, n in re.findall(r"^    (\w+) = (\d+),$", bits[1], re.M)]
           if bits else None),
          (header_bits, [True] * len(header_bits)))
    check("every unsafe block at the boundary says why it is sound",
          (len(re.findall(r"\n\s*// SAFETY:", abi)) >= len(re.findall(r"unsafe \{", abi)) > 0), True)
    if not (M32RUN.exists() and PRIMARY.exists()):
        print("  \033[33mskip\033[0m no m32run or no staged app to read")
        return
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "short.bin").write_bytes(PRIMARY.read_bytes()[:0x900])
        r = subprocess.run([str(M32RUN), "--build-image", str(Path(tmp) / "short.bin"),
                            str(Path(tmp) / "short.i32")], capture_output=True, text=True)
        check("a binary cut short is refused in the reader's words, which were the C++ reader's",
              (r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stderr).strip()),
              (1, "build-image failed: read past end of file at 0x900"))


@tier("local")
def check_the_image_parts_that_only_compute_are_rust() -> None:
    """What writing an image and opening one do to bytes alone is Rust.

    rust/crates/ios32-image holds the parts of core/src/lower/image.cpp and of
    core/src/image.cpp that touch nothing but bytes: the string table, whose
    order is the format; which bind slots the image answers itself; a
    library's name; where a slot lies in the payloads; the stand-ins a binary
    is eligible for; the span of its segments; the three questions the
    launcher asks of a binary it has converted; what an image is asked before
    anything reads it; and the bit a record that says the next one follows
    it. Each is reached from the C++ function that was there, which is now
    the call and nothing else: the C++ version each kept for
    IOS32_RUST_CORE=0 is deleted. The code map and the lowering are the part
    `lower`'s, which reads the binary through the reader's handle; the list
    of stand-ins, the layout, the file and the mapping are C++.

    The format's numbers are in two places now -- image.h and the crate --
    and a record of the code, its flags and its opcode are neither's: they
    are rust/crates/ios32-ir's, the crate the interpreter's loop reads a
    record through too, whose opcodes are held to ir_opcodes.def, the one file
    that says what they are, as it is compiled.

    The check an image passes is the Rust one alone, and it refuses what
    the C++ check did, in the same words, and three things more: the C++
    looked at the bounds of eight tables and not at the exports, the
    rebases, a segment's payload or the end of the string table, and an
    image damaged there was opened and read past its end. The builder
    writes none of them.
    """
    print("\nthe image parts that only compute are Rust")
    lower = read_source("rust/crates/ios32-core/src/build.rs")
    reader = read_source("core/src/image.cpp")

    def body(src: str, sig: str) -> str:
        i = src.index(sig)
        return src[i:src.index("\n}\n", i)]

    session = read_source("core/host/guest_runtime.mm")
    check("the build is the library's, one call a conversion, and the launcher calls it in one place, for an "
          "app and for a library, and packs what comes of it",
          (session.count("ios32_image_build("), session.count("ios32_image_build_free("),
           session.count("convertInto("), session.count("ios32_image_pack(")), (1, 1, 3, 1))
    check("...which asks each question of the writer, the lowering and the reader of the binary it parsed",
          [w for w in ("local_definitions(mo)?", "library_name(mo, b.library_ordinal)",
                       "payload_offset(&seg_recs, addr)", "substitutions_in(mo, STANDIN_NAMES, STANDIN_CODES)",
                       "vm_span(mo)", "StringTable::new()", "ios32_lower::code::lower_code(mo, p, mutation)",
                       "map::code_ranges(mo)", "mo.prebinding_fixes()?") if w not in lower], [])
    check("a slot with no payload behind it is refused in one place, in the words it always was",
          lower.count('"bind target {} has no segment payload behind it"'), 1)
    opened = body(reader, "bool Image::open(const std::string& path, std::string* err) {")
    check("an image is checked and its linear bits worked out in Rust, before any C++ reads it",
          ("const size_t said = ios32_image_check(data_, size_, why, sizeof why);" in opened,
           "ios32_image_linear_next(data_ + hdr_->off_code, hdr_->n_code, data_ + hdr_->off_pcmap," in opened,
           opened.index("ios32_image_check(") < opened.index("hdr_ = reinterpret_cast<const ImageHeader*>(data_);")),
          (True, True, True))
    check("...and there is no C++ check after it, nor a C++ walk of the map",
          ('"image tables out of bounds"' in reader, '"image truncated"' in reader, "in_bounds" in reader,
           "linear_[prev >> 3]" in reader, "recordInterworks(cd[prev])" in reader),
          (False, False, False, False, False))
    check("the mapping, the room it is kept in and the loader are C++ and name no Rust",
          ["ios32_" in body(reader, sig)
           for sig in ("void Image::unmap() {", "bool growInPlace(ImageRoom& room, size_t whole) {",
                       "bool Loader::load(const Image& img, const Image* const* libs, size_t n_libs,")],
          [False, False, False])

    crate = ROOT / "rust/crates/ios32-image"
    lib = (crate / "src/lib.rs").read_text()
    manifest = (crate / "Cargo.toml").read_text()
    sources = {f.name: f.read_text() for f in sorted((crate / "src").glob("*.rs"))}
    check("the crate depends on the record and the Mach-O reader alone and forbids unsafe",
          (manifest[manifest.index("[dependencies]"):].split(), "#![forbid(unsafe_code)]" in lib,
           [n for n, t in sources.items()
            if re.search(r"\bunsafe\b", re.sub(r"//[^\n]*", "", t).replace("#![forbid(unsafe_code)]", ""))]),
          (["[dependencies]", "ios32-ir.workspace", "=", "true", "ios32-macho.workspace", "=", "true"], True, []))
    ir = ROOT / "rust/crates/ios32-ir"
    ir_lib, record_rs, ops = ((ir / "src" / f).read_text() for f in ("lib.rs", "record.rs", "opcodes.rs"))
    check("the opcode numbers come from ir_opcodes.def, which the crate that has them is held to as it is compiled, "
          "and this one has none of its own, nor a record's layout",
          ('const DEF: &[u8] = include_bytes!("../../../../core/include/ios32/ir_opcodes.def");' in ops,
           'const _: () = assert!(list_is_the_files(), "opcodes.rs is not core/include/ios32/ir_opcodes.def");' in ops,
           "use ios32_ir::{NO_RECORD, Record};\n" in sources["check.rs"],
           "let Some(here) = records.get(idx as usize).map(Record::from_bytes) else { continue };"
           in sources["check.rs"],
           (crate / "build.rs").exists(), "include!" in lib,
           re.findall(r"const (?:OP_\w+|NO_RECORD|IF_\w+|REG_PC|RECORD_SIZE)\b|\br\[\d+\]",
                      "".join(t for n, t in sources.items() if n != "tests.rs"))),
          (True, True, True, True, False, False, []))
    check("...that crate forbids unsafe, depends on nothing, and lets no match on an opcode have an arm for the rest",
          ((ir / "Cargo.toml").read_text().rstrip().endswith("[dependencies]"),
           "#![forbid(unsafe_code)]\n#![deny(clippy::wildcard_enum_match_arm)]\n" in ir_lib,
           re.findall(r"^ *_ =>", record_rs + ops, re.M),
           "        let Some(op) = self.opcode() else { return arm_write_to_pc };\n        match op {\n" in record_rs),
          (True, True, [], True))

    # The numbers of the format, in the C++ that defines it and in the crates.
    image_h = read_source("core/include/ios32/image.h")
    ir_h = read_source("core/include/ios32/ir.h")

    def cxx(pattern: str, src: str = image_h) -> int:
        m = re.search(pattern, src)
        return int(m[1], 0) if m else -1

    def rust(name: str, src: str = lib) -> int:
        m = re.search(rf"pub const {name}: \w+ = (?:Flags\()?([0-9A-Fa-fx_]+)(?: << (\d+))?\)?;", src)
        return (int(m[1].replace("_", ""), 0) << int(m[2] or 0)) if m else -2

    record = record_rs[record_rs.index("pub struct Record {"):]
    record = re.findall(r"^    pub (\w+): (\w+),$", record[:record.index("}\n")], re.M)
    cxx_record = ir_h[ir_h.index("struct Record {"):ir_h.index("static_assert(sizeof(Record) == 16,")]
    cxx_fields = [(name, kind) for kind, names in re.findall(r"^    (uint\d+_t) ([\w, ]+);", cxx_record, re.M)
                  for name in names.split(", ")]
    check("a record has the C++'s fields in the C++'s order and widths, packed as it packs them",
          ([(n, {"u8": "uint8_t", "u16": "uint16_t", "u32": "uint32_t", "Flags": "uint8_t"}.get(k)) for n, k in record],
           "#[repr(C, packed)]\n#[derive(Clone, Copy, Debug, PartialEq, Eq)]\npub struct Record {" in record_rs,
           "#pragma pack(push, 1)\nstruct Record {" in ir_h,
           "#[repr(transparent)]\n#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]\npub struct Flags(u8);" in record_rs),
          (cxx_fields, True, True, True))
    cxx_flags = dict(re.findall(r"^    IF_(\w+) = 1 << (\d+),", ir_h, re.M))
    check("...and its eight flags are the C++'s, bit for bit",
          (dict(re.findall(r"^    pub const (\w+): Flags = Flags\(1 << (\d+)\);$", record_rs, re.M)), len(cxx_flags)),
          (cxx_flags, 8))
    check("the crates' numbers of the format are the headers'",
          [rust("IMAGE_VERSION"), rust("LOWERING_REVISION"), rust("HEADER_SIZE"), rust("SEGMENT_SIZE"),
           rust("SECTION_SIZE"), rust("BIND_SIZE"),
           cxx(r"const _: \(\) = assert!\(size_of::<Record>\(\) == (\d+)\);", record_rs), rust("NO_RECORD", record_rs),
           rust("THUMB", record_rs), rust("REG_PC", record_rs)],
          [cxx(r"constexpr uint32_t kImageVersion = (\d+);"),
           cxx(r"constexpr uint32_t kLoweringRevision = (\d+);"),
           cxx(r"static_assert\(sizeof\(ImageHeader\) == (\d+),"),
           cxx(r"static_assert\(sizeof\(ImageSegment\) == (\d+),"),
           cxx(r"static_assert\(sizeof\(ImageSection\) == (\d+),"),
           cxx(r"static_assert\(sizeof\(ImageBind\) == (\d+),"),
           cxx(r"static_assert\(sizeof\(Record\) == (\d+),", ir_h),
           cxx(r"constexpr uint32_t kNoRecord = (0x[0-9A-Fa-f]+)u;", ir_h),
           1 << cxx(r"IF_THUMB = 1 << (\d+),", ir_h),
           cxx(r"constexpr uint8_t kRegPC = (\d+);", ir_h)])
    check("...and the records the two sides hand each other are held to one size at compile time",
          ("let sect = after(seg, n.seg, SEGMENT_SIZE as u32)?;" in lower,
           "size_of::<SegmentRecord>() == image::SEGMENT_SIZE"
           in read_source("rust/crates/ios32-core/src/image.rs")), (True, True))
    check_rs = sources["check.rs"]
    check("the three refusals Image::open did not make are the Rust check's, after its four",
          (check_rs.index('return Err("image tables out of bounds".into());')
           < check_rs.index("if !in_bounds(Word::OffExport, Word::NExport, EXPORT_SIZE)")
           < check_rs.index('return Err("image segment payload out of bounds".into());')
           < check_rs.index('return Err("image string table is not terminated".into());'),
           "hdr_->off_export" in opened or "hdr_->off_rebase" in opened),
          (True, False))

    if not (M32RUN.exists() and PRIMARY_IMAGE.exists()):
        print("  \033[33mskip\033[0m no m32run or no image to damage")
        return
    sound = PRIMARY_IMAGE.read_bytes()
    words = struct.unpack_from("<30I", sound, 8)
    n_seg, off_seg, off_str, sz_str = words[5], words[6], words[15], words[16]
    last_data_off, last_data_size = struct.unpack_from("<2I", sound, off_seg + (n_seg - 1) * 24 + 8)

    def with_word(index: int, value: int) -> bytes:
        out = bytearray(sound)
        struct.pack_into("<I", out, 8 + index * 4, value)
        return bytes(out)

    unterminated = bytearray(sound)
    unterminated[off_str + sz_str - 1] = ord("x")
    # (what it is, the bytes, what opening it says, whether the C++ check said so too while there was one)
    damaged = [
        ("cut inside its header", sound[:100], "image truncated", True),
        ("not an image", b"NOTANIMG" + sound[8:], "bad magic (not an .i32 image)", True),
        ("of another version", with_word(0, 4), "image version 4, expected 5", True),
        ("with more code than file", with_word(17, 0x10000000), "image tables out of bounds", True),
        ("with a pc map past the end", with_word(21, len(sound) - 8), "image tables out of bounds", True),
        ("with exports past the end", with_word(22, 0x10000000), "image tables out of bounds", False),
        ("with rebases past the end", with_word(25, len(sound) - 2) if words[24] else
         with_word(24, 0x10000000), "image tables out of bounds", False),
        ("cut inside its last segment's payload", sound[:last_data_off + last_data_size - 4096],
         "image segment payload out of bounds", False),
        ("with a string table that does not end", bytes(unterminated),
         "image string table is not terminated", False),
    ]
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "damaged.i32"
        for what, blob, want, both in damaged:
            path.write_bytes(blob)
            r = subprocess.run([str(M32RUN), str(path)], capture_output=True, text=True)
            check(f"an image {what} is refused" + ("" if both else " (the C++ check opened it)"),
                  (r.returncode, r.stderr.strip().splitlines()[-1:] if r.stderr.strip() else []),
                  (1, [f"error: {want}"]))


def _reader_inputs(tmp: Path) -> list[Path]:
    """The binaries the image checks make, written out: what both readers are held to here."""
    from tests.checks.interpreter import _listed_modes_macho  # noqa: PLC0415

    V7, V6 = C.CPU_SUBTYPE_ARM_V7, C.CPU_SUBTYPE_ARM_V6
    plain = _self_bound_macho()
    as_v6 = bytearray(plain)
    struct.pack_into("<I", as_v6, 8, V6)
    made = {
        "self-bound": plain,
        "prebound-arm": _prebound_macho(False),
        "prebound-thumb": _prebound_macho(True),
        "local-pointers": _local_pointer_macho(),
        "arm-island": _arm_island_macho(),
        "listed-modes": _listed_modes_macho(),
        "s3e": _s3e_code_macho(),
        "s3e-with-init": _s3e_code_macho(0x1900),
        "fat-two": _fat((V6, bytes(as_v6)), (V7, plain)),
        "fat-cut": _fat((V7, plain[: len(plain) // 3]), (V6, bytes(as_v6))),
        "fat-all-cut": _fat((V7, plain[:40])),
    }
    out = []
    for name, blob in made.items():
        path = tmp / f"{name}.bin"
        path.write_bytes(blob)
        out.append(path)
    return out


@tier("mac")
def check_there_is_one_macho_reader() -> None:
    """The Mach-O reader is the Rust one and there is no other: the C++ it was written from is deleted.

    While there were two, **m32run --macho-diff** read each binary through
    lower::MachO twice, with the switch's bit for the reader one way and then
    the other, and compared every field -- the private ones too, which decide
    what the tables say -- the rebases, the exports, the binds, the
    prebinding count, and what the launcher asks of a binary without wanting
    its fields. What both answered is the record
    check_the_macho_reader_answers_as_on_record holds the one reader to.

    Held here: what the reader says of the binaries the image checks make,
    in its own words, which the comparison printed and a digest
    does not: the three pointers of a prebound binary, the sentence each
    refusal ends in, the slice a cut one gives way to, and the guard of a
    slice that is its own container. Each of those readings is also the
    record's, to the bit.
    """
    print("\nthere is one Mach-O reader, the Rust one")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    from tools import frozen
    record = frozen.PARTS["macho"].path
    made = {p.name.split(".")[0]: p for p in frozen.made_binaries()}
    base = dict(os.environ)

    def reading(name: str) -> tuple[int, str]:
        r = subprocess.run([str(M32RUN), "--macho-frozen", str(made[name]), str(record)],
                           capture_output=True, text=True, env=base)
        m = re.search(r"(?m)^macho-frozen: 1 readings: (.*)$", r.stdout)
        return r.returncode, m[1] if m else r.stdout[-300:]
    said = {name: reading(name) for name in made}
    check("every binary the image checks make is read as the record has it",
          ([n for n, (rc, _) in said.items() if rc != 0], len(said)), ([], 15))
    check("...a prebound one with its three pointers to be read as dyld reads them",
          "3 prebinding fixes" in said["prebound-thumb"][1], True)
    check("...and the ones it refuses, in one sentence each",
          [said[n][1].split(";")[0] if n != "fat64" else said[n][1].rsplit("; the launcher", 1)[0]
           for n in ("empty", "thin64", "fat64", "fat-all-cut")],
          ["refused: file too small to be Mach-O",
           "refused: this is a 64-bit Mach-O (arm64)",
           "refused: no 32-bit ARM slice in this universal binary (it holds arm64); "
           "Purple Emulator runs armv6, armv7 and armv7s apps only",
           "refused: name field past end of file"])
    check("...the 64-bit one with what Purple Emulator does run", "; Purple Emulator runs armv6, armv7 and armv7s apps only" in
          said["thin64"][1], True)
    check("...the slice a cut one gave way to is the one it took",
          said["fat-cut"][1].startswith("armv6 "), True)
    check("a slice that is its own container is guarded, in the reader's own sentence",
          said["own-container"],
          (0, "guarded: a slice of this universal binary is itself a universal binary"))


@tier("local")
def check_a_damaged_binary_ends_as_on_record() -> None:
    """A binary damaged a few thousand ways is read, or refused, as the record has it.

    A reader of files the user chose meets files nobody wrote on purpose.
    **m32run --macho-frozen fuzz** makes the damage in memory and digests what
    the reader makes of each damaged copy: cut at every load command and
    every table; one bit flipped in the commands, each table, each opcode
    stream and the Objective-C metadata; every count, size and offset of the
    commands made enormous or nought; the opcode streams begun with a repeat
    of 2^40 and the export trie with a child that is its own parent; and the
    binary wrapped into universal ones whose slices overlap, coincide, hold
    their own container or run past the end. The same damage every run.
    While there were two readers, --macho-fuzz put each copy through both
    and compared; the record is of what both said.

    A copy the reader refuses with a guard is one the C++ answered by
    running out of memory or of stack, and was not put to it; those are
    counted, and the sentences are the reader's own few.
    """
    print("\na damaged binary ends as on record")
    probe = read_source("core/host/m32run/probe_machodiff.cpp")
    fuzz = probe[probe.index("int machoFuzzRun(const std::vector<const char*>& paths, MachoFrozen* z, "
                             "frozen::Chunk* chunk) {"):]
    fuzz = fuzz[:fuzz.index("\n}\n")]
    check("the damage is cuts, flipped bits, enormous words, endless repeats and overlapping slices",
          [w in fuzz for w in ('run("cut to "', ') flipped",', "for (uint32_t v : {0xFFFFFFFFu, 0x7FFFFFFFu, 0x10000000u, 0u}) {",
                               '" begun with a repeat without end"', '"fat: the second slice begins inside the first"',
                               '"fat: a slice that is the whole container"', '"fat: a universal binary in a slice"')],
          [True] * 7)
    check("...the same every run: the bits come from the file's length",
          "uint64_t rng = 0x9E3779B97F4A7C15ull ^ file.size();" in fuzz, True)
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    known = {"a slice of this universal binary is itself a universal binary", "export trie does not end",
             "the export trie names more than it could hold",
             "the bind stream names more addresses than the file has bytes",
             "the rebase stream names more addresses than the file has bytes",
             "out of memory reading the binary"}
    from tools import frozen
    # A staged app's lines are the private overlay's record (tools/frozen.py).
    part = frozen.PARTS["macho"]
    for what, paths, least, record in (("the binaries the image checks make", frozen.made_thin_binaries(), 400,
                                        part.path),
                                       ("a staged app", frozen.staged_binary(), 3000, part.overlay)):
        if not paths:
            print("  \033[33mskip\033[0m no staged app to damage")
            continue
        if not record.exists():
            print(f"  \033[33mskip\033[0m no {record.name} in the private overlay's frozen/, where a staged app's "
                  "lines are")
            continue
        runs = [subprocess.run([str(M32RUN), "--macho-frozen", "fuzz", str(p), str(record)],
                               capture_output=True, text=True) for p in paths]
        copies = [int(m[1]) for r in runs for m in re.finditer(r"macho-frozen: (\d+) readings", r.stdout)]
        check(f"{what}: every damaged copy ends as the record has it",
              ([r.returncode for r in runs if r.returncode],
               len(copies) == len(paths) and min(copies) >= least), ([], True))
        guards = {line.split("\t", 2)[2] for r in runs for line in r.stdout.splitlines()
                  if line.startswith("guarded\t")}
        check("...and what was guarded was one of the reader's own sentences",
              (sorted(guards - known), bool(guards)), ([], True))


@tier("local")
def check_the_macho_reader_answers_as_on_record() -> None:
    """tests/frozen/macho.txt: the Mach-O reader's fields, tables and refusals, held to a record.

    --macho-diff and --macho-fuzz needed two readers. `m32run --macho-frozen
    FILE record` is the reader, with everything the two were compared in as
    digests: a line for the fields, one each for the rebases, the exports
    and the binds, one for what the launcher asks, or a line that says the
    binary was refused or guarded with a digest of the sentence.
    `--macho-frozen fuzz FILE` is the damaged copies of --macho-fuzz through
    the same, 64 of a kind a line. The record was made while the C++ reader
    and the Rust one both answered it; the Rust one, which is the only one
    now, is held to it. A binary is named by the SHA-256 of its bytes: the
    record has the binaries the image checks make, which this tree always
    has, and the executable of every app that was staged on the day, which
    another tree may not have and then skips.

    `--tamper field|table|launcher` spoils one reading in three, and the
    hold fails on the lines that part of the answer is in.
    """
    print("\nthe Mach-O reader against its record")
    from tools import frozen
    part = frozen.PARTS["macho"]
    probe = read_source("core/host/m32run/probe_machodiff.cpp")
    hdr = read_source("core/src/lower/macho.h")
    cls = hdr[hdr.index("class MachO {"):hdr.index("    std::string arch() const;")]
    public = [f for f in re.findall(r"\b(\w+)(?: = [^;,]+| = \{\})?[;,]", re.sub(r"//[^\n]*", "", cls))
              if f not in ("n", "MachO", "none")]
    private = ["has_symtab_", "symtab_", "has_dysymtab_", "dysymtab_", "has_dyld_info_", "dyld_info_",
               "func_starts_cmd_", "dice_cmd_", "has_dice_cmd_", "has_encryption_", "cryptid_"]
    digest = probe[probe.index("uint64_t MachODiff::digest("):]
    digest = digest[:digest.index("\n}\n")]
    check("the digest of a reading is of every field the class has, the private ones too",
          (len(public) >= 24, [f for f in public + private if not re.search(rf"\ba\.{f}\b", digest)]), (True, []))
    one = probe[probe.index("std::vector<MachoPart> machoFrozenOne("):]
    one = one[:one.index("\n}\n")]
    check("...and a binary's lines are of the tables and the launcher's questions --macho-diff asks",
          [w in one for w in ("a.rebases()", "a.exports()", "a.binds()", "a.prebindingFixes()",
                              "ios32_image_substitution_count_for(file.data(), file.size())",
                              "ios32_image_prebinding_fixes_for(file.data(), file.size())",
                              "ios32_image_header_is_of(q[0], q[1], q[2], q[3], file.data(), file.size())",
                              "if (v.status == IOS32_MACHO_GUARDED) {")], [True] * 8)
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    made = {p.name.split(".")[0]: p for p in frozen.made_binaries()}
    frozen_record_holds("macho", "the reader")
    record = part.path
    lines = frozen.body(part.text())
    named = dict(re.findall(r"(?m)^# input ([0-9a-f]{64}) is (\S+)$", record.read_text()))
    by_input = {}
    for l in lines:
        mode, digest_, what = l.split()[0].split("/", 2)
        if mode == "macho":
            by_input.setdefault(named.get(digest_, "staged"), set()).add(what)
    whole = {"fields", "rebases", "exports", "binds", "launcher"}
    check("a made binary is five lines, or the one line of a refusal or a guard beside the launcher's",
          ({n: sorted(by_input.get(n, [])) for n in ("empty", "thin64", "fat64", "fat-all-cut", "own-container")},
           [n for n in made if n not in ("empty", "thin64", "fat64", "fat-all-cut", "own-container")
            and by_input.get(n) != whole]),
          ({"empty": ["launcher", "refused"], "thin64": ["launcher", "refused"], "fat64": ["launcher", "refused"],
            "fat-all-cut": ["launcher", "refused"], "own-container": ["guarded"]}, []))
    fuzz = collections.Counter(l.split()[0].split("/")[2] for l in lines if l.startswith("macho-fuzz/"))
    copies = sum(int(l.split()[1]) for l in lines if l.startswith("macho-fuzz/"))
    check("the damaged copies are thousands, of every kind of damage",
          (sorted(fuzz), copies > 6000), (["bit", "cut", "endless", "fat", "whole", "word"], True))
    base = dict(os.environ)
    src = made["prebound-thumb"]
    for what, wrong in (("field", ["fields"]), ("table", ["binds", "exports", "rebases"]), ("launcher", ["launcher"])):
        r = subprocess.run([str(M32RUN), "--macho-frozen", "--tamper", what, str(src), str(record)],
                           capture_output=True, text=True, env=base)
        check(f"--tamper {what}: the hold of a binary fails on that part of its answer and no other",
              (r.returncode, sorted(m.rsplit("/", 1)[1] for m in re.findall(r"(?m)^frozen (\S+): NOT THE RECORD'S ANSWER", r.stdout))),
              (1, wrong))
        r = subprocess.run([str(M32RUN), "--macho-frozen", "--tamper", what, "fuzz", str(src), str(record)],
                           capture_output=True, text=True, env=base)
        check(f"...and of its damaged copies, on the lines the spoiled ones are in",
              (r.returncode, len(re.findall(r"(?m)^frozen \S+: NOT THE RECORD'S ANSWER", r.stdout)) >= 1,
               "tampered with" in r.stdout), (1, True, True))
    digest_ = frozen.sha256(src)
    r = subprocess.run([str(M32RUN), "--macho-frozen", str(src), "list", f"macho/{digest_}/binds"],
                       capture_output=True, text=True, env=base)
    check("`list` prints a binary's reading", (r.returncode, "3 prebinding fixes" in r.stdout, r.stdout.count("\n")),
          (0, True, 1))
    r = subprocess.run([str(M32RUN), "--macho-frozen", "fuzz", str(src), "list", f"macho-fuzz/{digest_}/fat/000"],
                       capture_output=True, text=True, env=base)
    check("...and a line's damaged copies, each with what was done to it",
          (r.returncode, len(r.stdout.splitlines()), " fat: a slice that is the whole container: " in r.stdout,
           " fat: a universal binary in a slice: guarded: " in r.stdout), (0, 15, True, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is and what makes it",
          ("`tests/frozen/macho.txt`" in notes, "`m32run --macho-frozen FILE record" in notes), (True, True))


@tier("local")
def check_an_image_opens_with_its_linear_bits() -> None:
    """Opening an image says how many of its records the next one follows, and the format's numbers are one set.

    **m32run --image-open** opens each image and says what Image::open said:
    how many records it has and how many the next one follows in the array,
    or the sentence it was refused with. The check an image passes and those
    bits are rust/crates/ios32-image's; while the C++ of both was kept,
    --load-diff opened each image both ways and compared, and an image built
    with IOS32_RUST_CORE=0 was held to be the same bytes as one built
    without. What holds an image's bytes now is the Python converter, which
    builds the same file by another hand (check_build_image), and the
    images' manifest (check_image_manifest); what holds the refusals is spelled out in
    check_the_image_parts_that_only_compute_are_rust, sentence by sentence;
    and the linear bits are held here to their own rule, on a map made
    strange. **m32run --image-format** prints the format's numbers as the
    Rust library has them beside the C++'s.
    """
    print("\nan image opens with its linear bits")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    r = subprocess.run([str(M32RUN), "--image-format"], capture_output=True, text=True)
    rows = [line.split("\t") for line in r.stdout.splitlines()]
    check("the Rust library's numbers of the format are the C++'s",
          (r.returncode, [row[0] for row in rows],
           [row[0] for row in rows if row[1].split()[1] != row[2].split()[1]]),
          (0, ["version", "lowering", "header_size", "segment_size", "section_size", "bind_size",
               "export_size", "standin_entry_size", "record_size", "no_record", "if_thumb", "op_count",
               "packed_version", "packed_header_size"], []))
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        images, refused = [], []
        for src in _reader_inputs(tmp):
            out = tmp / (src.stem + ".i32")
            b = subprocess.run([str(M32RUN), "--build-image", str(src), str(out)], capture_output=True, text=True)
            if b.returncode == 0:
                images.append(out)
            else:
                refused.append((src.name, re.sub(r"\033\[[0-9;]*m", "", b.stderr).strip()))
        check("every binary the image checks make builds, and the one that cannot is refused by name",
              (len(images), refused), (10, [("fat-all-cut.bin", "build-image failed: name field past end of file")]))
        if PRIMARY_IMAGE.exists():
            images.append(PRIMARY_IMAGE)
            sound = PRIMARY_IMAGE.read_bytes()
        else:
            sound = images[0].read_bytes()
        words = struct.unpack_from("<30I", sound, 8)

        def opened(paths: list[Path]) -> dict[str, str]:
            r = subprocess.run([str(M32RUN), "--image-open", *map(str, paths)], capture_output=True, text=True)
            return {line.split("\t")[0].rsplit("/", 1)[-1]: line.split("\t")[1]
                    for line in r.stdout.splitlines() if "\t" in line}
        said = opened(images)
        counts = {n: re.fullmatch(r"opened: (\d+) records, (\d+) linear, bits [0-9a-f]{16}", s) for n, s in said.items()}
        check("every image opens, each with no more linear records than it has records less one",
              ([n for n, m in counts.items() if not m or int(m[2]) > max(int(m[1]) - 1, 0)], len(said)),
              ([], len(images)))
        n_code, n_pcmap, off_pcmap = words[17], words[20], words[21]
        m = counts[(PRIMARY_IMAGE if PRIMARY_IMAGE.exists() else images[0]).name]
        check("a sound image has most of its records linear", int(m[2]) * 10 > int(m[1]) * 9 if n_code > 100 else True,
              True)
        # A pc map with thirty-two of its entries pointed past the code or back
        # at the first record: the walk passes over the first kind and calls
        # none of the second linear, so the records either side of each lose
        # their bit and no record gains one. (Both walks said so of this map
        # while there were two.)
        strange = bytearray(sound)
        used = [s for s in range(n_pcmap)
                if struct.unpack_from("<I", sound, off_pcmap + s * 4)[0] != 0xFFFFFFFF][100:164:2]
        for k, slot in enumerate(used):
            struct.pack_into("<I", strange, off_pcmap + slot * 4, 0x7FFFFFFF if k % 2 else 0)
        (tmp / "strange-map.i32").write_bytes(bytes(strange))
        odd = re.fullmatch(r"opened: (\d+) records, (\d+) linear, bits ([0-9a-f]{16})",
                           opened([tmp / "strange-map.i32"]).get("strange-map.i32", ""))
        if len(used) == 32:
            check("a map with entries past the code and back at the first record still opens, with fewer "
                  "linear records and no more",
                  (odd is not None, odd is not None and int(odd[1]) == int(m[1]),
                   odd is not None and 0 < int(m[2]) - int(odd[2]) <= 3 * len(used)), (True, True, True))
        (tmp / "short.i32").write_bytes(sound[:100])
        check("...and a refusal is said in the loader's words", opened([tmp / "short.i32"]),
              {"short.i32": "refused: image truncated"})
        _packed_images(tmp, images, said, opened)


def _packed_images(tmp: Path, images: list[Path], said: dict[str, str], opened) -> None:
    """The form a device keeps an image in: a fraction of its size, and the same image to whoever opens it.

    What the format refuses and how a block is found are the crate's to check
    (rust/crates/ios32-image/src/packed.rs); here it is LZFSE's, over images of
    real code, through Image::open.
    """
    held = tmp / "packed"
    held.mkdir()
    ran = [subprocess.run([str(M32RUN), "--image-pack", str(i), str(held / i.name)], capture_output=True).returncode
           for i in images]
    check("a packed image opens as the image does, each of them", (set(ran), opened(sorted(held.iterdir()))),
          ({0}, said))
    largest = max(images, key=lambda i: i.stat().st_size)
    packed = held / largest.name
    check("...and is under a third of its size", packed.stat().st_size * 3 < largest.stat().st_size, True)
    back = subprocess.run([str(M32RUN), "--image-unpack", str(packed), str(tmp / "back.i32")], capture_output=True)
    check("...and comes back to the same bytes",
          (back.returncode, (tmp / "back.i32").read_bytes() == largest.read_bytes()), (0, True))
    (tmp / "other").write_bytes(b"another file")
    r = subprocess.run([str(M32RUN), "--image-expanded", str(packed), str(tmp / "other")],
                       capture_output=True, text=True)
    check("what it is expanded into has no name, goes with it, and is never taken for a file that has its number",
          r.stdout.split("\n")[:-1],
          ["the first\t0", "...is in a file with no name\t1", "...which is closed with it\t1",
           "one in its room\t1", "...is in a file with no name\t1", "...which is closed with it\t1",
           "one opened while that is taken\t0", "...is in a file with no name\t1", "...which is closed with it\t1",
           "another file on its number is left alone\t1"])
    packed.write_bytes(packed.read_bytes()[:-1])
    check("one that was cut short is refused, and leaves nothing beside it",
          (opened([packed]), sorted(p.name for p in held.iterdir())),
          ({packed.name: "refused: expand image: packed image's blocks out of bounds"},
           sorted(i.name for i in images)))


def _interworks(name: str | None, thumb: bool, rd: int, imm: int) -> bool:
    """Whether a record may leave the guest in the other instruction set: the
    rule of `recordInterworks` in ir.h and of `Record::interworks` in ios32-ir,
    said a third time. `name` is None for a number that is no opcode's."""
    if name in ("BX", "BLX_REG", "BLX_IMM"):
        return True
    # A word loaded into pc names its set by bit 0, in either set.
    if name == "LDM":
        return bool(imm & (1 << 15))
    if name == "LDR":
        return rd == 15
    if name in ("B", "BL", "CBZ", "CBNZ", "TBB", "TBH", "STR", "STRB", "STRH", "STRD", "STM"):
        return False
    # A Thumb write to pc does not interwork, and ARM's does.
    return rd == 15 and not thumb


def _image_of_pairs(cases: list) -> bytes:
    """An image that is code and a pc map and nothing else: each case's record
    with a NOP of its own set straight after it, and a hole after each pair.
    The record's linear bit is then whether it interworks, and the NOP's is
    never set."""
    from tools.m32 import ir as IR  # noqa: PLC0415
    code, slots, addr = bytearray(), {}, 0
    for op, thumb, rd, imm in cases:
        size, flags = (2, IR.IF_THUMB) if thumb else (4, 0)
        for rec in (IR.Record(op=op, flags=flags, rd=rd, imm=imm, size=size),
                    IR.Record(op=IR.OP["NOP"], flags=flags, size=size)):
            slots[addr // 2] = len(code) // IR.RECORD_SIZE
            code += rec.pack()
            addr += size
        addr += 2
    pcmap = b"".join(struct.pack("<I", slots.get(s, 0xFFFFFFFF)) for s in range(addr // 2))
    words = [0] * 30
    words[0], words[27] = 5, 12                                    # the versions
    words[17], words[18] = len(code) // IR.RECORD_SIZE, 128          # n_code, off_code
    words[19], words[20], words[21] = 0x1000, len(pcmap) // 4, 128 + len(code)
    return b"IOS32IMG" + struct.pack("<30I", *words) + bytes(code) + pcmap


@tier("mac")
def check_both_sides_say_which_records_interwork() -> None:
    """Every opcode, in both sets, is said to interwork or not by the C++ and the Rust alike.

    The bit a record that Image::open works out is set only where the record
    cannot have changed the instruction set: `recordInterworks` in ir.h asks,
    and `Record::interworks` in rust/crates/ios32-ir when the Rust side opens
    the image. The Rust is a match that names every opcode, where the C++ has
    a `default:`, so the two are not the same text and nothing but their
    answers can be compared. Two images are made here, of every opcode and
    two numbers that are none, in ARM and in Thumb, naming the pc as rd or
    not and in a register list or not: one of the records this says
    interwork and one of those it says do not, each record with a NOP after
    it. **m32run --image-open** opens each and counts the bits, and the count
    is all of them in one image and none in the other only if the walk says
    what this says of every one.

    What it says of a load is the architecture's: a word loaded into pc names
    its instruction set by bit 0 in Thumb as in ARM, `ldr pc` as much as a
    pop. Both sides used to ask a Thumb `ldr pc` what they ask a Thumb
    `mov pc` -- which stays in Thumb -- and called the record after it its
    straight line.
    """
    print("\nboth sides say which records interwork")
    from tools.m32 import ir as IR  # noqa: PLC0415
    ir_h = read_source("core/include/ios32/ir.h")
    record_rs = read_source("rust/crates/ios32-ir/src/record.rs")
    rule = ir_h[ir_h.index("inline bool recordInterworks(const Record& in) {"):]
    rule = rule[:rule.index("\n}\n")]
    check("the C++ names the branches, the loads of pc and the stores and asks the rest whether ARM writes the pc",
          ("        case OP_BX: case OP_BLX_REG: case OP_BLX_IMM:\n            return true;\n" in rule,
           "        case OP_LDM:\n            return (in.imm & (1u << kRegPC)) != 0;\n"
           "        case OP_LDR:\n            return in.rd == kRegPC;\n" in rule,
           "            return in.rd == kRegPC && !(in.flags & IF_THUMB);\n" in rule), (True, True, True))
    asked = record_rs[record_rs.index("    pub const fn interworks(&self) -> bool {"):]
    asked = asked[:asked.index("\n    }\n")]
    named = re.findall(r"\bOp::(\w+)", asked)
    check("...and the Rust names every opcode once, with no arm for the rest",
          (len(named), len(set(named)), re.findall(r"^ *_ =>", asked, re.M),
           "let arm_write_to_pc = self.rd == REG_PC && !self.flags.thumb();" in asked,
           "            Op::Bx | Op::BlxReg | Op::BlxImm => true,\n" in asked,
           "            Op::Ldm => self.imm & (1 << REG_PC) != 0,\n"
           "            Op::Ldr => self.rd == REG_PC,\n" in asked),
          (len(IR.OP_NAMES), len(IR.OP_NAMES), [], True, True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    count = len(IR.OP_NAMES)
    cases = [(op, thumb, rd, imm) for op in (*range(count), count, 0xFFFF)
             for thumb in (False, True) for rd in (0, 15) for imm in (0, 1 << 15)]

    def said(case) -> bool:
        op, thumb, rd, imm = case
        return _interworks(IR.OP_NAMES[op] if op < count else None, thumb, rd, imm)

    do = [c for c in cases if said(c)]
    do_not = [c for c in cases if not said(c)]
    with tempfile.TemporaryDirectory() as tmp:
        images = [Path(tmp) / "do.i32", Path(tmp) / "do-not.i32"]
        images[0].write_bytes(_image_of_pairs(do))
        images[1].write_bytes(_image_of_pairs(do_not))
        r = subprocess.run([str(M32RUN), "--image-open", *map(str, images)], capture_output=True, text=True)
        lines = [re.sub(r", bits [0-9a-f]{16}$", "", line.split("\t")[1]) for line in r.stdout.splitlines()
                 if "\t" in line]
    check("eight records an opcode, of which a quarter are said to interwork: the two of a Thumb `ldr pc` with them",
          (len(cases), len(do), len(do_not),
           [c for c in do if c[0] == IR.OP["LDR"] and c[1]]),
          ((count + 2) * 8, 582, 1746, [(IR.OP["LDR"], True, 15, 0), (IR.OP["LDR"], True, 15, 1 << 15)]))
    check("no record that interworks is followed",
          (r.returncode, lines[:1]), (0, [f"opened: {2 * len(do)} records, 0 linear"]))
    check("...and every record that does not is",
          lines[1:], [f"opened: {2 * len(do_not)} records, {len(do_not)} linear"])


@tier("mac")
def check_the_lowering_reads_capstone_through_a_binding_held_three_ways() -> None:
    """The Rust lowering calls the capstone already linked, and every number it relies on is held.

    The lowering does not decode ARM: it reads what capstone 5.0.9 says of an
    encoding, and an image is byte for byte what it is because of that
    release's answers. So the Rust of it (rust/crates/ios32-lower) calls the
    same capstone the C++ does, through a binding written by hand, and reads
    cs_insn, cs_detail, cs_arm and cs_arm_op at offsets it wrote down. A wrong
    offset is no error anybody is told of, and a wrong option number was a
    crash inside cs_option in the survey's prototype, so the numbers are held
    three ways: the Rust asserts each against its own declarations, a C++
    header asserts each against capstone's, and **m32run --lower-format**
    prints the library's beside the header's beside capstone's and decodes a
    handful of encodings both ways. A decoder is not opened on a capstone that
    is not 5.0, and says so. The static library calls capstone and does not
    carry it: cs_* are undefined there, and the capstone m32run and the app
    link for the C++ is the one decoder of the process.
    """
    print("\nthe lowering reads capstone through a binding held three ways")
    binding = (ROOT / "rust/crates/ios32-lower/src/capstone.rs").read_text()
    header = (ROOT / "core/src/lower/capstone_abi.h").read_text()
    held = binding[binding.index("held! {\n"):]
    held = held[:held.index("\n}\n")]
    rust_rows = re.findall(r"^    (\w+) = (\d+), [^;]+;$", held, re.M)
    listed = header[header.index("#define IOS32_CAPSTONE_LAYOUT(X) \\\n"):]
    listed = listed[:listed.index("\n\n")]
    header_rows = re.findall(r"^    X\((\w+), (\d+), ([^\n]+?)\)(?: \\)?$", listed, re.M)
    check("the Rust's list and the header's are the same names and numbers in the same order",
          ([(n, v) for n, v, _e in header_rows] == rust_rows, len(rust_rows) > 100,
           len(held.splitlines()) - 1, len(listed.splitlines()) - 1),
          (True, True, len(rust_rows), len(rust_rows)))
    check("...each asserted by the Rust against the declaration that uses it",
          ("$(const _: () = assert!($here as i64 == $number, concat!(\"capstone: \", stringify!($name)));)+"
           in binding,
           "    sizeof_cs_insn = 248, size_of::<raw::Instruction>();\n" in held,
           "    cs_arm_op_subtracted = 40, offset_of!(raw::Op, subtracted);\n" in held,
           "    CS_OPT_SKIPDATA = 5, CS_OPT_SKIPDATA;\n" in held,
           "    ARM_REG_R0 = 66, Reg::R0.0;\n" in held), (True,) * 5)
    names = {n for n, _v, _e in header_rows}
    wanted = (["cs_insn_id", "cs_insn_address", "cs_insn_size", "cs_insn_mnemonic", "cs_insn_op_str",
               "cs_insn_detail", "cs_detail_arm", "cs_arm_cc", "cs_arm_update_flags", "cs_arm_writeback",
               "cs_arm_op_count", "cs_arm_operands", "cs_arm_op_shift_type", "cs_arm_op_shift_value",
               "cs_arm_op_type", "cs_arm_op_reg", "cs_arm_op_imm", "cs_arm_op_fp", "cs_arm_op_mem_base",
               "cs_arm_op_mem_index", "cs_arm_op_mem_scale", "cs_arm_op_mem_disp", "cs_arm_op_subtracted",
               "CS_ARCH_ARM", "CS_MODE_ARM", "CS_MODE_THUMB", "CS_OPT_DETAIL", "CS_OPT_SKIPDATA", "CS_OPT_ON"]
              + ["ARM_OP_" + k for k in ("REG", "IMM", "MEM", "FP", "CIMM", "PIMM", "SYSREG")]
              + ["ARM_SFT_" + k + r for k in ("ASR", "LSL", "LSR", "ROR", "RRX") for r in ("", "_REG")]
              + ["ARM_CC_" + k for k in ("INVALID", "HS", "LO", "HI", "LS", "AL")]
              + ["ARM_REG_" + k for k in ("INVALID", "APSR", "FPSCR", "LR", "PC", "SP", "D0", "D31", "Q0", "Q15",
                                          "R0", "R12", "S0", "S31")]
              + ["ARM_SYSREG_APSR_" + k for k in ("G", "NZCVQ", "NZCVQG")]
              + ["ARM_INS_" + k for k in ("ADD", "B", "BL", "BLX", "BX", "BXJ", "CBNZ", "CBZ", "IT", "LDM", "LDR",
                                          "LDRD", "MOV", "POP", "PUSH", "TBB", "TBH", "TRAP", "UDF", "VLDR")])
    check("every field, option, operand kind, shift, register run and instruction number the lowering reads is in it",
          [w for w in wanted if w not in names], [])
    # A structure field's entry asks the header for that field, and an
    # enumerator's is the enumerator itself.
    check("...and each entry asks capstone's headers for the thing it is named for",
          [n for n, _v, e in header_rows
           if not (e == n or (n.startswith("sizeof_") and e.startswith("sizeof("))
                   or (n.startswith("alignof_") and e.startswith("alignof("))
                   or any(e == f"offsetof({s}, {f})" and n == s + "_" + f.replace(".", "_")
                          for s, f in re.findall(r"^offsetof\((\w+), ([\w.]+)\)$", e))
                   or n == "operands_len")], [])
    abi = header
    ir_h = read_source("core/src/lower/ir.h")
    check("the C++ asserts every entry against capstone's headers, in a header the lowering includes",
          ("#define IOS32_CAPSTONE_HELD(name, number, expression) \\\n"
           "    static_assert(static_cast<long long>(expression) == (number), \\\n" in abi,
           "IOS32_CAPSTONE_LAYOUT(IOS32_CAPSTONE_HELD)\n" in abi,
           "static_assert(CS_VERSION_MAJOR == 5 && CS_VERSION_MINOR == 0 && CS_VERSION_EXTRA == 9," in abi,
           '#include "capstone_abi.h"\n' in ir_h, '#include "ir.h"\n' in read_source("core/src/lower/macho.cpp")),
          (True,) * 5)

    crate = ROOT / "rust/crates/ios32-lower"
    sources = sorted(crate.glob("src/**/*.rs"))
    lib = (crate / "src/lib.rs").read_text()
    check("the binding is the only file of the crate with unsafe in it, and the only one that may have",
          ([f.name for f in sources if re.search(r"\bunsafe\b", f.read_text())],
           "#![deny(unsafe_code)]\n" in lib, binding.count("#![allow(unsafe_code)]\n")),
          (["capstone.rs"], True, 1))
    check("...and the crate refuses a match on an opcode with an arm for the rest, and a panic",
          ("#![deny(clippy::wildcard_enum_match_arm)]\n" in lib,
           all(f"clippy::{lint}" in lib for lint in ("indexing_slicing", "arithmetic_side_effects", "unwrap_used",
                                                      "expect_used", "panic", "unreachable"))), (True, True))
    check("a record and its opcode are ios32-ir's, with no layout or list of its own here",
          ("ios32-ir.workspace = true\n" in (crate / "Cargo.toml").read_text(),
           "use ios32_ir::{Flags, Op, Record};\n" in (crate / "src/record.rs").read_text(),
           [f.name for f in sources if re.search(r"repr\(C, packed\)|enum Op\b|ir_opcodes\.def\"", f.read_text())]),
          (True, True, []))
    check("a decoder is opened only on a capstone that says 5.0, and what it reads is values, not pointers",
          ("        check_version(linked_version())?;\n" in binding,
           "    if (major, minor) == (CS_API_MAJOR, CS_API_MINOR) { Ok(()) } else "
           "{ Err(OpenError::Version { major, minor }) }\n" in binding,
           "pub enum OperandKind {\n" in binding, "pub struct Run<'d> {\n" in binding,
           # No pointer type in anything public: nothing hands a cs_insn back to C.
           re.findall(r"^\s*pub (?:const )?(?:unsafe )?fn (\w+)[^\n]*\*(?:const|mut)", binding, re.M)),
          (True, True, True, True, []))

    # The library calls capstone and does not contain it.
    build_rs = (crate / "build.rs").read_text()
    links = [(f.parent.parent.name, before + line)
             for f in sorted((ROOT / "rust/crates").glob("*/src/**/*.rs"))
             for before, line in re.findall(r"^(.*\n)(.*link\(name = \"capstone[^\n]*)$", f.read_text(), re.M)]
    # On Linux, where the workspace is built for its checks alone, the build script links the capstone of
    # pip's binding into what links the crate; what it says for an Apple system ends before that.
    apple = build_rs.split("    let lib = pip_capstone();\n", 1)[0]
    check("no crate names capstone as a library to link but for its own test binary, on Apple's systems",
          ("rustc-link-lib" in apple, "rustc-link-search=native=" in apple,
           "let linux = env::var(\"CARGO_CFG_TARGET_OS\").is_ok_and(|os| os == \"linux\");\n    if !linux {\n" in apple,
           [(crate_name, re.search(r"cfg(?:_attr)?\((?:all\()?test\b", text) is not None) for crate_name, text in links]),
          (False, True, True, [("ios32-core", True), ("ios32-lower", True)]))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    archive = ROOT / "build/rust/aarch64-apple-darwin/release/libios32_core.a"
    nm = subprocess.run(["nm", str(archive)], capture_output=True, text=True).stdout
    undefined = sorted(set(re.findall(r"^\s+U _(cs_\w+)$", nm, re.M)))
    check("the static library leaves cs_* undefined and defines none of them",
          ([s for s in ("cs_open", "cs_option", "cs_disasm", "cs_free", "cs_close", "cs_version")
            if s not in undefined],
           re.findall(r"^[0-9a-f]+ [A-TV-Za-tv-z] _(cs_\w+)$", nm, re.M)), ([], []))
    mk = (ROOT / "Makefile").read_text()
    m32run_nm = subprocess.run(["nm", str(M32RUN)], capture_output=True, text=True).stdout
    check("...and m32run resolves them against the capstone it links for the C++, the one built from the submodule",
          ("\n$(BUILD)/m32run: $(CORE_OBJ) $(HOST_OBJ) $(MAC_EXTRA) $(RUST_LIB) $(THIRD_PARTY_MACOS)\n" in mk,
           "\nTHIRD_PARTY_MACOS = $(THIRD_PARTY)/macos/libcapstone.a $(THIRD_PARTY)/macos/libffi.a\n" in mk,
           [s for s in ("cs_open", "cs_disasm", "cs_version") if not re.search(rf"(?m)^[0-9a-f]+ T _{s}$", m32run_nm)]),
          (True, True, []))
    # A Rust static library built with LTO is one object, so anything that links it for any
    # part takes the lowering's references with it.
    recipes = []
    for tool in ("glslc", "pvrtc_check"):
        rule = mk[mk.index("\n$(BUILD)/" + tool + ":"):]
        rule = rule[:rule.index("\n\n")]
        recipes.append(rule[rule.index("\n\t@mkdir"):])
    check("...and each tool that links the library for another part names capstone after it",
          ("RUST_CAPSTONE = $(THIRD_PARTY)/macos/libcapstone.a\n" in mk,
           [(r.count("$(RUST_LIB)"), r.count("$(RUST_LIB) $(RUST_CAPSTONE)")) for r in recipes]),
          (True, [(1, 1), (1, 1)]))

    r = subprocess.run([str(M32RUN), "--lower-format"], capture_output=True, text=True)
    rows = [line.split("\t") for line in r.stdout.splitlines()]
    layout = [row for row in rows if len(row) == 4 and row[1].startswith("rust ") and row[2].startswith("header ")]
    check("m32run --lower-format: the library's numbers are the header's and capstone's own, every one",
          (r.returncode, [(row[0], row[1].split()[1]) for row in layout] == rust_rows,
           [row[0] for row in layout
            if not row[1].split()[1] == row[2].split()[1] == row[3].split()[1]]),
          (0, True, []))
    said = {row[0]: row[1:] for row in rows if row[0].startswith(("capstone", "a capstone"))}
    refusal = "the capstone linked is {}, and the lowering reads the structures and the answers of 5.0"
    check("...the capstone linked is 5.0 to both sides and 5.0.9 by its headers, and opens",
          (said.get("capstone"), said.get("a capstone 5.0")),
          (["rust 5.0", "c++ 5.0", "headers 5.0.9"], ["opens"]))
    check("...and another release is refused in words",
          [said.get(f"a capstone {v}") for v in ("4.0", "5.1", "6.0")],
          [[refusal.format(v)] for v in ("4.0", "5.1", "6.0")])
    decodes = [row for row in rows if row[0] == "decode"]
    texts = " | ".join(row[2] for row in decodes)
    check("...and encodings chosen for their operands are read alike by the binding and by the C++",
          (len(decodes) >= 25, [row[1:3] for row in decodes if row[3] != "same"]), (True, []))
    check("...a shift each way, a subtracted index and post-index, coprocessor and system registers, a float, "
          "a lane, an IT block with and without its `it`, and an encoding with no name both ways",
          [w for w in ("add r0, r1, r2, lsl #3", "asrs r0, r1, r2", "ldrb r2, [r4, -r1]", "ldr r1, [r6], #-8",
                       "ldr r2, [r0], r1, lsl #3", "mrc p15, #0, r0, c13, c0, #3", "msr apsr_nzcvq, r0",
                       "vmov.f32 s0, #1.000000e+00", "vmov.32 d0[1], r4", "vld1.32 {d0[0]}, [r0]",
                       "3: ite eq; moveq r0, #1; movne r0, #0", "2: movs r0, #1; movs r0, #0", "tbb [pc, r0]",
                       "0: ", "2: .byte 0xff, 0xff, 0xff, 0xf7; nop") if w not in texts], [])
    probe = read_source("core/host/m32run/probe_lowerformat.cpp")
    check("the C++ half of a decode is cs_disasm's own structure read by capstone's names",
          ("        o.kind = uint32_t(op.type);\n        o.word = op.imm;\n" in probe,
           "    const size_t got = cs_disasm(h, bytes, n, addr, max, &instruction);\n" in probe), (True, True))


@tier("local")
def check_the_lowering_is_asked_through_one_probe() -> None:
    """m32run --lower-diff asks the one lowering there is, and holds what it answers to a record.

    The lowering moved to Rust with the C++ kept beside it, and an image had
    to come out the same bytes whichever made it -- down to the half-filled
    records the reference leaks out of a lowering that gave up part of the
    way, which a second implementation written tidily would "fix". While both
    stood the probe put the same bytes through each and compared every
    record. The C++ is deleted, what the two agreed on is on record
    (tests/frozen/lower.txt, check_the_lowering_answers_as_on_record), and
    the probe asks the Rust alone: **gen** takes machine code from the encoder
    --interpreter-diff gen draws from and **words** random words, each held to its
    record or written as one; **frozen-image** builds a binary's code map,
    records and pc map through the door the build itself uses; **bytes**
    prints what a run of bytes lowers to; **decode** holds the Rust binding's
    reading of capstone to cs_disasm's own over an image's code sections,
    which is two readings still and loses neither. `runs`, which showed no
    fault that gen and words do not, `image` and the timings compared or
    timed two lowerings and went with the second.
    tools/compat/lower_corpus_diff.py puts a corpus of archives to
    frozen-image.
    """
    print("\nthe lowering is asked through one probe")
    probe = read_source("core/host/m32run/probe_lowerdiff.cpp")
    check("the probe has one lowering: no second side and no timing, and the fault it is told of is the "
          "lowering's own to commit",
          ([w for w in ("| c++ ", "bench") if w in probe],
           "            lower::g_lower_mutate = opt.mutate;\n            ios32_lower_set_mutation(opt.mutate);\n" in probe,
           probe.count("g_lower_mutate = ")),
          ([], True, 1))
    usage = subprocess.run([str(M32RUN), "--lower-diff"], capture_output=True, text=True) if M32RUN.exists() else None
    if usage:
        modes = re.findall(r"(?:\] |--lower-diff )([a-z|-]+) <", usage.stderr) + re.findall(r"--lower-diff (mutations)",
                                                                                            usage.stderr)
        check("...and the modes it has are the ones that ask one lowering",
              (usage.returncode, modes), (2, ["gen|words", "frozen-image", "decode", "bytes", "mutations"]))
    encoder = read_source("core/host/m32run/guest_encoder.cpp")
    interpreter_probe = read_source("core/host/m32run/probe_interpreter_diff.cpp")
    check("gen draws from the encoder --interpreter-diff gen draws from, which is one file's",
          ("struct Encoder {\n" in encoder, "struct Encoder" in interpreter_probe + probe,
           "using guestasm::Encoder;\n" in interpreter_probe, "using guestasm::Encoder;\n" in probe,
           "    Encoder enc(rng);\n" in probe, "    Encoder enc(rng);\n" in interpreter_probe),
          (True, False, True, True, True, True))
    code_h = read_source("core/src/lower/code.h")
    macho_cpp = read_source("core/src/lower/macho.cpp")
    build_rs = read_source("rust/crates/ios32-core/src/build.rs")
    check("frozen-image asks for what the build itself makes, through a door that returns it and writes no file",
          ("bool lowerCodeOf(const uint8_t* macho, size_t n, lower::LoweredCode* out, std::string* err);\n" in code_h,
           macho_cpp.count("            ios32_lower_code(mo.rust(), nullptr, nullptr), ios32_lower_code_free);\n") == 1
           and "        out->code.assign(recs, recs + v.record_count);\n" in macho_cpp,
           "ios32_lower::code::lower_code(mo, p, mutation)" in build_rs,
           all(f"IOS32_STAT({f})" in probe for f in
               ("instructions", "verified", "code_bytes", "unverified", "undefined", "it_blocks", "mode_conflicts",
                "jump_tables", "unresolved_tables", "absent_tables", "literal_words")),
           all(f'{{"{m}", &a.{m}_bits}}' in probe for m in ("code", "thumb", "size4", "unverified"))),
          (True,) * 5)
    if not M32RUN.exists() or not PRIMARY_IMAGE.exists():
        print("  \033[33mskip\033[0m no m32run or no image")
        return

    def diff(*args: str) -> tuple[int, list[str]]:
        r = subprocess.run([str(M32RUN), "--lower-diff", *args], capture_output=True, text=True, timeout=600)
        return r.returncode, r.stdout.splitlines()

    def total(lines: list[str]) -> dict[str, int]:
        last = lines[-1] if lines else ""
        return {name: int(n) for n, name in
                re.findall(r"(\d+) (runs|records|opcodes|unsupported|differences|instructions|sessions)", last)}

    said = {}
    for mode in ("gen", "words"):
        r = subprocess.run([str(M32RUN), "--lower-diff", mode, "60000", "7"], capture_output=True, text=True)
        said[mode] = (r.returncode, r.stderr.strip())
    check("gen and words answer to a record or write one, and asked for neither say so",
          said, {mode: (2, f"lower-diff: after {mode}, its count and its seed: record, the path of a record or "
                           "list NAME") for mode in ("gen", "words")})
    from tools import frozen
    record = str(frozen.PARTS["lower"].path)
    rc, lines = diff("gen", "60000", "7", record)
    n = total([l for l in lines if l.startswith("lower-diff gen: ") and " runs, " in l])
    check("gen: machine code assembled here, of more than two hundred and seventy opcodes, as the record has it",
          (rc, n.get("opcodes", 0) > 270, n.get("records", 0) >= 60000), (0, True, True))
    seeds = [[l.split()[2:] for l in diff("gen", "2000", seed, "record")[1] if l.startswith("lower/gen/")][:1]
             for seed in ("7", "12")]
    check("...and another seed is other code", (seeds[0] != seeds[1], len(seeds[0]), len(seeds[1])), (True, 1, 1))
    rc, lines = diff("words", "60000", "7", record)
    n = total([l for l in lines if l.startswith("lower-diff words: ")])
    check("words: random ARM words and runs of Thumb halfwords, a good part of them no instruction, as the record "
          "has it", (rc, n.get("unsupported", 0) > 1000, n.get("opcodes", 0) > 150), (0, True, True))
    rc, lines = diff("--span", "32768", "decode", str(PRIMARY_IMAGE))
    n = total(lines)
    check("decode: the Rust binding and cs_disasm read every instruction of those sections alike, four ways",
          (rc, n.get("differences"), n.get("instructions", 0) > 20000,
           "in ARM and in Thumb, with and without the filler" in lines[-1]), (0, 0, True, True))
    caught = {}
    for kind in ("record", "count"):
        rc, lines = diff("--tamper", kind, "--span", "32768", "decode", str(PRIMARY_IMAGE))
        caught[kind] = (rc, total(lines).get("differences", 0) > 0)
    check("...and a reading spoiled or dropped on one side is a difference of it",
          caught, {k: (1, True) for k in ("record", "count")})
    # vld4.16 {d30, d0, d2, d4}, [r0]! -- a list that wraps past d31 -- and an add with carry.
    rc, lines = diff("bytes", "4de160f40000a0e0", "arm", "0x1000", "4")
    alone = subprocess.run([str(M32RUN), "--lower-bytes", "0000a0e0", "arm"], capture_output=True, text=True).stdout
    check("bytes: each instruction as capstone names it and the record it lowers to, which is --lower-bytes' record",
          (rc, [l.split()[:2] for l in lines if l.startswith("0x")],
           [l.split()[0] for l in lines if l.startswith("  ")],
           [re.search(r"rd=(\d+) rn=(\d+) rm=(\d+)", l).groups() for l in lines if l.startswith("  ADC")],
           re.search(r"^op \d+ rd (\d+) rn (\d+) rm (\d+) ", alone).groups(), lines[-1]),
          (0, [["0x1000", "vld4.16"], ["0x1004", "adc"]], ["NEON_TODO", "ADC"], [("0", "0", "0")], ("0", "0", "0"),
           "lower-diff bytes: 2 records"))
    with tempfile.TemporaryDirectory() as tmp:
        junk = Path(tmp) / "junk"
        junk.write_bytes(b"\xfe\xed\xfa\xce" + bytes(60))
        rc, lines = diff("frozen-image", str(junk), "record")
        check("a file the lowering does not build is one line, of the sentence it was refused with",
              (rc, [re.sub(r"[0-9a-f]{64}", "SHA", l.split()[0]) for l in lines if l.startswith("lower/")]),
              (0, ["lower/image/SHA/refused"]))
        rc, lines = diff("decode", str(junk), str(Path(tmp) / "absent"))
        check("...and decode says of it, and of a file that is not there, that it was not read",
              (rc, [l.split("\t")[1] for l in lines[:2]]), (2, ["unread", "unread"]))

    # The corpus driver.
    tool = ROOT / "tools/compat/lower_corpus_diff.py"
    src = tool.read_text()
    imported = re.findall(r"^(?:import|from) (\w+)", src, re.M)
    check("lower_corpus_diff.py imports the standard library alone, and takes what is not read from the private "
          "overlay",
          ([m for m in imported if m not in sys.stdlib_module_names],
           'DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()' in src,
           'with_name("denied.py")' in src,
           'DENIED_UNDER += denied_list().directories(args.denied_under)' in src,
           'dest = work / f"{len(files)}.bin"' in src,
           "    finally:\n        shutil.rmtree(work, ignore_errors=True)\n" in src),
          ([], True, True, True, True, True))
    check("...and asks the one lowering for a binary's build, a binary at a time",
          '[["--lower-diff", "frozen-image"]]' in src, True)
    game = PRIMARY.read_bytes() if PRIMARY.exists() else _self_bound_macho()

    def ipa(path: Path, identifier: str) -> None:
        info = plistlib.dumps({"CFBundleExecutable": "Game", "CFBundleIdentifier": identifier})
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("Payload/Game.app/Info.plist", info)
            z.writestr("Payload/Game.app/Game", game)
            z.writestr("Payload/Game.app/Frameworks/libhelp.dylib", _local_pointer_macho())
            z.writestr("Payload/Game.app/Frameworks/Kit.framework/Kit", b"\xfe\xed\xfa\xce no binary at all")
            z.writestr("Payload/Game.app/Frameworks/Kit.framework/Other", b"not the framework's executable")
            z.writestr("Payload/Game.app/libnot.dylib", b"a dylib that is not under Frameworks")
            z.writestr("../Game", b"a name that climbs out")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        ipa(tmp / "one.ipa", "com.example.game")
        ipa(tmp / "again.ipa", "com.example.game")
        ipa(tmp / "not-read.ipa", "com.example.not-read")
        (tmp / "junk.ipa").write_bytes(b"not a zip at all")
        (tmp / "overlay").mkdir()
        (tmp / "overlay/compat.toml").write_text(f'[denied]\nunder = ["{tmp}/invalid/"]\n'
                                                 'identifiers = ["com.example.not-read"]\n')
        work = tmp / "work"
        r = subprocess.run([sys.executable, "-I", str(tool), "--m32run", str(M32RUN), "--out",
                            str(tmp / "out.jsonl"), "--tmp", str(work),
                            str(tmp / "one.ipa"), str(tmp / "again.ipa"), str(tmp / "not-read.ipa"),
                            str(tmp / "junk.ipa"), str(tmp / "invalid/never-opened.ipa")],
                           capture_output=True, text=True, env={**os.environ, "IOS32_PRIVATE": str(tmp / "overlay")})
        import json  # noqa: PLC0415
        rows = [json.loads(line) for line in (tmp / "out.jsonl").read_text().splitlines()] \
            if (tmp / "out.jsonl").exists() else []
        totals = json.loads(r.stdout.splitlines()[-1]) if r.returncode == 0 and r.stdout.strip() else {}
        if r.returncode != 0:
            print(r.stdout[-2000:], r.stderr[-2000:])
        binaries = rows[0]["binaries"] if rows else []
        check("the corpus driver: an archive's executable and its dylib are built, and the framework that is no "
              "binary is refused",
              (r.returncode, [(b["kind"], b["member"], b["verdict"]) for b in binaries]),
              (0, [("executable", "Payload/Game.app/Game", "built"),
                   ("dylib", "Payload/Game.app/Frameworks/libhelp.dylib", "built"),
                   ("framework", "Payload/Game.app/Frameworks/Kit.framework/Kit", "refused")]))
        check("...a second archive of the same binaries has nothing new to read, the title that is not read is not "
              "unpacked, the directory of bad archives is not opened, and what is no archive is said to be none",
              ((rows[1]["binaries"], len(rows[1].get("repeated", []))), rows[2].get("skipped"),
               "unreadable" in rows[3], rows[4].get("skipped")) if len(rows) > 4 else None,
              (([], 3), "a title that is not read", True, "under a directory that is not read"))
        check("...and the total says so, with nothing it wrote left behind",
              ({k: totals.get(k) for k in ("archives", "skipped", "unreadable", "binaries", "built", "refused",
                                           "guarded", "errors")},
               sorted(p.name for p in work.iterdir()) if work.exists() else None),
              ({"archives": 2, "skipped": 2, "unreadable": 1, "binaries": 3, "built": 2, "refused": 1,
                "guarded": 0, "errors": 0}, []))
        # The same pass written down and held to, and held to a record that says something else.
        both = [tmp / "one.ipa", tmp / "again.ipa"]
        run = lambda *more: subprocess.run([sys.executable, "-I", str(tool), "--m32run", str(M32RUN), "--tmp",  # noqa: E731
                                            str(work), *map(str, both), *more], capture_output=True, text=True)
        made = run("--record", str(tmp / "record.txt"))
        lines = [l for l in (tmp / "record.txt").read_text().splitlines() if l and not l.startswith("#")] \
            if (tmp / "record.txt").exists() else []
        held = run("--hold", str(tmp / "record.txt"))
        (tmp / "other.txt").write_text("\n".join(l[:-1] + ("0" if l[-1] != "0" else "1") for l in lines) + "\n")
        spoiled = run("--hold", str(tmp / "other.txt"))
        check("--record writes a line an archive, by the archive's SHA-256, and --hold holds a pass to it",
              (made.returncode, len(lines), all(re.fullmatch(r"corpus/lower/[0-9a-f]{64} \d+ [0-9a-f]{16}", l)
                                                for l in lines),
               held.returncode, re.search(r"\d+ archives, 0 not as the record has them", held.stdout) is not None,
               spoiled.returncode,
               re.search(r"\d+ archives, [1-9]\d* not as the record has them", spoiled.stdout) is not None),
              (0, len({hashlib.sha256(p.read_bytes()).hexdigest() for p in both}), True, 0, True, 1, True))


@tier("mac")
def check_the_integer_lowering_is_rust_and_there_is_no_other() -> None:
    """lowerRun, lowerBytes and a build's records come from the Rust lowering, which is the only one.

    rust/crates/ios32-lower lowers the integer instructions: a mnemonic is
    read into the form its stem names -- the reference's tables of stems and
    opcodes as one table, an enum of forms and no number -- and each form's
    operands into a record. The floating point and NEON are lowered there
    too, and every instruction is a record of the Rust's. The C++ lowering it
    was written from is deleted: core/src/lower/ir.cpp is the two doors every
    caller already had, each a call of the Rust, a build's map, records and
    pc map are one call more, and no object of m32run's has a symbol of the
    C++'s. What said the two made the same records was m32run --lower-diff
    with both in it; what says the Rust still makes them is its record
    (check_the_lowering_answers_as_on_record), and what says the record would
    notice is --mutate: ten faults the Rust commits on purpose, each a mistake
    this lowering made once in another language or would make in this one,
    and each failing the hold of gen or of words there. The tidy one is among
    them. Where the reference resolves `mov r0, pc, lsl #2` to a constant it
    leaves the shift in the record, and a lowering that cleared it changes an
    image: only code nobody assembled shows it, which is what `words` is for.
    """
    print("\nthe integer lowering is Rust, and there is no other")
    interp = read_source("core/src/interpreter.cpp")
    check("code lowered where the guest arrives is the library's run, called directly",
          "    size_t n = ios32_lower_run(static_cast<const uint8_t*>(memory_.host(pc)), readable, pc, thumb,\n"
          in interp, True)
    build_rs = read_source("rust/crates/ios32-core/src/build.rs")
    check("...and a build's map, its records and its pc map are made by the Rust build, which reads capstone "
          "through the lowering and not directly",
          ("ios32_lower::code::lower_code(mo, p, mutation)" in build_rs, "cs_disasm" in build_rs), (True, False))
    lower_lib = (ROOT / "rust/crates/ios32-lower/src/lib.rs").read_text()
    check("every instruction is a record of the Rust's",
          "        each(&instruction, lower_instruction(&instruction, set, mutation));\n" in lower_lib, True)
    if M32RUN.exists():
        nm = subprocess.run(["nm", "-C", str(M32RUN)], capture_output=True, text=True).stdout
        check("m32run has the library's lowering",
              [s in nm for s in (" T _ios32_lower_run\n", " T _ios32_lower_code\n")], [True, True])

    # The stems: one list three times.
    from tools.m32 import ir as irmod  # noqa: PLC0415
    mnemonic = (ROOT / "rust/crates/ios32-lower/src/mnemonic.rs").read_text()
    table = mnemonic[mnemonic.index("    pub fn named(stem: &[u8]) -> Option<Form> {"):
                     mnemonic.index("            _ => return None,")]
    rust_stems = re.findall(r'b"(\w+)"', table)
    check("the Rust's table of stems is the reference's, each stem once",
          (sorted(rust_stems) == sorted(irmod._KNOWN_STEMS), len(rust_stems) == len(set(rust_stems)),
           len(rust_stems) > 150), (True, True, True))
    crate = ROOT / "rust/crates/ios32-lower/src"
    integer = (crate / "integer.rs").read_text()
    lib = (crate / "lib.rs").read_text()
    check("a mnemonic is read as bytes into a form, and a form is an opcode of ios32-ir and never a number",
          ([f for f in ("integer.rs", "mnemonic.rs") if re.search(r"from_utf8|&str\b|as_str\(", (crate / f).read_text()
                                                                    .split("#[cfg(test)]")[0])],
           "pub enum Form {\n" in mnemonic, "            b\"adc\" => with_carry(Op::Adc),\n" in mnemonic,
           re.findall(r"\bOP_\w+|: u16 = \d", integer + mnemonic),
           "            op: self.op as u16,\n" in integer, (integer + mnemonic + lib).count(" as u16")),
          ([], True, True, [], True, 1))
    owned = lib[lib.index("pub const fn lowered_here(op: Op) -> bool {"):]
    owned = owned[:owned.index("\n}\n")]
    opcodes_def = re.findall(r"^IR_OP\((\w+)\)", (ROOT / "core/include/ios32/ir_opcodes.def").read_text(), re.M)
    check("every opcode is named, each once, with no arm for the rest",
          (len(re.findall(r"\bOp::\w+", owned)), len(set(re.findall(r"\bOp::\w+", owned))),
           re.findall(r"^\s*_ =>", owned, re.M), "Op::Add" in owned,
           "#![deny(clippy::wildcard_enum_match_arm)]\n" in lib),
          (len(opcodes_def), len(opcodes_def), [], True, True))
    check("what the reference leaves in a record is left on purpose, in a function that says so",
          ("    fn keeps_the_pc_as_a_constant(&mut self, pc: u32, mutation: Mutation) {\n" in integer,
           "A lowering that cleared the shift here would be\n    /// the tidier one and would change an image."
           in integer,
           "fn loosely(op: &Operand) -> Option<CoreReg> {\n    Reg::from_number(op.word()).core()\n}\n" in integer),
          (True, True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return

    def diff(*args: str) -> tuple[int, list[str]]:
        r = subprocess.run([str(M32RUN), "--lower-diff", *args], capture_output=True, text=True, timeout=600)
        return r.returncode, r.stdout.splitlines()

    rc, names = diff("mutations")
    check("ten faults of the integer set have names", (rc, names[:10]),
          (0, ["adc-flags", "literal-align", "backward-adr", "index-sign", "rotated-imm", "it-cond",
               "unsupported-id", "leak", "ldm-mask", "thumb-flag"]))
    check("...which are the Rust's own, in its order",
          re.findall(r'\(Mutation::\w+, "([\w-]+)"\),', lib), names)
    # That each fails the hold of gen or of words -- the tidy one of words alone, which code
    # somebody assembled does not show -- is check_the_lowering_answers_as_on_record's table. What
    # the tidy one tidies is read here, off the first line of the record it spoils.
    from tools import frozen
    record = frozen.PARTS["lower"].path
    rc, lines = diff("--mutate", "leak", "words", "60000", "7", str(record))
    wrong = re.findall(r"(?m)^frozen (lower/words/7/\d+): NOT THE RECORD'S ANSWER", "\n".join(lines))
    rows = [[l for l in diff(*mutate, "words", "60000", "7", "list", wrong[0])[1]] if wrong else []
            for mutate in ((), ("--mutate", "leak"))]
    moved = [(a, b) for a, b in zip(*rows) if a != b]
    check("the tidy one is a line of words that is not the record's -- a shift left beside a constant is what it "
          "tidies away",
          (rc, len(wrong) > 0, len(rows[0]) == len(rows[1]) == 1024, len(moved) > 0,
           [bool(re.search(r" \| (MVN|MOV) .* shift=\d/\d+ ", a)) and " shift=255/0 " in b for a, b in moved[:1]]),
          (1, True, True, True, [True]))
    r = subprocess.run([str(M32RUN), "--lower-diff", "--mutate", "tidy", "gen", "10", "7", "record"],
                       capture_output=True, text=True)
    check("a fault that is none is refused", (r.returncode, "--mutate does not know tidy" in r.stderr), (2, True))

    # A form of each kind, and what the C++ lowering answered for it on the day it was deleted
    # (and the Rust beside it): a move, a pc with a shift, a load with a negative index, a backward
    # ADR, a literal load, a table branch, a scalar add, a hint.
    forms = {("0000a0e0", "arm"): "op 5 rd 0 rn 0 rm 0 rs 255 imm 0x0 shift 255/0 flags 0x10",
             ("0f01e0e1", "arm"): "op 3 rd 0 rn 255 rm 255 rs 255 imm 0x1008 shift 0/2 flags 0x40",
             ("081016e4", "arm"): "op 64 rd 1 rn 6 rm 255 rs 255 imm 0x8 shift 255/0 flags 0xa",
             ("aff23416", "thumb", "ab0e3e"): "op 2 rd 6 rn 255 rm 255 rs 255 imm 0xab0d0c shift 255/0 flags 0xc0",
             ("0148", "thumb", "2002"): "op 64 rd 0 rn 15 rm 255 rs 255 imm 0x2008 shift 255/0 flags 0xc4",
             ("dfe800f0", "thumb"): "op 90 rd 255 rn 15 rm 0 rs 255 imm 0x1004 shift 255/0 flags 0xc0",
             ("810a30ee", "arm"): "op 109 rd 0 rn 1 rm 2 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("03f020e3", "arm"): "op 0 rd 255 rn 255 rm 255 rs 255 imm 0x3f shift 255/0 flags 0x0"}
    check("m32run --lower-bytes answers what the C++ answered while there was one, for a form of each kind",
          {form: subprocess.run([str(M32RUN), "--lower-bytes", *form], capture_output=True, text=True).stdout.strip()
           for form in forms}, forms)
    # That an image built now is the staged image's bytes is check_build_image's.


@tier("mac")
def check_the_floating_point_is_lowered_in_rust_by_the_forms_its_stems_name() -> None:
    """The scalar floating point and NEON are lowered by rust/crates/ios32-lower, and by nothing else.

    A mnemonic beginning `v` or `f` names a stem, found as the reference
    finds it: a condition comes off only where what is left is a stem. Which
    stems there are is the scalar forms' table and NEON's together, and has
    to be the Python's `_V_STEMS` exactly, or a mnemonic would keep a
    condition the reference takes off. A stem names its
    forms in the order the reference tries them -- the scalar ones, then
    NEON's -- and the first form that admits the operands lowers them or
    refuses. What none takes is VFP_TODO or NEON_TODO, made from what the
    forms that refused it left in the record: the reference does not take
    back what it wrote before it gave up, and a structure load it refuses
    after writing the lanes and the write-back keeps both. What capstone says
    only in its text -- a lane, a broadcast's empty brackets -- is read once
    from the text into values, and no form searches bytes.
    """
    print("\nthe floating point is lowered in Rust by the forms its stems name")
    from tools.m32 import ir as irmod  # noqa: PLC0415
    crate = ROOT / "rust/crates/ios32-lower/src"
    vfp = (crate / "vfp.rs").read_text()
    neon = (crate / "neon.rs").read_text()
    float_rs = (crate / "float.rs").read_text()

    def table(source: str) -> list[str]:
        return re.findall(r'b"(\w+)"', source[source.index("    pub fn named(stem: &[u8]) -> &'static [Form] {"):
                                                source.index("            _ => &[],")])

    scalar, vector = table(vfp), table(neon)
    known = sorted(set(scalar) | set(vector))
    check("the stems of the floating point and NEON are the reference's, each named once a table",
          (known == sorted(irmod._V_STEMS),
           len(scalar) == len(set(scalar)), len(vector) == len(set(vector)), len(known) > 130),
          (True, True, True, True))
    check("...a stem names its forms in the reference's order, scalar first: `vcvt` two and three, `vmov` one and "
          "three",
          ('            b"vcvt" => &[Form::Convert { by_fpscr: false }, Form::ConvertFixed],\n' in vfp,
           '            b"vcvt" => &[Convert, ConvertHalf, ConvertFixed],\n' in neon,
           '            b"vmov" => &[Form::Move],\n' in vfp,
           '            b"vmov" => &[LaneToCore, CoreToLane, Move],\n' in neon,
           '            b"vqshl" => &[ShiftByRegister(Op::VnQshlReg), SaturatingShiftLeft { unsigned_out: false }],\n'
           in neon,
           "    let lowered = vfp::lower(scalar, &decoded)\n" in float_rs),
          (True,) * 6)
    check("...a condition comes off only where a stem is left, and nothing else does",
          "        Forms::named(head).or_else(|| Forms::named(without_condition(head)?))\n" in float_rs, True)
    lib = (crate / "lib.rs").read_text()
    owned = lib[lib.index("pub const fn lowered_here(op: Op) -> bool {"):]
    owned = owned[:owned.index("\n}\n")]
    check("every opcode is the Rust's now, NEON's and the records of what nothing takes among them",
          (owned.count("=> true,"), "=> false" in owned, all(f"Op::{op}\n" in owned for op in
                                                              ("Vadd", "VcvtFix", "VnAdd", "VnLdnDup", "VfpTodo",
                                                               "NeonTodo"))),
          (1, False, True))
    text = (crate / "text.rs").read_text()
    check("the operand text is read once into values, the first time a form asks, and no form reads its bytes",
          (float_rs.count("instruction.op_str()"),
           "        self.text.get_or_init(|| OperandText::read(self.op_str))\n" in float_rs,
           [name for name, src in (("vfp.rs", vfp), ("neon.rs", neon)) if "op_str" in src],
           "pub enum Operand<'t> {\n" in text, "pub struct OperandText<'t> {\n" in text,
           all(f"    pub fn {q}(&self)" in text or f"    pub const fn {q}(&self)" in text
               for q in ("last_lane", "first_double_lane", "list_subscripts"))),
          (1, True, [], True, True, True))
    leaving = sorted({m for src in (vfp, neon) for m in re.findall(
        r"\nfn (\w+)\((?:(?!\nfn ).)*?(?:Left::extra\(|Left \{ extra: Some)", src, re.S)})
    check("what a refusal leaves is said by name, in the six functions where the reference leaves anything",
          leaving, ["block", "by_lane", "elementwise", "structure", "transfer", "within_or_constant"])
    check("...and the record of what nothing takes is made from it, the vector's or the scalar's",
          ("        Err(left) => start.not_taken(decoded.is_vector(), instruction.id, left),\n" in float_rs,
           "        let op = if vector { Op::NeonTodo } else { Op::VfpTodo };\n" in float_rs),
          (True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    # A literal two bytes past a word, a block move and a deprecated one, the pair of cores to two
    # singles, a comparison with nought, FPSCR whole, a conversion by FPSCR's mode, one to fixed
    # point, a move of a double within the file; then NEON: by a lane, a lane to a core register and
    # a core register to one, a window in bytes, a narrowing shift's direction, a broadcast, a
    # stride, a post-index register, the table; and what nothing takes, of each kind. Each with
    # what the C++ lowering answered for it on the day it was deleted, and the Rust beside it.
    forms = {("9fed020b", "thumb", "2002"): "op 99 rd 0 rn 15 rm 255 rs 255 imm 0x200c shift 255/0 flags 0xc4",
             ("048b2ded", "arm"): "op 102 rd 255 rn 13 rm 255 rs 255 imm 0x8 shift 255/2 flags 0xa",
             ("030b90ec", "arm"): "op 101 rd 255 rn 0 rm 255 rs 255 imm 0x0 shift 255/1 flags 0x0",
             ("100a41ec", "arm"): "op 214 rd 0 rn 0 rm 1 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("c00bb5ee", "arm"): "op 126 rd 255 rn 0 rm 255 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("100af1ee", "arm"): "op 212 rd 0 rn 255 rm 255 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("410bbdee", "arm"): "op 125 rd 0 rn 255 rm 1 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("c80abeee", "arm"): "op 264 rd 0 rn 255 rm 0 rs 255 imm 0x10 shift 255/0 flags 0x0",
             ("410bb0ee", "arm"): "op 103 rd 0 rn 255 rm 1 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("e009e2f3", "arm"): "op 130 rd 16 rn 18 rm 0 rs 255 imm 0x1 shift 255/0 flags 0x0",
             ("700b10ee", "arm"): "op 165 rd 0 rn 255 rm 0 rs 255 imm 0x1 shift 255/0 flags 0x0",
             ("104b20ee", "arm"): "op 166 rd 0 rn 255 rm 4 rs 255 imm 0x1 shift 255/0 flags 0x0",
             ("ea24b6f2", "arm"): "op 158 rd 2 rn 22 rm 26 rs 255 imm 0x4 shift 255/0 flags 0x0",
             ("520898f3", "arm"): "op 181 rd 0 rn 255 rm 2 rs 255 imm 0x8 shift 255/2 flags 0x0",
             ("af4ce0f4", "arm"): "op 167 rd 255 rn 0 rm 255 rs 255 imm 0x14 shift 255/2 flags 0x0",
             ("8f0121f4", "arm"): "op 186 rd 255 rn 1 rm 255 rs 2 imm 0x0 shift 4/4 flags 0x0",
             ("050749f4", "arm"): "op 170 rd 255 rn 9 rm 5 rs 255 imm 0x10 shift 255/1 flags 0x2",
             ("4a0cb2f3", "arm"): "op 150 rd 0 rn 255 rm 10 rs 255 imm 0x0 shift 255/0 flags 0x0",
             ("818a80fe", "arm"): "op 171 rd 255 rn 255 rm 255 rs 255 imm 0x16f shift 255/0 flags 0x0",
             ("020e81f2", "arm"): "op 172 rd 255 rn 255 rm 255 rs 255 imm 0x17d shift 255/0 flags 0x0"}
    check("m32run --lower-bytes answers what the C++ answered while there was one, for a form of each kind",
          {form: subprocess.run([str(M32RUN), "--lower-bytes", *form], capture_output=True, text=True).stdout.strip()
           for form in forms}, forms)

    def bytes_of(hexed: str) -> list[str]:
        r = subprocess.run([str(M32RUN), "--lower-diff", "bytes", hexed, "arm", "0x1000", "4"], capture_output=True,
                           text=True)
        return [line.split() for line in r.stdout.splitlines() if line.startswith("  ")]

    def diff(*args: str) -> list[str]:
        return subprocess.run([str(M32RUN), "--lower-diff", *args], capture_output=True, text=True,
                              timeout=600).stdout.splitlines()

    from tools import frozen
    record = str(frozen.PARTS["lower"].path)
    gen = diff("gen", "60000", "7", record)
    never = next((line.split(" lowered to ")[1].split() for line in gen if " no unit was lowered to " in line), None)
    # And but the two the lowering takes only where the answers are the iPhone's (`ios32_ir::answers`),
    # which gen, held to a record of execute()'s, never asks for.
    check("gen: every record the floating point and NEON make is assembled but the two no encoding makes, and "
          "VCVTB's and VQRSHL's",
          sorted(n for n in never or ["?"] if n.startswith(("V", "NEON"))),
          ["VCVT_F16", "VFP_TODO", "VN_MOV", "VN_QRSHL_REG"])
    names = [line for line in diff("mutations")]
    check("eleven faults of the floating point and NEON have names", names[10:21],
          ["lane", "fldmx-word", "vcvt-fraction", "broadcast", "vext-bytes", "vmvn-constant", "stride", "vmrs-core",
           "post-index", "todo-leak", "todo-kind"])
    # That each fails the hold of gen or of words -- gen meets every one but the tidy record of what
    # nothing takes, which only code nobody assembled shows -- is
    # check_the_lowering_answers_as_on_record's table. What the tidy one tidies is read here.
    spoiled = diff("--mutate", "todo-leak", "words", "60000", "7", record)
    wrong = re.findall(r"(?m)^frozen (lower/words/7/\d+): NOT THE RECORD'S ANSWER", "\n".join(spoiled))
    rows = [diff(*mutate, "words", "60000", "7", "list", wrong[0]) if wrong else []
            for mutate in ((), ("--mutate", "todo-leak"))]
    moved = [(a, b) for a, b in zip(*rows) if a != b]

    def todo(row: str) -> list[tuple[str, str]]:
        return re.findall(r" \| NEON_TODO cond=. flags=(\w\w) .*? extra=(\d+) ", row + " ")

    check("...the tidy one makes the record of a refused structure list without what the list left",
          (len(wrong) > 0, len(moved) > 0, [todo(a) != todo(b) and len(todo(a)) == len(todo(b)) > 0
                                           for a, b in moved[:1]]), (True, True, [True]))

    # vld4.16 {d30, d0, d2, d4}, [r0]! -- a list that wraps past d31 -- and the same without the !.
    rows = bytes_of("4de160f44fe160f4")
    check("a structure list refused after the lanes and the write-back were written keeps both",
          [(r[0], r[2], r[-2], r[-1].split("=")[1][:8]) for r in rows],
          [("NEON_TODO", "flags=02", "extra=2", "ac000e02"), ("NEON_TODO", "flags=00", "extra=2", "ac000e00")])


def _code_map_fault_binaries() -> dict[str, bytes]:
    """A binary for each of the code map's faults the staged binary does not show, made with what
    the fault's rule is about and nothing else to say."""
    def s3e(code: bytes, at: int = 0x1900) -> bytes:
        blob = bytearray(_s3e_code_macho(mod_init=0x1900))
        sect = blob.index(b"s3e_code")
        struct.pack_into("<3I", blob, sect + 32, at, len(code), at - 0x1000)
        blob[0x900:0x940] = bytes(0x40)
        blob[at - 0x1000:at - 0x1000 + len(code)] = code
        return bytes(blob)

    switch8 = "e55ec001 e150000c 319e00d0 219e00dc e08ec080 e12fff1c"
    helper = b"".join(struct.pack("<I", int(w, 16)) for w in switch8.split()).hex()
    # Two functions LC_FUNCTION_STARTS lists, 0x1800 in ARM and 0x180c in Thumb, and an ARM `bl`
    # into the Thumb one's span.
    starts = bytearray(_arm_island_macho())
    ncmds, sizeofcmds = struct.unpack_from("<2I", starts, 16)
    struct.pack_into("<4I", starts, 28 + sizeofcmds, 0x26, 16, 0x1130, 4)
    struct.pack_into("<2I", starts, 16, ncmds + 1, sizeofcmds + 16)
    starts[0x1130:0x1134] = bytes([0x80, 0x10, 0x0D, 0x00])
    starts[0x800:0x81c] = bytes.fromhex("10402de9" "020000eb" "1080bde8"  # push; bl 0x1814; pop
                                        "7047" "00bf" "00bf00bf"          # bx lr; nop x3, in Thumb
                                        "1eff2fe1" "1eff2fe1")            # what the bl reaches; the entry
    # push {r4, lr}; ldr r0, [pc, #4] -> 0x1910; pop {r4, pc}; nop -- from 0x1901 -- and the pool at
    # 0x1910, over the nop's last byte; then its exit, `bx lr`, at 0x1914.
    odd = bytearray(0x30)
    odd[0x00:0x10] = bytes.fromhex("10402de9" "04009fe5" "1080bde8" "00f020e3")
    odd[0x0F:0x1B] = bytes.fromhex("78563412" "1eff2fe1" "e1a00000")
    return {
        # A pool word read as `ite gt` by the sweep, in front of a prologue.
        "prologue-in-it": _stripped_thumb_macho(0x54, 0x1850, {
            0x1800: "80b5" "0120" "80bd", 0x1806: "ccbf", 0x1808: "80b5" "0220" "80bd",
            0x1850: "1eff2fe1"}),
        # check_a_switch_helper_with_no_name's binary.
        "helper-by-name": _stripped_thumb_macho(0x60, 0x1858, {
            0x1800: "80b5" "0120", 0x1804: "00f01ce8", 0x1808: "01020400", 0x180c: "0a20" "80bd",
            0x1810: "1420" "80bd", 0x1840: helper, 0x1858: "1eff2fe1"}),
        # An ARM table of two entries behind `cmp r0, #2; bhi`, which admits three.
        "guard-over-span": s3e(bytes.fromhex(
            "10402de9" "020050e3" "0c00008a" "08108fe2" "0001a0e1" "002091e7" "01f082e0"
            "08000000" "0c000000" "1080bde8" "1080bde8" + "00000000" * 5 + "1080bde8")),
        # The word past an ARM pool, 0xf0000000, which is no instruction.
        "pool-exit-undecoded": s3e(bytes.fromhex(
            "10402de9" "04009fe5" "1080bde8" "00f020e3" "78563412" "000000f0" "1eff2fe1")),
        # s3e_code at an odd address: the pool's exit is walked on the even halfword of a slot of
        # the pc map, and the sweep reads the odd one.
        "sweep-wins-slot": s3e(bytes(odd), at=0x1901),
        "starts-ignored": bytes(starts),
        # check_code_that_runs_into_a_word_keeps_its_it's binary.
        "swept-load-believed": _it_code_runs_into(),
    }


@tier("local")
def check_the_lowering_answers_as_on_record() -> None:
    """tests/frozen/lower.txt: the lowering's records, and what it builds of a binary, held to a record.

    The record was written while there were two lowerings and both answered
    it; the Rust is the one there is now, and the record is what the C++ left
    of itself. After gen's or words' count and seed, `record` asks the
    lowering and writes a digest of its
    records every 1,024 runs, beside a digest of the runs' bytes;
    `frozen-image MACHO record` is the build's form of it, a line for each
    part of a binary's build: the code map's span, its four
    bitmaps, what the walk counted, the records, the pc map. A binary is
    named by the SHA-256 of its bytes: the ones the image checks make, which
    this tree always has, and the executable of every app staged on the day.

    Every fault --mutate knows is one the record notices, where the live
    comparison of two lowerings showed it: the lowering's twenty-one in gen
    or in words, by the same table -- the two tidy ones in words alone, the
    two no random word reaches in gen alone -- and the map's twelve in the
    build of the staged binary or of the binary made for each. `runs`, which
    showed no fault that gen and words do not, had no record and went with
    the second lowering; `decode`, which holds the Rust's reading of capstone
    to capstone's own, loses neither side and needs none.
    """
    print("\nthe lowering against its record")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return
    from tools import frozen
    part = frozen.PARTS["lower"]
    record = part.path
    gen, words, made_run, staged_run = part.runs
    base = dict(os.environ)

    def diff(*args: str) -> tuple[int, list[str]]:
        r = subprocess.run([str(M32RUN), "--lower-diff", *args], capture_output=True, text=True, timeout=600,
                           env=base)
        return r.returncode, r.stdout.splitlines()

    def held(run: frozen.Run, *before: str, source: Path | None = None) -> tuple[int, list[str]]:
        argv = run.argv(str(part.record(run)), source)
        argv[2:2] = before
        r = subprocess.run(argv, capture_output=True, text=True, timeout=600, env=base)
        return r.returncode, re.findall(r"(?m)^frozen (\S+): ([A-Z' ]+)", r.stdout)

    made = {p.name.split(".")[0]: p for p in frozen.made_code_binaries()}
    frozen_record_holds("lower", "the lowering")
    lines = frozen.body(part.text())
    named = dict(re.findall(r"(?m)^# input ([0-9a-f]{64}) is (\S+)$", record.read_text()))
    builds = {}
    for l in lines:
        if l.startswith("lower/image/"):
            builds.setdefault(l.split("/")[2], []).append(l.split()[0].rsplit("/", 1)[1])
    whole = ["span", "map-code", "map-thumb", "map-size4", "map-unverified", "counted", "records", "pcmap"]
    check("a binary's build is eight lines, or the one line of the sentence it was refused or guarded with",
          (sorted({tuple(v) for v in builds.values()}), sorted(named[d] for d, v in builds.items() if v == ["refused"]),
           [named[d] for d, v in builds.items() if v == ["guarded"]], sum(n.startswith("map-") for n in named.values())),
          (sorted([tuple(whole), ("refused",), ("guarded",)]), ["empty", "fat-all-cut", "fat64", "thin64"],
           ["own-container"], 7))
    check("gen and words are a line every 1,024 runs, each with a digest of the runs' bytes",
          ([sum(l.startswith(f"lower/{m}/7/") for l in lines) > 10 for m in ("gen", "words")],
           {len(l.split()) for l in lines if l.startswith(("lower/gen/", "lower/words/"))},
           [sum(int(l.split()[1]) for l in lines if l.startswith(f"lower/{m}/7/")) > 15000 for m in ("gen", "words")]),
          ([True, True], {4}, [True, True]))
    _rc, names = diff("mutations")
    caught = {name: (held(gen, "--mutate", name)[0], held(words, "--mutate", name)[0]) for name in names[:21]}
    both, gen_only, words_only = (1, 1), (1, 0), (0, 1)
    check("each of the lowering's twenty-one faults fails the hold of gen or of words, where the live modes show it",
          caught, {**{name: both for name in names[:21]}, "leak": words_only, "todo-leak": words_only,
                   "vcvt-fraction": gen_only, "vmrs-core": gen_only})
    check("...which is every fault `runs` shows, so that `runs` needs no record",
          [name for name, got in caught.items() if 1 not in got], [])
    staged = ("unverified-dropped", "table-length", "it-cover-lost", "literal-unmarked", "adr-unnoted")
    have_app = PRIMARY.exists() and any(l.startswith(f"lower/image/{frozen.sha256(PRIMARY)}/") for l in lines)
    if not have_app:
        print("  (skipped: the staged binary five of the map's faults show on is not in this tree)")
    seen = {}
    for fault in names[21:]:
        if fault in staged and not have_app:
            continue
        where, run = (PRIMARY, staged_run) if fault in staged else (made[f"map-{fault}"], made_run)
        rc, wrong = held(run, "--mutate", fault, source=where)
        seen[fault] = (rc, len(wrong) > 0, {w[1] for w in wrong} <= {"NOT THE RECORD'S ANSWER", "NOT THE RECORD'S COUNT"})
    check("each of the map's twelve fails the hold of a build: of the staged binary, or of the binary made for it, "
          "on what it built or on how much",
          seen, {fault: (1, True, True) for fault in names[21:] if fault not in staged or have_app})
    quiet = [held(run, "--mutate", "literal-unmarked")[0] for run in (gen, words)]
    check("...and a fault of the map's changes no run's records", quiet, [0, 0])
    one = made["map-helper-by-name"]
    spoiled = {what: sorted(w[0].rsplit("/", 1)[1] for w in held(made_run, "--tamper", what, source=one)[1])
               for what in ("record", "count", "map", "pcmap")}
    check("--tamper spoils one part of a build, and the hold fails on that part's line",
          spoiled, {"record": ["records"], "count": ["records"], "map": ["map-thumb"], "pcmap": ["pcmap"]})
    check("...and one run in forty of gen and of words, on the answers",
          [(rc, len(wrong) > 5, {w[1] for w in wrong}) for rc, wrong in
           (held(run, "--tamper", what) for run in (gen, words) for what in ("record", "count"))],
          [(1, True, {"NOT THE RECORD'S ANSWER"})] * 4)
    said = subprocess.run(gen.argv(str(record)), capture_output=True, text=True, env=base).stdout
    check("the hold's last lines say what was lowered and that it is the record's, and no word of which lowering",
          ("the one lowering is" in said,
           re.search(r"(?m)^frozen: \d+ lines of lower/gen/7/, all as \S+ holds$", said) is not None),
          (False, True))
    told = subprocess.run(gen.argv(str(record))[:2] + ["--mutate", "adc-flags"] + gen.argv(str(record))[2:],
                          capture_output=True, text=True, env=base).stdout
    check("...and a run that was told to commit a fault says so on its last line of its own",
          ("; told to commit a fault\n" in told, "; told to commit a fault\n" in said), (True, False))
    name = next(l.split()[0] for l in lines if l.startswith("lower/gen/7/"))
    r = subprocess.run(gen.argv("list")[:-1] + ["list", name], capture_output=True, text=True, env=base)
    rows = r.stdout.splitlines()
    check("`list` prints a line's runs, each with its bytes and its records",
          (r.returncode, len(rows), re.match(name + r" (arm|thumb) 0x[0-9a-f]+ [0-9a-f]+: \d+ records", rows[0]) is not None),
          (0, 1024, True))
    digest = frozen.sha256(one)
    r = subprocess.run(made_run.argv("list", one)[:-1] + ["list", f"lower/image/{digest}/records"],
                       capture_output=True, text=True, env=base)
    check("...and a binary's build",
          (r.returncode, re.fullmatch(rf"lower/image/{digest}/records: \d+ records over 0x[0-9a-f]+-0x[0-9a-f]+, "
                                      r"\d+ found by the walk and \d+ by the sweep, 1 tables, .* \(\d+, [0-9a-f]{16}\)",
                                      r.stdout.strip()) is not None), (0, True))
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is and what makes it",
          ("`tests/frozen/lower.txt`" in notes, "`m32run --lower-diff gen 60000 7 record" in notes,
           "`--lower-diff frozen-image FILE record" in notes), (True, True, True))


@tier("mac")
def check_each_fault_of_the_code_map_has_a_binary_on_record() -> None:
    """The code map's faults each have a name and a binary whose build is on record, and gen and words meet none.

    The code map moved to Rust (rust/crates/ios32-lower/src/map/) with the records made of it, and
    --mutate has twelve faults of the map's beside the lowering's: mistakes a walk of a binary's
    code has made in one language or could make in this one -- the sweep's record not marked as
    the sweep's, a swept record taking a walked one's halfword of the pc map, a table an entry long,
    the cover of an IT block forgotten, a literal not marked, a swept IT block over a prologue, what
    an `adr` names not noted, an ARM table's bounds check believed over its own length, gcc's
    switch helpers known by name alone, a listed function's set ignored, the word past a pool
    taken for code though it decodes to nothing, a swept load believed over the code that runs into
    the word it names. gen and words lower code with no map and
    meet none of them. A build meets each where a binary has what the rule is about: the staged
    binary has five, and each of the other seven is shown on a binary made here -- the swept record
    on the odd halfword of a slot a walked one holds, which a map only has where a code section
    starts on an odd address, among them. While the C++ map stood each fault was a difference of
    `--lower-diff image`; each is now a build that is not the record's, which
    check_the_lowering_answers_as_on_record holds fault by fault, and what is held here is that
    the faults, the binaries and the record's lines are the same twelve.
    """
    print("\neach fault of the code map has a binary on record")
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return

    def diff(*args: str) -> tuple[int, list[str]]:
        r = subprocess.run([str(M32RUN), "--lower-diff", *args], capture_output=True, text=True, timeout=600)
        return r.returncode, r.stdout.splitlines()

    _rc, names = diff("mutations")
    faults = names[21:]
    check("twelve faults of the code map have names, after the lowering's twenty-one",
          faults, ["unverified-dropped", "sweep-wins-slot", "table-length", "it-cover-lost", "literal-unmarked",
                   "prologue-in-it", "adr-unnoted", "guard-over-span", "helper-by-name", "starts-ignored",
                   "pool-exit-undecoded", "swept-load-believed"])
    lib = read_source("rust/crates/ios32-lower/src/lib.rs")
    of_map = lib[lib.index("    pub const fn of_the_map(self) -> bool {"):]
    of_map = of_map[:of_map.index("\n    }\n")]
    camel = ["".join(part.title() for part in name.split("-")) for name in faults]
    check("...and the crate says of every fault whether it is the map's, naming each",
          (sorted(re.findall(r"Mutation::(\w+)", of_map[:of_map.index("=> true,")])) == sorted(camel),
           len(re.findall(r"Mutation::\w+", of_map)), re.findall(r"^\s*_ =>", of_map, re.M)),
          (True, len(names) + 1, []))
    made = _code_map_fault_binaries()
    staged = ("unverified-dropped", "table-length", "it-cover-lost", "literal-unmarked", "adr-unnoted")
    check("seven of them have a binary made for them, and the staged binary shows the other five",
          (sorted(made), sorted(set(faults) - set(made))), (sorted(set(faults) - set(staged)), sorted(staged)))
    from tools import frozen
    record = frozen.PARTS["lower"].path
    text = record.read_text()
    named = {name: digest for digest, name in re.findall(r"(?m)^# input ([0-9a-f]{64}) is (\S+)$", text)}
    whole = ["span", "map-code", "map-thumb", "map-size4", "map-unverified", "counted", "records", "pcmap"]
    check("each made binary is the one the record has a whole build of, by the SHA-256 of its bytes",
          {fault: (named.get(f"map-{fault}") == hashlib.sha256(blob).hexdigest(),
                   re.findall(rf"(?m)^lower/image/{hashlib.sha256(blob).hexdigest()}/(\S+) ", text))
           for fault, blob in made.items()}, {fault: (True, whole) for fault in made})
    quiet = {}
    for mode in ("gen", "words"):
        r = subprocess.run([str(M32RUN), "--lower-diff", "--mutate", "literal-unmarked", mode, "60000", "7",
                            str(record)], capture_output=True, text=True, timeout=600)
        quiet[mode] = (r.returncode, "; told to commit a fault\n" in r.stdout,
                       re.findall(r"(?m)^frozen \S+: [A-Z]", r.stdout))
    check("gen and words lower code with no map, and meet none of its faults",
          quiet, {mode: (0, True, []) for mode in quiet})


@tier("mac")
def check_the_corpus_driver_reads_what_an_app_ships() -> None:
    """tools/compat/macho_corpus_diff.py puts an archive's binaries, and nothing else, to --macho-frozen.

    Of an .ipa it reads the app's executable, by the name its Info.plist
    gives, each Frameworks/*.dylib and each framework's executable; writes
    them under a directory of their own by number, not by the name the
    archive gives them; has m32run read them; and deletes the directory
    before the next archive. With `--record` it writes a line an archive of
    what was read, and with `--hold` holds a pass to those lines. An archive under the directory of bad
    ones, or of the one title that is not read, is not opened or not
    unpacked. It imports the standard library alone and is meant to run with
    -I.
    """
    print("\nthe corpus driver reads what an app ships")
    tool = ROOT / "tools/compat/macho_corpus_diff.py"
    src = tool.read_text()
    import ast  # noqa: PLC0415
    imported = sorted({(n.module if isinstance(n, ast.ImportFrom) else a.name).split(".")[0]
                       for n in ast.walk(ast.parse(src)) if isinstance(n, (ast.Import, ast.ImportFrom))
                       for a in n.names})
    check("it imports the standard library alone",
          [m for m in imported if m not in sys.stdlib_module_names], [])
    check("the directories and the titles that are not read are the private overlay's, and --denied-under's",
          ('DENIED_UNDER, DENIED_KEYS, DENIED_IDENTIFIERS = denied_list().table()' in src,
           'with_name("denied.py")' in src,
           'DENIED_UNDER += denied_list().directories(args.denied_under)' in src),
          (True, True, True))
    check("a binary is written by a number and its directory removed whatever happens",
          ('dest = work / f"{len(files)}.bin"' in src,
           "    finally:\n        shutil.rmtree(work, ignore_errors=True)\n" in src), (True, True))
    if not M32RUN.exists():
        print("  \033[33mskip\033[0m no m32run")
        return

    def ipa(path: Path, identifier: str) -> None:
        info = plistlib.dumps({"CFBundleExecutable": "Game", "CFBundleIdentifier": identifier})
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("Payload/Game.app/Info.plist", info)
            z.writestr("Payload/Game.app/Game", _self_bound_macho())
            z.writestr("Payload/Game.app/Frameworks/libhelp.dylib", _local_pointer_macho())
            z.writestr("Payload/Game.app/Frameworks/Kit.framework/Kit", _prebound_macho(True))
            z.writestr("Payload/Game.app/Frameworks/Kit.framework/Info.plist", info)
            z.writestr("Payload/Game.app/Frameworks/Kit.framework/Other", b"not the framework's executable")
            z.writestr("Payload/Game.app/libnot.dylib", b"a dylib that is not under Frameworks")
            z.writestr("Payload/Game.app/Default.png", b"\x89PNG")
            z.writestr("../Game", b"a name that climbs out")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        ipa(tmp / "one.ipa", "com.example.game")
        ipa(tmp / "again.ipa", "com.example.game")
        ipa(tmp / "not-read.ipa", "com.example.not-read")
        (tmp / "junk.ipa").write_bytes(b"not a zip at all")
        (tmp / "overlay").mkdir()
        (tmp / "overlay/compat.toml").write_text(f'[denied]\nunder = ["{tmp}/invalid/"]\n'
                                                 'identifiers = ["com.example.not-read"]\n')
        work = tmp / "work"
        r = subprocess.run([sys.executable, "-I", str(tool), "--m32run", str(M32RUN), "--out",
                            str(tmp / "out.jsonl"), "--tmp", str(work), str(tmp / "one.ipa"),
                            str(tmp / "again.ipa"), str(tmp / "not-read.ipa"), str(tmp / "junk.ipa"),
                            str(tmp / "invalid/never-opened.ipa")],
                           capture_output=True, text=True, env={**os.environ, "IOS32_PRIVATE": str(tmp / "overlay")})
        import json  # noqa: PLC0415
        rows = [json.loads(line) for line in (tmp / "out.jsonl").read_text().splitlines()] \
            if (tmp / "out.jsonl").exists() else []
        total = json.loads(r.stdout.splitlines()[-1]) if r.returncode == 0 and r.stdout.strip() else {}
        if r.returncode != 0:
            print(r.stdout[-2000:], r.stderr[-2000:])
        check("three binaries of the first archive are read",
              (r.returncode, [(b["kind"], b["member"], b["verdict"]) for b in rows[0]["binaries"]] if rows else None),
              (0, [("executable", "Payload/Game.app/Game", "read"),
                   ("dylib", "Payload/Game.app/Frameworks/libhelp.dylib", "read"),
                   ("framework", "Payload/Game.app/Frameworks/Kit.framework/Kit", "read")]))
        check("...a second archive of the same binaries has nothing new to read",
              (rows[1]["binaries"], len(rows[1].get("repeated", []))) if len(rows) > 1 else None, ([], 3))
        check("...the title that is not read is not unpacked, the directory of bad archives not opened",
              ([row.get("skipped") for row in rows[2:3]], [row.get("skipped") for row in rows[4:5]]),
              (["a title that is not read"], ["under a directory that is not read"]))
        check("...and what is no archive is said to be none",
              "unreadable" in rows[3] if len(rows) > 3 else None, True)
        check("the total says so",
              {k: total.get(k) for k in ("archives", "skipped", "unreadable", "binaries", "read", "refused", "errors")},
              {"archives": 2, "skipped": 2, "unreadable": 1, "binaries": 3, "read": 3, "refused": 0, "errors": 0})
        # The same pass written down and held to, and held to a record of another binary.
        both = [tmp / "one.ipa", tmp / "again.ipa"]
        run = lambda *more: subprocess.run([sys.executable, "-I", str(tool), "--m32run", str(M32RUN), "--tmp",  # noqa: E731
                                            str(work), *map(str, both), *more], capture_output=True, text=True)
        made = run("--record", str(tmp / "record.txt"))
        lines = [l for l in (tmp / "record.txt").read_text().splitlines() if l and not l.startswith("#")] \
            if (tmp / "record.txt").exists() else []
        held = run("--hold", str(tmp / "record.txt"))
        (tmp / "other.txt").write_text("\n".join(l[:-1] + ("0" if l[-1] != "0" else "1") for l in lines) + "\n")
        spoiled = run("--hold", str(tmp / "other.txt"))
        check("--record writes a line an archive, by the archive's SHA-256, and --hold holds a pass to it",
              (made.returncode, len(lines), all(re.fullmatch(r"corpus/macho/[0-9a-f]{64} \d+ [0-9a-f]{16}", l)
                                                for l in lines),
               held.returncode, re.search(r"\d+ archives, 0 not as the record has them", held.stdout) is not None,
               spoiled.returncode,
               re.search(r"\d+ archives, [1-9]\d* not as the record has them", spoiled.stdout) is not None),
              (0, len({hashlib.sha256(p.read_bytes()).hexdigest() for p in both}), True, 0, True, 1, True))
        check("nothing it wrote is left behind", sorted(p.name for p in work.iterdir()) if work.exists() else None, [])

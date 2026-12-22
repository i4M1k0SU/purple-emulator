"""Where the apps of a survey are, and what each one calls itself.

A corpus is whatever a person put together: bundles under apps/, a folder of
.ipa files, an unzipped Payload/ or two. All of them come out of here as one
list of `App`, each with a key that names it in every file the survey writes.

The key is the bundle's place in the corpus rather than its identifier,
because identifiers repeat: apps/ can hold several versions of one app, and
a survey that keyed by identifier would keep one of them and silently lose the
others. The launcher still finds an app by identifier, so the crawler never
stages two that share one at once -- see crawl.batches.

An .ipa is read where it is and never unpacked whole. The first real corpus
is 13 GB of archives on a USB drive and this Mac has a few gigabytes free, so
nothing of an archive is copied here except what a question needs, for as long
as it needs it: `materialized` writes out the Info.plist, the executable and
the libraries beside it -- the part every static question reads -- into a
scratch directory that is gone again when the question is answered. The
crawl, which needs the whole bundle, writes it straight into the simulator's
container (see crawl.stage) rather than unpacking it here first.
"""

from __future__ import annotations

import contextlib
import os
import plistlib
import re
import shutil
import stat
import struct
import tempfile
import unicodedata
import zipfile
import zlib
from dataclasses import asdict, dataclass
from pathlib import Path, PurePosixPath


@dataclass
class App:
    key: str            # unique within the survey; used for every file name
    path: str           # the .app directory on disk, or "" for one inside an archive
    source: str         # what the corpus held: the .app, or the .ipa it came from
    identifier: str     # CFBundleIdentifier
    name: str           # what the launcher will show
    version: str
    executable: str     # CFBundleExecutable, relative to the bundle
    archive: str = ""   # the .ipa holding it, when it is in one
    inner: str = ""     # the bundle's directory inside that archive, "Payload/X.app/"

    def dirname(self) -> str:
        """The bundle's own name, `X.app`, wherever it is."""
        return PurePosixPath(self.inner).name if self.archive else Path(self.path).name

    def bundle(self) -> Path:
        if self.archive:
            raise ValueError(f"{self.key} is inside {self.archive}; use materialized()")
        return Path(self.path)

    def binary(self) -> Path:
        return self.bundle() / self.executable

    def as_dict(self) -> dict:
        return asdict(self)


def _slug(text: str) -> str:
    s = re.sub(r"[^A-Za-z0-9]+", "-", text).strip("-").lower()
    return s or "app"


def _info(data: bytes) -> dict | None:
    try:
        info = plistlib.loads(data)
    except Exception:
        return None
    return info if isinstance(info, dict) else None


def _app(key: str, info: dict, fallback: str, **where) -> App:
    exe = info.get("CFBundleExecutable") or fallback
    return App(key=key, identifier=str(info.get("CFBundleIdentifier") or ""),
               name=str(info.get("CFBundleDisplayName") or info.get("CFBundleName")
                        or fallback),
               version=str(info.get("CFBundleShortVersionString")
                           or info.get("CFBundleVersion") or ""),
               executable=str(exe), **where)


# The members of a bundle that the static questions read: its Info.plist, its
# executable, and the libraries the loader binds beside it (_wanted). They are
# also the ones the app cannot start without, so a damaged one still stops
# extract where any other is written as far as it decodes.
def same_name(a: str, b: str) -> bool:
    """Two names of one file: an archive may hold the executable's name decomposed
    (NFD, as the Mac that packed it wrote it) while Info.plist names it composed
    (NFC). The launcher installs onto a file system that finds either, so both
    are the executable; comparing the bytes left the app out of the corpus.
    """
    return a == b or unicodedata.normalize("NFC", a) == unicodedata.normalize("NFC", b)


def _wanted(rel: str, executable: str) -> bool:
    if rel == "Info.plist" or same_name(rel, executable):
        return True
    return bool(re.fullmatch(r"Frameworks/[^/]+\.dylib", rel)
                or re.fullmatch(r"Frameworks/([^/]+)\.framework/\1", rel))


def member_name(m: zipfile.ZipInfo) -> str:
    """A member's name as the launcher's own installer writes it: its bytes, read as UTF-8.

    zipfile reads a name whose UTF-8 flag is clear as code page 437, as the
    format's first specification has it. The launcher's reader
    (rust/crates/ios32-unzip) takes the bytes as they are, and the archives of this era held UTF-8 there
    without setting the flag. A resource named in half-width katakana, read
    as code page 437, was written out by the crawl under another name, so
    -pathForResource: found nothing, a guest could pass the nil on to
    +fileURLWithPath:, and its launch ended there: in the crawl and nowhere
    else. A name that is not UTF-8 either keeps zipfile's reading.
    """
    if m.flag_bits & 0x800:
        return m.filename
    try:
        return m.filename.encode("cp437").decode("utf-8")
    except (UnicodeEncodeError, UnicodeDecodeError):
        return m.filename


def members(app: App) -> list[zipfile.ZipInfo]:
    """Every member of the archived bundle, by its path inside the bundle."""
    with zipfile.ZipFile(app.archive) as z:
        return [m for m in z.infolist()
                if member_name(m).startswith(app.inner) and not m.is_dir()]


def _safe(rel: str) -> bool:
    p = PurePosixPath(rel)
    return not p.is_absolute() and ".." not in p.parts


# A link's target is a path, never long, and a bundle has a handful of them:
# the installer's bounds (MAX_LINK_TARGET, MAX_LINKS in
# rust/crates/ios32-unzip/src/lib.rs).
_MAX_LINK_TARGET = 1024
_MAX_LINKS = 1024


def _link_target_inside(rel: str, target: str) -> str:
    """The bundle-relative path a link at `rel` names, or "" where it leaves.

    Read from the link's own directory a component at a time, following
    nothing: "" for an absolute target, one that climbs out of the bundle,
    and the bundle itself. link_target_inside in
    rust/crates/ios32-unzip/src/links.rs.
    """
    if not target or target.startswith("/") or "\0" in target:
        return ""
    parts = rel.split("/")[:-1]
    for part in target.split("/"):
        if part == "..":
            if not parts:
                return ""
            parts.pop()
        elif part and part != ".":
            parts.append(part)
    return "/".join(parts)


def _within(path: str, directory: str) -> bool:
    return path == directory or path.startswith(directory + "/")


def _make_links(dest: Path, links: list[tuple[str, str]]) -> None:
    """Make the bundle's links that stay inside it, by the installer's rule.

    make_links in rust/crates/ios32-unzip/src/links.rs, step for step, so that a crawl stages the
    bundle the launcher's own installer would have written: a relative target
    that, read without following anything, names something in the bundle
    other than the link's own directory or one above it; no earlier link on
    the way to the link; and, once made, something that exists, inside the
    bundle, that the link is not itself in. Anything else is left out, as
    every link used to be. A link to a link not made yet waits for the next
    round, and a round that makes nothing is the last.
    """
    if not links:
        return
    root = os.path.realpath(dest)
    made = True
    while made and links:
        made = False
        later = []
        for rel, target in links:
            named = _link_target_inside(rel, target)
            if not named or _within(rel, named):
                continue
            path = dest / rel
            try:
                path.parent.mkdir(parents=True, exist_ok=True)
            except OSError:
                continue
            walked, plain = dest, True
            for part in rel.split("/")[:-1]:
                walked = walked / part
                plain = plain and stat.S_ISDIR(os.lstat(walked).st_mode)
            if not plain:
                continue
            try:
                os.symlink(target, path)
            except OSError:
                continue
            try:
                real = os.path.realpath(path, strict=True)
                holder = os.path.realpath(path.parent, strict=True)
            except OSError:
                # Nothing there yet. Another link may be what it names.
                path.unlink()
                later.append((rel, target))
                continue
            if real == root or not _within(real, root) or _within(holder, real):
                path.unlink()
                continue
            made = True
        links = later


def _as_far_as_it_decodes(archive: str, m: zipfile.ZipInfo, out) -> None:
    """Write what a damaged member decodes to: all of it when only its CRC-32
    disagrees, and what came before the fault when its deflate stream breaks.

    Read again from the member's own bytes rather than through zipfile, which
    checks the CRC once the last bytes are in and raises instead of handing
    them over; and zlib drops what it decoded in the call that met the fault,
    so the piece holding the fault is fed again a byte at a time.
    """
    with open(archive, "rb") as f:
        f.seek(m.header_offset)
        local = f.read(30)
        if local[:4] != b"PK\x03\x04":
            raise zipfile.BadZipFile(f"no local header for {m.filename}")
        name_len, extra_len = struct.unpack("<HH", local[26:30])
        f.seek(m.header_offset + 30 + name_len + extra_len)
        left = m.compress_size
        inflate = zlib.decompressobj(-zlib.MAX_WBITS)
        while left > 0 and not inflate.eof:
            piece = f.read(min(left, 1 << 16))
            if not piece:
                break
            left -= len(piece)
            if m.compress_type == zipfile.ZIP_STORED:
                out.write(piece)
                continue
            before = inflate.copy()
            try:
                out.write(inflate.decompress(piece))
            except zlib.error:
                inflate = before
                for i in range(len(piece)):
                    try:
                        out.write(inflate.decompress(piece[i:i + 1]))
                    except zlib.error:
                        return
                return
        if m.compress_type != zipfile.ZIP_STORED:
            out.write(inflate.flush())


def open_member(archive: str, m: zipfile.ZipInfo):
    """A member's data as a stream, found and checked by the central directory alone.

    The central directory says what an archive holds: a member's name, its
    sizes, its CRC-32 and where its local header is. The local header repeats
    the name, and in archives of this era the copy may disagree -- a name
    written there in another encoding, or an empty member and a directory
    whose entries all point at the first file's header. unzip goes on with the
    central name and the launcher's installer (data_start in
    rust/crates/ios32-unzip/src/zip.rs) reads the
    local header for nothing but its two lengths; ZipFile.open compares the
    two names and refuses the archive. So the local header is read here for
    its signature and its lengths only. The data is still checked against the
    central CRC-32 as it is read, and a header that is not one still raises.
    """
    if m.flag_bits & 0x1:
        raise zipfile.BadZipFile(f"{m.filename} is encrypted")
    f = open(archive, "rb")
    try:
        f.seek(m.header_offset)
        local = f.read(30)
        if len(local) != 30 or local[:4] != b"PK\x03\x04":
            raise zipfile.BadZipFile(f"no local header for {m.filename}")
        name_len, extra_len = struct.unpack("<HH", local[26:30])
        f.seek(m.header_offset + 30 + name_len + extra_len)
        return zipfile.ZipExtFile(f, "r", m, None, True)
    except BaseException:
        f.close()
        raise


def read_member(archive: str, m: zipfile.ZipInfo) -> bytes:
    """All of a member's data. See open_member."""
    with open_member(archive, m) as src:
        return src.read()


def extract(app: App, dest: Path, everything: bool,
            damaged: list[str] | None = None) -> Path:
    """Write the archived bundle, or just its binaries, to `dest` (the .app itself).

    A member that names `../` or an absolute path is refused, the way the
    launcher's own installer refuses it, and a link is written only where it
    stays inside the bundle, after everything else, as the installer writes
    it (see _make_links). The binaries-only form writes none.

    A damaged member -- a CRC-32 that disagrees, a deflate stream that fails
    part way -- is written as far as it decodes and named, again the way the
    installer does it (see ios32_unzip_extract in core/include/ios32/rust/unzip.h): a
    game may survive a sound that stops early, and the crawl is how to find out.
    One the app cannot start without (see _wanted) still raises, and so does
    an archive whose own structure is broken. The names are printed in one
    line and added to `damaged` when it is given.
    """
    dest.mkdir(parents=True, exist_ok=True)
    hurt: list[str] = []
    links: list[tuple[str, str]] = []
    # The paths written so far, folded, each with the spelling it was written
    # under, and the members left out for one of them; see below.
    written: dict[str, str] = {}
    shadowed: list[str] = []
    with zipfile.ZipFile(app.archive) as z:
        for m in z.infolist():
            name = member_name(m)
            if not name.startswith(app.inner) or m.is_dir():
                continue
            rel = name[len(app.inner):]
            if not rel or not _safe(rel):
                continue
            if (m.external_attr >> 16) & 0o170000 == 0o120000:
                # Put aside with the path it names; one whose target cannot
                # be read, or is not a path's length, is dropped.
                if (everything and m.create_system == 3 and len(links) < _MAX_LINKS
                        and 0 < m.file_size <= _MAX_LINK_TARGET):
                    try:
                        links.append((rel, os.fsdecode(read_member(app.archive, m))))
                    except (zipfile.BadZipFile, zlib.error, OSError, NotImplementedError):
                        pass
                continue
            if not everything and not _wanted(rel, app.executable):
                continue
            target = dest / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            # Two members whose paths differ only in case are two files on a
            # device and one on a volume that ignores case, where the later
            # replaced the earlier: an archive with `GAME`, the executable,
            # and then `Game`, sixteen bytes of somebody's signature, came out
            # as a sixteen-byte executable. Where this volume already holds
            # the other spelling the first is kept -- unless this one is
            # spelt exactly as CFBundleExecutable, which is the file the
            # loader asks for. As extractAppFromIpa does it.
            key = unicodedata.normalize("NFC", rel).casefold()
            first = written.setdefault(key, rel)
            if first != rel and os.path.lexists(target):
                if unicodedata.normalize("NFC", rel) != unicodedata.normalize(
                        "NFC", app.executable):
                    shadowed.append(rel)
                    continue
                shadowed.append(first)
                written[key] = rel
                # Taken away first, so that the file is listed under the
                # name it is now written by.
                with contextlib.suppress(OSError):
                    os.unlink(target)
            # Opening checks the member's header, so a broken archive still
            # raises from here; only reading its data can find it damaged.
            with open_member(app.archive, m) as src, open(target, "wb") as out:
                try:
                    shutil.copyfileobj(src, out, 1 << 20)
                except (zipfile.BadZipFile, zlib.error):
                    if _wanted(rel, app.executable) or m.compress_type not in (
                            zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                        raise
                    out.seek(0)
                    out.truncate()
                    _as_far_as_it_decodes(app.archive, m, out)
                    hurt.append(rel)
    _make_links(dest, links)
    if shadowed:
        shown = ", ".join(shadowed[:3]) + (", ..." if len(shadowed) > 3 else "")
        print(f"corpus: {app.archive}: {app.dirname()}: {len(shadowed)} member(s) not kept, "
              f"another member having the path in different case: {shown}")
    if hurt:
        shown = ", ".join(hurt[:3]) + (", ..." if len(hurt) > 3 else "")
        some = (f"{len(hurt)} damaged members written as far as they decode"
                if len(hurt) > 1 else "1 damaged member written as far as it decodes")
        print(f"corpus: {app.archive}: {app.dirname()}: {some}: {shown}")
        if damaged is not None:
            damaged.extend(hurt)
    return dest


@contextlib.contextmanager
def materialized(app: App, scratch: Path | None = None):
    """The bundle as a directory for as long as the block runs.

    For a bundle already on disk that is the bundle. For one in an archive it is
    a scratch copy of its Info.plist, executable and libraries, removed when
    the block ends -- enough for nm, lipo, dyld_info and the Mach-O reader, and
    a few megabytes rather than the archive's hundreds.
    """
    if not app.archive:
        yield app.bundle()
        return
    if scratch:
        scratch.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="corpus-", dir=scratch))
    try:
        yield extract(app, tmp / app.dirname(), everything=False)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _from_archive(ipa: Path, key: str) -> App | None:
    try:
        z = zipfile.ZipFile(ipa)
    except (zipfile.BadZipFile, OSError) as why:
        print(f"corpus: {ipa}: not a readable zip ({why})")
        return None
    with z:
        named = {member_name(m): m for m in z.infolist()}
        plists = [n for n in named
                  if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
        if not plists:
            print(f"corpus: {ipa}: no Payload/*.app inside")
            return None
        inner = plists[0][: -len("Info.plist")]
        info = _info(read_member(str(ipa), named[plists[0]]))
        if not info:
            print(f"corpus: {ipa}: its Info.plist cannot be read")
            return None
        fallback = PurePosixPath(inner).name.removesuffix(".app")
        app = _app(key, info, fallback, path="", source=str(ipa),
                   archive=str(ipa), inner=inner)
        if not any(same_name(n, inner + app.executable) for n in named):
            print(f"corpus: {ipa}: no executable {app.executable}")
            return None
        return app


def _from_bundle(bundle: Path, key: str) -> App | None:
    try:
        info = _info((bundle / "Info.plist").read_bytes())
    except OSError:
        info = None
    if not info:
        return None
    app = _app(key, info, bundle.name.removesuffix(".app"), path=str(bundle),
               source=str(bundle))
    return app if (bundle / app.executable).is_file() else None


def discover(roots: list[Path], cache: Path | None = None,
             exclude: list[Path] | None = None) -> list[App]:
    """Every app under `roots`, in a stable order, with unique keys.

    `cache` is no longer used -- archives are read in place -- and is kept so
    a caller written for the earlier version still runs.

    `exclude` names directories not to look in at all -- a corpus keeps the
    archives it has turned away beside the ones it has not (an invalid/ folder
    of encrypted and 64-bit-only .ipa files), and those are neither surveyed
    nor read.
    """
    skip = {p.expanduser().resolve() for p in (exclude or [])}
    found: list[tuple[Path, Path]] = []   # (what the corpus held, the root it is under)

    def walk(d: Path, root: Path) -> None:
        for p in sorted(d.iterdir()):
            if p.name.startswith(".") or (p.is_dir() and p.resolve() in skip):
                continue
            # Not into a bundle: a Watch app or a plug-in inside one is part
            # of that app, not an app of the corpus.
            if p.is_dir() and p.suffix == ".app":
                found.append((p, root))
            elif p.is_dir():
                walk(p, root)
            elif p.suffix.lower() == ".ipa":
                found.append((p, root))

    for root in roots:
        root = root.expanduser()
        if root.is_dir() and root.suffix == ".app":
            found.append((root, root.parent))
        elif root.is_dir():
            walk(root, root)
        elif root.suffix.lower() == ".ipa":
            found.append((root, root.parent))

    apps: list[App] = []
    used: set[str] = set()
    for source, root in found:
        try:
            where = source.relative_to(root)
        except ValueError:
            where = Path(source.name)
        base = _slug(str(where.with_suffix("")))
        key, n = base, 2
        while key in used:
            key, n = f"{base}-{n}", n + 1
        rec = (_from_archive(source, key) if source.suffix.lower() == ".ipa"
               else _from_bundle(source, key))
        if rec is None:
            if source.suffix == ".app":
                print(f"corpus: {source}: no Info.plist or no executable; skipped")
            continue
        used.add(key)
        apps.append(rec)
    return apps

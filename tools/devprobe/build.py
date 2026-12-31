#!/usr/bin/env python3
"""Builds the measurement app: one armv7 binary for a 32-bit device and for Purple Emulator.

    python3 tools/devprobe/build.py [--out DIR] [--sdk X.Y ...] [--traps] [--show]
    python3 tools/devprobe/build.py --generate DIR

The app (Devprobe.app, put in build/devprobe/ unless --out says where) runs
the cases under tools/devprobe/cases/ when it is launched and writes what
each one answered, a JSON line a case; see tools/devprobe/README.md. Run on
an iPhone of the era its lines are what the framework answers, and run under
Purple Emulator what the bridge does; tools/devprobe/compare.py says where
they differ.

Today's Xcode still compiles armv7 but no longer links it: every .tbd in the
SDK lists arm64e and arm64 targets alone, and ld refuses a library that has
none of the target's. So the libraries the app links are copied out of the
SDK into a sysroot of their own (build/devprobe/sysroot/<SDK version>/) with
every target list rewritten to armv7-ios, and the app is linked against that.
A .tbd is a list of names: nothing is read from it but which library each
name is in, and the device's dyld finds the names in its own libraries by the
same install names. The copies are made once a SDK and the SDK is never
written. Libraries the copied ones re-export are copied with them, as ld
follows a re-export into its library.

The binary is linked as an app of the iOS 9 SDK would have been: armv7,
LC_VERSION_MIN_IPHONEOS 9.0 with an SDK of 9.0 (a private SDKSettings.json
beside the copies says so), classic dyld information and no chained fixups
(which need iOS 13.4), and no signature: a jailbroken device signs it with
ldid, and Purple Emulator reads no signature. Every function the compiler
makes is ARM code, -marm: the linker of today writes an armv7 entry point
without the Thumb bit, so a Thumb main is entered in ARM state and the
device dies of SIGILL on its first instruction. The Thumb functions in it
are those made from the tables (asmgen.py), named _dpgen_..., which a case
calls with the Thumb bit set. The Info.plist names the Xcode and the
compiler that built it, as Xcode's own builds do; Purple Emulator reads the
first to know that the compiler wrote the ivar offsets of a class below
NSObject into the code.

The cases are the .m files of tools/devprobe/cases/, and with them the
assembly made of each table in tools/devprobe/cases/tables/ (asmgen.py):
generated_<stem>.S and generated_<stem>.h, made into the build's own
directory before anything is compiled, and not kept in the tree. `--generate
DIR` writes them to DIR to be read, and builds nothing.

`--sdk X.Y` builds the app as if linked against iOS X.Y's SDK instead, one
bundle a version given: UIKit of the device keeps the behaviour of an older
system for an app whose LC_VERSION_MIN_IPHONEOS says it was linked against
an older SDK, and Purple Emulator decides the same questions by the
Info.plist's DTPlatformVersion. A variant is the same link with that
command's two versions patched to X.Y, and its own bundle identifier, URL
scheme and bundle name, so that several are installed side by side; see
variant().

`--traps` builds besides each bundle its build of traps, the same bytes
with names of its own (Devprobe-traps.app, jp.i4m1k0su.devprobe.traps,
devprobe-traps://) and an Info.plist that says DevprobeRuns "traps": its run
is the trap cases (DP_TRAP_CASE), which may end the process and which no
build of cases runs, and it writes devprobe-traps.jsonl.

`--show` prints what file(1), otool -l and otool -L say of each binary, and
the shape this script reads from it (see shape()); tests/checks/tooling.py
builds the app and holds it to that shape.
"""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
BUILD = ROOT / "build/devprobe"

sys.path.insert(0, str(HERE))
import asmgen  # noqa: E402

BUNDLE_ID = "jp.i4m1k0su.devprobe"
URL_SCHEME = "devprobe"
EXECUTABLE = "Devprobe"
MIN_OS = "9.0"
# What the binary says it was built against, unless --sdk says otherwise.
# The device and Purple Emulator both read it
# (dyld_get_program_sdk_version, the linked-on-or-after questions); 9.0 is
# the SDK an app of the device's own system would have had.
SDK_VERSION = "9.0"
TARGET = f"armv7-apple-ios{MIN_OS}"
# What Xcode writes for its clang.
COMPILER = "com.apple.compilers.llvm.clang.1_0"

# What the app links, and what its sysroot holds besides whatever these
# re-export. SpriteKit is weak: the cases that use it ask for the class first.
# CoreText and AudioToolbox are for the widths of a paragraph style's values
# and of an audio file's properties; CFNetwork for its Bonjour browser, whose
# functions dlsym does not find for a guest; OpenAL and OpenGLES for the answers of
# the two the games of the era drew and played through; GLKit for its view, whose
# class a case makes its own of; LocalAuthentication (iOS 8) for LAContext's,
# linked so that Purple Emulator brings the framework in for its class as it
# does for a guest's import -- a path dlopen'd under Purple Emulator loads
# nothing of the host's. A framework is added here, one
# to a line, when a case calls it -- and only one that iOS 9.0 has and whose
# stub re-exports nothing iOS 9.0 has not, as shape_problems holds
# (AVFoundation's of today re-exports AVFAudio, which is iOS 14's: a case
# loads such a one with DPLoad and asks for its classes by name).
FRAMEWORKS = (
    "Foundation",
    "CoreFoundation",
    "UIKit",
    "CoreGraphics",
    "QuartzCore",
    "CoreText",
    "CFNetwork",
    "AudioToolbox",
    "OpenAL",
    "OpenGLES",
    "GLKit",
    "LocalAuthentication",
)
WEAK_FRAMEWORKS = ("SpriteKit",)
LIBRARIES = ("usr/lib/libSystem.B.tbd", "usr/lib/libobjc.A.tbd")
# The libraries a binary built here may load, all of them on iOS 9.0.
ERA_LIBRARIES = (
    "/usr/lib/libSystem.B.dylib",
    "/usr/lib/libobjc.A.dylib",
    *(f"/System/Library/Frameworks/{f}.framework/{f}" for f in FRAMEWORKS + WEAK_FRAMEWORKS),
)

# Bumped when what the sysroot holds changes for a reason that is not the SDK,
# the seeds, the names added or the version it says.
SYSROOT_FORMAT = 3

CFLAGS = [
    "-target", TARGET, "-marm",
    "-fobjc-arc", "-fno-modules",
    "-Os", "-g0",
    # The era's compilers emitted none of these; the first two are imports
    # for nothing, the third turns plain loops into NEON forms.
    "-fno-stack-protector", "-fno-stack-check", "-fno-vectorize", "-fno-slp-vectorize",
    "-Wall", "-Wextra", "-Wno-unused-parameter",
    # The era's APIs are what is being measured.
    "-Wno-deprecated-declarations",
    # A call to something iOS 9 does not have is an error, not a crash on
    # the device.
    "-Werror=unguarded-availability", "-Werror=unguarded-availability-new",
    "-Werror=objc-method-access", "-Werror=implicit-function-declaration",
]


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode != 0:
        sys.stderr.write(" ".join(map(str, cmd)) + "\n" + r.stdout + r.stderr)
        raise SystemExit(f"devprobe: {Path(cmd[0]).name} {cmd[1] if len(cmd) > 1 else ''} failed")
    return r


def sdk_path() -> Path:
    return Path(run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"]).stdout.strip()).resolve()


def sdk_version(sdk: Path) -> str:
    return json.loads((sdk / "SDKSettings.json").read_text())["Version"]


# ------------------------------------------------------------------ sysroot

_TARGET_LIST = re.compile(r"(targets:\s*)\[([^\]]*)\]")
_IOS_DEVICE = re.compile(r"^(arm64e\.x1|arm64e|arm64|armv7k|armv7s|armv7)-ios$")

# Names the armv7 libraries of iOS 9 exported and today's stubs, made for
# arm64, do not list: what a compiler emits for armv7 by itself. SjLj is
# armv7's exception model (@try, @synchronized), armv7 has no divide
# instruction and no 64-bit conversions of its own, a softfp caller passes
# floating point in core registers to the ...vfp helpers, and a struct
# returned in memory is sent with the _stret forms. Each is answered by
# Purple Emulator's bridges as it was for the apps of the era. A name is
# added here only where the library of iOS 9 had it: an import the device's
# dyld cannot bind ends the launch before the first case, so a case asks for
# a name it is not sure of with DPSym.
ARMV7_ONLY = {
    "/usr/lib/system/libunwind.dylib": [
        "__Unwind_SjLj_Register", "__Unwind_SjLj_Unregister", "__Unwind_SjLj_Resume",
        "__Unwind_SjLj_Resume_or_Rethrow", "__Unwind_SjLj_RaiseException",
    ],
    "/usr/lib/system/libcompiler_rt.dylib": [
        "___udivsi3", "___divsi3", "___umodsi3", "___modsi3",
        "___udivdi3", "___divdi3", "___umoddi3", "___moddi3",
        "___fixdfdi", "___fixunsdfdi", "___fixsfdi", "___fixunssfdi",
        "___floatdidf", "___floatundidf", "___floatdisf", "___floatundisf",
        "___divmodsi4", "___udivmodsi4", "___udivmoddi4",
        # compiler-rt's arm/*vfp.S, which Apple's armv7 library carried.
        "___addsf3vfp", "___subsf3vfp", "___mulsf3vfp", "___divsf3vfp",
        "___adddf3vfp", "___subdf3vfp", "___muldf3vfp", "___divdf3vfp",
        "___negsf2vfp", "___negdf2vfp", "___extendsfdf2vfp", "___truncdfsf2vfp",
        "___fixsfsivfp", "___fixdfsivfp", "___fixunssfsivfp", "___fixunsdfsivfp",
        "___floatsisfvfp", "___floatsidfvfp", "___floatunssisfvfp", "___floatunssidfvfp",
        "___eqsf2vfp", "___nesf2vfp", "___ltsf2vfp", "___lesf2vfp", "___gtsf2vfp", "___gesf2vfp",
        "___unordsf2vfp",
        "___eqdf2vfp", "___nedf2vfp", "___ltdf2vfp", "___ledf2vfp", "___gtdf2vfp", "___gedf2vfp",
        "___unorddf2vfp",
    ],
    "/usr/lib/libobjc.A.dylib": [
        "_objc_msgSend_stret", "_objc_msgSendSuper_stret", "_objc_msgSendSuper2_stret",
        "__objc_msgForward_stret",
    ],
}


def rewrite_tbd(text: str, name: str = "<tbd>") -> str:
    """A text stub with every target list of iOS device targets made armv7-ios,
    and the names of ARMV7_ONLY added to the libraries they were in.

    A list of several targets becomes one (ld refuses a target named twice).
    A list with nothing of a device's in it -- none in today's SDK -- is
    refused rather than guessed at. tbd-version 4 is what this reads: version
    3 named architectures and a platform apart and 5 is JSON, and neither is
    among the libraries the app needs.
    """
    m = re.search(r"^tbd-version:\s*(\d+)", text, re.M)
    if not m or m.group(1) != "4":
        raise SystemExit(f"devprobe: {name} is not a tbd-version 4 stub")
    if re.search(r"^\s*uuids:", text, re.M):
        raise SystemExit(f"devprobe: {name} lists uuids by target, which this does not rewrite")

    def one(m: re.Match) -> str:
        targets = [t.strip() for t in m.group(2).split(",") if t.strip()]
        if not targets or not all(_IOS_DEVICE.match(t) for t in targets):
            raise SystemExit(f"devprobe: {name} has a target list {targets} that is not iOS devices'")
        return f"{m.group(1)}[ armv7-ios ]"

    docs = re.split(r"(?m)^(?=--- !tapi-tbd)", _TARGET_LIST.sub(one, text))
    for i, doc in enumerate(docs):
        install = re.search(r"^install-name:\s*'?([^'\n]+)'?", doc, re.M)
        extra = ARMV7_ONLY.get(install.group(1).strip() if install else "", [])
        extra = [n for n in extra if not re.search(rf"[\s\[,']{re.escape(n)}[\s\],']", doc)]
        if not extra:
            continue
        exports = re.search(r"^exports:\n\s*- targets:\s*\[ armv7-ios \]\n\s*symbols:\s*\[ ?", doc, re.M)
        if not exports:
            raise SystemExit(f"devprobe: {name}: no exports in {install.group(1)} to add armv7's names to")
        docs[i] = doc[:exports.end()] + ", ".join(extra) + ", " + doc[exports.end():]
    return "".join(docs)


def _documents(text: str) -> list[tuple[str, list[str]]]:
    """(install name, re-exported install names) of each document in a stub."""
    out = []
    for doc in re.split(r"^--- !tapi-tbd", text, flags=re.M)[1:]:
        name = re.search(r"^install-name:\s*'?([^'\n]+)'?", doc, re.M)
        reexports: list[str] = []
        block = re.search(r"^reexported-libraries:\n((?:[ \t].*\n)+)", doc, re.M)
        if block:
            for lst in re.finditer(r"libraries:\s*\[([^\]]*)\]", block.group(1)):
                reexports += [n.strip().strip("'") for n in lst.group(1).split(",") if n.strip()]
        out.append((name.group(1).strip() if name else "", reexports))
    return out


def _stub_for(sdk: Path, install_name: str) -> Path | None:
    """Where the SDK keeps the stub of a library, by its install name."""
    p = Path(install_name)
    for cand in (sdk / p.relative_to("/")).with_suffix(".tbd"), sdk / (str(p.relative_to("/")) + ".tbd"):
        if cand.exists():
            return cand
    return None


def seeds(sdk: Path) -> list[Path]:
    out = [sdk / lib for lib in LIBRARIES]
    out += [sdk / f"System/Library/Frameworks/{f}.framework/{f}.tbd"
            for f in FRAMEWORKS + WEAK_FRAMEWORKS]
    return out


def make_sysroot(sdk: Path | None = None) -> Path:
    """The private sysroot, made if it is not there for this SDK already."""
    sdk = sdk or sdk_path()
    version = sdk_version(sdk)
    dest = BUILD / "sysroot" / version
    # What the copies were made from and with; a sysroot of another is made again.
    stamp = {"format": SYSROOT_FORMAT, "sdk": str(sdk), "version": version,
             "seeds": [str(p.relative_to(sdk)) for p in seeds(sdk)],
             "added": ARMV7_ONLY, "says": SDK_VERSION}
    stamp_file = dest / "devprobe-sysroot.json"
    if stamp_file.exists():
        try:
            if json.loads(stamp_file.read_text()) == stamp:
                return dest
        except ValueError:
            pass
    BUILD.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="sysroot.", dir=BUILD))
    try:
        todo = list(seeds(sdk))
        done: set[Path] = set()
        while todo:
            src = todo.pop()
            if src in done:
                continue
            if not src.exists():
                raise SystemExit(f"devprobe: the SDK has no {src}")
            done.add(src)
            text = src.read_text()
            out = work / src.relative_to(sdk)
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(rewrite_tbd(text, str(src.relative_to(sdk))))
            docs = _documents(text)
            inside = {n for n, _ in docs}
            for _, reexports in docs:
                for lib in reexports:
                    if lib in inside:
                        continue
                    stub = _stub_for(sdk, lib)
                    if stub is None:
                        raise SystemExit(f"devprobe: {src.name} re-exports {lib}, "
                                         "whose stub the SDK does not have")
                    todo.append(stub)
        # The names the driver adds by itself (-lSystem, -lobjc), as the SDK
        # has them.
        for link, to in (("usr/lib/libSystem.tbd", "libSystem.B.tbd"),
                         ("usr/lib/libobjc.tbd", "libobjc.A.tbd")):
            (work / link).symlink_to(to)
        # The SDK this binary says it was built against: the driver reads it
        # from the sysroot it links with. The SDK's own settings with the
        # version changed, since the driver refuses settings it cannot parse
        # and says so only in a warning.
        settings = json.loads((sdk / "SDKSettings.json").read_text())
        settings.update({"Version": SDK_VERSION, "MinimalDisplayName": SDK_VERSION,
                         "DisplayName": f"iOS {SDK_VERSION}",
                         "CanonicalName": f"iphoneos{SDK_VERSION}",
                         "MaximumDeploymentTarget": f"{SDK_VERSION}.99"})
        for target in settings.get("SupportedTargets", {}).values():
            if "MaximumDeploymentTarget" in target:
                target["MaximumDeploymentTarget"] = f"{SDK_VERSION}.99"
        (work / "SDKSettings.json").write_text(json.dumps(settings, indent=1) + "\n")
        (work / "devprobe-sysroot.json").write_text(json.dumps(stamp, indent=1) + "\n")
        if dest.exists():
            shutil.rmtree(dest, ignore_errors=True)
        dest.parent.mkdir(parents=True, exist_ok=True)
        try:
            work.rename(dest)
        except OSError:
            # Another build made it in the meantime; theirs is the same.
            if not stamp_file.exists():
                raise
    finally:
        if work.exists():
            shutil.rmtree(work, ignore_errors=True)
    return dest


# ------------------------------------------------------------------ bundle

# The files of the pictures cases/fw_picture_files.m asks for, by the width of
# each: the first digit is the scale it is spelt for, the second the idiom.
PICTURES = {
    "Pic-123.png": 10, "Pic-123@2x.png": 20, "Pic-123@3x.png": 30,
    "Pic-13.png": 10, "Pic-13@3x.png": 30,
    "Pic-23@2x.png": 20, "Pic-23@3x.png": 30,
    "Pic-3@3x.png": 30,
    "Pic-12.png": 10, "Pic-12@2x.png": 20,
    "Pic-device.png": 10, "Pic-device@2x.png": 20, "Pic-device@2x~iphone.png": 21, "Pic-device~iphone.png": 11,
    "Pic-device@2x~ipad.png": 22, "Pic-device~ipad.png": 12,
    "Pic-pad.png": 10, "Pic-pad@2x~ipad.png": 22, "Pic-pad~ipad.png": 12,
    "Pic-phone3.png": 10, "Pic-phone3@2x.png": 20, "Pic-phone3@3x~iphone.png": 31,
    "Pic-order.png": 10, "Pic-order@2x.png": 20, "Pic-order~iphone.png": 11, "Pic-order~ipad.png": 12,
}


def png(width: int, height: int) -> bytes:
    """A black PNG, the same bytes every time."""
    def chunk(kind: bytes, data: bytes) -> bytes:
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))
    raw = (b"\0" + b"\0\0\0" * width) * height
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def compile_catalog(app: Path) -> None:
    """Assets.car of `app`, with one picture, Pic-catalog, of 10, 20 and 30 pixels for the three scales."""
    with tempfile.TemporaryDirectory() as tmp:
        catalog = Path(tmp) / "Assets.xcassets"
        of = catalog / "Pic-catalog.imageset"
        of.mkdir(parents=True)
        info = {"info": {"author": "xcode", "version": 1}}
        (catalog / "Contents.json").write_text(json.dumps(info))
        for scale in (1, 2, 3):
            (of / f"{scale}.png").write_bytes(png(10 * scale, 10 * scale))
        (of / "Contents.json").write_text(json.dumps({"images": [
            {"idiom": "universal", "filename": f"{s}.png", "scale": f"{s}x"} for s in (1, 2, 3)], **info}))
        run(["xcrun", "actool", "--platform", "iphoneos", "--target-device", "iphone",
             "--minimum-deployment-target", MIN_OS, "--compile", str(app), str(catalog)])


def variant(sdk: str, traps: bool = False) -> dict:
    """The names of a build that says it was linked against iOS `sdk`, and,
    with `traps`, runs the trap cases alone.

    9.0's are the app's own; another version's have "sdkXY" in them -- the
    bundle identifier jp.i4m1k0su.devprobe.sdk31, the URL scheme
    devprobe-sdk31, the bundle Devprobe-sdk31.app -- so that a device holds
    several at once and each is opened by its own URL. A build of traps has
    "traps" after that: jp.i4m1k0su.devprobe.traps, devprobe-traps,
    Devprobe-traps.app (and jp.i4m1k0su.devprobe.sdk31.traps,
    devprobe-sdk31-traps, Devprobe-sdk31-traps.app). The executable's name
    is the same in each.
    """
    if not re.fullmatch(r"\d{1,2}\.\d(\.\d)?", sdk):
        raise SystemExit(f"devprobe: an SDK is X.Y or X.Y.Z, not {sdk!r}")
    tags = ([] if sdk == SDK_VERSION else ["sdk" + sdk.replace(".", "")]) + (["traps"] if traps else [])
    return {"sdk": sdk, "traps": traps, "tag": "-".join(tags),
            "bundle_id": ".".join([BUNDLE_ID, *tags]),
            "scheme": "-".join([URL_SCHEME, *tags]),
            "app": "-".join([EXECUTABLE, *tags]) + ".app"}


def xcode() -> dict:
    """DTXcode and DTXcodeBuild of the Xcode this builds with, as Xcode writes
    them into every app it builds: its Info.plist's DTXcode ("2730") and its
    version.plist's ProductBuildVersion."""
    contents = Path(run(["xcode-select", "-p"]).stdout.strip()).parent
    try:
        with open(contents / "Info.plist", "rb") as fh:
            dt = plistlib.load(fh)["DTXcode"]
        with open(contents / "version.plist", "rb") as fh:
            build = plistlib.load(fh)["ProductBuildVersion"]
    except (OSError, KeyError, plistlib.InvalidFileException) as e:
        raise SystemExit(f"devprobe: cannot read which Xcode is in {contents}: {e}")
    return {"DTXcode": str(dt), "DTXcodeBuild": str(build)}


def info_plist(v: dict, xc: dict) -> dict:
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": " ".join(["devprobe", *([v["sdk"]] if v["sdk"] != SDK_VERSION else []),
                                          *(["traps"] if v.get("traps") else [])]),
        "CFBundleExecutable": EXECUTABLE,
        "CFBundleIdentifier": v["bundle_id"],
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": EXECUTABLE,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleSignature": "????",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        # What opens it on a jailbroken device: uiopen takes a URL.
        "CFBundleURLTypes": [{"CFBundleURLName": v["bundle_id"],
                              "CFBundleURLSchemes": [v["scheme"]]}],
        "CFBundleVersion": "1",
        # The compiler and the Xcode that built it. Purple Emulator reads
        # DTXcode to know that this clang wrote the ivar offsets of a class
        # directly below NSObject into the code as constants
        # (guestIvarsAtFixedOffsets): without it, an object of such a class was
        # laid out as an older compiler's would be, its first ivar written over
        # the high half of the host's isa, and the run ended in objc_retain
        # four cases in.
        "DTCompiler": COMPILER,
        "DTPlatformName": "iphoneos",
        # The SDK it was linked against, as Purple Emulator reads it
        # (linkedSdkNamed): an Info.plist without either is taken for one older
        # than any.
        "DTPlatformVersion": v["sdk"],
        "DTSDKName": f"iphoneos{v['sdk']}",
        **xc,
        # What the runner runs: the cases, or (a build of traps) the trap
        # cases alone.
        **({"DevprobeRuns": "traps"} if v.get("traps") else {}),
        "LSRequiresIPhoneOS": True,
        # The system the code needs, whatever the variant says it was linked
        # against: clang of today calls objc_alloc, which is iOS 8's.
        "MinimumOSVersion": MIN_OS,
        # An iPhone app, as the device is an iPhone: Purple Emulator tells
        # an app that names the iPad family that it is on one.
        "UIDeviceFamily": [1],
        "UIRequiredDeviceCapabilities": ["armv7"],
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
        "UIStatusBarHidden": False,
    }


def _packed(version: str) -> int:
    parts = [int(x) for x in version.split(".")] + [0]
    major, minor, patch = parts[0], parts[1], parts[2]
    return (major << 16) | (minor << 8) | patch


def min_os_for(sdk: str) -> str:
    """The system a build that says `sdk` asks for: `sdk` itself, but no later
    than the app's own 9.0, so that a build saying iOS 10's SDK still opens on
    the iOS 9 device -- an app of 2017 asked for an older system than the SDK
    it was linked against, as any app may."""
    key = lambda v: tuple(int(x) for x in v.split("."))
    return sdk if key(sdk) <= key(SDK_VERSION) else SDK_VERSION


def set_version_min(binary: bytes, sdk: str) -> bytes:
    """The binary with LC_VERSION_MIN_IPHONEOS saying `sdk` as the SDK it
    was linked against and `min_os_for(sdk)` as the system it asks for -- the
    two the same up to 9.0 -- and nothing else changed. Patched rather than linked so: the driver of today links ARC
    code for a system before 9.0 with libarclite, which it no longer has
    (6.1 and 4.3 alike: "SDK does not contain 'libarclite'"), and without
    ARC it links one before 6.0 with a crt1.3.1.o that no SDK has for armv7
    now; and a variant that is the same bytes but these eight is a variant
    in the one thing it is meant to vary."""
    data = bytearray(binary)
    ncmds = struct.unpack_from("<I", data, 16)[0]
    pos, found = 28, []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<2I", data, pos)
        if cmd == LC_VERSION_MIN_IPHONEOS:
            found.append(pos)
        pos += cmdsize
    if len(found) != 1:
        raise SystemExit(f"devprobe: the binary has {len(found)} LC_VERSION_MIN_IPHONEOS, not one")
    struct.pack_into("<2I", data, found[0] + 8, _packed(min_os_for(sdk)), _packed(sdk))
    return bytes(data)


# The tables the assembly is made of, and what it is assembled with: VFPv4,
# NEON and the integer divide, which the A6 has (see asmgen.py).
TABLES = HERE / "cases/tables"
ASFLAGS = ["-target", TARGET, "-mfpu=neon-vfpv4", "-x", "assembler"]
# The plain C of the runner, which the checks build for the host as well.
C_SOURCES = ("src/runner_core.c", "src/trap.c")


def generate(out: Path) -> list[Path]:
    """The assembly and the headers of the tables, in `out`."""
    try:
        return asmgen.generate_all(TABLES, out)
    except (asmgen.TableError, ValueError) as e:
        raise SystemExit(f"devprobe: {e}")


def _uleb(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        out.append(byte | (0x80 if value else 0))
        if not value:
            return bytes(out)


def _symbols(data: bytes) -> list[tuple[str, int, int, int]]:
    """(name, n_type, n_desc, n_value) of each symbol of a thin 32-bit binary."""
    ncmds = struct.unpack_from("<I", data, 16)[0]
    pos = 28
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<2I", data, pos)
        if cmd == 0x2:  # LC_SYMTAB
            symoff, nsyms, stroff, _ = struct.unpack_from("<4I", data, pos + 8)
            out = []
            for i in range(nsyms):
                strx, ntype, _sect, desc, value = struct.unpack_from("<IBBHI", data, symoff + 12 * i)
                out.append((data[stroff + strx:].split(b"\0", 1)[0].decode(errors="replace"), ntype, desc, value))
            return out
        pos += cmdsize
    return []


def _function_starts(data: bytes) -> tuple[int, int, int, list[int]] | None:
    """(where its data is, its size, __TEXT's address, the starts with their
    Thumb bits) of LC_FUNCTION_STARTS."""
    ncmds = struct.unpack_from("<I", data, 16)[0]
    pos, table, text = 28, None, 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<2I", data, pos)
        if cmd == LC_FUNCTION_STARTS:
            table = struct.unpack_from("<2I", data, pos + 8)
        elif cmd == LC_SEGMENT and data[pos + 8:pos + 24].split(b"\0", 1)[0] == b"__TEXT":
            text = struct.unpack_from("<I", data, pos + 24)[0]
        pos += cmdsize
    if table is None:
        return None
    dataoff, datasize = table
    starts, addr, at = [], text, dataoff
    while at < dataoff + datasize:
        delta, shift = 0, 0
        while True:
            byte = data[at]
            at += 1
            delta |= (byte & 0x7F) << shift
            shift += 7
            if not byte & 0x80:
                break
        if delta == 0:
            break
        addr += delta
        starts.append(addr)
    return dataoff, datasize, text, starts


def set_thumb_starts(binary: bytes) -> bytes:
    """The binary with LC_FUNCTION_STARTS saying which functions are Thumb.

    The linker of today writes each start without the Thumb bit -- as it
    writes the entry point without it, and a pointer to a Thumb function in
    data -- where the table is the one place that says a function's state
    without a symbol table, and Purple Emulator reads it so (its sweep
    lowers each function in the state the table gives it). The Thumb
    functions are the symbols of N_SECT with N_ARM_THUMB_DEF, which the
    linker does keep; the
    table is encoded again with their bits in the room it had."""
    found = _function_starts(binary)
    if found is None:
        return binary
    dataoff, datasize, text, starts = found
    thumb = {value & ~1 for name, ntype, desc, value in _symbols(binary)
             if not ntype & 0xE0 and (ntype & 0x0E) == 0x0E and desc & N_ARM_THUMB_DEF}
    wanted = [(a & ~1) | ((a & ~1) in thumb) for a in starts]
    if wanted == starts:
        return binary
    encoded, prev = bytearray(), text
    for a in wanted:
        encoded += _uleb(a - prev)
        prev = a
    if len(encoded) > datasize:
        raise SystemExit("devprobe: LC_FUNCTION_STARTS has no room for the Thumb bits")
    data = bytearray(binary)
    data[dataoff:dataoff + datasize] = bytes(encoded) + b"\0" * (datasize - len(encoded))
    return bytes(data)


def sources(generated: list[Path] | None = None) -> list[Path]:
    """main.m and the runner, its plain C, then the cases in the order of
    their names, then the assembly made of the tables."""
    return ([HERE / "src/main.m", HERE / "src/runner.m", *(HERE / c for c in C_SOURCES)]
            + sorted((HERE / "cases").glob("*.m")) + list(generated or []))


def _flags(src: Path) -> list[str]:
    if src.suffix == ".S":
        return ASFLAGS
    if src.suffix == ".c":
        return [f for f in CFLAGS if f not in ("-fobjc-arc", "-Werror=objc-method-access")]
    return CFLAGS


def compile_all(sdk: Path, objs_dir: Path, jobs: int) -> list[Path]:
    """Every source compiled against the SDK's own headers, a few at a time:
    the files are small and other builds share the machine. The tables'
    assembly and headers are made first, into objs_dir/generated."""
    gen_dir = objs_dir / "generated"
    cmds, objs = [], []
    for i, src in enumerate(sources(generate(gen_dir))):
        obj = objs_dir / f"{i:03d}-{src.stem}.o"
        objs.append(obj)
        cmds.append(["xcrun", "clang", *_flags(src), "-isysroot", str(sdk),
                     "-I", str(HERE / "src"), "-I", str(gen_dir), "-c", str(src), "-o", str(obj)])
    while cmds:
        batch, cmds = cmds[:jobs], cmds[jobs:]
        procs = [(c, subprocess.Popen(c, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True))
                 for c in batch]
        failed = False
        for c, p in procs:
            said = p.communicate()[0]
            if p.returncode != 0:
                sys.stderr.write(" ".join(c) + "\n" + said)
                failed = True
            elif said.strip():
                sys.stderr.write(said)
        if failed:
            raise SystemExit("devprobe: a source did not compile")
    return objs


def build(out_dir: Path | None = None, jobs: int = 4, sdks: list[str] | None = None,
          traps: bool = False) -> list[Path]:
    """A bundle for each link SDK of `sdks` (9.0 alone by default), and with
    `traps` its build of traps after it, made afresh in out_dir
    (build/devprobe by default) from one compile and one link. The objects
    are made in a directory of their own and removed, so two builds at once
    do not share them."""
    out_dir = (out_dir or BUILD).resolve()
    variants = [variant(v, t) for v in dict.fromkeys(sdks or [SDK_VERSION]) for t in (False, True)[:1 + traps]]
    xc = xcode()
    sdk = sdk_path()
    sysroot = make_sysroot(sdk)
    BUILD.mkdir(parents=True, exist_ok=True)
    objs_dir = Path(tempfile.mkdtemp(prefix="obj.", dir=BUILD))
    try:
        linked = set_thumb_starts(link(sysroot, compile_all(sdk, objs_dir, jobs), objs_dir / EXECUTABLE))
        own = own_libraries(sdk, sysroot, objs_dir)
        return [_bundle(out_dir, v, xc, set_version_min(linked, v["sdk"]), own) for v in variants]
    finally:
        shutil.rmtree(objs_dir, ignore_errors=True)


def link(sysroot: Path, objs: list[Path], exe: Path) -> bytes:
    run(["xcrun", "clang", "-target", TARGET, "-marm", "-fobjc-arc",
         # The sysroot as the SDK, for the driver (the SDK version it
         # writes) and for ld (-syslibroot, which the driver passes).
         "-isysroot", str(sysroot), "-L", str(sysroot / "usr/lib"),
         "-F", str(sysroot / "System/Library/Frameworks"),
         *[a for f in FRAMEWORKS for a in ("-framework", f)],
         *[a for f in WEAK_FRAMEWORKS for a in ("-weak_framework", f)],
         "-Wl,-no_adhoc_codesign",
         *map(str, objs), "-o", str(exe)])
    return exe.read_bytes()


# The libraries cases/libc_own_library.m opens, in the bundle's Own directory:
# the source of each, what it is compiled with and the one of them it links.
OWN_LIBRARIES = {
    "one": ("own.c", ["-DOWN_NUMBER=1"], None),
    "two": ("own.c", ["-DOWN_NUMBER=2"], None),
    "linked": ("linked.c", [], "one"),
    "classes": ("classes.m", ["-framework", "Foundation"], None),
    "flat1": ("flat.c", ["-DFLAT_NUMBER=1", "-Wl,-flat_namespace"], None),
    "flat2": ("flat.c", ["-DFLAT_NUMBER=2", "-Wl,-flat_namespace"], None),
    "flat3": ("flat.c", ["-DFLAT_NUMBER=3", "-Wl,-flat_namespace"], None),
}


def own_libraries(sdk: Path, sysroot: Path, objs_dir: Path) -> dict[str, bytes]:
    """The file of each, by its name in the bundle."""
    made = {}
    for name, (source, more, links) in OWN_LIBRARIES.items():
        src, obj, out = HERE / "libraries" / source, objs_dir / f"own-{name}.o", objs_dir / f"{name}.dylib"
        run(["xcrun", "clang", *_flags(src), *[m for m in more if m.startswith("-D")],
             "-isysroot", str(sdk), "-c", str(src), "-o", str(obj)])
        run(["xcrun", "clang", "-target", TARGET, "-dynamiclib", "-isysroot", str(sysroot),
             "-L", str(sysroot / "usr/lib"), "-F", str(sysroot / "System/Library/Frameworks"),
             *[m for m in more if not m.startswith("-D")], "-install_name", f"@executable_path/Own/{name}.dylib",
             # The app's function they call is looked for as they are opened.
             "-Wl,-U,_devprobe_own_library_says", "-Wl,-U,_flat_only_one", "-Wl,-no_adhoc_codesign",
             str(obj), *([str(objs_dir / f"{links}.dylib")] if links else []), "-o", str(out)])
        made[f"{name}.dylib"] = out.read_bytes()
    return made


def _bundle(out_dir: Path, v: dict, xc: dict, binary: bytes, own: dict[str, bytes]) -> Path:
    app = out_dir / v["app"]
    if app.exists():
        shutil.rmtree(app)
    app.mkdir(parents=True)
    exe = app / EXECUTABLE
    exe.write_bytes(binary)
    exe.chmod(0o755)
    with open(app / "Info.plist", "wb") as fh:
        plistlib.dump(info_plist(v, xc), fh, fmt=plistlib.FMT_BINARY)
    (app / "PkgInfo").write_bytes(b"APPL????")
    # The launch images are what tells iOS of the era, and Purple Emulator
    # after it, that the app is drawn for the 4-inch screen (see
    # guestSupports568); with none it is run letterboxed at 320x480.
    (app / "Default.png").write_bytes(png(320, 480))
    (app / "Default@2x.png").write_bytes(png(640, 960))
    (app / "Default-568h@2x.png").write_bytes(png(640, 1136))
    for name, width in PICTURES.items():
        (app / name).write_bytes(png(width, width))
    compile_catalog(app)
    (app / "Own").mkdir()
    for name, library in own.items():
        (app / "Own" / name).write_bytes(library)
    # The nibs a case loads (fw_nib_view.m). None is the Info.plist's main one.
    for xib in sorted((HERE / "nibs").glob("*.xib")):
        run(["xcrun", "ibtool", "--target-device", "iphone", "--minimum-deployment-target", MIN_OS,
             "--compile", str(app / f"{xib.stem}.nib"), str(xib)])
    # ...and the storyboard of fw_main_storyboard.m, which the Info.plist does not name either.
    run(["xcrun", "ibtool", "--target-device", "iphone", "--minimum-deployment-target", MIN_OS,
         "--compile", str(app / "FWMain.storyboardc"), str(HERE / "nibs" / "FWMain.storyboard")])
    return app


# ------------------------------------------------------------------ shape

LC_SEGMENT = 0x1
LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x18 | 0x80000000
LC_VERSION_MIN_IPHONEOS = 0x25
LC_BUILD_VERSION = 0x32
LC_MAIN = 0x28 | 0x80000000
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x22 | 0x80000000
LC_DYLD_CHAINED_FIXUPS = 0x34 | 0x80000000
LC_DYLD_EXPORTS_TRIE = 0x33 | 0x80000000
LC_CODE_SIGNATURE = 0x1D
LC_FUNCTION_STARTS = 0x26
CPU_TYPE_ARM = 12
CPU_SUBTYPE_ARM_V7 = 9
N_ARM_THUMB_DEF = 0x0008
# What asmgen.py names the functions of the tables.
GENERATED_PREFIX = asmgen.PREFIX


def _version(v: int) -> str:
    return f"{v >> 16}.{(v >> 8) & 0xFF}" + (f".{v & 0xFF}" if v & 0xFF else "")


def shape(binary: Path) -> dict:
    """What the device's dyld and Purple Emulator's loader will make of the binary.

    Read from the load commands directly: the cpu, the minimum system and
    the SDK, which kind of dyld information it has, whether main is ARM code
    (the entry's low bit, which no linker of today sets, and the symbol's
    own flag) and which defined functions are Thumb, the libraries it loads,
    and whether it is signed.
    """
    data = binary.read_bytes()
    magic, cpu, sub, filetype, ncmds, _size, flags = struct.unpack_from("<7I", data, 0)
    if magic != 0xFEEDFACE:
        return {"error": f"not a thin 32-bit Mach-O (magic {magic:#x})"}
    pos = 28
    cmds: list[int] = []
    dylibs: list[str] = []
    weak: list[str] = []
    min_os = sdk = None
    entryoff = None
    text_vmaddr = None
    symtab = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<2I", data, pos)
        cmds.append(cmd)
        if cmd == LC_VERSION_MIN_IPHONEOS:
            v, s = struct.unpack_from("<2I", data, pos + 8)
            min_os, sdk = _version(v), _version(s)
        elif cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            off = struct.unpack_from("<I", data, pos + 8)[0]
            name = data[pos + off:pos + cmdsize].split(b"\0", 1)[0].decode()
            (weak if cmd == LC_LOAD_WEAK_DYLIB else dylibs).append(name)
        elif cmd == LC_MAIN:
            entryoff = struct.unpack_from("<Q", data, pos + 8)[0]
        elif cmd == LC_SEGMENT:
            segname = data[pos + 8:pos + 24].split(b"\0", 1)[0].decode()
            vmaddr, _vmsize, fileoff = struct.unpack_from("<3I", data, pos + 24)
            if segname == "__TEXT" and fileoff == 0:
                text_vmaddr = vmaddr
        elif cmd == 0x2:  # LC_SYMTAB
            symtab = struct.unpack_from("<4I", data, pos + 8)
        pos += cmdsize
    thumb_defined: list[str] = []
    main_thumb = None
    if symtab:
        symoff, nsyms, stroff, _strsize = symtab
        for i in range(nsyms):
            strx, ntype, sect, desc, value = struct.unpack_from("<IBBHI", data, symoff + 12 * i)
            if ntype & 0xE0 or (ntype & 0x0E) != 0x0E:  # stabs, and all but N_SECT
                continue
            name = data[stroff + strx:].split(b"\0", 1)[0].decode(errors="replace")
            if name == "_main":
                main_thumb = bool(desc & N_ARM_THUMB_DEF)
            if desc & N_ARM_THUMB_DEF:
                thumb_defined.append(name)
    first = None
    if entryoff is not None:
        first = struct.unpack_from("<I", data, entryoff & ~1)[0]
    starts = _function_starts(data)
    thumb_starts = {a & ~1 for a in starts[3] if a & 1} if starts else set()
    thumb_addrs = {value & ~1 for name, ntype, desc, value in _symbols(data)
                   if not ntype & 0xE0 and (ntype & 0x0E) == 0x0E and desc & N_ARM_THUMB_DEF}
    return {
        "cpu": "armv7" if (cpu, sub) == (CPU_TYPE_ARM, CPU_SUBTYPE_ARM_V7) else f"{cpu}/{sub}",
        "filetype": filetype,
        "pie": bool(flags & 0x200000),
        "min_os": min_os,
        "sdk": sdk,
        "build_version_command": LC_BUILD_VERSION in cmds,
        "dyld_info": LC_DYLD_INFO_ONLY in cmds or LC_DYLD_INFO in cmds,
        "chained_fixups": LC_DYLD_CHAINED_FIXUPS in cmds or LC_DYLD_EXPORTS_TRIE in cmds,
        "entry": None if entryoff is None else (text_vmaddr or 0) + entryoff,
        "entry_thumb_bit": None if entryoff is None else bool(entryoff & 1),
        "main_thumb": main_thumb,
        # The first word at main, which as ARM code under -Os is a push
        # (stmdb sp!, {...}) -- condition AL, 0xe92d....
        "entry_word": None if first is None else f"{first:08x}",
        "thumb_functions": thumb_defined,
        # Whether LC_FUNCTION_STARTS says Thumb of the Thumb functions and of
        # nothing else, as Purple Emulator reads it.
        "starts_say_thumb": thumb_starts == thumb_addrs,
        "dylibs": dylibs,
        "weak_dylibs": weak,
        "signed": LC_CODE_SIGNATURE in cmds,
    }


def shape_problems(s: dict, sdk: str = SDK_VERSION) -> list[str]:
    """What is wrong with a shape for the device and for Purple Emulator, or nothing,
    for the build that says it was linked against `sdk`."""
    out = []
    if "error" in s:
        return [s["error"]]
    want = {"cpu": "armv7", "filetype": 2, "pie": True, "min_os": min_os_for(sdk), "sdk": sdk,
            "build_version_command": False, "dyld_info": True, "chained_fixups": False,
            "entry_thumb_bit": False, "main_thumb": False, "signed": False, "starts_say_thumb": True}
    for k, v in want.items():
        if s.get(k) != v:
            out.append(f"{k} is {s.get(k)!r}, not {v!r}")
    # Thumb is what the tables make, by name, and nothing the compiler makes.
    compiled = [f for f in s.get("thumb_functions", []) if not f.startswith(GENERATED_PREFIX)]
    if compiled:
        out.append(f"functions that are not the tables' are Thumb: {compiled}")
    if not (s.get("entry_word") or "").startswith("e92d"):
        out.append(f"main does not begin with an ARM push: {s.get('entry_word')}")
    for lib in s.get("dylibs", []) + s.get("weak_dylibs", []):
        if lib not in ERA_LIBRARIES:
            out.append(f"loads {lib}, which is not one of the era's libraries this links")
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--out", type=Path, help="where the bundles go (build/devprobe)")
    ap.add_argument("--sdk", nargs="+", default=[SDK_VERSION], metavar="X.Y",
                    help=f"the SDKs the builds say they were linked against ({SDK_VERSION})")
    ap.add_argument("--traps", action="store_true",
                    help="build each one's build of traps as well (Devprobe-traps.app)")
    ap.add_argument("--generate", type=Path, metavar="DIR",
                    help="write the tables' assembly and headers to DIR, and build nothing")
    ap.add_argument("--show", action="store_true",
                    help="print file(1), otool -l, otool -L and the shape of each binary")
    ap.add_argument("-j", "--jobs", type=int, default=4)
    args = ap.parse_args()
    if args.generate:
        for path in generate(args.generate.resolve()):
            print(path)
            print(path.with_suffix(".h"))
        return 0
    apps = build(args.out, args.jobs, args.sdk, args.traps)
    failed = False
    sdks = [sdk for sdk in dict.fromkeys(args.sdk) for _ in range(1 + args.traps)]
    for app, sdk in zip(apps, sdks):
        exe = app / EXECUTABLE
        s = shape(exe)
        if args.show:
            print(run(["file", str(exe)]).stdout.strip())
            print(run(["xcrun", "otool", "-l", str(exe)]).stdout)
            print(run(["xcrun", "otool", "-L", str(exe)]).stdout)
            print(json.dumps(s, indent=1))
        for p in shape_problems(s, sdk):
            print(f"devprobe: {app.name}: {p}", file=sys.stderr)
            failed = True
        print(app)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())

"""A 32-bit app as an app of its own (docs/standalone.md).

A bundle in a directory of the add-on's, which the system starts as the app: the
program that loads the host, and the app's identity over the host's Info.plist.
The app itself is where the system put it, unchanged. The process is then the app to the system,
so what the launcher keeps apart from its guests -- the container, the
preferences, its own settings -- is divided another way, and these hold it to
that.
"""

from __future__ import annotations

import functools
import os
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402
from tests.checks.addon import _bundles_of

STANDALONE = ROOT / "build/standalone"
_ARM, _ARM64 = 12, 12 | 0x01000000


@functools.cache
def _swift_libraries() -> list[str]:
    """Where a linker finds what compiled Swift asks it for."""
    def said(*what: str) -> str:
        return subprocess.run(["xcrun", "--sdk", "macosx", *what], capture_output=True, text=True, check=True).stdout.strip()
    toolchain = Path(said("--find", "swiftc")).parents[1]
    return ["-L", f"{said('--show-sdk-path')}/usr/lib/swift", "-L", f"{toolchain}/lib/swift/macosx"]


def swift_module(at: Path, name: str, sources: list[Path], arch: str = "arm64", catalyst: bool = False) -> list[str]:
    """Some of the add-on's Swift for a Mac, compiled as tweak/Makefile has it
    compiled for a device, into `at`. What an Objective-C compiler is to be given
    to have it too, and its header, <name>-Swift.h. `catalyst` is a Mac with UIKit."""
    target, ours = ["-target", f"{arch}-apple-macos13.0"], []
    if catalyst:
        sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
        target = ["-target", f"{arch}-apple-ios17.0-macabi"]
        ours = [f"{sdk}/System/iOSSupport/System/Library/Frameworks"]
    r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", *target, *(w for f in ours for w in ("-Fsystem", f)),
                        "-swift-version", "5", "-O", "-wmo", "-parse-as-library", "-warnings-as-errors", "-module-name", name,
                        "-module-cache-path", str(ROOT / "build/swift-module-cache"), "-emit-module-path",
                        f"{at}/{name}.swiftmodule", "-emit-objc-header-path", f"{at}/{name}-Swift.h", "-c",
                        *map(str, sources), "-o", f"{at}/{name}.o"], capture_output=True, text=True, timeout=600)
    check(f"the Swift of it builds, {arch}", (r.returncode, r.stderr), (0, ""))
    return [*target, *(w for f in ours for w in ("-iframework", f)), "-I", str(at), f"{at}/{name}.o", *_swift_libraries()]


def _swift_of(part: str) -> list[Path]:
    """The Swift files tweak/Makefile makes one of the package's parts of."""
    said = dict(re.findall(r"(?m)^([\w-]+) = (.*)$", (ROOT / "tweak/Makefile").read_text().replace("\\\n", " ")))
    words = said[f"{part}_FILES"].replace("$(BUNDLE_SOURCES)", said["BUNDLE_SOURCES"])
    words = re.sub(r"\$\(addprefix ([^,]+),([^)]*)\)", lambda m: " ".join(m[1] + w for w in m[2].split()), words)
    return [ROOT / "tweak" / w for w in words.split() if w.endswith(".swift")]


def _thin(cpu: int) -> bytes:
    """A Mach-O header of one architecture, and something after it to tell the file by."""
    magic = 0xFEEDFACF if cpu & 0x01000000 else 0xFEEDFACE
    return struct.pack("<7I", magic, cpu, 9, 2, 0, 0, 0) + b"the app's own code" * 40


def _fat(*cpus: int) -> bytes:
    head = struct.pack(">2I", 0xCAFEBABE, len(cpus))
    slices = b""
    for i, cpu in enumerate(cpus):
        one = _thin(cpu)
        head += struct.pack(">5I", cpu, 9, 4096 * (i + 1), len(one), 12)
        slices += one.ljust(4096, b"\0")
    return head.ljust(4096, b"\0") + slices


def _signed(entitlements: dict[str, object] | bytes, cpu: int = _ARM) -> bytes:
    """A Mach-O of one architecture with a signature that says it is entitled to this."""
    said = entitlements if isinstance(entitlements, bytes) else plistlib.dumps(entitlements)
    blob = struct.pack(">2I", 0xFADE7171, 8 + len(said)) + said
    directory = struct.pack(">2I", 0xFADE0C02, 16) + b"the pages"[:8]
    signature = struct.pack(">3I4I", 0xFADE0CC0, 28 + len(directory) + len(blob), 2, 0, 28, 5, 28 + len(directory))
    head = struct.pack("<7I", 0xFEEDFACE, cpu, 9, 2, 2, 40, 0) + struct.pack("<6I", 0x1B, 24, 1, 2, 3, 4)
    head += struct.pack("<4I", 0x1D, 16, 512, len(signature + directory + blob))
    return head.ljust(512, b"\0") + signature + directory + blob


def _files(at: Path) -> dict[str, bytes]:
    return {str(p.relative_to(at)): p.read_bytes() for p in sorted(at.rglob("*")) if p.is_file()}


def _app(at: Path, code: bytes, **info: object) -> Path:
    """An app as one of 2011 was laid out, with a language by the name it had until 2010."""
    at.mkdir(parents=True)
    (at / "Old Game").write_bytes(code)
    (at / "SC_Info").mkdir()
    (at / "SC_Info/Old Game.sinf").write_bytes(b"whose it is")
    for name in ("Icon.png", "Icon@2x.png", "Icon-72.png", "Icon-large-banner.png", "title.png"):
        (at / name).write_bytes(b"the app's " + name.encode())
    (at / "ja.lproj").mkdir()
    (at / "ja.lproj/InfoPlist.strings").write_bytes(plistlib.dumps({"CFBundleDisplayName": "昔のゲーム"}))
    (at / "Japanese.lproj").mkdir()
    (at / "Japanese.lproj/InfoPlist.strings").write_bytes(plistlib.dumps(
        {"CFBundleDisplayName": "もっと昔のゲーム", "NSContactsUsageDescription": "友だちを探します"}))
    (at / "French.lproj").mkdir()
    (at / "French.lproj/InfoPlist.strings").write_bytes(plistlib.dumps(
        {"CFBundleDisplayName": "Vieux jeu", "NSLocationUsageDescription": "Pour trouver des joueurs"}))
    (at / "Settings.bundle").mkdir()
    (at / "Settings.bundle/Root.plist").write_bytes(b"the app's page")
    (at / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.example.oldgame", "CFBundleName": "Old Game", "CFBundleVersion": "1.2",
        "CFBundleExecutable": "Old Game", "MinimumOSVersion": "3.1", "CFBundleIconFiles": ["Icon.png", "Icon-72.png"],
        "CFBundleURLTypes": [{"CFBundleURLSchemes": ["oldgame"]}], "UIRequiredDeviceCapabilities": ["armv7"],
        "UISupportedExternalAccessoryProtocols": ["com.example.pad"],
        "NSLocationUsageDescription": "To find players near you",
        "NSPhotoLibraryUsageDescription": "To put you in the picture", **info}))
    return at


@functools.cache
def _executable() -> bytes:
    """An arm64 executable for an iPhone, as small as one is, in the place of
    the one that loads the host."""
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "main.c").write_text("int main(void) { return 32; }\n")
        subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-arch", "arm64", "-miphoneos-version-min=16.0",
                        f"{tmp}/main.c", "-o", f"{tmp}/ios32"], check=True, capture_output=True, timeout=120)
        return (Path(tmp) / "ios32").read_bytes()


def _program(code: bytes) -> bytes:
    """What of an arm64 executable is not about its signature: the bytes from
    its first section to the signature, or to the end where it has none."""
    commands, at, end, starts = struct.unpack_from("<I", code, 16)[0], 32, len(code), []
    for _ in range(commands):
        cmd, length, offset = struct.unpack_from("<3I", code, at)
        if cmd == 0x1d:  # LC_CODE_SIGNATURE
            end = offset
        elif cmd == 0x19:  # LC_SEGMENT_64
            sections = struct.unpack_from("<I", code, at + 64)[0]
            starts += [struct.unpack_from("<I", code, at + 72 + 80 * i + 48)[0] for i in range(sections)]
        at += length
    return code[min(s for s in starts if s):end]


def _host(at: Path) -> Path:
    """The host as the add-on's package has it: a library, what goes with it,
    and the program each app is given."""
    at.mkdir(parents=True)
    (at / "ios32").write_bytes(b"the host itself")
    (at / "standalone-start").write_bytes(_executable())
    (at / "libxml2.guestlib").write_bytes(b"the host's library")
    (at / "Icon.png").write_bytes(b"the host's icon")
    for language, name in (("ja", "Purple Emu"), ("en", "Purple Emu")):
        (at / f"{language}.lproj").mkdir()
        (at / f"{language}.lproj/InfoPlist.strings").write_bytes(plistlib.dumps(
            {"CFBundleDisplayName": name, "NSCameraUsageDescription": f"camera, {language}"}))
        (at / f"{language}.lproj/Localizable.strings").write_bytes(b"the host's words")
    (at / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "jp.example.host", "CFBundleName": "ios32", "CFBundleDisplayName": "Purple Emu",
        "CFBundleVersion": "7", "CFBundleExecutable": "ios32", "MinimumOSVersion": "16.0",
        "UIFileSharingEnabled": True, "UIRequiredDeviceCapabilities": ["arm64"],
        "CFBundleDocumentTypes": [{"CFBundleTypeName": "ipa"}],
        "NSCameraUsageDescription": "camera", "NSLocationUsageDescription": "location"}))
    return at


def _made(app: Path, host: Path, bundles: Path) -> tuple[int, str]:
    bundles.mkdir(exist_ok=True)
    r = subprocess.run([str(STANDALONE), str(app), str(host), str(bundles)], capture_output=True, text=True, timeout=60)
    return r.returncode, r.stderr


def _stats(at: Path) -> dict[str, tuple[int, int, int, int]]:
    """What tells a file that was written, moved, given away or added to from one nobody touched."""
    return {str(p.relative_to(at.parent)): (s.st_ino, s.st_mtime_ns, s.st_ctime_ns, s.st_mode)
            for p in (at, *at.rglob("*")) for s in [p.lstat()]}


@tier("mac")
def check_a_standalone_app_leaves_the_app_as_it_was_shipped() -> None:
    """build/standalone makes a bundle of the host and of what the system reads
    of an app, in a directory of the add-on's, and does nothing to the app or to
    the container it is in.

    Nothing of the app may change: iOS decrypts a page of it by its place in
    the file and by the SC_Info beside it, the app reads its own bundle, and a
    person who takes the add-on away has the app the store gave them. And
    nothing of the host's may pass for the app's: its name, its document types,
    or file sharing, which would show Documents the app never offered.
    """
    print("\na standalone app leaves the app as it was shipped")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        app, host = _app(t / "Container/Old Game.app", _thin(_ARM)), _host(t / "host.app")
        (t / "Container/BundleMetadata.plist").write_bytes(b"the installer's")
        out = t / "Bundles/com.example.oldgame/Old Game.app"
        was = _files(app), _stats(app.parent)
        check("it is made", _made(app, host, t / "Bundles"), (0, ""))
        check("the app is not written to, moved, or given a file, and neither is its container",
              (len(was[0]), (_files(app), _stats(app.parent)) == was), (12, True))
        check("the bundle is in the add-on's directory, under the app's identifier, and there is nothing else",
              [str(p.relative_to(t / "Bundles")) for p in sorted((t / "Bundles").rglob("*"))][:2] +
              [p.name for p in out.parent.iterdir()],
              ["com.example.oldgame", "com.example.oldgame/Old Game.app", "Old Game.app"])
        check("its page in the Settings app is where that looks for one",
              (out / "Settings.bundle/Root.plist").read_bytes(), b"the app's page")
        check("the executable the system starts is the one that loads the host, but for its signature",
              _program((out / "ios32").read_bytes()) == _program(_executable()), True)
        check("and nothing else of the host's is in it, which is the device's own and not the app's",
              sorted(_files(out)),
              ["Icon-72.png", "Icon.png", "Icon@2x.png", "Info.plist", "Settings.bundle/Root.plist",
               "en.lproj/InfoPlist.strings", "fr.lproj/InfoPlist.strings", "ios32", "ja.lproj/InfoPlist.strings"])
        info = plistlib.loads((out / "Info.plist").read_bytes())
        check("the identity is the app's",
              [info.get(k) for k in ("CFBundleIdentifier", "CFBundleName", "CFBundleVersion", "CFBundleURLTypes",
                                     "UISupportedExternalAccessoryProtocols")],
              ["com.example.oldgame", "Old Game", "1.2", [{"CFBundleURLSchemes": ["oldgame"]}],
               ["com.example.pad"]])
        check("it says where the app is, which is all the host has to find it by", info.get("PurpleAddonApp"), str(app))
        check("what the system runs it by is the host's",
              [info.get(k) for k in ("CFBundleExecutable", "MinimumOSVersion", "UIRequiredDeviceCapabilities")],
              ["ios32", "16.0", ["arm64"]])
        check("what the app does not say is not said for it",
              [k for k in ("CFBundleDisplayName", "UIFileSharingEnabled", "CFBundleDocumentTypes") if k in info], [])
        check("a permission is asked for in the app's words, those of the key before it among them, and in the "
              "add-on's where it has none",
              [info[f"NS{what}UsageDescription"] for what in
               ("Location", "LocationWhenInUse", "Camera", "PhotoLibrary", "PhotoLibraryAdd")],
              ["To find players near you"] * 2 + ["This app is trying to use the camera.", "To put you in the picture",
                                                  "To put you in the picture"])
        check("the icons are the app's, and only they are copied out",
              [(n, (out / n).read_bytes()) for n in sorted(p.name for p in out.glob("*.png"))],
              [(n, b"the app's " + n.encode()) for n in ("Icon-72.png", "Icon.png", "Icon@2x.png")])
        names = {n: plistlib.loads((out / f"{n}.lproj/InfoPlist.strings").read_bytes()) for n in ("ja", "en", "fr")}
        check("a language's name is the app's, never the host's, and one that goes by two is one",
              {n: names[n].get("CFBundleDisplayName") for n in names}, {"ja": "昔のゲーム", "en": None, "fr": "Vieux jeu"})
        check("...and what it is asked in: the app's words in that language, then the app's in any, then the add-on's",
              {n: [names[n].get(f"NS{what}UsageDescription") for what in ("Contacts", "LocationWhenInUse", "PhotoLibrary",
                                                                          "Camera")] for n in names},
              {"ja": ["友だちを探します", "To find players near you", "To put you in the picture",
                      "このアプリが、カメラを使用しようとしています。"],
               "en": ["This app is trying to use your contacts.", "To find players near you", "To put you in the picture",
                      "This app is trying to use the camera."],
               "fr": [None, "Pour trouver des joueurs", "To put you in the picture", None]})
        # A process that asks for what its Info.plist has no words for is ended, so none of the host's is left out.
        hosts = plistlib.loads((ROOT / "ios32/Info.plist").read_bytes()).keys() | set(re.findall(
            r"INFOPLIST_KEY_(NS\w+UsageDescription)", (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()))
        words = {k for k in hosts if k.endswith("UsageDescription")}
        check("...for everything the launcher asks, and in both languages everywhere",
              (sorted(words - info.keys()), len(words) >= 6,
               [n for n in ("ja", "en") for k in words if not names[n].get(k)]), ([], True, []))
        silent = _app(t / "silent/Old Game.app", _thin(_ARM), CFBundleIdentifier="com.example.silent", NSPhotoLibraryUsageDescription="")
        check("one is made of an app that says nothing of pictures", _made(silent, host, t / "Bundles"), (0, ""))
        said = plistlib.loads((t / "Bundles/com.example.silent/Old Game.app/ja.lproj/InfoPlist.strings").read_bytes())
        check("...which is not asked to save one in the words for looking at them",
              [said[f"NSPhotoLibrary{what}UsageDescription"] for what in ("", "Add")],
              ["このアプリが、写真ライブラリを使用しようとしています。", "このアプリが、写真ライブラリに画像を保存しようとしています。"])


@tier("mac")
def check_a_standalone_app_is_made_of_a_32_bit_app_alone() -> None:
    """An app with a 64-bit slice is iOS's to run. Where none is made, for that
    or because it cannot be, nothing is left: a bundle that is there is taken
    for the app."""
    print("\na standalone app is made of a 32-bit app alone")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host = _host(t / "host.app")
        got = {}
        for name, code in (("armv7", _thin(_ARM)), ("armv6 and armv7", _fat(_ARM, _ARM)), ("arm64", _thin(_ARM64)),
                           ("armv7 and arm64", _fat(_ARM, _ARM64)), ("no program", b"#!/bin/sh\n")):
            app, bundles = _app(t / name / "Old Game.app", code), t / f"{name}, bundles"
            got[name] = (_made(app, host, bundles)[0], [p.name for p in bundles.iterdir()])
        one, none = ["com.example.oldgame"], list[str]()
        check("one with a 32-bit executable alone", got,
              {"armv7": (0, one), "armv6 and armv7": (0, one), "arm64": (3, none), "armv7 and arm64": (3, none),
               "no program": (3, none)})
        # It is the name of a directory installd makes, and what a package says of itself.
        for name in ("../elsewhere", "..", ".hidden", "a/b", ""):
            app, bundles = _app(t / "Named/Old Game.app", _thin(_ARM), CFBundleIdentifier=name), t / "Named, bundles"
            got[name] = (_made(app, host, bundles)[0], [p.name for p in bundles.iterdir()])
            shutil.rmtree(app)
        check("nor of one whose identifier would put it elsewhere",
              {n: got[n] for n in ("../elsewhere", "..", ".hidden", "a/b", "")},
              dict.fromkeys(("../elsewhere", "..", ".hidden", "a/b", ""), (2, none)))
        # A host whose executable is none: found out only as it is signed, all else being there.
        (host / "standalone-start").write_bytes(b"not an executable")
        app, bundles = _app(t / "Other/Old Game.app", _thin(_ARM)), t / "Other, bundles"
        was = _stats(app)
        check("nor is there half of one with a host that cannot be signed, and the app is as it was",
              (_made(app, host, bundles)[0], [p.name for p in bundles.iterdir()], _stats(app) == was), (5, none, True))


@tier("mac")
def check_a_standalone_app_is_signed_for_itself() -> None:
    """The system takes who a process is from the entitlements in its
    signature, so the program is signed over for each app it is started as, by
    code of our own: a device has no codesign. The Mac has one, and it is asked
    whether what was made is a signature, and what it says.

    A process may read its own bundle and no other, so where the app is goes
    into the signature too: that directory, by the path the kernel has for it,
    and no other app's. And the bundle is not where the system installs apps, so
    it has to ask for what one there is given, a container."""
    print("\na standalone app is signed for itself")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "private").mkdir()
        (t / "var").symlink_to("private")
        app, host = _app(t / "var/Old Game.app", _thin(_ARM)), _host(t / "host.app")
        check("it is made", _made(app, host, t / "Bundles"), (0, ""))
        exe = t / "Bundles/com.example.oldgame/Old Game.app/ios32"

        def codesign(*args: str) -> subprocess.CompletedProcess[bytes]:
            return subprocess.run(["codesign", *args], capture_output=True, timeout=60)
        # By itself, out of the bundle: what the bundle holds is not in the seal.
        alone = t / "alone"
        alone.write_bytes(exe.read_bytes())
        check("codesign takes the signature for a whole one", codesign("-v", "--strict", str(alone)).returncode, 0)
        told = codesign("-dvvv", str(alone)).stderr.decode()
        check("it is ad hoc and the app's",
              [w in told for w in ("Identifier=com.example.oldgame\n", "Signature=adhoc\n", "TeamIdentifier=not set\n")],
              [True] * 3)
        copies = "/private/var/mobile/Library/Caches/jp.i4m1k0su.purple-addon.com.example.oldgame"
        want = {"application-identifier": "com.example.oldgame", "dynamic-codesigning": True, "get-task-allow": True,
                "com.apple.developer.kernel.extended-virtual-addressing": True,
                "com.apple.developer.game-center": True,
                "com.apple.developer.networking.multicast": True,
                "com.apple.private.security.container-required": True,
                "com.apple.security.exception.shared-preference.read-only": ["jp.i4m1k0su.purple-addon"],
                "com.apple.security.exception.files.absolute-path.read-only": [f"{(t / 'private').resolve()}/"],
                # The copy of its program, which the system could not read in the app's container.
                "com.apple.security.exception.files.absolute-path.read-write": [copies, f"{copies}/"]}
        xml = codesign("-d", "--entitlements", "-", "--xml", str(alone)).stdout
        check("the entitlements are the app's, where it is, and what the host needs", plistlib.loads(xml), want)
        # codesign's own, of the same entitlements, to hold the DER ones to.
        (t / "ent.plist").write_bytes(xml)
        theirs = t / "theirs"
        theirs.write_bytes(_executable())
        made = codesign("-f", "-s", "-", "-i", "com.example.oldgame", "--entitlements", str(t / "ent.plist"),
                        "--generate-entitlement-der", str(theirs))
        ders = [_blob(p.read_bytes(), 0xfade7172) for p in (alone, theirs)]
        check("...and in the form iOS 15 and later read, are byte for byte what codesign makes of them",
              (made.returncode, len(ders[1]) > 100, ders[0] == ders[1]), (0, True, True))
        changed = bytearray(alone.read_bytes())
        changed[len(changed) // 4] ^= 1
        alone.write_bytes(changed)
        check("a byte changed after it, and it is a signature no more",
              codesign("-v", "--strict", str(alone)).returncode != 0, True)


_BROKEN_DRIVER = r"""// Written by tests/checks/standalone.py: all that reads what comes with an app,
// over files that are wrong at random. main.swift <directory>, in which are the
// seeds and the host.
import Foundation
import MachO

/// The same numbers each time.
struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
var dice = Dice(state: 32)
func roll(_ range: Range<Int>) -> Int { .random(in: range, using: &dice) }
func one<T>(_ all: [T]) -> T { all[roll(0..<all.count)] }

/// A file cut short, or with a byte or a number of it another.
func wrong(_ data: Data) -> Data {
    var bytes = [UInt8](data)
    for _ in 0...roll(0..<4) where bytes.count > 8 {
        let place = roll(0..<min(bytes.count, one([64, 2048, .max])) - 3)
        switch roll(0..<8) {
        case 0: bytes.removeLast(roll(0..<bytes.count))
        case 1: bytes[place] = UInt8(roll(0..<256))
        default:
            let size = UInt32(bytes.count)
            let number = one([0, 1, 2, 4, 7, 8, 16, 0x1000, 0x7fff_ffff, 0x8000_0000, 0xffff_fff0, .max,
                              size, size - 8, size + 1])
            withUnsafeBytes(of: roll(0..<2) == 0 ? number : number.bigEndian) {
                bytes.replaceSubrange(place & ~3..<(place & ~3) + 4, with: $0)
            }
        }
    }
    return Data(bytes)
}

/// Anything a property list can say.
func anything(_ depth: Int = 0) -> Any {
    switch roll(0..<(depth < 2 ? 9 : 7)) {
    case 0: return one(["", ".", "..", "/", "a/../b", "Icon", "Icon.png", "Old Game", "@2x.png", "no\0thing",
                        "/\u{301}", "\u{301}.png"])
    case 1: return String(repeating: one(["x", "\u{3099}", "/"]), count: one([1, 255, 256, 5000]))
    case 2: return NSString(characters: [0xd800, 0x41], length: 2)
    case 3: return one([0, -1, 1.5, true, Int.max] as [any Sendable])
    case 4: return Date(timeIntervalSince1970: 0)
    case 5: return Data([0, 1])
    case 6: return "com.example.oldgame"
    case 7: return (0..<roll(0..<4)).map { _ in anything(depth + 1) }
    default:
        let keys = ["CFBundlePrimaryIcon", "CFBundleIconFiles", "x"]
        return Dictionary(keys.map { ($0, anything(depth + 1)) }) { $1 }
    }
}
func list(_ said: [String: Any]) -> Data {
    // XML has no way to say some of it.
    let formats: [PropertyListSerialization.PropertyListFormat] = roll(0..<2) == 0 ? [.xml, .binary] : [.binary]
    return formats.lazy
        .compactMap { try? PropertyListSerialization.data(fromPropertyList: said, format: $0, options: 0) }.first!
}

let files = FileManager.default
let here = CommandLine.arguments[1]
func at(_ path: String) -> String { here.appending(component: path) }
func read(_ path: String) -> Data { files.contents(atPath: at(path))! }
func write(_ data: Data, _ path: String) { files.createFile(atPath: at(path), contents: data) }

func tried(_ what: String, _ rounds: Int, _ body: () throws -> Bool) {
    // Said first, for one that ends the process.
    print("\(what):", terminator: " ")
    fflush(stdout)
    dice = Dice(state: 32)
    var good = 0
    for _ in 0..<rounds where (try? body()) == true { good += 1 }
    print("\(rounds) read, some \(good > 0 ? "good" : "never good") and some \(good < rounds ? "not" : "never not")")
}

let app = at("UUID/Old Game.app"), host = at("host.app"), bundles = at("Bundles")
let seeds = files.names(in: at("seeds")).sorted().map { read("seeds/" + $0) }
let info = NSDictionary(contentsOfFile: app + "/Info.plist") as! [String: Any]
let program = read("host.app/standalone-start")

tried("executables", 4000) {
    write(wrong(one(seeds)), "UUID/Old Game.app/Old Game")
    let shipped = Entitlements(shippedWithExecutableAt: app + "/Old Game")
    _ = try shipped.xml.count + shipped.der.count
    let app = ShippedApp(at: app)
    return app.architecture != nil && app.isThirtyTwoBitOnly
}
write(seeds[0], "UUID/Old Game.app/Old Game")
tried("encrypted executables", 1000) {
    var bytes = wrong(one(seeds))
    write(bytes, "encrypted")
    let file = open(at("encrypted"), O_RDONLY), size = bytes.count
    defer { close(file) }
    return bytes.withUnsafeMutableBytes { bytes in
        guard let start = bytes.baseAddress else { return false }
        return PurpleDecryption(file: file, bytes: start, size: size, remap: { _, _, _, _, _ in 0 }, patience: 60,
                                copies: at("copies")).slices > 0
    }
}
tried("programs of the host's", 1000) {
    write(wrong(program), "program")
    try sign(executableAt: at("program"), as: "com.example.oldgame", entitledTo: ["get-task-allow": .flag(true)])
    return true
}
tried("Info.plists", 500) {
    var said = info
    for _ in 0...roll(0..<4) { said[one(Array(info.keys).sorted() + ["CFBundleIcons", "CFBundleIconFile"])] = anything() }
    write(roll(0..<4) == 0 ? wrong(list(info)) : list(said), "UUID/Old Game.app/Info.plist")
    try? files.removeItem(atPath: bundles)
    try files.createDirectory(atPath: bundles, withIntermediateDirectories: false)
    let app = ShippedApp(at: app)
    guard let bundle = StandaloneBundle(of: app, in: bundles) else { return false }
    try bundle.make(of: app, host: host)
    return bundle.isOf(app)
}
tried("bundles", 1000) {
    try? files.createDirectory(atPath: bundles + "/one/One.app", withIntermediateDirectories: true)
    write(one([{ wrong(list(info)) }, { list(["PurpleAddonApp": anything()]) }])(), "Bundles/one/One.app/Info.plist")
    _ = StandaloneBundle.sweep(bundles)
    return StandaloneBundle(at: bundles + "/one/One.app").guest != nil
}
try? files.createDirectory(atPath: at("tweaks"), withIntermediateDirectories: false)
write(seeds[0], "tweaks/One.dylib")
tried("tweaks", 1000) {
    var filter = [String: Any]()
    for _ in 0...2 { filter[one(["Bundles", "Executables", "Classes", "CoreFoundationVersion", "Mode"])] = anything() }
    write(list(["Filter": roll(0..<9) == 0 ? anything() : filter]), "tweaks/One.plist")
    return !PurpleTweaks.installed(in: at("tweaks"), identifier: "com.example.oldgame", executable: "Old Game",
                                   say: { _ in }).isEmpty
}

// What an app calls itself is never another place.
for name in ["com.example.\u{30b2}", "\u{301}x", "..", ".hidden", "a/../../b", "/\u{301}../b", "a\0b", "a:b", "",
             String(repeating: "x", count: 256)] {
    write(list(info.merging(["CFBundleIdentifier": name]) { $1 }), "UUID/Old Game.app/Info.plist")
    try? files.removeItem(atPath: bundles)
    try files.createDirectory(atPath: bundles, withIntermediateDirectories: false)
    let app = ShippedApp(at: app)
    try? StandaloneBundle(of: app, in: bundles)?.make(of: app, host: host)
    let made = files.names(in: bundles)
    print("called \(name.debugDescription.prefix(24)):", made.isEmpty ? "none" : made == [name] ? "its own" : "another")
}
"""


@tier("mac")
def check_a_broken_app_ends_nothing_that_reads_it() -> None:
    """What reads an app is loaded into installd, or is root's as the package is
    installed, or is the host: a crash there is the device's installer that is gone,
    each time it comes to that app. The files are made of good ones, by dice that
    fall the same each time, and some of what is read has to be good still, or
    nothing past the first header was."""
    print("\na broken app ends nothing that reads it")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        team = "ABCDE12345"
        signed = _signed({"application-identifier": f"{team}.com.example.oldgame",
                          "keychain-access-groups": [f"{team}.shared"],
                          "com.apple.security.application-groups": ["group.com.example"]})
        both = struct.pack(">12I", 0xCAFEBABE, 2, _ARM, 6, 4096, 684, 12, _ARM, 9, 8192, len(signed), 12)
        both = both.ljust(4096, b"\0") + _thin(_ARM).ljust(4096, b"\0") + signed
        # The second slice of this one is read by a copy of the file.
        first, second = _encrypted(_ARM, 6, 0x6000)[0].ljust(0x8000, b"\0"), _encrypted(_ARM, 9, 0x4000)[0]
        old = struct.pack(">12I", 0xCAFEBABE, 2, _ARM, 6, 0x1000, 0x8000, 12, _ARM, 9, 0x9000, len(second), 12)
        old = old.ljust(0x1000, b"\0") + first + second
        (t / "seeds").mkdir()
        for i, seed in enumerate((_thin(_ARM), _fat(_ARM, _ARM64), signed, both, second, old)):
            (t / f"seeds/{i}").write_bytes(seed)
        _app(t / "UUID/Old Game.app", _thin(_ARM))
        _host(t / "host.app")
        (t / "main.swift").write_text(_BROKEN_DRIVER)
        parts = sorted({*_swift_of("purple-addon-standalone"),
                        *(ROOT / "tweak/standalone" / n for n in ("Decryption.swift", "Tweaks.swift"))} -
                       {ROOT / "tweak/standalone/main.swift"})
        built = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", "-O", "-module-cache-path",
                                str(ROOT / "build/swift-module-cache"), "-o", f"{t}/broken", f"{t}/main.swift",
                                *map(str, parts)], capture_output=True, text=True, timeout=600)
        check("the driver builds", (built.returncode, built.stderr), (0, ""))
        there = {p.name for p in t.iterdir()} | {"Bundles", "encrypted", "program", "tweaks"}
        ran = subprocess.run([f"{t}/broken", str(t)], capture_output=True, text=True, timeout=600)
        said = dict(line.split(": ", 1) for line in ran.stdout.splitlines())
        check("the reader is there after each", (ran.returncode, {k: v for k, v in said.items() if "called" not in k}),
              (0, {what: f"{n} read, some good and some not" for what, n in (
                  ("executables", 4000), ("encrypted executables", 1000), ("programs of the host's", 1000),
                  ("Info.plists", 500), ("bundles", 1000), ("tweaks", 1000))}))
        check("an app has a directory of the name it says, or none where that is another place or no name",
              [v for k, v in said.items() if k.startswith("called ")],
              ["its own", "its own", "none", "none", "none", "none", "none", "its own", "none", "none"])
        check("and nothing is put anywhere else",
              ({p.name for p in t.iterdir()}, [p.name for p in (t / "UUID").iterdir()]), (there, ["Old Game.app"]))


def _blob(code: bytes, magic: int) -> bytes:
    """The blob of a signature with this magic, whole."""
    at = code.index(struct.pack(">I", magic))
    return code[at:at + struct.unpack_from(">I", code, at + 4)[0]]


# What says of a bundle that the system was told of it as it is, and where it then was: on its directory.
_TOLD = "jp.i4m1k0su.purple-addon.told"


def _told(bundle: Path) -> str | None:
    r = subprocess.run(["xattr", "-p", _TOLD, str(bundle)], capture_output=True, text=True)
    return r.stdout.removesuffix("\n") if r.returncode == 0 else None


@tier("mac")
def check_an_installed_app_is_brought_up_to_the_host() -> None:
    """The host is the package's, once, so that a new one is every installed
    app's as it is put there. What the bundle of an app has of it -- the
    Info.plist, the words, the program -- is made again where it is as the
    package is installed (layout/DEBIAN/postinst). An app that had to be
    installed again would lose its saves with it."""
    print("\nan installed app is brought up to the host")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host, apps, bundles = _host(t / "host.app"), t / "Application", t / "Bundles"
        for name in ("old", "new", "gone"):
            app = _app(apps / name / "Old Game.app", _thin(_ARM), CFBundleIdentifier=f"com.example.{name}")
            check(f"one is made, {name}", _made(app, host, bundles), (0, ""))
        shutil.rmtree(apps / "gone")
        old, new = (bundles / f"com.example.{n}/Old Game.app" for n in ("old", "new"))
        want = _files(new)
        (old / "ios32").write_bytes(b"the program of an earlier package")
        info = plistlib.loads((old / "Info.plist").read_bytes())
        (old / "Info.plist").write_bytes(plistlib.dumps({**info, "MinimumOSVersion": "15.0"}))
        (old / "en.lproj/InfoPlist.strings").unlink()
        for one in (old, new):
            subprocess.run(["xattr", "-w", _TOLD, str(one.resolve()), str(one)], check=True)
        untouched = {n: _stats(bundles / f"com.example.{n}") for n in ("new", "gone")}
        installed = _stats(apps)

        def refresh() -> tuple[int, str, str]:
            r = subprocess.run([str(STANDALONE), "--refresh", str(host), str(bundles)], capture_output=True, text=True)
            return r.returncode, r.stdout, r.stderr
        # As postinst has it done, by the tool of the package, which finds both itself.
        (t / "jb/Library/PurpleAddon").mkdir(parents=True)
        (t / "jb/Library/PurpleAddon/ios32.app").symlink_to(host)
        (t / "jb/var/mobile/Library").mkdir(parents=True)
        (t / "jb/var/mobile/Library/PurpleAddon").symlink_to(bundles)
        _rootless_h(t / "include", 'getenv("JAILBREAK")')
        flags = re.findall(r"(?m)^purple-addon-standalone_SWIFTFLAGS = (.*)$", (ROOT / "tweak/Makefile").read_text())
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", "-O", *flags[0].split(),
                            "-module-cache-path", str(ROOT / "build/swift-module-cache"), "-import-objc-header",
                            str(ROOT / "tweak/standalone/rootpath.h"), "-I", f"{t}/include", "-o", f"{t}/packaged",
                            *(word for flag in _flags_of("rootless") for word in ("-Xcc", flag)),
                            *map(str, _swift_of("purple-addon-standalone"))], capture_output=True, text=True, timeout=300)
        check("the package's tool builds", (r.returncode, r.stderr), (0, ""))
        r = subprocess.run([f"{t}/packaged", "--refresh"], capture_output=True, text=True, timeout=60,
                           env={**os.environ, "JAILBREAK": f"{t}/jb"})
        check("each is, and is counted", (r.returncode, r.stdout, r.stderr),
              (0, "Purple Addon: 2 of 2 installed 32-bit apps are up to date\n", ""))
        read = {n: (old / n).exists() and plistlib.loads((old / n).read_bytes()) for n in
                ("Info.plist", "en.lproj/InfoPlist.strings")}
        check("one of an earlier package is what this one makes",
              (read, _program((old / "ios32").read_bytes()) == _program(want["ios32"])),
              ({"Info.plist": info, "en.lproj/InfoPlist.strings": plistlib.loads(want["en.lproj/InfoPlist.strings"])},
               True))
        check("no app is touched, and nothing is left", (_stats(apps) == installed, sorted(_files(old)) == sorted(want)),
              (True, True))
        check("the system is to be told of the one that changed, and not of the other", (_told(old), _told(new)),
              (None, str(new.resolve())))
        # But for the directory the program is made in, to be compared with the one that is there.
        now = {n: _stats(bundles / f"com.example.{n}") for n in untouched}
        check("one that is up to date is not written, nor one whose app is gone",
              {n: sorted(k for k in now[n].keys() | untouched[n].keys() if now[n].get(k) != untouched[n].get(k))
               for n in now}, {"new": ["com.example.new/Old Game.app"], "gone": []})
        (host / "standalone-start").write_bytes(b"not an executable")
        code, said, why = refresh()
        check("with a host that cannot be signed each is what it was, and it is said",
              (code, said, why.count("error: Old Game.app: "), _files(new) == want),
              (1, "Purple Addon: 0 of 2 installed 32-bit apps are up to date\n", 2, True))
    # Its paths are check_a_file_of_the_jailbreaks_is_where_its_kind_has_it's.
    script = (ROOT / "tweak/layout/DEBIAN/postinst").read_text()
    check("the package makes the directory installd is to have them in, and gives it that",
          'mkdir -p "$bundles" && chown _installd:_installd "$bundles" && chmod 755 "$bundles"\n' in script, True)
    check("...and has it done, before installd starts again with this one in it",
          0 < script.find("mkdir -p") < script.find("/usr/libexec/purple-addon-standalone --refresh\n")
          < script.find("killall installd") < script.find("launchctl kickstart system/com.apple.mobile.installd"), True)


# rootless.h, as Theos and roothide's Theos have it for a package of each kind, but for what a
# device says: which is where the files are, and not always by the way the package put them.
_ROOTLESS_H = {
    "rootful": ("", "", "says"),
    "rootless": ("/var/jb", "/private/preboot/1234/jb", "says"),
    "a rootless one that says the link": ("/var/jb", "/var/jb", "says"),
    "roothide": ("", "/var/containers/Bundle/Application/.jbroot-0123456789ABCDEF", "jbroot"),
}

_PLACES = r"""// Written by tests/checks/standalone.py: where the add-on looks for what is the jailbreak's.
#import <Foundation/Foundation.h>
#import "rootpath.h"
%s
int main(void) {
    @autoreleasepool {
        printf("%%s\n%%s\n%%s\n", PURPLE_HOST_APP.UTF8String, PURPLE_BUNDLES.UTF8String, PurpleRootPath("/a/file"));
    }
    return 0;
}
"""


def _flags_of(kind: str) -> list[str]:
    """What tweak/Makefile has every part of a package for that kind of jailbreak compiled with, beside Theos's own."""
    lines = re.findall(r"(?m)^(?:PURPLE_BUNDLES|ADDITIONAL_CFLAGS) :?= .*$", (ROOT / "tweak/Makefile").read_text())
    said = ["said:", "\t@printf '%s\\n' $(ADDITIONAL_CFLAGS)", ""]
    return subprocess.run(["make", "-f", "-", "said"], input="\n".join([*lines, *said]), capture_output=True, text=True,
                          timeout=60, check=True, env={"PATH": "/usr/bin:/bin", "THEOS_PACKAGE_SCHEME":
                                                       kind if kind in ("rootless", "roothide") else ""}).stdout.splitlines()


def _rootless_h(at: Path, root: str, name: str = "says") -> None:
    """A rootless.h by which the jailbreak's files are in `root`: a C expression, asked by a function of that name."""
    at.mkdir(exist_ok=True)
    (at / "rootless.h").write_text(f"""#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
static inline const char *_Nullable {name}C(const char *_Nullable path) {{
    static char found[PATH_MAX];
    snprintf(found, sizeof found, "%s%s", {root}, path);
    return found;
}}
#ifdef __OBJC__
#import <Foundation/Foundation.h>
static inline NSString *_Nonnull {name}NS(NSString *_Nonnull path) {{ return @({name}C(path.UTF8String)); }}
#define ROOT_PATH_NS(path) {name}NS(path)
#endif
#define ROOT_PATH(path) {name}C(path)
""")


@tier("mac")
def check_a_file_of_the_jailbreaks_is_where_its_kind_has_it() -> None:
    """A rootful jailbreak has its files among the system's, a rootless one under
    /var/jb, and roothide in a directory whose name is another each time. The
    add-on spelled /var/jb out, and was for the second alone. Theos's ROOT_PATH
    is asked now, but for the way installd finds a bundle by: with a rootless
    one that is by the link, and the macro can answer where the link leads."""
    print("\na file of the jailbreak's is where its kind has it")
    hook = (ROOT / "tweak/PurpleAddonInstall.x").read_text()
    said = hook[hook.index("#ifndef PURPLE_HOST_APP\n"):hook.index("// ...and where the system has the apps.\n")]
    got = {}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "main.m").write_text(_PLACES % said)
        for kind, (prefix, root, name) in _ROOTLESS_H.items():
            _rootless_h(t / "include", f'"{root}"', name)
            r = subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-I", f"{t}/include", "-I",
                                str(ROOT / "tweak/standalone"), *_flags_of(kind), f'-DTHEOS_PACKAGE_INSTALL_PREFIX="{prefix}"',
                                "-framework", "Foundation", f"{t}/main.m", "-o", f"{t}/places"],
                               capture_output=True, text=True, timeout=120)
            got[kind] = r.stderr or subprocess.run([f"{t}/places"], capture_output=True, text=True,
                                                   timeout=60).stdout.splitlines()
    check("the host and what else is asked for by the macro's way, and the bundles by one installd finds them by", got,
          {kind: [f"{root}/Library/PurpleAddon/ios32.app", f"{prefix or root}{_bundles_of(kind)}", f"{root}/a/file"]
           for kind, (prefix, root, _) in _ROOTLESS_H.items()})
    # The path of a kind is for Theos to know, and for what tells a person of it.
    spelled = {str(p.relative_to(ROOT)): n for top in ("tweak", "core", "ios32") for p in sorted((ROOT / top).rglob("*"))
               if p.is_file() and p.suffix in (".x", ".c", ".h", ".m", ".mm", ".cpp", ".swift", ".plist", ".entitlements", "")
               and ".theos" not in p.parts
               and (n := len(re.findall("/var/jb", re.sub(r"//.*|(?m:^#(?!!).*)", "", p.read_text(errors="replace")))))}
    check("no part of it spells one out", spelled, {})


@tier("mac")
def check_a_bundle_goes_with_its_app() -> None:
    """The bundle of an app is not in its container, so it is not taken away with
    it. One whose app is gone goes; one whose app cannot be looked for stays, or
    a directory that did not answer would cost every app its icon."""
    print("\na bundle goes with its app")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host, apps, bundles = _host(t / "host.app"), t / "Application", t / "Bundles"

        def sweep() -> tuple[str, list[str]]:
            r = subprocess.run([str(STANDALONE), "--sweep", str(bundles)], capture_output=True, text=True, timeout=60)
            return r.stdout, sorted(p.name for p in bundles.iterdir())
        for name in ("one", "two"):
            app = _app(apps / name / "Old Game.app", _thin(_ARM), CFBundleIdentifier=f"com.example.{name}")
            check(f"one is made, {name}", _made(app, host, bundles), (0, ""))
        (bundles / "notes").mkdir()
        both = ["com.example.one", "com.example.two", "notes"]
        check("none goes while the apps are there", sweep(), ("0\n", both))
        shutil.rmtree(apps / "one")
        check("the one whose app is gone goes, alone", sweep(), ("1\n", both[1:]))
        apps.rename(t / "unseen")
        check("where the apps are not to be seen, none does", sweep(), ("0\n", both[1:]))
        (t / "unseen").rename(apps)
        shutil.rmtree(apps / "two")
        check("the last one goes too", sweep(), ("1\n", ["notes"]))
        # An update: another container, and a name of its own.
        first = _app(apps / "A/Old Game.app", _thin(_ARM))
        check("one is made", _made(first, host, bundles), (0, ""))
        shutil.rmtree(first.parent)
        second = _app(apps / "B/Old Game 2.app", _thin(_ARM))
        broken, own = _host(t / "broken.app"), bundles / "com.example.oldgame"
        (broken / "standalone-start").write_bytes(b"not an executable")
        check("one that cannot be made of it leaves the one there is",
              (_made(second, broken, bundles)[0], [p.name for p in own.iterdir()]), (5, ["Old Game.app"]))
        check("and made of what took its place", _made(second, host, bundles), (0, ""))
        check("there is one, of the app that is there",
              ([p.name for p in own.iterdir()],
               plistlib.loads((own / "Old Game 2.app/Info.plist").read_bytes())["PurpleAddonApp"]),
              (["Old Game 2.app"], str(second.resolve())))


_START_HOST = r"""// Written by tests/checks/standalone.py: a host of the shape the add-on's has.
#import "ios32/host_bundle.h"
@interface Ios32Runtime : NSObject
@end
@implementation Ios32Runtime
@end
#include "hostroot.h"
const char* (*PurpleAddonRootPath)(const char* path) = nullptr;
__attribute__((visibility("default"))) int main(int argc, char** argv) {
    @autoreleasepool {
        printf("%d %s\n", argc, argv[1]);
        printf("%s\n", ios32::hostBundle().bundlePath.lastPathComponent.UTF8String);
        printf("%s\n", [ios32::hostBundle() localizedStringForKey:@"word" value:nil table:nil].UTF8String);
        printf("%d\n", ios32::hostBundle() == NSBundle.mainBundle);
        printf("%s\n", [ios32::hostBundle() pathForResource:@"library" ofType:@"guestlib"].lastPathComponent.UTF8String);
        printf("%s\n", PurpleAddonRootPath ? PurpleAddonRootPath("/a/file") : "nobody has said");
    }
    return 32;
}
"""


@tier("mac")
def check_a_standalone_app_runs_the_devices_host() -> None:
    """The program in an app's bundle loads the host from the add-on's package
    and is its main() from there on. The host's own words and files are then not
    in the main bundle, which is the app's, but beside the library."""
    print("\na standalone app runs the device's host")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host = t / "jb/Library/PurpleAddon/ios32.app"
        (host / "en.lproj").mkdir(parents=True)
        (host / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "jp.example.host",
                                                          "CFBundleExecutable": "ios32"}))
        (host / "en.lproj/Localizable.strings").write_bytes(plistlib.dumps({"word": "the host's word"}))
        (host / "library.guestlib").write_bytes(b"")
        (t / "host.mm").write_text(_START_HOST)

        def clang(*args: str) -> tuple[int, str]:
            r = subprocess.run(["xcrun", "clang++", "-framework", "Foundation", *args], capture_output=True, text=True,
                               timeout=120)
            return r.returncode, r.stderr
        _rootless_h(t / "include", 'getenv("JAILBREAK")')
        swift = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
                                "-warnings-as-errors", "-module-cache-path", str(ROOT / "build/swift-module-cache"),
                                "-import-objc-header", str(ROOT / "tweak/standalone/rootpath.h"), "-I", f"{t}/include",
                                *(word for flag in _flags_of("rootless") for word in ("-Xcc", flag)),
                                str(ROOT / "tweak/standalone/Start.swift"), "-o", f"{t}/start"], capture_output=True,
                               text=True, timeout=300)
        check("both build", (clang("-std=c++17", "-dynamiclib", "-I", str(ROOT / "core/include"), "-I",
                                   str(ROOT / "tweak/standalone"), f"{t}/host.mm", "-o",
                                   f"{host}/ios32"), (swift.returncode, swift.stderr)), ((0, ""), (0, "")))

        def starts(*args: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run([f"{t}/start", *args], capture_output=True, text=True, timeout=60,
                                  env={**os.environ, "JAILBREAK": f"{t}/jb"})
        r = starts("an argument")
        check("the host's main has the process, and what it ends with is the process's",
              (r.returncode, r.stdout.splitlines()[:1]), (32, ["2 an argument"]))
        check("its bundle is the one it was loaded from, with its words and its files, and not the main one",
              r.stdout.splitlines()[1:5], ["ios32.app", "the host's word", "0", "library.guestlib"])
        check("it is told where the jailbreak's files are, which it was built without", r.stdout.splitlines()[5:],
              [f"{t}/jb/a/file"])
        (host / "ios32").unlink()
        r = starts()
        check("without it, that is said", (r.returncode, "PurpleAddon: the host did not load: " in r.stderr), (1, True))
        (t / "none.c").write_text("int none;\n")
        check("one that is no host builds", clang("-x", "c", "-dynamiclib", f"{t}/none.c", "-o", f"{host}/ios32"), (0, ""))
        r = starts()
        check("...and is not run as one", (r.returncode, "the host did not load: it has no main" in r.stderr), (1, True))
    make = (ROOT / "tools/make_addon.sh").read_text()
    check("the host is one for every kind of jailbreak, as a library",
          (re.findall(r"LD_DYLIB_INSTALL_NAME=(\S+)", make), "MACH_O_TYPE=mh_dylib" in make), (["@rpath/ios32"], True))
    # The words of a screen it shows, of which a literal is looked up in the main bundle.
    view = read_source("ios32/StandaloneView.swift")
    check("what such an app shows has its words from there",
          (set(re.findall(r'(?:Text|Button|Label|alert)\("([^"]+)"(?!\.localised)', view)),
           read_source("ios32/Localisation.swift").count("NSLocalizedString(self, bundle: .host,"),
           "static let host = Bundle(for: " in read_source("ios32/Localisation.swift")), ({"OK"}, 2, True))


_SETTINGS_DRIVER = r"""// Written by tests/checks/standalone.py: the host's settings where a standalone
// app keeps them, over two domains named by path, which are files there and no
// one's in ~/Library/Preferences.
#import "ios32/host_defaults.h"
#include <cstdio>

static void set(NSString* key, int value, NSString* domain) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)@(value),
                             (__bridge CFStringRef)domain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
}

int main(int argc, char** argv) {
    @autoreleasepool {
        NSString *own = @(argv[1]), *shared = @(argv[2]);
        set(@"page", 1, shared);
        set(@"both", 1, shared);
        set(@"both", 2, own);
        ios32::keepHostDefaultsApart(own, shared);
        NSUserDefaults* d = ios32::hostDefaults();
        printf("page %ld, both %ld, neither %d\n", (long)[d integerForKey:@"page"],
               (long)[d integerForKey:@"both"], [d objectForKey:@"neither"] != nil);
        [d setInteger:5 forKey:@"page"];
        printf("written: %ld, the page still %ld\n", (long)[d integerForKey:@"page"],
               (long)CFPreferencesGetAppIntegerValue(CFSTR("page"), (__bridge CFStringRef)shared, nullptr));
        printf("the app's own %d\n", [NSUserDefaults.standardUserDefaults objectForKey:@"both"] != nil);
    }
}
"""


@tier("mac")
def check_a_standalone_app_takes_the_settings_of_the_add_ons_page() -> None:
    """The host's settings in a standalone app are read from its own domain,
    then from the one the Settings app writes for all of them, and are written
    to its own alone. The app's standard defaults have neither."""
    print("\na standalone app takes the settings of the add-on's page")
    out = ROOT / "build/tmp/standalone_settings_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.mm").write_text(_SETTINGS_DRIVER)
    r = subprocess.run(["xcrun", "clang++", "-std=c++20", "-I", str(ROOT / "core/include"), str(out / "main.mm"),
                        "-framework", "Foundation", "-o", str(out / "check")], capture_output=True, text=True, timeout=300)
    check("the driver builds", (r.returncode, r.stderr), (0, ""))
    with tempfile.TemporaryDirectory() as tmp:
        ran = subprocess.run([str(out / "check"), f"{tmp}/own", f"{tmp}/shared"], capture_output=True, text=True,
                             timeout=60)
    check("its own first, then the page's, and written to its own", ran.stdout.splitlines(),
          ["page 1, both 2, neither 0", "written: 5, the page still 1", "the app's own 0"])


_DECRYPT_DRIVER = r"""// Written by tests/checks/standalone.py: PurpleDecryption over a copy of the
// Mach-O named first, written to the second, with a system played for it that
// "decrypts" by turning every bit over: "all" of what it is asked for, "none",
// all but what lies past the first megabyte of a range ("some"), or all of it
// after longer than anybody waits ("late"). What it is asked for in a copy of the
// file is said, and the copy is put beside the second. The fourth is the directory
// for copies.
#import "Decryption-Swift.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *g_how;
static NSString *g_copies, *g_out;

static void sayWhatIsKept(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *one in [files contentsOfDirectoryAtPath:g_copies error:nil]) {
        NSString *in = [g_copies stringByAppendingPathComponent:one];
        for (NSString *name in [[files subpathsAtPath:in] sortedArrayUsingSelector:@selector(compare:)])
            printf("kept: %s\n", name.UTF8String);
        NSData *copy = [NSData dataWithContentsOfFile:[in stringByAppendingPathComponent:@"Old.app/Old"]];
        [copy writeToFile:g_out atomically:NO];
    }
}

static int played(void *at, unsigned long size, uint32_t cryptid, uint32_t cputype, uint32_t cpusubtype) {
    printf("asked: on a page %d, id %u, cpu %u/%u\n", (uintptr_t)at % (uintptr_t)getpagesize() == 0, cryptid,
           cputype, cpusubtype);
    @autoreleasepool { sayWhatIsKept(); }
    fflush(stdout);
    if (!strcmp(g_how, "none")) { errno = EPERM; return -1; }
    if (!strcmp(g_how, "late")) sleep(3);
    if (mprotect(at, size, PROT_READ | PROT_WRITE)) return -1;
    for (size_t i = 0; i < size; ++i) ((uint8_t *)at)[i] ^= 0xff;
    if (!strcmp(g_how, "some")) mprotect((uint8_t *)at + 0x104000, size - 0x104000, PROT_NONE);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    g_how = argv[3];
    const int fd = open(argv[1], O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st)) return 1;
    uint8_t *bytes = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    if (bytes == MAP_FAILED) return 1;
    @autoreleasepool {
        g_copies = @(argv[4]);
        g_out = [@(argv[2]) stringByAppendingString:@".copy"];
        PurpleDecryption *read = [[PurpleDecryption alloc] initWithFile:fd
                                                                  bytes:bytes
                                                                   size:st.st_size
                                                                  remap:played
                                                               patience:strcmp(g_how, "late") ? 60 : 1
                                                                 copies:g_copies];
        printf("%ld: %s\n", (long)read.slices, read.why ? read.why.UTF8String : "");
        sayWhatIsKept();
    }
    // What a late answer does to the bytes of somebody who has gone on.
    if (!strcmp(g_how, "late")) sleep(4);
    FILE *out = fopen(argv[2], "wb");
    return !out || fwrite(bytes, 1, (size_t)st.st_size, out) != (size_t)st.st_size || fclose(out);
}
"""


def _encrypted(cpu: int, sub: int, size: int, cryptid: int = 1, after: int = 200) -> tuple[bytes, bytes]:
    """A slice whose `size` bytes from 0x1000 are encrypted by the played system's cipher, and the same decrypted.
    `after` bytes past them is its signature."""
    code = bytes(i * 7 & 0xFF for i in range(256)) * (size // 256)

    def one(cryptid: int, text: bytes) -> bytes:
        head = struct.pack("<7I", 0xFEEDFACE, cpu, sub, 2, 3, 60, 0) + struct.pack("<6I", 0x1B, 24, 1, 2, 3, 4) + \
            struct.pack("<5I", 0x21, 20, 0x1000, size, cryptid) + \
            struct.pack("<4I", 0x1D, 16, 0x1000 + size + after, 0x300)
        return head.ljust(0x1000, b"-") + text + b"." * after + b"signed" * 128
    return one(cryptid, bytes(b ^ 0xFF for b in code)), one(0, code)


def _universal(*slices: tuple[int, int, bytes], at: int = 0x4000) -> bytes:
    """A universal file of these, each a kind of CPU, its subtype and the Mach-O, on pages of `at`."""
    head, body = struct.pack(">2I", 0xCAFEBABE, len(slices)), b""
    for cpu, sub, one in slices:
        head += struct.pack(">5I", cpu, sub, at + len(body), len(one), 12)
        body += one.ljust(-(-len(one) // at) * at, b"\0")
    return head.ljust(at, b"\0") + body


@tier("mac")
def check_the_icon_of_a_standalone_app_has_a_menu() -> None:
    """A long press on the icon shows the items the app was shipped with, and after
    them which of its code is converted and a way to have it converted again, as
    the launcher's does. They are shortcut items of the bundle's Info.plist, which
    the home screen shows by itself. It looks for the picture of one in the bundle.

    Which of its code that is has to be known before anything is converted, so
    the add-on says what the converter would take, and is held to what it does.
    """
    print("\nthe icon of a standalone app has a menu")
    from tests.checks.launcher import catalog_words
    from tools.m32 import MachO
    kind = "jp.i4m1k0su.purple-addon."
    v6, v7, v7s = (_encrypted(_ARM, sub, 0x4000, cryptid=0) for sub in (6, 9, 11))
    shut = {sub: _encrypted(_ARM, sub, 0x4000)[0] for sub in (6, 9)}
    # What is stored, and what of it the system gives: a slice at 0x1000 with its code in the
    # page the file begins in cannot be asked for, and one further on can.
    files = {
        "armv6 alone": (v6[1],) * 2,
        "armv7 alone": (v7[1],) * 2,
        "armv7s alone": (v7s[1],) * 2,
        "armv6 and armv7": (_universal((_ARM, 6, v6[1]), (_ARM, 9, v7[1])),) * 2,
        "armv7s, armv7 and armv6": (_universal((_ARM, 11, v7s[1]), (_ARM, 9, v7[1]), (_ARM, 6, v6[1])),) * 2,
        "encrypted armv6 and armv7": (_universal((_ARM, 6, shut[6]), (_ARM, 9, shut[9])),
                                      _universal((_ARM, 6, v6[1]), (_ARM, 9, v7[1]))),
        "an armv7 that cannot be read, and armv6": (_universal((_ARM, 9, shut[9]), (_ARM, 6, shut[6]), at=0x1000),
                                                    _universal((_ARM, 9, shut[9]), (_ARM, 6, v6[1]), at=0x1000)),
        "one that cannot be read, alone": (_universal((_ARM, 9, shut[9]), at=0x1000),) * 2,
        "a subtype with a bit of another kind": (_universal((_ARM, 6, v6[1]), (_ARM, 0x80000009, v7[1])),) * 2,
    }
    said, taken = {}, {}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        host = _host(t / "host.app")
        for i, (what, (stored, read)) in enumerate(files.items()):
            app = _app(t / f"{i}/Old Game.app", stored)
            check(f"one is made, {what}", _made(app, host, t / f"Bundles {i}"), (0, ""))
            out = t / f"Bundles {i}/com.example.oldgame/Old Game.app"
            items = plistlib.loads((out / "Info.plist").read_bytes())["UIApplicationShortcutItems"]
            said[what], taken[what] = items[0].get("UIApplicationShortcutItemSubtitle"), MachO(read, what).arch
        words = {n: plistlib.loads((out / f"{n}.lproj/InfoPlist.strings").read_bytes()) for n in ("ja", "en", "fr")}

        def item(kind_: str, title: str, **more: object) -> dict:
            return {key + k: v for k, v in {"Type": kind_, "Title": title, **more}.items()}

        key = "UIApplicationShortcutItem"
        its = [item("new", "NEW", Subtitle="NEW_LINE", IconFile="title.png", UserInfo={"n": 1}),
               item("find", "Find", IconFile="glass"), item("again", "AGAIN", IconType="UIApplicationShortcutIconTypePlay")]
        app = _app(t / "own/Old Game.app", v7[1], CFBundleDevelopmentRegion="French",
                   **{key + "s": its, key + "s~ipad": its[1:2], key + "sOther": "no list"})
        for at, more in (("French", {"NEW": "Nouveau", "NEW_LINE": "Une partie", "AGAIN": "Encore"}), ("ja", {"NEW": "新規"})):
            strings = app / f"{at}.lproj/InfoPlist.strings"
            strings.write_bytes(plistlib.dumps(plistlib.loads(strings.read_bytes()) | more))
        (app / "Assets.car").write_bytes(b"the app's catalog")
        check("one is made of an app with items of its own", _made(app, host, t / "Bundles own"), (0, ""))
        own = t / "Bundles own/com.example.oldgame/Old Game.app"
        info = plistlib.loads((own / "Info.plist").read_bytes())
        titles = {n: tuple(plistlib.loads((own / f"{n}.lproj/InfoPlist.strings").read_bytes()).get(w) for w in ("NEW", "NEW_LINE", "AGAIN"))
                  for n in ("ja", "en", "fr")}
        links = {n: ((own / n).readlink(), (own / n).exists()) for n in ("Shipped", "Assets.car")}
        found = (own / info[key + "s"][0][key + "IconFile"]).with_suffix(".png").read_bytes()
        (app / "Assets.car").unlink()
        check("...and again where it has a catalog no more", (_made(app, host, t / "Bundles own"), sorted(p.name for p in own.iterdir() if p.is_symlink())),
              ((0, ""), ["Shipped"]))
    check("an app's own items are there as it has them, before the add-on's",
          ([i[key + "Type"] for i in info[key + "s"]], [i[key + "Type"] for i in info[key + "s~ipad"]],
           info[key + "s"][2], info[key + "s"][0][key + "UserInfo"], key + "sOther" in info),
          (["new", "find", "again", kind + "architecture", kind + "convert-again"],
           ["find", kind + "architecture", kind + "convert-again"], its[2], {"n": 1}, False))
    check("...with a way to the picture that is a file, and to the catalog the other is in",
          ([i.get(key + "IconFile") for i in info[key + "s"]], found, links),
          (["Shipped/title", "glass", None, None, None], b"the app's title.png",
           {"Shipped": (app, True), "Assets.car": (Path("Shipped/Assets.car"), True)}))
    check("...and their words, where a language has none those of the one the app was made in", titles,
          {"ja": ("新規", "Une partie", "Encore"), "en": ("Nouveau", "Une partie", "Encore"), "fr": ("Nouveau", "Une partie", "Encore")})
    check("the architecture it says is the one the converter takes", said, taken)
    check("...which is each of the three", sorted(set(taken.values())), ["armv6", "armv7", "armv7s"])
    check("the items are the add-on's two",
          [{k.removeprefix("UIApplicationShortcutItem"): v for k, v in item.items() if "Subtitle" not in k} for item in items],
          [{"Type": kind + "architecture", "Title": "Architecture", "IconSymbolName": "cpu"},
           {"Type": kind + "convert-again", "Title": "Convert again", "IconSymbolName": "arrow.clockwise"}])
    catalog = catalog_words()
    check("...in the launcher's words",
          ({n: (w.get("Architecture"), w.get("Convert again")) for n, w in words.items()}),
          {"ja": (catalog["Architecture: %@"].removesuffix(": %@"), catalog["Convert again"]), "en": (None,) * 2, "fr": (None,) * 2})
    menu, app, view = (read_source(f"ios32/{n}.swift") for n in ("StandaloneMenu", "Ios32App", "StandaloneView"))
    check("the host knows the one that was chosen, in the scene that is made for it and in one there is",
          (f'static let ours = "{kind}"' in menu and 'static let convertAgain = ours + "convert-again"' in menu,
           "options.shortcutItem.map(StandaloneMenu.shared.choose)\n" in app,
           "StandaloneMenu.shared.choose(item)\n" in menu,
           bool(re.search(r"if Ios32Runtime\.isStandalone\(\) \{\n[^}]*delegateClass = StandaloneSceneDelegate\.self\n", app))),
          (True,) * 4)
    check("...and one that is not the add-on's is the app's to hear of",
          "} else if !item.type.hasPrefix(Self.ours) {\n            Ios32Runtime.chooseForTheGuest(item)\n" in menu, True)
    # Seen on iOS 16.4 and 27.3: SwiftUI shows nothing in the scene of a session's own.
    check("...by a configuration that is made and not the session's own, which would be a blank launcher",
          ("UISceneConfiguration(name: session.configuration.name, sessionRole: session.role)\n" in app,
           "return session.configuration" in app), (True, False))
    check("...and asks as the launcher does, before the app starts and over one that runs",
          (view.count(".convertAgainQuestion("), read_source("ios32/GuestChrome.swift").count(".convertAgainQuestion("),
           read_source("ios32/LauncherView.swift").count(".convertAgainQuestion(")), (1, 1, 1))
    model = read_source("ios32/LauncherModel.swift")
    again = model.partition("private func startAgain(")[2].partition("\n    }\n")[0]
    check("a running one has its image taken away between its two sessions, where nothing reads it",
          0 < again.find("Ios32Runtime.stop()") < again.find("discardTheImage(of: before)") < again.find("running = now")
          < again.find("app.state == .notLowered ? .converting") < again.find("self.prepare(app"), True)


@tier("mac")
def check_an_encrypted_app_is_read_as_the_system_decrypts_it() -> None:
    """tweak/standalone/Decryption.swift asks the system for an encrypted range and
    takes what it gives, in memory; what the system refuses stays encrypted.

    The range starts on a 4 KiB page and the call takes 16 KiB ones, so it is
    asked for from the page it is in; and it is asked for as something to be
    read, because iOS maps nothing to be run whose signature it does not take
    for the process's. A range half decrypted would convert, and run wrong.

    Asked for a page of the file before the slice, iPadOS 16.7 never answers
    (measured, on a file whose first slice was at 0x1000 and its code at
    0x3000), so such a slice is asked for in a copy where it says that it begins
    lower, with its header there; and no answer at all is waited for without
    end. What the system looks at before it decrypts any of a file is not
    written over in the copy: measured on the same iPad, by files with a part
    of them zeroed. The first slice has nothing before it to spare.

    The copy is where the app is told to put it, and not in a directory the app
    itself chose: in the app's container the system's program that decrypts reads
    nothing, and the copy was refused there.
    """
    print("\nan encrypted app is read as the system decrypts it")
    asked = "asked: on a page 1, id 2, cpu 12/{}\n"
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "driver.m").write_text(_DECRYPT_DRIVER)
        swift = swift_module(t, "Decryption", [ROOT / "tweak/standalone" / n
                                               for n in ("CopiesDirectory.swift", "Decryption.swift", "MachO.swift", "MovedSlice.swift")])
        built = subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-Wall", "-Wextra", "-Werror", "-fobjc-arc", *swift,
                                "-framework", "Foundation", "-o", str(t / "driver"), str(t / "driver.m")],
                               capture_output=True, text=True)
        check("it builds", (built.returncode, built.stderr), (0, ""))

        app, copies = t / "Old.app", t / "Caches/ours"
        (app / "SC_Info").mkdir(parents=True)
        (app / "SC_Info/Old.sinf").write_bytes(b"whose it is")

        def run(stored: bytes, how: str) -> tuple[str, bytes]:
            (app / "Old").write_bytes(stored)
            r = subprocess.run([str(t / "driver"), str(app / "Old"), str(t / "out"), how, str(copies)],
                               capture_output=True, text=True)
            check("the file is as it was", (app / "Old").read_bytes() == stored, True)
            return r.stdout, (t / "out").read_bytes()

        stored, plain = _encrypted(_ARM, 9, 0x3000)
        said, got = run(stored, "all")
        check("a range is the system's plaintext, nothing beside it is touched, and the slice says it is not encrypted",
              (said, got == plain), (asked.format(9) + "1: \n", True))
        said, got = run(stored, "none")
        check("what the system refuses is left encrypted, and it is said why",
              (said, got == stored), (asked.format(9) + "0: the system does not decrypt it: Operation not permitted\n", True))
        big, _ = _encrypted(_ARM, 9, 0x181000)
        said, got = run(big, "some")
        check("...and so is a range the system gives up halfway through",
              ("0: 0x100000 bytes in, it could not be decrypted: " in said, got == big), (True, True))
        said, got = run(stored, "late")
        check("...and so is one the system does not answer for in the time given, whatever it does later",
              (said, got == stored), (asked.format(9) + "0: the system has not answered in 1 s\n", True))
        open_, _ = _encrypted(_ARM, 9, 0x3000, cryptid=0)
        said, got = run(open_, "all")
        check("one that nobody encrypted is not asked about", (said, got == open_), ("0: \n", True))
        (v6, v6_plain), (v7, v7_plain) = _encrypted(_ARM, 6, 0x2000), _encrypted(_ARM, 9, 0x3000)
        arm64 = _thin(_ARM64)

        fat = _universal
        said, got = run(fat((_ARM, 6, v6), (_ARM, 9, v7), (_ARM64, 0, arm64)), "all")
        check("every 32-bit slice of a file of several is",
              (said, got == fat((_ARM, 6, v6_plain), (_ARM, 9, v7_plain), (_ARM64, 0, arm64))),
              (asked.format(6) + asked.format(9) + "2: \n", True))
        # As a linker of 2010 laid them out: the first slice at 0x1000 and its
        # code at 0x2000, in the page the file begins in; the second at 0x7000,
        # its code at 0x8000, on a page.
        v6 = _encrypted(_ARM, 6, 0x4000)[0]
        pages = subprocess.run(["getconf", "PAGESIZE"], capture_output=True, text=True).stdout.strip()
        first = "the slice at 0x1000 begins within the page its code begins in, at 0, and there is no room for its " \
            "header before that"
        said, got = run(fat((_ARM, 6, v6), (_ARM, 9, v7), at=0x1000), "all")
        check("a slice is not asked for with what is before it, and the next one still is",
              (pages, said, got == fat((_ARM, 6, v6), (_ARM, 9, v7_plain), at=0x1000)),
              ("16384", asked.format(9) + f"1: {first}\n", True))
        # The second at 0x9000, and its code in the page at 0x8000. There the first has its
        # signature a little further on than a header is long, and then at once.
        # What is kept of a copy afterwards would be said once more at the end.
        kept = "".join(f"kept: Old.app{n}\n" for n in ("", "/Old", "/SC_Info", "/SC_Info/Old.sinf"))
        for after, place in ((200, 0x8000), (0, 0x7000)):
            v6 = _encrypted(_ARM, 6, 0x6000, after=after)[0]
            file = fat((_ARM, 6, v6), (_ARM, 9, v7), at=0x1000)
            # What one that was ended over a copy left, whose number none of these has.
            (copies / "1-LEFT/Old.app").mkdir(parents=True)
            said, got = run(file, "all")
            check(f"one whose code begins in a page it does not is asked for in a copy, signature at {0x8000 + after:#x}",
                  (said, got == fat((_ARM, 6, v6), (_ARM, 9, v7_plain), at=0x1000)),
                  (asked.format(9) + kept + f"1: {first}\n", True))
            copy, lower = bytearray(file), 0x9000 - place
            header = bytearray(v7[:28 + 60])
            for at in (28 + 24 + 8, 28 + 24 + 20 + 8):
                header[at:at + 4] = struct.pack("<I", struct.unpack_from("<I", header, at)[0] + lower)
            copy[place:place + len(header)] = header
            copy[8 + 20 + 8:8 + 20 + 16] = struct.pack(">2I", place, len(v7) + lower)
            check(f"...where it begins at {place:#x}, and that is all the copy says otherwise",
                  (t / "out.copy").read_bytes() == copy, True)
            check("...which is gone with what another left, and so is the directory",
                  (copies.exists(), copies.parent.exists()), (False, True))
        said, got = run(file, "none")
        check("what the system refuses of the copy is refused, and nothing of it is left",
              (said, got == file, copies.exists()),
              (asked.format(9) + kept + "0: the system does not decrypt it: Operation not permitted\n", True, False))
        cut = {n: run(stored[:n], "all") for n in (0x20, 0x40, 0x2000)}
        check("a file cut short is not read past its end",
              {n: (said, got == stored[:n]) for n, (said, got) in cut.items()}, dict.fromkeys(cut, ("0: \n", True)))
        # The second is the first again, which is open by then.
        twice = bytearray(fat((_ARM, 9, v7), (_ARM, 9, b"")))
        twice[8 + 20 + 8:8 + 20 + 12] = twice[8 + 8:8 + 12]
        said, got = run(bytes(twice), "all")
        check("a slice a file names twice is asked for once", (said, got[0x4000:].startswith(v7_plain)),
              (asked.format(9) + "1: \n", True))


_JAILBROKEN = r"""
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static uint32_t g_kernels;
static int g_refuses;
static int played(int number, int pid, unsigned op, void *to, size_t size) {
    if (number != 169 || pid != getpid() || op != 0 || size != 4) abort();
    if (g_refuses) return errno = EPERM, -1;
    *(uint32_t *)to = g_kernels;
    return 0;
}
// The library's, which has the kernel's flag set as the jailbreak's does.
void allowed(void) { g_kernels |= 0x10000000; }
#include <sys/syscall.h>
#define syscall played
#include "codesigning.c"
static const char *placed(const char *path) {
    static char found[1024];
    snprintf(found, sizeof found, "%s%s", getenv("JAILBREAK"), path);
    return found;
}
const char *(*PurpleAddonRootPath)(const char *path);
int main(int argc, char **argv) {
    if (getenv("JAILBREAK")) PurpleAddonRootPath = placed;
    g_kernels = (uint32_t)strtoul(argv[1], NULL, 16);
    for (int i = 0; i < 2; ++i) {
        uint32_t flags = 0;
        const int why = StandaloneCodeSigning(&flags);
        printf("%d %#x\n", why, flags);
    }
    g_refuses = 1;
    uint32_t flags = 0;
    printf("refused: %d\n", StandaloneCodeSigning(&flags) == EPERM);
    return 0;
}
"""


@tier("mac")
def check_a_standalone_app_is_asked_of_the_kernel_whether_it_may_run_code() -> None:
    """The jailbreak hides CS_DEBUGGED from a process whose program is not where
    apps are installed, and a standalone app's is not: csops would say there that
    no JIT may run where one may. Before the A12 the kernel has the flag of every
    process; from it on the jailbreak sets it when it is asked, and is asked once.
    """
    print("\na standalone app is asked of the kernel whether it may run code")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "main.c").write_text(_JAILBROKEN)
        (t / "jailbreak.c").write_text("#include <stdbool.h>\n#include <stdint.h>\n#include <stdio.h>\n"
                                       "#include <unistd.h>\nvoid allowed(void);\n"
                                       "int jbclient_platform_set_process_debugged(uint64_t pid, bool fully) {\n"
                                       '    printf("asked: itself %d, fully %d\\n", pid == (uint64_t)getpid(), fully);\n'
                                       "    allowed();\n    return 0;\n}\n")
        (t / "jb/usr/lib").mkdir(parents=True)
        library = ["xcrun", "clang", "-dynamiclib", "-undefined", "dynamic_lookup", "-o", f"{t}/jb/usr/lib/libjailbreak.dylib",
                   f"{t}/jailbreak.c"]
        program = ["xcrun", "clang", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Werror", "-Wl,-export_dynamic",
                   "-I", str(ROOT / "tweak/standalone"), "-o", f"{t}/asks", f"{t}/main.c"]
        built = [subprocess.run(c, capture_output=True, text=True, timeout=120) for c in (library, program)]
        check("the driver builds", [(r.returncode, r.stderr) for r in built], [(0, ""), (0, "")])

        def asks(flags: str, **env: str) -> list[str]:
            return subprocess.run([f"{t}/asks", flags], capture_output=True, text=True, timeout=60,
                                  env={"JAILBREAK": f"{t}/jb"} | env).stdout.splitlines()
        check("a kernel that has the flag is believed, and nobody else is asked", asks("3680380d"),
              ["0 0x3680380d", "0 0x3680380d", "refused: 1"])
        check("where it has not, the jailbreak is asked, once and for this process", asks("2680380d"),
              ["asked: itself 1, fully 1", "0 0x3680380d", "0 0x3680380d", "refused: 1"])
        check("...by the way its files are said to be at", asks("2680380d", JAILBREAK=f"{t}/none"),
              ["0 0x2680380d", "0 0x2680380d", "refused: 1"])
        (t / "jb/usr/lib/libjailbreak.dylib").unlink()
        check("without such a jailbreak the kernel's answer stands", asks("2680380d"),
              ["0 0x2680380d", "0 0x2680380d", "refused: 1"])
    probe = (ROOT / "core/host/jit_probe.c").read_text()
    reads = probe[probe.index("static int csStatus(uint32_t* flags) {\n"):]
    reads = reads[:reads.index("\n}\n")]
    check("the JIT's gate asks so in the add-on's build, and csops alone in the launcher's",
          re.split(r"#if IOS32_ADDON\n|#else\n|#endif", reads)[1:3],
          ["    return StandaloneCodeSigning(flags);\n",
           "    if (!csops) return ENOSYS;\n    uint32_t f = 0;\n"
           "    if (csops(getpid(), CS_OPS_STATUS, &f, sizeof f) != 0) return errno ? errno : EINVAL;\n"
           "    *flags = f;\n    return 0;\n"])


@tier("anywhere")
def check_only_the_add_ons_build_asks_what_apple_does_not_publish() -> None:
    """For a decryption, whether the screen went dark, and whether it may run
    what nobody signed. The launcher's builds have none of it: IOS32_ADDON is 0 in every configuration, and the names
    are under `#if IOS32_ADDON` in the files of the host's that have them."""
    print("\nonly the add-on's build asks what Apple does not publish")
    from tests.checks.jit import _project_settings
    project = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    settings = _project_settings(project)
    check("every configuration sets IOS32_ADDON to 0, and none of a target's sets it",
          {key: block.get("IOS32_ADDON") for key, block in settings.items() if "IOS32_ADDON" in block},
          {("project", name): "0" for name in ("Debug", "Release", "Release-JIT")})
    check("...and every C and Objective-C file is handed it",
          project.count('\t\t\t\t\t"IOS32_ADDON=$(IOS32_ADDON)",\n'), project.count("GCC_PREPROCESSOR_DEFINITIONS"))
    # Swift has the condition for a whole file, as the crawler's has.
    files = ["CopiesDirectory.swift", "Decryption.swift", "MachO.swift", "MovedSlice.swift", "Screen.swift", "Tweaks.swift"]
    check("...and the project has the add-on's Swift, and compiles it only where that is not 0",
          (sorted(re.findall(r"path = tweak/standalone/([^;]+);", project)), project.count("path = tweak/"),
           "IOS32_ADDON_NOT_BUILT_1" in project,
           {name: (sorted(block.get("IOS32_ADDON_NOT_BUILT_0", "").strip('"').split()),
                   "$(IOS32_ADDON_NOT_BUILT_$(IOS32_ADDON))" in block.get("EXCLUDED_SOURCE_FILE_NAMES", ""))
            for (level, name), block in settings.items() if level == "project"}),
          (files, len(files), False, dict.fromkeys(("Debug", "Release", "Release-JIT"), (files, True))))
    naming = {}
    for top in ("core", "ios32", "rust/crates"):
        for path in sorted((ROOT / top).rglob("*")):
            if path.suffix not in (".h", ".c", ".m", ".mm", ".cpp", ".swift", ".rs"):
                continue
            under = []
            for line in path.read_text().split("\n"):
                code = line.strip()
                if re.match(r"#\s*if", code):
                    under.append(code == "#if IOS32_ADDON")
                elif code.startswith("#endif") and under:
                    under.pop()
                elif re.search(r"mremap_encrypted|standalone/codesigning\.[ch]|ios32-Swift\.h|Purple(Decryption|Screen|Tweaks)|"
                                 r"/var/jb|PurpleAddonRootPath|StandaloneCodeSigning|\"UIApplicationExitsOnSuspend\"", re.sub(r"//.*", "", line)):
                    naming.setdefault(str(path.relative_to(ROOT)), set()).add(any(under))
    check("...and it is named nowhere else, and there under the condition", naming,
          {"core/host/guest_runtime.mm": {True}, "core/host/guest_runtime/executable_bytes.mm": {True},
           "core/host/guest_runtime/leaving.mm": {True}, "core/host/guest_runtime/guest_info.mm": {True},
           "core/host/guest_runtime/bundles_mods.mm": {True}, "core/host/jit_probe.c": {True}})
    check("everything that reads the code of an app reads it so",
          {p: len(re.findall(r"= executableBytes\(", read_source(p))) for p in
           ("core/host/guest_runtime/runtime_catalog_install.mm", "core/host/guest_runtime/guest_info.mm")},
          {"core/host/guest_runtime/runtime_catalog_install.mm": 2, "core/host/guest_runtime/guest_info.mm": 1})


def _asked(probe: str, section: str) -> dict[str, str]:
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), probe, "--classes", "0"], capture_output=True, text=True,
                       timeout=300)
    if r.returncode != 0:
        raise SystemExit(f"m32run {probe} failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    return dict(re.findall(r'^  (\S.*?)\s+("[^"]*"|-?\d+)$', out[out.index(section) if section else 0:], re.M))


@tier("local")
def check_a_standalone_apps_preferences_are_the_systems_to_keep() -> None:
    """In a standalone app the guest's preferences file is the preferences
    daemon's too, so the daemon keeps them, and neither side loses a key.

    A framework in the process and the Settings app write to the same domain.
    A guest's write sends only what it changed; what the others changed is
    taken over when asked, at -synchronize or as the app comes back. m32run
    --kvstore names a domain by a path, where nothing of a person's is.
    """
    print("\na standalone app's preferences are the system's to keep")
    got = _asked("--kvstore", "-- the preferences, kept in the system's domain")
    check("what a device kept there is read", got.get("what a device kept there is read"), '"a save"')
    check("what the guest sets is in the domain, and not in a file of its own",
          (got.get("what the guest sets is in the domain"), got.get("the guest's file is not written (0)")),
          ('"3"', "0"))
    check("a framework's key outlives the guest's next write",
          got.get("a framework's key is there after the guest's next write"), '"its own"')
    check("what others set and removed is taken over",
          (got.get("back at the front, what others set is read"), got.get("...and what they removed is gone (0)"),
           got.get("and so it is synchronised")), ('"loud"', "0", '"quiet"'))
    check("what the guest removes leaves the domain, alone",
          (got.get("what the guest removes leaves the domain"), got.get("...and nothing else does")),
          ('"nothing"', '"4"'))


@tier("local")
def check_a_standalone_apps_container_is_its_own() -> None:
    """The guest's Documents, Library and tmp are the container's, where a
    backup of the app has its saves, and not a directory named for a guest."""
    print("\na standalone app's container is its own")
    got = _asked("--homelinks", "")
    check("its home is the container",
          [got.get(k) for k in ("a standalone app's home is the container's three (1)",
                                "...with what a backup put there (1)",
                                "...and no directory named for the guest (1)")], ["1", "1", "1"])
    # The launcher's home is one guest's after another's, and has a note beside it.
    check("no note says whose it is, and what was left in it goes to the app",
          [got.get(k) for k in ("...nor a note of whose it is (1)",
                                "...and what was left in it goes to the app (1)")], ["1", "1"])


@tier("mac")
def check_a_standalone_app_has_the_keychain_groups_it_was_shipped_with() -> None:
    """The system files a keychain item under a group and gives it to who has
    that group in the signature. The app's own signature is not the one it is
    started by, so its groups are read out of it: its items are then where the
    maker's other apps look for theirs, and where a backup has them.

    Who reads the signature is root, and the file is whatever somebody
    installed: a group of another team, or of every one, is not taken, and one
    cut short or lying about its sizes is read as one with none."""
    print("\na standalone app has the keychain groups it was shipped with")
    team, app_id = "ABCDE12345", "ABCDE12345.com.example.oldgame"
    shared = f"{team}.com.example.shared"
    whole = _signed({"application-identifier": app_id, "keychain-access-groups": [shared]})
    second = _fat(_ARM, _ARM)[:4096 * 2] + whole
    second = second[:8 + 20 + 8] + struct.pack(">2I", 4096 * 2, len(whole)) + second[8 + 20 + 16:]
    far = bytearray(whole)
    struct.pack_into("<I", far, 28 + 24 + 8, 0xFFFFFFF0)
    many = bytearray(whole)
    struct.pack_into(">I", many, 512 + 8, 0xFFFFFFFF)
    struct.pack_into(">I", many, 512 + 12 + 8, 6)
    small = bytearray(whole)
    struct.pack_into("<I", small, 32, 0)
    cases = [
        ("those of its signature, the shared one first as it had it, and its own", whole, [shared, app_id]),
        ("...in whichever slice is signed", second, [shared, app_id]),
        ("its own where it was entitled to no other", _signed({"application-identifier": app_id}), [app_id]),
        ("none of another team's, of everybody's or of the system's",
         _signed({"application-identifier": app_id,
                  "keychain-access-groups": ["*", f"{team}.*", "apple", "ZYXWV98765.com.example.other", 5]}), [app_id]),
        ("none where no team signed it", _signed({"application-identifier": "com.example.oldgame",
                                                  "keychain-access-groups": ["apple"]}), None),
        ("none where it is not signed", _thin(_ARM), None),
        ("none of a list that is no list", _signed(b"not a property list"), None),
        ("none where the signature is past the end", bytes(far), None),
        ("none where it is cut short", whole[:-9], None),
        ("none where it has more parts than it has room for", bytes(many), None),
        ("none where a command has no size", bytes(small), None),
    ]
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host = _host(t / "host.app")
        for i, (what, code, want) in enumerate(cases):
            app = _app(t / f"{i}/Old Game.app", code)
            made = _made(app, host, t / f"{i}/Bundles")
            exe = t / f"{i}/Bundles/com.example.oldgame/Old Game.app/ios32"
            alone = t / f"{i}/alone"
            if made == (0, ""):
                alone.write_bytes(exe.read_bytes())
            xml = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(alone)], capture_output=True,
                                 timeout=60).stdout
            has = plistlib.loads(xml) if xml else {}
            check(what, (made, has.get("application-identifier"), has.get("keychain-access-groups")),
                  ((0, ""), "com.example.oldgame", want))


@tier("mac")
def check_a_standalone_app_shares_what_it_was_shipped_to_share() -> None:
    """The directory and the preferences of a group of apps, and the store
    iCloud keeps for an app, are given to a process by the names in its
    signature, so the names the app was shipped with go into the new one. One
    of every app, of another team or of another kind does not."""
    print("\na standalone app shares what it was shipped to share")
    team, app_id = "ABCDE12345", "ABCDE12345.com.example.oldgame"
    groups, store = "com.apple.security.application-groups", "com.apple.developer.ubiquity-kvstore-identifier"
    group = "group.com.example.shared"
    cases = [
        ("its groups of apps, and its store in iCloud", {groups: [group], store: app_id}, ([group], app_id)),
        ("...which another app of the maker's may have too", {store: f"{team}.com.example.shared"},
         (None, f"{team}.com.example.shared")),
        ("neither where it had none", {}, (None, None)),
        ("no group that is not one, and no store of another team or of everybody's",
         {groups: ["*", "group.*", "systemgroup.com.apple.configurationprofiles", 5, group], store: f"{team}.*"},
         ([group], None)),
        ("...or of another kind", {groups: group, store: ["ZYXWV98765.com.example.other"]}, (None, None)),
        ("none where no team signed it", {"application-identifier": "com.example.oldgame", groups: [group],
                                          store: "com.example.oldgame"}, (None, None)),
    ]
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host = _host(t / "host.app")
        for i, (what, signed, want) in enumerate(cases):
            app = _app(t / f"{i}/Old Game.app", _signed({"application-identifier": app_id, **signed}))
            made = _made(app, host, t / f"{i}/Bundles")
            exe, alone = t / f"{i}/Bundles/com.example.oldgame/Old Game.app/ios32", t / f"{i}/alone"
            if made == (0, ""):
                alone.write_bytes(exe.read_bytes())
            xml = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(alone)], capture_output=True,
                                 timeout=60).stdout
            has = plistlib.loads(xml) if xml else {}
            check(what, (made, has.get("application-identifier"), (has.get(groups), has.get(store))),
                  ((0, ""), "com.example.oldgame", want))


@tier("local")
def check_a_suite_a_group_and_icloud_are_the_apps_own_or_the_systems() -> None:
    """A guest's preference suite was the app's own store whatever its name, so
    what it kept for a group overwrote its own and nobody else read it. It is a
    store of its own, by file in the launcher and the preferences daemon's in a
    standalone app, where the group's directory and iCloud's store are the
    system's too. m32run --shared has the system answer for one group, and
    --shared-icloud has it keep a store."""
    print("\na suite, a group's directory and iCloud's store")
    got = _asked("--shared", "-- a suite, kept in a file")
    check("a suite has what is written to it, and the app's own store its own",
          [got.get(k) for k in ("the suite holds what was written to it",
                                "...and the app's own store what was written there",
                                "the suite is a file of its own (1)",
                                "another object for the suite reads what the first wrote",
                                "the next session reads the suite")], ['"7"', '"3"', "1", '"7"', '"7"'])
    check("the app's own identifier, no name, and one that leads elsewhere are its own store",
          (got.get("the app's identifier, and no name, are its own store (1)"),
           got.get("a name that leads out of the directory is the app's own store")), ("1", '"3"'))
    check("a suite that is added is searched after the app's own store, until it is removed",
          [got.get(k) for k in ("what only the suite has is not in the app's own store",
                                "...and is found there once the suite is added", "...after the app's own",
                                "...and is in the whole of it (1)", "...and no longer once it is removed")],
          ['"nothing"', '"shared"', '"3"', "1", '"nothing"'])
    kept = _asked("--shared", "-- a suite, kept by the system")
    check("in a standalone app a suite is the domain of its name, which others write to as well",
          [kept.get(k) for k in ("what another app of the group kept is read",
                                 "what the guest sets in the suite is in the suite's domain",
                                 "...and what it sets of its own in its own",
                                 "back at the front, what the other app set is read")],
          ['"another app\'s"', '"8"', '"4"', '"another app\'s again"'])
    others = _asked("--shared", "-- a group's directory, and iCloud's store")
    own = '"<home>/Library/AppGroup/{}"'.format
    check("the launcher's guest has a directory of its own for a group, and the system is not asked",
          (others.get("the launcher's guest: its group's directory"), others.get("...which the system was not asked for (0)")),
          (own("group.com.example.probe"), "0"))
    check("a standalone app has the system's directory, and its own for a group that is not in its signature",
          (others.get("an app of its own: its group's directory"), others.get("...a group its signature has not")),
          ('"<system>/group"', own("group.com.example.other")))
    # The two of them are said in one phrase, the launcher's guest first.
    for option, what, want in (("--shared", "its own store where iCloud keeps none for it", "Ios32UbiquitousKeyValueStore"),
                               ("--shared-icloud", "...and iCloud's where it does", "NSUbiquitousKeyValueStore")):
        said = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), option, "--classes", "0"], capture_output=True, text=True,
                              timeout=300).stdout
        check(what, re.findall(r'and its store in iCloud\s+"(\w+)"', said), ["Ios32UbiquitousKeyValueStore", want])



@tier("mac")
def check_a_standalone_app_has_the_systems_keychain() -> None:
    """The launcher answers a guest's keychain calls from a store of its own,
    since the system's would be one for all of them. A standalone app's process
    is the app, so the four calls go to the system: with the guest's words, of
    which none can change while another process reads them, and with the
    system's answer, whose reference is the guest's.

    m32run --keychain has a keychain of the probe's own in the system's place."""
    print("\na standalone app has the system's keychain")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "a.s").write_text("    .syntax unified\n    .text\n    .globl _a\n_a:\n    bx lr\n")
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
                        "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                        str(ROOT / "tools/inject/libSystem.tbd"), str(t / "a.s"), "-o", str(t / "a.dylib")],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "a.dylib"), str(t / "a.i32")], check=True,
                       capture_output=True, timeout=120)
        r = subprocess.run([str(M32RUN), str(t / "a.i32"), "--classes", "0", "--keychain"], capture_output=True,
                           text=True, timeout=300)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = re.findall(r"^  (\S.*?) \((-?\d+)\)\s+(-?\d+)$", out, re.M)
    for what, want, got in said:
        check(what, int(got), int(want))
    check("it was asked all of it", (r.returncode, len(said)), (0, 21))

    call = read_source("core/src/bridge/objc_bridge/dispatch_ivars_methods_security.mm")
    call = call[call.index('if (sym.compare(0, 8, "_SecItem") == 0) {'):call.index("// No container of this guest's own")]
    check("the guest's other threads run while the system answers, or asks the person",
          "status = callOutsideTheBridge(*this, true, [&] {" in call, True)
    places = read_source("core/host/guest_runtime/host_places.mm")
    ours = places[places.index("const ObjCBridge::Keychain* systemKeychain() {"):]
    check("only a standalone app has it, and one whose signature the system refuses has the store",
          ("if (!standaloneAppsRoot()) return nullptr;" in ours,
           ours.index("errSecMissingEntitlement") < ours.index("return nullptr;\n    }")
           < ours.index("static const ObjCBridge::Keychain system")), (True, True))
    launch = read_source("core/host/guest_runtime/runtime_launch.mm")
    check("...before the guest's container is made, which then has no store in it",
          (launch.index("s->bridge->setGuestKeychain(systemKeychain());") < launch.index("s->bridge->setGuestContainer("),
           "if (!system_keychain_) Ios32SetGuestKeychain(ident, keychain);"
           in read_source("core/src/bridge/objc_bridge/guest_container_location_store.mm")), (True, True))


@tier("mac")
def check_a_guests_keychain_hands_out_keys() -> None:
    """The launcher's store of a guest's keychain answers a reference to a key
    with the key, and one to a certificate with the certificate.

    Encrypting to a server in this era began at the keychain: the bytes of the
    server's public key were added to it, and the SecKeyRef came back from a
    search, by the tag or by the persistent reference the addition answered.
    The store answered both references with the item's attributes. An app
    passed that dictionary to SecKeyEncrypt, which this side handed on as the
    key it was called, and the launcher ended inside Security.

    A query that was nothing but a persistent reference, or a reference, named
    no condition the store knew: a search answered the first item there was,
    and a deletion took every one. A pair of keys the guest asked to be kept
    went to the launcher's own keychain, where its next search did not look.

    m32run --keychain-refs asks all of it of a store in a directory of its own."""
    print("\na guest's keychain hands out keys")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "a.s").write_text("    .syntax unified\n    .text\n    .globl _a\n_a:\n    bx lr\n")
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
                        "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                        str(ROOT / "tools/inject/libSystem.tbd"), str(t / "a.s"), "-o", str(t / "a.dylib")],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "a.dylib"), str(t / "a.i32")], check=True,
                       capture_output=True, timeout=120)
        r = subprocess.run([str(M32RUN), str(t / "a.i32"), "--classes", "0", "--keychain-refs"], capture_output=True,
                           text=True, timeout=300)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("keys and certificates of a guest's own keychain"):].split("\n\n")[0]
    said = re.findall(r"^  (\S.*?) \((-?\d+)\)\s+(-?\d+)$", out, re.M)
    for what, want, got in said:
        check(what, int(got), int(want))
    kinds = re.findall(r"^  (\S.*?)  +([a-z][a-z ,]*)$", out, re.M)
    check("what each of them is", kinds,
          [("...and handed over", "a key, a key"), ("...as", "a key"), ("...for", "data"), ("...as", "a key"),
           ("...as", "nothing"),
           ("a password's data, its reference, its lasting name", "data, a dictionary, data"),
           ("...and found by its subject as", "a certificate")])
    check("it was asked all of it", (r.returncode, len(said)), (0, 28))
    arm = read_source("core/src/bridge/objc_bridge/dispatch_ivars_methods_security.mm")
    arm = arm[arm.index('if (sym == "_SecKeyGeneratePair") {'):arm.index('if (sym.compare(0, 8, "_SecItem") == 0) {')]
    check("a guest that has the system's keychain has the system make and keep its pair",
          "return SecKeyGeneratePair((CFDictionaryRef)asked, &open, &secret);" in arm[arm.index("if (system_keychain_ &&"):],
          True)


@tier("anywhere")
def check_a_standalone_app_keeps_the_hosts_settings_apart() -> None:
    """The host's own settings are read and written through hostDefaults() and
    UserDefaults.launcher: the standard defaults are the app's in a standalone
    app, and the launcher's switches would be in its saves."""
    print("\na standalone app keeps the host's settings apart")
    model = read_source("ios32/LauncherModel.swift")
    check("the launcher's settings are not the standard defaults by name",
          ("UserDefaults.standard" in model,
           "static let launcher: UserDefaults = Ios32Runtime.hostDefaults()" in model), (False, True))
    sources = {p: read_source(p) for p in ("core/src/bridge/objc_bridge/system_prompts.mm",
                                           "core/src/bridge/objc_bridge/standins_webview.mm",
                                           "core/src/bridge/libc_bridge/call_later_javascriptcore_midi.mm")}
    # The system's languages are read from there: that is no setting of the host's.
    languages = '[NSUserDefaults.standardUserDefaults stringArrayForKey:@"AppleLanguages"]'
    check("nor is what the bridge keeps between runs",
          {p: "standardUserDefaults" in s.replace(languages, "") for p, s in sources.items()},
          dict.fromkeys(sources, False))
    places = read_source("core/host/guest_runtime/host_places.mm")
    check("the host knows its bundle by what one says of itself",
          (re.findall(r'\[NSBundle\.mainBundle objectForInfoDictionaryKey:@"(\w+)"\]', places),
           re.findall(r'static let guestKey = "(\w+)"', read_source("tweak/standalone/Standalone.swift"))),
          (["PurpleAddonApp"], ["PurpleAddonApp"]))
    leaves = model[model.index("                if Ios32Runtime.isStandalone() {"):][:200]
    check("the app's exit is the process's", "exit(Int32(status))" in leaves, True)


_READOUT_DRIVER = r"""// Written by tests/checks/standalone.py: where the system information
// is, cut from ios32/GuestChrome.swift, on an iPad's safe area each way round.
import Foundation
import CoreGraphics

final class UIWindow {
    var safe: CGRect?
    init(_ safe: CGRect?) { self.safe = safe }
}
enum SystemInfoLayout { case line, stack }
enum SystemInfoText { static func fieldCount(gpuShown: Bool) -> Int { 3 } }
enum Ios32Runtime {
    static var standalone = false
    static func isStandalone() -> Bool { standalone }
    static func gpuTimeIsMeasured() -> Bool { true }
}
enum GuestChromeOverlay {
//@@SIZES@@
}
enum GuestTransition {
    static func safeArea(_ w: UIWindow) -> CGRect? { w.safe }
    static func wayOut(_ w: UIWindow) -> Bool? { nil }
//@@BANDS@@
}
final class GuestControls {
    var readout = CGRect(x: 1, y: 1, width: 1, height: 1)
    var readoutLayout = SystemInfoLayout.line
    var close = CGRect.zero, overThePicture = false, overlapping = false
    var underTheControl: Bool?
//@@PLACE@@
    func tick(_ w: UIWindow) { placeTheControls(w) }
}
for standalone in [false, true] {
    Ios32Runtime.standalone = standalone
    for safe in [CGRect(x: 0, y: 20, width: 768, height: 1004), CGRect(x: 0, y: 20, width: 1024, height: 748), nil] {
        let w = UIWindow(safe)
        let controls = GuestControls()
        controls.tick(w)
        let kept = GuestTransition.controlBand(w)
        print(NSStringFromRect(controls.readout), controls.readoutLayout, kept.isEmpty ? "no strip" : "a strip",
              (safe ?? .infinite).contains(controls.readout) ? "on the screen" : "off it")
    }
}
"""


@tier("mac")
def check_a_standalone_app_shows_the_system_information_on_the_screen() -> None:
    """The readout was placed in the strip the way out has. A standalone app has
    neither, and drew it with no size at the corner of the glass, most of it off
    the edge."""
    print("\na standalone app shows the system information on the screen")
    from tests.checks.launcher import _swift_member
    src = read_source("ios32/GuestChrome.swift")
    sizes = "\n".join(re.findall(r"(?m)^    static let (?:side|inset|readout\w+)\b[^\n]*$", src))
    sizes += "\n" + _swift_member(src, "    static func readout(_ layout: SystemInfoLayout, fields: Int) -> CGSize {")
    bands = "\n".join(re.findall(r"(?m)^    static let band(?:Across|Down): CGFloat = [^\n]*$", src))
    bands += "\n" + "\n".join(_swift_member(src, start) for start in (
        "    static func controlBand(_ w: UIWindow) -> CGRect {", "    static func strip(_ w: UIWindow) -> CGRect {"))
    place = _swift_member(src, "    private func placeTheControls(_ w: UIWindow) {")
    given_up = place[:place.index("            return\n        }\n")] + "            return\n        }\n    }\n"
    driver = (_READOUT_DRIVER.replace("//@@SIZES@@", sizes).replace("//@@BANDS@@", bands)
              .replace("//@@PLACE@@", _swift_member(src, "    private func placeTheReadout(_ w: UIWindow) {")
                       + "\n" + given_up))
    with tempfile.TemporaryDirectory() as t:
        (Path(t) / "driver.swift").write_text(driver)
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", "-module-cache-path", str(ROOT / "build/swift-cache"),
                            "-o", f"{t}/driver", f"{t}/driver.swift"], capture_output=True, text=True, timeout=300)
        check("the driver builds", (r.returncode, "" if r.returncode == 0 else r.stderr[:400]), (0, ""))
        if r.returncode:
            return
        got = subprocess.run([f"{t}/driver"], capture_output=True, text=True, timeout=60).stdout.splitlines()
    places = ["{{12, 31}, {218, 22}} line", "{{940, 700}, {84, 56}} stack"]
    check("in the launcher it is in the strip kept for the way out",
          got[:2], [f"{p} a strip on the screen" for p in places])
    check("a standalone app has no such strip, and has it at the same place over the picture",
          got[3:5], [f"{p} no strip on the screen" for p in places])
    check("nowhere while there is no screen to measure, and then it is not drawn",
          ([g.split("}} ")[0] for g in (got[2], got[5])],
           "if rate.shown, let sample = rate.sample, !controls.readout.isEmpty {" in src),
          (["{{0, 0}, {0, 0"] * 2, True))


_LEAVING_DRIVER = r"""// Written by tests/checks/standalone.py.
#include "ios32/leaving.h"
#include <cstdio>
#include <initializer_list>
using namespace ios32;
int main() {
    for (bool asks : {false, true})
        for (double sdk : {0.0, 3.1, 4.0, 6.0})
            for (bool told : {false, true}) printf("%d", phoneEndedItWhenLeft(asks, sdk, told));
    printf("\n");
    for (bool background : {true, false})
        for (int off : {0, 1, -1})
            for (double seconds : {0.0, 0.9, 1.0}) printf("%d", (int)whetherItWasLeft(seconds, background, off));
    printf("\n");
}
"""


@tier("mac")
def check_an_app_a_phone_ended_when_it_was_left_ends() -> None:
    """An app built before iOS 4 saves in -applicationWillTerminate:, which it
    was told each time it was left. In the launcher the × tells it; a standalone
    app has none, and kept in the background it is told nothing before the
    system takes its process away. A game that saves its title screen there
    came back to a half-made match and stopped."""
    print("\nan app a phone ended when it was left ends")
    with tempfile.TemporaryDirectory() as t:
        (Path(t) / "driver.cpp").write_text(_LEAVING_DRIVER)
        r = subprocess.run(["xcrun", "clang++", "-std=c++17", "-I", str(ROOT / "core/include"), "-o", f"{t}/driver",
                            f"{t}/driver.cpp"], capture_output=True, text=True, timeout=120)
        check("the driver builds", (r.returncode, r.stderr), (0, ""))
        said = subprocess.run([f"{t}/driver"], capture_output=True, text=True, timeout=60).stdout.split()
    check("one built before iOS 4, or that does not say, unless it knows of the background; and any that asks",
          said[0], "10100000" + "1" * 8)
    check("...a second after it went to the background, with the screen on all the while: a dark screen, one that "
          "cannot be asked of, or an app that is back is not left", said[1], "002" + "1" * 15)

    bridge = read_source("core/src/bridge/objc_bridge.mm")
    seen = bridge[bridge.index("void ObjCBridge::observeAppLifecycle() {"):]
    seen = seen[:seen.index("\n}\n")]
    check("its background is the host's to see to, and not told it",
          (seen.index("phoneEndedItWhenLeft(") < seen.index("guestLeftHook()();") < seen.index('tellGuestDelegate(sel, "");'),
           "addObserverForName:UIApplicationWillTerminateNotification" in seen), (True, True))
    told = bridge[bridge.index("void ObjCBridge::tellGuestItIsGoingAway() {"):]
    told = told[:told.index("\n}\n")]
    check("of the three it is told on its way out it is owed the last, once",
          ('if (guest_was_left_ && strcmp(name, "applicationWillTerminate:") != 0) continue;' in told,
           "if (guest_told_of_the_end_) return;" in told), (True, True))
    host = read_source("core/host/guest_runtime.mm")
    ends = host[host.index("        case Left::Ends:"):][:400]
    check("then the session stops, and the process with it",
          [w for w in re.findall(r"tellGuestItWasLeft\(\)|\[Ios32Runtime stop\]|exit\(0\)", ends)],
          ["tellGuestItWasLeft()", "[Ios32Runtime stop]", "exit(0)"])
    check("only a standalone app is ended so, and only in the add-on's build, which can ask the screen",
          (host.count("setGuestLeftHook("),
           "    setGuestLeftHook(standaloneAppsRoot() ? onGuestLeft : nullptr);\n#endif" in host), (1, True))

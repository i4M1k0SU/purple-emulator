"""A 32-bit app as an app of its own (docs/standalone.md).

A bundle the system starts as the app: the host's executable, the app's
identity over the host's Info.plist, and the app itself inside, unchanged. The
process is then the app to the system, so what the launcher keeps apart from
its guests -- the container, the preferences, its own settings -- is divided
another way, and these hold it to that.
"""

from __future__ import annotations

import plistlib
import re
import struct
import subprocess
import tempfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402

STANDALONE = ROOT / "build/standalone"
_ARM, _ARM64 = 12, 12 | 0x01000000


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


def _files(at: Path) -> dict[str, bytes]:
    return {str(p.relative_to(at)): p.read_bytes() for p in sorted(at.rglob("*")) if p.is_file()}


def _app(at: Path, code: bytes, **info: object) -> Path:
    """An app as one of 2011 was laid out."""
    at.mkdir(parents=True)
    (at / "Old Game").write_bytes(code)
    (at / "SC_Info").mkdir()
    (at / "SC_Info/Old Game.sinf").write_bytes(b"whose it is")
    for name in ("Icon.png", "Icon@2x.png", "Icon-72.png", "Icon-large-banner.png", "title.png"):
        (at / name).write_bytes(b"the app's " + name.encode())
    (at / "ja.lproj").mkdir()
    (at / "ja.lproj/InfoPlist.strings").write_bytes(plistlib.dumps({"CFBundleDisplayName": "昔のゲーム"}))
    (at / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.example.oldgame", "CFBundleName": "Old Game", "CFBundleVersion": "1.2",
        "CFBundleExecutable": "Old Game", "MinimumOSVersion": "3.1", "CFBundleIconFiles": ["Icon.png", "Icon-72.png"],
        "CFBundleURLTypes": [{"CFBundleURLSchemes": ["oldgame"]}], "UIRequiredDeviceCapabilities": ["armv7"],
        "NSLocationUsageDescription": "To find players near you", **info}))
    return at


def _host(at: Path) -> Path:
    at.mkdir(parents=True)
    (at / "ios32").write_bytes(b"the host's executable")
    (at / "Icon.png").write_bytes(b"the host's icon")
    for language, name in (("ja", "Purple Emu"), ("en", "Purple Emu")):
        (at / f"{language}.lproj").mkdir()
        (at / f"{language}.lproj/InfoPlist.strings").write_bytes(plistlib.dumps(
            {"CFBundleDisplayName": name, "NSCameraUsageDescription": f"camera, {language}"}))
    (at / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "jp.example.host", "CFBundleName": "ios32", "CFBundleDisplayName": "Purple Emu",
        "CFBundleVersion": "7", "CFBundleExecutable": "ios32", "MinimumOSVersion": "16.0",
        "UIFileSharingEnabled": True, "UIRequiredDeviceCapabilities": ["arm64"],
        "CFBundleDocumentTypes": [{"CFBundleTypeName": "ipa"}],
        "NSCameraUsageDescription": "camera", "NSLocationUsageDescription": "location"}))
    return at


@tier("mac")
def check_a_standalone_app_carries_the_app_as_it_was_shipped() -> None:
    """build/standalone puts an app whole into a host, and over the host's
    Info.plist what the system reads of the app.

    Nothing of the app may change: iOS decrypts a page of it by its place in
    the file and by the SC_Info beside it, and the app reads its own bundle.
    And nothing of the host's may pass for the app's: its name, its document
    types, or file sharing, which would show Documents the app never offered.
    """
    print("\na standalone app carries the app as it was shipped")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        app, host, out = _app(t / "Old Game.app", _thin(_ARM)), _host(t / "host.app"), t / "Out.app"
        r = subprocess.run([str(STANDALONE), str(app), str(host), str(out)], capture_output=True, text=True)
        check("it is made", (r.returncode, r.stderr), (0, ""))
        inside = _files(out / "Guest/Old Game.app")
        check("the app inside is the app, to the byte", (len(inside), inside == _files(app)), (9, True))
        check("the executable the system starts is the host's", (out / "ios32").read_bytes(), b"the host's executable")
        info = plistlib.loads((out / "Info.plist").read_bytes())
        check("the identity is the app's",
              [info.get(k) for k in ("CFBundleIdentifier", "CFBundleName", "CFBundleVersion", "CFBundleURLTypes")],
              ["com.example.oldgame", "Old Game", "1.2", [{"CFBundleURLSchemes": ["oldgame"]}]])
        check("what the system runs it by is the host's",
              [info.get(k) for k in ("CFBundleExecutable", "MinimumOSVersion", "UIRequiredDeviceCapabilities")],
              ["ios32", "16.0", ["arm64"]])
        check("what the app does not say is not said for it",
              [k for k in ("CFBundleDisplayName", "UIFileSharingEnabled", "CFBundleDocumentTypes") if k in info], [])
        check("a permission is asked for in the app's words, and in the host's where it has none",
              (info["NSLocationUsageDescription"], info["NSCameraUsageDescription"]),
              ("To find players near you", "camera"))
        check("the icons are the app's, and only they are copied out",
              [(n, (out / n).read_bytes()) for n in sorted(p.name for p in out.glob("*.png"))],
              [(n, b"the app's " + n.encode()) for n in ("Icon-72.png", "Icon.png", "Icon@2x.png")])
        names = {n: plistlib.loads((out / f"{n}.lproj/InfoPlist.strings").read_bytes()) for n in ("ja", "en")}
        check("a language's name is the app's, and never the host's",
              names, {"ja": {"CFBundleDisplayName": "昔のゲーム", "NSCameraUsageDescription": "camera, ja"},
                      "en": {"NSCameraUsageDescription": "camera, en"}})


@tier("mac")
def check_a_standalone_app_is_made_of_a_32_bit_app_alone() -> None:
    """An app with a 64-bit slice is iOS's to run, and a bundle that carries
    an app already is not wrapped again; neither leaves anything behind."""
    print("\na standalone app is made of a 32-bit app alone")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        host = _host(t / "host.app")
        got = {}
        for name, code in (("armv7", _thin(_ARM)), ("armv6 and armv7", _fat(_ARM, _ARM)), ("arm64", _thin(_ARM64)),
                           ("armv7 and arm64", _fat(_ARM, _ARM64)), ("no program", b"#!/bin/sh\n")):
            app, out = _app(t / name / "Old Game.app", code), t / name / "Out.app"
            r = subprocess.run([str(STANDALONE), str(app), str(host), str(out)], capture_output=True, text=True)
            got[name] = (r.returncode, out.exists(), app.exists())
        check("one with a 32-bit executable alone", got,
              {"armv7": (0, True, True), "armv6 and armv7": (0, True, True), "arm64": (3, False, True),
               "armv7 and arm64": (3, False, True), "no program": (3, False, True)})
        again = subprocess.run([str(STANDALONE), str(t / "armv7/Out.app"), str(host), str(t / "twice.app")],
                               capture_output=True, text=True)
        check("one that carries an app already is refused", (again.returncode, (t / "twice.app").exists()), (2, False))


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
    check("nor is what the bridge keeps between runs",
          {p: "standardUserDefaults" in s for p, s in sources.items()}, dict.fromkeys(sources, False))
    places = read_source("core/host/guest_runtime/host_places.mm")
    check("the host looks for the app where one is put",
          (set(re.findall(r'bundlePath stringByAppendingPathComponent:@"(\w+)"\]', places)),
           set(re.findall(r'\[out stringByAppendingPathComponent:@"(\w+)"\]',
                          read_source("tweak/standalone/standalone.m")))), ({"Guest"}, {"Guest"}))
    leaves = model[model.index("                if Ios32Runtime.isStandalone() {"):][:200]
    check("the app's exit is the process's", "exit(Int32(status))" in leaves, True)

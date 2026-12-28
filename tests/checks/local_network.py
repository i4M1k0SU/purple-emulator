"""Play over the local network: GKSession's Bonjour type, and the launcher's leave to use it.

A game of iOS 4 to 6 finds the phones of a game nearby with GameKit's
GKSession, which advertises and browses for a Bonjour service type it makes of
the session ID. Since iOS 14 a device lets an app use only the types its
Info.plist lists under NSBonjourServices, with an
NSLocalNetworkUsageDescription to ask the person with, and a guest's Bonjour is
the launcher's. m32run --gksession asks the bridge the way a guest does (see
core/host/m32run/probe_gksession.cpp); the expected types are what GameKit
advertised in the iOS 27.3 simulator, read with dns-sd on the Mac on
2026-12-20.
"""

from __future__ import annotations

import functools
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, launcher_info, read_source
from tests.harness import tier  # noqa: E402
from tools.gksession_type import service_type

# The session ID, and the type GKSession advertised for it in the simulator.
_MEASURED = {
    "com.example.game-1.0": "_dimm7ctnbf0qjc._udp.",
    "a-b-c": "_a-b-c._udp.",
    "Mixed14Chars99": "_t3fv75qvf6l532._udp.",
    "Abc": "_k4jk3a8gtjbcu5._udp.",
    "-edge": "_f6r9sd8k9ss3mf._udp.",
    "with space": "_j1apvpjsfha26s._udp.",
    "fifteen-chars15": "_873dun26c6ber4._udp.",
    "probe": "_probe._udp.",
}

# A type, and how NSBonjourServices spells it ("" for no service type).
_AS_LISTED = {
    "_7hi4t6fedt5td3._udp.": "_7hi4t6fedt5td3._udp",
    "_7hi4t6fedt5td3._udp": "_7hi4t6fedt5td3._udp",
    "_http._tcp,_printer": "_http._tcp",
    "_printer._sub._http._tcp.": "_http._tcp",
    "_MyGame._tcp.": "_MyGame._tcp",
    "http": "",
    "_x._sctp": "",
    "._udp": "",
    "_x": "",
}

# The guest bundle the probe makes, and the one type it has the launcher list.
_GUEST_ID = "probe.gksession"

_REFUSED = ", and the system refuses it on a device: add {t} to NSBonjourServices"


@functools.lru_cache(maxsize=None)
def _gksession_run() -> tuple[dict, str]:
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--gksession"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    got = {}
    for line in re.sub(r"\033\[[0-9;]*m", "", r.stdout).splitlines():
        if "\t" not in line:
            continue
        label, value = line.strip().split("\t", 1)
        try:
            got[label] = json.loads(value)
        except ValueError:
            got[label] = value
    if r.returncode != 0:
        got["(exit)"] = r.returncode
    return got, r.stderr


def _bridge_lines(stderr: str, start: str) -> list[str]:
    """The bridge's lines that start with `start`, without NSLog's prefix."""
    out = []
    for line in stderr.splitlines():
        at = line.find("ios32: " + start)
        if at >= 0:
            out.append(line[at + len("ios32: "):])
    return out


@tier("anywhere")
def check_the_launcher_may_use_the_local_network() -> None:
    """Both of the launcher's Info.plists ask for the local network and list its Bonjour types.

    Without NSLocalNetworkUsageDescription a device does not ask the person,
    and without a type in NSBonjourServices it refuses that type: the guest
    advertises and browses for it and nobody finds anybody. The types are the
    same in ios32/Info.plist and ios32/Info-JIT.plist -- the JIT build is the
    same launcher -- each one "_name._udp" or "_name._tcp" with a name of 1 to
    15 letters, digits and '-', none twice, in the order Python's sorted()
    puts them, so that a type is added where it sorts. The Japanese is said as
    the Bluetooth string is.
    """
    print("\nthe launcher may use the local network")
    plain = launcher_info()
    jit = plistlib.load(open(ROOT / "ios32/Info-JIT.plist", "rb"))
    english = "An app you launched is trying to connect to devices on your local network."
    check("both plists carry NSLocalNetworkUsageDescription, in English",
          (plain.get("NSLocalNetworkUsageDescription"), jit.get("NSLocalNetworkUsageDescription")),
          (english, english))
    strings = json.loads((ROOT / "ios32/InfoPlist.xcstrings").read_text())["strings"]
    local = strings.get("NSLocalNetworkUsageDescription", {}).get("localizations", {})
    ja = local.get("ja", {}).get("stringUnit", {}).get("value", "")
    en = local.get("en", {}).get("stringUnit", {}).get("value", "")
    check("...said in Japanese as the Bluetooth string is, and in the plists' English",
          ("ローカルネットワーク" in ja, ja.startswith("起動したアプリが、"), ja.endswith("しようとしています。"),
           en == english),
          (True, True, True, True))
    listed, listed_jit = plain.get("NSBonjourServices"), jit.get("NSBonjourServices")
    check("both plists list Bonjour types, the same ones",
          (isinstance(listed, list) and len(listed) > 0, listed == listed_jit), (True, True))
    listed = listed if isinstance(listed, list) else []
    shape = re.compile(r"_[A-Za-z0-9-]{1,15}\._(?:udp|tcp)")
    check("...each a service type as NSBonjourServices spells one",
          [t for t in listed if not (isinstance(t, str) and shape.fullmatch(t))], [])
    check("...none twice, and in sorted order",
          (len(set(listed)) == len(listed), listed == sorted(listed)), (True, True))
    # The bridge says whether a type is listed from the same key of the
    # process's own bundle.
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("...and the bridge reads that key of the launcher's bundle",
          '[[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSBonjourServices"]' in src, True)


@tier("local")
def check_a_gksession_type_is_the_one_gamekit_made() -> None:
    """GKSession's Bonjour type for a session ID, as GameKit made it, from C++ and from the tool.

    A plain ID of 1 to 14 bytes of 0-9, a-z and '-' (not at either end) is
    the type itself; any other is fourteen characters of its HMAC-SHA1 under
    an empty key. The eight IDs are the ones the simulator was measured with:
    a capital, a '-' at the start, a space and fifteen bytes each take the
    hash. ios32::gkSessionServiceType is asked through m32run --gksession,
    and tools/gksession_type.py, which says the type to put in the plist, is
    run on the same eight.
    """
    print("\na GKSession's type is the one GameKit made")
    got, _ = _gksession_run()
    check("the bridge's rule gives the measured type for each session ID",
          {k: got.get(f"type:{k}") for k in _MEASURED}, _MEASURED)
    r = subprocess.run([sys.executable, str(ROOT / "tools/gksession_type.py"), "--", *_MEASURED],
                       capture_output=True, text=True, timeout=60)
    told = dict(reversed(line.split("\t", 1)) for line in r.stdout.splitlines() if "\t" in line)
    check("...and so does tools/gksession_type.py", (r.returncode, told), (0, _MEASURED))
    r = subprocess.run([sys.executable, str(ROOT / "tools/gksession_type.py"), "--plist", "--", "-edge"],
                       capture_output=True, text=True, timeout=60)
    check("...which writes the type as the plist lists it with --plist",
          r.stdout, "_f6r9sd8k9ss3mf._udp\t-edge\n")
    check("a type is put the way NSBonjourServices spells one",
          {k: got.get(f"listed:{k}") for k in _AS_LISTED}, _AS_LISTED)


@tier("local")
def check_an_empty_session_id_is_the_guests_bundle_identifier() -> None:
    """A nil or empty session ID reaches GameKit as the guest's bundle identifier.

    GameKit takes no session ID to mean its main bundle's identifier, which
    on a device was the game's, and makes its Bonjour type of that: two
    phones running a game met under it. Here GameKit's main bundle is the
    launcher's, and the guest would have advertised and browsed under Purple
    Emulator's type, where no phone running the game is. So the bridge passes
    the guest's own identifier for a nil or empty one. Anything else, the
    display name and the mode go as they came, and the guest is answered with
    what GameKit answers -- here the session it sent the init to. The probe's
    session is a class of its own below GKSession whose init writes down what
    it is handed and makes no session, which would go on the network.
    """
    print("\nan empty session ID is the guest's bundle identifier")
    got, _ = _gksession_run()
    want = {
        "nil": {"called": True, "session": _GUEST_ID, "name": None, "mode": 1,
                "answered_with_the_session": True},
        "empty": {"called": True, "session": _GUEST_ID, "name": "Player", "mode": 0,
                  "answered_with_the_session": True},
        "listed": {"called": True, "session": "probe", "name": None, "mode": 2,
                   "answered_with_the_session": True},
        "named": {"called": True, "session": "com.example.game-1.0", "name": "Player", "mode": 1,
                  "answered_with_the_session": True},
    }
    for case, w in want.items():
        check(f"a session ID that is {case}: what GameKit is handed",
              got.get(f"send:{case}"), w)
    # Only where the send reaches GameKit's own method, and the guest's
    # argument is replaced in its register before the send goes on.
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.find('strcmp(sel_name, "initWithSessionID:displayName:sessionMode:") == 0')
    arm = src[i:src.index("\n        }\n", i)] if i >= 0 else ""
    check("...where no class of the guest's answers the send first, in r2, before the send",
          ("guest_imps_.count(" in arm, "cpu.r[2] = handleFor((void*)own);" in arm,
           "[(NSBundle*)guestBundle() bundleIdentifier]" in arm, bool(arm) and "result.handled" not in arm),
          (True, True, True, True))


@tier("local")
def check_a_bonjour_type_is_said_with_whether_the_launcher_lists_it() -> None:
    """Each GKSession made says its type and whether NSBonjourServices lists it; other Bonjour says an unlisted type.

    A type the launcher does not list is refused on a device and nothing the
    guest is told says so: no peer is found and none finds it. So every
    session a guest makes says its session ID, its mode, the type it
    advertises or browses for and whether the list has it, and what to add
    where it has not. NSNetService's publishing init, NSNetServiceBrowser's
    search, DNSServiceRegister and DNSServiceBrowse, and CFNetService's
    register and browse say the same of a type that is not listed, once a
    type. An init or a publishing goes on as it came; a search is not put to
    the system (check_a_search_for_an_unlisted_type_begins_and_finds_nobody),
    but one a class of the guest's answers itself is still its own, as the
    browser of the probe's is. The probe has the launcher list
    _probe._udp alone. m32run cannot browse or register without going on the
    network, so the DNS-SD and CFNetService arms are read in the source.
    """
    print("\na Bonjour type is said with whether the launcher lists it")
    got, stderr = _gksession_run()
    own = service_type(_GUEST_ID)
    own_listed = own.rstrip(".")
    named = _MEASURED["com.example.game-1.0"]
    check("each GKSession made says one line, in the order they were made",
          _bridge_lines(stderr, "GKSession "), [
              f'GKSession "{_GUEST_ID}" (the guest\'s bundle identifier, for the nil session ID it '
              f"passed), mode client, browses for Bonjour type {own}: NSBonjourServices does not "
              f"list {own_listed}" + _REFUSED.format(t=own_listed),
              f'GKSession "{_GUEST_ID}" (the guest\'s bundle identifier, for the empty session ID it '
              f"passed), mode server, advertises Bonjour type {own}: NSBonjourServices does not "
              f"list {own_listed}" + _REFUSED.format(t=own_listed),
              'GKSession "probe", mode peer, advertises and browses for Bonjour type _probe._udp.: '
              "NSBonjourServices lists _probe._udp",
              f'GKSession "com.example.game-1.0", mode client, browses for Bonjour type {named}: '
              f"NSBonjourServices does not list {named.rstrip('.')}"
              + _REFUSED.format(t=named.rstrip(".")),
          ])
    check("NSNetService's publishing init says an unlisted type once, and a listed one not at all",
          (_bridge_lines(stderr, "-[NSNetService "), got.get("send:netservice")),
          (["-[NSNetService initWithDomain:type:name:port:] advertises Bonjour type "
            "_ios32probe._tcp.: NSBonjourServices does not list _ios32probe._tcp"
            + _REFUSED.format(t="_ios32probe._tcp")], {"made": 3}))
    check("NSNetServiceBrowser's search says its type, and the search goes on as it came",
          (_bridge_lines(stderr, "-[NSNetServiceBrowser "), got.get("send:browser")),
          (["-[NSNetServiceBrowser searchForServicesOfType:inDomain:] browses for Bonjour type "
            "_ios32probe._tcp.: NSBonjourServices does not list _ios32probe._tcp"
            + _REFUSED.format(t="_ios32probe._tcp")],
           {"called": True, "type": "_ios32probe._tcp."}))

    def said_before(src: str, arm_head: str, line: str, call: str) -> bool:
        i = src.find(arm_head)
        if i < 0:
            return False
        j = src.find("\n        if (sym == ", i + len(arm_head))
        arm = src[i:j if j >= 0 else len(src)]
        return line in arm and call in arm and arm.index(line) < arm.index(call)

    libc = read_source("core/src/bridge/libc_bridge.mm")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    check("DNS-SD's browse and register say an unlisted type before the daemon is asked",
          (said_before(libc, 'if (sym == "_DNSServiceBrowse") {',
                       'sayUnlistedBonjourType("DNSServiceBrowse", "browses for", type);',
                       "DNSServiceBrowse(\n"),
           said_before(libc, 'if (sym == "_DNSServiceRegister") {',
                       'sayUnlistedBonjourType("DNSServiceRegister", "advertises", type);',
                       "DNSServiceRegister(\n")),
          (True, True))
    check("...and CFNetService's browse and register",
          (said_before(cg, 'if (sym == "_CFNetServiceBrowserSearchForServices") {',
                       'sayUnlistedBonjourType("CFNetServiceBrowserSearchForServices", "browses for", ',
                       "CFNetServiceBrowserSearchForServices(browser"),
           said_before(cg, 'if (sym == "_CFNetServiceRegisterWithOptions") {',
                       'sayUnlistedBonjourType("CFNetServiceRegisterWithOptions", "advertises", ',
                       "CFNetServiceRegisterWithOptions(svc")),
          (True, True))


@tier("mac")
def check_a_search_for_an_unlisted_type_begins_and_finds_nobody() -> None:
    """A guest that looks for a Bonjour type the launcher does not list is told its search began, and finds nobody.

    Today's system refuses such a search as it is asked for, which no iOS a
    guest was written for did. A logging library that many apps carry browses
    for its viewer as it starts, and told no, it made another browser at the
    next turn of its loop, for as long as the app ran. What a guest is told
    is what an iPhone 5 on iOS 9 says of a type nobody offers
    (tools/devprobe/cases/fw_bonjour_search.m), by all three ways: the search
    begins, a second one of the same browser is refused as in progress
    (-72003), and the stop is told at a later turn, with the guest's own
    error where it hands one in. A listed type, in letters of either case,
    and what is no service type are the system's to answer.
    """
    print("\na search for an unlisted Bonjour type begins and finds nobody")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--bonjour-nobody", "--classes", "0"],
                           capture_output=True, text=True, timeout=120, env={**os.environ, "IOS32_TRACE": "0"})
    said = dict(re.findall(r"^  ([^:\n]+): (.*)$", r.stdout, re.M))
    check("only a type the list has in no spelling is one that finds nobody",
          {k.split()[-1]: v for k, v in said.items() if k.startswith("finds nobody ")},
          {"_ios32probe._tcp.": "1", "_probe._udp.": "0", "_PROBE._udp": "0", "_mixed._tcp": "0", "http": "0"})
    check("NSNetServiceBrowser's delegate is told the search began, and later of its stop",
          [said.get(f"NSNetServiceBrowser, {when}") for when in (
              "as it is asked", "later", "asked again", "as it is stopped", "after the stop",
              "and searching once more")],
          ["will-search", "nothing", "did-not-search-72003", "nothing", "stopped", "will-search"])
    check("CFNetServiceBrowser's search is answered so, and its callback told of the stop with the guest's error",
          [said.get(f"CFNetServiceBrowser, {when}") for when in (
              "searching", "asked again", "asked for domains", "as it is stopped", "after the stop")],
          ["1, error 0, told 0 of 0", "0, error -72003, told 0 of 0", "0, error -72003, told 0 of 0",
           "0, error 42, told 0 of 0", "0, error 0, told 1 of 42"])
    check("DNSServiceBrowse gives a socket with nothing to read, closed with the browse",
          said.get("DNSServiceBrowse"), "0, a socket 1, 0 to read, closed 1")


# How many GKSession types tools/gksession_census.py found in the apps of the
# corpus on 2026-12-20 (511 apps that use GKSession or the peer picker, the
# session ID read from the code of 270) and the plists list: 339 found, less
# the 25 that are a session ID as it stands, which read as the names of apps
# and are not listed (decided 2026-12-20).
_CENSUS_TYPES = 314

# A hashed GKSession type: fourteen characters of an HMAC-SHA1, which name
# nothing.
_HASHED = re.compile(r"_[0-9a-v]{14}\._udp")

# The protocol types the launcher lists besides GKSession's, each the name of
# a protocol -- what is spoken over the service -- and not of a company, a
# product, an app or a library. They are the ones of that kind among the
# "_name._tcp" and "_name._udp" strings in the executables of the corpus's
# apps that use NSNetService, DNS-SD or CFNetService (2026-12-20). In the order
# Python's sorted() puts them, none twice; a type added here is added where it
# sorts in both plists too (docs/bridge.md, "GameKit's GKSession and the local
# network").
_PROTOCOL_TYPES = (
    "_afpovertcp._tcp", "_airplay._tcp", "_apple-sasl._tcp", "_daap._tcp", "_dpap._tcp",
    "_eppc._tcp", "_ftp._tcp", "_gntp._tcp", "_hap._tcp", "_home-sharing._tcp", "_http._tcp",
    "_ica-networking._tcp", "_ipp._tcp", "_ipps._tcp", "_ldap._tcp", "_net-assistant._udp",
    "_nfs._tcp", "_pdl-datastream._tcp", "_presence._tcp", "_printer._tcp", "_raop._tcp",
    "_rfb._tcp", "_riousbprint._tcp", "_scanner._tcp", "_sftp-ssh._tcp", "_sip._tcp", "_sip._udp",
    "_sips._tcp", "_sleep-proxy._udp", "_smb._tcp", "_ssh._tcp", "_stun._udp", "_telnet._tcp",
    "_touch-able._tcp", "_turn._tcp", "_turn._udp", "_turns._tcp", "_webdav._tcp",
    "_workstation._tcp", "_xmpp-client._tcp",
)


@tier("anywhere")
def check_the_launcher_lists_the_census_types_and_the_protocol_types() -> None:
    """Both plists list the hashed GKSession types the census found and the protocol types of the table, and nothing else.

    The launcher's list cannot be added to while a guest runs, so it is made
    beforehand. Its GKSession types come from the apps, by
    tools/gksession_census.py: the type of each session ID read from an
    app's code, and of its bundle identifier where it passes nil or the ID
    was not read. The census of 2026-12-20 found 339, the type the list began
    with among them, and the plists list the 314 of them that are a hash --
    fourteen of 0-9 and a-v, which name nothing. The other 25 are a session ID
    GameKit took as it stood, which read as the names of apps, and are not
    listed. Its other types are _PROTOCOL_TYPES, each the name of a protocol,
    "_name._tcp" or "_name._udp" with a name of 1 to 15 letters, digits and
    '-', as NSBonjourServices spells a type, and none of them reads as a hash,
    so that the two halves are told apart. The list is exactly the two: a
    type that is neither -- a session ID taken as it stood, an NSNetService
    type named for its app -- fails here, and is put in the table first if it
    is a protocol's.
    """
    print("\nthe launcher lists the census types and the protocol types")
    plain = launcher_info().get("NSBonjourServices")
    jit = plistlib.load(open(ROOT / "ios32/Info-JIT.plist", "rb")).get("NSBonjourServices")
    listed = plain if isinstance(plain, list) else []
    check("both plists list the same types, sorted, none twice",
          (listed == jit, listed == sorted(listed), len(set(listed)) == len(listed)), (True, True, True))
    hashed = [t for t in listed if isinstance(t, str) and _HASHED.fullmatch(t)]
    check(f"...at least the {_CENSUS_TYPES} hashed GKSession types the census found, the first type among them",
          (len(hashed) >= _CENSUS_TYPES, "_7hi4t6fedt5td3._udp" in hashed), (True, True))
    check("...every protocol type of the table",
          [t for t in _PROTOCOL_TYPES if t not in listed], [])
    check("...and nothing else: no type that is neither a hash nor the table's, such as a session ID "
          "GameKit took as it stood",
          [t for t in listed if not (isinstance(t, str) and (_HASHED.fullmatch(t) or t in _PROTOCOL_TYPES))], [])
    shape = re.compile(r"_[A-Za-z0-9-]{1,15}\._(?:tcp|udp)")
    check("the table's types are each a service type as NSBonjourServices spells one",
          [t for t in _PROTOCOL_TYPES if not shape.fullmatch(t)], [])
    check("...sorted, none twice, and none of them read as a hash",
          (list(_PROTOCOL_TYPES) == sorted(_PROTOCOL_TYPES), len(set(_PROTOCOL_TYPES)) == len(_PROTOCOL_TYPES),
           [t for t in _PROTOCOL_TYPES if _HASHED.fullmatch(t)]),
          (True, True, []))


# A send of the init in a few instructions, as `clang -target armv7-apple-ios5.0
# -c` assembled each (Thumb at 0x1000, ARM at 0x2000), and what the census
# reads r2 as at the send. The image they are read in has the reference to
# the init's selector at 0x8000, the CFStrings "probe-session" at 0x9000,
# "Mixed14Chars99" at 0x9010 and "from-a-global" at 0x9020, a global NSString *
# at 0x9100 that holds 0x9020, and the fragment's own words. Every Thumb one
# but the last loads the selector as
#   movw r1, #0x6ff4; movt r1, #0; add r1, pc (pc 0x100c); ldr r1, [r1]
_SEL_THUMB = "46f6f471c0f200017944" "0968"
# and every ARM one but the second as
#   movw r1, #0x5ff0; movt r1, #0; ldr r1, [pc, r1] (pc 0x2010)
_SEL_ARM = "f01f05e3001040e3" "01109fe7"
_FRAGMENTS = [
    # movw r2, #0x7fe8; movt r2, #0; add r2, pc (pc 0x1018); bl
    ("Thumb, a CFString by movw/movt and an add of pc", True,
     _SEL_THUMB + "47f6e872c0f20002" "7a44" "fff7f3ff", [("name", "probe-session")]),
    # movs r2, #0; bl
    ("Thumb, nil", True, _SEL_THUMB + "0022" "fff7f7ff", [("nil", None)]),
    # mov r2, r4 (what the caller passed); bl
    ("Thumb, a session ID passed in", True, _SEL_THUMB + "2246" "fff7f7ff", [("unread", None)]),
    # ldr r2, [pc, #4] (0x1014); add r2, pc (pc 0x1012); bl; .long 0x7ffe
    ("Thumb, a pc-relative ldr of a literal", True,
     _SEL_THUMB + "014a" "7a44" "fff7f6ff" "fe7f0000", [("name", "Mixed14Chars99")]),
    # movw r2, #0x80e8; movt r2, #0; add r2, pc (0x9100); ldr r2, [r2]; bl
    ("Thumb, a global NSString *", True,
     _SEL_THUMB + "48f2e802c0f20002" "7a44" "1268" "fff7f2ff", [("name", "from-a-global")]),
    # movw r2, #0x7fe8; movt r2, #0; add r2, pc; b.w (a tail call)
    ("Thumb, a tail call", True,
     _SEL_THUMB + "47f6e872c0f20002" "7a44" "fff7f3bf", [("name", "probe-session")]),
    # movw r2, #0x7ff4; movt r2, #0; add r2, pc (0x9000); bl _other;
    # movw r1, #0x6fe6; movt r1, #0; add r1, pc (pc 0x101a); ldr r1, [r1]; bl
    ("Thumb, a CFString lost to a call before the send", True,
     "47f6f472c0f20002" "7a44" "fff7f9ff" "46f6e671c0f20001" "7944" "0968" "fff7f1ff",
     [("unread", None)]),
    # movw r2, #0x6fe4; movt r2, #0; add r2, pc, r2 (pc 0x201c); bl
    ("ARM, a CFString by movw/movt and an add of pc", False,
     _SEL_ARM + "e42f06e3002040e3" "02208fe0" "f8ffffeb", [("name", "probe-session")]),
    # ldr r1, [pc, #16] (0x5ff4); ldr r1, [pc, r1] (pc 0x200c);
    # ldr r2, [pc, #12] (0x6ffc); add r2, pc, r2 (pc 0x2014); bl; bx lr; the two words
    ("ARM, the selector and a CFString by literals and ldr rX, [pc, rY]", False,
     "10109fe5" "01109fe7" "0c209fe5" "02208fe0" "faffffeb" "1eff2fe1" "f45f0000" "fc6f0000",
     [("name", "Mixed14Chars99")]),
    # mov r2, #0; bl
    ("ARM, nil", False, _SEL_ARM + "0020a0e3" "faffffeb", [("nil", None)]),
    # ldr r2, [r4, #8] (r4 not known); bl
    ("ARM, a session ID loaded from what is not known", False,
     _SEL_ARM + "082094e5" "faffffeb", [("unread", None)]),
]


@tier("anywhere")
def check_the_census_reads_the_session_id_from_the_code() -> None:
    """tools/gksession_census.py reads the session ID a send of GKSession's init passes, or says it is nil or not known.

    The census follows constants through the registers, one function
    straight through, and at a call made with the init's selector in r1 reads
    r2: a CFString of the image is the session ID, nought is nil, and anything
    else is not known, for which the app's bundle identifier's type is listed
    as well. The fragments are what compilers of the era wrote: the selector
    and the string by movw/movt and an add of pc, in Thumb and ARM; ARM's
    literal and `ldr rX, [pc, rY]`; a Thumb pc-relative ldr; a global
    NSString * read once more; a tail call. A session ID the caller passed in,
    or one loaded from an address not known, is not known, and so is a
    string whose register a call in between may have changed.
    """
    print("\nthe census reads the session ID from the code")
    from tools import gksession_census as census  # noqa: PLC0415

    for what, thumb, hexbytes, want in _FRAGMENTS:
        code = bytes.fromhex(hexbytes)
        start = 0x1000 if thumb else 0x2000
        words = {0x9100: 0x9020}
        for i in range(0, len(code) - 3, 2 if thumb else 4):
            words[start + i] = int.from_bytes(code[i:i + 4], "little")
        image = census.Image({0x9000: "probe-session", 0x9010: "Mixed14Chars99",
                              0x9020: "from-a-global"}, {0x8000}, words.get)
        got = [(c.kind, c.session) for c in census.session_calls(code, start, thumb, image)]
        check(what, got, want)


def _compile_armv7(tmp: Path, name: str, source: str, thumb: bool, language: str = "objective-c") -> Path:
    """An armv7 object of `source`, standing for an app's executable."""
    src = tmp / f"{name}.src"
    src.write_text(source)
    sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    out = tmp / f"{name}.o"
    r = subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-target", "armv7-apple-ios5.0",
                        "-isysroot", sdk, "-mthumb" if thumb else "-marm", "-O1", "-fno-objc-arc",
                        "-x", language, "-c", str(src), "-o", str(out)],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        print(r.stderr)
    return out


def _app(folder: Path, name: str, bundle_id: str, executable: Path) -> Path:
    app = folder / f"{name}.app"
    app.mkdir(parents=True)
    (app / "Info.plist").write_bytes(plistlib.dumps(
        {"CFBundleIdentifier": bundle_id, "CFBundleExecutable": name, "CFBundleName": name}))
    (app / name).write_bytes(executable.read_bytes())
    return app


_GKSESSION = """@interface GKSession
+ (id)alloc;
- (id)initWithSessionID:(id)sessionID displayName:(id)name sessionMode:(int)mode;
@end
"""


@tier("mac")
def check_the_census_lists_what_each_app_needs() -> None:
    """tools/gksession_census.py, run on apps, lists each one's types as GameKit makes them, sorted, none twice.

    Five apps are made of armv7 objects clang compiles, and the census is run
    on a folder of three (and one in a folder it is told to skip), an .ipa and
    an .app. One, in Thumb, passes "a-b-c", nil and its caller's ID: the type
    of "a-b-c" and of its bundle identifier. One, in ARM and in an .ipa,
    passes a global NSString * that holds "Mixed14Chars99": that type alone.
    One uses the peer picker and sends no init: its bundle identifier's type.
    One has an NSNetService and a "_name._tcp" in it, written in its line and
    not listed; one uses no Bonjour and has no line. --plist writes the types
    together, as the plist spells them, in sorted() order and none twice; the
    session IDs and bundle identifiers are ones the simulator was measured
    with. Four processes write what one does.
    """
    print("\nthe census lists what each app needs")
    with tempfile.TemporaryDirectory() as tmpd:
        tmp = Path(tmpd)
        corpus = tmp / "corpus"
        thumb = _compile_armv7(tmp, "thumb", _GKSESSION + """
id named(void) { return [[GKSession alloc] initWithSessionID:@"a-b-c" displayName:0 sessionMode:1]; }
id none(void) { return [[GKSession alloc] initWithSessionID:0 displayName:@"Player" sessionMode:0]; }
id passed(id sessionID) { return [[GKSession alloc] initWithSessionID:sessionID displayName:0 sessionMode:2]; }
""", True)
        arm = _compile_armv7(tmp, "arm", _GKSESSION + """
id kSessionID = @"Mixed14Chars99";
id fromGlobal(void) { return [[GKSession alloc] initWithSessionID:kSessionID displayName:0 sessionMode:2]; }
""", False)
        picker = _compile_armv7(tmp, "picker", """@interface GKPeerPickerController
+ (id)new;
@end
id picker(void) { return [GKPeerPickerController new]; }
""", True)
        netservice = _compile_armv7(tmp, "netservice", """@interface NSNetService
+ (id)alloc;
- (id)initWithDomain:(id)domain type:(id)type name:(id)name port:(int)port;
@end
id service(void) { return [[NSNetService alloc] initWithDomain:@"" type:@"_ios32census._tcp." name:@"x" port:1]; }
""", True)
        plain = _compile_armv7(tmp, "plain", "int plus(int x) { return x + 1; }\n", True, "c")
        skipped = _compile_armv7(tmp, "skipped", _GKSESSION + """
id named(void) { return [[GKSession alloc] initWithSessionID:@"skipped" displayName:0 sessionMode:1]; }
""", True)
        _app(corpus, "Thumb", "com.example.game-1.0", thumb)
        _app(corpus, "Service", "com.example.service", netservice)
        _app(corpus, "Plain", "com.example.plain", plain)
        _app(corpus / "old", "Skipped", "com.example.skipped", skipped)
        _app(tmp, "Picker", "fifteen-chars15", picker)
        staged = _app(tmp / "stage" / "Payload", "Arm", "com.example.arm", arm)
        with zipfile.ZipFile(tmp / "Arm.ipa", "w") as z:
            for f in sorted(staged.iterdir()):
                z.write(f, f"Payload/Arm.app/{f.name}")

        def run(*args: str) -> subprocess.CompletedProcess:
            return subprocess.run([sys.executable, str(ROOT / "tools/gksession_census.py"), *args,
                                   "--skip", "old", str(corpus), str(tmp / "Arm.ipa"),
                                   str(tmp / "Picker.app")],
                                  capture_output=True, text=True, timeout=300)

        one = run("--plist", "-o", str(tmp / "apps.jsonl"))
        lines = [json.loads(x) for x in (tmp / "apps.jsonl").read_text().splitlines()]
        four = run("-j", "4")
        want = ["_873dun26c6ber4._udp", "_a-b-c._udp", "_dimm7ctnbf0qjc._udp", "_t3fv75qvf6l532._udp"]
        check("--plist writes each app's types together, sorted, none twice",
              (one.returncode, one.stdout.splitlines()), (0, want))
        check("...each as GameKit makes it, written as the plist spells it",
              [t for t in want if service_type(t[1:-len("._udp")]) != t + "."], [])
        check("...and says what it read",
              one.stderr.strip().splitlines()[-1:],
              ["5 apps read, 0 of them not; 3 use GKSession or the peer picker, a session ID read "
               "in 2; 4 types, 2 from session IDs and 2 from bundle identifiers"])
        by_app = {Path(x["path"]).name: x for x in lines}
        check("an app's line is written where it uses Bonjour, the skipped folder passed over",
              sorted(by_app), ["Arm.ipa", "Picker.app", "Service.app", "Thumb.app"])
        app = by_app.get("Thumb.app", {})
        check("Thumb: a session ID, nil and one passed in -- its bundle identifier's type as well",
              ([(c.get("session"), bool(c.get("unread"))) for c in app.get("calls", [])],
               app.get("types"), app.get("bundle_type")),
              ([("a-b-c", False), (None, False), (None, True)],
               ["_a-b-c._udp", "_dimm7ctnbf0qjc._udp"],
               {"type": "_dimm7ctnbf0qjc._udp", "because": "a nil session ID; a session ID not read"}))
        app = by_app.get("Arm.ipa", {})
        check("ARM, in an .ipa: a global NSString * -- that type alone",
              (app.get("bundle_id"), [c.get("session") for c in app.get("calls", [])],
               app.get("types"), app.get("bundle_type")),
              ("com.example.arm", ["Mixed14Chars99"], ["_t3fv75qvf6l532._udp"], None))
        app = by_app.get("Picker.app", {})
        check("the peer picker alone: its bundle identifier's type",
              (app.get("marks"), app.get("types"), app.get("bundle_type")),
              (["peer_picker"], ["_873dun26c6ber4._udp"],
               {"type": "_873dun26c6ber4._udp", "because": "the peer picker alone"}))
        app = by_app.get("Service.app", {})
        check("NSNetService and its type are written down, and not listed",
              (app.get("marks"), app.get("bonjour_strings"), "types" in app),
              (["netservice"], ["_ios32census._tcp."], False))
        check("four processes write the lines one does, on stdout without --plist",
              (four.returncode, len(lines), [json.loads(x) for x in four.stdout.splitlines()] == lines),
              (0, 4, True))

"""The stores the launcher carries no usage string for, answered as refused.

Since iOS 10 an app that touches a protected store with no
NS...UsageDescription for it is ended by TCC, and a guest's request is the
launcher's. The launcher carries six strings; for the photo library's reading,
the contacts, the calendars and reminders, the motion coprocessor, speech
recognition, Siri, Apple Music and the homes the owner chose (2026-12-20) to
answer instead, as an iPhone 5 of iOS 9.0.2 whose owner said no -- the way the
address book, ALAssetsLibrary and the music library were already answered. See
core/src/bridge/objc_bridge/standins_privacy.mm.

m32run --privacy-standins makes the guest's sends the way the guest makes them
(core/host/m32run/probe_privacystandins.cpp): the class looked up three ways,
the status, the request with a block of guest code that writes down what it was
called with and whether _pthread_main_np said it ran on the main thread, and a
fetch.
"""

from __future__ import annotations

import functools
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, launcher_info, read_source
from tests.harness import tier  # noqa: E402

# The framework's class, and the stand-in a guest is given for it.
_STAND_INS = {
    "PHPhotoLibrary": "Ios32PhotoLibrary",
    "PHFetchResult": "Ios32PhotoFetchResult",
    "PHAsset": "Ios32PhotoAsset",
    "PHCollection": "Ios32PhotoCollection",
    "PHAssetCollection": "Ios32PhotoAssetCollection",
    "PHCollectionList": "Ios32PhotoCollectionList",
    "PHImageManager": "Ios32PhotoImageManager",
    "PHCachingImageManager": "Ios32PhotoCachingImageManager",
    "CNContactStore": "Ios32ContactStore",
    "EKEventStore": "Ios32EventStore",
    "CMMotionActivityManager": "Ios32MotionActivityManager",
    "CMStepCounter": "Ios32StepCounter",
    "CMPedometer": "Ios32Pedometer",
    "CMAltimeter": "Ios32Altimeter",
    "SFSpeechRecognizer": "Ios32SpeechRecognizer",
    "INPreferences": "Ios32SiriPreferences",
    "SKCloudServiceController": "Ios32CloudServiceController",
    "HMHomeManager": "Ios32HomeManager",
}

# The strings the launcher does not carry, which is why each is answered here.
_NOT_CARRIED = (
    "NSPhotoLibraryUsageDescription", "NSContactsUsageDescription", "NSCalendarsUsageDescription",
    "NSCalendarsFullAccessUsageDescription", "NSCalendarsWriteOnlyAccessUsageDescription",
    "NSRemindersUsageDescription", "NSRemindersFullAccessUsageDescription", "NSMotionUsageDescription",
    "NSSpeechRecognitionUsageDescription", "NSSiriUsageDescription", "NSAppleMusicUsageDescription",
    "NSHomeKitUsageDescription",
)


# The probe asks frameworks of the Mac's that keep the person's settings --
# EventKit makes an event -- so it runs where nothing of the person's can be
# written: no file under ~/Library, and no word with the preferences daemon or
# the privacy one.
_SANDBOX = ("(version 1)(allow default)"
            '(deny file-write* (subpath "{home}/Library"))'
            '(deny mach-lookup (global-name "com.apple.cfprefsd.agent")'
            ' (global-name "com.apple.cfprefsd.daemon")'
            ' (global-name "com.apple.tccd") (global-name "com.apple.tccd.system"))')


@functools.lru_cache(maxsize=None)
def _probe_run() -> tuple[dict, str]:
    command = [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--privacy-standins"]
    if os.path.exists("/usr/bin/sandbox-exec"):
        command = ["/usr/bin/sandbox-exec", "-p", _SANDBOX.format(home=os.path.expanduser("~")), *command]
    r = subprocess.run(command, capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    got: dict = {}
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


def _error(domain: str, code: int) -> dict:
    return {"domain": domain, "code": code}


def _later(got: dict, *args, main: bool) -> tuple:
    """A completion that came once, later, with these arguments, on the main
    thread or not -- and, for one that comes on the main queue, not before the
    send returned, which only the main run loop this probe turns could have
    delivered."""
    if not isinstance(got, dict):
        return ("not a line", got)
    seen = tuple(got.get(f"a{i + 1}") for i in range(len(args)))
    return (got.get("calls"), seen, got.get("main"), got.get("at_return") if main else 0)


def _count(value) -> object:
    return value.get("count") if isinstance(value, dict) else value


def _between(text: str, start: str, end: str) -> str:
    """From `start` to the first `end` after it, or nothing where there is no
    `start`: a tree without the change reads as one with nothing in it."""
    at = text.find(start)
    if at < 0:
        return ""
    stop = text.find(end, at)
    return text[at:stop if stop >= 0 else len(text)]


def _read(rel: str) -> str:
    path = ROOT / rel
    return path.read_text() if path.exists() else ""


@tier("anywhere")
def check_a_refused_store_is_answered_by_a_stand_in() -> None:
    """Each store the launcher has no string for is substituted where the guest names it.

    The substitution is substitutedClassName's, which a class bind, objc_getClass,
    NSClassFromString and dlsym of OBJC_CLASS_$_ all ask, so a guest that links
    the framework weakly or looks the class up by name is given the same
    stand-in. The stand-ins need nothing of UIKit and are built on every host,
    which is what lets the harness run them.
    """
    print("\na refused store is answered by a stand-in")
    src = read_source("core/src/bridge/objc_bridge.mm")
    sub = _between(src, "static const char* substitutedClassName(const char* want, bool metal) {", "\n}\n")
    table = re.findall(r'\{"(\w+)", "(Ios32\w+)"\}', _between(sub, "kRefused[] = {", "};"))
    check("substitutedClassName names every refused store's class, and only those",
          dict(table), _STAND_INS)
    check("...each stand-in is a class of the bridge's",
          sorted(n for n in _STAND_INS.values()
                 if not re.search(r"^@implementation %s\b" % n, src, re.M)), [])
    check("...and the four ways a guest names a class all ask it",
          (src.count("want = substitutedClassName(want, metal);"),
           src.count("objc_getClass(substitutedClassName(") >= 3), (1, True))
    whole = _read("core/src/bridge/objc_bridge.mm")
    at = whole.find('#include "objc_bridge/standins_privacy.mm"')
    check("the stand-ins are built on every host, the harness included",
          at >= 0 and whole[:at].count("#if TARGET_OS_IPHONE") == whole[:at].count("#endif")
          and at < whole.find('#include "objc_bridge/standins_small_views.mm"'), True)
    part = _read("core/src/bridge/objc_bridge/standins_privacy.mm")
    check("...and need nothing of UIKit", (bool(part), sorted(set(re.findall(r"\bUI[A-Z]\w*", part)))),
          (True, []))
    info = launcher_info()
    check("the launcher carries none of the strings that would let these stores through",
          sorted(k for k in _NOT_CARRIED if k in info), [])
    check("...and still carries the ones it asks with, whose classes are left alone",
          (all(k in info for k in ("NSCameraUsageDescription", "NSMicrophoneUsageDescription",
                                   "NSLocationWhenInUseUsageDescription", "NSPhotoLibraryAddUsageDescription",
                                   "NSBluetoothAlwaysUsageDescription", "NSLocalNetworkUsageDescription")),
           any(f'"{c}"' in sub for c in ("CMMotionManager", "AVCaptureDevice", "CLLocationManager",
                                         "CBCentralManager"))), (True, False))
    # A refusal says so once a question, with the class the guest named.
    check("a refusal says so, once a question, naming the guest's class",
          ('if (!said.insert(key).second) return;' in part,
           'ios32: the guest asked for %s (%c[%s %s]); Purple Emulator does not open it, and answers "\n'
           '              @"as a phone whose owner has said no"' in part,
           'ios32: the guest asked for %s (%c[%s %s]); an iPhone 5 has none, and Purple Emulator "\n'
           '              @"answers as one"' in part), (True, True, True))
    # A literal that carries no signature is given the shape of the store's
    # completion by its selector, as the era's other completions are.
    blocks = _between(src, "const char* blockSignatureFor(const char* selector) {", "\n}\n")
    check("a completion with no signature of its own is given its store's shape",
          [s for s, sig in (("requestAuthorization:", "v@?q"), ("requestSiriAuthorization:", "v@?q"),
                            ("requestAccessForEntityType:completionHandler:", "v@?c@"),
                            ("fetchRemindersMatchingPredicate:completion:", "v@?@"),
                            ("queryActivityStartingFromDate:toDate:toQueue:withHandler:", "v@?@@"),
                            ("queryStepCountStartingFrom:to:toQueue:withHandler:", "v@?q@"),
                            ("queryPedometerDataFromDate:toDate:withHandler:", "v@?@@"),
                            ("recognitionTaskWithRequest:resultHandler:", "v@?@@"))
           if f'{{"{s}", "{sig}"}}' not in blocks], [])
    # The music library's stand-in, which is UIKit's side of the bridge and so
    # not the harness's, answers iOS 9.3's question the same way.
    media = _between(src, "@implementation Ios32MediaLibrary", "@end")
    check("the music library answers its request as refused, later and off the main queue",
          ("+ (void)requestAuthorization:(void (^)(NSInteger))handler {" in media,
           "dispatch_async(ios32RefusalQueue(), ^{ handler(2); });" in media), (True, True))
    # The two the era's own frameworks reach, refused rather than rebuilt before the rest were: TCC ended the
    # process for a guest that reached the music library, and for one whose ALAssetsLibrary it was.
    check("...the music library and its queries are an empty one",
          ('if (strcmp(want, "MPMediaLibrary") == 0) want = "Ios32MediaLibrary";' in src,
           'if (strcmp(want, "MPMediaQuery") == 0) want = "Ios32MediaQuery";' in src,
           "- (NSArray*)items { return @[]; }" in src),
          (True, True, True))
    check("...and the photo library of ALAssetsLibrary is one whose owner said no",
          ('if (strcmp(want, "ALAssetsLibrary") == 0) want = "Ios32AssetsLibrary";' in src,
           "+ (NSInteger)authorizationStatus { return 2; }\n+ (void)disableSharedPhotoStreamsSupport" in src,
           "code:-3311" in src),
          (True, True, True))


@tier("local")
def check_a_guests_sends_to_a_refused_store_reach_the_stand_in() -> None:
    """The guest's lookups give the stand-in, and nothing reaches a class of the framework's name.

    The probe makes a class of its own under each framework's name the process
    does not already have, whose every method counts the sends that reach it,
    and where the framework's own class is there -- the Mac's frameworks
    m32run links load most of them -- makes that class's own methods of the
    names it sends count instead; then the guest asks.
    """
    print("\na guest's sends to a refused store reach the stand-in")
    got, _ = _probe_run()
    check("the probe ran to its end", (got.get("(exit)"), "decoys" in got), (None, True))
    seen = {}
    for name, stand_in in _STAND_INS.items():
        line = got.get(f"class:{name}")
        seen[name] = (line.get("objc_getClass"), line.get("NSClassFromString"),
                      line.get("symbol")) if isinstance(line, dict) else line
    check("objc_getClass, NSClassFromString and dlsym of the class's symbol each give the stand-in",
          {n: v for n, v in seen.items() if v != (_STAND_INS[n],) * 3}, {})
    decoys = got.get("decoys", {})
    check("...and no send reached a class of the framework's name, the framework's own or the probe's",
          (decoys.get("calls"), decoys.get("made", 0) + len(decoys.get("already", [])),
           decoys.get("hooked", 0) > 0 or not decoys.get("already")),
          (0, len(_STAND_INS), True))


@tier("local")
def check_a_refused_store_answers_as_a_phone_whose_owner_said_no() -> None:
    """Status, request, completion and fetch, store by store, as a refused iPhone 5 of iOS 9.

    Denied from the start; a request answered with it later, on the queue the
    framework's header names -- never in the caller's frame, and where the
    header says "an arbitrary queue" not on the main one; a fetch that reads
    nothing; a change refused without running the guest's change block.
    """
    print("\na refused store answers as a phone whose owner said no")
    got, stderr = _probe_run()
    nothing = {"class": "Ios32PhotoFetchResult", "count": 0}
    # The photo library: PHAuthorizationStatusDenied (2), on an arbitrary
    # serial queue; an empty fetch result; a change refused.
    check("photos: Denied, and asked, Denied again off the main thread",
          (got.get("photos:authorizationStatus"), _later(got.get("photos:requestAuthorization"), 2, main=False)),
          (2, (1, (2,), False, 0)))
    check("...a change fails later with the refused app's error, and its block is not run",
          (_later(got.get("photos:performChanges"), 0, _error("NSCocoaErrorDomain", 2047), main=False),
           got.get("photos:performChanges", {}).get("changes_run"),
           got.get("photos:performChangesAndWait")),
          ((1, (0, _error("NSCocoaErrorDomain", 2047)), False, 0), 0,
           {"answer": 0, "error": _error("NSCocoaErrorDomain", 2047), "changes_run": 0}))
    check("...and every fetch is an empty fetch result",
          got.get("photos:fetch"), {"assets": nothing, "collections": nothing, "lists": nothing, "top": nothing})
    check("...and an image manager loads nothing and calls nothing",
          got.get("photos:requestImage"), {"manager": "Ios32PhotoImageManager", "answer": 0, "calls": 0})
    # The contacts: CNAuthorizationStatusDenied, and CNErrorCodeAuthorizationDenied
    # wherever the header says a refused app gets an error.
    denied = _error("CNErrorDomain", 100)
    check("contacts: Denied, and asked, NO with CNErrorCodeAuthorizationDenied off the main thread",
          (got.get("contacts:authorizationStatus"), _later(got.get("contacts:requestAccess"), 0, denied, main=False)),
          (2, (1, (0, denied), False, 0)))
    check("...a fetch is nil with the error, an enumeration NO with its block never called, a save NO",
          (got.get("contacts:unifiedContacts"), got.get("contacts:enumerateContacts"),
           got.get("contacts:executeSaveRequest"), got.get("contacts:defaultContainerIdentifier")),
          ({"answer": None, "error": denied}, {"answer": 0, "error": denied, "calls": 0},
           {"answer": 0, "error": denied}, None))
    # The calendars and reminders: EKAuthorizationStatusDenied for both, a
    # request answered NO with no error, a store with no calendars.
    cal = got.get("calendars:fetch", {})
    check("calendars: Denied for events and reminders, and asked, NO with no error off the main thread",
          (got.get("calendars:authorizationStatus"), _later(got.get("calendars:requestAccess"), 0, None, main=False)),
          ({"events": 2, "reminders": 2}, (1, (0, None), False, 0)))
    check("...no calendars, no events, no default calendar, and a save fails with EKErrorNoCalendar",
          (_count(cal.get("calendars")), _count(cal.get("events")), cal.get("default"),
           got.get("calendars:saveEvent")),
          (0, 0, None, {"answer": 0, "error": _error("EKErrorDomain", 1)}))
    # An event of EventKit's own class on the stand-in store, where the
    # process has EventKit (the Mac's does): made, keeping its title, and
    # refused as the rest; and EventKit's own questions of the store said.
    event = got.get("calendars:event")
    if event != "no EventKit":
        check("...an event EventKit makes on the stand-in store keeps what it is given, and is refused",
              (event, "ios32: the framework asked the stand-in EKEventStore for -" in stderr),
              ({"event": "EKEvent", "title": "probe", "answer": 0, "error": _error("EKErrorDomain", 1)}, True))
    reminders = got.get("calendars:fetchReminders", {})
    check("...and a reminders fetch answers an empty array later, off the main thread",
          (reminders.get("calls"), _count(reminders.get("a1")), reminders.get("main")), (1, 0, False))
    # Speech recognition: SFSpeechRecognizerAuthorizationStatusDenied is 1.
    task = got.get("speech:recognitionTask", {})
    check("speech: Denied (1), and asked, 1 again off the main thread",
          (got.get("speech:authorizationStatus"), _later(got.get("speech:requestAuthorization"), 1, main=False)),
          (1, (1, (1,), False, 0)))
    check("...a recognizer that is not available, whose task completes at once with an error on its "
          "queue, the main one",
          (task.get("available"), task.get("task"), task.get("state"),
           _later(task, None, _error("kAFAssistantErrorDomain", 1700), main=True)),
          (0, "Ios32SpeechRecognitionTask", 4, (1, (None, _error("kAFAssistantErrorDomain", 1700)), True, 0)))
    # Siri, Apple Music and the homes.
    check("Siri: Denied (2), and asked, 2 off the main thread",
          (got.get("siri:authorizationStatus"), _later(got.get("siri:requestAuthorization"), 2, main=False)),
          (2, (1, (2,), False, 0)))
    check("Apple Music: Denied (1), and asked, 1 off the main thread; capabilities none, "
          "SKErrorCloudServicePermissionDenied",
          (got.get("music:authorizationStatus"), _later(got.get("music:requestAuthorization"), 1, main=False),
           _later(got.get("music:requestCapabilities"), 0, _error("SKErrorDomain", 6), main=False)),
          (1, (1, (1,), False, 0), (1, (0, _error("SKErrorDomain", 6)), False, 0)))
    homes = got.get("homes:addHome", {})
    check("homes: none, and adding one fails with HMErrorCodeHomeAccessNotAuthorized on the main queue",
          (_count(homes.get("homes")), _later(homes, None, _error("HMErrorDomain", 47), main=True)),
          (0, (1, (None, _error("HMErrorDomain", 47)), True, 0)))
    # Each refusal said once, with the class the guest named.
    said = re.findall(r"ios32: (the guest asked for .*)", stderr)
    check("each refusal is said once, naming the class the guest named",
          [s for s in (
              "the guest asked for the photo library (+[PHPhotoLibrary requestAuthorization:]); Purple Emulator does not "
              "open it, and answers as a phone whose owner has said no",
              "the guest asked for the contacts (-[CNContactStore requestAccessForEntityType:completionHandler:]); "
              "Purple Emulator does not open it, and answers as a phone whose owner has said no",
              "the guest asked for the calendars and reminders (-[EKEventStore eventsMatchingPredicate:]); Purple Emulator "
              "does not open it, and answers as a phone whose owner has said no",
          ) if said.count(s) != 1], [])


@tier("local")
def check_an_iphone_5_has_no_motion_coprocessor() -> None:
    """The motion activity, the steps and the altitude, answered as an iPhone 5: there are none.

    The M7 came with the iPhone 5s and the barometer with the iPhone 6; the
    device the devprobe records are of is an iPhone5,2. Every "is it
    available" is NO, a query is answered with CMErrorMotionActivityNotAvailable
    (104) on the queue the guest passed or, for CMPedometer, a serial queue of
    its own, and a start of updates delivers nothing.
    """
    print("\nan iPhone 5 has no motion coprocessor")
    got, stderr = _probe_run()
    absent = _error("CMErrorDomain", 104)
    check("the activity: not available, a query answered with 104 on the queue passed (the main one)",
          (got.get("motion:isActivityAvailable"), _later(got.get("motion:queryActivity"), None, absent, main=True),
           got.get("motion:startActivityUpdates")),
          (0, (1, (None, absent), True, 0), {"calls": 0}))
    check("the pedometer: nothing available, a query answered with 104 off the main thread",
          (got.get("motion:pedometerAvailable"), _later(got.get("motion:queryPedometerData"), None, absent,
                                                        main=False)),
          ({"isStepCountingAvailable": 0, "isDistanceAvailable": 0, "isFloorCountingAvailable": 0,
            "isPaceAvailable": 0, "isCadenceAvailable": 0}, (1, (None, absent), False, 0)))
    check("the step counter of iOS 7: not available, a query answered with no steps and 104 on the queue passed",
          (got.get("motion:stepCounterAvailable"), _later(got.get("motion:queryStepCount"), 0, absent, main=True)),
          (0, (1, (0, absent), True, 0)))
    check("the altimeter: not available", got.get("motion:altimeterAvailable"), 0)
    check("...and the absence is said as an iPhone 5's",
          "the guest asked for the motion coprocessor (+[CMMotionActivityManager isActivityAvailable]); "
          "an iPhone 5 has none, and Purple Emulator answers as one" in stderr, True)
    # And the record it rests on: the phone the device's answers were read on.
    rec = (ROOT / "tests/data/devprobe-iphone5-ios9.0.2-os.jsonl").read_text()
    check("...which is the device the records are of", '"iPhone5,2"' in rec, True)
    # The accelerometer and the gyroscope need no permission and are not
    # answered here.
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("CMMotionManager is left to the host", '{"CMMotionManager", ' in src, False)


@tier("mac")
def check_a_standalone_app_is_given_the_systems_own_stores() -> None:
    """The launcher refuses the photo library, the music library, the contacts
    and the calendars, since the system would ask for them in its name. A
    standalone app is the app to the system, which asks in the app's name and
    keeps the answer: there the guest has the frameworks' own classes. But not
    where the bundle has no words to ask in, for iOS ends a process that asks
    without; nor where the system has the class no longer; and what no iPhone 5
    had, or what takes an entitlement, stays refused.

    m32run --systemstores looks each up by name, as a guest does, from a bundle
    with words for the photos, the contacts and the music alone."""
    print("\na standalone app is given the system's own stores")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "a.s").write_text("    .syntax unified\n    .text\n    .globl _a\n_a:\n    bx lr\n")
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
                        "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                        str(ROOT / "tools/inject/libSystem.tbd"), str(t / "a.s"), "-o", str(t / "a.dylib")],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "a.dylib"), str(t / "a.i32")], check=True,
                       capture_output=True, timeout=120)
        program = t / "Probe.app/Contents/MacOS/m32run"
        program.parent.mkdir(parents=True)
        shutil.copy(M32RUN, program)
        words = {f"NS{what}UsageDescription": "To see them" for what in ("PhotoLibrary", "Contacts", "AppleMusic")}
        (program.parent.parent / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": "com.example.probe", "CFBundleExecutable": "m32run", **words,
             "NSCalendarsUsageDescription": ""}))
        r = subprocess.run(["sandbox-exec", "-p", _SANDBOX.format(home=Path.home()), str(program), str(t / "a.i32"),
                            "--classes", "0", "--systemstores"], capture_output=True, text=True, timeout=300)
    said = {name: (launcher, own) for name, launcher, own in re.findall(r"^  ([A-Z]\w+) +(\w+) +(\w+)$", r.stdout, re.M)}
    # The stand-ins of these three are in a build for iOS alone, and a Mac has none of the class for the first.
    refused = {**_STAND_INS, "ALAssetsLibrary": "nil", "MPMediaLibrary": "nil", "MPMediaQuery": "nil"}
    check("the launcher's guest is given the stand-in for each",
          (r.returncode, len(said), [n for n in said if said[n][0] != refused[n]]), (0, 16, []))
    check("an app of its own is given the system's class where there are words to ask in",
          sorted(n for n in said if said[n][1] == n),
          sorted(["CNContactStore", "MPMediaLibrary", "MPMediaQuery", "SKCloudServiceController",
                  *(n for n in _STAND_INS if n.startswith("PH"))]))
    check("...and what the launcher's guest is where there are none, as for the calendars; where this system has no "
          "such class; and for the steps and Siri", {n: said[n][1] for n in said if said[n][1] != n},
          {n: refused[n] for n in ("EKEventStore", "ALAssetsLibrary", "CMPedometer", "INPreferences")})
    check("and the devices near it, whatever its service is called: the signature says so, and no list",
          re.findall(r"^  to the (\w+): (.+?_probe\._tcp)", r.stdout, re.M),
          [("launcher", "NSBonjourServices does not list _probe._tcp"),
           ("app", "the app's signature lets it use _probe._tcp")])


# The kinds an argument or an answer of the address book's is of, by its declared type.
def _address_book_kind(declared: str) -> str:
    declared = declared.strip()
    if declared.endswith("*"):
        return "e" if declared.startswith("CFErrorRef") else "m"
    if declared in ("CFIndex", "CFComparisonResult", "ABAuthorizationStatus"):
        return "n"
    if declared in ("bool", "void"):
        return declared[0]
    return "o" if declared.endswith("Ref") else "i"


@tier("mac")
def check_the_address_books_functions_are_the_headers() -> None:
    """Each function of the address book is a line of what it takes and what it
    answers (core/src/bridge/cg_bridge/address_book.mm), and the header says the
    same: a CFIndex is four bytes to the guest and eight here, and a place for
    an error is the guest's own. The file is compiled over functions that say
    what they were given."""
    print("\nthe address book's functions are the header's")
    sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    headers = Path(sdk) / "System/Library/Frameworks/AddressBook.framework/Headers"
    text = " ".join(re.sub(r"//[^\n]*|/\*.*?\*/", "", p.read_text(), flags=re.S) for p in sorted(headers.glob("*.h")))
    declared = {}
    for gives, name, takes in re.findall(r"AB_EXTERN\s+([\w ]+?\s*\*?)\s*\b(AB[A-Z][a-z]\w+)\s*\(([^)]*)\)", text):
        args = [] if takes.strip() == "void" else [re.sub(r"\w+\s*$", "", one) for one in takes.split(",")]
        declared[name] = ("".join(map(_address_book_kind, args)), _address_book_kind(gives))
    source = (ROOT / "core/src/bridge/cg_bridge/address_book.mm").read_text()
    ours = {name: (takes, gives) for name, takes, gives in re.findall(r'\{"(AB\w+)", "(\w*)", \'(\w)\'\}', source)}
    apart = {"ABAddressBookRequestAccessWithCompletion", "ABAddressBookRegisterExternalChangeCallback",
             "ABAddressBookUnregisterExternalChangeCallback"}
    # The phone's own words and settings, which call_geometry_uikit_cf.mm has asked the framework for all along.
    of_nobody = {"ABAddressBookCopyLocalizedLabel", "ABPersonGetTypeOfProperty", "ABPersonCopyLocalizedPropertyName",
                 "ABPersonGetSortOrdering", "ABPersonGetCompositeNameFormat"}
    check("every one the header declares is there, as it declares it",
          ({n: (declared[n], ours.get(n)) for n in declared.keys() - apart - of_nobody if ours.get(n) != declared[n]},
           sorted(ours.keys() - declared.keys()), len(declared) > 60, all(f'"{n}"' in source for n in apart)),
          ({}, [], True, True))
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "check.mm").write_text(_ADDRESS_BOOK_DRIVER)
        built = subprocess.run(["xcrun", "clang++", "-std=c++20", "-Wall", "-Wextra", "-Werror", "-fno-objc-arc",
                                "-I", str(ROOT), "-framework", "Foundation", "-o", f"{tmp}/check", f"{tmp}/check.mm"],
                               capture_output=True, text=True, timeout=120)
        check("the driver builds", (built.returncode, built.stderr[:800]), (0, ""))
        said = subprocess.run([f"{tmp}/check"], capture_output=True, text=True, timeout=60).stdout.splitlines()
    check("each word arrives as wide as the framework takes it, and each answer as the guest reads it", said, [
        "ABRecordCopyValue(record, -1): a value",
        "ABMultiValueCopyLabelAtIndex(record, -1): null",
        "ABMultiValueInsertValueAndLabelAtIndex(record, value, null, 2, there): 1, the identifier 77",
        "ABRecordSetValue(record, 3, value, there): 0, the error an error",
        "ABAddressBookSave(record, null): 1",
        "ABMultiValueGetIndexForIdentifier(record, 5): -1",
        "ABRecordCopyValue(null, 1): not asked, null",
        "ABAddressBookCreate for an app of iOS 5: asked first, a book",
        "ABAddressBookCreate for an app of iOS 6: a book",
        "ABAddressBookCreate once refused: a book",
        "changed: the book, null and 99",
        "forgotten by what it was registered with: 1",
        "ABNotOne: none of them",
        "the launcher's refusal: told once, false with no error, before it returned, outside the bridge",
        "with no block: told 0 times",
        "no book: ABAddressBookErrorDomain 1",
        "no place for the error: nothing written",
    ])
    # In the launcher the block of the asking was not told at all, and an app
    # that waits for its answer on a semaphore waited for ever.
    launcher = (ROOT / "core/src/bridge/cg_bridge/call_geometry_uikit_cf.mm").read_text()
    check("...and the launcher tells the block that, and the error",
          ['if (sym == "_ABAddressBookRequestAccessWithCompletion") {\n            refuseTheAddressBook(objc, cpu.r[1]);'
           in launcher,
           'if (sym == "_ABAddressBookCreateWithOptions") {\n'
           '            sayWhyThereIsNoAddressBook(objc, memory, cpu.r[1]);' in launcher], [True, True])


_ADDRESS_BOOK_DRIVER = r"""// Written by tests/checks/privacy_standins.py: address_book.mm over functions that say what they were given.
#include <CoreFoundation/CoreFoundation.h>
#include <Foundation/Foundation.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <map>
#include <string>
#include <vector>
static CFTypeRef named(const char* n) { return CFStringCreateWithCString(nullptr, n, kCFStringEncodingUTF8); }
static std::string nameOf(const void* o) { return o ? ((NSString*)o).UTF8String : "null"; }
static std::string g_did;
static CFIndex g_status = 0;
static void (*g_changed)(CFTypeRef, CFDictionaryRef, void*);
static void* g_context;
static bool g_forgotten;
extern "C" {
CFTypeRef ABRecordCopyValue(CFTypeRef r, int32_t p) { g_did = nameOf(r) + ", " + std::to_string(p); return named("a value"); }
CFStringRef ABMultiValueCopyLabelAtIndex(CFTypeRef r, CFIndex i) { g_did = nameOf(r) + ", " + std::to_string(i); return nullptr; }
bool ABMultiValueInsertValueAndLabelAtIndex(CFTypeRef r, CFTypeRef v, CFStringRef l, CFIndex i, int32_t* out) {
    g_did = nameOf(r) + ", " + nameOf(v) + ", " + nameOf(l) + ", " + std::to_string(i) + ", " + (out ? "there" : "null");
    if (out) *out = 77;
    return true;
}
bool ABRecordSetValue(CFTypeRef r, int32_t p, CFTypeRef v, CFErrorRef* e) {
    g_did = nameOf(r) + ", " + std::to_string(p) + ", " + nameOf(v) + ", " + (e ? "there" : "null");
    if (e) *e = (CFErrorRef)named("an error");
    return false;
}
bool ABAddressBookSave(CFTypeRef r, CFErrorRef* e) { g_did = nameOf(r) + ", " + (e ? "there" : "null"); return true; }
CFIndex ABMultiValueGetIndexForIdentifier(CFTypeRef r, int32_t i) { g_did = nameOf(r) + ", " + std::to_string(i); return -1; }
CFIndex ABAddressBookGetAuthorizationStatus() { return g_status; }
CFTypeRef ABAddressBookCreateWithOptions(CFDictionaryRef, CFErrorRef*) { return named("a book to ask by"); }
CFTypeRef ABAddressBookCreate() { return named("a book"); }
void ABAddressBookRequestAccessWithCompletion(CFTypeRef, void (^done)(bool, CFErrorRef)) {
    g_did += "asked first, ";
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ g_status = 2; done(false, nullptr); });
}
void ABAddressBookRegisterExternalChangeCallback(void*, void (*f)(CFTypeRef, CFDictionaryRef, void*), void* c) { g_changed = f; g_context = c; }
void ABAddressBookUnregisterExternalChangeCallback(void*, void (*f)(CFTypeRef, CFDictionaryRef, void*), void* c) { g_forgotten = f == g_changed && c == g_context; }
}
static void* entry(const char* n) {
#define ONE(f) if (!strcmp(n, #f)) return (void*)f;
    ONE(ABRecordCopyValue) ONE(ABMultiValueCopyLabelAtIndex) ONE(ABMultiValueInsertValueAndLabelAtIndex)
    ONE(ABRecordSetValue) ONE(ABAddressBookSave) ONE(ABMultiValueGetIndexForIdentifier)
    ONE(ABAddressBookGetAuthorizationStatus) ONE(ABAddressBookCreateWithOptions) ONE(ABAddressBookCreate)
    ONE(ABAddressBookRequestAccessWithCompletion) ONE(ABAddressBookRegisterExternalChangeCallback)
    ONE(ABAddressBookUnregisterExternalChangeCallback)
    return nullptr;
}
#define RTLD_LAZY 1
#define dlopen(path, mode) ((void*)1)
#define dlsym(book, name) entry(name)
struct GuestMemory {
    std::map<uint32_t, uint32_t> words;
    template <class T> void write(uint32_t at, T v) { words[at] = (uint32_t)v; }
};
struct ObjCBridge {
    std::vector<void*> objects{nullptr};
    uint32_t handleFor(void* o) { objects.push_back(o); return (uint32_t)objects.size() - 1; }
    void* objectFor(uint32_t g) { return objects.at(g); }
    void* block = nullptr;
    void* scopedBlockFor(uint32_t, const char*) { return block; }
    bool callGuestPointer(uint32_t, std::initializer_list<uint32_t> a, std::initializer_list<uint32_t>, uint64_t*,
                          std::string*) {
        auto it = a.begin();
        printf("changed: %s, %s and %u\n", nameOf(objectFor(it[0])).c_str(), nameOf(objectFor(it[1])).c_str(), it[2]);
        return true;
    }
};
struct Args { std::vector<uint32_t> words; size_t at = 0; uint32_t u() { return words.at(at++); } };
static bool g_outside;
template <class Call> auto callOutsideTheBridge(ObjCBridge&, bool, Call&& call) {
    struct Outside { Outside() { g_outside = true; } ~Outside() { g_outside = false; } } outside;
    return call();
}
static double g_sdk = 6.0;
static double guestLinkedSdkTold() { return g_sdk; }
#include "core/src/bridge/cg_bridge/address_book.mm"
int main() {
    @autoreleasepool {
        ObjCBridge objc;
        GuestMemory memory;
        const uint32_t record = objc.handleFor((void*)named("record")), value = objc.handleFor((void*)named("value"));
        uint32_t got = 0;
        auto ask = [&](const char* name, std::vector<uint32_t> words) {
            Args a{words};
            g_did = "";
            return systemsAddressBook(name, a, memory, objc, &got);
        };
        auto object = [&] { return nameOf(objc.objectFor(got)); };
        ask("ABRecordCopyValue", {record, 0xFFFFFFFFu});
        printf("ABRecordCopyValue(%s): %s\n", g_did.c_str(), object().c_str());
        ask("ABMultiValueCopyLabelAtIndex", {record, 0xFFFFFFFFu});
        printf("ABMultiValueCopyLabelAtIndex(%s): %s\n", g_did.c_str(), object().c_str());
        ask("ABMultiValueInsertValueAndLabelAtIndex", {record, value, 0, 2, 0x100});
        printf("ABMultiValueInsertValueAndLabelAtIndex(%s): %u, the identifier %u\n", g_did.c_str(), got, memory.words[0x100]);
        ask("ABRecordSetValue", {record, 3, value, 0x200});
        printf("ABRecordSetValue(%s): %u, the error %s\n", g_did.c_str(), got, nameOf(objc.objectFor(memory.words[0x200])).c_str());
        ask("ABAddressBookSave", {record, 0});
        printf("ABAddressBookSave(%s): %u\n", g_did.c_str(), got);
        ask("ABMultiValueGetIndexForIdentifier", {record, 5});
        printf("ABMultiValueGetIndexForIdentifier(%s): %d\n", g_did.c_str(), (int)got);
        ask("ABRecordCopyValue", {0, 1});
        printf("ABRecordCopyValue(null, 1): %s%s\n", g_did.empty() ? "not asked, " : "", object().c_str());
        g_sdk = 5.0;
        ask("ABAddressBookCreate", {});
        printf("ABAddressBookCreate for an app of iOS 5: %s%s\n", g_did.c_str(), object().c_str());
        g_sdk = 6.0, g_status = 0;
        ask("ABAddressBookCreate", {});
        printf("ABAddressBookCreate for an app of iOS 6: %s%s\n", g_did.c_str(), object().c_str());
        g_sdk = 5.0, g_status = 2;
        ask("ABAddressBookCreate", {});
        printf("ABAddressBookCreate once refused: %s%s\n", g_did.c_str(), object().c_str());
        const uint32_t book = objc.handleFor((void*)named("the book"));
        ask("ABAddressBookRegisterExternalChangeCallback", {book, 0x3000, 99});
        g_changed(objc.objectFor(book), nullptr, g_context);
        ask("ABAddressBookUnregisterExternalChangeCallback", {book, 0x3000, 99});
        printf("forgotten by what it was registered with: %d\n", g_forgotten);
        printf("ABNotOne: %s\n", ask("ABNotOne", {}) ? "answered" : "none of them");
        __block int told = 0;
        __block bool as_refused = false;
        objc.block = (void*)Block_copy(^(bool granted, CFErrorRef error) {
            ++told;
            as_refused = !granted && !error && g_outside;
        });
        refuseTheAddressBook(objc, 0x4000);
        printf("the launcher's refusal: %s, %s\n", told == 1 ? "told once" : "not told once",
               as_refused ? "false with no error, before it returned, outside the bridge" : "not as a refusal");
        told = 0;
        refuseTheAddressBook(objc, 0);
        printf("with no block: told %d times\n", told);
        sayWhyThereIsNoAddressBook(objc, memory, 0x300);
        NSError* why = (NSError*)objc.objectFor(memory.words[0x300]);
        printf("no book: %s %ld\n", why.domain.UTF8String, (long)why.code);
        const size_t written = memory.words.size();
        sayWhyThereIsNoAddressBook(objc, memory, 0);
        printf("no place for the error: %s\n", memory.words.size() == written ? "nothing written" : "written");
    }
}
"""

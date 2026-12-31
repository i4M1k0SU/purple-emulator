"""The Objective-C bridge: the classes that stand in for ones iOS no longer has."""

from __future__ import annotations

import functools
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, fixture, launcher_info, read_source
from tests.harness import fixture_values, tier  # noqa: E402
from tests.checks.objc_guest import _in_order_text  # noqa: E402


@tier("anywhere")
def check_the_alert_stand_in_answers_for_its_labels() -> None:
    """Ios32AlertView answers -titleLabel and -bodyTextLabel, as iOS 6's UIAlertView did.

    A guest can ask -titleLabel from a block on a queue, and the block died on
    an unknown selector.
    """
    print("\nthe alert stand-in answers for its labels")
    src = read_source("core/src/bridge/objc_bridge.mm")
    impl = src[src.index("@implementation Ios32AlertView"):]
    impl = impl[:impl.index("\n@end")]
    # The labels hold the text now, and are the alert's subviews 0 and 1:
    # what they answer is held by check_an_alert_and_a_sheet_have_the_eras_subviews,
    # which runs the stand-ins.
    check("-titleLabel and -bodyTextLabel are there, and the text is theirs",
          ("- (UILabel*)titleLabel {\n    [self ios32MakeEraViews];\n    return _titleLabel;" in impl,
           "- (NSString*)title {\n    return _titleLabel.text;" in impl,
           "- (UILabel*)bodyTextLabel {\n    [self ios32MakeEraViews];\n    return _bodyTextLabel;"
           in impl,
           "- (NSString*)message {\n    return _bodyTextLabel.text;" in impl),
          (True, True, True, True))
    # And its buttons: the same guest then asked -buttons the same way.
    check("-buttons answers a view per title, the ones in its subviews",
          ("- (NSArray*)buttons {\n    [self ios32MakeEraViews];\n    return _buttons;" in impl,
           "Ios32PutEraButton(self, _titles, _buttons, _titles.count, title ?: @\"\");" in impl,
           "[b setTitle:title forState:UIControlStateNormal];" in src,
           "[_buttons release];" in impl),
          (True, True, True, True))
    # And the private -setRunsModal: an iPhone OS 2 guest sends before -show,
    # which raised: the setting is kept and read back, and -show is the same.
    check("-setRunsModal: is kept and -runsModal answers it",
          ("- (void)setRunsModal:(BOOL)modal {\n    _runsModal = modal;" in impl,
           "- (BOOL)runsModal {\n    return _runsModal;" in impl),
          (True, True))


@tier("anywhere")
def check_alert_stand_ins_made_by_init() -> None:
    """UIAlertView and UIActionSheet were also made with -init and filled with
    -addButtonWithTitle:. The stand-ins made their button list only in the
    titled initialiser, so such an alert went up with no action, and
    UIAlertController raised from -viewWillAppear: inside UIKit and took the
    launcher down.
    """
    print("\nalert stand-ins made by -init")
    src = read_source("core/src/bridge/objc_bridge.mm")
    for cls in ("Ios32AlertView", "Ios32ActionSheet"):
        body = src[src.index(f"@implementation {cls}"):]
        body = body[:body.index("@end")]
        frame = body[body.index("- (id)initWithFrame:(CGRect)frame {"):]
        frame = frame[:frame.index("\n}\n")]
        make = body[body.index("- (void)ios32MakeEraViews {"):]
        make = make[:make.index("\n}\n")]
        check(f"{cls} makes its button list in -initWithFrame:",
              ("[self ios32MakeEraViews];" in frame,
               "_cancelButtonIndex = -1;" in frame,
               "if (!_titles) _titles = [[NSMutableArray alloc] init];" in make),
              (True, True, True))


@tier("anywhere")
def check_a_corpse_has_traits() -> None:
    """The corpse a guest instance becomes answers -traitCollection with a real one.

    UIKit will not take nil for it, and a framework can still hold a guest
    view controller as its fallback trait environment after teardown: the
    launcher's own tab bar asked, and the raise ended the launcher after
    a guest had closed.
    """
    print("\na corpse has traits")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("@implementation Ios32Corpse")
    body = src[i:src.index("@end", i)]
    check("-traitCollection is answered with the screen's",
          "- (UITraitCollection*)traitCollection {" in body
          and "UITraitCollection* screen = [UIScreen mainScreen].traitCollection;" in body, True)
    # And every other way UIKit asks for traits, which it does through selectors
    # of its own and words the refusal as -traitCollection anyway: the method
    # above alone did not stop the abort.
    check("...and so is any object-returning selector that asks for traits",
          'strstr(sel_getName(invocation.selector), "raitCollection")' in body, True)


@tier("anywhere")
def check_a_refused_retain_answers_the_receiver() -> None:
    """A -retain the guest overrides and cannot answer comes back as the receiver.

    objc_retain's caller goes on with what -retain returned. A guest singleton
    whose -retain is `return self` was retained by UIKit's trait pass in the
    turn after its guest died; the refusal answered with the corpse, UIKit
    updated the corpse's traits as a view controller's, and "missing its
    initial trait collection" ended the launcher.
    """
    print("\na refused retain answers the receiver")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("id substituteForRefusedCallback(const char* sel, id self_obj) {")
    body = src[i:src.index("\n}\n", i)]
    head = body[:body.index("#if TARGET_OS_IPHONE")]
    check("retain, autorelease and self answer self_obj, on every platform",
          ('strcmp(sel, "retain") == 0' in head, 'strcmp(sel, "autorelease") == 0' in head,
           'strcmp(sel, "self") == 0' in head, "return self_obj;" in head),
          (True, True, True, True))
    # And the death path asks this first, so the corpse is never the answer.
    j = src.index("id substituteAfterDeath(const char* sel, id self_obj) {")
    check("...which substituteAfterDeath asks before it hands out the corpse",
          "if (id known = substituteForRefusedCallback(sel, self_obj)) return known;"
          in src[j:j + 200], True)


@tier("local")
def check_the_icloud_store_keeps_what_it_is_given() -> None:
    """NSUbiquitousKeyValueStore is a store in the guest's container, as with no account.

    Foundation's class in a process with no iCloud entitlement keeps nothing:
    writes are dropped, reads answer nothing and -dictionaryRepresentation is
    nil. On a device the store was a file in the app's container whether or
    not an account synchronised it, and its dictionary was never nil. A game's
    preferences plugin asks "has this key?" of the dictionary's keys, writes
    its defaults and reads them back; here it read back nothing and took the
    count of a null list.

    The guest gets Ios32UbiquitousKeyValueStore, by a linked reference and by
    name: one shared store per guest, the header's twenty methods, written
    through to Library/SyncedPreferences/<bundle id>.plist on every change,
    memory alone without a container, and no notification, since every reason
    the class has for one is the server's. m32run --kvstore asks as a guest
    does and then gives the store a file.
    """
    print("\nthe iCloud key-value store keeps what it is given")
    import os
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--kvstore", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --kvstore failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("the iCloud key-value store with no account"):]
    got = dict(re.findall(r'^  (\S.{0,42}?)\s\s+(\S.*)$', out, re.M))
    check("the class asked for by name is the stand-in",
          got.get("the class asked for by name is"), '"Ios32UbiquitousKeyValueStore"')
    check("+defaultStore is one object, and an empty store is an empty dictionary",
          [got.get(k) for k in ("the shared store is one object (1)",
                                "an empty store's dictionary is not nil",
                                "...and is empty (0)",
                                "a key nobody wrote reads as nil (0)")],
          ["1", "1", "0", "0"])
    check("a string written is read back, and the dictionary's keys hold its key",
          (got.get("a string written is read back"),
           got.get("...and the dictionary's keys hold it (1)"),
           got.get("...as an array it is nil (0)")), ('"pistol"', "1", "0"))
    check("a long long, a double and a bool cross whole",
          (got.get("a long long written is read back"),
           got.get("a double written is read back"),
           got.get("a bool written is read back (1)")),
          ("0x123456789abcdef0", "2.50", "1"))
    check("an array and a plain object too, and the dictionary counts them all",
          (got.get("an array written is read back (1)"),
           got.get("...and an object, by objectForKey: (1)"),
           got.get("the store holds what was written (6)")), ("1", "1", "6"))
    check("a key removed is gone, and synchronize answers YES",
          (got.get("a key removed reads as nil (0)"),
           got.get("synchronize answers YES (1)")), ("0", "1"))
    check("a guest with a container has a store of its own, with no file until it writes",
          [got.get(k) for k in ("a guest with a container has its own (1)",
                                "...which starts empty (0)",
                                "...with no file until it writes (0)",
                                "a write makes the file (1)")],
          ["1", "0", "0", "1"])
    check("...which the next session's store reads",
          (got.get("the next session's store is another (1)"),
           got.get("...and reads what the last one wrote")), ("1", '"rifle"'))
    check("nothing is ever posted", got.get("nothing was ever posted (0)"), "0")
    # The preferences' own -dictionaryRepresentation, asked by the same probe:
    # a mutable dictionary, as the era's was. A guest archives it to a file,
    # reads the archive back and sends the result -setValue:forKey:; an
    # immutable copy came back from the archive immutable, and the send raised.
    check("the preferences' dictionary is one the guest may write into",
          [got.get(k) for k in ("the guest's preferences can be made (1)",
                                "the preferences' dictionary holds a key set",
                                "...and a key written into it is kept")],
          ["1", '"seven"', '"added"'])
    check("...a snapshot: the preferences and the next dictionary do not have the key",
          (got.get("...which the preferences do not see (0)"),
           got.get("...nor the next dictionary asked for (0)")), ("0", "0"))
    check("...and it is still mutable after an archive and back",
          (got.get("archived and read back it holds the key"),
           got.get("...and is still one to write into")), ('"seven"', '"later"'))
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("@implementation Ios32UbiquitousKeyValueStore")
    impl = src[i:src.index("\n@end", i)]
    header = ("+ (instancetype)defaultStore", "objectForKey:", "setObject:(id)value forKey:",
              "removeObjectForKey:", "stringForKey:", "arrayForKey:", "dictionaryForKey:",
              "dataForKey:", "longLongForKey:", "doubleForKey:", "boolForKey:",
              "setString:(NSString*)value forKey:", "setData:(NSData*)value forKey:",
              "setArray:(NSArray*)value forKey:", "setDictionary:(NSDictionary*)value forKey:",
              "setLongLong:(long long)value forKey:", "setDouble:(double)value forKey:",
              "setBool:(BOOL)value forKey:", "dictionaryRepresentation", "- (BOOL)synchronize")
    check("every method of the header is answered",
          [m for m in header if m not in impl], [])
    check("the class is substituted whether or not there is a container, unless iCloud keeps the app's",
          'if (strcmp(want, "NSUbiquitousKeyValueStore") == 0 && !iCloudKeepsAStore()) {\n'
          '        want = "Ios32UbiquitousKeyValueStore";' in src, True)
    i = src.index("void ObjCBridge::setGuestContainer(const std::string& bundle_id) {")
    container = src[i:src.index("\n}\n", i)]
    check("the container gives it Library/SyncedPreferences/<id>.plist, cleared first",
          ('setGuestKeyValueStoreFile("");' in container,
           '[[[[library stringByAppendingPathComponent:@"SyncedPreferences"]' in container,
           container.index('setGuestKeyValueStoreFile("");')
           < container.index('@"SyncedPreferences"')), (True, True, True))
    check("every change is written through, and nothing is posted",
          (impl.count("[self ios32Flush];"), "postNotificationName" in impl), (3, False))


@tier("local")
def check_a_container_read_from_the_preferences_file_is_the_defaults_own() -> None:
    """A dictionary or an array a guest reads back from its own preferences
    file is the defaults' own mutable object.

    An app keeps what [[NSUserDefaults standardUserDefaults] objectForKey:]
    answers as its settings -- in an ivar, or unretained in a static -- and
    writes into it at every save: -setValue:forKey: on the dictionary,
    -replaceObjectAtIndex:withObject: on an array inside one, and then
    -setObject:forKey: of the same object and -synchronize. In a first
    session the key is not there and the app makes its own
    NSMutableDictionary, so nothing shows. The second session reads the file
    the first one wrote. Ios32UserDefaults read it with
    +dictionaryWithContentsOfFile:, whose containers are immutable, and the
    first write raised: at the next save, at the end of a level, or at
    launch.

    The device's answer was a mutable container, the defaults' own and the
    same one each time, nested ones included. The file is read with
    NSPropertyListMutableContainers and -objectForKey: answers what was read;
    -setObject:forKey: of that same object keeps it and writes the file with
    what is in it now. A value set during the session is the immutable copy
    it was. m32run --kvstore names a preferences file with a dictionary, a
    second one and an array inside a third, and does what those apps do;
    IOS32_PREFS_MUTABLE=0 is the answer before.
    """
    print("\na container read from the preferences file is the defaults' own")
    import os

    def asked(**env):
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--kvstore", "--classes", "0"],
                           capture_output=True, text=True, timeout=300,
                           env={**{k: v for k, v in os.environ.items()
                                   if k != "IOS32_PREFS_MUTABLE"},
                                "IOS32_TRACE": "0", **env})
        if r.returncode != 0:
            raise SystemExit(f"m32run --kvstore failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("-- the preferences an earlier session left"):]
        out = out[:out.index("\n\n")] if "\n\n" in out else out
        got = dict(re.findall(r'^  (\S.*?)\s+("[^"]*"|-?\d+)$', out, re.M))
        return got, len(re.findall(r"^  _objc_msgSend\s+declined$", out, re.M))

    got, declined = asked()
    check("the file an earlier session left is read",
          (got.get("a preferences file is there to read (1)"),
           got.get("a string an earlier session left is read")), ("1", '"player"'))
    check("a dictionary read back takes -setValue:forKey:, and is one object",
          (got.get("a dictionary read back is written into"),
           got.get("...and is the same object each time (1)")), ('"no"', "1"))
    check("...by -dictionaryForKey: too, and an array inside one takes a member",
          (got.get("...by -dictionaryForKey: too (2)"),
           got.get("an array inside one takes another member (2)")), ("2", "2"))
    check("handed back to -setObject:forKey: it is kept, not copied",
          got.get("handed back it is still the one kept (1)"), "1")
    check("a dictionary set during the session is an immutable copy, as it was",
          (got.get("a dictionary set this session is a copy (1)"),
           got.get("...which is not written into (0)"), declined), ("1", "0", 1))
    check("the next session reads what was written into them",
          (got.get("the next session's preferences are another (1)"),
           got.get("...and read what was written into the dictionary"),
           got.get("...and into the array inside one (2)")), ("1", '"no"', "2"))
    check("a value no preference holds is left out of the file, and the rest is written",
          (got.get("a value beside one no preference holds is kept"),
           got.get("...and that one is left out of the file (0)"),
           got.get("...which still has every key (5)")), ('"kept"', "0", "5"))
    old, old_declined = asked(IOS32_PREFS_MUTABLE="0")
    check("IOS32_PREFS_MUTABLE=0: the containers are immutable and every write is declined",
          (old.get("a dictionary read back is written into"),
           old.get("...by -dictionaryForKey: too (2)"),
           old.get("an array inside one takes another member (2)"),
           old.get("...and read what was written into the dictionary"),
           old_declined), ('"yes"', "1", "1", '"yes"', 6))
    src = read_source("core/src/bridge/objc_bridge/standins_defaults_keychain.mm")
    i = src.index("- (instancetype)ios32InitAt:(NSString*)place named:(NSString*)suite {")
    init = src[i:src.index("\n}\n", i)]
    check("the file is read with its containers mutable",
          "ios32PlistDictionary(bytes, NSPropertyListMutableContainers)" in init
          and "_store = [had mutableCopy];" in init, True)
    i = src.index("- (void)setObject:(id)value forKey:(NSString*)key {",
                  src.index("@implementation Ios32UserDefaults"))
    setter = src[i:src.index("\n}\n", i)]
    check("the defaults' own object handed back is kept before any copy is made",
          "own = value == _store[key] && [_own containsObject:key];" in setter
          and setter.index("[self ios32OwnChanged];")
          < setter.index("[self ios32Storable:value forKey:key]"), True)
    check("docs/debugging.md names the switch",
          "`IOS32_PREFS_MUTABLE=0`" in read_source("docs/debugging.md"), True)


@tier("local")
def check_a_bundles_info_is_read_on_the_guests_device() -> None:
    """The guest's Info dictionary is folded for the device the guest is told it is.

    An Info.plist key may be written for one device or platform: `key~ipad`,
    `key-iphoneos`, both. A bundle answers with those folded into the plain
    key for the device it is on -- the most particular form that applies
    wins -- and with every suffixed key gone. The guest's bundle is a real
    NSBundle in a process on a phone, so an iPad app was answered as a phone
    reads its file: the ~ipad keys dropped, ~iphone ones promoted. One lists
    its orientations only as UISupportedInterfaceOrientations~ipad, and its
    own code, finding neither that key nor UIInterfaceOrientation, has two
    methods that ask each other until the stack is gone.

    -infoDictionary and -objectForInfoDictionaryKey: on the guest's bundle,
    and CFBundleGetInfoDictionary and CFBundleGetValueForInfoDictionaryKey on
    its CFBundle, are answered from one dictionary a session: the file folded
    by ios32InfoForDevice for guestIsPad(). This side's own reads of a key
    (guestInfoKey) go through the same fold. m32run --guestinfo makes such a
    bundle and asks all four, told it is an iPad and then a phone.

    The dictionary is a mutable one, as a device's was: CFBundle kept its
    bundle's dictionary mutable and handed out that object. An SDK's engine
    plugin writes the SDK's key into [[NSBundle mainBundle] infoDictionary]
    with -setValue:forKey: at start, and the copy this side kept was
    immutable, so the send raised. The probe writes a key the same way and
    reads it back through all four.
    """
    print("\na bundle's Info.plist is read on the guest's device")
    import os
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--guestinfo", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --guestinfo failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a bundle's Info.plist, read on the guest's device"):]
    out = out.split("\n\n")[0]
    table = out[:out.index("\n  -- ")]
    # Each ask is headed "  -- who"; what follows it, to the next, is its own.
    parts = {head: rest for head, _, rest in
             (chunk.partition("\n") for chunk in out.split("\n  -- ")[1:])}
    pad, phone = parts.get("told it is an iPad", ""), parts.get("told it is a phone", "")

    def lines(part: str) -> dict[str, str]:
        return dict(re.findall(r'^  (\S.{0,42}?)\s\s+(\S.*)$', part, re.M))

    # Who is told an iPad, by the family a bundle names and the device under
    # it: a universal app on an iPad, as a real iPad ran it, and on a phone
    # nothing but an iPad-only app, as before the iPad was a host.
    told = lines(table)
    check("runs as an iPad, on a phone and on an iPad, by the family it names",
          [told.get(k) for k in ("a bundle that names no device", "a phone app",
                                 "an iPad-only app", "a universal app")],
          ["0 0", "0 0", "1 1", "0 1"])
    check("...so on a phone it is iPad-only and nothing else",
          told.get("...on a phone, iPad-only alone (1)"), "1")

    landscape = '"UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight"'
    for who, got, orientations, nib in (("an iPad", lines(pad), landscape, '"PadOS"'),
                                        ("a phone", lines(phone),
                                         '"UIInterfaceOrientationPortrait"', '"Plain"')):
        check(f"{who}: a key written only per device is its device's, by every route",
              [got.get(k) for k in ("objectForInfoDictionaryKey: orientations",
                                    "infoDictionary: orientations",
                                    "CFBundleGetValueForInfoDictionaryKey")],
              [orientations] * 3)
        check("...the most particular form that applies wins, another platform's never",
              (got.get("...the main nib"), got.get("...the launch image"),
               got.get("...a key with no such form")), (nib, '"LaunchOS"', '"(nil)"'))
        check("...no suffixed key is left, and a name that only looks suffixed is",
              (got.get("...keys still carrying a suffix (0)"),
               got.get("...a name that only looks suffixed"),
               got.get("...and the identifier, untouched")), ("0", '"kept"', '"probe.pad"'))
        check("...and it is one dictionary, NSBundle's and CFBundle's",
              (got.get("...one object however often asked (1)"),
               got.get("CFBundleGetInfoDictionary is the same (1)")), ("1", "1"))
        wrote = f'"written on {who}"'
        check("...which the guest may write to, and each route answers what it wrote",
              [got.get(k) for k in ("a key the guest wrote: objectForKey:",
                                    "...objectForInfoDictionaryKey:",
                                    "...CFBundleGetValueForInfoDictionaryKey",
                                    "...CFBundleGetInfoDictionary",
                                    "...and it is still the one object (1)")],
              [wrote] * 4 + ["1"])
    # And a universal bundle as the launcher tells it on each device: on an
    # iPad the iPad's keys, the main nib among them, and on a phone the phone's.
    keys = ("objectForInfoDictionaryKey: orientations", "...the main nib",
            "CFBundleGetValueForInfoDictionaryKey")
    check("a universal app on an iPad reads its Info.plist as an iPad, main nib and all",
          [lines(parts.get("a universal app on an iPad", "")).get(k) for k in keys],
          [landscape, '"PadOS"', landscape])
    check("...and on a phone as a phone, as before",
          [lines(parts.get("a universal app on a phone", "")).get(k) for k in keys],
          ['"UIInterfaceOrientationPortrait"', '"Plain"', '"UIInterfaceOrientationPortrait"'])
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static NSString* guestInfoKey(NSBundle* bundle, NSString* key) {")
    key = src[i:src.index("\n}\n", i)]
    check("this side's own reads of a key go through the same fold",
          "id found = ios32InfoForDevice(info, ios32::guestIsPad())[key];" in key, True)
    i = src.index("void* ObjCBridge::guestInfoValue(void* key) {")
    value = src[i:src.index("\n}\n", i)]
    check("a key is asked of the guest's localised InfoPlist.strings first",
          value.index('guestLocalizedString(name, @"InfoPlist")')
          < value.index("guestInfoDictionary()"), True)
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    check("the two sends are answered for the guest's bundle",
          ('strcmp(sel_name, "infoDictionary") == 0' in body,
           'strcmp(sel_name, "objectForInfoDictionaryKey:") == 0' in body), (True, True))


@tier("local")
def check_who_the_guest_is() -> None:
    """One identity, answered the same through every route.

    The report is exact. One SDK's licence is a PSSR signature whose recovered
    message names the process, the SDK compares that field against the name the
    process reports, and getprogname reported `ios32` -- the launcher. The
    engine threw during Awake(), Mono exited 1, and nothing anywhere said why.

    The lesson is not about one function. Everything a guest can ask about
    itself reached the host's answer the same way, because on this side the
    host is a launcher that is running somebody else's app: the process name,
    the executable path, the bundle CoreFoundation hands back, the preferences
    domain, the environment, the passwd entry, the machine's name. Each was a
    separate wrong answer with the same cause, and the corpus says which of
    them are asked for -- fourteen apps import NSProcessInfo, eleven read the
    environment, six ask getpwuid, one writes CFPreferences.

    So the C bridges are asked directly, through m32run --identity, and what
    they say is checked against each other. The harness has no container of
    its own, so HOME and the passwd entry are the harness's there and only
    the device half can be driven; the rest is read out of the source.
    """
    print("\nwho the guest is")
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--identity"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --identity failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def line(pattern: str) -> str:
        m = re.search(pattern, out)
        return m.group(1) if m else "missing"

    # The device, through all four routes it can be asked. The machine is the
    # field an app reads uname for at all; the node name is what the machine
    # calls itself, which on the Mac the simulator runs on is what its owner
    # called it.
    check("gethostname is the device's, not this machine's",
          line(r"gethostname: (.+)"), "iPhone")
    check("...and uname says the same, with the same machine",
          line(r"uname: (nodename \S+, machine \S+)"),
          "nodename iPhone, machine iPhone6,1")
    check("...and so does sysctl, asked by name",
          line(r"sysctlbyname hw\.machine: (\S+)"), "iPhone6,1")
    # hw.model is the board the machine is built on, as an iPhone 5 answers
    # "N42AP" -- not the identifier again. An app that matches it against a
    # table of identifiers matched nothing on a device either.
    check("...and hw.model is that machine's board, as it is on the hardware",
          line(r"sysctlbyname hw\.model: (\S+)"), "N51AP")
    # An iPad app is told an iPad of its own era by every route, as its idiom
    # and model name already were: a guest's HD test can be the
    # machine being iPad1,1, and on "iPhone6,1" it looked for the phone's fonts.
    check("a guest shown as an iPad is told an iPad's machine",
          line(r"as an iPad: (.*)"),
          "sysctlbyname hw.machine iPad1,1, uname machine iPad1,1")
    # A phone app too, before SDK 7.0: an engine of 2011 maps hw.machine to a
    # device generation through a list that stops at the iPad 2, and on
    # "iPhone6,1" decided it was on no phone at all. The phone is chosen by
    # the screen the app is shown, so that the machine and UIScreen name one
    # device; from 7.0 on the answer is the one it was.
    check("a phone app built before SDK 7.0 is told a phone of its era, by its screen",
          [line(r"a phone app with no SDK named: (.*)"),
           line(r"a phone app built with SDK 4\.3: (.*)"),
           line(r"a phone app built with SDK 6\.1: (.*)"),
           line(r"a phone app built with SDK 6\.1 for 568 points: (.*)")],
          ["iPhone3,1, uname iPhone3,1"] * 3 + ["iPhone5,1, uname iPhone5,1"])
    check("...and from 7.0 on the phone it was told before",
          [line(r"a phone app built with SDK 7\.0: (.*)"),
           line(r"a phone app built with SDK 7\.0 for 568 points: (.*)")],
          ["iPhone6,1, uname iPhone6,1"] * 2)
    check("...an iPad app's answer is from the same table and has not moved",
          [line(r"an iPad app built with SDK 3\.2: (.*)"),
           line(r"an iPad app built with SDK 4\.3: (.*)"),
           line(r"an iPad app built with SDK 6\.1: (.*)")],
          ["iPad1,1, uname iPad1,1", "iPad2,1, uname iPad2,1", "iPad3,1, uname iPad3,1"])
    # A universal app on an iPad runs as an iPad and is told an iPad's
    # machine; on a phone, and a phone app on an iPad, a phone's.
    check("...a universal app on an iPad an iPad's, and on a phone a phone's",
          [line(r"a universal app on an iPad, SDK 6\.1: (.*)"),
           line(r"a universal app on a phone, SDK 6\.1: (.*)"),
           line(r"a phone app on an iPad, SDK 6\.1: (.*)")],
          ["iPad3,1, uname iPad3,1", "iPhone3,1, uname iPhone3,1",
           "iPhone3,1, uname iPhone3,1"])
    import os
    off = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--identity"],
                         capture_output=True, text=True, timeout=120,
                         env={**os.environ, "IOS32_ERA_MACHINE": "0"}).stdout

    def line_off(pattern: str) -> str:
        m = re.search(pattern, off)
        return m.group(1) if m else "missing"

    check("IOS32_ERA_MACHINE=0: every phone app is told the one phone again",
          [line_off(r"a phone app built with SDK 4\.3: (.*)"),
           line_off(r"a phone app built with SDK 6\.1 for 568 points: (.*)"),
           line_off(r"an iPad app built with SDK 3\.2: (.*)")],
          ["iPhone6,1, uname iPhone6,1"] * 2 + ["iPad1,1, uname iPad1,1"])
    check("...and the switch is written down",
          "`IOS32_ERA_MACHINE=0`" in read_source("docs/debugging.md"), True)
    launch = read_source("core/host/guest_runtime.mm")
    check("the launcher sets the machine from the bundle's own facts, once",
          ("const char* const machine = guestMachineFor(as_pad,\n"
           "                                                guestLinkedSdk(app.directory),\n"
           "                                                guestSupports568(app.directory));"
           in launch,
           launch.count("setGuestMachine(")), (True, 1))
    # And the numbers beside it, which NSProcessInfo now answers out of the
    # same constants: twelve cores from one query and two from the next is a
    # state no device is in.
    check("the core count is the device's", line(r"sysctlbyname hw\.ncpu: (\d+)"), "2")
    # One process's kinfo_proc, which a debugger check asks for its own pid.
    # TestFlight's SDK asserts the call succeeds before it reads P_TRACED, and
    # ENOENT was a failed assertion inside the guest's launch.
    check("sysctl answers kern.proc.pid with the size asked and nothing traced",
          line(r"sysctl kern\.proc\.pid: (.+)"), "0, 492 bytes, p_flag 0")
    check("...and so is the memory: an iPhone 5's, a gigabyte less the kernel's",
          line(r"sysctlbyname hw\.physmem: (\d+)"), "1064304640")
    # When the kernel started, which a guest's tick clock can subtract from
    # the time of day without checking the call: an ENOENT left its timeval as
    # stack, every thread measured from a boot of its own, and the blocking
    # pool thought the main thread's tasks were due hours later.
    check("sysctl answers kern.boottime as a 32-bit timeval in the past",
          line(r"sysctl kern\.boottime: (.+)"), "0, 8 bytes, in the past")
    # A game of 2010 sizes a memory squeeze by hw.memsize read into an int and
    # does not check the call. The refusal a 64-bit number got there left the
    # int as stack, the budget came out at 3.5 GB and the heap ran dry. The
    # kernel's sysctl_io_number gives the int when the number fits one.
    check("sysctl answers a 64-bit number asked for into an int with the int",
          line(r"sysctl hw\.memsize into an int: (.+)"),
          "0, 4 bytes, 1064304640, then 0xabababab")
    check("...into eight bytes with all of it",
          line(r"sysctl hw\.memsize into eight bytes: (.+)"), "0, 8 bytes, 1064304640")
    # The kernel's ENOMEM for a buffer too small is passed over by its
    # sysctl() when there is a length to write back: success, a length of
    # nothing, nothing copied -- what an iPhone 5 answered every string and
    # every eight-byte value asked into four bytes with.
    check("...and eight bytes that are no number, into four, are success and nothing",
          line(r"sysctl kern\.boottime into four bytes: (.+)"), "0, 0 bytes, 0xabababab")
    # The cache line, which an engine of 2010 asks by number from a static
    # initialiser and stores without looking at what the call returned.
    # ENOENT left it with whatever its stack held. The answer is the line of
    # the processor the other numbers describe, an int, and nothing past it
    # is written. Before: "-1, 0 bytes, 2880154539, then 0xabababab".
    check("sysctl answers the cache line by number, {CTL_HW, HW_CACHELINE}, as an int",
          line(r"sysctl hw\.cachelinesize by number: (.+)"), "0, 4 bytes, 64, then 0xabababab")
    # By name it is eight bytes on a device, copied whole or not at all, so
    # four bytes get nothing -- success, and the 0xAB still there.
    check("...and by name as a device gives it: eight bytes, so four get nothing",
          line(r"sysctlbyname hw\.cachelinesize: (.+)"), "0, 0 bytes, 2880154539")
    sysctl = read_source("core/src/bridge/libc_bridge.mm")
    check("...which is the constant beside the core count and the memory",
          ('{"hw.cachelinesize#int", kGuestCacheLineBytes},' in sysctl,
           '{"hw.cachelinesize#int", 2, {CTL_HW, HW_CACHELINE}, false},' in sysctl,
           'if (name == "hw.cachelinesize") return quad(kGuestCacheLineBytes, SysOut::Raw64);'
           in sysctl,
           "inline constexpr uint32_t kGuestCacheLineBytes = 64;"
           in read_source("core/include/ios32/objc_bridge.h")),
          (True, True, True, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    i = libc.index("if (shape == SysOut::Quad && cap == 4) {")
    arm = libc[i:libc.index("if (shape == SysOut::Cut && cap && cap < have) {", i)]
    check("a number that does not fit an int is ERANGE with nothing copied",
          ("const int32_t small = static_cast<int32_t>(big);" in arm,
           arm.index("if (static_cast<int64_t>(small) != big) return fail(ERANGE);")
           < arm.index("memcpy(dst, &small, 4);"),
           'if (name == "hw.memsize") return quad(kGuestMemoryBytes, SysOut::Quad);' in libc),
          (True, True, True))

    # The environment, built rather than passed through. The probe sets a
    # variable in the harness's own environment before asking for it: a name
    # this process really has and a phone does not must come back empty, which
    # is the whole claim.
    check("the environment is a phone's: who is logged in",
          line(r"getenv USER: (\S+)"), "mobile")
    check("...under both names", line(r"getenv LOGNAME: (\S+)"), "mobile")
    check("...with the path a device has",
          line(r"getenv PATH: (\S+)"), "/usr/bin:/bin:/usr/sbin:/sbin")
    check("...and the shell it has", line(r"getenv SHELL: (\S+)"), "/bin/sh")
    check("and the host's own environment is not consulted",
          line(r"getenv IOS32_IDENTITY_PROBE: (\S+)"), "(null)")
    check("CFFIXED_USER_HOME and HOME name one directory",
          line(r"getenv HOME: (\S+) CFFIXED_USER_HOME"), "is")

    # ---- the rest, which needs a container the harness has not got
    src = read_source("core/src/bridge/objc_bridge.mm")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")

    # The name, from one place. Four routes asked it and three of them used to
    # work it out for themselves.
    check("the process name is decided once",
          "std::string ObjCBridge::guestProcessName() {" in src
          and 'objc.guestCString(objc.guestProcessName().c_str())' in libc, True)
    check("...and the executable path with it",
          "std::string ObjCBridge::guestExecutablePath() {" in src
          and "path = objc.guestCString(objc.guestExecutablePath().c_str());" in libc,
          True)
    check("...and Objective-C asks the same question of the same answer",
          "@interface Ios32ProcessInfo : NSProcessInfo" in src
          and "b->guestProcessName().c_str()" in src, True)
    check("...and the class is put in front of the guest's NSProcessInfo",
          'if (strcmp(want, "NSProcessInfo") == 0) {' in src
          and 'want = "Ios32ProcessInfo";' in src, True)

    # The device numbers, in one place rather than three.
    check("the device's facts are one set of constants",
          'inline constexpr char kGuestMachine[] = "iPhone6,1";' in hdr
          and 'inline constexpr char kGuestHostname[] = "iPhone";' in hdr, True)
    check("...which NSProcessInfo answers out of too",
          "- (NSUInteger)processorCount { return ios32::kGuestCpuCount; }" in src
          and "- (NSString*)hostName { return @(ios32::kGuestHostname); }" in src,
          True)

    # The preferences. NSUserDefaults has been the guest's own for a long time
    # and CFPreferences was left alone on the grounds that nobody used it;
    # guests do.
    check("the CFPreferences family is answered by hand",
          'sym.compare(0, 14, "_CFPreferences") == 0' in cg
          and 'sym == "_CFPreferencesSetAppValue"' in cg
          and 'sym == "_CFPreferencesCopyAppValue"' in cg, True)
    check("...out of the same store NSUserDefaults uses",
          "void* ObjCBridge::guestDefaults() {" in src
          and "return (void*)[Ios32UserDefaults standardUserDefaults];" in src
          and "id defaults = (id)objc.guestDefaults();" in cg, True)
    check("...and only for the guest's own domain",
          "bool ObjCBridge::guestPrefsDomain(void* application_id) {" in src
          and "kCFPreferencesCurrentApplication" in src, True)

    # The account. On a phone there is one and it is mobile; on the Mac the
    # simulator runs on, the host's answer is the person's login account.
    check("getpwuid answers the account a phone has",
          "pw.pw_name = kUser;" in libc and "pw.pw_uid = 501;" in libc
          and "pw.pw_dir = const_cast<char*>(home.c_str());" in libc, True)
    check("...and Foundation's spelling of it agrees",
          '{"_NSUserName", 137},' in src
          and 'sym == "_NSUserName" || sym == "_NSFullUserName"' in src, True)

    # The container, through the two remaining spellings that named the
    # launcher's: confstr's temporary directory and CoreFoundation's home.
    check("confstr names the guest's container",
          "objc.guestPathFor(std::string(here))" in libc, True)
    check("...and so does CFCopyHomeDirectoryURL",
          'sym == "_CFCopyHomeDirectoryURL"' in cg, True)

    # The bundle, which is four questions with one answer: the guest's.
    check("the bundle a guest is handed is its own, in both APIs",
          'sym == "_CFBundleGetMainBundle"' in cg
          and "void* ObjCBridge::guestCFBundle() {" in src, True)
    # Its URL said where -bundlePath says it -- the short link in the guest's
    # home -- so "/../Documents" from either reaches the guest's Documents.
    # Not by making the CFBundle there: CF keeps one bundle per directory, and
    # one opened through the link while the real one is alive is the real one.
    url = cg[cg.index('if (sym == "_CFBundleCopyBundleURL") {'):]
    url = url[:url.index("\n    }\n")]
    check("...and CF's bundle URL is the path the guest is shown, not the real one",
          ("bundle == objc.guestCFBundle()" in url,
           "[NSURL fileURLWithPath:@(objc.guestBundleShownPath().c_str())" in url,
           "CFBundleCopyBundleURL((CFBundleRef)bundle)" in url), (True, True, True))
    # And the URLs of what is inside it: the short link too. A game writes the
    # URL into 256 bytes with CFURLGetFileSystemRepresentation, and from the
    # simulator's container a long name ran past that into an empty path.
    # The answers themselves are asked by guest_paths.py.
    check("...and CF's resource URLs in the guest's bundle are under the shown path",
          ("NSURL* told = [(NSURL*)objc.guestShortURL((void*)url) retain];" in cg,
           "give(shown(made));" in cg,
           "CFArrayAppendValue(told, objc.guestShortURL(" in cg,
           "give(bundle ? shown(place(bundle)) : nullptr);" in cg),
          (True, True, True, True))
    # A font's table tags are four-character codes held as themselves, and a
    # hidden family name the system hands out is answered through Core Text.
    tags = cg[cg.index('if (sym == "_CGFontCopyTableTags" || sym == "_CTFontCopyAvailableTables") {'):]
    tags = tags[:tags.index("\n    }\n")]
    named = cg[cg.index('if (sym == "_CGFontCreateWithFontName") {'):]
    named = named[:named.index("\n    }\n")]
    check("a font's table tags reach the guest as tags, and a hidden family makes a font",
          ("objc.noteHoldsPlainPointers(tags, false, true);" in tags,
           'CFStringHasPrefix(name, CFSTR("."))' in named,
           "CTFontCopyGraphicsFont(ct, nullptr)" in named),
          (True, True, True))
    # An image made from a provider the guest said was shorter than the image
    # reads: a device's read on into the guest's buffer, today's answers null.
    img = cg[cg.index('if (sym == "_CGImageCreate") {'):]
    img = img[:img.index("\n    }\n")]
    longer = cg[cg.index("CGDataProviderRef guestProviderAtLeast(GuestMemory& memory, CGDataProviderRef provider,"):]
    longer = longer[:longer.index("\n}\n")]
    chosen = cg[cg.index("CGDataProviderRef imageProvider(GuestMemory& memory, CGDataProviderRef provider, size_t w, size_t h,"):]
    chosen = chosen[:chosen.index("\n}\n")]
    check("a guest provider shorter than its image is read as far as the image needs",
          ("imageProvider(memory, provider, w, h, bpc, bpp, bpr, pairs / 2, info);" in img and
           "h && bpr ? uint64_t(bpr) * (h - 1) + (uint64_t(w) * bpp + 7) / 8 : 0;" in chosen and
           "return needed ? guestProviderAtLeast(memory, provider, needed) : nullptr;" in chosen,
           "longer ? longer : provider" in img,
           "if (longer) CGDataProviderRelease(longer);" in img,
           "memory.regionEnd(guest) < guest + needed" in longer),
          (True, True, True, True))
    # Its localisations as a phone of the day listed them: the development
    # region CF appends is taken off again when the bundle has others and it
    # is neither in the Info.plist's list nor a directory.
    locs = cg[cg.index('if (sym == "_CFBundleCopyBundleLocalizations") {'):]
    locs = locs[:locs.index("\n    }\n")]
    check("...and a development region that is neither listed nor a directory is not a localisation",
          ("CFEqual(CFArrayGetValueAtIndex(host, n - 1), dev)" in locs,
           "if (!in_plist && !has_dir) {" in locs, "n > 1" in locs), (True, True, True))
    # A PDF dictionary's pairs go to the guest's function with the key in a
    # cell of the guest's and the value as a token. The PDF bridges are the
    # device build's only, so this is read rather than run.
    pdf = cg[cg.index('if (sym == "_CGPDFDictionaryApplyFunction") {'):]
    pdf = pdf[:pdf.index("\n    }\n")]
    check("CGPDFDictionaryApplyFunction enters the guest once a pair, key in a guest cell",
          ("CGPDFDictionaryApplyFunction(" in pdf,
           "objc.callGuestPointer(fn, {pdfName(key.c_str()), objc.handleFor((void*)value), info}" in pdf),
          (True, True))
    # And its executable, which CF answers relative to a bundle that is not the
    # process's main one the first time it is asked -- a path with no slash.
    exe = cg[cg.index('if (sym == "_CFBundleCopyExecutableURL") {'):]
    exe = exe[:exe.index("\n    }\n")]
    check("...and the executable's URL is absolute, under the shown path",
          ("bundle == objc.guestCFBundle()" in exe,
           "[shown stringByAppendingPathComponent:exe]" in exe,
           "CFBundleCopyExecutableURL((CFBundleRef)bundle)" in exe), (True, True, True))
    # And every guest starts where a device starts it, at the root, whatever
    # directory the guest before it in this process changed to.
    launch = read_source("core/host/guest_runtime.mm")
    check("...and each guest starts at /, not where the last one left the process",
          'if (::chdir("/") != 0)' in launch
          and launch.index('if (::chdir("/") != 0)')
          > launch.index("s->bridge->setGuestContainer(app.identifier.UTF8String);"), True)
    check("...and the list of them holds nothing of the launcher's",
          'strcmp(sel_name, "allBundles") == 0 && guest_bundle_' in src, True)
    check("...and an app that looks itself up by identifier finds itself",
          'strcmp(sel_name, "bundleWithIdentifier:") == 0 && guest_bundle_' in src,
          True)
    # A non-system identifier is looked for among the bundles the guest ships
    # and is nil at once otherwise: the real lookup took 5.8 s to say no to
    # Scoreloop's.
    look = src[src.index('strcmp(sel_name, "bundleWithIdentifier:") == 0 && guest_bundle_'):]
    look = look[:look.index("#if TARGET_OS_IPHONE")]
    check("...and anybody's but Apple's is looked for in the guest's own bundles only",
          ('![wanted hasPrefix:@"com.apple."]' in look,
           'for (NSString* sub in @[@"", @"Frameworks", @"PlugIns"])' in look,
           "returnToGuest(interpreter, found ? handleFor(found) : 0);" in look),
          (True, True, True))


# What an iPhone 5 on iOS 9.0.2 answered about itself, as tools/devprobe's
# cases (os_machine.m, os_limits.m, os_process.m, os_signals.m, os_clocks.m and
# libc_helpers.m's __udivmoddi4 rows) asked it: the device's own lines, kept as
# they came. m32run --device-facts asks the same questions call for call.
DEVICE_ANSWERS = ROOT / "tests/data/devprobe-iphone5-ios9.0.2-os.jsonl"


def _device_facts() -> tuple[dict, dict, dict]:
    """The device's lines, and m32run's as that device and as told, by case."""
    device = {}
    for raw in DEVICE_ANSWERS.read_text().splitlines():
        o = json.loads(raw)
        if "case" in o:
            device[o["case"]] = o
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--device-facts"],
                       capture_output=True, text=True, timeout=300)
    if r.returncode != 0:
        raise SystemExit(f"m32run --device-facts failed:\n{r.stdout[-4000:]}\n{r.stderr[-4000:]}")
    here, told = {}, {}
    for raw in r.stdout.splitlines():
        if not raw.startswith("DEVICEFACT "):
            continue
        o = json.loads(raw[len("DEVICEFACT "):])
        if o["case"].startswith("told."):
            o["case"] = o["case"][len("told."):]
            told[o["case"]] = o
        else:
            here[o["case"]] = o
    return device, here, told


def _string_row(text: str) -> dict:
    """A kernel string asked for as os_machine.m asks: its length, the string,
    and four bytes of it -- which is the swallowed ENOMEM, nothing written,
    unless the string and its terminator fit."""
    n = len(text) + 1
    four = ({"returned": 0, "errno": 0, "length": n,
             "bytes": "a5a5a5a5 " + (text.encode() + b"\0").hex() + " a5a5a5a5"} if n <= 4
            else {"returned": 0, "errno": 0, "length": 0,
                  "bytes": "a5a5a5a5 a5a5a5a5 a5a5a5a5"})
    return {"lengthOnly": [0, 0, n], "returned": 0, "errno": 0, "length": n,
            "pastClean": True, "value": text, "intoFour": four}


@tier("local")
def check_the_machine_answers_as_an_iphone_5() -> None:
    """sysctl, uname, host_info, sysconf, getrlimit and the rest, as the device.

    An iPhone 5 (iPhone5,2) on iOS 9.0.2 was asked what the machine and the
    system are, through every route an app has (tools/devprobe), and Purple
    Emulator answered differently on 140 lines: hw.cputype, hw.cpufamily,
    hw.optional.*, kern.osversion and twenty more were ENOENT; kern.osrelease
    and uname were the Mac's Darwin 25; a buffer too small for a string was
    ENOMEM where the kernel's sysctl() passes that over and answers success
    with a length of nothing; a failure wrote 0 to the caller's length;
    host_info refused the old five-word count; kinfo_proc was all zero;
    getrlimit, sysconf's child limit and the memory were the Mac's or a round
    gigabyte; SIGKILL's disposition could be read; and getpgrp, getsid,
    getgroups, mach_approximate_time, __udivmoddi4 and vm_kernel_page_size were
    not there by name.

    m32run --device-facts asks the same questions, call for call, through the
    traps and the whole dispatch, as that iPhone 5 -- machine iPhone5,2, iOS
    9.0.2 -- and every answer has to be the device's, field for field. Then as
    the guest is told by default (iPhone6,1, iOS 9.3.5): the names and the
    version-bound values follow what it is told, and nothing else moves.
    """
    print("\nthe machine answers as an iPhone 5")
    if not PRIMARY_IMAGE.exists() or not M32RUN.exists():
        check("m32run and the image are there to ask", False, True)
        return
    device, here, told = _device_facts()
    check("the probe asked every question the device was asked",
          sorted(c for c in device if c not in here), [])

    # Where Purple Emulator answers otherwise on purpose. hw.cpufrequency: an
    # A6 on iOS 9 says ENOENT, the devices these apps were written for answered
    # it, and a game reads it into an int without looking at the call. The
    # process's name in its kinfo_proc is the guest's own, here the harness's
    # image.
    progname = here.get("os.sysctl.mib:kern.proc.pid", {}).get("value", {}).get("comm")
    kept = {"os.sysctl.hw.cpufrequency", "os.sysctl.hw.cpufrequency_max"}

    def expected(case: str, row: dict) -> dict:
        want = json.loads(json.dumps(row))
        if case == "os.sysctl.mib:kern.proc.pid":
            want["value"]["comm"] = progname
        if case.startswith("libc.helper.divide.u64:"):
            # Only the one helper resolved by name is this check's; the rest
            # of the row is the arithmetic's (tests/checks of the helpers).
            want["value"] = {"__udivmoddi4": row["value"]["__udivmoddi4"]}
        if case == "os.clock.byName":
            # CACurrentMediaTime is a bridge generated for iOS alone
            # (IOS32_GEN_IOS), which this harness, a Mac's, is built without:
            # dlsym finds it in the app, as the device did, and not here.
            want["value"]["CACurrentMediaTime"] = False
        if case == "os.processInfo.system":
            want["value"] = {k: row["value"][k] for k in
                             ("operatingSystemVersionString", "operatingSystemVersion")}
        return want

    def differs(answers: dict, wants: dict) -> list:
        out = []
        for case, row in sorted(wants.items()):
            got = answers.get(case)
            if case in kept or got is None:
                continue
            for key in ("value", "bytes", "skip"):
                if row.get(key) != got.get(key):
                    out.append((case, key, row.get(key), got.get(key)))
        return out

    check("CACurrentMediaTime is generated for iOS alone, so only the app finds it by name",
          '"_CACurrentMediaTime", IOS32_GEN_IOS(gen_CACurrentMediaTime)' in
          read_source("core/src/bridge/generated_bridges.mm"), True)
    wants = {c: expected(c, row) for c, row in device.items()}
    named = here.get("os.process.progname", {}).get("value", {}).get("getprogname", "")
    check("the comm in the kinfo_proc is the guest's executable, as getprogname names it",
          (bool(progname), progname == named[:16]), (True, True))
    check("...and every other answer is the iPhone 5's, field for field", differs(here, wants), [])
    check("...but hw.cpufrequency, which iOS 9 dropped and its era answered",
          [here[c]["value"]["value"] for c in sorted(kept)], [1300000000, 1300000000])

    # As told by default: a phone app of SDK 7.0 and later is told iPhone6,1,
    # built on N51AP, and an app built before iOS 10 is told 9.3.5 -- whose
    # build is 13G36 and whose Darwin is 15.6.0. The kernel's own string is the
    # table's (see guestReleaseFor), whose date nobody read off a device.
    table = read_source("core/src/bridge/objc_bridge.mm")
    m = re.search(r'\{"9\.3\.5", "13G36", "15\.6\.0",\s*"([^"]*)"\s*"([^"]*)"\}', table)
    kernel = (m.group(1) + m.group(2)) if m else "missing"
    check("9.3.5 has a row: its build, its Darwin and a kernel of the A6's",
          (bool(m), kernel.startswith("Darwin Kernel Version 15.6.0: "),
           kernel.endswith("/RELEASE_ARM_S5L8950X")), (True, True, True))
    told_wants = dict(wants)
    for name, text in (("hw.machine", "iPhone6,1"), ("hw.model", "N51AP"),
                       ("hw.targettype", "N51"), ("kern.osrelease", "15.6.0"),
                       ("kern.version", kernel), ("kern.osversion", "13G36")):
        told_wants["os.sysctl." + name] = {"value": _string_row(text)}
    for mib, text in (("6,1(hw.machine)", "iPhone6,1"), ("6,2(hw.model)", "N51AP"),
                      ("1,2(kern.osrelease)", "15.6.0"), ("1,4(kern.version)", kernel),
                      ("1,65(kern.osversion)", "13G36")):
        row = _string_row(text)
        told_wants["os.sysctl.mib:" + mib] = {
            "value": {k: row[k] for k in ("lengthOnly", "returned", "errno", "length", "value")}}
    uname = dict(wants["os.uname"]["value"], release="15.6.0", version=kernel, machine="iPhone6,1")
    told_wants["os.uname"] = {"value": uname}
    told_wants["os.processInfo.system"] = {"value": {
        "operatingSystemVersionString": "Version 9.3.5 (Build 13G36)",
        "operatingSystemVersion": [9, 3, 5]}}
    check("...asked again as told by default, every question again",
          sorted(c for c in device if c not in told), [])
    check("as told: the machine's names and the version's values follow what it is told, "
          "and nothing else moves", differs(told, told_wants), [])


@tier("anywhere")
def check_an_alert_can_be_dismissed_quietly() -> None:
    """UIAlertView's private -dismiss closes the alert and clicks nothing.

    A guest can send -dismiss to the alert from inside its own
    -alertView:clickedButtonAtIndex:, and the stand-in did not answer it.
    """
    print("\nan alert can be dismissed quietly")
    src = read_source("core/src/bridge/objc_bridge.mm")
    alert = src[src.index("@implementation Ios32AlertView"):]
    alert = alert[:alert.index("@end")]
    quiet = alert[alert.index("- (void)dismissAnimated:(BOOL)animated {"):]
    quiet = quiet[:quiet.index("\n}\n")]
    away = alert[alert.index("- (void)ios32PutAway {"):] if "- (void)ios32PutAway {" in alert else ""
    away = away[:away.index("\n}\n")] if away else ""
    down = alert[alert.index("- (UIAlertController*)ios32TakeDown {"):] \
        if "- (UIAlertController*)ios32TakeDown {" in alert else ""
    down = down[:down.index("\n}\n")] if down else ""
    check("the alert stand-in answers -dismiss and -dismissAnimated:",
          ("- (void)dismiss {\n    [self dismissAnimated:YES];" in alert,
           "[shown dismissViewControllerAnimated:animated" in quiet,
           "if (self->_shownController == shown) [self ios32PutAway];" in quiet),
          (True, True, True))
    # Nothing clicked and nothing told: the alert is down, and the holds -show
    # took go back; see check_a_dialogue_holds_its_delegate_only_while_it_is_up.
    check("...which tells the delegate nothing, and puts the alert away",
          ("ios32Clicked" in quiet + away + down, "Ios32TellModalDelegate" in quiet + away + down,
           "[self ios32TakeDown];" in away and "_shownController = nil;" in down,
           "[self release];" in away),
          (False, False, True, True))


@tier("anywhere")
def check_an_alert_has_its_text_fields_before_and_after_it_is_shown() -> None:
    """The alert stand-in's text fields are its own, from the style to the end.

    A UIAlertView with a text style had its fields as soon as the style was
    set and kept them while it lived. A guest can set the style, give
    -textFieldAtIndex:0 a text and only then send -show; pressed, its
    -alertView:clickedButtonAtIndex: reads the same field and hands the text
    to +stringWithString:. The stand-in's field was the UIAlertController's:
    nil until -show made the controller, and set to nil when a button was
    pressed, before the delegate was told -- so the guest set nothing, read
    nil, and raised.

    The stand-in is UIKit's and is not built for the harness, so its source
    is read.
    """
    print("\nan alert has its text fields before and after it is shown")
    src = read_source("core/src/bridge/objc_bridge.mm")
    alert = src[src.index("@implementation Ios32AlertView"):]
    alert = alert[:alert.index("\n@end")]

    def method(head: str) -> str:
        if head not in alert:
            return ""
        at = alert.index(head)
        return alert[at:alert.index("\n}\n", at)]
    setter = method("- (void)setAlertViewStyle:(NSInteger)style {")
    check("the fields are made when the style is set: none, one, one, two",
          ("[_fields addObject:[[[UITextField alloc] initWithFrame:CGRectZero] autorelease]];"
           in setter,
           "const NSUInteger want = Ios32AlertFieldCount(style);" in setter,
           "return style == 1 || style == 2 ? 1 : style == 3 ? 2 : 0;" in alert),
          (True, True, True))
    check("...secure for SecureTextInput, and for the second of a login's two",
          "own.secureTextEntry = style == 1 || (style == 3 && i == 1);" in setter, True)
    at_index = method("- (UITextField*)textFieldAtIndex:(NSInteger)index {")
    check("-textFieldAtIndex: answers them, and raises for an index the style lacks",
          ("return _fields[(NSUInteger)index];" in at_index,
           "if (index < 0 || index >= (NSInteger)_fields.count) {" in at_index,
           "[NSException raise:NSInvalidArgumentException" in at_index),
          (True, True, True))
    show = method("- (void)show {")
    check("-show puts up a field for each, as the guest left it",
          ("for (UITextField* own in _fields) {" in show,
           "Ios32CopyAlertField(own, shown);" in show,
           "to.text = from.text;" in alert,
           "to.secureTextEntry = from.secureTextEntry;" in alert,
           "to.keyboardType = from.keyboardType;" in alert),
          (True, True, True, True, True))
    check("...and no field is the controller's alone",
          ("self->_field = f;" in alert, "_field = nil;" in alert), (False, False))
    clicked = method("- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {")
    take = method("- (void)ios32TakeTyped {")
    down = method("- (UIAlertController*)ios32TakeDown {")
    dismiss = method("- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {")
    check("what was typed is in the guest's field before the delegate is told",
          ("((UITextField*)_fields[i]).text = ((UITextField*)shown[i]).text;" in take,
           "[self ios32TakeTyped];" in down
           and down.index("[self ios32TakeTyped];") < down.index("_shownController = nil;"),
           "[self ios32TakeDown];" in clicked
           and clicked.index("[self ios32TakeDown];") < clicked.index("clickedButtonAtIndex:"),
           "[self ios32TakeTyped];" in dismiss
           and dismiss.index("[self ios32TakeTyped];") < dismiss.index("willDismissWithButtonIndex:")),
          (True, True, True, True))
    check("...and while the alert is up, as it is typed",
          ("action:@selector(ios32Typed:)" in show,
           "forControlEvents:UIControlEventEditingChanged];" in show,
           "[self ios32TakeTyped];" in method("- (void)ios32Typed:(UITextField*)shown {")),
          (True, True, True))
    check("the fields go with the alert, not with the press",
          ("[_fields release];" in method("- (void)ios32LetGoOfItsOwn {")
           and "[self ios32LetGoOfItsOwn];" in method("- (void)dealloc {"),
           "_fields" in clicked + down), (True, False))


@tier("anywhere")
def check_a_modal_view_delegate_is_told_in_its_own_words() -> None:
    """A delegate with only the SDK betas' modalView: methods hears from the stand-ins.

    UIAlertView and UIActionSheet were two kinds of one UIModalView before the
    SDK shipped, with one delegate protocol: -modalView:clickedButtonAtIndex:,
    -modalView:willDismissWithButtonIndex:, -modalView:didDismissWithButtonIndex:,
    -willPresentModalView:, -didPresentModalView:, -modalViewCancel:. An app
    built for iPhone OS 2.2 has a delegate with two of those and none of the
    published names, and starts its game from -modalView:didDismissWithButtonIndex:;
    the stand-in asked only for the alertView: forms, so it was told nothing.

    Each message goes as the published form where the delegate answers that
    and as the modal-view form only where it does not, so no delegate hears
    both. The stand-ins are UIKit's and not built for the harness: the source
    is read.
    """
    print("\na modal view delegate is told in its own words")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static SEL Ios32ModalDelegateForm(id delegate, SEL published, SEL modal) {") \
        if "static SEL Ios32ModalDelegateForm(" in src else -1
    form = src[at:src.index("\n}\n", at)] if at >= 0 else ""
    first = "if ([delegate respondsToSelector:published]) return published;"
    second = "if ([delegate respondsToSelector:modal]) return modal;"
    check("the published form where the delegate answers it, else the modal-view one, else none",
          (first in form and second in form and form.index(first) < form.index(second),
           form.rstrip().endswith("return NULL;")), (True, True))
    tells = [(m.group(1), m.group(2), m.group(3) is not None)
             for m in re.finditer(r"Ios32TellModalDelegate\(\s*&[\w>-]+, self,\s*@selector\(([\w:]+)\),"
                                  r"\s*@selector\(([\w:]+)\)(, index)?\);", src)]

    def body(cls: str, head: str) -> str:
        impl = src[src.index(f"@implementation {cls}"):]
        impl = impl[:impl.index("\n@end")]
        if head not in impl:
            return ""
        i = impl.index(head)
        return impl[i:impl.index("\n}\n", i)]

    def told(text: str) -> list:
        return [(m.group(1), m.group(2))
                for m in re.finditer(r"@selector\(([\w:]+)\),\s*@selector\(([\w:]+)\)", text)]
    check("a pressed alert: clicked, will dismiss, did dismiss, each with its twin",
          told(body("Ios32AlertView", "- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {")),
          [("alertView:clickedButtonAtIndex:", "modalView:clickedButtonAtIndex:"),
           ("alertView:willDismissWithButtonIndex:", "modalView:willDismissWithButtonIndex:"),
           ("alertView:didDismissWithButtonIndex:", "modalView:didDismissWithButtonIndex:")])
    # Shown: will present as it is shown, and did present once, from one place -- the presentation's end, or
    # whatever ends it first (a press, the guest's dismissal), as an iPhone of iOS 9 told it before any of the
    # end: show, willPresent, didPresent, willDismiss, didDismiss.
    said = "- (void)ios32SayPresented {"

    def says_first(text: str) -> bool:
        """Whether the text has the presentation told before it tells the delegate anything of its own."""
        at, tell = text.find("[self ios32SayPresented];"), text.find("Ios32TellModalDelegate(")
        return at >= 0 and (tell < 0 or at < tell)

    def presented(cls: str, show: str, ends: tuple[str, ...]) -> tuple:
        shown, say = body(cls, show), body(cls, said)
        once = "    if (!_shownController || _saidPresented) return;\n    _saidPresented = YES;\n"
        # Shown: will present told, then the flag cleared, then the presentation, whose end says it.
        order = [shown.find(w) for w in ("Ios32TellModalDelegate(", "_saidPresented = NO;",
                                         "presentViewController:", "[self ios32SayPresented];")]
        return (told(shown) + told(say),
                -1 not in order and order == sorted(order),
                once in say and say.index(once) < say.index("Ios32TellModalDelegate("),
                [end for end in ends if not says_first(body(cls, end))])
    ends = ("- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {",
            "- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {")
    check("...and shown: will present, did present -- the second once, at the presentation's end or before "
          "whatever ends it first",
          presented("Ios32AlertView", "- (void)show {", ends + ("- (void)dismissAnimated:(BOOL)animated {",)),
          ([("willPresentAlertView:", "willPresentModalView:"),
            ("didPresentAlertView:", "didPresentModalView:")], True, True, []))
    check("a sheet the same, by its own names",
          (told(body("Ios32ActionSheet", "- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {")),
           presented("Ios32ActionSheet", "- (void)ios32Show {", ends)),
          ([("actionSheet:clickedButtonAtIndex:", "modalView:clickedButtonAtIndex:"),
            ("actionSheet:willDismissWithButtonIndex:", "modalView:willDismissWithButtonIndex:"),
            ("actionSheet:didDismissWithButtonIndex:", "modalView:didDismissWithButtonIndex:")],
           ([("willPresentActionSheet:", "willPresentModalView:"),
             ("didPresentActionSheet:", "didPresentModalView:")], True, True, [])))
    check("...and the guest's own dismissal of either: will dismiss, then did dismiss, each with "
          "its twin",
          [told(body(cls, "- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {"))
           + told(body(cls, "- (void)ios32Dismissed:(NSInteger)index {"))
           for cls, word in (("Ios32AlertView", "alertView"), ("Ios32ActionSheet", "actionSheet"))],
          [[(f"{word}:willDismissWithButtonIndex:", "modalView:willDismissWithButtonIndex:"),
            (f"{word}:didDismissWithButtonIndex:", "modalView:didDismissWithButtonIndex:")]
           for word in ("alertView", "actionSheet")])
    check("...and a sheet closed as a popover is its cancel button's press, not the system's cancel",
          (told(body("Ios32ActionSheet",
                     "- (void)popoverPresentationControllerDidDismissPopover:")),
           "[self ios32Pressed:_cancelButtonIndex tapped:NO];" in body(
               "Ios32ActionSheet", "- (void)popoverPresentationControllerDidDismissPopover:"),
           "@selector(actionSheetCancel:)" in src[src.index("@implementation Ios32ActionSheet"):]
           .split("\n@end")[0]),
          ([], True, False))
    # Every send to either delegate goes through the one place that chooses:
    # a form sent beside it is a delegate told twice.
    both = body("Ios32AlertView", "- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {") + \
        body("Ios32AlertView", "- (void)show {") + \
        body("Ios32AlertView", "- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {") + \
        body("Ios32AlertView", "- (void)ios32Dismissed:(NSInteger)index {") + \
        body("Ios32ActionSheet", "- (void)ios32Clicked:(NSInteger)index tapped:(BOOL)tapped {") + \
        body("Ios32ActionSheet", "- (void)ios32Show {") + \
        body("Ios32ActionSheet", "- (void)dismissWithClickedButtonIndex:(NSInteger)index animated:(BOOL)animated {") + \
        body("Ios32ActionSheet", "- (void)ios32Dismissed:(NSInteger)index {") + \
        body("Ios32AlertView", said) + body("Ios32ActionSheet", said)
    check("...and nothing is sent to either delegate beside it",
          (len(tells), "objc_msgSend" in both, "respondsToSelector" in both), (14, False, False))


# The driver the stand-ins are run under; see _alert_standins_answers.
_ALERT_STANDINS_DRIVER = r"""
#import "ios32/host_bundle.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>

// What the stand-ins reach for outside themselves. The dialogue window is a
// controller that writes down what it is asked to present and is done at
// once -- or, while g_present_later is set, when the driver says, as a
// presentation that takes its time is; the table of alerts on screen is
// nothing.
static NSMutableArray* g_shown;
static NSMutableArray* g_said;
static NSMutableArray* g_present_later;
static NSMutableArray* g_loop;
@interface Ios32TestPresenter : UIViewController
@end
@implementation Ios32TestPresenter
- (void)presentViewController:(UIViewController*)vc
                     animated:(BOOL)animated
                   completion:(void (^)(void))completion {
    [g_shown addObject:vc];
    [g_said addObject:@"presented"];
    if (!completion) return;
    if (g_present_later) {
        [g_present_later addObject:[[completion copy] autorelease]];
    } else {
        completion();
    }
}
@end
static Ios32TestPresenter* g_presenter;
static UIViewController* Ios32HostPresenter(void) { return g_presenter; }
static void Ios32NoteLiveAlert(id) {}
// The guest's BOOL, which the popover reads its delegate's answer as, and
// whether the guest is told it is on an iPad, which the popover asks as it is
// made: an iPad, unless the driver says otherwise.
namespace ios32 {
typedef unsigned char GuestBOOL;
static bool g_guest_pad = true;
bool guestIsPad() { return g_guest_pad; }
// The SDK the guest names and the screen it is told: today's, unless the
// driver says otherwise, under which no dialogue is put up itself.
static double g_sdk = 9.0;
double guestLinkedSdkTold() { return g_sdk; }
const char* screenOverride() { return "320x480"; }
// The scale a popover is drawn at, and the sweep asked for once one is up.
//@@POPOVERSCALE@@
struct ObjCBridge {
    static bool in_session;
    static ObjCBridge* live() {
        static ObjCBridge one;
        return in_session ? &one : nullptr;
    }
    void settleGuestBarsSoon() {}
    // What is given to the main loop: run as it is given, or, while g_loop is
    // set, when the driver turns the loop.
    static void giveToMainLoop(void (^work)(void)) {
        if (g_loop) [g_loop addObject:[[work copy] autorelease]];
        else work();
    }
    // The guest's is what the driver's own classes have.
    bool guestImplements(void* obj, const char* sel) {
        Method const m = class_getInstanceMethod(object_getClass((id)obj), sel_registerName(sel));
        return m && m != class_getInstanceMethod(UIViewController.class, sel_registerName(sel));
    }
};
bool ObjCBridge::in_session = false;
// Which way up the guest is told it is.
static int g_told = 1;
int hostInterfaceOrientation() { return g_told; }
}

//@@STANDINS@@

// A press is UIKit's to make, by calling the action's handler; kept here so
// that the driver can make one.
static char kHandler;
static id (*g_make_action)(id, SEL, NSString*, UIAlertActionStyle, void (^)(UIAlertAction*));
static id makeAction(id cls, SEL sel, NSString* title, UIAlertActionStyle style,
                     void (^handler)(UIAlertAction*)) {
    id action = g_make_action(cls, sel, title, style, handler);
    objc_setAssociatedObject(action, &kHandler, handler, OBJC_ASSOCIATION_COPY_NONATOMIC);
    return action;
}
// There is no UIApplication to route a control's action through, so it goes
// straight to its target.
static void sendAction(id control, SEL, SEL action, id target, UIEvent*) {
    ((void (*)(id, SEL, id))objc_msgSend)(target, action, control);
}
// Nothing was really presented, so a dismissal is over at once -- or, while
// g_later is set, when the driver says, as an animated one is.
static NSMutableArray* g_later;
static void dismissNow(id, SEL, BOOL, void (^completion)(void)) {
    if (!completion) return;
    if (g_later) {
        [g_later addObject:[[completion copy] autorelease]];
    } else {
        completion();
    }
}

static void press(UIAlertController* ac, NSString* title) {
    for (UIAlertAction* a in ac.actions) {
        if (![a.title isEqualToString:title]) continue;
        void (^handler)(UIAlertAction*) = objc_getAssociatedObject(a, &kHandler);
        handler(a);
        return;
    }
    [g_said addObject:[NSString stringWithFormat:@"no action %@", title]];
}

static NSString* views(UIView* v) {
    NSMutableArray* out = [NSMutableArray array];
    for (UIView* s in v.subviews) {
        if ([s isKindOfClass:UILabel.class]) {
            [out addObject:[NSString stringWithFormat:@"UILabel(%@)", ((UILabel*)s).text]];
        } else if ([s isKindOfClass:UIButton.class]) {
            [out addObject:[NSString stringWithFormat:@"UIButton(%@)",
                                                     [(UIButton*)s titleForState:UIControlStateNormal]]];
        } else {
            [out addObject:NSStringFromClass(s.class)];
        }
    }
    return [out componentsJoinedByString:@" "];
}

static NSString* actions(UIAlertController* ac) {
    NSMutableArray* out = [NSMutableArray array];
    for (UIAlertAction* a in ac.actions) {
        const char* style = a.style == UIAlertActionStyleCancel        ? "cancel"
                            : a.style == UIAlertActionStyleDestructive ? "destructive"
                                                                       : "default";
        [out addObject:[NSString stringWithFormat:@"%@:%s:%s", a.title, a.enabled ? "on" : "off",
                                                  style]];
    }
    return [out componentsJoinedByString:@" "];
}

// Flushed, so that the lines before a crash are still read.
static void say(const char* key, NSString* value) {
    printf("%s: %s\n", key, value.UTF8String);
    fflush(stdout);
}

// Everything heard since `from`, in order.
static NSString* heard(NSUInteger from) {
    return [[g_said subarrayWithRange:NSMakeRange(from, g_said.count - from)]
        componentsJoinedByString:@", "];
}

// Every stand-in freed, counted and heard where it happens.
static int g_freed;
static void (*g_alert_dealloc)(id, SEL);
static void (*g_sheet_dealloc)(id, SEL);
static void hear(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
static void alertDealloc(id self, SEL cmd) {
    ++g_freed;
    hear(@"freed");
    g_alert_dealloc(self, cmd);
}
static void sheetDealloc(id self, SEL cmd) {
    ++g_freed;
    hear(@"freed");
    g_sheet_dealloc(self, cmd);
}

// `work` on a thread of its own, the main run loop turning meanwhile and a
// little after, so that what that thread sent to the main queue has run.
static void onAnotherThread(void (^work)(void)) {
    __block BOOL done = NO;
    [NSThread detachNewThreadWithBlock:^{
        work();
        done = YES;
    }];
    while (!done) {
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
}

static UIAlertAction* actionTitled(UIAlertController* ac, NSString* title) {
    for (UIAlertAction* a in ac.actions) {
        if ([a.title isEqualToString:title]) return a;
    }
    return nil;
}
static void hear(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    [g_said addObject:[[[NSString alloc] initWithFormat:format arguments:args] autorelease]];
    va_end(args);
}

static UIButton* firstButton(UIView* v) {
    for (UIView* s in v.subviews) {
        if ([s isKindOfClass:UIButton.class]) return (UIButton*)s;
    }
    return nil;
}

// The guest: a delegate that changes the dialogue when it is told it is about
// to go up, as delegates of the era did, and a target it puts on a button.
@interface Ios32TestGuest : NSObject {
@public
    int change;
}
@end
@implementation Ios32TestGuest
- (void)willPresentAlertView:(UIView*)alert {
    hear(@"willPresent (visible %s): %@", [(id)alert isVisible] ? "yes" : "no", views(alert));
    NSArray* sub = alert.subviews;
    if (change == 1) {
        ((UILabel*)sub[0]).text = @"New title";
        ((UILabel*)sub[1]).text = @"New message";
        [(UIButton*)sub[2] setTitle:@"Close" forState:UIControlStateNormal];
        ((UIButton*)sub[3]).hidden = YES;
        ((UIButton*)sub[4]).enabled = NO;
        [(UIButton*)sub[5] addTarget:self
                              action:@selector(pressed:)
                    forControlEvents:UIControlEventTouchUpInside];
        [alert addSubview:[[[UIImageView alloc] initWithFrame:CGRectZero] autorelease]];
    } else if (change == 2) {
        for (UIView* s in sub) {
            if ([s isKindOfClass:UIButton.class]) s.hidden = YES;
        }
    } else if (change == 3) {
        [firstButton(alert) addTarget:self
                               action:@selector(pressed:)
                     forControlEvents:UIControlEventTouchUpInside];
    } else if (change == 5) {
        ((UIButton*)sub[3]).enabled = NO;
    } else if (change == 6) {
        [(id)alert show];
    }
}
- (void)didPresentAlertView:(id)alert { hear(@"didPresent"); }
- (void)alertView:(id)alert clickedButtonAtIndex:(NSInteger)i { hear(@"clicked %ld", (long)i); }
- (void)alertView:(id)alert willDismissWithButtonIndex:(NSInteger)i {
    hear(@"willDismiss %ld", (long)i);
}
- (void)alertView:(id)alert didDismissWithButtonIndex:(NSInteger)i {
    hear(@"didDismiss %ld", (long)i);
}
- (void)willPresentActionSheet:(UIView*)sheet {
    hear(@"willPresentActionSheet (visible %s): %@", [(id)sheet isVisible] ? "yes" : "no",
         views(sheet));
    if (change == 4) {
        ((UILabel*)sheet.subviews[0]).text = @"New pick";
        [firstButton(sheet) addTarget:self
                               action:@selector(pressed:)
                     forControlEvents:UIControlEventTouchUpInside];
    } else if (change == 6) {
        [(id)sheet showInView:nil];
    }
}
- (void)didPresentActionSheet:(id)sheet { hear(@"didPresentActionSheet"); }
- (void)actionSheet:(id)sheet clickedButtonAtIndex:(NSInteger)i { hear(@"clicked %ld", (long)i); }
- (void)actionSheet:(id)sheet willDismissWithButtonIndex:(NSInteger)i {
    hear(@"willDismiss %ld", (long)i);
}
- (void)actionSheet:(id)sheet didDismissWithButtonIndex:(NSInteger)i {
    hear(@"didDismiss %ld", (long)i);
}
// The system's cancel, which a sheet closed as a popover is not.
- (void)actionSheetCancel:(id)sheet { hear(@"cancel"); }
- (void)pressed:(UIButton*)button {
    hear(@"target %@", [button titleForState:UIControlStateNormal]);
}
@end

#define FMT(...) [NSString stringWithFormat:__VA_ARGS__]

// A guest's own object made a dialogue's delegate, as the object that raises a
// dialogue of the era usually is: it says when it is told and when it is freed.
static int g_owned_freed;
// A view that says it is in a window, which this program cannot make, while
// it is told to.
static BOOL g_hung;
@interface Ios32TestHung : UIView
@end
@implementation Ios32TestHung
- (UIWindow*)window { return g_hung ? (UIWindow*)self : nil; }
@end

@interface Ios32TestOwned : NSObject {
@public
    // An alert to show again from its own -alertView:clickedButtonAtIndex:,
    // once.
    id reshow;
    // An alert to dismiss from -dealloc where it is still visible, as a
    // delegate of the era cleaned up after itself.
    id dismissOnDealloc;
    // Whether it says its own count as it is told the dialogue is done.
    BOOL sayCount;
    // Whether its owner lets go of it from inside its own
    // -alertView:clickedButtonAtIndex:, which it then says.
    BOOL releaseInClick;
}
@end
@implementation Ios32TestOwned
- (void)dealloc {
    if (dismissOnDealloc && [dismissOnDealloc isVisible]) {
        hear(@"dismissing");
        [dismissOnDealloc dismissWithClickedButtonIndex:0 animated:NO];
    }
    ++g_owned_freed;
    hear(@"delegate freed");
    [super dealloc];
}
- (void)alertView:(id)alert clickedButtonAtIndex:(NSInteger)i {
    if (releaseInClick) {
        hear(@"clicked %ld", (long)i);
        [self release];
        return;
    }
    id again = reshow;
    reshow = nil;
    [again show];
}
- (void)popoverControllerDidDismissPopover:(id)popover { hear(@"popover dismissed"); }
- (void)alertView:(id)alert didDismissWithButtonIndex:(NSInteger)i {
    hear(@"didDismiss %ld", (long)i);
}
- (void)actionSheet:(id)sheet didDismissWithButtonIndex:(NSInteger)i {
    if (sayCount) {
        hear(@"didDismiss %ld held %lu", (long)i, (unsigned long)[self retainCount]);
    } else {
        hear(@"didDismiss %ld", (long)i);
    }
}
- (void)leaderboardViewControllerDidFinish:(id)controller {
    if (sayCount) {
        hear(@"finished held %lu", (unsigned long)[self retainCount]);
    } else {
        hear(@"finished");
    }
}
- (void)mediaPickerDidCancel:(id)picker { hear(@"cancelled"); }
@end

// When `d` went: as the guest's other reference to it was let go of, or only
// as the dialogue that named it went, or never. The dialogue is kept until
// then, as the handle table keeps a stand-in the guest was handed for the
// session.
static NSString* freedWhen(id d, id dialogue) {
    const int before = g_owned_freed;
    @autoreleasepool { [d release]; }
    const bool by_owner = g_owned_freed > before;
    @autoreleasepool { [dialogue release]; }
    return by_owner ? @"when its owner let go"
           : g_owned_freed > before ? @"when the dialogue went"
                                    : @"never";
}

static unsigned long held(id d) { return (unsigned long)[d retainCount]; }

// The dialogue on screen pressed, and the pool its press autoreleased into
// drained, as a turn of the run loop drains it.
static void pressShown(NSString* title) {
    @autoreleasepool {
        UIAlertController* shown = g_shown.lastObject;
        press(shown, title);
        [g_shown removeObjectIdenticalTo:shown];
    }
}

// What a dialogue's -delegate answers, read as a guest reads it: "it", "nil",
// or "-" for a dialogue with no such getter.
static NSString* names(id dialogue) {
    if (![dialogue respondsToSelector:@selector(delegate)]) return @"-";
    @autoreleasepool {
        return [dialogue delegate] ? @"it" : @"nil";
    }
}

// Shown, its delegate's other owner lets go of it while it is up, and then
// pressed: what is heard from the show to the dialogue's going -- the
// delegate's going among it, what the dialogue names after the release, and
// whatever the press still tells.
static NSString* letGoWhileUp(id d, id dialogue, void (^show)(void), NSString* button) {
    const NSUInteger from = g_said.count;
    @autoreleasepool {
        show();
        [d release];
    }
    hear(@"names %@", names(dialogue));
    // Pressed, and heard returning before the pool the press autoreleased
    // into drains.
    @autoreleasepool {
        UIAlertController* shown = g_shown.lastObject;
        press(shown, button);
        hear(@"press returned");
        [g_shown removeObjectIdenticalTo:shown];
    }
    hear(@"let go of");
    @autoreleasepool { [dialogue release]; }
    return heard(from);
}

// What UIKit's own class does with a delegate given to its initialiser: the
// property's attributes, the count, and what it names once its owner let go.
static NSString* uikitsOwn(Class cls) {
    objc_property_t p = class_getProperty(cls, "delegate");
    NSArray* attributes = [@(p ? property_getAttributes(p) : "") componentsSeparatedByString:@","];
    Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
    id made = cls == UIAlertView.class
                  ? [[UIAlertView alloc] initWithTitle:@"T"
                                               message:nil
                                              delegate:d
                                     cancelButtonTitle:@"OK"
                                     otherButtonTitles:nil]
                  : [[UIActionSheet alloc] initWithTitle:@"T"
                                                delegate:d
                                       cancelButtonTitle:@"Cancel"
                                  destructiveButtonTitle:nil
                                       otherButtonTitles:nil];
    const unsigned long count = held(d);
    const int before = g_owned_freed;
    @autoreleasepool { [d release]; }
    const bool freed = g_owned_freed > before;
    NSString* after = !freed ? @"kept" : [made delegate] ? @"freed, still named" : @"freed, nil";
    [made release];
    return FMT(@"%s, %lu, %@", [attributes containsObject:@"W"] ? "weak" : "not weak", count, after);
}

// Who holds a dialogue's delegate, and until when. Run as it is, and again
// under IOS32_DIALOGUE_KEEPS_DELEGATE=1.
// A page of a popover's that names its size by the name it had before iOS 7.
static void sizeByItsOlderName(UIViewController* vc, CGFloat w, CGFloat h) {
    ((void (*)(id, SEL, CGSize))objc_msgSend)(
        vc, NSSelectorFromString(@"setContentSizeForViewInPopover:"), CGSizeMake(w, h));
}
@interface Ios32TestSizedPage : UIViewController
@property(nonatomic) BOOL up;
@end
@implementation Ios32TestSizedPage
- (void)viewDidLoad {
    [super viewDidLoad];
    sizeByItsOlderName(self, 540, 420);
}
- (UIViewController*)presentingViewController { return self.up ? g_presenter : nil; }
@end
@interface Ios32TestOwnedPage : UIViewController
@end
@implementation Ios32TestOwnedPage
- (void)dealloc {
    ++g_owned_freed;
    [super dealloc];
}
@end
static NSString* sizeNow(Ios32PopoverController* p, UIViewController* page) {
    return FMT(@"%.0fx%.0f at %.2f", p.popoverContentSize.width, p.popoverContentSize.height,
               page.view.transform.a);
}

static void delegates(void) {
    say("uikit's own alert", uikitsOwn(UIAlertView.class));
    say("uikit's own sheet", uikitsOwn(UIActionSheet.class));
    // What each names, read back while its delegate is alive and once its
    // owner has let go of it; never shown.
    {
        NSMutableArray* read = [NSMutableArray array];
        for (int kind = 0; kind < 4; ++kind) {
            Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
            id made = nil;
            if (kind == 0) {
                made = [[Ios32AlertView alloc] ios32InitWithTitle:@"N"
                                                          message:nil
                                                         delegate:d
                                                cancelButtonTitle:@"OK"
                                                otherButtonTitles:@[]];
            } else if (kind == 1) {
                made = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"N"
                                                           delegate:d
                                                  cancelButtonTitle:@"Cancel"
                                             destructiveButtonTitle:nil
                                                  otherButtonTitles:@[]];
            } else if (kind == 2) {
                made = [[Ios32MediaPickerController alloc] init];
                [made setDelegate:d];
            } else {
                made = [[Ios32PopoverController alloc]
                    initWithContentViewController:[[[UIViewController alloc] init] autorelease]];
                [made setDelegate:d];
            }
            NSString* alive = names(made);
            @autoreleasepool { [d release]; }
            [read addObject:FMT(@"%@ %@", alive, names(made))];
            [made release];
        }
        say("dialogue delegates read back, then once their owner let go",
            [read componentsJoinedByString:@" | "]);
    }
    // Let go of by its owner from inside its own click: held for that
    // callback alone, it goes as the click returns and hears nothing more.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        d->releaseInClick = YES;
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"C"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[ @"OK" ]];
        const NSUInteger from = g_said.count;
        @autoreleasepool { [c show]; }
        @autoreleasepool {
            UIAlertController* shown = g_shown.lastObject;
            press(shown, @"OK");
            hear(@"press returned");
            [g_shown removeObjectIdenticalTo:shown];
        }
        say("alert delegate let go of inside its click", heard(from));
        @autoreleasepool { [c release]; }
    }
    // Never shown: named by the initialiser, and by the setter.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* a = [[Ios32AlertView alloc] ios32InitWithTitle:@"N"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"OK"
                                                     otherButtonTitles:@[]];
        const unsigned long by_init = held(d);
        NSString* init_when = freedWhen(d, a);
        Ios32TestOwned* e = [[Ios32TestOwned alloc] init];
        Ios32AlertView* b = [[Ios32AlertView alloc] init];
        @autoreleasepool { b.delegate = e; }
        const unsigned long by_setter = held(e);
        say("alert delegate never shown", FMT(@"%lu, freed %@ | by the setter %lu, freed %@",
                                              by_init, init_when, by_setter, freedWhen(e, b)));
    }
    // Shown and pressed, the delegate's owner keeping it until afterwards.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"S"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[ @"OK" ]];
        const unsigned long before = held(d);
        @autoreleasepool { [c show]; }
        const unsigned long up = held(d);
        pressShown(@"OK");
        const unsigned long after = held(d);
        say("alert delegate shown and pressed",
            FMT(@"%lu %lu %lu | freed %@", before, up, after, freedWhen(d, c)));
    }
    // Shown, and its owner lets go of it while it is up: the shape of a scene
    // that raises an alert, releases it, and is released itself.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"L"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[ @"OK" ]];
        say("alert delegate let go while up", letGoWhileUp(d, c, ^{ [c show]; }, @"OK"));
    }
    // Dismissed by the guest with an index, and quietly with UIAlertView's
    // private -dismiss.
    for (int quiet = 0; quiet < 2; ++quiet) {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"G"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[]];
        @autoreleasepool { [c show]; }
        const unsigned long up = held(d);
        @autoreleasepool {
            if (quiet) {
                [c dismiss];
            } else {
                [c dismissWithClickedButtonIndex:0 animated:NO];
            }
        }
        [g_shown removeLastObject];
        say(quiet ? "alert delegate dismissed quietly" : "alert delegate dismissed by the guest",
            FMT(@"%lu %lu", up, held(d)));
        freedWhen(d, c);
    }
    // A delegate replaced while the alert is up takes the hold over.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32TestOwned* e = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"R"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[]];
        @autoreleasepool { [c show]; }
        const unsigned long first_up = held(d);
        @autoreleasepool { c.delegate = e; }
        const unsigned long first_after = held(d), second_after = held(e);
        pressShown(@"Cancel");
        say("alert delegate replaced while up",
            FMT(@"%lu | %lu %lu | %lu", first_up, first_after, second_after, held(e)));
        freedWhen(d, nil);
        freedWhen(e, c);
    }

    // A delegate given while the alert is up holds where none was given at
    // the show.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"Z"
                                                               message:nil
                                                              delegate:nil
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[]];
        @autoreleasepool { [c show]; }
        @autoreleasepool { c.delegate = d; }
        const unsigned long up = held(d);
        pressShown(@"Cancel");
        say("alert delegate given while up after none", FMT(@"%lu %lu", up, held(d)));
        freedWhen(d, c);
    }
    // Shown again from its own -alertView:clickedButtonAtIndex:: the second
    // showing holds the delegate as the first did.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"A"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[]];
        d->reshow = c;
        @autoreleasepool { [c show]; }
        const unsigned long up = held(d);
        pressShown(@"Cancel");
        const unsigned long again = held(d);
        const char* visible = c.isVisible ? "up" : "down";
        pressShown(@"Cancel");
        say("alert delegate shown again from its callback",
            FMT(@"%lu %lu %s %lu", up, again, visible, held(d)));
        freedWhen(d, c);
    }
    // Dismissed twice before the first is done (and pressed once it is
    // down), and pressed while a dismissal is under way: the delegate is
    // told once.
    for (int pressed = 0; pressed < 2; ++pressed) {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"T"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[ @"OK" ]];
        @autoreleasepool { [c show]; }
        const NSUInteger from = g_said.count;
        @autoreleasepool {
            g_later = [NSMutableArray array];
            [c dismissWithClickedButtonIndex:0 animated:YES];
            if (pressed) {
                press(g_shown.lastObject, @"OK");
            } else {
                [c dismissWithClickedButtonIndex:0 animated:YES];
            }
            NSArray* later = g_later;
            g_later = nil;
            for (void (^completion)(void) in later) completion();
            // And a press of the controller after it is down, which answers
            // for nothing.
            if (!pressed) press(g_shown.lastObject, @"OK");
        }
        [g_shown removeLastObject];
        say(pressed ? "alert pressed while a dismissal is under way" : "alert dismissed twice",
            FMT(@"%@ | %lu", heard(from), held(d)));
        freedWhen(d, c);
    }
    // Dismissed quietly, and then by its delegate's own -dealloc where it is
    // still visible: it is not, and the delegate is told nothing.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32AlertView* c = [[Ios32AlertView alloc] ios32InitWithTitle:@"Q"
                                                               message:nil
                                                              delegate:d
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[]];
        @autoreleasepool { [c show]; }
        @autoreleasepool { [c dismiss]; }
        [g_shown removeLastObject];
        const char* visible = c.isVisible ? "yes" : "no";
        d->dismissOnDealloc = c;
        const NSUInteger from = g_said.count;
        @autoreleasepool { [d release]; }
        say("alert delegate freed after a quiet dismissal",
            FMT(@"visible %s | %@", visible, heard(from)));
        [c release];
    }

    // The sheet the same.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32ActionSheet* s = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"N"
                                                                  delegate:d
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"A" ]];
        const unsigned long by_init = held(d);
        say("sheet delegate never shown", FMT(@"%lu, freed %@", by_init, freedWhen(d, s)));
    }
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32ActionSheet* s = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"S"
                                                                  delegate:d
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"A" ]];
        const unsigned long before = held(d);
        @autoreleasepool { [s showInView:nil]; }
        const unsigned long up = held(d);
        pressShown(@"A");
        const unsigned long after = held(d);
        say("sheet delegate shown and pressed",
            FMT(@"%lu %lu %lu | freed %@", before, up, after, freedWhen(d, s)));
    }
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32ActionSheet* s = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"L"
                                                                  delegate:d
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"A" ]];
        say("sheet delegate let go while up",
            letGoWhileUp(d, s, ^{ [s showInView:nil]; }, @"A"));
    }
    // Closed as a popover is, with no button, and dismissed by the guest.
    for (int popover = 0; popover < 2; ++popover) {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32ActionSheet* s = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"P"
                                                                  delegate:d
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"A" ]];
        @autoreleasepool { [s showInView:nil]; }
        const unsigned long up = held(d);
        @autoreleasepool {
            if (popover) {
                [s popoverPresentationControllerDidDismissPopover:nil];
            } else {
                [s dismissWithClickedButtonIndex:1 animated:NO];
            }
        }
        [g_shown removeLastObject];
        say(popover ? "sheet delegate closed as a popover" : "sheet delegate dismissed by the guest",
            FMT(@"%lu %lu", up, held(d)));
        freedWhen(d, s);
    }

    // Nothing to present from: a sheet answers at once, and Game Center's
    // screen too, each holding its delegate while it is told.
    {
        Ios32TestPresenter* presenter = g_presenter;
        g_presenter = nil;
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        d->sayCount = YES;
        Ios32ActionSheet* s = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"E"
                                                                  delegate:d
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"A" ]];
        NSUInteger from = g_said.count;
        @autoreleasepool { [s showInView:nil]; }
        say("sheet delegate told with nothing to present from",
            FMT(@"%@ | %lu", heard(from), held(d)));
        freedWhen(d, s);
        Ios32TestOwned* e = [[Ios32TestOwned alloc] init];
        e->sayCount = YES;
        id gc = [[Ios32GameCenterViewController alloc] initWithNibName:nil bundle:nil];
        @autoreleasepool { [gc setLeaderboardDelegate:e]; }
        from = g_said.count;
        @autoreleasepool { [gc ios32PutUpNotice]; }
        say("game center delegate told with nothing to present from",
            FMT(@"%@ | %lu", heard(from), held(e)));
        freedWhen(e, gc);
        g_presenter = presenter;
    }

    // Game Center's screen, and the media picker on top of it: held from the
    // notice going up until the delegate is told.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        id gc = [[Ios32GameCenterViewController alloc] initWithNibName:nil bundle:nil];
        @autoreleasepool { [gc setLeaderboardDelegate:d]; }
        const unsigned long by_setter = held(d);
        say("game center delegate never shown",
            FMT(@"%lu, freed %@", by_setter, freedWhen(d, gc)));
    }
    for (int picker = 0; picker < 2; ++picker) {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        id gc = picker ? [[Ios32MediaPickerController alloc] init]
                       : [[Ios32GameCenterViewController alloc] initWithNibName:nil bundle:nil];
        @autoreleasepool {
            if (picker) {
                [gc setDelegate:d];
            } else {
                [gc setLeaderboardDelegate:d];
            }
        }
        const unsigned long before = held(d);
        const NSUInteger from = g_said.count;
        @autoreleasepool { [gc ios32PutUpNotice]; }
        const unsigned long up = held(d);
        pressShown(@"OK");
        const unsigned long after = held(d);
        NSString* told = heard(from);
        say(picker ? "media picker delegate put up and closed"
                   : "game center delegate put up and closed",
            FMT(@"%lu %lu %lu | %@ | freed %@", before, up, after, told, freedWhen(d, gc)));
    }
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        id gc = [[Ios32GameCenterViewController alloc] initWithNibName:nil bundle:nil];
        @autoreleasepool { [gc setLeaderboardDelegate:d]; }
        say("game center delegate let go while up",
            letGoWhileUp(d, gc, ^{ [gc ios32PutUpNotice]; }, @"OK"));
    }

    // The popover: held from its presentation to its dismissal, by the same
    // rule, and not kept for life under the switch, which it never was.
    {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32PopoverController* p = [[Ios32PopoverController alloc]
            initWithContentViewController:[[[UIViewController alloc] init] autorelease]];
        @autoreleasepool { p.delegate = d; }
        say("popover delegate never shown", FMT(@"%lu, freed %@", held(d), freedWhen(d, p)));
    }
    for (int change = 0; change < 3; ++change) {
        Ios32TestOwned* d = [[Ios32TestOwned alloc] init];
        Ios32TestOwned* e = change == 1 ? [[Ios32TestOwned alloc] init] : nil;
        Ios32PopoverController* p = [[Ios32PopoverController alloc]
            initWithContentViewController:[[[UIViewController alloc] init] autorelease]];
        @autoreleasepool { p.delegate = d; }
        const unsigned long before = held(d);
        @autoreleasepool {
            [p presentPopoverFromRect:CGRectZero
                               inView:nil
             permittedArrowDirections:UIPopoverArrowDirectionAny
                             animated:NO];
        }
        [g_shown removeLastObject];
        const unsigned long up = held(d);
        @autoreleasepool {
            if (change) p.delegate = e;
        }
        const unsigned long first_after = held(d);
        const unsigned long second_after = e ? held(e) : 0;
        @autoreleasepool { [p dismissPopoverAnimated:NO]; }
        if (change == 0) {
            say("popover delegate shown and dismissed",
                FMT(@"%lu %lu %lu | freed %@", before, up, held(d), freedWhen(d, p)));
        } else if (change == 1) {
            say("popover delegate changed while shown",
                FMT(@"%lu | %lu %lu | %lu", up, first_after, second_after, held(e)));
            freedWhen(d, nil);
            freedWhen(e, p);
        } else {
            say("popover delegate set to nil while shown",
                FMT(@"%lu %lu %lu", up, first_after, held(d)));
            freedWhen(d, p);
        }
    }

    // Up as the session ends: none is left on the lists the next one reads.
    {
        const int before = g_owned_freed;
        NSUInteger up = 0;
        @autoreleasepool {
            Ios32TestOwnedPage* page = [[[Ios32TestOwnedPage alloc] init] autorelease];
            Ios32PopoverController* p =
                [[[Ios32PopoverController alloc] initWithContentViewController:page] autorelease];
            [p presentPopoverFromRect:CGRectZero inView:nil permittedArrowDirections:0 animated:NO];
            [g_shown removeLastObject];
            up = g_ios32_popover_contents.count;
            [p ios32ForgetDelegate];
        }
        say("popover up as the session ends",
            FMT(@"%lu, %lu, its page %s", (unsigned long)up,
                (unsigned long)g_ios32_popover_contents.count, g_owned_freed > before ? "freed" : "kept"));
    }

    // What an iPad app puts in one, on a phone's screen.
    const CGRect was = g_presenter.view.frame;
    g_presenter.view.frame = CGRectMake(0, 0, 402, 874);
    const struct { const char* name; CGSize size; CGFloat y; bool table; } pages[] = {
        {"popover too wide", {540, 420}, 100, false},
        {"popover too tall below what it points at", {300, 700}, 300, false},
        {"popover too tall for the screen", {300, 1000}, 100, false},
        {"popover that fits", {200, 150}, 100, false},
        {"popover with a list", {320, 1000}, 100, true},
    };
    for (const auto& page : pages) {
        @autoreleasepool {
            UIViewController* vc = [[[UIViewController alloc] init] autorelease];
            const CGRect full = {CGPointZero, page.size};
            vc.view = page.table ? [[[UITableView alloc] initWithFrame:full] autorelease]
                                 : [[[UIView alloc] initWithFrame:full] autorelease];
            UIView* holder = [[[UIView alloc] initWithFrame:full] autorelease];
            [holder addSubview:vc.view];
            Ios32PopoverController* p =
                [[[Ios32PopoverController alloc] initWithContentViewController:vc] autorelease];
            p.popoverContentSize = page.size;
            [p presentPopoverFromRect:CGRectZero inView:nil permittedArrowDirections:0 animated:NO];
            [g_shown removeLastObject];
            // As one on screen is placed: straight, since there is no window.
            const NSUInteger arrows = [p ios32FitTo:page.size
                                               from:CGRectMake(190, page.y, 10, 10)
                                             arrows:UIPopoverArrowDirectionAny];
            const CGSize put = vc.preferredContentSize;
            vc.view.frame = CGRectMake(0, 0, put.width, put.height);
            const CGSize sees = vc.view.bounds.size, told = p.popoverContentSize;
            const CGFloat scale = vc.view.transform.a;
            [p dismissPopoverAnimated:NO];
            say(page.name, FMT(@"%.0fx%.0f, sees %.0fx%.0f, told %.0fx%.0f, scale %.2f, arrows %lu, then %.2f %.0fx%.0f",
                               put.width, put.height, sees.width, sees.height, told.width, told.height,
                               scale, (unsigned long)arrows, vc.view.transform.a,
                               vc.preferredContentSize.width, vc.preferredContentSize.height));
        }
    }
    // A page that names its size itself, as it is loaded and again while it is up.
    for (double sdk : {4.3, 7.0}) {
        @autoreleasepool {
            ios32::g_sdk = sdk;
            Ios32TestSizedPage* page = [[[Ios32TestSizedPage alloc] init] autorelease];
            Ios32PopoverController* p =
                [[[Ios32PopoverController alloc] initWithContentViewController:page] autorelease];
            [p presentPopoverFromRect:CGRectZero inView:nil permittedArrowDirections:0 animated:NO];
            [g_shown removeLastObject];
            page.up = YES;
            NSString* all = sizeNow(p, page);
            sizeByItsOlderName(page, 200, 200);
            all = FMT(@"%@ | %@", all, sizeNow(p, page));
            sizeByItsOlderName(page, 540, 420);
            all = FMT(@"%@ | %@", all, sizeNow(p, page));
            p.popoverContentSize = CGSizeMake(300, 100);
            sizeByItsOlderName(page, 250, 250);
            all = FMT(@"%@ | %@", all, sizeNow(p, page));
            [p dismissPopoverAnimated:NO];
            say(FMT(@"popover sized by its page %.1f", sdk).UTF8String,
                FMT(@"%@ | then %.0fx%.0f", all, page.preferredContentSize.width,
                    page.preferredContentSize.height));

            UIViewController* none = [[[UIViewController alloc] init] autorelease];
            Ios32PopoverController* q =
                [[[Ios32PopoverController alloc] initWithContentViewController:none] autorelease];
            say(FMT(@"popover sized by nobody %.1f", sdk).UTF8String,
                FMT(@"%.0fx%.0f", q.popoverContentSize.width, q.popoverContentSize.height));
        }
    }
    for (double sdk : {4.3, 7.0}) {
        for (int tinted = 0; tinted < 2; ++tinted) {
            @autoreleasepool {
                ios32::g_sdk = sdk;
                UIViewController* vc = [[[UIViewController alloc] init] autorelease];
                UIView* holder = [[[UIView alloc] init] autorelease];
                [holder addSubview:vc.view];
                Ios32PopoverController* p =
                    [[[Ios32PopoverController alloc] initWithContentViewController:vc] autorelease];
                if (tinted) p.backgroundColor = UIColor.greenColor;
                [p presentPopoverFromRect:CGRectZero inView:nil permittedArrowDirections:0 animated:NO];
                [g_shown removeLastObject];
                CGFloat r = -1, g = -1, b = -1, a = -1;
                [holder.backgroundColor getRed:&r green:&g blue:&b alpha:&a];
                NSString* ground = FMT(@"%.2f %.2f %.2f", r, g, b);
                [p dismissPopoverAnimated:NO];
                say(FMT(@"popover ground %.1f%s", sdk, tinted ? " tinted" : "").UTF8String, ground);
            }
        }
    }
    ios32::g_sdk = 9.0;
    g_presenter.view.frame = was;
}

// A dialogue with a view of its guest's in it, before iOS 7: put up itself.
static NSString* rect(UIView* v) {
    const CGRect r = v.frame;
    return FMT(@"{%g,%g,%g,%g}", r.origin.x, r.origin.y, r.size.width, r.size.height);
}

// An iPad's split view of before iOS 8, with two pages of the guest's.
@interface Ios32TestPage : UIViewController {
@public
    unsigned turns;
}
@end
@implementation Ios32TestPage
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)to { return turns >> to & 1; }
@end
@interface Ios32TestSplitEar : NSObject {
@public
    UIBarButtonItem* button;
    Ios32PopoverController* popover;
}
@end
@implementation Ios32TestSplitEar
- (void)splitViewController:(id)split
     willHideViewController:(UIViewController*)page
          withBarButtonItem:(UIBarButtonItem*)item
       forPopoverController:(Ios32PopoverController*)pop {
    hear(@"hide %@ button %@ popover of %@", page.title, item.title, pop.contentViewController.title);
    button = item;
    popover = pop;
}
- (void)splitViewController:(id)split
     willShowViewController:(UIViewController*)page
  invalidatingBarButtonItem:(UIBarButtonItem*)item {
    hear(@"show %@ %s", page.title, item == button ? "its button" : "another button");
}
- (void)splitViewController:(id)split
          popoverController:(id)pop
  willPresentViewController:(UIViewController*)page {
    hear(@"present %@", page.title);
}
@end
@interface Ios32TestSplitKeeper : Ios32TestSplitEar
@end
@implementation Ios32TestSplitKeeper
- (BOOL)splitViewController:(id)split
   shouldHideViewController:(UIViewController*)page
              inOrientation:(UIInterfaceOrientation)o {
    return NO;
}
@end
// A class of the guest's that places both pages itself and does not pass it on.
@interface Ios32TestOwnSplit : Ios32SplitViewController
@end
@implementation Ios32TestOwnSplit
- (void)viewWillAppear:(BOOL)animated {
    [[self.viewControllers[0] view] setFrame:CGRectMake(40, 0, 300, 900)];
    [[self.viewControllers[1] view] setFrame:CGRectMake(400, 0, 368, 900)];
}
@end
static Ios32TestPage* pageCalled(NSString* title, unsigned turns) {
    Ios32TestPage* page = [[[Ios32TestPage alloc] init] autorelease];
    page.title = title;
    page->turns = turns;
    return page;
}
static NSString* where(Ios32SplitViewController* split) {
    [split.view layoutIfNeeded];
    NSMutableArray* all = [NSMutableArray array];
    for (UIViewController* page in split.viewControllers)
        [all addObject:page.viewIfLoaded.superview == split.view ? rect(page.view) : @"out"];
    return [all componentsJoinedByString:@" "];
}
static void splitViews(void) {
    ios32::ObjCBridge::in_session = true;
    ios32::g_guest_pad = false;
    @try {
        [[[Ios32SplitViewController alloc] init] autorelease];
        say("split view on a phone", @"made");
    } @catch (NSException* e) {
        say("split view on a phone", FMT(@"%@ %@", e.name, e.reason));
    }
    ios32::g_guest_pad = true;
    for (double sdk : {4.3, 5.1}) {
        @autoreleasepool {
            ios32::g_sdk = sdk;
            ios32::g_told = 1;
            const NSUInteger from = g_said.count;
            Ios32TestSplitEar* ear = [[[Ios32TestSplitEar alloc] init] autorelease];
            UIViewController* second = pageCalled(@"Second", 2);
            UINavigationController* first = [[[UINavigationController alloc]
                initWithRootViewController:pageCalled(@"First", 0x1e)] autorelease];
            Ios32SplitViewController* split = [[[Ios32SplitViewController alloc] init] autorelease];
            split.viewControllers = @[first, second];
            split.delegate = ear;
            split.view.frame = CGRectMake(0, 0, 768, 1024);
            [split viewWillAppear:NO];
            NSString* const way = FMT(@"split view %.1f", sdk);
            say(FMT(@"%@ upright", way).UTF8String, FMT(@"%@ | %@", where(split), heard(from)));
            const NSUInteger pressed = g_said.count;
            [ear->popover presentPopoverFromBarButtonItem:ear->button
                                 permittedArrowDirections:UIPopoverArrowDirectionAny
                                                 animated:NO];
            say(FMT(@"%@ popover", way).UTF8String,
                FMT(@"%@ | %@ | page's %s", where(split), heard(pressed),
                    Ios32SplitViewOf(first.topViewController) == split ? "split view" : "none"));
            [ear->popover dismissPopoverAnimated:NO];
            [g_shown removeAllObjects];
            const NSUInteger turned = g_said.count;
            ios32::g_told = 3;
            split.view.frame = CGRectMake(0, 0, 1024, 768);
            say(FMT(@"%@ on its side", way).UTF8String, FMT(@"%@ | %@", where(split), heard(turned)));
            NSString* takes = @"";
            for (int o = 1; o <= 4; ++o)
                if ([split shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o])
                    takes = FMT(@"%@%d", takes, o);
            say(FMT(@"%@ accepts", way).UTF8String, takes);
            split.viewControllers = @[first, pageCalled(@"Other", 0x1e)];
            say(FMT(@"%@ given another page", way).UTF8String,
                FMT(@"%@ | the old one's %s", where(split), Ios32SplitViewOf(second) ? "still" : "none"));
        }
    }
    ios32::g_sdk = 5.1;
    for (Class cls : {Ios32TestSplitKeeper.class, Ios32TestOwnSplit.class}) {
        @autoreleasepool {
            ios32::g_told = 1;
            const NSUInteger from = g_said.count;
            const bool own = cls == Ios32TestOwnSplit.class;
            Ios32SplitViewController* split =
                [[[(own ? cls : Ios32SplitViewController.class) alloc] init] autorelease];
            split.viewControllers = @[pageCalled(@"First", 2), pageCalled(@"Second", 2)];
            split.delegate = [[(own ? Ios32TestSplitEar.class : cls) alloc] init];
            split.view.frame = CGRectMake(0, 0, 768, 1024);
            [split viewWillAppear:NO];
            say(own ? "split view that places its pages itself" : "split view told to keep its first page",
                FMT(@"%@ | %@", where(split), heard(from)));
        }
    }
}
static NSString* upAs(id dialogue) {
    UIViewController* shown = g_shown.lastObject;
    if (!shown) return @"nothing";
    if ([shown isKindOfClass:UIAlertController.class]) return @"a UIAlertController";
    [shown.view layoutIfNeeded];
    return [dialogue isDescendantOfView:shown.view] ? @"itself" : NSStringFromClass(shown.class);
}
static void ofTheEra(void) {
    Method go = class_getInstanceMethod(Ios32EraDialogueController.class,
                                        @selector(dismissViewControllerAnimated:completion:));
    if (!class_addMethod(Ios32EraDialogueController.class,
                         @selector(dismissViewControllerAnimated:completion:), (IMP)dismissNow, "v@:B@?"))
        method_setImplementation(go, (IMP)dismissNow);
    Ios32TestGuest* guest = [[Ios32TestGuest alloc] init];
    Ios32AlertView* (^alert)(NSString*) = ^(NSString* message) {
        return [[[Ios32AlertView alloc] ios32InitWithTitle:@"Name"
                                                   message:message
                                                  delegate:guest
                                         cancelButtonTitle:@"Cancel"
                                         otherButtonTitles:@[ @"OK" ]] autorelease];
    };
    for (NSNumber* sdk in @[ @4.3, @7.0 ]) {
        ios32::g_sdk = sdk.doubleValue;
        const char* age = sdk.doubleValue < 7 ? "4.3" : "7.0";
        Ios32AlertView* a = alert(@"\n");
        UITextField* field = [[[UITextField alloc] initWithFrame:CGRectMake(12, 45, 260, 25)] autorelease];
        [a addSubview:field];
        field.text = @"typed";
        [a show];
        const NSUInteger from = g_said.count;
        NSString* up = upAs(a);
        UIButton *cancel = a.buttons[0], *ok = a.buttons[1];
        const CGRect l = cancel.frame, r = ok.frame;
        say(FMT(@"alert with a field, linked against %s", age).UTF8String,
            FMT(@"%@, field %@ in it %d, buttons below it %d, side by side %d", up, rect(field),
                field.superview == a, l.origin.y >= CGRectGetMaxY(field.frame),
                l.size.width > 100 && l.origin.y == r.origin.y && CGRectGetMaxX(l) < r.origin.x));
        if (sdk.doubleValue < 7) {
            [ok sendActionsForControlEvents:UIControlEventTouchUpInside];
            say("...pressed", FMT(@"%@ | field reads %@, visible %d, still in a window's view %d",
                                  heard(from), field.text, [a isVisible], a.superview != nil));
        }
        [g_shown removeAllObjects];
    }
    ios32::g_sdk = 4.3;
    Ios32AlertView* plain = alert(@"Message");
    [plain show];
    say("alert with nothing of the guest's", upAs(plain));
    // A spinner put in on the line after -show takes the alert's place.
    UIActivityIndicatorView* spinner = [[[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium] autorelease];
    NSUInteger from = g_said.count;
    [plain addSubview:spinner];
    say("...a spinner put in once it is up", FMT(@"%@, told %@", upAs(plain), heard(from)));
    from = g_said.count;
    [plain dismissWithClickedButtonIndex:0 animated:NO];
    say("...and the guest takes it down", heard(from));
    [g_shown removeAllObjects];
    Ios32AlertView* room = alert(@"\n\n\n");
    [room show];
    say("alert whose message leaves room", upAs(room));
    [room dismissWithClickedButtonIndex:0 animated:NO];
    [g_shown removeAllObjects];
    Ios32AlertView* none = [[[Ios32AlertView alloc] ios32InitWithTitle:@"Wait"
                                                               message:nil
                                                              delegate:guest
                                                     cancelButtonTitle:nil
                                                     otherButtonTitles:@[]] autorelease];
    [none show];
    say("alert of before iOS 7 with no button", upAs(none));
    [none dismissWithClickedButtonIndex:0 animated:NO];
    [g_shown removeAllObjects];
    Ios32ActionSheet* sheet = [[[Ios32ActionSheet alloc] ios32InitWithTitle:@"\n\n\n\n\n\n\n\n\n\n\n\n"
                                                                   delegate:guest
                                                          cancelButtonTitle:@"Done"
                                                     destructiveButtonTitle:nil
                                                          otherButtonTitles:@[]] autorelease];
    UIPickerView* picker = [[[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)] autorelease];
    [sheet addSubview:picker];
    [sheet showInView:nil];
    from = g_said.count;
    UIButton* done = [[sheet valueForKey:@"_buttons"] objectAtIndex:0];
    say("sheet with a picker",
        FMT(@"%@, as wide as the screen %d, at its bottom %d, the button below the picker %d", upAs(sheet),
            sheet.frame.size.width == 320, CGRectGetMaxY(sheet.frame) == 480,
            done.frame.origin.y >= CGRectGetMaxY(picker.frame)));
    [done sendActionsForControlEvents:UIControlEventTouchUpInside];
    say("...its button pressed", heard(from));
}

int main(int argc, char** argv) {
    @autoreleasepool {
        g_shown = [[NSMutableArray alloc] init];
        g_said = [[NSMutableArray alloc] init];
        g_presenter = [[Ios32TestPresenter alloc] init];
        Method make = class_getClassMethod(UIAlertAction.class,
                                           @selector(actionWithTitle:style:handler:));
        g_make_action = (decltype(g_make_action))method_setImplementation(make, (IMP)makeAction);
        method_setImplementation(
            class_getInstanceMethod(UIControl.class, @selector(sendAction:to:forEvent:)),
            (IMP)sendAction);
        SEL dismiss = @selector(dismissViewControllerAnimated:completion:);
        if (!class_addMethod(UIAlertController.class, dismiss, (IMP)dismissNow, "v@:B@?")) {
            method_setImplementation(class_getInstanceMethod(UIAlertController.class, dismiss),
                                     (IMP)dismissNow);
        }
        SEL dealloc = sel_registerName("dealloc");
        g_alert_dealloc = (decltype(g_alert_dealloc))method_setImplementation(
            class_getInstanceMethod(Ios32AlertView.class, dealloc), (IMP)alertDealloc);
        g_sheet_dealloc = (decltype(g_sheet_dealloc))method_setImplementation(
            class_getInstanceMethod(Ios32ActionSheet.class, dealloc), (IMP)sheetDealloc);

        if (argc > 1 && strcmp(argv[1], "era") == 0) {
            ofTheEra();
            return 0;
        }
        // Only the delegates, for the run under the switch that keeps them.
        if (argc > 1 && strcmp(argv[1], "split") == 0) {
            splitViews();
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "delegates") == 0) {
            delegates();
            return 0;
        }

        // An alert's subviews, as made and as buttons are added.
        Ios32AlertView* a = [[Ios32AlertView alloc] ios32InitWithTitle:@"Title"
                                                               message:@"Message"
                                                              delegate:nil
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[ @"One", @"Two" ]];
        say("alert subviews", views(a));
        const NSInteger three = [a addButtonWithTitle:@"Three"];
        [a addSubview:[[[UITextField alloc] initWithFrame:CGRectZero] autorelease]];
        [a addButtonWithTitle:@"Four"];
        say("alert subviews after adding", views(a));
        say("alert indices", FMT(@"three %ld, buttons %ld, cancel %ld, first other %ld",
                                 (long)three, (long)a.numberOfButtons, (long)a.cancelButtonIndex,
                                 (long)[a firstOtherButtonIndex]));
        NSArray* sub = a.subviews;
        say("alert labels and buttons are its subviews",
            FMT(@"%d %d %d", a.titleLabel == sub[0], a.bodyTextLabel == sub[1],
                [a.buttons isEqualToArray:@[ sub[2], sub[3], sub[4], sub[5], sub[7] ]]));
        say("alert button class", FMT(@"%@ %d", NSStringFromClass([sub[2] class]),
                                      [sub[2] isKindOfClass:UIButton.class]));
        ((UILabel*)sub[0]).text = @"Retitled";
        [(UIButton*)sub[3] setTitle:@"Uno" forState:UIControlStateNormal];
        a.message = @"Rewritten";
        say("alert reads its views",
            FMT(@"%@ %@ %@", a.title, [a buttonTitleAtIndex:1], ((UILabel*)sub[1]).text));
        Ios32AlertView* b = [[Ios32AlertView alloc] init];
        b.title = @"T";
        b.message = @"M";
        [b addButtonWithTitle:@"OK"];
        say("alert made by -init", views(b));
        __block NSString* worker = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [NSThread detachNewThreadWithBlock:^{
            Ios32AlertView* w = [[Ios32AlertView alloc] ios32InitWithTitle:@"W"
                                                                   message:nil
                                                                  delegate:nil
                                                         cancelButtonTitle:@"OK"
                                                         otherButtonTitles:@[]];
            worker = [FMT(@"%s %@", [NSThread isMainThread] ? "main" : "worker", views(w)) retain];
            [w release];
            dispatch_semaphore_signal(done);
        }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        say("alert made on another thread", worker);

        // A sheet's.
        Ios32ActionSheet* s =
            [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Sheet"
                                                delegate:nil
                                       cancelButtonTitle:@"Cancel"
                                  destructiveButtonTitle:@"Delete"
                                       otherButtonTitles:@[ @"Camera", @"Library" ]];
        say("sheet subviews", views(s));
        const NSInteger more = [s addButtonWithTitle:@"More"];
        say("sheet subviews after adding", views(s));
        say("sheet indices",
            FMT(@"more %ld, buttons %ld, destructive %ld, first other %ld, cancel %ld",
                (long)more, (long)s.numberOfButtons, (long)s.destructiveButtonIndex,
                (long)s.firstOtherButtonIndex, (long)s.cancelButtonIndex));

        // Shown: the delegate first, and the controller made from what it left.
        Ios32TestGuest* g = [[Ios32TestGuest alloc] init];
        g->change = 1;
        Ios32AlertView* c =
            [[Ios32AlertView alloc] ios32InitWithTitle:@"Title"
                                               message:@"Message"
                                              delegate:g
                                     cancelButtonTitle:@"Cancel"
                                     otherButtonTitles:@[ @"One", @"Two", @"Three" ]];
        NSUInteger from = g_said.count;
        [c show];
        UIAlertController* ac = g_shown.lastObject;
        say("alert shown", heard(from));
        say("alert built", FMT(@"%@ | %@", ac.title, ac.message));
        say("alert actions", actions(ac));
        say("alert subviews when shown", views(c));
        c.message = @"Later";
        say("alert message set while shown", ac.message);
        from = g_said.count;
        press(ac, @"Three");
        say("alert pressed", heard(from));
        say("alert visible after the press", c.isVisible ? @"yes" : @"no");

        // Dismissed by the guest: nothing was pressed, so no target hears.
        g->change = 3;
        Ios32AlertView* d = [[Ios32AlertView alloc] ios32InitWithTitle:@"D"
                                                               message:nil
                                                              delegate:g
                                                     cancelButtonTitle:@"Cancel"
                                                     otherButtonTitles:@[]];
        [d show];
        from = g_said.count;
        [d dismissWithClickedButtonIndex:0 animated:NO];
        say("alert dismissed by the guest", heard(from));

        // Every button hidden.
        g->change = 2;
        Ios32AlertView* h = [[Ios32AlertView alloc] ios32InitWithTitle:@"H"
                                                               message:nil
                                                              delegate:g
                                                     cancelButtonTitle:@"No"
                                                     otherButtonTitles:@[ @"Yes" ]];
        [h show];
        say("alert with every button hidden", actions(g_shown.lastObject));

        // No button at all.
        g->change = 0;
        Ios32AlertView* n = [[Ios32AlertView alloc] ios32InitWithTitle:@"Wait"
                                                               message:nil
                                                              delegate:g
                                                     cancelButtonTitle:nil
                                                     otherButtonTitles:@[]];
        from = g_said.count;
        [n show];
        say("alert with no button", FMT(@"%@ | %@ | %ld", heard(from),
                                        actions(g_shown.lastObject), (long)n.numberOfButtons));

        // A sheet's message, the sheet shown, and a press.
        g->change = 4;
        Ios32ActionSheet* m = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Pick"
                                                                  delegate:g
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"A", @"B" ]];
        say("sheet answers its message",
            FMT(@"%d %d %@", [m respondsToSelector:@selector(setMessage:)],
                [m respondsToSelector:@selector(message)], m.message));
        ((void (*)(id, SEL, id))objc_msgSend)(m, @selector(setMessage:), @"Working");
        say("sheet subviews with a message", views(m));
        say("sheet message", m.message);
        from = g_said.count;
        [m showInView:nil];
        ac = g_shown.lastObject;
        say("sheet shown", heard(from));
        say("sheet built", FMT(@"%@ | %@ | %@", ac.title, ac.message, actions(ac)));
        m.message = @"Done";
        say("sheet message set while shown", ac.message);
        from = g_said.count;
        press(ac, @"A");
        say("sheet pressed", heard(from));

        // And one with no message.
        g->change = 0;
        Ios32ActionSheet* q = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Q"
                                                                  delegate:g
                                                         cancelButtonTitle:@"Cancel"
                                                    destructiveButtonTitle:nil
                                                         otherButtonTitles:@[ @"X" ]];
        [q showInView:nil];
        say("sheet without a message",
            FMT(@"%@ | %@", views(q), ((UIAlertController*)g_shown.lastObject).message));
        from = g_said.count;
        [q dismissWithClickedButtonIndex:1 animated:NO];
        say("sheet dismissed by the guest", heard(from));

        // Dismissed by the guest with an animation: told it will go before
        // the controller starts to and that it went once it has, and a press
        // of the controller going down, or a second dismissal, meanwhile is
        // nothing. The alert, and then the sheet, which a popover's closing
        // meanwhile does not reach either.
        {
            Ios32AlertView* anim = [[Ios32AlertView alloc] ios32InitWithTitle:@"Anim"
                                                                      message:nil
                                                                     delegate:g
                                                            cancelButtonTitle:@"Cancel"
                                                            otherButtonTitles:@[ @"OK" ]];
            [anim show];
            UIAlertController* going = g_shown.lastObject;
            from = g_said.count;
            g_later = [NSMutableArray array];
            [anim dismissWithClickedButtonIndex:1 animated:YES];
            NSString* before = FMT(@"%@ (visible %s)", heard(from), anim.isVisible ? "yes" : "no");
            NSUInteger mid = g_said.count;
            press(going, @"Cancel");
            [anim dismissWithClickedButtonIndex:0 animated:YES];
            [anim dismiss];
            NSString* meanwhile = heard(mid);
            NSArray* later = g_later;
            g_later = nil;
            from = g_said.count;
            for (void (^completion)(void) in later) completion();
            say("alert dismissed by the guest, animated",
                FMT(@"%@ | [%@] | %@ (visible %s)", before, meanwhile, heard(from),
                    anim.isVisible ? "yes" : "no"));
            [anim release];

            Ios32ActionSheet* sanim = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"SA"
                                                                          delegate:g
                                                                 cancelButtonTitle:@"Cancel"
                                                            destructiveButtonTitle:nil
                                                                 otherButtonTitles:@[ @"A" ]];
            [sanim showInView:nil];
            going = g_shown.lastObject;
            from = g_said.count;
            g_later = [NSMutableArray array];
            [sanim dismissWithClickedButtonIndex:0 animated:YES];
            before = heard(from);
            mid = g_said.count;
            press(going, @"Cancel");
            [sanim popoverPresentationControllerDidDismissPopover:nil];
            [sanim dismissWithClickedButtonIndex:1 animated:YES];
            meanwhile = heard(mid);
            later = g_later;
            g_later = nil;
            from = g_said.count;
            for (void (^completion)(void) in later) completion();
            say("sheet dismissed by the guest, animated",
                FMT(@"%@ | [%@] | %@", before, meanwhile, heard(from)));
            [sanim release];
        }

        // Ended before its presentation is over -- by the guest's dismissal,
        // by a press, by the alert's quiet -dismiss -- and then the
        // presentation's end: the delegate hears that it was up, once, and
        // before anything of its end.
        for (int how = 0; how < 4; ++how) {
            g->change = 0;
            from = g_said.count;
            g_present_later = [NSMutableArray array];
            id d = nil;
            if (how < 3) {
                d = [[Ios32AlertView alloc] ios32InitWithTitle:@"Early"
                                                       message:nil
                                                      delegate:g
                                             cancelButtonTitle:@"OK"
                                             otherButtonTitles:@[]];
                [d show];
            } else {
                d = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Early"
                                                        delegate:g
                                               cancelButtonTitle:@"Cancel"
                                          destructiveButtonTitle:nil
                                               otherButtonTitles:@[ @"A" ]];
                [d showInView:nil];
            }
            if (how == 0 || how == 3) {
                [d dismissWithClickedButtonIndex:0 animated:NO];
            } else if (how == 1) {
                press(g_shown.lastObject, @"OK");
            } else {
                [d dismiss];
            }
            NSArray* late = g_present_later;
            g_present_later = nil;
            NSString* before = heard(from);
            from = g_said.count;
            for (void (^completion)(void) in late) completion();
            static const char* const kSaid[] = {
                "alert dismissed by the guest before it was up", "alert pressed before it was up",
                "alert dismissed quietly before it was up",
                "sheet dismissed by the guest before it was up"};
            say(kSaid[how], FMT(@"%@ | [%@]", before, heard(from)));
            [d release];
        }

        // What UIKit says of an end waits for the main loop: nothing is told
        // where UIKit says it, and everything once the loop turns -- once,
        // though the app sends a dismissal of its own in between.
        for (int how = 0; how < 6; ++how) {
            g->change = 0;
            static const char* const kSaid[] = {
                "told from the loop, an alert pressed", "told from the loop, one dismissed meanwhile",
                "told from the loop, an alert dismissed", "told from the loop, a sheet pressed",
                "told from the loop, a sheet closed as a popover", "told from the loop, a popover closed"};
            id d = nil;
            Ios32TestOwned* owned = nil;
            if (how < 3) {
                d = [[Ios32AlertView alloc] ios32InitWithTitle:@"Loop"
                                                       message:nil
                                                      delegate:g
                                             cancelButtonTitle:@"OK"
                                             otherButtonTitles:@[]];
                [d show];
            } else if (how < 5) {
                d = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Loop"
                                                        delegate:g
                                               cancelButtonTitle:@"Cancel"
                                          destructiveButtonTitle:nil
                                               otherButtonTitles:@[ @"A" ]];
                [d showInView:nil];
            } else {
                owned = [[Ios32TestOwned alloc] init];
                d = [[Ios32PopoverController alloc]
                    initWithContentViewController:[[[UIViewController alloc] init] autorelease]];
                [d setDelegate:(id)owned];
            }
            from = g_said.count;
            g_loop = [NSMutableArray array];
            if (how < 2) press(g_shown.lastObject, @"OK");
            if (how == 1 || how == 2) [d dismissWithClickedButtonIndex:0 animated:NO];
            if (how == 3) press(g_shown.lastObject, @"A");
            if (how == 4) [d popoverPresentationControllerDidDismissPopover:nil];
            if (how == 5) [d presentationControllerDidDismiss:nil];
            NSArray* given = g_loop;
            g_loop = nil;
            NSString* before = heard(from);
            from = g_said.count;
            for (void (^work)(void) in given) work();
            say(kSaid[how], FMT(@"[%@] | %@", before, heard(from)));
            [d release];
            [owned release];
        }

        // UIKit's refusal on a phone, as the guest is told it is on one, with
        // UIKit's words; and the popover, on an iPad.
        {
            ios32::g_guest_pad = false;
            NSString* phone = @"made";
            @try {
                [[Ios32PopoverController alloc]
                    initWithContentViewController:[[[UIViewController alloc] init] autorelease]];
            } @catch (NSException* e) {
                phone = FMT(@"raised %@: %@", e.name, e.reason);
            }
            ios32::g_guest_pad = true;
            Ios32PopoverController* pad = [[Ios32PopoverController alloc]
                initWithContentViewController:[[[UIViewController alloc] init] autorelease]];
            say("popover made on a phone, then on an iPad",
                FMT(@"%@ | %@", phone, pad.contentViewController ? @"made" : @"not made"));
            [pad release];
        }

        // Closed as a popover is, by a tap outside it: the cancel button's
        // press -- its index, or -1 for a sheet with none -- and not the
        // system's cancel, which this delegate answers too.
        for (int cancel = 1; cancel >= 0; --cancel) {
            Ios32ActionSheet* pop = [[Ios32ActionSheet alloc]
                    ios32InitWithTitle:@"Pop"
                              delegate:g
                     cancelButtonTitle:cancel ? @"Cancel" : nil
                destructiveButtonTitle:nil
                     otherButtonTitles:@[ @"A", @"B" ]];
            [pop showInView:nil];
            from = g_said.count;
            [pop popoverPresentationControllerDidDismissPopover:nil];
            say(cancel ? "sheet closed as a popover, with a cancel button"
                       : "sheet closed as a popover, with none",
                heard(from));
            [pop release];
        }

        // Game Center's screen and the media picker taken down by the guest
        // itself -- while the notice is up, and before it went up -- rather
        // than by the notice's button: the delegate is told nothing, then or
        // when the orphaned notice's button is pressed afterwards.
        for (int picker = 0; picker < 2; ++picker) {
            for (int up = 1; up >= 0; --up) {
                Ios32TestOwned* o = [[Ios32TestOwned alloc] init];
                id gc = picker ? [[Ios32MediaPickerController alloc] init]
                               : [[Ios32GameCenterViewController alloc] initWithNibName:nil
                                                                                 bundle:nil];
                if (picker) {
                    [gc setDelegate:o];
                } else {
                    [gc setLeaderboardDelegate:o];
                }
                from = g_said.count;
                UIAlertController* notice = nil;
                if (up) {
                    [gc ios32PutUpNotice];
                    notice = g_shown.lastObject;
                }
                [gc viewDidDisappear:NO];
                if (notice) press(notice, @"OK");
                say(FMT(@"%s dismissed by the guest %s", picker ? "media picker" : "game center",
                        up ? "while its notice is up" : "before its notice went up").UTF8String,
                    FMT(@"[%@]", heard(from)));
                [gc release];
                [o release];
            }
        }
        // One whose view the launcher moves within its window, to make the
        // controller the window's root, is told it disappeared with the view
        // back in the window: the notice stays, and its button is heard.
        for (int picker = 0; picker < 2; ++picker) {
            Ios32TestOwned* o = [[Ios32TestOwned alloc] init];
            id gc = picker ? [[Ios32MediaPickerController alloc] init]
                           : [[Ios32GameCenterViewController alloc] initWithNibName:nil bundle:nil];
            if (picker) {
                [gc setDelegate:o];
            } else {
                [gc setLeaderboardDelegate:o];
            }
            ((UIViewController*)gc).view = [[[Ios32TestHung alloc] init] autorelease];
            [gc ios32PutUpNotice];
            UIAlertController* notice = g_shown.lastObject;
            from = g_said.count;
            g_hung = YES;
            [gc viewDidDisappear:NO];
            g_hung = NO;
            press(notice, @"OK");
            say(picker ? "media picker moved in its window" : "game center moved in its window",
                FMT(@"[%@]", heard(from)));
            [gc release];
            [o release];
        }

        // Let go of once: shown, pressed with no delegate, its controller
        // gone, and only then the guest's own reference.
        int freed = g_freed;
        Ios32AlertView* held = nil;
        @autoreleasepool {
            held = [[Ios32AlertView alloc] ios32InitWithTitle:@"R"
                                                      message:nil
                                                     delegate:nil
                                            cancelButtonTitle:@"Cancel"
                                            otherButtonTitles:@[ @"OK" ]];
            [held show];
            UIAlertController* shown = g_shown.lastObject;
            press(shown, @"OK");
            [g_shown removeObjectIdenticalTo:shown];
        }
        const int while_held = g_freed - freed;
        if (!while_held) [held release];
        say("alert let go", FMT(@"%d while the guest holds it, %d after it lets go", while_held,
                                g_freed - freed));

        // -show from inside -willPresentAlertView: is the same alert.
        freed = g_freed;
        @autoreleasepool {
            g->change = 6;
            const NSUInteger shown_before = g_shown.count;
            Ios32AlertView* again = [[Ios32AlertView alloc] ios32InitWithTitle:@"Again"
                                                                       message:nil
                                                                      delegate:g
                                                             cancelButtonTitle:@"Cancel"
                                                             otherButtonTitles:@[]];
            [again show];
            [again release];
            const NSUInteger presented = g_shown.count - shown_before;
            g->change = 0;
            from = g_said.count;
            UIAlertController* shown = g_shown.lastObject;
            press(shown, @"Cancel");
            [g_shown removeObjectIdenticalTo:shown];
            say("alert shown again from willPresent", FMT(@"%lu presented | %@",
                                                          (unsigned long)presented, heard(from)));
        }
        say("...and let go", FMT(@"%d", g_freed - freed));
        freed = g_freed;
        @autoreleasepool {
            g->change = 6;
            const NSUInteger shown_before = g_shown.count;
            Ios32ActionSheet* again = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Again"
                                                                          delegate:g
                                                                 cancelButtonTitle:@"Cancel"
                                                            destructiveButtonTitle:nil
                                                                 otherButtonTitles:@[]];
            [again showInView:nil];
            [again release];
            const NSUInteger presented = g_shown.count - shown_before;
            g->change = 0;
            UIAlertController* shown = g_shown.lastObject;
            press(shown, @"Cancel");
            [g_shown removeObjectIdenticalTo:shown];
            say("sheet shown again from willPresent", FMT(@"%lu presented", (unsigned long)presented));
        }
        say("...and let go too", FMT(@"%d", g_freed - freed));

        // Nothing to present from: the sheet answers at once, and goes.
        freed = g_freed;
        @autoreleasepool {
            Ios32TestPresenter* presenter = g_presenter;
            g_presenter = nil;
            Ios32ActionSheet* empty = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"E"
                                                                          delegate:g
                                                                 cancelButtonTitle:nil
                                                            destructiveButtonTitle:nil
                                                                 otherButtonTitles:@[]];
            from = g_said.count;
            [empty showInView:nil];
            [empty release];
            NSString* empty_heard = heard(from);
            Ios32ActionSheet* some = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"S"
                                                                         delegate:g
                                                                cancelButtonTitle:@"Cancel"
                                                           destructiveButtonTitle:nil
                                                                otherButtonTitles:@[ @"A" ]];
            from = g_said.count;
            [some showInView:nil];
            [some release];
            say("sheet with nothing to present from",
                FMT(@"%@ | %@", empty_heard, heard(from)));
            g_presenter = presenter;
        }
        say("...each let go", FMT(@"%d", g_freed - freed));

        // A button enabled again while the alert is up, on the main thread
        // and on another; a label written straight to.
        g->change = 5;
        Ios32AlertView* live = [[Ios32AlertView alloc] ios32InitWithTitle:@"Live"
                                                                  message:@"0%"
                                                                 delegate:g
                                                        cancelButtonTitle:@"Cancel"
                                                        otherButtonTitles:@[ @"One" ]];
        [live show];
        g->change = 0;
        ac = g_shown.lastObject;
        NSArray* lsub = live.subviews;
        NSMutableArray* seen = [NSMutableArray array];
        [seen addObject:actionTitled(ac, @"One").enabled ? @"on" : @"off"];
        ((UIButton*)lsub[3]).enabled = YES;
        [seen addObject:actionTitled(ac, @"One").enabled ? @"on" : @"off"];
        onAnotherThread(^{ ((UIButton*)lsub[3]).enabled = NO; });
        [seen addObject:actionTitled(ac, @"One").enabled ? @"on" : @"off"];
        say("alert button enabled while shown", [seen componentsJoinedByString:@" "]);
        ((UILabel*)lsub[1]).text = @"45%";
        ((UILabel*)lsub[0]).text = @"Loading";
        NSString* direct = FMT(@"%@ | %@", ac.title, ac.message);
        onAnotherThread(^{ ((UILabel*)lsub[1]).text = @"90%"; });
        say("alert labels written while shown", FMT(@"%@ | %@", direct, ac.message));
        press(ac, @"Cancel");
        ((UILabel*)lsub[1]).text = @"after";
        say("alert labels written after the press", ac.message);
        [live release];
        g->change = 4;
        Ios32ActionSheet* lsheet = [[Ios32ActionSheet alloc] ios32InitWithTitle:@"Pick"
                                                                       delegate:g
                                                              cancelButtonTitle:@"Cancel"
                                                         destructiveButtonTitle:nil
                                                              otherButtonTitles:@[ @"A" ]];
        [lsheet showInView:nil];
        g->change = 0;
        ac = g_shown.lastObject;
        lsheet.message = @"Made while up";
        ((UILabel*)lsheet.subviews[1]).text = @"Written";
        say("sheet message label made and written while shown", ac.message);
        press(ac, @"Cancel");
        [lsheet release];

        // Made by none of its initialisers: by UIView's own, and out of an
        // archive.
        Ios32AlertView* bare = [Ios32AlertView alloc];
        bare = ((id (*)(id, SEL, CGRect))class_getMethodImplementation(
            UIView.class, @selector(initWithFrame:)))(bare, @selector(initWithFrame:), CGRectZero);
        bare.title = @"Z";
        bare.message = @"ZM";
        [bare addButtonWithTitle:@"Go"];
        say("alert made by none of its initialisers",
            FMT(@"%@ | %d %@", views(bare), bare.titleLabel != nil, bare.title));
        NSKeyedArchiver* archive = [[[NSKeyedArchiver alloc] initRequiringSecureCoding:NO]
            autorelease];
        [archive encodeObject:[[[UIView alloc] initWithFrame:CGRectZero] autorelease]
                       forKey:@"root"];
        [archive finishEncoding];
        NSKeyedUnarchiver* unarchive =
            [[[NSKeyedUnarchiver alloc] initForReadingFromData:archive.encodedData error:nil]
                autorelease];
        unarchive.requiresSecureCoding = NO;
        [unarchive setClass:Ios32ActionSheet.class forClassName:@"UIView"];
        Ios32ActionSheet* coded = [unarchive decodeObjectForKey:@"root"];
        NSString* decoded = views(coded);
        coded.title = @"Coded";
        [coded addButtonWithTitle:@"Go"];
        say("sheet out of an archive",
            FMT(@"%@ %@ | %@ | %@ | %ld", NSStringFromClass([coded class]), decoded, views(coded),
                coded.title, (long)coded.cancelButtonIndex));

        // A button put at an index it already has is the one already there;
        // and a whole initialiser sent again is refused by UIKit before it
        // makes anything.
        Ios32AlertView* twice = [[Ios32AlertView alloc] ios32InitWithTitle:@"T"
                                                                   message:nil
                                                                  delegate:nil
                                                         cancelButtonTitle:@"Cancel"
                                                         otherButtonTitles:@[ @"One" ]];
        Ios32PutEraButton(twice, [twice valueForKey:@"_titles"], [twice valueForKey:@"_buttons"],
                          1, @"Again");
        NSString* refused = @"not refused";
        @try {
            [twice ios32InitWithTitle:@"T"
                              message:nil
                             delegate:nil
                    cancelButtonTitle:@"Cancel"
                    otherButtonTitles:@[ @"One" ]];
        } @catch (NSException* e) {
            refused = @"refused";
        }
        say("alert made twice",
            FMT(@"%@ | %ld | %@", views(twice), (long)twice.numberOfButtons, refused));

        delegates();
    }
    return 0;
}
"""


def _alert_standins_source() -> str:
    """The two stand-ins and what they share, cut out of the bridge.

    In the order the driver needs them: the alert's interface, which comes
    before the dialogue window in the file, from the line that declares the
    label watcher it names; then the delegate's words, the rule for holding
    the delegate and the era's views, which come before the alert's
    implementation; then the two classes; then the popover, Game Center's
    screen and the media picker on top of it, which hold their delegate by
    the same rule, with where a bar button item is, which the popover asks.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")

    def block(head: str) -> str:
        at = src.index(head)
        return src[at:src.index("\n@end\n", at) + len("\n@end\n")]
    shared = src.index("static SEL Ios32ModalDelegateForm(")
    popover = src.index("static char kIos32PopoverContent;")
    split = src.index("static bool Ios32SplitViewsAreTheEras(void)")
    game_center = src.index("@interface Ios32GameCenterNotice : NSObject {")
    item = src.index("static CGRect Ios32BarItemFrameIn(UIBarButtonItem* item, UIView* there) {")
    era = src.index("static bool Ios32ShowsDialoguesOfTheEra(void) {")
    return "\n".join((block("@class Ios32LabelWatcher;"),
                      src[shared:src.index("@implementation Ios32AlertView\n", shared)],
                      src[era:src.index("#endif", era)],
                      block("@implementation Ios32AlertView\n"),
                      block("@interface Ios32ActionSheet : UIView"),
                      block("@implementation Ios32ActionSheet\n"),
                      src[item:src.index("\n}\n", item) + 3],
                      src[popover:src.index("\n@end\n", src.index(
                          "@implementation Ios32PopoverController\n", popover)) + len("\n@end\n")],
                      src[split:src.index("\n}\n", src.index("static id Ios32SplitViewOf(", split)) + 3],
                      src[game_center:src.index("\n@end\n", src.index(
                          "@implementation Ios32MediaPickerController\n", game_center))
                          + len("\n@end\n")]))


@functools.lru_cache(maxsize=None)
def _alert_standins_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """What the alert and action sheet stand-ins do, run: (what went wrong, answers).

    They are UIKit's and are built only into the app, which a check does not
    launch. But UIKit is on this Mac too, as Mac Catalyst's, so the two
    classes are cut out of the bridge as they stand and built with it, under a
    driver that plays the guest: it makes alerts and sheets, reads their
    subviews, shows them through a dialogue window that only writes down what
    it was asked to present, changes them from the delegate as a guest of the
    era did, and presses their actions. The answers are its "key: value"
    lines. Built and run once for the checks that read them.
    """
    try:
        standins = _alert_standins_source()
    except ValueError:
        return "the stand-ins are not where the cut looks for them", ()
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "alerts.mm"
        sizes = read_source("core/src/bridge/objc_bridge/call_guest.mm")
        scale = sizes.index("double popoverContentScale(")
        program.write_text(_ALERT_STANDINS_DRIVER.replace("//@@STANDINS@@", standins).replace(
            "//@@POPOVERSCALE@@", sizes[scale:sizes.index("\n}\n", scale) + 3]))
        exe = Path(tmp) / "alerts"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, "-framework", "UIKit",
                 "-framework", "Foundation", "-framework", "CoreGraphics", "-I", str(ROOT / "core/include"),
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the stand-ins took more than ten minutes to build", ()
        if built.returncode != 0:
            return "the stand-ins do not build: " + built.stderr.strip()[-3000:], ()
        env = {k: v for k, v in os.environ.items() if k != "IOS32_DIALOGUE_KEEPS_DELEGATE"}
        try:
            ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120,
                                 env=env)
        except subprocess.TimeoutExpired:
            return "the stand-ins did not finish in two minutes", ()
        answers = tuple(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
        if ran.returncode != 0:
            return f"the stand-ins exited {ran.returncode}: {ran.stderr.strip()[-3000:]}", answers
        # The delegates once more, under the switch that has the stand-ins keep
        # them as they used to: its answers are "kept ..." and how that run
        # ended is "kept run", so that a run that fails there fails only the
        # checks that read it.
        try:
            kept = subprocess.run([str(exe), "delegates"], capture_output=True, text=True,
                                  timeout=120, env={**env, "IOS32_DIALOGUE_KEEPS_DELEGATE": "1"})
        except subprocess.TimeoutExpired:
            return "", answers + (("kept run", "did not finish in two minutes"),)
        answers += tuple(("kept " + k, v)
                         for k, v in re.findall(r"^([^:\n]+): (.*)$", kept.stdout, re.M))
        answers += (("kept run", "ok" if kept.returncode == 0 else
                     f"exited {kept.returncode}: {kept.stderr.strip()[-3000:]}"),)
        # An iPad's split view.
        try:
            split = subprocess.run([str(exe), "split"], capture_output=True, text=True, timeout=120, env=env)
        except subprocess.TimeoutExpired:
            return "", answers + (("split run", "did not finish in two minutes"),)
        answers += tuple(re.findall(r"^([^:\n]+): (.*)$", split.stdout, re.M))
        answers += (("split run", "ok" if split.returncode == 0 else
                     f"exited {split.returncode}: {split.stderr.strip()[-3000:]}"),)
        # And for a guest of before iOS 7 whose dialogue has a view of its own.
        try:
            era = subprocess.run([str(exe), "era"], capture_output=True, text=True, timeout=120, env=env)
        except subprocess.TimeoutExpired:
            return "", answers + (("era run", "did not finish in two minutes"),)
        answers += tuple(re.findall(r"^([^:\n]+): (.*)$", era.stdout, re.M))
        answers += (("era run", "ok" if era.returncode == 0 else
                     f"exited {era.returncode}: {era.stderr.strip()[-3000:]}"),)
        return "", answers


@tier("mac")
def check_a_dialogue_with_the_guests_own_views_is_shown_itself() -> None:
    """An alert or a sheet with a view of its guest's in it is what goes up.

    Guests put a text field into a UIAlertView with -addSubview:, over the
    empty lines of its message, a spinner on the line after -show, a picker
    into a UIActionSheet: they were views. The stand-ins presented a
    UIAlertController with the texts and buttons of the dialogue and nothing
    else, so a name could not be typed, nor a date picked. From iOS 7 on UIKit
    showed no such view, and a guest linked against that SDK, like a dialogue
    with nothing of the guest's in it, still has the UIAlertController. Run,
    not read: see _alert_standins_answers.
    """
    print("\na dialogue with the guest's own views is shown itself")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", (error, said.get("era run")), ("", "ok"))
    check("an alert with a field goes up itself, the field where the guest put it and the buttons below",
          said.get("alert with a field, linked against 4.3"),
          "itself, field {12,45,260,25} in it 1, buttons below it 1, side by side 1")
    check("...its button tells the delegate as a UIAlertController's does, and the field keeps its text",
          said.get("...pressed"),
          "clicked 1, willDismiss 1, didDismiss 1 | field reads typed, visible 0, still in a window's view 0")
    check("...one linked against iOS 7 has the UIAlertController of before",
          said.get("alert with a field, linked against 7.0"),
          "a UIAlertController, field {12,45,260,25} in it 1, buttons below it 0, side by side 0")
    check("so has one with nothing of the guest's in it, until a view is put in while it is up",
          (said.get("alert with nothing of the guest's"), said.get("...a spinner put in once it is up"),
           said.get("...and the guest takes it down")),
          ("a UIAlertController", "itself, told presented", "willDismiss 0, didDismiss 0"))
    check("room left in the message, or no button to press: itself",
          (said.get("alert whose message leaves room"), said.get("alert of before iOS 7 with no button")),
          ("itself", "itself"))
    check("a sheet with a picker is at the bottom of the screen, its button below the picker",
          said.get("sheet with a picker"),
          "itself, as wide as the screen 1, at its bottom 1, the button below the picker 1")
    check("...and its button is the sheet's click",
          said.get("...its button pressed"), "clicked 0, willDismiss 0, didDismiss 0")


@tier("mac")
def check_an_alert_and_a_sheet_have_the_eras_subviews() -> None:
    """The alert and sheet stand-ins hold the views the era's did, in its order.

    A UIAlertView of iOS 2 to 6 had its title label, its message label and a
    view for each button as its subviews, and a UIActionSheet its title label
    and its buttons; -addButtonWithTitle: appended one. Guests read them: a
    delegate's -willPresentActionSheet: reads [[sheet subviews]
    objectAtIndex:4], another walks the array for what it means to restyle,
    subclasses read their own. The stand-ins had none, and the first raised
    on the empty array. Run, not read: see _alert_standins_answers.
    """
    print("\nan alert and a sheet have the era's subviews")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("an alert: its title label, its message label, a button for each title",
          said.get("alert subviews"),
          "UILabel(Title) UILabel(Message) UIButton(Cancel) UIButton(One) UIButton(Two)")
    check("...-addButtonWithTitle: appends one, after a view the guest put in",
          said.get("alert subviews after adding"),
          "UILabel(Title) UILabel(Message) UIButton(Cancel) UIButton(One) UIButton(Two) "
          "UIButton(Three) UITextField UIButton(Four)")
    check("...numbered as they were", said.get("alert indices"),
          "three 3, buttons 5, cancel 0, first other 1")
    check("...-titleLabel, -bodyTextLabel and -buttons are those views",
          said.get("alert labels and buttons are its subviews"), "1 1 1")
    check("...whose text is the alert's: a title, a button title and a message",
          said.get("alert reads its views"), "Retitled Uno Rewritten")
    check("an alert made by -init has them too", said.get("alert made by -init"),
          "UILabel(T) UILabel(M) UIButton(OK)")
    check("...and one made on a thread of its own",
          said.get("alert made on another thread"), "worker UILabel(W) UILabel((null)) UIButton(OK)")
    check("a sheet: its title label, then a button for each title in the sheet's order",
          said.get("sheet subviews"),
          "UILabel(Sheet) UIButton(Delete) UIButton(Camera) UIButton(Library) UIButton(Cancel)")
    check("...-addButtonWithTitle: appends one", said.get("sheet subviews after adding"),
          "UILabel(Sheet) UIButton(Delete) UIButton(Camera) UIButton(Library) UIButton(Cancel) "
          "UIButton(More)")
    check("...numbered as they were", said.get("sheet indices"),
          "more 4, buttons 5, destructive 0, first other 1, cancel 3")
    check("each button a UIButton, of the stand-ins' own class",
          said.get("alert button class"), "Ios32AlertButton 1")
    check("an alert made by none of its initialisers has them as soon as it is asked",
          said.get("alert made by none of its initialisers"),
          "UILabel(Z) UILabel(ZM) UIButton(Go) | 1 Z")
    check("...and a sheet out of an archive, through -initWithCoder:",
          said.get("sheet out of an archive"),
          "Ios32ActionSheet UILabel((null)) | UILabel(Coded) UIButton(Go) | Coded | -1")
    check("a button put at an index it has is the one there, and an initialiser sent again is "
          "refused by UIKit before it makes anything",
          said.get("alert made twice"),
          "UILabel(T) UILabel((null)) UIButton(Cancel) UIButton(One) | 2 | refused")
    # Made on the main thread when the guest sends it from a thread of its
    # own: the ffi path carries every send to a view there, and the arm that
    # reads a button list out of the guest's frame sends the initialiser
    # itself, so it has to do the same. Read, since msgSend is not built for
    # a check that runs UIKit.
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("if (!super && !stret && (cs.flags & CachedSel::kVariadicButtons)) {"):]
    arm = arm[:arm.index("returnToGuest(interpreter, handleFor((void*)built));")]
    check("a button list sent from a thread of the guest's own is made on the main thread",
          ("if (![NSThread isMainThread] && !insideOwnDrawCallback() &&\n"
           "                mainThreadOnlyReceiver(receiver)) {" in arm,
           "runOnMainThread(^{" in arm, "made = make();" in arm,
           "if (from_main) @throw [from_main autorelease];" in arm,
           arm.count("make()")),
          (True, True, True, True, 2))


@tier("mac")
def check_the_delegate_is_told_before_the_alert_is_built() -> None:
    """-willPresentAlertView: comes before the controller, which is built from what it left.

    A delegate of the era changed the alert in -willPresentAlertView: -- a
    text, a button retitled, hidden or disabled, a view of its own put in --
    and the stand-ins built their UIAlertController first, so every such
    change came too late. Now the delegate is told, and then the labels'
    text and each button's title, hidden and enabled state are read: a
    hidden button is not offered, unless every one is. Run, not read: see
    _alert_standins_answers.
    """
    print("\nthe delegate is told before the alert is built")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("an alert: the delegate is told, as one that is up, and only then is the controller "
          "presented",
          said.get("alert shown"),
          "willPresent (visible yes): UILabel(Title) UILabel(Message) UIButton(Cancel) "
          "UIButton(One) UIButton(Two) UIButton(Three), presented, didPresent")
    check("...the controller has the labels' text as the delegate left it",
          said.get("alert built"), "New title | New message")
    check("...a button for each it left showing, retitled and disabled as it left them",
          said.get("alert actions"), "Close:on:cancel Two:off:default Three:on:default")
    check("...and the view it put in stays in the alert's subviews",
          said.get("alert subviews when shown"),
          "UILabel(New title) UILabel(New message) UIButton(Close) UIButton(One) UIButton(Two) "
          "UIButton(Three) UIImageView")
    check("...a message set while the alert is up is shown there",
          said.get("alert message set while shown"), "Later")
    check("every button hidden: every one offered, so the alert can be closed",
          said.get("alert with every button hidden"), "No:on:cancel Yes:on:default")
    check("no button at all: the delegate sees none, and one OK is offered after it",
          said.get("alert with no button"),
          "willPresent (visible yes): UILabel(Wait) UILabel((null)), presented, didPresent | "
          "OK:on:default | 1")
    check("a sheet the same: told first, built from the title it left",
          (said.get("sheet shown"), said.get("sheet built")),
          ("willPresentActionSheet (visible yes): UILabel(Pick) UILabel(Working) UIButton(A) "
           "UIButton(B) UIButton(Cancel), presented, didPresentActionSheet",
           "New pick | Working | A:on:default B:on:default Cancel:on:cancel"))
    check("-show sent from inside -willPresentAlertView: is the same alert, presented once",
          (said.get("alert shown again from willPresent"), said.get("...and let go")),
          ("1 presented | clicked 0, willDismiss 0, didDismiss 0", "1"))
    check("...and -showInView: from inside -willPresentActionSheet: the same",
          (said.get("sheet shown again from willPresent"), said.get("...and let go too")),
          ("1 presented", "1"))
    impl = read_source("core/src/bridge/objc_bridge.mm")
    impl = impl[impl.index("@implementation Ios32AlertView\n"):]
    show = impl[impl.index("- (void)show {"):]
    show = show[:show.index("\n}\n")]
    check("...and an alert drawn as the guest's own is put up in place of the system's, once",
          show.index("_presenting = NO;") < show.index("if ([self ios32IsShownItself]) {")
          < show.index("[UIAlertController alertControllerWithTitle:"), True)


@tier("mac")
def check_a_pressed_button_sends_its_actions() -> None:
    """A press sends the era button's own targets their TouchUpInside actions.

    On a device the button the finger lifted from was the alert's view, and a
    guest that added a target to it heard of the press after the alert's own
    target -- which told the delegate of the click and began the dismissal --
    and before the dismissal had animated. A dismissal the guest asked for
    pressed nothing. Run, not read: see _alert_standins_answers.
    """
    print("\na pressed button sends its actions")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("an alert pressed: clicked, will dismiss, the button's target, did dismiss",
          said.get("alert pressed"), "clicked 3, willDismiss 3, target Three, didDismiss 3")
    check("...and it is down afterwards", said.get("alert visible after the press"), "no")
    check("a sheet the same", said.get("sheet pressed"),
          "clicked 0, willDismiss 0, target A, didDismiss 0")
    check("an alert the guest dismissed: the delegate is told it goes, no target hears, and "
          "nothing is clicked",
          said.get("alert dismissed by the guest"), "willDismiss 0, didDismiss 0")
    check("...a sheet the same", said.get("sheet dismissed by the guest"),
          "willDismiss 1, didDismiss 1")
    # Held while it is up and let go when it is done, once: a stand-in the
    # guest still holds is not freed by the press, and one it let go of is
    # freed when its controller goes.
    check("an alert pressed with no delegate is let go once, when the guest lets go",
          said.get("alert let go"), "0 while the guest holds it, 1 after it lets go")
    check("a sheet with nothing to present from answers its cancel index at once, an empty one "
          "its OK's 0, and each goes when the guest lets go",
          (said.get("sheet with nothing to present from"), said.get("...each let go")),
          ("clicked 0, willDismiss 0, didDismiss 0, freed | "
           "clicked 1, willDismiss 1, didDismiss 1, freed", "2"))



@tier("mac")
def check_a_dismissal_the_guest_asks_for_is_not_a_click() -> None:
    """A dialogue the guest takes down itself tells its delegate it goes, and of no click.

    UIAlertView and UIActionSheet sent -...clickedButtonAtIndex: only for a
    button a person pressed; -dismissWithClickedButtonIndex:animated: from
    the app told the delegate the dialogue will go and then that it went,
    with the app's index. Measured on an iPhone of iOS 9 with an app linked
    against the SDKs of 3.1, 4.3, 6.1 and 9.0: willDismiss:0, didDismiss:0,
    no clicked:0 (tools/devprobe, ownership.UIAlertView.delegate.*). The
    stand-ins sent the click as well, so a delegate acting on the button in
    its click acted on a button nobody pressed. An animated dismissal tells
    will before the controller goes and did once it has, and a press, a
    second dismissal or a popover's closing in between is nothing.

    A sheet closed as a popover is, by a tap outside it, was its cancel
    button's press on the iPad -- the cancel index, -1 for a sheet with none
    -- and not -actionSheetCancel:, the system's cancel, which the stand-in
    sent beside the click. And Game Center's screen and the media picker,
    taken down by the guest itself rather than by their own Done or Cancel,
    told their delegate nothing on a device; the stand-in told it the screen
    was done. One whose view is moved within its window has not been taken
    down: a game hung a picker on a window with no root controller, the
    launcher made the picker its root, and the notice was gone before it was
    read, the game left upright and waiting for the cancel. Run, not read: see
    _alert_standins_answers.
    """
    print("\na dismissal the guest asks for is not a click")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("an alert and a sheet the guest dismissed: will dismiss, did dismiss, no click",
          (said.get("alert dismissed by the guest"), said.get("sheet dismissed by the guest")),
          ("willDismiss 0, didDismiss 0", "willDismiss 1, didDismiss 1"))
    check("...animated: will before the controller goes, did once it is down, and a press, a "
          "second dismissal or a quiet one meanwhile is nothing",
          said.get("alert dismissed by the guest, animated"),
          "willDismiss 1 (visible yes) | [] | didDismiss 1 (visible no)")
    check("...a sheet the same, and a popover's closing meanwhile is nothing either",
          said.get("sheet dismissed by the guest, animated"),
          "willDismiss 0 | [] | didDismiss 0")
    check("a sheet closed as a popover is its cancel button's press, -1 for one with none, and "
          "never the system's cancel",
          (said.get("sheet closed as a popover, with a cancel button"),
           said.get("sheet closed as a popover, with none")),
          ("clicked 2, willDismiss 2, didDismiss 2", "clicked -1, willDismiss -1, didDismiss -1"))
    check("Game Center's screen and the media picker the guest took down itself tell nothing, "
          "then or when their notice's button is pressed afterwards",
          [said.get(f"{what} dismissed by the guest {when}")
           for what in ("game center", "media picker")
           for when in ("while its notice is up", "before its notice went up")],
          ["[presented]", "[]", "[presented]", "[]"])
    check("...one only moved within its window keeps its notice, whose button is heard",
          [said.get(f"{what} moved in its window") for what in ("game center", "media picker")],
          ["[finished]", "[cancelled]"])
    check("...and their own button still tells the delegate",
          (said.get("game center delegate put up and closed", "").split(" | ")[1:2],
           said.get("media picker delegate put up and closed", "").split(" | ")[1:2]),
          (["presented, finished"], ["presented, cancelled"]))

@tier("mac")
def check_a_dialogue_is_up_before_it_ends() -> None:
    """An alert or a sheet ended before its presentation is over tells its delegate it was up first.

    On an iPhone of iOS 9 a delegate heard willPresent, didPresent, and only
    then anything of the dialogue's end (tools/devprobe,
    ownership.UIAlertView.delegate.releasedAfterDismissal: show, willPresent,
    didPresent, visible:1, dismiss, willDismiss:0, didDismiss:0). The
    stand-ins tell didPresent from the presentation's completion, and where
    that came after the guest's dismissal -- a presentation slower than the
    second the guest waited -- the delegate heard willDismiss, didPresent,
    didDismiss. Whatever ends the dialogue now tells didPresent first where
    the presentation has not, and the presentation's end says nothing more.
    Run, not read: see _alert_standins_answers.
    """
    print("\na dialogue is up before it ends")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("an alert the guest dismissed before its presentation was over: didPresent, then its "
          "end, and nothing when the presentation ends",
          said.get("alert dismissed by the guest before it was up"),
          "willPresent (visible yes): UILabel(Early) UILabel((null)) UIButton(OK), presented, "
          "didPresent, willDismiss 0, didDismiss 0 | []")
    check("...one pressed the same",
          said.get("alert pressed before it was up"),
          "willPresent (visible yes): UILabel(Early) UILabel((null)) UIButton(OK), presented, "
          "didPresent, clicked 0, willDismiss 0, didDismiss 0 | []")
    check("...one taken down quietly hears it was up, and nothing of its end",
          said.get("alert dismissed quietly before it was up"),
          "willPresent (visible yes): UILabel(Early) UILabel((null)) UIButton(OK), presented, "
          "didPresent | []")
    check("...and a sheet the same",
          said.get("sheet dismissed by the guest before it was up"),
          "willPresentActionSheet (visible yes): UILabel(Early) UIButton(A) UIButton(Cancel), "
          "presented, didPresentActionSheet, willDismiss 0, didDismiss 0 | []")
    check("one whose presentation ended first is told it in the presentation's end, as before",
          (said.get("alert shown", "").endswith("presented, didPresent"),
           said.get("sheet shown", "").endswith("presented, didPresentActionSheet")),
          (True, True))


@tier("mac")
def check_what_ends_is_told_from_the_main_loop() -> None:
    """An alert's, a sheet's and a popover's end is told from the main run loop.

    UIKit calls a pressed button's handler and a dismissal's completion from a
    block of the main queue, in which a screen the app dismisses or presents
    cannot be made at once: UIKit needs the main queue for it. An app's page
    was dismissed as an alert's delegate heard that the alert went, its view
    left the window only a moment later, and the app, which asked at once,
    left it over its game. So nothing is told where UIKit says it, and all of
    it as the loop turns. A dismissal the app sends between a press and its
    telling is nothing. Run, not read: see _alert_standins_answers. The
    film's end goes the same way, which is read.
    """
    print("\nwhat ends is told from the main loop")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("an alert's press is told as the loop turns, and nothing before",
          said.get("told from the loop, an alert pressed"), "[] | clicked 0, willDismiss 0, didDismiss 0")
    check("...once, where the app dismisses it in between",
          said.get("told from the loop, one dismissed meanwhile"),
          "[] | clicked 0, willDismiss 0, didDismiss 0")
    check("of the app's own dismissal, that it went",
          said.get("told from the loop, an alert dismissed"), "[willDismiss 0] | didDismiss 0")
    check("a sheet's press the same",
          said.get("told from the loop, a sheet pressed"), "[] | clicked 0, willDismiss 0, didDismiss 0")
    check("...and one closed by a tap beside it",
          said.get("told from the loop, a sheet closed as a popover"),
          "[] | clicked 1, willDismiss 1, didDismiss 1")
    check("...and a popover's end", said.get("told from the loop, a popover closed"), "[] | popover dismissed")
    film = read_source("core/src/bridge/objc_bridge/standins_movie.mm")
    end = film[film.index("- (void)ios32ItemFinished:"):film.index("// The film is open. A device told that in")]
    check("a film's end, its failure and its readiness are given to the loop",
          (end.count("Ios32SayFromTheMainLoop(^{"),
           "if (_player.currentItem == item && !_ended) [self ios32FinishWithReason:0];" in end,
           "dispatch_async(" in end),
          (3, True, False))


@tier("mac")
def check_a_popover_on_a_phone_raises_as_uikits_did() -> None:
    """A guest told it is not on an iPad is refused a UIPopoverController, in UIKit's words.

    An iPhone of iOS 9 raised NSInvalidArgumentException from
    -[UIPopoverController initWithContentViewController:] (tools/devprobe,
    ownership.UIPopoverController.delegate.released: "called when not running
    under UIUserInterfaceIdiomPad."), as every iPhone had since iOS 3.2. The
    stand-in made one whatever the guest was told. A guest told it is on an
    iPad -- an iPad-only app, or a universal one on an iPad -- is still made
    its popover on any device. Run, not read: see _alert_standins_answers.
    """
    print("\na popover on a phone raises as UIKit's did")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("told it is on a phone: UIKit's raise; told it is on an iPad: the popover",
          said.get("popover made on a phone, then on an iPad"),
          "raised NSInvalidArgumentException: -[UIPopoverController "
          "initWithContentViewController:] called when not running under "
          "UIUserInterfaceIdiomPad. | made")


@tier("mac")
def check_a_shown_dialogue_follows_its_views() -> None:
    """What the guest does to the era's views while the dialogue is up reaches the screen.

    A guest of the era disabled "OK" until something was typed and enabled
    it later, and wrote a progress report straight into the message label
    while the alert stood. The controller is built once, from the views as
    the delegate left them; so a button's -setEnabled: is copied to its
    action, and the labels are watched for their text, while it is up --
    from the main thread and from another. Run, not read: see
    _alert_standins_answers.
    """
    print("\na shown dialogue follows its views")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("a button disabled before the alert went up, enabled while it is up and disabled "
          "again from another thread", said.get("alert button enabled while shown"),
          "off on off")
    check("the labels written straight to while it is up, and from another thread",
          said.get("alert labels written while shown"), "Loading | 45% | 90%")
    check("...and one written after the press changes nothing and costs nothing",
          said.get("alert labels written after the press"), "90%")
    check("a sheet's message label made while it is up is watched too",
          said.get("sheet message label made and written while shown"), "Written")


@tier("mac")
def check_a_sheet_has_a_message() -> None:
    """The sheet stand-in answers -setMessage: and -message, as iPhone OS 2's did.

    UIActionSheet published no message, but the sheet of iPhone OS 2 was a
    kind of the modal view the alert was, and answered one: a guest sends it
    -setMessage: thousands of times, and the unrecognized selector kept its
    sheet from ever opening. It is held by a label after the title label and
    shown as the controller's message, then and while the sheet is up. Run,
    not read: see _alert_standins_answers.
    """
    print("\na sheet has a message")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("the sheet answers both, with no message until one is set",
          said.get("sheet answers its message"), "1 1 (null)")
    check("...a label for it after the title label", said.get("sheet subviews with a message"),
          "UILabel(Pick) UILabel(Working) UIButton(A) UIButton(B) UIButton(Cancel)")
    check("...read back", said.get("sheet message"), "Working")
    check("...shown as the controller's message", said.get("sheet built", "").split(" | ")[1:2],
          ["Working"])
    check("...and one set while the sheet is up is shown there",
          said.get("sheet message set while shown"), "Done")
    check("a sheet given none has no such label, and the controller no message",
          said.get("sheet without a message"), "UILabel(Q) UIButton(X) UIButton(Cancel) | (null)")


@tier("mac")
def check_a_dialogue_names_its_delegate_weakly() -> None:
    """The alert and sheet stand-ins name their delegate weakly and hold it only for each callback.

    UIAlertView and UIActionSheet never retained their delegate: assign in
    the SDKs of the era, weak in today's, and measured on Mac Catalyst's
    UIKit, a delegate given to either keeps its count, is freed when its
    other owner lets go, and reads back as nil. Measured on an iPhone of iOS
    9 with an app linked against the SDKs of 3.1, 4.3, 6.1 and 9.0 alike
    (tools/devprobe, ownership.UIAlertView.delegate.*): a delegate let go of
    while the alert was up, or after it went, was freed at that release,
    -delegate read nil afterwards, and a dismissal after it told nobody. The
    stand-ins once retained theirs until they went, which the handle table
    makes the session, and then held it from the show until the delegate
    had been told the dialogue went, so a delegate let go of while the
    dialogue was up lived on and heard every callback. Now the delegate is a
    weak reference of the runtime's, read again for each callback and held
    for its length alone. Run, not read: see _alert_standins_answers, whose
    driver keeps each dialogue as the table does.
    """
    print("\na dialogue names its delegate weakly")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own UIAlertView and UIActionSheet hold their delegate weakly: its count is "
          "its owner's, and it goes when its owner lets go",
          (said.get("uikit's own alert"), said.get("uikit's own sheet")),
          ("weak, 1, freed, nil", "weak, 1, freed, nil"))
    check("the alert, the sheet, the media picker and the popover read their delegate back, "
          "and nil once its owner let go of it",
          said.get("dialogue delegates read back, then once their owner let go"),
          "it nil | it nil | it nil | it nil")
    check("an alert never shown does not retain its delegate, by its initialiser or its "
          "setter, and the delegate goes when its owner lets go",
          said.get("alert delegate never shown"),
          "1, freed when its owner let go | by the setter 1, freed when its owner let go")
    check("an alert does not retain its delegate while it is up either, nor after a press: its "
          "owner's release frees it",
          said.get("alert delegate shown and pressed"), "1 1 1 | freed when its owner let go")
    check("...a delegate its owner let go of while the alert was up is freed then, the alert "
          "names nil, and the press tells it nothing",
          said.get("alert delegate let go while up"),
          "presented, delegate freed, names nil, press returned, let go of, freed")
    check("...one let go of inside its own click is held for that callback alone: it goes as the "
          "click returns, and hears nothing more",
          said.get("alert delegate let go of inside its click"),
          "presented, clicked 1, delegate freed, press returned")
    check("...nor where the guest dismissed the alert with an index, or quietly",
          (said.get("alert delegate dismissed by the guest"),
           said.get("alert delegate dismissed quietly")), ("1 1", "1 1"))
    check("...nor a delegate given while the alert is up, in place of one or where there was none",
          (said.get("alert delegate replaced while up"),
           said.get("alert delegate given while up after none")), ("1 | 1 1 | 1", "1 1"))
    check("...nor for a second showing from its own -alertView:clickedButtonAtIndex:",
          said.get("alert delegate shown again from its callback"), "1 1 up 1")
    check("...a second dismissal sent before the first is done, or a press while one is under "
          "way, tells the delegate nothing more",
          (said.get("alert dismissed twice"),
           said.get("alert pressed while a dismissal is under way")),
          ("didDismiss 0 | 1", "didDismiss 0 | 1"))
    check("...and one dismissed quietly is down: a delegate's -dealloc that dismisses it where it "
          "is visible finds it is not, and is told nothing",
          said.get("alert delegate freed after a quiet dismissal"), "visible no | delegate freed")
    check("a sheet the same: never shown, not retained",
          said.get("sheet delegate never shown"), "1, freed when its owner let go")
    check("...nor while it is up, and one let go of while it is up is freed then and told nothing",
          (said.get("sheet delegate shown and pressed"),
           said.get("sheet delegate let go while up")),
          ("1 1 1 | freed when its owner let go",
           "presented, delegate freed, names nil, press returned, let go of, freed"))
    check("...nor where the guest dismissed it, or it was closed as a popover is",
          (said.get("sheet delegate dismissed by the guest"),
           said.get("sheet delegate closed as a popover")), ("1 1", "1 1"))
    check("...and held while it is told, and only then, where nothing could present it",
          said.get("sheet delegate told with nothing to present from"), "didDismiss 1 held 2 | 1")
    # The session's instances are taken apart rather than freed at its end,
    # and the next session is given their memory: a weak reference left
    # naming one would be read as an object by a callback that comes late. So
    # a dialogue still up then forgets its delegate before anything else; the
    # list it is found on is the one Ios32DismissAlerts walks, which each of
    # the four joins as it goes up. Read, since shutdown is not cut out.
    src = read_source("core/src/bridge/objc_bridge.mm")
    dismiss = src[src.index("void Ios32DismissAlerts(void) {"):]
    dismiss = dismiss[:dismiss.index("\n}\n")]
    forget = src[src.index("static void Ios32ForgetDelegate(id* slot, BOOL* kept) {"):]
    forget = forget[:forget.index("\n}\n")]
    joins = []
    for cls in ("Ios32AlertView", "Ios32ActionSheet", "Ios32GameCenterViewController",
                "Ios32PopoverController"):
        impl = src[src.index(f"@implementation {cls}\n"):].split("\n@end")[0]
        joins.append(("- (void)ios32ForgetDelegate {" in impl, "Ios32NoteLiveAlert(self);" in impl))
    check("a dialogue still up when its session ends forgets its delegate first, taking the weak "
          "reference out of the runtime's table and letting go of nothing",
          ("[view performSelector:@selector(ios32ForgetDelegate)];" in dismiss
           and dismiss.index("ios32ForgetDelegate") < dismiss.index('valueForKey:@"_shownController"'),
           "objc_storeWeakOrNil(slot, nil);" in forget, "release" in forget, joins),
          (True, True, False, [(True, True)] * 4))


@tier("mac")
def check_game_center_names_its_delegate_weakly() -> None:
    """Game Center's stand-in and the media picker's name their delegate weakly.

    GKLeaderboardViewController's and GKAchievementViewController's delegates
    and MPMediaPickerController's were never retained either: weak in today's
    headers, and measured on Mac Catalyst, a leaderboard's delegate keeps its
    count. The stand-in retained it until it went, which is the session, and
    then held it while its notice was up. Now it is a weak reference, held
    only while the delegate is told. Run, not read: see
    _alert_standins_answers.
    """
    print("\nGame Center names its delegate weakly")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("a leaderboard never put up does not retain its delegate",
          said.get("game center delegate never shown"), "1, freed when its owner let go")
    check("...nor one put up, and the notice's button still tells it",
          said.get("game center delegate put up and closed"),
          "1 1 1 | presented, finished | freed when its owner let go")
    check("...a delegate its owner let go of meanwhile is freed then and told nothing",
          said.get("game center delegate let go while up"),
          "presented, delegate freed, names -, press returned, let go of")
    check("...and one told where nothing could put the notice up is held while it is told",
          said.get("game center delegate told with nothing to present from"),
          "finished held 2 | 1")
    check("the media picker the same, through its own setter",
          said.get("media picker delegate put up and closed"),
          "1 1 1 | presented, cancelled | freed when its owner let go")


@tier("mac")
def check_the_dialogue_delegate_switch_keeps_it_as_before() -> None:
    """IOS32_DIALOGUE_KEEPS_DELEGATE=1 has the stand-ins retain their delegate for life.

    As they did before they named it weakly or held it only while up: from
    the moment it is given until it is replaced or the stand-in goes, shown
    or not, and a delegate its owner let go of while the dialogue was up
    hears every callback. The same driver is run again under the switch (see
    _alert_standins_answers), and its answers are the "kept" ones.
    """
    print("\nthe dialogue delegate switch keeps it as before")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit, with and without the switch",
          (error, said.get("kept run")), ("", "ok"))
    check("an alert retains its delegate whether or not it is shown, and lets go only as it goes",
          (said.get("kept alert delegate never shown"),
           said.get("kept alert delegate shown and pressed"),
           said.get("kept alert delegate let go while up"),
           said.get("kept alert delegate let go of inside its click")),
          ("2, freed when the dialogue went | by the setter 2, freed when the dialogue went",
           "2 2 2 | freed when the dialogue went",
           "presented, names it, didDismiss 1, press returned, let go of, freed, delegate freed",
           "presented, clicked 1, didDismiss 1, press returned"))
    check("...however it was dismissed, and a delegate given later is retained in turn",
          (said.get("kept alert delegate dismissed by the guest"),
           said.get("kept alert delegate dismissed quietly"),
           said.get("kept alert delegate replaced while up")),
          ("2 2", "2 2", "2 | 1 2 | 2"))
    check("a sheet the same",
          (said.get("kept sheet delegate never shown"),
           said.get("kept sheet delegate shown and pressed"),
           said.get("kept sheet delegate closed as a popover")),
          ("2, freed when the dialogue went", "2 2 2 | freed when the dialogue went", "2 2"))
    check("Game Center's screen and the media picker the same",
          (said.get("kept game center delegate never shown"),
           said.get("kept game center delegate put up and closed"),
           said.get("kept media picker delegate put up and closed")),
          ("2, freed when the dialogue went",
           "2 2 2 | presented, finished | freed when the dialogue went",
           "2 2 2 | presented, cancelled | freed when the dialogue went"))
    check("...and each reads it back for as long as it keeps it",
          said.get("kept dialogue delegates read back, then once their owner let go"),
          "it it | it it | it it | it nil")
    check("...the popover, which never kept its delegate for life, is not under it",
          tuple(said.get("kept " + k) == said.get(k) is not None
                for k in ("popover delegate never shown", "popover delegate shown and dismissed",
                          "popover delegate changed while shown",
                          "popover delegate set to nil while shown")),
          (True, True, True, True))
    check("...and the switch is written down", "`IOS32_DIALOGUE_KEEPS_DELEGATE=1`"
          in read_source("docs/debugging.md"), True)


@tier("mac")
def check_a_popover_names_its_delegate_weakly() -> None:
    """The popover stand-in names its delegate weakly, by the rule the dialogues follow.

    UIPopoverController's delegate is weak in today's header, which has not
    changed since the class was deprecated in iOS 9, and measured weak on
    Mac Catalyst. The stand-in held its delegate while the popover was up,
    with a retain of its own and then by the dialogues' rule. It names it
    weakly now (Ios32NameDelegate), and holds it only while it is asked
    whether to close and told that it closed. Run, not read: see
    _alert_standins_answers.
    """
    print("\na popover names its delegate weakly")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("a popover never shown does not retain its delegate",
          said.get("popover delegate never shown"), "1, freed when its owner let go")
    check("...nor one shown",
          said.get("popover delegate shown and dismissed"), "1 1 1 | freed when its owner let go")
    check("...nor a delegate given while it is up",
          said.get("popover delegate changed while shown"), "1 | 1 1 | 1")
    check("...and nil given while it is up names nothing",
          said.get("popover delegate set to nil while shown"), "1 1 1")


@tier("mac")
def check_a_popover_on_a_phone_is_seen_whole() -> None:
    """What an iPad app puts into a popover is drawn small enough to be seen whole on a phone.

    UIKit cuts a popover to the room there is. A game's settings, 540 points
    across, lost their right third on a phone held upright, with switches on it.
    The content's view has a scale, and the smaller frame UIKit gives it leaves
    its bounds as the app asked for. Beside what it points at there may be less
    room than on the screen: it has no arrow then. A list is left to scroll.

    What showed through a page left clear was dark blue before iOS 7, and writing
    was white on it. Run, not read: see _alert_standins_answers.
    """
    print("\na popover on a phone is seen whole")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", error, "")
    check("one too wide is drawn smaller, sees the size it asked for, and is itself again afterwards",
          said.get("popover too wide"),
          "346x269, sees 540x420, told 540x420, scale 0.64, arrows 1, then 1.00 0x0")
    check("...one with no room beside what it points at has no arrow and its own size",
          said.get("popover too tall below what it points at"),
          "300x700, sees 300x700, told 300x700, scale 1.00, arrows 0, then 1.00 0x0")
    check("...one taller than the screen is drawn smaller, without an arrow",
          said.get("popover too tall for the screen"),
          "245x818, sees 300x1000, told 300x1000, scale 0.82, arrows 0, then 1.00 0x0")
    check("...one that fits is left alone, with every arrow there is room for",
          said.get("popover that fits"),
          "200x150, sees 200x150, told 200x150, scale 1.00, arrows 1, then 1.00 0x0")
    check("...and a list keeps its size and its arrows",
          said.get("popover with a list"),
          "320x1000, sees 320x1000, told 320x1000, scale 1.00, arrows 15, then 1.00 0x0")
    for sdk in ("4.3", "7.0"):
        check(f"built against {sdk}: its page's size as it is loaded, and each one after; its own size stands",
              said.get(f"popover sized by its page {sdk}"),
              "540x420 at 0.64 | 200x200 at 1.00 | 540x420 at 0.64 | 300x100 at 1.00 | then 0x0")
        check("...and 320 across and as tall as there is room where nothing names one",
              said.get(f"popover sized by nobody {sdk}"), "320x1100")
    check("one up as the session ends is let go of, and is not among those the next session reads",
          said.get("popover up as the session ends"), "1, 0, its page freed")
    check("behind a clear page it is dark blue before iOS 7 and today's after, or the app's colour",
          tuple(said.get(f"popover ground {k}") for k in ("4.3", "7.0", "4.3 tinted", "7.0 tinted")),
          ("0.05 0.09 0.17", "-1.00 -1.00 -1.00", "0.00 1.00 0.00", "0.00 1.00 0.00"))
    r = subprocess.run([str(M32RUN), "--popover", "540x420@346x778", "320x900@346x778s", "700x900@346x778s",
                        "200x150@346x778"], capture_output=True, text=True, timeout=30,
                       env=dict(os.environ, IOS32_POPOVER_FIT="0"))
    check("IOS32_POPOVER_FIT=0 leaves UIKit to cut them",
          [line.split("\t")[-1] for line in r.stdout.strip().splitlines()], ["1.000"] * 4)


@tier("mac")
def check_an_old_ipad_apps_split_view_has_its_first_page_out_upright() -> None:
    """An iPad's split view for an app linked before iOS 8 is UIKit's of that day.

    Today's keeps the first page in whichever way the app is held, over the left
    320 points of the second, and sends the delegate nothing of what it heard
    before iOS 8: a recipe book drew its page under its list and never had the
    button that brings the list back. The answers are an iPhone 5's of iOS 9 told
    it is an iPad (tools/devprobe, fw_split_view), but for the two messages said
    where standins_split_view.mm begins. Run, not read: see _alert_standins_answers.
    """
    print("\nan old iPad app's split view has its first page out upright")
    error, answers = _alert_standins_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's UIKit", (error, said.get("split run")), ("", "ok"))
    check("an iPhone refuses one, in UIKit's words", said.get("split view on a phone"),
          "NSInvalidArgumentException UISplitViewController is only supported when running under "
          "UIUserInterfaceIdiomPad")
    for sdk, up in (("4.3", "out"), ("5.1", "{0,0,320,1024}")):
        told = {k: said.get(f"split view {sdk} {k}") for k in
                ("upright", "popover", "on its side", "accepts", "given another page")}
        check(f"built against {sdk}: upright the first page is out, and its delegate has a button and a popover",
              told["upright"], "out {0,0,768,1024} | hide First button First popover of First")
        check("...which shows it" + (" over the second" if sdk == "5.1" else " and takes it from the split view"),
              told["popover"], f"{up} {{0,0,768,1024}} | present First"
              + (", presented" if sdk == "4.3" else "") + " | page's split view")
        check("...on its side both are in, past a line, and the button is taken back",
              told["on its side"], "{0,0,320,768} {321,0,703,768} | show First its button")
        check("...it turns where both of them do", told["accepts"], "1")
        check("...and a page changed for another is in the old one's place", told["given another page"],
              "{0,0,320,768} {321,0,703,768} | the old one's none")
    check("a delegate that will not have the first page hidden keeps both in, and hears nothing",
          said.get("split view told to keep its first page"), "{0,0,320,1024} {321,0,447,1024} | ")
    check("pages a class of the app's places itself, in a -viewWillAppear: it keeps, stay there",
          said.get("split view that places its pages itself"), "{40,0,300,900} {400,0,368,900} | ")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the name, a nib and a class typed into one are answered by it before iOS 8, and by UIKit's after",
          (src.count('strcmp(want, "UISplitViewController") == 0 && Ios32SplitViewsAreTheEras()'),
           src.count('strcmp(name, "UISplitViewController") == 0 && Ios32SplitViewsAreTheEras()'),
           "return !uikits && ios32::guestLinkedSdkTold() < 8.0;" in src,
           "return [[Ios32SplitViewController alloc] initWithCoder:coder];"
           in read_source("core/src/bridge/objc_bridge/bind_classes.mm")), (1, 1, True, True))
    names = read_source("core/src/bridge/objc_bridge/era_foundation_text.mm")
    check("...and it goes by UIKit's name", '{"Ios32SplitViewController", "UISplitViewController"},' in names, True)
    hook = src[src.index("void tellTheGuestOfItsSplitView() {"):]
    hook = hook[:hook.index("\n}\n")]
    check("a page's -splitViewController is answered for the app, and not for UIKit",
          "guestAsksContainer(self, which) ? Ios32SplitViewOf(self) : nil" in hook, True)
    rt = read_source("core/host/guest_runtime/runtime_rotation.mm")
    turn = rt[rt.index("static bool eraAcceptsTheTurn("):]
    check("...and whether the app turns is asked of both its pages",
          '[c isKindOfClass:objc_getClass("Ios32SplitViewController")]' in turn[:turn.index("\n}\n")], True)


@tier("anywhere")
def check_the_alert_stand_in_answers_the_beta_initialiser() -> None:
    """UIAlertView's beta-SDK initialiser is answered, its list read off the frame.

    -initWithTitle:message:delegate:defaultButton:cancelButton:otherButtons:
    is what iPhone OS 2 still answered from before the SDK shipped. A game
    can build its alerts with it while its GL view is being put up; when the
    stand-in did not answer it, the unknown selector ended that method, and the physics
    world it would have gone on to make was never made: the next accelerometer
    reading wrote through a null one. It has five declared arguments in front
    of its nil-terminated list where the published two have four, so the list
    has to be read from where its own count says.
    """
    print("\nthe alert stand-in answers the beta initialiser")
    src = read_source("core/src/bridge/objc_bridge.mm")
    alert = src[src.index("@implementation Ios32AlertView"):]
    alert = alert[:alert.index("\n@end")]
    beta = "initWithTitle:message:delegate:defaultButton:cancelButton:otherButtons:"
    check("the stand-in has the variadic spelling and its counted twin",
          ("      defaultButton:(NSString*)defaultButton\n"
           "       cancelButton:(NSString*)cancelButton\n"
           "       otherButtons:(NSString*)otherButtons, ... {" in alert,
           "            otherButtons:(NSArray*)otherButtons {" in alert,
           "[others addObject:defaultButton]" in alert),
          (True, True, True))
    flags = src[src.index('if (is("initWithTitle:message:delegate:cancelButtonTitle:'
                          'otherButtonTitles:") ||'):]
    flags = flags[:flags.index("c.flags |= CachedSel::kVariadicButtons;")]
    flagged = set(re.findall(r'is\(((?:"[^"]*"\s*)+)\)', flags))
    flagged = {"".join(re.findall(r'"([^"]*)"', f)) for f in flagged}
    check("...the send is flagged as one with a button list", beta in flagged, True)
    at = src.index("} kButtonLists[] = {")
    table = src[at:src.index("};", at)]
    rows = [("".join(re.findall(r'"([^"]*)"', r.group(1))), int(r.group(2)))
            for r in re.finditer(r'\{((?:"[^"]*"\s*,?\s*)+?)\s*(\d+)\}', table)]
    pairs = {}
    for joined, fixed in rows:
        # The variadic name and its twin, run together by the regex: split them
        # where the twin's own prefix starts.
        cut = joined.index("ios32Init")
        pairs[joined[:cut]] = (joined[cut:], fixed)
    check("...paired with its twin and five fixed arguments, the published two with four",
          (pairs.get(beta),
           pairs.get("initWithTitle:message:delegate:cancelButtonTitle:otherButtonTitles:",
                     (None, None))[1],
           pairs.get("initWithTitle:delegate:cancelButtonTitle:destructiveButtonTitle:"
                     "otherButtonTitles:", (None, None))[1]),
          (("ios32InitWithTitle:message:delegate:defaultButton:cancelButton:otherButtons:", 5),
           4, 4))
    body = src[at:src.index("returnToGuest(interpreter, handleFor((void*)built));", at)]
    check("...and the list is read after however many there are, not after four",
          ("const uint32_t list = cpu.sp() + (nfixed - 2) * 4;" in body,
           "cpu.sp() + 8 + i * 4" in body,
           "for (uint32_t i = 0; i < nfixed; ++i) {" in body),
          (True, False, True))
    # Every row is a selector the flag names and a twin some stand-in defines:
    # a row the flag never reaches is a list that is never read.
    standins = read_source("core/src/bridge/objc_bridge/standins_alerts_popovers.mm")

    def twin_defined(name: str) -> bool:
        parts = name.split(":")[:-1]
        pat = r"- \(id\)" + r"\s*".join(re.escape(p) + r":\([^)]*\)\w+" for p in parts)
        return re.search(pat, standins) is not None
    check("...and every row is flagged and has its twin defined",
          (len(pairs) >= 3,
           all(v in flagged and twin_defined(t) for v, (t, _) in pairs.items())),
          (True, True))


@tier("anywhere")
def check_a_view_added_after_a_film_is_presented_stays_above_it() -> None:
    """What a guest adds to its window after presenting a film is above the film.

    On the guest's system the presentation's container went into the window
    during the present call, so a view added to the window on the next line
    was above the film: an engine can put a clear view there whose touch
    stops its intro. Today's UIKit puts the container in later, above everything the
    window holds by then, so the tap landed on the film and the intro ran its
    whole minute.

    The window's subviews are remembered as the guest asks for the
    presentation, and what was added since goes back above the container when
    the film's holder reaches the window. UIKit's order cannot be tried in
    m32run, so the source is read.
    """
    print("\na view added to the window after a film is presented stays above it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    b = src.index('SEL present = sel_registerName("presentMoviePlayerViewControllerAnimated:");')
    hook = src[b:src.index("class_addMethod(vcc, present", b)]
    # Before: nothing was remembered, and the container went above the view.
    check("the hook remembers the presenter's window before UIKit is asked to present",
          ("[m ios32PresentingOverWindow:self.viewIfLoaded.window];" in hook,
           hook.index("[m ios32PresentingOverWindow:self.viewIfLoaded.window];")
           < hook.index("[self presentViewController:m animated:YES completion:nil];")
           if "[m ios32PresentingOverWindow:" in hook else False),
          (True, True))
    note = src[src.index("- (void)ios32PresentingOverWindow:(UIWindow*)window {"):]
    note = note[:note.index("\n}\n")]
    check("...the window and what it held, by address and not kept",
          ("NSPointerFunctionsWeakMemory |" in note,
           "NSPointerFunctionsObjectPointerPersonality" in note,
           "[_underAtPresent addObject:window];" in note,
           "for (UIView* v in window.subviews) [_underAtPresent addObject:v];" in note),
          (True, True, True, True))
    keep = src[src.index("- (void)ios32KeepLaterViewsAbove:(UIView*)holder {"):]
    keep = keep[:keep.index("\n}\n")]
    check("when the holder reaches that window, the views added since go above the container",
          ("if (![under containsObject:window]) return;" in keep,
           "while (container.superview && container.superview != window)" in keep,
           "if (v == container) break;" in keep,
           "if ([under containsObject:v]) continue;" in keep,
           "for (UIView* v in later) [window bringSubviewToFront:v];" in keep),
          (True, True, True, True, True))
    check("...once, and UIKit's own furniture stays where UIKit put it",
          ("_underAtPresent = nil;" in keep,
           '!strncmp(name, "UITransitionView", 16)' in keep,
           '!strncmp(name, "_UI", 3)' in keep),
          (True, True, True))
    # Both from inside the guest's send, and the weak table reads back the
    # views it holds -- as it grows, and as it is asked for one -- each a
    # retain and an autorelease, which in the guest's pool kept its views.
    check("...the window's views written down and asked after in pools of their own",
          (0 <= note.find("@autoreleasepool {") < note.find("[_underAtPresent addObject:window];"),
           0 <= keep.find("@autoreleasepool {") < keep.find("[under containsObject:window]")),
          (True, True))
    moved = src[src.index("@implementation Ios32MovieHolderView\n- (void)didMoveToWindow {"):]
    moved = moved[:moved.index("\n}\n")]
    check("...asked as the holder moves to a window, before the film is started",
          ("[ios32_controller ios32KeepLaterViewsAbove:self];" in moved,
           moved.index("ios32KeepLaterViewsAbove:self]")
           < moved.index("ios32ViewMovedToWindow:self.window]")
           if "ios32KeepLaterViewsAbove:self]" in moved else False),
          (True, True))


@tier("anywhere")
def check_an_ended_film_is_not_presented_again() -> None:
    """A film that has played out is not put back up.

    A game can let go of the controller that presented its first film and
    make the next at once. On a device that controller was gone; today UIKit holds
    it (a retain count of 15 at the game's release), it still observes every
    player with object:nil, and the next film's load notification made it
    present its finished film again, so the new film's presentation was refused
    and the game waited for it for good.
    """
    print("\nan ended film is not presented again")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fin = src[src.index("- (void)ios32FinishWithReason:(NSInteger)reason {"):]
    fin = fin[:fin.index("\n}")]
    play = src[src.index("- (void)play {\n    if (!_player) return;"):]
    play = play[:play.index("\n}")]
    b = src.index('SEL present = sel_registerName("presentMoviePlayerViewControllerAnimated:");')
    hook = src[b:src.index("class_addMethod(vcc, present", b)]
    check("finishing marks the film ended, playing clears it, and the hook refuses it",
          ("_ended = YES;" in fin, "_ended = NO;" in play,
           "if ([[m moviePlayer] ios32Ended]) {" in hook),
          (True, True, True))
    # A guest may answer a stop it hears of before the finish by playing its
    # film again -- and with no file there, for ever.
    check("...and the finish is posted before the state change, the state already stopped",
          ("_playbackState = 0;" in fin,
           fin.index("MPMoviePlayerPlaybackDidFinishNotification")
           < fin.index("MPMoviePlayerPlaybackStateDidChangeNotification"),
           "[self ios32SetPlaybackState:0];" in fin),
          (True, True, False))
    # And the intro after it is full-screen with controls, which the game
    # leaves to start as it is presented -- having paused it as it made it.
    moved = src[src.index("- (void)ios32ViewMovedToWindow:(UIWindow*)window {"):]
    moved = moved[:moved.index("\n}")]
    check("...and a film nothing has started plays as it is presented, paused or not",
          ("if (![_moviePlayer ios32EverPlayed]) [_moviePlayer play];" in moved,
           "playbackState] == 0" in moved, "_everPlayed = YES;" in play),
          (True, False, True))
    # And it is laid out upright on the display: the guest's window is turned
    # a quarter (the game draws its world turned), and the intro came out on
    # its side in a portrait band.
    holder = src[src.index("@implementation Ios32MovieHolderView"):]
    holder = holder[:holder.index("@end")]
    check("...turned back inside a quarter-turned window, with its bounds transposed",
          ("film.transform = CGAffineTransformMakeRotation(-angle);" in holder,
           "film.bounds = CGRectMake(0, 0, b.size.height, b.size.width);" in holder,
           "- (void)layoutSubviews {" in holder),
          (True, True, True))
    # By the turn between the holder and the display, the holder's own
    # included: a holder can be turned by UIKit itself, and turning
    # the film back by the window's alone put it on its side again.
    check("...by the window's turn and the holder's own in it together",
          ("const CGPoint x = [self convertPoint:CGPointMake(1, 0) toView:nil];" in holder,
           "CGFloat angle = atan2(t.b, t.a) + inner;" in holder,
           "film.transform = half ? CGAffineTransformMakeRotation(M_PI)" in holder),
          (True, True, True))


@tier("anywhere")
def check_a_controller_asked_to_present_itself_presents_nothing() -> None:
    """A controller handed to itself as the thing to present raises nothing.

    A guest can send its film controller -presentMoviePlayerViewControllerAnimated:
    with that same controller as the argument, then add the controller's view
    to its window and wait for the film's end. MediaPlayer of its years made
    an ordinary modal presentation of the call and UIKit raised nothing for a
    controller presenting itself; the film played from the view the app placed.
    Today's UIKit raises "Application tried to present modal view controller
    on itself", the lines after the call never ran, and the screen stayed
    black.

    So nothing is presented and the send returns: by the film's selector in
    the hook, and by -presentModalViewController:animated: -- the call under
    it then -- in msgSend, ahead of the arms that queue, mark and restyle a
    presentation. The controller is not marked as presented for its film, so
    it starts as its view reaches a window and is not dismissed at its end,
    and its view is not fitted to a window as a presented film's is. UIKit's
    refusal cannot be tried in m32run, so the source is read.
    """
    print("\na controller asked to present itself presents nothing")
    src = read_source("core/src/bridge/objc_bridge.mm")
    b = src.index('SEL present = sel_registerName("presentMoviePlayerViewControllerAnimated:");')
    hook = src[b:src.index("class_addMethod(vcc, present", b)]
    own = hook.find("if (movie == self) {")
    # Before: the film went to -presentViewController:animated:completion:
    # with the presenter itself, and UIKit raised.
    check("the film hook returns for the controller itself, before anything is presented",
          (own >= 0,
           0 <= own < hook.index("[movie isKindOfClass:[Ios32MoviePlayerViewController class]]"),
           "return;" in hook[own:own + 600] if own >= 0 else False),
          (True, True, True))
    check("...and before it is marked as presented for its film",
          0 <= own < hook.index("m->ios32_presentedForMovie = YES;"), True)
    fit = src[src.index("void ObjCBridge::confinePresentedMovie(void* receiver, "
                        "const char* sel_name,"):]
    fit = fit[:fit.index("\n}\n")]
    check("...and its view, which the guest places, is not fitted to a window",
          ("if ((void*)movie == receiver) return;" in fit,
           fit.index("if ((void*)movie == receiver) return;") < fit.index("[movie retain];")
           if "if ((void*)movie == receiver) return;" in fit else False),
          (True, True))
    arm_at = src.find('strcmp(sel_name, "presentModalViewController:animated:") == 0 &&\n'
                      "            objectFor(cpu.r[2]) == (void*)receiver &&")
    arm = src[arm_at:src.index("return result;", arm_at)] if arm_at >= 0 else ""
    check("-presentModalViewController:animated: with the receiver itself is answered, "
          "nothing presented",
          (arm_at >= 0, "returnToGuest(interpreter, 0);" in arm, "result.handled = true;" in arm),
          (True, True, True))
    queue = src.index("if (modalChangeUnderWay(me) || g_modal_queues[key].count) {")
    mark = src.index("Ios32MarkGuestPresented(vc, (UIViewController*)receiver, sel_name);")
    check("...ahead of the arms that queue a modal change and mark a presentation",
          (0 <= arm_at < queue, 0 <= arm_at < mark), (True, True))
    check("...and the form with a completion block is left to UIKit",
          "presentViewController:animated:completion:" in arm, False)
    # What the app does next is what shows the film: a controller's view the
    # guest places follows shouldAutoplay, and one not presented for its film
    # is not dismissed when the film ends.
    moved = src[src.index("- (void)ios32ViewMovedToWindow:(UIWindow*)window {"):]
    moved = moved[:moved.index("\n}")]
    fin = src[src.index("- (void)ios32MovieFinished:(NSNotification*)note {"):]
    fin = fin[:fin.index("\n}")]
    check("the film it then places starts in its window and ends without a dismissal",
          ("if (![self ios32ShownByPresentation] && ![_moviePlayer shouldAutoplay]) return;"
           in moved,
           "if (![_moviePlayer ios32EverPlayed]) [_moviePlayer play];" in moved,
           fin.index("if (!ios32_presentedForMovie) {") < fin.index("dismissViewControllerAnimated")),
          (True, True, True))


@tier("anywhere")
def check_a_nil_panel_is_not_written_through() -> None:
    """The Game Center stand-in's dealloc cuts its notice's way back only if there is one.

    An ivar write through nil is not a message: it is a store at nil plus the
    offset, and a guest's leaderboard, released with its session and never
    shown, faulted at 0x3f0 inside -[Ios32GameCenterViewController dealloc].
    It was a panel's owner then and is the alert's notice now; the store is the
    same store.
    """
    print("\na nil panel is not written through")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the notice's owner is cleared only where there is a notice",
          "if (_notice) _notice->ios32_owner = nil;" in src, True)


@tier("anywhere")
def check_game_center_says_so_in_an_alert() -> None:
    """Game Center's "not available" is an alert, and its button unwinds the guest.

    It was a sheet of its own: a page with a sentence and a close button, the
    shape of the dashboard it stood in for, so it read as Game Center having
    opened empty. The user asked for an alert -- one button, the system's own
    way of saying a thing is not available.

    What has to survive the change is the unwind. The guest presented the
    stand-in and waits for -leaderboardViewControllerDidFinish:, so the alert's
    button must tell the delegate, exactly once, and see the stand-in off the
    guest's stack (check_a_see_through_stand_in_goes_as_its_screen_went). And the action's block must not hold the stand-in: a block a
    UIAlertAction copies retains what it captures, and a stand-in kept alive by
    an alert left up across a teardown would message a guest delegate that has
    gone. So the block captures the notice, whose pointer back is cut when the
    stand-in goes.
    """
    print("\nGame Center says so in an alert")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("@implementation Ios32GameCenterViewController")
    body = src[i:src.index("@end", i)]
    check("the notice is an alert",
          "preferredStyle:UIAlertControllerStyleAlert" in body
          and 'hostWords(@"Game Center is not available")' in body, True)
    check("...the sheet it was is gone",
          "Ios32HostPanel" not in src and "UIStackView" not in body, True)
    make = body[body.index("- (UIAlertController*)ios32MakeAlert {"):]
    make = make[:make.index("\n}\n")]
    # What it says is the sentence asked for (2026-12-17): Game Center is tied
    # to the app's publisher and cannot be used from here.
    check("...and says why in the words asked for",
          ('message:hostWords(@"Game Center is tied to the app’s publisher and "\n'
           '                                            "cannot be used from this emulator.")' in make,
           "chievements" in make),
          (True, False))
    check("...its one button goes back through the notice",
          make.count("addAction:") == 1 and "[notice ios32Closed];" in make, True)
    check("...and the button's block does not capture the stand-in",
          re.search(r"\bself\b|_notice\b|_alert\b", make[make.index("handler:"):]) is None,
          True)
    closed = body[body.index("- (void)ios32NoticeClosed {"):]
    closed = closed[:closed.index("\n}\n")]
    check("...pressing it cuts the notice's way back, then unwinds",
          "_notice->ios32_owner = nil;" in closed
          and closed.rstrip().endswith("[self ios32Unwind];"), True)
    gone = body[body.index("- (void)viewDidDisappear:(BOOL)animated {"):]
    gone = gone[:gone.index("\n}\n")]
    check("...and a stand-in the guest dismissed takes its alert down with it",
          "[orphan dismissViewControllerAnimated:YES completion:nil];" in gone
          and "_notice->ios32_owner = nil;" in gone, True)
    # Over the game, not over black. The stand-in asks to be over the full
    # screen and is see-through; the paths that make a guest's presentation
    # full screen made it full screen too, which takes the presenter's view
    # off the window, and the alert stood on a black screen.
    check("...the stand-in asks to be over the game",
          "self.modalPresentationStyle = UIModalPresentationOverFullScreen;" in body
          and "self.view.backgroundColor = UIColor.clearColor;" in body, True)
    # Over the full screen, a stand-in is still checked against the
    # application's orientations, and a landscape game on its side in an
    # upright launcher raised "Supported orientations has no
    # common orientation with the application" on the way up. A stand-in that
    # draws nothing has no orientation to insist on.
    share = src[src.index("@implementation Ios32ShareViewController"):]
    share = share[:share.index("\n@end")]
    any_way_up = ("- (UIInterfaceOrientationMask)supportedInterfaceOrientations {\n"
                  "    return UIInterfaceOrientationMaskAll;\n}")
    never_turns = "- (BOOL)shouldAutorotate {\n    return NO;\n}"
    check("...both see-through stand-ins take any way up and never turn the screen",
          (any_way_up in body and never_turns in body,
           any_way_up in share and never_turns in share
           and "UIModalPresentationOverFullScreen" in share),
          (True, True))
    full = src[src.index("static void Ios32PresentFullScreen(UIViewController* vc) {"):]
    full = full[:full.index("\n}\n")]
    check("...the full-screen rule leaves a screen that is over the full screen alone",
          "style == UIModalPresentationOverFullScreen" in full
          and "return;" in full, True)
    # Every place that decides for a guest asks the rule; the only other
    # writer is the film controller, which is the launcher's own and opaque.
    check("...and nothing else makes a guest's presentation full screen",
          (src.count("Ios32PresentFullScreen(") - 1,
           src.count(".modalPresentationStyle = UIModalPresentationFullScreen;"),
           "vc.modalPresentationStyle = UIModalPresentationFullScreen;" in full,
           "m.modalPresentationStyle = UIModalPresentationFullScreen;" in src),
          (3, 2, True, True))


@tier("anywhere")
def check_the_media_picker_says_so_and_cancels() -> None:
    """The media picker is a see-through stand-in whose alert is the person's cancel.

    The real picker lists the music library the launcher does not ask for, is
    drawn by a system extension the simulator does not have, and allows no
    landscape on a phone. A landscape iPad game that hung one on its window by
    hand had UIKit raise "Supported orientations has no common orientation with
    the application" out of -addSubview: every frame, and the game stopped.
    The stand-in is the Game Center one's shape: any way up, see-through, and
    an alert whose button is -mediaPickerDidCancel:. A view hung on the window
    by hand gets no -viewDidAppear:, so the view says when it reaches a window.
    """
    print("\nthe media picker says so, and cancels")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the picker class is substituted at the bind site",
          'if (strcmp(want, "MPMediaPickerController") == 0) want = "Ios32MediaPickerController";'
          in src, True)
    i = src.index("@implementation Ios32MediaPickerController")
    body = src[i:src.index("\n@end", i)]
    check("...it is the Game Center stand-in underneath (any way up, see-through, one notice)",
          "@interface Ios32MediaPickerController : Ios32GameCenterViewController {" in src, True)
    check("...its delegate is told that the person cancelled",
          "[self ios32SetDelegate:delegate finished:@selector(mediaPickerDidCancel:)];" in body,
          True)
    make = body[body.index("- (UIAlertController*)ios32MakeAlert {"):]
    make = make[:make.index("\n}\n")]
    check("...in an alert of its own whose one button goes back through the notice",
          (make.count("addAction:"), "[notice ios32Closed];" in make,
           re.search(r"\bself\b|_notice\b|_alert\b", make[make.index("handler:"):]) is None),
          (1, True, True))
    check("...which goes as the base's does", "ios32Unwind" in body, False)
    view = src[src.index("@implementation Ios32MediaPickerView"):]
    view = view[:view.index("\n@end")]
    check("...a view hung on a window by hand puts the notice up; a presented one waits",
          ("- (void)didMoveToWindow {" in view,
           "!ios32_picker.presentingViewController" in view,
           "[ios32_picker performSelector:@selector(ios32PutUpNotice)];" in view),
          (True, True, True))
    load = body[body.index("- (void)loadView {"):]
    load = load[:load.index("\n}\n")]
    check("...and the view takes no touches and is cut loose when the picker goes",
          ("view.userInteractionEnabled = NO;" in load,
           "view->ios32_picker = self;" in load,
           "((Ios32MediaPickerView*)view)->ios32_picker = nil;" in body),
          (True, True, True))
    gc = src[src.index("@implementation Ios32GameCenterViewController"):]
    gc = gc[:gc.index("\n@end")]
    appear = gc[gc.index("- (void)viewDidAppear:(BOOL)animated {"):]
    appear = appear[:appear.index("\n}\n")]
    check("...the base puts the notice up through the one method both ways reach",
          ("[self ios32PutUpNotice];" in appear, "- (void)ios32PutUpNotice {" in gc),
          (True, True))


@tier("anywhere")
def check_a_web_view_built_for_a_load_is_not_primed() -> None:
    """The guest's first page is not the primer's.

    A WKWebView that has never loaded anything has no JavaScript context, so
    the stand-in builds its view with an empty document and swallows that
    document's start and finish. -loadRequest: cleared _priming and then asked
    for the view -- and when that was the view's first build, the build set
    _priming again and started the primer, which the guest's load replaced at
    once. The guest's own page then started and finished under the flag:
    a PhoneGap shell loads www/index.html as its web view's first act and
    takes its splash down in webViewDidFinishLoad:, and the splash stayed on
    screen for good.
    """
    print("\na web view built for a load")
    src = read_source("core/src/bridge/objc_bridge.mm")
    impl = src[src.index("@implementation Ios32WebView"):]
    build = impl[impl.index("- (WKWebView*)ios32WebPrimed:(BOOL)prime {"):]
    build = build[:build.index("\n}\n")]
    check("a build for a load returns before the primer is started",
          build.index("if (!prime) return _web;")
          < build.index("_priming = YES;"), True)
    for name, head in (
            ("-loadRequest:", "- (void)loadRequest:(NSURLRequest*)request {"),
            ("-loadHTMLString:baseURL:",
             "- (void)loadHTMLString:(NSString*)html baseURL:(NSURL*)base {"),
            ("-loadData:MIMEType:textEncodingName:baseURL:",
             "- (void)loadData:(NSData*)data\n")):
        body = impl[impl.index(head):]
        body = body[:body.index("\n}\n")]
        check(f"{name} builds its view unprimed",
              "ios32WebForLoad]" in body and "ios32Web]" not in body, True)
    # Everything else still primes: a script asked of a view nobody has loaded
    # into would otherwise never be answered.
    check("...and a view built for anything else still is",
          "return [self ios32WebPrimed:YES];" in impl, True)


@tier("anywhere")
def check_a_file_page_reads_its_files() -> None:
    """A page loaded from a file may read the files beside it.

    UIWebView let a file: page XMLHttpRequest other file: URLs and the
    network. WKWebView refuses both unless the configuration says otherwise,
    and an Angular or Ionic shell fetches every template that way: one
    guest's Cordova page started, ran its scripts, and stayed white. The two
    switches go on the configuration before the view is made from it, since
    WKWebView copies the configuration when it is made.
    """
    print("\na page from a file")
    src = read_source("core/src/bridge/objc_bridge.mm")
    impl = src[src.index("@implementation Ios32WebView"):]
    build = impl[impl.index("- (WKWebView*)ios32WebPrimed:(BOOL)prime {"):]
    build = build[:build.index("\n}\n")]
    made = build.index("_web = [[WKWebView alloc]")
    for key in ("allowFileAccessFromFileURLs", "allowUniversalAccessFromFileURLs"):
        at = build.find(f'forKey:@"{key}"]')
        check(f"{key} is set before the view is made", 0 < at < made, True)


@tier("anywhere")
def check_a_freed_delegate_is_taken_off_its_web_view() -> None:
    """A guest instance freed while a web view names it its delegate is taken off.

    The delegate is assign, and a controller of the era let go of its web view
    in -dealloc without clearing it; on a phone the web view died with it. Here
    the handle table keeps the web view and its engine for the session, and a
    load still in flight told its failure to the freed controller.
    """
    print("\na freed delegate is taken off its web view")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void Ios32ForgetWebViewDelegate(const void* obj) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("each live web view naming the instance has its delegate cleared, on the main thread",
          ("if ([view delegate] == (id)obj) [view setDelegate:nil];" in fn,
           "dispatch_async(dispatch_get_main_queue(), forget);" in fn), (True, True))
    rec = src[src.index("void ObjCBridge::recycleInstance(const void* obj, size_t size) {"):]
    rec = rec[:rec.index("\n}\n")]
    check("...as the instance is recycled, beside its notification registrations",
          rec.index("Ios32ForgetWebViewDelegate(obj);") > rec.index("forgetRegistrationsOf(obj);"),
          True)


@tier("anywhere")
def check_a_web_request_carries_its_user_agent() -> None:
    """The delegate is handed the request UIWebView sent, header and all.

    An SDK learns the browser's user agent by loading "http://" into a
    UIWebView, reading User-Agent off the request its
    -webView:shouldStartLoadWithRequest: is handed, answering no, and turning
    the run loop until it has one. WebKit drops a web address with no host
    without asking, and the request a navigation action carries has no
    User-Agent yet; the run loop turned for ever inside a guest's launch.
    """
    print("\na web request carries its user agent")
    src = read_source("core/src/bridge/objc_bridge.mm")
    impl = src[src.index("@implementation Ios32WebView"):]
    load = impl[impl.index("- (void)loadRequest:(NSURLRequest*)request {"):]
    load = load[:load.index("\n}\n")]
    check("a hostless http(s) load is answered here, before WebKit is given it",
          load.index("!request.URL.host.length") < load.index("[web loadRequest:request];")
          and "[self ios32AnswerHostlessLoad:request];" in load, True)
    host = impl[impl.index("- (void)ios32AnswerHostlessLoad:(NSURLRequest*)request {"):]
    host = host[:host.index("\n}\n")]
    check("...asking the delegate, then failing the load as UIWebView did",
          ("[self ios32RequestAsUIWebViewSentIt:request]" in host,
           "code:NSURLErrorBadURL" in host,
           "dispatch_async(dispatch_get_main_queue()" in host),
          (True, True, True))
    ask = impl[impl.index("decidePolicyForNavigationAction:(WKNavigationAction*)action"):]
    ask = ask[:ask.index("\n}\n")]
    check("...and every request the delegate is asked about carries User-Agent",
          ("[self ios32RequestAsUIWebViewSentIt:action.request]" in ask,
           '[sent setValue:[self ios32Agent] forHTTPHeaderField:@"User-Agent"];' in impl),
          (True, True))


@tier("anywhere")
def check_a_page_in_a_file_is_shown_whatever_its_type() -> None:
    """The main frame's response from a file is allowed, whatever type WebKit gave it.

    A game's whole interface is a page in its bundle, under a name with no
    extension, loaded with -loadRequest: of a file URL. UIWebView read what
    the file held. WebKit takes a file's type from its extension, calls this
    one application/octet-stream, cannot show that, and -- with no
    -webView:decidePolicyForNavigationResponse:decisionHandler: to ask --
    fails the load with WebKitErrorDomain 102. The guest was told
    -webView:didFailLoadWithError: and, driven by what its page asks for,
    stayed on its first frame. Allowed, the bytes are read as the page they
    are.

    The stand-in is built for the device only, so this reads the source: the
    method is there, allows a main-frame file response before it looks at the
    type, and answers every other response as WebKit does unasked.
    """
    print("\na page in a file is shown whatever its type")
    src = read_source("core/src/bridge/objc_bridge.mm")
    impl = src[src.index("@implementation Ios32WebView"):]
    impl = impl[:impl.index("\n@end\n")]
    at = impl.find("decidePolicyForNavigationResponse:(WKNavigationResponse*)response")
    check("Ios32WebView is asked about a response", at >= 0, True)
    if at < 0:
        return
    ask = impl[at:]
    ask = ask[:ask.index("\n}\n")]
    check("...takes the handler WebKit hands it",
          "decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {" in ask, True)
    file_arm = ask.find("if (response.forMainFrame && response.response.URL.isFileURL) {")
    rest = ask.find("decide(response.canShowMIMEType ? WKNavigationResponsePolicyAllow")
    check("...allows the main frame's response from a file, before the type decides anything",
          (file_arm >= 0, rest > file_arm,
           "decide(WKNavigationResponsePolicyAllow);\n        return;" in ask[file_arm:rest]),
          (True, True, True))
    check("...and every other response is shown if it can be and turned away if not",
          ": WKNavigationResponsePolicyCancel);" in ask[rest:], True)
    check("...and each path through it answers once",
          (ask.count("decide("), ask.count("return;")), (2, 1))


@tier("anywhere")
def check_the_popover_is_rebuilt() -> None:
    """UIPopoverController is answered by a popover the phone will put up.

    UIKit raises in -initWithContentViewController: on anything but an iPad,
    and an iPad-only guest is told it is on one: three such guests each lost
    a screen to it.
    """
    print("\nthe popover is rebuilt")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the class is substituted at the bind site",
          'if (strcmp(want, "UIPopoverController") == 0) want = "Ios32PopoverController";'
          in src, True)
    # An appearance container, as the class it stands for was: a guest's
    # -appearanceWhenContainedIn: raised out of its launch without it.
    check("...and an appearance container, as UIPopoverController was",
          "NSObject <UIPopoverPresentationControllerDelegate, UIAppearanceContainer>"
          in src, True)
    body = src[src.index("@implementation Ios32PopoverController"):]
    body = body[:body.index("\n@end")]
    check("...presented as a popover from the bridge's window",
          ("_content.modalPresentationStyle = UIModalPresentationPopover;" in body,
           "UIViewController* presenter = Ios32HostPresenter();" in body),
          (True, True))
    check("...which stays a popover on a compact screen",
          body.count("return UIModalPresentationNone;"), 2)
    check("...and the delegate is asked, then told, about a tap outside",
          ("@selector(popoverControllerShouldDismissPopover:)" in body,
           "@selector(popoverControllerDidDismissPopover:)" in body),
          (True, True))
    # The hook that makes every other guest presentation full screen must see
    # the mark before it decides, or the popover comes up as the whole screen.
    hook = src[src.index("static dispatch_once_t present_once;"):]
    hook = hook[:hook.index("method_setImplementation(m, now);")]
    check("...and the presentation hook leaves it the popover it was made as",
          hook.index("objc_getAssociatedObject(shown, &kIos32PopoverContent)")
          < hook.index("Ios32PresentFullScreen(shown);"),
          True)


@tier("anywhere")
def check_a_film_of_the_31_era_plays_in_a_window_of_its_own() -> None:
    """A guest built for iPhone OS 3.1 or earlier gets the player's own window.

    That player had no -view. -play put the film full-screen in a window of
    MediaPlayer's own, over the app's, and the window was the second in
    -[UIApplication windows] and the key one while the film ran: an app laid
    its controls over the film by adding them there. With only the app's own
    window listed, one raised "index 1 beyond bounds [0 .. 0]" the moment its
    intro started.
    """
    print("\na film of the 3.1 era plays in a window of its own")
    src = read_source("core/src/bridge/objc_bridge.mm")
    up = src[src.index("- (void)ios32PutUpOwnWindow {"):]
    up = up[:up.index("\n}\n")]
    check("-play puts it up, only for a guest built before 3.2 with no view of its own placed",
          ("[self ios32PutUpOwnWindow];" in src[src.index("- (void)play {"):src.index("- (BOOL)ios32Ended")],
           "if (_ownWindow || (_view && _view.window)) return;" in up,
           "if (sdk >= 302) return;" in up), (True, True, True))
    check("...and a film that has not opened in five seconds ends with an error, its window with it",
          ("Ios32FilmAfter(self, 5, ^(Ios32MoviePlayer* film) {" in up,
           "if (film->_ownWindow == mine && film->_loadState == 0 && !film->_ended) {" in up,
           "[film ios32FinishWithReason:1];" in up), (True, True, True))
    check("...over the app's topmost window, the size of its world",
          ("for (void* w : bridge->guestWindows()) over = (UIWindow*)w;" in up,
           "[[UIWindow alloc] initWithFrame:over ? over.bounds : Ios32GuestScreenRect()]" in up,
           "bridge->putUpSystemWindow((void*)_ownWindow);" in up), (True, True, True))
    fin = src[src.index("- (void)ios32FinishWithReason:(NSInteger)reason {"):]
    fin = fin[:fin.index("\n}\n")]
    check("...and it comes down with the film, before anyone is told",
          fin.index("[self ios32TakeDownOwnWindow];") < fin.index("postNotificationName"), True)
    bridge = src[src.index("void ObjCBridge::putUpSystemWindow(void* window) {"):]
    bridge = bridge[:bridge.index("int ObjCBridge::registerGuestClasses")]
    url = src[src.index("static NSURL* Ios32MovieURL(NSURL* url) {"):]
    url = url[:url.index("\n}\n")]
    check("a film named by a bare path is read as the file it names, at init and when it is changed",
          ("!url.scheme.length && [url.path hasPrefix:@\"/\"]" in url,
           "[NSURL fileURLWithPath:url.path]" in url,
           src.count("[Ios32MovieURL(url) retain]") == 2), (True, True, True))
    check("the window is listed and key while it is up, and the old key window is key again after",
          ("adoptWindow(window);" in bridge,
           "key_before_system_window_ = key_window_;" in bridge,
           "key_window_ = window;" in bridge,
           "guest_windows_.erase(it);" in bridge,
           "? key_before_system_window_" in bridge), (True,) * 5)
    # A new UIWindow is hidden until it is shown, and nothing showed this one:
    # the film ran on its clock behind the app's own window and the screen
    # was black. Shown as it goes up, hidden as it comes down; never made key
    # in UIKit, the guest being answered from key_window_.
    up_sys = bridge[:bridge.index("void ObjCBridge::takeDownSystemWindow(void* window) {")]
    down_sys = bridge[bridge.index("void ObjCBridge::takeDownSystemWindow(void* window) {"):]
    check("...and shown as it goes up, as the system showed it, without being made key in UIKit",
          ("shown.hidden = NO;" in up_sys, "makeKeyAndVisible]" in up_sys,
           "w.hidden = YES;" in down_sys), (True, False, True))


@tier("anywhere")
def check_a_bare_film_starts_by_itself() -> None:
    """shouldAutoplay starts a bare player once its view is in a window.

    From iPhone OS 3.2 the player prepared itself and, told to play
    automatically (the default), started once it could with its view in a
    window. Only -prepareToPlay and the film controller's own view started it
    here, so a cocos2d game that put the bare player's view up and waited for
    the film's end before starting its director waited for good.
    """
    print("\na bare film starts by itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    due = src[src.index("- (BOOL)ios32AutoplayDue {"):]
    due = due[:due.index("\n}\n")]
    check("due when autoplay is on and the film has never been played, paused or stopped",
          "_shouldAutoplay && !_everPlayed && !_ended && _playbackState == 0" in due
          and "_view.window != nil" in due, True)
    go = src[src.index("- (void)ios32AutoplayIfDue {"):]
    go = go[:go.index("\n}\n")]
    check("...for a guest built for 3.2 or later, on the next turn and asked again then",
          ("Ios32GuestSdk() < 302" in go, "Ios32SayFromTheMainLoop(^{" in go,
           go.count("[self ios32AutoplayDue]") == 2), (True, True, True))
    check("...asked when the view reaches a window and when the film is ready",
          ("if (self.window) [ios32_player ios32SurfaceReachedWindow];" in src,
           src.count("[self ios32AutoplayIfDue];") >= 2), (True, True))


@tier("local")
def check_the_film_player_is_rebuilt() -> None:
    """MPMoviePlayerController still resolves and no longer shows a picture.

    Every call succeeds and the log of a run reads as a complete success:
    -initWithContentURL:, -view, -setFrame:, -addSubview:, -play, no error
    anywhere. What comes back from -view is a _MPMoviePlayerProxyView, which is
    what is left of the class after the implementation behind it was taken out.
    A film is a black rectangle for as long as it lasts, and nothing this side
    could ask would have told the difference -- the picture is the only
    evidence.

    Fifteen of the staged apps reach for the class, four of them among the ones
    reported black, so it is substituted at the bind site the way UIWebView is
    and rebuilt on AVPlayer. Compared exactly rather than by head and tail,
    because MPMoviePlayerViewController is a different class with a stand-in
    of its own.

    The notification names are read out of MediaPlayer rather than written down
    here, because what has to match is the string the guest's own import gave
    it; a constant spelled by hand would only look like it matched.
    """
    print("\nthe film player is rebuilt")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the class is substituted at the bind site",
          'if (strcmp(want, "MPMoviePlayerController") == 0) {' in src
          and 'want = "Ios32MoviePlayer";' in src, True)
    # The view-controller spelling is a different class and is not caught by
    # this comparison: it has a stand-in of its own.
    check("...and the view-controller spelling is not caught by it",
          'if (strcmp(want, "MPMoviePlayerController") == 0) {' in src
          and 'strncmp(want, "MPMoviePlayer"' not in src, True)
    # Its controller is the same proxy with a player that never loads.
    # GameSalad's iPad intro waits for the load-state notification before it
    # presents the controller, and sat on a white intro screen for good.
    vc = src[src.index("@implementation Ios32MoviePlayerViewController {"):]
    vc = vc[:vc.index("@end")]
    check("...and so is its view controller, on the same player",
          ('if (strcmp(want, "MPMoviePlayerViewController") == 0) {' in src,
           'want = "Ios32MoviePlayerViewController";' in src,
           "_moviePlayer = [[Ios32MoviePlayer alloc] initWithContentURL:url];" in vc,
           "- (id)moviePlayer { return _moviePlayer; }" in vc),
          (True, True, True, True))
    # The film starts when the view reaches a window, presented or placed --
    # a guest can put the view into its own window -- and only once.
    check("...which plays when its view reaches a window",
          ("[ios32_controller ios32ViewMovedToWindow:self.window];" in src,
           "if (!window || _autoplayed) return;" in vc,
           "if (![_moviePlayer ios32EverPlayed]) [_moviePlayer play];" in vc),
          (True, True, True))
    # Presented, it plays whatever shouldAutoplay says, as a device's did: one
    # game player turns autoplay off, presents the controller and waits for
    # the film's end without sending -play. Placed in a window by the guest,
    # it follows shouldAutoplay.
    shown = vc[vc.index("- (BOOL)ios32ShownByPresentation {"):]
    shown = shown[:shown.index("\n}\n")]
    moved = vc[vc.index("- (void)ios32ViewMovedToWindow:(UIWindow*)window {"):]
    moved = moved[:moved.index("\n}\n")]
    appeared = vc[vc.index("- (void)viewDidAppear:(BOOL)animated {"):]
    appeared = appeared[:appeared.index("\n}\n")]
    check("...whatever shouldAutoplay says when it is shown by presentation",
          ("return self.presentingViewController != nil || self.isBeingPresented;" in shown,
           "if (![self ios32ShownByPresentation] && ![_moviePlayer shouldAutoplay]) return;"
           in moved,
           "![_moviePlayer shouldAutoplay]) return;\n    _autoplayed = YES;" in moved),
          (True, True, True))
    check("...asked again once it has appeared, for a view in its window before it had a presenter",
          ("[super viewDidAppear:animated];" in appeared,
           "[self ios32ViewMovedToWindow:self.viewIfLoaded.window];" in appeared),
          (True, True))
    # And takes itself down at the end at once when it went up through
    # MediaPlayer's own call. GameSalad presents it as a plain modal and
    # dismisses it from its own observer, and a second dismissal would take
    # the intro controller under it down too -- so a plain modal is left to
    # the guest's handlers first.
    mv = src[src.index("static dispatch_once_t movie_once;"):]
    mv = mv[:mv.index("static dispatch_once_t xml_once;")]
    fin = vc[vc.index("- (void)ios32MovieFinished:"):]
    fin = fin[:fin.index("\n}\n")]
    check("...and leaves by itself at once only when MediaPlayer's call put it up",
          ("if (!ios32_presentedForMovie) {\n        [self ios32TakeDownIfLeftUp];\n"
           "        return;\n    }" in fin,
           "[by dismissViewControllerAnimated:YES completion:^{" in fin,
           "m->ios32_presentedForMovie = YES;" in mv,
           "m.modalPresentationStyle = UIModalPresentationFullScreen;" in mv,
           'sel_registerName("dismissMoviePlayerViewControllerAnimated")' in mv,
           "if (pwas) ((void (*)(id, SEL, id))pwas)(self, present, movie);" in mv),
          (True, True, True, True, True, True))
    # Not every guest takes a plain modal down, though. A guest (SDK 3.2)
    # can present its subclass with -presentModalViewController:animated:,
    # stop the film from its skip button, and have its handler only release
    # the controller; on its iPad the film went away, and here the black holder
    # stayed over the game, whose own view the presentation had taken out of
    # the window. A film that is over -- finished, or stopped quietly by a 3.2
    # guest -- and whose controller is still up after the guest's handlers is
    # taken down, and only then.
    stopped = vc[vc.index("- (void)ios32MovieStopped:"):]
    stopped = stopped[:stopped.index("\n}\n")]
    check("...a film that is over and left up by the guest is taken down",
          ('selector:@selector(ios32MovieStopped:)\n'
           '               name:Ios32MovieNotification("MPMoviePlayerPlaybackStateDidChangeNotification")\n'
           '             object:_moviePlayer];' in vc,
           "if ([_moviePlayer playbackState] != 0 || [_moviePlayer ios32Ended]) return;"
           in stopped,
           "[self ios32TakeDownIfLeftUp];" in stopped),
          (True, True, True))
    down = vc[vc.index("- (void)ios32TakeDownIfLeftUp {"):]
    down = down[:down.index("\n}\n")]
    again = vc[vc.index("- (void)ios32LookAgainIn:"):]
    again = again[:again.index("\n}\n")]
    # Half a second on, from the main queue: a guest's own dismissal has begun
    # by then, or waits in the modal queue, and either leaves it alone. The
    # film must still be stopped, and the session the same one.
    check("...after the guest's handlers, and only if nothing else is taking it down",
          ("if (_takeDownAsked || !bridge) return;" in down,
           "[self ios32LookAgainIn:NSEC_PER_SEC / 2 tries:8 bridge:bridge];" in down,
           "dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait), dispatch_get_main_queue(), ^{"
           in again,
           "ios32::ObjCBridge::live() == bridge && !bridge->isShutDown() &&" in again,
           "const bool leftUp = same && by && by.presentedViewController == self &&\n"
           "                            !self.isBeingDismissed && [_moviePlayer playbackState] == 0;"
           in again,
           "if (leftUp && !busy) {" in again,
           "[self retain];" in again and "[self release];" in again),
          (True, True, True, True, True, True, True))
    # And while the guest's own modal change is under way or queued, or this
    # one is still arriving -- a film that fails at once ends inside its own
    # presentation -- it is looked at again, a few times, rather than given up.
    check("...and a busy presenter is looked at again, a few times",
          ("const bool busy = leftUp && (self.isBeingPresented || self.presentedViewController ||\n"
           "                                     ios32::modalChangeUnderWay(by) ||\n"
           "                                     ios32::modalChangeWaiting(by));"
           in again,
           "if (busy && tries > 1) {\n"
           "            [self ios32LookAgainIn:NSEC_PER_SEC / 4 tries:tries - 1 bridge:bridge];"
           in again),
          (True, True))
    # And the view that comes back comes back upright. UIKit puts the
    # presenter's view back into the wrapper it lives in, and a guest's
    # window can be turned while the film is up and its EAGLView out of the
    # window: the empty wrapper -- a UITransitionView of UIKit's -- answered
    # every test for furniture the guest hung on its window and was given a
    # quarter turn, and the EAGLView came back into it 768x1024 in a 1024x768
    # window, its menu sideways in a portrait box. UIKit's containers are never
    # furniture. Where the view came back is said in the log.
    chrome = read_source("ios32/GuestChrome.swift")
    furniture = chrome[chrome.index("private static func furnitureToTurn("):]
    furniture = furniture[:furniture.index("\n    }\n")]
    check("...and the wrapper the presenter's view comes back into was never turned",
          ('if NSStringFromClass(type(of: v)) == "UITransitionView" { return false }'
           in furniture,
           furniture.index('if let root, root.isDescendant(of: v) { return false }')
           < furniture.index('"UITransitionView" { return false }'),
           '[by dismissViewControllerAnimated:YES completion:^{' in again,
           'Ios32SayHowAPresenterCameBack("the film\'s presenter view", by);' in again,
           'NSLog(@"ios32: %s came back as %s %@ bounds %@%s%@", what,' in src),
          (True, True, True, True, True))
    # The queue it asks is the one the guest's deprecated modal calls wait in.
    check("...asking the queue the guest's modal changes wait in",
          ("bool modalChangeWaiting(UIViewController* me) {\n"
           "    return [g_modal_queues[[NSValue valueWithNonretainedObject:me]] count] != 0;\n}"
           in src,
           "namespace ios32 {\nnamespace {\nbool modalChangeUnderWay(UIViewController* me);\n"
           "bool modalChangeWaiting(UIViewController* me);\n}  // namespace\n}  // namespace ios32"
           in src),
          (True, True))
    check("...the view is a layer-backed AVPlayerLayer",
          "+ (Class)layerClass { return [AVPlayerLayer class]; }" in src, True)
    check("...the notifications are read out of MediaPlayer, not spelled here",
          'dlsym(RTLD_DEFAULT, symbol)' in src
          and '"MPMoviePlayerPlaybackDidFinishNotification"' in src, True)
    # Ending the film is what the guest waits on; a player that never says so
    # leaves an app on its splash for good.
    # A guest can listen for MPMediaPlayback's prepared notification after
    # -prepareToPlay, and have only its handler show the film and the menu.
    check("...and when the film is prepared to play",
          '"MPMediaPlaybackIsPreparedToPlayDidChangeNotification")' in src, True)
    # A guest's skip can send -stop and then finish by hand, as an
    # app of 3.2 had to: that player never said "finished" for the app's own
    # -stop, and the 3.1 one, full-screen and gone once stopped, did. So did
    # 4.0's: a guest built against 4.2 can finish by hand only when
    # -systemVersion is "3.2", and wait for the finish everywhere else.
    stop = src[src.index("- (void)stop {"):]
    stop = stop[:stop.index("\n}\n")]
    gate = "if (sdk >= 302 && sdk < 400) {"
    check("...and an app's own -stop is a finish except for an app built for 3.2",
          ("const int sdk = Ios32GuestSdk();" in stop,
           gate in stop,
           gate in stop and stop.index(gate) < stop.index("[self ios32FinishWithReason:0];"),
           "Ios32GuestSdk() >= 302) {" in stop,
           "const long tenths = std::lround(ios32::guestLinkedSdkTold() * 10);" in src),
          (True, True, True, False, True))
    check("...and the guest is told when the film ends, and why",
          '"MPMoviePlayerPlaybackDidFinishReasonUserInfoKey"' in src
          and "[self ios32FinishWithReason:0];" in src
          and "[self ios32FinishWithReason:2];" in src, True)

    # The surface is counted out of the binaries rather than guessed at. Read
    # here rather than trusted: the whole point of the list is that it is
    # what such apps actually send.
    import subprocess
    bundles = [fixture("film_player"), fixture("second_film_player")]
    seen = set()
    for exe in bundles:
        if not exe.exists():
            continue
        out = subprocess.run(["strings", str(exe)], capture_output=True,
                             text=True).stdout.split("\n")
        seen.update(out)
    if seen:
        # A substring rather than a whole line: the class name reaches the
        # binary as the literal of an NSStringFromClass-style lookup in some
        # of these, so it does not stand alone on a line of its own.
        check("apps that play films really do reach for the class",
              any("MPMoviePlayerController" in line for line in seen), True)
        for sel in ("initWithContentURL:", "setScalingMode:"):
            check(f"...and really do send {sel}", sel in seen, True)


@tier("mac")
def check_the_preload_notification_is_its_own_name() -> None:
    """iPhone OS 3.1's preload notification is the string of its own name, written down.

    MPMoviePlayerContentPreloadDidFinishNotification is what an app written for 3.1 waits for
    before it plays a film, and the film stand-in posts it when the film is ready, beside the load
    state's. The stand-in and the bind of a guest's import of it read it out of MediaPlayer with
    dlsym, as they read the player's other names, and fell back to the name itself where
    MediaPlayer had none -- and no MediaPlayer of today has one: MPMediaPlayback.h mentions it only
    as what the prepared notification supersedes, and the SDK's MediaPlayer.tbd does not export
    it, though it exports the load state's. So what every guest was given is the name, and the
    name is what is written now, in both places, without asking MediaPlayer for a symbol no header
    declares.

    Held by its text, and by the SDK: no framework here or on a device has the constant to compare
    with, and the post is the phone's own UIKit code, which a Mac does not build.
    """
    print("\nthe preload notification is its own name")
    sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True,
                         text=True)
    check("the iOS SDK is here", sdk.returncode, 0)
    tbd = (Path(sdk.stdout.strip()) / "System/Library/Frameworks/MediaPlayer.framework/"
           "MediaPlayer.tbd").read_text()
    exported = set(re.findall(r"_MPMovie\w+", tbd))
    check("today's MediaPlayer exports the load state's notification and not the preload one",
          ("_MPMoviePlayerLoadStateDidChangeNotification" in exported,
           "_MPMoviePlayerContentPreloadDidFinishNotification" in exported),
          (True, False))
    name = '@"MPMoviePlayerContentPreloadDidFinishNotification"'
    src = read_source("core/src/bridge/objc_bridge.mm")
    bind = src[src.index('{"_MPMoviePlayerContentPreloadDidFinishNotification",'):]
    bind = bind[:bind.index("}},")]
    check("the bind answers the guest's import with the name, on every platform",
          (f"return {name};" in bind, "Ios32MovieNotification" in bind, "#if" in bind),
          (True, False, False))
    ready = src[src.index("    // And the one an app written for iPhone OS 3.1 waits for. Spelled here"):]
    ready = ready[:ready.index("object:self];")]
    check("...and the stand-in posts the same string when the film is ready",
          (f"postNotificationName:{name}" in ready, "Ios32MovieNotification" in ready),
          (True, False))


@tier("mac")
def check_a_presenters_turn_is_put_back_after_the_presentation() -> None:
    """A view the guest turned keeps its quarter turn across a presentation over it.

    A guest that turns its own view -- a quarter rotation and bounds the long
    side across, in an upright window -- may have a screen presented over that
    view's controller. Today's UIKit takes the presenter's view out of the
    window and at the dismissal puts it back level, at the upright shape of
    what holds it. A Unity 3 game turns its GL view while its opening film is
    up; after the film its 960x640 drawable was squeezed into an upright
    320x480 view, the picture on its side and the buttons out from under it.

    The view's shape is kept as the presentation is recorded and followed
    through the guest's own sets, and put back once the presentation is gone
    where the loss is that one. Which views is asked of **m32run
    --presenter-turn**; IOS32_KEEP_PRESENTER_TURN=0 puts nothing back.
    """
    print("\na presenter's turn is put back after the presentation")
    import os
    quarter, other, level = "0,1,-1,0", "0,-1,1,0", "1,0,0,1"
    asked = [
        f"{quarter}/480x320={level}/320x480",       # the loss: level, the bounds transposed
        f"{other}/1024x768={level}/768x1024",       # the other quarter, an iPad
        f"{quarter}/480x320={level}/320x480/set",   # the guest has set it since
        f"{quarter}/480x320={quarter}/480x320",     # still turned
        f"{quarter}/480x320={level}/480x320",       # unturned with its bounds left: the settle's
        f"{quarter}/480x320={level}/300x400",       # another shape
        f"{level}/320x480={level}/320x480",         # never turned
        f"{level}/480x320={level}/320x480",         # level before as well
        f"0.7071,0.7071,-0.7071,0.7071/480x320={level}/320x480",  # a slant, no quarter turn
        f"{quarter}/480x480={level}/480x480",       # square
        f"{quarter}/480x320={other}/480x320",       # turned the other way since
        f"{quarter}/480x320={quarter}/320x480",     # given back already, and sized once more by UIKit
        f"{quarter}/480x320={quarter}/320x480/set",
    ]
    r = subprocess.run([str(M32RUN), "--presenter-turn", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such question, and nothing was put back.
    check("a quarter turn that came back level with its bounds transposed is put back; nothing else",
          [got.get(a) for a in asked], ["put back", "put back"] + ["left"] * 9 + ["put back", "left"])
    env = dict(os.environ, IOS32_KEEP_PRESENTER_TURN="0")
    r = subprocess.run([str(M32RUN), "--presenter-turn", asked[0]],
                       capture_output=True, text=True, timeout=30, env=env)
    check("...and IOS32_KEEP_PRESENTER_TURN=0 puts nothing back, as before",
          r.stdout.strip().split("\t")[-1], "left")

    src = read_source("core/src/bridge/objc_bridge.mm")

    def body(first: str) -> str:
        at = src.find(first)
        return src[at:src.index("\n}\n", at)] if at >= 0 else ""

    mark = body("static void Ios32MarkGuestPresented(UIViewController* shown, "
                "UIViewController* presenter,")
    keep = body("static void Ios32KeepPresentersTurn(UIViewController* shown, "
                "UIViewController* presenter) {")
    read = body("static void Ios32ReadPresentersView(Ios32PresenterTurn* kept) {")
    check("the presenter's view is kept as a presentation of the guest's is recorded, once",
          ("Ios32KeepPresentersTurn(shown, presenter);" in mark,
           "UIView* view = presenter.viewIfLoaded;" in keep,
           "if (kept && objc_loadWeak(&kept->ios32_shown) == shown) return;" in keep,
           "Ios32ReadPresentersView(kept);" in keep,
           "kept->ios32_transform = view.transform;" in read,
           "kept->ios32_size = view.bounds.size;" in read,
           "kept->ios32_centre = view.center;" in read),
          (True, True, True, True, True, True, True))
    check("...held weakly, by the view and by what is presented",
          ("objc_storeWeak(&kept->ios32_view, view);" in keep,
           "objc_storeWeak(&kept->ios32_shown, shown);" in keep,
           "objc_setAssociatedObject(view, &kIos32PresenterTurnOfView, kept," in keep,
           "objc_setAssociatedObject(shown, &kIos32PresenterTurnOfShown, kept," in keep),
          (True, True, True, True))
    # How a change of the guest's own is told from UIKit's: the guest's sends
    # cross the bridge, and what is kept is read again after each.
    sets = body("static void Ios32GuestSetAPresentersView(id receiver) {")
    send = src[src.find("// The guest's own word on the shape of a view one of its screens is"):]
    send = send[:send.find("// A geometry with NaN in it")]
    check("what is kept follows the guest's own sets of the view's shape",
          ("g_ios32_presenter_turns.load(std::memory_order_relaxed) > 0 &&" in send,
           all(f'strcmp(sel_name, "{s}") == 0' in send
               for s in ("setTransform:", "setBounds:", "setFrame:", "setCenter:")),
           'classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {' in send,
           "Ios32GuestSetAPresentersView((id)receiver);" in send,
           "kept->ios32_guestSetIt = YES;" in sets,
           sets.find("dispatch_async(dispatch_get_main_queue(), ^{")
           < sets.find("Ios32ReadPresentersView(kept);"),
           "kept->ios32_guestSetIt = NO;" in read),
          (True, True, True, True, True, True, True))
    watch = body("static void Ios32WatchPresentersTurn(UIViewController* asked) {")
    look = body("static void Ios32LookForPresentersTurn(Ios32PresenterTurn* kept, "
                "ios32::ObjCBridge* bridge,")
    hooks = src[src.find("static dispatch_once_t dismiss_once;"):]
    hooks = hooks[:hooks.find("static dispatch_once_t no_turn_once;")]
    # Of the controller the dismissal goes to, which is the one asked unless
    # a screen of the host's it presented is up on the host's side; see
    # check_a_moved_screen_is_taken_down_where_it_is.
    check("a dismissal by either of UIViewController's methods has the view looked at again",
          ("SEL sel = @selector(dismissViewControllerAnimated:completion:);" in hooks,
           'SEL old_sel = sel_registerName("dismissModalViewControllerAnimated:");' in hooks,
           hooks.count("Ios32WatchPresentersTurn(to);") == 2,
           0 <= hooks.find("Ios32WatchPresentersTurn(to);")
           < hooks.find("((void (*)(id, SEL, BOOL, id))was)(to, sel, animated, done);"),
           "UIViewController* shown = asked.presentedViewController ?: asked;" in watch,
           "if (!kept || kept->ios32_watching) return;" in watch,
           "Ios32LookForPresentersTurn(kept, bridge, 100);" in watch),
          (True, True, True, True, True, True, True))
    check("...once the presentation is gone, and not after the session",
          ("dispatch_after(dispatch_time(DISPATCH_TIME_NOW, tries == 100 ? 0 : NSEC_PER_SEC / 20)," in look,
           "ios32::ObjCBridge::live() == bridge && !bridge->isShutDown() &&" in look,
           "const bool up = shown && (shown.presentingViewController != nil ||" in look,
           "if (same && view && up && tries > 1) {" in look,
           "if (same && view && !up) Ios32PutBackPresentersTurn(kept, view, shown, false);" in look),
          (True, True, True, True, True))
    back = body("static void Ios32PutBackPresentersTurn(Ios32PresenterTurn* kept, UIView* view,")
    check("the turn, the bounds and the centre are put back where the judgement says so",
          ("const bool back = ios32::aPresentersTurnIsPutBack(" in back,
           "has.width, has.height, kept->ios32_guestSetIt);" in back,
           back.find("if (back) {") < back.find("view.transform = was;")
           < back.find("view.bounds = CGRectMake(bounds.origin.x, bounds.origin.y, had.width, "
                       "had.height);")
           < back.find("view.center = kept->ios32_centre;"),
           0 < back.find("objc_setAssociatedObject(view, &kIos32PresenterTurnOfView, nil,")
           < back.find("view.transform = was;")),
          (True, True, True, True))
    # And a crawl can see it: the film's normal end says where the presenter's
    # view came back, as only a film taken down did, and the put-back says so.
    fin = body("- (void)ios32MovieFinished:(NSNotification*)note {")
    check("where the presenter's view came back is said at a film's normal end too",
          ('Ios32SayHowAPresenterCameBack("the film\'s presenter view", by);' in fin,
           'NSLog(@"ios32: put the guest\'s quarter turn back on %s, which came back level "'
           in back),
          (True, True))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says", "- `IOS32_KEEP_PRESENTER_TURN=0` leaves" in doc,
          True)


_BACK_TO_A_TURNED_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_the_view_a_page_went_over_comes_back_turned: what is kept of a presenter's view, and what a
// view's going does to its window, cut out of core/src/bridge/objc_bridge as they stand.
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

@interface PlainWindow : UIView
@property(nonatomic, assign) UIViewController* rootViewController;
@end
@implementation PlainWindow
@end
@interface UIView (InPlain)
@property(nonatomic, readonly) PlainWindow* plainWindow;
@end
@implementation UIView (InPlain)
- (PlainWindow*)plainWindow {
    UIView* v = self;
    while (v && ![v isKindOfClass:PlainWindow.class]) v = v.superview;
    return (PlainWindow*)v;
}
@end
#define NSLog(...) ((void)0)
extern "C" id objc_loadWeak(id*);
extern "C" id objc_storeWeak(id*, id);
static int g_placed;
namespace ios32 {
struct ObjCBridge {
    std::vector<void*> windows;
    static ObjCBridge* live() {
        static ObjCBridge b;
        return &b;
    }
    bool isShutDown() { return false; }
    bool isDead() { return false; }
    const std::vector<void*>& guestWindows() { return windows; }
    void controllersAreMoved(void*) {}
    bool quietDisappearance() { return false; }
    void setQuietDisappearance(bool) {}
    void aViewIsTakenOut(void*) {}
    void forgetWhoWent() {}
    bool heardItGo(const void*) { return true; }
};
static double guestLinkedSdkTold() { return 4.3; }
static void Ios32AGuestTurnsAView(PlainWindow* w) { g_placed += w != nil; }
//@@RULE@@
}  // namespace ios32
using namespace ios32;
static void Ios32TakesTheTransitionOut(UIView*) {}

//@@CUT@@

// A page as UIKit has it while it is up and while it goes.
@interface Shown : UIViewController
@property(nonatomic, retain) UIViewController* by;
@property(nonatomic) BOOL going;
@end
@implementation Shown
- (UIViewController*)presentingViewController {
    return self.by;
}
- (BOOL)isBeingDismissed {
    return self.going;
}
@end

static void turn(double seconds) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}
static std::string place(UIView* v) {
    char out[96];
    const CGAffineTransform t = v.transform;
    snprintf(out, sizeof out, "%.0fx%.0f [%.0f %.0f %.0f %.0f] about %.0f,%.0f", v.bounds.size.width,
             v.bounds.size.height, t.a + 0.0, t.b + 0.0, t.c + 0.0, t.d + 0.0, v.center.x, v.center.y);
    return out;
}
// UIKit's: level, or as it is, at the size of what holds it.
static void size(UIView* v, bool level) {
    if (level) v.transform = CGAffineTransformIdentity;
    v.bounds = CGRectMake(0, 0, 320, 568);
    v.center = CGPointMake(160, 284);
}

int main() {
    @autoreleasepool {
        ObjCBridge* const b = ObjCBridge::live();
        PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        b->windows.push_back((void*)w);
        for (const bool guest_set : {false, true}) {
            const char* const who = guest_set ? "the guest's meanwhile" : "a page's in a holder";
            UIViewController* const page = [[UIViewController alloc] init];
            UITabBarController* const tabs = [[UITabBarController alloc] init];
            tabs.viewControllers = @[ [[UINavigationController alloc] initWithRootViewController:page] ];
            UIView* const v = tabs.view;
            v.transform = CGAffineTransformMakeRotation(-M_PI_2);
            v.bounds = CGRectMake(0, 0, 568, 320);
            v.center = CGPointMake(160, 284);
            [w addSubview:v];
            Shown* const shown = [[Shown alloc] init];
            shown.by = tabs;
            Ios32KeepPresentersTurn(shown, page);
            size(v, true);
            [v removeFromSuperview];
            Ios32WatchPresentersTurn(shown);
            turn(0.08);
            printf("%s, the page up: %s\n", who, place(v).c_str());
            shown.going = YES;
            turn(0.08);
            printf("%s, going and the view not back: %s\n", who, place(v).c_str());
            [w addSubview:v];
            g_placed = 0;
            turn(0.08);
            printf("%s, going: %s, window placed %d\n", who, place(v).c_str(), g_placed);
            if (guest_set) {
                size(v, true);
                Ios32GuestSetAPresentersView(v);
                turn(0.02);
            } else {
                size(v, false);
            }
            shown.going = NO;
            shown.by = nil;
            turn(0.08);
            printf("%s, gone: %s\n", who, place(v).c_str());
            size(v, true);
            turn(0.08);
            printf("%s, let go of: %s\n", who, place(v).c_str());
            [v removeFromSuperview];
        }
        // Views taken out of it.
        UIView* const straight = [[UIView alloc] initWithFrame:w.bounds];
        UIView* const deep = [[UIView alloc] initWithFrame:w.bounds];
        UIView* const turned = [[UIView alloc] initWithFrame:w.bounds];
        turned.transform = CGAffineTransformMakeRotation(M_PI_2);
        [w addSubview:straight];
        [straight addSubview:deep];
        [straight addSubview:turned];
        auto taken = ^(const char* what, UIView* v, const char* sel) {
            g_placed = 0;
            { GuestMovesARoot m(*b, v, sel, nil); }
            printf("%s: window placed %d\n", what, g_placed);
        };
        taken("a turned view goes", turned, "removeFromSuperview");
        taken("one straight in the window goes", straight, "removeFromSuperview");
        taken("a level one deeper in it goes", deep, "removeFromSuperview");
        taken("another send to the turned one", turned, "setNeedsDisplay");
        b->windows.clear();
        taken("one of a window of the launcher's goes", turned, "removeFromSuperview");
        [turned removeFromSuperview];
        taken("one in no window goes", turned, "removeFromSuperview");
    }
    return 0;
}
"""


@tier("mac")
def check_the_view_a_page_went_over_comes_back_turned() -> None:
    """The view UIKit takes away under a page is the outermost controller's, and it comes back turned.

    A game in a navigation controller had its page present a sign-in page. What was kept was the page's
    view, which nothing had touched; the navigation controller's came back level, and the menu lay on its
    side. An iPhone 5 has it turned behind the page as that goes down (fw.back.* in tools/devprobe). And a
    window turned back for a view that has gone is placed again. The code is cut out as it stands and run
    on Mac Catalyst's UIKit, with controllers that say of a presentation what UIKit's say.
    """
    print("\nthe view a page went over comes back turned")
    src = read_source("core/src/bridge/objc_bridge.mm")
    kept = src[src.index("@interface Ios32PresenterTurn : NSObject {"):
               src.index("// The view a controller's view is in, as an app is told by -superview")]
    cut = kept + _part(src, "struct GuestMovesARoot {", "\n};\n") + "\n};\n"
    cut = re.sub(r"\.window\b", ".plainWindow", cut).replace("UIWindow", "PlainWindow")
    rule = _part(src, "bool aPresentersTurnIsPutBack(", "\n}\n") + "\n}\n"
    error, answers = _catalyst_run(_BACK_TO_A_TURNED_DRIVER.replace("//@@CUT@@", cut).replace("//@@RULE@@", rule),
                                   "back_to_a_turned")
    said = dict(answers)
    check("what is kept of a presenter's view builds and runs with Mac Catalyst's UIKit", error, "")
    turned, level = "568x320 [0 -1 1 0] about 160,284", "320x568 [1 0 0 1] about 160,284"
    # Before: level to the end, since the page's own view was the one kept.
    check("the holder's view is left while the page is up, turned as the page goes and at the end of it",
          [said.get(f"a page's in a holder, {k}") for k in
           ("the page up", "going and the view not back", "going", "gone", "let go of")],
          [level, level, f"{turned}, window placed 1", turned, level])
    check("...and what the guest made of it meanwhile stands",
          said.get("the guest's meanwhile, gone"), level)
    check("a window is placed again as the guest takes out a view that may have decided its turn",
          [said.get(k) for k in ("a turned view goes", "one straight in the window goes", "a level one deeper in it goes",
                                 "another send to the turned one", "one of a window of the launcher's goes",
                                 "one in no window goes")],
          ["window placed 1"] * 2 + ["window placed 0"] * 4)


@tier("anywhere")
def check_game_center_setup() -> None:
    """The setters a leaderboard is configured with, before it is presented.

    Game Center is answered here by one stand-in controller putting up a
    message that says it is not available, and that is the honest answer: the
    service behind it is gone. But a stand-in only gets to say so if the guest
    can finish setting it up, and the setup comes first --
    -[GKLeaderboardViewController setCategory:] is sent before
    -presentModalViewController: in every app that uses one.

    A selector the class does not answer is one the send fails on -- `unknown
    selector -[Ios32GameCenterViewController setCategory:]` -- and what a
    person sees is a Game Center button that does nothing at all. Kept and not
    acted on: there is no board behind the message for the category to be the
    wrong one.
    """
    print("\nGame Center setup")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the leaderboard's category is taken", "- (void)setCategory:(NSString*)category {" in src
          and "- (NSString*)category { return _category; }" in src, True)
    check("...and its time scope", "- (void)setTimeScope:(NSInteger)scope { _timeScope = scope; }"
          in src and "- (NSInteger)timeScope { return _timeScope; }" in src, True)
    # Both delegates still reach the one funnel that decides which of the two
    # screens was asked for.
    check("...and the two delegates still name the two finish callbacks",
          "finished:@selector(leaderboardViewControllerDidFinish:)" in src
          and "finished:@selector(achievementViewControllerDidFinish:)" in src,
          True)


@tier("anywhere")
def check_a_layout_guide_is_a_view_as_on_ios7() -> None:
    """-topLayoutGuide and -bottomLayoutGuide answer the guest a hidden view in the controller's view.

    iOS 7's _UILayoutGuide was a UIView; today's _UILayoutSpacer is not, so
    Masonry's [self.topLayoutGuide mas_bottom] stopped a guest's view on an
    unknown selector.
    """
    print("\na layout guide is a view, as on iOS 7")
    src = read_source("core/src/bridge/objc_bridge.mm")
    cls = src[src.index("@interface Ios32LayoutGuideView : UIView <UILayoutSupport> {"):]
    cls = cls[:cls.index("#if TARGET_OS_IPHONE\n// iAd's banner")]
    check("the stand-in is a hidden view in the controller's view, pinned to the edge and to the real guide",
          ("return ios32_real ? ios32_real.length : self.bounds.size.height;" in cls,
           "g.hidden = YES;" in cls,
           "[v insertSubview:g atIndex:0];" in cls,
           "[g.bottomAnchor constraintEqualToAnchor:real.bottomAnchor]" in cls,
           "[g.topAnchor constraintEqualToAnchor:real.topAnchor]" in cls,
           "if (had && had.superview == v) return had;" in cls,
           "autorelease" in cls),
          (True, True, True, True, True, True, False))
    arm = src[src.index("    // A controller's layout guides, as the views they were when the guest was"):]
    arm = arm[:arm.index("    // Fast enumeration. The guest hands over")]
    check("...answered for the guest's sends to a controller, on the main thread",
          ('strcmp(sel_name, "topLayoutGuide") == 0 ||' in arm,
           'strcmp(sel_name, "bottomLayoutGuide") == 0) &&' in arm,
           'classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIViewController"))' in arm,
           "returnToGuest(interpreter, handleFor((void*)g));" in arm),
          (True, True, True, True))


@tier("mac")
def check_a_page_keeps_its_web_sql() -> None:
    """window.openDatabase exists in a web view, and keeps what it is given.

    UIWebView had Web SQL and WebKit has since removed it, so in the WKWebView
    the stand-in is built on window.openDatabase was undefined. A guest that
    keeps its page in a database threw at its first line about it, and the
    script stopped before scheduling the page after the title.

    The web view installs ios32::webSqlScript() in every frame and answers it
    through prompt(); m32run --websql-js runs that same script in
    JavaScriptCore with prompt() wired to the same answerer, so what a page
    sees is run here rather than read. Two runs over one directory, the second
    seeing what the first committed.
    """
    print("\na page keeps its web SQL")
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    check("the web view installs the script at document start, in every frame",
          "initWithSource:@(ios32::webSqlScript().c_str())\n"
          "           injectionTime:WKUserScriptInjectionTimeAtDocumentStart\n"
          "        forMainFrameOnly:NO]" in bridge, True)
    panel = bridge[bridge.index("runJavaScriptTextInputPanelWithPrompt:(NSString*)prompt"):]
    panel = panel[:panel.index("@end")]
    check("...and answers its prompt before any panel is shown, for the frame's origin",
          (panel.index("ios32::webSqlAnswer(origin") < panel.index("Ios32HostPresenter()"),
           "frame.securityOrigin" in panel), (True, True))
    check("...in the guest's Library, where UIWebView kept them, closed between guests",
          ('setWebSqlDirectory([library stringByAppendingPathComponent:@"WebKit/Databases"]' in bridge,
           'setWebSqlDirectory("");' in bridge), (True, True))
    script = bridge[bridge.index("std::string webSqlScript() {"):]
    check("...and the script leaves a page's own openDatabase alone",
          "if (typeof window === 'undefined' || window.openDatabase) return;" in script, True)

    first = r'''var log = function (s) { report(String(s)); };
var db = openDatabase('OUAADB', '1.0', 'OUAA Saved Data', 100000);
log('opened at ' + db.version);
var scene = '';
db.transaction(function (tx) {
  tx.executeSql('CREATE TABLE IF NOT EXISTS page_settings(id INTEGER NOT NULL PRIMARY KEY, fname TEXT NOT NULL,val TEXT NOT NULL);', [], function (t, r) { log('created, ' + r.rowsAffected + ' affected'); });
  tx.executeSql('SELECT * FROM page_settings;', [], function (t, r) { log('rows ' + r.rows.length); });
});
log('queued, nothing run yet');
setTimeout(function () { log('a timer of the script'); }, 0);
db.transaction(function (tx) {
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', ['1', 'Color', 'red'], function (t, r) { log('insert id ' + r.insertId + ', ' + r.rowsAffected + ' affected'); });
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', ['2', 'Scene', 'index-ipad.html']);
}, function (e) { log('insert failed ' + e.code + ' ' + e.message); }, function () { log('inserts committed'); });
db.transaction(function (tx) {
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', ['1', 'Color', 'blue']);
}, function (e) { log('duplicate, no error callback: ' + e.code); });
db.transaction(function (tx) {
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', [3, 'Extra', 'x']);
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', [1, 'Color', 'green'], null, function (t, e) { log('error callback ' + e.code + ', returns false'); return false; });
}, function (e) { log('unexpected ' + e.message); }, function () { log('carried on past a handled error'); });
db.transaction(function (tx) {
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', [4, 'Gone', 'y']);
  tx.executeSql('INSERT INTO page_settings(id, fname, val) VALUES (?, ?, ?)', [1, 'Color', 'green'], null, function (t, e) { log('error callback returns true'); return true; });
}, function (e) { log('rolled back: ' + e.code + ' ' + e.message); });
db.transaction(function (tx) {
  tx.executeSql('SELECT * FROM first_seen', [], null, function (t, e) { t.executeSql('CREATE TABLE first_seen (a)'); });
});
db.transaction(function (tx) { tx.executeSql('SELECT * FROM first_seen', [], function () { log('a table made by an error callback that returns nothing is there'); }); });
db.readTransaction(function (tx) {
  tx.executeSql('SELECT fname, val FROM page_settings ORDER BY id', [], function (t, r) {
    var out = [];
    for (var i = 0; i < r.rows.length; ++i) out.push(r.rows.item(i).fname + '=' + r.rows.item(i).val);
    log('rows ' + out.join(','));
    try { log('insertId ' + r.insertId); } catch (e) { log('insertId throws ' + e.name); }
    try { log('past the end ' + r.rows.item(99)); } catch (e) { log('past the end throws ' + e.name); }
  });
  tx.executeSql('DELETE FROM page_settings', [], null, function (t, e) { log('read-only refused ' + e.code); return false; });
});
db.transaction(function (tx) { tx.executeSql('SELEC nonsense', [], null, function (t, e) { log('syntax ' + e.code); return false; }); });
db.transaction(function (tx) { tx.executeSql('SELECT ?', [], null, function (t, e) { log('arguments ' + e.code); return false; }); });
db.transaction(function (tx) { tx.executeSql('SELECT 1; SELECT 2', [], null, function (t, e) { log('two statements ' + e.code); return false; }); });
var held;
db.transaction(function (tx) { held = tx; }, null, function () {
  try { held.executeSql('SELECT 1'); log('a finished transaction ran a statement'); } catch (e) { log('a finished transaction refuses: ' + e.name); }
});
db.transaction(function (tx) {
  tx.executeSql('SELECT typeof(?) AS a, typeof(?) AS b, typeof(?) AS c, ? AS d, ? AS e', [1, 'x', null, true, 2.5], function (t, r) {
    var o = r.rows.item(0); log('types ' + o.a + ' ' + o.b + ' ' + o.c + ' ' + o.d + ' ' + o.e);
  });
});
db.transaction(function (tx) { tx.executeSql('SELECT 1', [], function () { throw new Error('boom'); }); }, function (e) { log('a throwing callback fails it: ' + e.code); });
db.transaction(function (tx) {
  tx.executeSql('SELECT 1 AS one', [], function (t, r) {
    t.executeSql('SELECT ? + 1 AS two', [r.rows.item(0).one], function (t2, r2) { log('nested ' + r2.rows.item(0).two); });
  });
});
db.changeVersion('1.0', '2.0', function (tx) { tx.executeSql('CREATE TABLE t2 (a)'); }, function (e) { log('changeVersion failed ' + e.message); }, function () {
  log('changed to ' + db.version);
  try { openDatabase('OUAADB', '1.0', '', 0); log('opened at the old version'); } catch (e) { log('old version refused: ' + e.name + ' ' + e.message); }
  log('any version gives ' + openDatabase('OUAADB', '', '', 0).version);
});
db.changeVersion('1.0', '3.0', null, function (e) { log('stale changeVersion ' + e.code); });
var made = openDatabase('Fresh', '1.0', '', 0, function (d) { log('creation callback, version ' + JSON.stringify(d.version)); });
log('made with a callback, version ' + JSON.stringify(made.version));
try { db.transaction(); } catch (e) { log('no callback: ' + e.name); }
'''
    second = r'''var again = openDatabase('OUAADB', '2.0', '', 0);
again.readTransaction(function (tx) {
  tx.executeSql('SELECT fname, val FROM page_settings ORDER BY id', [], function (t, r) {
    var out = []; for (var i = 0; i < r.rows.length; ++i) out.push(r.rows.item(i).fname + '=' + r.rows.item(i).val);
    report('kept ' + out.join(','));
  });
});
var made2 = openDatabase('Fresh', '', '', 0, function () { report('creation callback again'); });
report('Fresh reopened at ' + JSON.stringify(made2.version));
'''
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "first.js").write_text(first)
        (t / "second.js").write_text(second)
        runs = []
        for js in ("first.js", "second.js"):
            r = subprocess.run([str(M32RUN), "--websql-js", str(t / "db"), str(t / js)],
                               capture_output=True, text=True)
            runs.append(r.stdout.splitlines())
        made = sorted(p.relative_to(t / "db").as_posix() for p in (t / "db").rglob("*.db"))
        raw = subprocess.run([str(M32RUN), "--websql", str(t / "raw"), "http_example.com_0",
                              '{"op":"open","name":"a/b","version":"1"}',
                              '{"op":"exec","db":1,"sql":"SELECT 1 AS x, NULL AS y, \'z\' AS w","args":[]}',
                              '{"op":"exec","db":7,"sql":"SELECT 1","args":[]}',
                              '{"op":"exec","db":null,"sql":"SELECT 1","readonly":null}'],
                             capture_output=True, text=True).stdout.splitlines()
        raw_files = sorted(p.relative_to(t / "raw").as_posix() for p in (t / "raw").rglob("*.db"))
    a, b = runs
    check("openDatabase answers at once, with the version asked for",
          a[:2], ["opened at 1.0", "queued, nothing run yet"])
    check("...a new database with a creation callback starts unversioned, and is not refused",
          (a[2], 'creation callback, version ""' in a), ('made with a callback, version ""', True))
    check("...and a transaction without a callback is a TypeError", a[3], "no callback: TypeError")
    check("statements run after the script and the timers it set, their callbacks in order",
          [x for x in a if x.startswith(("a timer", "created", "rows 0"))],
          ["a timer of the script", "created, 0 affected", "rows 0"])
    check("an insert has an id, and the transaction commits",
          [x for x in a if x.startswith(("insert id", "inserts committed"))],
          ["insert id 1, 1 affected", "inserts committed"])
    check("a failed statement with no error callback rolls back with its own error",
          "duplicate, no error callback: 6" in a, True)
    check("...an error callback that returns false carries on",
          ("error callback 6, returns false" in a, "carried on past a handled error" in a), (True, True))
    check("...and so does one that returns nothing, as on an iPhone 5",
          "a table made by an error callback that returns nothing is there" in a, True)
    check("...while one that returns true rolls back",
          "rolled back: 0 the statement callback raised an exception or statement error callback did not return false" in a,
          True)
    check("what was rolled back is gone and what was committed is there",
          "rows Color=red,Scene=index-ipad.html,Extra=x" in a, True)
    check("insertId throws for a select, and so does a row past the end",
          ("insertId throws InvalidAccessError" in a, "past the end throws IndexSizeError" in a), (True, True))
    check("a read transaction refuses a write; bad SQL, a wrong argument count and two statements are errors",
          [x for x in a if x.startswith(("read-only", "syntax", "arguments", "two statements"))],
          ["read-only refused 5", "syntax 5", "arguments 5", "two statements 5"])
    check("a finished transaction refuses a statement", "a finished transaction refuses: InvalidStateError" in a, True)
    check("arguments bind as WebKit bound them: numbers as reals, null as null, anything else as its text",
          "types real text null true 2.5" in a, True)
    check("a throwing callback is reported and fails its transaction",
          ("uncaught: Error: boom" in a, "a throwing callback fails it: 0" in a), (True, True))
    check("a statement queued from a statement's callback runs in the same transaction", "nested 2" in a, True)
    check("changeVersion moves the version, and the old one is then refused",
          ["changed to 2.0" in a,
           "old version refused: InvalidStateError unable to open database, version mismatch, '1.0' does not match the currentVersion of '2.0'" in a,
           "any version gives 2.0" in a, "stale changeVersion 2" in a], [True] * 4)
    check("a second run sees what the first committed, without a second creation callback",
          sorted(b), sorted(['Fresh reopened at ""', "kept Color=red,Scene=index-ipad.html,Extra=x"]))
    check("one file per database, in a folder per origin",
          made, ["file__0/Fresh.db", "file__0/OUAADB.db"])
    check("...a name made safe as a file name, and a closed handle an error",
          (raw_files, '"cols":["x","y","w"]' in raw[1], '"rows":[[1,null,"z"]]' in raw[1],
           '"the database is closed"' in raw[2], '"the database is closed"' in raw[3]),
          (["http_example.com_0/a%2Fb.db"], True, True, True, True))


@tier("local")
def check_the_search_screen_is_rebuilt() -> None:
    """UISearchDisplayController still resolves and refuses to decode.

    +alloc works; -initWithCoder: raises -- "no longer supported when linking
    against this version of iOS" -- and that raise is inside UINibDecoder, so
    it takes the nib with it and then the process. Nothing between the guest
    and -[UINib instantiateWithOwner:options:] is in a position to catch it.

    A guest's nib can carry one, wired the way every app of the era wired it,
    and touching its tab ended the host.

    An initialiser may hand back a different object than the one it was sent
    to, and UINibDecoder uses what comes back -- so that is the whole of the
    surgery on UIKit's class, and everything else is a class of ours. The
    guest's outlet ends up holding it and every send the guest makes arrives
    there.

    Two halves have to be right for a search to work at all. The search bar's
    messages are passed on to the guest, because the era's controller took the
    bar's delegate over and forwarded them -- a guest can implement three of
    them on its controller and would hear none of them otherwise. And UIKit
    still has -[UIViewController setSearchDisplayController:], so the nib's
    connection back to File's Owner lands on the real property and UIKit asks
    this object questions of its own; an unrecognised selector there ends the
    process exactly like the decode did.
    """
    print("\nthe search screen is rebuilt")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the class is substituted at the bind site",
          'if (strcmp(want, "UISearchDisplayController") == 0) {' in src
          and 'want = "Ios32SearchDisplay";' in src, True)
    check("...and the nib's own instantiation is answered where it raises",
          "class_replaceMethod(real, @selector(initWithCoder:), swap" in src
          and '[[objc_getClass("Ios32SearchDisplay") alloc] initWithCoder:coder]'
          in src, True)
    # A host framework's own code -- iTunesStoreUI's store pages -- builds one
    # with the initialisers and never passes the bind site.
    check("...and so are the initialisers code calls",
          ("class_replaceMethod(real, @selector(initWithSearchBar:contentsController:), swap2"
           in src,
           "@selector(initWithSearchBar:contentsController:searchResultsTableViewStyle:)"
           in src),
          (True, True))

    body = src[src.index("@implementation Ios32SearchDisplay"):]
    body = body[:body.index("\n@end")]
    # The five outlets a nib of the era connects, by name.
    for outlet in ("setSearchBar:", "setSearchContentsController:", "setDelegate:",
                   "setSearchResultsDataSource:", "setSearchResultsDelegate:"):
        check(f"...it takes the {outlet[3:-1]} outlet", f"- (void){outlet}" in body,
              True)
    check("...the results are a second real table, not the guest's own reloaded",
          "_results = [[UITableView alloc] initWithFrame:" in body, True)
    check("...the guest is asked whether to reload, on every keystroke",
          "searchDisplayController:shouldReloadTableForSearchString:" in body, True)
    check("...and on a change of scope",
          "searchDisplayController:shouldReloadTableForSearchScope:" in body, True)
    # The forwarding, which is what the guest's own UISearchBarDelegate needs.
    check("the search bar's messages are passed on to the guest",
          "- (void)ios32Tell:(SEL)sel with:(id)a and:(id)b {" in body
          and "[self ios32Tell:_cmd with:bar and:nil];" in body, True)
    for sel in ("searchBarSearchButtonClicked:", "searchBarCancelButtonClicked:",
                "searchBar:textDidChange:"):
        check(f"...including -{sel}", f"- (void){sel.split(':')[0]}" in body, True)
    # UIKit's own questions.
    check("UIKit's -displaysSearchBarInNavigationBar is answered",
          "- (BOOL)displaysSearchBarInNavigationBar { return NO; }" in body, True)
    check("...and anything else it asks is answered with nothing, once into the log",
          "- (NSMethodSignature*)methodSignatureForSelector:(SEL)sel {" in body
          and "- (void)forwardInvocation:(NSInvocation*)invocation {" in body, True)

    # A guest of the kind it is for really does carry one, wired the way the
    # rebuild assumes.
    bundle = fixture("search_display_nib").parent
    known = fixture_values("check_the_search_screen_is_rebuilt") if bundle.is_dir() else None
    nib = bundle / known["nib"] if known is not None else None
    if nib is not None and nib.exists():
        raw = nib.read_bytes()
        check("a guest's search nib really carries one",
              b"UISearchDisplayController" in raw, True)
        for outlet in (b"searchBar", b"searchContentsController",
                       b"searchResultsDataSource", b"searchResultsDelegate"):
            check(f"...and really connects {outlet.decode()}", outlet in raw, True)
        check("...and its scope bar is the search bar's own",
              b"UIScopeButtonTitles" in raw, True)


_OWNERSHIP_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstdio>

// What the cut stand-ins reach for outside themselves. The bridge is only its
// pump: the work a connection gives it waits until the driver runs it, as it
// waits for the guest's next trap.
static NSMutableArray* g_work;
namespace ios32 {
class ObjCBridge {
  public:
    // Copied and kept, as the bridge's own list keeps it, and in no pool:
    // the pool open when work is queued may be one that is never drained.
    void queueHostWork(void (^work)()) {
        void (^kept)() = [work copy];
        [g_work addObject:kept];
        [kept release];
    }
};
}  // namespace ios32
static ios32::ObjCBridge g_bridge;
// What the bridge's teardown of a guest's view asks of a class.
static bool classDescendsFrom(const void* cls, Class want) {
    for (Class c = (Class)cls; c; c = class_getSuperclass(c))
        if (c == want) return true;
    return false;
}

//@@STANDINS@@

// Flushed, so that the lines before a crash are still read.
static void say(const char* key, NSString* value) {
    printf("%s: %s\n", key, value.UTF8String);
    fflush(stdout);
}

static NSMutableArray* g_said;
static void hear(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
static void hear(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    [g_said addObject:[[[NSString alloc] initWithFormat:format arguments:args] autorelease]];
    va_end(args);
}
static NSString* heard(void) {
    NSString* all = [g_said componentsJoinedByString:@", "];
    [g_said removeAllObjects];
    return all;
}

// The guest's object that fetches something: the connection's delegate, which
// says what it is told and when it is freed.
@interface Ios32TestFetcher : NSObject
@end
@implementation Ios32TestFetcher
- (void)dealloc {
    hear(@"freed");
    [super dealloc];
}
- (void)connection:(id)c didReceiveResponse:(NSURLResponse*)r { hear(@"response"); }
- (void)connection:(id)c didReceiveData:(NSData*)d { hear(@"data %lu", (unsigned long)d.length); }
- (void)connectionDidFinishLoading:(id)c { hear(@"finished"); }
- (void)connection:(id)c didFailWithError:(NSError*)e { hear(@"failed"); }
@end

// One connection, the framework's or the stand-in's, and what a turn of each
// is: the framework's run loop, or the bridge's pump; either inside a pool
// that is drained at the turn's end, as the run loop's is.
static NSMutableArray* g_kept;
static id connect(bool standin, NSURLRequest* req, id delegate, bool now) {
    if (!standin) {
        return [[NSURLConnection alloc] initWithRequest:req delegate:delegate startImmediately:now];
    }
    // As the arm in msgSend makes one, and as the handle table keeps what
    // the guest is handed: for the session.
    Ios32FileConnection* made = [[Ios32FileConnection alloc] initWithRequest:req
                                                                    delegate:delegate
                                                                      bridge:&g_bridge];
    if (now) [made start];
    [g_kept addObject:made];
    return made;
}
// The framework's run loop turns until the delegate has heard `until`, and a
// little after it, so that a slow machine is waited for and what the
// connection does next is seen; with nothing to wait for, a short while. The
// bridge's pump turns while it has work, each turn running what was there
// when it began, as the bridge's does at the guest's traps.
static void turn(bool standin, NSString* until = nil) {
    @autoreleasepool {
        if (standin) {
            for (int turns = 0; turns < 8 && g_work.count; ++turns) {
                @autoreleasepool {
                    NSArray* due = [[g_work copy] autorelease];
                    [g_work removeAllObjects];
                    for (void (^work)() in due) work();
                }
            }
            return;
        }
        NSDate* give_up = [NSDate dateWithTimeIntervalSinceNow:until ? 10 : 0.3];
        while ([give_up timeIntervalSinceNow] > 0 && !(until && [g_said containsObject:until])) {
            @autoreleasepool {
                [[NSRunLoop currentRunLoop]
                    runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
        }
        if (until) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        }
    }
}

static void connections(bool standin, NSString* path) {
    const char* who = standin ? "stand-in" : "nsurlconnection";
    auto key = [&](const char* what) {
        return [NSString stringWithFormat:@"%s %s", who, what].UTF8String;
    };
    NSURLRequest* req = [NSURLRequest requestWithURL:[NSURL fileURLWithPath:path]];
    NSURLRequest* missing = [NSURLRequest
        requestWithURL:[NSURL fileURLWithPath:[path stringByAppendingString:@".none"]]];
    @autoreleasepool {
        // Made with the delegate, and the delegate's owner lets go at once.
        Ios32TestFetcher* d = [[Ios32TestFetcher alloc] init];
        id c = connect(standin, req, d, true);
        const NSUInteger held = d.retainCount;
        [d release];
        hear(@"let go of");
        turn(standin, @"freed");
        say(key("let go of after the start"),
            [NSString stringWithFormat:@"%lu | %@", (unsigned long)held, heard()]);
        if (!standin) [c release];
    }
    @autoreleasepool {
        // Not started until the guest says so: held from the initialiser.
        Ios32TestFetcher* d = [[Ios32TestFetcher alloc] init];
        id c = connect(standin, req, d, false);
        const NSUInteger made = d.retainCount;
        turn(standin);
        const NSUInteger waited = d.retainCount;
        [c start];
        [d release];
        hear(@"let go of");
        turn(standin, @"freed");
        say(key("started later"),
            [NSString stringWithFormat:@"%lu %lu | %@", (unsigned long)made,
                                       (unsigned long)waited, heard()]);
        if (!standin) [c release];
    }
    @autoreleasepool {
        // Cancelled inside a pool of the guest's: given back a turn later,
        // whether or not that pool is drained.
        Ios32TestFetcher* d = [[Ios32TestFetcher alloc] init];
        id c = connect(standin, req, d, true);
        @autoreleasepool {
            [c cancel];
            [d release];
            hear(@"let go of");
        }
        hear(@"turn ended");
        turn(standin, @"freed");
        say(key("cancelled"), heard());
        if (!standin) [c release];
    }
    @autoreleasepool {
        // Cancelled from inside a pool its thread opened once and never
        // drains, as a guest's worker may: what is put in that pool stays.
        Ios32TestFetcher* d = [[Ios32TestFetcher alloc] init];
        id c = connect(standin, req, d, true);
        NSAutoreleasePool* kept = [[NSAutoreleasePool alloc] init];
        [c cancel];
        [d release];
        hear(@"let go of");
        turn(standin, @"freed");
        say(key("cancelled in a pool never drained"), heard());
        (void)kept;  // popped with the pool around it, after the answer
        if (!standin) [c release];
    }
    @autoreleasepool {
        // A file that is not there.
        Ios32TestFetcher* d = [[Ios32TestFetcher alloc] init];
        id c = connect(standin, missing, d, true);
        [d release];
        hear(@"let go of");
        turn(standin, @"freed");
        say(key("failed"), heard());
        if (!standin) [c release];
    }
    @autoreleasepool {
        // Done, the connection still there and the delegate's owner still
        // holding it: the connection has let go of its own.
        Ios32TestFetcher* d = [[Ios32TestFetcher alloc] init];
        id c = connect(standin, req, d, true);
        turn(standin, @"finished");
        say(key("done, still owned"),
            [NSString stringWithFormat:@"%lu | %@", (unsigned long)d.retainCount, heard()]);
        [d release];
        [g_said removeAllObjects];
        if (!standin) [c release];
    }
}

// A guest's own subclass of the era's text view, made as the bridge makes one
// -- below the stand-in, which the guest's UITextView is -- and one below
// UIKit's own for what UIKit does. Each says when it is freed.
static void textViewDealloc(id self, SEL cmd) {
    hear(@"freed");
    Class cls = object_getClass(self);
    while (cls && strncmp(class_getName(cls), "Ios32Test", 9) != 0) cls = class_getSuperclass(cls);
    struct objc_super sup = {self, class_getSuperclass(cls)};
    ((void (*)(struct objc_super*, SEL))objc_msgSendSuper)(&sup, cmd);
}
static Class subclassOf(const char* base, const char* name) {
    Class made = objc_allocateClassPair(objc_getClass(base), name, 0);
    class_addMethod(made, @selector(dealloc), (IMP)textViewDealloc, "v@:");
    objc_registerClassPair(made);
    return made;
}
// The same for every instance: see the session's end in textViews.
static NSUInteger sameHash(id self, SEL cmd) { return 32; }

static void textViews(void) {
    Class uikits = subclassOf("UITextView", "Ios32TestUIKitTextView");
    Class guests = subclassOf("Ios32TextView", "Ios32TestStandInTextView");
    [g_said removeAllObjects];
    for (Class cls : (Class[]){uikits, guests}) {
        const char* key = cls == uikits ? "uikit's text view" : "stand-in text view";
        @autoreleasepool {
            UIView* parent = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
            UITextView* v = [[cls alloc] initWithFrame:CGRectMake(0, 0, 200, 100)];
            v.editable = NO;
            v.text = @"A page of text";
            [parent addSubview:v];
            [v release];
            hear(@"owner let go");
            @autoreleasepool {
                [v removeFromSuperview];
            }
            hear(@"off its superview");
            [parent release];
            say(key, heard());
        }
    }
    // The session's end takes what is still alive off the screen, and names
    // nothing that has gone; and naming a view holds no other.
    //
    // Of a guest's class whose instances all hash alike, as a guest's own
    // -hash may make them. Finding a place for a view it is given, the table
    // that names them reads the views it already names whose hashes land
    // where it looks; which those are otherwise rests on where the allocator
    // put them, and the view named here after the one on the screen read
    // that one in about one run in five. All of it inside a pool drained only
    // after the answer, as the guest's may be, and the session's end called
    // in no pool of the driver's, so that a view the stand-in puts in its
    // caller's pool is still held when it is read. Nothing else holds the one
    // taken off the screen: it goes before the call returns.
    Class alike = subclassOf("Ios32TextView", "Ios32TestAlikeTextView");
    class_addMethod(alike, @selector(hash), (IMP)sameHash, "Q@:");
    @autoreleasepool {
        UIView* parent = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        UITextView* stays = [[alike alloc] initWithFrame:CGRectMake(0, 0, 200, 100)];
        stays.editable = NO;
        [parent addSubview:stays];
        [stays release];
        const CFIndex alone = CFGetRetainCount(stays);
        UITextView* goes = [[alike alloc] initWithFrame:CGRectMake(0, 0, 200, 100)];
        goes.editable = NO;
        const CFIndex beside = CFGetRetainCount(stays);
        [goes release];
        say("stand-in text view named beside one on the screen",
            [NSString stringWithFormat:@"%ld before, %ld after", (long)alone, (long)beside]);
        hear(@"session ends");
        Ios32RetireTextViews();
        say("stand-in text views at the session's end",
            [NSString stringWithFormat:@"%@ | %lu left on the parent", heard(),
                                       (unsigned long)parent.subviews.count]);
        [parent release];
    }
    // A guest's subclass taken apart as the bridge takes apart an instance of
    // one (guestDealloc): neither UIKit's -dealloc nor the stand-in's runs.
    // detachGuestViewForTeardown takes apart what the stand-in holds of its
    // own and the layer's delegate, and the runtime destructs the instance,
    // whose block the bridge keeps.
    id weak_pan = nil;
    NSString* taken_apart = nil;
    @autoreleasepool {
        UITextView* v = [[guests alloc] initWithFrame:CGRectMake(0, 0, 200, 100)];
        v.editable = NO;
        id pan = object_getIvar(v, class_getInstanceVariable(objc_getClass("Ios32TextView"),
                                                             "_ios32_pan"));
        objc_storeWeak(&weak_pan, pan);
        const BOOL on = [v.gestureRecognizers containsObject:pan];
        const NSUInteger named = g_ios32LiveTextViews.allObjects.count;
        takeApartAStandInsOwn(v);
        const BOOL still_on = [v.gestureRecognizers containsObject:pan];
        if (v.layer.delegate == v) v.layer.delegate = nil;
        objc_destructInstance(v);
        taken_apart = [[NSString alloc]
            initWithFormat:@"pan %s the view, %s after; named %lu, then %lu", on ? "on" : "off",
                           still_on ? "still on it" : "taken off it", (unsigned long)named,
                           (unsigned long)g_ios32LiveTextViews.allObjects.count];
    }
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    say("stand-in text view subclass taken apart as the bridge does",
        [NSString stringWithFormat:@"%@ | pan %s", taken_apart,
                                   objc_loadWeak(&weak_pan) ? "kept" : "freed"]);
    objc_storeWeak(&weak_pan, nil);
    [taken_apart release];
}

int main(int argc, char** argv) {
    @autoreleasepool {
        g_work = [[NSMutableArray alloc] init];
        g_kept = [[NSMutableArray alloc] init];
        g_said = [[NSMutableArray alloc] init];
        NSString* path = [NSString stringWithUTF8String:argv[1]];
        [@"hello" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        connections(false, path);
        connections(true, path);
        textViews();
    }
    return 0;
}
"""


def _ownership_source() -> str:
    """The file connection and the era's text view, cut out of the bridge.

    The connection's interface and implementation, from the comment that
    opens them; the text view's, with the table that names the live ones,
    from the comment that opens them; the function the session's end calls
    on that table; and what the bridge's teardown of a guest's view asks of
    a stand-in it is a subclass of.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")

    def block(head: str) -> str:
        at = src.index(head)
        end = src.index("\n@end\n", src.index("@implementation", at))
        return src[at:end + len("\n@end\n")]
    def function(head: str) -> str:
        at = src.index(head)
        return src[at:src.index("\n}\n", at) + len("\n}\n")]
    return "\n".join((
        block("// A file: URL served from disk, because NSURLConnection has stopped doing it."),
        block("// UITextView, held to the rule of its own era"),
        function("void Ios32RetireTextViews(void) {"),
        function("static void takeApartAStandInsOwn(id self) {")))


@functools.lru_cache(maxsize=None)
def _ownership_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """What NSURLConnection and UITextView hold, and what their stand-ins do: (error, answers).

    Mac Catalyst's Foundation and UIKit are on this Mac, so the framework's
    own NSURLConnection, given a file: URL, and UIKit's own UITextView are
    measured, and the stand-ins are cut out of the bridge as they stand and
    run beside them under a driver that plays the guest: a delegate that
    says what it is told and when it is freed, a text view of a class made
    below each that says when it is freed. The stand-in connection's
    delivery waits on a pump the driver turns, as the bridge's waits for the
    guest's next trap, and the stand-in is kept as the handle table keeps
    what the guest is handed. Built and run once for the checks that read it.
    """
    try:
        standins = _ownership_source()
    except ValueError:
        return "the stand-ins are not where the cut looks for them", ()
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "ownership.mm"
        program.write_text(_OWNERSHIP_DRIVER.replace("//@@STANDINS@@", standins))
        exe = Path(tmp) / "ownership"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, "-framework", "UIKit",
                 "-framework", "Foundation", "-o", str(exe), str(program)],
                capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the stand-ins took more than ten minutes to build", ()
        if built.returncode != 0:
            return "the stand-ins do not build: " + built.stderr.strip()[-3000:], ()
        try:
            ran = subprocess.run([str(exe), str(Path(tmp) / "payload.txt")],
                                 capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return "the stand-ins did not finish in two minutes", ()
        answers = tuple(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
        if ran.returncode != 0:
            return f"the stand-ins exited {ran.returncode}: {ran.stderr.strip()[-3000:]}", answers
        return "", answers


@tier("mac")
def check_a_file_connection_holds_its_delegate_until_it_is_done() -> None:
    """The file: URL connection holds its delegate as NSURLConnection does.

    NSURLConnection.h: the connection keeps a strong reference to its
    delegate until it has finished loading, failed or been cancelled. A
    guest of the era is written against that -- an object that fetches
    something is its connection's delegate, is released by whoever asked it
    to fetch, and is freed by the connection once it is done -- and the
    stand-in for a file: URL said in its comment that the delegate was not
    retained, and did not retain it: such a delegate was freed at once, and
    the callbacks a turn later went to its freed block. Run, not read: see
    _ownership_answers, which measures the framework's own beside it.
    """
    print("\na file connection holds its delegate until it is done")
    error, answers = _ownership_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's Foundation and UIKit", error, "")
    done = "let go of, response, data 5, finished, freed"
    check("NSURLConnection, measured: a delegate counts two from the initialiser, started or "
          "not, hears every callback after its owner let go, and is freed once it is done",
          (said.get("nsurlconnection let go of after the start"),
           said.get("nsurlconnection started later")),
          ("2 | " + done, "2 2 | " + done))
    check("...or once it has failed, and a delegate still owned is down to its owner's one",
          (said.get("nsurlconnection failed"), said.get("nsurlconnection done, still owned")),
          ("let go of, failed, freed", "1 | response, data 5, finished"))
    check("...and a cancelled connection lets go of it a turn later, whether or not the pool the "
          "cancel was sent in is drained",
          (said.get("nsurlconnection cancelled"),
           said.get("nsurlconnection cancelled in a pool never drained")),
          ("let go of, turn ended, freed", "let go of, freed"))
    check("the stand-in holds it the same way, from its initialiser until it is done",
          (said.get("stand-in let go of after the start"), said.get("stand-in started later"),
           said.get("stand-in failed"), said.get("stand-in done, still owned")),
          ("2 | " + done, "2 2 | " + done, "let go of, failed, freed",
           "1 | response, data 5, finished"))
    check("...and lets go of a cancelled one's on the pump's next turn, as the framework does a "
          "turn later, not into the pool the cancel was sent in",
          (said.get("stand-in cancelled"), said.get("stand-in cancelled in a pool never drained")),
          ("let go of, turn ended, freed", "let go of, freed"))


# local: it holds what this Mac's own UIKit (Mac Catalyst) answers, which moves with the macOS release:
# macOS 27's answers differ.
@tier("local")
def check_an_eras_text_view_is_freed_with_its_owners() -> None:
    """The era's text view is not held for the session: it goes when its owners let go.

    Every era text view a session made that could not be edited was kept in
    a table until the session ended, for a crash the hold did not stop (an
    edit menu assistant's canvas; the registration is refused instead). A
    guest's own subclass of UITextView is a subclass of the stand-in, so its
    instances lived for the session whoever let go of them, and their
    -dealloc ran only as the session ended. UIKit frees a text view when its
    superview and its owner let go; the table names them weakly now, and the
    session's end still takes the live ones off the screen. Run, not read:
    see _ownership_answers.
    """
    print("\nan era's text view is freed with its owners")
    error, answers = _ownership_answers()
    said = dict(answers)
    check("the stand-ins build and run with Mac Catalyst's Foundation and UIKit", error, "")
    check("UIKit's own, measured: a text view its owner let go of goes when its superview does",
          said.get("uikit's text view"), "owner let go, freed, off its superview")
    check("...and a subclass of the stand-in the same",
          said.get("stand-in text view"), "owner let go, freed, off its superview")
    # The table reads the views it already names as it names another, each
    # read a retain and an autorelease. Into the guest's pool, that held one
    # of them past its owners until the pool drained: the session's end took
    # it off the screen and it stayed, in one run in five.
    check("...naming one holds no other: one named while another is on the screen, their "
          "hashes alike, leaves the other's count at its superview's one",
          said.get("stand-in text view named beside one on the screen"), "1 before, 1 after")
    check("...the session's end takes one still there off the screen, and it goes; one that "
          "went before is not named",
          said.get("stand-in text views at the session's end"),
          "freed, session ends, freed | 0 left on the parent")
    # A guest's own subclass is freed mid-session now, and taken apart by the
    # bridge, which runs neither UIKit's -dealloc nor the stand-in's.
    check("a guest's subclass taken apart as the bridge takes one apart gives back the "
          "stand-in's pan, and the table names it no longer",
          said.get("stand-in text view subclass taken apart as the bridge does"),
          "pan on the view, taken off it after; named 1, then 0 | pan freed")
    src = read_source("core/src/bridge/objc_bridge.mm")
    detach = src[src.index("static void detachGuestViewForTeardown(id self) {"):]
    detach = detach[:detach.index("\n}\n")]
    check("...which is what the bridge's teardown of a guest's view asks of the stand-in, "
          "before it takes the view's subviews off",
          "takeApartAStandInsOwn(self);" in detach
          and detach.index("takeApartAStandInsOwn(self);")
          < detach.index("NSArray* subs = [[(id)self subviews] copy];"), True)


_WEAK_TABLES_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <StoreKit/StoreKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstdio>
#include <dlfcn.h>
#include <initializer_list>

// What the cut code reaches for outside itself, and no more of it: the
// dialogues' classes and the dialogue window's, which the session's end asks
// a dialogue and a window whether they are; the web view's, with what its
// table's readers ask of one, and into which its first step is cut below;
// and the switch StoreKit's answers read.
@interface Ios32AlertView : UIView
@end
@implementation Ios32AlertView
@end
@interface Ios32ActionSheet : UIView
@end
@implementation Ios32ActionSheet
@end
@interface Ios32HostWindow : UIWindow
@end
@implementation Ios32HostWindow
@end
@interface Ios32WebView : NSObject {
    NSUInteger _dataDetectorTypes;
    BOOL _mediaPlaybackRequiresUserAction;
    BOOL _mediaPlaybackAllowsAirPlay, _allowsPictureInPictureMediaPlayback, _keyboardDisplayRequiresUserAction;
    id _delegate;
}
- (void)ios32Begin;
- (id)delegate;
- (void)setDelegate:(id)delegate;
- (BOOL)ios32Retire;
@end
static bool ios32PaymentsAllowed() { return false; }
// The launcher's store: what a standalone app has of the system's is never reached, and nothing is paid for.
static bool processIsTheGuest() { return false; }
static void letTheStoreThrough(Class) {}
static void failThePayment(id, id, NSInteger, NSString*, NSArray* (^)(void)) {}

// Flushed, so that the lines before a crash are still read.
static void say(const char* key, NSString* value) {
    printf("%s: %s\n", key, value.UTF8String);
    fflush(stdout);
}

static NSMutableArray* g_said;
static void hear(NSString* format, ...) NS_FORMAT_FUNCTION(1, 2);
static void hear(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    [g_said addObject:[[[NSString alloc] initWithFormat:format arguments:args] autorelease]];
    va_end(args);
}
static NSString* heard(void) {
    NSString* all = [g_said componentsJoinedByString:@", "];
    [g_said removeAllObjects];
    return all;
}

//@@TABLES@@

@implementation Ios32WebView
//@@BEGIN@@
- (id)delegate { return _delegate; }
- (void)setDelegate:(id)delegate { _delegate = delegate; }
// Whether it had an engine to shut down; none was ever built here.
- (BOOL)ios32Retire {
    hear(@"retired");
    return NO;
}
@end

//@@READERS@@

//@@STORE@@

// What a table names -- a dialogue, a store observer, a web view -- of a
// guest's class whose instances all hash alike, as a guest's own -hash may
// make them: the table then reads the ones it already names whenever it
// looks for a place, not only when the allocator happens to put two where
// their hashes meet, or as it grows. Each says when it is told to forget its
// delegate, which the session's end asks of a dialogue, and when it is freed.
@interface Ios32TestNamed : NSObject {
  @public
    const char* ios32_name;
}
@end
@implementation Ios32TestNamed
- (NSUInteger)hash { return 32; }
- (void)ios32ForgetDelegate { hear(@"%s forgot its delegate", ios32_name); }
- (void)dealloc {
    hear(@"%s freed", ios32_name);
    [super dealloc];
}
@end
@interface Ios32TestAlikeWebView : Ios32WebView {
  @public
    const char* ios32_name;
}
@end
@implementation Ios32TestAlikeWebView
- (NSUInteger)hash { return 32; }
- (void)dealloc {
    hear(@"%s freed", ios32_name);
    [super dealloc];
}
@end

static Ios32TestNamed* named(const char* name) {
    Ios32TestNamed* made = [[Ios32TestNamed alloc] init];
    made->ios32_name = name;
    return made;
}
static long count(id o) { return (long)CFGetRetainCount((CFTypeRef)o); }
static NSUInteger said(NSString* what) {
    NSUInteger n = 0;
    for (NSString* s in g_said)
        if ([s isEqualToString:what]) ++n;
    return n;
}

// Each table as the guest reaches it: inside a pool of the guest's that is
// drained only after the answer is read, so that whatever the bridge puts in
// its caller's pool is still held when the counts are read. Each object's
// owner holds the one reference it should have; the session's end is called
// in no pool of the driver's, and the owners let go as it returns.
static void dialogues(void) {
    @autoreleasepool {
        Ios32TestNamed* first = named("first");
        Ios32NoteLiveAlert(first);
        const long alone = count(first);
        Ios32TestNamed* second = named("second");
        Ios32NoteLiveAlert(second);
        say("dialogue named beside one up",
            [NSString stringWithFormat:@"%ld before, %ld after; the one named %ld", alone,
                                       count(first), count(second)]);
        [g_said removeAllObjects];
        Ios32DismissAlerts();
        NSString* held = [NSString stringWithFormat:@"%ld %ld", count(first), count(second)];
        const NSUInteger forgot = said(@"first forgot its delegate") +
                                  said(@"second forgot its delegate");
        [g_said removeAllObjects];
        hear(@"owners let go");
        [first release];
        [second release];
        say("dialogues at the session's end",
            [NSString stringWithFormat:@"%@ | %lu forgot | %@", held, (unsigned long)forgot,
                                       heard()]);
    }
}

static Ios32TestAlikeWebView* webView(const char* name) {
    Ios32TestAlikeWebView* made = [[Ios32TestAlikeWebView alloc] init];
    made->ios32_name = name;
    [made ios32Begin];
    return made;
}

static void webViews(void) {
    @autoreleasepool {
        Ios32TestAlikeWebView* first = webView("first");
        const long alone = count(first);
        Ios32TestAlikeWebView* second = webView("second");
        say("web view named beside another",
            [NSString stringWithFormat:@"%ld before, %ld after; the one named %ld", alone,
                                       count(first), count(second)]);
        // A guest's controller recycled while both name it their delegate,
        // on the main thread, as its last release is.
        Ios32TestNamed* controller = named("controller");
        [first setDelegate:controller];
        [second setDelegate:controller];
        Ios32ForgetWebViewDelegate(controller);
        say("freed delegate taken off every web view",
            [NSString stringWithFormat:@"%s %s | %ld %ld",
                                       [first delegate] ? "kept" : "nil",
                                       [second delegate] ? "kept" : "nil", count(first),
                                       count(second)]);
        [controller release];
        [g_said removeAllObjects];
        Ios32RetireWebViews();
        NSString* held = [NSString stringWithFormat:@"%ld %ld", count(first), count(second)];
        const NSUInteger retired = said(@"retired");
        [g_said removeAllObjects];
        hear(@"owners let go");
        [first release];
        [second release];
        say("web views at the session's end",
            [NSString stringWithFormat:@"%@ | %lu retired | %@", held, (unsigned long)retired,
                                       heard()]);
    }
}

static void storeObservers(void) {
    installQuietStoreKit();
    SKPaymentQueue* queue = [SKPaymentQueue defaultQueue];
    @autoreleasepool {
        Ios32TestNamed* first = named("first");
        [queue addTransactionObserver:first];
        const long alone = count(first);
        Ios32TestNamed* second = named("second");
        [queue addTransactionObserver:second];
        say("store observer added beside another",
            [NSString stringWithFormat:@"%ld before, %ld after; the one added %ld", alone,
                                       count(first), count(second)]);
        [queue removeTransactionObserver:second];
        NSString* held = [NSString stringWithFormat:@"%ld %ld", count(first), count(second)];
        [g_said removeAllObjects];
        hear(@"owner let go");
        [second release];
        say("store observer taken off beside another",
            [NSString stringWithFormat:@"%@ | %@", held, heard()]);
        [queue removeTransactionObserver:first];
        [first release];
        [g_said removeAllObjects];
    }
}

int main(int argc, char** argv) {
    @autoreleasepool {
        g_said = [[NSMutableArray alloc] init];
        dialogues();
        webViews();
        storeObservers();
    }
    return 0;
}
"""


def _weak_tables_source() -> dict[str, str]:
    """The bridge's weak tables a guest reaches, cut out of it, by the driver's marker.

    The web views' and the dialogues' tables with the function that names a
    dialogue, from the comment that opens them; the web view's first step,
    which names it; the three readers of those tables, the session's end's
    two and the one a guest instance's recycling calls; and StoreKit's
    answers, whose observers are the third table.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")

    def function(head: str) -> str:
        at = src.index(head)
        return src[at:src.index("\n}\n", at) + len("\n}\n")]
    tables = src[src.index("// Every web view alive in this process."):]
    note = tables.index("static void Ios32NoteLiveAlert(id view) {")
    tables = tables[:tables.index("\n}\n", note) + len("\n}\n")]
    return {
        "//@@TABLES@@": tables,
        "//@@BEGIN@@": function("- (void)ios32Begin {"),
        "//@@READERS@@": "\n".join(function(head) for head in (
            "void Ios32DismissAlerts(void) {",
            "void Ios32ForgetWebViewDelegate(const void* obj) {",
            "void Ios32RetireWebViews(void) {")),
        "//@@STORE@@": "\n".join(function(head) for head in (
            "static NSMutableArray* unfinishedTransactions() {",
            "static void finishedTransaction(id transaction) {",
            "void installQuietStoreKit() {")),
    }


@functools.lru_cache(maxsize=None)
def _weak_tables_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """What the bridge's weak tables leave held when a guest reaches them: (error, answers).

    A weak NSHashTable reads an entry as a retain and an autorelease, and it
    reads more of them than it is asked for -- as it adds one, those whose
    hash lands where it looks and all of them as it grows; as it finds or
    takes one off, that one; as it is listed or emptied, every one. Into the
    guest's pool, that held a dialogue, a web view or a store observer past
    its owners until the guest drained the pool. The tables and their readers
    are cut out of the bridge as they stand and run on Mac Catalyst under a
    driver that plays the guest, with objects of a class whose instances all
    hash alike, so that the table reads the ones it names every time rather
    than when the allocator puts two where their hashes meet. Built and run
    once for the checks that read it.
    """
    try:
        cut = _weak_tables_source()
    except ValueError:
        return "the tables are not where the cut looks for them", ()
    program_text = _WEAK_TABLES_DRIVER
    for marker, text in cut.items():
        program_text = program_text.replace(marker, text)
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "weak_tables.mm"
        program.write_text(program_text)
        exe = Path(tmp) / "weak_tables"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-fobjc-weak", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, "-framework", "UIKit",
                 "-framework", "Foundation", "-framework", "StoreKit",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the tables took more than ten minutes to build", ()
        if built.returncode != 0:
            return "the tables do not build: " + built.stderr.strip()[-3000:], ()
        try:
            ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return "the tables did not finish in two minutes", ()
        answers = tuple(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
        if ran.returncode != 0:
            return f"the tables exited {ran.returncode}: {ran.stderr.strip()[-3000:]}", answers
        return "", answers


@tier("mac")
def check_a_dialogue_named_for_the_sessions_end_holds_no_other() -> None:
    """A dialogue named for the session's end, or taken down there, is not held past its owners.

    Every alert, sheet, popover and notice a guest puts up is named in a weak
    table, so that the session's end can take it down. Naming one is inside
    the guest's -show, and the table read the dialogues it already named as
    it looked for a place -- each read a retain and an autorelease, into the
    guest's pool -- so a dialogue dismissed and let go of stayed until the
    guest drained the pool, and for good in one it never drains. The
    session's end read and emptied the table into its caller's pool the same
    way. Run, not read: see _weak_tables_answers.
    """
    print("\na dialogue named for the session's end holds no other")
    error, answers = _weak_tables_answers()
    said = dict(answers)
    check("the tables build and run with Mac Catalyst's Foundation and UIKit", error, "")
    check("naming one beside another up, their hashes alike, leaves each at its owner's one",
          said.get("dialogue named beside one up"), "1 before, 1 after; the one named 1")
    check("...and the session's end tells each to forget its delegate and leaves it at its "
          "owner's one, so each goes as its owner lets go",
          said.get("dialogues at the session's end"),
          "1 1 | 2 forgot | owners let go, first freed, second freed")


@tier("mac")
def check_a_web_view_named_for_the_sessions_end_holds_no_other() -> None:
    """The web views' weak table holds none: named, read for a freed delegate, or at the end.

    A web view is named in a weak table as it is made, inside the guest's
    initialiser; the table is read for every web view when a guest instance
    that may be one's delegate is recycled, inside the guest's last release,
    and at the session's end. Each read is a retain and an autorelease of the
    web view read, into whatever pool is open, so a web view stayed past its
    owners until that pool drained. Run, not read: see _weak_tables_answers.
    """
    print("\na web view named for the session's end holds no other")
    error, answers = _weak_tables_answers()
    said = dict(answers)
    check("the tables build and run with Mac Catalyst's Foundation and UIKit", error, "")
    check("naming one beside another, their hashes alike, leaves each at its owner's one",
          said.get("web view named beside another"), "1 before, 1 after; the one named 1")
    check("...a freed delegate is taken off each web view naming it, and neither is held",
          said.get("freed delegate taken off every web view"), "nil nil | 1 1")
    check("...and the session's end retires each and leaves it at its owner's one, so each goes "
          "as its owner lets go",
          said.get("web views at the session's end"),
          "1 1 | 2 retired | owners let go, first freed, second freed")


@tier("mac")
def check_a_store_observer_is_named_without_holding_another() -> None:
    """StoreKit's observers, kept weakly here, are added and taken off without holding one.

    The bridge answers SKPaymentQueue itself and keeps the guest's
    transaction observers in a weak table. Adding one and taking one off are
    the guest's own sends, and the table read the observers it named as it
    looked -- the one taken off as well -- each read a retain and an
    autorelease into the guest's pool: an observer whose owner let go of it
    stayed until the pool drained, its -dealloc with it. Run, not read: see
    _weak_tables_answers.
    """
    print("\na store observer is named without holding another")
    error, answers = _weak_tables_answers()
    said = dict(answers)
    check("the tables build and run with Mac Catalyst's Foundation and UIKit", error, "")
    check("adding one beside another, their hashes alike, leaves each at its owner's one",
          said.get("store observer added beside another"), "1 before, 1 after; the one added 1")
    check("...and taking one off leaves both at their owners' one: the one taken off goes as its "
          "owner lets go",
          said.get("store observer taken off beside another"),
          "1 1 | owner let go, second freed")


@tier("anywhere")
def check_the_eras_text_view_has_no_selection() -> None:
    """A guest's text view that cannot be edited cannot be selected either.

    -selectable arrived in iOS 7 and defaults to YES. Before it there was no
    such thing: a text view was either editable, and then it had a caret and a
    selection, or it was not, and then it was a page of text that scrolled
    under a drag and did nothing else. Today the same view answers a long press
    on a 2010 app's help text with a selection and an edit menu offering to
    translate it or share it.

    Measured on a guest's help screen rather than assumed: with -selectable
    left alone the long press selects a word and the scroll view's pan never
    leaves Possible; with it off the menu is gone and the pan reaches Began. It
    does not by itself make such a screen scroll, so this is the era's rule
    restored and not a fix for that.

    An editable text view is left alone: it needs its selection to be edited.
    """
    print("\nthe era's text view has no selection")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the class is substituted at the bind site",
          'if (strcmp(want, "UITextView") == 0) {' in src
          and 'want = "Ios32TextView";' in src, True)
    body = src[src.index("@implementation Ios32TextView"):]
    body = body[:body.index("\n@end")]
    check("...selection follows editability, not UIKit's default",
          "if (self.isEditable) return;" in body
          and "if (self.isSelectable) self.selectable = NO;" in body, True)
    check("...settled after the designated initialiser",
          "- (instancetype)initWithFrame:(CGRect)frame\n                textContainer:"
          in body, True)
    check("...after decoding, for one that comes out of a nib",
          "- (instancetype)initWithCoder:(NSCoder*)coder {" in body, True)
    check("...and again whenever the guest changes -editable",
          "- (void)setEditable:(BOOL)editable {" in body, True)

    # And the drag, which UIKit's own pan begins and then does nothing with.
    check("a page that cannot be edited drags itself",
          "- (void)ios32TakeOverTheDrag {" in body
          and "[self addGestureRecognizer:_ios32_pan];" in body, True)
    check("...only when there is something to move",
          "return self.contentSize.height > self.bounds.size.height;" in body, True)
    check("...beside everything else UIKit has on the view",
          "shouldRecognizeSimultaneouslyWithGestureRecognizer:" in body, True)
    check("...clamped to the content rather than bounced past it",
          "- (CGPoint)ios32Clamp:(CGPoint)at {" in body
          and "MAX(0, self.contentSize.height - self.bounds.size.height)" in body,
          True)
    check("...and it keeps moving when the finger leaves, as the era's did",
          "[g velocityInView:self]" in body
          and "UIViewAnimationOptionCurveEaseOut" in body, True)
    # An editable text view keeps UIKit's own everything: a pan of ours would
    # drag the page out from under a caret and a selection.
    settle = body[body.index("- (void)ios32SettleSelection {"):]
    settle = settle[:settle.index("\n}")]
    check("...and an editable one is left alone",
          "if (self.isEditable) return;" in settle
          and "[self ios32TakeOverTheDrag];" in settle, True)


@tier("anywhere")
def check_an_ended_film_finishes_once() -> None:
    """-stop on a film that has ended does not announce its finish again.

    A guest may send -pause and -stop from its finish handler; -stop posted the
    finish again and the handler recursed through every call slice.
    """
    print("\nan ended film finishes once")
    src = read_source("core/src/bridge/objc_bridge.mm")
    stop = src[src.index("- (void)stop {\n    if (_playbackState == 0) {"):]
    stop = stop[:stop.index("\n}\n")]
    check("Ios32MoviePlayer -stop only stops a film that has already ended",
          ("if (_ended) {" in stop,
           stop.index("if (_ended) {") < stop.index("[self ios32FinishWithReason:0];")),
          (True, True))


@tier("anywhere")
def check_a_films_holder_forgets_a_controller_that_is_gone() -> None:
    """The holder view of a film's controller does not message a freed controller.

    The holder keeps an unretained pointer to the controller that made it and
    messages it from -didMoveToWindow. A guest that adds the controller's view
    to its own window and releases the controller leaves the holder in the
    window; the controller clears the pointer as it goes.
    """
    print("\na film's holder forgets a controller that is gone")
    src = read_source("core/src/bridge/objc_bridge.mm")
    holder = src[src.index("@interface Ios32MovieHolderView : UIView {"):]
    holder = holder[:holder.index("@end")]
    check("the holder's pointer to its controller is unretained",
          "__unsafe_unretained Ios32MoviePlayerViewController* ios32_controller;" in holder,
          True)
    moved = src[src.index("@implementation Ios32MovieHolderView\n"):]
    moved = moved[:moved.index("\n}\n")]
    check("and is what -didMoveToWindow messages",
          "[ios32_controller ios32ViewMovedToWindow:self.window];" in moved, True)
    ctl = src[src.index("@implementation Ios32MoviePlayerViewController {"):]
    player = src[src.index("@implementation Ios32MoviePlayer\n"):]
    told = player[player.index("- (void)ios32IsOfController:"):]
    told = told[:told.index("\n}\n")]
    check("the player makes the holder, and has it point at the controller it is told of",
          ("_holder->ios32_controller = _controller;" in player[player.index("\n- (UIView*)view {"):],
           "_controller = controller;\n    if (_holder) _holder->ios32_controller = controller;" in told),
          (True, True))
    lets_go = ctl[ctl.index("- (void)ios32LetGoOfItsOwn {"):]
    lets_go = lets_go[:lets_go.index("\n}\n")]
    dealloc = ctl[ctl.index("- (void)dealloc {"):]
    dealloc = dealloc[:dealloc.index("\n}\n")]
    clear = "[_moviePlayer ios32IsOfController:nil];\n    [_moviePlayer release];"
    check("the controller's -dealloc has the player clear both pointers before it goes",
          (clear in lets_go,
           "    [self ios32LetGoOfItsOwn];\n    [super dealloc];" in dealloc),
          (True, True))
    # The film's surface points back at its player the same way, and the
    # player has always cleared that one.
    gone = player[player.index("- (void)ios32LetGoOfItsOwn {"):]
    gone = gone[:gone.index("\n}\n")]
    check("as the player's -dealloc clears its surface's",
          "if (_view) {\n        _view->ios32_player = nil;" in gone, True)
    check("and these three are the only unretained pointers of the film's classes",
          read_source("core/src/bridge/objc_bridge/standins_movie.mm")
          .count("__unsafe_unretained "), 3)


@tier("anywhere")
def check_a_films_holder_is_laid_out_again_when_its_window_turns() -> None:
    """A film is turned by the turn its window has now, not the one it had.

    The holder turns its film back by its window's transform when UIKit lays
    the holder out, which is when the holder's own bounds change. A window is
    turned after that with its bounds as they were: the launcher's fit, and a
    guest that sends the film's own window a half turn right after -play. The
    film stayed as the earlier turn left it, a quarter out, in a band across
    the middle of the screen. Which turn the holder read was the order of two
    things in one turn of the run loop, which no process here can run: the
    wiring is read.
    """
    print("\na film's holder is laid out again when its window turns")
    src = read_source("core/src/bridge/objc_bridge.mm")
    moved = src[src.index("@implementation Ios32MovieHolderView\n- (void)didMoveToWindow {"):]
    moved = moved[:moved.index("\n}\n")]
    check("a holder is listed while it is in a window, and not kept by the list",
          ("if (self.window) [holders addObject:self];" in moved,
           "else [holders removeObject:self];" in moved,
           "holders = [[NSHashTable weakObjectsHashTable] retain];" in src),
          (True, True, True))
    # UIKit moves the holder inside the guest's send, and the weak list reads
    # the holders it names as it adds one or takes one off -- this one too --
    # each a retain and an autorelease, into the guest's pool otherwise.
    check("...and is listed and taken off in a pool of its own",
          0 <= moved.find("@autoreleasepool {\n        @synchronized(holders) {")
          < moved.find("[holders addObject:self];"), True)
    again = src[src.index("static void Ios32LayFilmsOutAgain(UIWindow* window) {"):]
    again = again[:again.index("\n}\n")]
    check("the holders in a window -- or all of them -- are laid out again, the list "
          "read inside a pool of its own",
          ("if (h.window && (!window || h.window == window)) [h setNeedsLayout];" in again,
           "@autoreleasepool {" in again,
           again.index("@autoreleasepool {") < again.index("holders.allObjects")
           if "@autoreleasepool {" in again and "holders.allObjects" in again else False),
          (True, True, True))
    b = src.index("static dispatch_once_t movie_once;")
    hook = src[b:src.index('SEL present = sel_registerName("presentMoviePlayerViewControllerAnimated:");', b)]
    check("-setTransform: is put on UIWindow itself, which calls what was there and then "
          "has that window's films laid out",
          ("Class wc = [UIWindow class];" in hook,
           "SEL turn = @selector(setTransform:);" in hook,
           "if (twas && !class_addMethod(wc, turn, tnow, method_getTypeEncoding(had)))\n"
           "                method_setImplementation(had, tnow);" in hook,
           "((void (*)(id, SEL, CGAffineTransform))twas)(\n"
           "                    self, turn, Ios32WindowTurn(self, t));\n"
           "                Ios32LayFilmsOutAgain(self);" in hook),
          (True, True, True, True))
    # UIView's own is what every view of every guest is sent on each frame of
    # an animation.
    check("...and nothing is put on UIView's: added to UIWindow first, replaced only "
          "where UIWindow has one of its own",
          ("[UIView class]" in hook,
           hook.index("class_addMethod(wc, turn, tnow") < hook.index("method_setImplementation(had, tnow)")
           if "class_addMethod(wc, turn, tnow" in hook else False),
          (False, True))
    holder = src[src.index("@implementation Ios32MovieHolderView"):]
    holder = holder[:holder.index("@end")]
    check("the layout still reads the turn the window has as it runs",
          "const CGAffineTransform t = self.window ? self.window.transform" in holder, True)
    # And the views between the holder and its window, which the launcher's
    # settle turns or takes a turn off: nothing sets the window's transform
    # there.
    chrome = read_source("ios32/GuestChrome.swift")
    settle = chrome[chrome.index("    static func settleGuestWindows() {"):]
    settle = settle[:settle.index("\n    }\n")]
    runtime = read_source("core/host/guest_runtime.mm")
    check("a settle of the guest's windows ends by having every film laid out again",
          (settle.rstrip().endswith("Ios32Runtime.layFilmsOutAgain()"),
           settle.index("settleGuestBars()") < settle.index("Ios32Runtime.layFilmsOutAgain()")
           if "Ios32Runtime.layFilmsOutAgain()" in settle else False,
           "+ (void)layFilmsOutAgain {\n    ios32::layFilmsOutAgain();\n}" in runtime,
           "void layFilmsOutAgain() { Ios32LayFilmsOutAgain(nil); }" in src),
          (True, True, True, True))


@tier("anywhere")
def check_a_guests_turn_of_a_films_window_is_kept_over_the_fit() -> None:
    """The window a 3.1-era film plays in keeps the turn its guest gives it.

    That window was MediaPlayer's on a device, upright like the app's own, and
    a guest that turned it turned it in those terms: one sends it a half turn
    after -play and lays a button over the film for a window so turned. Here
    the same transform carries the launcher's fit, so the guest's send
    replaced the fit until the next settle, and the settle then dropped the
    guest's turn. Whose send a -setTransform: is, and what the launcher then
    places, are msgSend's and UIKit's to say: the wiring is read.
    """
    print("\na guest's turn of a film's window is kept over the fit")
    src = read_source("core/src/bridge/objc_bridge.mm")
    up = src[src.index("- (void)ios32PutUpOwnWindow {"):]
    up = up[:up.index("\n}\n")]
    down = src[src.index("- (void)ios32TakeDownOwnWindow {"):]
    down = down[:down.index("\n}\n")]
    check("a film's window is marked as it is made and counted while it is up",
          ("Ios32MarkFilmWindow(_ownWindow);" in up,
           up.index("Ios32MarkFilmWindow(_ownWindow);") < up.index("bridge->putUpSystemWindow(")
           if "Ios32MarkFilmWindow(_ownWindow);" in up else False,
           "Ios32FilmWindowWentDown(_ownWindow);" in down,
           '[window.layer setValue:@YES forKey:@"ios32FilmWindow"];\n'
           "    g_ios32_film_windows.fetch_add(1, std::memory_order_relaxed);" in src),
          (True, True, True, True))
    # What is kept, and what the window is then given, is run by
    # check_a_window_the_app_turned_is_where_the_device_has_it.
    says = src[src.index("static void Ios32GuestTurnsAWindow(id receiver, bool its_own) {"):]
    says = says[:says.index("\n}\n")]
    check("a film's window has a switch of its own, and is one whoever made it",
          ('const bool film = [((UIWindow*)receiver).layer valueForKey:@"ios32FilmWindow"] != nil;' in says,
           "if (!(film ? Ios32FilmWindowTurnKept() : its_own && Ios32WindowTurnKept())) return;" in says,
           'getenv("IOS32_FILM_WINDOW_TURN")' in src),
          (True, True, True))
    b = src.index("static dispatch_once_t movie_once;")
    hook = src[b:src.index('SEL present = sel_registerName("presentMoviePlayerViewControllerAnimated:");', b)]
    check("-[UIWindow setTransform:] sets what that answers",
          "self, turn, Ios32WindowTurn(self, t));" in hook, True)
    chrome = read_source("ios32/GuestChrome.swift")
    resting = chrome[chrome.index("    private static func resting(_ w: UIWindow) -> CGAffineTransform {"):]
    resting = resting[:resting.index("\n    }\n")]
    check("and every later placement by the launcher lays its fit over the kept turn",
          ("if let turn = guestsTurn(of: w) { return turn.concatenating(fit) }" in resting,
           "let fit = launchersFit(w)" in resting,
           resting.rstrip().endswith("return fit")),
          (True, True, True))
    doc = read_source("docs/debugging.md")
    check("the switch is written down", "- `IOS32_FILM_WINDOW_TURN=0` sets on the window" in doc, True)


_WINDOW_PLACES_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_window_the_app_turned_is_where_the_device_has_it: what a guest reads of
// its window and does to it, cut from core/src/bridge/objc_bridge/window_places.mm,
// against UIKit's own answers for the same view with no fit on it.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <initializer_list>
// The program has no window of its own; a plain view stands for one.
@interface PlainWindow : UIView
@end
#define UIWindow PlainWindow
#define NSLog(...) ((void)0)
static bool g_landscape;
namespace ios32 { static bool screenFollowsOrientation() { return g_landscape; } }
@@CUT@@
@implementation PlainWindow
// As bind_classes.mm puts it on UIWindow.
- (void)setTransform:(CGAffineTransform)t { [super setTransform:Ios32WindowTurn(self, t)]; }
@end

static UIView* g_screen;
static CGAffineTransform g_fit;
static const CGSize kSize = {320, 568};
// The launcher's placement: the guest's turn, then the fit, about the middle of
// its screen (GuestTransition.place; that one is run in launcher.py).
static void place(PlainWindow* w, CGPoint device_middle) {
    const CGRect was = w.frame;
    if (!Ios32WindowIsFitted(w)) Ios32KeepGuestsOrigin(w, was.origin);
    const CGFloat dx = device_middle.x - kSize.width / 2, dy = device_middle.y - kSize.height / 2;
    const CGAffineTransform turn = CGAffineTransformConcat(Ios32GuestsTurnOf(w), g_fit);
    w.transform = turn;
    w.center = CGPointMake(437 + g_fit.a * dx + g_fit.c * dy, 191 + g_fit.b * dx + g_fit.d * dy);
}
static NSString* rect(CGRect r) {
    return [NSString stringWithFormat:@"%ld,%ld %ldx%ld", lround(r.origin.x), lround(r.origin.y),
                                      lround(r.size.width), lround(r.size.height)];
}
static NSString* turned(CGAffineTransform t) {
    return [NSString stringWithFormat:@"%ld %ld %ld %ld %ld %ld", lround(t.a * 100), lround(t.b * 100),
                                      lround(t.c * 100), lround(t.d * 100), lround(t.tx), lround(t.ty)];
}
// Where a corner of the view is on the glass, for one with no fit through the fit.
static NSString* onTheGlass(UIView* w, bool through) {
    NSMutableString* all = [NSMutableString string];
    const CGSize s = w.bounds.size;
    for (CGPoint corner : {CGPointZero, CGPointMake(s.width, 0), CGPointMake(s.width, s.height)}) {
        CGPoint p = [w convertPoint:corner toView:g_screen];
        if (through) {
            const CGFloat dx = p.x - kSize.width / 2, dy = p.y - kSize.height / 2;
            p = CGPointMake(437 + g_fit.a * dx + g_fit.c * dy, 191 + g_fit.b * dx + g_fit.d * dy);
        }
        [all appendFormat:@"%ld,%ld ", lround(p.x), lround(p.y)];
    }
    return all;
}

int main() {
    @autoreleasepool {
        g_screen = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 874, 402)];
        const CGFloat k = 1.194;
        NSArray* fits = @[ @"scaled", @"turned left", @"turned right" ];
        for (NSString* fit in fits) {
            g_fit = CGAffineTransformMakeScale(k, k);
            if (fit != fits[0]) g_fit = CGAffineTransformRotate(g_fit, fit == fits[1] ? -M_PI_2 : M_PI_2);
            for (NSString* how in @[ @"screen", @"small" ]) {
                const CGRect made = [how isEqual:@"screen"] ? CGRectMake(0, 0, 320, 568) : CGRectMake(80, 200, 160, 100);
                UIView* device = [[UIView alloc] initWithFrame:made];
                PlainWindow* w = [[PlainWindow alloc] initWithFrame:made];
                [g_screen addSubview:device];
                [g_screen addSubview:w];
                __block int steps = 0;
                __block NSMutableArray* wrong = [NSMutableArray array];
                void (^same)(NSString*) = ^(NSString* step) {
                    ++steps;
                    NSString* reads = [NSString stringWithFormat:@"%@ | %@ | %@", turned(Ios32GuestsTurnOf(w)),
                                                                 rect(Ios32GuestsFrameOf(w)), rect(w.bounds)];
                    NSString* wants = [NSString stringWithFormat:@"%@ | %@ | %@", turned(device.transform),
                                                                 rect(device.frame), rect(device.bounds)];
                    const CGPoint middle = Ios32GuestsMiddleOf(w);
                    if (![reads isEqual:wants]) [wrong addObject:[NSString stringWithFormat:@"%@ reads %@ for %@", step, reads, wants]];
                    if (fabs(middle.x - device.center.x) > 0.5 || fabs(middle.y - device.center.y) > 0.5)
                        [wrong addObject:[NSString stringWithFormat:@"%@ middle %g,%g for %g,%g", step, middle.x, middle.y,
                                                                    device.center.x, device.center.y]];
                    if (Ios32WindowIsFitted(w) && ![onTheGlass(w, false) isEqual:onTheGlass(device, true)])
                        [wrong addObject:[NSString stringWithFormat:@"%@ on the glass %@for %@", step, onTheGlass(w, false),
                                                                    onTheGlass(device, true)]];
                };
                void (^turn)(NSString*, CGAffineTransform) = ^(NSString* step, CGAffineTransform t) {
                    device.transform = t;
                    // msgSend's word, then the send.
                    Ios32GuestTurnsAWindow(w, true);
                    w.transform = t;
                    same(step);
                };
                void (^bound)(NSString*, CGSize) = ^(NSString* step, CGSize s) {
                    device.bounds = (CGRect){CGPointZero, s};
                    Ios32GuestBoundsItsWindow(w, s);
                    w.bounds = (CGRect){CGPointZero, s};
                    same(step);
                };
                void (^frame)(NSString*, CGRect) = ^(NSString* step, CGRect f) {
                    device.frame = f;
                    if (Ios32WindowIsFitted(w)) Ios32GuestFramesItsWindow(w, f);
                    else w.frame = f;
                    same(step);
                };
                void (^move)(NSString*, CGPoint) = ^(NSString* step, CGPoint c) {
                    device.center = c;
                    if (Ios32WindowIsFitted(w)) Ios32GuestMovesItsWindow(w, c);
                    else w.center = c;
                    same(step);
                };
                const CGSize up = made.size, wide = CGSizeMake(made.size.height, made.size.width);
                const CGAffineTransform right = CGAffineTransformMake(0, 1, -1, 0, 0, 0);
                same(@"made");
                // Turned before it is placed, as a game does while it starts.
                turn(@"turned as made", right);
                bound(@"wide as made", wide);
                place(w, device.center);
                same(@"placed turned");
                turn(@"level", CGAffineTransformIdentity);
                bound(@"upright", up);
                place(w, device.center);
                same(@"placed level");
                turn(@"turned", right);
                bound(@"wide", wide);
                move(@"moved", CGPointMake(100, 200));
                frame(@"framed", CGRectMake(40, 60, 200, 120));
                place(w, device.center);
                same(@"placed again");
                turn(@"halved", CGAffineTransformMakeScale(0.5, 0.5));
                frame(@"framed at half", CGRectMake(40, 60, 160, 240));
                turn(@"shifted", CGAffineTransformMake(0.5, 0, 0, 0.5, 30, -20));
                move(@"moved shifted", CGPointMake(200, 300));
                turn(@"nothing", CGAffineTransformMakeScale(0, 0));
                turn(@"whole again", CGAffineTransformIdentity);
                frame(@"framed level", CGRectMake(20, 30, 160, 100));
                printf("%s %s: %d steps, %s\n", how.UTF8String, fit.UTF8String, steps,
                       wrong.count ? [wrong componentsJoinedByString:@"; "].UTF8String : "all as UIKit has them");
            }
        }
        // A placement of the launcher's is not the guest's.
        g_fit = CGAffineTransformMakeScale(k, k);
        PlainWindow* w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        w.transform = g_fit;
        printf("the launcher's own: %s, fitted %d\n", turned(Ios32GuestsTurnOf(w)).UTF8String, Ios32WindowIsFitted(w));
        // One the launcher showed what had reached beyond the screen of, given another frame.
        w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        place(w, CGPointMake(160, 284));
        for (NSString* mark in @[ @"", @"ios32BeyondTheScreen" ]) {
            if (mark.length) [w.layer setValue:@YES forKey:mark];
            w.bounds = CGRectMake(0, 10, 320, 568);
            Ios32GuestFramesItsWindow(w, CGRectMake(0, 0, 320, 568));
            printf("framed again%s: from %g, marked %d\n", mark.length ? ", having reached beyond" : "",
                   w.bounds.origin.y, [w.layer valueForKey:@"ios32BeyondTheScreen"] != nil);
        }
        // One that is no window of the guest's, or a film's by its own switch.
        Ios32GuestTurnsAWindow(w, false);
        w.transform = CGAffineTransformMakeRotation(M_PI);
        printf("not the guest's: %s\n", turned(Ios32GuestsTurnOf(w)).UTF8String);
        [w.layer setValue:@YES forKey:@"ios32FilmWindow"];
        w.transform = g_fit;
        Ios32GuestTurnsAWindow(w, false);
        w.transform = CGAffineTransformMakeRotation(M_PI);
        printf("a film's: %s, carries %s\n", turned(Ios32GuestsTurnOf(w)).UTF8String, turned(w.transform).UTF8String);
        // A guest handed the landscape screen: the window is that shape already
        // when it is turned, and covers the screen as the device's did.
        g_landscape = true;
        w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 568, 320)];
        w.transform = g_fit;
        Ios32GuestTurnsAWindow(w, true);
        w.transform = CGAffineTransformMake(0, 1, -1, 0, 0, 0);
        printf("handed the landscape: %s, middle %g,%g\n", rect(Ios32GuestsFrameOf(w)).UTF8String,
               Ios32GuestsMiddleOf(w).x, Ios32GuestsMiddleOf(w).y);
        Ios32GuestTurnsAWindow(w, true);
        w.transform = CGAffineTransformIdentity;
        printf("and level again: %s\n", rect(Ios32GuestsFrameOf(w)).UTF8String);
    }
    return 0;
}
"""


@tier("mac")
def check_a_window_the_app_turned_is_where_the_device_has_it() -> None:
    """What a guest reads of its window, and where what it does to it puts it, are UIKit's with the fit left out.

    A window of the era lay in the upright screen with nothing between the two.
    A game of iPhone OS 2 read its window's transform as it started, added a
    quarter turn and gave that to its GL view, and another turned the window
    itself a quarter and gave it 480x320 bounds. Here the window's one
    transform is the launcher's fit: the first was answered with the fit and
    its picture came up on its side and cut, and the second's turn was gone at
    the next placement. An iPhone 5 answers the identity, or what the app set,
    whatever the bar and the root controller are (Devprobe's fw_window_turn).

    The functions behind msgSend's arms are cut from window_places.mm and run
    in Mac Catalyst's UIKit on a view that stands for the window, beside one
    with no fit that the same is done to by UIKit alone: at every step the
    transform, the frame, the bounds and the middle are that one's, and the
    corners are where the fit puts that one's. With each of the launcher's
    three fits, for a window the screen's size and a small one.
    """
    print("\na window the app turned is where the device has it")
    whole = read_source("core/src/bridge/objc_bridge/window_places.mm")
    cut = whole[whole.index("static NSString* const kIos32GuestTurn"):]
    error, said = _catalyst_run(_WINDOW_PLACES_DRIVER.replace("@@CUT@@", cut), "window_places")
    check("the functions build and run", error, "")
    if error:
        return
    lines = dict(said)
    check("every step reads as UIKit's own and lies where the fit puts it",
          {k: v for k, v in lines.items() if k.startswith(("screen ", "small "))},
          {f"{how} {fit}": "19 steps, all as UIKit has them"
           for how in ("screen", "small") for fit in ("scaled", "turned left", "turned right")})
    check("a placement of the launcher's leaves the guest's turn alone, and so does a send that is not the guest's",
          (lines.get("the launcher's own"), lines.get("not the guest's")),
          ("100 0 0 100 0 0, fitted 1", "100 0 0 100 0 0"))
    check("a frame given again begins its bounds at nothing where the launcher had moved them, and only there",
          (lines.get("framed again"), lines.get("framed again, having reached beyond")),
          ("from 10, marked 0", "from 0, marked 0"))
    check("a film's window is turned by the guest whoever made it",
          lines.get("a film's"), "-100 0 0 -100 0 0, carries -119 0 0 -119 0 0")
    check("a window the launcher made the landscape's shape covers the upright screen under the quarter turn",
          (lines.get("handed the landscape"), lines.get("and level again")),
          ("0,0 320x568, middle 160,284", "0,0 568x320"))
    send = read_source("core/src/bridge/objc_bridge/msgsend_body_3.mm")
    arm = _part(send, "        // The guest's own turn of one of its windows, or of the window a film",
                "        // A turn of a view straight in one of the guest's windows, which may")
    check("msgSend keeps the turn of a window of the guest's or one not shown yet, never of UIKit's own class",
          ("made == [UIWindow class] || isSynthesisedClass((const void*)made);" in arm,
           _in_order_text(arm, "Ios32GuestTurnsAWindow((id)receiver, its_own);",
                          "if (its_own) Ios32AGuestTurnsItsWindow(w);")),
          (True, True))
    # The arm comes before the guest's own methods are looked for: a turn noted
    # for a method that never calls super would be taken for the launcher's next.
    check("...unless the window's class has a method of its own for it, whose send to super is the one kept",
          "(super || !guestImplements((void*)receiver, sel_name))) {" in arm, True)
    check("...moves a placed one by the guest's points, outside its section, and notes the bounds it is given",
          _in_order_text(arm, "Ios32GuestBoundsItsWindow(w, CGSizeMake(two[0], two[1]));",
                         "} else if (Ios32WindowIsFitted(w)) {", "HostCall outside(*this);",
                         "Ios32GuestMovesItsWindow(w, CGPointMake(two[0], two[1]));"), True)
    read = read_source("core/src/bridge/objc_bridge/msgsend_body_5.mm")
    check("...and answers -transform with the guest's own, -center with the middle on its screen where the "
          "window is turned or small, but for a class of the guest's that answers -transform itself",
          ("const CGAffineTransform t = Ios32GuestsTurnOf((UIWindow*)receiver);" in read,
           "Ios32MiddleIsTheScreens((UIWindow*)receiver))\n"
           "            middle = Ios32GuestsMiddleOf((UIWindow*)receiver);" in read,
           "if ((super || class_getMethodImplementation(object_getClass((id)receiver),\n"
           "                                                    @selector(transform)) == views) &&" in read),
          (True, True, True))
    chrome = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    again = _part(chrome, "static void Ios32AGuestTurnsItsWindow(UIWindow* window) {")
    check("...and the window is asked about and placed again once the send has gone",
          _in_order_text(again, "dispatch_async(dispatch_get_main_queue(), ^{",
                         "(void)reconsiderUprightWindow((void*)window);",
                         "if (g_upright_window_hook) g_upright_window_hook((void*)window);"), True)
    check("the switch is written down", "- `IOS32_WINDOW_TURN=0` " in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_bluetooth_has_its_usage_string() -> None:
    """The launcher carries a Bluetooth usage string, so CoreBluetooth asks.

    Without NSBluetoothAlwaysUsageDescription, iOS ends the whole process the
    moment a guest makes a CBCentralManager or CBPeripheralManager: an abort
    with payload inside CoreBluetooth, on the main queue, with no log line
    from the guest before it. A guest that makes a peripheral manager for
    beacon tags as it starts died on the phone a second in. With the
    string, the guest's request is a system prompt the person answers.
    """
    print("\nBluetooth has its usage string")
    import json
    info = launcher_info()
    check("the bundle carries NSBluetoothAlwaysUsageDescription",
          bool(info.get("NSBluetoothAlwaysUsageDescription")), True)
    strings = json.loads((ROOT / "ios32/InfoPlist.xcstrings").read_text())["strings"]
    ja = (strings.get("NSBluetoothAlwaysUsageDescription", {}).get("localizations", {})
          .get("ja", {}).get("stringUnit", {}).get("value", ""))
    check("...said in Japanese as the camera's and the microphone's are",
          ("Bluetooth" in ja, ja.startswith("起動したアプリが、"), ja.endswith("しようとしています。")),
          (True, True, True))



@tier("anywhere")
def check_a_replay_share_screen_opens_the_share_sheet() -> None:
    """A replay recorder's share buttons open the share sheet with the recording.

    Kamcord's share screen signs in to Twitter through the system account iOS
    11 removed ("sign in under Settings > Twitter", a page no phone has), and
    its share button uploads to the SDK's servers, which no longer answer.
    Every button on it ends in an alert or a spinner. Each now opens the
    share sheet with the movie on disk and the title typed, and the sheet
    hands the file to whatever the person picks.
    """
    print("\na replay's share screen opens the share sheet")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static void ios32RewireReplayShareScreen(Class cls, const std::string& name) {")
    rewire = src[i:src.index("\n}\n", i)]
    check("the share screen is found by the guest's own name for the class",
          'if (name != "KCShareViewController") return;' in rewire, True)
    check("...and its four service buttons and its share button are taken",
          (all(f'"{a}"' in rewire for a in ("mediaButton1Pressed", "mediaButton2Pressed",
                                             "mediaButton3Pressed", "mediaButton4Pressed",
                                             "shareButtonPressed")),
           "if (!class_getInstanceMethod(cls, s)) continue;" in rewire,
           'class_replaceMethod(cls, s, (IMP)ios32KamcordShareSheet, "v@:");' in rewire),
          (True, True, True))
    # Each launch: a class kept from an earlier launch has its methods put back.
    reg = src[src.index("void* ObjCBridge::materialiseClass(uint32_t guest_class"):]
    reg = reg[:reg.index("\n}\n")]
    check("...after the guest's methods are on the class, on every launch",
          reg.index("addGuestMethods((void*)cls, memory_.read<uint32_t>(mro + kRoMethods), true);")
          < reg.index("ios32RewireReplayShareScreen(cls, name);"), True)
    # The stand-in is UIKit's and is compiled for the phone only; the host
    # build has no such function to call.
    check("...and called only where UIKit is",
          "#if TARGET_OS_IPHONE\n    ios32RewireReplayShareScreen(cls, name);\n#endif" in reg, True)
    j = src.index("static NSURL* ios32KamcordRecording(id video) {")
    rec = src[j:src.index("\n}\n", j)]
    check("the recording is the finished movie, then the merged one, then a clip",
          (rec.index('"convertedVideoLocalURL"') < rec.index('"mergedVideoLocalURL"')
           < rec.index('"videoClipLocalURLs"'),
           "URLByResolvingSymlinksInPath" in rec,
           "fileExistsAtPath:real.path" in rec),
          (True, True, True))
    k = src.index("static void ios32KamcordShareSheet(id self, SEL _cmd) {")
    sheet = src[k:src.index("\n}\n", k)]
    check("...handed to the share sheet with the typed title, from the host's window",
          ("initWithActivityItems:items" in sheet,
           "[items addObject:title];" in sheet,
           "[items addObject:file];" in sheet,
           "UIViewController* presenter = Ios32HostPresenter();" in sheet,
           "pop.permittedArrowDirections = 0;" in sheet),
          (True, True, True, True, True))
    check("...once at a time, and nothing without a recording",
          ("isKindOfClass:UIActivityViewController.class]) return;" in sheet,
           "if (!file || !presenter) {" in sheet),
          (True, True))
    # A post that arrives without its words is either the field read empty or
    # the receiving app leaving the text out; the log says which.
    check("...and the log says whether a title went with it, and why not",
          ('@"a title of %lu characters"' in sheet,
           '@"no title (no title field)"' in sheet,
           '@"no title (the field is empty)"' in sheet),
          (True, True, True))


@tier("mac")
def check_a_film_asked_to_be_fullscreen_is_put_up_over_the_window() -> None:
    """A film whose guest asks for fullscreen is put up over the guest's
    window, upright on the display, and put back when fullscreen is left.

    -setFullscreen: and -setFullscreen:animated: were empty and -isFullscreen
    answered no: the film stayed in the view the guest put it in. A guest
    written for the property puts the player's view in a window UIKit never
    turned, with the frame of a landscape screen and no turn, and counted on
    fullscreen for the rest; its film came up a quarter out and cut off at
    the window's edge.

    Which films are taken out of their view is one function in the core,
    asked through **m32run --film-fullscreen** as
    <sdk>:<asked>:<held>:<own window>; IOS32_FILM_FULLSCREEN=0 answers
    "inline" to all. Windows and views are UIKit's and no process here makes
    them: the going up, the coming down and the order of the notifications
    are read.
    """
    print("\na film asked to be fullscreen is put up over the guest's window")
    asked = ["700:1:0:0", "302:1:0:0", "400:1:0:0", "700:1:1:0", "700:1:0:1", "700:0:0:0",
             "300:1:0:0", "301:1:0:0", "0:1:0:0", "700:1:0", "700:1:0:0x"]
    r = subprocess.run([str(M32RUN), "--film-fullscreen", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such arm, and no film was ever taken out of its view.
    check("asked by a guest of 3.2 or later it takes the screen; not in a holder, not in a "
          "window of its own already, not unasked, and not for an earlier guest",
          [got.get(a) for a in asked],
          ["screen", "screen", "screen", "inline", "inline", "inline",
           "inline", "inline", "inline", "?", "?"])
    env = dict(os.environ, IOS32_FILM_FULLSCREEN="0")
    r = subprocess.run([str(M32RUN), "--film-fullscreen", "700:1:0:0", "302:1:0:0"],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_FILM_FULLSCREEN=0 leaves every film where the guest put it",
          [got.get(a) for a in ("700:1:0:0", "302:1:0:0")], ["inline", "inline"])
    src = read_source("core/src/bridge/objc_bridge.mm")
    player = src[src.index("@implementation Ios32MoviePlayer\n"):]
    player = player[:player.index("\n@end")]

    def method(head: str) -> str:
        at = player.find(head)
        return player[at:player.index("\n}\n", at)] if at >= 0 else ""

    setter = method("- (void)setFullscreen:(BOOL)full animated:(BOOL)animated {")
    check("the setters are no longer empty: a yes is kept and acted on, a no leaves "
          "fullscreen and says so, on the main thread",
          ("- (void)setFullscreen:(BOOL)full { }" in player,
           "- (void)setFullscreen:(BOOL)full { [self setFullscreen:full animated:NO]; }" in player,
           "if (!_view.window) return;\n        _fullscreenAsked = YES;\n"
           "        [self ios32GoFullscreenIfDue];" in setter,
           "if ([self ios32LeaveFullscreen])\n"
           '        [self ios32SayFullscreen:"MPMoviePlayerDidExitFullscreenNotification"];'
           in setter,
           "if (![NSThread isMainThread]) {" in setter,
           "- (BOOL)isFullscreen { return _fullscreen; }" in player),
          (False, True, True, True, True, True))
    go = method("- (void)ios32GoFullscreenIfDue {")
    check("it goes up for a view that is in a window, where the core says so",
          ("if (!_view || !_view.window || _ended || _movingFilm) return;" in go,
           "if (!ios32::filmTakesTheScreen(Ios32GuestSdk(), _fullscreenAsked, "
           "[self ios32FilmIsHeld],\n"
           "                                   _ownWindow != nil))\n        return;" in go),
          (True, True))
    order = ["_putAt = was_in ? [was_in.subviews indexOfObjectIdenticalTo:film] : 0;",
             "_putTransform = film.transform;",
             '[self ios32SayFullscreen:"MPMoviePlayerWillEnterFullscreenNotification"];',
             "Ios32MarkFilmWindow(_ownWindow);",
             "[_ownWindow addSubview:holder];",
             "[holder addSubview:film];",
             "bridge->putUpSystemWindow((void*)_ownWindow);",
             '[self ios32SayFullscreen:"MPMoviePlayerDidEnterFullscreenNotification"];']
    at = [go.find(o) for o in order]
    check("...where the view was is written down, will-enter is said, the film goes into a "
          "holder in a marked window of its own over the app's, and did-enter is said",
          (all(a >= 0 for a in at), at == sorted(at),
           "for (void* w : bridge->guestWindows()) over = (UIWindow*)w;" in go,
           "[[Ios32MovieHolderView alloc] initWithFrame:_ownWindow.bounds]" in go,
           "[_putIn addObject:was_in];" in go,
           "NSPointerFunctionsWeakMemory |" in go),
          (True, True, True, True, True, True))
    leave = method("- (BOOL)ios32LeaveFullscreen {")
    order = ["if (!_fullscreen) return NO;",
             "_fullscreen = NO;\n    _fullscreenAsked = NO;",
             "[self ios32TakeDownOwnWindow];",
             "film.bounds = _putBounds;",
             "film.transform = _putTransform;",
             "[back insertSubview:film atIndex:MIN(_putAt, back.subviews.count)];"]
    at = [leave.find(o) for o in order]
    check("leaving takes the window down and puts the view back where the guest had it, as "
          "it was, and says nothing itself",
          (all(a >= 0 for a in at), at == sorted(at),
           "film.center = _putCenter;" in leave, "film.autoresizingMask = _putMask;" in leave,
           "back = [[_putIn anyObject] retain];" in leave, "ios32SayFullscreen" in leave),
          (True, True, True, True, True, False))
    # The weak table the view's place is kept in is written and read in pools
    # of the player's own, from the guest's send: the table reads back what
    # it holds as a retain and an autorelease -- as it grows to take its first
    # entry, and as it is asked for one -- which in the guest's pool kept the
    # guest's view. The view read is held across the move and let go of after.
    named = go.find("@autoreleasepool {\n        if (was_in) [_putIn addObject:was_in];\n    }")
    read = leave.find("@autoreleasepool {\n        back = [[_putIn anyObject] retain];\n    }")
    check("...the view's place is written and read in pools of its own, and the view read is "
          "held across the move and let go of after",
          (named >= 0, read >= 0,
           0 <= read < leave.find("[back insertSubview:film") < leave.find("[back release];")),
          (True, True, True))
    order = ['if (_fullscreen) [self ios32SayFullscreen:"MPMoviePlayerWillExitFullscreenNotification"];',
             "if ([self ios32LeaveFullscreen])\n"
             '        [self ios32SayFullscreen:"MPMoviePlayerDidExitFullscreenNotification"];']
    at = [setter.find(o) for o in order]
    check("...a guest that asks for no fullscreen is told will-exit before and did-exit after",
          (all(a >= 0 for a in at), at == sorted(at)), (True, True))
    fin = method("- (void)ios32FinishWithReason:(NSInteger)reason {")
    order = ["const BOOL was_fullscreen = [self ios32LeaveFullscreen];",
             '"MPMoviePlayerPlaybackDidFinishNotification"',
             '[self ios32SayFullscreen:"MPMoviePlayerWillExitFullscreenNotification"];',
             '[self ios32SayFullscreen:"MPMoviePlayerDidExitFullscreenNotification"];']
    at = [fin.find(o) for o in order]
    check("a film that ends leaves fullscreen before its finish is said, and will-exit and "
          "did-exit follow the finish",
          (all(a >= 0 for a in at), at == sorted(at)), (True, True))
    stop = method("- (void)stop {")
    check("...and a stop that says no finish leaves it too",
          ("const BOOL was_fullscreen = [self ios32LeaveFullscreen];" in stop,
           stop.find("if (sdk >= 302 && sdk < 400) {")
           < stop.find("const BOOL was_fullscreen = [self ios32LeaveFullscreen];")
           < stop.find("[self ios32FinishWithReason:0];")),
          (True, True))
    held = method("- (BOOL)ios32FilmIsHeld {")
    check("a film in a film controller's holder is not put up a second time",
          ("for (UIView* v = _view.superview; v; v = v.superview)" in held,
           "[Ios32MovieHolderView class]" in held), (True, True))
    follows = method("- (void)ios32FullscreenFollowsTheView {")
    check("a fullscreen film the guest takes out of its window has the window taken down, on the "
          "next turn",
          ("if (self.window) [ios32_player ios32SurfaceReachedWindow];\n"
           "    else [ios32_player ios32SurfaceLeftItsWindow];" in src,
           "- (void)ios32SurfaceLeftItsWindow { [self ios32FullscreenFollowsTheView]; }" in player,
           "[self ios32AutoplayIfDue];\n    [self ios32FullscreenFollowsTheView];" in player,
           "if (_movingFilm || !_fullscreen) return;" in follows,
           "dispatch_async(dispatch_get_main_queue(), ^{" in follows,
           "if (_fullscreen && _ownWindow && _view.window != _ownWindow) {" in follows,
           "bridge->takeDownSystemWindow((void*)gone);" in follows,
           "removeFromSuperview" in follows),
          (True, True, True, True, True, True, True, False))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says", "- `IOS32_FILM_FULLSCREEN=0` leaves" in doc, True)


@tier("anywhere")
def check_a_film_says_what_it_is_in_the_devices_order() -> None:
    """What a film's player tells once the file is open, and as the app stops it.

    An app waits for the one notification it needs: for the media types, to tell a
    song from a film; for ready for display, to bring its view up. Neither was
    posted, and -movieMediaTypes was no method of the player at all. The order is
    the iPhone 5's (tools/devprobe's fw_movie), where `play` and the rest of the
    app's part is measured too.
    """
    print("\na film says what it is in the device's order")
    src = read_source("core/src/bridge/objc_bridge.mm")
    player = src[src.index("@implementation Ios32MoviePlayer\n"):]
    player = player[:player.index("\n@end\n")]

    def method(start: str) -> str:
        at = player.find("\n" + start)
        return player[at:player.index("\n}\n", at)] if at >= 0 else ""

    told = method("- (void)ios32SayWhatIsKnownOf:(AVPlayerItem*)item {")
    order = ["_sourceType = ", '"MPMovieSourceTypeAvailableNotification"', "_mediaTypes = 1 | 2;",
             '"MPMovieMediaTypesAvailableNotification"', '"MPMovieDurationAvailableNotification"',
             '"MPMoviePlayerNowPlayingMovieDidChangeNotification"', "_loadState = 1 | 2;",
             "[self ios32AutoplayIfDue];", '"MPMoviePlayerLoadStateDidChangeNotification"',
             '"MPMovieNaturalSizeAvailableNotification"',
             '"MPMediaPlaybackIsPreparedToPlayDidChangeNotification"',
             '@"MPMoviePlayerContentPreloadDidFinishNotification"', "[self ios32SayReadiness];"]
    at = [told.find(o) for o in order]
    check("each thing as it is known, in the order of the device",
          (all(a >= 0 for a in at), at == sorted(at)), (True, True))
    check("...and no more of it once a handler gave the player another film",
          "if (_player.currentItem == item) [self ios32Say:symbol];" in told, True)
    ready = method("- (void)ios32SayReadiness {")
    check("ready for display is said as it changes, by the layer's own word",
          ('"MPMoviePlayerReadyForDisplayDidChangeNotification"' in ready,
           "if (_saidReady == ready) return;" in ready,
           'forKeyPath:@"readyForDisplay" options:0' in player,
           'removeObserver:self forKeyPath:@"readyForDisplay"' in player),
          (True, True, True, True))
    stop, shut = method("- (void)stop {"), method("- (void)ios32CloseTheFilm {")
    check("a film the app stops is closed, whether it had ended or not",
          (stop.count("[self ios32CloseTheFilm];"), "_loadState = 0;" in shut,
           '"MPMoviePlayerLoadStateDidChangeNotification"' in shut), (4, True, True))
    check("...and opened again as it is played or prepared",
          ("[self ios32OpenAgain];" in method("- (void)play {"),
           "[self ios32OpenAgain];" in method("- (void)prepareToPlay {"),
           "[self ios32SayWhatIsKnownOf:item];" in method("- (void)ios32OpenAgain {")),
          (True, True, True))
    check("a film played again after its end begins at its beginning",
          ("} else if (_rewinds) {\n        [_player seekToTime:kCMTimeZero];"
           in method("- (void)play {"),
           "_rewinds = YES;" in method("- (void)ios32FinishWithReason:(NSInteger)reason {"),
           "_rewinds = NO;" in method("- (void)setCurrentPlaybackTime:(NSTimeInterval)time {")),
          (True, True, True))
    check("a film that cannot be played has its error beside the reason",
          'why[@"error"] = _player.currentItem.error' in player, True)
    check("the way up an app names is the film's layout's to hear",
          (player.count('forKey:@"ios32FilmOrientation"];'),
           '[[self.window.layer valueForKey:@"ios32FilmOrientation"] intValue]' in src), (2, True))


@tier("mac")
def check_an_iphone_os_2_film_is_upright_to_landscape_right() -> None:
    """A film of a guest linked before iPhone OS 3.0, in a film's own window,
    is upright to LandscapeRight and turned as the guest turned the window.

    The player of iPhone OS 2 drew its film for a device held with the home
    button on the right, whatever the status bar said. A game that sets the
    bar to LandscapeLeft ships its intro a second time, turned a half turn
    in the file, and plays that one; laid out upright on the display, its
    opening line was upside down. Another sends the film's window a half
    turn after -play instead.

    On an upright host the same holds for every guest before 3.2: an upright
    game's film lies on its side in the file, and was shown so, small.

    The turn is one function in the core, asked through **m32run
    --film-landscape** as <sdk>:<host orientation>:<guest's turn>[:<the
    orientation the guest named>];
    IOS32_FILM_LANDSCAPE_RIGHT=0 answers 0 to all. Where the holder uses it
    is read.
    """
    print("\nan iPhone OS 2 film is upright to landscape right")
    asked = ["202:4:0", "202:4:180", "202:4:-180", "202:3:0", "202:3:180", "0:4:0",
             "299:4:0", "300:4:0", "302:4:180",
             "202:4:90", "202:3:-90", "202:0:0", "202:4", "202:4:0q", "202:4:0:3q"]
    upright = ["202:1:0", "0:1:0", "301:1:0", "302:1:0", "430:1:0", "202:2:0", "202:1:180",
               "202:1:-90", "202:1:0:1", "202:1:0:2", "202:1:0:3", "202:1:0:4", "202:1:0:7",
               "202:4:0:1", "302:1:0:3"]
    r = subprocess.run([str(M32RUN), "--film-landscape", *asked, *upright],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such arm; every film was upright on the display.
    check("a half turn on a LandscapeLeft host, undone by a guest's half turn of the window; "
          "upright on a LandscapeRight one, and for a guest of 3.0 or later",
          [got.get(a) for a in asked],
          ["180", "0", "0", "0", "180", "180",
           "180", "0", "0",
           "270", "270", "0", "?", "?", "?"])
    # Before: 0 for all.
    check("a quarter turn on an upright host for a guest before 3.2, or the way the guest "
          "named, which a host in a landscape does not hear",
          [got.get(a) for a in upright],
          ["90", "90", "90", "0", "0", "270", "270",
           "0", "0", "180", "90", "270", "90",
           "180", "0"])
    env = dict(os.environ, IOS32_FILM_LANDSCAPE_RIGHT="0")
    r = subprocess.run([str(M32RUN), "--film-landscape", "202:4:0", "202:3:180", "202:1:0"],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_FILM_LANDSCAPE_RIGHT=0 lays every film out upright on the display",
          [got.get(a) for a in ("202:4:0", "202:3:180", "202:1:0")], ["0", "0", "0"])
    src = read_source("core/src/bridge/objc_bridge.mm")
    holder = src[src.index("@implementation Ios32MovieHolderView"):]
    holder = holder[:holder.index("@end")]
    lay = holder[holder.index("- (void)layoutSubviews {"):]
    gate = 'if (self.window && [self.window.layer valueForKey:@"ios32FilmWindow"]) {'
    check("the holder asks it only in a film's own window, of the host's scene and the "
          "turn the guest gave that window",
          (gate in lay, lay.count("ios32::filmTurnInItsWindow(") == 1,
           lay.index(gate) < lay.index("ios32::filmTurnInItsWindow(")
           if gate in lay and "ios32::filmTurnInItsWindow(" in lay else False,
           '[self.window.layer valueForKey:@"ios32GuestTurn"];' in lay,
           "Ios32GuestSdk(), (int)self.window.windowScene.interfaceOrientation," in lay),
          (True, True, True, True, True))
    check("...and lays the film out that far from upright, before the turn is read as a "
          "quarter or a half",
          ("    angle -= from_upright;\n" in lay,
           lay.index("CGFloat angle = atan2(t.b, t.a) + inner;")
           < lay.index("ios32::filmTurnInItsWindow(")
           < lay.index("    angle -= from_upright;\n")
           < lay.index("while (angle > M_PI) angle -= 2 * M_PI;")
           < lay.index("const bool quarter = fabs(fabs(angle) - M_PI_2) < 0.01;")
           if "    angle -= from_upright;\n" in lay else False),
          (True, True))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says", "- `IOS32_FILM_LANDSCAPE_RIGHT=0` lays" in doc,
          True)


@tier("mac")
def check_a_tap_on_a_film_with_controls_brings_up_done() -> None:
    """A tap on a playing film whose controls had Done brings up a Done, and
    Done ends the film as the user leaving it.

    On a device a tap on a film with full-screen controls showed them for a
    few seconds, and their Done ended the film with
    MPMoviePlayerPlaybackDidFinishNotification and the reason "user exited".
    The stand-in draws no controls, so an opening film with no skip of the
    app's own could only be sat through: a minute or more, with nothing for
    a person or the walker to press.

    Which films had Done is one function in the core, asked through **m32run
    --film-done**; the recognizer, the button and the ending are read.
    """
    print("\na tap on a film with controls brings up Done")
    src = read_source("core/src/bridge/objc_bridge.mm")
    player = src[src.index("@implementation Ios32MoviePlayer\n"):]
    player = player[:player.index("@end")]
    view = player[player.index("- (UIView*)ios32Surface {"):]
    view = view[:view.index("\n}\n")]
    check("the film's view takes a tap that takes no touch from the guest's own views",
          ("action:@selector(ios32Tapped:)];" in view,
           "_tap.cancelsTouchesInView = NO;" in view,
           "[_view addGestureRecognizer:_tap];" in view),
          (True, True, True))
    has = player[player.index("- (BOOL)ios32HasDone {"):]
    has = has[:has.index("\n}\n")]
    offer = player[player.index("- (void)ios32OfferDone {"):]
    offer = offer[:offer.index("\n}\n")]
    check("...enabled only for a film that had Done on a device, while it plays or is paused",
          ("ios32::filmTapShowsDone(_controlStyle, _controlMode, _ownWindow != nil) &&" in has,
           "!_ended && _playbackState != 0;" in has,
           "_tap.enabled = offered;" in offer,
           "if (!offered) [self ios32HideDone];" in offer),
          (True, True, True, True))
    # Asked again wherever the answer can change: the state, the end, the
    # style, the two spellings of the mode, and the window going up and down
    # -- up for fullscreen too, and down where the guest took the film away.
    check("...and asked again wherever the answer can change",
          player.count("[self ios32OfferDone];"), 10)
    tapped = player[player.index("- (void)ios32Tapped:(UITapGestureRecognizer*)tap {"):]
    tapped = tapped[:tapped.index("\n}\n")]
    check("a tap shows Done over the film for five seconds, and a second tap puts it away",
          ("if (!_view || ![self ios32HasDone]) return;" in tapped,
           "[_view addSubview:_done];" in tapped,
           "Ios32FilmAfter(self, 5, ^(Ios32MoviePlayer* film) {" in tapped,
           "if (film->_doneShowing == showing) [film ios32HideDone];" in tapped,
           "if (_done && !_done.hidden) {\n        [self ios32HideDone];\n        return;" in tapped),
          (True, True, True, True, True))
    pressed = player[player.index("- (void)ios32DonePressed:(id)sender {"):]
    pressed = pressed[:pressed.index("\n}\n")]
    check("Done ends the film with the reason a user's exit had",
          ("[self ios32FinishWithReason:2];  // MPMovieFinishReasonUserExited" in pressed,
           "[_player pause];" in pressed, "[[self retain] autorelease];" in pressed),
          (True, True, True))
    asked = [
        # Full-screen controls, wherever the film is; the film controller's
        # default is that style.
        ("2/0/0", "done"), ("2/2/1", "done"),
        # The 3.1 player in its own window with the default control mode --
        # and not with the volume alone, hidden, or a style named none.
        ("1/0/1", "done"), ("1/1/1", "none"), ("1/2/1", "none"), ("0/0/1", "none"),
        # Embedded or no controls in a view of the guest's.
        ("1/0/0", "none"), ("0/0/0", "none"),
    ]
    r = subprocess.run([str(M32RUN), "--film-done", *[a for a, _ in asked]],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("full-screen controls and the old player's default had Done; none, embedded, "
          "volume-only and hidden did not",
          [got.get(a) for a, _ in asked], [want for _, want in asked])


# The driver the host's screens are run under; see _host_screens_answers.
_HOST_SCREENS_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <initializer_list>

// What the cut reaches for outside itself. The dialogue window is a class of
// its own and nothing else here; its root, and what each root has presented,
// are the driver's to say; the mark of a presentation of the guest's is
// written down.
@interface Ios32HostWindow : UIWindow
@end
@implementation Ios32HostWindow
@end
static UIViewController* g_host;
static UIViewController* Ios32HostPresenter(void) { return g_host; }
static NSArray<UIViewController*>* g_roots;
static NSArray<UIViewController*>* Ios32DialogueRoots(void) { return g_roots; }
static NSMutableArray* g_marks;
static void Ios32MarkGuestPresented(UIViewController* shown, UIViewController* presenter,
                                    const char* by) {
    [g_marks addObject:[NSString stringWithFormat:@"%s on %s by %s", object_getClassName(shown),
                        presenter == g_host ? "the dialogue window's controller"
                                            : presenter ? object_getClassName(presenter) : "nothing",
                        by]];
}

//@@CUT@@

// A controller whose -presentedViewController is the driver's to say: a root
// of a dialogue window, or a screen with another over it.
@interface Ios32TestUp : UIViewController
@property(nonatomic, retain) UIViewController* up;
@end
@implementation Ios32TestUp
- (UIViewController*)presentedViewController { return self.up; }
@end

static const char* sideName(Ios32ScreenSide side) {
    return side == kIos32AHostScreen     ? "the host's, taken down by the guest"
           : side == kIos32AHostDialogue ? "the host's, going by itself"
                                         : "the guest's";
}
static const char* sideOf(UIViewController* vc) {
    return sideName(Ios32SideOf(object_getClass(vc), vc));
}

// A class of the guest's, as the bridge makes one: registered under the
// guest's prefix, below a framework class, with the guest's methods on it.
static Class guestClass(const char* name, Class super) {
    Class c = objc_allocateClassPair(super, name, 0);
    objc_registerClassPair(c);
    return c;
}
static NSUInteger landscapeOnly(id, SEL) { return UIInterfaceOrientationMaskLandscape; }
// A camera wherever the driver runs: a picker of a class whose source
// answers the camera, which UIKit asks of the picker when it is set up --
// the camera's setters and getters then answer as a camera's -- since a Mac
// may have no camera, and the real source cannot be set to one it has not.
static NSInteger theCamera(id, SEL) { return UIImagePickerControllerSourceTypeCamera; }
static UIImagePickerController* aCamera() {
    static Class c = [] {
        Class made = guestClass("ios32_test_app_Camera", [UIImagePickerController class]);
        class_addMethod(made, @selector(sourceType), (IMP)theCamera, "q@:");
        return made;
    }();
    return [[c alloc] init];
}

static const char* whose(id vc, id guest, UIViewController* root) {
    if (!vc) return "nothing";
    if (vc == guest) return "the guest's controller";
    if (vc == root) return "the dialogue window's root";
    if (vc == g_host) return "the dialogue window's controller";
    return object_getClassName(vc);
}

static void popoverLine(const char* key, UIViewController* vc, UIView* guests) {
    UIPopoverPresentationController* pop = vc.popoverPresentationController;
    printf("%s: from %s at %s, arrows %lu, item %s\n", key,
           pop.sourceView == g_host.view ? "the dialogue window's view"
           : pop.sourceView == guests    ? "the guest's view"
                                         : (pop.sourceView ? "another view" : "nothing"),
           NSStringFromCGRect(pop.sourceRect).UTF8String,
           (unsigned long)pop.permittedArrowDirections, pop.barButtonItem ? "kept" : "none");
}

int main(int argc, char** argv) {
    @autoreleasepool {
        g_marks = [[NSMutableArray alloc] init];
        // As bindClasses does, before the guest makes anything.
        Ios32WatchTheCamerasSetters();
        // The classes, each asked by itself, as the arm in msgSend asks of
        // the class of what the guest sends.
        for (const char* name :
             {"UIImagePickerController", "UIVideoEditorController",
              "UIReferenceLibraryViewController", "UIDocumentPickerViewController",
              "UIDocumentMenuViewController", "QLPreviewController",
              "SKStoreProductViewController", "SFSafariViewController",
              "GKGameCenterViewController", "GKMatchmakerViewController",
              "GKTurnBasedMatchmakerViewController", "GKFriendRequestComposeViewController",
              "ABPeoplePickerNavigationController", "ABNewPersonViewController",
              "ABPersonViewController", "ABUnknownPersonViewController",
              "CNContactPickerViewController", "CNContactViewController",
              "EKEventEditViewController", "EKEventViewController", "EKCalendarChooser",
              "PKAddPassesViewController", "MFMailComposeViewController",
              "MFMessageComposeViewController", "UIActivityViewController", "UIAlertController",
              "UIViewController", "UINavigationController", "UITableViewController",
              "UITabBarController", "UISplitViewController", "UIPageViewController",
              "UICollectionViewController"}) {
            Class c = objc_getClass(name);
            printf("side %s: %s\n", name, c ? sideName(Ios32SideOf(c, nil)) : "absent");
        }
        printf("side a guest's subclass of the mail composer: %s\n",
               sideName(Ios32SideOf(guestClass("ios32_test_app_Mail",
                                               objc_getClass("MFMailComposeViewController")),
                                    nil)));
        // The instances a guest presents.
        UIImagePickerController* picker = [[UIImagePickerController alloc] init];
        printf("side a picker: %s\n", sideOf(picker));
        Class turned = guestClass("ios32_test_app_LandscapePicker", [UIImagePickerController class]);
        class_addMethod(turned, @selector(supportedInterfaceOrientations), (IMP)landscapeOnly,
                        "Q@:");
        printf("side a guest's picker that answers landscape: %s\n",
               sideOf([[turned alloc] init]));
        // A camera the guest set nothing on, as UIKit answers for it: its
        // controls on, and an overlay of UIKit's own that nobody gave it.
        UIImagePickerController* untouched = aCamera();
        UIView* placeholder = untouched.cameraOverlayView;
        printf("an untouched camera answers: controls %s, overlay %s of %s with %lu subviews\n",
               untouched.showsCameraControls ? "on" : "off",
               placeholder ? object_getClassName(placeholder) : "nil",
               NSStringFromCGSize(placeholder.bounds.size).UTF8String,
               (unsigned long)placeholder.subviews.count);
        printf("side a guest's camera with the camera's controls: %s\n", sideOf(untouched));
        UIImagePickerController* own_controls = aCamera();
        own_controls.showsCameraControls = NO;
        printf("side a guest's camera with its own controls: %s\n", sideOf(own_controls));
        UIImagePickerController* overlaid = aCamera();
        UIView* overlay = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        [overlay addSubview:[[UILabel alloc] initWithFrame:CGRectMake(0, 0, 320, 40)]];
        overlaid.cameraOverlayView = overlay;
        printf("side a guest's camera with an overlay of its own: %s\n", sideOf(overlaid));
        UIImagePickerController* taken_back = aCamera();
        taken_back.cameraOverlayView = overlay;
        taken_back.cameraOverlayView = nil;
        taken_back.showsCameraControls = NO;
        taken_back.showsCameraControls = YES;
        printf("side a guest's camera whose overlay and controls it gave back: %s\n",
               sideOf(taken_back));
        Class menu = guestClass("ios32_test_app_Menu", [UIViewController class]);
        UIViewController* guest = [[menu alloc] init];
        printf("side a guest's controller: %s\n", sideOf(guest));
        UIViewController* preview = [[objc_getClass("QLPreviewController") alloc] init];
        printf("side a preview in UIKit's navigation controller: %s\n",
               sideOf([[UINavigationController alloc] initWithRootViewController:preview]));
        printf("side a guest's controller in UIKit's navigation controller: %s\n",
               sideOf([[UINavigationController alloc]
                   initWithRootViewController:[[menu alloc] init]]));
        Class nav = guestClass("ios32_test_app_Navigation", [UINavigationController class]);
        printf("side a preview in a guest's navigation controller: %s\n",
               sideOf([[nav alloc] initWithRootViewController:
                                       [[objc_getClass("QLPreviewController") alloc] init]]));
        printf("side UIKit's navigation controller with nothing in it: %s\n",
               sideOf([[UINavigationController alloc] init]));

        // Moved: a picker the guest presents on its own controller.
        g_host = [[Ios32TestUp alloc] init];
        g_host.view.frame = CGRectMake(0, 0, 800, 400);
        const UIModalPresentationStyle brought = picker.modalPresentationStyle;
        Ios32MoveFromTheGuest(picker, guest, g_host, "a test");
        printf("moved from: %s\n",
               whose(objc_getAssociatedObject(picker, &kIos32MovedFrom), guest, nil));
        printf("marked: %s\n", g_marks.count ? [g_marks[0] UTF8String] : "nothing");
        printf("style: %s\n", picker.modalPresentationStyle == brought ? "as the screen brought it"
                                                                        : "changed");
        // A popover the guest pointed at a view of its own that is in no
        // window, and one pointed at a bar button item likewise.
        UIView* guests = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        UIImagePickerController* popover = [[UIImagePickerController alloc] init];
        popover.modalPresentationStyle = UIModalPresentationPopover;
        popover.popoverPresentationController.sourceView = guests;
        popover.popoverPresentationController.sourceRect = CGRectMake(10, 20, 30, 40);
        popover.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionUp;
        Ios32MoveFromTheGuest(popover, guest, g_host, "a test");
        popoverLine("a popover pointed at a view off screen", popover, guests);
        UIImagePickerController* item = [[UIImagePickerController alloc] init];
        item.modalPresentationStyle = UIModalPresentationPopover;
        item.popoverPresentationController.barButtonItem =
            [[UIBarButtonItem alloc] initWithCustomView:guests];
        Ios32MoveFromTheGuest(item, guest, g_host, "a test");
        popoverLine("a popover pointed at a bar button item off screen", item, guests);
        UIImagePickerController* sheet = [[UIImagePickerController alloc] init];
        sheet.modalPresentationStyle = UIModalPresentationFormSheet;
        Ios32MoveFromTheGuest(sheet, guest, g_host, "a test");
        printf("a form sheet: style %ld, popover %s\n", (long)sheet.modalPresentationStyle,
               sheet.popoverPresentationController ? "made" : "none");

        // Found where it is, and the dismissals: the picker up on the first
        // root; on the second, a screen of the host's over a controller that
        // is up there by itself; on the third, one moved from a controller
        // that has a presentation of its own as well.
        Ios32TestUp* root = [[Ios32TestUp alloc] init];
        root.up = picker;
        UIViewController* second_guest = [[menu alloc] init];
        UIImagePickerController* higher = [[UIImagePickerController alloc] init];
        Ios32MoveFromTheGuest(higher, second_guest, g_host, "a test");
        Ios32TestUp* under = [[Ios32TestUp alloc] init];
        under.up = higher;
        Ios32TestUp* root2 = [[Ios32TestUp alloc] init];
        root2.up = under;
        Ios32TestUp* busy = [[Ios32TestUp alloc] init];
        busy.up = [[UIViewController alloc] init];
        UIImagePickerController* third = [[UIImagePickerController alloc] init];
        Ios32MoveFromTheGuest(third, busy, g_host, "a test");
        Ios32TestUp* root3 = [[Ios32TestUp alloc] init];
        root3.up = third;
        g_roots = [@[ root, root2, root3 ] retain];
        UIViewController* other = [[menu alloc] init];
        UIViewController* by = nil;
        UIViewController* found = Ios32ScreenMovedFrom(guest, &by);
        printf("found for the guest's controller: %s, presented by %s\n",
               found == picker ? "its picker" : whose(found, guest, root), whose(by, guest, root));
        by = nil;
        found = Ios32ScreenMovedFrom(second_guest, &by);
        printf("found for a controller whose screen is over another: %s, presented by %s\n",
               found == higher ? "its picker" : whose(found, guest, root),
               by == under ? "the screen under it" : whose(by, guest, root));
        printf("found for another controller: %s\n",
               whose(Ios32ScreenMovedFrom(other, nullptr), guest, root));
        printf("a dismissal of the guest's controller goes to: %s\n",
               whose(Ios32DismissalGoesTo(guest), guest, root));
        UIViewController* to = Ios32DismissalGoesTo(second_guest);
        printf("a dismissal of the other guest's controller goes to: %s\n",
               to == under ? "the screen under its picker" : whose(to, guest, root));
        to = Ios32DismissalGoesTo(other);
        printf("a dismissal of another controller goes to: %s\n",
               to == other ? "itself" : whose(to, guest, root));
        to = Ios32DismissalGoesTo(busy);
        printf("a dismissal of a controller with a presentation of its own goes to: %s\n",
               to == busy ? "itself" : whose(to, guest, root));

        // What is the host's for the guest's geometry: a moved screen, and
        // a controller inside one; not the guest's controller.
        UIViewController* child = [[menu alloc] init];
        UINavigationController* around = [[UINavigationController alloc]
            initWithRootViewController:child];
        Ios32MoveFromTheGuest(around, guest, g_host, "a test");
        printf("moved to the host: the picker %s, a controller inside a moved screen %s, the "
               "guest's controller %s\n",
               Ios32IsMovedToTheHost(picker) ? "yes" : "no",
               Ios32IsMovedToTheHost(child) ? "yes" : "no",
               Ios32IsMovedToTheHost(guest) ? "yes" : "no");
    }
    return 0;
}
"""


def _host_screens_source() -> str:
    """What says which screens are the host's and moves them, cut out of the bridge.

    From the switch to where a dismissal goes, in standins_alerts_popovers.mm:
    the list and the rule (Ios32SideOf), the move (Ios32MoveFromTheGuest and
    its popover), and the walk that finds a moved screen again. The scenes'
    dialogue windows, the host presenter and the mark are the driver's.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static bool Ios32HostScreensWanted(void) {")
    end = src.index("static UIViewController* Ios32DismissalGoesTo(UIViewController* asked) {")
    return src[at:src.index("\n}\n", end) + 3]


@functools.lru_cache(maxsize=None)
def _host_screens_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """What the host's screens are, and what moving one does, run: (what went wrong, answers).

    The code is the app's and is built only into it, which no check launches,
    and the macOS harness has no UIKit for it. Mac Catalyst's UIKit has the
    classes, so the part of the bridge that decides and moves is cut out as it
    stands and built with it, under a driver that asks it about every class
    on the list and about the controllers a guest makes, moves pickers from a
    guest's controller to a dialogue window that is only a controller, and
    asks where the guest's dismissals go. Run twice: as it is, and with
    IOS32_HOST_SCREENS=0, whose answers are "off ...".
    """
    try:
        cut = _host_screens_source()
    except ValueError:
        return "the host's screens are not where the cut looks for them", ()
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "screens.mm"
        program.write_text(_HOST_SCREENS_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "screens"
        linked = [a for fw in ("UIKit", "Foundation", "CoreGraphics", "MessageUI", "QuickLook",
                               "StoreKit", "SafariServices", "GameKit", "AddressBookUI",
                               "ContactsUI", "EventKitUI", "PassKit") for a in ("-framework", fw)]
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, *linked,
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the host's screens took more than ten minutes to build", ()
        if built.returncode != 0:
            return "the host's screens do not build: " + built.stderr.strip()[-3000:], ()
        env = {k: v for k, v in os.environ.items() if k != "IOS32_HOST_SCREENS"}
        answers: tuple[tuple[str, str], ...] = ()
        for prefix, more in (("", {}), ("off ", {"IOS32_HOST_SCREENS": "0"})):
            try:
                ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120,
                                     env={**env, **more})
            except subprocess.TimeoutExpired:
                return f"the host's screens did not finish in two minutes ({prefix or 'on '}run)", \
                    answers
            answers += tuple((prefix + k, v)
                             for k, v in re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
            if ran.returncode != 0:
                return (f"the host's screens exited {ran.returncode} ({prefix or 'on '}run): "
                        f"{ran.stderr.strip()[-3000:]}"), answers
        return "", answers


# Every class on the list, which the driver asks by itself.
_HOST_SCREEN_CLASSES = (
    "UIImagePickerController", "UIVideoEditorController", "UIReferenceLibraryViewController",
    "UIDocumentPickerViewController", "UIDocumentMenuViewController", "QLPreviewController",
    "SKStoreProductViewController", "SFSafariViewController", "GKGameCenterViewController",
    "GKMatchmakerViewController", "GKTurnBasedMatchmakerViewController",
    "GKFriendRequestComposeViewController", "ABPeoplePickerNavigationController",
    "ABNewPersonViewController", "ABPersonViewController", "ABUnknownPersonViewController",
    "CNContactPickerViewController", "CNContactViewController", "EKEventEditViewController",
    "EKEventViewController", "EKCalendarChooser", "PKAddPassesViewController")
_HOST_SCREEN_KEEPS = ("UIViewController", "UINavigationController", "UITableViewController",
                      "UITabBarController", "UISplitViewController", "UIPageViewController",
                      "UICollectionViewController")
_SCREEN = "the host's, taken down by the guest"
_DIALOGUE = "the host's, going by itself"
_GUESTS = "the guest's"


@tier("mac")
def check_a_host_screen_goes_up_on_the_hosts_side() -> None:
    """A framework screen that is a feature of the host's goes up at the host's size.

    A landscape game of iOS 4 presents a UIImagePickerController from a plain
    controller of its own, and the camera's shutter and mode dial, and later
    the photo library's panel, came up inside the guest's window: 480x320,
    magnified, in the middle of the display. The composers, the share sheet
    and the alert controller had been moved to the dialogue window, at the
    host's geometry; nothing else had. Now every screen on a list of the
    host's features goes there -- the list matched by descent, so a guest's
    subclass of the picker goes too, and UIKit's own navigation controller
    around one of them. The framework's containers, a guest's controller, and
    a camera whose controls or overlay are the guest's stay in its window:
    what the guest set, written down by the picker's two setters, since
    today's UIKit answers -cameraOverlayView with an empty view of its own
    for a camera nobody gave one, and the first form of the rule, which asked
    the getter, kept every camera in the guest's window.

    The decision and the move are cut from the bridge and run on Mac
    Catalyst's UIKit (_host_screens_answers): every class asked, controllers
    a guest makes asked, and pickers moved from a guest's controller to a
    dialogue window that is a controller of the driver's: the guest's
    controller is kept on it, it is marked for the orientation question on
    the dialogue window's side, its style is the one it brought, and a
    popover pointed at what is not on screen is pointed at the middle of the
    dialogue window with no arrow. A popover pointed at a view on screen is
    carried across through the screen, which needs windows, and a window
    needs a scene this driver has not got: that half is not run.
    """
    print("\na host's screen goes up on the host's side")
    why, answers = _host_screens_answers()
    check("the decision and the move build and run on Mac Catalyst's UIKit", why, "")
    got = dict(answers)
    check("every screen on the list is the host's, taken down by the guest",
          {n: got.get(f"side {n}") for n in _HOST_SCREEN_CLASSES},
          {n: _SCREEN for n in _HOST_SCREEN_CLASSES})
    check("...the composers as before, and the share sheet and the alert controller go by "
          "themselves",
          tuple(got.get(f"side {n}") for n in ("MFMailComposeViewController",
                                               "MFMessageComposeViewController",
                                               "UIActivityViewController", "UIAlertController")),
          (_SCREEN, _SCREEN, _DIALOGUE, _DIALOGUE))
    check("...and the framework's containers are the guest's",
          {n: got.get(f"side {n}") for n in _HOST_SCREEN_KEEPS},
          {n: _GUESTS for n in _HOST_SCREEN_KEEPS})
    check("a picker, a guest's subclass of one that answers landscape, and a guest's composer",
          (got.get("side a picker"), got.get("side a guest's picker that answers landscape"),
           got.get("side a guest's subclass of the mail composer")),
          (_SCREEN, _SCREEN, _SCREEN))
    # Today's UIKit answers -cameraOverlayView of a camera nobody gave one
    # with an empty view of its own, where iOS 4's answered nil: read from the
    # getter, every camera was the guest's, and a landscape game's camera
    # stayed 480x320 on the simulator while its photo library moved. So what
    # the guest set is written down by the setters and read instead.
    check("an untouched camera answers an overlay nobody gave it, an empty view of UIKit's",
          got.get("an untouched camera answers"),
          "controls on, overlay UIView of {0, 0} with 0 subviews")
    check("...a camera with the guest's own controls or overlay stays in the guest's window, "
          "and one with the camera's controls does not, nor one the guest gave them back to",
          (got.get("side a guest's camera with its own controls"),
           got.get("side a guest's camera with an overlay of its own"),
           got.get("side a guest's camera with the camera's controls"),
           got.get("side a guest's camera whose overlay and controls it gave back")),
          (_GUESTS, _GUESTS, _SCREEN, _SCREEN))
    check("...a guest's controller is the guest's, in UIKit's navigation controller or not",
          (got.get("side a guest's controller"),
           got.get("side a guest's controller in UIKit's navigation controller"),
           got.get("side UIKit's navigation controller with nothing in it")),
          (_GUESTS, _GUESTS, _GUESTS))
    check("...and a preview is the host's in UIKit's navigation controller, not in the guest's",
          (got.get("side a preview in UIKit's navigation controller"),
           got.get("side a preview in a guest's navigation controller")),
          (_SCREEN, _GUESTS))
    check("a moved picker keeps the guest's controller it came from, for its dismissal",
          got.get("moved from"), "the guest's controller")
    check("...is marked as a presentation on the dialogue window's controller, for the "
          "orientation question",
          got.get("marked"),
          "UIImagePickerController on the dialogue window's controller by a test")
    check("...and comes up in the style it brought", got.get("style"), "as the screen brought it")
    middle = "{{400, 200}, {0, 0}}"
    check("a popover pointed at what is not on screen is pointed at the middle of the dialogue "
          "window, with no arrow",
          (got.get("a popover pointed at a view off screen"),
           got.get("a popover pointed at a bar button item off screen")),
          (f"from the dialogue window's view at {middle}, arrows 0, item none",) * 2)
    check("...and a form sheet is left one", got.get("a form sheet"), "style 2, popover none")


@tier("mac")
def check_a_moved_screen_is_taken_down_where_it_is() -> None:
    """The guest takes a screen moved to the host's side down from its own controller.

    The guest's delegate -- -imagePickerControllerDidCancel:,
    -mailComposeController:didFinishWithResult:error: -- dismisses from the
    controller it presented the screen on, which presents nothing on this
    side. The arm in msgSend sends such a dismissal of the guest's to what is
    presenting the screen; UIKit's own dismissals of a guest's controller (a
    queued change's turn, a document interaction controller taking its
    preview down) go the same way from the dismissal hook, through
    Ios32DismissalGoesTo. Only where the controller has nothing presented of
    its own, and only to a screen moved from that controller. And a moved
    screen, with everything inside it, is the host's to lay out: none of the
    guest's fitting is done to it (isLauncherController asks
    Ios32IsMovedToTheHost). Run on Mac Catalyst with the rest; see
    _host_screens_answers.
    """
    print("\na moved screen is taken down where it is")
    why, answers = _host_screens_answers()
    check("the decision and the move build and run on Mac Catalyst's UIKit", why, "")
    got = dict(answers)
    check("a moved screen is found from the guest's controller, with what presents it",
          (got.get("found for the guest's controller"),
           got.get("found for a controller whose screen is over another"),
           got.get("found for another controller")),
          ("its picker, presented by the dialogue window's root",
           "its picker, presented by the screen under it", "nothing"))
    check("...a dismissal of the guest's controller goes to what presents the screen",
          (got.get("a dismissal of the guest's controller goes to"),
           got.get("a dismissal of the other guest's controller goes to")),
          ("the dialogue window's root", "the screen under its picker"))
    check("...and of a controller that moved nothing, or has a presentation of its own, to itself",
          (got.get("a dismissal of another controller goes to"),
           got.get("a dismissal of a controller with a presentation of its own goes to")),
          ("itself", "itself"))
    check("a moved screen and what is inside it are the host's to lay out; the guest's "
          "controller is not",
          got.get("moved to the host"),
          "the picker yes, a controller inside a moved screen yes, the guest's controller no")


@tier("mac")
def check_the_host_screens_switch_keeps_them_in_the_guests_window() -> None:
    """IOS32_HOST_SCREENS=0 puts the host's screens up in the guest's window, as before.

    Under the switch only the composers, the share sheet and the alert
    controller are the host's, which they were before; a composer is moved
    as it was, keeping the guest's controller and nothing else -- no mark,
    no popover pointed across -- and no dismissal of UIKit's is sent
    elsewhere, nor is a moved screen kept from the guest's fitting. The
    same driver as check_a_host_screen_goes_up_on_the_hosts_side, run with
    the switch; and the switch is written down.
    """
    print("\nthe host's screens switch keeps them in the guest's window")
    why, answers = _host_screens_answers()
    check("the decision and the move build and run on Mac Catalyst's UIKit", why, "")
    got = dict(answers)
    check("under the switch every screen on the list is the guest's",
          {n: got.get(f"off side {n}") for n in _HOST_SCREEN_CLASSES},
          {n: _GUESTS for n in _HOST_SCREEN_CLASSES})
    check("...and the picker, the guest's subclass and a preview in UIKit's navigation controller",
          (got.get("off side a picker"), got.get("off side a guest's picker that answers landscape"),
           got.get("off side a preview in UIKit's navigation controller")),
          (_GUESTS, _GUESTS, _GUESTS))
    check("...the composers, the share sheet and the alert controller are the host's as before",
          tuple(got.get(f"off side {n}") for n in ("MFMailComposeViewController",
                                                   "MFMessageComposeViewController",
                                                   "UIActivityViewController",
                                                   "UIAlertController")),
          (_SCREEN, _SCREEN, _DIALOGUE, _DIALOGUE))
    check("...a moved screen keeps the guest's controller, and is not marked or pointed across",
          (got.get("off moved from"), got.get("off marked"),
           got.get("off a popover pointed at a view off screen")),
          ("the guest's controller", "nothing",
           "from the guest's view at {{10, 20}, {30, 40}}, arrows 1, item none"))
    check("...no dismissal goes elsewhere, and nothing moved is kept from the guest's fitting",
          (got.get("off a dismissal of the guest's controller goes to"),
           got.get("off moved to the host")),
          ("the guest's controller",
           "the picker no, a controller inside a moved screen no, the guest's controller no"))
    doc = read_source("docs/debugging.md")
    check("...and the switch is written down", "`IOS32_HOST_SCREENS=0`" in doc, True)


@tier("anywhere")
def check_every_way_up_moves_a_host_screen() -> None:
    """Every place a presentation of the guest's reaches UIKit moves a screen of the host's.

    Three places hand a presentation of the guest's to UIKit, and each moves
    one of the host's screens: the arm in msgSend, for both selectors the
    guest sends; the modal queue, for one asked for while a change was under
    way; and the hook on -presentViewController:animated:completion:, for what
    UIKit presents on a guest's controller with no send of the guest's (a
    document's preview). The hook moves one only from a controller in a
    window of the guest's, before the guest-owned arm that would make it full
    screen and take its safe area back. Both dismissal hooks ask
    Ios32DismissalGoesTo, the arm's dismissal and questions find a moved
    screen of any kind, the alert controller and the share sheet keep the
    guest's controller too, and isLauncherController takes a moved screen for
    the host's before it asks whether the guest owns it. A guest's
    deprecated present or dismiss waits while a screen it moved is on its
    way up or down, as it waits for one in its window (modalChangeUnderWay),
    and the dialogue window presents from the top short of a screen on its
    way down, which UIKit would drop a presentation from: a picker dismissed
    and a composer presented on the next line both come up.

    Read, not run: these are arms of ObjCBridge's methods that run only in
    the app, under a guest and UIKit, and nothing a check runs has both. What
    they call is run, in check_a_host_screen_goes_up_on_the_hosts_side.
    """
    print("\nevery way up moves a host's screen")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index(
        "        if (embedded_ && !super &&\n"
        "            (strcmp(sel_name, \"presentModalViewController:animated:\") == 0 ||\n"
        "             strcmp(sel_name, \"presentViewController:animated:completion:\") == 0)) {"):]
    arm = arm[:arm.index("// What the screen then needs")]
    check("the arm in msgSend asks what the class of what the guest sends is, and moves the "
          "host's screens before it swaps the receiver",
          ("Ios32SideOf((Class)const_cast<void*>(nativeClassOf(shown)), vc);" in arm,
           "if (side != kIos32TheGuestsOwn && (host = Ios32HostPresenter()) != nil) {" in arm,
           0 <= arm.find("Ios32MoveFromTheGuest(vc, (id)receiver, host, sel_name);")
           < arm.find("receiver = host;")),
          (True, True, True))
    check("...and the share sheet and the alert controller keep the guest's controller too, "
          "unless the switch says 0",
          ("if (Ios32HostScreensWanted()) {\n"
           "                            objc_setAssociatedObject(vc, &kIos32MovedFrom, (id)receiver,"
           in arm), True)
    check("...and one that stays in the guest's window for want of a scene in front says so",
          "if (side != kIos32TheGuestsOwn) {" in arm
          and "is kept in the guest's window: nothing on screen" in arm, True)
    bind = src[src.index("int ObjCBridge::bindClasses() {"):]
    bind = bind[:bind.index("static dispatch_once_t present_once;")]
    check("the camera's setters are watched from the bind, before the guest makes a picker",
          "Ios32WatchTheCamerasSetters();" in bind, True)
    change = src[src.index("void (^change)(void) = [[^{"):]
    change = change[:change.index("} copy] autorelease];")]
    check("the modal queue moves one at its turn, and presents the guest's own as before",
          ("Ios32SideOf(object_getClass(shown), shown) !=" in change,
           "Ios32MoveFromTheGuest(shown, me, host," in change,
           0 <= change.find("Ios32MoveFromTheGuest(shown, me, host,")
           < change.find("Ios32PresentFullScreen(shown);")
           < change.find("[from presentViewController:shown\n")),
          (True, True, True))
    hook = src[src.index("static dispatch_once_t present_once;"):]
    hook = hook[:hook.index("static dispatch_once_t dismiss_once;")]
    check("the hook moves one UIKit presents on a guest's controller, in a window of the "
          "guest's, before the guest-owned arm",
          ("Ios32SideOf(object_getClass(shown), shown) != kIos32TheGuestsOwn" in hook,
           "bridge->guestWindows()" in hook,
           "Ios32MoveFromTheGuest(shown, self, host," in hook,
           0 <= hook.find("objc_getAssociatedObject(shown, &kIos32PopoverContent)")
           < hook.find("Ios32MoveFromTheGuest(shown, self, host,")
           < hook.find("bridge->guestOwnsController(shown)"),
           "((void (*)(id, SEL, id, BOOL, id))was)(from, sel, shown, animated, done);" in hook),
          (True,) * 5)
    dismiss = src[src.index("static dispatch_once_t dismiss_once;"):]
    dismiss = dismiss[:dismiss.index("static dispatch_once_t no_turn_once;")]
    check("both dismissal hooks send a dismissal where Ios32DismissalGoesTo says",
          (dismiss.count("UIViewController* to = Ios32DismissalGoesTo(self);"),
           "((void (*)(id, SEL, BOOL, id))was)(to, sel, animated, done);" in dismiss,
           "((void (*)(id, SEL, BOOL))old_was)(to, old_sel, animated);" in dismiss),
          (2, True, True))
    redirect = src[src.index("// The dismissal, and the question, for a screen of the host's that was"):]
    redirect = redirect[redirect.index("strcmp(sel_name, \"presentedViewController\") == 0) &&"):]
    redirect = redirect[:redirect.index("// A modal from 2011 covered the screen.")]
    check("the arm's dismissal and questions find a moved screen of any kind",
          "UIViewController* moved = Ios32ScreenMovedFrom(receiver, &now);" in redirect, True)
    launcher = src[src.index("bool ObjCBridge::isLauncherController(void* receiver) const {"):]
    launcher = launcher[:launcher.index("\n}\n")]
    check("a moved screen is the host's to lay out before the guest is asked whether it owns it",
          0 <= launcher.find("if (Ios32IsMovedToTheHost((UIViewController*)receiver)) return true;")
          < launcher.find("return !const_cast<ObjCBridge*>(this)->guestOwnsController(receiver);"),
          True)
    under = src[src.index("bool modalChangeUnderWay(UIViewController* me) {"):]
    under = under[:under.index("\n}\n")]
    check("a change asked of a guest's controller waits for the screen it moved to the host's "
          "side, as for one in its window",
          "if (!up && Ios32HostScreensWanted()) up = Ios32ScreenMovedFrom(me, nullptr);" in under,
          True)
    top = src[src.index("static UIViewController* Ios32HostPresenter(void) {"):]
    top = top[:top.index("\n}\n")]
    check("...and the dialogue window presents from the top short of a screen on its way down",
          "if ((up.isBeingDismissed || Ios32IsAskedToGo(up)) && Ios32HostScreensWanted()) break;" in top, True)
    mark = src[src.index("static void Ios32MarkGuestPresented(UIViewController* shown, "):]
    mark = mark[:mark.index("\n}\n")]
    check("the mark keeps no turn of the dialogue window's view",
          "if (![presenter.viewIfLoaded.window isKindOfClass:[Ios32HostWindow class]])\n"
          "        Ios32KeepPresentersTurn(shown, presenter);" in mark, True)


_PUT_OFF_DRIVER = r"""// Written by tests/checks/objc_standins.py: the bridge's bookkeeping of a
// dismissal UIKit has put off, under a UIViewController that puts one off as
// UIKit does from inside a presentation's completion, and refuses what UIKit
// refuses.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface UIView : NSObject
@property(nonatomic, assign) id window;
@end
@implementation UIView
@end
@interface Ios32HostWindow : NSObject
@end
@implementation Ios32HostWindow
@end
@interface UIViewController : NSObject
@property(nonatomic, retain) NSString* name;
@property(nonatomic, assign) UIViewController* presentedViewController;
@property(nonatomic, assign) UIViewController* presentingViewController;
@property(nonatomic, retain) UIView* viewIfLoaded;
@property(nonatomic, assign) BOOL isBeingDismissed;
- (void)presentViewController:(UIViewController*)shown
                     animated:(BOOL)animated
                   completion:(void (^)(void))done;
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))done;
@end

namespace ios32 {
struct ObjCBridge {
    bool over = false;
    static ObjCBridge* now;
    static ObjCBridge* live() { return now; }
    bool isShutDown() const { return over; }
    bool isDead() const { return false; }
};
ObjCBridge* ObjCBridge::now = nullptr;
}

//@@CUT@@

static NSMutableArray* g_said;
static void (^g_put_off)(void);
static void say(NSString* what) { [g_said addObject:what]; }
@implementation UIViewController
- (void)presentViewController:(UIViewController*)shown
                     animated:(BOOL)animated
                   completion:(void (^)(void))done {
    if (Ios32WaitsForADismissal(self, shown, animated, done)) return;
    if (self.presentedViewController) {
        say([NSString stringWithFormat:@"refused %@", shown.name]);
        return;
    }
    self.presentedViewController = shown;
    shown.presentingViewController = self;
    say([NSString stringWithFormat:@"%@ on %@", shown.name, self.name]);
    if (done) done();
}
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))done {
    if (!Ios32NoteADismissal(self, &done)) return;
    UIViewController* const going = self.presentedViewController ?: self;
    void (^const end)(void) = [[done copy] autorelease];
    g_put_off = [^{
        going.presentingViewController.presentedViewController = nil;
        going.presentingViewController = nil;
        say([NSString stringWithFormat:@"%@ gone", going.name]);
        if (end) end();
    } copy];
}
@end

static UIViewController* made(NSString* name, id window) {
    UIViewController* vc = [[UIViewController alloc] init];
    vc.name = name;
    vc.viewIfLoaded = [[UIView alloc] init];
    vc.viewIfLoaded.window = window;
    return vc;
}
static void turnOfTheLoop() {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}
static void told(const char* what) {
    printf("%s: %s\n", what, [g_said componentsJoinedByString:@", "].UTF8String);
    [g_said removeAllObjects];
}

int main() {
    @autoreleasepool {
        g_said = [[NSMutableArray alloc] init];
        ios32::ObjCBridge first, second;
        ios32::ObjCBridge::now = &first;
        Ios32HostWindow* window = [[Ios32HostWindow alloc] init];
        struct Up { UIViewController *root, *alert, *sheet; };
        auto up = [&](id in) {
            Up u{made(@"root", in), made(@"alert", in), made(@"sheet", in)};
            [u.root presentViewController:u.alert animated:YES completion:nil];
            [g_said removeAllObjects];
            return u;
        };
        Up a = up(window);
        [a.alert dismissViewControllerAnimated:YES completion:^{ say(@"alert's end"); }];
        printf("marked: %d\n", Ios32IsAskedToGo(a.alert));
        [a.root presentViewController:a.sheet animated:YES completion:^{ say(@"sheet's end"); }];
        told("before the dismissal starts");
        g_put_off();
        printf("marked after: %d\n", Ios32IsAskedToGo(a.alert));
        told("a sheet behind an alert that goes");

        a = up(window);
        [a.alert dismissViewControllerAnimated:YES completion:nil];
        [a.root presentViewController:a.sheet animated:YES completion:nil];
        g_put_off();
        told("the same with nobody told");

        a = up(window);
        [a.alert dismissViewControllerAnimated:YES completion:nil];
        [a.root presentViewController:a.sheet animated:YES completion:nil];
        void (^alerts)(void) = g_put_off;
        [a.sheet dismissViewControllerAnimated:YES completion:^{ say(@"sheet's dismissal ends"); }];
        turnOfTheLoop();
        alerts();
        told("the sheet dismissed before it was up");

        a = up(window);
        [a.alert dismissViewControllerAnimated:YES completion:nil];
        [a.root presentViewController:a.sheet animated:YES completion:nil];
        first.over = true;
        g_put_off();
        told("the session over");
        first.over = false;

        a = up(window);
        [a.alert dismissViewControllerAnimated:YES completion:nil];
        [a.root presentViewController:a.sheet animated:YES completion:nil];
        ios32::ObjCBridge::now = &second;
        g_put_off();
        told("the next session on");
        ios32::ObjCBridge::now = &first;

        a = up([[NSObject alloc] init]);
        [a.alert dismissViewControllerAnimated:YES completion:nil];
        printf("marked in another window: %d\n", Ios32IsAskedToGo(a.alert));
        [a.root presentViewController:a.sheet animated:YES completion:nil];
        g_put_off();
        told("in another window");
    }
    return 0;
}
"""


@tier("mac")
def check_a_dialogue_waits_for_one_asked_to_go() -> None:
    """A dialogue shown behind one the app has just taken down goes up when that is gone.

    A game puts up an alert to cover a wait, takes it down from its own
    -didPresentAlertView: and shows its menu, an action sheet, on the line
    after. UIKit puts a dismissal asked for in a presentation's completion
    off, and until it starts the controller says it is not being dismissed:
    the sheet was presented from the alert, the alert went, and the sheet
    stayed on the screen with nothing presenting it, where no touch reached
    it. The device (tools/devprobe, alert_then_sheet) puts the sheet in the
    alert's place and tells the delegates that the alert went and then that
    the sheet is up.
    """
    print("\na dialogue waits for one asked to go")
    alerts = read_source("core/src/bridge/objc_bridge/standins_alerts_popovers.mm")
    cut = alerts[alerts.index("static char kIos32AskedToGo;"):]
    cut = cut[:cut.index('// The one answer to "present this over the guest')]
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "putoff.mm"
        program.write_text(_PUT_OFF_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "putoff"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w", "-framework",
                                "Foundation", "-o", str(exe), str(program)],
                               capture_output=True, text=True, timeout=600)
        check("the bookkeeping builds under a UIKit of the check's own",
              (built.returncode, built.stderr[-2000:]), (0, ""))
        if built.returncode != 0:
            return
        ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
        said = dict(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
    check("...and runs", ran.returncode, 0)
    check("a controller asked to go is marked until it has gone, and what is shown meanwhile waits",
          (said.get("marked"), said.get("before the dismissal starts"), said.get("marked after")),
          ("1", "", "0"))
    check("...and goes up from the controller below, after the first one's end is told",
          (said.get("a sheet behind an alert that goes"), said.get("the same with nobody told")),
          ("alert gone, alert's end, sheet on root, sheet's end", "alert gone, sheet on root"))
    check("one dismissed while it waits is never put up, and its dismissal ends",
          said.get("the sheet dismissed before it was up"), "sheet's dismissal ends, alert gone")
    check("nor is one of a session that is over, or of the one before",
          (said.get("the session over"), said.get("the next session on")), ("alert gone", "alert gone"))
    check("the guest's own windows are UIKit's to rule",
          (said.get("marked in another window"), said.get("in another window")),
          ("0", "refused sheet, alert gone"))
    hooks = read_source("core/src/bridge/objc_bridge/bind_classes.mm")
    present = hooks[hooks.index("static dispatch_once_t present_once;"):]
    dismiss = present[present.index("static dispatch_once_t dismiss_once;"):]
    check("both hooks ask, the presentation's before anything is moved or marked",
          ("if (!Ios32NoteADismissal(to, &done)) return;\n"
           "                ((void (*)(id, SEL, BOOL, id))was)(to, sel, animated, done);" in dismiss,
           0 <= present.find("if (Ios32WaitsForADismissal(self, shown, animated, done)) return;")
           < present.find("objc_getAssociatedObject(shown, &kIos32PopoverContent)")), (True, True))


_ERA_UIKIT_DRIVER = r"""// Written by tests/checks/objc_standins.py, _era_uikit_answers: the hooks
// that give a guest's UIKit objects the answers of the guest's own day, cut
// from core/src/bridge/objc_bridge/call_guest.mm with the fixed coordinate
// space's stand-in (standins_small_views.mm), the tab bar's place in a fitted
// view (run_loop_chrome.mm) and the application's name
// (class_lookup_appearance_shutdown.mm), run against Mac Catalyst's UIKit.
// The session is a stand-in that says which objects the guest holds, which
// classes are its own and whether a host call of the guest's is under way.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <vector>

static const char* g_screen = "320x568";
static int g_orientation = 1;
namespace ios32 {
const char* screenOverride() { return g_screen; }
const char* screenBoundsOverride() { return g_screen; }
int hostInterfaceOrientation() { return g_orientation; }
}  // namespace ios32

//@@FIXED@@

namespace ios32 {
static uint64_t g_generation = 1;
uint64_t bridgeGeneration() { return g_generation; }
static bool g_pad = false;
bool guestIsPad() { return g_pad; }
bool hostSceneSize(double*, double*) { return false; }
// Who turns the app that sets its device's orientation: tests/checks/turns.py has it.
static bool (*g_device_set_hook)(int device) = nullptr;
//@@ORIENTATION@@
struct ObjCBridge {
    std::set<const void*> handed, guests;
    std::vector<void*> windows;
    uint32_t existingHandleFor(const void* o) const { return handed.count(o) ? 1 : 0; }
    bool isSynthesisedClass(const void* c) const { return guests.count(c) != 0; }
    const std::vector<void*>& guestWindows() const { return windows; }
    static int asking;
    static bool insideAHostCallOfTheGuests() { return asking > 0; }
};
int ObjCBridge::asking = 0;
static ObjCBridge* g_bridge;
static double g_sdk = 0;
double guestLinkedSdkTold() { return g_sdk; }
namespace {
//@@SECTION@@
//@@TABBAR@@
}  // namespace
//@@APPNAME@@
}  // namespace ios32
using namespace ios32;

static std::string num(double v) {
    char b[32];
    snprintf(b, sizeof b, "%g", v);
    return b;
}
static std::string pt(CGPoint p) { return num(p.x) + "," + num(p.y); }
static std::string sz(CGSize s) { return num(s.width) + "x" + num(s.height); }
static std::string rc(CGRect r) { return pt(r.origin) + " " + sz(r.size); }
static std::string width(double w) {
    return fabs(w - UIScreen.mainScreen.bounds.size.width) < 0.5 ? "the host's width" : num(w);
}
static std::string font(UIFont* f) { return f ? std::string(f.fontName.UTF8String) + " " + num(f.pointSize) : "nil"; }
static std::string estimates(UITableView* t) {
    return num(t.estimatedRowHeight) + " " + num(t.estimatedSectionHeaderHeight) + " " +
           num(t.estimatedSectionFooterHeight);
}
static std::string picker(UIDatePicker* p) {
    return std::string(p.datePickerStyle == UIDatePickerStyleWheels ? "wheels" : "not wheels") + " " +
           rc(p.frame);
}
static Class madeClass(const char* name, Class super, bool guests) {
    Class c = objc_allocateClassPair(super, name, 0);
    objc_registerClassPair(c);
    if (guests) g_bridge->guests.insert((const void*)c);
    return c;
}
struct Asking {
    Asking() { ++ObjCBridge::asking; }
    ~Asking() { --ObjCBridge::asking; }
};
static UIView* wheelsIn(UIView* v) {
    if (!v || [v isKindOfClass:[UIPickerView class]]) return v;
    for (UIView* each in v.subviews)
        if (UIView* found = wheelsIn(each)) return found;
    return nil;
}
// The opaque white layer below everything a picker draws, if it has one.
// The page a tab bar controller calls chosen, and those whose views are loaded.
static std::string chosen(UITabBarController* tabs) {
    std::string s = tabs.selectedIndex == NSNotFound ? "none" : std::to_string(tabs.selectedIndex);
    for (UIViewController* page in tabs.viewControllers) s += page.isViewLoaded ? "+" : "-";
    return s;
}
static std::string behind(UIView* v) {
    UIColor* const c = v.backgroundColor;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (!c) return "none";
    [c getRed:&r green:&g blue:&b alpha:&a];
    if (a == 0) return "clear";
    return r == 1 && g == 0 ? "red" : "its own";
}
static std::string ground(UIView* p) {
    CALayer* first = p.layer.sublayers.firstObject;
    CGFloat w = 0, a = 0;
    if (!first || first.delegate || !first.backgroundColor ||
        ![[UIColor colorWithCGColor:first.backgroundColor] getWhite:&w alpha:&a] || w != 1 || a != 1)
        return p ? "none" : "no wheels";
    return CGRectEqualToRect(first.frame, p.bounds) ? "white, all of it" : "white, " + rc(first.frame);
}

// An archive of `o`, with the keys named taken out of the dictionaries that
// have them -- as a nib of the era's has none of the keys a later UIKit
// writes -- and `o` read back from it as a nib's object is.
static id roundTrip(id o, NSArray<NSString*>* without) {
    NSData* data = [NSKeyedArchiver archivedDataWithRootObject:o requiringSecureCoding:NO error:nil];
    NSMutableDictionary* plist = [NSPropertyListSerialization
        propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:nil error:nil];
    for (id one in plist[@"$objects"]) {
        if (![one isKindOfClass:[NSDictionary class]]) continue;
        for (NSString* key in without) [one removeObjectForKey:key];
    }
    NSData* back = [NSPropertyListSerialization dataWithPropertyList:plist
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    NSKeyedUnarchiver* reader = [[[NSKeyedUnarchiver alloc] initForReadingFromData:back error:nil] autorelease];
    reader.requiresSecureCoding = NO;
    return [reader decodeObjectForKey:NSKeyedArchiveRootObjectKey];
}

// What UIColor makes of an archive's entry that holds `name` under UIPatternSelector.
@interface NamedColour : NSCoder {
@public
    NSString* name;
}
@end
@implementation NamedColour
- (BOOL)allowsKeyedCoding { return YES; }
- (BOOL)requiresSecureCoding { return NO; }
- (BOOL)containsValueForKey:(NSString*)k { return [k isEqualToString:@"UIPatternSelector"]; }
- (id)decodeObjectForKey:(NSString*)k { return [self containsValueForKey:k] ? name : nil; }
- (id)decodeObjectOfClass:(Class)c forKey:(NSString*)k { return [self decodeObjectForKey:k]; }
- (id)decodeObjectOfClasses:(NSSet*)c forKey:(NSString*)k { return [self decodeObjectForKey:k]; }
- (float)decodeFloatForKey:(NSString*)k { return 0; }
- (double)decodeDoubleForKey:(NSString*)k { return 0; }
- (NSInteger)decodeIntegerForKey:(NSString*)k { return 0; }
- (int)decodeIntForKey:(NSString*)k { return 0; }
- (BOOL)decodeBoolForKey:(NSString*)k { return NO; }
- (const uint8_t*)decodeBytesForKey:(NSString*)k returnedLength:(NSUInteger*)length {
    if (length) *length = 0;
    return nullptr;
}
@end
static std::string namedColour(NSString* name) {
    NamedColour* const coder = [[NamedColour new] autorelease];
    coder->name = name;
    UIColor* const read = [[[UIColor alloc] initWithCoder:coder] autorelease];
    SEL const make = NSSelectorFromString(name);
    if ([UIColor respondsToSelector:make] && [read isEqual:[UIColor performSelector:make]]) return "the colour of that name";
    return CGColorGetAlpha(read.CGColor) == 0 ? "clear" : "another";
}

// The colour a field says its placeholder is in, and the size of its letters.
static std::string hint(UITextField* f) {
    NSAttributedString* const said = f.attributedPlaceholder;
    if (!said.length) return f.placeholder ? "words and no string" : "none";
    UIColor* const c = [said attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:nullptr];
    CGFloat w = 0, alpha = 0;
    std::string s = !c                                         ? "no colour"
                    : [c isEqual:UIColor.placeholderTextColor] ? "today's"
                    : [c getWhite:&w alpha:&alpha]             ? "white " + num(w) + " " + num(alpha)
                                                               : "a colour";
    return std::string(f.placeholder.UTF8String) + " " + s;
}

// Rows of 40 whose cells are numbered as they are made, and what they were told.
@interface Numbered : NSObject <UITableViewDataSource>
@property int rows, made, told;
@property BOOL two_kinds, registered;
@property(retain) NSMutableIndexSet* heard;
@end
@interface NumberedCell : UITableViewCell
@property(assign) Numbered* counts;
@end
@implementation NumberedCell
- (void)prepareForReuse {
    [super prepareForReuse];
    self.counts.told++;
    [self.counts.heard addIndex:self.tag];
}
@end
@implementation Numbered
- (NSInteger)tableView:(UITableView*)t numberOfRowsInSection:(NSInteger)s { return _rows; }
- (UITableViewCell*)tableView:(UITableView*)t cellForRowAtIndexPath:(NSIndexPath*)p {
    NSString* const kind = _registered ? @"registered" : _two_kinds && p.row % 2 ? @"odd" : @"cell";
    NumberedCell* c = _registered ? [t dequeueReusableCellWithIdentifier:kind forIndexPath:p]
                                  : [t dequeueReusableCellWithIdentifier:kind];
    if (!c) c = [[[NumberedCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:kind] autorelease];
    if (!c.tag) c.tag = 100 + _made++;
    c.counts = self;
    return c;
}
@end
static std::string numbers(UITableView* t) {
    [t layoutIfNeeded];
    std::string s;
    for (NSIndexPath* p in [t.indexPathsForVisibleRows sortedArrayUsingSelector:@selector(compare:)]) {
        UITableViewCell* const c = [t cellForRowAtIndexPath:p];
        s += (s.empty() ? "" : " ") + std::to_string(c.tag - 100) + (c.hidden || !c.superview ? "?" : "");
    }
    return s;
}

@interface Rows : NSObject <UITableViewDataSource, UITableViewDelegate>
@property int heights;
@property int cells;
@property int heightsBeforeACell;
@end
@implementation Rows
- (NSInteger)tableView:(UITableView*)t numberOfRowsInSection:(NSInteger)s { return 30; }
- (CGFloat)tableView:(UITableView*)t heightForRowAtIndexPath:(NSIndexPath*)p { ++_heights; return 50; }
- (UITableViewCell*)tableView:(UITableView*)t cellForRowAtIndexPath:(NSIndexPath*)p {
    if (!_cells++) _heightsBeforeACell = _heights;
    return [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil] autorelease];
}
@end

int main() {
    @autoreleasepool {
        g_bridge = new ObjCBridge;
        UIDevice* device = UIDevice.currentDevice;
        // iOS 27.1's vertical bar, where this UIKit is older: UIViewController
        // answers the system's behaviour and no child, a navigation controller
        // its top child and a tab bar controller its selected child, as
        // UIViewController.h says.
        SEL const behavior = sel_registerName("preferredVerticalBarBehavior");
        SEL const vb_child = sel_registerName("childViewControllerForPreferredVerticalBarBehavior");
        const bool has_vertical_bar = class_getInstanceMethod([UIViewController class], behavior) != nullptr;
        printf("UIKit has the vertical bar: %s\n", has_vertical_bar ? "yes" : "no, stood in");
        if (!has_vertical_bar) {
            class_addMethod([UIViewController class], behavior,
                            imp_implementationWithBlock(^NSInteger(id) { return 0; }), "q@:");
            class_addMethod([UIViewController class], vb_child,
                            imp_implementationWithBlock(^id(id) { return nil; }), "@@:");
            class_addMethod([UITabBarController class], vb_child,
                            imp_implementationWithBlock(^id(UITabBarController* t) { return t.selectedViewController; }),
                            "@@:");
            class_addMethod([UINavigationController class], vb_child,
                            imp_implementationWithBlock(^id(UINavigationController* n) { return n.topViewController; }),
                            "@@:");
        }

        // UIKit as it is.
        printf("UIKit, a date picker from +new: %s\n", picker([UIDatePicker new]).c_str());
        printf("UIKit, a table's estimates: %s\n",
               estimates([[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)
                                                      style:UITableViewStylePlain]).c_str());
        {
            UITextView* v = [UITextView new];
            v.text = @"Text";
            printf("UIKit, a text view's font with text: %s\n", font(v.font).c_str());
        }
        {
            UISearchBar* b = [UISearchBar new];
            [b sizeToFit];
            printf("UIKit, a search bar's -sizeToFit: %s\n", width(b.frame.size.width).c_str());
        }
        const CGSize uikit_tab = [[UITabBar new] sizeThatFits:CGSizeMake(320, 0)];
        printf("UIKit, a tab bar's -sizeThatFits: %s\n", width(uikit_tab.width).c_str());
        device.proximityMonitoringEnabled = YES;
        printf("UIKit, proximity after YES: %d\n", (int)device.proximityMonitoringEnabled);
        device.proximityMonitoringEnabled = NO;

        printf("UIKit, a nib's groupTableViewBackgroundColor: %s\n",
               namedColour(@"groupTableViewBackgroundColor").c_str());
        installEraUIKitDefaults();
        for (NSString* name in @[ @"groupTableViewBackgroundColor", @"scrollViewTexturedBackgroundColor",
                                  @"viewFlipsideBackgroundColor", @"underPageBackgroundColor" ])
            printf("a nib's %s: %s\n", name.UTF8String, namedColour(name).c_str());
        printf("a nib's redColor: %s\n", namedColour(@"redColor").c_str());
        installGuestNibMarks();

        // Date pickers.
        {
            Asking a;
            UIDatePicker* p = [UIDatePicker new];
            printf("a guest's date picker from +new: %s, fits %s, intrinsic %s\n", picker(p).c_str(),
                   sz([p sizeThatFits:CGSizeMake(320, 480)]).c_str(), sz(p.intrinsicContentSize).c_str());
            printf("...made at 10,20 300x100: %s\n",
                   picker([[UIDatePicker alloc] initWithFrame:CGRectMake(10, 20, 300, 100)]).c_str());
            printf("...made at 5,6 with no size: %s\n",
                   picker([[UIDatePicker alloc] initWithFrame:CGRectMake(5, 6, 0, 0)]).c_str());
        }
        {
            UIDatePicker* archived = [UIDatePicker new];
            archived.frame = CGRectMake(10, 20, 300, 150);
            Asking a;
            printf("...read from an archive at 10,20 300x150: %s\n", picker(roundTrip(archived, @[])).c_str());
        }
        printf("...of a class of the guest's, outside a call: %s\n",
               picker([madeClass("GuestPicker", [UIDatePicker class], true) new]).c_str());
        {
            UIDatePicker* p = [UIDatePicker alloc];
            g_bridge->handed.insert(p);
            printf("...allocated by the guest, outside a call: %s\n",
                   picker([p initWithFrame:CGRectZero]).c_str());
        }
        {
            GuestMakes making;
            printf("...made where this side makes the guest's: %s\n", picker([UIDatePicker new]).c_str());
        }
        printf("the launcher's date picker: %s\n", picker([UIDatePicker new]).c_str());

        // What wheels turn on.
        for (double sdk : {4.3, 6.1, 7.0, 0.0}) {
            g_sdk = sdk;
            Asking a;
            UIPickerView* p = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)];
            p.backgroundColor = UIColor.clearColor;
            const NSUInteger views = p.subviews.count;
            p.frame = CGRectMake(0, 0, 300, 180);
            [p setNeedsLayout];
            [p layoutIfNeeded];
            printf("a guest's picker, linked against %.1f: %s\n", sdk, ground(p).c_str());
            if (sdk == 4.3) {
                g_sdk = 0;
                UIPickerView* plain = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)];
                printf("...its subviews are UIKit's: %d\n", (int)(views == plain.subviews.count));
                g_sdk = sdk;
                UIDatePicker* d = [UIDatePicker new];
                [d layoutIfNeeded];
                printf("...a date picker's wheels: %s\n", ground(wheelsIn(d)).c_str());
            }
        }
        g_sdk = 4.3;
        printf("the launcher's picker: %s\n",
               ground([[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 320, 216)]).c_str());
        g_sdk = 0;

        // A field's placeholder.
        for (double sdk : {2.0, 4.3, 6.1, 7.0, 0.0}) {
            g_sdk = sdk;
            Asking a;
            UITextField* f = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 200, 40)];
            f.placeholder = @"Name";
            printf("a guest's field, linked against %.1f: %s\n", sdk, hint(f).c_str());
        }
        g_sdk = 4.3;
        {
            Asking a;
            UITextField* f = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 200, 40)];
            f.placeholder = @"Name";
            f.font = [UIFont systemFontOfSize:30];
            f.placeholder = @"Town";
            printf("...given a font and other words: %s, %s\n", hint(f).c_str(),
                   num([[f.attributedPlaceholder attribute:NSFontAttributeName atIndex:0 effectiveRange:nullptr]
                           pointSize]).c_str());
            f.attributedPlaceholder = [[[NSAttributedString alloc]
                initWithString:@"Red" attributes:@{NSForegroundColorAttributeName : UIColor.redColor}] autorelease];
            printf("...given a colour with them: %s\n",
                   [[f.attributedPlaceholder attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:nullptr]
                       isEqual:UIColor.redColor] ? "red" : hint(f).c_str());
            f.placeholder = nil;
            printf("...emptied: %s\n", hint(f).c_str());
        }
        {
            UITextField* f = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 200, 40)];
            f.placeholder = @"Name";
            printf("the launcher's field: %s\n", hint(f).c_str());
            Asking a;
            printf("...read out of a guest's nib: %s\n", hint(roundTrip(f, @[])).c_str());
        }
        {
            Asking a;
            Class const uikits = madeClass("AFieldOfUIKits", [UITextField class], false);
            UITextField* f = [[uikits alloc] initWithFrame:CGRectMake(0, 0, 200, 40)];
            f.placeholder = @"Name";
            printf("...one of a class UIKit made under it: %s\n", hint(f).c_str());
            f = [[madeClass("AFieldOfTheGuests", [UITextField class], true) alloc] initWithFrame:CGRectZero];
            f.placeholder = @"Name";
            printf("...one of a class of the guest's: %s\n", hint(f).c_str());
        }
        g_sdk = 0;

        // Tables.
        {
            Asking a;
            printf("a guest's plain table: %s\n",
                   estimates([[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)
                                                          style:UITableViewStylePlain]).c_str());
            printf("...grouped: %s\n",
                   estimates([[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleGrouped]).c_str());
            printf("...from +new: %s\n", estimates([UITableView new]).c_str());
            UITableView* own = [UITableView new];
            own.estimatedRowHeight = 30;
            printf("...whose estimate the guest sets: %s\n", estimates(own).c_str());
            printf("...of UIKit's own subclass: %s\n",
                   estimates([madeClass("UIKitsOwnTable", [UITableView class], false) new]).c_str());
        }
        {
            UITableView* archived = [UITableView new];
            archived.estimatedRowHeight = 25;
            Asking a;
            printf("...read from an archive that names the three: %s\n",
                   estimates(roundTrip(archived, @[])).c_str());
            printf("...from one that names only the row's: %s\n",
                   estimates(roundTrip(archived, @[ @"UIEstimatedSectionHeaderHeight",
                                                    @"UIEstimatedSectionFooterHeight" ])).c_str());
            printf("...from one that names none: %s\n",
                   estimates(roundTrip(archived, @[ @"UIEstimatedRowHeight", @"UIEstimatedSectionHeaderHeight",
                                                    @"UIEstimatedSectionFooterHeight" ])).c_str());
        }
        printf("...a table of a class of the guest's, outside a call: %s\n",
               estimates([madeClass("GuestTable", [UITableView class], true) new]).c_str());
        printf("the launcher's table: %s\n", estimates([UITableView new]).c_str());
        // What is behind a table, and behind a tab bar controller's page.
        const struct { double sdk; bool pad; const char* name; } days[] = {
            {6.1, false, "6.1"}, {5.1, false, "5.1"}, {5.1, true, "5.1 on an iPad"}, {7.0, false, "7.0"}};
        for (const auto& day : days) {
            g_sdk = day.sdk;
            g_pad = day.pad;
            Asking guest;
            auto grouped = [] {
                return [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480) style:UITableViewStyleGrouped];
            };
            UITableView *made = grouped(), *none = grouped(), *named = grouped(), *red = grouped();
            made.backgroundView = [UIView new];
            none.backgroundView = nil;
            named.backgroundColor = UIColor.groupTableViewBackgroundColor;
            named.backgroundView = [UIView new];
            red.backgroundColor = UIColor.redColor;
            red.backgroundView = [UIView new];
            printf("a grouped table's ground, %s: %s, with a view of the app's %s, with none %s, named %s, red %s\n",
                   day.name, behind(grouped()).c_str(), behind(made).c_str(), behind(none).c_str(),
                   behind(named).c_str(), behind(red).c_str());
            UITableView* plain = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)
                                                              style:UITableViewStylePlain];
            printf("a plain table's ground, %s: %s\n", day.name,
                   plain.backgroundColor == UIColor.whiteColor ? "white, said outright" : "UIKit's");
        }
        g_pad = false;
        g_sdk = 6.1;
        {
            UITableView* launchers = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleGrouped];
            launchers.backgroundView = [UIView new];
            printf("the launcher's grouped table with a view of its own: %s\n", behind(launchers).c_str());
        }
        // When a tab bar controller chooses its first page.
        for (double day : {4.3, 5.0}) {
            g_sdk = day;
            auto run = [day](const char* whose) {
                UITabBarController* const tabs = [UITabBarController new];
                tabs.viewControllers = @[[UIViewController new], [UIViewController new]];
                std::string const given = chosen(tabs);
                [tabs beginAppearanceTransition:YES animated:NO];
                [tabs endAppearanceTransition];
                std::string const appeared = chosen(tabs);
                tabs.viewControllers = @[[UIViewController new], [UIViewController new]];
                std::string const again = chosen(tabs);
                UITabBarController* const second = [UITabBarController new];
                second.viewControllers = @[[UIViewController new], [UIViewController new]];
                second.selectedIndex = 1;
                printf("%s tab bar controller, %.1f: given %s, appeared %s, given others %s, told the second %s\n",
                       whose, day, given.c_str(), appeared.c_str(), again.c_str(), chosen(second).c_str());
            };
            {
                Asking guest;
                run("a guest's");
            }
            run("the launcher's");
        }
        g_sdk = 0;
        {
            UIView* const uikits = [UITabBarController new].view;
            printf("the launcher's tab bar controller: %s\n", behind(uikits).c_str());
            Asking guest;
            printf("a guest's tab bar controller: %s\n", behind([UITabBarController new].view).c_str());
        }
        for (int guests = 1; guests >= 0; --guests) {
            UITableView* t = nil;
            if (guests) {
                Asking a;
                t = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480) style:UITableViewStylePlain];
            } else {
                t = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480) style:UITableViewStylePlain];
            }
            Rows* rows = [Rows new];
            t.dataSource = rows;
            t.delegate = rows;
            [t reloadData];
            [t layoutIfNeeded];
            printf("%s: %s before the first cell, content %s\n",
                   guests ? "a guest's table of 30 rows of 50" : "the launcher's",
                   rows.heightsBeforeACell >= 30 ? "every height asked" : "not every height asked",
                   num(t.contentSize.height).c_str());
        }

        // The cells of a table read again.
        for (int registered = 0; registered < 2; ++registered) {
            const char* const how = registered ? ", registered" : "";
            UITableView* t = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 240) style:UITableViewStylePlain];
            g_bridge->handed.insert(t);
            [t registerClass:[NumberedCell class] forCellReuseIdentifier:@"registered"];
            t.rowHeight = 40;
            t.estimatedRowHeight = 0;
            Numbered* rows = [Numbered new];
            rows.rows = 6;
            rows.registered = registered;
            t.dataSource = rows;
            printf("the cells%s: %s\n", how, numbers(t).c_str());
            [t reloadData];
            printf("...read again%s: %s\n", how, numbers(t).c_str());
            [t reloadData];
            [t reloadData];
            printf("...twice%s: %s, %d made, told %d times\n", how, numbers(t).c_str(), rows.made, rows.told);
            rows.rows = 3;
            [t reloadData];
            printf("...three rows%s: %s\n", how, numbers(t).c_str());
            rows.rows = 6;
            [t reloadData];
            printf("...six again%s: %s, %d made\n", how, numbers(t).c_str(), rows.made);
            rows.rows = 30;
            [t reloadData];
            [t layoutIfNeeded];
            // One page down has all its cells made, so UIKit has more of them than it keeps.
            t.contentOffset = CGPointMake(0, 240);
            [t layoutIfNeeded];
            t.contentOffset = CGPointZero;
            const std::string before = numbers(t);
            [t reloadData];
            NSMutableArray* const kept = [NSMutableArray array];
            for (UIView* v in t.subviews)
                if ([v isKindOfClass:[NumberedCell class]]) [kept addObject:v];
            rows.heard = [NSMutableIndexSet indexSet];
            printf("...after a scroll%s: %s", how, numbers(t) == before ? "each its own" : "others'");
            bool each = true;
            for (UITableViewCell* c in t.visibleCells) each = each && [rows.heard containsIndex:c.tag];
            printf(", %s, %s\n", rows.made > (int)kept.count ? "some put out of the table" : "all still in the table",
                   each ? "each told" : "not each told");
            if (registered) continue;
            rows.rows = 6;
            [t reloadData];
            const std::string one_kind = numbers(t);
            rows.two_kinds = YES;
            [t reloadData];
            const std::string two = numbers(t);
            [t reloadData];
            printf("...of two kinds: %s\n", numbers(t) == two ? "each its own" : "others'");
            rows.two_kinds = NO;
            [t reloadData];
            printf("...and of one again: %s\n", numbers(t) == one_kind ? "as they were" : "others'");
        }

        // Text views.
        {
            UITextView* v = [UITextView new];
            g_bridge->handed.insert(v);
            printf("a guest's text view with no text: %s\n", font(v.font).c_str());
            v.text = @"Text";
            printf("...with text: %s\n", font(v.font).c_str());
            v.font = [UIFont fontWithName:@"Courier" size:15];
            printf("...with a font of its own: %s\n", font(v.font).c_str());
            UITextView* launchers = [UITextView new];
            launchers.text = @"Text";
            printf("the launcher's text view with text: %s\n", font(launchers.font).c_str());
        }

        // Bars.
        {
            Asking a;
            UISearchBar* loose = [UISearchBar new];
            [loose sizeToFit];
            printf("a guest's search bar put nowhere, -sizeToFit: %s across\n", width(loose.frame.size.width).c_str());
            UIView* holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 250, 400)];
            UISearchBar* held = [UISearchBar new];
            [holder addSubview:held];
            [held sizeToFit];
            printf("...in a view 250 across: %s across\n", width(held.frame.size.width).c_str());
            g_screen = "568x320";
            UISearchBar* wide = [UISearchBar new];
            [wide sizeToFit];
            printf("...told a screen 568 across: %s across\n", width(wide.frame.size.width).c_str());
            g_screen = "320x568";
            const CGSize fits = [[UITabBar new] sizeThatFits:CGSizeMake(320, 0)];
            printf("a guest's tab bar put nowhere: %s across, %s\n", width(fits.width).c_str(),
                   fabs(fits.height - uikit_tab.height) < 0.5 ? "UIKit's height" : num(fits.height).c_str());
        }
        {
            UISearchBar* loose = [UISearchBar new];
            [loose sizeToFit];
            printf("the launcher's search bar, -sizeToFit: %s across\n", width(loose.frame.size.width).c_str());
            printf("the launcher's tab bar: %s across\n",
                   width([[UITabBar new] sizeThatFits:CGSizeMake(320, 0)].width).c_str());
        }
        printf("402x83 from a display 402 across with 34 at the bottom, told 320: %s\n",
               sz(barSizeOnTheToldScreen(CGSizeMake(402, 83), true, 402, 0, 320, 34, true)).c_str());
        printf("...a search bar's 402x64, the inset not its: %s\n",
               sz(barSizeOnTheToldScreen(CGSizeMake(402, 64), true, 402, 0, 320, 34, false)).c_str());
        printf("...a bar that is somewhere: %s\n",
               sz(barSizeOnTheToldScreen(CGSizeMake(402, 83), false, 402, 0, 320, 34, true)).c_str());
        printf("...a width that is not the display's: %s\n",
               sz(barSizeOnTheToldScreen(CGSizeMake(300, 49), true, 402, 0, 320, 0, true)).c_str());
        printf("...the scene's width on a tablet beside another app, told 768: %s\n",
               sz(barSizeOnTheToldScreen(CGSizeMake(678, 50), true, 1024, 678, 768, 0, true)).c_str());
        {
            UITabBarController* tabs = nil;
            {
                Asking a;
                tabs = [UITabBarController new];
                tabs.viewControllers = @[ [UIViewController new], [UIViewController new] ];
                (void)tabs.view;
            }
            const CGRect made = tabs.tabBar.frame;
            const CGSize was = tabs.view.bounds.size;
            tabs.view.frame = CGRectMake(0, 0, 320, 568);
            const CGRect fitted = tabBarInAFittedView(made, was, CGSizeMake(320, 568));
            printf("a guest's tab bar controller's bar as made: %s across, along the bottom %s\n",
                   width(made.size.width).c_str(), fabs(CGRectGetMaxY(made) - was.height) < 0.5 ? "yes" : "no");
            printf("...in its view brought to 320x568: x %s, %s across, bottom %s\n", num(fitted.origin.x).c_str(),
                   num(fitted.size.width).c_str(), num(CGRectGetMaxY(fitted)).c_str());
            UITabBarController* launchers = [UITabBarController new];
            launchers.viewControllers = @[ [UIViewController new] ];
            (void)launchers.view;
            printf("the launcher's tab bar controller's bar: %s across\n",
                   width(launchers.tabBar.frame.size.width).c_str());
            printf("a bar laid along a 402x874 view's bottom, the view brought to 320x568: %s\n",
                   rc(tabBarInAFittedView(CGRectMake(0, 825, 320, 49), CGSizeMake(402, 874),
                                          CGSizeMake(320, 568))).c_str());
            printf("...one across its width: %s\n",
                   rc(tabBarInAFittedView(CGRectMake(0, 791, 402, 83), CGSizeMake(402, 874),
                                          CGSizeMake(320, 568))).c_str());
            printf("...one the guest put elsewhere: %s\n",
                   rc(tabBarInAFittedView(CGRectMake(0, 0, 320, 49), CGSizeMake(402, 874),
                                          CGSizeMake(320, 568))).c_str());
        }

        // The vertical bar.
        {
            auto said = [&](UIViewController* vc) {
                const NSInteger b = ((NSInteger (*)(id, SEL))objc_msgSend)(vc, behavior);
                id c = ((id (*)(id, SEL))objc_msgSend)(vc, vb_child);
                return num(b) + (c ? " its child" : " no child");
            };
            auto held = [&](UIViewController* vc) {
                g_bridge->handed.insert(vc);
                return vc;
            };
            UITabBarController* tabs = held([UITabBarController new]);
            tabs.viewControllers = @[ [UIViewController new] ];
            UINavigationController* nav =
                held([[UINavigationController alloc] initWithRootViewController:[UIViewController new]]);
            UIViewController* plain = held([UIViewController new]);
            UIViewController* own = [madeClass("GuestController", [UIViewController class], true) new];
            UITabBarController* own_tabs = [madeClass("GuestTabs", [UITabBarController class], true) new];
            own_tabs.viewControllers = @[ [UIViewController new] ];
            UINavigationController* own_nav = [[madeClass("GuestNavigation", [UINavigationController class], true)
                alloc] initWithRootViewController:[UIViewController new]];
            printf("the vertical bar, a guest's tab bar controller: %s\n", said(tabs).c_str());
            printf("...a guest's navigation controller: %s\n", said(nav).c_str());
            printf("...a guest's plain controller: %s\n", said(plain).c_str());
            printf("...of a controller class of the guest's: %s\n", said(own).c_str());
            printf("...of a tab bar controller class of the guest's: %s\n", said(own_tabs).c_str());
            printf("...of a navigation controller class of the guest's: %s\n", said(own_nav).c_str());
            UITabBarController* launchers_tabs = [UITabBarController new];
            launchers_tabs.viewControllers = @[ [UIViewController new] ];
            UINavigationController* launchers_nav =
                [[UINavigationController alloc] initWithRootViewController:[UIViewController new]];
            printf("...the launcher's tab bar controller: %s\n", said(launchers_tabs).c_str());
            printf("...the launcher's navigation controller: %s\n", said(launchers_nav).c_str());
            printf("...the launcher's plain controller: %s\n", said([UIViewController new]).c_str());
            // A chain the way the system walks it, from a root of the
            // launcher's down to the first controller that answers no child.
            auto decided = [&](UIViewController* root) {
                UIViewController* at = root;
                for (int i = 0; i < 16; ++i) {
                    id next = ((id (*)(id, SEL))objc_msgSend)(at, vb_child);
                    if (!next) break;
                    at = next;
                }
                return num(((NSInteger (*)(id, SEL))objc_msgSend)(at, behavior));
            };
            UITabBarController* launchers_over_a_guests = [UITabBarController new];
            launchers_over_a_guests.viewControllers = @[ held([UIViewController new]) ];
            printf("...a chain from a launcher's tab bar controller to a guest's child: %s, "
                   "from a guest's navigation controller: %s, all the launcher's: %s\n",
                   decided(launchers_over_a_guests).c_str(), decided(nav).c_str(),
                   decided(launchers_nav).c_str());
        }

        // The proximity sensor.
        {
            Asking a;
            device.proximityMonitoringEnabled = YES;
            printf("proximity, set YES by the guest: %d\n", (int)device.proximityMonitoringEnabled);
        }
        printf("...read outside its call: %d\n", (int)device.proximityMonitoringEnabled);
        g_pad = true;
        printf("...told an iPad: %d\n", (int)device.proximityMonitoringEnabled);
        g_pad = false;
        ++g_generation;
        printf("...the next session: %d\n", (int)device.proximityMonitoringEnabled);
        device.proximityMonitoringEnabled = YES;
        printf("...set YES by the launcher: %d\n", (int)device.proximityMonitoringEnabled);
        device.proximityMonitoringEnabled = NO;

        // The fixed coordinate space.
        {
            Ios32FixedCoordinateSpace* fixed = [Ios32FixedCoordinateSpace new];
            UIScreen* screen = UIScreen.mainScreen;
            id<UICoordinateSpace> const space = screen.coordinateSpace;
            auto in_fixed = [&](CGPoint p) { return pt([fixed convertPoint:p fromCoordinateSpace:space]); };
            auto in_screen = [&](CGPoint p) { return pt([fixed convertPoint:p toCoordinateSpace:space]); };
            g_screen = "320x568";
            g_orientation = 1;
            printf("fixed, told 320x568 upright: bounds %s, 10,20 of the screen is %s\n", rc(fixed.bounds).c_str(),
                   in_fixed(CGPointMake(10, 20)).c_str());
            g_orientation = 2;
            printf("...upside down: 10,20 is %s\n", in_fixed(CGPointMake(10, 20)).c_str());
            g_screen = "568x320";
            g_orientation = 3;
            printf("fixed, told 568x320 home right: bounds %s, 0,0 is %s, 568,320 is %s, 10,20 is %s, back %s\n",
                   rc(fixed.bounds).c_str(), in_fixed(CGPointZero).c_str(), in_fixed(CGPointMake(568, 320)).c_str(),
                   in_fixed(CGPointMake(10, 20)).c_str(), in_screen(CGPointMake(300, 10)).c_str());
            printf("...the screen's 0,0 100x50: %s\n",
                   rc([fixed convertRect:CGRectMake(0, 0, 100, 50) fromCoordinateSpace:space]).c_str());
            UIView* root = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 568, 320)];
            UIView* inner = [[UIView alloc] initWithFrame:CGRectMake(5, 6, 100, 100)];
            [root addSubview:inner];
            printf("...a view's 10,20 to it: %s, and back: %s, its 0,0 10x10: %s\n",
                   pt([inner convertPoint:CGPointMake(10, 20) toCoordinateSpace:fixed]).c_str(),
                   pt([inner convertPoint:CGPointMake(294, 15) fromCoordinateSpace:fixed]).c_str(),
                   rc([inner convertRect:CGRectMake(0, 0, 10, 10) toCoordinateSpace:fixed]).c_str());
            printf("...the screen's own 0,0 to it: %s\n",
                   pt([screen.coordinateSpace convertPoint:CGPointZero toCoordinateSpace:fixed]).c_str());
            printf("...a view's 10,20 to the host's own: %s\n",
                   pt([inner convertPoint:CGPointMake(10, 20) toCoordinateSpace:screen.fixedCoordinateSpace]).c_str());
            g_orientation = 4;
            printf("fixed, told 568x320 home left: 0,0 is %s, 568,320 is %s, 10,20 is %s, back %s\n",
                   in_fixed(CGPointZero).c_str(), in_fixed(CGPointMake(568, 320)).c_str(),
                   in_fixed(CGPointMake(10, 20)).c_str(), in_screen(CGPointMake(20, 558)).c_str());
            g_screen = nullptr;
            printf("fixed, no screen told: %s\n",
                   CGRectEqualToRect(fixed.bounds, screen.fixedCoordinateSpace.bounds) ? "the host's" : "another");
            g_screen = "320x568";
            g_orientation = 1;
        }

        // The application.
        {
            auto mask = [](NSDictionary* info) { return num(plistOrientationMask(info)); };
            printf("plist, portrait: %s; all four: %s; the landscapes: %s; none: %s; nothing that is one: %s\n",
                   mask(@{@"UISupportedInterfaceOrientations" : @[ @"UIInterfaceOrientationPortrait" ]}).c_str(),
                   mask(@{@"UISupportedInterfaceOrientations" : @[
                       @"UIInterfaceOrientationPortrait", @"UIInterfaceOrientationPortraitUpsideDown",
                       @"UIInterfaceOrientationLandscapeLeft", @"UIInterfaceOrientationLandscapeRight"
                   ]}).c_str(),
                   mask(@{@"UISupportedInterfaceOrientations" : @[
                       @"UIInterfaceOrientationLandscapeLeft", @"UIInterfaceOrientationLandscapeRight"
                   ]}).c_str(),
                   mask(@{}).c_str(),
                   mask(@{@"UISupportedInterfaceOrientations" : @[ @"", @3 ]}).c_str());
            Class base = [UIApplication class];
            Class swiftuis = madeClass("HostsApplication", base, false);
            Class observed = madeClass("NSKVONotifying_HostsApplication", swiftuis, false);
            Class guests = madeClass("GuestApplication", base, true);
            printf("the host's application class named as UIApplication's: %d, observed: %d, UIApplication "
                   "itself: %d, a guest's: %d, a plain UIApplication host: %d\n",
                   (int)namesTheHostsApplication(swiftuis, swiftuis, base),
                   (int)namesTheHostsApplication(swiftuis, observed, base),
                   (int)namesTheHostsApplication(base, swiftuis, base),
                   (int)namesTheHostsApplication(guests, swiftuis, base),
                   (int)namesTheHostsApplication(base, base, base));
        }
    }
    return 0;
}
"""


def _run_era_uikit_driver(driver: str, name: str) -> tuple[str, tuple[tuple[str, str], ...]]:
    """`driver` with the era's UIKit hooks cut into it, built and run on Mac Catalyst: (error, answers).

    The hooks are UIKit's and go into the app alone, so they are cut from the
    bridge as they stand -- installEraUIKitDefaults and everything beside it
    in call_guest.mm, the fixed coordinate space's stand-in, the tab bar's
    place in a fitted view and the application's name -- and built with Mac
    Catalyst's UIKit under a driver that plays the session: which objects the
    guest holds, which classes are its own, and whether a host call of the
    guest's is under way. The answers are its "key: value" lines.
    """
    call = read_source("core/src/bridge/objc_bridge.mm")

    def cut(head: str, end: str = "\n}\n", *, until: str | None = None) -> str:
        at = call.find(head)
        if at < 0:
            raise ValueError(head)
        if until is not None:
            stop = call.find(until, at)
            if stop < 0:
                raise ValueError(until)
            return call[at:stop]
        return call[at:call.index(end, at) + len(end)]
    try:
        section = cut("// What UIKit of the guest's day made of a few of its objects",
                      until="// What -[UITableViewController loadView] does with the table its nib gave it:")
        # What these ask is on the bridge's other side; they are run by themselves (_BARS_PAGE_DRIVER).
        for alone in ("installThePlaceOfABarsPage", "installTheWatchOnTheSafeArea"):
            section = section.replace(cut(f"static void {alone}(void) {{"), f"static void {alone}(void) {{}}\n")
        section += cut("// UIButtonTypeRoundedRect was a white button with a grey edge", until="}  // namespace\n")
        section += cut("// Before iOS 7 a text was as many lines as it took", until="}  // namespace\n")
        header = read_source("core/include/ios32/objc_bridge.h")
        fonts = (header[header.index("struct EraFont {"):header.index("double eraFontLineHeight(const EraFont& font);")] +
                 cut("static double wholePointsUp(double v) {") + cut("double eraTextLine(const EraFont& font) {", "}\n") +
                 cut("int eraLinesWithin(const EraFont& font, double height) {") +
                 cut("EraFont eraFont(const char* name, double size, const EraFont& todays) {"))
        fixed = cut("// The screen's fixed coordinate space, in the screen the guest is told.",
                    until="@implementation Ios32FixedCoordinateSpace")
        fixed += cut("@implementation Ios32FixedCoordinateSpace", "\n@end\n")
        tab = cut("static CGRect tabBarInAFittedView(CGRect bar, CGSize was, CGSize now) {")
        name_cut = cut("static bool namesTheHostsApplication(const void* cls, const void* app_class, "
                       "const void* base) {")
        orientation = (cut("bool isAnOrientationName(const char* name) {") +
                       cut("int interfaceOrientationNamed(const char* name) {"))
    except ValueError:
        return "the hooks are not where the cut looks for them", ()
    return _catalyst_run(driver.replace("//@@FIXED@@", fixed)
                         .replace("//@@ORIENTATION@@", fonts + orientation)
                         .replace("//@@SECTION@@", section)
                         .replace("//@@TABBAR@@", tab)
                         .replace("//@@APPNAME@@", name_cut), name)


def _catalyst_run(program_text: str, name: str, given: tuple[str, ...] = (),
                  also: tuple[str, ...] = ()) -> tuple[str, tuple[tuple[str, str], ...]]:
    """An Objective-C++ program built against Mac Catalyst's UIKit and run: (error, its "key: value" lines).

    `given` is its arguments, `also` the frameworks it is linked against beside
    UIKit's own.

    The core's headers are on its include path (core/include), for a cut that
    asks through one of them, framework_object.h.
    """
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / f"{name}.mm"
        program.write_text(program_text)
        exe = Path(tmp) / name
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, f"-I{ROOT / 'core/include'}",
                 "-framework", "UIKit", "-framework", "Foundation", "-framework", "CoreGraphics",
                 "-framework", "QuartzCore", *(a for f in also for a in ("-framework", f)),
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the hooks took more than ten minutes to build", ()
        if built.returncode != 0:
            return "the hooks do not build: " + built.stderr.strip()[-3000:], ()
        env = {k: v for k, v in os.environ.items() if k not in ("IOS32_ERA_UIKIT", "IOS32_BARWATCH")}
        try:
            ran = subprocess.run([str(exe), *given], capture_output=True, text=True, timeout=120, env=env)
        except subprocess.TimeoutExpired:
            return "the hooks did not finish in two minutes", ()
        answers = tuple(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
        if ran.returncode != 0:
            return f"the hooks exited {ran.returncode}: {ran.stderr.strip()[-3000:]}", answers
        return "", answers


_NESTED_CONTROLLER_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <atomic>
#include <string>
// The program has no window of its own; a plain view stands for one.
@interface PlainWindow : UIView
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
#define NSLog(...) ((void)0)
static double g_sdk = 4.2;
static double guestLinkedSdkTold() { return g_sdk; }
static void *t_guest_adding_into = nullptr;
static bool ofTheClassOrTheGuests(id obj, Class framework) {
    Class c = object_getClass(obj);
    while (c != framework && !strstr(class_getImageName(c), "/System/")) c = class_getSuperclass(c);
    return c == framework;
}
// The guest's methods are those of this program's own classes.
struct ObjCBridge {
    bool guestImplements(void *vc, const char *name) {
        SEL const said = sel_registerName(name);
        return class_getMethodImplementation(object_getClass((id)vc), said) !=
               class_getMethodImplementation(UIViewController.class, said);
    }
    void noteItGoes(const void *) {}
};
static ObjCBridge the_bridge, *g_bridge = &the_bridge;
@@CUT@@
#undef NSLog
@interface Presents : UIViewController
@property (nonatomic, retain) UIViewController *shows;
@end
@implementation Presents
- (UIViewController *)presentedViewController { return self.shows; }
@end
// One with a method for the second half alone, and one with both.
@interface Late : Presents
@end
@implementation Late
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; }
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; }
@end
@interface Both : UIViewController
@end
@implementation Both
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; }
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; }
@end
// A navigation controller of the guest's, its own delegate, that hears of itself.
@interface Pages : UINavigationController <UINavigationControllerDelegate>
@property (nonatomic, retain) NSMutableArray *heard;
@end
@implementation Pages
- (void)viewDidAppear:(BOOL)animated {
    [self.heard addObject:@"itself"];
    [super viewDidAppear:animated];
}
- (void)navigationController:(UINavigationController *)nav
       didShowViewController:(UIViewController *)page
                    animated:(BOOL)animated {
    [self.heard addObject:page.title];
}
@end
static NSString *asks(id vc, const char *name, UIView *into) {
    return appearanceIsLeftUntold(vc, name, into, g_sdk) ? @"untold" : @"told";
}
static NSString *pair(id vc, bool coming, UIView *into) {
    NSString *first = asks(vc, coming ? "viewWillAppear:" : "viewWillDisappear:", into);
    return [NSString stringWithFormat:@"%@ %@", first,
            asks(vc, coming ? "viewDidAppear:" : "viewDidDisappear:", nil)];
}
// The first half as UIKit says it to a class with no method for it.
static NSString *second(UIViewController *vc, bool coming, UIView *into) {
    t_guest_adding_into = into;
    coming ? [vc viewWillAppear:NO] : [vc viewWillDisappear:NO];
    t_guest_adding_into = nullptr;
    return asks(vc, coming ? "viewDidAppear:" : "viewDidDisappear:", nil);
}
static void says(const char *name, NSString *what) { printf("%s: %s\n", name, what.UTF8String); }
int main() {
    @autoreleasepool {
        PlainWindow *w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        Presents *outer = [Presents new];
        UIViewController *straight = [UIViewController new],
                         *wrapped = [UIViewController new], *child = [UIViewController new];
        Presents *inner = [Presents new];
        UIView *plain = [UIView new];
        says("into a window", pair(outer, true, (UIView *)w));
        [w addSubview:outer.view];
        (void)inner.view;
        says("into another's view", pair(inner, true, outer.view));
        UIView *deep = [UIView new];
        [outer.view addSubview:deep];
        [deep addSubview:inner.view];
        says("in another's view already", pair(inner, true, nil));
        says("out of it", pair(inner, false, nil));
        says("the outer one", pair(outer, false, nil));
        [w addSubview:plain];
        [plain addSubview:wrapped.view];
        says("in a plain view", pair(wrapped, true, nil));
        [w addSubview:straight.view];
        says("beside it", pair(straight, true, nil));
        says("a view on its way to nowhere known", pair([UIViewController new], true, nil));
        UINavigationController *bar = [[UINavigationController alloc] initWithRootViewController:child];
        [outer.view addSubview:bar.view];
        [bar.view addSubview:child.view];
        says("a container's page", pair(child, true, nil));
        // A parent the app says is no container to it, and neither is a plain one.
        UIViewController *said = [UIViewController new], *made = [UIViewController new];
        [said setValue:bar forKey:@"parentViewController"];
        objc_setAssociatedObject(said, &kIos32SaidParent, @YES, OBJC_ASSOCIATION_RETAIN);
        [outer.view addSubview:said.view];
        says("one said to be in a container", pair(said, true, nil));
        [outer addChildViewController:made];
        [outer.view addSubview:made.view];
        says("a child of a plain one", pair(made, true, nil));
        UIView *held = [UIView new];
        UIViewController *in_it = [UIViewController new];
        [held addSubview:in_it.view];
        says("in a plain view that goes into it", pair(in_it, true, outer.view));
        // A nested one that presents hears of it, going and coming; what comes
        // after is as it was.
        inner.shows = [UIViewController new];
        says("presents", pair(inner, false, nil));
        inner.shows = nil;
        says("its own is gone", pair(inner, true, nil));
        outer.shows = [UIViewController new];
        says("covered with the outer one", pair(inner, false, nil));
        outer.shows = nil;
        says("uncovered with it", pair(inner, true, nil));
        says("...and out again", pair(inner, false, nil));
        (void)pair(inner, true, nil);
        inner.shows = [UIViewController new];
        (void)pair(inner, false, nil);
        inner.shows = nil;
        (void)pair(inner, true, nil);
        says("out as its own is gone", pair(inner, false, nil));
        says("in and out once more", [NSString stringWithFormat:@"%@ %@", pair(inner, true, nil), pair(inner, false, nil)]);
        hearTheFirstHalves();
        Late *late = [Late new];
        (void)late.view;
        says("a late one", second(late, true, outer.view));
        [outer.view addSubview:late.view];
        says("a late one goes", second(late, false, nil));
        late.shows = [UIViewController new];
        says("a late one presents", second(late, false, nil));
        late.shows = nil;
        says("a late one's own is gone", second(late, true, nil));
        [late.view removeFromSuperview];
        says("a late one into a window", second(late, true, (UIView *)w));
        // Sent the first half by hand, before its view is put in: UIKit does not
        // send it again, and the second is asked where the view is by then.
        for (UIViewController *vc in @[[Late new], [Both new]]) {
            [vc viewWillAppear:NO];
            [outer.view insertSubview:vc.view atIndex:0];
            NSString *in_it = asks(vc, "viewDidAppear:", nil);
            [vc.view removeFromSuperview];
            [vc viewWillAppear:NO];
            [w addSubview:vc.view];
            says([vc isKindOfClass:Both.class] ? "by hand, hears both" : "by hand",
                 [NSString stringWithFormat:@"%@ %@", in_it, asks(vc, "viewDidAppear:", nil)]);
        }
        says("another method", asks(inner, "viewDidLoad", nil));
        says("no controller", asks([NSObject new], "viewWillAppear:", nil));
        // What is said for a navigation controller that is told nothing of itself.
        UIViewController *page = [UIViewController new];
        page.title = @"page";
        Pages *pages = [[Pages alloc] initWithRootViewController:page];
        pages.heard = [NSMutableArray array];
        pages.delegate = pages;
        [outer.view addSubview:pages.view];
        [pages.view layoutIfNeeded];
        [pages.heard removeAllObjects];
        aNavigationControllerSaysItShowed(pages, NO);
        says("a page shown", [pages.heard componentsJoinedByString:@" "]);
        // It has heard of this one, by UIKit's own word or by that; then of a later one.
        noteThePageShown(pages, page);
        [pages.heard removeAllObjects];
        aNavigationControllerSaysItShowed(pages, NO);
        says("a page it has heard of", pages.heard.count ? [pages.heard componentsJoinedByString:@" "] : @"nothing");
        UIViewController *next = [UIViewController new];
        next.title = @"next";
        [pages pushViewController:next animated:NO];
        [pages.view layoutIfNeeded];
        [pages.heard removeAllObjects];
        aNavigationControllerSaysItShowed(pages, NO);
        says("a later page", [pages.heard componentsJoinedByString:@" "]);
        Both *no_pages = [Both new];
        aNavigationControllerSaysItShowed(no_pages, NO);
        says("no pages to show", no_pages.isViewLoaded ? @"loaded" : @"nothing");
        g_sdk = 5.0;
        says("linked against 5.0", pair(inner, true, nil));
        g_sdk = 0;
        says("not known", pair(inner, true, nil));
    }
    return 0;
}
"""


_SAID_PARENT_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <atomic>
#include <map>
#include <string>
#include <utility>
#define NSLog(...) ((void)0)
static double g_sdk = 4.2;
static double guestLinkedSdkTold() { return g_sdk; }
static void *t_guest_adding_into = nullptr, *t_guest_added_view = nullptr;
static int t_guest_asking_kvc = 0;
static id t_app_asks = nil;
static uint8_t containerGetterOf(SEL) { return 1; }
static bool guestAsksContainer(id obj, uint8_t) { return obj == t_app_asks; }
static bool ofTheClassOrTheGuests(id obj, Class framework) { return object_getClass(obj) == framework; }
// The guest's methods are those of this program's own classes.
struct ObjCBridge {
    bool guestImplements(void *vc, const char *name) {
        return !strstr(class_getImageName(object_getClass((id)vc)), "/System/");
    }
};
static ObjCBridge the_bridge, *g_bridge = &the_bridge;
@@CUT@@
#undef NSLog
@interface Keeps : UIViewController
@property (nonatomic, assign) UIViewController *kept;
@end
@implementation Keeps
// As the trampoline of a guest's own getter answers UIKit.
- (UIViewController *)parentViewController { return parentForTheFrameworks(self, self.kept, true); }
@end
static UIViewController *s_other, *s_nav, *s_page;
static const char *name(id vc) {
    return !vc ? "none" : vc == s_other ? "the other" : vc == s_nav ? "the navigation" : vc == s_page ? "the page" : "another";
}
static void says(const char *what, id vc) { printf("%s: %s\n", what, name(vc)); }
static id goingInto(UIViewController *vc, UIView *view, UIView *into) {
    t_guest_added_view = view;
    t_guest_adding_into = into;
    const id told = vc.parentViewController;
    t_guest_added_view = t_guest_adding_into = nullptr;
    return told;
}
// UIKit as iOS 16 has it, for the pages in `s_unheld`: the parent's address, and
// nothing to say that the parent has gone. Today's says so itself.
static std::map<const void *, const void *> s_unheld;
static IMP s_todays_parent, s_todays_set;
static id parentAsKept(UIViewController *vc, SEL asks) {
    const auto it = s_unheld.find((const void *)vc);
    return it != s_unheld.end() ? (id)it->second : ((id (*)(id, SEL))s_todays_parent)(vc, asks);
}
static void setAsKept(UIViewController *vc, SEL says, id value, NSString *key) {
    const auto it = s_unheld.find((const void *)vc);
    if (it != s_unheld.end() && [key isEqual:@"parentViewController"]) it->second = (const void *)value;
    else ((void (*)(id, SEL, id, NSString *))s_todays_set)(vc, says, value, key);
}
static void asIOS16HasIt() {
    Class const c = UIViewController.class;
    SEL const asks = @selector(parentViewController), says = @selector(setValue:forKey:);
    s_todays_parent = class_getMethodImplementation(c, asks);
    s_todays_set = class_getMethodImplementation(c, says);
    class_replaceMethod(c, asks, (IMP)parentAsKept, "@@:");
    class_replaceMethod(c, says, (IMP)setAsKept, "v@:@@");
}
static int s_freed = 0;
@interface Counted : UIViewController
@end
@implementation Counted
- (void)dealloc {
    ++s_freed;
    [super dealloc];
}
@end
static UIViewController *with(id parent) {
    UIViewController *vc = [UIViewController new];
    [vc setValue:parent forKey:@"parentViewController"];
    return vc;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, nullptr, _IONBF, 0);
        if (argc > 1) g_sdk = atof(argv[1]);
        asIOS16HasIt();
        installSaidParents();
        s_other = [UIViewController new];
        s_nav = [[UINavigationController alloc] initWithRootViewController:[UIViewController new]];
        UIView *elsewhere = [UIView new];
        UIViewController *page = s_page = with(s_other);
        says("before it has a view", page.parentViewController);
        (void)page.view;
        says("with a view in nothing", page.parentViewController);
        t_app_asks = page;
        says("the app itself", page.parentViewController);
        t_app_asks = nil;
        ++t_guest_asking_kvc;
        says("the app by the key", page.parentViewController);
        --t_guest_asking_kvc;
        says("going elsewhere", goingInto(page, page.view, elsewhere));
        says("going into its parent's", goingInto(page, page.view, s_other.view));
        UIView *held = [UIView new], *deep = [UIView new];
        [held addSubview:page.view];
        [s_other.view addSubview:deep];
        says("going deep into it", goingInto(page, held, deep));
        [deep addSubview:page.view];
        says("in its parent's", page.parentViewController);
        [elsewhere addSubview:page.view];
        says("in another's", page.parentViewController);
        says("who presents for it", theOneThatPresentsFor(page, uikits_parent));
        // In a navigation controller, as the app has it, and nowhere near its view.
        UIViewController *far = with(s_nav);
        [elsewhere addSubview:far.view];
        says("far away", far.parentViewController);
        says("...and its navigation controller", far.navigationController);
        [far setValue:nil forKey:@"parentViewController"];
        says("...no longer", far.navigationController);
        UIViewController *further = with(page);
        says("who presents for a page of the page", theOneThatPresentsFor(further, uikits_parent));
        // One of the app's own keeping.
        Keeps *keeps = [Keeps new];
        keeps.kept = s_nav;
        [elsewhere addSubview:keeps.view];
        says("one that keeps its parent", keeps.parentViewController);
        says("...and its navigation controller", keeps.navigationController);
        // A child, as UIKit has it.
        UIViewController *child = [UIViewController new];
        [s_other addChildViewController:child];
        (void)child.view;
        says("a child", child.parentViewController);
        [elsewhere addSubview:child.view];
        says("a child elsewhere", child.parentViewController);
        says("a child put elsewhere", goingInto(child, child.view, elsewhere));
        says("who presents for a child", theOneThatPresentsFor(child, uikits_parent));
        // Parents that go before their pages do.
        UIViewController *one, *two, *again, *moved, *since = [UIViewController new];
        const void *gone;
        @autoreleasepool {
            UIViewController *goes = [UIViewController new];
            gone = (const void *)goes;
            const auto unheld = ^{
                UIViewController *const vc = [UIViewController new];
                s_unheld[(const void *)vc] = nullptr;
                @autoreleasepool { [vc setValue:goes forKey:@"parentViewController"]; }
                return vc;
            };
            one = unheld(), two = unheld(), again = unheld(), moved = with(goes);
            [again setValue:s_other forKey:@"parentViewController"];
            [since addChildViewController:moved];
            @autoreleasepool {
                Counted *const freed = [[Counted new] autorelease];
                [freed setValue:goes forKey:@"parentViewController"];
            }
            printf("while the parent is there: %d %d, %d page freed\n", s_unheld[(const void *)one] == gone,
                   s_unheld[(const void *)two] == gone, s_freed);
            [goes release];
        }
        const auto kept = ^(UIViewController *vc) {
            const ClimbsParents climbing;
            const auto it = s_unheld.find((const void *)vc);
            const void *const has = it != s_unheld.end() ? it->second
                : ((const void *(*)(id, SEL))s_todays_parent)(vc, @selector(parentViewController));
            return !has ? "none" : has == gone ? "the one that has gone" : has == since ? "the one it was put in" : name((id)has);
        };
        printf("said to have one that has gone: %s, %s\n", kept(one), kept(two));
        printf("said to have another since: %s\n", kept(again));
        printf("put into another since: %s\n", kept(moved));
    }
    return 0;
}
"""


@tier("mac")
def check_a_parent_an_old_app_says_itself() -> None:
    """UIKit is not told a parent that an app from before iOS 5 says, where the page's view is not in the parent's.

    There was no -addChildViewController:. A game set `parentViewController` of
    its settings by the key and put their view into another controller's; since
    iOS 5 UIKit raises UIViewControllerHierarchyInconsistency at that, on iOS 9
    of an app linked against 5.0 or later, and today of the launcher. What an
    iPhone 5 says by the SDK is tools/devprobe's fw_parent_key.
    """
    print("\na parent that an app from before iOS 5 says itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    call = (ROOT / "core/src/bridge/objc_bridge/call_guest.mm").read_text()
    said = (ROOT / "core/src/bridge/objc_bridge/said_parents.mm").read_text()
    helpers = (ROOT / "core/src/bridge/objc_bridge/trampoline_helpers.mm").read_text()
    hooks = call[call.index("static IMP uikitsOwn(Class cls, SEL sel) {"):]
    hooks = hooks[:hooks.index("\n}\n", hooks.index("static void putInPlace(")) + 3]
    climbs = helpers[helpers.index("thread_local int t_climbing_parents = 0;"):]
    climbs = climbs[:climbs.index("// Whether `vc` is in a container of UIKit's")]
    rule = re.search(r"^bool aHierarchyIsChecked\(double linked_sdk\) \{.*\}$", call, re.M)
    part = said[said.index("bool saidParentsWanted() {"):said.rindex("#endif")]
    ends = src[src.index("@interface Ios32SaidParentEnd : NSObject {"):src.index("@interface Ios32PlainContainerReaper")]
    # UIKit's own getter, which the hooks keep, for the driver to ask with.
    first = "static const IMP uikits_parent = class_getMethodImplementation(UIViewController.class, @selector(parentViewController));\n"
    driver = _SAID_PARENT_DRIVER.replace("@@CUT@@", "\n".join((hooks, climbs, rule.group(0) if rule else "", ends, part, first)))

    def told(*linked: str) -> dict:
        why, answers = _catalyst_run(driver, "said", linked)
        check(f"the driver runs{''.join(' as linked against ' + x for x in linked)}", why, "")
        answers, seen = [(k.strip(), v) for k, v in answers], {}
        for at, (key, value) in enumerate(answers):
            seen[f"{answers[at - 1][0]}, its navigation controller" if key == "...and its navigation controller" else key] = value
        return seen

    was = told()
    for name, want in (("before it has a view", "the other"), ("with a view in nothing", "none"),
                       ("the app itself", "the other"), ("the app by the key", "the other"),
                       ("going elsewhere", "none"), ("going into its parent's", "the other"),
                       ("going deep into it", "the other"), ("in its parent's", "the other"),
                       ("in another's", "none"), ("who presents for it", "the other"),
                       ("far away", "none"), ("far away, its navigation controller", "the navigation"),
                       ("...no longer", "none"), ("who presents for a page of the page", "the other"),
                       ("one that keeps its parent", "none"),
                       ("one that keeps its parent, its navigation controller", "the navigation"),
                       ("a child", "the other"), ("a child elsewhere", "the other"),
                       ("a child put elsewhere", "none"), ("who presents for a child", "none"),
                       # Before: a freed controller's address, which iOS 16 sent a message to.
                       ("while the parent is there", "1 1, 1 page freed"),
                       ("said to have one that has gone", "none, none"), ("said to have another since", "the other"),
                       ("put into another since", "the one it was put in")):
        check(name, was.get(name), want)
    since = told("5.0")
    check("an app linked against 5.0 is held to what it says",
          [since.get(name) for name in ("with a view in nothing", "going elsewhere", "in another's", "far away",
                                        "one that keeps its parent", "a child put elsewhere", "who presents for it")],
          ["the other", "the other", "the other", "the navigation", "none", "the other", "none"])
    check("...every session's bindClasses seeing to it",
          "installEraUIKitDefaults();\n    installSaidParents();" in src, True)
    getter = src[src.index("struct ContainerKindGuard {"):]
    check("a getter of the guest's own is answered through it", 0 <= getter.find(
        "*static_cast<id*>(ret) = parentForTheFrameworks(self_obj, answered, true);") < getter.find("\n};\n"), True)
    check("a view the guest adds is known while it goes in",
          "t_guest_added_view = view;" in src and "t_guest_added_view = outer_view;" in src, True)
    check("a presented controller's parent is who presents it, for an app linked before 5.0 alone",
          "if (!parent && !aHierarchyIsChecked(guestLinkedSdkTold()))\n"
          "                parent = vc.presentingViewController;" in src, True)
    check("docs/debugging.md has the switch",
          "- `IOS32_SAID_PARENTS=0`" in (ROOT / "docs" / "debugging.md").read_text(), True)


_PRESENTED_IN_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <initializer_list>
// The program has no window of its own; a plain view stands for one.
@interface PlainWindow : UIView
@property (nonatomic, assign) UIViewController *rootViewController;
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
namespace ios32 {
static double g_sdk = 3.1;
static bool g_pad = false;
static double guestLinkedSdkTold() { return g_sdk; }
static bool guestIsPad() { return g_pad; }
}
static char kIos32GuestPresented;
static PlainWindow *s_window;
@@CUT@@
static UIView *s_game;
static const char *name(UIView *v) {
    return !v ? "UIKit's" : v == s_window ? "the window" : v == s_game ? "the game" : "another";
}
static void says(const char *what, UIViewController *vc) { printf("%s: %s\n", what, name(Ios32ToldSuperview(vc.view))); }
static UIView *uikits(const char *cls, UIView *in) {
    UIView *v = [[objc_getClass(cls) alloc] initWithFrame:in.bounds];
    [in addSubview:v];
    return v;
}
// As UIKit and the presentation arms go about it.
static UIViewController *over(UIViewController *presenter, UIModalPresentationStyle style, bool said) {
    UIViewController *shown = [UIViewController new];
    if (said) {
        shown.modalPresentationStyle = style;
        Ios32NoteTheStyleSaid(shown);
    }
    Ios32PresentFullScreen(shown);
    Ios32NotePresentedIn(shown, presenter);
    objc_setAssociatedObject(shown, &kIos32GuestPresented, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [uikits("UITransitionView", s_window) addSubview:shown.view];
    return shown;
}
int main() {
    @autoreleasepool {
        setvbuf(stdout, nullptr, _IONBF, 0);
        s_window = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        s_game = [[UIView alloc] initWithFrame:s_window.bounds];
        UIViewController *root = [UIViewController new], *list = [UIViewController new], *inside = [UIViewController new];
        [uikits("UIDropShadowView", uikits("UITransitionView", s_window)) addSubview:root.view];
        s_window.rootViewController = root;
        [s_window addSubview:s_game];
        [s_game addSubview:list.view];
        [list addChildViewController:inside];
        [list.view addSubview:inside.view];
        for (double sdk : {3.1, 9.0}) {
            ios32::g_sdk = sdk;
            printf("linked against: %.1f\n", sdk);
            says("the root", root);
            says("a view of the app's in its own", list);
            UIViewController *page = over(list, UIModalPresentationFullScreen, false);
            says("a page over it", page);
            says("a page over that", over(page, UIModalPresentationFullScreen, true));
            says("a page a child of it presents", over(inside, UIModalPresentationFullScreen, false));
            says("a page over the root", over(root, UIModalPresentationFullScreen, false));
            says("a sheet on a phone", over(list, UIModalPresentationFormSheet, true));
            ios32::g_pad = true;
            says("a sheet on an iPad", over(list, UIModalPresentationFormSheet, true));
            says("a page sheet on an iPad", over(list, UIModalPresentationPageSheet, true));
            says("a page of no style on an iPad", over(list, UIModalPresentationFullScreen, false));
            ios32::g_pad = false;
            objc_setAssociatedObject(page, &kIos32GuestPresented, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            says("one the app did not present", page);
        }
        ios32::g_sdk = 3.1;
        UIViewController *left = nil;
        @autoreleasepool {
            UIView *gone = [[UIView alloc] initWithFrame:s_window.bounds];
            UIViewController *first = [UIViewController new];
            [s_window addSubview:gone];
            [gone addSubview:first.view];
            left = over(first, UIModalPresentationFullScreen, false);
            [first.view removeFromSuperview];
            [gone removeFromSuperview];
            [first release];
            [gone release];
        }
        says("a page over a view that is gone", left);
        // A window of its own: its root, a ground put into it, and a page over that.
        s_window = [[PlainWindow alloc] initWithFrame:s_window.bounds];
        UIViewController *first = [UIViewController new], *ground = [UIViewController new];
        [uikits("UIDropShadowView", uikits("UITransitionView", s_window)) addSubview:first.view];
        s_window.rootViewController = first;
        [s_window addSubview:ground.view];
        printf("the window named to itself, with no page: %s\n", Ios32HolderOfAPageIn(s_window) ? "a view" : "nothing");
        UIViewController *lain = over(ground, UIModalPresentationFullScreen, false);
        [s_window bringSubviewToFront:ground.view];
        for (double sdk : {3.1, 9.0}) {
            ios32::g_sdk = sdk;
            UIView *holder = Ios32HolderOfAPageIn(s_window);
            printf("the window named to itself, linked against %.1f: %s\n", sdk,
                   !holder ? "nothing" : holder == lain.view.superview ? "what the page is in" : "another");
        }
    }
    return 0;
}
"""


_SEE_THROUGH_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
// The program has no window of its own; a plain view stands for one.
@interface PlainWindow : UIView
@property (nonatomic, assign) UIViewController *rootViewController;
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
static PlainWindow *s_window;
static bool g_asking = false;
@interface Lying : UIView
@end
@implementation Lying
- (id)window { return g_asking ? (id)s_window : [super window]; }
@end
@interface Presenter : UIViewController
@property (nonatomic, retain) UIViewController *under;
@end
@implementation Presenter
- (void)loadView { self.view = [[[Lying alloc] initWithFrame:CGRectMake(0, 0, 320, 480)] autorelease]; }
- (UIViewController *)presentingViewController { return self.under; }
@end
static NSMutableString *g_heard;
static bool g_up = true, g_going = false, g_guest_dismisses = true;
@interface Ios32GameCenterViewController : UIViewController
@end
@implementation Ios32GameCenterViewController
- (UIViewController *)presentingViewController { return g_up ? self : nil; }
- (BOOL)isBeingDismissed { return g_going; }
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))then { [g_heard appendString:@"dismissed, "]; }
- (void)ios32Finish {
    [g_heard appendString:g_up ? @"told while up, " : @"told, "];
    g_going = g_up && g_guest_dismisses;
}
@@UNWIND@@
@end
@interface Picker : Ios32GameCenterViewController
@end
@implementation Picker
@end
@@CUT@@
static void shows(const char *what, UIViewController *shown, UIViewController *presenter) {
    g_asking = true;
    Ios32PresentSeeThrough(shown, presenter);
    g_asking = false;
    const UIModalPresentationStyle s = shown.modalPresentationStyle;
    printf("%s: %s\n", what, s == UIModalPresentationFullScreen ? "full" : s == UIModalPresentationOverFullScreen ? "over" : "as it was");
}
static UIViewController *seeThrough(Class cls) {
    UIViewController *c = [cls new];
    c.modalPresentationStyle = UIModalPresentationOverFullScreen;
    return c;
}
static void unwinds(const char *what, bool up, bool dismisses) {
    g_heard = [NSMutableString string];
    g_up = up;
    g_going = false;
    g_guest_dismisses = dismisses;
    [[Ios32GameCenterViewController new] performSelector:@selector(ios32Unwind)];
    printf("%s: %s\n", what, g_heard.UTF8String);
}
int main() {
    @autoreleasepool {
        setvbuf(stdout, nullptr, _IONBF, 0);
        s_window = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        UIView *menu = [[UIView alloc] initWithFrame:s_window.bounds], *holder = [[UIView alloc] initWithFrame:s_window.bounds];
        [s_window addSubview:menu];
        [s_window addSubview:holder];
        Presenter *lies = [Presenter new], *inside = [Presenter new], *alone = [Presenter new], *root = [Presenter new];
        Presenter *page = [Presenter new], *nowhere = [Presenter new];
        [menu addSubview:lies.view];
        [lies addChildViewController:inside];
        [s_window addSubview:inside.view];
        [s_window addSubview:alone.view];
        [holder addSubview:root.view];
        s_window.rootViewController = root;
        [menu addSubview:page.view];
        page.under = root;
        UIViewController *picker = seeThrough(Picker.class);
        shows("a presenter in a view of the app's", picker, lies);
        shows("...and the same screen again from one in the window", picker, alone);
        shows("Game Center's screen", seeThrough(Ios32GameCenterViewController.class), lies);
        shows("a child of such a presenter", seeThrough(Picker.class), inside);
        shows("the window's root", seeThrough(Picker.class), root);
        shows("a page that is presented itself", seeThrough(Picker.class), page);
        shows("one in no window", seeThrough(Picker.class), nowhere);
        shows("a screen of the app's own", seeThrough(UIViewController.class), lies);
        UIViewController *popped = [Picker new];
        popped.modalPresentationStyle = UIModalPresentationPopover;
        shows("a picker in a popover", popped, lies);
        unwinds("the app takes the screen down as it is told", true, true);
        unwinds("...and one that does not", true, false);
        unwinds("...and a screen that was not presented", false, false);
    }
    return 0;
}
"""


@tier("mac")
def check_a_see_through_stand_in_goes_as_its_screen_went() -> None:
    """Game Center's screen and the song picker were full screen, and their delegates took them down.

    So an app dismisses, as it is told, what is presented on the controller it sends that
    to: with the stand-in gone already that was the controller itself. And a game takes
    [[self view] superview] out there, UIKit's view, which was its menu while the stand-in
    went over the app. Where the presenter's view is all that is in the window it still
    does, since there would be nothing behind the notice.
    """
    print("\na see-through stand-in goes as the screen it stands for did")
    alerts = (ROOT / "core/src/bridge/objc_bridge/standins_alerts_popovers.mm").read_text()
    screen = (ROOT / "core/src/bridge/objc_bridge/standins_capture_gamecenter_share.mm").read_text()
    cut = alerts[alerts.index("static void Ios32PresentSeeThrough("):
                 alerts.index("// Marks a controller as one the guest is presenting, with the controller it is")]
    unwind = screen[screen.index("- (void)ios32Unwind {"):]
    unwind = unwind[:unwind.index("\n}\n") + 3]
    why, answers = _catalyst_run(_SEE_THROUGH_DRIVER.replace("@@CUT@@", cut).replace("@@UNWIND@@", unwind), "see_through")
    check("the driver runs", why, "")
    said = dict(answers)
    for name, want in (("a presenter in a view of the app's", "full"), ("...and the same screen again from one in the window", "over"),
                       ("Game Center's screen", "full"), ("a child of such a presenter", "full"), ("the window's root", "over"),
                       ("a page that is presented itself", "over"), ("one in no window", "over"),
                       ("a screen of the app's own", "over"), ("a picker in a popover", "as it was"),
                       ("the app takes the screen down as it is told", "told while up,"),
                       ("...and one that does not", "told while up, dismissed,"), ("...and a screen that was not presented", "told,")):
        check(name, said.get(name, "").strip(), want)
    check("it is settled before UIKit is asked, once the place of the presenter's view is noted",
          _in_order_text(alerts, "static void Ios32MarkGuestPresented(", "Ios32NotePresentedIn(shown, presenter);",
                         "Ios32PresentSeeThrough(shown, presenter);", "objc_setAssociatedObject(shown, &kIos32GuestPresented"), True)


_WENT_WITH_IT_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
namespace ios32 {
static double g_sdk = 4.3;
static double guestLinkedSdkTold() { return g_sdk; }
}
@interface Coming : UIViewController
@end
@implementation Coming
@end
// What the cut code asks UIKit about a dismissal, answered here: whether one runs, and its end.
static bool g_going = true;
static void (^g_ended)(id) = nil;
@interface Transition : NSObject
@end
@implementation Transition
- (BOOL)animateAlongsideTransition:(id)a completion:(void (^)(id))then { g_ended = [then copy]; return YES; }
@end
@interface Shown : UIViewController
@end
@implementation Shown
- (BOOL)isBeingDismissed { return g_going; }
@end
@interface Presenter : UIViewController
@property (nonatomic, retain) UIViewController *shown;
@end
@implementation Presenter
- (UIViewController *)presentedViewController { return self.shown; }
- (id)transitionCoordinator { return self.shown ? [[Transition new] autorelease] : nil; }
@end
//@@CUT@@
static UIView *s_menu;
static void turn() { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]]; }
enum How { Plain, PutBack, NotGoing, NoPage, Another, Later };
static void run(const char *what, How how, double sdk) {
    ios32::g_sdk = sdk;
    g_going = how != NotGoing;
    g_ended = nil;
    Presenter *p = [Presenter new];
    p.shown = how == NoPage ? nil : [Shown new];
    UIView *around = [[objc_getClass(how == Another ? "UIView" : "UITransitionView") alloc] initWithFrame:s_menu.bounds];
    [s_menu addSubview:around];
    [around addSubview:p.view];
    Ios32TakesTheTransitionOut(around);
    [around removeFromSuperview];
    if (how == PutBack) {  // the app's own -addSubview: while the dismissal runs
        Ios32PutsAViewIn(p.view);
        [s_menu addSubview:p.view];
    }
    [s_menu addSubview:p.view];  // UIKit's, at the end
    if (g_ended) g_ended(nil);
    turn();
    const bool there = p.view.superview == s_menu;
    if (how == Later) {  // the page is put up once more
        [s_menu addSubview:p.view];
        turn();
        printf("%s: %s, %s\n", what, there ? "there" : "gone", p.view.superview == s_menu ? "there" : "gone");
        return;
    }
    printf("%s: %s\n", what, there ? "there" : "gone");
}
int main() {
    @autoreleasepool {
        setvbuf(stdout, nullptr, _IONBF, 0);
        s_menu = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        run("the presenter's view, its transition taken out", Plain, 4.3);
        run("...in an app linked against 8.0", Plain, 8.0);
        run("...put up by the app itself meanwhile", PutBack, 4.3);
        run("...with nothing on its way down", NotGoing, 4.3);
        run("...by a view with no page over it", NoPage, 4.3);
        run("...and a view of the app's own taken out", Another, 4.3);
        run("...and put up again later", Later, 4.3);
    }
    return 0;
}
"""


@tier("mac")
def check_a_presenters_view_goes_with_the_transition() -> None:
    """An app that takes [[self view] superview] out as it dismisses has taken its own view out with it.

    A game's song page lies in its menu, presents the music picker and takes that out as
    the picker's delegate. What an iPhone 5 has is tools/devprobe's fw_presenter_within.
    """
    print("\na presenter's view goes with the transition the app takes out")
    alerts = (ROOT / "core/src/bridge/objc_bridge/standins_alerts_popovers.mm").read_text()
    cut = alerts[alerts.index("static char kIos32WentWithIt;"):
                 alerts.index("// The child of `container` that the uppermost page is in of those the app was")]
    why, answers = _catalyst_run(_WENT_WITH_IT_DRIVER.replace("//@@CUT@@", cut), "went_with_it")
    check("the driver runs", why, "")
    check("it does not come back, but where the app put it there or took something else out", answers,
          (("the presenter's view, its transition taken out", "gone"), ("...in an app linked against 8.0", "there"),
           ("...put up by the app itself meanwhile", "there"), ("...with nothing on its way down", "there"),
           ("...by a view with no page over it", "there"), ("...and a view of the app's own taken out", "there"),
           ("...and put up again later", "gone, there")))
    sends = (ROOT / "core/src/bridge/objc_bridge/trampoline_helpers.mm").read_text()
    check("the app's sends say so, before UIKit has them",
          (_in_order_text(sends, "struct GuestAddsViews {", "if (view) Ios32PutsAViewIn((UIView*)view);",
                          "struct GuestTakesViewDown {"),
           _in_order_text(sends, "struct GuestMovesARoot {", "UIView* const v = receiver;",
                          "Ios32TakesTheTransitionOut(v);", "UIWindow* const w = v.window;")), (True, True))


@tier("mac")
def check_an_app_is_told_what_its_page_was_in() -> None:
    """The app's -superview answers what a page and a root were in on the device, not UIKit's own views.

    A page of a game goes back by a method of the game's view, sent to its own
    view's superview, and a page presented sent it to UIKit's. What an iPhone 5
    has there by the SDK is tools/devprobe's fw_presented_in.
    """
    print("\nwhat a presented page is in, as the app is told")
    src = read_source("core/src/bridge/objc_bridge.mm")
    alerts = (ROOT / "core/src/bridge/objc_bridge/standins_alerts_popovers.mm").read_text()
    styles = alerts[alerts.index("static char kIos32AskedPresentationStyle;"):
                    alerts.index("// Set on a controller of the guest's as it is presented, to a table that")]
    told = alerts[alerts.index("static UIView* Ios32ToldSuperview(UIView* view) {"):
                  alerts.index("// Marks a controller as one the guest is presenting, with the controller it is")]
    # The program's own window, which UIKit knows nothing of.
    told = told.replace("= real.window;", "= [real isDescendantOfView:s_window] ? s_window : nil;")
    driver = _PRESENTED_IN_DRIVER.replace("@@CUT@@", "static char kIos32PresentedIn;\n" + styles + told)
    why, answers = _catalyst_run(driver, "presented")
    check("the driver runs", why, "")
    said, sdk = {}, ""
    for key, value in answers:
        sdk = value if key == "linked against" else sdk
        said[sdk, key] = value
    game, window, uikits = "the game", "the window", "UIKit's"
    for name, before, since in (("the root", window, window), ("a view of the app's in its own", uikits, uikits),
                                ("a page over it", game, uikits), ("a page over that", game, uikits),
                                ("a page a child of it presents", game, uikits),
                                ("a page over the root", window, uikits), ("a sheet on a phone", game, uikits),
                                ("a sheet on an iPad", uikits, uikits), ("a page sheet on an iPad", uikits, uikits),
                                ("a page of no style on an iPad", game, uikits),
                                ("one the app did not present", uikits, uikits)):
        check(name, (said.get(("3.1", name)), said.get(("9.0", name))), (before, since))
    check("a page over a view that is gone", said.get(("9.0", "a page over a view that is gone")), window)
    check("a page brought to the front under the window's own name is what is meant, before SDK 8",
          (said.get(("9.0", "the window named to itself, with no page")),
           said.get(("9.0", "the window named to itself, linked against 3.1")),
           said.get(("9.0", "the window named to itself, linked against 9.0"))),
          ("nothing", "what the page is in", "nothing"))
    check("...and the send names it",
          "if (UIView* const holder = Ios32HolderOfAPageIn(sibling)) named = handleFor(holder);" in src, True)
    check("the app's -superview is answered so",
          _in_order_text(src, 'strcmp(sel_name, "superview") == 0 && receiver) {',
                    "if (UIView* const told = Ios32ToldSuperview((UIView*)receiver))",
                    "cpu.r[0] = handleFor((void*)told);"), True)
    check("...the presenter's place being noted before UIKit is asked",
          "if (!shown) return;\n    Ios32NotePresentedIn(shown, presenter);" in alerts, True)
    check("a style is known to have been given by its setter",
          _in_order_text(src, "SEL style = @selector(setModalPresentationStyle:);", "Ios32NoteTheStyleSaid(self);"), True)
    check("a view brought to the front or sent to the back is moved with UIKit's around it",
          _in_order_text(src, 'strcmp(sel_name, "bringSubviewToFront:") == 0 ||',
                    'strcmp(sel_name, "sendSubviewToBack:") == 0) &&', "uint32_t& named = cpu.r[stacks ? 3 : 2];",
                    "UIView* sibling = (UIView*)objectFor(named);",
                    "if (up && up != sibling) named = handleFor(up);"), True)
    check("docs/debugging.md has the switch",
          "- `IOS32_PRESENTED_IN=0`" in (ROOT / "docs" / "debugging.md").read_text(), True)


@tier("mac")
def check_a_nested_controller_of_an_old_app_is_told_nothing() -> None:
    """Before iOS 5 UIKit said nothing to a controller whose view is in another's.

    An app of the time told it itself: a picture book's page took its pictures
    down in the -viewWillDisappear: the book sent as it turned the page. UIKit
    has said it since iOS 5, to apps linked against that; the settings put up
    over a page took the page's pictures down, and it came back black. What an
    iPhone 5 says by the SDK is tools/devprobe's fw_nested_appearance.

    It is settled by the first half of each pair, and a class with a method for
    the second alone was told: a game's level began twice (fw_nested_late).
    """
    print("\na nested controller of an app before iOS 5 is told nothing")
    src = read_source("core/src/bridge/objc_bridge.mm")
    start = src.index("thread_local int t_climbing_parents = 0;")
    last = src.index("void hearTheFirstHalves() {")
    cut = src[start:src.index("\n}\n", last) + 3]
    why, answers = _catalyst_run(_NESTED_CONTROLLER_DRIVER.replace("@@CUT@@", cut), "nested")
    check("the driver runs", why, "")
    got = dict(answers)
    both = {"told": "told told", "untold": "untold untold"}
    for name, want in (("into a window", "told"), ("into another's view", "untold"),
                       ("in another's view already", "untold"), ("out of it", "untold"),
                       ("the outer one", "told"), ("in a plain view", "told"), ("beside it", "told"),
                       ("a view on its way to nowhere known", "told"), ("a container's page", "told"),
                       ("one said to be in a container", "untold"), ("a child of a plain one", "untold"),
                       ("presents", "told"), ("its own is gone", "told"),
                       ("covered with the outer one", "untold"), ("uncovered with it", "untold"),
                       ("...and out again", "untold"), ("out as its own is gone", "told"),
                       ("linked against 5.0", "told"), ("not known", "told")):
        check(name, got.get(name), both[want])
    check("...which it is no more the next time", got.get("in and out once more"), "untold untold untold untold")
    check("a class that hears only the second half is told as one that hears both",
          [got.get(name) for name in ("a late one", "a late one goes", "a late one presents",
                                      "a late one's own is gone", "a late one into a window")],
          ["untold", "untold", "told", "told", "told"])
    check("...and one the app sent the first half by hand, by where its view is at the second",
          (got.get("by hand"), got.get("by hand, hears both")), ("untold told", "untold told"))
    check("...every session's bindClasses seeing to it",
          "installGuestNibsUnderTheirOwnLoadView();\n    hearTheFirstHalves();" in src, True)
    check("nothing else is kept from anyone", (got.get("another method"), got.get("no controller")),
          ("told", "told"))
    entry = src[src.index("if (b->quietDisappearance() && !t->block && !t->function &&"):]
    check("the framework's call is asked about, on the main thread, before the guest's method runs",
          0 <= entry.find("appearanceIsLeftUntold(self_obj, t->selector, (UIView*)t_guest_adding_into,")
          < entry.find("struct BorrowedEntry {"), True)
    check("...with the view the guest is adding to",
          "t_guest_adding_into = receiver;" in src and "t_guest_adding_into = outer;" in src, True)
    # A library's page has a navigation controller in it that places its frame as
    # it hears that a page was shown, which UIKit of today says in the
    # -viewDidAppear: that is kept from it (tools/devprobe's fw_nested_shows).
    check("a navigation controller's delegate hears that its page was shown, and the guest's own "
          "-viewDidAppear: nothing", got.get("a page shown"), "page")
    check("...once of each page: UIKit of iOS 16 says it at the page's layout still",
          (got.get("a page it has heard of"), got.get("a later page")), ("nothing", "next"))
    check("...and a controller of no pages is sent nothing", got.get("no pages to show"), "nothing")
    untold = entry[entry.index("appearanceIsLeftUntold(self_obj,"):entry.index("struct BorrowedEntry {")]
    check("...said as the second half of its coming is kept from it",
          'if (t->selector == "viewDidAppear:") '
          "aNavigationControllerSaysItShowed(self_obj, *(BOOL*)avalues[2]);" in untold, True)
    check("...and what the delegate hears is noted as it hears it",
          't->selector == "navigationController:didShowViewController:animated:")\n'
          "        noteThePageShown(*(id*)avalues[2], *(id*)avalues[3]);" in entry[:entry.index(untold)], True)
    check("docs/debugging.md has the switch",
          "- `IOS32_NESTED_UNTOLD=0`" in (ROOT / "docs" / "debugging.md").read_text(), True)
    # A controller of UIKit's own class with the guest's views in it is the
    # guest's screen as well: the book's settings are one.
    hook = src[src.index("static dispatch_once_t present_once;"):]
    hook = hook[:hook.index("static dispatch_once_t dismiss_once;")]
    check("a plain controller the guest presents is settled as its screens are",
          "(bridge->guestOwnsController(shown) || Ios32GuestPresentsAPlainOne(shown))" in hook, True)
    plain = src[src.index("static BOOL Ios32GuestPresentsAPlainOne(UIViewController* shown) {"):]
    plain = plain[:plain.index("\n}\n")]
    check("...by the mark a presentation of the guest's has, and UIKit's own classes exactly",
          ("if (!objc_getAssociatedObject(shown, &kIos32GuestPresented)) return NO;" in plain,
           "cls == UIViewController.class" in plain), (True, True))


_UNFRAMED_WINDOW_DRIVER = r"""
#import <UIKit/UIKit.h>
// The program has no window of its own; a plain view stands for one.
@interface PlainWindow : UIView
@property (nonatomic, retain) UIViewController *rootViewController;
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
@@CUT@@
static UIView *sized(double x, double y, double w, double h) {
    return [[UIView alloc] initWithFrame:CGRectMake(x, y, w, h)];
}
static void run(const char *name, UIView *of_the_guest, UIView *in_it) {
    const CGSize display = CGSizeMake(874, 402);
    PlainWindow *w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 874, 402)];
    UIView *transition = sized(0, 0, 874, 402), *shadow = sized(0, 0, 874, 402);
    w.rootViewController = [UIViewController new];
    w.rootViewController.view = of_the_guest;
    if (in_it) [of_the_guest addSubview:in_it];
    [shadow addSubview:of_the_guest];
    [transition addSubview:shadow];
    [w addSubview:transition];
    w.frame = CGRectMake(0, 0, 480, 320);
    layRootWithItsWindow(w, display);
    printf("%s:", name);
    for (UIView *v in @[transition, shadow, of_the_guest])
        printf(" %gx%g", v.bounds.size.width, v.bounds.size.height);
    if (in_it) printf(" %gx%g", in_it.bounds.size.width, in_it.bounds.size.height);
    printf("\n");
}
int main() {
    @autoreleasepool {
        run("left at the display's size", sized(0, 0, 874, 402), nil);
        run("with a view of its own in it", sized(0, 0, 874, 402), sized(10, 10, 100, 50));
        run("given a size by the guest", sized(0, 0, 960, 640), nil);
        PlainWindow *none = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 480, 320)];
        layRootWithItsWindow(none, CGSizeMake(874, 402));
        none.rootViewController = [UIViewController new];
        none.rootViewController.view = sized(0, 0, 874, 402);
        layRootWithItsWindow(none, CGSizeMake(874, 402));
        printf("a root that is in no window yet: %g\n",
               none.rootViewController.view.bounds.size.width);
    }
    return 0;
}
"""


@tier("mac")
def check_a_root_in_an_unframed_window_is_laid_with_it() -> None:
    """A window nobody framed is given the told size with its root's view in it.

    A nib holds such a window with its root controller connected, and UIKit has
    the controller's view in it, the display's size, before the window is
    adopted. A game's GL view stayed so and its picture ran off the screen.
    """
    print("\na root in a window nobody framed is laid with it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    start = src.index("static void layRootWithItsWindow(UIWindow* w, CGSize was) {")
    cut = src[start:src.index("\n}\n", start) + 3]
    why, answers = _catalyst_run(_UNFRAMED_WINDOW_DRIVER.replace("@@CUT@@", cut), "unframed")
    check("the driver runs", why, "")
    got = dict(answers)
    check("the root's view and what UIKit holds it in take the window's size",
          got.get("left at the display's size"), "480x320 480x320 480x320")
    check("...and what the guest has in the view is left to the view",
          got.get("with a view of its own in it"), "480x320 480x320 480x320 100x50")
    check("a view the guest sized keeps its size",
          got.get("given a size by the guest"), "480x320 480x320 960x640")
    check("a root whose view is in no window yet is left", got.get("a root that is in no window yet"), "874")
    adopt = src[src.index("static void adoptWindowOnScreen(UIWindow* w) {"):]
    adopt = adopt[:adopt.index("\n}\n")]
    check("...as the window is adopted, after it has its size",
          0 <= adopt.find("w.frame = told_frame;") < adopt.find("layRootWithItsWindow(w, display);"), True)


_WINDOW_END_DRIVER = r"""// Written by tests/checks/objc_standins.py, check_a_window_let_go_of_goes_with_its_controllers:
// what becomes of a window the guest gave its last reference to back, cut from
// core/src/bridge/objc_bridge/camera_windows_register.mm.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <algorithm>
#include <atomic>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>
static NSMutableString* g_told;
static void say(NSString* what) { [g_told appendFormat:@"%@%@", g_told.length ? @" " : @"", what]; }
// The program has no window of its own; a plain view stands for one, and tells
// its root as today's UIWindow does, from inside its -dealloc, unless it was
// hidden and has told it by then.
@interface PlainWindow : UIView
@property (nonatomic, retain) UIViewController* rootViewController;
@end
#define UIWindow PlainWindow
#define EMBEDDED 1

@class Ios32WindowEnd;
uint64_t bridgeGeneration() { return 1; }
struct ObjCBridge;
static ObjCBridge* g_live;
static ObjCBridge* bridgeOfGeneration(uint64_t g) { return g == 1 ? g_live : nullptr; }
static void forgetARootTheLauncherAdopted(const void*) {}
struct BridgeSection {
    explicit BridgeSection(ObjCBridge&) {}
};
struct ObjCBridge {
    bool embedded_ = true;
    std::atomic<bool> shut_down_{false}, died_{false};
    void *key_window_ = nullptr, *key_before_system_window_ = nullptr;
    std::vector<void*> guest_windows_, emptied_windows_, appearance_windows_;
@@MEMBERS@@
    void waitForNothing();
    bool quiet = false;
    bool quietDisappearance() { return quiet; }
    void setQuietDisappearance(bool on) { quiet = on; }
    void runOnMainThread(void (^work)(void)) { work(); }
    // What this side of the table has of the window: one, in this program.
    void* table = nullptr;
    void tableLetsGoOf(const void* obj) {
        if (table == obj) table = nullptr, [(id)obj release];
    }
    void endGuestAppearanceIn(void* w) {
        auto it = std::find(appearance_windows_.begin(), appearance_windows_.end(), w);
        if (it == appearance_windows_.end()) return;
        appearance_windows_.erase(it);
        [(id)w release];
    }
    static void nameWeakly(void** slot, void* obj);
    static void* namedRetained(void** slot);
    bool waitsForAWindowsEnd(const void* controller, const std::string& selector);
    void windowHasEnded(const void* ending);
    void takeDownWindowLetGo(void* window);
    void windowCameBack(void* window);
    void sweepWindowsLetGo();
};
extern "C" id objc_storeWeakOrNil(id* location, id obj);
extern "C" id objc_loadWeakRetained(id* location);
void ObjCBridge::nameWeakly(void** slot, void* obj) { objc_storeWeakOrNil((id*)slot, (id)obj); }
void* ObjCBridge::namedRetained(void** slot) { return (void*)objc_loadWeakRetained((id*)slot); }
namespace ios32 { using ::ObjCBridge; using ::bridgeOfGeneration; }
@@CLASS@@
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
@@CUT@@

@interface Shown : UIViewController
@end
@implementation Shown
- (void)viewWillDisappear:(BOOL)animated {
    // As trampolineCall asks for a guest's method.
    if (g_live->quiet || g_live->waitsForAWindowsEnd(self, "viewWillDisappear:")) return;
    say(@"willGo");
}
- (void)viewDidDisappear:(BOOL)animated {
    if (g_live->quiet || g_live->waitsForAWindowsEnd(self, "viewDidDisappear:")) return;
    say(@"gone");
}
- (void)dealloc {
    say(@"-controller");
    [super dealloc];
}
@end
@interface Drawn : UIView
@end
@implementation Drawn
- (void)dealloc {
    say(@"-view");
    [super dealloc];
}
@end
@implementation PlainWindow
- (void)dealloc {
    if (!self.hidden) {
        [_rootViewController beginAppearanceTransition:NO animated:NO];
        [_rootViewController endAppearanceTransition];
    }
    say(@"-window");
    [_rootViewController release];
    [super dealloc];
}
@end

// A window of the guest's, up: the guest has it once, the table once, UIKit's
// appearance once and the bridge once. `added` puts the controller's view in
// it by hand rather than making it the root.
static Shown* s_controller;
static PlainWindow* up(bool added) {
    ObjCBridge& b = *g_live;
    PlainWindow* w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    s_controller = [Shown new];
    if (added) [w addSubview:s_controller.view];
    else w.rootViewController = s_controller;
    [w addSubview:[[Drawn new] autorelease]];
    [s_controller beginAppearanceTransition:YES animated:NO];
    [s_controller endAppearanceTransition];
    b.guest_windows_.push_back([w retain]);
    b.appearance_windows_.push_back([w retain]);
    b.table = [w retain];
    b.key_window_ = w;
    [g_told setString:@""];
    return w;
}
static void answer(const char* what) {
    ObjCBridge& b = *g_live;
    printf("%s: %s; %zu listed, key %s\n", what, g_told.UTF8String, b.guest_windows_.size(),
           b.key_window_ ? "yes" : "no");
    b.guest_windows_.clear(), b.emptied_windows_.clear(), b.let_go_windows_.clear(), b.let_go_told_.clear();
    b.appearance_windows_.clear(), b.key_window_ = nullptr, b.table = nullptr;
}
int main() {
    g_told = [NSMutableString new];
    ObjCBridge b;
    g_live = &b;
    @autoreleasepool {
        for (bool added : {false, true}) {
            const std::string how = added ? "a view's controller" : "a root";
            PlainWindow* w;
            @autoreleasepool {
                w = up(added);
                if (!added) [s_controller release];
            }
            [g_told setString:@""];
            @autoreleasepool {
                b.takeDownWindowLetGo(w);
                [w release];
                say(@"released");
                if (added) [s_controller release];
            }
            answer((added ? "a view's controller, held for a while" : "a root only the window held"));
            @autoreleasepool { w = up(added); }
            [g_told setString:@""];
            @autoreleasepool {
                b.takeDownWindowLetGo(w);
                [w release];
                say(@"released");
            }
            answer((how + " somebody holds").c_str());
        }
        PlainWindow* w;
        @autoreleasepool {
            w = up(false);
            [s_controller release];
        }
        [g_told setString:@""];
        @autoreleasepool {
            [[w retain] autorelease];
            b.takeDownWindowLetGo(w);
            [w release];
            say(@"released");
        }
        say(@"pool");
        b.sweepWindowsLetGo();
        answer("one a pool of the turn's had");
        PlainWindow* held;
        for (bool added : {false, true}) {
            @autoreleasepool { w = up(added); }
            held = [w retain];
            [g_told setString:@""];
            @autoreleasepool {
                b.takeDownWindowLetGo(w);
                [w release];
            }
            say(@"released");
            b.sweepWindowsLetGo();
            say(held.hidden ? @"hidden" : @"up");
            b.sweepWindowsLetGo();
            say(@"later");
            [held release];
            b.sweepWindowsLetGo();
            answer(added ? "one still held at the end of the turn, with a view's controller"
                         : "one still held at the end of the turn");
        }
        @autoreleasepool { w = up(false); }
        held = [w retain];
        [g_told setString:@""];
        @autoreleasepool {
            b.takeDownWindowLetGo(w);
            [w release];
        }
        b.windowCameBack(w);
        b.sweepWindowsLetGo();
        say(w.hidden ? @"hidden" : @"up");
        answer("one the guest shows again");
    }
    return 0;
}
"""


@tier("mac")
def check_a_window_let_go_of_goes_with_its_controllers() -> None:
    """A window the guest let go of is deallocated, and only the controllers left are told.

    The measurements are fw.window.end.* (tools/devprobe/cases/fw_window_end.m).
    A window was kept to the session's end with everything in it, so a library
    that makes its screens again once the old ones are gone showed them once.
    """
    print("\na window the guest let go of goes, and its controllers with it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    windows = src[src.index("void ObjCBridge::takeDownWindowLetGo(void* window) {"):]
    windows = windows[:windows.index("int ObjCBridge::registerGuestClasses(")]
    # Without what becomes of a window's root, which is check_a_window_given_a_root_tells_nothing_twice's.
    roots = windows.index("// The root controllers the launcher gave the guest's windows, once the guest has")
    after = windows.index("\n}\n", windows.index("bool ObjCBridge::rootIsLetGo(")) + 3
    windows = windows[:roots] + windows[after:]
    end = src[src.index("@interface Ios32WindowEnd : NSObject {"):]
    end = end[:end.index("@interface Ios32PlainContainerReaper")]
    header = (ROOT / "core/include/ios32/objc_bridge/identity_session.h").read_text()
    members = header[header.index("    std::vector<void*> let_go_windows_;"):]
    members = members[:members.index("    void hearTheWindowsEnd(void* window, bool told);\n")]
    members += "    void hearTheWindowsEnd(void* window, bool told);\n"
    program = (_WINDOW_END_DRIVER.replace("@@MEMBERS@@", members).replace("@@CLASS@@", end)
               .replace("@@CUT@@", windows))
    why, answers = _catalyst_run(program, "window_end")
    check("the driver runs", why, "")
    got = dict(answers)
    check("the release deallocates it, its root is told nothing where nobody else has it, and its views are the pool's",
          got.get("a root only the window held"), "-window -controller released -view; 0 listed, key no")
    check("...nor is anything kept back from one that somebody has",
          (got.get("a root somebody holds"), got.get("a view's controller somebody holds")),
          ("-window willGo gone released -view; 0 listed, key no",) * 2)
    check("...whose own end comes when it is let go of",
          got.get("a view's controller, held for a while"),
          "-window willGo gone released -controller -view; 0 listed, key no")
    check("one that a pool of the turn's had goes at the end of the turn",
          got.get("one a pool of the turn's had"), "released pool -window -controller -view; 0 listed, key no")
    check("one still held then is hidden and its controllers told, once, and it goes when it can",
          (got.get("one still held at the end of the turn"),
           got.get("one still held at the end of the turn, with a view's controller")),
          ("released willGo gone hidden later -window -view; 0 listed, key no",) * 2)
    check("one the guest shows again stays as it is", got.get("one the guest shows again"), "up; 1 listed, key no")


_SAFE_AREA_TAKEN_BACK_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_controller_out_of_its_window_keeps_what_was_taken_off_it: keepControllerOutOfTheSafeArea and what a
// navigation bar has of its own, cut from core/src/bridge/objc_bridge/run_loop_chrome.mm.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <algorithm>
#include <unordered_set>
#include <vector>
static bool g_hidden;
static bool guestHidesTheStatusBar() { return g_hidden; }
struct ObjCBridge {
    bool embedded_ = true, shut_down_ = false, died_ = false;
    int swept = 0;
    std::vector<void*> guest_windows_;
    std::unordered_set<const void*> safe_area_cancelled_;
    void keepControllerOutOfTheSafeArea(void* receiver);
    void measureTheSafeAreaAfresh(void* controller);
    void settleGuestBarsSoon() { ++swept; }
};
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
double insetKeptForABar(const void* controller);
@@CUT@@
// What UIKit does, as it was measured on iOS 27.3: a view in a window has the scene's inset and what its
// controller adds, never less than nothing, and one out of its window what it had there. A driver has no
// window, so the view says whether it is in one while the bridge asks, and at no other time: UIKit asks also, as
// a transaction ends, and sends what it is told what only a window answers.
static bool g_asking;
@interface Bars : UINavigationController
@property(nonatomic) UIEdgeInsets more;
@property(nonatomic, assign) UIViewController* over;
@end
@implementation Bars
- (UIEdgeInsets)additionalSafeAreaInsets { return self.more; }
- (void)setAdditionalSafeAreaInsets:(UIEdgeInsets)to { self.more = to; }
- (UIViewController*)presentingViewController { return self.over; }
@end
@interface Pane : UIView
@property(nonatomic) CGFloat less;
@property(nonatomic) BOOL placed;
@property(nonatomic) CGFloat had;
@property(nonatomic) BOOL covered;
@property(nonatomic, assign) Bars* by;
@end
@implementation Pane
- (UIWindow*)window { return g_asking && self.placed ? (UIWindow*)self : nil; }
- (UIEdgeInsets)safeAreaInsets {
    if (self.placed && !self.covered) self.had = self.less ? 62 - self.less + self.by.more.top : MAX(0, 62 + self.by.more.top);
    return UIEdgeInsetsMake(self.had, 0, 0, 0);
}
@end
int main() {
    @autoreleasepool {
        for (int hidden = 0; hidden < 2; ++hidden) {
            g_hidden = hidden;
            ObjCBridge bridge;
            Bars* c = [[Bars new] autorelease];
            Pane* v = [[[Pane alloc] initWithFrame:CGRectMake(0, 0, 320, 480)] autorelease];
            v.by = c;
            c.view = v;
            const auto asked = [&](BOOL placed, int times) {
                v.placed = placed;
                g_asking = true;
                for (int i = 0; i < times; ++i) bridge.keepControllerOutOfTheSafeArea(c);
                g_asking = false;
                return lround(c.more.top);
            };
            const char* bar = hidden ? "hidden" : "shown";
            const long before = asked(NO, 2), in = asked(YES, 1), again = asked(YES, 3);
            // The launcher takes the whole of it off a root as it settles its windows, and then the view goes.
            c.more = UIEdgeInsetsMake(-62, 0, 0, 0);
            (void)v.safeAreaInsets;
            const long out = asked(NO, 5), back = asked(YES, 1);
            printf("status bar %s: %ld, in its window %ld, asked again %ld, out of it %ld, back in it at %ld\n", bar,
                   before, in, again, out, back + 62);
        }
        // A bar that stands ten points down its controller's view.
        for (int hidden = 0; hidden < 2; ++hidden) {
            for (int placed = 0; placed < 3; ++placed) {
                g_hidden = hidden;
                g_bars_top = 10;
                ObjCBridge bridge;
                Bars* c = [[Bars new] autorelease];
                Pane* v = [[[Pane alloc] initWithFrame:CGRectMake(0, 0, 320, 480)] autorelease];
                v.by = c;
                c.view = v;
                UIViewController* around = [[UIViewController new] autorelease];
                giveTheBarItsInset(c, false, !hidden);
                const long made = lround(c.more.top);
                if (placed == 1) c.over = around;
                if (placed == 2) [around addChildViewController:c];
                const auto asked = [&] {
                    v.placed = g_asking = true;
                    for (int i = 0; i < 2; ++i) bridge.keepControllerOutOfTheSafeArea(c);
                    g_asking = false;
                    return lround(c.more.top);
                };
                const long in = asked();
                giveTheBarItsInset(c, true, !hidden);
                const long gone = lround(c.more.top);
                c.navigationBarHidden = YES;
                const long still = asked();
                giveTheBarItsInset(c, false, !hidden);
                c.navigationBarHidden = NO;
                const char* const how[] = {"alone", "presented", "a child"};
                printf("ten down, %s, status bar %s: made %ld, in its window %ld, bar hidden %ld and asked %ld, "
                       "shown %ld\n", how[placed], hidden ? "hidden" : "shown", made, in, gone, still, asked());
            }
        }
        // One that is handed nothing once UIKit has asked about the status bar, and the inset again after that.
        for (int placed = 0; placed < 8; ++placed) {
            g_hidden = false;
            ObjCBridge bridge;
            Bars* c = [[Bars new] autorelease];
            if (placed == 4) bridge.keepControllerOutOfTheSafeArea(c);
            Pane* v = [[[Pane alloc] initWithFrame:CGRectMake(0, 0, 320, 480)] autorelease];
            v.by = c;
            c.view = v;
            giveTheBarItsInset(c, false, true);
            if (placed != 0 && placed < 5) c.over = [[UIViewController new] autorelease];
            v.placed = g_asking = true;
            if (placed != 3) bridge.guest_windows_.push_back(v);
            // The launcher's own, as it settles its windows.
            if (placed == 5) c.more = UIEdgeInsetsMake(-52, 0, 0, 0);
            else if (placed != 2 && placed != 4) bridge.keepControllerOutOfTheSafeArea(c);
            if (placed == 6) {
                giveTheBarItsInset(c, true, true);
                g_asking = false;
                c.navigationBarHidden = YES;
                g_asking = true;
            }
            // One that is covered goes on naming what it had for a while.
            if (placed == 7) {
                v.had = 62 + 10;
                v.covered = YES;
            }
            // What UIKit of another system does by itself: asks for the window as the run loop goes to sleep.
            __block int seen = 0;
            const CFRunLoopObserverRef sleeps = CFRunLoopObserverCreateWithHandler(
                nullptr, kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 0,
                ^(CFRunLoopObserverRef, CFRunLoopActivity) { seen += v.window != nil; });
            CFRunLoopAddObserver(CFRunLoopGetMain(), sleeps, kCFRunLoopDefaultMode);
            std::string way;
            const auto told = [&](CGFloat less) {
                v.less = less;
                const int swept = bridge.swept;
                g_asking = true;
                dispatch_async(dispatch_get_main_queue(), ^{ g_asking = true; });
                bridge.measureTheSafeAreaAfresh(c);
                dispatch_async(dispatch_get_main_queue(), ^{ g_asking = false; });
                g_asking = false;
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
                way += std::to_string(lround(c.more.top)) + (bridge.swept > swept ? " asked, " : ", ");
            };
            for (CGFloat less : {0, 62, 62, 0}) told(less);
            CFRunLoopObserverInvalidate(sleeps);
            CFRelease(sleeps);
            if (seen) way += "a window at other times ";
            const char* const how[] = {"a root", "a presented one", "one UIKit presented", "one in another's window",
                                       "one that had no view yet", "one the launcher dealt with",
                                       "a root with its bar hidden since", "a root that is covered"};
            printf("%s told of its inset: %s\n", how[placed], way.c_str());
        }
        g_hidden = false;
        ObjCBridge bridge;
        UITabBarController* const tabs = [[UITabBarController new] autorelease];
        Bars* const page = [[Bars new] autorelease];
        tabs.viewControllers = @[ [[UIViewController new] autorelease], page ];
        const bool before = aTabHasItsBarsInset(tabs);
        giveTheBarItsInset(page, false, true);
        printf("a tab bar controller's pages: %d, with a bar of ten %d, a page itself %d\n", before,
               aTabHasItsBarsInset(tabs), aTabHasItsBarsInset(page));
    }
    return 0;
}
"""


@tier("mac")
def check_a_controller_out_of_its_window_keeps_what_was_taken_off_it() -> None:
    """A navigation controller's bar stands where it stood, however often its -view was asked for out of its window.

    The scene's inset is measured from what the view answers and taken off its controller at a -view. A view out
    of a window goes on answering what it last had, so each -view there took another number for the scene's inset:
    the bars of an app that flips between two navigation controllers came back twenty points lower for each. An
    iPhone 5 draws them in one place throughout (fw.flip.*, tools/devprobe/cases/fw_flip_bars.m)."""
    print("\na controller out of its window, and the safe area taken off it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("static char kIos32BarsInset;"):]
    keep = body.index("void ObjCBridge::keepControllerOutOfTheSafeArea(")
    # The first #if is before what is cut.
    cut = ("#if TARGET_OS_IPHONE\n" + body[:body.index("\n}\n", keep) + 3]
           + _part(src, "void ObjCBridge::measureTheSafeAreaAfresh(void* controller) {") + "\n}\n")
    why, answers = _catalyst_run(_SAFE_AREA_TAKEN_BACK_DRIVER.replace("@@CUT@@", cut), "safe_area_taken_back")
    check("the driver runs", why, "")
    got = dict(answers)
    check("with the status bar shown the bar keeps its twenty points, whatever is asked out of the window",
          got.get("status bar shown"), "0, in its window -42, asked again -42, out of it -62, back in it at 20")
    check("with none it keeps the top", got.get("status bar hidden"),
          "0, in its window -62, asked again -62, out of it -62, back in it at 0")
    # A bar that stands ten points down a controller's view, 54 high, ends at 64 with ten for an inset, which is
    # where the page begins: tests/data/bar_page_iphone5_ios9.txt.
    ten = "made 10, in its window -52, bar hidden -62 and asked -62, shown -52"
    check("a navigation controller whose bar stands ten points down has those ten as long as the bar is shown",
          [got.get(f"ten down, alone, status bar {k}") for k in ("shown", "hidden")], [ten] * 2)
    check("...a presented one also, and the status bar's twenty with its bar hidden",
          [got.get(f"ten down, presented, status bar {k}") for k in ("shown", "hidden")],
          [ten.replace("hidden -62 and asked -62", "hidden -42 and asked -42"), ten])
    check("...and one in another controller, which has nothing of the scene's to take off",
          [got.get(f"ten down, a child, status bar {k}") for k in ("shown", "hidden")],
          ["made 10, in its window 10, bar hidden 0 and asked 0, shown 10"] * 2)
    # UIKit asks a controller about the status bar after its view is in the window, and hands one that hides it no
    # inset at the top from then on: a bar stood at 72, and the first row of a page without a bar at 62.
    check("one that is handed another inset since is measured again, where its insets were taken back here",
          [str(got.get(f"{k} told of its inset")).strip()
           for k in ("a presented one", "one that had no view yet")], ["-52, 10, 10, -52,"] * 2)
    # One that is not presented is the launcher's to look for once nothing is taken off it any more.
    check("...a root also, which is then the launcher's again",
          [str(got.get(f"{k} told of its inset")).strip() for k in ("a root", "a root with its bar hidden since")],
          ["-52, 10, 10, 10 asked,", "-62, 0, 0, 0 asked,"])
    check("...and not while it names the inset it had before, as one that is covered does",
          str(got.get("a root that is covered told of its inset")).strip(), "-52, -52, -52, -52,")
    check("...and by the launcher, where that took them back",
          str(got.get("one the launcher dealt with told of its inset")).strip(), "-52, -52 asked, -52 asked, -52,")
    check("...and what UIKit presented or has in a window of its own is left alone",
          [str(got.get(f"{k} told of its inset")).strip() for k in ("one UIKit presented", "one in another's window")],
          ["10, 10, 10, 10,", "-52, -52, -52, -52,"])
    check("a tab bar controller leaves the place of a bar to its pages", got.get("a tab bar controller's pages"),
          "0, with a bar of ten 1, a page itself 0")


_BARS_PAGE_DRIVER = r"""// Written by tests/checks/objc_standins.py, check_a_page_begins_where_its_bar_ends:
// installThePlaceOfABarsPage and what it calls, cut from core/src/bridge/objc_bridge/{call_guest,run_loop_chrome}.mm.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <algorithm>
#include <string>
#include <vector>
double insetKeptForABar(const void* controller);
@@OF_THE_BAR@@
struct Bridge {
    std::vector<void*> measured;
    bool guestHidesTheStatusBar() { return true; }
    void measureTheSafeAreaAfresh(void* controller) { measured.push_back(controller); }
};
static Bridge g_the_bridge, *g_bridge = &g_the_bridge;
static thread_local int t_guest_makes = 0;
static bool g_held = true;
static bool theGuestHolds(id) { return g_held; }
@interface Guests : UINavigationController
@end
@implementation Guests
@end
@interface Systems : UINavigationController
@end
@implementation Systems
@end
static bool ofTheClassOrTheGuests(id obj, Class framework) {
    return [obj class] == framework || [obj class] == [Guests class];
}
static CGFloat g_stands = 0;
@interface Plain : UIViewController
@end
@implementation Plain
@end
@@CUT@@
static std::string say(UINavigationController* made) {
    const std::string now = std::to_string(lround(made.additionalSafeAreaInsets.top));
    [made release];
    return now + " ";
}
int main() {
    @autoreleasepool {
        installThePlaceOfABarsPage();
        UINavigationController* const older = [[UINavigationController new] autorelease];
        printf("where a bar stands at the top: %g, noted %d\n", older.additionalSafeAreaInsets.top,
               hasItsBarsInsetNoted(older));
        g_stands = 10;
        installThePlaceOfABarsPage();
        UIViewController* const page = [[UIViewController new] autorelease];
        NSData* const kept = [NSKeyedArchiver archivedDataWithRootObject:[[UINavigationController new] autorelease]
                                                   requiringSecureCoding:NO
                                                                   error:nil];
        for (Class cls : {[UINavigationController class], [Guests class], [Systems class]}) {
            std::string all = say([[cls alloc] init]) + say([[cls alloc] initWithRootViewController:page]) +
                              say([[cls alloc] initWithNavigationBarClass:nil toolbarClass:nil]) +
                              say([[cls alloc] initWithNibName:nil bundle:nil]);
            printf("%s: %s\n", class_getName(cls), all.c_str());
        }
        const auto read = [&] {
            NSKeyedUnarchiver* const from = [[[NSKeyedUnarchiver alloc] initForReadingFromData:kept error:nil] autorelease];
            from.requiresSecureCoding = NO;
            return say([[from decodeObjectForKey:NSKeyedArchiveRootObjectKey] retain]);
        };
        g_held = false;
        const std::string others = say([UINavigationController new]) + read();
        t_guest_makes = 1;
        printf("one the guest does not hold: %sout of its nib: %s\n", others.c_str(), read().c_str());
        t_guest_makes = 0;
        g_held = true;
        UINavigationController* const nav = [[Guests alloc] initWithRootViewController:page];
        std::string way;
        const auto now = [&] { way += std::to_string(lround(nav.additionalSafeAreaInsets.top)) + " "; };
        nav.navigationBarHidden = YES;
        now();
        nav.navigationBarHidden = NO;
        now();
        nav.additionalSafeAreaInsets = UIEdgeInsetsMake(17, 0, 0, 0);
        [nav setNavigationBarHidden:YES animated:NO];
        now();
        [nav setNavigationBarHidden:NO animated:NO];
        now();
        Systems* const its = [Systems new];
        its.additionalSafeAreaInsets = UIEdgeInsetsMake(17, 0, 0, 0);
        its.navigationBarHidden = YES;
        its.navigationBarHidden = NO;
        installTheWatchOnTheSafeArea();
        for (Class cls : {[UIViewController class], [Plain class], [Guests class], [UITabBarController class]}) {
            UIViewController* const one = [[cls new] autorelease];
            g_the_bridge.measured.clear();
            const auto looked = [&] {
                const auto& all = g_the_bridge.measured;
                const bool ok = !all.empty() && std::count(all.begin(), all.end(), (void*)one) == (long)all.size();
                g_the_bridge.measured.clear();
                return ok;
            };
            [one viewSafeAreaInsetsDidChange];
            const bool told = looked();
            [one viewIsAppearing:NO];
            printf("%s is told of its insets: %d, appears: %d\n", class_getName(cls), told, looked());
        }
        printf("its bar hidden and shown, twice, the second time with seven of the app's own: %s; the system's %s\n",
               way.c_str(), say(its).c_str());
    }
    return 0;
}
"""


@tier("mac")
def check_a_page_begins_where_its_bar_ends() -> None:
    """The page of a guest's navigation controller does not begin under the bar.

    The bar of iOS 26 and later stands ten points down its controller's view and is 54 high, and the page began
    54 points down: the first ten points of every page were behind the bar. On an iPhone 5 the bar ended at 64
    and the page began there (fw.bar.page.*, tools/devprobe/cases/fw_bar_page.m)."""
    print("\na page begins where its bar ends")
    record = [line.split("\t") for line in (ROOT / "tests/data/bar_page_iphone5_ios9.txt").read_text().splitlines()
              if not line.startswith("#")]
    solid = [re.search(r"bar (\d+)\+(\d+); (?:page|table) (\d+) to", said) for stand, said in record
             if stand.endswith(".solid") or (stand[0] < "7" and not stand.endswith((".seethrough", ".nobar")))]
    check("on the device a page begins where an opaque bar ends, 64 points down with the status bar and 44 without",
          sorted({(int(m[1]) + int(m[2]), int(m[3])) for m in solid}), [(44, 44), (64, 64)])
    src = read_source("core/src/bridge/objc_bridge.mm")
    of_the_bar = _part(src, "static char kIos32BarsInset;", "\n#endif\n\ndouble insetKeptForABar(")
    kept = _part(src, "double insetKeptForABar(const void* controller) {") + "\n}\n"
    install = "".join(_part(src, f"static void {one}(void) {{") + "\n}\n"
                      for one in ("installThePlaceOfABarsPage", "installTheWatchOnTheSafeArea"))
    check("where a bar stands is read off a controller nobody has done anything to",
          (install.count("learnWhereABarStands();"),
           "g_bars_top = MAX(0, plain.navigationBar.frame.origin.y);" in of_the_bar), (1, True))
    own = "".join(_part(src, f"static {one}(Class cls, SEL sel") + "\n}\n" for one in ("IMP uikitsOwn", "void putInPlace"))
    program = _BARS_PAGE_DRIVER.replace("@@OF_THE_BAR@@", of_the_bar + "\n" + kept).replace(
        "@@CUT@@", own + install.replace("learnWhereABarStands();", "g_bars_top = g_stands;"))
    why, answers = _catalyst_run(program, "bars_page")
    check("the driver runs", why, "")
    got = {k: v.strip() for k, v in answers}
    check("a navigation controller of the guest's has the ten points however it is made, and one of the system's none",
          [got.get(k) for k in ("UINavigationController", "Guests", "Systems")], ["10 10 10 10", "10 10 10 10", "0 0 0 0"])
    check("...nor one the guest does not hold, but for one out of its nib",
          got.get("one the guest does not hold"), "0 0 out of its nib: 10")
    check("they go and come with the bar, and what the app has set stays",
          got.get("its bar hidden and shown, twice, the second time with seven of the app's own"), "0 10 7 17 ; the system's 17")
    check("where a bar stands at the top nothing is given", got.get("where a bar stands at the top"), "0, noted 0")
    defaults = _part(src, "static void installEraUIKitDefaults(void) {")
    # A presented one can be told before its view is in the window, and is not told again: 24 of them, one after another,
    # and the bar of two in three stood at 72.
    check("a controller of each kind has the bridge look at its insets when UIKit has changed them, and as it appears",
          [got.get(f"{k} is told of its insets") for k in ("UIViewController", "Plain", "Guests", "UITabBarController")],
          ["1, appears: 1"] * 4)
    check("all of it is put in place with UIKit's other answers",
          [defaults.count(f"{one}();") for one in ("installThePlaceOfABarsPage", "installTheWatchOnTheSafeArea")], [1, 1])


_PICTURE_FILE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_picture_is_the_file_made_for_the_told_screen: pictureFileFor and pictureOutOf, cut from
// core/src/bridge/objc_bridge/{selectors_slots_settings,call_guest}.mm.
#import <UIKit/UIKit.h>
#include <set>
#include <string>
struct PictureFile {
    std::string file;
    float scale = 0;
};
static std::set<std::string> g_there;
@@CUT@@
static void ask(const char* what, bool by_name, float told, double sdk, const char* device) {
    std::string said;
    for (const char* name : {"123.png", "123", "123@2x.png", "123@3x.png", "13.png", "23.png", "3.png", "12.png",
                             "device.png", "pad.png", "phone3.png", "order.png", "order~iphone.png", "a@2x.d/123.png"}) {
        PictureFile found;
        const bool ours = pictureFileFor(name, by_name, told, sdk, device,
                                         [](const std::string& f) { return g_there.count(f) != 0; }, found);
        said += ours ? found.file.substr(0, found.file.rfind('.')) + "=" + std::to_string((int)found.scale) + " " : "- ";
    }
    printf("%s: %s\n", what, said.c_str());
}
int main() {
    @autoreleasepool {
        for (const char* f : {@@FILES@@}) g_there.insert(f);
        for (const char* f : {"a@2x.d/123.png", "a@2x.d/123@2x.png", "a@2x.d/123@3x.png"}) g_there.insert(f);
        ask("a phone's by its path", false, 2, 9.0, "~iphone");
        ask("a phone's by name", true, 2, 9.0, "~iphone");
        ask("one of before iOS 8 by name", true, 2, 4.3, "~iphone");
        ask("an iPad's of a screen of 1", false, 1, 4.3, "~ipad");
        ask("one of before iOS 4", true, 1, 3.2, "~ipad");
        ask("a screen of 3", true, 3, 9.0, "~iphone");
        PictureFile none;
        printf("no name: %d\n", pictureFileFor(nullptr, true, 1, 3.2, "~ipad", [](const std::string&) { return true; }, none));

        NSString* dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"ios32-pictures-%d", getpid()]];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        UIGraphicsImageRendererFormat* one = [[UIGraphicsImageRendererFormat alloc] init];
        one.scale = 1;
        for (NSNumber* scale in @[ @1, @2 ]) {
            const CGFloat s = scale.doubleValue;
            NSString* name = s == 1 ? @"Board.png" : @"Board@2x.png";
            [[[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(64 * s, 40 * s) format:one]
                PNGDataWithActions:^(UIGraphicsImageRendererContext* c) { [c fillRect:CGRectMake(0, 0, 9, 9)]; }]
                writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
        }
        const auto say = [](const char* what, UIImage* i) {
            printf("%s: %ldx%ld at %ld, %zu pixels across\n", what, lround(i.size.width), lround(i.size.height),
                   lround(i.scale), CGImageGetWidth(i.CGImage));
        };
        const std::string plain = [dir stringByAppendingPathComponent:@"Board.png"].UTF8String;
        const std::string twice = [dir stringByAppendingPathComponent:@"Board@2x.png"].UTF8String;
        say("the plain file beside a doubled one", pictureOutOf({plain, 1}, nil));
        say("the doubled one", pictureOutOf({twice, 2}, nil));
        say("the doubled one as its name", pictureOutOf({twice, 1}, nil));
        say("made with", pictureOutOf({plain, 1}, [UIImage alloc]));
        printf("a file that is gone: %d\n", pictureOutOf({plain + "x", 1}, nil) == nil);
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    }
    return 0;
}
"""


@tier("mac")
def check_a_picture_is_the_file_made_for_the_told_screen() -> None:
    """Asked for "Board.png", an app is given the file made for the screen it is told, not the host's.

    UIKit takes "Board@3x.png" on an iPhone of three pixels a point, and "Board@2x.png" for an iPad app told a
    screen of one: a game that makes a texture of it had one two or three times the size it asked for. The rows
    of the phone are an iPhone 5's on iOS 9 (fw.picture.files, tools/devprobe/cases/fw_picture_files.m); a dash is
    where UIKit's own choice is the same. And an iPad app of iPhone OS 3.2 that writes "@2x" itself means nothing
    by it: a board game's boards and titles were drawn in a quarter of their places."""
    print("\nwhich file of a picture an app is given")
    from tools.devprobe.build import PICTURES
    src = read_source("core/src/bridge/objc_bridge.mm")
    files = ", ".join('"%s"' % name.removeprefix("Pic-") for name in PICTURES)
    why, answers = _catalyst_run(_PICTURE_FILE_DRIVER.replace("@@FILES@@", files).replace(
        "@@CUT@@", _part(src, "bool pictureFileFor(const char* file") + "\n}\n"
        + _part(src, "static UIImage* pictureOutOf(const PictureFile& chosen") + "\n}\n"), "picture_file")
    check("the driver runs", why, "")
    got = {k: v.strip() for k, v in answers}
    # In the driver's order: 123.png 123 123@2x.png 123@3x.png 13.png 23.png 3.png 12.png device.png pad.png
    # phone3.png order.png order~iphone.png a@2x.d/123.png
    check("on a screen of 2 a path's is the doubled one, else the plain, where there is one of 3",
          got.get("a phone's by its path"),
          "123@2x=2 123@2x=2 - - 13=1 23@2x=2 - - - - phone3@2x=2 - - a@2x.d/123@2x=2")
    check("...by name too, but for an app of iOS 8 that has a plain one and one of 3, which UIKit gives the latter",
          (got.get("a phone's by name"), got.get("one of before iOS 8 by name")),
          ("123@2x=2 123@2x=2 - - - 23@2x=2 - - - - phone3@2x=2 - - a@2x.d/123@2x=2",
           "123@2x=2 123@2x=2 - - 13=1 23@2x=2 - - - - phone3@2x=2 - - a@2x.d/123@2x=2"))
    check("on a screen of 1 it is the plain one, the device's own first, and the doubled where that is all",
          got.get("an iPad's of a screen of 1"),
          "123=1 123=1 - - 13=1 23@2x=2 - 12=1 device~ipad=1 pad~ipad=1 phone3=1 order~ipad=1 order~ipad=1 a@2x.d/123=1")
    check("...and an app of before iOS 4 is given the doubled one it names in its pixels",
          got.get("one of before iOS 4"),
          "123=1 123=1 123@2x=1 - 13=1 23@2x=2 - 12=1 device~ipad=1 pad~ipad=1 phone3=1 order~ipad=1 order~ipad=1 "
          "a@2x.d/123=1")
    check("a screen of 3 and no name are UIKit's", (got.get("a screen of 3"), got.get("no name")),
          (" ".join("-" * 14), "0"))
    check("the file is read as itself, whatever lies beside it",
          (got.get("the plain file beside a doubled one"), got.get("the doubled one"),
           got.get("the doubled one as its name"), got.get("made with"), got.get("a file that is gone")),
          ("64x40 at 1, 64 pixels across", "64x40 at 2, 128 pixels across", "128x80 at 1, 128 pixels across",
           "64x40 at 1, 64 pixels across", "1"))
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_5.mm")
    check("asked by name, by a file's path, made with one, and by traits for a catalog's",
          ("guestPictureFile(file.c_str(), true, chosen) ? pictureOutOf(chosen, nil)" in body,
           'strcmp(sel_name, "imageWithContentsOfFile:") == 0' in body,
           'strcmp(sel_name, "initWithContentsOfFile:") == 0' in body,
           "guestPictureFile(path.UTF8String, false, chosen)" in body,
           "compatibleWithTraitCollection:toldScreenTraits()];" in body,
           "memory_.write<uint32_t>(cpu.sp(), handleFor(told));" in body), (True,) * 6)


_GIVEN_ROOT_DRIVER = r"""// Written by tests/checks/objc_standins.py, check_a_window_given_a_root_tells_nothing_twice:
// what a controller hears whose view was in the window before the window had a root, cut from
// core/src/bridge/objc_bridge/run_loop_chrome.mm.
#import <UIKit/UIKit.h>
#include <string>
#include <unordered_set>
#include <vector>
struct ObjCBridge {
    std::unordered_set<const void*> appearing_, appeared_, moved_;
    const void* went_ = nullptr;
    bool quiet = false;
    bool quietDisappearance() { return quiet; }
    void noteAppearanceCall(const void* controller, const std::string& selector);
    void controllersAreMoved(void* view);
    bool saidOfAMoveAlone(const void* controller, const std::string& selector);
    void noteItGoes(const void* controller);
};
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
@@CUT@@
static ObjCBridge* g_bridge;
static NSMutableString* g_heard;
// What UIKit says to the controller, as trampolineCall passes it on.
static void said(id controller, std::initializer_list<const char*> words) {
    ObjCBridge& b = *g_bridge;
    for (const char* word : words) {
        const std::string full =
            std::string(word) == "will" ? "viewWillAppear:" : std::string(word) == "did" ? "viewDidAppear:"
            : std::string(word) == "willGo" ? "viewWillDisappear:" : "viewDidDisappear:";
        const bool goes = full == "viewWillDisappear:" || full == "viewDidDisappear:";
        if (b.quiet && goes) continue;
        if (full == "viewWillDisappear:") b.noteItGoes(controller);
        else if (b.saidOfAMoveAlone(controller, full)) continue;
        b.noteAppearanceCall(controller, full);
        [g_heard appendFormat:@"%@%s", g_heard.length ? @" " : @"", word];
    }
}
int main() {
    @autoreleasepool {
        g_heard = [NSMutableString new];
        const auto each = [](const char* name, bool noted, bool appeared) {
            ObjCBridge bridge;
            g_bridge = &bridge;
            [g_heard setString:@""];
            UIView* window = [[UIView new] autorelease];
            UIView* plain = [[UIView new] autorelease];
            UIViewController* c = [[UIViewController new] autorelease];
            [window addSubview:plain];
            [plain addSubview:c.view];
            said(c, {"will"});
            if (appeared) said(c, {"did"});
            [g_heard appendString:@" |"];
            if (noted) bridge.controllersAreMoved(window);
            bridge.quiet = true;
            said(c, {"willGo", "will"});
            bridge.quiet = false;
            said(c, {"gone", "will", "did"});
            [g_heard appendString:@" |"];
            said(c, {"willGo", "gone"});
            [g_heard appendString:@" |"];
            said(c, {"will", "did"});
            printf("%s: %s\n", name, g_heard.UTF8String);
        };
        each("one that had appeared", true, true);
        each("one that was about to", true, false);
        each("one nobody noted", false, true);
    }
    return 0;
}
"""


@tier("mac")
def check_a_window_given_a_root_tells_nothing_twice() -> None:
    """A controller is told once that it appears, though its window is given a root around it.

    The measurements are fw.added.* (tools/devprobe/cases/fw_added_to_shown.m), and what UIKit says as the
    launcher makes the controller the root is as it was logged on iOS 27.3. And a controller the launcher made a
    root goes once the guest has let go of it (fw.letgo.*), which needs a window: what is held to here is the
    order its sweep does things in."""
    print("\na window given a root later")
    src = read_source("core/src/bridge/objc_bridge.mm")

    def cut(start: str) -> str:
        body = src[src.index(start):]
        return body[:body.index("\n}\n") + 3]

    parts = "\n".join(cut(s) for s in (
        "void ObjCBridge::noteAppearanceCall(", "void ObjCBridge::controllersAreMoved(",
        "bool ObjCBridge::saidOfAMoveAlone(", "void ObjCBridge::noteItGoes("))
    why, answers = _catalyst_run(_GIVEN_ROOT_DRIVER.replace("@@CUT@@", parts), "given_root")
    check("the driver runs", why, "")
    got = dict(answers)
    check("one that had appeared hears nothing of the move, and what comes after it once",
          got.get("one that had appeared"), "will did | | willGo gone | will did")
    check("one still appearing hears the half it has not heard", got.get("one that was about to"),
          "will | did | willGo gone | will did")
    check("without the note it is all said again", got.get("one nobody noted"),
          "will did | will gone will did | willGo gone | will did")
    tramp = read_source("core/src/bridge/objc_bridge/trampoline_call.mm")
    check("the trampoline asks before the guest's method is run",
          tramp.index("b->noteItGoes((const void*)self_obj);") <
          tramp.index("b->saidOfAMoveAlone((const void*)self_obj, t->selector)") <
          tramp.index("b->noteAppearanceCall(self_obj, t->selector);"), True)
    chrome = read_source("ios32/GuestChrome.swift")
    adopt = chrome[chrome.index("func adoptGuestRoots("):]
    check("the launcher notes them before it gives the window its root, and passes by one that is on its way out",
          adopt.index("guard !Ios32Runtime.guestHasLetGo(of: vc) else { continue }") <
          adopt.index("Ios32Runtime.controllersAreMoved(in: w)") <
          adopt.index("Ios32Runtime.quietGuestDisappearance(true)") <
          adopt.index("{ w.rootViewController = vc }"), True)
    sends = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    check("...and so does the guest's own -setRootViewController:",
          "const GuestMovesARoot moving(*this, receiver, sel_name," in sends, True)
    sweep = cut("void ObjCBridge::sweepRootsLetGo() {")
    check("a root nobody but UIKit holds is taken off quietly, its view put back, and released last",
          sweep.index("references((id)controller) <= uikits") < sweep.index("controllersAreMoved((void*)w);") <
          sweep.index("setQuietDisappearance(true);") < sweep.index("unroot)(w, @selector(setRootViewController:), nil);") <
          sweep.index("[w insertSubview:v atIndex:") < sweep.index("setQuietDisappearance(quiet);") <
          sweep.index("[c release];"), True)
    check("...one of a class that counts for itself is left, and one that stayed is not tried again",
          ("!roots_kept_.count(controller)" in sweep, "@selector(retain)) ==" in sweep,
           "roots_kept_.insert((const void*)still);" in sweep), (True, True, True))


@functools.lru_cache(maxsize=None)
def _era_uikit_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """The era's UIKit answers for a guest's objects, cut out and run on Mac Catalyst: (error, answers).

    See _run_era_uikit_driver. Built and run once for the checks that read them.
    """
    return _run_era_uikit_driver(_ERA_UIKIT_DRIVER, "era_uikit")


_LABEL_DRIVER = r"""// Written by tests/checks/objc_standins.py, check_a_labels_setter_redraws_it_and_lays_nothing_out:
// what a guest's label is sent from inside its own setters, the guard cut from
// core/src/bridge/objc_bridge/trampoline_helpers.mm and run against Mac
// Catalyst's UIKit. The overrides ask labelSetterSends first, as
// trampolineCall does, and the send is made as msgSend makes it.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

// An alias stands for what follows its class.
static const char* selectorAnAliasStandsFor(const char* sel) {
    return strncmp(sel, "ios32orig_", 10) == 0 ? strrchr(sel, '_') + 1 : nullptr;
}
//@@SECTION@@

static std::vector<std::string> g_heard;
static bool g_on = true;
@interface GuestLabel : UILabel
@end
@implementation GuestLabel
- (void)setNeedsLayout {
    if (g_on && labelSetterSends(self, _cmd)) return;
    g_heard.push_back("layout");
    [super setNeedsLayout];
}
- (void)setNeedsDisplay {
    if (g_on && labelSetterSends(self, _cmd)) return;
    g_heard.push_back("display");
    [super setNeedsDisplay];
}
@end
// One that fits its text by setting its font where it is told to lay out.
@interface FittingLabel : UILabel {
  @public
    int calls;
}
@end
@implementation FittingLabel
- (void)setNeedsLayout {
    if (g_on && labelSetterSends(self, _cmd)) return;
    if (++calls > 50) return;
    [super setNeedsLayout];
    GuestSetsALabel s(g_on ? self : nil, "setFont:");
    [super setFont:[UIFont systemFontOfSize:self.font.pointSize == 12 ? 13 : 12]];
    s.set();
}
@end

static void ask(GuestLabel* l, const char* what, void (^send)(void)) {
    g_heard.clear();
    const std::string sel(what, strcspn(what, " "));
    {
        GuestSetsALabel s(g_on ? l : nil, sel.c_str());
        send();
        s.set();
    }
    std::string all;
    for (const std::string& h : g_heard) all += (all.empty() ? "" : " ") + h;
    std::string key(what);
    key.erase(std::remove(key.begin(), key.end(), ':'), key.end());
    printf("%s%s: %s\n", g_on ? "" : "off ", key.c_str(), all.c_str());
}

int main() {
    @autoreleasepool {
        for (const bool on : {true, false}) {
            g_on = on;
            GuestLabel* l = [[GuestLabel alloc] initWithFrame:CGRectMake(10, 10, 120, 40)];
            [l layoutIfNeeded];
            ask(l, "setText:", ^{ l.text = @"Loading"; });
            ask(l, "setText: again", ^{ l.text = @"Loading"; });
            ask(l, "setFont:", ^{ l.font = [UIFont systemFontOfSize:20]; });
            ask(l, "setFont: again", ^{ l.font = [UIFont systemFontOfSize:20]; });
            ask(l, "setTextColor:", ^{ l.textColor = [UIColor redColor]; });
            ask(l, "setTextAlignment:", ^{ l.textAlignment = NSTextAlignmentCenter; });
            ask(l, "setTextAlignment: again", ^{ l.textAlignment = NSTextAlignmentCenter; });
            ask(l, "setLineBreakMode:", ^{ l.lineBreakMode = NSLineBreakByWordWrapping; });
            ask(l, "setNumberOfLines:", ^{ l.numberOfLines = 3; });
            ask(l, "setAdjustsFontSizeToFitWidth:", ^{ l.adjustsFontSizeToFitWidth = YES; });
            ask(l, "setMinimumFontSize:", ^{ ((void (*)(id, SEL, CGFloat))objc_msgSend)(l, @selector(setMinimumFontSize:), 8); });
            ask(l, "setShadowColor:", ^{ l.shadowColor = [UIColor blackColor]; });
            ask(l, "setShadowOffset:", ^{ l.shadowOffset = CGSizeMake(2, 2); });
            ask(l, "setHighlighted:", ^{ l.highlighted = YES; });
            ask(l, "setEnabled:", ^{ l.enabled = NO; });
            ask(l, "setBaselineAdjustment:", ^{ l.baselineAdjustment = UIBaselineAdjustmentAlignCenters; });
            ask(l, "setFrame: moved", ^{ l.frame = CGRectOffset(l.frame, 5, 5); });
            ask(l, "setFrame: sized", ^{ l.frame = CGRectMake(10, 10, 140, 50); });
            ask(l, "sizeToFit", ^{ [l sizeToFit]; });
            ask(l, "ios32orig_-UILabel_setText:", ^{ l.text = @"by its alias"; });
            // The guest's own, outside a setter, is the guest's.
            ask(l, "layout", ^{ [l setNeedsLayout]; });
            FittingLabel* f = [[FittingLabel alloc] initWithFrame:CGRectMake(0, 0, 100, 20)];
            f->calls = 0;
            [f setNeedsLayout];
            printf("%sfitting: %d\n", on ? "" : "off ", f->calls);
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_labels_setter_redraws_it_and_lays_nothing_out() -> None:
    """A label's setter sends the guest's label -setNeedsDisplay where the property changed, and never -setNeedsLayout.

    iOS 9's label drew itself, and on an iPhone 5 each setter that changed
    something sent -setNeedsDisplay once (tools/devprobe,
    fw.callsback.UILabel.*). Today's sends -setNeedsLayout instead: a guest's
    label that fits its font inside its own -setNeedsLayout was called back by
    each font it set until the call slices ran out.
    """
    print("\na label's setter redraws it and lays nothing out")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// The guest's sends that set a property of a label, running on this thread.")
    cut = src[i:src.index("#endif", i)]
    error, answers = _catalyst_run(_LABEL_DRIVER.replace("//@@SECTION@@", cut), "label_setters")
    check("the guard builds and runs with Mac Catalyst's UIKit", error, "")
    said = dict(answers)
    device = {"setText": "display", "setText again": "", "setFont": "display", "setFont again": "",
              "setTextColor": "display", "setTextAlignment": "display", "setTextAlignment again": "",
              "setLineBreakMode": "display", "setNumberOfLines": "display",
              "setAdjustsFontSizeToFitWidth": "", "setMinimumFontSize": "display", "setShadowColor": "display",
              "setShadowOffset": "display", "setHighlighted": "display", "setEnabled": "display",
              "setBaselineAdjustment": "display", "setFrame moved": "", "setFrame sized": "display",
              "sizeToFit": "display", "ios32orig_-UILabel_setText": "display"}
    check("each setter sends what an iPhone 5's sent", {k: said.get(k) for k in device}, device)
    check("...the guest's own -setNeedsLayout is the guest's", said.get("layout"), "layout")
    check("...and one that sets its font inside it is called once, where today's UIKit called it for ever",
          (said.get("fitting"), said.get("off fitting")), ("1", "51"))
    sends = read_source("core/src/bridge/objc_bridge.mm")
    check("both ways a send goes out make the guard, and the call into the guest asks it",
          (sends.count("GuestSetsALabel labelling("), sends.count("labelling.set();"),
           "labelSetterSends(self_obj, *static_cast<SEL*>(avalues[1])))" in sends), (2, 2, True))


_STAND_IN_SENDS_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <cstdio>
#include <cstring>
#include <initializer_list>

@interface Ios32MoviePlayer : NSObject
@end
@implementation Ios32MoviePlayer
- (id)initWithContentURL:(NSURL*)url { return [super init]; }
- (void)play {}
- (void)stop {}
- (UIView*)view { return nil; }
- (void)setFullscreen:(BOOL)full animated:(BOOL)animated {}
- (void)setCurrentPlaybackTime:(NSTimeInterval)time {}
- (NSInteger)playbackState { return 0; }
- (NSTimeInterval)currentPlaybackTime { return 0; }
- (BOOL)isPreparedToPlay { return NO; }
- (CGSize)naturalSize { return CGSizeZero; }
@end
@interface Ios32PopoverController : NSObject
@end
@implementation Ios32PopoverController
- (void)dismissPopoverAnimated:(BOOL)animated {}
- (BOOL)isPopoverVisible { return NO; }
@end
@interface Ios32SearchDisplay : NSObject
@end
@implementation Ios32SearchDisplay
- (void)setActive:(BOOL)active animated:(BOOL)animated {}
@end
// The guest's own, below one of them, and another object that has a -play.
@interface GuestFilm : Ios32MoviePlayer
@end
@implementation GuestFilm
@end
@interface Sound : NSObject
@end
@implementation Sound
- (void)play {}
@end

static const void* nativeClassOf(id obj) { return (const void*)object_getClass(obj); }
@@CUT@@

int main() {
    @autoreleasepool {
        const id film = [Ios32MoviePlayer new], guests = [GuestFilm new], popover = [Ios32PopoverController new],
                 search = [Ios32SearchDisplay new], sound = [Sound new];
        const auto ask = [](const char* what, id of, std::initializer_list<const char*> names) {
            printf("%s:", what);
            for (const char* name : names) printf(" %d", mainThreadOnlyStandInSend(of, name));
            printf("\n");
        };
        for (id one : {film, guests})
            ask(one == film ? "a film does" : "the guest's kind of film does", one,
                {"play", "stop", "view", "setFullscreen:animated:", "setCurrentPlaybackTime:"});
        ask("a film is asked", film, {"playbackState", "currentPlaybackTime", "isPreparedToPlay", "naturalSize"});
        ask("a film is made", film, {"init", "initWithContentURL:"});
        ask("every object's", film, {"retain", "release", "isKindOfClass:", "performSelector:", "noSuchName:"});
        ask("the others do", popover, {"dismissPopoverAnimated:", "isPopoverVisible"});
        ask("and the search", search, {"setActive:animated:"});
        ask("no stand-in", sound, {"play"});
        ask("a class", [Ios32MoviePlayer class], {"play", "alloc"});
        ask("nothing", nil, {"play"});
    }
    return 0;
}
"""


@tier("mac")
def check_a_stand_in_that_puts_views_up_is_sent_to_on_the_main_thread() -> None:
    """A film started from a game's own thread is started on the main one, whole.

    A send that UIKit refuses off the main thread is made again there, which is right for one of UIKit's
    methods: nothing has happened yet. The film player's -play had made its window by then, was refused as it
    filled it, and found it made the second time: an opening film was its subtitles over black. So what the
    stand-ins do that are no views is carried over before it begins. What reads a number is not, and neither is
    the making of one.
    """
    print("\nwhat a guest's thread asks of a film's player, a popover or a search display is done on the main thread")
    src = read_source("core/src/bridge/objc_bridge.mm")
    cut = _part(src, "static bool mainThreadOnlyStandInSend(id receiver, const char* name) {") + "\n}\n"
    error, said = _catalyst_run(_STAND_IN_SENDS_DRIVER.replace("@@CUT@@", cut), "stand_in_sends")
    check("the rule builds and runs", error, "")
    check("everything it does, the reading of a number and the making of one left where they are", said,
          (("a film does", "1 1 1 1 1"), ("the guest's kind of film does", "1 1 1 1 1"),
           ("a film is asked", "0 0 0 0"), ("a film is made", "0 0"), ("every object's", "0 0 0 0 0"),
           ("the others do", "1 0"), ("and the search", "1"), ("no stand-in", "0"), ("a class", "0 0"),
           ("nothing", "0")))
    check("on every send path",
          (src.count("mainThreadOnlyStandInSend(receiver, sel_getName(sel))"),
           src.count("mainThreadOnlyStandInSend(receiver, sel_name)")), (1, 2))


_FILM_LET_GO_DRIVER = r"""
#import <UIKit/UIKit.h>
#include <cstdio>
#include <cstdlib>
#include <string>

extern "C" id objc_storeWeakOrNil(id* location, id obj);
extern "C" id objc_loadWeakRetained(id* location);

static std::string g_said;

@interface Ios32MoviePlayer : NSObject
@end
@implementation Ios32MoviePlayer
- (void)ios32LetGoOfItsOwn { g_said += [NSThread isMainThread] ? " gone" : " gone-elsewhere"; }
@@CUT@@
@end

static void turn(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static void scene(const char* what, void (^act)(void)) {
    g_said.clear();
    @autoreleasepool { act(); }
    turn(1.5);
    printf("%s:%s\n", what, g_said.c_str());
}

int main() {
    const auto ask = ^(Ios32MoviePlayer* film) { Ios32FilmAfter(film, 1, ^(Ios32MoviePlayer*) { g_said += " asked"; }); };
    scene("let go before the time", ^{
        Ios32MoviePlayer* const film = [Ios32MoviePlayer new];
        ask(film);
        [film release];
        g_said += " then";
    });
    scene("held past it", ^{
        Ios32MoviePlayer* const film = [Ios32MoviePlayer new];
        ask(film);
        turn(1.3);
        g_said += " then";
        [film release];
    });
    scene("let go by another thread", ^{
        Ios32MoviePlayer* const film = [Ios32MoviePlayer new];
        dispatch_async(dispatch_get_global_queue(0, 0), ^{ @autoreleasepool { [film release]; } });
        // The block's own hold, which the thread lets go of as well.
    });
    return 0;
}
"""


@tier("mac")
def check_a_film_let_go_of_goes_at_once_and_on_the_main_thread() -> None:
    """A film's player goes with the app's last release, and takes its window down on the main thread.

    Two waits of five seconds held it, for the controls to go and for a film that never opens. A film the app
    let go of as it played stood over the app until they were over. And a game whose loop is a thread of its own
    lets go of its film there, where UIKit refuses to have a window taken apart.
    """
    print("\na film let go of goes at once, and on the main thread")
    src = read_source("core/src/bridge/objc_bridge/standins_movie.mm")
    cut = src[src.index("- (void)dealloc {\n    [self ios32LetGoOfItsOwn];"):]
    cut = cut[:cut.index("\n- (UIView*)view {")]
    error, said = _catalyst_run(_FILM_LET_GO_DRIVER.replace("@@CUT@@", cut), "film_let_go")
    check("the player's end builds and runs", error, "")
    check("let go of before the wait is over it goes at once and is not asked, held it is, and from another "
          "thread it goes on the main one", said,
          (("let go before the time", "gone then"), ("held past it", "asked then gone"),
           ("let go by another thread", "gone")))
    player = src[src.index("@implementation Ios32MoviePlayer\n"):]
    player = player[:player.index("\n@end\n")]
    check("nothing else of the player waits with a hold on it", player.count("dispatch_after("), 1)


_FILM_CONTROLLER_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <dlfcn.h>
#include <vector>
#define NSLog(...) ((void)0)
extern "C" id objc_storeWeakOrNil(id*, id);
extern "C" id objc_loadWeakRetained(id*);

// What the film's classes ask of the rest of the bridge, of a guest with no window here.
namespace ios32 {
struct ObjCBridge {
    static ObjCBridge* live() { return nullptr; }
    std::vector<void*> guestWindows() { return {}; }
    void putUpSystemWindow(void*) {}
    void takeDownSystemWindow(void*) {}
    bool isShutDown() { return false; }
    bool isDead() { return false; }
};
int guestLinkedSdkTold() { return 401; }
bool guestAudioMuted() { return true; }
const char* screenOverride() { return nullptr; }
bool filmTapShowsDone(long, long, bool) { return false; }
bool filmTakesTheScreen(int, bool, bool, bool) { return false; }
double filmTurnInItsWindow(int, int, double, int) { return 0; }
void layFilmsOutAgain();
}  // namespace ios32
static void Ios32SayFromTheMainLoop(void (^say)(void)) { say(); }
static void Ios32SayHowAPresenterCameBack(const char*, UIViewController*) {}

//@@FILM@@

namespace ios32 { namespace {
bool modalChangeUnderWay(UIViewController*) { return false; }
bool modalChangeWaiting(UIViewController*) { return false; }
} }

// A holder in a window that lies a quarter turned on the display.
@interface TurnedHolder : Ios32MovieHolderView
@end
@implementation TurnedHolder
- (UIWindow*)window {
    static UIView* const turned = [[UIView alloc] initWithFrame:CGRectZero];
    turned.transform = CGAffineTransformMake(0, 1, -1, 0, 0, 0);
    return (UIWindow*)turned;
}
// It lies straight in that window.
- (CGPoint)convertPoint:(CGPoint)p toView:(UIView*)view { return view ? [super convertPoint:p toView:view] : p; }
@end
// How far the film is turned in its view, laid out in such a window.
static int turnedBy(UIView* holder) {
    object_setClass(holder, [TurnedHolder class]);
    [holder layoutSubviews];
    object_setClass(holder, [Ios32MovieHolderView class]);
    const CGAffineTransform t = holder.subviews.firstObject.transform;
    return (int)lround(atan2(t.b, t.a) * 180 / M_PI);
}

static void say(const char* what, bool so) { printf("%s: %s\n", what, so ? "yes" : "no"); }

int main() {
    @autoreleasepool {
        Ios32MoviePlayerViewController* c = [[Ios32MoviePlayerViewController alloc] initWithContentURL:nil];
        UIView* const players = [[c moviePlayer] view];
        say("the player asked first, the controller has its view", players && c.view == players);
        Ios32MoviePlayerViewController* d = [[Ios32MoviePlayerViewController alloc] initWithContentURL:nil];
        UIView* const controllers = d.view;
        say("the controller asked first, the player has its view", controllers && [[d moviePlayer] view] == controllers);

        UIView* game = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        [game addSubview:c.view];
        [[[c moviePlayer] view] removeFromSuperview];
        say("the player's view taken out, nothing of the film is left", game.subviews.count == 0);

        // A view of the app's under the film, and the film's view another size.
        UIView* own = [[UIView alloc] initWithFrame:CGRectMake(1, 2, 3, 4)];
        [controllers insertSubview:own atIndex:0];
        controllers.frame = CGRectMake(0, 0, 200, 100);
        [controllers layoutIfNeeded];
        UIView* film = controllers.subviews.lastObject;
        say("a view of the app's put beneath the film is left as it was, and the film fills the view",
            controllers.subviews.count == 2 && CGRectEqualToRect(own.frame, CGRectMake(1, 2, 3, 4)) &&
                CGRectEqualToRect(film.frame, CGRectMake(0, 0, 200, 100)));

        // The player kept, the controller let go of, and the view moved after that.
        Ios32MoviePlayer* kept = [[d moviePlayer] retain];
        [d release];
        [game addSubview:controllers];
        say("the controller gone, the player still has the view", [kept view] == controllers);
        [[kept view] removeFromSuperview];
        say("...and takes it out", game.subviews.count == 0);

        // The view had from the player alone is one no controller has, for UIKit to turn.
        Ios32MoviePlayerViewController* e = [[Ios32MoviePlayerViewController alloc] initWithContentURL:nil];
        UIView* const placed = [[e moviePlayer] view];
        const int before = turnedBy(placed);
        [e view];
        say("in a turned window the film lies as the player's view does until the controller has that, then upright",
            before == 0 && turnedBy(placed) == -90);

        Ios32MoviePlayer* alone = [[Ios32MoviePlayer alloc] initWithContentURL:nil];
        say("a player by itself has the film's own view", [[alone view] isKindOfClass:[Ios32MovieSurface class]]);
        fflush(stdout);
        _exit(0);
    }
}
"""


@tier("mac")
def check_a_film_controllers_view_is_its_players() -> None:
    """A film controller and its player have one view between them, whichever is asked for it.

    On an iPhone 5 the two answers are one object (tools/devprobe, fw_movie_controller). A game puts the
    controller's view into its window and, as its film ends, takes the player's out: here that was a view inside
    the controller's, which stayed, black, over the game for good. Run, not read: the film's classes whole.
    """
    print("\na film controller's view is its player's")
    src = read_source("core/src/bridge/objc_bridge/standins_movie.mm")
    error, said = _catalyst_run(_FILM_CONTROLLER_DRIVER.replace("//@@FILM@@", src), "film_controller",
                                also=("AVFoundation", "CoreMedia"))
    check("the film's classes build and run with Mac Catalyst's UIKit", (error, len(said)), ("", 8))
    for what, so in said:
        check(what, so, "yes")


_FULLSCREEN_FILM_MAIN = r"""
// The driver has no window of its own; a plain view stands for one, and the film's view
// finds that above it.
static PlainWindow* windowAbove(UIView* v) {
    while (v && ![v isKindOfClass:[PlainWindow class]]) v = v.superview;
    return (PlainWindow*)v;
}
// Asked by the cut: what UIKit asks of a view being added is of a window of its own.
static id windowOf(UIView* v, SEL) {
    Dl_info asks, own;
    dladdr(__builtin_return_address(0), &asks);
    dladdr((void*)&windowOf, &own);
    return asks.dli_fbase == own.dli_fbase ? windowAbove(v.superview) : nil;
}
static void turnTheLoop() { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false); }
static void say(const char* what, bool so) { printf("%s: %s\n", what, so ? "yes" : "no"); }

int main() {
    @autoreleasepool {
        class_addMethod([Ios32MovieSurface class], @selector(window), (IMP)windowOf, "@@:");
        PlainWindow* const game = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        g_windows.push_back((void*)game);
        // Of no film: one that cannot be opened ends by itself, at a time of its own.
        Ios32MoviePlayer* const film = [[Ios32MoviePlayer alloc] initWithContentURL:nil];
        UIView* const view = [film view];
        [film setFullscreen:YES animated:NO];
        [game addSubview:view];
        [film ios32SurfaceReachedWindow];
        [film ios32GoFullscreenIfDue];  // as -play does
        turnTheLoop();
        say("asked for with its view in no window, then put into one and played, the film stays there",
            g_put_up == 0 && view.superview == game && ![film isFullscreen]);
        [film setFullscreen:YES];
        PlainWindow* const noted = windowAbove(view);
        say("asked for in a window it goes up, in one that is up",
            g_put_up == 1 && noted != game && [film isFullscreen] && !Ios32IsAFilmsWindowThatWent(noted));
        [noted retain];
        [film setFullscreen:NO animated:NO];
        say("it leaves, and is where it was; that window is one that has come down",
            g_taken_down == 1 && view.superview == game && Ios32IsAFilmsWindowThatWent(noted) &&
                !Ios32IsAFilmsWindowThatWent(game));
        [film setFullscreen:YES animated:NO];
        PlainWindow* const second = [windowAbove(view) retain];
        [view removeFromSuperview];
        [film ios32SurfaceLeftItsWindow];
        turnTheLoop();
        say("its view taken out by the app, its window has come down as well",
            g_put_up == 2 && g_taken_down == 2 && second != noted && Ios32IsAFilmsWindowThatWent(second));
        fflush(stdout);
        _exit(0);
    }
}
"""


@tier("mac")
def check_a_film_goes_fullscreen_from_a_window_alone() -> None:
    """Asked to be fullscreen with its view in no window a film stays where the app puts it later.

    MediaPlayer did nothing for such a one, neither then nor afterwards (tools/devprobe's
    fw_film_asked_early). A game asks as it makes the player, plays the film in a window of its own
    and notes the key window just then, to show it again once the film is over. The film had gone up
    late, in a window of this side's, which was the key one: noted, it came back over the game, black.
    And one that is noted while a film is up rightly shows nothing once it is down: a device's was
    empty and clear, and went with the player (fw_film_windows). Run: the film's classes whole.
    """
    print("\na film goes fullscreen from a window alone")
    src = read_source("core/src/bridge/objc_bridge/standins_movie.mm")
    era = read_source("core/src/bridge/objc_bridge/call_guest.mm")
    rule = _part(era, "bool filmTakesTheScreen(int sdk, bool asked, bool held, bool own_window) {") + "\n}"
    driver = _FILM_CONTROLLER_DRIVER[:_FILM_CONTROLLER_DRIVER.index("namespace ios32 { namespace {\nbool modalChange")]
    for old, new in (("namespace ios32 {\nstruct ObjCBridge {",
                      "@interface PlainWindow : UIView\n@property (nonatomic) CGFloat windowLevel;\n@end\n"
                      "@implementation PlainWindow\n@end\n#define UIWindow PlainWindow\n"
                      "static std::vector<void*> g_windows;\nstatic int g_put_up = 0, g_taken_down = 0;\n"
                      "namespace ios32 {\nstruct ObjCBridge {"),
                     ("{ return nullptr; }\n    std::vector<void*> guestWindows() { return {}; }",
                      "{ static ObjCBridge it; return &it; }\n"
                      "    std::vector<void*> guestWindows() { return g_windows; }"),
                     ("void putUpSystemWindow(void*) {}", "void putUpSystemWindow(void*) { ++g_put_up; }"),
                     ("void takeDownSystemWindow(void*) {}", "void takeDownSystemWindow(void*) { ++g_taken_down; }"),
                     ("bool filmTakesTheScreen(int, bool, bool, bool) { return false; }", rule)):
        assert driver.count(old) == 1, old
        driver = driver.replace(old, new)
    tail = ("namespace ios32 { namespace {\nbool modalChangeUnderWay(UIViewController*) { return false; }\n"
            "bool modalChangeWaiting(UIViewController*) { return false; }\n} }\n")
    # UIKit declares what -window answers: a cast where the cut hands it on.
    for old, new in (("ios32ViewMovedToWindow:self.window]", "ios32ViewMovedToWindow:(UIWindow*)self.window]"),
                     ("UIWindow* window = holder.window;", "UIWindow* window = (UIWindow*)holder.window;"),
                     ("ios32ViewMovedToWindow:self.viewIfLoaded.window]",
                      "ios32ViewMovedToWindow:(UIWindow*)self.viewIfLoaded.window]")):
        assert src.count(old) >= 1, old
        src = src.replace(old, new)
    error, said = _catalyst_run(driver.replace("//@@FILM@@", src) + tail + _FULLSCREEN_FILM_MAIN, "film_window",
                                also=("AVFoundation", "CoreMedia"))
    check("the film's classes build and run with Mac Catalyst's UIKit", (error, len(said)), ("", 4))
    for what, so in said:
        check(what, so, "yes")
    sends = read_source("core/src/bridge/objc_bridge/msgsend_body_3.mm")
    down = sends[sends.index("if (embedded_ && g_ios32_film_window_went.load(std::memory_order_relaxed) &&"):]
    down = down[:down.index("return result;")]
    check("the app shows one that has come down, in any of the ways, and it is not put up again",
          ([name in down for name in ('"makeKeyAndVisible"', '"makeKeyWindow"', '"setHidden:"', "performs_show()")],
           "Ios32IsAFilmsWindowThatWent((UIWindow*)receiver)) {" in down, "result.handled = true;" in down,
           sends.index("g_ios32_film_window_went.load(") < sends.index("adoptWindow((void*)receiver);")),
          ([True] * 4, True, True, True))


_CELL_GROUND_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <cstdio>
#include <cstring>
#include <initializer_list>

namespace ios32 {
//@@CUT@@
}  // namespace ios32

// A cell of the guest's that would hear a setter it was not sent on a device.
static int g_heard = 0;
@interface GuestCell : UITableViewCell
@end
@implementation GuestCell
- (void)setBackgroundColor:(UIColor*)colour {
    ++g_heard;
    [super setBackgroundColor:colour];
}
@end

static const char* named(UIColor* c) {
    if (!c) return "none";
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [c getRed:&r green:&g blue:&b alpha:&a];
    if (a < 0.5) return "clear";
    return r > 0.5 ? (g > 0.5 ? "white" : "red") : g > 0.5 ? "green" : b > 0.5 ? "blue" : "black";
}

static void set(id to, const char* selector, id value, double sdk) {
    if (ios32::aGroundIsSet((void*)to, selector, (void*)value, sdk)) return;
    ((void (*)(id, SEL, id))[to methodForSelector:sel_registerName(selector)])(to, sel_registerName(selector), value);
}

static UITableViewCell* cellOf(UITableView* table, UIColor* own, bool view, double sdk) {
    UITableViewCell* cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                                    reuseIdentifier:nil] autorelease];
    if (own) set(cell, "setBackgroundColor:", own, sdk);
    if (view) set(cell, "setBackgroundView:", [[UIView new] autorelease], sdk);
    ios32::aTableIsGivenACell((void*)cell, (void*)table, sdk);
    [table addSubview:cell];
    return cell;
}

int main() {
    @autoreleasepool {
        for (const double sdk : {0.0, 4.3, 6.1, 7.0, 9.0}) {
            for (const UITableViewStyle style : {UITableViewStylePlain, UITableViewStyleGrouped}) {
                UITableView* table = [[[UITableView alloc] initWithFrame:CGRectMake(0, 0, 200, 400)
                                                                   style:style] autorelease];
                set(table, "setBackgroundColor:", UIColor.greenColor, sdk);
                UITableViewCell* left = cellOf(table, nil, false, sdk);
                UITableViewCell* red = cellOf(table, UIColor.redColor, false, sdk);
                UITableViewCell* behind = cellOf(table, UIColor.redColor, true, sdk);
                printf("%s %.1f: %s %s %s", style == UITableViewStylePlain ? "plain" : "grouped", sdk,
                       named(left.backgroundColor), named(red.backgroundColor), named(behind.backgroundColor));
                set(table, "setBackgroundColor:", UIColor.blueColor, sdk);
                printf(", then %s %s", named(left.backgroundColor), named(red.backgroundColor));
                set(left, "setBackgroundColor:", nil, sdk);
                set(red, "setBackgroundView:", [[UIView new] autorelease], sdk);
                printf(", set %s %s", named(left.backgroundColor), named(red.backgroundColor));
                set(behind, "setBackgroundView:", nil, sdk);
                printf(", without its view %s\n", named(behind.backgroundColor));
            }
        }
        UITableView* table = [[[UITableView alloc] initWithFrame:CGRectMake(0, 0, 200, 400)
                                                           style:UITableViewStylePlain] autorelease];
        GuestCell* own = [[[GuestCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil] autorelease];
        g_heard = 0;
        ios32::aTableIsGivenACell((void*)own, (void*)table, 4.3);
        printf("a guest's own setter: %d\n", g_heard);
    }
    return 0;
}
"""


@tier("mac")
def check_a_cell_has_the_ground_its_sdk_had() -> None:
    """What is behind a table's cell is what an iPhone 5 shows for a program of that SDK.

    Today's UIKit gives a cell nobody coloured a white ground. Before iOS 7 a
    plain table's cell had the table's colour, so an app that put a picture
    behind a clear table and drew in white had white writing on white rows.
    tools/devprobe/cases/fw_cell_background.m measured each SDK.
    """
    print("\na cell has the ground its SDK had")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// What an iPhone 5 on iOS 9 shows behind a cell, by the SDK")
    cut = src[i:src.index("#endif", i)]
    error, answers = _catalyst_run(_CELL_GROUND_DRIVER.replace("//@@CUT@@", cut), "cell_ground")
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    said = dict(answers)
    check("before iOS 7 a plain table's cells have the table's colour, and its next one",
          [said.get(f"plain {sdk}") for sdk in ("0.0", "4.3", "6.1")],
          ["green green green, then blue blue, set clear blue, without its view blue"] * 3)
    check("...and a grouped table's shows none of its own through a view, until the view is gone",
          [said.get(f"grouped {sdk}") for sdk in ("0.0", "4.3", "6.1")],
          ["none red clear, then none red, set clear clear, without its view red"] * 3)
    check("from iOS 7 on a cell's colour is its own; nil is no colour",
          [said.get(f"{style} {sdk}") for style in ("plain", "grouped") for sdk in ("7.0", "9.0")],
          ["none red red, then none red, set clear red, without its view red"] * 4)
    check("a guest's own setter is not called for it", said.get("a guest's own setter"), "0")
    arm = src[src.index('(strcmp(sel_name, "setBackgroundColor:") == 0 ||'):]
    check("a data source's answer is grounded, and the two setters asked where they reach UIKit's own",
          ("if (kind == 1) aTableIsGivenACell(cell, *static_cast<void**>(avalues[2]), guestLinkedSdkTold());" in src,
           arm.index("class_getMethodImplementation(from, sel)") < arm.index("set = aGroundIsSet(")),
          (True, True))


_SCROLL_EDGE_DRIVER = r"""
#import <UIKit/UIKit.h>
#include <cstdio>

//@@CUT@@

static int hidden(UIScrollView* v) {
    if (@available(iOS 26.0, *))
        return v.topEdgeEffect.hidden + v.leftEdgeEffect.hidden + v.bottomEdgeEffect.hidden + v.rightEdgeEffect.hidden;
    return -1;
}

int main() {
    @autoreleasepool {
        UIView* root = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)] autorelease];
        UIScrollView* pages = [[[UIScrollView alloc] initWithFrame:root.bounds] autorelease];
        UIView* page = [[[UIView alloc] initWithFrame:root.bounds] autorelease];
        UITableView* table = [[[UITableView alloc] initWithFrame:root.bounds] autorelease];
        UITextView* text = [[[UITextView alloc] initWithFrame:root.bounds] autorelease];
        [root addSubview:pages];
        [pages addSubview:page];
        [page addSubview:table];
        [page addSubview:text];
        printf("before: %d %d %d\n", hidden(pages), hidden(table), hidden(text));
        leaveEdgesInAlone(root);
        printf("after: %d %d %d\n", hidden(pages), hidden(table), hidden(text));
    }
    return 0;
}
"""


@tier("mac")
def check_a_scroll_views_edges_are_drawn_as_the_rest() -> None:
    """What is near the edge of a guest's scroll view is not blurred.

    From iOS 26 UIKit blurs and fades what a scroll view shows under a bar or
    in the safe area. An app that has its own row of tabs at the top of a
    scroll view had them come out as smears.
    """
    print("\na scroll view's edges are drawn as the rest of it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static void leaveEdgesAlone(UIScrollView* view) {")
    end = src.index("\n}\n", src.index("static void leaveEdgesInAlone(UIView* root) {", i)) + 3
    error, answers = _catalyst_run(_SCROLL_EDGE_DRIVER.replace("//@@CUT@@", src[i:end]), "scroll_edges")
    check("the two functions build and run with Mac Catalyst's UIKit", error, "")
    said = dict(answers)
    if said.get("before") == "-1 -1 -1":
        print("  the effect itself is not asked: this Mac's UIKit is older than it")
    else:
        check("every scroll view under a view has all four effects hidden",
              (said.get("before"), said.get("after")), ("0 0 0", "4 4 4"))
    hook = src[src.index("static dispatch_once_t scroll_edge_once;"):]
    hook = hook[:hook.index("\n    });\n")]
    check("one that comes into a window of the guest's is asked, and no window of the launcher's",
          (hook.index("std::find(windows.begin(), windows.end(), (void*)self.window)") <
           hook.index("leaveEdgesAlone(self);"), "b->guestWindows()" in hook), (True, True))
    adopt = src[src.index("static void adoptWindowOnScreen(UIWindow* w) {"):]
    check("...and those already in a window as it is adopted",
          "leaveEdgesInAlone(w);" in adopt[:adopt.index("\n}\n")], True)


_TAB_PICTURE_MAIN = r"""
// The main of tests/checks/objc_standins.py's _tab_picture_answers, after the
// era's UIKit driver's session and helpers: where today's UIKit draws a tab
// bar item's picture and title, for bars of the guest's and of the
// launcher's, with a phone's traits (Mac Catalyst's own are a tablet's
// regular width, whose items are laid out inline). What is measured here is
// read from the views UIKit laid out, apart from the bridge's own code.
#include <initializer_list>

static UIImage* picture(CGFloat w, CGFloat h, CGFloat scale, UIImageRenderingMode mode) {
    UIGraphicsImageRendererFormat* f = [UIGraphicsImageRendererFormat preferredFormat];
    f.scale = scale;
    f.opaque = NO;
    UIGraphicsImageRenderer* r = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:f] autorelease];
    UIImage* drawn = [r imageWithActions:^(UIGraphicsImageRendererContext*) {
        [[UIColor redColor] setFill];
        UIRectFill(CGRectMake(0, 0, w, h));
    }];
    return [drawn imageWithRenderingMode:mode];
}
static UITabBarItem* item(const char* title, UIImage* image) {
    return [[UITabBarItem alloc] initWithTitle:title ? @(title) : nil image:image tag:0];
}

// One copy of the buttons the bar shows its items with, along the bar: each
// item's picture as UIKit drew it, its title, and the part of the bar seen
// around them (its bounds less every view between that clips).
struct Drawn {
    CGRect picture = CGRectNull, title = CGRectNull, seen = CGRectNull;
};
static void controlsIn(UIView* v, NSMutableArray* out) {
    for (UIView* s in v.subviews) {
        if (![s isKindOfClass:[UIControl class]]) {
            controlsIn(s, out);
            continue;
        }
        for (UIView* inner in s.subviews) {
            if (!inner.hidden && [inner isKindOfClass:[UIImageView class]] && ((UIImageView*)inner).image) {
                [out addObject:s];
                break;
            }
        }
    }
}
// Where `iv` shows its picture's pixels, in `bar`'s space: the picture may be
// drawn on a clear canvas larger than it.
static CGRect visibleIn(UIImageView* iv, UIView* bar) {
    const CGRect frame = [iv convertRect:iv.bounds toView:bar];
    CGImageRef cg = iv.image.CGImage;
    if (!cg) return frame;
    const size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    std::vector<uint8_t> px(w * h * 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    long top = -1, bottom = -1, left = (long)w, right = -1;
    for (size_t y = 0; y < h; ++y)
        for (size_t x = 0; x < w; ++x)
            if (px[(y * w + x) * 4 + 3]) {
                if (top < 0) top = (long)y;
                bottom = (long)y;
                left = std::min(left, (long)x);
                right = std::max(right, (long)x);
            }
    if (top < 0) return CGRectNull;
    const CGFloat sx = frame.size.width / w, sy = frame.size.height / h;
    return CGRectMake(frame.origin.x + left * sx, frame.origin.y + top * sy, (right - left + 1) * sx,
                      (bottom - top + 1) * sy);
}
static std::vector<Drawn> drawnIn(UITabBar* bar) {
    for (int pass = 0; pass < 4; ++pass) {
        [bar.superview layoutIfNeeded];
        [bar setNeedsLayout];
        [bar layoutIfNeeded];
    }
    NSMutableArray* controls = [NSMutableArray array];
    controlsIn(bar, controls);
    NSMutableArray* copy = [NSMutableArray array];
    for (UIView* c in controls)
        if (c.superview == ((UIView*)controls.firstObject).superview) [copy addObject:c];
    [copy sortUsingComparator:^NSComparisonResult(UIView* a, UIView* b) {
        const CGFloat x = [a convertRect:a.bounds toView:bar].origin.x, y = [b convertRect:b.bounds toView:bar].origin.x;
        return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
    }];
    std::vector<Drawn> out;
    for (UIView* c in copy) {
        [c layoutIfNeeded];
        Drawn d;
        for (UIView* s in c.subviews) {
            if (s.hidden) continue;
            if (CGRectIsNull(d.picture) && [s isKindOfClass:[UIImageView class]] && ((UIImageView*)s).image) {
                d.picture = visibleIn((UIImageView*)s, bar);
                d.seen = bar.bounds;
                for (UIView* a = s.superview; a && a != bar; a = a.superview)
                    if (a.clipsToBounds) d.seen = CGRectIntersection(d.seen, [a convertRect:a.bounds toView:bar]);
            } else if (CGRectIsNull(d.title) && [s isKindOfClass:[UILabel class]] && ((UILabel*)s).text.length) {
                d.title = [s convertRect:s.bounds toView:bar];
            }
        }
        out.push_back(d);
    }
    return out;
}
static std::string said(const Drawn& d) {
    const bool inside = !CGRectIsNull(d.picture) && CGRectContainsRect(CGRectInset(d.seen, -0.01, -0.01), d.picture);
    const CGRect both = CGRectIsNull(d.title) ? CGRectNull : CGRectIntersection(d.picture, d.title);
    const bool clear = CGRectIsNull(both) || both.size.width * both.size.height < 0.01;
    const std::string gap = CGRectIsNull(d.title) || CGRectIsNull(d.picture)
                                ? std::string("-")
                                : num(CGRectGetMinY(d.title) - CGRectGetMaxY(d.picture));
    return "picture " + (CGRectIsNull(d.picture) ? std::string("none") : rc(d.picture)) + ", title " +
           (CGRectIsNull(d.title) ? std::string("none") : rc(d.title)) + ", seen " + rc(d.seen) + ", inside " +
           (inside ? "yes" : "no") + ", clear of its title " + (clear ? "yes" : "no") + ", gap " + gap;
}
// The view under the bar that holds its buttons: the floating bar's capsule.
static std::string capsuleOf(UITabBar* bar) {
    NSMutableArray* controls = [NSMutableArray array];
    controlsIn(bar, controls);
    UIView* top = controls.firstObject;
    while (top && top.superview != bar) top = top.superview;
    return top ? rc(top.frame) : std::string("none");
}
static std::string image(UIImage* i) {
    if (!i) return "nil";
    return sz(i.size) + "@" + num(i.scale) + " mode " + num(i.renderingMode);
}
static UITabBar* barOf(CGFloat height, NSArray* items, UIView** holder_out) {
    UIView* holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
    UITabBar* bar = [[UITabBar alloc] initWithFrame:CGRectMake(0, 568 - height, 320, height)];
    [holder addSubview:bar];
    bar.items = items;
    bar.selectedItem = items.firstObject;
    if (holder_out) *holder_out = holder;
    return bar;
}
static NSArray* five(void) {
    return @[ item("Home", picture(35, 35, 2, UIImageRenderingModeAlwaysTemplate)),
              item("Search", picture(30, 30, 3, UIImageRenderingModeAlwaysOriginal)),
              item("List", picture(25, 25, 2, UIImageRenderingModeAutomatic)),
              item(nullptr, picture(35, 35, 2, UIImageRenderingModeAutomatic)),
              item("Wide", picture(60, 30, 2, UIImageRenderingModeAutomatic)) ];
}

int main() {
    @autoreleasepool {
        g_bridge = new ObjCBridge;
        // A phone's traits, as a guest's window is given them.
        {
            Method m = class_getInstanceMethod([UIView class], @selector(traitCollection));
            IMP const was = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^UITraitCollection*(UIView* self) {
                UITraitCollection* t = ((UITraitCollection * (*)(id, SEL))was)(self, @selector(traitCollection));
                if (t.horizontalSizeClass == UIUserInterfaceSizeClassCompact &&
                    t.userInterfaceIdiom == UIUserInterfaceIdiomPhone)
                    return t;
                return [t traitCollectionByModifyingTraits:^(id<UIMutableTraits> traits) {
                    traits.horizontalSizeClass = UIUserInterfaceSizeClassCompact;
                    traits.verticalSizeClass = UIUserInterfaceSizeClassRegular;
                    traits.userInterfaceIdiom = UIUserInterfaceIdiomPhone;
                }];
            }));
        }
        installEraUIKitDefaults();
        installGuestNibMarks();
        // Every layout of a tab bar, counted, so that a settled bar can be
        // seen to ask for none more.
        static int layouts = 0;
        {
            SEL const lay_out = @selector(layoutSubviews);
            Method m = class_getInstanceMethod([UITabBar class], lay_out);
            IMP const was = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^(UITabBar* self) {
                ++layouts;
                ((void (*)(id, SEL))was)(self, lay_out);
            }));
        }

        const char* names[] = {"35x35 titled", "30x30 titled", "25x25 titled", "35x35 with no title", "60x30 titled"};
        for (CGFloat height : {83.0, 54.0, 49.0}) {
            const std::string h = num(height);
            // The launcher's: UIKit's own.
            {
                NSArray* items = five();
                UITabBar* bar = barOf(height, items, nullptr);
                const std::vector<Drawn> d = drawnIn(bar);
                for (size_t i = 0; i < d.size() && i < 5; ++i)
                    printf("the launcher's tab bar 320x%s, %s: %s; image %s\n", h.c_str(), names[i], said(d[i]).c_str(),
                           image(bar.items[i].image).c_str());
                printf("the launcher's tab bar 320x%s's capsule: %s\n", h.c_str(), capsuleOf(bar).c_str());
            }
            // The guest's, held.
            {
                NSArray* items = five();
                UITabBar* bar = barOf(height, items, nullptr);
                g_bridge->handed.insert(bar);
                const std::vector<Drawn> d = drawnIn(bar);
                for (size_t i = 0; i < d.size() && i < 5; ++i)
                    printf("a guest's tab bar 320x%s, %s: %s; image %s\n", h.c_str(), names[i], said(d[i]).c_str(),
                           image(bar.items[i].image).c_str());
                printf("a guest's tab bar 320x%s's capsule: %s\n", h.c_str(), capsuleOf(bar).c_str());
                layouts = 0;
                for (int i = 0; i < 3; ++i) {
                    [bar.superview layoutIfNeeded];
                    [bar layoutIfNeeded];
                }
                printf("a guest's tab bar 320x%s laid out again once settled: %d times\n", h.c_str(), layouts);
            }
        }
        // An item with a picture of its own for the chosen state, one whose
        // chosen state follows its picture, and one with imageInsets.
        {
            UITabBarItem* two = [[UITabBarItem alloc] initWithTitle:@"Two" image:picture(35, 35, 2, UIImageRenderingModeAlwaysOriginal)
                                                      selectedImage:picture(40, 40, 2, UIImageRenderingModeAlwaysOriginal)];
            UITabBarItem* follows = item("Follows", picture(35, 35, 2, UIImageRenderingModeAutomatic));
            UITabBarItem* inset = item("Inset", picture(35, 35, 2, UIImageRenderingModeAutomatic));
            inset.imageInsets = UIEdgeInsetsMake(6, 0, -6, 0);
            UITabBar* bar = barOf(83, @[ two, follows, inset ], nullptr);
            g_bridge->handed.insert(bar);
            const std::vector<Drawn> d = drawnIn(bar);
            if (d.size() == 3) {
                printf("a guest's item with a picture for each state, chosen: %s; image %s, selected %s\n",
                       said(d[0]).c_str(), image(two.image).c_str(), image(two.selectedImage).c_str());
                printf("a guest's item whose chosen state follows its picture: %s; image %s, still follows: %s\n",
                       said(d[1]).c_str(), image(follows.image).c_str(),
                       follows.selectedImage == follows.image ? "yes" : "no");
                printf("a guest's item with imageInsets 6,0,-6,0: %s; image %s\n", said(d[2]).c_str(),
                       image(inset.image).c_str());
            }
            bar.selectedItem = follows;
            const std::vector<Drawn> after = drawnIn(bar);
            if (after.size() == 3)
                printf("...the item with a picture for each state, not chosen: %s; image %s, selected %s\n",
                       said(after[0]).c_str(), image(two.image).c_str(), image(two.selectedImage).c_str());
        }
        // Each way a bar is the guest's.
        {
            UITabBar* made = nil;
            {
                Asking a;
                made = [[UITabBar alloc] initWithFrame:CGRectMake(0, 485, 320, 83)];
            }
            UIView* holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [holder addSubview:made];
            made.items = five();
            made.selectedItem = made.items.firstObject;
            printf("a tab bar made in a call of the guest's, 35x35 titled: %s\n", said(drawnIn(made)[0]).c_str());
            UITabBar* own = [[madeClass("GuestTabBar", [UITabBar class], true) alloc]
                initWithFrame:CGRectMake(0, 485, 320, 83)];
            UIView* own_holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [own_holder addSubview:own];
            own.items = five();
            own.selectedItem = own.items.firstObject;
            printf("a tab bar of a class of the guest's, 35x35 titled: %s\n", said(drawnIn(own)[0]).c_str());
            UITabBarController* tabs = [UITabBarController new];
            g_bridge->handed.insert(tabs);
            NSMutableArray* children = [NSMutableArray array];
            for (UITabBarItem* i in five()) {
                UIViewController* vc = [UIViewController new];
                vc.tabBarItem = i;
                [children addObject:vc];
            }
            tabs.viewControllers = children;
            tabs.view.frame = CGRectMake(0, 0, 320, 568);
            tabs.tabBar.frame = CGRectMake(0, 485, 320, 83);
            printf("the bar of a tab bar controller the guest holds, 35x35 titled: %s\n",
                   said(drawnIn(tabs.tabBar)[0]).c_str());
        }
        // The bar made another size, and a picture the guest gives afterwards.
        {
            NSArray* items = five();
            UIView* holder = nil;
            UITabBar* bar = barOf(49, items, &holder);
            g_bridge->handed.insert(bar);
            (void)drawnIn(bar);
            UITabBarItem* first = items[0];
            printf("a guest's tab bar 320x49, 35x35 titled, then: image %s\n", image(first.image).c_str());
            bar.frame = CGRectMake(0, 485, 320, 83);
            const std::vector<Drawn> d = drawnIn(bar);
            printf("...made 320x83: %s; image %s\n", d.empty() ? "none" : said(d[0]).c_str(), image(first.image).c_str());
            first.image = picture(44, 44, 2, UIImageRenderingModeAlwaysOriginal);
            const std::vector<Drawn> again = drawnIn(bar);
            printf("...given a picture of 44x44: %s; image %s\n", again.empty() ? "none" : said(again[0]).c_str(),
                   image(first.image).c_str());
        }
#ifdef IOS32_TAB_PICTURE_FACTOR
#ifdef IOS32_TAB_TITLE_ANYWHERE
        // A button shaped as iOS 27.3 makes one: the title in a view of its
        // own, squeezed to four points under a picture too tall for it.
        {
            UIView* holder = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 54)];
            UIControl* button = [[UIControl alloc] initWithFrame:CGRectMake(25, 4, 70, 25)];
            [holder addSubview:button];
            UIImageView* pic = [[UIImageView alloc] initWithImage:picture(35, 35, 2, UIImageRenderingModeAutomatic)];
            pic.frame = CGRectMake(17.5, -12, 35, 35);
            [button addSubview:pic];
            UIView* wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 70, 25)];
            [button addSubview:wrapper];
            UILabel* label = [[UILabel alloc] initWithFrame:CGRectMake(21, 21, 28, 4)];
            label.font = [UIFont systemFontOfSize:10];
            label.text = @"Home";
            [wrapper addSubview:label];
            const TabSlot s = tabSlotIn(button, holder);
            printf("a button shaped as iOS 27.3's: picture %s, title %s, %s tall unsqueezed, a label %s\n",
                   rc(s.picture).c_str(), rc(s.title).c_str(), num(std::round(s.title_height)).c_str(),
                   s.title_class ? "found" : "not found");
        }
#endif
        auto block = [](TabBlock b) {
            return num(b.picture_top) + "+" + num(b.picture_height) + " title " + num(b.title_top);
        };
        printf("block: a 35x35 under a title 13 tall in a phone's button 4..58: %s; in a button 4..29: %s; "
               "in a button 4..24: %s; no title, 4..29: %s; one 60 across in 50: %s; nothing fits: %s\n",
               block(tabBlockIn(4, 54, 13, 35, 35, 94, 1)).c_str(), block(tabBlockIn(4, 25, 13, 35, 35, 94, 1)).c_str(),
               block(tabBlockIn(4, 20, 13, 35, 35, 94, 1)).c_str(), block(tabBlockIn(4, 25, 0, 35, 35, 94, 1)).c_str(),
               block(tabBlockIn(4, 54, 13, 60, 30, 50, 1)).c_str(), block(tabBlockIn(4, 14, 13, 35, 35, 94, 1)).c_str());
        printf("room: a stacked item in a phone's bar: %s; the era's button: %s; no title: %s; a title beside: %s; "
               "a title above, in a capsule of 28: %s; a centre outside: %s\n",
               num(tabPictureFactor(CGRectMake(43, 6.5, 35, 35), CGRectMake(21, 0, 278, 62), CGRectMake(46, 38, 28, 13))).c_str(),
               num(tabPictureFactor(CGRectMake(14.5, 1, 35, 35), CGRectMake(0, 0, 320, 49), CGRectMake(18, 35, 28, 13))).c_str(),
               num(tabPictureFactor(CGRectMake(42.5, 13.5, 35, 35), CGRectMake(21, 0, 278, 62), CGRectNull)).c_str(),
               num(tabPictureFactor(CGRectMake(10, 7, 35, 35), CGRectMake(0, 0, 320, 49), CGRectMake(40, 10, 40, 20))).c_str(),
               num(tabPictureFactor(CGRectMake(43, 6.5, 35, 35), CGRectMake(21, 0, 278, 28), CGRectMake(46, 4, 28, 13))).c_str(),
               num(tabPictureFactor(CGRectMake(0, 60, 35, 35), CGRectMake(0, 0, 320, 49), CGRectNull)).c_str());
#endif
    }
    return 0;
}
"""


@functools.lru_cache(maxsize=None)
def _tab_picture_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """Where today's UIKit draws a tab bar item's picture, for a guest's bar and the launcher's: (error, answers).

    The era's UIKit driver's session and helpers with a main of its own
    (_TAB_PICTURE_MAIN), cut, built and run as _run_era_uikit_driver does.
    The rule that measures the room is asked directly where the bridge has it.
    """
    prelude = _ERA_UIKIT_DRIVER[:_ERA_UIKIT_DRIVER.index("int main() {")]
    src = read_source("core/src/bridge/objc_bridge.mm")
    rule = "static CGFloat tabPictureFactor(" in src and "static TabBlock tabBlockIn(" in src
    anywhere = "static void tabPartsIn(" in src
    driver = (("#define IOS32_TAB_PICTURE_FACTOR 1\n" if rule else "") +
              ("#define IOS32_TAB_TITLE_ANYWHERE 1\n" if anywhere else "") + prelude + _TAB_PICTURE_MAIN)
    return _run_era_uikit_driver(driver, "tab_pictures")


_BUTTON_MAIN = r"""
@interface ButtonOfTheApps : UIButton
@end
@implementation ButtonOfTheApps
@end

// Red on the left and yellow on the right, from `top` down.
static UIImage* halves(CGSize size, CGFloat top = 0) {
    UIGraphicsBeginImageContextWithOptions(size, NO, 1);
    [UIColor.redColor setFill];
    UIRectFill(CGRectMake(0, top, size.width / 2, size.height - top));
    [UIColor.yellowColor setFill];
    UIRectFill(CGRectMake(size.width / 2, top, size.width / 2, size.height - top));
    UIImage* made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}
static std::string hue(int r, int g, int b) {
    const auto like = [&](int x, int y, int z) { return abs(r - x) < 9 && abs(g - y) < 9 && abs(b - z) < 9; };
    return like(0, 255, 0) ? "green" : like(255, 255, 255) ? "white" : like(255, 0, 0) ? "red" : like(255, 255, 0) ? "yellow"
         : like(136, 0, 0) ? "dark red" : like(136, 136, 0) ? "dark yellow" : like(255, 128, 128) ? "faint red"
         : like(255, 255, 128) ? "faint yellow" : like(3, 116, 238) ? "bright blue" : like(56, 84, 135) ? "dark blue"
         : like(128, 128, 128) ? "grey" : b > 200 && r < 60 ? "the tint" : num(r) + " " + num(g) + " " + num(b);
}
static std::string hue(UIColor* c) {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [c getRed:&r green:&g blue:&b alpha:&a];
    return a < 0.9 ? "see-through" : hue((int)lround(r * 255), (int)lround(g * 255), (int)lround(b * 255));
}
// Over green: the corner, a point beside the left edge's middle, and either half of the picture; or that
// edge alone, or a point above the middle.
static std::string seen(UIButton* b, const char* alone = "") {
    UIView* const under = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 120, 44)] autorelease];
    under.backgroundColor = UIColor.greenColor;
    b.frame = under.bounds;
    [under addSubview:b];
    [under layoutIfNeeded];
    static uint8_t px[120 * 44 * 4];
    memset(px, 0, sizeof px);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(px, 120, 44, 8, 480, rgb, kCGImageAlphaPremultipliedLast);
    CGContextTranslateCTM(cg, 0, 44);
    CGContextScaleCTM(cg, 1, -1);
    [under.layer renderInContext:cg];
    CGContextRelease(cg);
    CGColorSpaceRelease(rgb);
    const auto at = [&](int x, int y) {
        const uint8_t* p = px + 4 * (y * 120 + x);
        return hue(p[0], p[1], p[2]);
    };
    if (strcmp(alone, "edge") == 0) return at(0, 22);
    if (strcmp(alone, "above") == 0) return at(30, 12);
    return at(0, 0) + ", " + at(5, 22) + ", " + at(30, 22) + ", " + at(90, 22);
}
static std::string inks(UIButton* b) {
    return hue([b titleColorForState:UIControlStateNormal]) + ", " + hue([b titleColorForState:UIControlStateHighlighted]) +
           ", " + hue([b titleColorForState:UIControlStateDisabled]);
}
static UIButton* rounded(bool picture) {
    UIButton* const b = anEraRoundedButton();
    if (picture) [b setImage:halves(CGSizeMake(80, 30)) forState:UIControlStateNormal];
    return b;
}
static UIButton* uikits(bool picture) {
    UIButton* const b = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    if (picture) [b setImage:halves(CGSizeMake(80, 30)) forState:UIControlStateNormal];
    return b;
}
static double beyond(UIButton* b, bool down) {
    const CGSize fits = [b sizeThatFits:CGSizeZero], words = [b.currentTitle sizeWithAttributes:@{NSFontAttributeName : b.titleLabel.font}];
    return down ? fits.height - ceil(words.height) : fits.width - ceil(words.width);
}

int main() {
    @autoreleasepool {
        g_bridge = new ObjCBridge;
        g_bridge->guests.insert((const void*)[ButtonOfTheApps class]);
        installEraUIKitDefaults();
        for (double sdk : {0.0, 2.0, 4.3, 6.1, 7.0, 9.0}) {
            g_sdk = sdk;
            printf("rounded, linked against %.1f: %d\n", sdk, (int)theErasButtonsAreRounded());
        }
        g_sdk = 4.3;
        {
            UIButton* b = rounded(true);
            printf("a picture: %s\n", seen(b).c_str());
            printf("its edge: %s\n", seen(b, "edge").c_str());
            printf("its views: %d\n", (int)(b.subviews.count == [&] { UIButton* c = [UIButton buttonWithType:UIButtonTypeCustom];
                [c setImage:halves(CGSizeMake(80, 30)) forState:UIControlStateNormal]; seen(c); return c.subviews.count; }()));
            b.highlighted = YES;
            printf("held: %s\n", seen(b).c_str());
            printf("its edge, held: %s\n", seen(b, "edge").c_str());
            printf("its ground, held: %s %g\n", rc(b.layer.sublayers.firstObject.frame).c_str(), b.layer.sublayers.firstObject.borderWidth);
            b.highlighted = NO;
            b.enabled = NO;
            printf("not enabled: %s\n", seen(b).c_str());
            b.enabled = YES;
            [b setBackgroundImage:halves(CGSizeMake(120, 44)) forState:UIControlStateNormal];
            printf("given a ground: %s\n", seen(b).c_str());
            [b setBackgroundImage:halves(CGSizeMake(120, 44), 22) forState:UIControlStateNormal];
            [b setImage:nil forState:UIControlStateNormal];
            printf("given one clear above: %s, %s\n", seen(b, "above").c_str(), seen(b).c_str());
            printf("its type: %ld\n", (long)b.buttonType);
            b = rounded(false);
            [b setTitle:@"MMHH" forState:UIControlStateNormal];
            printf("its colours: %s\n", inks(b).c_str());
            printf("its font: %d %g\n", (int)((b.titleLabel.font.fontDescriptor.symbolicTraits & UIFontDescriptorTraitBold) != 0), b.titleLabel.font.pointSize);
            [b setTitleColor:UIColor.redColor forState:UIControlStateNormal];
            printf("given a colour: %s\n", inks(b).c_str());
        }
        for (double sdk : {4.3, 6.1}) {
            g_sdk = sdk;
            UIButton* b = rounded(false);
            [b setTitle:@"MMHH" forState:UIControlStateNormal];
            g_bridge->handed = {(const void*)b};
            printf("beyond its words, linked against %.1f: %g %g\n", sdk, beyond(b, false), sdk < 6 ? beyond(b, true) : [b sizeThatFits:CGSizeZero].height);
            b.contentEdgeInsets = UIEdgeInsetsMake(1, 2, 3, 4);
            printf("and insets, linked against %.1f: %g %g\n", sdk, beyond(b, false), sdk < 6 ? beyond(b, true) : [b sizeThatFits:CGSizeZero].height);
            b = rounded(true);
            g_bridge->handed = {(const void*)b};
            printf("a picture's size, linked against %.1f: %s, %s\n", sdk, sz([b sizeThatFits:CGSizeZero]).c_str(), sz(b.intrinsicContentSize).c_str());
            [b setBackgroundImage:halves(CGSizeMake(120, 44)) forState:UIControlStateNormal];
            printf("a ground's, linked against %.1f: %s\n", sdk, sz([b sizeThatFits:CGSizeZero]).c_str());
            b = [UIButton buttonWithType:UIButtonTypeCustom];
            [b setTitle:@"MMHH" forState:UIControlStateNormal];
            printf("a custom one nobody holds, linked against %.1f: %d\n", sdk, (int)(beyond(b, true) > 0));
            g_bridge->handed = {(const void*)b};
            printf("a custom one, linked against %.1f: %g %g\n", sdk, beyond(b, false), beyond(b, true));
            b.titleLabel.numberOfLines = 0;
            [b setTitle:@"MMHH MMHH" forState:UIControlStateNormal];
            printf("folded, linked against %.1f: %d\n", sdk, (int)([b sizeThatFits:CGSizeMake(80, 0)].height > 1.5 * [b sizeThatFits:CGSizeZero].height));
        }
        g_sdk = 4.3;
        {
            UIButton* const b = [UIButton buttonWithType:UIButtonTypeContactAdd];
            const CGSize is = [b sizeThatFits:CGSizeZero];
            g_bridge->handed = {(const void*)b};
            printf("one with a sign of UIKit's own: %d\n", (int)CGSizeEqualToSize(is, [b sizeThatFits:CGSizeZero]));
        }
        g_sdk = 7.0;
        {
            UIButton* b = [UIButton buttonWithType:UIButtonTypeCustom];
            [b setTitle:@"MMHH" forState:UIControlStateNormal];
            g_bridge->handed = {(const void*)b};
            printf("a custom one, linked against 7.0: %d\n", (int)(beyond(b, true) > 0));
        }
        g_bridge->handed.clear();
        g_sdk = 4.3;
        // Read out of a nib: UIKit's own as its archive is made, which is made outside the guest.
        UIButton* const plain = uikits(true);
        printf("the launcher's: %s\n", seen(plain).c_str());
        printf("the launcher's, read: %s\n", seen(roundTrip(plain, @[])).c_str());
        {
            Asking a;
            UIButton* read = roundTrip(plain, @[]);
            printf("read: %s\n", seen(read).c_str());
            printf("read, its type: %ld\n", (long)read.buttonType);
            printf("read, its colours: %s\n", inks(read).c_str());
            read = roundTrip(rounded(true), @[]);
            printf("copied by an archive: %s, %ld\n", seen(read).c_str(), (long)read.buttonType);
        }
        for (NSString* what in @[ @"both", @"white and held", @"off" ]) {
            UIButton* b = uikits(false);
            [b setTitleColor:[what isEqual:@"white and held"] ? UIColor.whiteColor : UIColor.redColor forState:UIControlStateNormal];
            if (![what isEqual:@"off"]) [b setTitleColor:UIColor.yellowColor forState:UIControlStateHighlighted];
            if ([what isEqual:@"off"]) [b setTitleColor:UIColor.yellowColor forState:UIControlStateDisabled];
            Asking a;
            printf("read, given %s: %s\n", what.UTF8String, inks(roundTrip(b, @[])).c_str());
        }
        {
            UIButton* b = [ButtonOfTheApps buttonWithType:UIButtonTypeRoundedRect];
            [b setImage:halves(CGSizeMake(80, 30)) forState:UIControlStateNormal];
            Asking a;
            UIButton* const read = roundTrip(b, @[]);
            printf("read, of the app's class: %s\n", seen(read).c_str());
            printf("read, of the app's class, its colours: %s\n", inks(read).c_str());
            printf("read, of the app's class, its type: %ld\n", (long)read.buttonType);
        }
        {
            UIButton* const outer = [UIButton buttonWithType:UIButtonTypeCustom];
            outer.contentMode = UIViewContentModeScaleAspectFit;  // 1, as a rounded button's type is
            UIView* const both = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 200, 200)] autorelease];
            [both addSubview:uikits(true)];
            [both addSubview:outer];
            [both addSubview:[UIButton buttonWithType:UIButtonTypeContactAdd]];
            Asking a;
            UIView* const read = roundTrip(both, @[]);
            std::string types;
            for (UIButton* one in read.subviews) types += std::to_string(one.buttonType) + " ";
            printf("others beside it: %sand %ld\n", types.c_str(), (long)read.subviews[1].contentMode);
        }
        g_sdk = 7.0;
        {
            Asking a;
            printf("read, linked against 7.0: %s\n", seen(roundTrip(plain, @[])).c_str());
        }
    }
    return 0;
}
"""


@functools.lru_cache(maxsize=None)
def _button_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """What a guest's buttons of UIKit's own look are, on Mac Catalyst: (error, answers).

    The hooks and the helpers _ERA_UIKIT_DRIVER has, with a main program of their own.
    """
    return _run_era_uikit_driver(_ERA_UIKIT_DRIVER[:_ERA_UIKIT_DRIVER.index("\nint main(")] + _BUTTON_MAIN, "era_buttons")


_TEXT_SIZE_MAIN = r"""
static NSString* const kFox = @"The quick brown fox jumps over the lazy dog";
// The Mac's Helvetica is another face than an iPhone's.
static UIFont* neue(double size) { return [UIFont fontWithName:@"HelveticaNeue" size:size]; }
// A text that is cut ends in dots, which are not as wide on every Mac.
static std::string cut(CGSize s) { return (s.width == ceil(s.width) ? "whole x" : "part x") + num(s.height); }
static UILabel* labelOf(NSString* text, int lines) {
    UILabel* const l = [[[UILabel alloc] initWithFrame:CGRectMake(0, 0, 100, 39)] autorelease];
    l.font = neue(17);
    l.numberOfLines = lines;
    l.text = text;
    return l;
}
static std::string labels(bool guests) {
    if (guests) ++ObjCBridge::asking;
    std::string out;
    for (int lines = 0; lines <= 3; ++lines) {
        UILabel* const l = labelOf(kFox, lines);
        const CGRect rect = [l textRectForBounds:CGRectMake(5, 5, 100, 59) limitedToNumberOfLines:lines];
        const CGSize fits = [l sizeThatFits:CGSizeMake(100, 0)];
        [l sizeToFit];
        const bool whole = lines < 2;
        out += (whole ? sz(fits) : cut(fits)) + " " + pt(rect.origin) + " " + (lines == 0 ? sz(rect.size) : cut(rect.size)) + " " +
               (whole ? sz(l.frame.size) : cut(l.frame.size)) + "; ";
    }
    out += "of nothing " + sz([labelOf(@"", 0) sizeThatFits:CGSizeMake(100, 1000)]);
    out += ", a line's end " + sz([labelOf(@"\n", 0) sizeThatFits:CGSizeMake(100, 1000)]);
    if (guests) --ObjCBridge::asking;
    return out;
}
static std::string strings() {
    UIFont* const font = neue(17);
    CGFloat actual = 0, drawn_at = 0;
    std::string out = sz([kFox sizeWithFont:font]) + " " + cut([kFox sizeWithFont:font forWidth:100 lineBreakMode:NSLineBreakByTruncatingTail]);
    out += " " + sz([kFox sizeWithFont:font constrainedToSize:CGSizeMake(100, 1000)]);
    out += " " + sz([kFox sizeWithFont:font constrainedToSize:CGSizeMake(100, 1000) lineBreakMode:NSLineBreakByCharWrapping]);
    out += "; least " + cut([kFox sizeWithFont:font minFontSize:8 actualFontSize:&actual forWidth:100 lineBreakMode:NSLineBreakByTruncatingTail]);
    out += " at " + num(actual);
    out += ", " + sz([kFox sizeWithFont:font minFontSize:8 actualFontSize:nullptr forWidth:1000 lineBreakMode:NSLineBreakByTruncatingTail]);
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(200, 100), NO, 1);
    out += "; drawn " + sz([kFox drawAtPoint:CGPointZero withFont:font]);
    out += " " + cut([kFox drawAtPoint:CGPointZero forWidth:60 withFont:font lineBreakMode:NSLineBreakByTruncatingTail]);
    out += " " + cut([kFox drawInRect:CGRectMake(0, 40, 100, 60) withFont:font]);
    out += " " + cut([kFox drawInRect:CGRectMake(0, 0, 100, 39) withFont:font lineBreakMode:NSLineBreakByWordWrapping]);
    out += " " + cut([kFox drawInRect:CGRectMake(0, 0, 100, 79) withFont:font lineBreakMode:NSLineBreakByWordWrapping alignment:NSTextAlignmentCenter]);
    out += " " + sz([kFox drawAtPoint:CGPointZero forWidth:300 withFont:font fontSize:10 lineBreakMode:NSLineBreakByTruncatingTail
                      baselineAdjustment:UIBaselineAdjustmentAlignBaselines]);
    out += " " + sz([kFox drawAtPoint:CGPointZero forWidth:200 withFont:font minFontSize:8 actualFontSize:&drawn_at
                         lineBreakMode:NSLineBreakByTruncatingTail baselineAdjustment:UIBaselineAdjustmentAlignBaselines]);
    UIGraphicsEndImageContext();
    return out + " at " + num(drawn_at);
}
static std::string heights(NSString* name) {
    UIFont* const font = [UIFont fontWithName:name size:17];
    std::string out;
    for (double h : {0, 10, 19, 20, 21, 39, 40, 42, 59, 60, 63, 79, 80, 84, 1000})
        out += (out.empty() ? "" : " ") + num(h) + ":" +
               num([kFox sizeWithFont:font constrainedToSize:CGSizeMake(100, h) lineBreakMode:NSLineBreakByWordWrapping].height);
    return out;
}
static std::string lines(UIFont* font) {
    std::string out;
    for (int size = 8; size <= 40; ++size) out += (size == 8 ? "" : " ") + num([kFox sizeWithFont:[font fontWithSize:size]].height);
    return out;
}
static std::string ends() {
    std::string out;
    for (NSString* s in @[ @"", @" ", @"\n", @"abc\n", @"abc\n\n", @"\nabc" ])
        out += sz([s sizeWithFont:neue(17)]) + " " +
               sz([s sizeWithFont:neue(17) constrainedToSize:CGSizeMake(100, 1000)]) + ", ";
    return out;
}

int main() {
    @autoreleasepool {
        const std::string todays = strings(), todays_labels = labels(false);
        g_bridge = new ObjCBridge;
        installEraUIKitDefaults();
        for (double sdk : {0.0, 4.3, 6.1}) {
            g_sdk = sdk;
            printf("strings, %g: %s\n", sdk, strings().c_str());
            printf("labels, %g: %s\n", sdk, labels(true).c_str());
        }
        printf("the launcher's label is UIKit's: %d\n", (int)(labels(false) == todays_labels));
        for (NSString* name in @[ @"HelveticaNeue", @"HiraKakuProN-W3" ])
            printf("heights, %s: %s\n", name.UTF8String, heights(name).c_str());
        printf("lines, HelveticaNeue: %s\n", lines(neue(17)).c_str());
        printf("lines, HiraKakuProN-W3: %s\n", lines([UIFont fontWithName:@"HiraKakuProN-W3" size:17]).c_str());
        printf("ends: %s\n", ends().c_str());
        // As UIKit of iOS 16 says it.
        for (double sdk : {4.3, 7.0}) {
            g_sdk = sdk;
            UILabel* const smaller = labelOf(kFox, 1);
            const std::string left = sz(labelSizeOfThen(smaller, CGSizeMake(197.5, 11.96)));
            smaller.adjustsFontSizeToFitWidth = YES;
            printf("made smaller, %g: %s, left as it is %s, nothing %s\n", sdk,
                   sz(labelSizeOfThen(smaller, CGSizeMake(197.5, 11.96))).c_str(), left.c_str(),
                   sz(labelSizeOfThen(smaller, CGSizeZero)).c_str());
        }
        for (double sdk : {7.0, 8.0}) {
            g_sdk = sdk;
            printf("strings are UIKit's, %g: %d\n", sdk, (int)(strings() == todays));
            printf("labels, %g: %s\n", sdk, labels(true).c_str());
            printf("labels are UIKit's, %g: %d\n", sdk, (int)(labels(true) == todays_labels));
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_text_is_as_big_as_it_was_said_to_be() -> None:
    """A text's size is in whole points and in the lines of its day for an app built before iOS 7.

    -sizeWithFont:constrainedToSize: and a label answer in fractions today. An app that keeps whole
    numbers of them cut a title off: 181 of its 181.26 points. An iPhone 5 of iOS 9 answers an app
    linked against 4.3 or 6.1 what is wanted here, and one linked against 7.0 a label in whole points
    and a string as today (tools/devprobe, fw_fonts.m). Run on Mac Catalyst: see _run_era_uikit_driver.
    """
    print("\na text is as big as it was said to be")
    error, answers = _run_era_uikit_driver(_ERA_UIKIT_DRIVER[:_ERA_UIKIT_DRIVER.index("\nint main(")] + _TEXT_SIZE_MAIN,
                                           "era_text")
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    for sdk in ("0", "4.3", "6.1"):
        check(f"a string's sizes and drawings, linked against {sdk}", said.get(f"strings, {sdk}"),
              "341x21 whole x21 93x84 95x84; least part x21 at 8, 341x21; "
              "drawn 341x21 whole x21 whole x63 whole x42 whole x84 201x13 191x13 at 9.5")
        check(f"...and a label's, linked against {sdk}", said.get(f"labels, {sdk}"),
              "93x84 5,0 93x59 93x84; 341x21 5,5 whole x21 341x21; whole x42 5,5 whole x42 whole x42; "
              "whole x63 5,3 whole x59 whole x63; of nothing 0x0, a line's end 0x21")
    check("the launcher's own label is UIKit's", said.get("the launcher's label is UIKit's"), "1")
    for name, want in (
            ("HelveticaNeue", "0:21 10:21 19:21 20:21 21:21 39:42 40:42 42:42 59:63 60:63 63:63 79:84 80:84 84:84 1000:84"),
            ("HiraKakuProN-W3", "0:18 10:18 19:18 20:18 21:18 39:36 40:36 42:54 59:54 60:72 63:72 79:90 80:90 84:90 1000:90")):
        check(f"a height holds as many lines of {name}", said.get(f"heights, {name}"), want)
    check("a line is as high at each size", [said.get(f"lines, {f}") for f in ("HelveticaNeue", "HiraKakuProN-W3")],
          ["10 11 13 14 15 16 17 19 20 21 22 24 25 25 26 27 29 30 31 32 33 35 36 37 38 40 41 42 43 44 46 47 48",
           "9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 25 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41"])
    check("...of nothing, of a line's end and with one last or first", said.get("ends"),
          "0x21 0x15, 5x21 5x21, 0x21 0x21, 29x21 29x42, 29x21 29x63, 29x21 29x42, ")
    check("a label whose text is made smaller to fit is as high as with it whole",
          [said.get(f"made smaller, {sdk}") for sdk in ("4.3", "7")],
          ["198x21, left as it is 198x12, nothing 0x0", "198x20, left as it is 198x12, nothing 0x0"])
    check("linked against 7.0 a string is UIKit's and a label in whole points",
          (said.get("strings are UIKit's, 7"), said.get("labels, 7")),
          ("1", "93x80 5,-5.5 93x59 93x80; 341x20 5,5 whole x20 341x20; whole x40 5,5 whole x40 whole x40; "
                "whole x60 5,4.5 whole x59 whole x60; of nothing 0x0, a line's end 0x40"))
    check("...and against 8.0 both are UIKit's", (said.get("strings are UIKit's, 8"), said.get("labels are UIKit's, 8")),
          ("1", "1"))


def _part(text: str, head: str, end: str = "\n}\n", back: int = 0) -> str:
    """The part of `text` from `head` (and `back` characters before it) to `end`, or "" where `head` is not there."""
    at = text.find(head)
    if at < 0:
        return ""
    stop = text.find(end, at)
    return text[max(0, at - back):stop if stop >= 0 else len(text)]


@tier("mac")
def check_a_colour_a_nib_names_is_the_one_of_that_name() -> None:
    """A colour written into a nib as a method's name is that method's colour.

    Interface Builder of the first iPhone SDKs wrote the ground of a grouped table,
    of a scroll view and of a page that flips over as the name of the UIColor method
    that makes it, under UIPatternSelector. An iPhone 5 of iOS 9 reads it so
    (tools/devprobe, fw_nib_colour). Today's UIKit reads such an entry as a clear
    colour, and a settings page out of a nib stood on black. Run on Mac Catalyst:
    see _era_uikit_answers.
    """
    print("\na colour a nib names is the one of that name")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own reads it as clear", said.get("UIKit, a nib's groupTableViewBackgroundColor"), "clear")
    for name in ("groupTableViewBackgroundColor", "scrollViewTexturedBackgroundColor",
                 "viewFlipsideBackgroundColor", "underPageBackgroundColor"):
        check(f"{name} is the colour of that name", said.get(f"a nib's {name}"), "the colour of that name")
    check("...and the name of any other method is left to UIKit", said.get("a nib's redColor"), "clear")


@tier("mac")
def check_a_guests_date_picker_is_the_eras_wheels() -> None:
    """A UIDatePicker of the guest's is the wheels, 320x216 where it was made with no size.

    An iPhone 5 of iOS 9 made every UIDatePicker the spinning wheels, 0,0
    320x216 from +new, fitting 320x216 and of that intrinsic size, with the
    app linked against SDK 3.1, 6.1, 7.1, 8.4 and 9.0 (tools/devprobe,
    fw.uikit.UIDatePicker); today's is the compact button, 172.67x40.33 in the
    simulator with no intrinsic size. A picker the guest makes -- in code,
    from a nib, of a class of its own -- is given the wheels as it is made,
    and the size it was asked for, a side of nought the wheels' own. The
    launcher's is UIKit's. Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\na guest's date picker is the era's wheels")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own is not the wheels", said.get("UIKit, a date picker from +new", "").split(" ")[:2],
          ["not", "wheels"])
    check("a guest's from +new is the wheels, 320x216, and fits and is that size",
          said.get("a guest's date picker from +new"),
          "wheels 0,0 320x216, fits 320x216, intrinsic 320x216")
    check("...made at a size keeps it, and a side of nought is the wheels'",
          (said.get("...made at 10,20 300x100"), said.get("...made at 5,6 with no size")),
          ("wheels 10,20 300x100", "wheels 5,6 320x216"))
    check("...read from an archive keeps the archive's bounds and centre",
          said.get("...read from an archive at 10,20 300x150"), "wheels 10,20 300x150")
    check("...of a class of the guest's, allocated by the guest, or made where this side makes the "
          "guest's, outside any call of the guest's",
          [said.get(k) for k in ("...of a class of the guest's, outside a call",
                                 "...allocated by the guest, outside a call",
                                 "...made where this side makes the guest's")],
          ["wheels 0,0 320x216"] * 3)
    check("...and the launcher's is UIKit's", said.get("the launcher's date picker", "").split(" ")[:2],
          ["not", "wheels"])


@tier("mac")
def check_the_eras_wheels_have_a_ground() -> None:
    """A picker of an app built before iOS 7 is opaque, as its UIKit drew it.

    An iPhone 5 of iOS 9 drew a UIPickerView, and a UIDatePicker, on a light
    drum in a frame of its own for an app linked against 4.3 and 6.1, with a
    clear backgroundColor as well, and clear for one linked against 7.0
    (tools/devprobe, fw.picker.*). Today's is always clear, and its black rows
    were lost on an action sheet's dark panel. The guest's is given a white
    layer below its wheels, as large as the picker is laid out. Run on Mac
    Catalyst: see _era_uikit_answers.
    """
    print("\nan old app's picker has a ground of its own")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("a picker of an app linked before iOS 7 is on white, its background clear or not",
          [said.get(f"a guest's picker, linked against {sdk}") for sdk in ("0.0", "4.3", "6.1")],
          ["white, all of it"] * 3)
    check("...a layer, so its subviews are UIKit's", said.get("...its subviews are UIKit's"), "1")
    check("...and so are a date picker's wheels", said.get("...a date picker's wheels"), "white, all of it")
    check("one linked against iOS 7 is today's", said.get("a guest's picker, linked against 7.0"), "none")
    check("and the launcher's is UIKit's", said.get("the launcher's picker"), "none")


@tier("mac")
def check_an_old_apps_rounded_button_is_white_and_its_picture_as_it_is() -> None:
    """UIButtonTypeRoundedRect of an app built before iOS 7 is the white rounded button of its day.

    An iPhone 5 of iOS 9 gives an app linked against 4.3 and 6.1 a white button with a grey edge, blue while it is
    held, with a dark blue title, and draws its picture as it is; an app linked against 8.0 gets today's, where every
    picture is a stencil in the tint's colour (tools/devprobe, fw.button.*). A game whose buttons are pictures had a
    page of plain blue blocks here. Run on Mac Catalyst: see _button_answers.
    """
    print("\nan old app's rounded button")
    error, answers = _button_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("the number means the old button for an app linked before iOS 7, and for one that names no SDK",
          [said.get(f"rounded, linked against {sdk}") for sdk in ("0.0", "2.0", "4.3", "6.1", "7.0", "9.0")],
          ["1", "1", "1", "1", "0", "0"])
    check("it is white with rounded corners, and its picture is in its own colours",
          said.get("a picture"), "green, white, red, yellow")
    check("...with no view in it that a custom one has not", said.get("its views"), "1")
    check("held down it is blue, and the picture darker", said.get("held"), "green, bright blue, dark red, dark yellow")
    check("not enabled it is white, and the picture faint",
          said.get("not enabled"), "green, white, faint red, faint yellow")
    # Half of the pixel is the green around it.
    held = [int(each) for each in said.get("its edge, held", "0 255 0").split()]
    check("its edge is grey, and dark while it is held",
          (said.get("its edge"), held[0] > 8 and held[1] < 165), ("159 159 159", True))
    check("...half a point wide then, and half a point in", said.get("its ground, held"), "0.5,0.5 119x43 0.5")
    check("a background picture lies on the white, which shows where the picture is clear",
          (said.get("given a ground"), said.get("given one clear above")),
          ("red, red, red, yellow", "white, green, red, red, yellow"))
    check("it says it is of that type", said.get("its type"), "1")
    check("its title is dark blue, white while held and grey when not enabled",
          said.get("its colours"), "dark blue, white, grey")
    check("...in bold 15", said.get("its font"), "1 15")
    check("a colour the app gives the ordinary state is that state's alone",
          said.get("given a colour"), "red, white, grey")
    sends = read_source("core/src/bridge/objc_bridge.mm")
    arm = sends.find('strcmp(sel_name, "buttonWithType:") == 0')
    check("a guest's send of +buttonWithType: with that number is answered with it",
          "anEraRoundedButton()" in sends[arm:arm + 900] and "UIButtonTypeRoundedRect" in sends[arm - 200:arm]
          if arm > 0 else False, True)
    names = _part(sends, "static bool msgSendLateName(const char* n) {")
    check("...by an arm the name is listed for", '"buttonWithType:",' in names, True)


@tier("mac")
def check_an_old_apps_nib_has_its_rounded_buttons() -> None:
    """A rounded button read from the nib of an app built before iOS 7 is the one of its day too.

    One made as a class of the app's own keeps its class and has the old colours and no ground, as on the iPhone 5
    (fw.button.named.*). What the launcher reads for itself is today's. Run on Mac Catalyst: see _button_answers.
    """
    print("\nthe rounded buttons of an old app's nib")
    error, answers = _button_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("it is white, with its picture as it is", said.get("read"), "green, white, red, yellow")
    check("...and says its type", said.get("read, its type"), "1")
    check("...and has the old colours where the nib gives none", said.get("read, its colours"), "dark blue, white, grey")
    check("one the app writes to an archive and reads back is one still", said.get("copied by an archive"),
          "green, white, red, yellow, 1")
    check("the nib's own colours are kept",
          [said.get(f"read, given {what}") for what in ("both", "white and held", "off")],
          ["red, yellow, grey", "white, yellow, grey", "red, white, yellow"])
    check("one of the app's own class has no white below it", said.get("read, of the app's class"),
          "green, green, red, yellow")
    check("...and the same colours and type",
          (said.get("read, of the app's class, its colours"), said.get("read, of the app's class, its type")),
          ("dark blue, white, grey", "1"))
    check("the other buttons of the same nib keep their types", said.get("others beside it"), "1 0 5 and 1")
    check("the launcher's own is today's, made or read",
          (said.get("the launcher's"), said.get("the launcher's, read")), ("green, green, the tint, the tint",) * 2)
    check("...and so is one of an app linked against 7.0", said.get("read, linked against 7.0"),
          "green, green, the tint, the tint")


@tier("mac")
def check_an_old_apps_button_is_the_size_it_was() -> None:
    """-sizeThatFits: of a button of an app built before iOS 7 is its content's size, with 24 and 16 round a rounded one.

    Measured on an iPhone 5 of iOS 9 (tools/devprobe, fw.button.*): an app linked against 6.1 has a rounded one at
    least 44 high, one linked against 4.3 has not, and a custom one is as large as what is in it. UIKit of today adds
    six points above a title and six below. Run on Mac Catalyst: see _button_answers.
    """
    print("\nthe size of an old app's button")
    error, answers = _button_answers()
    said = dict(answers)

    def of(what: str) -> list[str | None]:
        return [said.get(f"{what}, linked against {sdk}") for sdk in ("4.3", "6.1")]
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("a rounded one has 24 beside its title and 16 above and below, or 44 in all",
          of("beyond its words"), ["24 16", "24 44"])
    check("...and its insets", of("and insets"), ["30 20", "30 44"])
    check("...and as much round a picture, and round a background's",
          of("a picture's size") + of("a ground's"), ["104x46, 104x46"] * 2 + ["144x60"] * 2)
    check("a custom one has nothing", of("a custom one"), ["0 0"] * 2)
    check("...and folds its title where it is told the width", of("folded"), ["1"] * 2)
    check("one with a sign of UIKit's own is as large as the sign", said.get("one with a sign of UIKit's own"), "1")
    check("one the guest does not hold is sized by UIKit", of("a custom one nobody holds"), ["1"] * 2)
    check("...and one of an app linked against 7.0", said.get("a custom one, linked against 7.0"), "1")


@tier("mac")
def check_an_old_fields_placeholder_is_in_the_old_grey() -> None:
    """A text field of an app built before iOS 7 has its placeholder in the light grey of its day.

    An iPhone 5 of iOS 9 writes it in white at 0.7 for an app linked against 2.0, 4.3 and 6.1, and in a thin near
    black for one linked against 7.0 and 9.0 (tools/devprobe, fw.placeholder.*). An old app's black field had its
    hint in black on black here; one that names no SDK is of iPhone OS 2. Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\nthe placeholder of an old app's field")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("it is the old grey for an app linked before iOS 7",
          [said.get(f"a guest's field, linked against {sdk}") for sdk in ("0.0", "2.0", "4.3", "6.1")],
          ["Name white 0.7 1"] * 4)
    check("...and today's for a later one", said.get("a guest's field, linked against 7.0"), "Name today's")
    check("other words are in it too, and in the field's own font",
          said.get("...given a font and other words"), "Town white 0.7 1, 30")
    check("words the app gave a colour keep it", said.get("...given a colour with them"), "red")
    check("no words are none", said.get("...emptied"), "none")
    check("the launcher's own field is today's", said.get("the launcher's field"), "Name today's")
    check("one out of a guest's nib is in the old grey", said.get("...read out of a guest's nib"), "Name white 0.7 1")
    check("one UIKit makes for itself is not, and one of a class of the guest's is",
          (said.get("...one of a class UIKit made under it"), said.get("...one of a class of the guest's")),
          ("Name today's", "Name white 0.7 1"))


@tier("mac")
def check_a_table_read_again_gives_each_row_its_own_cell() -> None:
    """The rows of a guest's table that reads its data again are given the cells they had.

    An iPhone 5 of iOS 9 does so for an app linked against 3.1, 4.3 or 9.0 (tools/devprobe, fw.cellreuse.*); today's
    UIKit gives each another's. A menu whose cells an app made different from each other, under one name, came back
    with two of its five rows blank. Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\nthe cells of a table read again")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    own = "0 1 2 3 4 5"
    for how in ("", ", registered"):
        check(f"every row has a cell of its own at first{how}", said.get(f"the cells{how}"), own)
        check("...and the same one when the table is read again", said.get(f"...read again{how}"), own)
        check("...or twice before it is laid out: none is made, and each is told it is used again",
              said.get(f"...twice{how}"), f"{own}, 6 made, told 12 times")
        check("fewer rows have the first of them", said.get(f"...three rows{how}"), "0 1 2")
        check("...and the rows that come back have theirs", said.get(f"...six again{how}"), f"{own}, 6 made")
        check("so after a scroll there and back, some of them put out of the table by UIKit, which keeps only so many",
              said.get(f"...after a scroll{how}"), "each its own, some put out of the table, each told")
    check("rows of two kinds have each its own", said.get("...of two kinds"), "each its own")
    check("...and of one again, those they had before", said.get("...and of one again"), "as they were")


@tier("mac")
def check_what_is_behind_a_table_and_a_tabs_page() -> None:
    """A grouped table given a background view, a plain one and a tab bar controller show what the day's did.

    Measured on an iPhone of iOS 9 (tools/devprobe, fw.tableground.*). An app for
    the iPad wrote its lists in white on the dark popover behind a grouped table
    whose background view it had replaced: they were white on today's light grey.
    A date page of the same app, clear in a tab bar controller, was on white.
    Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\nwhat is behind a table, and behind a tab bar controller's page")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    clear = "its own, with a view of the app's clear, with none clear, named clear, red red"
    kept = "its own, with a view of the app's its own, with none its own, named its own, red red"
    for day, want in (("6.1", clear), ("5.1", kept), ("5.1 on an iPad", clear), ("7.0", kept)):
        check(f"built against {day}: a grouped table's ground, and with its background view replaced",
              said.get(f"a grouped table's ground, {day}"), want)
    check("...the launcher's own is as UIKit has it",
          said.get("the launcher's grouped table with a view of its own"), "its own")
    check("a plain table is white by its own word before iOS 7, which a popover leaves it",
          [said.get(f"a plain table's ground, {day}") for day in ("5.1", "6.1", "7.0")],
          ["white, said outright"] * 2 + ["UIKit's"])
    check("a guest's tab bar controller's view has no ground, the launcher's has UIKit's",
          (said.get("a guest's tab bar controller"), said.get("the launcher's tab bar controller")),
          ("none", "its own"))


@tier("mac")
def check_a_tab_bar_controller_of_the_era_chooses_as_it_appears() -> None:
    """Linked before 5.0, a tab bar controller loads its first page as it appears, not as it is given its pages.

    Measured on an iPhone of iOS 9 (tools/devprobe, fw.whenloaded.*). A board game
    made its six pages, handed them over and then told each which menu it was of;
    today's UIKit had loaded the first within the call, whose page read the menu
    it had not been told and ended the game.
    Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\na tab bar controller of the era chooses its first page as it appears")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    late = "given none--, appeared 0+-, given others 0+-, told the second 1-+"
    at_once = "given 0+-, appeared 0+-, given others 0+-, told the second 1++"
    check("linked against 4.3: nothing is chosen until it appears, and at once from then on",
          said.get("a guest's tab bar controller, 4.3"), late)
    check("...against 5.0: in the call, as today",
          said.get("a guest's tab bar controller, 5.0"), at_once)
    check("...and the launcher's own is UIKit's, whatever the guest's SDK",
          [said.get(f"the launcher's tab bar controller, {day}") for day in ("4.3", "5.0")], [at_once] * 2)


@tier("mac")
def check_a_guests_table_estimates_nothing() -> None:
    """A UITableView of the guest's estimates no heights: nought for the row, the header and the footer.

    An iPhone 5 of iOS 9 answered 0 for -estimatedRowHeight with the app
    linked against every SDK measured (tools/devprobe, fw.uikit.UITableView.plain
    and .grouped), and asked every row's height before it drew; today's UIKit
    answers -1, automatic, and estimates. A table the guest makes is given
    nought for the three, a value it sets afterwards or its archive names is
    its own, and UIKit's own subclasses and the launcher's tables are UIKit's.
    Given nought, the table asks every height before its first cell and its
    content is their sum. Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\na guest's table estimates nothing")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own estimates", said.get("UIKit, a table's estimates"), "-1 -1 -1")
    check("a guest's plain, grouped or bare table estimates nothing",
          [said.get(k) for k in ("a guest's plain table", "...grouped", "...from +new",
                                 "...a table of a class of the guest's, outside a call")],
          ["0 0 0"] * 4)
    check("...a value the guest sets is its own",
          said.get("...whose estimate the guest sets"), "30 0 0")
    check("...and so is one its archive names, the rest nought",
          [said.get(k) for k in ("...read from an archive that names the three",
                                 "...from one that names only the row's", "...from one that names none")],
          ["25 -1 -1", "25 0 0", "0 0 0"])
    check("...UIKit's own subclass and the launcher's are UIKit's",
          (said.get("...of UIKit's own subclass"), said.get("the launcher's table")), ("-1 -1 -1", "-1 -1 -1"))
    check("...and a guest's table asks every height before its first cell, the content their sum",
          (said.get("a guest's table of 30 rows of 50"),
           said.get("the launcher's", "").startswith("not every height asked")),
          ("every height asked before the first cell, content 1500", True))


@tier("mac")
def check_a_guests_text_view_has_the_eras_font_once_it_has_text() -> None:
    """A UITextView of the guest's with text and no font of its own answers Helvetica at 12.

    An iPhone 5 of iOS 9 answered nil for a new text view's font and
    Helvetica 12 once it had text, the app linked against 7.1, 8.4 and 9.0
    (tools/devprobe, fw.uikit.UITextView); today's goes on answering nil. A
    text view the guest holds answers Helvetica 12 where UIKit says nil and it
    has text; a font it was given is its own, and the launcher's is UIKit's.
    Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\na guest's text view has the era's font once it has text")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own with text", said.get("UIKit, a text view's font with text"), "nil")
    check("a guest's: nil with no text, Helvetica 12 with text, its own font where it has one",
          [said.get(k) for k in ("a guest's text view with no text", "...with text", "...with a font of its own")],
          ["nil", "Helvetica 12", "Courier 15"])
    check("...and the launcher's is UIKit's", said.get("the launcher's text view with text"), "nil")


# local: it holds what this Mac's own UIKit (Mac Catalyst) answers, which moves with the macOS release:
# macOS 27's answers differ.
@tier("local")
def check_a_guests_bar_is_measured_on_the_told_screen() -> None:
    """A search bar or tab bar of the guest's put nowhere is the told screen's width, a tab bar without the host's inset.

    UIKit sizes a bar with no superview from the host's display: on an iPhone
    5 of iOS 9 a search bar's -sizeToFit came out 320 across and a tab bar
    320x49, a tab bar controller's bar 0,519 320x49 (tools/devprobe,
    fw.uikit.UISearchBar, UITabBar, UITabBarController); here they were 402,
    402x83 (34 of it the simulator's home indicator) and 0,791 402x83. Such a
    bar of the guest's is answered the told screen's width where UIKit
    answered the host's, a tab bar its height less the host's bottom inset,
    and the bar of a tab bar controller whose view the bridge brings to the
    told screen is moved to its new bottom. A bar in a view is UIKit's, and so
    are the launcher's. What else the bar is -- the height today's UIKit gives
    it -- is UIKit's. Run on Mac Catalyst (where the display has no inset at
    the bottom, so the inset is checked on the rule alone): see
    _era_uikit_answers.
    """
    print("\na guest's bar is measured on the told screen")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own search bar and tab bar put nowhere are the host's width",
          (said.get("UIKit, a search bar's -sizeToFit"), said.get("UIKit, a tab bar's -sizeThatFits")),
          ("the host's width", "the host's width"))
    check("a guest's search bar put nowhere is the told screen's width, and one in a view the view's",
          [said.get(k) for k in ("a guest's search bar put nowhere, -sizeToFit", "...in a view 250 across",
                                 "...told a screen 568 across")],
          ["320 across", "250 across", "568 across"])
    check("...a guest's tab bar the told width at UIKit's height (no inset here)",
          said.get("a guest's tab bar put nowhere"), "320 across, UIKit's height")
    check("...the launcher's are UIKit's",
          (said.get("the launcher's search bar, -sizeToFit"), said.get("the launcher's tab bar"),
           said.get("the launcher's tab bar controller's bar")),
          ("the host's width across",) * 3)
    check("the rule: the told width for the display's or the scene's, the host's bottom inset off a tab "
          "bar's height, nothing for a bar that is somewhere",
          [said.get(k) for k in ("402x83 from a display 402 across with 34 at the bottom, told 320",
                                 "...a search bar's 402x64, the inset not its", "...a bar that is somewhere",
                                 "...a width that is not the display's",
                                 "...the scene's width on a tablet beside another app, told 768")],
          ["320x49", "320x64", "402x83", "300x49", "768x50"])
    check("a guest's tab bar controller lays its bar the told width along the bottom, and in its view "
          "brought to 320x568 the bar is at its new bottom",
          (said.get("a guest's tab bar controller's bar as made"),
           said.get("...in its view brought to 320x568")),
          ("320 across, along the bottom yes", "x 0, 320 across, bottom 568"))
    check("...a bar along the old bottom moves to the new, one across the old width takes the new, "
          "one the guest put elsewhere stays",
          [said.get(k) for k in ("a bar laid along a 402x874 view's bottom, the view brought to 320x568",
                                 "...one across its width", "...one the guest put elsewhere")],
          ["0,519 320x49", "0,485 320x83", "0,0 320x49"])
    src = read_source("core/src/bridge/objc_bridge.mm")
    fit = _part(src, "void ObjCBridge::fitControllerView(void* receiver) {")
    check("...which fitControllerView does for a tab bar controller's view it brings to the told screen",
          ("if ([(id)receiver isKindOfClass:[UITabBarController class]]) {" in fit,
           "tabBarInAFittedView(was, have, CGSizeMake(want_w, want_h));" in fit),
          (True, True))


@tier("mac")
def check_a_guests_controllers_keep_their_bars_across_the_top_and_bottom() -> None:
    """Every controller the guest holds turns iOS 27.1's vertical bar off; the launcher's keep it.

    iOS 27.1 can put a window's bars -- the tab bar, and the navigation and
    tool bars' items -- in a vertical bar down one edge of a device that has
    one (UIVerticalBarEdge.h), and the launcher, linked against that SDK, is
    opted in. The SDK's way out is -preferredVerticalBarBehavior answering
    UIVerticalBarBehaviorDisabled, asked of the window's root or the nearest
    presentation and on through -childViewControllerForPreferredVerticalBarBehavior,
    which a navigation controller answers with its top child and a tab bar
    controller with its selected one, to the first that answers no child
    (UIViewController.h). Every controller the guest holds -- a plain one, a
    navigation or tab bar controller, one of its own classes -- answers
    Disabled and no child, so a chain that reaches one stops there with
    Disabled; the launcher's answer as UIKit does. This Mac's UIKit is older
    than 27.1, so the methods are stood in as the header documents them
    before the hook goes on, and the hook goes on only where UIKit has them.
    Run on Mac Catalyst: see _era_uikit_answers.
    """
    print("\na guest's controllers keep their bars across the top and bottom")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    print(f"  (this Mac's UIKit has the vertical bar: {said.get('UIKit has the vertical bar')})")
    check("a guest's tab bar, navigation and plain controller, and one of each of its own classes: "
          "Disabled, no child",
          [said.get(k) for k in ("the vertical bar, a guest's tab bar controller",
                                 "...a guest's navigation controller", "...a guest's plain controller",
                                 "...of a controller class of the guest's",
                                 "...of a tab bar controller class of the guest's",
                                 "...of a navigation controller class of the guest's")],
          ["1 no child"] * 6)
    check("...the launcher's answer as UIKit does: the containers their child, the plain one no child",
          [said.get(k) for k in ("...the launcher's tab bar controller",
                                 "...the launcher's navigation controller",
                                 "...the launcher's plain controller")],
          ["0 its child", "0 its child", "0 no child"])
    check("...walked as the system walks it, a chain that reaches a guest's controller ends Disabled, "
          "and one of the launcher's alone as UIKit decides",
          said.get("...a chain from a launcher's tab bar controller to a guest's child"),
          "1, from a guest's navigation controller: 1, all the launcher's: 0")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hook = _part(src, "static void installGuestBarsAcrossTheTopAndBottom(void) {")
    check("...on UIViewController's methods and the containers' own, read before any is replaced, "
          "where UIKit has them, for what the guest holds",
          ("Class const base = [UIViewController class];" in hook,
           "if (!base_behavior || !base_child) return;" in hook,
           '"UINavigationController", "UITabBarController"' in hook,
           "if (b != base_behavior || k != base_child) hooked.push_back({c, b, k});" in hook,
           hook.count("if (theGuestHolds(self))") == 2,
           "static const NSInteger kDisabled = 1;  // UIVerticalBarBehaviorDisabled" in hook),
          (True, True, True, True, True, True))
    header = Path(subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True,
                                 text=True).stdout.strip()) / \
        "System/Library/Frameworks/UIKit.framework/Headers/UIViewController.h"
    if header.exists():
        text = header.read_text()
        enum = text[text.find("typedef NS_ENUM(NSInteger, UIVerticalBarBehavior)"):]
        check("...and Disabled is the enum's second value in the SDK's header",
              re.findall(r"^\s+(UIVerticalBarBehavior\w+),", enum[:enum.find("}")], re.M),
              ["UIVerticalBarBehaviorAutomatic", "UIVerticalBarBehaviorDisabled"])
    else:
        print("  \033[33mskip\033[0m no iOS SDK of 27.1 or later to read UIVerticalBarBehavior from")


@tier("mac")
def check_the_proximity_sensor_reads_back_what_the_guest_set() -> None:
    """-proximityMonitoringEnabled answers what the guest set in its session, while it is told it is a phone.

    An iPhone 5 of iOS 9 read YES back after YES was set (tools/devprobe,
    fw.device.UIDevice.proximity, every SDK); a simulator has no sensor and
    read NO. What the guest sets is kept for its session and answered while
    it is told it is a phone; an iPad had none, and is answered by the host,
    as are the next session and the launcher's own setting. Run on Mac
    Catalyst: see _era_uikit_answers.
    """
    print("\nthe proximity sensor reads back what the guest set")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit's own reads NO", said.get("UIKit, proximity after YES"), "0")
    check("set YES by the guest reads YES, in its call and out of it",
          (said.get("proximity, set YES by the guest"), said.get("...read outside its call")), ("1", "1"))
    check("...told an iPad, in the next session, and set by the launcher: the host's",
          [said.get(k) for k in ("...told an iPad", "...the next session", "...set YES by the launcher")],
          ["0", "0", "0"])


@tier("mac")
def check_the_fixed_coordinate_space_is_the_told_screen_upright() -> None:
    """-[UIScreen fixedCoordinateSpace] is the told screen upright, and converts by the way the guest is told it is turned.

    An iPhone 5 of iOS 9 said 0,0 320x568 for its bounds (tools/devprobe,
    fw.device.UIScreen); UIKit's own answered the host's display, 0,0 402x874.
    The guest is handed a stand-in (Ios32FixedCoordinateSpace) whose bounds
    are the told screen with the short side across, and which turns a point
    or a rectangle between itself and the screen -- or a view, measured in
    its window -- a quarter round one way or the other for the two
    landscapes, half round upside down. UIView's own conversions ask it where
    it is the other space, as UIKit's do not; the host's own fixed space is
    UIKit's. Its name is the one iOS 9 gave UIKit's. Run on Mac Catalyst: see
    _era_uikit_answers.
    """
    print("\nthe fixed coordinate space is the told screen upright")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("told 320x568 upright: those bounds and the screen's own points; upside down, turned half round",
          (said.get("fixed, told 320x568 upright"), said.get("...upside down")),
          ("bounds 0,0 320x568, 10,20 of the screen is 10,20", "10,20 is 310,548"))
    check("told 568x320 with the home button on the right: the upright bounds, the corners and a point "
          "turned a quarter round, and back",
          (said.get("fixed, told 568x320 home right"), said.get("...the screen's 0,0 100x50")),
          ("bounds 0,0 320x568, 0,0 is 320,0, 568,320 is 0,568, 10,20 is 300,10, back 10,20", "270,0 50x100"))
    check("...with it on the left, the other quarter",
          said.get("fixed, told 568x320 home left"), "0,0 is 0,568, 568,320 is 320,0, 10,20 is 20,558, back 10,20")
    check("a view's point and rectangle to it and back, through UIView's own conversions; the screen's "
          "own conversion asks it; the host's own fixed space is UIKit's",
          (said.get("...a view's 10,20 to it"), said.get("...the screen's own 0,0 to it"),
           said.get("...a view's 10,20 to the host's own")),
          ("294,15, and back: 10,20, its 0,0 10x10: 304,5 10x10", "320,0", "15,26"))
    check("...and with no screen told, the host's", said.get("fixed, no screen told"), "the host's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = _part(src, 'strcmp(sel_name, "fixedCoordinateSpace") == 0', "return result;")
    check("the guest's -fixedCoordinateSpace is answered with it, where a screen is told, of a UIScreen, "
          "but under IOS32_ERA_UIKIT=0",
          ("screenOverride() &&" in arm, "eraUIKitWanted() &&" in arm, 'objc_getClass("UIScreen")' in arm,
           "returnToGuest(interpreter, handleFor((void*)fixed));" in arm,
           "[[Ios32FixedCoordinateSpace alloc] init]" in arm),
          (True, True, True, True, True))
    check("...and its name is UIKit's of iOS 9",
          '{"Ios32FixedCoordinateSpace", "_UIScreenFixedCoordinateSpace"},' in src, True)


@tier("mac")
def check_the_application_answers_with_the_guests_orientations_and_uikits_name() -> None:
    """-supportedInterfaceOrientationsForWindow: is the guest's plist's or delegate's, and the launcher's application is named UIApplication.

    An iPhone 5 of iOS 9 said 2 for the app's own portrait-only plist, and
    "UIApplication" for the application's class (tools/devprobe,
    fw.device.UIApplication); UIKit answered the launcher's 30, and SwiftUI's
    mangled subclass. The application's answer is the guest delegate's
    -application:supportedInterfaceOrientationsForWindow: where it has one,
    else what its plist names (read as every reader of the key reads it),
    else all on an iPad and all but upside down on a phone, as UIKit's header
    says; and the launcher's application class, the one +sharedApplication
    hands a guest with none of its own, and a class observed under it, are
    told by UIApplication's name. Run on Mac Catalyst and read: see
    _era_uikit_answers.
    """
    print("\nthe application answers with the guest's orientations and UIKit's name")
    error, answers = _era_uikit_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")
    check("a plist's orientations as a mask: portrait 2, all four 30, the landscapes 24, none 0",
          said.get("plist, portrait"),
          "2; all four: 30; the landscapes: 24; none: 0; nothing that is one: 0")
    check("the host's application class, and one observed under it, are named UIApplication; "
          "UIApplication itself, a guest's and a host that is UIApplication's own are not renamed",
          said.get("the host's application class named as UIApplication's"),
          "1, observed: 1, UIApplication itself: 0, a guest's: 0, a plain UIApplication host: 0")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = _part(src, 'strcmp(sel_name, "supportedInterfaceOrientationsForWindow:") == 0', "return result;")
    check("the arm: a guest application class's own method first, then the delegate's outside the "
          "section, then the plist, then the idiom's",
          ("!guestImplements((void*)receiver, sel_name)" in arm,
           '"application:supportedInterfaceOrientationsForWindow:"' in arm,
           "const HostCall out(*this);" in arm,
           "plistOrientationMask((NSDictionary*)guestInfoDictionary());" in arm,
           "if (!mask) mask = guestIsPad() ? 0x1eu : 0x1au;" in arm),
          (True, True, True, True, True))
    name = _part(src, "std::string ObjCBridge::guestVisibleClassName(void* cls) const {")
    check("guestVisibleClassName tells the launcher's application by UIApplication's name, with the era's "
          "names", ("if (namesTheHostsApplication(cls, g_hosts_application_class.load(" in name,
                    'return "UIApplication";' in name),
          (True, True))


# local: it holds what this Mac's own UIKit (Mac Catalyst) answers, which moves with the macOS release:
# macOS 27's answers differ.
@tier("local")
def check_a_guests_tab_bar_pictures_fit_in_the_bar() -> None:
    """A guest's tab bar item that UIKit cannot fit is laid out as the era did: the picture, the title right under it.

    UIKit draws a tab bar item's picture at its own size and never smaller.
    Today's floating bar (iOS 26 and later) centres it 20 points below the
    top of a button in a capsule 21 points shorter than the bar, which clips,
    with the title's line on the button's bottom: in a phone's 83-point bar a
    picture taller than 28 points runs into its title, and in a shorter bar
    the capsule cuts the picture and the title. The button of the era's design
    put a 35x35 picture and a title right under it in the 49 points of the bar.
    A guest's bar is read once UIKit has laid it out, and an item whose picture
    is not seen whole or runs into its title is laid out again: the picture,
    as large as the room leaves and no larger than its own, with its title
    right under it, the two a block in the middle of what is seen of the item's
    button, its proportions, scale and rendering mode kept. An item UIKit fits
    is left as it is, and the launcher's bars are UIKit's. Run on Mac
    Catalyst's UIKit with a phone's traits, the pictures measured by their
    pixels: see _tab_picture_answers.
    """
    print("\na guest's tab bar's pictures fit in the bar, their titles right under them")
    error, answers = _tab_picture_answers()
    said = dict(answers)
    check("the hooks build and run with Mac Catalyst's UIKit", error, "")

    def drawn(key: str) -> str:
        return said.get(key, "").split("; ")[0]

    def fits(key: str) -> tuple[bool, bool]:
        line = drawn(key)
        return ("inside yes" in line, "clear of its title yes" in line)

    def image(key: str) -> str:
        line = said.get(key, "")
        return line.split("; image ")[1] if "; image " in line else ""

    def seen(key: str) -> tuple[float, float]:
        m = re.search(r"picture [-\d.]+,[-\d.]+ ([\d.]+)x([\d.]+)", drawn(key))
        return (round(float(m.group(1))), round(float(m.group(2)))) if m else (0, 0)

    def tight(key: str) -> bool:
        m = re.search(r"gap (-?[\d.]+)", drawn(key))
        return bool(m) and abs(float(m.group(1))) <= 0.5

    kinds = ("35x35 titled", "30x30 titled", "25x25 titled", "35x35 with no title", "60x30 titled")
    check("UIKit draws the launcher's 35x35 picture at its own size and into its title in a phone's 83-point "
          "bar, and out of the capsule in a 54- and a 49-point one",
          (image("the launcher's tab bar 320x83, 35x35 titled"),
           "clear of its title no" in drawn("the launcher's tab bar 320x83, 35x35 titled"),
           "inside no" in drawn("the launcher's tab bar 320x54, 35x35 titled"),
           "inside no" in drawn("the launcher's tab bar 320x49, 35x35 titled")),
          ("35x35@2 mode 2", True, True, True))
    check("a guest's pictures are seen whole and clear of their titles, in an 83-, a 54- and a 49-point bar",
          [fits(f"a guest's tab bar 320x{h}, {k}") for h in (83, 54, 49) for k in kinds],
          [(True, True)] * (3 * len(kinds)))
    check("...each titled one UIKit could not fit has its title right under its picture",
          [tight(f"a guest's tab bar 320x{h}, {k}") for h in (83, 54, 49)
           for k in ("35x35 titled", "30x30 titled", "60x30 titled")] +
          [tight(f"a guest's tab bar 320x{h}, 25x25 titled") for h in (54, 49)],
          [True] * 11)
    check("...in an 83-point bar the pictures keep their own size, scale and rendering mode, and a 25x25 "
          "UIKit fits, and a 35x35 with no title, are as UIKit laid them out",
          ([seen(f"a guest's tab bar 320x83, {k}") for k in kinds],
           [image(f"a guest's tab bar 320x83, {k}").split("@")[1] if "@" in image(f"a guest's tab bar 320x83, {k}")
            else "" for k in kinds],
           image("a guest's tab bar 320x83, 25x25 titled"), image("a guest's tab bar 320x83, 35x35 with no title"),
           drawn("a guest's tab bar 320x83, 25x25 titled") ==
               drawn("the launcher's tab bar 320x83, 25x25 titled")),
          ([(35, 35), (30, 30), (25, 25), (35, 35), (60, 30)],
           ["2 mode 2", "3 mode 1", "2 mode 0", "2 mode 0", "2 mode 0"],
           "25x25@2 mode 0", "35x35@2 mode 0", True))
    check("...a bar shorter than UIKit's has its capsule given the bar's height, a phone's 83-point bar and the "
          "launcher's keep theirs",
          ([said.get(f"a guest's tab bar 320x{h}'s capsule") for h in (83, 54, 49)],
           [said.get(f"the launcher's tab bar 320x{h}'s capsule") for h in (83, 54, 49)]),
          (["21,0 278x62", "21,0 278x54", "21,0 278x49"], ["21,0 278x62", "21,0 278x33", "21,0 278x28"]))
    check("...and once laid out, a guest's bar asks for no layout more, the capsule given its height or not",
          [said.get(f"a guest's tab bar 320x{h} laid out again once settled") for h in (83, 54, 49)],
          ["0 times"] * 3)
    check("...in it, a 35x35 under a title is drawn at 31 in a 54-point bar and 26 in a 49-point one, and one "
          "with no title keeps its 35",
          ([seen(f"a guest's tab bar 320x{h}, 35x35 titled") for h in (54, 49)],
           [seen(f"a guest's tab bar 320x{h}, 35x35 with no title") for h in (54, 49)]),
          ([(31, 31), (26, 26)], [(35, 35), (35, 35)]))
    check("...an item with a picture of its own for the chosen state has both fitted, chosen or not",
          [(fits(k), tight(k), said.get(k, "").split("; image ")[-1])
           for k in ("a guest's item with a picture for each state, chosen",
                     "...the item with a picture for each state, not chosen")],
          [((True, True), True, "35x36@2 mode 1, selected 39x40@2 mode 1")] * 2)
    check("...one whose chosen state follows its picture still follows it, and one with imageInsets fits",
          (fits("a guest's item whose chosen state follows its picture"),
           said.get("a guest's item whose chosen state follows its picture", "").endswith("still follows: yes"),
           fits("a guest's item with imageInsets 6,0,-6,0")),
          ((True, True), True, (True, True)))
    check("...a bar made in a call of the guest's, of a class of the guest's, or of a tab bar controller the "
          "guest holds is the guest's",
          [(fits(k), tight(k)) for k in ("a tab bar made in a call of the guest's, 35x35 titled",
                                         "a tab bar of a class of the guest's, 35x35 titled",
                                         "the bar of a tab bar controller the guest holds, 35x35 titled")],
          [((True, True), True)] * 3)
    check("...a bar made another size has its item laid out again from its own picture, and a picture the "
          "guest gives afterwards is laid out as its own",
          (seen("...made 320x83"), fits("...made 320x83"), tight("...made 320x83"),
           seen("...given a picture of 44x44"), fits("...given a picture of 44x44"),
           tight("...given a picture of 44x44")),
          ((35, 35), (True, True), True, (39, 39), (True, True), True))


@tier("mac")
def check_the_room_for_a_tab_picture_is_read_from_uikits_layout() -> None:
    """The room a guest's tab item is laid out in is read from where UIKit laid it out, after it has.

    A stacked item is laid out again as a block (tabBlockIn): the picture as
    tall as what is seen of the button leaves above the title, a point inside
    its edges, never taller than its own nor wider than the room, the title at
    its foot, the block in the middle. A title beside the picture keeps the
    rule that draws the picture down where UIKit put it (tabPictureFactor): a
    stacked item of today's phone bar there is 0.8 of a 35x35, the era's
    button's 33 of 35, an inline title limits it across, and a centre outside
    the room is left alone. The hook runs after UITabBar's own
    -layoutSubviews, for a bar marked as the guest's as it was made, one the
    guest holds or whose delegate it holds, of a class of its own, or in a
    window the guest has shown. Read from the source, and the rules run on Mac
    Catalyst.
    """
    print("\nthe room for a tab picture is read from UIKit's layout")
    error, answers = _tab_picture_answers()
    said = dict(answers)
    check("a button shaped as iOS 27.3 makes one has its title found in the view that holds it, as tall as "
          "it would be",
          said.get("a button shaped as iOS 27.3's"),
          "picture 42.5,-8 35x35, title 46,25 28x4, 13 tall unsqueezed, a label found")
    check("the block of a 35x35 picture and a 13-point title: in a phone's button, in a button 25 and 20 "
          "points tall, with no title, one 60 across in 50, and in a button too short for anything",
          said.get("block"),
          "a 35x35 under a title 13 tall in a phone's button 4..58: 7+35 title 42; in a button 4..29: 5+10 title "
          "15; in a button 4..24: 5+5 title 10; no title, 4..29: 5+23 title 28; one 60 across in 50: 12+25 title "
          "37; nothing fits: 0+0 title 0")
    check("the room for a 35x35 picture where UIKit put it (the inline title's rule): a stacked item in a "
          "phone's bar, the era's button, no title, a title beside, a title above in a capsule of 28, a centre "
          "outside",
          said.get("room"),
          "a stacked item in a phone's bar: 0.8; the era's button: 0.942857; no title: 1; a title beside: "
          "0.714286; a title above, in a capsule of 28: 0.228571; a centre outside: 1")
    src = read_source("core/src/bridge/objc_bridge.mm")
    era = _part(src, "static void installEraUIKitDefaults(void) {")
    check("installEraUIKitDefaults marks a tab bar made for the guest and fits its pictures after UIKit's "
          "own layout",
          ("markAGuestsTabBar(made);" in era, "SEL const lay_out = @selector(layoutSubviews);" in era,
           "((void (*)(id, SEL))tab_lays_out)(self, lay_out);\n                fitGuestTabPictures(self);" in era),
          (True, True, True))
    guests = _part(src, "static bool aGuestsTabBar(UITabBar* bar) {")
    check("a bar is the guest's by its mark, a hold on it or its delegate, its class or a window the guest "
          "has shown",
          ("ofTheClassOrTheGuests(bar, [UITabBar class])" in guests,
           "objc_getAssociatedObject(bar, &g_guests_tab_bar) || theGuestHolds(bar)" in guests,
           "owner && theGuestHolds(owner)" in guests, "b->guestWindows()" in guests),
          (True, True, True, True))
    session = read_source("core/include/ios32/objc_bridge/binding_session.h")
    check("the session lists the windows the guest has shown, as the stand-in session does",
          "const std::vector<void*>& guestWindows() const { return guest_windows_; }" in session, True)
    check("docs/debugging.md names the line that says what was drawn down",
          "`IOS32_BARWATCH=1`" in read_source("docs/debugging.md") and "(`fitGuestTabPictures`)" in
          read_source("docs/debugging.md"), True)


_APPEARANCE_DRIVER = r"""// Written by tests/checks/objc_standins.py, _appearance_window_answers: where
// UIKit applies the setters a guest's session records on the appearance
// proxies, with the bridge's own keeping of its source to the guest's windows
// (class_lookup_appearance_shutdown.mm) cut in where the bridge has it. Mac
// Catalyst makes no window outside an application, so a view standing for a
// window is the root of each tree, and the setters are applied to each view
// as UIKit applies them when a view comes into a window: in that window.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <string>
#include <vector>

//@@KEPT@@

static Class A;
static void applyIn(UIView* v, id window) {
    ((void (*)(id, SEL, id, id))objc_msgSend)(A, sel_registerName("_applyInvocationsTo:window:"), v, window);
    for (UIView* s in v.subviews) applyIn(s, window);
}
static UIImage* square(CGFloat side) {
    UIGraphicsImageRendererFormat* f = [UIGraphicsImageRendererFormat preferredFormat];
    f.scale = 2;
    UIGraphicsImageRenderer* r = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:f] autorelease];
    return [r imageWithActions:^(UIGraphicsImageRendererContext*) {
        [[UIColor blueColor] setFill];
        UIRectFill(CGRectMake(0, 0, side, side));
    }];
}
static UITabBar* barIn(UIView* window) {
    UITabBar* bar = [[UITabBar alloc] initWithFrame:CGRectMake(0, 485, 320, 83)];
    [window addSubview:bar];
    bar.items = @[ [[UITabBarItem alloc] initWithTitle:@"One" image:square(25) tag:0],
                   [[UITabBarItem alloc] initWithTitle:@"Two" image:square(25) tag:1] ];
    bar.selectedItem = bar.items.firstObject;
    [window layoutIfNeeded];
    return bar;
}
static UINavigationBar* navigationBarIn(UIView* window) {
    UINavigationBar* bar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    [window addSubview:bar];
    return bar;
}
@interface BarHolder : UIView
@end
@implementation BarHolder
- (void)layoutSubviews {
    [super layoutSubviews];
    for (UIView* v in self.subviews) {
        if (![v isKindOfClass:[UITabBar class]]) continue;
        const CGSize fits = [v sizeThatFits:CGSizeMake(self.bounds.size.width, 0)];
        v.frame = CGRectMake(0, self.bounds.size.height - fits.height, self.bounds.size.width, fits.height);
    }
}
@end
static std::string rc(CGRect r) {
    char b[96];
    snprintf(b, sizeof b, "%g,%g %gx%g", r.origin.x, r.origin.y, r.size.width, r.size.height);
    return b;
}
// Setters UIKit's tree holds under `source`, as the bridge counts them.
static unsigned heldUnder(id node, NSString* source, int depth) {
    if (!node || depth > 16) return 0;
    if ([node isKindOfClass:A]) {
        NSMapTable* from = object_getIvar(node, class_getInstanceVariable(A, "_invocationSources"));
        unsigned n = 0;
        if ([from isKindOfClass:[NSMapTable class]])
            for (id i in from) n += [source isEqual:[from objectForKey:i]] ? 1 : 0;
        return n;
    }
    if (![node isKindOfClass:[NSMapTable class]]) return 0;
    unsigned n = 0;
    for (id k in (NSMapTable*)node) n += heldUnder([(NSMapTable*)node objectForKey:k], source, depth + 1);
    return n;
}
static std::string itemSaid(UITabBarItem* item) {
    UIFont* f = [item titleTextAttributesForState:UIControlStateNormal][NSFontAttributeName];
    char b[96];
    snprintf(b, sizeof b, "offset %g, font %s", item.titlePositionAdjustment.vertical,
             f ? [NSString stringWithFormat:@"%g", f.pointSize].UTF8String : "UIKit's");
    return b;
}
static std::string proxySaid(void) {
    UIFont* f = [[UITabBarItem appearance] titleTextAttributesForState:UIControlStateNormal][NSFontAttributeName];
    char b[96];
    snprintf(b, sizeof b, "offset %g, font %s", [[UITabBarItem appearance] titlePositionAdjustment].vertical,
             f ? [NSString stringWithFormat:@"%g", f.pointSize].UTF8String : "none");
    return b;
}
static std::string said(UITabBar* tabs, UINavigationBar* nav) {
    std::string out = [tabs.tintColor isEqual:[UIColor orangeColor]] ? "tint the guest's" : "tint UIKit's";
    out += tabs.backgroundImage ? ", background the guest's" : ", no background";
    out += [nav.barTintColor isEqual:[UIColor greenColor]] ? ", navigation bar the guest's" : ", navigation bar UIKit's";
    return out;
}

int main() {
    @autoreleasepool {
        A = objc_getClass("_UIAppearance");
        UIView* launchers = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        UITabBar* launcher_tabs = barIn(launchers);
        UINavigationBar* launcher_nav = navigationBarIn(launchers);
        // And a bar of the launcher's laid along the foot of a view that sizes
        // it by its -sizeThatFits:, as a tab bar controller's container does
        // (Mac Catalyst's own controller lays its bar out as a tablet's).
        BarHolder* holder = [[BarHolder alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        [launchers addSubview:holder];
        UITabBar* held_bar = [[UITabBar alloc] initWithFrame:CGRectZero];
        held_bar.items = @[ [[UITabBarItem alloc] initWithTitle:@"Apps" image:square(25) tag:0],
                            [[UITabBarItem alloc] initWithTitle:@"Settings" image:square(25) tag:1] ];
        held_bar.selectedItem = held_bar.items.firstObject;
        [holder addSubview:held_bar];
        [holder layoutIfNeeded];
        [held_bar layoutIfNeeded];
        const CGRect held_bar_before = held_bar.frame;
        // The session's source, as beginGuestAppearance makes it.
        NSString* source = @"ios32 session 7";
        ((void (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_setCurrentAppearanceSource:"), source);
        id placeholder = nil;
        std::vector<void*> windows;
        NSArray* noted = nil;
#ifdef IOS32_APPEARANCE_WINDOWS
        placeholder = appearanceSourceKeptToWindows(A, source);
#endif
#ifdef IOS32_APPEARANCE_AFRESH
        barItemAppearancesAfresh(nil);
        noted = tabBarLooksIn(@[ launchers ]);
#endif
        printf("the source kept to windows: %s\n", placeholder ? "yes" : "no");
        // The guest's setters, and its window with a bar in it before the
        // window is adopted.
        [[UITabBar appearance] setTintColor:[UIColor orangeColor]];
        [[UITabBar appearance] setBackgroundImage:square(4)];
        [[UINavigationBar appearance] setBarTintColor:[UIColor greenColor]];
        [[UITabBarItem appearance] setTitleTextAttributes:@{NSFontAttributeName : [UIFont systemFontOfSize:6]}
                                                 forState:UIControlStateNormal];
        UIView* guests = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        UITabBar* guest_tabs = barIn(guests);
        UINavigationBar* guest_nav = navigationBarIn(guests);
        applyIn(guests, guests);
        printf("the guest's bars, in its window before it was adopted: %s\n", said(guest_tabs, guest_nav).c_str());
#ifdef IOS32_APPEARANCE_WINDOWS
        windows.push_back(guests);
        appearanceSourceAlsoIn(A, source, guests);
#endif
        const BOOL invalid = ((BOOL (*)(id, SEL))objc_msgSend)(guest_tabs, sel_registerName("_appearanceIsInvalid"));
        printf("the guest's tab bar told to apply its appearance again: %s\n", invalid ? "yes" : "no");
        applyIn(guests, guests);
        printf("the guest's bars, in its adopted window: %s\n", said(guest_tabs, guest_nav).c_str());
        // The launcher's, applied again in its own window while the guest runs
        // (its traits changed, it came back), and one in no window.
        applyIn(launchers, launchers);
        printf("the launcher's bars, in its window during the session: %s\n",
               said(launcher_tabs, launcher_nav).c_str());
        UIView* none = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
        UITabBar* loose_tabs = barIn(none);
        UINavigationBar* loose_nav = navigationBarIn(none);
        applyIn(none, nil);
        printf("bars in no window during the session: %s\n", said(loose_tabs, loose_nav).c_str());
        // What UIKit could have given the launcher's bar by another way than
        // the application in a window: its tint, and its first item's title
        // offset and font.
        launcher_tabs.tintColor = [UIColor orangeColor];
        UITabBarItem* first = launcher_tabs.items.firstObject;
        first.titlePositionAdjustment = UIOffsetMake(0, 12);
        [first setTitleTextAttributes:@{NSFontAttributeName : [UIFont systemFontOfSize:6]} forState:UIControlStateNormal];
        // A category of the guest's on -[UITabBar sizeThatFits:], which is
        // the process's: the launcher's controller lays its bar out by it.
        SEL const fits = @selector(sizeThatFits:);
        Method const fits_method = class_getInstanceMethod([UITabBar class], fits);
        IMP const uikits_fits = method_getImplementation(fits_method);
        method_setImplementation(fits_method, imp_implementationWithBlock(^CGSize(UITabBar* self, CGSize size) {
            const CGSize was = ((CGSize (*)(id, SEL, CGSize))uikits_fits)(self, fits, size);
            return CGSizeMake(was.width, 30);
        }));
        [holder setNeedsLayout];
        [holder layoutIfNeeded];
        printf("the launcher's bar in its container during the session: %s, before it %s\n",
               rc(held_bar.frame).c_str(), rc(held_bar_before).c_str());
        // The end, as endGuestAppearance has it.
        ((void (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_removeInvocationsForSource:"), source);
        ((void (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_setCurrentAppearanceSource:"), nil);
        std::string put_back = "nothing";
#ifdef IOS32_APPEARANCE_WINDOWS
        appearanceSourceLetGo(A, source, placeholder, windows);
#endif
        // The category put back, as shutdown puts it back before
        // putLauncherTabBarsBack.
        method_setImplementation(fits_method, uikits_fits);
#ifdef IOS32_APPEARANCE_AFRESH
        barItemAppearancesAfresh(source);
        put_back = tabBarLooksPutBack(noted).UTF8String;
#endif
        printf("the launcher's bar in its container after the session: %s\n",
               CGRectEqualToRect(held_bar.frame, held_bar_before) ? "as before it"
                                                                         : rc(held_bar.frame).c_str());
        printf("the launcher's tab bar after the session: tint %s, first item %s\n",
               [launcher_tabs.tintColor isEqual:[UIColor orangeColor]] ? "the guest's" : "UIKit's",
               itemSaid(first).c_str());
        printf("what was put back: %s\n", put_back.c_str());
        applyIn(launchers, launchers);
        printf("the launcher's bars, in its window after the session: %s\n", said(launcher_tabs, launcher_nav).c_str());
        id left = ((id (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_windowsForSource:"), source);
        printf("windows the source still has: %lu\n", (unsigned long)[left count]);
        printf("what UIKit holds after the session: %s\n",
               [((id (*)(id, SEL))objc_msgSend)(A, sel_registerName("recursiveDescription")) UTF8String]);
        // A second session, and a third, each setting UITabBarItem's title
        // offset and font, each taken back as the first was.
        for (int n = 8; n <= 9; ++n) {
            NSString* again = [NSString stringWithFormat:@"ios32 session %d", n];
            ((void (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_setCurrentAppearanceSource:"), again);
#ifdef IOS32_APPEARANCE_AFRESH
            barItemAppearancesAfresh(nil);
#endif
            [[UITabBarItem appearance] setTitlePositionAdjustment:UIOffsetMake(0, n)];
            [[UITabBarItem appearance] setTitleTextAttributes:@{NSFontAttributeName : [UIFont systemFontOfSize:n]}
                                                     forState:UIControlStateNormal];
            id tree = ((id (*)(id, SEL))objc_msgSend)(A, sel_registerName("_rootAppearancesNode"));
            printf("session %d's bar item setters held in UIKit's tree: %u\n", n, heldUnder(tree, again, 0));
            ((void (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_removeInvocationsForSource:"), again);
            ((void (*)(id, SEL, id))objc_msgSend)(A, sel_registerName("_setCurrentAppearanceSource:"), nil);
#ifdef IOS32_APPEARANCE_AFRESH
            barItemAppearancesAfresh(again);
#endif
            printf("UITabBarItem's proxy after session %d: %s\n", n, proxySaid().c_str());
        }
    }
    return 0;
}
"""


@functools.lru_cache(maxsize=None)
def _appearance_window_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """Where a guest session's appearance setters are applied, run on Mac Catalyst's UIKit: (error, answers).

    _APPEARANCE_DRIVER, with the bridge's keeping of the session's source to
    the guest's windows cut in from class_lookup_appearance_shutdown.mm where
    the bridge has it; without it, the driver runs the session as the bridge
    did before.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    kept = _part(src, "static id appearanceSourceKeptToWindows(Class a, NSString* source) {",
                 "\n#endif\n")
    driver = _APPEARANCE_DRIVER
    if kept:
        afresh = "#define IOS32_APPEARANCE_AFRESH 1\n" if "static unsigned barItemAppearancesAfresh(" in kept else ""
        driver = driver.replace("//@@KEPT@@", "#define IOS32_APPEARANCE_WINDOWS 1\n" + afresh + kept)
    return _catalyst_run(driver, "appearance_windows")


@tier("mac")
def check_a_guests_appearance_is_applied_in_its_windows_only() -> None:
    """What a guest sets on the appearance proxies is applied in the guest's windows, never in the launcher's.

    Taking the session's source back takes its setters out of UIKit's tree and
    nothing else: a value already applied to a view stays (measured on Mac
    Catalyst, where the launcher's tab bar kept a guest's tint and background
    after the source was gone, and UIKit's own description said nothing was
    held). UIKit applies what it holds whenever a view comes into a window or
    its appearance is invalid, so the launcher's tab bar, in the window behind
    the guest's, came back from an app with that app's tab titles. A source with
    windows (+_addWindow:forSource:) is applied only in them: the session's is
    given a placeholder as it is made and each guest window as it is adopted,
    whose views are told to apply their appearance again, and the end takes the
    windows back. A bar item's proxy keeps the view proxies it sends its setters
    to after the end has dropped them from UIKit's tree, so from the second
    session on what a guest sets on [UITabBarItem appearance] was out of reach
    of any end and its getters answered it for good: the bar item proxies are
    made again as each session begins and ends. And the launcher's tab bars
    are noted as a session begins and put back as it ends, whatever reached
    them. Run on Mac Catalyst's UIKit (_appearance_window_answers), and read
    from the source.
    """
    print("\na guest's appearance is applied in its windows only")
    error, answers = _appearance_window_answers()
    said = dict(answers)
    check("the session builds and runs with Mac Catalyst's UIKit", error, "")
    check("the session's source is kept to windows", said.get("the source kept to windows"), "yes")
    check("the guest's bars have its appearance in its adopted window, and were told to apply it again",
          (said.get("the guest's bars, in its adopted window"),
           said.get("the guest's tab bar told to apply its appearance again")),
          ("tint the guest's, background the guest's, navigation bar the guest's", "yes"))
    check("the launcher's bars have none of it, in its window during the session or after it, nor bars in "
          "no window",
          (said.get("the launcher's bars, in its window during the session"),
           said.get("bars in no window during the session"),
           said.get("the launcher's bars, in its window after the session")),
          ("tint UIKit's, no background, navigation bar UIKit's",) * 3)
    check("the end leaves the source no window and UIKit nothing",
          (said.get("windows the source still has"), said.get("what UIKit holds after the session")),
          ("0", "No appearance invocations have been saved."))
    check("the launcher's tab bar, given a guest's tint, title offset and font another way, is put back as it "
          "was, and the end says what it put back",
          (said.get("the launcher's tab bar after the session"),
           all(w in said.get("what was put back", "") for w in
               ("tintColor", "item 0 titlePositionAdjustment 0.0,12.0",
                "item 0 titleTextAttributes for state 0 (6.0 points)"))),
          ("tint UIKit's, first item offset 0, font UIKit's", True))
    check("the launcher's tab bar, laid out by its container through a guest's -sizeThatFits: while the guest "
          "ran, is laid out again once that is put back, and the end says its titles are as before the session",
          (said.get("the launcher's bar in its container during the session", "").split(", before")[0].endswith("x30"),
           said.get("the launcher's bar in its container after the session"),
           "titles as before the session: 'Apps'" in said.get("what was put back", "")),
          (True, "as before it", True))
    check("a second and a third session's UITabBarItem setters are in UIKit's tree, and the proxy answers none "
          "of them once each has ended",
          ([int(said.get(f"session {n}'s bar item setters held in UIKit's tree", "0")) > 0 for n in (8, 9)],
           [said.get(f"UITabBarItem's proxy after session {n}") for n in (8, 9)]),
          ([True, True], ["offset 0, font none"] * 2))
    src = read_source("core/src/bridge/objc_bridge.mm")
    begin = _part(src, "void ObjCBridge::beginGuestAppearance() {")
    keep = _part(src, "void ObjCBridge::keepGuestAppearanceIn(void* window) {")
    end = _part(src, "void ObjCBridge::endGuestAppearance() {")
    adopt = _part(src, "void ObjCBridge::adoptWindow(void* window) {")
    shutdown = _part(src, "void ObjCBridge::shutdown() {", "\n}\n")
    check("beginGuestAppearance keeps the source to windows, adoptWindow adds each guest window on the main "
          "thread, once, endGuestAppearance takes them back, and the launcher's tab bars are put back after the "
          "methods the guest displaced are",
          ("appearance_placeholder_ = appearanceSourceKeptToWindows(a, (NSString*)appearance_source_);" in begin
               and "barItemAppearancesAfresh(nil);" in begin
               and "appearance_launcher_bars_ = [tabBarLooksIn(launcherWindows(guest_windows_)) retain];" in begin,
           "runOnMainThread(^{\n        keepGuestAppearanceIn(w);\n        adoptWindowOnScreen(w);\n    });" in adopt,
           "appearance_windows_.push_back(window);" in keep and "std::find(appearance_windows_.begin()" in keep,
           "appearanceSourceLetGo(a, ours, (id)appearance_placeholder_, appearance_windows_);" in end and
               end.index('sel_registerName("_removeInvocationsForSource:")') <
               end.index("appearanceSourceLetGo(") < end.index("barItemAppearancesAfresh(ours);") and
               "tabBarLooksPutBack(noted)" in _part(src, "void ObjCBridge::putLauncherTabBarsBack() {") and
               shutdown.index("category_displaced_.clear();") < shutdown.index("session_before_.clear();") <
               shutdown.index("putLauncherTabBarsBack();")),
          (True, True, True, True))


_LAUNCHER_TAB_BAR_DRIVER = r"""// Written by tests/checks/objc_standins.py, _launcher_tab_bar_answers: the
// launcher's tab bar in a UITabBarController, noted and put back by the
// bridge's own tabBarLooksIn and tabBarLooksPutBack
// (class_lookup_appearance_shutdown.mm, cut in) around a session in which a
// guest's -[UITabBar sizeThatFits:] answered 54 for every bar of the process.
// The bar is hidden for the session and shown again as it ends, while the
// guest's answer still stands, as the launcher's TabView does; the view the
// controller is in stands for its window, and is made another size during
// the session where a folded iPhone Duo is opened. A phone's traits, as the
// launcher has them.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

//@@KEPT@@

static bool g_guests = false;
static int g_asked = 0;

// A tab bar controller that lays its bar out at the height it last asked the
// bar for until its view's size or the bar's visibility changes -- as iOS
// 27.3's was seen to on an iPhone Duo, where a layout of its view left the
// launcher's bar at the 54 points a guest had answered and a change of the
// posture put it right. Mac Catalyst's own asks the bar again at every
// layout of its view, so with it alone a layout is all a put back needs.
@interface KeepsItsBarsHeight : UITabBarController
@end
@implementation KeepsItsBarsHeight {
    CGFloat _kept;
    CGSize _for;
    BOOL _again;
}
- (void)setTabBarHidden:(BOOL)hidden animated:(BOOL)animated {
    _again = YES;
    [super setTabBarHidden:hidden animated:animated];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect f = self.tabBar.frame;
    if (_again || _kept <= 0 || !CGSizeEqualToSize(self.view.bounds.size, _for)) {
        _kept = f.size.height;
        _for = self.view.bounds.size;
        _again = NO;
    } else if (std::fabs(f.size.height - _kept) > 0.01) {
        f.origin.y = CGRectGetMaxY(f) - _kept;
        f.size.height = _kept;
        self.tabBar.frame = f;
    }
}
@end

static std::string rc(CGRect r) {
    char b[96];
    snprintf(b, sizeof b, "%g,%g %gx%g", r.origin.x, r.origin.y, r.size.width, r.size.height);
    return b;
}
static UITabBarController* tabsIn(UIView* window, Class cls) {
    UITabBarController* tabs = [cls new];
    NSMutableArray* children = [NSMutableArray array];
    for (NSString* title in @[ @"Apps", @"Settings" ]) {
        UIViewController* vc = [UIViewController new];
        vc.tabBarItem = [[UITabBarItem alloc] initWithTitle:title image:[UIImage systemImageNamed:@"square"] tag:0];
        [children addObject:vc];
    }
    tabs.viewControllers = children;
    tabs.view.frame = window.bounds;
    tabs.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [window addSubview:tabs.view];
    [window layoutIfNeeded];
    return tabs;
}
static void laidOut(UITabBarController* tabs) {
    [tabs.view setNeedsLayout];
    [tabs.view layoutIfNeeded];
}
// UIKit's own frame for a bar of `cls` in a window of `size`, no guest about.
static CGRect uikits(Class cls, CGSize size) {
    UIView* window = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
    UITabBarController* tabs = tabsIn(window, cls);
    laidOut(tabs);
    return tabs.tabBar.frame;
}
static void session(const char* name, Class cls, CGSize from, CGSize to, bool hidden_at_the_end) {
    UIView* window = [[UIView alloc] initWithFrame:CGRectMake(0, 0, from.width, from.height)];
    UITabBarController* tabs = tabsIn(window, cls);
    printf("%s before: %s\n", name, rc(tabs.tabBar.frame).c_str());
    NSArray* noted = [tabBarLooksIn(@[ window ]) retain];
    // The guest's category in place, the bar hidden for the session.
    g_guests = true;
    [tabs setTabBarHidden:YES animated:NO];
    laidOut(tabs);
    window.frame = CGRectMake(0, 0, to.width, to.height);
    [window layoutIfNeeded];
    laidOut(tabs);
    // Shown as the session ends, before it is shut down.
    if (!hidden_at_the_end) [tabs setTabBarHidden:NO animated:NO];
    laidOut(tabs);
    printf("%s during the session: %s\n", name, rc(tabs.tabBar.frame).c_str());
    // The category put back, as shutdown puts it back before
    // putLauncherTabBarsBack, and the bars put back.
    g_guests = false;
    g_asked = 0;
    NSString* put_back = tabBarLooksPutBack(noted);
    printf("%s asked its size by the put back: %d\n", name, g_asked);
    printf("%s after the put back: %s\n", name, rc(tabs.tabBar.frame).c_str());
    printf("%s hidden after the put back: %s\n", name, tabs.isTabBarHidden ? "yes" : "no");
    laidOut(tabs);
    printf("%s laid out again after it: %s\n", name, rc(tabs.tabBar.frame).c_str());
    if (hidden_at_the_end) {
        [tabs setTabBarHidden:NO animated:NO];
        laidOut(tabs);
        printf("%s shown afterwards: %s\n", name, rc(tabs.tabBar.frame).c_str());
    }
    printf("%s UIKit's own at that size: %s\n", name, rc(uikits([UITabBarController class], to)).c_str());
    printf("%s what was put back: %s\n", name, put_back.UTF8String);
}

int main() {
    @autoreleasepool {
        // A phone's traits, as the launcher has them on an iPhone.
        {
            Method m = class_getInstanceMethod([UIView class], @selector(traitCollection));
            IMP const was = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^UITraitCollection*(UIView* self) {
                UITraitCollection* t = ((UITraitCollection * (*)(id, SEL))was)(self, @selector(traitCollection));
                if (t.horizontalSizeClass == UIUserInterfaceSizeClassCompact &&
                    t.verticalSizeClass == UIUserInterfaceSizeClassRegular &&
                    t.userInterfaceIdiom == UIUserInterfaceIdiomPhone)
                    return t;
                return [t traitCollectionByModifyingTraits:^(id<UIMutableTraits> traits) {
                    traits.horizontalSizeClass = UIUserInterfaceSizeClassCompact;
                    traits.verticalSizeClass = UIUserInterfaceSizeClassRegular;
                    traits.userInterfaceIdiom = UIUserInterfaceIdiomPhone;
                }];
            }));
        }
        // The guest's category on -[UITabBar sizeThatFits:], the process's
        // while it is in place, and every question counted.
        SEL const fits = @selector(sizeThatFits:);
        Method const fits_method = class_getInstanceMethod([UITabBar class], fits);
        IMP const uikits_fits = method_getImplementation(fits_method);
        method_setImplementation(fits_method, imp_implementationWithBlock(^CGSize(UITabBar* self, CGSize size) {
            ++g_asked;
            const CGSize was = ((CGSize (*)(id, SEL, CGSize))uikits_fits)(self, fits, size);
            return g_guests ? CGSizeMake(was.width, 54) : was;
        }));
        const CGSize phone = CGSizeMake(320, 568), opened = CGSizeMake(669, 951);
        session("UIKit's controller, its window made 669x951", [UITabBarController class], phone, opened, false);
        session("one that keeps its bar's height, its window made 669x951", [KeepsItsBarsHeight class], phone,
                opened, false);
        session("one that keeps its bar's height, its window made 669x951, the bar still hidden",
                [KeepsItsBarsHeight class], phone, opened, true);
        session("one that keeps its bar's height, its window the size it was", [KeepsItsBarsHeight class], phone,
                phone, false);
    }
    return 0;
}
"""


@functools.lru_cache(maxsize=None)
def _launcher_tab_bar_answers() -> tuple[str, tuple[tuple[str, str], ...]]:
    """The launcher's tab bar put back after a session, run on Mac Catalyst's UIKit: (error, answers).

    _LAUNCHER_TAB_BAR_DRIVER, with the bridge's tabBarLooksIn and
    tabBarLooksPutBack cut in from class_lookup_appearance_shutdown.mm.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    kept = _part(src, "static id appearanceSourceKeptToWindows(Class a, NSString* source) {", "\n#endif\n")
    if "static NSString* tabBarLooksPutBack(" not in kept:
        return "the bridge has no tabBarLooksPutBack to cut out", ()
    return _catalyst_run(_LAUNCHER_TAB_BAR_DRIVER.replace("//@@KEPT@@", kept), "launcher_tab_bar")


# local: it holds what this Mac's own UIKit (Mac Catalyst) answers, which moves with the macOS release:
# macOS 27's answers differ.
@tier("local")
def check_the_launchers_tab_bar_is_sized_again_after_the_session() -> None:
    """The launcher's tab bar is sized afresh by its controller once a guest's -sizeThatFits: is put back.

    A guest's category on -[UITabBar sizeThatFits:] answers the launcher's
    own bar too while the guest runs, and on an iPhone Duo (iOS 27.3) opened
    while a guest ran the launcher's bar came back 54 points tall with its
    titles squeezed 4 high: the put back laid the bar's tab bar controller
    out again, which left it at 54, and gave the bar the frame it had only
    where its window was the size it was. It came right when the posture
    changed again. So where a layout leaves the bar as it was not, its
    controller is told to hide it and show it again, unanimated, and leaves it
    as shown or as hidden as SwiftUI had it; of the public ways, a change of
    the bar's visibility is the one that runs the controller's layout for the
    status bar and the orientation, the way a turn takes, and asks the bar
    its size again (measured on Mac Catalyst: a layout of the controller's
    view, its status bar's or home indicator's update, its additional safe
    area and its minimise behaviour run no such layout). The frame it had is
    still given where the bar is not as it was after that and its window is
    the size it was.

    Mac Catalyst's own UITabBarController asks the bar again at every layout
    of its view, so there a layout alone puts the bar right: the driver runs
    that, and a subclass that keeps its bar's height until its size or the
    bar's visibility changes, as iOS 27.3's was seen to. Run on Mac Catalyst's
    UIKit with a phone's traits (_launcher_tab_bar_answers), and read from
    the source.
    """
    print("\nthe launcher's tab bar is sized again after the session")
    error, answers = _launcher_tab_bar_answers()
    said = dict(answers)
    check("the put back builds and runs with Mac Catalyst's UIKit", error, "")

    def height(key: str) -> str:
        return said.get(key, "").rpartition("x")[2]

    opened = ("UIKit's controller, its window made 669x951",
              "one that keeps its bar's height, its window made 669x951")
    for name in opened:
        check(f"{name}: the guest's 54 reached the launcher's bar, and UIKit's own bar at that size is not 54",
              (height(f"{name} during the session"), height(f"{name} UIKit's own at that size") not in ("", "54")),
              ("54", True))
        check(f"{name}: after the put back the bar is where UIKit puts it at that size, and stays there laid out "
              "again, shown as it was",
              (said.get(f"{name} after the put back"), said.get(f"{name} laid out again after it"),
               said.get(f"{name} hidden after the put back")),
              (said.get(f"{name} UIKit's own at that size"),) * 2 + ("no",))
    name = opened[1]
    sized = re.search(r"frame laid out again at ([-\d.,x ]+) -> sized again by its tab bar controller, which hid it "
                      r"and showed it again \(left shown, as it was\): ([-\d.,x ]+) \(its window is another size\)",
                      said.get(f"{name} what was put back", ""))
    frames = [[float(n) for n in re.split(r"[, x]", f)] for f in sized.groups()] if sized else []
    uikit = [float(n) for n in re.split(r"[, x]", said.get(f"{name} UIKit's own at that size", "0,0 0x0"))]
    during = [float(n) for n in re.split(r"[, x]", said.get(f"{name} during the session", "0,0 0x0"))]
    check(f"{name}: the put back says the layout left the bar as it was during the session, and that its "
          "controller sized it again, where UIKit puts it, the bar left shown; and its size was asked again",
          (frames == [during, uikit], int(said.get(f"{name} asked its size by the put back", "0")) > 0),
          (True, True))
    name = "one that keeps its bar's height, its window made 669x951, the bar still hidden"
    check(f"{name}: the bar is left hidden, and shown afterwards is where UIKit puts it",
          (said.get(f"{name} hidden after the put back"), said.get(f"{name} shown afterwards")),
          ("yes", said.get(f"{name} UIKit's own at that size")))
    name = "one that keeps its bar's height, its window the size it was"
    check(f"{name}: the bar is back where it was before the session, and stays there laid out again",
          (said.get(f"{name} after the put back"), said.get(f"{name} laid out again after it")),
          (said.get(f"{name} before"),) * 2)
    src = read_source("core/src/bridge/objc_bridge.mm")
    put_back = _part(src, "static NSString* tabBarLooksPutBack(NSArray* noted) {")
    check("tabBarLooksPutBack has the bar's tab bar controller hide it and show it again, unanimated and as it "
          "was, before it gives the bar the frame it had where its window is the size it was",
          ("if (@available(iOS 18.0, *)) {" in put_back,
           "[controller setTabBarHidden:!hidden animated:NO];" in put_back
           and "[controller setTabBarHidden:hidden animated:NO];" in put_back,
           put_back.find("[controller setTabBarHidden:hidden animated:NO];") < put_back.find("bar.frame = frame;")),
          (True, True, True))
    check("docs/debugging.md gives the line as it is now",
          "sized again by its tab bar controller" in read_source("docs/debugging.md"), True)


@tier("anywhere")
def check_the_era_uikit_hooks_are_put_on_for_the_guest() -> None:
    """The era's UIKit answers are put on by every session's bindClasses, and know what is the guest's.

    The hooks are UIKit's classes' own, once for the process, and ask the live
    session: inside a host call the guest made, inside a place this side
    makes the guest's things (GuestMakes: a guest controller's -loadView, the
    main nib, the main storyboard, a nib whose owner the guest holds, a send
    of a guest thread's carried to the main thread), or for an object the
    guest holds. The two sends answered in msgSend are on the special-case
    list. Read from the source.
    """
    print("\nthe era's UIKit hooks are put on for the guest")
    src = read_source("core/src/bridge/objc_bridge.mm")
    bind = _part(src, "int ObjCBridge::bindClasses() {", "\n#endif")
    check("bindClasses puts on the nib marks, the era's answers and notes the launcher's application",
          ("installGuestNibMarks();" in bind, "installEraUIKitDefaults();" in bind,
           "noteTheHostsApplicationClass();" in bind),
          (True, True, True))
    load = _part(src, "void guestLoadView(id self, SEL cmd) {")
    hop = _part(src, "noteMainThreadHop(receiver, sel_name);", "ffi_call(the_cif")
    main_nib = _part(src, "top = [bundle loadNibNamed:nib owner:owner options:nil];",
                     "owner.connected = nil;\n                id from_nib", back=400)
    board = _part(src, "[UIStoryboard storyboardWithName:sb_name", "instantiateInitialViewController]", back=300)
    nib = _part(src, "static void installGuestNibMarks(void) {")
    check("what a guest controller's -loadView, a hopped send, the main nib and storyboard and a nib "
          "the guest owns make is marked as the guest's",
          ("const GuestMakes making;" in load, "const GuestMakes making;" in hop,
           "std::optional<GuestMakes> making(std::in_place);" in main_nib and "making.reset();" in main_nib,
           "const GuestMakes making;" in board,
           "const GuestMakes making(owner && theGuestHolds(owner));" in nib),
          (True, True, True, True, True))
    special = _part(src, "static bool msgSendSpecialName(const char* n) {")
    check("the two sends answered in msgSend are special cases",
          ('"fixedCoordinateSpace",' in special, '"supportedInterfaceOrientationsForWindow:",' in special),
          (True, True))
    turn = read_source("core/include/ios32/objc_bridge/turn_threads.h")
    check("a host call of the guest's is asked of the thread's own count",
          "static bool insideAHostCallOfTheGuests() { return host_call_depth_ > 0; }" in turn, True)


_DATA_SOURCE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_tables_data_source_is_the_one_behind_uikits_stand_in: what a guest
// asking a table for its data source is given (Ios32DataSourceBehind), cut out
// of core/src/bridge/objc_bridge/standins_small_views.mm as it stands, against
// the rule it replaced -- a class named _UIFiltered..., whose ivars are read for
// an object that answers the table's question -- which reads what no header has
// and is written here only to compare, on Mac Catalyst's UIKit.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <cstring>

//@@CUT@@

static id before(id given, id table) {
    if (!given || strncmp(object_getClassName(given), "_UIFiltered", 11) != 0) return given;
    for (Class c = object_getClass(given); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar* ivars = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; ++i) {
            const char* type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id v = object_getIvar(given, ivars[i]);
            if (v && v != given && v != table &&
                [v respondsToSelector:@selector(tableView:numberOfRowsInSection:)]) {
                free(ivars);
                return v;
            }
        }
        free(ivars);
    }
    return given;
}

@interface Rows : UITableViewController
@end
@implementation Rows
- (NSInteger)tableView:(UITableView*)t numberOfRowsInSection:(NSInteger)s { return 3; }
- (void)aMethodOfTheApps { }
@end
@interface Source : NSObject <UITableViewDataSource>
@end
@implementation Source
- (NSInteger)tableView:(UITableView*)t numberOfRowsInSection:(NSInteger)s { return 3; }
- (UITableViewCell*)tableView:(UITableView*)t cellForRowAtIndexPath:(NSIndexPath*)p { return nil; }
@end
// An object that forwards what it does not answer to another, as a guest's
// own proxy might, given to the table by the guest.
@interface Forwarder : NSObject <UITableViewDataSource> {
  @public
    id _to;
}
@end
@implementation Forwarder
- (NSInteger)tableView:(UITableView*)t numberOfRowsInSection:(NSInteger)s { return 1; }
- (UITableViewCell*)tableView:(UITableView*)t cellForRowAtIndexPath:(NSIndexPath*)p { return nil; }
- (id)forwardingTargetForSelector:(SEL)sel { return _to; }
@end

static const char* who(id o, id table, id controller, id source, id forwarder) {
    if (!o) return "nil";
    if (o == controller) return "the controller";
    if (o == source) return "the source";
    if (o == forwarder) return "the forwarder";
    if (o == table) return "the table";
    return "UIKit's stand-in";
}

static void say(const char* what, id table, id gave, id controller, id source, id forwarder) {
    id given = [(UITableView*)table dataSource];
    id now = Ios32DataSourceBehind(given, table, gave, ^BOOL(id) { return YES; });
    printf("%s: answered %s, given %s, before %s\n", what, who(given, table, controller, source, forwarder),
           who(now, table, controller, source, forwarder),
           who(before(given, table), table, controller, source, forwarder));
}

int main() {
    @autoreleasepool {
        Source* source = [Source new];
        Forwarder* forwarder = [Forwarder new];
        forwarder->_to = source;
        // A table controller's own table, which it gives a stand-in around itself.
        Rows* rows = [[Rows alloc] initWithStyle:UITableViewStylePlain];
        say("a table controller's table", rows.tableView, nil, rows, source, forwarder);
        // ...and one given it later that had no data source.
        Rows* later = [[Rows alloc] initWithStyle:UITableViewStylePlain];
        UITableView* bare = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        later.tableView = bare;
        say("a table given to a table controller", bare, nil, later, source, forwarder);
        // A table the guest gave a data source, noted as it gave it.
        UITableView* table = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        table.dataSource = source;
        say("a data source the guest gave", table, source, nil, source, forwarder);
        // ...and one a nib gave, which the bridge did not see.
        say("a data source a nib gave", table, nil, nil, source, forwarder);
        // A forwarding object of its own the guest gave.
        UITableView* proxied = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        proxied.dataSource = forwarder;
        say("a forwarder the guest gave", proxied, forwarder, nil, source, forwarder);
        // ...and the same, given where the bridge did not see it.
        say("a forwarder a nib gave", proxied, nil, nil, source, forwarder);
        // A table controller given a table that has one of its own already.
        Rows* kept = [[Rows alloc] initWithStyle:UITableViewStylePlain];
        UITableView* own = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        own.dataSource = source;
        kept.tableView = own;
        say("a table controller given a table with a data source", own, source, kept, source, forwarder);
        // None.
        UITableView* none = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
        say("no data source", none, nil, nil, source, forwarder);
        // And the controller given is the guest's: its own methods answer.
        id behind = Ios32DataSourceBehind(rows.tableView.dataSource, rows.tableView, nil, nil);
        printf("the controller answers its own method: %s\n",
               [behind respondsToSelector:@selector(aMethodOfTheApps)] ? "yes" : "no");
    }
    return 0;
}
"""


@tier("mac")
def check_a_tables_data_source_is_the_one_behind_uikits_stand_in() -> None:
    """A guest asking a table for its data source gets the one it gave, found through published calls.

    Today's UITableView can answer -dataSource with an object of UIKit's own in
    front of the one it was given: a UITableViewController gives its table a
    _UIFilteredDataSource around itself wherever the table has none. A guest's
    cells send selectors of the app's own to what they are answered, which
    stopped there. The bridge found the object behind by the stand-in's class
    name and by reading its ivars, neither of which any header has. It notes
    what the guest gives as it sends -setDataSource:, and asks a stand-in that
    forwards -- NSObject's -forwardingTargetForSelector: -- for the object
    behind it. Cut out as it stands (Ios32DataSourceBehind) and run on Mac
    Catalyst's UIKit beside the old rule: a table controller's table, made with
    it or given to it bare, gives the controller as before; a data source the
    guest gave, or one a nib gave that the bridge did not see, is given as it
    is; a forwarding object the guest gave is given as it is; a table
    controller given a table with a data source of its own keeps it; none is
    nil. The one difference is a forwarding object the bridge did not see the
    guest give, which is looked behind now: a guest's own is never asked (the
    arm passes only objects of no class of the guest's), and the framework
    has no other that a guest's table answers with.
    """
    print("\na table's data source is the one behind UIKit's stand-in")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.find("static char kIos32GuestDataSource;")
    check("the rule is where the cut looks for it", at >= 0, True)
    if at < 0:
        return
    cut = src[at:src.index("\n}\n", at) + 3]
    error, answers = _catalyst_run(_DATA_SOURCE_DRIVER.replace("//@@CUT@@", cut), "data_source")
    said = dict(answers)
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    check("a table controller's table gives the controller, as before",
          (said.get("a table controller's table"), said.get("a table given to a table controller"),
           said.get("the controller answers its own method")),
          ("answered UIKit's stand-in, given the controller, before the controller",
           "answered UIKit's stand-in, given the controller, before the controller", "yes"))
    check("...a data source given by the guest or by a nib is given as it is, as before",
          (said.get("a data source the guest gave"), said.get("a data source a nib gave"),
           said.get("a table controller given a table with a data source")),
          ("answered the source, given the source, before the source",) * 3)
    check("...as is a forwarding object the guest gave, and nothing is nil",
          (said.get("a forwarder the guest gave"), said.get("no data source")),
          ("answered the forwarder, given the forwarder, before the forwarder", "answered nil, given nil, before nil"))
    check("...and a forwarding object it did not see given is looked behind now, as it was not before",
          said.get("a forwarder a nib gave"), "answered the forwarder, given the source, before the forwarder")


_KEPT_SHAPE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_what_fits_a_turned_view_is_not_resized_with_it and
// check_a_controllers_own_gl_view_is_what_it_shows: resizeKeepingWhatFits, cut
// from core/src/bridge/objc_bridge/run_loop_chrome.mm, and
// guestGLViewBesideTheController, cut from
// core/host/guest_runtime/runtime_rotation.mm, on Mac Catalyst's UIKit. The
// windows are plain views: both rules read no more of one than a view has.
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <cstdio>
#include <functional>
#include <utility>
#include <vector>

static NSArray* g_windows;
@interface Ios32Runtime : NSObject
+ (NSArray*)guestWindows;
@end
@implementation Ios32Runtime
+ (NSArray*)guestWindows { return g_windows; }
@end
//@@RESIZE@@
//@@BESIDE@@
//@@ACROSS@@
@interface StillView : UIView
@end
@implementation StillView
- (void)setTransform:(CGAffineTransform)t {}
@end
@interface GLView : UIView
@end
@implementation GLView
+ (Class)layerClass { return NSClassFromString(@"CAMetalLayer"); }
@end

static const UIViewAutoresizing kBoth = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
static UIView* view(UIView* in, CGFloat w, CGFloat h, UIViewAutoresizing mask = kBoth) {
    UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    v.autoresizingMask = mask;
    [in addSubview:v];
    return v;
}
static void say(const char* what, UIView* v, unsigned long mask = kBoth) {
    printf("%s: %gx%g%s\n", what, v.bounds.size.width, v.bounds.size.height,
           v.autoresizingMask == mask ? "" : ", another mask");
}
static void resize(UIView* v, CGFloat w, CGFloat h, bool keep) {
    auto set = [&] { v.bounds = CGRectMake(0, 0, w, h); };
    if (keep) resizeKeepingWhatFits((__bridge void*)v, w, h, set);
    else set();
}

int main() {
    @autoreleasepool {
        for (int keep = 1; keep >= 0; --keep) {
            UIView* around = view(nil, 768, 1024);
            UIView* game = view(around, 1024, 768);
            UIView* upright = view(around, 768, 1024);
            UIView* fixed = view(around, 1024, 768, UIViewAutoresizingFlexibleRightMargin);
            UIView* turned = view(around, 1024, 768);
            turned.transform = CGAffineTransformMakeRotation(M_PI_2);
            UIView* deeper = view(view(around, 768, 1024), 1024, 768);
            resize(around, 1024, 768, keep);
            const std::string how = keep ? "" : "without the rule, ";
            say((how + "the view itself").c_str(), around);
            say((how + "a landscape view in it").c_str(), game);
            say((how + "an upright one").c_str(), upright);
            say((how + "a fixed one").c_str(), fixed, UIViewAutoresizingFlexibleRightMargin);
            say((how + "one with a turn").c_str(), turned);
            say((how + "one a level deeper").c_str(), deeper);
            resize(around, 1024, 700, keep);
            say((how + "the landscape view as its superview changes again").c_str(), game);
        }
        // Another resize than the turn: everything follows.
        UIView* around = view(nil, 768, 1024);
        UIView* game = view(around, 800, 600);
        resize(around, 800, 600, true);
        say("a view of the size to be, where the view is no transpose of it", game);
        around = view(nil, 480, 320);
        game = view(around, 320, 480);
        resize(around, 320, 480, true);
        say("...or is turned upright", game);

        // The window: a GL view of its own, and a controller's view.
        auto beside = [&](UIView* own, UIView* button) {
            UIView* w = view(nil, 320, 480);
            GLView* drawn = [[GLView alloc] initWithFrame:w.bounds];
            [w addSubview:drawn];
            UIViewController* vc = [UIViewController new];
            own.frame = w.bounds;
            vc.view = own;
            if (button) [own addSubview:button];
            [w addSubview:own];
            g_windows = @[ w ];
            return guestGLViewBesideTheController(vc) == drawn ? "beside" : "none";
        };
        printf("a GL view behind an empty view: %s\n", beside([UIView new], nil));
        printf("...behind a view with a button: %s\n", beside([UIView new], view(nil, 40, 40)));
        printf("...behind a view that draws with GL: %s\n", beside([GLView new], nil));
        UIView* hidden = [GLView new];
        hidden.hidden = YES;
        printf("...behind one that would, hidden: %s\n", beside(hidden, nil));

        // The same with the GL view brought in front of the controller's, which has a page.
        auto inFront = [&](void (^then)(UIView* window, UIView* around, GLView* drawn, UIView* page)) {
            UIView* w = view(nil, 320, 480);
            UIView* around = view(w, 320, 480);
            GLView* drawn = [[GLView alloc] initWithFrame:w.bounds];
            [around addSubview:drawn];
            UIViewController* vc = [UIViewController new];
            vc.view = view(w, 320, 480);
            view(vc.view, 40, 40);
            [w bringSubviewToFront:around];
            if (then) then(w, around, drawn, vc.view);
            g_windows = @[ w ];
            return guestGLViewBesideTheController(vc) == drawn ? "beside" : "none";
        };
        printf("a GL view in front of a page: %s\n", inFront(nil));
        printf("...hidden: %s\n", inFront(^(UIView*, UIView*, GLView* drawn, UIView*) { drawn.hidden = YES; }));
        printf("...in a view that is clear: %s\n", inFront(^(UIView*, UIView* around, GLView*, UIView*) { around.alpha = 0; }));
        printf("...the page put in front again: %s\n", inFront(^(UIView* w, UIView*, GLView*, UIView* page) { [w bringSubviewToFront:page]; }));
        printf("...and of a page a level deeper: %s\n", inFront(^(UIView* w, UIView* around, GLView*, UIView* page) {
            UIView* const held = view(w, 320, 480);
            [held addSubview:page];
            [w bringSubviewToFront:around];
        }));
        printf("...both in one view: %s\n", inFront(^(UIView*, UIView* around, GLView* drawn, UIView* page) {
            [around insertSubview:page belowSubview:drawn];
        }));
        printf("...with another GL view behind the page: %s\n", inFront(^(UIView* w, UIView*, GLView*, UIView*) {
            GLView* const under = [[GLView alloc] initWithFrame:w.bounds];
            [w insertSubview:under atIndex:0];
        }));

        // A view of the landscape's size in an upright window.
        auto turned = [&](const char* what, UIView* v, CGFloat w, CGFloat h, bool right) {
            UIView* window = view(nil, 768, 1024);
            v.frame = CGRectMake(0, 0, w, h);
            [window addSubview:v];
            const bool did = turnALevelViewLyingAcross(v, window.bounds.size, right);
            const CGRect f = v.frame, corner = [v convertRect:CGRectMake(0, 0, 10, 10) toView:window];
            printf("%s: %d, %gx%g over %ld,%ld %ldx%ld, its corner at %ld,%ld, %s\n", what, did,
                   v.bounds.size.width, v.bounds.size.height, lround(f.origin.x), lround(f.origin.y),
                   lround(f.size.width), lround(f.size.height), lround(corner.origin.x), lround(corner.origin.y),
                   [[v.layer valueForKey:@"ios32EraTurned"] boolValue] ? "marked" : "no mark");
        };
        turned("a landscape view in LandscapeRight", [UIView new], 1024, 768, true);
        turned("...in LandscapeLeft", [UIView new], 1024, 768, false);
        turned("...less a status bar in LandscapeRight", [UIView new], 1024, 748, true);
        turned("...less a status bar in LandscapeLeft", [UIView new], 1024, 748, false);
        turned("...that takes no transform", [StillView new], 1024, 768, true);
    }
    return 0;
}
"""


@functools.lru_cache(maxsize=None)
def _kept_shape_answers() -> tuple[str, dict[str, str]]:
    """What resizeKeepingWhatFits and guestGLViewBesideTheController make of views on Mac Catalyst's UIKit."""
    try:
        bridge = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
        at = bridge.index("void resizeKeepingWhatFits(void* view, double width, double height,")
        resize = bridge[at:bridge.index("\n}\n", at) + 3]
        runtime = read_source("core/host/guest_runtime/runtime_rotation.mm")
        at = runtime.index("static UIView* guestGLViewBesideTheController(UIViewController* vc) {")
        beside = runtime[runtime.index("static bool isSeenInFrontOf(UIView* drawn, UIView* other) {"):
                         runtime.index("\n}\n", at) + 3]
        at = bridge.index("bool turnALevelViewLyingAcross(UIView* view, CGSize window, bool right) {")
        across = bridge[at:bridge.index("\n}\n", at) + 3]
    except ValueError:
        return "the rules are not where the cut looks for them", {}
    error, answers = _catalyst_run(_KEPT_SHAPE_DRIVER.replace("//@@RESIZE@@", resize)
                                   .replace("//@@BESIDE@@", beside).replace("//@@ACROSS@@", across), "kept_shape")
    return error, dict(answers)


@tier("mac")
def check_what_fits_a_turned_view_is_not_resized_with_it() -> None:
    """A guest's view that already has the landscape shape keeps it as the view it is in is given that shape.

    UIKit turned a controller's view as it went into its window, before the
    launch was over. Here the view gets its landscape shape at a later settle,
    and what the guest put into it in the meantime has that shape already.
    Flexible both ways, it was resized with the view it is in, as much again:
    a game's 1024x768 GL view was 1280x512 and its picture cut off both ways.
    It follows its superview again afterwards.
    """
    print("\nwhat fits a turned view is not resized with it")
    error, said = _kept_shape_answers()
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    check("a landscape view is left as it is as the upright view it is in becomes landscape, its mask given back",
          (said.get("the view itself"), said.get("a landscape view in it"),
           said.get("without the rule, a landscape view in it")), ("1024x768", "1024x768", "1280x512"))
    others = ("an upright one", "a fixed one", "one with a turn", "one a level deeper")
    check("...an upright one follows, and one that is fixed, turned or deeper is as UIKit has it",
          ([said.get(o) for o in others], [said.get(o) == said.get("without the rule, " + o) for o in others]),
          (["1024x768", "1024x768", "768x1024", "1280x512"], [True] * 4))
    check("...and it follows the next change",
          said.get("the landscape view as its superview changes again"), "1024x700")
    check("a resize that is not that turn moves everything",
          (said.get("a view of the size to be, where the view is no transpose of it"),
           said.get("...or is turned upright")), ("832x176", "160x640"))
    chrome = read_source("ios32/GuestChrome.swift")
    bridge = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    check("the launcher asks it as it hands a window its root and as it gives a view its window's shape, "
          "and the bridge at both places it turns a controller's view",
          (chrome.count("Ios32Runtime.resize(sub, to: w.bounds.size) { w.rootViewController = vc }"),
           chrome.count("Ios32Runtime.resize(v, to: around) {\n            v.frame = CGRect(origin: .zero, size: around)\n"),
           bridge.count("resizeKeepingWhatFits((__bridge void*)view, f.size.height, f.size.width, [&] {\n"),
           bridge.count("view.bounds = CGRectMake(0, 0, f.size.height, f.size.width);")), (1, 1, 2, 2))


@tier("mac")
def check_a_landscape_view_in_an_upright_window_is_turned() -> None:
    """A page a nib made in the landscape's size is turned where its window stands upright.

    UIKit of before iOS 6 gave the first controller's view the quarter turn and
    the landscape's size, and one that had that size got the turn alone
    (tools/devprobe's fw.turned.own.across). A game that turns its own world
    has an upright window here, turned as a whole; its scoreboard, 1024x768 in
    its nib, was left level, and lay on its side with a quarter off the screen.
    """
    print("\na view of the landscape's size in an upright window gets the era's turn")
    error, said = _kept_shape_answers()
    check("the turn builds and runs with Mac Catalyst's UIKit", error, "")
    check("it fills the window in both landscapes, its top along the side that is up, its size its own",
          (said.get("a landscape view in LandscapeRight"), said.get("...in LandscapeLeft")),
          ("1, 1024x768 over 0,0 768x1024, its corner at 758,0, marked",
           "1, 1024x768 over 0,0 768x1024, its corner at 0,1014, marked"))
    check("...and one less a status bar leaves that side free",
          (said.get("...less a status bar in LandscapeRight"), said.get("...less a status bar in LandscapeLeft")),
          ("1, 1024x748 over 0,0 748x1024, its corner at 738,0, marked",
           "1, 1024x748 over 20,0 748x1024, its corner at 20,1014, marked"))
    check("...and one that takes no transform is left where it is", said.get("...that takes no transform"),
          "0, 1024x768 over 0,0 1024x768, its corner at 0,0, no mark")


_HELD_VIEWS_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_root_given_to_a_window_leaves_the_turned_views_in_it: HeldTurnedViews,
// cut from core/src/bridge/objc_bridge/run_loop_chrome.mm, on Mac Catalyst's
// UIKit. The window is a plain view with a root controller, and what UIKit does
// to a real one inside -setRootViewController: is done to it by hand.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <algorithm>
#include <cstdio>
#include <vector>

@interface PlainWindow : UIView
@property (nonatomic, retain) UIViewController* rootViewController;
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
struct ObjCBridge {
    std::vector<void*> windows;
    static ObjCBridge* live() {
        static ObjCBridge one;
        return &one;
    }
    const std::vector<void*>& guestWindows() const { return windows; }
};
//@@CUT@@
static const UIViewAutoresizing kBoth = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
static UIView* view(UIView* in, CGFloat w, CGFloat h, CGAffineTransform t) {
    UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    v.autoresizingMask = kBoth;
    v.transform = t;
    v.center = CGPointMake(384, 512);
    [in addSubview:v];
    return v;
}
static void say(const char* what, UIView* v) {
    printf("%s: %.0fx%.0f at %.0f,%.0f%s\n", what, v.bounds.size.width, v.bounds.size.height, v.center.x,
           v.center.y, v.autoresizingMask == kBoth ? "" : ", another mask");
}

int main() {
    @autoreleasepool {
        PlainWindow* w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
        UIView* scaled = view(w, 576, 768, CGAffineTransformMakeScale(4.0 / 3, 4.0 / 3));
        UIView* turned = view(w, 1024, 768, CGAffineTransformMakeRotation(M_PI_2));
        UIView* plain = view(w, 768, 1024, CGAffineTransformIdentity);
        UIView* gone = view(w, 576, 768, CGAffineTransformMakeScale(4.0 / 3, 4.0 / 3));
        UIViewController *was = [UIViewController new], *now = [UIViewController new];
        was.view = view(w, 1024, 768, CGAffineTransformMakeRotation(M_PI_2));
        now.view = view(w, 1024, 768, CGAffineTransformMakeRotation(M_PI_2));
        w.rootViewController = was;
        {
            HeldTurnedViews held;
            held.arm(w, now);
            w.rootViewController = now;
            w.frame = CGRectMake(0, 0, 1024, 768);
            [gone removeFromSuperview];
            gone.bounds = CGRectMake(0, 0, 10, 20);
            held.letGo();
            say("a scaled view", scaled);
            say("a turned view", turned);
            say("a level view", plain);
            say("a view taken out meanwhile", gone);
            printf("the two roots' own: %s\n", was.view.bounds.size.width == 1024 || now.view.bounds.size.width == 1024
                                                   ? "held" : "left to UIKit");
        }
        w.frame = CGRectMake(0, 0, 768, 1024);
        say("the level view as the window is upright again", plain);
        // The launcher's window of the landscape screen, upright in passing.
        scaled.bounds = CGRectMake(0, 0, 576, 768);
        scaled.center = CGPointMake(384, 512);
        printf("laid across unmarked: %d\n", layAcrossAgain(w, 1024, 768));
        [w.layer setValue:@YES forKey:@"ios32GivenTheScreen"];
        printf("laid across on an upright screen: %d\n", layAcrossAgain(w, 768, 1024));
        printf("laid across at another size: %d\n", layAcrossAgain(w, 480, 320));
        [w.layer setValue:@YES forKey:@"ios32UprightWindow"];
        printf("laid across though kept upright: %d\n", layAcrossAgain(w, 1024, 768));
        [w.layer setValue:nil forKey:@"ios32UprightWindow"];
        printf("laid across: %d\n", layAcrossAgain(w, 1024, 768));
        say("the window", w);
        say("its level view", plain);
        say("its scaled view", scaled);
        printf("laid across twice: %d\n", layAcrossAgain(w, 1024, 768));
        // UIKit's own turn of a window with the host.
        PlainWindow* one = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
        scaled = view(one, 576, 768, CGAffineTransformMakeScale(4.0 / 3, 4.0 / 3));
        turned = view(one, 1024, 768, CGAffineTransformMakeRotation(M_PI_2));
        plain = view(one, 768, 1024, CGAffineTransformIdentity);
        const CGRect across = CGRectMake(0, 0, 1024, 768), upright = CGRectMake(0, 0, 768, 1024);
        ObjCBridge::live()->windows.push_back((void*)one);
        holdTheTurnedViewsOf(one, across, ^{ one.frame = across; });
        say("a scaled view as UIKit turns the window", scaled);
        say("a turned view as UIKit turns the window", turned);
        say("a level view as UIKit turns the window", plain);
        auto took = ^(const char* what, UIView* window) {
            NSValue* const had = [window.layer valueForKey:@"ios32SizeBeforeUIKits"];
            printf("the size taken from %s: %s\n", what, had ? NSStringFromCGSize(had.CGSizeValue).UTF8String : "none");
        };
        took("a window UIKit turns", one);
        holdTheTurnedViewsOf(one, upright, ^{ one.frame = upright; });
        took("it as UIKit turns it back", one);
        holdTheTurnedViewsOf(one, upright, ^{ one.frame = upright; });
        took("it as UIKit gives it the same again", one);
        {
            const GuestFramesAWindow framing(one, "setFrame:");
            holdTheTurnedViewsOf(one, across, ^{ one.frame = across; });
        }
        say("a turned view as the app sizes the window", turned);
        took("one the app sizes", one);
        PlainWindow* others = [[PlainWindow alloc] initWithFrame:upright];
        turned = view(others, 1024, 768, CGAffineTransformMakeRotation(M_PI_2));
        holdTheTurnedViewsOf(others, across, ^{ others.frame = across; });
        say("a turned view in another's window", turned);
        took("another's", others);
        // The window's own root, in the holder UIKit gives it.
        for (int marked = 0; marked < 2; ++marked) {
            PlainWindow* rooted = [[PlainWindow alloc] initWithFrame:upright];
            ObjCBridge::live()->windows.push_back((void*)rooted);
            UIView* holder = view(rooted, 768, 1024, CGAffineTransformIdentity);
            UIViewController* root = [UIViewController new];
            root.view = view(holder, 1024, 768, CGAffineTransformMakeRotation(M_PI_2));
            if (marked) [root.view.layer setValue:@YES forKey:@"ios32EraTurned"];
            rooted.rootViewController = root;
            holdTheTurnedViewsOf(rooted, across, ^{ rooted.frame = across; });
            say(marked ? "the root's view the bridge turned" : "the root's view another turned", root.view);
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_root_given_to_a_window_leaves_the_turned_views_in_it() -> None:
    """A window given a root controller does not resize the views its app scaled or turned in it.

    Today's -setRootViewController: turns the window to the orientation its
    new controller asks for before it returns, and every view in it follows by
    its mask. The launcher gives the window its size back with turned views
    held, so what the first resize did to those stayed: a game's GL view of
    576x768, drawn a third as large again to fill a tablet's window, was
    768x576 from the moment the game gave its window a root, and its upright
    surface was squeezed into it. An iPhone 5 changes no view and not the
    window (tools/devprobe's fw.root.*).
    """
    print("\na window given a root leaves the turned views in it")
    bridge = read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm")
    at = bridge.index("struct HeldTurnedViews {")
    turning = bridge.index("void holdTheTurnedViewsOf(UIWindow* window, CGRect frame, void (^resize)(void)) {", at)
    cut = bridge[at:bridge.index("\n}\n", turning) + 3]
    at = bridge.index("bool layAcrossAgain(UIWindow* w, double screen_w, double screen_h) {")
    again = bridge[at:bridge.index("\n}\n", at) + 3]
    error, answers = _catalyst_run(_HELD_VIEWS_DRIVER.replace("//@@CUT@@", cut + again), "held_views")
    said = dict(answers)
    check("the hold builds and runs with Mac Catalyst's UIKit", error, "")
    check("a scaled view and a turned one are as they were, with their masks",
          (said.get("a scaled view"), said.get("a turned view")), ("576x768 at 384,512", "1024x768 at 384,512"))
    check("...a level one follows the window there and back",
          (said.get("a level view"), said.get("the level view as the window is upright again")),
          ("1024x768 at 512,384", "768x1024 at 384,512"))
    check("...one taken out meanwhile is left where it went, and the controllers' own to UIKit",
          (said.get("a view taken out meanwhile"), said.get("the two roots' own")),
          ("10x20 at 384,512", "left to UIKit"))
    # Without the hold the same UIKit makes the scaled view the other shape.
    error, answers = _catalyst_run(_HELD_VIEWS_DRIVER.replace(
        "//@@CUT@@", "struct HeldTurnedViews { void arm(id, id) {} void letGo() {} };\n"
        + cut[cut.index("// The guest's own -setFrame: of its window"):] + again), "held_views")
    check("...which the mask alone does not do", dict(answers).get("a scaled view"), "768x576 at 512,384")
    # Before: UIKit's own turn of the window made the second one 768x1024.
    check("they are as they were through UIKit's turn of the window with the host",
          (said.get("a scaled view as UIKit turns the window"), said.get("a turned view as UIKit turns the window"),
           said.get("a level view as UIKit turns the window")),
          ("576x768 at 384,512", "1024x768 at 384,512", "1024x768 at 512,384"))
    check("...but follow the window by their masks as the app gives it a frame, or in another's window",
          (said.get("a turned view as the app sizes the window"), said.get("a turned view in another's window")),
          ("768x1024 at 512,384", "768x1024 at 512,384"))
    # Before: the bridge's came out 768x1024 under its turn too, a game's picture
    # squeezed into it and upside down.
    check("...the root's own view as well where the bridge turned it, and UIKit's to size where it did not",
          (said.get("the root's view the bridge turned"), said.get("the root's view another turned")),
          ("1024x768 at 384,512", "768x1024 at 512,384"))
    # And what UIKit took is kept for the launcher, whose giving it back is no turn.
    check("...and the size UIKit took from the window is noted, until the app gives it one",
          [said.get(f"the size taken from {k}") for k in ("a window UIKit turns", "it as UIKit turns it back",
                                                           "it as UIKit gives it the same again",
                                                          "one the app sizes", "another's")],
          ["{768, 1024}", "{1024, 768}", "{1024, 768}", "none", "none"])
    # And the window the launcher had laid across, which UIKit gives its scene's
    # shape as it gets its root: a controller told it is in landscape right then
    # had its view turned a quarter in it, and the window was laid across around
    # the turned view.
    check("a window of the landscape screen that is upright in passing is laid across, once",
          [said.get(k) for k in ("laid across", "the window", "its level view", "its scaled view",
                                 "laid across twice")],
          ["1", "1024x768 at 384,512, another mask", "1024x768 at 512,384", "576x768 at 384,512", "0"])
    check("...and not one the launcher never placed or keeps upright, nor at another size or on an upright screen",
          [said.get(f"laid across {k}") for k in ("unmarked", "though kept upright", "at another size",
                                                  "on an upright screen")], ["0"] * 4)
    told = bridge[bridge.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    check("...asked of a told controller's window before its view is measured and turned",
          0 < told.find("layAcrossAgain(view.window, across, down))") < told.index("const bool content =")
          < told.index("view.transform = CGAffineTransformMakeRotation("), True)
    send = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    armed = send.index("held_views.arm(receiver, (id)reinterpret_cast<void*>(storage[2]));")
    check("armed for a guest's -setRootViewController: before the send, and let go before its window is looked at",
          ('!strcmp(sel_name, "setRootViewController:"))' in send[armed - 120:armed],
           armed < send.index("ffi_call(the_cif, FFI_FN(the_imp), the_ret, the_values);")
           < send.index("held_views.letGo();")
           < send.index("noteAControllerViewInItsWindow(receiver, sel_name, storage);")), (True, True))
    check("UIKit's turn is held by a hook on UIWindow's own -setFrame:, the app's own sends of it named",
          ("holdTheTurnedViewsOf(self, frame, ^{" in bridge,
           "    holdTurnedViewsAsUIKitTurnsAWindow();\n"
           in read_source("core/src/bridge/objc_bridge/bind_classes.mm"),
           "const GuestFramesAWindow framing(receiver, sel_name);" in send), (True, True, True))
    chrome = read_source("ios32/GuestChrome.swift")
    check("the launcher holds them as it hands a window its root itself",
          "holdingItsTurnedViews(w, but: sub) {\n"
          "                        Ios32Runtime.resize(sub, to: w.bounds.size) { w.rootViewController = vc }" in chrome,
          True)


@tier("mac")
def check_a_controllers_own_gl_view_is_what_it_shows() -> None:
    """A GL view behind a controller's own GL view is not what the app draws in.

    An app that puts its GL view straight into the window, beside a
    controller with nothing to show, turns its own world: UIKit turned
    controllers' views alone. A game built against 6.1 has an EAGLView in its
    main nib that it never makes a surface for, under its controller's, whose
    view is the one it draws in: taken for such an app it was given an
    upright screen, and drew its landscape picture across the short side.

    In front of the controller's view it is what is seen whatever that has: a
    game brings its GL view to the front of its controllers' pages for its
    title, and on the landscape screen the title lay on its side.
    """
    print("\na controller's own GL view is what it shows")
    error, said = _kept_shape_answers()
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    check("a GL view of the window's is found behind an empty view, and not behind one with something to show",
          (said.get("a GL view behind an empty view"), said.get("...behind a view with a button"),
           said.get("...behind one that would, hidden")), ("beside", "none", "beside"))
    check("...a view that draws with GL being such a one",
          said.get("...behind a view that draws with GL"), "none")
    check("one in front of the controller's view is found whatever that has to show",
          [said.get(k) for k in ("a GL view in front of a page", "...both in one view", "...and of a page a level deeper",
                                 "...with another GL view behind the page")], ["beside"] * 4)
    check("...unless it is not seen, or the page is put in front of it again",
          [said.get(k) for k in ("...hidden", "...in a view that is clear", "...the page put in front again")], ["none"] * 3)


_PAGE_TURN_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_the_eras_page_turn_is_uikits_own_transition: the era's page turn
// (Ios32TurnTheEraPage), cut out of
// core/src/bridge/objc_bridge/standins_small_views.mm as it stands, against the
// CATransition this side made itself before -- of types no header has, named
// here only to compare -- on Mac Catalyst's UIKit, after a guest's block run
// as the bridge runs it: the transition UIKit was told is none, the guest's
// delegate told when the block stops.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <objc/runtime.h>
#include <cstdio>
#include <string>

//@@CUT@@

// QuartzCore's classes and names by their values, the driver being linked
// against UIKit and Foundation alone.
static CATransition* before(int kind, double seconds) {
    CATransition* t = [NSClassFromString(@"CATransition") animation];
    t.type = kind == 3 ? @"pageCurl" : kind == 4 ? @"pageUnCurl" : @"oglFlip";
    if (kind == 1) t.subtype = @"fromLeft";
    if (kind == 2) t.subtype = @"fromRight";
    t.duration = seconds;
    t.timingFunction = [NSClassFromString(@"CAMediaTimingFunction") functionWithName:@"easeInEaseOut"];
    return t;
}

static std::string described(CATransition* t) {
    if (!t) return "none";
    float a[2], b[2];
    [t.timingFunction getControlPointAtIndex:1 values:a];
    [t.timingFunction getControlPointAtIndex:2 values:b];
    char line[256];
    snprintf(line, sizeof line, "%s %s %.2f s, (%.2f,%.2f) (%.2f,%.2f)", t.type.UTF8String,
             t.subtype ? t.subtype.UTF8String : "-", t.duration, a[0], a[1], b[0], b[1]);
    return line;
}

static CATransition* on(UIView* v) {
    for (NSString* key in v.layer.animationKeys) {
        CAAnimation* a = [v.layer animationForKey:key];
        if ([a isKindOfClass:NSClassFromString(@"CATransition")]) return (CATransition*)a;
    }
    return nil;
}

@interface Told : NSObject
@property(nonatomic) int stopped;
@property(nonatomic) BOOL finished;
@end
@implementation Told
- (void)animationDidStop:(NSString*)name finished:(NSNumber*)finished context:(void*)context {
    ++self.stopped;
    self.finished = finished.boolValue;
}
@end

int main() {
    @autoreleasepool {
        for (int kind = 1; kind <= 4; ++kind) {
            UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
            UIView* page = [[UIView alloc] initWithFrame:v.bounds];
            [v addSubview:page];
            Ios32TurnTheEraPage(v, page, kind, 0.75);
            printf("kind %d: %s\n", kind, described(on(v)).c_str());
            printf("kind %d before: %s\n", kind, described(before(kind, 0.75)).c_str());
            printf("kind %d page: %s\n", kind, page.superview ? "still on" : "taken off");
        }
        // Begun with a block of the guest's still open, two seconds long.
        {
            UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
            UIView* page = [[UIView alloc] initWithFrame:v.bounds];
            [v addSubview:page];
            [UIView beginAnimations:@"open" context:nil];
            [UIView setAnimationDuration:2.0];
            [UIView setAnimationCurve:UIViewAnimationCurveLinear];
            Ios32TurnTheEraPage(v, page, 3, 0.75);
            [UIView commitAnimations];
            printf("inside an open block: %s\n", described(on(v)).c_str());
        }
        // A guest's block, its transition made none and its delegate waiting,
        // then the page turned on the turn after, as the bridge does: by the
        // hand-made transition, and by UIKit's.
        for (int now = 0; now <= 1; ++now) {
            UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
            UIView* old = [[UIView alloc] initWithFrame:v.bounds];
            [v addSubview:old];
            Told* told = [Told new];
            [UIView beginAnimations:@"page" context:nil];
            [UIView setAnimationDuration:0.5];
            [UIView setAnimationDelegate:told];
            [UIView setAnimationDidStopSelector:@selector(animationDidStop:finished:context:)];
            [UIView setAnimationTransition:UIViewAnimationTransitionNone forView:v cache:YES];
            [old removeFromSuperview];
            [v addSubview:[[UIView alloc] initWithFrame:v.bounds]];
            [UIView commitAnimations];
            UIView* page = [[UIView alloc] initWithFrame:v.bounds];
            [v addSubview:page];
            const int stopped_at_commit = told.stopped;
            __block int stopped_at_turn = -1;
            dispatch_async(dispatch_get_main_queue(), ^{
                stopped_at_turn = told.stopped;
                if (now) {
                    Ios32TurnTheEraPage(v, page, 3, 0.75);
                } else {
                    [v.layer addAnimation:before(3, 0.75) forKey:@"ios32era"];
                    [page removeFromSuperview];
                }
            });
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.5]];
            printf("the guest's block, %s: told it stopped %d by its commit, %d by the turn, %d in all, %s; "
                   "the page %s, taps %s\n",
                   now ? "now" : "before", stopped_at_commit, stopped_at_turn, told.stopped,
                   told.finished ? "finished" : "not finished", page.superview ? "still on" : "taken off",
                   v.userInteractionEnabled && [v hitTest:CGPointMake(10, 10) withEvent:nil] ? "on" : "off");
        }
    }
    return 0;
}
"""


@tier("mac")
def check_the_eras_page_turn_is_uikits_own_transition() -> None:
    """The era's page turn is UIKit's +transitionWithView:, which makes the transition this side made by hand.

    +setAnimationTransition:forView:cache: is run by this side: the old page
    pictured, put over the new one at the commit and taken off on the turn
    after under a curl or a flip. That last step was a CATransition this side
    made itself, of types no header has (page curl, its reverse and the
    flip). It is UIKit's own +transitionWithView: now, with the curl and flip
    options. Cut out as it stands (Ios32TurnTheEraPage) and run on Mac
    Catalyst's UIKit: for each of the four, the transition on the view's
    layer is of the type, direction, length and timing the hand-made one had,
    and the page is taken off at once as it was; begun inside a block of the
    guest's that is still open it keeps its own length; and after a guest's
    block the bridge has told UIKit has no transition, the guest's delegate is
    told the block stopped when and as often as it was with the hand-made one,
    and the view still takes taps. Not seen on a screen: Mac Catalyst runs no
    animation for a view in no window, so a block with nothing to animate is
    over at its commit, and how long the turn takes on the glass is not
    measured here.
    """
    print("\nthe era's page turn is UIKit's own transition")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.find("static void Ios32TurnTheEraPage(UIView* v, UIView* page, int kind, double seconds) {")
    check("the page turn is where the cut looks for it", at >= 0, True)
    if at < 0:
        return
    cut = src[at:src.index("\n}\n", at) + 3]
    error, answers = _catalyst_run(_PAGE_TURN_DRIVER.replace("//@@CUT@@", cut), "page_turn")
    said = dict(answers)
    check("the page turn builds and runs with Mac Catalyst's UIKit", error, "")
    check("each of the four is the transition the hand-made one was",
          [said.get(f"kind {k}") is not None and said.get(f"kind {k}") == said.get(f"kind {k} before")
           for k in range(1, 5)], [True] * 4)
    check("...a flip from the left, from the right, a curl up and down, eased, as asked",
          [said.get(f"kind {k}") for k in range(1, 5)],
          ["oglFlip fromLeft 0.75 s, (0.42,0.00) (0.58,1.00)", "oglFlip fromRight 0.75 s, (0.42,0.00) (0.58,1.00)",
           "pageCurl - 0.75 s, (0.42,0.00) (0.58,1.00)", "pageUnCurl - 0.75 s, (0.42,0.00) (0.58,1.00)"])
    check("...and the old page is taken off at once",
          [said.get(f"kind {k} page") for k in range(1, 5)], ["taken off"] * 4)
    check("...keeping its own length and curve inside a block of the guest's still open",
          said.get("inside an open block"), "pageCurl - 0.75 s, (0.42,0.00) (0.58,1.00)")
    check("...and after a guest's block its delegate is told what it was told before, and the view takes taps",
          (said.get("the guest's block, now"), said.get("the guest's block, now") ==
           said.get("the guest's block, before")),
          ("told it stopped 1 by its commit, 1 by the turn, 1 in all, finished; the page taken off, taps on",
           True))


_BAR_ITEM_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_popover_from_a_bar_button_item_is_pointed_where_it_was: where a
// popover from a bar button item is pointed, on another window than the
// item's -- Ios32BarItemFrameIn, cut out of
// core/src/bridge/objc_bridge/standins_alerts_popovers.mm as it stands -- with
// the item's view asked for by the key no header has, as the bridge did
// before, read here only to compare, on Mac Catalyst's UIKit.
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <cstdio>

//@@CUT@@

static UIView* byKey(UIBarButtonItem* item) {
    @try {
        id v = [item valueForKey:@"view"];
        return [v isKindOfClass:UIView.class] ? v : nil;
    } @catch (NSException*) {
        return nil;
    }
}

int main() {
    @autoreleasepool {
        UIView* guests = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
        UIView* hosts = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
        UIToolbar* bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 980, 768, 44)];
        [guests addSubview:bar];
        UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:@"Share" forState:UIControlStateNormal];
        button.frame = CGRectMake(0, 0, 60, 30);
        UIBarButtonItem* custom = [[UIBarButtonItem alloc] initWithCustomView:button];
        UIBarButtonItem* plain = [[UIBarButtonItem alloc] initWithTitle:@"Plain"
                                                                  style:UIBarButtonItemStylePlain
                                                                 target:nil
                                                                 action:nil];
        bar.items = @[ plain, custom ];
        [guests layoutIfNeeded];
        [bar layoutIfNeeded];
        printf("a custom view's item, by key: %s\n", byKey(custom) == custom.customView ? "its custom view"
                                                     : byKey(custom)                   ? "another view"
                                                                                       : "nothing");
        // An item with no view of the guest's, its bar in no window: UIKit has
        // made it no view, so it is not on screen.
        printf("an item of a bar in no window, by key: %s\n", byKey(plain) ? "a view" : "nothing");
        printf("an item of a bar in no window, found: %s\n",
               CGRectIsNull(Ios32BarItemFrameIn(plain, hosts)) ? "nowhere" : "somewhere");
        UIBarButtonItem* loose = [[UIBarButtonItem alloc] initWithTitle:@"Loose"
                                                                  style:UIBarButtonItemStylePlain
                                                                 target:nil
                                                                 action:nil];
        printf("an item in no bar, found: %s\n",
               CGRectIsNull(Ios32BarItemFrameIn(loose, hosts)) ? "nowhere" : "somewhere");
        printf("nothing, found: %s\n", CGRectIsNull(Ios32BarItemFrameIn(nil, hosts)) ? "nowhere" : "somewhere");
    }
    return 0;
}
"""


@tier("mac")
def check_a_popover_from_a_bar_button_item_is_pointed_where_it_was() -> None:
    """A popover from a bar button item is pointed at the item without asking for its view by key.

    A guest's popover from a bar button item is put up from the dialogue
    window, not the item's, so it is pointed at the item's place by a
    rectangle (Ios32AnchorOnTheHostsSide, -[Ios32PopoverController
    presentPopoverFromBarButtonItem:...]). The item's view was asked for by a
    key no header has. An item with a custom view is that view now; from
    iOS 17 one without is asked -frameInView: of
    UIPopoverPresentationControllerSourceItem (Ios32BarItemFrameIn); on iOS 16
    it is pointed at as one that is not on screen. Cut out as it stands and
    run on Mac Catalyst's UIKit beside the key: the key's view of a custom
    item is its custom view; an item of a bar in no window, which UIKit has
    made no view, is found nowhere, as the key found nothing; so is an item in
    no bar, and none. Mac Catalyst's toolbar makes its items' views only in a
    window, which a check does not open, so where an item on screen is found
    is not measured here, nor anything on iOS 16.
    """
    print("\na popover from a bar button item is pointed where it was")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.find("static CGRect Ios32BarItemFrameIn(UIBarButtonItem* item, UIView* there) {")
    check("where an item is is found where the cut looks for it", at >= 0, True)
    if at < 0:
        return
    cut = src[at:src.index("\n}\n", at) + 3]
    error, answers = _catalyst_run(_BAR_ITEM_DRIVER.replace("//@@CUT@@", cut), "bar_item")
    said = dict(answers)
    check("it builds and runs with Mac Catalyst's UIKit", error, "")
    check("the view the key gave of an item with a custom view is that custom view",
          said.get("a custom view's item, by key"), "its custom view")
    check("...an item UIKit made no view, as the key found nothing, is found nowhere, nor one in no bar",
          (said.get("an item of a bar in no window, by key"), said.get("an item of a bar in no window, found"),
           said.get("an item in no bar, found"), said.get("nothing, found")),
          ("nothing", "nowhere", "nowhere", "nowhere"))
    anchor = src[src.index("static void Ios32AnchorOnTheHostsSide(UIViewController* shown, UIViewController* host) {"):]
    anchor = anchor[:anchor.index("\n}\n")]
    present = src[src.index("- (void)presentPopoverFromBarButtonItem:(UIBarButtonItem*)item"):]
    present = present[:present.index("\n}\n")]
    check("...and both ways up ask the custom view, then the item, never a view by key",
          ("view = item.customView;" in anchor, "Ios32BarItemFrameIn(item, there)" in anchor,
           "UIView* view = item.customView;" in present, "item:view ? nil : item" in present,
           'valueForKey:@"view"' in src),
          (True, True, True, True, False))


_TAB_BAR_DELEGATE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_managed_tab_bar_refuses_another_delegate_by_key_too: the refusal of
// another delegate for a bar a tab bar controller manages, cut out of
// core/src/bridge/objc_bridge/bind_classes.mm as it stands and run on Mac
// Catalyst's UIKit, through each way a delegate reaches the bar: a nib's
// outlet connection, the key, the setter. Run twice: as it comes, and with
// the key's setter for a bar's delegate looked up by Foundation before the
// refusal is put on, which Foundation then keeps. The nib is written here in
// the keyed form of the first SDKs, whose connection is UIKit's
// UIRuntimeOutletConnection and whose owner a UIProxyObject: neither is in a
// header, and they are named here only to write the archive.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <spawn.h>
#include <sys/wait.h>
#include <cstdio>
#include <vector>
#include "ios32/framework_object.h"

extern char** environ;

static void install() {
//@@CUT@@
}

@interface Owner : NSObject
@end
@implementation Owner
@end

static UITabBarController* managed() {
    UITabBarController* tbc = [[UITabBarController alloc] init];
    tbc.viewControllers = @[[[UIViewController new] autorelease], [[UIViewController new] autorelease]];
    return tbc;
}

static NSData* nibConnectingTheDelegate(UITabBarController* tbc) {
    id owner = [[objc_getClass("UIProxyObject") alloc] init];
    [owner setValue:@"IBFilesOwner" forKey:@"proxiedObjectIdentifier"];
    id connection = [[objc_getClass("UIRuntimeOutletConnection") alloc] init];
    [connection setValue:tbc.tabBar forKey:@"source"];
    [connection setValue:owner forKey:@"destination"];
    [connection setValue:@"delegate" forKey:@"label"];
    NSKeyedArchiver* a = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
    [a encodeObject:@[owner, tbc] forKey:@"UINibTopLevelObjectsKey"];
    [a encodeObject:@[owner, tbc, tbc.tabBar] forKey:@"UINibObjectsKey"];
    [a encodeObject:@[connection] forKey:@"UINibConnectionsKey"];
    [a encodeObject:@[] forKey:@"UINibVisibleWindowsKey"];
    [a finishEncoding];
    return a.encodedData;
}

static NSString* outcome(void (^b)(void)) {
    @try {
        b();
        return @"no raise";
    } @catch (NSException* e) {
        return [NSString stringWithFormat:@"raised %@", e.name];
    }
}

static const char* whose(UITabBar* bar, id controller, id other) {
    id d = bar.delegate;
    return d == controller ? "its controller" : d == other ? "the new one" : d ? "another" : "none";
}

static void run(const char* phase, bool primed) {
    Owner* owner = [Owner new];
    NSData* data = nibConnectingTheDelegate(managed());
    if (primed) {
        UITabBar* free = [[UITabBar alloc] initWithFrame:CGRectMake(0, 0, 320, 49)];
        [free setValue:owner forKey:@"delegate"];
        [free setValue:nil forKey:@"delegate"];
    }
    install();
    __block NSArray* top = nil;
    NSString* loaded = outcome(^{ top = [[UINib nibWithData:data bundle:nil] instantiateWithOwner:owner options:nil]; });
    UITabBarController* from_nib = nil;
    for (id o in top) if ([o isKindOfClass:[UITabBarController class]]) from_nib = o;
    printf("%s, a nib connecting the delegate: %s, delegate %s\n", phase, loaded.UTF8String,
           from_nib ? whose(from_nib.tabBar, from_nib, owner) : "no nib");
    UITabBarController* t = managed();
    printf("%s, by key: %s, delegate %s\n", phase,
           outcome(^{ [t.tabBar setValue:owner forKey:@"delegate"]; }).UTF8String, whose(t.tabBar, t, owner));
    // Foundation's own setter by key, around the refusal's: whether the bar's
    // setter is reached by key at all.
    IMP kvc = class_getMethodImplementation([NSObject class], @selector(setValue:forKey:));
    UITabBarController* k = managed();
    printf("%s, by Foundation's setter by key alone: %s\n", phase,
           outcome(^{ ((void (*)(id, SEL, id, id))kvc)(k.tabBar, @selector(setValue:forKey:), owner, @"delegate"); }).UTF8String);
    UITabBarController* s = managed();
    printf("%s, by the setter: %s, delegate %s\n", phase,
           outcome(^{ s.tabBar.delegate = (id)owner; }).UTF8String, whose(s.tabBar, s, owner));
    UITabBarController* o = managed();
    UITabBarController* another = managed();
    printf("%s, another tab bar controller by key: %s, delegate %s\n", phase,
           outcome(^{ [o.tabBar setValue:another forKey:@"delegate"]; }).UTF8String, whose(o.tabBar, o, another));
    printf("%s, a key the bar has not: %s\n", phase,
           outcome(^{ [o.tabBar setValue:owner forKey:@"noSuchKeyOfATabBar"]; }).UTF8String);
    UITabBar* bare = [[UITabBar alloc] initWithFrame:CGRectMake(0, 0, 320, 49)];
    printf("%s, a bar no controller manages, by key: %s, delegate %s\n", phase,
           outcome(^{ [bare setValue:owner forKey:@"delegate"]; }).UTF8String, whose(bare, nil, owner));
}

int main(int argc, char** argv) {
    @autoreleasepool {
        if (argc > 1) {
            run("primed", true);
            return 0;
        }
        run("as it comes", false);
        fflush(stdout);
        char* args[] = {argv[0], (char*)"primed", nullptr};
        pid_t pid = 0;
        int status = 0;
        if (posix_spawn(&pid, argv[0], nullptr, nullptr, args, environ) != 0 ||
            waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0)
            printf("primed: did not run\n");
    }
    return 0;
}
"""


@tier("mac")
def check_a_managed_tab_bar_refuses_another_delegate_by_key_too() -> None:
    """A nib's connection of a managed tab bar's delegate is refused on the bar's setter by key, not on UIKit's connection.

    A main nib of the first SDKs may connect the delegate outlet of the
    UITabBar inside its UITabBarController to another object, and today's
    UIKit raises out of the nib's connections. The refusal is caught on
    UITabBar's -setDelegate:; and since a nib's connection sets the delegate
    by key, and Foundation keeps the setter it found for a class and a key --
    one looked up before the refusal was put on is UITabBar's own, which
    raises past it -- it was also caught around
    -[UIRuntimeOutletConnection connect], reading the connection's source,
    destination and label by keys no header has. It is caught on the bar's
    -setValue:forKey: now, which is the connection's way to the setter and
    hands the bar, the key and the new delegate over as they are.

    Cut out as it stands and run on Mac Catalyst's UIKit, as it comes and
    with Foundation's setter for a bar's delegate looked up beforehand: a nib
    connecting the delegate loads and the bar keeps its controller; so by key
    and by the setter; Foundation's setter by key alone reaches the refusal on
    the setter as it comes and raises past it once primed, which is the way
    the second place covers; another tab bar controller for a delegate, and a
    key the bar has not, are raised on; a bar no controller manages takes the
    new delegate.
    """
    print("\na managed tab bar refuses another delegate by key too")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = "dispatch_once(&tab_bar_delegate_once, ^{\n"
    at = src.find(head)
    check("the refusal is where the cut looks for it", at >= 0, True)
    if at < 0:
        return
    body = src[at + len(head):src.index("\n    });\n", at)]
    check("...and asks UIKit's connection nothing, by name or by key",
          ("UIRuntimeOutletConnection" in body, '@"source"' in body, '@"destination"' in body,
           '@"label"' in body, "@selector(connect)" in body),
          (False, False, False, False, False))
    error, answers = _catalyst_run(_TAB_BAR_DELEGATE_DRIVER.replace("//@@CUT@@", body), "tab_bar_delegate")
    said = dict(answers)
    check("the refusal builds and runs with Mac Catalyst's UIKit", error, "")
    for phase in ("as it comes", "primed"):
        check(f"{phase}: a nib connecting a managed bar's delegate loads, and the bar keeps its controller",
              (said.get(f"{phase}, a nib connecting the delegate"), said.get(f"{phase}, by key"),
               said.get(f"{phase}, by the setter")),
              ("no raise, delegate its controller",) * 3)
        check(f"{phase}: another tab bar controller, and a key the bar has not, are raised on",
              (said.get(f"{phase}, another tab bar controller by key"),
               said.get(f"{phase}, a key the bar has not")),
              ("raised NSInternalInconsistencyException, delegate its controller",
               "raised NSUnknownKeyException"))
        check(f"{phase}: a bar no controller manages takes the new delegate",
              said.get(f"{phase}, a bar no controller manages, by key"), "no raise, delegate the new one")
    check("Foundation's setter by key reaches the refusal on the setter only until it was looked up first",
          (said.get("as it comes, by Foundation's setter by key alone"),
           said.get("primed, by Foundation's setter by key alone")),
          ("no raise", "raised NSInternalInconsistencyException"))


_KINDLESS_SEGUE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_kindless_segue_is_told_by_uikits_refusal: what -[UIStoryboardSegue
// perform] does in place of UIKit's, cut out of
// core/src/bridge/objc_bridge/bind_classes.mm as it stands and run on Mac
// Catalyst's UIKit, beside the rule it replaced -- the segue's
// _performHandler ivar, which no header has and is read here only to
// compare.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include "ios32/framework_object.h"

static void install() {
//@@CUT@@
}

// A source that says what it was asked to present, as no window is open.
@interface Presenter : UIViewController
@property(nonatomic, assign) UIViewController* shown;
@end
@implementation Presenter
- (void)presentViewController:(UIViewController*)vc animated:(BOOL)a completion:(void (^)(void))done {
    _shown = vc;
}
@end
@interface OwnSegue : UIStoryboardSegue
@end
@implementation OwnSegue
- (void)perform { printf("its own -perform: ran\n"); }
@end
@interface BareSegue : UIStoryboardSegue
@end
@implementation BareSegue
@end

static bool beforeWouldShow(UIStoryboardSegue* s) {
    Ivar handler = class_getInstanceVariable([UIStoryboardSegue class], "_performHandler");
    return object_getClass(s) == [UIStoryboardSegue class] && handler && !object_getIvar(s, handler);
}

static void perform(const char* what, UIStoryboardSegue* s, const char* (^after)(void)) {
    const bool before = beforeWouldShow(s);
    NSString* out = nil;
    @try {
        [s perform];
        out = @"no raise";
    } @catch (NSException* e) {
        out = [NSString stringWithFormat:@"raised %@ (%@)", e.name, e.reason];
    }
    printf("%s: %s, %s; before %s\n", what, out.UTF8String, after(), before ? "shown" : "performed");
}

int main() {
    @autoreleasepool {
        install();
        UIViewController* root = [[UIViewController new] autorelease];
        UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:root];
        UIViewController* to = [[UIViewController new] autorelease];
        perform("no handler, in a navigation controller",
                [[UIStoryboardSegue alloc] initWithIdentifier:@"a" source:root destination:to], ^const char*() {
                    return nav.topViewController == to && nav.viewControllers.count == 2 ? "pushed" : "not pushed";
                });
        Presenter* from = [[Presenter new] autorelease];
        UIViewController* shown = [[UIViewController new] autorelease];
        perform("no handler, in no navigation controller",
                [[UIStoryboardSegue alloc] initWithIdentifier:@"b" source:from destination:shown], ^const char*() {
                    return from.shown == shown ? "presented" : "not presented";
                });
        __block int ran = 0;
        Presenter* quiet = [[Presenter new] autorelease];
        perform("a handler",
                [UIStoryboardSegue segueWithIdentifier:@"c" source:quiet destination:shown performHandler:^{ ++ran; }],
                ^const char*() { return ran == 1 && !quiet.shown ? "the handler ran" : "the handler did not run"; });
        perform("a handler that raises",
                [UIStoryboardSegue segueWithIdentifier:@"d" source:quiet destination:shown performHandler:^{
                    [NSException raise:NSInternalInconsistencyException format:@"the handler's own"];
                }],
                ^const char*() { return !quiet.shown ? "nothing shown" : "shown"; });
        perform("a class with its own -perform",
                [[OwnSegue alloc] initWithIdentifier:@"e" source:quiet destination:shown],
                ^const char*() { return !quiet.shown ? "nothing shown" : "shown"; });
        perform("a class with none and no handler",
                [[BareSegue alloc] initWithIdentifier:@"f" source:quiet destination:shown],
                ^const char*() { return !quiet.shown ? "nothing shown" : "shown"; });
    }
    return 0;
}
"""


@tier("mac")
def check_a_kindless_segue_is_told_by_uikits_refusal() -> None:
    """A segue with no handler is told by the refusal UIKit raises, not by an ivar.

    A plain UIStoryboardSegueTemplate names only its destination, so the
    segue made is the abstract UIStoryboardSegue with no perform handler, and
    today's UIKit raises from inside the button's action; such a segue is
    shown instead. Whether it had a handler was read from the segue's
    _performHandler ivar, which no header has. The segue is performed as
    UIKit performs it now, and the refusal -- NSInternalInconsistencyException
    with a reason that says the segue has no handler -- is what is caught.
    -perform raises it before it does anything else: its code, in iOS 16.4's
    UIKit and in Mac Catalyst's, calls the handler where there is one and
    otherwise only makes the exception and throws it.

    Cut out as it stands and run on Mac Catalyst's UIKit beside the ivar: a
    segue with no handler is pushed inside a navigation controller and
    presented outside one, as the ivar decided; one with a handler runs it;
    a handler's own raise, a class with its own -perform and a class of its
    own with none are left to UIKit, as before.
    """
    print("\na kindless segue is told by UIKit's refusal")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = "dispatch_once(&segue_once, ^{\n"
    at = src.find(head)
    check("the segue's rule is where the cut looks for it", at >= 0, True)
    if at < 0:
        return
    body = src[at + len(head):src.index("\n    });\n", at)]
    check("...and reads no ivar of the segue's",
          ("_performHandler" in body, "class_getInstanceVariable" in body, "object_getIvar" in body),
          (False, False, False))
    error, answers = _catalyst_run(_KINDLESS_SEGUE_DRIVER.replace("//@@CUT@@", body), "kindless_segue")
    said = dict(answers)
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    check("a segue with no handler is shown, pushed or presented, as the ivar decided",
          (said.get("no handler, in a navigation controller"), said.get("no handler, in no navigation controller")),
          ("no raise, pushed; before shown", "no raise, presented; before shown"))
    check("...one with a handler runs it, as before",
          said.get("a handler"), "no raise, the handler ran; before performed")
    check("...and a handler's own raise, and the classes of the app's own, are left to UIKit",
          (said.get("a handler that raises"), said.get("its own -perform"),
           said.get("a class with its own -perform"), said.get("a class with none and no handler")),
          ("raised NSInternalInconsistencyException (the handler's own), nothing shown; before performed",
           "ran",
           "no raise, nothing shown; before performed",
           "raised NSInternalInconsistencyException (Could not perform segue with identifier 'f'. A segue "
           "must either have a performHandler or it must override -perform.), nothing shown; before performed"))


_ARCHIVED_RESIZE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_controllers_archive_says_whether_its_view_is_resized: what the
// bridge answers for a controller's autoresizesArchivedViewToFullSize -- the
// note UIViewController's -initWithCoder: takes and the rule that reads it,
// cut out of core/src/bridge/objc_bridge/bind_classes.mm and call_guest.mm as
// they stand -- beside the flag UIKit keeps, which no header has and is asked
// here only to compare, on Mac Catalyst's UIKit.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <set>
#include <string>
#include <utility>

namespace ios32 {
typedef unsigned char GuestBOOL;
}

// The session: which methods are the guest's own.
struct ObjCBridge {
    std::set<std::pair<const void*, std::string>> imps;
    bool guestImplements(void* obj, const char* name) const {
        for (Class c = object_getClass((id)obj); c; c = class_getSuperclass(c))
            if (imps.count({(const void*)c, name})) return true;
        return false;
    }
};
static ObjCBridge* g_bridge;
static void freshControllerInitialised(const void*) {}

//@@RULE@@

static void install() {
//@@HOOK@@
}

static int uikits(id vc) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(vc, sel_registerName("autoresizesArchivedViewToFullSize")) ? 1 : 0;
}
static void setUIKits(id vc, BOOL on) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, sel_registerName("setAutoresizesArchivedViewToFullSize:"), on);
}
static void say(const char* what, UIViewController* vc) {
    printf("%s: UIKit %d, rule %d\n", what, vc ? uikits(vc) : -1, vc ? (archivedViewResizes(vc) ? 1 : 0) : -1);
}

static Class guestClass(const char* name, Class super) {
    Class c = objc_allocateClassPair(super, name, 0);
    objc_registerClassPair(c);
    return c;
}

static NSArray* topLevel(NSData* data) {
    return [[UINib nibWithData:data bundle:nil] instantiateWithOwner:nil options:nil];
}
static NSData* keyedNib(UIViewController* vc) {
    NSKeyedArchiver* a = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
    [a encodeObject:@[vc] forKey:@"UINibTopLevelObjectsKey"];
    [a encodeObject:@[vc] forKey:@"UINibObjectsKey"];
    [a encodeObject:@[] forKey:@"UINibConnectionsKey"];
    [a encodeObject:@[] forKey:@"UINibVisibleWindowsKey"];
    [a finishEncoding];
    return a.encodedData;
}
// A nib in the NIBArchive form, written by UIKit's own UINibEncoder, which
// no header has: what a compiled nib of iOS 4 and later is.
static NSData* compiledNib(UIViewController* vc) {
    NSMutableData* md = [NSMutableData data];
    id e = [[objc_getClass("UINibEncoder") alloc] initForWritingWithMutableData:md];
    [e encodeObject:@[vc] forKey:@"UINibTopLevelObjectsKey"];
    [e encodeObject:@[vc] forKey:@"UINibObjectsKey"];
    [e encodeObject:@[] forKey:@"UINibConnectionsKey"];
    [e encodeObject:@[] forKey:@"UINibVisibleWindowsKey"];
    [e finishEncoding];
    return md;
}
static UIViewController* plainlyDecoded(UIViewController* vc) {
    NSKeyedArchiver* a = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
    [a encodeObject:vc forKey:@"root"];
    [a finishEncoding];
    NSKeyedUnarchiver* u = [[NSKeyedUnarchiver alloc] initForReadingFromData:a.encodedData error:nil];
    u.requiresSecureCoding = NO;
    return [u decodeObjectForKey:@"root"];
}

int main() {
    @autoreleasepool {
        g_bridge = new ObjCBridge;
        install();
        Class guest = guestClass("GuestController", [UIViewController class]);
        Class guest_table = guestClass("GuestTableController", [UITableViewController class]);
        struct Kind { const char* name; UIViewController* (^make)(void); };
        Kind kinds[] = {
            {"a view controller", ^UIViewController*() { return [[UIViewController alloc] initWithNibName:nil bundle:nil]; }},
            {"a guest's controller", ^UIViewController*() { return [[guest alloc] initWithNibName:@"Guest" bundle:nil]; }},
            {"a guest's table controller", ^UIViewController*() { return [[guest_table alloc] initWithStyle:UITableViewStylePlain]; }},
            {"a navigation controller", ^UIViewController*() { return [[UINavigationController alloc] init]; }},
            {"a tab bar controller", ^UIViewController*() { return [[UITabBarController alloc] init]; }},
        };
        for (const Kind& k : kinds) {
            std::string n = k.name;
            say((n + ", made in code").c_str(), k.make());
            for (int on = 0; on < 2; ++on) {
                const std::string flag = on ? ", on" : ", off";
                UIViewController* vc = k.make();
                setUIKits(vc, on);
                say((n + flag + ", in a keyed nib").c_str(), [topLevel(keyedNib(vc)) firstObject]);
                say((n + flag + ", in a compiled nib").c_str(), [topLevel(compiledNib(vc)) firstObject]);
                say((n + flag + ", decoded alone").c_str(), plainlyDecoded(vc));
            }
        }
        // A guest controller with a method of its own for the flag, which
        // answers a byte.
        Class own = guestClass("GuestWithItsOwnFlag", [UIViewController class]);
        class_addMethod(own, sel_registerName("autoresizesArchivedViewToFullSize"),
                        imp_implementationWithBlock(^signed char(id self) { return 1; }), "c@:");
        g_bridge->imps.insert({(const void*)own, "autoresizesArchivedViewToFullSize"});
        say("a guest controller made in code that answers yes itself", [[own alloc] initWithNibName:nil bundle:nil]);
        // UIKit's setter, which no header has, turned after the controller
        // was made: the one way the two part.
        UIViewController* turned = [[guest alloc] initWithNibName:nil bundle:nil];
        setUIKits(turned, YES);
        say("a controller made in code and turned on with UIKit's setter", turned);
    }
    return 0;
}
"""


@tier("mac")
def check_a_controllers_archive_says_whether_its_view_is_resized() -> None:
    """A controller's autoresizesArchivedViewToFullSize is read from its archive, not asked of UIKit.

    fitArchivedViewToScreen asks whether IB's "Resize View
    From NIB" was on for the controller, and asked UIKit's own getter, which
    no header has. UIKit decodes a controller with the flag on unless its
    archive holds UIAutoresizesArchivedViewToFullSize, written only to turn
    it off, and a controller made in code has it off. So UIViewController's
    -initWithCoder: notes what the archive says, through NSCoder's own
    -containsValueForKey: and -decodeBoolForKey:, and archivedViewResizes
    answers the note; a guest controller with a method of its own for the
    flag is asked that, as before.

    Cut out as it stands and run on Mac Catalyst's UIKit beside the flag UIKit
    keeps: for a view controller, controllers of classes made at run time as
    the guest's are, a navigation controller and a tab bar controller, made in
    code and decoded with the flag on and off from a keyed nib, from a nib in
    the NIBArchive form UIKit's own encoder writes, and from an archive alone,
    the rule answers what UIKit holds; a guest's own method answers for
    itself. The one way the two part is UIKit's setter, which no header has,
    sent after the controller was made: that is not seen.
    """
    print("\na controller's archive says whether its view is resized")
    src = read_source("core/src/bridge/objc_bridge.mm")

    def cut(head: str, end: str = "\n}\n") -> str:
        at = src.find(head)
        return src[at:src.index(end, at) + len(end)] if at >= 0 else ""
    rule = [cut("static bool controllerSays(UIViewController* vc, const char* name, bool otherwise) {"),
            "static char kIos32ArchivedViewResizes;\n",
            cut("static void noteTheArchivedResize(id made, NSCoder* coder) {"),
            cut("static bool archivedViewResizes(UIViewController* vc) {")]
    head = "dispatch_once(&fresh_once, ^{\n"
    at = src.find(head)
    hook = src[at + len(head):src.index("\n    });\n", at)] if at >= 0 else ""
    check("the note and the rule are where the cut looks for them",
          (all(rule), "static char kIos32ArchivedViewResizes;" in src, bool(hook),
           "noteTheArchivedResize(made, (NSCoder*)coder);" in hook),
          (True, True, True, True))
    fit = cut("static void fitArchivedViewToScreen(UIViewController* vc, NSString* nib) {")
    check("...and the fit asks the rule, never UIKit's getter",
          ("const bool resizes = archivedViewResizes(vc), in_container" in fit,
           'says("autoresizesArchivedViewToFullSize"' in src,
           'controllerSays(vc, "autoresizesArchivedViewToFullSize", true)' in rule[3]
           and 'b->guestImplements((void*)vc, "autoresizesArchivedViewToFullSize")' in rule[3]),
          (True, False, True))
    if not all(rule) or not hook:
        return
    driver = _ARCHIVED_RESIZE_DRIVER.replace("//@@RULE@@", "\n".join(rule)).replace("//@@HOOK@@", hook)
    error, answers = _catalyst_run(driver, "archived_resize")
    said = dict(answers)
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    kinds = ("a view controller", "a guest's controller", "a guest's table controller",
             "a navigation controller", "a tab bar controller")
    for kind in kinds:
        cases = [f"{kind}, made in code"] + [f"{kind}, {flag}, {how}" for flag in ("off", "on")
                                             for how in ("in a keyed nib", "in a compiled nib", "decoded alone")]
        check(f"{kind}: made in code off, decoded as its archive says, the rule as UIKit holds it",
              tuple(said.get(c) for c in cases),
              ("UIKit 0, rule 0",) + ("UIKit 0, rule 0",) * 3 + ("UIKit 1, rule 1",) * 3)
    check("a guest controller that answers the flag itself is asked it",
          said.get("a guest controller made in code that answers yes itself"), "UIKit 1, rule 1")
    check("...and UIKit's setter, sent after the controller was made, is not seen",
          said.get("a controller made in code and turned on with UIKit's setter"), "UIKit 1, rule 0")


# What is named weakly or kept for a time, cut out of the camera's, the store's and the navigation controllers' parts.
_NAMED_AND_KEPT_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
static int gone;
@interface Counted : NSObject @end
@implementation Counted
- (void)dealloc { ++gone; [super dealloc]; }
@end
@interface Failed : NSObject { id ios32_payment; id ios32_error; } @end
@implementation Failed
- (void)dealloc { ++gone; [ios32_payment release]; [ios32_error release]; [super dealloc]; }
@end
static Class failedTransactionClass() { return [Failed class]; }
@interface Observer : NSObject { @public id told; } @end
@implementation Observer
- (void)paymentQueue:(id)queue updatedTransactions:(NSArray*)list { told = list.firstObject; }
@end
@interface CountedController : UIViewController @end
@implementation CountedController
- (void)dealloc { ++gone; [super dealloc]; }
@end
//@@CUT@@
static UIViewController* holderOf(const void* inner) {
    //@@HOLDER@@
    return holder;
}
static void say(const char* what, long n) { printf("%s: %ld\n", what, n); }
static void turn() {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}
int main() {
    // The camera's session and output.
    void* slot = nullptr;
    @autoreleasepool {
        id one = [Counted new];
        nameWeakly(&slot, one);
        id held = (id)namedRetained(&slot);
        say("a named object is answered", held == one);
        [held release];
        [one release];
    }
    say("...and naming it does not keep it", gone);
    say("...nor is it answered once it has gone", namedRetained(&slot) == nullptr);
    nameWeakly(&slot, nullptr);
    // The transaction of a payment that failed here.
    gone = 0;
    Observer* observer = [Observer new];
    @autoreleasepool {
        failThePayment(nil, [[NSObject new] autorelease], 4, @"no", ^{ return @[ observer ]; });
        turn();
    }
    say("a transaction the app was told of and has not finished is there", observer->told && !gone);
    @autoreleasepool { finishedTransaction(observer->told); }
    say("...and goes as the app finishes it", gone);
    say("...nothing being kept", (long)unfinishedTransactions().count);
    // The plain controller round a navigation controller.
    gone = 0;
    @autoreleasepool {
        UINavigationController* inner = [[UINavigationController alloc]
            initWithRootViewController:[[CountedController new] autorelease]];
        @autoreleasepool {
            UIViewController* holder = holderOf(inner);
            [holder retain];
            say("the same holder for the same controller", holderOf(inner) == holder);
            [holder release];
        }
        say("a holder that went is not found again", inner.parentViewController == nil);
        UIViewController* parent = [[UIViewController new] autorelease];
        [parent addChildViewController:inner];
        say("...nor is a parent of the guest's own taken for one", holderOf(inner) != parent);
        [inner release];
    }
    turn();
    say("...and what is in it goes with it", gone);
}
"""


@tier("mac")
def check_what_is_named_or_kept_for_the_guest_goes_in_its_time() -> None:
    """The camera's session, a failed payment's transaction and a navigation controller's holder.

    Each was a bare pointer or a reference nobody gave back, right for as long
    as the handle table held whatever the guest was handed.
    """
    print("\nwhat is named or kept for the guest goes in its time")
    camera = read_source("core/src/bridge/objc_bridge/camera_windows_register.mm")
    cut = camera[camera.index('extern "C" id objc_storeWeakOrNil('):
                 camera.index("void ObjCBridge::nameCameraDelegate(")].replace("ObjCBridge::", "static_")
    cut = cut.replace("void static_nameWeakly", "static void nameWeakly")
    cut = cut.replace("void* static_namedRetained", "static void* namedRetained")
    store = read_source("core/src/bridge/objc_bridge/purchases.mm")
    cut += store[store.index("static NSMutableArray* unfinishedTransactions() {"):
                 store.index("// The App Store itself, for a standalone app.")]
    body = read_source("core/src/bridge/objc_bridge/msgsend_body_3.mm")
    holder = body[body.index("static const char kHolder = 0;"):]
    holder = holder[:holder.index("cpu.r[2] = handleFor((void*)holder);")]
    error, answers = _catalyst_run(_NAMED_AND_KEPT_DRIVER.replace("//@@CUT@@", cut)
                                   .replace("//@@HOLDER@@", holder), "named_and_kept")
    check("the program builds and runs", error, "")
    said = dict(answers)
    for name in ("a named object is answered", "...and naming it does not keep it",
                 "...nor is it answered once it has gone",
                 "a transaction the app was told of and has not finished is there",
                 "...and goes as the app finishes it", "the same holder for the same controller",
                 "a holder that went is not found again",
                 "...nor is a parent of the guest's own taken for one", "...and what is in it goes with it"):
        check(name, said.get(name), "1")
    check("...nothing being kept", said.get("...nothing being kept"), "0")


_SHARED_VIEW_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_view_for_a_second_controller_is_let_go_by_the_setter_alone: one
// view given to two controllers, on Mac Catalyst's UIKit, before and after
// the replacement of -[UIViewController setView:] cut out of
// core/src/bridge/objc_bridge/bind_classes.mm as it stands is put on; and
// what UIView answers for the selector the bridge's message path sent.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <string>
#include <unordered_map>
#include <unordered_set>

// The bridge as the setter tells it: which controller had the view, and which
// has it now.
struct ObjCBridge {
    std::unordered_set<const void*> rotation_told_;
    std::unordered_map<const void*, long> rotation_accepted_, turned_in_window_;
//@@TOLD@@
};
static ObjCBridge* live() {
    static ObjCBridge one;
    return &one;
}

// A view that says it is in a window: a window itself wants an application.
static id g_window = nil;
@interface ViewInAWindow : UIView
@end
@implementation ViewInAWindow
- (UIWindow*)window {
    // Once: UIKit's own setter asks it too, afterwards, and makes use of it.
    id once = g_window;
    g_window = nil;
    return once;
}
@end

static void install() {
//@@CUT@@
}

static std::string outcome(void (^b)(void)) {
    @try {
        b();
        return "no raise";
    } @catch (NSException* e) {
        return std::string("raised ") + e.name.UTF8String;
    }
}

static const char* who(id o, id first, id second) {
    return o == first ? "the first" : o == second ? "the second" : o ? "another" : "none";
}

int main() {
    @autoreleasepool {
        printf("UIView answers _setViewDelegate as a selector with an argument: %s\n",
               [UIView instancesRespondToSelector:sel_registerName("_setViewDelegate:")] ? "yes" : "no");
        UIViewController* a = [[UIViewController alloc] init];
        UIViewController* b = [[UIViewController alloc] init];
        UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
        a.view = v;
        printf("UIKit's own, a view given to a second controller: %s\n", outcome(^{ b.view = v; }).c_str());
        UIViewController* c = [[UIViewController alloc] init];
        UIViewController* d = [[UIViewController alloc] init];
        UIView* w = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
        c.view = w;
        c.view = nil;
        printf("UIKit's own, the first controller let go of it first by its setter: %s, the first keeps "
               "it %s\n",
               outcome(^{ d.view = w; }).c_str(), c.viewIfLoaded == w ? "yes" : "no");
        install();
        UIViewController* e = [[UIViewController alloc] init];
        UIViewController* f = [[UIViewController alloc] init];
        UIView* x = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
        e.view = x;
        const std::string given = outcome(^{ f.view = x; });
        printf("replaced, a view given to a second controller: %s, the first keeps it %s, the second has it "
               "%s, its next responder %s\n",
               given.c_str(), e.viewIfLoaded == x ? "yes" : "no", f.viewIfLoaded == x ? "yes" : "no",
               who(x.nextResponder, e, f));
        printf("replaced, the same view given to its controller again: %s, its next responder %s\n",
               outcome(^{ f.view = x; }).c_str(), who(x.nextResponder, e, f));
        printf("replaced, the same view given to the first again: %s, its next responder %s\n",
               outcome(^{ e.view = x; }).c_str(), who(x.nextResponder, e, f));
        const char* const how[] = {"in no window", "in a window, the first not turned", "in a window, the first turned",
                                   "in a window, the first turned as it went in"};
        for (int i = 0; i < 4; ++i) {
            UIViewController* g = [[UIViewController alloc] init];
            UIViewController* h = [[UIViewController alloc] init];
            UIView* y = [[ViewInAWindow alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
            g.view = y;
            ObjCBridge* const told = live();
            told->rotation_accepted_.clear(), told->turned_in_window_.clear(), told->rotation_told_.clear();
            if (i != 1) told->rotation_accepted_[(__bridge const void*)g] = 4;
            if (i != 1 && i != 2) told->turned_in_window_[(__bridge const void*)g] = -4;
            g_window = i ? [NSObject new] : nil;
            h.view = y;
            g_window = nil;
            const void* const it = (__bridge const void*)h;
            const auto at = [&](const std::unordered_map<const void*, long>& m) {
                const auto there = m.find(it);
                return there == m.end() ? 0 : there->second;
            };
            printf("%s, the second: told %zu, turned to %ld, there %ld\n", how[i], told->rotation_told_.count(it),
                   at(told->rotation_accepted_), at(told->turned_in_window_));
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_view_for_a_second_controller_is_let_go_by_the_setter_alone() -> None:
    """A view the guest gives a second controller is let go of in -[UIViewController setView:] alone.

    Today's UIKit raises where the era let the later controller have the view:
    "A view can only be associated with at most one view controller at a
    time!". The bridge replaces UIViewController's -setView: to clear the
    view's pointer to the first controller before UIKit's own runs. The
    message path also sent the view -_setViewDelegate:nil, where the view
    answered it, as the guest's -setView: went by: no runtime read has that
    selector -- iOS 16.4's UIKitCore has neither it nor
    -__setViewDelegate:, and iOS 27.3's and Mac Catalyst 26.7's have only
    -__setViewDelegate: -- so the arm did nothing, and it is gone; the
    replaced setter is reached by the same send.

    Cut out as it stands and run on Mac Catalyst's UIKit: UIKit's own setter
    raises for the second controller; the first controller's -setView:nil,
    the published way to let go, avoids the raise but takes the view from the
    first, which the era did not; with the replacement there is no raise, the
    first keeps its view, the second has it and is its next responder; and
    UIView does not answer -_setViewDelegate:. On the tree before, the source
    still sends it.
    """
    print("\na view for a second controller is let go by the setter alone")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the bridge sends _setViewDelegate: nowhere, and the message path lets the view go nowhere else",
          ("_setViewDelegate:" in src, "// A view handed to a second controller while the first still has it" in src),
          (False, False))
    head = "dispatch_once(&shared_view_once, ^{\n"
    at = src.find(head)
    check("the replaced setter is where the cut looks for it", at >= 0, True)
    if at < 0:
        return
    body = src[at + len(head):src.index("\n    });\n", at)]
    told = _part(read_source("core/include/ios32/objc_bridge/sends_classes.h"),
                 "    void aLaterControllerHasItsView(const void* earlier, const void* later) {", "\n    }\n")
    error, answers = _catalyst_run(
        _SHARED_VIEW_DRIVER.replace("//@@CUT@@", body).replace("//@@TOLD@@", told + "\n    }\n" if told else ""),
        "shared_view")
    said = dict(answers)
    check("the setter builds and runs with Mac Catalyst's UIKit", error, "")
    check("UIView does not answer -_setViewDelegate:",
          said.get("UIView answers _setViewDelegate as a selector with an argument"), "no")
    check("UIKit's own setter raises for a second controller, and the first controller's -setView:nil takes "
          "the view from it",
          (said.get("UIKit's own, a view given to a second controller"),
           said.get("UIKit's own, the first controller let go of it first by its setter")),
          ("raised UIViewControllerHierarchyInconsistency", "no raise, the first keeps it no"))
    check("with the replacement: no raise, the first keeps its view, the second has it and is its next responder",
          (said.get("replaced, a view given to a second controller"),
           said.get("replaced, the same view given to its controller again")),
          ("no raise, the first keeps it yes, the second has it yes, its next responder the second",
           "no raise, its next responder the second"))
    # fw.shared.view.back, on an iPhone 5.
    check("...and stays the second's when the first is given it once more",
          said.get("replaced, the same view given to the first again"), "no raise, its next responder the second")
    # An iPhone 5 asked and told the first alone there: fw.shared.view.after.
    check("...and the second hears nothing of a turn the first was told with the view in its window",
          tuple(said.get(f"{k}, the second") for k in ("in no window", "in a window, the first not turned",
                                                       "in a window, the first turned",
                                                       "in a window, the first turned as it went in")),
          ("told 0, turned to 0, there 0", "told 0, turned to 0, there 0", "told 1, turned to 4, there 0",
           "told 1, turned to 4, there -4"))


_PAGE_WITHIN_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_view_in_another_controllers_is_not_turned_by_itself: the telling cut out of
// core/src/bridge/objc_bridge/run_loop_chrome.mm as it stands, with controllers and
// views of Mac Catalyst's UIKit in an upright window of a plain view's.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <functional>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>

@interface PlainWindow : UIView
@property(nonatomic, assign) UIViewController* rootViewController;
@end
@implementation PlainWindow
@end
// Which plain window a view is in: the cut asks -plainWindow where it asks -window.
@interface UIView (InPlain)
@property(nonatomic, readonly) PlainWindow* plainWindow;
@end
@implementation UIView (InPlain)
- (PlainWindow*)plainWindow {
    UIView* v = self;
    while (v && ![v isKindOfClass:PlainWindow.class]) v = v.superview;
    return (PlainWindow*)v;
}
@end
#define NSLog(...) ((void)0)
typedef BOOL GuestBOOL;

static id g_launchers;
struct TurnTeller {
    struct Telling {
        explicit Telling(TurnTeller&) {}
        ~Telling() {}
    };
};
struct ObjCBridge {
    bool embedded_ = true, shut_down_ = false, died_ = false, one_controller_turned_ = false;
    std::unordered_set<const void*> rotation_told_;
    std::unordered_map<const void*, std::shared_ptr<std::function<void()>>> rotation_waiting_;
    std::unordered_map<const void*, long> rotation_accepted_;
    TurnTeller turn_teller_;
    void tellDelegateWhichWayUp() {}
    bool controllerTurnedTo(const void* c, long to) {
        const auto it = rotation_accepted_.find(c);
        return it != rotation_accepted_.end() && it->second == to;
    }
    bool guestImplements(void*, const char*) { return false; }
    void* firstControllerIn(void*) { return nullptr; }
    bool isLauncherController(void* c) { return c && c == (void*)g_launchers; }
    void tellControllerWhichWayUp(void* receiver, bool came_again = false);
    bool tellControllerNow(void* controller);
    void notePagesTold(void*, long, bool) {}
};
static long hostInterfaceOrientation() { return UIInterfaceOrientationLandscapeRight; }
static double guestLinkedSdkTold() { return 4.3; }
static bool screenFollowsOrientation() { return false; }
static bool aRootRefusesTheBarOrientation(int, bool, unsigned long) { return false; }
static bool keepsItsUprightView(const void*) { return false; }
static bool layAcrossAgain(PlainWindow*, double, double) { return false; }
static bool isASlantNoTurnMeant(double, double, double, double, double, double) { return false; }
static bool isARootTurnUIKitSetOutright(double, double, double, double, double, double, double, double, double, double) {
    return false;
}
static bool aViewIsLaidOutOnItsSide(void*) { return false; }
static bool aLevelViewLiesAcross(double, double, double, double) { return false; }
static bool turnALevelViewLyingAcross(UIView*, CGSize, bool) { return false; }
static bool aSelfTurnedViewIsToldTheTurn(double, double, double, double, bool, bool, bool, bool, bool, bool, bool) { return true; }
static long orientationTurnedFrom(bool, long, long) { return 1; }
static void resizeKeepingWhatFits(void*, double, double, const std::function<void()>& resize) { resize(); }
namespace ios32 { static const char* screenOverride() { return "320x568"; } }
using ios32::screenOverride;

//@@CUT@@

static std::string g_heard;
static int g_asked;
@interface Page : UIViewController
@property(nonatomic) BOOL refuses;
@property(nonatomic) BOOL draws;
@property(nonatomic, copy) NSString* called;
@end
// A view that draws with GL, and says when it is laid out.
@interface Drawn : UIView
@end
@implementation Drawn
+ (Class)layerClass {
    return NSClassFromString(@"CAMetalLayer");
}
- (void)layoutSubviews {
    char out[48];
    snprintf(out, sizeof out, "laid %.0fx%.0f, ", self.bounds.size.width, self.bounds.size.height);
    g_heard += out;
}
@end
@implementation Page
- (void)loadView {
    UIView* const v = [[(self.draws ? Drawn.class : UIView.class) alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = v;
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    ++g_asked;
    return !self.refuses && o == UIInterfaceOrientationLandscapeRight;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    g_heard += std::string(self.called.UTF8String) + " will, ";
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    g_heard += std::string(self.called.UTF8String) + " turns, ";
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    g_heard += std::string(self.called.UTF8String) + " did, ";
}
@end

// One that says nothing of the orientation.
@interface Silent : UIViewController
@end
@implementation Silent
- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
}
@end

static Page* made(NSString* called) {
    Page* const p = [[Page alloc] init];
    p.called = called;
    return p;
}
static std::string place(UIView* v) {
    char out[96];
    const CGAffineTransform t = v.transform;
    snprintf(out, sizeof out, "%.0fx%.0f [%.0f %.0f %.0f %.0f]", v.bounds.size.width, v.bounds.size.height, t.a + 0.0,
             t.b + 0.0, t.c + 0.0, t.d + 0.0);
    return out;
}
static void say(const char* what, UIView* page, UIView* held) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    printf("%s: page %s, held %s, heard %s\n", what, place(page).c_str(), place(held).c_str(), g_heard.c_str());
    g_heard.clear();
}

int main() {
    @autoreleasepool {
        // A page of the app's with a view between the two, as an app nests them.
        auto pair = ^(Page* page, Page* held) {
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [w addSubview:page.view];
            UIView* const between = [[UIView alloc] initWithFrame:page.view.bounds];
            between.autoresizingMask = page.view.autoresizingMask;
            [page.view addSubview:between];
            [between addSubview:held.view];
        };
        {
            ObjCBridge b;
            Page *const page = made(@"page"), *const held = made(@"held");
            pair(page, held);
            b.tellControllerWhichWayUp((void*)held);
            b.tellControllerWhichWayUp((void*)page);
            say("the held one told first", page.view, held.view);
        }
        {
            ObjCBridge b;
            Page *const page = made(@"page"), *const held = made(@"held");
            pair(page, held);
            b.tellControllerWhichWayUp((void*)held);
            say("the page never told by anyone", page.view, held.view);
        }
        {
            ObjCBridge b;
            Page *const page = made(@"page"), *const held = made(@"held");
            page.refuses = YES;
            held.draws = YES;  // told of the turn, but turned by none: not laid out for it
            pair(page, held);
            b.tellControllerWhichWayUp((void*)held);
            b.tellControllerWhichWayUp((void*)page);
            say("the page refuses", page.view, held.view);
            const int before = g_asked;
            b.tellControllerWhichWayUp((void*)page);
            say("...asked for its view once more", page.view, held.view);
            printf("...and asked of the orientation again: %s\n", g_asked == before ? "no" : "yes");
        }
        {
            ObjCBridge b;
            Page *const page = made(@"page"), *const held = made(@"held");
            pair(page, held);
            g_launchers = page;
            b.tellControllerWhichWayUp((void*)held);
            say("the page is the launcher's", page.view, held.view);
            g_launchers = nil;
        }
        {
            ObjCBridge b;
            Page *const page = made(@"page"), *const held = made(@"held");
            pair(page, held);
            b.tellControllerWhichWayUp((void*)page);
            b.rotation_accepted_[(const void*)page] = hostInterfaceOrientation();
            say("turned by another road while it waited", page.view, held.view);
        }
        {
            ObjCBridge b;
            Page *const page = made(@"page"), *const held = made(@"held");
            pair(page, held);
            b.tellControllerWhichWayUp((void*)page, true);
            b.tellControllerWhichWayUp((void*)page, true);
            say("presented", page.view, held.view);
            // As UIKit has it when it comes once more.
            auto level = ^{
                page.view.transform = CGAffineTransformIdentity;
                page.view.frame = CGRectMake(0, 0, 320, 568);
            };
            level();
            b.tellControllerWhichWayUp((void*)page);
            say("asked for its view after that", page.view, held.view);
            b.tellControllerWhichWayUp((void*)page, true);
            say("presented again", page.view, held.view);
            b.tellControllerWhichWayUp((void*)page, true);
            say("...and once more with its turn on it", page.view, held.view);
        }
        {
            ObjCBridge b;
            Silent* const page = [[Silent alloc] init];
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [w addSubview:page.view];
            b.tellControllerWhichWayUp((void*)page, true);
            say("one that says nothing of it", page.view, page.view);
        }
        auto noted = ^(UIView* v) {
            NSValue* const from = [v.layer valueForKey:@"ios32EraTurnedFrom"];
            return from ? NSStringFromCGSize(from.CGSizeValue).UTF8String : "nothing";
        };
        for (BOOL refuses : {NO, YES}) {
            ObjCBridge b;
            Page* const page = made(@"page");
            page.draws = YES;
            page.refuses = refuses;
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [w addSubview:page.view];
            UIView* const small = [[Drawn alloc] initWithFrame:CGRectMake(0, 0, 100, 60)];
            [w layoutIfNeeded];
            [page.view layoutIfNeeded];
            g_heard.clear();
            [page.view setNeedsLayout];
            b.tellControllerWhichWayUp((void*)page);
            say(refuses ? "one that draws and refuses" : "one that draws", page.view, page.view);
            printf("noted on it, %s: %s\n", refuses ? "refusing" : "turned", noted(page.view));
            [page.view addSubview:small];
            noteTheUprightShape(page.view, page.view.bounds.size);
            printf("noted on a part of it, %s: %s\n", refuses ? "refusing" : "turned", noted(small));
        }
        for (BOOL laid : {NO, YES}) {
            // A view that lay in the window before the page's came into it, and one of another window.
            ObjCBridge b;
            Page* const page = made(@"page");
            page.draws = YES;
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            PlainWindow* const other = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            UIView* const beside = [[Drawn alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
            [w addSubview:beside];
            [other addSubview:[[[Drawn alloc] initWithFrame:CGRectMake(0, 0, 100, 60)] autorelease]];
            if (laid) [w layoutIfNeeded];
            g_heard.clear();
            [w addSubview:page.view];
            b.tellControllerWhichWayUp((void*)page);
            b.tellControllerNow((void*)page);
            printf("one beside it%s: %s\n", laid ? ", laid out before" : "", g_heard.c_str());
            g_heard.clear();
        }
        {
            // The GL view of a page that is a plain one, in a view of the app's.
            ObjCBridge b;
            Page* const page = made(@"page");
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [w addSubview:page.view];
            UIView* const between = [[UIView alloc] initWithFrame:page.view.bounds];
            UIView* const drawn = [[Drawn alloc] initWithFrame:page.view.bounds];
            between.autoresizingMask = drawn.autoresizingMask = page.view.autoresizingMask;
            [between addSubview:drawn];
            [page.view addSubview:between];
            b.tellControllerWhichWayUp((void*)page);
            say("one that holds what draws", page.view, drawn);
            printf("noted on one deeper in it: %s\n", noted(drawn));
            printf("noted on the plain one round that: %s\n", noted(between));
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_view_in_another_controllers_is_not_turned_by_itself() -> None:
    """The turn is the outermost controller's, and a page presented has it each time it comes.

    An app put a navigation controller's view into a page of its own and
    presented that. Each of the two was turned by itself, the inner one first
    while the window's shape was still the outer view's, and the page lay on
    its side. And a navigation or tab bar controller made only to be presented
    was told nothing, since the app never asked for its view. On an iPhone 5
    (tools/devprobe/cases/fw_page_within.m) the presented view is turned, in
    whatever it is made of and each time it comes, and none inside it is.

    The telling is cut out as it stands and run on Mac Catalyst's UIKit; that a
    presentation in an upright window asks for it is read.
    """
    print("\na view in another controller's is not turned by itself")
    src = read_source("core/src/bridge/objc_bridge.mm")
    cut = "".join(_part(src, head, "\n}\n") + "\n}\n" for head in (
        "static id controllerOfView(id view) {", "static bool itsViewIsAnothers(UIViewController* controller) {",
        "static UIViewController* controllerWhoseViewHolds(UIView* view) {",
        "static void noteTheUprightShape(UIView* view, CGSize across, int depth = 0) {",
        "void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {",
        "bool ObjCBridge::tellControllerNow(void* controller) {"))
    # The window of the program is a plain view: UIKit wants an application before it makes one.
    cut = re.sub(r"\.window\b", ".plainWindow", cut).replace("UIWindow", "PlainWindow")
    error, answers = _catalyst_run(_PAGE_WITHIN_DRIVER.replace("//@@CUT@@", cut), "page_within")
    said = dict(answers)
    check("the telling builds and runs with Mac Catalyst's UIKit", error, "")
    across, level = "568x320 [0 1 -1 0]", "568x320 [1 0 0 1]"
    upright = "320x568 [1 0 0 1]"
    for name, want in (
            ("the held one told first",
             f"page {across}, held {level}, heard page will, page turns, page did, held will, held turns, held did, "),
            ("the page never told by anyone",
             f"page {across}, held {level}, heard page will, page turns, page did, held will, held turns, held did, "),
            ("the page refuses", f"page {upright}, held {upright}, heard held will, held turns, held did, "),
            ("...asked for its view once more", f"page {upright}, held {upright}, heard "),
            ("...and asked of the orientation again", "no"),
            ("the page is the launcher's", f"page {upright}, held {across}, heard held will, held turns, held did, "),
            ("turned by another road while it waited", f"page {upright}, held {upright}, heard "),
            ("presented", f"page {across}, held {level}, heard page will, page turns, page did, "),
            ("asked for its view after that", f"page {upright}, held {upright}, heard "),
            ("presented again", f"page {across}, held {level}, heard "),
            ("...and once more with its turn on it", f"page {across}, held {level}, heard "),
            ("one that says nothing of it", f"page {upright}, held {upright}, heard ")):
        check(name, said.get(name), want)
    # On the iPhone 5 the view was laid out inside the turn, once, between the
    # two callbacks (fw.shown.layout.*); here it was laid out after the launch,
    # by when a game had set its viewport and its projection for good.
    check("a turned view is laid out before its controller hears that it turns, and one left upright is not",
          [said.get(f"one that draws{k}", "").split("heard ")[-1] for k in ("", " and refuses")],
          ["page will, laid 568x320, page turns, page did, ", ""])
    # A game's GL view lay in its nib's window, and by the size its -layoutSubviews
    # learns the game scaled every picture it loaded before its launch returned: by
    # nothing, and none was drawn. On the iPhone 5 all of the window that had not been
    # laid out was, there (fw.view_given.*).
    check("...and with it what else its window holds and has not laid out, but no other window's",
          [said.get(f"one beside it{k}") for k in ("", ", laid out before")],
          ["page will, laid 568x320, laid 320x480, page turns, page did, ",
           "page will, laid 568x320, page turns, page did, "])
    check("...and the shape the turn took is noted on what draws in it, and on nothing smaller",
          [said.get(f"noted on {k}") for k in ("it, turned", "one deeper in it", "the plain one round that",
                                               "a part of it, turned", "it, refusing", "a part of it, refusing")],
          ["{320, 568}", "{320, 568}", "nothing", "nothing", "nothing", "nothing"])
    settle = _part(src, "void ObjCBridge::settleGuestPresentation(void* presented) {", "\n}\n")
    check("a presentation asks for the turn, in an upright window alone",
          "if (!screenFollowsOrientation()) tellControllerWhichWayUp(presented, true);" in settle, True)


# What _PAGE_WITHIN_DRIVER has before its main, with the bridge's own rule for the stub: a
# library's page on what the library turned itself, over a game.
_BESIDE_MAIN = r"""
int main() {
    @autoreleasepool {
        enum { kNotAtAll, kTurned, kUndone, kByTheBridge };
        // The view that carries the turn is a plain one the page's lies in, or the page's own.
        auto told = ^(const char* what, int turn, bool plain, UIViewController* (^of)(Page*), bool in_the_games) {
            ObjCBridge b;
            Page *const game = made(@"game"), *const page = made(@"page");
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            [w addSubview:game.view];
            b.first = game;
            UIViewController* const outer = of(page);
            UIView* const holder = plain ? [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 568, 320)] autorelease] : outer.view;
            if (plain) [holder addSubview:outer.view];
            if (turn == kTurned || turn == kByTheBridge) holder.transform = CGAffineTransformMakeRotation(M_PI_2);
            if (turn == kByTheBridge) [holder.layer setValue:@YES forKey:@"ios32EraTurned"];
            if (turn == kUndone) [holder.layer setValue:@YES forKey:@"ios32TurnUndone"];
            [(in_the_games ? game.view : (UIView*)w) addSubview:holder];
            g_heard.clear();
            b.tellControllerWhichWayUp((void*)page);
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            const std::string heard = g_heard;
            g_heard.clear();
            printf("%s: %s%s\n", what, heard.empty() ? "nothing" : heard.c_str(),
                   b.rotation_accepted_.count((const void*)page) ? "noted" : "");
        };
        UIViewController* (^itself)(Page*) = ^(Page* p) { return (UIViewController*)p; };
        UIViewController* (^held)(Page*) = ^(Page* p) {
            UIViewController* const container = [[UIViewController alloc] init];
            [container addChildViewController:p];
            [container.view addSubview:p.view];
            return container;
        };
        // Without a word to UIKit.
        UIViewController* (^lying)(Page*) = ^(Page* p) {
            UIViewController* const other = [[UIViewController alloc] init];
            [other.view addSubview:p.view];
            return other;
        };
        told("on a plain view it turned", kTurned, true, itself, false);
        told("on one whose turn came off", kUndone, true, itself, false);
        told("its own view turned", kTurned, false, itself, false);
        told("its own view's turn came off", kUndone, false, itself, false);
        told("in a container on such a view", kUndone, true, held, false);
        told("in a container whose own view was turned", kUndone, false, held, false);
        told("on a level plain view", kNotAtAll, true, itself, false);
        told("on one this side turned", kByTheBridge, true, itself, false);
        told("in another's view on such a view", kUndone, true, lying, false);
        told("in the game's view, on one it turned", kTurned, true, itself, true);
    }
    return 0;
}
"""


@tier("mac")
def check_a_page_on_what_the_app_turned_hears_nothing() -> None:
    """A controller whose view lies on one the app turned itself is told of no turn.

    A score library put its navigation controller's view into a plain one,
    turned that by the status bar's orientation and put it into the game's
    window. An iPhone 5 asks the controller about the orientation and tells it
    nothing (tools/devprobe/cases/fw_page_beside_the_game.m). Here it was told
    after the launch like any other, turned its plain view once more in
    -didRotateFromInterfaceOrientation:, and the page lay off the screen.
    """
    print("\na page on what the app turned itself hears nothing")
    src = read_source("core/src/bridge/objc_bridge.mm")
    cut = "".join(_part(src, head, "\n}\n") + "\n}\n" for head in (
        "static id controllerOfView(id view) {", "static bool itsViewIsAnothers(UIViewController* controller) {",
        "static UIViewController* controllerWhoseViewHolds(UIView* view) {",
        "static void noteTheUprightShape(UIView* view, CGSize across, int depth = 0) {",
        "void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {",
        "bool ObjCBridge::tellControllerNow(void* controller) {"))
    cut = re.sub(r"\.window\b", ".plainWindow", cut).replace("UIWindow", "PlainWindow")
    program = _PAGE_WITHIN_DRIVER[:_PAGE_WITHIN_DRIVER.index("int main() {")] + _BESIDE_MAIN
    program = program.replace("    void* firstControllerIn(void*) { return nullptr; }\n",
                              "    void* first = nullptr;\n    void* firstControllerIn(void*) { return first; }\n")
    stub = next(line for line in program.splitlines() if line.startswith("static bool aSelfTurnedViewIsToldTheTurn("))
    rule = _part(src, "bool aSelfTurnedViewIsToldTheTurn(double a, double b, double c, double d, bool marked, bool undone,", "\n}\n") + "\n}\n"
    error, answers = _catalyst_run(program.replace(stub, rule).replace("//@@CUT@@", cut), "beside")
    said = dict(answers)
    check("the telling builds and runs with the rule", error, "")
    # Before: all ten heard will, turns and did.
    for name in ("on a plain view it turned", "on one whose turn came off", "its own view turned",
                 "its own view's turn came off", "in a container on such a view",
                 "in a container whose own view was turned", "in another's view on such a view"):
        check(name, said.get(name), "nothing")
    for name in ("on a level plain view", "on one this side turned", "in the game's view, on one it turned"):
        check(f"{name}, it hears of it as before", (said.get(name) or "").endswith("page will, page turns, page did, noted"), True)


# What _PAGE_WITHIN_DRIVER has before its main, with the bridge's own TurnTeller for the stub,
# and pages that hear a call as the bridge's trampoline lets it through.
_HOLDER_TOLD_MAIN = r"""
static ObjCBridge* g_bridge;
@interface HeldPage : UIViewController
@end
@implementation HeldPage
- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
    g_heard += "loaded, ";
}
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    return o == UIInterfaceOrientationLandscapeRight;
}
- (void)willRotateToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    if (!g_bridge->turn_teller_.keeps((const void*)self, 'w', false)) g_heard += "will, ";
}
- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)o duration:(NSTimeInterval)d {
    if (!g_bridge->turn_teller_.keeps((const void*)self, 'a', false)) g_heard += "turns, ";
}
- (void)didRotateFromInterfaceOrientation:(UIInterfaceOrientation)o {
    if (!g_bridge->turn_teller_.keeps((const void*)self, 'd', false)) g_heard += "did, ";
}
@end

int main() {
    @autoreleasepool {
        for (const char* what : {"a navigation controller", "a tab bar controller", "one in the other", "told later"}) {
            ObjCBridge b;
            g_bridge = &b;
            HeldPage *const page = [[HeldPage alloc] init], *const other = [[HeldPage alloc] init];
            UIViewController* holder;
            const bool tabs = strstr(what, "tab") != nullptr, both = strstr(what, "other") != nullptr;
            if (tabs || both) {
                UITabBarController* const t = [[UITabBarController alloc] init];
                t.viewControllers = @[ both ? [[UINavigationController alloc] initWithRootViewController:page] : page, other ];
                holder = t;
            } else {
                holder = [[UINavigationController alloc] initWithRootViewController:page];
            }
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            holder.view.frame = w.bounds;
            [w addSubview:holder.view];
            g_heard.clear();
            const bool later = strstr(what, "later") != nullptr;
            if (later) b.tellControllerNow((void*)holder);
            else b.tellControllerAsItsViewGoesIntoItsWindow((void*)holder);
            printf("%s: %s %s\n", what, g_heard.c_str(), place(holder.view).c_str());
            g_heard.clear();
            [page loadViewIfNeeded];
            [w addSubview:page.view];
            g_heard.clear();
            b.tellControllerWhichWayUp((void*)page);
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            printf("%s, the page by itself: %s\n", what, g_heard.empty() ? "nothing" : g_heard.c_str());
            const auto in = b.turned_in_window_.find((const void*)page);
            printf("%s, noted for UIKit's own: %ld, the page not shown %d\n", what,
                   in == b.turned_in_window_.end() ? 0 : in->second,
                   (int)(b.turned_in_window_.count((const void*)other) + b.rotation_accepted_.count((const void*)other)));
            // What its -interfaceOrientation goes by; and with that gone it is not told anew.
            printf("%s, the page is turned: %d\n", what, (int)b.controllerTurnedTo((const void*)page, 3));
            b.rotation_accepted_.clear();
            g_heard.clear();
            b.tellControllerWhichWayUp((void*)page);
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            printf("%s, the page once more: %s\n", what, g_heard.empty() ? "nothing" : g_heard.c_str());
            g_heard.clear();
        }
        {
            TurnTeller t;
            const void *const below = (const void*)0x10, *const told = (const void*)0x20, *const above = (const void*)0x30;
            {
                TurnTeller::Telling telling(t);
                t.keeps(told, 'w', false);
            }
            printf("reached: %d %d %d\n", (int)t.reached(below), (int)t.reached(told), (int)t.reached(above));
        }
        static ObjCBridge b;
        auto answers = ^(const char* what, UIViewController* c) {
            printf("%s: %s\n", what, theGuestAnswersForItsTurn(&b, c) ? "the guest" : "nobody of the guest's");
        };
        UITabBarController* const tabs = [[UITabBarController alloc] init];
        tabs.viewControllers = @[
            [[UINavigationController alloc] initWithRootViewController:[[HeldPage alloc] init]], [[Silent alloc] init]
        ];
        answers("who answers for a page of the app's", [[HeldPage alloc] init]);
        answers("who answers for a navigation controller", tabs.viewControllers[0]);
        answers("who answers for a tab bar controller", tabs);
        tabs.selectedIndex = 1;
        answers("who answers for one that shows a page with no word on it", tabs);
        answers("who answers for a page with no word on it", [[Silent alloc] init]);
    }
    return 0;
}
"""


@tier("mac")
def check_a_page_hears_of_its_holders_turn_once() -> None:
    """The page of a navigation or a tab bar controller of UIKit's hears of the turn its holder was told of, once.

    UIKit's container hands each call on to its page. The page was then told of the same turn by itself, and
    a third time by UIKit as the host's window followed. An iPhone 5 tells it once, and loads a navigation
    controller's page inside the turn (tools/devprobe/cases/fw_holder_goes_in.m). The telling and the
    launcher's TurnTeller are cut out as they stand and run on Mac Catalyst's UIKit."""
    print("\na page hears of its holder's turn once")
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = read_source("core/include/ios32/objc_bridge.h")
    cut = "".join(_part(src, begin, "\n}\n") + "\n}\n" for begin in (
        "static bool turnToldTwice() {", "bool TurnTeller::keeps(const void* controller, char call, bool guests_own) {",
        "static id controllerOfView(id view) {", "static bool itsViewIsAnothers(UIViewController* controller) {",
        "static UIViewController* controllerWhoseViewHolds(UIView* view) {",
        "static void noteTheUprightShape(UIView* view, CGSize across, int depth = 0) {",
        "void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {",
        "bool ObjCBridge::tellControllerNow(void* controller) {",
        "void ObjCBridge::tellControllerAsItsViewGoesIntoItsWindow(void* controller) {",
        "void ObjCBridge::notePagesTold(void* container, long orientation, bool in_window) {"))
    cut = re.sub(r"\.window\b", ".plainWindow", cut).replace("UIWindow", "PlainWindow")
    program = _PAGE_WITHIN_DRIVER[:_PAGE_WITHIN_DRIVER.index("int main() {")] + _HOLDER_TOLD_MAIN
    stub = program[program.index("struct TurnTeller {"):program.index("struct ObjCBridge {")]
    rt = read_source("core/host/guest_runtime.mm")
    cut += "".join(_part(rt, begin, "\n}\n") + "\n}\n" for begin in (
        "static UIViewController* eraAnswerer(ObjCBridge* b, UIViewController* c) {",
        "static bool theGuestAnswersForItsTurn(ObjCBridge* b, UIViewController* c) {"))
    program = program.replace(
        "bool guestImplements(void*, const char*) { return false; }",
        "bool guestImplements(void* c, const char* name) {\n        return [(id)c isKindOfClass:objc_getClass(\"HeldPage\")]"
        " && !strcmp(name, \"shouldAutorotateToInterfaceOrientation:\");\n    }")
    program = program.replace(stub, "#include <set>\n" + _part(head, "class TurnTeller {", "\n};\n") + "\n};\n").replace(
        "    void notePagesTold(void*, long, bool) {}\n",
        "    std::unordered_map<const void*, long> turned_in_window_;\n    void notePagesTold(void*, long, bool);\n"
        "    void tellControllerAsItsViewGoesIntoItsWindow(void* controller);\n")
    error, answers = _catalyst_run(program.replace("//@@CUT@@", cut), "holder_told")
    said = dict(answers)
    check("the telling of a holder builds and runs with Mac Catalyst's UIKit", error, "")
    turned = "568x320 [0 1 -1 0]"
    for holder, heard in (("a navigation controller", "will, loaded, turns, did, "),
                          ("a tab bar controller", "will, turns, did, "),
                          ("one in the other", "will, loaded, turns, did, ")):
        # Before: "will, turns, did, " for the page by itself, and 0 for UIKit's own.
        check(f"{holder}'s page hears of it once, and is noted for UIKit's own telling",
              [said.get(holder), said.get(f"{holder}, the page by itself"), said.get(f"{holder}, noted for UIKit's own")],
              [f"{heard} {turned}", "nothing", "3, the page not shown 0"])
    check("...and of a holder told later as well, whose turn UIKit's own is not known to be",
          [said.get(f"told later{k}") for k in ("", ", the page by itself", ", noted for UIKit's own")],
          [f"will, loaded, turns, did,  {turned}", "nothing", "0, the page not shown 0"])
    check("...it is turned itself by that, and told of nothing later",
          [[said.get(f"{holder}, the page {k}") for k in ("is turned", "once more")] for holder in
           ("a navigation controller", "a tab bar controller", "one in the other", "told later")], [["1", "nothing"]] * 4)
    check("a telling has reached whom it was told, and nobody beside",
          said.get("reached"), "0 1 0")
    check("a holder is turned as its view goes in where its page has a word on it",
          [said.get(f"who answers for {k}") for k in
           ("a page of the app's", "a navigation controller", "a tab bar controller",
            "one that shows a page with no word on it", "a page with no word on it")],
          ["the guest"] * 3 + ["nobody of the guest's"] * 2)
    check("the turn is made before the page is loaded",
          _in_order_text(src, "        noteAControllerViewInItsWindow(receiver, sel_name, storage);",
                    "        loadVisibleChildOnArrival(receiver, sel_name, storage);"), True)


_UPRIGHT_PICTURE_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_touch_is_where_the_upright_window_had_it_for_a_picture_drawn_upright: which view a
// touch is asked its place in, cut out of core/src/bridge/objc_bridge/left_upright.mm as it
// stands, with views of Mac Catalyst's UIKit in a plain view for a window.
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <cmath>
#include <cstdio>

@interface PlainWindow : UIView
@end
@implementation PlainWindow
@end
@interface PlainTouch : NSObject
@property(nonatomic, retain) PlainWindow* window;
@property(nonatomic) CGPoint at;  // in the window
@end
@implementation PlainTouch
- (CGPoint)locationInView:(UIView*)view {
    return [view convertPoint:self.at fromView:self.window];
}
@end
@interface PlainRecogniser : NSObject
@property(nonatomic, retain) UIView* view;
@end
@implementation PlainRecogniser
@end
@interface UIView (InPlain)
@property(nonatomic, readonly) PlainWindow* plainWindow;
@end
@implementation UIView (InPlain)
- (PlainWindow*)plainWindow {
    UIView* v = self;
    while (v && ![v isKindOfClass:PlainWindow.class]) v = v.superview;
    return (PlainWindow*)v;
}
@end
@interface Drawn : UIView
@end
@implementation Drawn
+ (Class)layerClass {
    return NSClassFromString(@"CAMetalLayer");
}
@end
static double g_sdk = 4.3;
static double guestLinkedSdkTold() { return g_sdk; }
static NSString* const kLeftUpright = @"ios32LeftUpright";

//@@CUT@@

int main() {
    @autoreleasepool {
        // A window laid across, a holder of UIKit's own in it, and in that the picture an
        // app draws upright, given its shape back a quarter turn round for each landscape.
        auto ask = ^(const char* what, Class kind, NSString* mark, int left, CGSize window, BOOL deep, CGSize has) {
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, window.width, window.height)];
            UIView* in = w;
            if (deep) {
                in = [[UIView alloc] initWithFrame:w.bounds];
                [w addSubview:in];
            }
            UIView* const v = [[kind alloc] initWithFrame:CGRectMake(0, 0, has.width, has.height)];
            v.transform = CGAffineTransformMakeRotation(left ? M_PI_2 : -M_PI_2);
            v.center = CGPointMake(window.width / 2, window.height / 2);
            if (mark) [v.layer setValue:@YES forKey:@"ios32TurnedByLauncher"];
            if (mark == kLeftUpright) [v.layer setValue:@1 forKey:kLeftUpright];
            [in addSubview:v];
            PlainTouch* const t = [PlainTouch new];
            t.window = w;
            t.at = CGPointMake(168, 197);
            PlainRecogniser* const r = [PlainRecogniser new];
            r.view = v;
            UIView* const of = viewATouchIsAskedOf(t, w);
            const CGPoint p = of ? [t locationInView:of] : CGPointZero;
            if (of) printf("%s: %.0f,%.0f", what, p.x, p.y);
            else printf("%s: as UIKit has it", what);
            printf("%s%s%s\n", viewATouchIsAskedOf(t, nil) == of ? "" : ", not so of no view",
                   viewATouchIsAskedOf(r, w) == of ? "" : ", not so for a recogniser",
                   viewATouchIsAskedOf(t, v) ? ", so in the view itself too" : "");
        };
        const CGSize across = CGSizeMake(480, 320), upright = CGSizeMake(320, 480);
        NSString* const given = @"given back";
        ask("a picture for LandscapeRight", Drawn.class, given, 0, across, NO, upright);
        ask("a picture for LandscapeLeft", Drawn.class, given, 1, across, NO, upright);
        ask("a picture in a holder", Drawn.class, given, 0, across, YES, upright);
        ask("one the app turned", Drawn.class, nil, 0, across, NO, upright);
        ask("one that draws no GL", UIView.class, given, 0, across, NO, upright);
        ask("one in an upright window", Drawn.class, given, 0, upright, NO, across);
        ask("one of a part of the window", Drawn.class, given, 0, across, NO, CGSizeMake(200, 300));
        ask("one left upright with its controller", Drawn.class, kLeftUpright, 0, across, NO, upright);
        g_sdk = 8.0;
        ask("one of an app of iOS 8", Drawn.class, given, 0, across, NO, upright);
        printf("neither touch nor recogniser: %s\n", viewATouchIsAskedOf([NSObject new], nil) ? "a view" : "none");
    }
    return 0;
}
"""


@tier("mac")
def check_a_touch_is_where_the_upright_window_had_it_for_a_picture_drawn_upright() -> None:
    """A touch asked of the window is in the upright window's points where the app draws upright.

    An app that sets a viewport and a quarter turn by the upright surface is
    given that surface back, a quarter turn round. It turned its touches too,
    by the same upright window, which here lies the long side across: a press
    on the "Yes" of a game's first page came to it as a point of another half
    of the screen, and the page took no answer.
    """
    print("\na touch is where the upright window had it, for a picture drawn upright")
    src = read_source("core/src/bridge/objc_bridge/left_upright.mm")
    cut = "".join(_part(src, head, "\n}\n") + "\n}\n" for head in (
        "static int quarterOf(UIView* view) {", "static bool drawsWithGL(UIView* view, int depth = 0) {",
        "static UIView* theUprightPictureIn(UIView* holder, CGSize across, int depth = 0) {",
        "static UIView* viewATouchIsAskedOf(id touch, id in) {"))
    cut = (cut.replace(".view.window", ".view.plainWindow").replace("UIWindow", "PlainWindow")
           .replace("UITouch", "PlainTouch").replace("UIGestureRecognizer", "PlainRecogniser"))
    error, answers = _catalyst_run(_UPRIGHT_PICTURE_DRIVER.replace("//@@CUT@@", cut), "upright_picture")
    said = dict(answers)
    check("the question builds and runs with Mac Catalyst's UIKit", error, "")
    check("a press at 168,197 of the landscape window is the upright window's, for either landscape",
          [said.get(f"a picture {k}") for k in ("for LandscapeRight", "for LandscapeLeft", "in a holder")],
          ["123,168", "197,312", "123,168"])
    check("...and is where UIKit has it for any other view, window or app",
          [said.get(f"one {k}") for k in ("the app turned", "that draws no GL", "in an upright window",
                                          "of a part of the window", "left upright with its controller",
                                          "of an app of iOS 8")], ["as UIKit has it"] * 6)
    check("...and asked of nothing but a touch and a recogniser", said.get("neither touch nor recogniser"), "none")
    send = read_source("core/src/bridge/objc_bridge/msgsend_body_6.mm")
    arm = send[send.index("(cs.flags & CachedSel::kLocationInView)"):]
    arm = arm[:arm.index("\n    }\n")]
    check("asked at a send of -locationInView: and of the place before, on the main thread",
          ("[NSThread isMainThread]" in arm,
           "cpu.r[3] && !messageable(in) ? nil : viewATouchIsAskedOf((id)receiver, in);" in arm,
           "sel_name[0] == 'p' ? [(UITouch*)receiver previousLocationInView:upright]" in arm,
           "result.handled = true;" in arm), (True, True, True, True))


_ANOTHERS_VIEW_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_controller_whose_view_a_later_one_has_is_told_no_turn: whose view a
// controller has, by the rule cut out of
// core/src/bridge/objc_bridge/run_loop_chrome.mm as it stands, on Mac
// Catalyst's UIKit.
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <cstdio>

//@@CUT@@

int main() {
    @autoreleasepool {
        Ivar back = class_getInstanceVariable([UIView class], "_viewDelegate");
        // As the replaced -setView: does it (shared_view_once).
        auto give = ^(UIViewController* c, UIView* v) {
            if (c.viewIfLoaded != v) object_setIvar(v, back, nil);
            c.view = v;
        };
        auto say = ^(const char* what, UIViewController* c) {
            printf("%s: %s\n", what, itsViewIsAnothers(c) ? "another's" : "its own");
        };
        UIViewController* a = [[UIViewController alloc] init];
        UIViewController* b = [[UIViewController alloc] init];
        say("a controller with no view yet", a);
        printf("...and it has none after: %s\n", a.viewIfLoaded ? "no" : "yes");
        UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
        a.view = v;
        say("a controller with a view of its own", a);
        give(b, v);
        say("the earlier of two with one view", a);
        say("the later of the two", b);
        give(a, v);
        say("the earlier, given it once more", a);
        say("...and the later one then", b);
        a.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
        say("the one given a view of its own afterwards", a);
        UIViewController* c = [[UIViewController alloc] init];
        UIView* w = c.view;
        UIViewController* d = [[UIViewController alloc] init];
        (void)d.view;
        object_setIvar(w, back, d);
        say("one whose view names a controller that has another", c);
        object_setIvar(w, back, nil);
        say("one whose view names none", c);
    }
    return 0;
}
"""


@tier("mac")
def check_a_controller_whose_view_a_later_one_has_is_told_no_turn() -> None:
    """Of two controllers with one view the earlier is neither asked about the orientation nor told of a turn.

    An app gave its GL view to its own controller and then to a library's, and
    put it into the window. Each was told of the turn at the launch, and the
    first one's -willRotate gave the view its size in pixels. On an iPhone 5
    (tools/devprobe/cases/fw_shared_view.m) the later one alone is asked, told
    and turned, whatever either accepts.

    The rule is cut out as it stands and run on Mac Catalyst's UIKit; where it
    is asked is read, for the telling is the iOS build's. It is asked twice: as
    the telling is queued, and as it is made, since the view is given to the
    later one in between.
    """
    print("\na controller whose view a later one has is told no turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    whose = _part(src, "static id controllerOfView(id view) {", "\n}\n")
    rule = _part(src, "static bool itsViewIsAnothers(UIViewController* controller) {", "\n}\n")
    tell = _part(src, "void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {", "\n}\n")
    queued, made = tell.partition("*again = [=]() {")[::2]
    check("the telling asks it before it is queued, and is not counted as made",
          0 < queued.find("if (itsViewIsAnothers((UIViewController*)vc)) return;")
          < queued.find("rotation_told_.insert("), True)
    refused = _part(made, "if (itsViewIsAnothers(c)) {", "\n        }\n")
    check("...and as it is made, before the controller is asked anything, when it is no longer counted",
          ("self_->rotation_told_.erase((const void*)vc);" in refused, "return;" in refused,
           0 < made.find("if (itsViewIsAnothers(c)) {") < made.find("@selector(shouldAutorotateToInterfaceOrientation:)")),
          (True, True, True))
    if not rule:
        return
    error, answers = _catalyst_run(
        _ANOTHERS_VIEW_DRIVER.replace("//@@CUT@@", whose + "\n}\n" + rule + "\n}\n"), "anothers_view")
    said = dict(answers)
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    for name, want in (("a controller with no view yet", "its own"), ("...and it has none after", "yes"),
                       ("a controller with a view of its own", "its own"),
                       ("the earlier of two with one view", "another's"), ("the later of the two", "its own"),
                       ("the earlier, given it once more", "another's"), ("...and the later one then", "its own"),
                       ("the one given a view of its own afterwards", "its own"),
                       ("one whose view names a controller that has another", "its own"),
                       ("one whose view names none", "its own")):
        check(name, said.get(name), want)


_CONTROLLER_OF_VIEW_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_a_containers_view_is_told_its_controller_by_its_next_responder: the
// controller a view belongs to as controllerOfView answers it, cut out of
// core/src/bridge/objc_bridge/run_loop_chrome.mm as it stands, beside UIView's
// own _viewDelegate, read here only to compare, on Mac Catalyst's UIKit.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>

//@@CUT@@

static Ivar back;
static void compare(const char* what, UIView* v) {
    id held = object_getIvar(v, back);
    id told = controllerOfView(v);
    printf("%s: %s, %s\n", what, held ? object_getClassName(held) : "none",
           held == told ? "the same" : told ? object_getClassName(told) : "none");
}

@interface ViewOfItsOwnNext : UIView
@end
@implementation ViewOfItsOwnNext
- (UIResponder*)nextResponder {
    return nil;
}
@end

int main() {
    @autoreleasepool {
        back = class_getInstanceVariable([UIView class], "_viewDelegate");
        printf("UIView has the ivar: %s\n", back ? "yes" : "no");
        if (!back) return 0;
        UIViewController* plain = [[UIViewController alloc] init];
        compare("a controller's view", plain.view);
        UIViewController* top = [[UIViewController alloc] init];
        UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:top];
        compare("a navigation controller's view", nav.view);
        UITabBarController* tabs = [[UITabBarController alloc] init];
        tabs.viewControllers = @[ nav, [[UIViewController alloc] init] ];
        compare("a tab bar controller's view", tabs.view);
        compare("a navigation controller's view, in a tab bar controller", nav.view);
        compare("the view of the controller it shows", top.view);
        UIView* loose = [[UIView alloc] initWithFrame:CGRectZero];
        compare("a view of no controller, in no tree", loose);
        [plain.view addSubview:loose];
        compare("a view of no controller, under a controller's view", loose);
        UIView* was = plain.view;
        UIView* other = [[UIView alloc] initWithFrame:CGRectZero];
        plain.view = other;
        compare("a controller's former view", was);
        compare("its new view", other);
        UIViewController* cut = [[UIViewController alloc] init];
        UIView* cut_view = cut.view;
        [plain.view addSubview:cut_view];
        object_setIvar(cut_view, back, nil);
        compare("a controller's view whose pointer back was cut, under a controller's view", cut_view);
        UIViewController* own = [[UIViewController alloc] init];
        ViewOfItsOwnNext* o = [[ViewOfItsOwnNext alloc] initWithFrame:CGRectZero];
        own.view = o;
        compare("a controller's view of a class with a -nextResponder of its own", o);
    }
    return 0;
}
"""


@tier("mac")
def check_a_containers_view_is_told_its_controller_by_its_next_responder() -> None:
    """The controller of a view going into a window is UIView's own -nextResponder, where it is a controller.

    loadVisibleChildOnArrival loads the child a navigation or tab bar
    controller shows when the container's view goes into a window, as the
    era's -addSubview: did. Which controller the view is the view of was read
    out of UIView's _viewDelegate, which the SDK does not declare; it is what
    UIView's own -nextResponder answers now, where that is a controller (a
    view's next responder is its controller where it has one, its superview
    otherwise).

    Cut out as it stands and run on Mac Catalyst's UIKit beside the ivar:
    the two agree for the views of a controller, a navigation controller, a
    tab bar controller, the navigation controller inside it and the
    controller it shows, a view of no controller in no tree and under a
    controller's view, a controller's former and new views, a view whose
    pointer back was cut as the bridge cuts it, and a view of a class with a
    -nextResponder of its own. On the tree before, there is no such rule to
    cut and the arrival reads the ivar.
    """
    print("\na container's view is told its controller by its next responder")
    src = read_source("core/src/bridge/objc_bridge.mm")
    rule = _part(src, "static id controllerOfView(id view) {", "\n}\n")
    fn = _part(src, "void ObjCBridge::loadVisibleChildOnArrival(")
    check("the arrival asks the rule, and reads no ivar of UIView's",
          (bool(rule), "id owner = controllerOfView(view);" in fn, "_viewDelegate" in fn, "object_getIvar" in fn),
          (True, True, False, False))
    check("...which asks UIView's own -nextResponder, never the view's class",
          ("class_getMethodImplementation([UIView class], @selector(nextResponder))" in rule,
           "isKindOfClass:[UIViewController class]" in rule, "_viewDelegate" in rule),
          (True, True, False))
    if not rule:
        return
    error, answers = _catalyst_run(_CONTROLLER_OF_VIEW_DRIVER.replace("//@@CUT@@", rule + "\n}\n"),
                                   "controller_of_view")
    said = dict(answers)
    check("the rule builds and runs with Mac Catalyst's UIKit", error, "")
    check("UIView has _viewDelegate to compare with", said.get("UIView has the ivar"), "yes")
    check("for a controller's views, of every kind, the rule answers the controller the ivar names",
          tuple(said.get(k) for k in ("a controller's view", "a navigation controller's view",
                                      "a tab bar controller's view",
                                      "a navigation controller's view, in a tab bar controller",
                                      "the view of the controller it shows", "its new view",
                                      "a controller's view of a class with a -nextResponder of its own")),
          ("UIViewController, the same", "UINavigationController, the same", "UITabBarController, the same",
           "UINavigationController, the same", "UIViewController, the same", "UIViewController, the same",
           "UIViewController, the same"))
    check("...and none where the ivar names none",
          tuple(said.get(k) for k in ("a view of no controller, in no tree",
                                      "a view of no controller, under a controller's view",
                                      "a controller's former view",
                                      "a controller's view whose pointer back was cut, under a controller's view")),
          ("none, the same",) * 4)


# The queue of modal changes, cut out of run_loop_chrome.mm, with a transition that is under way for as long as `busy` says.
_MODAL_QUEUE_DRIVER = r"""
#import <UIKit/UIKit.h>
#include <time.h>

#include <memory>
#include <vector>

static bool busy = true;
static int gone = 0;
static bool modalChangeUnderWay(UIViewController*) { return busy; }
static bool modalTurnHasWaitedLongEnough(uint64_t) { return false; }
static const unsigned kModalTurnWaitMs = 4000;
namespace ios32 {
static NSString* exceptionNameAndReasonForTheLog(NSException* e) { return e.name; }
}

@interface Shown : UIViewController
@end
@implementation Shown
- (void)dealloc {
    ++gone;
    [super dealloc];
}
@end

//@@CUT@@

static int ran = 0;
static UIViewController* asker = nil;

static void ask() {
    UIViewController* shown = [[[Shown alloc] init] autorelease];
    void (^change)(void) = [[^{
        ran += shown != nil;
    } copy] autorelease];
    NSValue* key = [NSValue valueWithNonretainedObject:asker];
    if (!g_modal_queues) g_modal_queues = [[NSMutableDictionary alloc] init];
    if (!g_modal_queues[key]) g_modal_queues[key] = [NSMutableArray array];
    [g_modal_queues[key] addObject:change];
    drainModalQueue(asker);
}

static void turn(double seconds) {
    @autoreleasepool {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
    }
}

int main() {
    asker = [[UIViewController alloc] init];
    @autoreleasepool { ask(); }
    turn(0.1);
    printf("made while one is under way: %d\n", ran);
    busy = false;
    turn(0.2);
    printf("made at its turn: %d, and %d let go of\n", ran, gone);
    busy = true;
    @autoreleasepool { ask(); }
    turn(0.1);
    size_t dropped = 0;
    @autoreleasepool { dropped = dropModalQueues(); }
    busy = false;
    turn(0.2);
    printf("dropped as the session ends: %zu, made %d, and %d let go of\n", dropped, ran - 1, gone - 1);
    printf("dropped with none waiting: %zu\n", dropModalQueues());
    fflush(stdout);
    return 0;
}
"""


@tier("mac")
def check_a_waiting_modal_change_ends_with_the_session() -> None:
    """A modal change still waiting its turn when the session ends is dropped, with what it holds.

    It was left in its queue, and its turn came once the teardown had taken the
    guest's controllers apart: UIKit was asked to present what was left of one on
    what was left of another, and raised."""
    print("\na modal change waiting as the session ends")
    src = read_source("core/src/bridge/objc_bridge.mm")
    start = src.index("NSMutableDictionary<NSValue*, NSMutableArray*>* g_modal_queues = nil;")
    names = src[start:src.index("bool modalChangeUnderWay(UIViewController* me) {", start)]
    drain = src[src.index("void drainModalQueue(UIViewController* me) {"):]
    drain = drain[:drain.index("\n#endif\n")].replace("}  // namespace\n", "")
    error, answers = _catalyst_run(_MODAL_QUEUE_DRIVER.replace("//@@CUT@@", names + drain), "modal_queue")
    check("the queue builds and runs by itself", error, "")
    said = dict(answers)
    check("a change waits for the one under way, and is made at its turn",
          (said.get("made while one is under way"), said.get("made at its turn")), ("0", "1, and 1 let go of"))
    check("...and one still waiting as the session ends is not made, and holds nothing",
          (said.get("dropped as the session ends"), said.get("dropped with none waiting")),
          ("1, made 0, and 1 let go of", "0"))
    ends = src[src.index("void ObjCBridge::shutdown() {"):]
    check("...which the session's end sees to before it takes the guest's objects apart",
          0 < ends.find("dropModalQueues()") < ends.index("endGuestAppearance();"), True)
    change = src[src.index("void (^change)(void) = [[^{"):]
    change = change[:change.index("} copy] autorelease];")]
    check("...the change holding its controllers as a block does, and by no count of its own",
          ("[shown release];" in change, "[me release];" in change), (False, False))


_LEFT_UPRIGHT_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <algorithm>
#include <atomic>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>
typedef signed char GuestBOOL;
struct UprightPlace { double x, y, w, h; };
static unsigned g_overlay_turns_undone = 1;
static double g_sdk = 4.2;
static long g_now = 3;
static double guestLinkedSdkTold() { return g_sdk; }
static long hostInterfaceOrientation() { return g_now; }
static bool screenFollowsOrientation() { return true; }
static bool screenBoundsUpright() { return true; }
static bool Ios32IsASplitView(UIViewController* c) { return [c isKindOfClass:UISplitViewController.class]; }
struct ObjCBridge {
    bool embedded_ = true, one_controller_turned_ = true;
    std::vector<void*> guest_windows_;
    std::unordered_map<const void*, long> rotation_accepted_;
    std::string prefix_ = "ios32_";
    const std::string& classPrefix() const { return prefix_; }
    bool guestImplements(void* obj, const char* name) {
        return class_getInstanceMethod(object_getClass((id)obj), sel_registerName(name)) !=
               class_getInstanceMethod(UIViewController.class, sel_registerName(name));
    }
    bool leavesItsViewUpright(void* controller);
    void leaveUprightInItsWindow(void* window, void* controller);
    void noteAnUprightViewInAnother(void* receiver, void* view);
    void settleViewsLeftUpright(void* window);
    bool placeAViewLeftUpright(void* receiver, const char* sel, float* words);
    int placeOfAViewLeftUpright(void* receiver, const char* sel, float* answer);
    void standUprightIfTurnedForIt(void* receiver, void* into, const float* turn);
};
// A window needs an app under Catalyst, and only its shape is asked here.
@interface PlainWindow : UIView
@property (nonatomic, assign) UIViewController* rootViewController;
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
CUT
@interface ios32_Unasked : UIViewController
@end
@implementation ios32_Unasked
- (void)loadView { self.view = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)] autorelease]; }
@end
static int g_asked;
@interface ios32_Refuses : ios32_Unasked
@end
@implementation ios32_Refuses
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o { ++g_asked; return o == 1; }
@end
@interface ios32_Accepts : ios32_Unasked
@end
@implementation ios32_Accepts
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o { return o == 4; }
@end
@interface MetalView : UIView
@end
@implementation MetalView
+ (Class)layerClass { return objc_getClass("CAMetalLayer"); }
@end

static ObjCBridge bridge;
static UIWindow* window;
static void say(const char* what, UIView* v) {
    const CGSize b = v.bounds.size;
    const CGPoint o = [v convertPoint:CGPointZero toView:v.superview];
    const CGPoint e = [v convertPoint:CGPointMake(b.width, b.height) toView:v.superview];
    printf("%s: %ldx%ld from %ld,%ld to %ld,%ld\n", what, lround(b.width), lround(b.height), lround(o.x),
           lround(o.y), lround(e.x), lround(e.y));
}
static UIView* put(UIViewController* c) {
    [window addSubview:c.view];
    bridge.leaveUprightInItsWindow(window, c);
    return c.view;
}
int main() {
    @autoreleasepool {
        window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)];
        say("no opinion", put([ios32_Unasked new]));
        UIViewController* refuses = [ios32_Refuses new];
        UIView* left = put(refuses);
        say("refuses", left);
        bridge.leavesItsViewUpright(refuses);
        printf("asked: %d\n", g_asked);
        say("accepts", put([ios32_Accepts new]));
        UIViewController* made = [ios32_Unasked new];
        made.view.frame = CGRectMake(0, 20, 768, 1004);
        say("under a bar", put(made));
        UIViewController* gl = [ios32_Unasked new];
        [gl.view addSubview:[[MetalView new] autorelease]];
        say("with GL", put(gl));
        UIViewController* turned = [ios32_Unasked new];
        bridge.rotation_accepted_[turned] = 3;
        say("turned already", put(turned));
        UIViewController* its_own = [ios32_Unasked new];
        [its_own.view.layer setValue:@YES forKey:@"ios32TurnUndone"];
        say("turned by the app", put(its_own));
        [its_own.view removeFromSuperview];
        say("turned by the app, put back", put(its_own));
        [its_own.view removeFromSuperview];
        const float none[6] = {1, 0, 0, 1, 0, 0};
        bridge.standUprightIfTurnedForIt(its_own.view, nullptr, none);
        say("its turn taken off by the app", put(its_own));
        g_sdk = 6.0;
        say("from iOS 6", put([ios32_Unasked new]));
        g_sdk = 4.2;
        bridge.one_controller_turned_ = false;
        say("nothing turned yet", put([ios32_Unasked new]));
        bridge.one_controller_turned_ = true;

        // What the guest says of its place, in the upright window's points.
        float f[6] = {68, 24, 700, 900};
        printf("mapped: %d\n", bridge.placeAViewLeftUpright(left, "setFrame:", f));
        left.frame = CGRectMake(f[0], f[1], f[2], f[3]);
        say("frame", left);
        float c[6] = {384, 512};
        bridge.placeAViewLeftUpright(left, "setCenter:", c);
        left.center = CGPointMake(c[0], c[1]);
        say("centre", left);
        left.bounds = CGRectMake(0, 0, 768, 1024);
        g_now = 4;
        bridge.settleViewsLeftUpright(window);
        say("the other landscape", left);
        bridge.settleViewsLeftUpright(window);
        say("once", left);
        // The turn an app of the time made itself: a quarter, and the bounds
        // the long side across.
        float t[6] = {0, -1, 1, 0, 0, 0};
        bridge.placeAViewLeftUpright(left, "setTransform:", t);
        left.transform = CGAffineTransformMake(t[0], t[1], t[2], t[3], t[4], t[5]);
        left.bounds = CGRectMake(0, 0, 1024, 768);
        say("turned by the guest", left);
        float n[6] = {1, 0, 0, 1, 0, 0};
        bridge.placeAViewLeftUpright(left, "setTransform:", n);
        left.transform = CGAffineTransformMake(n[0], n[1], n[2], n[3], n[4], n[5]);

        UIView* other = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 1024, 768)];
        [other addSubview:left];
        float g[6] = {1, 2, 30, 40};
        printf("elsewhere: %d\n", bridge.placeAViewLeftUpright(left, "setFrame:", g));
        left.frame = CGRectMake(g[0], g[1], g[2], g[3]);
        say("in another", left);
        UIView* upright = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 768, 1024)];
        [upright.layer setValue:@YES forKey:@"ios32MadeUpright"];
        [other addSubview:upright];
        bridge.noteAnUprightViewInAnother(other, upright);
        say("made upright, in another", upright);
    }
    return 0;
}
"""

# After the driver's own classes and helpers: an app's view beside its
# controller's, turned and placed by the app as fw.dialogue.* does in
# tools/devprobe, whose numbers these are.
_TURNED_DIALOGUE_MAIN = r"""
static UIView* dialogue() {
    UIView* v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 240, 180)];
    v.center = CGPointMake(160, 284);
    return v;
}
// -setTransform:, -setCenter: and -setFrame: as the bridge passes them on.
static void turn(UIView* v, double radians, double scale) {
    const CGAffineTransform t = CGAffineTransformScale(CGAffineTransformMakeRotation(radians), scale, scale);
    float w[6] = {(float)t.a, (float)t.b, (float)t.c, (float)t.d, 0, 0};
    bridge.standUprightIfTurnedForIt(v, nullptr, w);
    bridge.placeAViewLeftUpright(v, "setTransform:", w);
    v.transform = CGAffineTransformMake(w[0], w[1], w[2], w[3], w[4], w[5]);
}
static void its(const char* what, UIView* v) {
    float f[6] = {0}, c[6] = {0}, t[6] = {0};
    const int n = bridge.placeOfAViewLeftUpright(v, "frame", f) + bridge.placeOfAViewLeftUpright(v, "center", c) +
                  bridge.placeOfAViewLeftUpright(v, "transform", t);
    printf("%s: %d, %.0f,%.0f %.0fx%.0f, %.0f,%.0f, %.0f %.0f %.0f %.0f\n", what, n, f[0], f[1], f[2], f[3], c[0], c[1],
           t[0] + 0.f, t[1] + 0.f, t[2] + 0.f, t[3] + 0.f);
}
int main() {
    @autoreleasepool {
        window = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 568, 320)];
        bridge.guest_windows_.push_back(window);
        UIView* v = dialogue();
        [window addSubview:v];
        its("level answers", v);
        turn(v, M_PI_2, 0.001);
        turn(v, M_PI_2, 1);
        say("turned", v);
        its("answers", v);
        float c[6] = {160, 324};
        bridge.placeAViewLeftUpright(v, "setCenter:", c);
        v.center = CGPointMake(c[0], c[1]);
        float f[6] = {80, 214, 160, 220};
        bridge.placeAViewLeftUpright(v, "setFrame:", f);
        v.frame = CGRectMake(f[0], f[1], f[2], f[3]);
        say("placed", v);
        its("placed answers", v);
        g_now = 4;
        bridge.settleViewsLeftUpright(window);
        turn(v, -M_PI_2, 1);
        say("the other landscape", v);
        g_now = 3;
        bridge.settleViewsLeftUpright(window);

        UIView* first = dialogue();
        first.transform = CGAffineTransformMakeRotation(M_PI_2);
        [window addSubview:first];
        bridge.standUprightIfTurnedForIt(first, window, nullptr);
        say("turned first", first);
        UIView* launch = dialogue();
        launch.transform = CGAffineTransformMakeRotation(M_PI_2);
        [window addSubview:launch];
        bridge.settleViewsLeftUpright(window);
        say("turned at the launch", launch);

        UIView* gl = dialogue();
        [gl addSubview:[[MetalView new] autorelease]];
        [window addSubview:gl];
        turn(gl, M_PI_2, 1);
        say("with GL", gl);
        UIViewController* one = [ios32_Unasked new];
        one.view.bounds = CGRectMake(0, 0, 240, 180);
        one.view.center = CGPointMake(160, 284);
        [window addSubview:one.view];
        turn(one.view, M_PI_2, 1);
        say("a controller's", one.view);
        UIView* page = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 568, 320)];
        page.center = CGPointMake(160, 284);
        [window addSubview:page];
        turn(page, M_PI_2, 1);
        say("a whole page", page);
        its("a whole page's answers", page);
        // One that was levelled in the window's middle, or placed by the bounds it
        // read off the window, and once more as such a library places it anew.
        UIView* again = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 568, 320)];
        again.center = CGPointMake(284, 160);
        [window addSubview:again];
        turn(again, M_PI_2, 1);
        say("a page in the window's middle", again);
        its("its answers", again);
        turn(again, 0, 1);
        float middle[6] = {284, 160};
        bridge.placeAViewLeftUpright(again, "setCenter:", middle);
        again.center = CGPointMake(middle[0], middle[1]);
        turn(again, M_PI_2, 1);
        say("...turned a second time", again);
        UIView* beside = dialogue();
        beside.center = CGPointMake(284, 160);
        [window addSubview:beside];
        turn(beside, M_PI_2, 1);
        say("a small one there", beside);
        UIView* round = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 568, 320)];
        round.center = CGPointMake(160, 284);
        round.transform = CGAffineTransformMakeRotation(M_PI_2);
        [window addSubview:round];
        bridge.standUprightIfTurnedForIt(round, window, nullptr);
        say("a whole page turned first", round);
        UIView* inside = dialogue();
        UIView* holder = [[UIView alloc] initWithFrame:window.bounds];
        [window addSubview:holder];
        [holder addSubview:inside];
        turn(inside, M_PI_2, 1);
        say("in another", inside);
    }
    return 0;
}
"""


@tier("mac")
def check_a_later_controllers_view_is_left_upright() -> None:
    """The view of a controller UIKit never turned stays upright in a landscape app.

    On an iPhone 5 (fw.second.* in tools/devprobe) UIKit turned the one
    controller-backed view a window of an app from before iOS 6 held. A view
    put in beside it, or one whose controller accepts no landscape, stayed
    upright, and a game that keeps its match on such a view draws it on its
    side. The window is the long side across here: left level in it, the
    match lay on its side on the screen. Run, on Mac Catalyst's UIKit, with
    the part of the bridge whole.
    """
    print("\na later controller's view is left upright")
    part = (ROOT / "core/src/bridge/objc_bridge/left_upright.mm").read_text()
    error, answers = _catalyst_run(_LEFT_UPRIGHT_DRIVER.replace("CUT", part), "leftupright")
    said = dict(answers)
    check("the part builds and runs with Mac Catalyst's UIKit", error, "")
    level = "1024x768 from 0,0 to 1024,768"
    upright = "768x1024 from 0,768 to 1024,0"
    check("one with no opinion, and one that refuses, stay upright: the top at the window's left",
          (said.get("no opinion"), said.get("refuses")), (upright, upright))
    check("...asked once for each landscape", said.get("asked"), "2")
    check("...and one the guest made for the room under a bar is where it was put",
          said.get("under a bar"), "768x1004 from 20,768 to 1024,0")
    check("one that accepts a landscape, one with GL in it, one that was turned, "
          "one from iOS 6 and one before anything was turned are left",
          [said.get(k) for k in ("accepts", "with GL", "turned already", "from iOS 6", "nothing turned yet")],
          [level] * 5)
    check("one the app had turned to fill the upright window is level, each time it goes in",
          (said.get("turned by the app"), said.get("turned by the app, put back")), (level, level))
    check("...until the app takes the turn off", said.get("its turn taken off by the app"), upright)
    check("...marked as the turn is undone",
          '[v.layer setValue:@YES forKey:@"ios32TurnUndone"];\n        ++g_overlay_turns_undone;'
          in read_source("core/src/bridge/objc_bridge/run_loop_chrome.mm"), True)
    check("the guest says where it goes in the upright window's points",
          (said.get("mapped"), said.get("frame"), said.get("centre")),
          ("1", "700x900 from 24,700 to 924,0", "700x900 from 62,734 to 962,34"))
    check("the other landscape finds it the other way round, once",
          (said.get("the other landscape"), said.get("once")),
          ("768x1024 from 1024,0 to 0,768",) * 2)
    check("a quarter turn of the guest's own is made on top of it",
          said.get("turned by the guest"), level)
    check("in another view it is an ordinary one again",
          (said.get("elsewhere"), said.get("in another")), ("0", "30x40 from 1,2 to 31,42"))
    check("...and one made upright has the shape of the landscape view it goes into",
          said.get("made upright, in another"), level)

    asked = ["4.2/turned/own/refuses", "0/turned/own/refuses", "4.2/none/own/refuses",
             "5.1/turned/held/refuses", "5.1/turned/own/accepts", "6.0/turned/own/refuses"]
    for env, want in ((None, ["upright", "upright"] + ["turned"] * 4),
                      ("0", ["turned"] * 6)):
        r = subprocess.run([str(M32RUN), "--left-upright", *asked], capture_output=True, text=True, timeout=30,
                           env=dict(os.environ, **({"IOS32_LATER_CONTROLLER_UPRIGHT": env} if env else {})))
        check("m32run --left-upright" + (", with IOS32_LATER_CONTROLLER_UPRIGHT=0" if env else ""),
              [line.split("\t")[1] for line in r.stdout.splitlines()], want)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    check("the bridge asks as the view is made, as it goes in and as the guest places it",
          ("const bool left_upright = leavesItsViewUpright(receiver);" in bridge,
           "leaveUprightInItsWindow(receiver, (void*)controller);" in bridge,
           "noteAnUprightViewInAnother(receiver, arg);" in bridge,
           "if (placeAViewLeftUpright(receiver, sel_name, words)) {" in bridge),
          (True,) * 4)
    check("docs/debugging.md has the switch",
          "- `IOS32_LATER_CONTROLLER_UPRIGHT=0`" in (ROOT / "docs" / "debugging.md").read_text(), True)


# The part that says what a controller answers, whole, with a window of plain
# views: fw.barasked.* of tools/devprobe, whose numbers the check has.
_CONTROLLERS_OWN_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstring>
#include <functional>
#include <unordered_map>
typedef signed char GuestBOOL;
static double g_sdk = 4.3;
static long g_bar = 1;
static uint64_t g_turns = 0;
static double guestLinkedSdkTold() { return g_sdk; }
static long hostInterfaceOrientation() { return g_bar; }
static bool screenFollowsOrientation() { return false; }
static bool Ios32IsASplitView(UIViewController* c) { return [c isKindOfClass:UISplitViewController.class]; }
DECLARED
bool theGuestsWordStands() { return true; }
uint64_t turnsOfTheGuestSoFar() { return g_turns; }
struct ObjCBridge {
    std::unordered_map<const void*, long> rotation_accepted_;
    std::unordered_map<const void*, std::pair<int, uint64_t>> controller_entered_;
    std::unordered_map<const void*, uint64_t> controller_came_;
    uint64_t whenAControllerCame(const void* c) const {
        const auto it = controller_came_.find(c);
        return it == controller_came_.end() ? 0 : it->second;
    }
    void* firstControllerIn(void* window) const;
    void aViewIsTakenOut(void* view);
    bool guestImplements(void* obj, const char* name) {
        return class_getInstanceMethod(object_getClass((id)obj), sel_registerName(name)) !=
               class_getInstanceMethod(UIViewController.class, sel_registerName(name));
    }
    void noteWhatAControllerEnteredUnder(void* window, void* controller);
    int orientationAWindowTurnedTo(void* window) const;
    int orientationAControllerAnswers(void* controller, int told, int ahead);
};
// A window needs an app under Catalyst.
@interface PlainWindow : UIView
@property (nonatomic, assign) UIViewController* rootViewController;
@end
@implementation PlainWindow
@end
#define UIWindow PlainWindow
CUT
static ObjCBridge bridge;
static int g_deep;
@interface Asked : UIViewController {
@public
    unsigned accepts;
}
@end
@implementation Asked
- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)o {
    // One that asks itself which way up it is, which is answered and not asked again.
    if (g_deep >= 0 && ++g_deep < 100) bridge.orientationAControllerAnswers(self, (int)g_bar, 0);
    return (accepts >> o) & 1;
}
@end
static UIViewController* one(unsigned accepts, UIView* into) {
    Asked* c = [Asked new];
    c->accepts = accepts;
    [into addSubview:c.view];
    bridge.noteWhatAControllerEnteredUnder(into, c);
    return c;
}
static void say(const char* what, NSArray* all) {
    printf("%s:", what);
    for (long bar : {3, 1, 4}) {
        g_bar = bar;
        printf(" ");
        for (UIViewController* c in all) printf("%d", bridge.orientationAControllerAnswers(c, (int)g_bar, 0));
    }
    printf("\n");
}
// One further down that says which window it is in, while it is asked for it.
static UIView* g_window;
@interface Within : UIView
@end
@implementation Within
- (id)window { return g_window; }
@end
int main() {
    @autoreleasepool {
        g_deep = -1;
        for (int turned = 1; turned >= 0; --turned) {
            UIWindow* w = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
            UIWindow* second = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 100, 100)];
            // The first is turned as it goes in, by tellControllerWhichWayUp.
            g_bar = turned ? 4 : 1;
            UIViewController* first = one(turned ? 0x18 : 0x2, w);
            if (turned) bridge.rotation_accepted_[first] = 4;
            g_bar = 3;
            UIViewController* out = one(0x1e, w);
            UIViewController* plain = [UIViewController new];
            [w addSubview:plain.view];
            bridge.noteWhatAControllerEnteredUnder(w, plain);
            NSArray* all = @[first, one(0x1e, w), one(0x2, w), plain, [UIViewController new], one(0x1e, second), out];
            [out.view removeFromSuperview];
            say(turned ? "beside one that was turned" : "beside one that was not", all);
            // Which of them came first: as they lie, then as they went in.
            UIView* const plainest = [[UIView new] autorelease];
            [w insertSubview:plainest atIndex:0];
            auto which = [&] {
                UIViewController* const c = (UIViewController*)bridge.firstControllerIn(w);
                return c ? (int)[all indexOfObject:c] : -1;
            };
            printf("the first of them%s: %d", turned ? "" : ", again", which());
            bridge.controller_came_[first] = 5;
            bridge.controller_came_[all[2]] = 3;
            bridge.controller_came_[plain] = 4;
            printf(" %d", which());
            bridge.aViewIsTakenOut([all[2] view]);
            bridge.aViewIsTakenOut(plainest);
            printf(" %d", which());
            [w sendSubviewToBack:[all[1] view]];
            printf(" %d", which());
            bridge.controller_came_.clear();
            for (UIView* v in w.subviews) if (v != plainest) [v removeFromSuperview];
            printf(" %d\n", which());
            // The root in a view of UIKit's, over or under what came later.
            UIView* const wrapper = [[UIView new] autorelease];
            [w addSubview:wrapper];
            [wrapper addSubview:first.view];
            w.rootViewController = first;
            [w insertSubview:plain.view atIndex:0];
            printf("a root in UIKit's own view%s: %d", turned ? "" : ", again", which());
            bridge.controller_came_[plain] = 4;
            printf(" %d", which());
            bridge.controller_came_[first] = 5;
            printf(" %d", which());
            bridge.controller_came_[first] = 3;
            printf(" %d", which());
            [wrapper removeFromSuperview];
            printf(" %d\n", which());
            w.rootViewController = nil;
            bridge.controller_came_.clear();
            for (UIViewController* c in @[first, all[1], all[2], plain]) [w addSubview:c.view];
            if (!turned) continue;
            Asked* inside = [Asked new];
            inside->accepts = 0x1e;
            inside.view = [[Within new] autorelease];
            [first.view addSubview:inside.view];
            g_window = w;
            say("inside the turned one's view", @[inside]);
            g_window = nil;
        }
        Asked* page = [Asked new];
        page->accepts = 0x18;
        UINavigationController* nowhere = [[UINavigationController alloc] initWithRootViewController:page];
        say("a navigation controller that is nowhere, and its page", @[nowhere, page]);
        Asked* shown = [Asked new];
        shown->accepts = 0x1e;
        UINavigationController* in = [[UINavigationController alloc] initWithRootViewController:shown];
        g_bar = 1;
        bridge.noteWhatAControllerEnteredUnder([[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)], in);
        say("one that is up, and its page", @[in, shown]);
        ++g_turns;
        say("after a turn of the device", @[in]);
        g_deep = 0;
        g_bar = 1;
        printf("one that asks itself: %d %d\n", bridge.orientationAControllerAnswers(page, 1, 0), g_deep);
        g_deep = -1;
        g_sdk = 6.0;
        say("from iOS 6", @[page]);
    }
    return 0;
}
"""


_BARS_WORD_DRIVER = r"""
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <vector>
DECLARED
struct ObjCBridge {
    bool embedded_ = true, seven_ = false;
    bool guestDrawsBehindItsBars() { return seven_; }
    void noteABarsWord(void* receiver, const char* sel_name, uint32_t value);
    bool barIsSeenThrough(void* bar);
};
CUT
static ObjCBridge bridge;
static UIImage* picture(CGFloat alpha) {
    UIGraphicsImageRendererFormat* format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(4, 44) format:format]
        imageWithActions:^(UIGraphicsImageRendererContext* c) {
            [[UIColor colorWithRed:0 green:0.4 blue:0 alpha:alpha] setFill];
            [c fillRect:CGRectMake(0, 0, 4, 44)];
        }];
}
// One bar, sent what the word names in order: b/c/p a style of 1/2/0, y/n seen
// through or not, s/g a solid and a glassy picture. A capital is what UIKit read
// out of a nib, which the guest did not send.
static char answer(UIView* view, const char* sent) {
    UINavigationBar* bar = (UINavigationBar*)view;
    for (const char* c = sent; *c; ++c) {
        const bool heard = *c >= 'a';
        const char what = char(*c | 32);
        if (what == 's' || what == 'g') {
            UIImage* image = picture(what == 's' ? 1 : 0.5);
            if ([view isKindOfClass:UIToolbar.class])
                [(UIToolbar*)view setBackgroundImage:image forToolbarPosition:UIBarPositionAny barMetrics:UIBarMetricsDefault];
            else if ([view isKindOfClass:UITabBar.class]) [(UITabBar*)view setBackgroundImage:image];
            else [bar setBackgroundImage:image forBarMetrics:UIBarMetricsDefault];
        } else if (what == 'y' || what == 'n') {
            bar.translucent = what == 'y';
            // The guest's BOOL is a byte of its register.
            if (heard) bridge.noteABarsWord(view, "setTranslucent:", what == 'y' ? 0xff01 : 0xff00);
        } else {
            const int style = what == 'b' ? 1 : what == 'c' ? 2 : 0;
            bar.barStyle = UIBarStyle(style);
            if (heard) bridge.noteABarsWord(view, "setBarStyle:", style);
        }
    }
    const bool first = bridge.barIsSeenThrough(view);
    // What the launcher writes on the bar is not the app's word.
    bar.translucent = !first;
    return bridge.barIsSeenThrough(view) != first ? '?' : first ? 'y' : 'n';
}
int main() {
    @autoreleasepool {
        for (int seven = 0; seven < 2; ++seven) {
            bridge.seven_ = seven;
            for (Class kind in @[ UINavigationBar.class, UIToolbar.class, UITabBar.class ]) {
                printf("%s %s: ", seven ? "7.0" : "4.3", class_getName(kind));
                for (const char* sent : {"", "b", "c", "y", "cp", "yb", "yp", "cn", "nc", "n", "s", "g", "C", "N", "ys"})
                    putchar([kind isEqual:UITabBar.class] && strpbrk(sent, "bcpC")
                                ? '-' : answer([[kind new] autorelease], sent));
                putchar('\n');
            }
        }
        // Nothing else has the word.
        UIView* other = [[UIView new] autorelease];
        bridge.noteABarsWord(other, "setTranslucent:", 1);
        UINavigationBar* bar = [[UINavigationBar new] autorelease];
        bridge.noteABarsWord(bar, "setTintColor:", 1);
        printf("no word: %d %d\n", [other.layer valueForKey:kBarWord] != nil, [bar.layer valueForKey:kBarWord] != nil);
    }
}
"""


@tier("mac")
def check_a_page_begins_behind_a_bar_the_app_asked_to_be_seen_through() -> None:
    """What an app said about seeing through a bar is kept apart from what the launcher wrote on it.

    The launcher gives a guest's bars a look and a translucency of its own. A page
    of a game of iPhone OS 3 with a black translucent bar was pushed down below it
    and cut at the foot, and an app of iOS 7 that asked for an opaque bar had its
    page behind it. Run, on Mac Catalyst's UIKit, against an iPhone 5's answers
    (fw.seethrough.* in tools/devprobe).
    """
    print("\na page begins behind a bar the app asked to be seen through")
    header = (ROOT / "core/include/ios32/objc_bridge.h").read_text()
    declared = header[header.index("enum class BarWord {"):]
    declared = declared[:declared.index("bool barIsSeenThroughFor(")] + "bool barIsSeenThroughFor(BarWord, bool, bool);"
    part = (ROOT / "core/src/bridge/objc_bridge/run_loop_chrome.mm").read_text()
    cut = part[part.index("BarWord barWordAfter("):]
    cut = cut[:cut.index("void ObjCBridge::settleGuestBarsSoon() {")]
    error, answers = _catalyst_run(_BARS_WORD_DRIVER.replace("DECLARED", declared).replace("CUT", cut), "barsword")
    said = dict(answers)
    check("the part builds and runs with Mac Catalyst's UIKit", error, "")
    # nothing, black, black translucent, YES; then the two together either way
    # round; NO; a solid and a glassy picture; both out of a nib; YES with a solid
    # picture.
    check("before iOS 7 a bar is opaque but for a style of 2 or YES, whichever was said last",
          [said.get(f"4.3 {k}") for k in ("UINavigationBar", "UIToolbar")], ["nnyynyynynnnyny"] * 2)
    check("from iOS 7 it is seen through but for NO and a picture with no clear pixel",
          [said.get(f"7.0 {k}") for k in ("UINavigationBar", "UIToolbar")], ["yyyyyyynnnnyyny"] * 2)
    check("...a tab bar the same by its translucency and its picture",
          [said.get(f"{k} UITabBar") for k in ("4.3", "7.0")], ["n--y-----nnn-ny", "y--y-----nny-ny"])
    check("no other view and no other send leaves a word", said.get("no word"), "0 0")
    nib = _part(part, "void ObjCBridge::keepControllerOutOfTheSafeArea(")
    check("...and an app of iOS 7 is not laid out behind every bar regardless",
          "extendedLayoutIncludesOpaqueBars = YES" not in nib, True)


@tier("mac")
def check_a_controllers_orientation_is_its_own() -> None:
    """A controller of an app of before iOS 6 answers its own orientation, not the bar's.

    A game sets the bar upright for its news page and, as it takes the page
    away, sets the bar to what its controller answers: answered the bar, it
    stayed upright with its landscape picture small in the middle. Run, on Mac
    Catalyst's UIKit, with the part of the bridge whole and an iPhone 5's answers
    (fw.barasked.* in tools/devprobe).
    """
    print("\na controller's orientation is its own")
    header = (ROOT / "core/include/ios32/objc_bridge.h").read_text()
    declared = header[header.index("struct AskedController {"):]
    declared = declared[:declared.index("uint64_t turnsOfTheGuestSoFar();")] + "uint64_t turnsOfTheGuestSoFar();"
    part = (ROOT / "core/src/bridge/objc_bridge/controller_orientation.mm").read_text()
    error, answers = _catalyst_run(_CONTROLLERS_OWN_DRIVER.replace("DECLARED", declared).replace("CUT", part),
                                   "controllersown")
    said = dict(answers)
    check("the part builds and runs with Mac Catalyst's UIKit", error, "")
    # The bar at 3, 1 and 4. The first, one that accepts all, one that accepts
    # portrait, one of UIViewController's own, one of it that is nowhere, one in a
    # second window, one taken out again.
    check("in a window each answers what it went in under, by its window's turn, and what it accepts",
          (said.get("beside one that was turned"), said.get("beside one that was not")),
          ("4411134 4411134 4411134", "1311133 1311133 1311133"))
    # The first as they lie; the one that came third of those known; the next
    # once that one's view is taken out; one nobody saw go in, lying first; none.
    check("the window's own is the first that came, not the first as they lie",
          (said.get("the first of them"), said.get("the first of them, again")), ("0 2 3 1 -1",) * 2)
    # Before: 3 each time. The game's view was in UIKit's own since the launcher had made its
    # controller the root, and a library's page beside it passed for the one the window turned.
    check("...and a root whose view UIKit keeps in one of its own is among them",
          [said.get(f"a root in UIKit's own view{k}") for k in ("", ", again")], ["0 0 3 0 3"] * 2)
    check("...one further down in the turned window as well", said.get("inside the turned one's view"), "4 4 4")
    check("a navigation controller answers as its page does, by the bar while it is nowhere",
          (said.get("a navigation controller that is nowhere, and its page"), said.get("one that is up, and its page")),
          ("33 33 44", "11 11 11"))
    check("...and by what the guest is told once the device has been turned",
          said.get("after a turn of the device"), "3 1 4")
    check("one that asks it from inside -shouldAutorotateToInterfaceOrientation: is not asked again",
          said.get("one that asks itself"), "3 2")
    check("from iOS 6 the bar is the answer", said.get("from iOS 6"), "3 1 4")
    launch = (ROOT / "core/host/guest_runtime/runtime_rotation.mm").read_text()
    check("an app that set the bar to a landscape itself is not given the landscape screen as it sets it upright",
          ("[self guestTurnsItself] && guestSaidLandscape() && guestRootController())\n"
           "        g_turned_by_its_own_word = true;" in launch,
           "if (by_its_controller && ![self guestTurnsItself] && !g_turned_by_its_own_word) {" in launch),
          (True, True))


@tier("mac")
def check_a_view_the_app_turned_for_its_upright_window_is_level() -> None:
    """A view an app turned itself, straight in its window, lies as it did in the upright window.

    Until iOS 8 a window stayed upright, and what an app put in it beside its
    controller's view it turned itself, by the status bar's orientation. A social
    SDK's sign-in dialogue goes over a game so. The window is the long side across
    here, where that turn is one too many: the dialogue lay on its side in the
    lower left corner. Run, on Mac Catalyst's UIKit, with the part of the bridge
    whole and an iPhone 5's numbers (fw.dialogue.* in tools/devprobe).
    """
    print("\na view the app turned for its upright window is level")
    part = (ROOT / "core/src/bridge/objc_bridge/left_upright.mm").read_text()
    driver = _LEFT_UPRIGHT_DRIVER[:_LEFT_UPRIGHT_DRIVER.index("int main() {")] + _TURNED_DIALOGUE_MAIN
    error, answers = _catalyst_run(driver.replace("CUT", part), "turneddialogue")
    said = dict(answers)
    check("the part builds and runs with Mac Catalyst's UIKit", error, "")
    level, side = "240x180 from 164,70 to 404,250", "240x180 from 250,164 to 70,404"
    check("turned in the window, before it goes in or before the window is laid out, it is level in the middle",
          [said.get(k) for k in ("turned", "turned first", "turned at the launch")], [level] * 3)
    check("...and it says the place it has in the upright window",
          (said.get("level answers"), said.get("answers")),
          ("0, 0,0 0x0, 0,0, 0 0 0 0", "12, 70,164 180x240, 160,284, 0 1 -1 0"))
    check("...where the app moves it",
          (said.get("placed"), said.get("placed answers")),
          ("220x160 from 214,80 to 434,240", "12, 80,214 160x220, 160,324, 0 1 -1 0"))
    check("turned by the app for the other landscape, it is level in that one",
          said.get("the other landscape"), "220x160 from 134,80 to 354,240")
    check("one with GL in it, a controller's and one inside another view are left to be",
          [said.get(k) for k in ("with GL", "a controller's", "in another")], [side] * 3)

    # A social SDK's full page: in the window first, the long side across, and
    # turned as its animation ends. Before: on its side.
    check("one of the window's own size, turned when it is in the window, fills it and is level",
          (said.get("a whole page"), said.get("a whole page's answers")),
          ("568x320 from 0,0 to 568,320", "12, 0,0 320x568, 160,284, 0 1 -1 0"))
    # Before: 124 points off both ways, what half the sides differ by.
    check("...and so does one that had its middle at the window's own, each time",
          [said.get(k) for k in ("a page in the window's middle", "its answers", "...turned a second time")],
          ["568x320 from 0,0 to 568,320", "12, 0,0 320x568, 160,284, 0 1 -1 0", "568x320 from 0,0 to 568,320"])
    check("...but a small one said to be there is where the upright window has that",
          said.get("a small one there"), "240x180 from 40,-54 to 280,126")
    check("...and one turned before it goes in is unturnWindowOverlay's, as it was",
          said.get("a whole page turned first"), "568x320 from 320,0 to 0,568")

    turned = "0,1,-1,0/240x180@568x320"
    asked = [f"4.3/3/{turned}", f"0/3/{turned}", "7.1/4/0,-0.001,0.001,0/240x180@568x320",
             f"8.0/3/{turned}", f"4.3/4/{turned}", f"4.3/1/{turned}", "4.3/3/1,0,0,1/240x180@568x320",
             "4.3/3/0,1,1,0/240x180@568x320", "4.3/3/0,1,-1,0/320x568@568x320",
             "4.3/3/0,1,-1,0/568x320@568x320", "4.3/3/0,1,-1,0/240x180@320x568",
             "4.3/3/0,1,-1,0/320x568@568x320/there", "4.3/3/0,1,-1,0/568x320@568x320/there"]
    for env, want in ((None, ["upright"] * 3 + ["left"] * 9 + ["upright"]), ("0", ["left"] * 13)):
        r = subprocess.run([str(M32RUN), "--turned-for-upright", *asked], capture_output=True, text=True,
                           timeout=30, env=dict(os.environ, **({"IOS32_TURNED_FOR_UPRIGHT": env} if env else {})))
        check("m32run --turned-for-upright" + (", with IOS32_TURNED_FOR_UPRIGHT=0" if env else ""),
              [line.split("\t")[1] for line in r.stdout.splitlines()], want)
    bridge = read_source("core/src/bridge/objc_bridge.mm")
    check("the bridge asks as the view is turned and as it goes in, and answers its place",
          ("if (stacked == 4) standUprightIfTurnedForIt(receiver, nullptr, words);" in bridge,
           "standUprightIfTurnedForIt((void*)arg, into, nullptr);" in bridge,
           "placeOfAViewLeftUpright((void*)receiver, sel_name, place);" in bridge,
           'if (placeOfAViewLeftUpright((void*)receiver, "frame", r)) {' in bridge),
          (True,) * 4)
    check("docs/debugging.md has the switch",
          "- `IOS32_TURNED_FOR_UPRIGHT=0`" in (ROOT / "docs" / "debugging.md").read_text(), True)


_MAIN_STORYBOARD_DRIVER = r"""
// check_the_main_storyboard_goes_into_the_delegates_window: main_storyboard.mm whole, and
// the delegates of the probe's fw_main_storyboard. A command line program can have no
// window, so a plain object stands for one and says when it is shown.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <cstdio>
#include "ios32/framework_object.h"

static NSMutableArray* g_said;
static NSMutableArray* g_windows;

@interface PlainController : NSObject
@end
@implementation PlainController
@end
@interface PlainWindow : NSObject
@property(assign) CGRect frame;
@property(retain) PlainController* rootViewController;
@property(assign, getter=isHidden) BOOL hidden;
- (instancetype)initWithFrame:(CGRect)frame;
- (void)makeKeyAndVisible;
@end
static NSString* named(PlainWindow* w);
@implementation PlainWindow
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super init])) {
        _frame = frame;
        _hidden = YES;
        [g_windows addObject:self];
    }
    return self;
}
- (void)makeKeyAndVisible {
    if (self.hidden) [g_said addObject:[named(self) stringByAppendingString:@" BecomeVisible"]];
    self.hidden = NO;
}
@end
@interface OwnWindow : PlainWindow
@end
@implementation OwnWindow
@end
static NSString* named(PlainWindow* w) {
    if (!w) return @"nil";
    if ([w isKindOfClass:[OwnWindow class]]) return @"own";
    return w.rootViewController ? @"board's" : @"another";
}

#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1
#define UIWindow PlainWindow
#define UIViewController PlainController
namespace ios32 {
//@@CUT@@
}
#undef UIWindow
#undef UIViewController

static PlainWindow* ownWindow() {
    PlainWindow* const w = [[OwnWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
    w.rootViewController = [PlainController new];
    return w;
}

@interface Bare : NSObject
@property(retain) PlainWindow* beside;
- (void)launched;
@end
@implementation Bare
- (void)launched {}
@end
@interface Holding : Bare {
  @public
    PlainWindow* _window;
}
- (PlainWindow*)window;
- (void)setWindow:(PlainWindow*)w;
@end
@implementation Holding
- (PlainWindow*)window {
    [g_said addObject:[@"window is " stringByAppendingString:named(_window)]];
    return _window;
}
- (void)setWindow:(PlainWindow*)w {
    [g_said addObject:[@"setWindow: " stringByAppendingString:named(w)]];
    _window = w;
}
@end

#define DELEGATE(NAME, SUPER, BODY) @interface NAME : SUPER @end @implementation NAME BODY @end
DELEGATE(plain, Holding, )
DELEGATE(own, Holding, -(void)launched { [self setWindow:ownWindow()]; [_window makeKeyAndVisible]; })
DELEGATE(unshown, Holding, -(void)launched { [self setWindow:ownWindow()]; })
DELEGATE(held, Holding, -(void)launched { self.beside = _window; [self setWindow:ownWindow()]; [_window makeKeyAndVisible]; })
DELEGATE(beside, Holding, -(void)launched { self.beside = ownWindow(); [self.beside makeKeyAndVisible]; })
DELEGATE(given, Holding, -(PlainWindow*)window {
    if (!_window) _window = [[OwnWindow alloc] initWithFrame:CGRectMake(0, 0, 320, 568)];
    return [super window];
})
DELEGATE(none, Bare, )
DELEGATE(dropped, Holding, -(void)launched { [self setWindow:nil]; })
DELEGATE(unkeyed, Holding, -(void)launched {
    [self setWindow:ownWindow()];
    [g_said addObject:@"own BecomeVisible"];
    _window.hidden = NO;
})
DELEGATE(both, Holding, -(void)launched {
    [_window makeKeyAndVisible];
    self.beside = ownWindow();
    [self.beside makeKeyAndVisible];
})
DELEGATE(asked, Bare, -(PlainWindow*)window { [g_said addObject:@"window is nil"]; return nil; })
DELEGATE(told, Bare, -(void)setWindow:(PlainWindow*)w { [g_said addObject:@"setWindow:"]; self.beside = w; })

int main() {
    for (Class c : {[plain class], [own class], [unshown class], [held class], [beside class], [given class],
                    [none class], [dropped class], [unkeyed class], [both class], [asked class], [told class]}) {
        g_said = [NSMutableArray new];
        g_windows = [NSMutableArray new];
        Bare* const delegate = [c new];
        NSMutableArray* const adopted = [NSMutableArray array];
        void (^adopt)(PlainWindow*) = ^(PlainWindow* w) { [adopted addObject:named(w)]; };
        PlainController* const first = [PlainController new];
        ios32::seatTheMainStoryboard(first, delegate, CGRectMake(0, 0, 320, 568), adopt);
        [g_said addObject:@"willFinishLaunching"];
        NSMutableArray* const there = [NSMutableArray array];
        for (PlainWindow* w in g_windows)
            [there addObject:[named(w) stringByAppendingString:w.hidden ? @" hidden" : @""]];
        [g_said addObject:[NSString stringWithFormat:@"didFinishLaunching with (%@)", [there componentsJoinedByString:@", "]]];
        const bool seated = g_windows.count && [g_windows[0] rootViewController] == first;
        [delegate launched];
        [g_said addObject:@"didFinishLaunching ends"];
        ios32::showTheMainStoryboard(delegate, adopt);
        printf("%s: %s\n", class_getName(c), [g_said componentsJoinedByString:@"; "].UTF8String);
        NSMutableArray* const left = [NSMutableArray array];
        for (PlainWindow* w in g_windows)
            [left addObject:[NSString stringWithFormat:@"%@ %@%@", named(w), NSStringFromCGRect(w.frame), w.hidden ? @" hidden" : @""]];
        printf("%s.windows: %s\n", class_getName(c), [left componentsJoinedByString:@"; "].UTF8String);
        printf("%s.seated: %s, %s\n", class_getName(c), seated ? "yes" : "no", [adopted componentsJoinedByString:@" "].UTF8String);
    }
    return 0;
}
"""


@tier("mac")
def check_the_main_storyboard_goes_into_the_delegates_window() -> None:
    """The storyboard an Info.plist names is shown in the window the delegate has when it has launched.

    UIKit seats the first controller in what the delegate's `window` answers, or in a
    window it hands over, and shows the delegate's `window` after the launch. An app
    that puts a window of its own there had the first one shown over it here, for good:
    a car maker's app stood at its opening picture with its page working underneath. Run
    with a stand-in for UIWindow and an iPhone 5's answers.
    """
    print("\nthe main storyboard goes into the delegate's window")
    part = (ROOT / "core/src/bridge/objc_bridge/main_storyboard.mm").read_text()
    error, answers = _catalyst_run(_MAIN_STORYBOARD_DRIVER.replace("//@@CUT@@", part), "mainstoryboard")
    said = dict(answers)
    check("main_storyboard.mm builds and runs with a stand-in for the window", error, "")
    phone = dict(line.split("\t") for line in
                 (ROOT / "tests/data/device_main_storyboard_iphone5_ios9.txt").read_text().splitlines()
                 if line and not line.startswith("#"))

    # What is compared of a launch: who is asked and told, and the windows shown. Of what
    # follows the launch the phone's first question and any window shown; it asks again
    # for the bar, and the probe has a window of its own by then.
    def before(told: str) -> list[str]:
        return [e for e in told.split("; ")[:told.split("; ").index("didFinishLaunching ends")]
                if re.match(r"window is|setWindow:|(will|did)FinishLaunching|.* BecomeVisible", e)]

    def after(told: str) -> list[str]:
        events = told.split("; ")
        rest = events[events.index("didFinishLaunching ends") + 1:]
        rest = rest[:rest.index("UIApplicationDidFinishLaunching")] if "UIApplicationDidFinishLaunching" in rest else rest
        return [e for i, e in enumerate(rest) if e.endswith("BecomeVisible") or i == 0 and e.startswith("window is")]

    names = [n for n in phone if "." not in n]
    check("twelve delegates were asked on the phone", len(names), 12)
    for name in names:
        ours = said.get(name, "didFinishLaunching ends")
        check(f"{name}: asked, told and shown as on the phone",
              (before(ours), after(ours), said.get(f"{name}.windows")),
              (before(phone[name]), after(phone[name]), phone[f"{name}.windows"]))
    check("the first controller is in the window that is there, which belongs to the host's scene by then",
          [said.get(f"{n}.seated") for n in ("plain", "given", "own", "none")],
          ["yes, another board's", "yes, own own", "yes, another", "no, "])
    launch = read_source("core/src/bridge/objc_bridge.mm")
    order = ["seatTheMainStoryboard(root, delegate,", "from_a_storyboard = true;",
             "\n            sendLaunchCallback(delegate, ^{\n                if (!from_a_storyboard) return;\n"
             "                showTheMainStoryboard(delegate,", "key_window_ = (void*)w;",
             "payOwedBecomeActive();"]
    places = [launch.find(text, launch.find(order[0])) for text in order]
    check("the launch seats it before the delegate hears and shows it after, as the key window",
          places == sorted(places) and -1 not in places, True)
    told = launch[launch.index("    auto sendLaunchCallback = [&](id delegate, void (^shows)(void) = nil) {"):]
    told = told[:told.index("\n    };\n")]
    check("...once the delegate has heard and before the notification is posted, as on the phone",
          (told.index("fn(delegate, plain, app);") < told.index("if (shows && !shut_down_ && !died_) shows();")
           < told.index('postNotificationName:@"UIApplicationDidFinishLaunchingNotification"'),
           [e for e in phone["plain"].split("; ")
            if e in ("didFinishLaunching ends", "board's BecomeVisible", "UIApplicationDidFinishLaunching")]),
          (True, ["didFinishLaunching ends", "board's BecomeVisible", "UIApplicationDidFinishLaunching"]))


_KEYBOARD_TOLD_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_the_keyboard_is_told_once_a_change: what an app is told of UIKit's posts, by
// ios32/keyboard_told.h alone. An argument is a list of posts, "willShow 336 a": the
// height of the keyboard at its end and whose it is, in capitals for a web page's.
#include "ios32/keyboard_told.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <string>
using ios32::KeyboardTold;
int main(int argc, char** argv) {
    static const char* const kNames[] = {"willChange", "willShow", "willHide", "didChange", "didShow", "didHide"};
    for (int a = 1; a < argc; ++a) {
        KeyboardTold keyboard;
        std::string told;
        std::stringstream posts(argv[a]);
        std::string post;
        while (std::getline(posts, post, ',')) {
            char name[32] = {}, whose = 0;
            double height = 0;
            std::sscanf(post.c_str(), " %31s %lf %c", name, &height, &whose);
            // A change that ends off the screen is written with its height below nothing,
            // and a going that ends where the keyboard was with a mark before its name.
            const bool there = name[0] == '^';
            if (there) memmove(name, name + 1, strlen(name));
            const bool hides = !there && (strstr(name, "Hide") || height < 0);
            height = std::fabs(height);
            int note = 0;
            while (strcmp(kNames[note], name)) ++note;
            static const char kWhose[128] = {};
            const auto answer = keyboard.hears(static_cast<KeyboardTold::Note>(note),
                                               {0, hides ? 844 : 844 - height, 390, height}, !hides,
                                               kWhose + whose, whose >= 'A' && whose <= 'Z');
            auto say = [&](const std::string& s) { told += (told.empty() ? "" : ", ") + s; };
            if (answer.gone_first) say("gone " + std::to_string(std::lround(answer.from.h)));
            if (answer.told) say(std::string(name) + " " + std::to_string(std::lround(height)));
            if (answer.elsewhere) say("at " + std::to_string(std::lround(answer.end.y)));
        }
        std::printf("%s\n", told.c_str());
    }
}
"""


def _keyboard_set(height: int, whose: str, times: int = 1, hides: bool = False) -> list[str]:
    """What UIKit posts of one showing or hiding, `times` over."""
    h, what = (-height, "Hide") if hides else (height, "Show")
    return [f"willChange {h} {whose}", f"will{what} {height} {whose}",
            f"didChange {h} {whose}", f"did{what} {height} {whose}"] * times


def _keyboard_heard(height: int, hides: bool = False) -> str:
    what = "Hide" if hides else "Show"
    return f"willChange {height}, will{what} {height}, didChange {height}, did{what} {height}"


@tier("mac")
def check_the_keyboard_is_told_once_a_change() -> None:
    """An app hears one set of notifications for a change of the keyboard.

    A sign-in dialogue of the era made its web view larger at each willShow in
    landscape and smaller at each willHide. UIKit of today posts several of the
    first for a move between two fields of a page and none of the second, and the
    page grew over its own close button until nothing but white was seen. What an
    iPhone 5 and the simulators post was measured with Devprobe's fw_keyboard_fields
    and fw_keyboard_page; the posts below are the simulators', the answers the phone's.
    """
    print("\nthe keyboard is told once a change")
    up, hide = _keyboard_set, _keyboard_heard
    cases = [
        ("a field, then another of the same keyboard: a set each",
         up(336, "a") + up(336, "b"), [hide(336), hide(336)]),
        ("a set UIKit posts twice over is told once",
         up(336, "a") + up(291, "b", 2), [hide(336), hide(291)]),
        ("...and one whose height is mended is told again at the last",
         up(302, "a") + ["willShow 308 b", "didShow 308 b"] + ["willShow 336 b", "didShow 336 b"] * 2,
         [hide(302), "willShow 308, didShow 308, willShow 336, didShow 336"]),
        ("what comes of a set once it is there is told once",
         up(380, "a") + ["didShow 380 a", "didChange 380 a"], [hide(380)]),
        ("away, and there again at once",
         up(336, "a") + up(336, "a", hides=True) + up(336, "a"), [hide(336), hide(336, True), hide(336)]),
        ("...and begun before the going is over, each has its end",
         up(336, "a") + up(336, "a", hides=True)[:2] + up(336, "b")[:2] + up(336, "a", hides=True)[2:] + up(336, "b")[2:],
         [hide(336), "willChange 336, willHide 336, willChange 336, willShow 336, "
                     "didChange 336, didHide 336, didChange 336, didShow 336"]),
        ("...and cut short by the next coming, it ends where the app was told",
         up(336, "a") + up(336, "a", hides=True)[:2] + ["^didChange 336 a", "^didHide 336 a"] + up(336, "b"),
         [hide(336), "willChange 336, willHide 336, didChange 336, at 844, didHide 336, at 844", hide(336)]),
        ("a page's next field: the keyboard goes and comes, once",
         up(380, "W") + up(335, "W", 3) + up(380, "W"),
         [hide(380), "gone 380", hide(335), "gone 335", hide(380)]),
        ("...and nothing where it is the same keyboard over again",
         up(380, "W") + up(380, "W", 3) + up(380, "W", hides=True), [hide(380), hide(380, True)]),
        ("...and what UIKit says late of the one before is the end of the last",
         up(380, "W")[:2] + up(335, "W")[:2] + up(380, "W")[2:] + up(335, "W")[2:],
         ["willChange 380, willShow 380, gone 380, willChange 335, willShow 335, "
          "didChange 380, at 509, didShow 380, at 509"]),
        ("a page after a field of the app's own is a set like any other",
         up(336, "a") + up(380, "W"), [hide(336), hide(380)]),
        ("one that goes without having come is not told",
         up(336, "a", hides=True) + up(336, "a"), [hide(336)]),
        ("...nor told going twice", up(336, "a") + up(336, "a", 2, hides=True), [hide(336), hide(336, True)]),
        ("...nor at the end of a coming",
         up(336, "a", hides=True)[:2] + up(336, "a")[:2] + ["didHide 336 a"] + up(336, "a")[2:], [hide(336)]),
        ("another height in the place of one over again is told",
         up(336, "a") + ["willChange 336 a", "willShow 300 a", "didShow 300 a"],
         [hide(336), "willShow 300, didShow 300"]),
        ("one that is never docked comes and goes by its frame alone",
         ["willChange 200 a", "didChange 200 a", "willChange -200 a", "didChange -200 a"],
         ["willChange 200, didChange 200, willChange 200, didChange 200"]),
        ("a floating one that moves is told to have, and to have gone",
         up(300, "a") + ["willChange 200 a", "willHide 200 a", "didChange 200 a", "didHide 200 a",
                         "willChange -200 a", "didChange -200 a"],
         [hide(300), "willChange 200, willHide 200, didChange 200, didHide 200, willChange 200, didChange 200"]),
    ]
    with tempfile.TemporaryDirectory() as tmp:
        program, exe = Path(tmp) / "told.cpp", Path(tmp) / "told"
        program.write_text(_KEYBOARD_TOLD_DRIVER)
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                                "-I", str(ROOT / "core/include"), "-o", str(exe), str(program)],
                               capture_output=True, text=True, timeout=600)
        check("the header builds on its own, warnings as errors", built.stderr.strip()[-1500:], "")
        if built.returncode:
            return
        said = subprocess.run([str(exe), *(", ".join(posts) for _, posts, _ in cases)],
                              capture_output=True, text=True, timeout=60).stdout.splitlines()
    for (name, _, want), got in zip(cases, said + [""] * len(cases)):
        check(name, got, ", ".join(want))


_KEYBOARD_NOTES_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_what_the_guest_hears_of_the_keyboard: keyboard_frames.mm and keyboard_notes.mm
// whole, with a bridge of a few words, a display and a window that are plain objects, and
// Foundation's own notification centres.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <array>
#include <atomic>
#include <cstring>
#include <string>
#include <vector>
#include "ios32/keyboard_told.h"
@interface PlainScreen : NSObject
@property(nonatomic) CGRect bounds;
@property(nonatomic, retain) UIView* coordinateSpace;
+ (PlainScreen*)mainScreen;
@end
@implementation PlainScreen
+ (PlainScreen*)mainScreen { static PlainScreen* one = [PlainScreen new]; return one; }
@end
@interface PlainScene : NSObject
@property(nonatomic, retain) UIView* coordinateSpace;
@end
@implementation PlainScene
- (PlainScreen*)screen { return PlainScreen.mainScreen; }
@end
@interface PlainWindow : UIView
@property(nonatomic, retain) PlainScene* windowScene;
@end
@implementation PlainWindow
@end
static UIResponder* g_first = nil;
@interface PlainApplication : NSObject
+ (PlainApplication*)sharedApplication;
@end
@implementation PlainApplication
+ (PlainApplication*)sharedApplication { static PlainApplication* one = [PlainApplication new]; return one; }
- (BOOL)sendAction:(SEL)action to:(id)to from:(id)from forEvent:(id)event { [g_first performSelector:action withObject:from]; return g_first != nil; }
@end
// What WebKit's page is taken to be: a class of its name may be there already.
@interface PlainPage : UIView
@end
@implementation PlainPage
@end
#define UIWindow PlainWindow
#define UIScreen PlainScreen
#define UIApplication PlainApplication
static int g_said = 0;
#define NSLog(...) (++g_said)
static bool g_follows, g_upright;
static int g_orientation = 1;
namespace ios32 { static bool screenFollowsOrientation() { return g_follows; } }
@@PLACES@@
namespace ios32 {
@@STRUCT@@
static bool screenBoundsUpright() { return g_upright; }
static int hostInterfaceOrientation() { return g_orientation; }
static bool g_own_post = false;
static bool insideTheGuestsOwnPost() { return g_own_post; }
@@TURNS@@
struct ObjCBridge {
    bool embedded_ = true, shut_down_ = false, died_ = false;
    std::vector<void*> lifecycle_observers_, windows_;
    const std::vector<void*>& guestWindows() { return windows_; }
    void* key_ = nullptr;
    void* guestKeyWindow() { return key_; }
    void hearTheKeyboard();
@@MEMBERS@@
};
}
#define objc_getClass(name) (strcmp(name, "WKWebView") ? Nil : [PlainPage class])
@@FRAMES@@
namespace ios32 {
@@NOTES@@
}
using ios32::ObjCBridge;

static NSString* rect(CGRect r) {
    return [NSString stringWithFormat:@"%g %g %g %g", r.origin.x, r.origin.y, r.size.width, r.size.height];
}
@interface Ear : NSObject {
@public
    NSMutableArray* heard;
    NSDictionary* last;
    id from;
}
@end
@implementation Ear
- (void)say:(NSString*)name {
    name = [name stringByReplacingOccurrencesOfString:@"UIKeyboard" withString:@""];
    name = [name stringByReplacingOccurrencesOfString:@"Notification" withString:@""];
    [heard addObject:[name stringByReplacingOccurrencesOfString:@"ChangeFrame" withString:@"Change"]];
}
- (void)told:(NSNotification*)note {
    [last release];
    last = [note.userInfo retain];
    from = note.object;
    const CGRect end = [last[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    [self say:[NSString stringWithFormat:@"%@ %g", note.name, MIN(end.size.width, end.size.height)]];
}
- (void)takesNothing { [self say:@"nothing taken"]; }
@end

static ObjCBridge* g_bridge;
static Ear* g_ear;
// msgSend's own part of a registration: to which centre it goes.
static NSNotificationCenter* centreFor(const char* sel, std::vector<uint64_t> args) {
    NSNotificationCenter* const usual = NSNotificationCenter.defaultCenter;
    void* const other = g_bridge->keyboardCentreFor((void*)usual, sel, args);
    return other ? (NSNotificationCenter*)other : usual;
}
static void observe(id ear, SEL sel, NSString* name) {
    [centreFor("addObserver:selector:name:object:", {0, 0, (uint64_t)ear, (uint64_t)sel, (uint64_t)name, 0})
        addObserver:ear selector:sel name:name object:nil];
}
static void leaves(id ear) {
    g_bridge->leaveTheKeyboardsCentreToo((void*)NSNotificationCenter.defaultCenter, "removeObserver:", {0, 0, (uint64_t)ear});
}
static void leaves(id ear, NSString* name) {
    g_bridge->leaveTheKeyboardsCentreToo((void*)NSNotificationCenter.defaultCenter, "removeObserver:name:object:",
                                         {0, 0, (uint64_t)ear, (uint64_t)name, 0});
}
static void post(NSString* name, CGRect begin, CGRect end) {
    [NSNotificationCenter.defaultCenter postNotificationName:name object:PlainScreen.mainScreen
        userInfo:@{UIKeyboardFrameBeginUserInfoKey : [NSValue valueWithCGRect:begin],
                   UIKeyboardFrameEndUserInfoKey : [NSValue valueWithCGRect:end],
                   UIKeyboardAnimationDurationUserInfoKey : @0.25}];
}
// The keyboard comes to `height`, or goes, as UIKit posts it: the four of a set.
static void comes(double height, double was) {
    const CGRect all = PlainScreen.mainScreen.bounds;
    const CGFloat w = all.size.width, h = all.size.height;
    const CGRect from = CGRectMake(0, h - was, w, was ? was : height), to = CGRectMake(0, h - height, w, height ? height : was);
    post(UIKeyboardWillChangeFrameNotification, from, to);
    post(height ? UIKeyboardWillShowNotification : UIKeyboardWillHideNotification, from, to);
    post(UIKeyboardDidChangeFrameNotification, from, to);
    post(height ? UIKeyboardDidShowNotification : UIKeyboardDidHideNotification, from, to);
}
static void say(const char* what, NSString* it) { printf("%s: %s\n", what, it.UTF8String); }
static void heard(const char* what) {
    say(what, [g_ear->heard componentsJoinedByString:@", "]);
    [g_ear->heard removeAllObjects];
}
static NSString* frames() {
    NSDictionary* const i = g_ear->last;
    const CGPoint a = [i[UIKeyboardCenterBeginUserInfoKey] CGPointValue], b = [i[UIKeyboardCenterEndUserInfoKey] CGPointValue];
    return [NSString stringWithFormat:@"%@ to %@, middle %g %g to %g %g, bounds %@", rect([i[UIKeyboardFrameBeginUserInfoKey] CGRectValue]),
                                      rect([i[UIKeyboardFrameEndUserInfoKey] CGRectValue]), a.x, a.y, b.x, b.y,
                                      rect([i[UIKeyboardBoundsUserInfoKey] CGRectValue])];
}
static NSString* carried(UIView* by, const char* sel, id other) {
    const CGRect told = [g_ear->last[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    float r[4] = {(float)told.origin.x, (float)told.origin.y, (float)told.size.width, (float)told.size.height};
    const int how = g_bridge->carryTheKeyboardsFrame((void*)by, sel, (void*)other, r);
    return [NSString stringWithFormat:@"%d %g %g %g %g", how, r[0], r[1], r[2], r[3]];
}

int main() {
    @autoreleasepool {
        ObjCBridge bridge;
        g_bridge = &bridge;
        g_ear = [Ear new];
        g_ear->heard = [NSMutableArray new];
        PlainScreen* const display = PlainScreen.mainScreen;
        PlainScene* const scene = [PlainScene new];
        const auto show = [&](CGSize glass, CGSize guest, CGAffineTransform fit) {
            display.bounds = (CGRect){CGPointZero, glass};
            display.coordinateSpace = [[UIView alloc] initWithFrame:display.bounds];
            scene.coordinateSpace = display.coordinateSpace;
            PlainWindow* const w = [[PlainWindow alloc] initWithFrame:(CGRect){CGPointZero, guest}];
            w.windowScene = scene;
            w.transform = fit;
            w.center = CGPointMake(glass.width / 2, glass.height / 2);
            bridge.key_ = (void*)w;
            bridge.windows_ = {(void*)w};
            return w;
        };
        PlainWindow* window = show({390, 844}, {320, 568}, CGAffineTransformMakeScale(1.21875, 1.21875));
        bridge.hearTheKeyboard();
        bridge.hearTheKeyboard();
        say("listeners", [NSString stringWithFormat:@"%zu", bridge.lifecycle_observers_.size()]);
        for (NSString* name in @[ UIKeyboardWillChangeFrameNotification, UIKeyboardWillShowNotification, UIKeyboardWillHideNotification,
                                  UIKeyboardDidChangeFrameNotification, UIKeyboardDidShowNotification, UIKeyboardDidHideNotification ])
            observe(g_ear, @selector(told:), name);
        UIView* const field = [UIView new];
        g_first = field;
        comes(336, 0);
        heard("a field");
        say("from nobody", g_ear->from ? @"no" : @"yes");
        say("a field's frames", frames());
        say("another key", [g_ear->last[UIKeyboardAnimationDurationUserInfoKey] description]);
        say("a view, from the window", carried(field, "convertRect:fromView:", nil));
        say("the window, from the screen", carried(window, "convertRect:fromWindow:", nil));
        comes(336, 336);
        heard("the same over again");
        comes(400, 336);
        heard("taller");
        say("taller's frames", frames());
        comes(0, 400);
        heard("away");
        say("away's frames", frames());

        // A going cut short by the next coming, which UIKit ends where the keyboard was.
        comes(336, 0);
        const CGRect here = CGRectMake(0, 508, 390, 336), gone = CGRectMake(0, 844, 390, 336);
        post(UIKeyboardWillChangeFrameNotification, here, gone);
        post(UIKeyboardWillHideNotification, here, gone);
        post(UIKeyboardDidChangeFrameNotification, here, here);
        post(UIKeyboardDidHideNotification, here, here);
        [g_ear->heard removeObjectsInRange:NSMakeRange(0, 4)];
        heard("cut short");
        say("cut short's frames", frames());

        // A page.
        PlainPage* const page = [PlainPage new];
        UIView* const content = [UIView new];
        [page addSubview:content];
        g_first = content;
        comes(380, 0);
        [g_ear->heard removeAllObjects];
        const CGRect one = CGRectMake(0, 464, 390, 380), next = CGRectMake(0, 509, 390, 335);
        post(UIKeyboardWillChangeFrameNotification, one, next);
        heard("a page's next field, at its first post");
        say("...its frames", frames());
        post(UIKeyboardWillShowNotification, one, next);
        post(UIKeyboardDidChangeFrameNotification, one, next);
        post(UIKeyboardDidShowNotification, one, next);
        comes(335, 335);
        heard("...and the rest");
        comes(0, 335);
        [g_ear->heard removeAllObjects];

        // By a method that takes nothing, by a block, taken off by name and altogether.
        g_first = field;
        leaves(g_ear, UIKeyboardWillChangeFrameNotification);
        leaves(g_ear, UIKeyboardDidChangeFrameNotification);
        comes(336, 0);
        heard("two names left");
        leaves(g_ear);
        observe(g_ear, @selector(takesNothing), UIKeyboardWillShowNotification);
        observe(g_ear, @selector(takesNothing), @"another's");
        id const token = [centreFor("addObserverForName:object:queue:usingBlock:", {0, 0, (uint64_t)UIKeyboardWillHideNotification, 0, 0, 0})
            addObserverForName:UIKeyboardWillHideNotification object:nil queue:nil
                    usingBlock:^(NSNotification* note) { [g_ear say:@"a block"]; }];
        comes(0, 336);
        comes(336, 0);
        heard("a method and a block");
        [NSNotificationCenter.defaultCenter postNotificationName:@"another's" object:nil];
        heard("another's name");
        leaves(token);
        leaves(g_ear);
        comes(0, 336);
        comes(336, 0);
        heard("nobody left");
        comes(0, 336);
        // The guest's own post.
        observe(g_ear, @selector(told:), UIKeyboardWillShowNotification);
        ios32::g_own_post = true;
        [NSNotificationCenter.defaultCenter postNotificationName:UIKeyboardWillShowNotification object:g_ear
            userInfo:@{UIKeyboardFrameEndUserInfoKey : [NSValue valueWithCGRect:CGRectMake(1, 2, 3, 4)]}];
        ios32::g_own_post = false;
        heard("the guest's own");
        say("...from itself", g_ear->from == g_ear ? @"yes" : @"no");

        // A landscape app of before iOS 8, both ways up: its window is level here.
        window = show({844, 390}, {568, 320}, CGAffineTransformMakeScale(1.21875, 1.21875));
        g_follows = g_upright = true;
        for (int way : {3, 4}) {
            g_orientation = way;
            comes(181, 0);
            NSString* const name = way == 3 ? @"right" : @"left";
            say([NSString stringWithFormat:@"landscape %@", name].UTF8String, frames());
            say([NSString stringWithFormat:@"landscape %@, a view, from the window", name].UTF8String, carried(field, "convertRect:fromView:", nil));
            say([NSString stringWithFormat:@"landscape %@, from its own window", name].UTF8String, carried(field, "convertRect:fromView:", window));
            say([NSString stringWithFormat:@"landscape %@, taken for the view's", name].UTF8String, carried(field, "convertRect:toView:", nil));
            say([NSString stringWithFormat:@"landscape %@, the window, from the screen", name].UTF8String, carried(window, "convertRect:fromWindow:", nil));
            say([NSString stringWithFormat:@"landscape %@, from a view", name].UTF8String, carried(field, "convertRect:fromView:", page));
            comes(0, 181);
        }
        // What UIKit posts for a controller that takes a portrait alone, on that display.
        g_orientation = 3;
        observe(g_ear, @selector(told:), UIKeyboardWillHideNotification);
        post(UIKeyboardWillShowNotification, CGRectMake(0, 844, 390, 237), CGRectMake(0, 607, 390, 237));
        say("told of the other display", frames());
        post(UIKeyboardWillHideNotification, CGRectMake(0, 607, 390, 237), CGRectMake(0, 844, 390, 237));
        say("...and its going", frames());
        // One of iOS 8, whose screen turned with it.
        g_upright = false;
        comes(181, 0);
        say("landscape of iOS 8", frames());
        comes(0, 181);
        // One that draws a landscape in its upright window, which the launcher turns.
        g_follows = false;
        for (int way : {1, -1}) {
            show({844, 390}, {320, 568}, CGAffineTransformMake(0, 1.21875 * way, -1.21875 * way, 0, 0, 0));
            comes(181, 0);
            say(way > 0 ? "turned by the launcher" : "turned the other way", frames());
            comes(0, 181);
        }
        // An iPhone app in the middle of an iPad, and a keyboard that does not reach it.
        show({820, 1180}, {320, 480}, CGAffineTransformMakeScale(1.5, 1.5));
        comes(100, 0);
        say("not reached", frames());
        comes(0, 100);
        // A small window of the app's own in front is not its screen.
        window = show({390, 844}, {320, 568}, CGAffineTransformMakeScale(1.21875, 1.21875));
        PlainWindow* const small = [[PlainWindow alloc] initWithFrame:CGRectMake(0, 0, 100, 50)];
        small.windowScene = scene;
        bridge.windows_.push_back((void*)small);
        bridge.key_ = (void*)small;
        comes(336, 0);
        say("behind a small window", frames());
        bridge.shut_down_ = true;
        [g_ear->heard removeAllObjects];
        comes(0, 336);
        heard("after the session");
    }
}
"""

_KEYBOARD_NOTES_ANSWERS = {
    "listeners": "6",
    "a field": "WillChange 214, WillShow 214, DidChange 214, DidShow 214",
    "from nobody": "yes",
    "a field's frames": "0 568 320 214 to 0 354 320 214, middle 160 675 to 160 461, bounds 0 0 320 214",
    "another key": "0.25",
    "a view, from the window": "0 0 354 320 214",
    "the window, from the screen": "2 0 354 320 214",
    "the same over again": "",
    "taller": "WillChange 266, WillShow 266, DidChange 266, DidShow 266",
    "taller's frames": "0 354 320 214 to 0 302 320 266, middle 160 461 to 160 435, bounds 0 0 320 266",
    "away": "WillChange 266, WillHide 266, DidChange 266, DidHide 266",
    "away's frames": "0 302 320 266 to 0 568 320 266, middle 160 435 to 160 701, bounds 0 0 320 266",
    "cut short": "WillChange 214, WillHide 214, DidChange 214, DidHide 214",
    "cut short's frames": "0 354 320 214 to 0 568 320 214, middle 160 461 to 160 675, bounds 0 0 320 214",
    "a page's next field, at its first post": "WillChange 250, WillHide 250, DidChange 250, DidHide 250, WillChange 213",
    "...its frames": "0 568 320 213 to 0 355 320 213, middle 160 674.5 to 160 461.5, bounds 0 0 320 213",
    "...and the rest": "WillShow 213, DidChange 213, DidShow 213",
    "two names left": "WillShow 214, DidShow 214",
    "a method and a block": "a block, nothing taken",
    "another's name": "nothing taken",
    "nobody left": "",
    "the guest's own": "WillShow 3",
    "...from itself": "yes",
    "landscape right": "-149 0 149 568 to 0 0 149 568, middle -74.5 284 to 74.5 284, bounds 0 0 568 149",
    "landscape right, a view, from the window": "1 0 171 568 149",
    "landscape right, from its own window": "1 0 171 568 149",
    "landscape right, taken for the view's": "1 -248 0 568 149",
    "landscape right, the window, from the screen": "2 0 0 149 568",
    "landscape right, from a view": "0 0 0 149 568",
    "landscape left": "320 0 149 568 to 171 0 149 568, middle 394.5 284 to 245.5 284, bounds 0 0 568 149",
    "landscape left, a view, from the window": "1 0 171 568 149",
    "landscape left, from its own window": "1 0 171 568 149",
    "landscape left, taken for the view's": "1 0 248 568 149",
    "landscape left, the window, from the screen": "2 171 0 149 568",
    "landscape left, from a view": "0 171 0 149 568",
    "told of the other display": "-195 0 195 568 to 0 0 195 568, middle -97.5 284 to 97.5 284, bounds 0 0 568 195",
    "...and its going": "0 0 195 568 to -195 0 195 568, middle 97.5 284 to -97.5 284, bounds 0 0 568 195",
    "landscape of iOS 8": "0 320 568 149 to 0 171 568 149, middle 284 394.5 to 284 245.5, bounds 0 0 568 149",
    "turned by the launcher": "320 0 149 568 to 171 0 149 568, middle 394.5 284 to 245.5 284, bounds 0 0 568 149",
    "turned the other way": "-149 0 149 568 to 0 0 149 568, middle -74.5 284 to 74.5 284, bounds 0 0 568 149",
    "not reached": "0 480 320 0 to 0 480 320 0, middle 160 480 to 160 480, bounds 0 0 320 0",
    "behind a small window": "0 568 320 214 to 0 354 320 214, middle 160 675 to 160 461, bounds 0 0 320 214",
    "after the session": "",
}


@tier("mac")
def check_what_the_guest_hears_of_the_keyboard() -> None:
    """The keyboard's notifications reach the guest's observers alone, on the guest's own screen.

    UIKit gives the keyboard's frame on the display, which the guest's screen is fitted
    into: an app that lifted its field by the height it read lifted it too far. And one
    linked before iOS 8 was told the frame on an upright screen whichever way it was up,
    which its view carried over with -convertRect:fromView:. The two parts are run whole
    with Foundation's centres and a window that is a plain view; the shapes in landscape
    are an iPhone 5's (Devprobe's fw_keyboard_says and fw_keyboard_on_its_side).
    """
    print("\nwhat the guest hears of the keyboard")
    session = read_source("core/include/ios32/objc_bridge/identity_session.h")
    header = (ROOT / "core/include/ios32/objc_bridge.h").read_text()
    upright = (ROOT / "core/src/bridge/objc_bridge/left_upright.mm").read_text()
    places = (ROOT / "core/src/bridge/objc_bridge/window_places.mm").read_text()
    program = (_KEYBOARD_NOTES_DRIVER
               .replace("@@PLACES@@", places[places.index("static NSString* const kIos32GuestTurn"):])
               .replace("@@STRUCT@@", _part(header, "struct UprightPlace {", "\n};\n") + "\n};\n")
               .replace("@@TURNS@@", _part(upright, "UprightPlace placeInTheUprightWindow(") + "\n}\n")
               .replace("@@MEMBERS@@", _part(session, "    void* keyboard_centre_ = nullptr;",
                                             "    bool become_active_owed_"))
               .replace("@@FRAMES@@", (ROOT / "core/src/bridge/objc_bridge/keyboard_frames.mm").read_text())
               .replace("@@NOTES@@", (ROOT / "core/src/bridge/objc_bridge/keyboard_notes.mm").read_text()
                        .replace("#if TARGET_OS_IPHONE", "#if 1")))
    error, answers = _catalyst_run(program, "keyboard_notes")
    said = dict(answers)
    check("the two parts build and run", error, "")
    if error:
        return
    for name, want in _KEYBOARD_NOTES_ANSWERS.items():
        check(name, said.get(name), want)
    check("nothing else was asked", sorted(set(said) - set(_KEYBOARD_NOTES_ANSWERS)), [])
    send = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    arm = _part(send, "    // An observer of the keyboard's, which is with a centre of its own;", "\n    }\n")
    check("msgSend sends an observer to that centre, which its record is then of, and takes one off both",
          _in_order_text(arm, "if (void* centre = keyboardCentreFor((void*)receiver, sel_name, storage)) {",
                         "receiver = (id)centre;", "storage[0] = reinterpret_cast<uint64_t>(centre);",
                         "HostCall outside(*this);",
                         "leaveTheKeyboardsCentreToo((void*)receiver, sel_name, storage);")
          and send.index(arm) < send.index("noteRegistration(receiver, sel_name, storage);"), True)
    asks = read_source("core/src/bridge/objc_bridge/msgsend_body_6.mm")
    arm = _part(asks, "    // The keyboard's frame, carried by a view of the guest's from the window",
                "    // And a GL view the renderer gave")
    check("...and has the frame's words changed for the callee, or answers it",
          _in_order_text(arm, "carryTheKeyboardsFrame((void*)receiver, sel_name, (void*)by, rect);",
                         "if (carried == 1) {", "cpu.r[3] = words[0];",
                         "memory_.writeBytes(cpu.sp(), words + 1, 12);", "carried == 2",
                         "memory_.writeBytes(cpu.r[0], rect, sizeof rect);"), True)
    bind = read_source("core/src/bridge/objc_bridge/bind_classes.mm")
    check("it listens from the start of a session", "    observeAppLifecycle();\n    hearTheKeyboard();\n" in bind, True)
    down = read_source("core/src/bridge/objc_bridge/class_lookup_appearance_shutdown.mm")
    check("...and its centre goes at the end, after what is in it has been taken off",
          _in_order_text(down, "for (const Registration& r : registered) endRegistration(r, true);",
                         "lifecycle_observers_.clear();",
                         "[(NSNotificationCenter*)std::exchange(keyboard_centre_, nullptr) release];"), True)
    doc = read_source("docs/debugging.md")
    check("the switch is written down", "- `IOS32_KEYBOARD_NOTES=0`" in doc, True)


_KEYBOARD_WINDOW_DRIVER = r"""// Written by tests/checks/objc_standins.py,
// check_the_keyboard_comes_up_in_any_window: the hook of call_guest.mm on UIResponder, with
// windows that are plain views and a -becomeFirstResponder that says what it is told to.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <algorithm>
#include <cstdio>
#include <vector>
static NSMutableArray* g_made;
@interface PlainWindow : UIView
@property(nonatomic, getter=isKeyWindow) BOOL keyWindow;
@property(nonatomic, copy) NSString* called;
@end
@implementation PlainWindow
- (void)makeKeyWindow { [g_made addObject:_called]; }
@end
@interface PlainField : UIView
@property(nonatomic, assign) PlainWindow* in;
@end
@implementation PlainField
- (PlainWindow*)window { return _in; }
@end
#define UIWindow PlainWindow
#define window in
struct ObjCBridge {
    std::vector<void*> windows;
    const std::vector<void*>& guestWindows() const { return windows; }
};
static ObjCBridge* g_bridge = nullptr;
#define UIView PlainField
@@HOOK@@
#undef UIView
static BOOL g_takes = YES;
static BOOL takes(id, SEL) { return g_takes; }
int main() {
    @autoreleasepool {
        g_made = [NSMutableArray new];
        SEL const becomes = @selector(becomeFirstResponder);
        class_replaceMethod([UIResponder class], becomes, (IMP)takes, "c@:");
        // UIKit's views have a method of their own that asks for this one.
        class_replaceMethod([UIView class], becomes, (IMP)takes, "c@:");
        installTheKeyboardInAnyWindow();
        IMP const hook = class_getMethodImplementation([UIResponder class], becomes);
        const auto made = [](NSString* called) {
            PlainWindow* const w = [PlainWindow new];
            w.called = called;
            return w;
        };
        PlainWindow *const key = made(@"key"), *const small = made(@"small"), *const hosts = made(@"the host's");
        key.keyWindow = YES;
        ObjCBridge bridge;
        bridge.windows = {(void*)key, (void*)small};
        const auto asked = [&](const char* what, UIResponder* one) {
            const BOOL took = ((BOOL (*)(id, SEL))hook)(one, becomes);
            printf("%s: %s, %s\n", what, took ? "took it" : "did not", g_made.count ? [[g_made componentsJoinedByString:@" "] UTF8String] : "none");
            [g_made removeAllObjects];
        };
        PlainField* const field = [PlainField new];
        field.in = small;
        asked("before a session", field);
        g_bridge = &bridge;
        asked("in a small window", field);
        g_takes = NO;
        asked("refused", field);
        g_takes = YES;
        small.hidden = YES;
        asked("in a hidden one", field);
        small.hidden = NO;
        field.in = key;
        asked("in the key one", field);
        field.in = hosts;
        asked("in one of the host's", field);
        field.in = nil;
        asked("in none", field);
        asked("no view", [[UIResponder new] autorelease]);
    }
    return 0;
}
"""


@tier("mac")
def check_the_keyboard_comes_up_in_any_window() -> None:
    """A field takes the keyboard in any window of the guest's that is shown, the key one or not.

    UIKit of today brings it up for the key window alone. An app of the era that asked
    for a name in a small window of its own only showed that window. Devprobe's
    fw_keyboard_window has an iPhone 5's answer: the keyboard comes, and the window
    that was the key one still is.
    """
    print("\nthe keyboard comes up in any window")
    call = read_source("core/src/bridge/objc_bridge/call_guest.mm")
    hook = "".join(_part(call, head) + "\n}\n" for head in (
        "static IMP uikitsOwn(Class cls, SEL sel) {", "static void putInPlace(Class cls, SEL sel, IMP now) {",
        "static UIWindow* windowThatWantsTheKeyboard(", "static void installTheKeyboardInAnyWindow() {"))
    error, answers = _catalyst_run(_KEYBOARD_WINDOW_DRIVER.replace("@@HOOK@@", hook), "keyboard_window")
    check("the hook builds and runs", error, "")
    if error:
        return
    check("a window of the guest's is made the key one where the keyboard would not come up", dict(answers), {
        "before a session": "took it, none", "in a small window": "took it, small", "refused": "did not, none",
        "in a hidden one": "took it, none", "in the key one": "took it, none",
        "in one of the host's": "took it, none", "in none": "took it, none", "no view": "took it, none"})
    check("the hook is put in with the era's others", _in_order_text(
        _part(call, "static void installEraUIKitDefaults(void) {"), "if (!eraUIKitWanted()) return;",
        "installTheKeyboardInAnyWindow();"), True)

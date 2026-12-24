"""The add-on for a jailbroken device (tweak/): what of it can be held to
something on a Mac.

What it does in Apple's programs only a device shows. Here are the parts that
are not that: the change to the App Store's script, and to what a purchase came
back with, and the page in the Settings app, whose words, keys and values have
to be the launcher's.
"""

from __future__ import annotations

import json
import plistlib
import re
import struct
import subprocess
import tempfile
import zlib
from pathlib import Path

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402

_STORE_DRIVER = r"""// Written by tests/checks/addon.py: a store's script, of its shape and none of
// its text, run as it is and as StoreScript has it.
#import "script.h"
#import <JavaScriptCore/JavaScriptCore.h>

@interface JSContext (NotPublished)
- (JSValue*)evaluateJSScript:(id)script;
@end

int main(int argc, char** argv) {
    @autoreleasepool {
        NSString* script = @"const A=\"is32bitOnly\",B='requires32bit',C=\"requiredCapabilities\";\n"
                            "const has=(app,name)=>app.ios[name]===true;\n"
                            "const listed=app=>!(has(app,A)||has(app,B));\n"
                            "const needs=app=>app.ios[C];\n";
        NSString* asks = @"JSON.stringify([{ios:{is32bitOnly:true}},{ios:{requires32bit:true}},"
                          "{ios:{is32bitOnly:false,requiredCapabilities:'armv7'}}]"
                          ".map(app=>[listed(app),needs(app)||'']))";
        NSString* ours = StoreScript(script);
        for (NSString* one in @[ script, ours ?: @"" ]) {
            JSContext* context = [JSContext new];
            [context evaluateScript:one];
            printf("%s\n", [context evaluateScript:asks].toString.UTF8String);
        }
        printf("changed again %d, another script changed %d\n", StoreScript(ours) != nil,
               StoreScript(@"const is32bitOnly=1;") != nil);
        // As the app has it: a file, and a script object made of it.
        JSContext* context = [JSContext new];
        NSURL* url = [NSURL URLWithString:@"https://store.invalid/app.js"];
        NSURL* file = [NSURL fileURLWithPath:[@(argv[1]) stringByAppendingPathComponent:@"app.js"]];
        [script writeToURL:file atomically:YES encoding:NSASCIIStringEncoding error:nil];
        id object = StoreScriptOfFile(0, file, url, context.virtualMachine);
        [context performSelector:@selector(evaluateJSScript:) withObject:object];
        printf("%s\n", [context evaluateScript:asks].toString.UTF8String);
        [ours writeToURL:file atomically:YES encoding:NSASCIIStringEncoding error:nil];
        printf("another file %d\n", StoreScriptOfFile(0, file, url, context.virtualMachine) != nil);
    }
}
"""


@tier("mac")
def check_the_stores_script_leaves_no_32_bit_app_out() -> None:
    """The store's script hides an app that its servers call is32bitOnly or
    requires32bit, and disables its button. Changed, it never finds either; what
    else it asks of an app it asks as before, and any other script is not
    touched."""
    print("\nthe store's script leaves no 32-bit app out")
    out = ROOT / "build/tmp/store_script_check"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.mm").write_text(_STORE_DRIVER)
    r = subprocess.run(["xcrun", "clang", "-fobjc-arc", "-I", str(ROOT / "tweak/store"), "-x", "objective-c",
                        str(out / "main.mm"), str(ROOT / "tweak/store/script.m"), "-framework", "Foundation",
                        "-framework", "JavaScriptCore", "-o", str(out / "check")],
                       capture_output=True, text=True, timeout=300)
    check("the driver builds", (r.returncode, r.stderr), (0, ""))
    ran = subprocess.run([str(out / "check"), str(out)], capture_output=True, text=True, timeout=60)
    check("as it is, and as it is changed", ran.stdout.splitlines(),
          ['[[false,""],[false,""],[true,"armv7"]]', '[[true,""],[true,""],[true,"armv7"]]',
           "changed again 0, another script changed 0", '[[true,""],[true,""],[true,"armv7"]]', "another file 0"])
    front = (ROOT / "tweak/PurpleAddonStoreFront.x").read_text()
    check("the app has two ways to a script, as text and from a file, and it is changed on both",
          ("%hookf(JSValueRef, JSEvaluateScript," in front, front.count("StoreScript("),
           "memoryMappedFromASCIIFile:(NSURL *)file" in front, front.count("StoreScriptOfFile(")), (True, 1, True, 1))


def _strings(path: str) -> dict[str, str]:
    """An old-style .strings file, as the page's are written."""
    pairs = re.findall(r'^"((?:[^"\\]|\\.)*)" = "((?:[^"\\]|\\.)*)";$', (ROOT / path).read_text(), re.M)
    return {k.replace('\\"', '"'): v.replace('\\"', '"') for k, v in pairs}


_PURCHASE_DRIVER = r"""// Written by tests/checks/addon.py: appstored's classes, by the names of theirs
// that are asked for.
#import "tweak/store/purchase.h"

@interface StoreItem : NSObject { @public BOOL _first; BOOL _supports32BitOnly; NSNumber* _itemID; }
@end
@implementation StoreItem
@end
@interface OtherItem : NSObject { @public long _supports32BitOnly; }
@end
@implementation OtherItem
@end
@interface PurchaseImportTask : NSObject { @public NSArray* _storeItems; }
@end
@implementation PurchaseImportTask
@end
@interface OtherTask : NSObject { @public long _storeItems; }
@end
@implementation OtherTask
@end

static StoreItem* item(BOOL only) {
    StoreItem* made = [StoreItem new];
    made->_first = YES;
    made->_supports32BitOnly = only;
    made->_itemID = @7;
    return made;
}

int main() {
    @autoreleasepool {
        StoreItem *old = item(YES), *modern = item(NO);
        OtherItem* other = [OtherItem new];
        other->_supports32BitOnly = 0x101;
        PurchaseImportTask* task = [PurchaseImportTask new];
        printf("%lu\n", (unsigned long)StoreTakeEveryItem(task));
        task->_storeItems = @[ modern, old, other, @"no item" ];
        printf("%lu\n", (unsigned long)StoreTakeEveryItem(task));
        printf("%d %d %d %d %lx\n", old->_supports32BitOnly, modern->_supports32BitOnly, old->_first,
               old->_itemID.intValue, other->_supports32BitOnly);
        OtherTask* another = [OtherTask new];
        another->_storeItems = 5;
        printf("%lu %lu\n", (unsigned long)StoreTakeEveryItem(another), (unsigned long)StoreTakeEveryItem([NSObject new]));
    }
}
"""


@tier("mac")
def check_a_32_bit_app_that_was_bought_is_downloaded() -> None:
    """The servers answered a purchase of one, and appstored dropped it from
    the answer: the person was told the developer has to update it."""
    print("\na 32-bit app that was bought is downloaded")
    with tempfile.TemporaryDirectory() as t:
        (Path(t) / "check.m").write_text(_PURCHASE_DRIVER)
        r = subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wall", "-Werror", "-I", str(ROOT), "-framework",
                            "Foundation", "-o", f"{t}/check", f"{t}/check.m", str(ROOT / "tweak/store/purchase.m")],
                           capture_output=True, text=True, timeout=120)
        check("the driver builds", (r.returncode, r.stderr), (0, ""))
        said = subprocess.run([f"{t}/check"], capture_output=True, text=True, timeout=60).stdout.splitlines()
    check("the one that says it has no 64-bit code no longer does, and nothing else is touched",
          said, ["0", "1", "0 0 1 7 101", "0 0"])
    hook = (ROOT / "tweak/PurpleAddonStore.x").read_text()
    task = hook[hook.index("%hook PurchaseImportTask"):]
    task = task[:task.index("%end")]
    check("and that is before the answer is taken in",
          0 < task.index("StoreTakeEveryItem(self)") < task.index("%orig"), True)
    built = (ROOT / "tweak/Makefile").read_text()
    check("...in appstored", "PurpleAddonStore_FILES = PurpleAddonStore.x store/purchase.m\n" in built, True)


@tier("anywhere")
def check_the_add_ons_page_is_the_launchers_settings() -> None:
    """A standalone app has no launcher to be set in, so the Settings app has
    the launcher's settings, and the host reads what is written there by the
    launcher's keys (ios32/LauncherModel.swift). The words are the launcher's
    too, in both languages: they were chosen once."""
    print("\nthe add-on's page is the launcher's settings")
    page = plistlib.loads((ROOT / "tweak/settings/Resources/Root.plist").read_bytes())["items"]
    model = read_source("ios32/LauncherModel.swift")
    # The add-on's own, and what is said of it: a launcher has no jailbreak's tweaks.
    at = [i.get("key") for i in page].index("addon.withoutTweaks")
    own_words = {w for i in page[at - 1:at + 1] for w in (i.get("label"), i.get("footerText")) if w}
    settings = {i["key"]: i for i in page if "key" in i and i is not page[at]}
    known = dict(re.findall(r'private static let (\w+)Key = "(setting\.\w+)"', model))
    check("it has every setting the launcher keeps but how its list of apps is drawn, and no other",
          (set(known.values()) - set(settings), set(settings) - set(known.values())), ({"setting.homeStyle"}, set()))
    # What each stored number is called, by the enum the launcher reads it as.
    enums = {"setting.engine": "Engine", "setting.renderer": "Renderer", "setting.audioBackend": "AudioBackend",
             "setting.haptics": "Haptics", "setting.libxml2": "Libxml2Choice", "setting.screen": "ScreenFit"}
    said = {}
    for key, name in enums.items():
        body = model[model.index(f"enum {name}: Int, CaseIterable"):]
        body = body[:body.index("\n}\n")]
        cases, next_value = {}, 0
        for case, value in re.findall(r"^    case (\w+)(?: = (\d+))?$", body, re.M):
            next_value = int(value) if value else next_value
            cases[case] = next_value
            next_value += 1
        said[key] = {cases[c]: w for c, w in re.findall(r'case \.(\w+): return "([^"]+)"', body)}
    said["setting.quarantine"] = {value: f"{size} MB" for value, size in zip(
        [int(v) for v in re.findall(r"^    case \w+ = (\d+)$", model[model.index("enum Quarantine: Int"):][:200], re.M)],
        re.findall(r"case \.\w+: return (\d+)\n", model[model.index("enum Quarantine: Int"):][:500]))}
    enums["setting.quarantine"] = "Quarantine"
    check("each choice stores the number the launcher reads as what it is called",
          {k: dict(zip(settings[k]["validValues"], settings[k]["validTitles"])) for k in enums}, said)
    first = {key: re.search(rf"= Self\.saved\(Self\.{re.escape(name)}Key, or: \.(\w+)\)", model)
             for name, key in known.items() if key in enums}
    check("...and stands, untouched, on the one the launcher begins with",
          {k: settings[k]["validTitles"][settings[k]["validValues"].index(settings[k]["default"])] for k in enums},
          {k: said[k][_value(model, enums[k], m.group(1))] if m else None for k, m in first.items()})
    depth = {n: int(v) for n, v in re.findall(r"static let (standard|minimum|maximum|step) = (\d+)", model)}
    audio = settings["setting.audio"]
    check("the buffer goes as far as the launcher's slider, by its steps",
          (audio["min"], audio["max"], audio["default"], (audio["max"] - audio["min"]) // audio["segmentCount"]),
          (depth["minimum"], depth["maximum"], depth["standard"], depth["step"]))
    check("a switch is off until it is turned on, as the launcher's are",
          {i["key"] for i in page if i["cell"] == "PSSwitchCell" and i["default"] is not False}, set())
    host = (ROOT / "core/include/ios32/host_defaults.h").read_text()
    domain = re.search(r'kAddonDomain = "([^"]+)"', host).group(1)
    check("all of it is written where the host reads it, and an app is let read there",
          ({i["defaults"] for i in page if "key" in i},
           f'kDomain = @"{domain}"' in (ROOT / "tweak/settings/PurpleAddonSettingsController.m").read_text(),
           f'shared-preference.read-only" : @[ @"{domain}" ]' in (ROOT / "tweak/standalone/sign.m").read_text()),
          ({domain}, True, True))

    catalog = json.loads((ROOT / "ios32/Localizable.xcstrings").read_text())["strings"]
    words = {w for i in page for w in [i.get("label"), i.get("footerText"), *i.get("validTitles", [])] if w}
    japanese = {w for w in words - own_words if re.search(r"[\u3040-\u30ff\u4e00-\u9fff]", w)}
    english, own = (_strings(f"tweak/settings/Resources/{n}.lproj/Root.strings") for n in ("en", "ja"))
    check("every word of it has both languages", (words - set(english), words - set(own)), (set(), set()))
    check("...and what is Japanese is a line of the launcher's, with the launcher's English",
          {w: english[w] for w in japanese},
          {w: catalog[w]["localizations"]["en"]["stringUnit"]["value"].rstrip() if w in catalog else None
           for w in japanese})


_TWEAKS_DRIVER = r"""// Written by tests/checks/addon.py: the tweaks of a directory that are for one app.
#import "tweak/standalone/tweaks.h"
int main(int argc, char** argv) {
    @autoreleasepool {
        for (NSString* one in StandaloneTweaks(@(argv[argc - 1]), @"com.example.oldgame", @"Old Game",
                                               ^(NSString* words) { printf("(%s)\n", words.UTF8String); }))
            printf("%s\n", one.UTF8String);
    }
}
"""


@tier("mac")
def check_a_tweak_is_loaded_into_the_32_bit_app_it_is_for() -> None:
    """The jailbreak's loader cannot load a tweak of the app's 32 bits into the
    host's process, and one of 64 bits is nothing to the app. The host reads
    the same filters, by Substrate's rules, and takes the first kind. One for
    every app that has both is in the host already, and in the guest too it
    hooked UIKit a second time."""
    print("\na tweak is loaded into the 32-bit app it is for")
    from tests.checks.standalone import _ARM, _ARM64, _fat, _thin
    arm = _thin(_ARM)
    mine = '{ Filter = { Bundles = ( "com.example.other", "com.example.oldgame" ); }; }'
    tweaks = {
        "Mine": (arm, mine), "Fat": (_fat(_ARM, _ARM64), mine), "Alone": (arm, mine.replace("( ", "").replace(" )", "")
                                                                         .replace('"com.example.other", ', "")),
        "Modern": (_thin(_ARM64), mine), "Text": (b"no library at all" * 40, mine),
        "Other": (arm, '{ Filter = { Bundles = ( "com.example.other" ); }; }'),
        "NoFilter": (arm, "{ Name = NoFilter; }"), "Empty": (arm, "{ Filter = { }; }"), "Bare": (arm, None),
        "Program": (arm, '{ Filter = { Executables = ( "Old Game" ); }; }'),
        "Framework": (arm, '{ Filter = { Bundles = ( "com.apple.Foundation" ); }; }'),
        "Everywhere": (_fat(_ARM, _ARM64), '{ Filter = { Bundles = ( "com.apple.Foundation" ); }; }'),
        "EverywhereAndMine": (_fat(_ARM, _ARM64),
                              '{ Filter = { Bundles = ( "com.apple.Foundation", "com.example.oldgame" ); }; }'),
        "ProgramFat": (_fat(_ARM, _ARM64), '{ Filter = { Executables = ( "Old Game" ); }; }'),
        "HomeScreen": (arm, '{ Filter = { Bundles = ( "com.apple.springboard" ); }; }'),
        "Class": (arm, '{ Filter = { Classes = ( "NoSuchClass", "NSString" ); }; }'),
        "NoClass": (arm, '{ Filter = { Classes = ( "NoSuchClass" ); }; }'),
        "Both": (arm, '{ Filter = { Bundles = ( "com.example.oldgame" ); Executables = ( "Old Game" ); }; }'),
        "OneOfTwo": (arm, '{ Filter = { Bundles = ( "com.example.oldgame" ); Executables = ( backboardd ); }; }'),
        "Either": (arm, '{ Filter = { Bundles = ( "com.example.oldgame" ); Executables = ( backboardd ); '
                        'Mode = "Any"; }; }'),
        "Since": (arm, mine.replace("{ Bundles", '{ CoreFoundationVersion = ( "550.32" ); Bundles')),
        "Until": (arm, mine.replace("{ Bundles", '{ CoreFoundationVersion = ( "478.23", "550.32" ); Bundles')),
        "Later": (arm, mine.replace("{ Bundles", '{ CoreFoundationVersion = ( "99999" ); Bundles')),
    }
    with tempfile.TemporaryDirectory() as t:
        (Path(t) / "check.m").write_text(_TWEAKS_DRIVER)
        for arc in ("-fobjc-arc", "-fno-objc-arc"):
            r = subprocess.run(["xcrun", "clang", arc, "-Wall", "-Wextra", "-Werror", "-I", str(ROOT), "-framework",
                                "Foundation", "-o", f"{t}/check", f"{t}/check.m",
                                str(ROOT / "tweak/standalone/tweaks.m")], capture_output=True, text=True, timeout=120)
            check(f"the driver builds, {arc}", (r.returncode, r.stderr), (0, ""))
        at = Path(t) / "DynamicLibraries"
        at.mkdir()
        for name, (code, about) in tweaks.items():
            (at / f"{name}.dylib").write_bytes(code)
            if about is not None:
                (at / f"{name}.plist").write_text(about)
        (at / "Mine.txt").write_bytes(arm)
        said = subprocess.run([f"{t}/check", str(at)], capture_output=True, text=True, timeout=60).stdout.splitlines()
        none = subprocess.run([f"{t}/check", f"{t}/nowhere"], capture_output=True, text=True, timeout=60).stdout
    check("those whose filter fits the app and that have 32-bit code, by their names",
          [Path(p).stem for p in said if p.startswith("/")],
          ["Alone", "Both", "Class", "Either", "EverywhereAndMine", "Fat", "Framework", "Mine", "Program",
           "ProgramFat", "Since"])
    check("the log says which were for it and could not be, and how many there are",
          [w for w in said if not w.startswith("/")],
          ["(Everywhere.dylib is for every app, and is in the host already)",
           "(Modern.dylib is for this app and has no 32-bit code)", "(Text.dylib is for this app and has no 32-bit code)",
           f"({len(tweaks)} installed, 11 for this app)"])
    check("with no jailbreak there are none, and the log says why", none.startswith("(none can be read: "), True)

    host = read_source("core/host/guest_runtime.mm")
    launch = host[host.index("+ (BOOL)launch:(Ios32AppEntry*)app"):]
    first = launch.index("inject(jailbreakTweaks(app.directory, app.identifier), tweakLibraryDirectory());")
    check("a standalone app has them ahead of what was put in by hand, and one that is both once",
          ("    if (standaloneAppsRoot())\n        inject(jailbreakTweaks(" in launch,
           first < launch.index("inject(dylibsIn(directory), modLibraryDirectory(app.identifier));"),
           launch.index("if ([injected containsObject:same]) {") < launch.index("Image* lib = openStoredLibrary(store,")),
          (True, True, True))
    asks = host[host.index("static NSArray<NSString*>* jailbreakTweaks("):]
    asks = asks[:asks.index("\n}\n")]
    check("the page's switch leaves them out",
          (0 < asks.find('boolForKey:@"addon.withoutTweaks"]') < asks.find("return @[];") < asks.find("StandaloneTweaks("),
           "addon.withoutTweaks" in (ROOT / "tweak/settings/Resources/Root.plist").read_text()), (True, True))


def _value(model: str, enum: str, case: str) -> int:
    """The number an enum of the launcher's stores for a case."""
    body = model[model.index(f"enum {enum}: Int, CaseIterable"):]
    value = 0
    for name, given in re.findall(r"^    case (\w+)(?: = (\d+))?$", body[:body.index("\n}\n")], re.M):
        value = int(given) if given else value
        if name == case:
            return value
        value += 1
    raise KeyError(case)


def _pixels(png: bytes) -> tuple[int, int, list[tuple[int, ...]]]:
    """The size and the pixels of a PNG of 8-bit RGBA, not interlaced."""
    at, body, head = 8, b"", b""
    while at < len(png):
        size, kind = struct.unpack(">I4s", png[at:at + 8])
        part = png[at + 8:at + 8 + size]
        head, body = part if kind == b"IHDR" else head, body + part if kind == b"IDAT" else body
        at += size + 12
    width, height, *shape = struct.unpack(">IIBBBBB", head)
    if shape != [8, 6, 0, 0, 0]:
        raise SystemExit(f"not a PNG of 8-bit RGBA: {shape}")
    rows, stride, lines = zlib.decompress(body), width * 4, [bytes(width * 4)]
    for y in range(height):
        kind, line = rows[y * (stride + 1)], bytearray(rows[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for x in range(stride):
            left, up = line[x - 4] if x > 3 else 0, lines[-1][x]
            corner = lines[-1][x - 4] if x > 3 else 0
            near = min((left, up, corner), key=lambda v: abs(left + up - corner - v))
            line[x] = (line[x] + (0, left, up, (left + up) // 2, near)[kind]) & 255
        lines.append(bytes(line))
    return width, height, [tuple(row[x:x + 4]) for row in lines[1:] for x in range(0, stride, 4)]


@tier("mac")
def check_the_add_ons_page_has_the_launchers_icon() -> None:
    """PreferenceLoader has a page's icon from the page's bundle, by the name
    its entry gives, and the Settings app draws it as it is: an icon with its
    corners on stands out square among the others."""
    print("\nthe add-on's page has the launcher's icon")
    entry = plistlib.loads(subprocess.run(
        ["plutil", "-convert", "xml1", "-o", "-",
         str(ROOT / "tweak/layout/Library/PreferenceLoader/Preferences/PurpleAddon.plist")],
        capture_output=True, timeout=60).stdout)["entry"]
    built = (ROOT / "tweak/Makefile").read_text()
    drawn = json.loads((ROOT / "ios32/Assets.xcassets/AppIcon.appiconset/Contents.json").read_text())["images"]
    icon = ROOT / "tweak" / re.search(r"^ICON := (.+)$", built, re.M).group(1)
    check("it is made of the icon the launcher has on the home screen, into the page's bundle",
          (icon.resolve(), "swift settings/icon.swift $(ICON) $(SETTINGS_BUNDLE)" in built,
           f"/{entry['bundle']}.bundle\n" in built),
          ((ROOT / "ios32/Assets.xcassets/AppIcon.appiconset" / drawn[0]["filename"]).resolve(), True, True))
    with tempfile.TemporaryDirectory() as t:
        r = subprocess.run(["xcrun", "--sdk", "macosx", "swift", str(ROOT / "tweak/settings/icon.swift"),
                            str(icon), t], capture_output=True, text=True, timeout=120)
        stem = entry["icon"].removesuffix(".png")
        check("the three sizes are made, by the name the entry gives",
              (r.returncode, r.stderr, sorted(p.name for p in Path(t).iterdir())),
              (0, "", sorted(f"{stem}{suffix}.png" for suffix in ("", "@2x", "@3x"))))
        made = {scale: _pixels((Path(t) / f"{stem}{suffix}.png").read_bytes())
                for scale, suffix in ((1, ""), (2, "@2x"), (3, "@3x"))}
        # The icon itself, as small as the largest: every pixel of it is opaque.
        whole = subprocess.run(["sips", "-z", "87", "87", "-s", "format", "bmp", str(icon), "--out", f"{t}/w.bmp"],
                               capture_output=True, timeout=60)
        bmp = (Path(t) / "w.bmp").read_bytes() if whole.returncode == 0 else b""
    check("...of 29 points a side", {s: m[:2] for s, m in made.items()}, {s: (29 * s, 29 * s) for s in (1, 2, 3)})
    check("its corners are cut, and its middle and its edges are not",
          {s: ({p[i][3] for i in (0, w - 1, w * (w - 1), w * w - 1)},
               {p[i][3] for i in (w // 2, w * (w // 2), w * (w // 2) + w // 2, w * (w - 1) + w // 2)})
           for s, (w, _, p) in made.items()}, {s: ({0}, {255}) for s in (1, 2, 3)})
    start, bits = struct.unpack_from("<I", bmp, 10)[0], struct.unpack_from("<H", bmp, 28)[0]
    tall, step = struct.unpack_from("<i", bmp, 22)[0], bits // 8
    row = (87 * step + 3) // 4 * 4
    apart = 0
    for y in range(20, 67, 3):
        for x in range(20, 67, 3):
            at = start + (y if tall < 0 else 86 - y) * row + x * step
            blue, green, red = bmp[at:at + 3]
            got = made[3][2][y * 87 + x]
            apart = max(apart, abs(got[0] - red), abs(got[1] - green), abs(got[2] - blue))
    check("...and it is that icon, the right way up", apart < 24, True)

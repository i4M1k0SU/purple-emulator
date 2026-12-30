"""The add-on for a jailbroken device (tweak/): what of it can be held to
something on a Mac.

What it does in Apple's programs only a device shows. Here are the parts that
are not that: the change to the App Store's script, and to what a purchase came
back with, and the page in the Settings app, whose words, keys and values have
to be the launcher's.
"""

from __future__ import annotations

import atexit
import functools
import json
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import zlib
from collections.abc import Sequence
from pathlib import Path

from tests.harness import ROOT, check, read_source
from tests.harness import tier  # noqa: E402
from tests.checks.launcher import catalog_words


@functools.cache
def _architectures() -> tuple[str, ...]:
    """What the parts loaded into Apple's programs are run as: arm64, as those
    are before the A12, and arm64e, as they are from it on, where a pointer to
    a function is signed and one made by hand ends the process. Not every Mac
    runs an arm64e program that is not Apple's."""
    with tempfile.TemporaryDirectory() as t:
        (Path(t) / "one.c").write_text("static int one(void) { return 7; }\n"
                                       "int main(void) { int (*volatile f)(void) = one; return f(); }\n")
        r = subprocess.run(["xcrun", "clang", "-arch", "arm64e", f"{t}/one.c", "-o", f"{t}/one"], capture_output=True,
                           text=True, timeout=120)
        check("an arm64e program builds", (r.returncode, r.stderr), (0, ""))
        if r.returncode == 0 and subprocess.run([f"{t}/one"], capture_output=True, timeout=60).returncode == 7:
            return "arm64", "arm64e"
    print("  \033[33mskip\033[0m this Mac runs no arm64e program of ours: arm64 alone")
    return ("arm64",)


_STORE_DRIVER = r"""
// What follows was written by tests/checks/addon.py: a store's script, of its shape
// and none of its text, run as it is and as the app then has it, which asks for it
// by the names above.
@interface ASDPurchaseHistoryApp () { @public BOOL _only; int64_t _number; }
@end
@implementation ASDPurchaseHistoryApp
- (BOOL)is32BitOnly { return _only; }
- (int64_t)storeItemID { return _number; }
- (NSString *)title { return @"Old"; }
- (NSString *)longTitle { return @"Old Game"; }
@end
static ASDPurchaseHistoryApp* bought(BOOL only, int64_t number) {
    ASDPurchaseHistoryApp* made = [ASDPurchaseHistoryApp new];
    made->_only = only;
    made->_number = number;
    return made;
}

@interface ASDPurchase : NSObject
@property (copy) NSString* itemName;
@end
@implementation ASDPurchase
@end

@interface JSScript : NSObject
+ (id)scriptOfType:(NSInteger)type
    memoryMappedFromASCIIFile:(NSURL *)file
                withSourceURL:(NSURL *)sourceURL
             andBytecodeCache:(NSURL *)cache
             inVirtualMachine:(JSVirtualMachine *)machine
                        error:(NSError **)error;
@end

// What the servers say of six apps, one inside another as a page has them. Read a
// second time as the script does, which hands a page what is left of an answer.
static void showNames(JSContext* context) {
    [context evaluateScript:@"var said = JSON.stringify({data: ["
        "{id: '1', attributes: {name: 'Both', is32bitOnly: false}},"
        "{id: '2', attributes: {name: 'Only', is32bitOnly: true},"
        " relationships: {apps: {data: [{id: '3', attributes: {name: 'Inside', requires32bit: true}}]}}},"
        "{id: '4', attributes: {name: 'By platform', platformAttributes: {ios: {requires32bit: true}}}},"
        "{id: '5', attributes: {name: 'On a Mac', platformAttributes: {osx: {requires32bit: true}}}},"
        "{id: '6', attributes: {is32bitOnly: true}}, null]});"
        "var names = text => { const all = []; JSON.parse(text, (key, value) => {"
        "  if (key === 'name') all.push(value); return value; }); return all; };"
        "var shown = JSON.stringify(JSON.parse(said)); var again = JSON.stringify(JSON.parse(shown));"];
    printf("%s\n", [context evaluateScript:@"names(shown).join(', ') + (again === shown ? ', and again' : '')"]
                       .toString.UTF8String);
}

static void evaluate(JSContext* context, NSString* script) {
    JSStringRef text = JSStringCreateWithCFString((__bridge CFStringRef)script);
    JSEvaluateScript(context.JSGlobalContextRef, text, NULL, NULL, 1, NULL);
    JSStringRelease(text);
}

int main(int argc, char** argv) {
    @autoreleasepool {
        NSString* script = @"const A=\"is32bitOnly\",B='requires32bit',C=\"requiredCapabilities\";\n"
                            "const has=(app,name)=>app.ios[name]===true;\n"
                            "const listed=app=>!(has(app,A)||has(app,B));\n"
                            "const needs=app=>app.ios[C];\n";
        NSString* asks = @"JSON.stringify([{ios:{is32bitOnly:true}},{ios:{requires32bit:true}},"
                          "{ios:{is32bitOnly:false,requiredCapabilities:'armv7'}}]"
                          ".map(app=>[listed(app),needs(app)||'']))";
        JSContext *asIs = [JSContext new], *hooked = [JSContext new], *ofFile = [JSContext new];
        [asIs evaluateScript:script];
        evaluate(hooked, script);
        for (JSContext* context in @[ asIs, hooked ])
            printf("%s\n", [context evaluateScript:asks].toString.UTF8String);
        NSString* ours = [PurpleStoreScript changed:script];
        printf("changed again %d, another script changed %d\n", [PurpleStoreScript changed:ours] != nil,
               [PurpleStoreScript changed:@"const is32bitOnly=1;"] != nil);
        evaluate(ofFile, @"var another = 'evaluated as it is'");
        printf("%s\n", ofFile[@"another"].toString.UTF8String);
        // As the app has it: a file, and a script object made of it.
        NSURL* url = [NSURL URLWithString:@"https://store.invalid/app.js"];
        NSURL* file = [NSURL fileURLWithPath:[@(argv[1]) stringByAppendingPathComponent:@"app.js"]];
        [script writeToURL:file atomically:YES encoding:NSASCIIStringEncoding error:nil];
        id object = [NSClassFromString(@"JSScript") scriptOfType:0
                                       memoryMappedFromASCIIFile:file
                                                   withSourceURL:url
                                                andBytecodeCache:nil
                                                inVirtualMachine:ofFile.virtualMachine
                                                           error:nil];
        [ofFile performSelector:@selector(evaluateJSScript:) withObject:object];
        printf("%s\n", [ofFile evaluateScript:asks].toString.UTF8String);
        [ours writeToURL:file atomically:YES encoding:NSASCIIStringEncoding error:nil];
        printf("another file %d\n",
               [PurpleStoreScript scriptOfType:0 file:file sourceURL:url in:ofFile.virtualMachine] != nil);
        showNames(asIs);
        showNames(hooked);
        showNames(ofFile);
        ASDPurchaseHistoryApp *old = bought(YES, 7), *new = bought(NO, 8);
        printf("bought: %s, %s, 32-bit only %d; %s, %s, 32-bit only %d\n", old.title.UTF8String,
               old.longTitle.UTF8String, old.is32BitOnly, new.title.UTF8String, new.longTitle.UTF8String, new.is32BitOnly);
        ASDPurchase* purchase = [ASDPurchase new];
        purchase.itemName = old.longTitle;
        printf("got: %s\n", purchase.itemName.UTF8String);
        UIControl* button = [NSClassFromString(@"_TtC8AppStore11OfferButton") new];
        UIColor* own = button.tintColor;
        // As a row of a list goes from app to app, and the last has none.
        for (NSString* number in @[ @"1", @"2", @"4", @"5", @"7", @"8", @"3", @"" ]) {
            [button performSelector:@selector(give:) withObject:number];
            button.hidden = NO;
            [button layoutIfNeeded];
            CGFloat red = 0, green = 0, blue = 0;
            [button.tintColor getRed:&red green:&green blue:&blue alpha:NULL];
            printf("%s:%s ", number.UTF8String, [button.tintColor isEqual:own] ? "own"
                   : [NSString stringWithFormat:@"%02x%02x%02x", (int)(red * 255 + .5), (int)(green * 255 + .5),
                                                (int)(blue * 255 + .5)].UTF8String);
        }
        printf("\n");
    }
}
"""

# The button, which knows its app as the App Store app's does: Swift all the way down.
_STORE_BUTTON = """// Written by tests/checks/addon.py.
import UIKit

struct AdamId { let underlyingAdamID: String }
final class OfferDisplayProperties {
    let isFree = true, adamId: AdamId
    init(_ number: String) { adamId = AdamId(underlyingAdamID: number) }
}
final class AppOfferButtonPresenter {
    weak var view: UIView?
    let offerDisplayProperties: OfferDisplayProperties?
    init(_ number: String) { offerDisplayProperties = number.isEmpty ? nil : OfferDisplayProperties(number) }
}
@objc(_TtC8AppStore11OfferButton) final class OfferButton: UIControl {
    let label = UILabel()
    var presenter: Any?
    @objc(give:) func give(_ number: String) { presenter = AppOfferButtonPresenter(number) }
}
"""


@tier("mac")
def check_the_stores_script_leaves_no_32_bit_app_out() -> None:
    """The store's script hides an app that its servers call is32bitOnly or
    requires32bit, and disables its button. Changed, it never finds either; what
    else it asks of an app it asks as before, and any other script is not
    touched. The app has two ways to a script, as text and from a file, and it is
    changed on both: tweak/PurpleAddonStoreFront.x is what is run.

    A 32-bit app is told from the others: "[32-bit]" stands before its name, once
    however often the name is read, and the tint of its button is the icon's
    purple. The button is one a list uses again for one app after another."""
    print("\nthe store's script leaves no 32-bit app out")
    for arch in _architectures():
        with tempfile.TemporaryDirectory() as t:
            (Path(t) / "button.swift").write_text(_STORE_BUTTON)
            r, _ = _played(Path(t), "PurpleAddonStoreFront", _STORE_DRIVER, arch, "-framework", "JavaScriptCore",
                           "-framework", "UIKit", "-Wno-undeclared-selector", also=[Path(t) / "button.swift"],
                           catalyst=True)
            check(f"the driver builds, {arch}", (r.returncode, r.stderr), (0, ""))
            ran = subprocess.run([f"{t}/played", t], capture_output=True, text=True, timeout=60)
        check("as it is, and as it is changed", ran.stdout.splitlines(),
              ['[[false,""],[false,""],[true,"armv7"]]', '[[true,""],[true,""],[true,"armv7"]]',
               "changed again 0, another script changed 0", "evaluated as it is",
               '[[true,""],[true,""],[true,"armv7"]]', "another file 0",
               "Both, Only, Inside, By platform, On a Mac, and again",
               *["Both, [32-bit] Only, [32-bit] Inside, [32-bit] By platform, On a Mac, and again"] * 2,
               "bought: [32-bit] Old, [32-bit] Old Game, 32-bit only 0; Old, Old Game, 32-bit only 0", "got: Old Game",
               "1:own 2:6f58b7 4:6f58b7 5:own 7:6f58b7 8:own 3:6f58b7 :own "])
        check("and the log says so, once for each", ran.stderr.count("PurpleAddon: the store's script shows 32-bit apps"), 2)


_PURCHASE_DRIVER = r"""
// What follows was written by tests/checks/addon.py: appstored's classes, by the
// names of theirs that are asked for.
@interface StoreItem : NSObject { @public BOOL _first; BOOL _supports32BitOnly; NSNumber* _itemID; }
@end
@implementation StoreItem
@end
@interface OtherItem : NSObject { @public long _supports32BitOnly; }
@end
@implementation OtherItem
@end
@interface PurchaseImportTask : NSObject { @public NSArray* _storeItems; }
- (void)main;
@end
@implementation PurchaseImportTask
- (void)main {
    // The answer is taken in: one of these is dropped from it.
    int only = 0;
    for (id item in _storeItems)
        if ([item isKindOfClass:StoreItem.class]) only += ((StoreItem*)item)->_supports32BitOnly;
    printf("%d of the answer have no 64-bit code\n", only);
}
@end
@interface SQLiteMemoryEntity : NSObject
- (id)valueForProperty:(NSString*)property;
@end
@implementation SQLiteMemoryEntity
- (id)valueForProperty:(NSString*)property { return property; }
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
        printf("%ld\n", (long)[PurplePurchase takeEveryItemOf:task]);
        task->_storeItems = @[ modern, old, other, @"no item" ];
        [task main];
        printf("%d %d %d %d %lx\n", old->_supports32BitOnly, modern->_supports32BitOnly, old->_first,
               old->_itemID.intValue, other->_supports32BitOnly);
        OtherTask* another = [OtherTask new];
        another->_storeItems = 5;
        old->_supports32BitOnly = YES;
        printf("%ld %ld %ld %ld\n", (long)[PurplePurchase takeEveryItemOf:another],
               (long)[PurplePurchase takeEveryItemOf:[NSObject new]], (long)[PurplePurchase takeEveryItemOf:task],
               (long)[PurplePurchase takeEveryItemOf:task]);
        SQLiteMemoryEntity* download = [SQLiteMemoryEntity new];
        printf("%s %s\n", [[download valueForProperty:@"supports_32bit_only"] description].UTF8String,
               [[download valueForProperty:@"bundle_id"] description].UTF8String);
    }
}
"""


@tier("mac")
def check_a_32_bit_app_that_was_bought_is_downloaded() -> None:
    """The servers answered a purchase of one, and appstored dropped it from
    the answer: the person was told the developer has to update it. It asks again
    of the download, once it has one on record. tweak/PurpleAddonStore.x is what is run."""
    print("\na 32-bit app that was bought is downloaded")
    for arch in _architectures():
        with tempfile.TemporaryDirectory() as t:
            r, _ = _played(Path(t), "PurpleAddonStore", _PURCHASE_DRIVER, arch)
            check(f"the driver builds, {arch}", (r.returncode, r.stderr), (0, ""))
            ran = subprocess.run([f"{t}/played"], capture_output=True, text=True, timeout=60)
        check("before the answer is taken in, the one that says it has no 64-bit code no longer does, and nothing "
              "else is touched", ran.stdout.splitlines(),
              ["0", "0 of the answer have no 64-bit code", "0 0 1 7 101", "0 0 1 0", "0 bundle_id"])
        check("and the log says how many there were",
              re.findall(r"PurpleAddon: .*", ran.stderr), ["PurpleAddon: 1 32-bit apps of a purchase are to be downloaded"])


_HOME_DRIVER = r"""
// What follows was written by tests/checks/addon.py: how iOS 16's home screen has the
// four of an app's items that it shows, or another system's, which has it elsewhere.
@implementation SBSApplicationShortcutItem
@end
@interface SBHIconApplicationShortcutListComposer : NSObject
@end
@implementation SBHIconApplicationShortcutListComposer
#ifdef ANOTHER
#define filteredApplicationShortcutItemsWithStaticApplicationShortcutItems itemsOf
#endif
+ (NSArray *)filteredApplicationShortcutItemsWithStaticApplicationShortcutItems:(NSArray *)shipped
                                                dynamicApplicationShortcutItems:(NSArray *)set {
    NSArray *all = [shipped ?: @[] arrayByAddingObjectsFromArray:set ?: @[]];
    if (all.count > 4) all = [all subarrayWithRange:NSMakeRange(0, 4)];
    return all.count ? all : nil;
}
@end
static NSArray *items(NSString *types) {
    NSMutableArray *made = types ? [NSMutableArray array] : nil;
    for (NSString *type in [types componentsSeparatedByString:@" "]) {
        SBSApplicationShortcutItem *one = [SBSApplicationShortcutItem new];
        one.type = [type stringByReplacingOccurrencesOfString:@"+" withString:@"jp.i4m1k0su.purple-addon."];
        [made addObject:one];
    }
    return made;
}
static void shown(NSString *shipped, NSString *set) {
    NSArray *these = [SBHIconApplicationShortcutListComposer
        filteredApplicationShortcutItemsWithStaticApplicationShortcutItems:items(shipped)
                                           dynamicApplicationShortcutItems:items(set)];
    NSString *types = [[these valueForKey:@"type"] componentsJoinedByString:@" "] ?: @"nothing";
    puts([types stringByReplacingOccurrencesOfString:@"jp.i4m1k0su.purple-addon." withString:@"+"].UTF8String);
}
int main(void) {
    @autoreleasepool {
        shown(@"a b c d e +is +do", @"x y");
        shown(@"a +is +do", @"w x y z");
        shown(@"+is +do", @"x");
        shown(@"+is +do", nil);
        shown(@"a b c d e", @"x");
        shown(nil, @"x");
        shown(nil, nil);
    }
}
"""


@tier("mac")
def check_the_home_screen_has_all_of_an_apps_items() -> None:
    """The home screen shows four of an app's shortcut items, the add-on's two
    among them, which would leave an app that has more with two of its own.
    tweak/PurpleAddonHome.x is what is run."""
    print("\nthe home screen has all of an app's items")
    for arch in _architectures():
        with tempfile.TemporaryDirectory() as t:
            r, _ = _played(Path(t), "PurpleAddonHome", _HOME_DRIVER, arch)
            check(f"the driver builds, {arch}", (r.returncode, r.stderr), (0, ""))
            ran = subprocess.run([f"{t}/played"], capture_output=True, text=True, timeout=60)
        check("the add-on's come after the four, and an app without them is not touched", ran.stdout.splitlines(),
              ["a b c d +is +do", "a w x y +is +do", "x +is +do", "+is +do", "a b c d", "x", "nothing"])
        with tempfile.TemporaryDirectory() as t:
            r, _ = _played(Path(t), "PurpleAddonHome", _HOME_DRIVER, arch, "-DANOTHER")
            check(f"the driver builds for a system without the method, {arch}", (r.returncode, r.stderr), (0, ""))
            ran = subprocess.run([f"{t}/played"], capture_output=True, text=True, timeout=60)
        check("...where the home screen does what it did", (ran.returncode, ran.stdout.splitlines()),
              (0, ["a b c d", "a +is +do w", "+is +do x", "+is +do", "a b c d", "x", "nothing"]))
    # The rest of the script would have this Mac's own App Store started again.
    asks = (ROOT / "tweak/layout/DEBIAN/postinst").read_text().partition("# The home screen has its part")[2].partition("\n")[2]
    with tempfile.TemporaryDirectory() as t:
        said = [subprocess.run(["sh", "-c", f"exec 7>{t}/asked; {env} sh -c '{asks}'; cat {t}/asked"], capture_output=True, text=True)
                for env in ("CYDIA='7 1'", "CYDIA=")]
    check("the package has it started again by a package manager that can, and is installed without one",
          [(r.returncode, r.stdout, r.stderr) for r in said], [(0, "finish:restart\n", ""), (0, "", "")])
    bundles = (ROOT / "tweak/standalone/HomeMenu.swift").read_text()
    check("...by what their type begins with", ('kind = "jp.i4m1k0su.purple-addon."' in bundles,
                                                'hasPrefix:@"jp.i4m1k0su.purple-addon."' in (ROOT / "tweak/PurpleAddonHome.x").read_text()),
          (True, True))


@tier("anywhere")
def check_what_is_loaded_into_apples_programs_is_for_an_a12_too() -> None:
    """From the A12 on Apple's programs are arm64e, and such a process loads
    nothing that is arm64 alone: the package was that, and did nothing there.
    What is a process of its own stays arm64, which runs on both, and has to:
    the program that loads the host is what the host is."""
    print("\nwhat is loaded into Apple's programs is for an A12 too")
    # Theos makes a part of both kinds by itself, from iOS 11 on.
    said = re.findall(r"^(\S*ARCHS) :?= ?(.*)$", (ROOT / "tweak/Makefile").read_text() +
                      (ROOT / "tweak/settings/Makefile").read_text(), re.M)
    check("only the programs say what they are for: what is loaded is of both kinds", said,
          [("standalone-start_ARCHS", "arm64"), ("purple-addon-standalone_ARCHS", "arm64")])
    script = (ROOT / "tools/make_addon.sh").read_text()
    looked = script[script.index("make -C tweak package"):]
    check("and what was made is looked at, or the package is not",
          ('[ "$(lipo -archs "$part")" = "arm64 arm64e" ] ||' in looked, "exit 1" in looked), (True, True))


# What stands in for the tools a package is made with. xcodebuild leaves a host
# where the project would, xcrun and ldid do nothing, lipo, otool and vtool say what
# they are told to, and Theos stages what the tweak's own Makefiles do and packs nothing.
_STAND_INS = {
    "bin/xcodebuild": """#!/bin/sh
while [ "$1" != -derivedDataPath ]; do shift; done
app="$2/Build/Products/Release-JIT-iphoneos/ios32.app"
mkdir -p "$app"
cp "$HOST_INFO" "$app/Info.plist"
printf %s "$HOST_STAMP" >"$app/ios32-commit.txt"
: >"$app/ios32"
""",
    "bin/xcrun": '#!/bin/sh\n[ "$1" != vtool ] || echo "      sdk $SDK"\n',
    "bin/lipo": '#!/bin/sh\necho "$SLICES"\n',
    "bin/otool": """#!/bin/sh
shift
for part; do printf '%s:\\n\\t%s (compatibility version 1.0.0)\\n' "$part" "$LIBRARY"; done
""",
    # The files are put where they are for every kind of jailbreak, and go under its prefix last.
    "theos/makefiles/common.mk": """export THEOS_MAKE_PATH := $(THEOS)/makefiles
THEOS_PACKAGE_ARCH := $(shell sed -n 's/^Architecture: //p' control)
-include $(THEOS)/vendor/mod/$(or $(THEOS_PACKAGE_SCHEME),none)/package.mk
THEOS_STAGING_DIR := .theos/_
THEOS_OBJ_DIR := .theos/obj
TARGET_CODESIGN := :
PACKED = packages/jp.i4m1k0su.purple-addon_$(PACKAGE_VERSION)_$(THEOS_PACKAGE_ARCH).deb
clean::
	@rm -rf .theos
package:: before-stage internal-stage scripts before-package
	@mkdir -p packages $(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries
	@for n in $(TWEAK_NAME); do : >$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/$$n.dylib; done
	@if [ -n "$(THEOS_PACKAGE_INSTALL_PREFIX)" ]; then \\
		mkdir -p $(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX); \\
		mv $(THEOS_STAGING_DIR)/Library $(THEOS_STAGING_DIR)$(THEOS_PACKAGE_INSTALL_PREFIX)/; fi
	@cd $(THEOS_STAGING_DIR) && { cat DEBIAN/postinst DEBIAN/postrm; find . -type f; } >"$(abspath $(PACKED))"
scripts:
	@mkdir -p $(THEOS_STAGING_DIR)
	@cp -R layout/DEBIAN $(THEOS_STAGING_DIR)/
""",
    "theos/vendor/mod/rootless/package.mk": """THEOS_PACKAGE_INSTALL_PREFIX = /var/jb
THEOS_PACKAGE_ARCH := iphoneos-arm64
""",
    "theos/makefiles/tweak.mk": "",
    "theos/makefiles/tool.mk": "",
    "theos/makefiles/aggregate.mk": """internal-stage::
	@$(MAKE) -C $(SUBPROJECTS) internal-stage THEOS_STAGING_DIR=$(abspath $(THEOS_STAGING_DIR))
""",
    "theos/makefiles/bundle.mk": """internal-stage::
	@mkdir -p $(THEOS_STAGING_DIR)$($(BUNDLE_NAME)_INSTALL_PATH)/$(BUNDLE_NAME).bundle
	@cp Resources/* $(THEOS_STAGING_DIR)$($(BUNDLE_NAME)_INSTALL_PATH)/$(BUNDLE_NAME).bundle/
""",
}


def _bundles_of(kind: str) -> str:
    """Where the bundles of the installed apps are among the files of a jailbreak of that kind. iOS runs nothing that
    is under roothide's /var (entitlements.md of github.com/roothide/Developer)."""
    return "/Library/PurpleAddon/Bundles" if kind == "roothide" else "/var/mobile/Library/PurpleAddon"


@tier("mac")
def check_the_package_has_the_version_of_what_it_carries() -> None:
    """The add-on is a Purple Emulator, and was 0.0.1 whichever it had. The
    version is written once, in the project, and the host that is built has it:
    the package, its page and its file are named after that one. There is a package
    for each kind of jailbreak, around the one host: each has its files elsewhere,
    and the scripts that are run as it is installed name them there."""
    print("\nthe add-on's package has the version of the Purple Emulator in it")
    page = plistlib.loads((ROOT / "tweak/settings/Resources/Info.plist").read_bytes())
    check("neither the package's own file nor the page's says a version",
          (re.findall(r"(?mi)^version:.*", (ROOT / "tweak/control").read_text()),
           [k for k in page if "Version" in k]), ([], []))
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        for name, text in _STAND_INS.items():
            (t / name).parent.mkdir(parents=True, exist_ok=True)
            (t / name).write_text(text)
            (t / name).chmod(0o755)
        for name in ("tools/make_addon.sh", "tweak/Makefile", "tweak/control", "tweak/settings/Makefile",
                     "tweak/settings/Resources/Info.plist", "tweak/layout/DEBIAN/postinst", "tweak/layout/DEBIAN/postrm"):
            (t / name).parent.mkdir(parents=True, exist_ok=True)
            (t / name).write_bytes((ROOT / name).read_bytes())
        (t / "tools/make_addon.sh").chmod(0o755)
        (t / "info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "3.1.4", "CFBundleVersion": "15"}))

        packed: dict[str, list[str]] = {}

        def made(stamp: str, *kinds: str, slices: str = "arm64 arm64e", library: str = "/usr/lib/swift/libswiftCore.dylib",
                 sdk: str = "16.4") -> tuple[int, list[str]]:
            r = subprocess.run([str(t / "tools/make_addon.sh"), *kinds], capture_output=True, text=True, timeout=60, env={
                "PATH": f"{t}/bin:/usr/bin:/bin:/usr/sbin:/sbin", "THEOS": str(t / "theos"), "HOST_STAMP": stamp,
                "HOST_INFO": str(t / "info.plist"), "SLICES": slices, "LIBRARY": library, "SDK": sdk,
                **({"ROOTHIDE_THEOS": str(t / "roothide-theos")} if (t / "roothide-theos").exists() else {})})
            files = sorted((t / "build/addon").glob("PurpleAddon-*"))
            if files:
                summed = subprocess.run(["shasum", "-a", "256", "-c", files[-1].name], cwd=files[-1].parent,
                                        capture_output=True, text=True, timeout=60)
                check("the SHA-256 beside a package is of that package", (summed.returncode, summed.stdout),
                      (0, f"{files[-2].name}: OK\n"))
            for file in files:
                if file.suffix == ".deb":
                    packed[file.name.split("-")[3]] = file.read_text().splitlines()
                file.unlink()
            return r.returncode, [f.name for f in files] or r.stderr.splitlines()[-1:]
        name = "PurpleAddon-3.1.4-build15-rootless-0123abc"
        check("the package is named after the host's version, build number and commit",
              made("0123abc"), (0, [f"{name}.deb", f"{name}.deb.sha256"]))
        check("...and is of that version itself", [p.name for p in (t / "tweak/packages").iterdir()],
              ["jp.i4m1k0su.purple-addon_3.1.4_iphoneos-arm64.deb"])
        staged = t / "tweak/.theos/_/var/jb/Library/PreferenceBundles/PurpleAddonSettings.bundle/Info.plist"
        check("the page in the Settings app has it too, with all it says of itself",
              plistlib.loads(staged.read_bytes()),
              page | {"CFBundleShortVersionString": "3.1.4", "CFBundleVersion": "15"})
        check("a host built from a tree with edits is not the commit's, and the name says so",
              made("0123abc+"), (0, [f"{name}-dirty.deb", f"{name}-dirty.deb.sha256"]))
        check("a kind there is none of makes no package", made("0123abc", "rootless", "rootfull"),
              (1, ["rootfull is not rootless, rootful or roothide"]))
        check("...nor does one Theos does not know, before anything is built", made("0123abc", "rootful", "roothide"),
              (1, [f"the Theos at {t}/theos makes no package for roothide"]))
        # As roothide's own says it: no prefix, and an architecture that is not the rootless one.
        (t / "theos/vendor/mod/roothide").mkdir()
        (t / "theos/vendor/mod/roothide/package.mk").write_text("THEOS_PACKAGE_ARCH := iphoneos-arm64e\n")
        # roothide's Theos is one of its own, and need not be in the place of the other.
        shutil.copytree(t / "theos", t / "roothide-theos")
        (t / "theos/vendor/mod/roothide/package.mk").write_text("$(error another Theos is named)\n")
        kinds = ("rootful", "roothide", "rootless")
        shutil.rmtree(t / "tweak/packages")
        check("there is one for each kind that is asked for", made("0123abc", *kinds),
              (0, sorted(f"PurpleAddon-3.1.4-build15-{k}-0123abc.deb{e}" for k in kinds for e in ("", ".sha256"))))
        check("...of its architecture", sorted(p.name for p in (t / "tweak/packages").iterdir()),
              [f"jp.i4m1k0su.purple-addon_3.1.4_iphoneos-{a}.deb" for a in ("arm", "arm64", "arm64e")])
        # Two scripts, by the shell each begins with.
        root = {"rootful": "", "roothide": "", "rootless": "/var/jb"}
        check("...with its files where it has them, and scripts that name them there",
              {k: ([s for s in said if s.startswith("#!")], [s for s in said if s.startswith("bundles=")],
                   [s for s in said if "purple-addon-standalone " in s], [s for s in said if s.endswith("/ios32")],
                   any("@" in s or ("/var/jb" in s) != (k == "rootless") for s in said if "/usr/" in s or "bundles=" in s))
               for k, said in packed.items()},
              {k: ([f"#!{r}/bin/sh"] * 2, [f"bundles={r}{_bundles_of(k)}"],
                   [f"{r}/usr/libexec/purple-addon-standalone --refresh"], [f".{r}/Library/PurpleAddon/ios32.app/ios32"],
                   False) for k, r in root.items()})
        code, said = made("0123abc", slices="arm64")
        check("a part without its arm64e half makes no package",
              (code, [s.split(" is ", 1)[-1] for s in said]), (1, ["arm64, and not arm64 and arm64e"]))
        # Of a later system than the first this is for, and never put beside a program here.
        check("...nor does one whose Swift asks for a library the system has not",
              made("0123abc", library="@rpath/libswiftCompatibilitySpan.dylib"), (1, ["which is not the system's"]))
        check("...nor an app's program that UIKit would treat as one of today's", made("0123abc", sdk="27.0"),
              (1, ["an app's program is of the SDK 27.0, and not of Theos's"]))


def _hooked(source: str) -> str:
    """A .x file as Objective-C a Mac compiles: Logos, as far as those here go.
    Each %hook is a function put in the method's place as the program starts,
    and %orig what was there. A %hookf is one that what comes after it calls by
    the name of what it is in the place of. %init may say what a class is."""
    hooks: list[str] = []
    said = re.search(r"%init\((\w+) = (.*?)\);", source, re.S)
    found = {said[1]: said[2]} if said else {}
    source = re.sub(r"%init\(.*?\);", "%init;", source, flags=re.S)

    def method(cls: str, text: str) -> str:
        head, body = text.split(" {\n", 1)
        kind, returned, rest = re.fullmatch(r"([-+]) \(([^)]*)\)(.*)", " ".join(head.split())).groups()
        args = re.findall(r"\w+:\(([^)]*)\)(\w+)", rest)
        selector = "".join(re.findall(r"\w+:", rest)) or rest
        n = len(hooks)
        names = "".join(f", {name}" for _, name in args)
        taken = "".join(f", {type_} {name}" for type_, name in args).replace("NSError **", "NSError *__autoreleasing *")
        body = re.sub(r"%orig(?!\()", f"orig{n}(self, _cmd{names})", body)
        body = body.replace("%orig(", f"orig{n}(self, _cmd, ")
        self_ = f"{cls} *" if kind == "-" else "Class "
        meta = found.get(cls, f'objc_getClass("{cls}")')
        if kind == "+":
            meta = f"object_getClass({meta})"
        # What was there can be the method of a class above, which stays as it is.
        hooks.append(f"    {{ Class in = {meta}; Method was = class_getInstanceMethod(in, @selector({selector}));\n"
                     f"      orig{n} = (__typeof__(orig{n}))method_getImplementation(was);\n"
                     f"      class_replaceMethod(in, @selector({selector}), (IMP)new{n}, method_getTypeEncoding(was)); }}\n")
        return (f"static {returned} (*orig{n})({self_}, SEL{taken});\n"
                f"static {returned} new{n}({self_}self, SEL _cmd{taken}) {{\n{body}")

    def group(m: re.Match[str]) -> str:
        return re.sub(r"(?ms)^[-+] \(.*?^\}\n", lambda one: method(m[1], one[0]), m[2])

    def function(m: re.Match[str]) -> str:
        returned, name, taken, body = m[1], m[2], m[3], m[4]
        names = ", ".join(re.findall(r"(\w+)(?:,|$)", taken))
        body = re.sub(r"%orig(?!\()", f"{name}({names})", body).replace("%orig(", f"{name}(")
        return f"static {returned} our{name}({taken}) {{\n{body}#define {name} our{name}\n"
    classes = re.findall(r"(?m)^%hook (\w+)$", source)
    source = re.sub(r"(?ms)^%hook (\w+)\n(.*?)^%end\n", group, source)
    source = re.sub(r"(?ms)^%hookf\((\w+), (\w+), (.*?)\) \{\n(.*?^\}\n)", function, source)
    source = re.sub(r"%c\((\w+)\)", r'objc_getClass("\1")', source).replace('#import "standalone/rootpath.h"\n', "")
    begin = "__attribute__((constructor)) static void begin(void) {\n"
    if "%ctor {\n" in source:
        source = source.replace("%ctor {\n", begin).replace("%init;\n", "".join(hooks))
    else:
        source += begin + "".join(hooks) + "}\n"
    return "#import <objc/runtime.h>\n" + "".join(f"@class {c};\n" for c in classes) + source


def _played(at: Path, part: str, driver: str, arch: str = "arm64", *flags: str, also: Sequence[Path] = (),
            catalyst: bool = False) -> tuple[subprocess.CompletedProcess[str], Path]:
    """One of the parts that are loaded into Apple's programs, its .x and what Swift it has,
    in a program `driver` ends, which has the classes it hooks. `also` is more of
    those, in Swift. With UIKit, which a Mac has for `catalyst` alone."""
    from tests.checks.standalone import _swift_of, swift_module
    sources = [*_swift_of(part), *also]
    swift = swift_module(at, part, sources, arch, catalyst) if sources else ["-target", f"{arch}-apple-macos13.0"]
    # Under names of their own: a Mac has installd's classes too, and appstored's, and Foundation
    # or UIKit brings them.
    (at / f"{part}.m").write_text(re.sub(r"\b(MI|ASD)(?=[A-Z])", "Played", _hooked((ROOT / f"tweak/{part}.x").read_text()) +
                                         driver))
    return subprocess.run(["xcrun", "--sdk", "macosx", "clang", "-Wall", "-Wno-unused-function", "-Werror",
                           "-fobjc-arc", *swift, "-o", f"{at}/played", f"{at}/{part}.m", "-framework", "Foundation",
                           *flags], capture_output=True, text=True, timeout=120), at / "played"


_INSTALLD = r"""
// What follows was written by tests/checks/addon.py: an installd of the shape
// of iOS 16's, as far as it asks an app what it is. It installs the app of a
// directory in a container, deletes one, and starts.
#include <mach-o/loader.h>
static NSString *g_root;
static const char *shown(NSString *path) {
    return [path hasPrefix:g_root] ? [path substringFromIndex:g_root.length + 1].UTF8String : path.UTF8String;
}

@interface MIBundle () { @public NSURL *_url; }
- (NSArray *)pluginKitBundlesPerformingPlatformValidation:(unsigned char)platforms withError:(NSError **)error;
- (NSArray *)extensionKitBundlesPerformingPlatformValidation:(unsigned char)platforms withError:(NSError **)error;
- (NSArray *)frameworkBundlesWithError:(NSError **)error;
- (NSArray *)xpcServiceBundlesWithError:(NSError **)error;
@end
@implementation MIBundle
+ (instancetype)bundleForURL:(NSURL *)url error:(NSError **)error {
    // /private/preboot, which installd looks for as /preboot.
    if ([url.path hasPrefix:[g_root stringByAppendingString:@"/Bundles/"]]) return nil;
    MIBundle *made = [self new];
    made->_url = url;
    return made;
}
- (NSURL *)bundleURL { return _url; }
- (void)setBundleParentDirectoryURL:(NSURL *)url {
    _url = [url URLByAppendingPathComponent:_url.lastPathComponent isDirectory:YES];
}
- (NSArray *)in:(NSString *)directory {
    return [NSFileManager.defaultManager
        contentsOfDirectoryAtPath:[_url.path stringByAppendingPathComponent:directory] error:nil] ?: @[];
}
- (NSArray *)pluginKitBundlesPerformingPlatformValidation:(unsigned char)platforms withError:(NSError **)error {
    return [self in:@"PlugIns"];
}
- (NSArray *)extensionKitBundlesPerformingPlatformValidation:(unsigned char)platforms withError:(NSError **)error {
    return [self in:@"Extensions"];
}
- (NSArray *)frameworkBundlesWithError:(NSError **)error { return [self in:@"Frameworks"]; }
- (NSArray *)xpcServiceBundlesWithError:(NSError **)error { return [self in:@"XPCServices"]; }
- (NSString *)said:(NSString *)key {
    return [NSDictionary dictionaryWithContentsOfFile:[_url.path stringByAppendingPathComponent:@"Info.plist"]][key];
}
@end

@implementation MIExecutableBundle
- (NSURL *)executableURL { return [self.bundleURL URLByAppendingPathComponent:[self said:@"CFBundleExecutable"]]; }
- (NSURL *)rootSinfURL {
    return [self.bundleURL URLByAppendingPathComponent:
        [NSString stringWithFormat:@"SC_Info/%@.sinf", [self said:@"CFBundleExecutable"]]];
}
- (BOOL)runs {
    NSData *code = [NSData dataWithContentsOfURL:self.executableURL];
    return code.length > sizeof(struct mach_header) && ((const struct mach_header *)code.bytes)->cputype == CPU_TYPE_ARM64;
}
@end

@interface MICodeSigningVerifier : NSObject { @public MIBundle *_of; }
@end
@implementation MICodeSigningVerifier
+ (id)codeSigningVerifierForBundle:(MIBundle *)bundle {
    MICodeSigningVerifier *made = [self new];
    made->_of = bundle;
    return made;
}
@end

@interface MIInstaller : NSObject
- (id)_bundleInDirectory:(NSURL *)directory withBundleID:(NSString *)identifier error:(NSError **)error;
@end
@implementation MIInstaller
- (id)_bundleInDirectory:(NSURL *)directory withBundleID:(NSString *)identifier error:(NSError **)error {
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory.path error:nil])
        if ([name hasSuffix:@".app"])
            return [MIExecutableBundle bundleForURL:[directory URLByAppendingPathComponent:name] error:nil];
    return nil;
}
@end

@interface MIInstalledInfoGatherer () { MIExecutableBundle *_bundle; }
@end
@implementation MIInstalledInfoGatherer
- (instancetype)initWithBundle:(MIExecutableBundle *)bundle { self = [super init]; _bundle = bundle; return self; }
- (MIExecutableBundle *)bundle { return _bundle; }
- (id)bundleRecordWithError:(NSError **)error {
    return [NSString stringWithFormat:@"%s, runs %d, of its container %d", shown(self.bundle.bundleURL.path),
                                      [self.bundle runs], self.bundle.bundleContainer != nil];
}
@end

static void tell(NSURL *at, NSURL *container) {
    MIExecutableBundle *app = [MIExecutableBundle bundleForURL:at error:nil];
    app.bundleContainer = container;
    MIInstalledInfoGatherer *gatherer = [[MIInstalledInfoGatherer alloc] initWithBundle:app];
    printf("told: %s\n", [[gatherer bundleRecordWithError:nil] UTF8String]);
}

@interface MIAppIdentity () { @public NSString *_identifier; }
@end
@implementation MIAppIdentity
- (instancetype)initWithBundleID:(NSString *)identifier { self = [super init]; _identifier = identifier; return self; }
@end
@implementation MILaunchServicesOperationManager
+ (id)registerUsingDiscoveredInfoForAppIdentity:(MIAppIdentity *)identity
                                       inDomain:(NSUInteger)domain
                                          error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *container in [fm contentsOfDirectoryAtPath:PURPLE_APPS error:nil]) {
        NSURL *at = [NSURL fileURLWithPath:[PURPLE_APPS stringByAppendingPathComponent:container]];
        for (NSString *name in [fm contentsOfDirectoryAtPath:at.path error:nil]) {
            NSURL *app = [at URLByAppendingPathComponent:name];
            if (domain == 2 && [name hasSuffix:@".app"] &&
                [[[MIBundle bundleForURL:app error:nil] said:@"CFBundleIdentifier"] isEqual:identity->_identifier])
                tell(app, at);
        }
    }
    return @YES;
}
@end

@implementation MIUninstaller
- (BOOL)performUninstallationByRevokingTemporaryReference:(id)reference error:(NSError **)error {
    return [NSFileManager.defaultManager removeItemAtPath:reference error:error];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        g_root = @(argv[1]);
        if (argc == 2) {
            seeToTheApps();
            return 0;
        }
        // LaunchServices makes its database again.
        if (argc == 3 && [@(argv[2]) hasSuffix:@".app"]) {
            NSURL *app = [NSURL fileURLWithPath:@(argv[2])];
            tell(app, app.URLByDeletingLastPathComponent);
            return 0;
        }
        if (argc == 3) {
            const BOOL done = [[MIUninstaller new] performUninstallationByRevokingTemporaryReference:@(argv[2]) error:nil];
            return done ? 0 : 1;
        }
        NSURL *staged = [NSURL fileURLWithPath:@(argv[2])], *container = [NSURL fileURLWithPath:@(argv[3])];
        MIExecutableBundle *app = [[MIInstaller new] _bundleInDirectory:staged withBundleID:@"" error:nil];
        MICodeSigningVerifier *asked = [MICodeSigningVerifier codeSigningVerifierForBundle:app];
        printf("the app is %s\n", shown(app.bundleURL.path));
        printf("inside it: %lu, %lu, %lu, %lu\n",
               (unsigned long)[app pluginKitBundlesPerformingPlatformValidation:3 withError:nil].count,
               (unsigned long)[app extensionKitBundlesPerformingPlatformValidation:3 withError:nil].count,
               (unsigned long)[app frameworkBundlesWithError:nil].count,
               (unsigned long)[app xpcServiceBundlesWithError:nil].count);
        printf("runs %d\n", [app runs]);
        printf("signed as %s\n", shown(asked->_of.bundleURL.path));
        printf("its FairPlay file is %s\n", shown([app rootSinfURL].path));
        NSURL *to = [container URLByAppendingPathComponent:app.bundleURL.lastPathComponent];
        if (![NSFileManager.defaultManager moveItemAtURL:app.bundleURL toURL:to error:nil]) return 1;
        tell(to, container);
    }
    return 0;
}
"""


@functools.cache
def _played_installd(arch: str) -> Path:
    """tweak/PurpleAddonInstall.x in an installd played for it."""
    at = Path(tempfile.mkdtemp())
    atexit.register(shutil.rmtree, at, ignore_errors=True)
    r, made = _played(at, "PurpleAddonInstall", _INSTALLD, arch,
                      *(f'-D{name}=@(getenv("{name}"))' for name in ("PURPLE_HOST_APP", "PURPLE_BUNDLES", "PURPLE_APPS")))
    check(f"the played installd builds, {arch}", (r.returncode, r.stderr), (0, ""))
    return made


def _installd(root: Path, host: Path, *what: Path, by: str = "jb/Bundles", arch: str = "arm64") -> tuple[int, list[str]]:
    # As /var/jb is a link, by which the add-on has its paths.
    if not (root / "jb").is_symlink():
        (root / "jb").symlink_to(root)
    r = subprocess.run([str(_played_installd(arch)), str(root), *map(str, what)], capture_output=True, text=True,
                       timeout=60, env={"PURPLE_HOST_APP": str(host), "PURPLE_BUNDLES": str(root / by),
                                        "PURPLE_APPS": str(root / "Application")})
    return r.returncode, r.stdout.splitlines()


@tier("mac")
def check_a_32_bit_app_is_installed_as_it_is() -> None:
    """The app goes to its container as it came, and stays as it came, with
    nothing of the add-on's in the container; what installd cannot be told of a
    32-bit app is asked of the bundle made of it, and that is the one
    LaunchServices is told of. An app of the system's own goes as if the add-on
    were not there, whatever its package has beside it.
    """
    print("\na 32-bit app is installed as it is")
    from tests.checks.standalone import _app, _ARM, _ARM64, _files, _host, _stats, _thin
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        host = _host(t / "host.app")

        def install(name: str, code: bytes, host: Path = host, place: bool = True) -> tuple[list[str], bool, list[str]]:
            root = t / name
            app, container = _app(root / "Staged/Old Game.app", code), root / "Application/UUID"
            for inside in ("PlugIns/Today.appex", "Extensions/Old.appex", "Frameworks/Old.framework",
                           "XPCServices/Old.xpc"):
                (app / inside).mkdir(parents=True)
            # What a package may bring of its own, by which another's signature would be its app's.
            planted = _app(app.parent / "PurpleAddon/Old Game.app", _thin(_ARM64))
            (planted / "planted").write_bytes(b"")
            container.mkdir(parents=True)
            if place:
                (root / "Bundles").mkdir()
            was, stats = _files(app), _stats(app)
            code_, said = _installd(root, host, app.parent, container)
            at = container / "Old Game.app"
            check(f"it is installed, {name}", code_, 0)
            now = {k: v for k, v in _stats(at).items() if k != "Old Game.app"} if at.exists() else {}
            # The directory itself was moved, which its time of change says.
            same = _files(at) == was and now == {k: v for k, v in stats.items() if k != "Old Game.app"}
            return said, same, [*(p.name for p in container.iterdir()),
                                *sorted(str(p.relative_to(root)) for p in (root / "Bundles").rglob("*.app"))]
        own = "Bundles/com.example.oldgame/Old Game.app"
        said, same, there = install("armv7", _thin(_ARM))
        check("a 32-bit app is what installd finds, and what it moves", said[0], "the app is Staged/Old Game.app")
        check("what is inside it is not the system's to look at", said[1], "inside it: 0, 0, 0, 0")
        check("whether it runs, and who signed it, is answered by the bundle made of it", said[2:4],
              ["runs 1", "signed as Staged/PurpleAddon/Old Game.app"])
        check("whose it is by the store, by the app", said[4],
              "its FairPlay file is Staged/Old Game.app/SC_Info/Old Game.sinf")
        check("LaunchServices is told of the bundle in the add-on's directory", said[5:],
              [f"told: {own}, runs 1, of its container 1"])
        check("the app in its container is the one that came, nobody has touched it, and it is alone there",
              (same, there), (True, ["Old Game.app", own]))
        check("the bundle says where the app is by then",
              plistlib.loads((t / "armv7" / own / "Info.plist").read_bytes()).get("PurpleAddonApp"),
              str(t / "armv7/Application/UUID/Old Game.app"))
        check("and is of this package, with nothing the app's package brought",
              (t / "armv7" / own / "planted").exists() or
              (t / "armv7/Staged/PurpleAddon/Old Game.app/planted").exists(), False)
        said, same, there = install("arm64", _thin(_ARM64))
        check("an app the system runs is installed as it would be", (said, same, there), (
            ["the app is Staged/Old Game.app", "inside it: 1, 1, 1, 1", "runs 1", "signed as Staged/Old Game.app",
             "its FairPlay file is Staged/Old Game.app/SC_Info/Old Game.sinf",
             "told: Application/UUID/Old Game.app, runs 1, of its container 1"], True, ["Old Game.app"]))
        broken = _host(t / "broken.app")
        (broken / "standalone-start").write_bytes(b"not an executable")
        said, same, there = install("no bundle", _thin(_ARM), broken)
        check("one no bundle can be made for is the system's to refuse", (said[1:4], said[5:], same, there), (
            ["inside it: 1, 1, 1, 1", "runs 0", "signed as Staged/Old Game.app"],
            ["told: Application/UUID/Old Game.app, runs 0, of its container 1"], True, ["Old Game.app"]))
        said, same, there = install("no place", _thin(_ARM), place=False)
        check("where the add-on's directory is not, no other is made", (said[5:], same, there), (
            ["told: Application/UUID/Old Game.app, runs 0, of its container 1"], True, ["Old Game.app"]))


def _newer(host: Path, at: Path) -> Path:
    """The host of a later package, whose Info.plist says something else."""
    shutil.copytree(host, at)
    info = plistlib.loads((at / "Info.plist").read_bytes())
    (at / "Info.plist").write_bytes(plistlib.dumps({**info, "MinimumOSVersion": "17.0"}))
    return at


@tier("mac")
def check_installd_keeps_the_bundles_to_the_apps() -> None:
    """The app and its bundle are in two places. An update has a container of its
    own, a deletion takes the container alone, and a jailbreak that is taken away
    has the bundles with it; installd is to see to all three."""
    print("\ninstalld keeps the bundles to the apps")
    from tests.checks.standalone import STANDALONE, _app, _ARM, _ARM64, _files, _host, _stats, _thin
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        host, apps, bundles = _host(t / "host.app"), t / "Application", t / "Bundles"
        bundles.mkdir()

        def install(uuid: str, identifier: str, code: bytes = _thin(_ARM)) -> list[str]:
            app = _app(t / f"Staged {uuid}/Old Game.app", code, CFBundleIdentifier=identifier)
            (apps / uuid).mkdir(parents=True)
            code_, said = _installd(t, host, app.parent, apps / uuid)
            check(f"it is installed, {uuid}", code_, 0)
            return said[-1:]

        def of() -> dict[str, str]:
            return {p.parent.name: str(Path(plistlib.loads((p / "Info.plist").read_bytes())["PurpleAddonApp"])
                                       .relative_to(apps)) for p in sorted(bundles.glob("*/*.app"))}

        def told(identifier: str) -> str:
            return f"told: Bundles/{identifier}/Old Game.app, runs 1, of its container 1"
        one, two = "com.example.one", "com.example.two"
        install("A", one)
        install("B", two)
        check("an update is told of as its own, while the one before it is there", install("A2", one), [told(one)])
        check("...and the bundle is the update's", of(), {one: "A2/Old Game.app", two: "B/Old Game.app"})
        check("the one before it goes, and the bundle stays",
              (_installd(t, host, apps / "A"), sorted(of())), ((0, []), [one, two]))
        check("a deleted app has its bundle go with it", (_installd(t, host, apps / "B"), of()),
              ((0, []), {one: "A2/Old Game.app"}))
        install("C", "com.example.three", _thin(_ARM64))
        check("as installd starts, an app with its bundle is not told of again", _installd(t, host), (0, []))
        subprocess.run([str(STANDALONE), "--refresh", str(_newer(host, t / "newer.app")), str(bundles)],
                       check=True, capture_output=True)
        check("...but one whose bundle a package has changed is, once",
              (_installd(t, host), _installd(t, host), of()), ((0, [told(one)]), (0, []), {one: "A2/Old Game.app"}))
        was = _stats(apps)
        shutil.rmtree(bundles / one)
        check("one that has lost it is, alone", (_installd(t, host), of()),
              ((0, [told(one)]), {one: "A2/Old Game.app"}))
        check("...and no app is touched for it", _stats(apps) == was, True)
        broken = _host(t / "broken.app")
        (broken / "standalone-start").write_bytes(b"not an executable")
        check("one whose bundle cannot be made again has the one it has",
              (_installd(t, broken, apps / "A2/Old Game.app"), of()), ((0, [told(one)]), {one: "A2/Old Game.app"}))
        # The way that is not the link's, which installd does not find a bundle by.
        check("a bundle installd does not take is not the app's, and does not stay as if it were",
              (_installd(t, host, apps / "A2/Old Game.app", by="Bundles"), of()),
              ((0, ["told: Application/A2/Old Game.app, runs 0, of its container 1"]), {}))
        check("...so that it is given one as installd starts", (_installd(t, host), of()),
              ((0, [told(one)]), {one: "A2/Old Game.app"}))
        # roothide's files have another path each time the device is jailbroken.
        bundles.rename(t / "Elsewhere")
        check("one that has come to be elsewhere is told of there, once",
              [_installd(t, host, by="jb/Elsewhere") for _ in range(2)],
              [(0, [told(one).replace("Bundles/", "Elsewhere/")]), (0, [])])
        (t / "Elsewhere").rename(bundles)
        check("...and once again where it was", [_installd(t, host) for _ in range(2)], [(0, [told(one)]), (0, [])])
        install("D", two)
        shutil.rmtree(apps / "A2")
        check("a bundle whose app went while installd did not see is swept as it starts",
              (_installd(t, host), sorted(of())), ((0, []), [two]))


@tier("mac")
def check_an_app_is_made_the_same_in_an_arm64e_installd() -> None:
    """The code that makes a standalone app is loaded into installd, which from
    the A12 on has its pointers signed."""
    print("\nan app is made the same in an arm64e installd")
    from tests.checks.standalone import _app, _ARM, _files, _host, _made, _thin
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp).resolve()
        app, host, bundles = _app(t / "Application/UUID/Old Game.app", _thin(_ARM)), _host(t / "host.app"), t / "Bundles"
        check("it is made", _made(app, host, bundles), (0, ""))

        def files() -> dict[str, object]:
            # A list by what is in it, which is in another order each time; all else to the byte.
            return {name: plistlib.loads(data) if data.startswith(b"bplist") else data
                    for name, data in _files(bundles).items()}
        want = files()
        for arch in _architectures():
            shutil.rmtree(bundles / "com.example.oldgame")
            said = _installd(t, host, app, arch=arch)
            made = files()
            check(f"and is the same bundle as installd makes it, {arch}", (said, len(made), made == want),
                  ((0, ["told: Bundles/com.example.oldgame/Old Game.app, runs 1, of its container 1"]), 9, True))


@tier("anywhere")
def check_the_add_ons_page_is_the_launchers_settings() -> None:
    """A standalone app has no launcher to be set in, so the Settings app has
    the launcher's settings. They were written out a second time for it once,
    as a plist with every word and number of theirs; now the page is compiled
    from the launcher's own model and sections."""
    print("\nthe add-on's page is the launcher's settings")
    page = (ROOT / "tweak/settings/PurpleAddonSettings.swift").read_text()
    makefile = (ROOT / "tweak/settings/Makefile").read_text().replace("\\\n", " ")
    sources = re.search(r"(?m)^PurpleAddonSettings_FILES = (.*)$", makefile).group(1).split()
    check("it is made of the launcher's model and sections, and of what those two want",
          sources, ["PurpleAddonSettings.swift", "$(addprefix", "$(abspath", "../../ios32)/,SettingsModel.swift",
                    "SettingsSections.swift", "JitState.swift", "Localisation.swift)"])
    check("...with the words of both in the page's own bundle, and shows the same sections and the same reset",
          (re.search(r"(?m)^SETTINGS_WORDS = (.*)$", makefile).group(1).split(),
           [w in page and w in read_source("ios32/LauncherView.swift")
            for w in ("SettingsSections(model: model) {", "SettingsReset(model: model)")]),
          (["../../ios32/Localizable.xcstrings", "Addon.xcstrings"], [True, True]))
    domain = re.search(r'kAddonDomain = "([^"]+)"', (ROOT / "core/include/ios32/host_defaults.h").read_text()).group(1)
    check("all of it is written where the host reads it, and an app is let read there",
          (f'static let launcher = UserDefaults(suiteName: "{domain}")!' in page,
           f'shared-preference.read-only": .names(["{domain}"])' in
           (ROOT / "tweak/standalone/Entitlements.swift").read_text()),
          (True, True))

    # The main bundle there is the Settings app's, where SwiftUI looks a literal up by itself.
    literal = r'"((?:[^"\\\n]|\\.)*)"'
    code = [re.sub(r"(?m)//.*$", "", t) for t in (read_source("ios32/SettingsSections.swift"), page)]
    given = rf"\b(?:Text|Toggle|Picker|Button|Label|Section|Link|LabeledContent)\(\s*{literal}(?!\.(?:localised|ofTheAddOn)\b)"
    check("no word of it is left to SwiftUI to look up, which would show its English to everybody",
          [[w for w in re.findall(given, t) if w not in ("libxml2", r"\(model.audio) ms")] for t in code] + ["LocalizedStringKey" in t for t in code], [[], [], False, False])
    own = catalog_words("tweak/settings/Addon.xcstrings")
    said = set(re.findall(r'"([^"\n]+)"\.ofTheAddOn', page))
    check("the add-on's own words are in both languages, and none is there that is not said",
          (said ^ set(own), [k for k, japanese in own.items() if not japanese]), (set(), []))
    sections = re.findall(r"(?m)^        (?:    )?(\w+Section)$", code[0][:code[0].index("private var executionSection")])
    model = read_source("ios32/SettingsModel.swift")
    keys = set(re.findall(r'private static let \w+Key = "(setting\.\w+)"', model))
    check("the sections show every setting the model keeps",
          (len(sections), sorted(keys), [k for k in re.findall(r"func choose\((\w+):", model)
                                         if f"model.choose({k}: " not in code[0]]),
          (10, sorted("setting." + k for k in ("engine", "renderer", "audioBackend", "haptics", "libxml2", "payments",
                                               "screen", "expanded", "padOptimised", "audio", "quarantine",
                                               "frameRate")), []))
    # The launcher's switch says what an app is told and buys nothing, so what it was left at must not buy here.
    check("...but the launcher's for payments, in whose place is one of the page's own that lets an app buy",
          ("if model.answersForPayments {\n            paymentsSection\n        }" in code[0], "var answersForPayments: Bool { true }" in model,
           "override var answersForPayments: Bool { false }" in page, '"addon.purchases"' in page,
           'boolForKey:@"addon.purchases"' in (ROOT / "core/include/ios32/host_defaults.h").read_text()),
          (True,) * 5)


_PAGE_DRIVER = r"""// Written by tests/checks/addon.py: the model of the add-on's page, over a domain in a file.
import Foundation
@main struct Driver {
    @MainActor static func main() {
        func stands(_ what: String, _ m: AddonSettings) {
            print(what, m.engine, m.renderer, m.audioBackend, m.audio, m.quarantine.megabytes, m.showSystemInfo,
                  m.withoutTweaks, m.purchases, m.jitState.row == .picker ? "a choice of engine" : "no choice",
                  m.settingsAreDefault ? "as it ships" : "changed")
        }
        let m = AddonSettings()
        stands("first", m)
        m.choose(withoutTweaks: true)
        stands("the tweaks left out", m)
        m.choose(purchases: true)
        stands("purchases on", m)
        m.choose(engine: .interpreter)
        m.choose(audio: 47)
        m.choose(showSystemInfo: true)
        stands("opened again", AddonSettings())
        let kept = UserDefaults.launcher
        print("kept", kept.integer(forKey: "setting.engine"), kept.integer(forKey: "setting.audio"),
              kept.bool(forKey: "setting.frameRate"), kept.bool(forKey: "addon.withoutTweaks"),
              kept.bool(forKey: "addon.purchases"), kept.object(forKey: "setting.payments") == nil)
        m.resetSettings()
        stands("reset", AddonSettings())
        print("words", "Reset to defaults".localised, "|", "Disable tweak loading".ofTheAddOn)
        let page: AnyClass = PurpleAddonSettingsController.self
        var count: UInt32 = 0
        let own = class_copyMethodList(page, &count)!
        let made = (0..<Int(count)).map { NSStringFromSelector(method_getName(own[$0])) }.filter { $0.hasPrefix("init") }
        print("made by", made.sorted())
        print("of those the class above has not", made.filter {
            !class_respondsToSelector(class_getSuperclass(page), NSSelectorFromString($0)) })
    }
}
"""


@tier("mac")
def check_the_add_ons_page_keeps_what_is_chosen() -> None:
    """The page's model compiled with the launcher's, as the package compiles
    it, with a class that stands for the Settings app's, and used."""
    print("\nthe add-on's page keeps what is chosen")
    sources = [ROOT / "ios32" / n for n in ("SettingsModel.swift", "SettingsSections.swift", "JitState.swift",
                                            "Localisation.swift")]
    page = (ROOT / "tweak/settings/PurpleAddonSettings.swift").read_text()
    out = ROOT / "build/tmp/addon_page_check"
    out.mkdir(parents=True, exist_ok=True)
    # The Settings app's class as iOS 16 has it: nothing to make one by but what every controller has.
    (out / "above.m").write_text('#import "tweak/settings/PurpleAddonSettings-Bridging-Header.h"\n@implementation PSViewController\n@end\n')
    (out / "driver.swift").write_text(_PAGE_DRIVER)
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True).stdout.strip()
    for arch in _architectures():
        with tempfile.TemporaryDirectory() as tmp:
            (out / "page.swift").write_text(
                re.sub(r'UserDefaults\(suiteName: "[^"]+"\)!', f'UserDefaults(suiteName: "{tmp}/domain")!', page))
            catalyst = ["-target", f"{arch}-apple-ios17.0-macabi"]
            above = subprocess.run(["xcrun", "--sdk", "macosx", "clang", *catalyst, "-isysroot", sdk, "-iframework",
                                    f"{sdk}/System/iOSSupport/System/Library/Frameworks", "-I", str(ROOT), "-fobjc-arc",
                                    "-c", str(out / "above.m"), "-o", str(out / "above.o")], capture_output=True,
                                   text=True, timeout=120)
            check(f"the class above it builds from the page's own header, {arch}", (above.returncode, above.stderr[:600]),
                  (0, ""))
            r = subprocess.run(["xcrun", "--sdk", "macosx", "swiftc", *catalyst,
                                "-sdk", sdk, "-Fsystem", f"{sdk}/System/iOSSupport/System/Library/Frameworks",
                                "-swift-version", "5", "-parse-as-library", "-import-objc-header",
                                str(ROOT / "tweak/settings/PurpleAddonSettings-Bridging-Header.h"), str(out / "above.o"),
                                "-module-cache-path", str(ROOT / "build/swift-module-cache"), str(out / "page.swift"),
                                str(out / "driver.swift"), *map(str, sources), "-o", str(out / "check")],
                               capture_output=True, text=True, timeout=600)
            check("it builds with no launcher and no runtime", (r.returncode, r.stderr[:600] if r.returncode else ""),
                  (0, ""))
            if r.returncode:
                return
            ran = subprocess.run([str(out / "check")], capture_output=True, text=True, timeout=60)
        said = ran.stdout.splitlines()
        check("the Settings app can make it: it has no initialiser the class above it has not, which that app would "
              "find and call", said[-2:], ['made by ["initWithCoder:", "initWithNibName:bundle:"]',
                                           "of those the class above has not []"])
        check("a setting is the launcher's to begin with, is kept, and goes back with the add-on's own",
              said[:-2],
              ["first jit metal openAL 100 48 false false false a choice of engine as it ships",
               "the tweaks left out jit metal openAL 100 48 false true false a choice of engine changed",
               "purchases on jit metal openAL 100 48 false true true a choice of engine changed",
               "opened again interpreter metal openAL 50 48 true true true a choice of engine changed",
               "kept 1 50 true true true true",
               "reset jit metal openAL 100 48 false false false a choice of engine as it ships",
               "words Reset to defaults | Disable tweak loading"])


_TWEAKS_DRIVER = r"""// Written by tests/checks/addon.py: the tweaks of a directory that are for one app.
#import "Tweaks-Swift.h"
int main(int argc, char** argv) {
    @autoreleasepool {
        for (NSString* one in [PurpleTweaks installedIn:@(argv[argc - 1])
                                             identifier:@"com.example.oldgame"
                                             executable:@"Old Game"
                                                    say:^(NSString* words) { printf("(%s)\n", words.UTF8String); }])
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
    from tests.checks.standalone import _ARM, _ARM64, _fat, _thin, swift_module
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
        # One that is not in the process, and one that is, of another's name.
        "Absent": (arm, '{ Filter = { Bundles = ( "com.apple.MapKit" ); }; }'),
        "Namesake": (arm, '{ Filter = { Bundles = ( "com.example.Foundation" ); }; }'),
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
        swift = swift_module(Path(t), "Tweaks", [ROOT / "tweak/standalone" / n for n in ("Tweaks.swift", "MachO.swift")])
        for arc in ("-fobjc-arc", "-fno-objc-arc"):  # the host is built without
            r = subprocess.run(["xcrun", "--sdk", "macosx", "clang", arc, "-Wall", "-Wextra", "-Werror", *swift,
                                "-framework", "Foundation", "-o", f"{t}/check", f"{t}/check.m"], capture_output=True,
                               text=True, timeout=120)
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
    code = re.sub(r"//[^\n]*", "", (ROOT / "tweak/standalone/Tweaks.swift").read_text())
    check("a framework is looked for among the images, and no bundle is made of each: that was 0.13 s of every launch",
          ("CFBundleGetBundleWithIdentifier" in code, "Bundle(identifier:" in code), (False, False))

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
          (0 < asks.find('boolForKey:@"addon.withoutTweaks"]') < asks.find("return @[];") < asks.find("[PurpleTweaks installedIn:"),
           'withoutTweaksKey = "addon.withoutTweaks"' in (ROOT / "tweak/settings/PurpleAddonSettings.swift").read_text()), (True, True))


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
    built = (ROOT / "tweak/settings/Makefile").read_text()
    drawn = json.loads((ROOT / "ios32/Assets.xcassets/AppIcon.appiconset/Contents.json").read_text())["images"]
    icon = ROOT / "tweak/settings" / re.search(r"^ICON := (.+)$", built, re.M).group(1)
    check("it is made of the icon the launcher has on the home screen, into the page's bundle",
          (icon.resolve(), "swift icon.swift $(ICON) $(SETTINGS_BUNDLE)" in built,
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

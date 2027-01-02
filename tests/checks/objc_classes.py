"""The Objective-C bridge: binding, guest classes made real, their registration, and the end of a session."""

from __future__ import annotations

import os
import re
import struct
import subprocess
import tempfile
from pathlib import Path

from tests.harness import (CONFORMS_TO_PROTOCOL_APP, DISPATCH_APP, M32RUN, PRIMARY, PRIMARY_IMAGE, ROOT, asm_image, check, field,
                           fixture, read_source, staged_image)
from tests.harness import tier  # noqa: E402
from tools.m32 import MachO


@tier("anywhere")
def check_an_inherited_allocwithzone_is_not_shadowed() -> None:
    """A guest subclass allocates through its guest superclass's +allocWithZone:.

    Every synthesised class used to be given guestAllocWithZone, and
    class_addMethod declines only where the class itself has the method. A
    subclass that defines none inherits one, so ours shadowed it. A singleton
    base that records each shared instance in its +allocWithZone: then never
    finds the instance it has just made; it makes another, and the main stack
    runs out before the app has launched.
    """
    print("\nan inherited allocWithZone: is not shadowed")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("bool inherits_one = false;")
    block = src[i:src.index("objc_registerClassPair(cls);", i)]
    check("the synthesised superclasses are walked for one of their own",
          "isSynthesisedClass((const void*)c)" in block
          and "class_copyMethodList(object_getClass(c), &n)" in block, True)
    check("...where one that is not ours counts",
          "method_getImplementation(list[i]) != (IMP)guestAllocWithZone" in block, True)
    check("...and ours is added only when none does",
          "if (!inherits_one) {" in block and "(IMP)guestAllocWithZone," in block, True)
    check("...read off method lists, so no class is asked",
          "class_getMethodImplementation" not in block
          and "respondsToSelector" not in block, True)


@tier("anywhere")
def check_a_foundation_polyfill_answers_only_the_guest() -> None:
    """A framework calling a Foundation method a guest category took over gets its own.

    Apps carry an -[NSArray firstObject] of their own from before iOS 7 had
    one. The guest's own sends branch to its function directly; what reaches
    the trampoline is UIKit, from inside its own locks -- +[UIScreen
    mainScreen] asks [[UIScreen screens] firstObject] holding UIScreen's, and
    the guest's answer waited for a bridge another thread held while waiting
    for that lock. Only plain categories on Foundation's value and collection
    classes; an exchange is a hook and still sees every caller.
    """
    print("\na Foundation polyfill answers only the guest")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::displacedFoundationMethod(const void* receiver,"):]
    fn = fn[:fn.index("\n}\n")]
    check("the classes are Foundation's, and exchanges are not consulted",
          ('"NSArray", "NSMutableArray"' in fn, '"NSTimer"' in fn,
           '"NSObject"' in fn, "exchangedOriginal" in fn),
          (True, True, False, False))
    # A guest may write its own -description for a Foundation class: that is how
    # its objects print, not something its OS lacked.
    check("...and what NSObject's protocol asks is still the guest's",
          ('"description", "debugDescription"' in fn, '"isEqual:"' in fn,
           fn.index("if (kTheirOwn.count(selector)) return nullptr;") <
               fn.index("for (Class c = object_getClass((id)receiver)")),
          (True, True, True))
    tc = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tc = tc[:tc.index("if (b && (b->isShutDown() || b->isDead())) {")]
    # And a replacement on NSObject itself, which is the launcher's root class
    # too: with -[NSObject init] taken over, every host -init ran the guest's.
    root = src[src.index("void* ObjCBridge::displacedRootMethod(const void* receiver, const char* selector) const {"):]
    root = root[:root.index("\n}\n")]
    check("a guest replacement on NSObject answers the frameworks with the original",
          ("if (c != root && c != root_meta) continue;" in root,
           "g_hook_aliases.find(" in root,
           "b->displacedRootMethod((const void*)self_obj, t->selector.c_str())" in tc),
          (True, True, True))
    check("...asked once per trampoline, before any turn is waited for",
          ("t->polyfill.store(known, std::memory_order_relaxed);" in tc,
           "if (known == 2 && callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;" in tc,
           "takeGuestTurn" in tc),
          (True, True, False))


@tier("anywhere")
def check_a_category_on_nsobject_answers_the_frameworks_with_the_original() -> None:
    """A guest category that displaces an NSObject method is the guest's alone.

    A guest's category can replace +[NSObject methodForSelector:] and answer
    0 for classes it does not know. UIKit asked it of UIWindow when registering a
    view class, and raised on UIResponder before the app had a window. Only
    class_replaceMethod's replacements were covered, and a category's was not.
    """
    print("\na category on NSObject answers the frameworks with the original")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::displacedRootMethod("):]
    fn = fn[:fn.index("\n}\n")]
    check("the root's displaced category method is found, as well as an alias",
          ("for (const auto& d : category_displaced_)" in fn,
           "if (d.cls == (const void*)c && d.sel == (const void*)sel) return d.was;" in fn,
           "(g_hook_aliases.empty() && category_displaced_.empty())" in fn),
          (True, True, True))


@tier("anywhere")
def check_a_category_on_a_private_method_answers_the_frameworks_with_theirs() -> None:
    """A guest category that displaces a framework's private method is the guest's alone.

    UI7Kit defines -[UIBarButtonItem __tintColor]. iOS 27's UIKit has its own
    -__tintColor and asks it internally, and every ask recursed through the
    guest's until the re-entry limit stopped it.
    """
    print("\na category on a private method answers the frameworks with theirs")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void* ObjCBridge::displacedFoundationMethod("):]
    fn = fn[:fn.index("\n}\n")]
    check("an underscore name is the framework's on any class",
          ("const bool private_name = selector[0] == '_';" in fn,
           "return private_name || kFoundation.count(class_getName(c)) ||\n" in fn),
          (True, True))


@tier("anywhere")
def check_a_kindless_segue_is_shown() -> None:
    """A plain UIStoryboardSegueTemplate names only its destination, so the
    segue made is the abstract UIStoryboardSegue with no perform handler, and
    today's UIKit raises from inside the button's action, taking the launcher
    with it. Such a segue is shown instead.
    """
    print("\na segue with no kind")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("static dispatch_once_t segue_once;"):]
    body = body[:body.index("method_setImplementation(pm, shown);")]
    # Told by UIKit's refusal, not by the handler ivar no header has: run on
    # Mac Catalyst's UIKit by objc_standins.py's
    # check_a_kindless_segue_is_told_by_uikits_refusal.
    check("only the abstract segue, and only where UIKit refuses it for want of a handler, is taken over",
          ("if (object_getClass(self) != base) {" in body,
           "handlerless = ios32::frameworkExceptionIs(e, @selector(name),\n"
           "                                                          NSInternalInconsistencyException) &&"
           in body,
           '@"must either have a performHandler or it must override -perform",' in body,
           "if (!handlerless) @throw;" in body,
           "[nav pushViewController:to animated:YES];" in body,
           "[from presentViewController:to animated:YES completion:nil];" in body,
           "object_getIvar" in body),
          (True, True, True, True, True, True, False))


@tier("anywhere")
def check_nib_web_views_are_substituted() -> None:
    """A UIWebView out of a nib is an Ios32WebView too.

    The bind-site substitution sees only class references, and most of this
    era's web views were outlets. A guest whose web view was one got a real
    UIWebView, whose WebKitLegacy thread over-released a delegate invocation's argument on the
    first orientation change and took the launcher down.
    """
    print("\nweb views out of a nib")
    src = read_source("core/src/bridge/objc_bridge.mm")
    impl = src[src.index("@implementation Ios32WebView"):]
    impl = impl[:impl.index("\n@end")]
    check("Ios32WebView can be decoded",
          "- (instancetype)initWithCoder:(NSCoder*)coder {" in impl and
          "[self ios32Begin];" in impl, True)
    swap = src[src.index("static dispatch_once_t web_once;"):]
    swap = swap[:swap.index("});\n")]
    check("...and UIWebView's own decoder hands one back",
          'objc_getClass("UIWebView")' in swap and
          "[[ours alloc] initWithCoder:coder]" in swap, True)
    check("...but not for a guest's subclass of it",
          "if (object_getClass(self) != real) {" in swap, True)
    check("...and it is found without waking the class, which starts JavaScriptCore",
          ("method_getImplementation(class_getInstanceMethod(real, @selector(initWithCoder:)))" in swap,
           "= class_getMethodImplementation(" in swap), (True, False))


@tier("anywhere")
def check_a_nib_class_the_system_also_names_is_the_guests() -> None:
    """A nib's custom class is the guest's even when a framework has one of that name.

    Interface Builder writes a view of the app's own class as a UIClassSwapper
    holding the name under "UIClassName", and the swapper asks the runtime.
    A name only the guest has fails there and reaches the getClass hook; one
    the system also uses does not. A guest's AVPlayerView -- AVKit has a
    private class of the same name -- was built as AVKit's, and the guest's
    -setPlayer: on its outlet was an unknown selector.
    """
    print("\na nib class the system also names is the guest's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    swap = src[src.index("static dispatch_once_t swapper_once;"):]
    swap = swap[:swap.index("    });\n")]
    check("both of UIKit's nib coders answer the swapper's key with the registered name",
          ('for (const char* coder_name : {"NSKeyedUnarchiver", "UINibDecoder"}) {' in swap,
           '[key isEqualToString:@"UIClassName"]' in swap,
           "return registeredGuestClassName(got);" in swap), (True, True, True))
    name = src[src.index("id registeredGuestClassName(id name) {"):]
    name = name[:name.index("\n}\n")]
    check("...which is the guest's own class's, and the nib's name otherwise",
          ("g_bridge->classForGuestName(c)" in name,
           "if (!guest) {" in name and " : name;\n" in name,
           "return @(registered);" in name,
           "g_bridge->isShutDown()" in name), (True, True, True, True))
    hook = src[src.index("BOOL guestClassForName(const char* name, Class* out) {"):]
    check("...and the getClass hook still answers the names only the guest has",
          "g_bridge->classForGuestName(name)" in hook[:hook.index("\n}\n")], True)


_NIB_WEB_VIEW_DRIVER = r"""// Written by tests/checks/objc_classes.py,
// check_a_view_a_nib_calls_a_web_view_is_ours: the names a nib's custom class is
// looked up by and the web view's own decoder, cut from the bridge and run on Mac
// Catalyst's UIKit over a nib that ibtool made.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <cstring>
#include <initializer_list>

struct Bridge {
    bool isShutDown() { return false; }
    void* classForGuestName(const char* c) {
        return strcmp(c, "Shelf") == 0 ? (__bridge void*)objc_getClass("ios32_Shelf") : nullptr;
    }
};
static Bridge the_bridge, *g_bridge = &the_bridge;
@interface Ios32ArchivedCalendar : NSObject
@end
@implementation Ios32ArchivedCalendar
@end
@interface Ios32WebView : UIView
@end
@implementation Ios32WebView
@end
@interface ios32_Shelf : UIView
@end
@implementation ios32_Shelf
@end
static bool Ios32SplitViewsAreTheEras(void) { return true; }
//@@CUT@@
int main(int argc, char** argv) {
    @autoreleasepool {
        if (!objc_getClass("UIWebView"))
            objc_registerClassPair(objc_allocateClassPair(UIView.class, "UIWebView", 0));
        install();
        @try {
            UINib* nib = [UINib nibWithData:[NSData dataWithContentsOfFile:@(argv[1])] bundle:nil];
            for (UIView* top in [nib instantiateWithOwner:nil options:nil]) {
                printf("the view itself: %s\n", object_getClassName(top));
                printf("its size: %gx%g\n", top.bounds.size.width, top.bounds.size.height);
                for (UIView* sub in top.subviews) printf("the view in it: %s\n", object_getClassName(sub));
            }
        } @catch (NSException* e) {
            printf("raised: %s\n", [e.reason containsString:@"expecting the replaced object"] ? "another object"
                                                                                             : e.reason.UTF8String);
        }
    }
    return 0;
}
"""

_WEB_VIEW_XIB = """<?xml version="1.0" encoding="UTF-8"?>
<document type="com.apple.InterfaceBuilder3.CocoaTouch.XIB" version="3.0" toolsVersion="13122.16" targetRuntime="iOS.CocoaTouch" propertyAccessControl="none">
    <dependencies><plugIn identifier="com.apple.InterfaceBuilder.IBCocoaTouchPlugin" version="13104.12"/></dependencies>
    <objects>
        <placeholder placeholderIdentifier="IBFilesOwner" id="-1" userLabel="File's Owner"/>
        <placeholder placeholderIdentifier="IBFirstResponder" id="-2" customClass="UIResponder"/>
        <view contentMode="scaleToFill" id="vw1" customClass="UIWebView">
            <rect key="frame" x="0.0" y="0.0" width="320" height="460"/>
            <subviews>
                <view contentMode="scaleToFill" id="vw2" customClass="Shelf">
                    <rect key="frame" x="0.0" y="0.0" width="100" height="40"/>
                    <autoresizingMask key="autoresizingMask" flexibleMaxX="YES" flexibleMaxY="YES"/>
                </view>
            </subviews>
            <autoresizingMask key="autoresizingMask" flexibleMaxX="YES" flexibleMaxY="YES"/>
            <nil key="simulatedStatusBarMetrics"/>
            <freeformSimulatedSizeMetrics key="simulatedDestinationMetrics"/>
        </view>
    </objects>
</document>
"""


_OWN_LOAD_VIEW_DRIVER = r"""// Written by tests/checks/objc_classes.py,
// check_a_guests_own_load_view_finds_its_nib: the hook on UIKit's -loadView, cut
// from the bridge and run on Mac Catalyst's UIKit over nibs that ibtool made.
#import <UIKit/UIKit.h>
#include <dispatch/dispatch.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <cstring>
#include <string>

namespace ios32 {
static NSString* exceptionForTheLog(NSException* e) { return e.name; }
}
struct GuestMakes { GuestMakes() {} ~GuestMakes() {} };
struct ObjCBridge {
    NSBundle* bundle;
    void* guestBundle() { return (void*)bundle; }
    std::string guestVisibleClassName(void* cls) { return class_getName((Class)cls) + 6; }
    bool isSynthesisedClass(const void* cls) { return strncmp(class_getName((Class)cls), "ios32_", 6) == 0; }
    bool noteNibLoaded(const char* name) { printf("read: %s\n", name); return false; }
};
static ObjCBridge the_bridge, *g_bridge = &the_bridge;
static void giveNibTableItsController(id) {}
static void fitArchivedViewToScreen(UIViewController*, NSString* nib) { printf("fitted: %s\n", nib.UTF8String); }
//@@CUT@@
@interface ios32_AboutController : UIViewController
@end
@implementation ios32_AboutController
- (NSString*)nibName { return @"Page_Pad"; }
- (void)loadView { [super loadView]; }
@end
@interface ios32_CreditsController : UIViewController
@end
@implementation ios32_CreditsController
- (void)loadView { [super loadView]; }
@end
@interface ios32_Bare : UIViewController
@end
@implementation ios32_Bare
- (void)loadView { [super loadView]; }
@end
@interface Launchers : UIViewController
@end
@implementation Launchers
- (NSString*)nibName { return @"Page_Pad"; }
@end
static void say(const char* what, UIViewController* c) {
    @try {
        const long tag = c.view.tag;
        printf("%s: %ld\n", what, tag);
    } @catch (NSException* e) {
        printf("%s: raised\n", what);
    }
}
int main(int, char** argv) {
    @autoreleasepool {
        the_bridge.bundle = [NSBundle bundleWithPath:@(argv[1])];
        installGuestNibsUnderTheirOwnLoadView();
        for (Class of in @[ [ios32_CreditsController class], [ios32_Bare class], [Launchers class] ]) {
            NSString* const told = nibNameTheGuestIsTold([of new]);
            printf("told: %s\n", told ? told.UTF8String : "nil");
        }
        // As a nib makes one: no name and no bundle of UIKit's.
        say("one that names its nib", [ios32_AboutController new]);
        say("one whose nib has its class's name", [ios32_CreditsController new]);
        say("one with no nib", [ios32_Bare new]);
        say("one with the guest's bundle", [[ios32_Bare alloc] initWithNibName:@"Page_Pad" bundle:the_bridge.bundle]);
        say("one with another bundle", [[ios32_Bare alloc] initWithNibName:@"Extra" bundle:[NSBundle bundleWithPath:@(argv[2])]]);
        say("the launcher's own", [Launchers new]);
        t_guest_load_view = [ios32_AboutController new];
        say("one guestLoadView is at", (UIViewController*)t_guest_load_view);
    }
    return 0;
}
"""

_PAGE_XIB = """<?xml version="1.0" encoding="UTF-8"?>
<document type="com.apple.InterfaceBuilder3.CocoaTouch.XIB" version="3.0" toolsVersion="13122.16" targetRuntime="iOS.CocoaTouch" propertyAccessControl="none">
    <dependencies><plugIn identifier="com.apple.InterfaceBuilder.IBCocoaTouchPlugin" version="13104.12"/></dependencies>
    <objects>
        <placeholder placeholderIdentifier="IBFilesOwner" id="-1" userLabel="File's Owner" customClass="UIViewController">
            <connections><outlet property="view" destination="vw1" id="ou1"/></connections>
        </placeholder>
        <placeholder placeholderIdentifier="IBFirstResponder" id="-2" customClass="UIResponder"/>
        <view tag="TAG" contentMode="scaleToFill" id="vw1">
            <rect key="frame" x="0.0" y="0.0" width="320" height="460"/>
            <autoresizingMask key="autoresizingMask" flexibleMaxX="YES" flexibleMaxY="YES"/>
            <nil key="simulatedStatusBarMetrics"/>
            <freeformSimulatedSizeMetrics key="simulatedDestinationMetrics"/>
        </view>
    </objects>
</document>
"""


@tier("mac")
def check_a_guests_own_load_view_finds_its_nib() -> None:
    """A guest controller whose own -loadView calls super gets its nib out of the guest's bundle.

    guestLoadView is put on the guest's controllers that have no -loadView. One
    that has its own and sends [super loadView] reaches UIKit's, which looks in
    the bundle the controller was made with: a nib archives none, and the lookup
    in the launcher's raised. A game's about page came out of its main nib so,
    names its nib by a -nibName of its own, and never opened. Where the nib's
    name is archived UIKit gives the controller the guest's bundle and finds it,
    but lays the host's screen's frame on it: on an iPhone 5 it has the guest's,
    less the status bar (fw.nib.*.super), as guestLoadView gives it. Run, on Mac
    Catalyst's UIKit, with the hook cut out whole.
    """
    from tests.checks.objc_standins import _catalyst_run
    print("\na guest's own -loadView finds its nib")
    src = read_source("core/src/bridge/objc_bridge.mm")

    def cut(head: str) -> str:
        at = src.index(head)
        return src[at:src.index("\n}\n", at) + 3]
    parts = "\n".join(cut(head) for head in (
        "static IMP uikitsOwn(Class cls, SEL sel) {", "static void putInPlace(Class cls, SEL sel, IMP now) {",
        "static bool aGuestClassFrom(ObjCBridge* b, Class k) {",
        "static NSString* nibOfTheGuestsFor(id self, NSString* asked) {", "NSString* nibNameTheGuestIsTold(id controller) {",
        "static bool loadTheGuestsNib(id self) {"))
    parts += "\nstatic thread_local id t_guest_load_view = nil;\n"
    parts += cut("static void installGuestNibsUnderTheirOwnLoadView(void) {")
    with tempfile.TemporaryDirectory() as tmp:
        bundle, other = Path(tmp) / "Guest.bundle", Path(tmp) / "Other.bundle"
        bundle.mkdir()
        other.mkdir()
        for home, name, tag in ((bundle, "Page_Pad", "7"), (bundle, "Credits", "8"), (other, "Extra", "9")):
            xib = Path(tmp) / f"{name}.xib"
            xib.write_text(_PAGE_XIB.replace("TAG", tag))
            made = subprocess.run(["xcrun", "ibtool", "--target-device", "iphone", "--minimum-deployment-target", "12.0",
                                   "--compile", str(home / f"{name}.nib"), str(xib)], capture_output=True, text=True)
            check(f"ibtool makes {name}.nib", (made.returncode, (home / f"{name}.nib").exists()), (0, True))
        error, answers = _catalyst_run(_OWN_LOAD_VIEW_DRIVER.replace("//@@CUT@@", parts), "own_load_view",
                                       (str(bundle), str(other)))
    said = [line for line in answers if line[0] not in ("read", "fitted", "told")]
    read, fitted, told = ([line[1] for line in answers if line[0] == what] for what in ("read", "fitted", "told"))
    check("the hook builds and runs with Mac Catalyst's UIKit", error, "")
    check("the nib it names, or else the one of its class's name, is read from the guest's bundle; without one "
          "the view is UIKit's",
          (said[:3], read[:2]), ([("one that names its nib", "7"), ("one whose nib has its class's name", "8"),
                                  ("one with no nib", "0")], ["Page_Pad", "Credits"]))
    # Before: UIKit read it, and nothing brought the view to the guest's screen.
    check("...and so is that of one that has the guest's bundle; each is fitted to the guest's screen",
          (said[3], read[2:], fitted), (("one with the guest's bundle", "7"), ["Page_Pad"], read))
    # Without the hook the first of them raises, as this one does.
    check("...one made with another bundle is UIKit's to read, and so is a controller of the launcher's and one whose "
          "nib was looked for already",
          said[4:], [("one with another bundle", "9"), ("the launcher's own", "raised"),
                     ("one guestLoadView is at", "raised")])
    # An iPhone names it whatever the app was linked against (tools/devprobe, fw.nibnamed.*).
    check("the guest is told the name of the nib its class's name finds, none where there is none, and nothing of a "
          "controller of the launcher's", told, ["Credits", "nil", "nil"])
    arm = src[src.index('strcmp(sel_name, "nibName") == 0 &&'):]
    arm = arm[:arm.index("return result;")]
    check("...where UIKit has no name to tell, and the class does not answer for itself",
          ('!guestImplements(receiver, "nibName")' in arm,
           "if (!name) name = nibNameTheGuestIsTold((id)receiver);" in arm), (True, True))
    check("every session's bindClasses puts it on",
          "installFrameworkLoadViewFit();\n    installGuestNibsUnderTheirOwnLoadView();" in src, True)


@tier("mac")
def check_a_view_a_nib_calls_a_web_view_is_ours() -> None:
    """A plain view made a web view by its custom class in a nib decodes as ours.

    Interface Builder takes any class for a view's custom one, UIKit's own as
    well, and writes the view as a UIClassSwapper holding the two names. The
    swapper makes one of the class, tells the coder that object stands for it
    and raises where -initWithCoder: answers another -- and UIWebView's here
    answers an Ios32WebView. A game's news page is such a nib: its controller
    came up empty, with "This coder is expecting the replaced object" in the
    log.
    """
    from tests.checks.objc_standins import _catalyst_run
    print("\na view a nib calls a web view")
    src = read_source("core/src/bridge/objc_bridge.mm")

    def cut(start: str, end: str) -> str:
        at = src.index(start)
        return src[at:src.index(end, at) + len(end)]

    names = "\n".join((
        cut("static bool wantsClass(const char* want, const char* head, const char* tail) {", "\n}\n"),
        cut("static const char* standInDecodedInPlaceOf(const char* name) {", "\n}\n"),
        cut("id registeredGuestClassName(id name) {", "\n}\n")))
    hooks = "\n".join((cut("static dispatch_once_t swapper_once;", "\n    });\n"),
                       cut("static dispatch_once_t web_once;", "\n    });\n")))
    with tempfile.TemporaryDirectory() as tmp:
        xib, nib = Path(tmp) / "Page.xib", Path(tmp) / "Page.nib"
        xib.write_text(_WEB_VIEW_XIB)
        made = subprocess.run(["xcrun", "ibtool", "--target-device", "iphone", "--minimum-deployment-target", "12.0",
                               "--compile", str(nib), str(xib)], capture_output=True, text=True, timeout=300)
        check("ibtool makes the nib", (made.returncode, nib.is_file()), (0, True))
        if not nib.is_file():
            return

        def answers(text: str) -> tuple[str, dict[str, str]]:
            error, said = _catalyst_run(
                _NIB_WEB_VIEW_DRIVER.replace("//@@CUT@@", text + "\nstatic void install() {\n" + hooks + "\n}\n"),
                "nib_web_view", (str(nib),))
            return error, dict(said)
        error, said = answers(names)
        check("the names and the decoder build and run with Mac Catalyst's UIKit", error, "")
        check("the view is ours, with its size, and the guest's own in it the guest's",
              said, {"the view itself": "Ios32WebView", "its size": "320x460", "the view in it": "ios32_Shelf"})
        # As it was: the name left as the nib has it.
        error, said = answers(names.replace("return ours && objc_getClass(ours) ? @(ours) : name;", "return name;"))
        check("...where the name as the nib has it raises", (error, said), ("", {"raised": "another object"}))


_WEB_WIDTH_DRIVER = r"""// Written by tests/checks/objc_classes.py,
// check_a_page_is_as_wide_as_uiwebview_made_it: the script cut from the bridge,
// run by JavaScriptCore on a page with nothing in it but its viewport tags.
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
@protocol Script
- (id)evaluateScript:(NSString*)source;
- (id)exception;
@end
//@@CUT@@
static NSString* const kPage =
    @"var tags=[];function Meta(){this.said={};}"
    @"Meta.prototype={setAttribute:function(k,v){this.said[k]=String(v);},"
    @"getAttribute:function(k){return k in this.said?this.said[k]:null;},"
    @"hasAttribute:function(k){return k in this.said;}};"
    @"function find(q){return tags.filter(function(m){return q=='meta[data-ios32]'?m.hasAttribute('data-ios32'):"
    @"q=='meta[name=\"viewport\" i]'&&m.name.toLowerCase()=='viewport';});}"
    @"var document={querySelectorAll:find,querySelector:function(q){return find(q)[0]||null;},"
    @"createElement:function(){return new Meta();},head:{appendChild:function(m){tags.push(m);}}};"
    @"var a=1,m=2,w=3;function page(){for(var i=0;i<arguments.length;i++){var m=new Meta();m.name='Viewport';"
    @"m.content=arguments[i];tags.push(m);}}"
    @"function says(){return tags.map(function(m){return m.content;}).join(' + ')||'nothing';}";
int main() {
    @autoreleasepool {
        dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_NOW);
        const struct { const char* name; const char* tags; } pages[] = {
            {"no tag", ""}, {"no width", "'user-scalable = no'"}, {"its own width", "'height=9; Width = 500,initial-scale=2'"},
            {"two tags", "'width=300','width=device-width'"}, {"another word", "'minimal-width=3'"},
        };
        for (const auto& p : pages) {
            NSMutableArray* all = [NSMutableArray array];
            for (int first = 0; first < 2; ++first) {
                id<Script> js = [[[objc_getClass("JSContext") alloc] init] autorelease];
                [js evaluateScript:kPage];
                [js evaluateScript:[NSString stringWithFormat:@"page(%s)", p.tags]];
                // Loaded with the switch one way, and turned the other way and back.
                for (int turn = 0; turn < 3; ++turn) {
                    [js evaluateScript:Ios32WebViewFitSource((first + turn) % 2)];
                    if ([js exception]) [all addObject:[NSString stringWithFormat:@"%@", [js exception]]];
                    [all addObject:[NSString stringWithFormat:@"%@", [js evaluateScript:@"says()"]]];
                }
                // The page's own names are as they were.
                NSString* const names = [NSString stringWithFormat:@"%@", [js evaluateScript:@"[a,m,w].join()"]];
                if (![names isEqual:@"1,2,3"]) [all addObject:names];
            }
            printf("%s: %s\n", p.name, [all componentsJoinedByString:@" | "].UTF8String);
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_page_is_as_wide_as_uiwebview_made_it() -> None:
    """What the web view's script does to a page's viewport tag, for the switch off and on.

    An iPhone of iOS 9 (tools/devprobe, fw_web_width) with scalesPageToFit off
    holds every page at scale 1, as wide as its tag says or else as the view.
    With it on, the page is laid out by its tag, or 980 wide, and shrunk, which
    is what WKWebView does with nothing said. Off left a page alone that had a tag
    of its own, and a recipe book's, which names no width, was laid out 980 wide
    in a column of 268. On wrote every page the width of the view. And its own
    names were the page's: a page with a function `m` had a viewport tag of that name.
    """
    print("\na page is as wide as UIWebView made it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static NSString* Ios32WebViewFitSource(BOOL fit) {")
    from tests.checks.objc_standins import _catalyst_run
    error, said = _catalyst_run(_WEB_WIDTH_DRIVER.replace("//@@CUT@@", src[at:src.index("\n}\n", at) + 3]),
                                "web_width")
    check("the script runs on a page", error, "")
    held = ",initial-scale=1,minimum-scale=1,maximum-scale=1,user-scalable=no"

    def through(off: str, on: str, first: str) -> str:
        # Off, on, off; then a page loaded with it on, off, on.
        return " | ".join((off, on, off, first, off, on))
    check("off holds it at scale 1 and as wide as the view or as its tag says; on is the page's own word",
          dict(said),
          {"no tag": through("width=device-width" + held, "width=980", "nothing"),
           "no width": through("width=device-width" + held, *["user-scalable = no"] * 2),
           "its own width": through("width=500" + held, *["height=9; Width = 500,initial-scale=2"] * 2),
           "two tags": through("width=300 + width=device-width" + held, *["width=300 + width=device-width"] * 2),
           "another word": through("width=device-width" + held, *["minimal-width=3"] * 2)})


_WEB_AS_READ_DRIVER = r"""// Written by tests/checks/objc_classes.py, check_a_page_is_held_from_its_first_script_on: the scripts
// and what puts them in, cut from the bridge, on pages of this Mac's own WebKit.
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#define WKUserScript (objc_getClass("WKUserScript"))
#define Script id
//@@CUT@@
#undef WKUserScript
@interface Page : NSObject <WKNavigationDelegate>
@property(nonatomic) int loaded;
@end
@implementation Page
- (void)webView:(WKWebView*)web didFinishNavigation:(WKNavigation*)navigation { ++self.loaded; }
@end
static void until(BOOL (^there)(void)) {
    NSDate* const end = [NSDate dateWithTimeIntervalSinceNow:40];
    while (!there() && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}
static NSString* ask(WKWebView* web, NSString* script) {
    __block NSString* answer = nil;
    __block BOOL back = NO;
    [web evaluateJavaScript:script completionHandler:^(id value, NSError* error) {
        answer = [[NSString stringWithFormat:@"%@", error ? (id)error.localizedDescription : value] retain];
        back = YES;
    }];
    until(^{ return back; });
    return answer ?: @"nothing came back";
}
// Before every other script: what is put into the page by one, and what its tags say when asked.
static NSString* const kWatch =
    @"var put=[],heard=[];(function(){var add=Node.prototype.appendChild;Node.prototype.appendChild=function(n){"
    @"if(n.name=='viewport')put.push(n.content);return add.call(this,n);};})();"
    @"function note(when){heard.push(when+': '+[].map.call(document.querySelectorAll('meta[name]'),"
    @"function(m){return m.content;}).join(' + '));}";
int main() {
    @autoreleasepool {
        dlopen("/System/iOSSupport/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW);
        const struct { const char* name; const char* tag; } pages[] = {
            {"no tag", ""}, {"no width", "<meta name='Viewport' content='user-scalable=0'>"}, {"its own width", "<meta name=viewport content='width=500'>"}};
        for (const auto& p : pages) {
            WKWebViewConfiguration* const cfg = [[objc_getClass("WKWebViewConfiguration") alloc] init];
            [cfg.userContentController addUserScript:[[objc_getClass("WKUserScript") alloc]
                initWithSource:kWatch injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES]];
            Ios32FitPages(cfg.userContentController, NO);
            WKWebView* const web = [[objc_getClass("WKWebView") alloc] initWithFrame:CGRectMake(0, 0, 400, 300) configuration:cfg];
            Page* const page = [Page new];
            web.navigationDelegate = page;
            // Off, which it is until an app says; on; off again; and off once more.
            for (int turn = 0; turn < 4; ++turn) {
                if (turn) Ios32FitPages(web.configuration.userContentController, turn == 1);
                const int before = page.loaded;
                [web loadHTMLString:[NSString stringWithFormat:
                    @"<!DOCTYPE html><html><head>%s<script>note('head');</script></head><body><script>note('body');"
                    @"document.addEventListener('DOMContentLoaded',function(){note('ready');});</script></body></html>", p.tag] baseURL:nil];
                until(^{ return (BOOL)(page.loaded > before); });
                printf("%s, %d: %d scripts | put in %s | %s", p.name, turn, (int)web.configuration.userContentController.userScripts.count,
                       ask(web, @"put.join(' + ')").UTF8String, ask(web, @"note('end');heard.join(' | ')").UTF8String);
                // And one that a script puts in once the page is there.
                ask(web, @"(function(){var m=document.createElement('meta');m.name='viewport';m.content='width=300';m.id='late';document.head.appendChild(m);})()");
                printf(" | late: %s\n", ask(web, @"document.getElementById('late').content").UTF8String);
            }
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_page_is_held_from_its_first_script_on() -> None:
    """With scalesPageToFit off a page is as wide as the view while it is read, not from its end on.

    An iPhone of iOS 9 (tools/devprobe, fw_web_heights) tells a page in a view of 480 by 320 that size from its
    first script on, whatever its tag says of a width. Held by a script at the page's end alone, one whose tag
    names none was told 980 by 653 until then, and a list of games that zooms itself to the view's height as it
    is ready stood past the view's edge, with its way out. So a tag of ours goes in before the page's own words
    and out again, and one of the page's own is held before the script after it runs.

    And a switch set once the view is there leaves the other scripts in: they were read back from the
    controller's own list after it had been emptied, and were gone.
    """
    print("\na page is held from its first script on")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static NSString* Ios32WebViewFitSource(BOOL fit) {")
    end = src.index("\n}\n", src.index("static void Ios32FitPages(")) + 3
    from tests.checks.objc_standins import _catalyst_run
    cut = src[at:end].replace("NSMutableArray<WKUserScript*>*", "NSMutableArray*").replace(
        "(WKUserScript* script in", "(Script script in")
    error, said = _catalyst_run(_WEB_AS_READ_DRIVER.replace("//@@CUT@@", cut).replace(
        "script.source", "((NSString*)[script source])"), "web_as_read")
    check("the scripts run on a page", error, "")
    held = ",initial-scale=1,minimum-scale=1,maximum-scale=1,user-scalable=no"
    as_wide = "width=device-width" + held

    def page(scripts: int, put: str, tag: str, end: str) -> str:
        return f"{scripts} scripts | put in {put} | " + " | ".join(
            f"{when}: {words}" for when, words in (("head", tag), ("body", tag), ("ready", tag), ("end", end), ("late", "width=300")))
    # The one put in at the end is given its words once it is there.
    off = {"no tag": page(3, f"{as_wide} + ", "", as_wide),
           "no width": page(3, as_wide, as_wide, as_wide),
           "its own width": page(3, as_wide, *["width=500" + held] * 2)}
    on = {"no tag": page(2, "", "", ""), "no width": page(2, "", *["user-scalable=0"] * 2),
          "its own width": page(2, "", *["width=500"] * 2)}
    check("off, a page finds its own tag held and none of ours; on, it is left alone; and the scripts are there once",
          dict(said), {f"{name}, {turn}": (on if turn == 1 else off)[name] for name in off for turn in range(4)})


_WEB_PAGES_DRIVER = r"""// Written by tests/checks/objc_classes.py, check_a_web_page_is_laid_out_in_pages: what puts a
// page's pages in and counts them, cut from the bridge, on pages of this Mac's own WebKit under UIKit.
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#include <algorithm>
#include <cmath>
#include <dlfcn.h>
#include <objc/runtime.h>
//@@KIND@@
#define WKUserScript (objc_getClass("WKUserScript"))
#define Script id
//@@CUT@@
#undef WKUserScript
@interface Page : NSObject <WKNavigationDelegate>
@property(nonatomic) BOOL loaded;
@end
@implementation Page
- (void)webView:(WKWebView*)web didFinishNavigation:(WKNavigation*)navigation { self.loaded = YES; }
@end
static void until(double most, BOOL (^there)(void)) {
    NSDate* const end = [NSDate dateWithTimeIntervalSinceNow:most];
    while (!there() && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}
static NSString* ask(WKWebView* web, NSString* script) {
    __block NSString* answer = nil;
    __block BOOL back = NO;
    [web evaluateJavaScript:script completionHandler:^(id value, NSError* error) {
        answer = [[NSString stringWithFormat:@"%@", error ? (id)error.localizedDescription : value] retain];
        back = YES;
    }];
    until(40, ^{ return back; });
    return answer ?: @"nothing came back";
}
// What the page says of its size, and which page the fourth box begins on.
static void tell(const char* name, WKWebView* web, Ios32WebPages pages, CGSize wanted) {
    until(5, ^{ return (BOOL)CGSizeEqualToSize(web.scrollView.contentSize, wanted); });
    const CGSize content = web.scrollView.contentSize;
    printf("%s: %d pages, %gx%g, the page %s, the fourth box at %s\n", name,
           (int)Ios32WebPageCount(pages, content, web.bounds.size, web.scrollView.zoomScale), content.width, content.height,
           ask(web, @"document.body.scrollWidth+'x'+document.body.scrollHeight+' in '+innerWidth+'x'+innerHeight").UTF8String,
           ask(web, @"(function(){var r=document.createRange();r.selectNodeContents(document.getElementById('b3').firstChild);"
                    @"r=r.getBoundingClientRect();return Math.round(r.left+scrollX)+','+Math.round(r.top+scrollY);})()").UTF8String);
}
int main() {
    @autoreleasepool {
        dlopen("/System/iOSSupport/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW);
        const struct { const char* name; Ios32WebPages pages; const char* broken; CGSize wanted; } asked[] = {
            {"none", {0, 0, 0, 0}, "", {300, 1200}},
            {"right", {1, 0, 0, 0}, "", {1500, 260}},
            {"right, 20 apart", {1, 0, 0, 20}, "", {1580, 260}},
            {"right, 150 long", {1, 0, 150, 0}, "", {750, 260}},
            {"right, 150 long, 20 apart", {1, 1, 150, 20}, "", {830, 260}},
            {"right, 60 long, 80 apart", {1, 0, 60, 80}, "", {620, 260}},
            {"down", {2, 0, 0, 0}, "", {300, 1300}},
            {"down, 20 apart", {2, 0, 0, 20}, "", {300, 1380}},
            {"down, 150 long, 20 apart", {2, 0, 150, 20}, "", {300, 1340}},
            {"down, 60 long, 80 apart", {2, 0, 60, 80}, "", {300, 2720}},
            {"up", {3, 0, 0, 0}, "", {300, 1300}},
            {"left", {4, 0, 0, 0}, "", {1500, 260}},
            {"left, 20 apart", {4, 0, 0, 20}, "", {1580, 260}},
            {"a page break in pages", {1, 0, 0, 0}, "page-break-before:always", {1800, 260}},
            {"a page break in columns", {1, 1, 0, 0}, "page-break-before:always", {1500, 260}},
            {"a column break in pages", {1, 0, 0, 0}, "-webkit-column-break-before:always", {1500, 260}},
            {"a column break in columns", {1, 1, 0, 0}, "-webkit-column-break-before:always", {1800, 260}},
        };
        WKWebView* web = nil;
        for (const auto& a : asked) {
            WKWebViewConfiguration* const cfg = [[objc_getClass("WKWebViewConfiguration") alloc] init];
            cfg.defaultWebpagePreferences.preferredContentMode = WKContentModeMobile;
            Ios32FitPages(cfg.userContentController, NO);
            Ios32PutInPages(cfg.userContentController, a.pages);
            web = [[objc_getClass("WKWebView") alloc] initWithFrame:CGRectMake(0, 0, 300, 260) configuration:cfg];
            Page* const page = [Page new];
            web.navigationDelegate = page;
            NSMutableString* const boxes = [NSMutableString string];
            for (int i = 0; i < 6; ++i)
                [boxes appendFormat:@"<div id=b%d style='height:200px;%s'>%d</div>", i, i == 3 ? a.broken : "", i];
            [web loadHTMLString:[NSString stringWithFormat:@"<html><body style='margin:0'>%@</body></html>", boxes] baseURL:nil];
            until(40, ^{ return page.loaded; });
            tell(a.name, web, a.pages, a.wanted);
        }
        // Asked of a page that is there, and the script is among the others once, or not at all.
        WKUserContentController* const scripts = web.configuration.userContentController;
        const struct { const char* name; Ios32WebPages pages; CGSize wanted; } later[] = {
            {"later, down", {2, 0, 0, 0}, {300, 1300}}, {"later, right", {1, 1, 0, 0}, {1800, 260}}, {"later, none", {0, 0, 0, 0}, {300, 1200}}};
        for (const auto& l : later) {
            Ios32PutInPages(scripts, l.pages);
            ask(web, [Ios32WebViewPagesSource(l.pages) stringByAppendingString:@"1"]);
            tell(l.name, web, l.pages, l.wanted);
            printf("%s, scripts: %d\n", l.name, (int)scripts.userScripts.count);
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_web_page_is_laid_out_in_pages() -> None:
    """UIWebView laid a page out in pages from iOS 7, by six properties the stand-in did not have.

    A guest that set one was sent an exception for a method that is not there. What each makes of a page of six
    boxes of 200 points in a view of 300 by 260 was read off an iPhone of iOS 9 (tools/devprobe, fw_web_pages):
    how many pages there are, how large what scrolls is, and at which kind of break a page begins.
    """
    print("\na web page is laid out in pages")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("struct Ios32WebPages {")
    kind = src[at:src.index("\n};\n", at) + 4]
    at = src.index("static NSString* Ios32WebViewFitSource(BOOL fit) {")
    cut = src[at:src.index("\n}\n", src.index("static NSUInteger Ios32WebPageCount(")) + 3]
    cut = cut.replace("NSMutableArray<WKUserScript*>*", "NSMutableArray*").replace("(WKUserScript* script in", "(Script script in"
                      ).replace("script.source", "((NSString*)[script source])")
    from tests.checks.objc_standins import _catalyst_run
    error, said = _catalyst_run(_WEB_PAGES_DRIVER.replace("//@@KIND@@", kind).replace("//@@CUT@@", cut), "web_pages")
    check("the pages are laid out", error, "")

    def page(count: int, size: str, at: str) -> str:
        return f"{count} pages, {size}, the page {size} in 300x260, the fourth box at {at}"
    check("as many as the phone's, as large, and begun at the break of their own kind", dict(said), {
        "none": page(0, "300x1200", "0,600"),
        "right": page(5, "1500x260", "600,80"), "right, 20 apart": page(5, "1580x260", "640,80"),
        "right, 150 long": page(5, "750x260", "300,80"), "right, 150 long, 20 apart": page(5, "830x260", "340,80"),
        "right, 60 long, 80 apart": page(5, "620x260", "280,80"), "down, 60 long, 80 apart": page(20, "300x2720", "0,1400"),
        "down": page(5, "300x1300", "0,600"), "down, 20 apart": page(5, "300x1380", "0,640"),
        "down, 150 long, 20 apart": page(8, "300x1340", "0,680"), "up": page(5, "300x1300", "0,600"),
        "left": page(5, "1500x260", "-600,80"), "left, 20 apart": page(5, "1580x260", "-640,80"),
        "a page break in pages": page(6, "1800x260", "900,0"), "a page break in columns": page(5, "1500x260", "600,80"),
        "a column break in pages": page(5, "1500x260", "600,80"), "a column break in columns": page(6, "1800x260", "900,0"),
        "later, down": page(5, "300x1300", "0,600"), "later, down, scripts": "3",
        "later, right": page(6, "1800x260", "900,0"), "later, right, scripts": "3",
        "later, none": page(0, "300x1200", "0,600"), "later, none, scripts": "2"})


_WEB_TIMERS_DRIVER = r"""// Written by tests/checks/objc_classes.py,
// check_a_pages_timers_go_off_in_the_order_they_were_set: the script cut from the
// bridge, run by JavaScriptCore over timers that only write down what they are given.
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
@protocol Script
- (id)evaluateScript:(NSString*)source;
- (id)exception;
@end
//@@CUT@@
int main() {
    @autoreleasepool {
        dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_NOW);
        id<Script> js = [[[objc_getClass("JSContext") alloc] init] autorelease];
        [js evaluateScript:@"var window=this,said=[];"
                           @"function setTimeout(){said.push([].slice.call(arguments).join(' '));return 7;}"
                           @"function setInterval(){said.push('every '+[].slice.call(arguments).join(' '));return 8;}"];
        [js evaluateScript:kIos32WebViewTimersSource];
        const struct { const char* name; const char* source; } asks[] = {
            {"nought", "setTimeout('w',0)"}, {"none", "setTimeout('w')"}, {"less", "setTimeout('w',-5)"},
            {"half", "setTimeout('w',0.5)"}, {"no number", "setTimeout('w','soon')"}, {"one", "setTimeout('w',1)"},
            {"twenty", "window.setTimeout('w',20)"}, {"given", "setTimeout('w',0,'a','b')"},
            {"every", "setInterval('w',0)"}, {"a word", "setTimeout('w','30')"},
        };
        for (const auto& ask : asks) {
            NSString* const back = [NSString stringWithFormat:@"%@", [js evaluateScript:@(ask.source)]];
            printf("%s: %s, answered %s\n", ask.name,
                   [NSString stringWithFormat:@"%@", [js evaluateScript:@"said.pop()"]].UTF8String, back.UTF8String);
        }
        if ([js exception]) printf("raised: %s\n", [NSString stringWithFormat:@"%@", [js exception]].UTF8String);
    }
    return 0;
}
"""


@tier("mac")
def check_a_pages_timers_go_off_in_the_order_they_were_set() -> None:
    """A page's timer of no time is one of a millisecond.

    So was it to the WebKit of the era, and on an iPhone of iOS 9 (tools/devprobe, fw_web_timers): one of 1 and
    then one of 0 go off in that order. Today's lets the one of 0 go first. An SDK's page sets one of 1 to go to an
    address the app is listening for, and one of 0 that writes the page and goes to a second. Written first, the
    second came with the first, and WebKit goes to one of two at once: the app was not asked about the first,
    counted one less than the page did, and took nothing more from it, the page's own way back among it.
    """
    print("\na page's timers go off in the order they were set")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static NSString* const kIos32WebViewTimersSource =")
    from tests.checks.objc_standins import _catalyst_run
    error, said = _catalyst_run(_WEB_TIMERS_DRIVER.replace("//@@CUT@@", src[at:src.index(";\n", src.index("})();", at)) + 2]),
                                "web_timers")
    check("the script runs on a page", error, "")
    check("no time is a millisecond, any other is as it was, and all that is given and answered goes through",
          dict(said),
          {"nought": "w 1, answered 7", "none": "w 1, answered 7", "less": "w 1, answered 7",
           "half": "w 1, answered 7", "no number": "w 1, answered 7", "one": "w 1, answered 7",
           "twenty": "w 20, answered 7", "given": "w 1 a b, answered 7", "every": "every w 1, answered 8",
           "a word": "w 30, answered 7"})
    check("it is put in before the page's own scripts, in every frame",
          "initWithSource:kIos32WebViewTimersSource\n"
          "           injectionTime:WKUserScriptInjectionTimeAtDocumentStart\n"
          "        forMainFrameOnly:NO]" in src, True)


_WEB_AGENT_DRIVER = r"""// Written by tests/checks/objc_classes.py, check_a_page_is_told_of_the_guests_device: the script and the
// words cut from the bridge, on a page of this Mac's own WebKit.
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <algorithm>
#include <cstring>
#include <string>
static const char* g_screen = nullptr;
static const char* g_version = nullptr;
static bool g_pad = false;
namespace ios32 {
const char* screenOverride() { return g_screen; }
const char* systemVersionOverride() { return g_version; }
bool guestIsPad() { return g_pad; }
struct GuestRelease { const char* version; const char* build; const char* darwin; const char* kernel; };
//@@AGENT@@
}
//@@CUT@@
static NSString* g_registered = nil;
static NSString* Ios32RegisteredUserAgent() { return g_registered; }
@interface View : NSObject {
    NSString* _agent;
}
@end
@implementation View
//@@VIEW@@
@end
@interface Page : NSObject <WKNavigationDelegate>
@property(nonatomic) int loaded;
@end
@implementation Page
- (void)webView:(WKWebView*)web didFinishNavigation:(WKNavigation*)navigation { ++self.loaded; }
@end
static void until(BOOL (^there)(void)) {
    NSDate* const end = [NSDate dateWithTimeIntervalSinceNow:40];
    while (!there() && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}
static NSString* ask(WKWebView* web, NSString* script) {
    __block NSString* answer = nil;
    __block BOOL back = NO;
    NSString* const whole = [NSString stringWithFormat:@"(function(){try{return String(%@);}catch(e){return 'raises '+e;}})()", script];
    [web evaluateJavaScript:whole completionHandler:^(id value, NSError* error) {
        answer = [[NSString stringWithFormat:@"%@", error ? (id)error.localizedDescription : value] retain];
        back = YES;
    }];
    until(^{ return back; });
    return answer ?: @"nothing came back";
}
static NSString* const kPage =
    @"<!DOCTYPE html><html><head><style>i{width:1px;height:1px;display:block}"
    @"@media (device-width:320px){#a{width:2px}}@media only screen and (max-device-width:480px){#b{width:2px}}"
    @"@media (min-device-width:768px){#c{width:2px}}@media (-webkit-min-device-pixel-ratio:3){#d{width:2px}}"
    @"@media (device-aspect-ratio:40/71){#e{width:2px}}@media (-webkit-device-pixel-ratio:2) and (min-width:1px){#f{width:2px}}"
    @"@media not all and (device-width:320px){#k{width:2px}}@media (min-device-width:20em){#l{width:2px}}"
    @"@media (-webkit-min-device-pixel-ratio:1.5){#m{width:2px}}@media (min-resolution:1dppx){#n{width:2px}}"
    @"</style><style media='(max-device-width:320px)'>#g{width:2px}</style><style media='(min-device-width:321px)'>#h{width:2px}</style>"
    @"</head><body><i id=a></i><i id=b></i><i id=c></i><i id=d></i><i id=e></i><i id=f></i><i id=g></i><i id=h></i><i id=j></i>"
    @"<i id=k></i><i id=l></i><i id=m></i><i id=n></i><p id=p>a</p><ul id=u><li>1</li></ul></body></html>";
static NSString* const kReached =
    @"['a','b','c','d','e','f','g','h','j','k','l','m','n'].filter(function(n){return document.getElementById(n).offsetWidth==2;}).join(' ')";
int main() {
    @autoreleasepool {
        dlopen("/System/iOSSupport/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW);
        const struct { const char* name; const char* screen; const char* version; bool pad; } guests[] = {
            {"a phone", "320x568@2", "9.3.5", false}, {"a pad", "768x1024@1", "9.3.5", true}, {"no screen told", nullptr, nullptr, false}};
        for (const auto& g : guests) {
            g_screen = g.screen; g_version = g.version; g_pad = g.pad;
            WKWebViewConfiguration* const cfg = [[objc_getClass("WKWebViewConfiguration") alloc] init];
            [cfg.userContentController addUserScript:[[objc_getClass("WKUserScript") alloc]
                initWithSource:Ios32WebViewEraSource() injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]];
            WKWebView* const web = [[objc_getClass("WKWebView") alloc] initWithFrame:CGRectMake(0, 0, 400, 300) configuration:cfg];
            Page* const page = [Page new];
            web.navigationDelegate = page;
            [web loadHTMLString:kPage baseURL:nil];
            until(^{ return (BOOL)(page.loaded > 0); });
            const auto say = [&](const char* what, NSString* script) {
                printf("%s, %s: %s\n", g.name, what, ask(web, script).UTF8String);
            };
            say("device", @"[navigator.platform,screen.width,screen.height,screen.availWidth,screen.availHeight,devicePixelRatio].join(' ')");
            say("styles", kReached);
            if (!g.screen) continue;
            say("asked", @"['(device-width: 320px)','(min-device-width:768px) and (min-width:1px)','(min-width:1px)'].map(function(q){return matchMedia(q).matches;}).join(' ')");
            if (g.pad) continue;
            say("language", @"navigator.language == navigator.language.toLowerCase()");
            say("later", @"(document.head.appendChild(document.createElement('style')).textContent='@media (max-device-width:320px){#j{width:2px}}',1)");
            until(^{ return (BOOL)([ask(web, kReached) containsString:@"j"]); });
            say("then", kReached);
            say("names", @"['WebKitTransitionEvent','WebKitAnimationEvent','webkitAudioContext','applicationCache'].filter(function(n){return n in window;}).length+' '+[document.width,document.height].join(' ')");
            say("sound", @"(function(){var a=new webkitAudioContext(),s=a.createBufferSource();return [a.createGainNode,a.createDelayNode,a.createJavaScriptNode,s.noteOn,s.noteOff,s.noteGrainOn,a.createOscillator().noteOn].every(function(f){return typeof f=='function';});})()");
            say("cache", @"(function(){var c=applicationCache;c.addEventListener('cached',function(){},false);try{c.update();return 'updates';}catch(e){return c.status+' '+c.UPDATEREADY+' '+e.name;}})()");
            // What each change sends, and that a listener's own change sends nothing more.
            ask(web, @"(function(){window.H=[];window.K=0;['DOMSubtreeModified','DOMNodeInserted','DOMNodeRemoved','DOMCharacterDataModified'].forEach(function(n){"
                     @"document.addEventListener(n,function(e){H.push(n.substr(3)+'@'+e.target.nodeName);document.body.setAttribute('heard',++K);},false);});})()");
            const struct { const char* name; NSString* script; } changes[] = {
                {"append", @"u.appendChild(document.createElement('li'))"}, {"data", @"p.firstChild.data='b'"}, {"text", @"p.textContent='c'"},
                {"html", @"u.innerHTML='<li>2</li><li>3</li>'"}, {"remove", @"u.removeChild(u.firstChild)"}, {"attribute", @"u.setAttribute('x','1')"},
                {"same", @"u.setAttribute('x','1')"}, {"class", @"u.className='y'"}, {"style", @"u.style.color='red'"},
                {"loose", @"document.createElement('div').appendChild(document.createElement('b'))"}, {"move", @"document.body.appendChild(p)"}};
            for (const auto& c : changes) {
                ask(web, [NSString stringWithFormat:@"(H=[],%@)", c.script]);
                say(c.name, @"H.join(' ')||'nothing'");
            }
        }
        g_version = "9.3.5"; g_pad = true;
        View* const made = [View new], *const later = [View new];
        const auto tells = [](const char* what, NSString* said) { printf("%s: %s\n", what, said ? said.UTF8String : "nil"); };
        tells("a view's agent", [made ios32SaysOfTheDevice:@"navigator.userAgent"]);
        g_registered = @"mine";
        tells("...once one is registered", [made ios32Agent]);
        tells("...and a view's asked after", [later ios32SaysOfTheDevice:@"navigator.userAgent;"]);
        tells("...its version", [later ios32SaysOfTheDevice:@"navigator.appVersion"]);
        tells("the first's version", [made ios32SaysOfTheDevice:@"navigator.appVersion"]);
        tells("the device", [made ios32SaysOfTheDevice:@"navigator.platform;"]);
        tells("the title", [made ios32SaysOfTheDevice:@"document.title"]);
        tells("the vendor", [made ios32SaysOfTheDevice:@"navigator.vendor"]);
        NSMutableURLRequest* const request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"http://example.com/"]];
        [request setValue:@"the request's" forHTTPHeaderField:@"User-Agent"];
        tells("a request with one", [[later ios32RequestAsUIWebViewSentIt:request] valueForHTTPHeaderField:@"User-Agent"]);
        printf("agent of a phone: %s\n", ios32::webUserAgentFor("9.0.2", "27.0", false).c_str());
        printf("agent of a pad: %s\n", ios32::webUserAgentFor("9.3.5", "27.0", true).c_str());
        printf("agent of the host's 16.7: %s\n", ios32::webUserAgentFor(nullptr, "16.7.16", false).c_str());
        printf("agent of the host's 27: %s\n", ios32::webUserAgentFor(nullptr, "27.0.1", false).c_str());
    }
    return 0;
}
"""


@tier("mac")
def check_a_page_is_told_of_the_guests_device() -> None:
    """A page is told of the device the guest is told, and finds what UIWebView's pages found.

    Measured on an iPhone 5 with iOS 9 (tools/devprobe, fw_web_agent). A page of an iPad's app was told it was in
    an iPhone with a system of today's, whose two figures a page looking for one took no version from; its screen
    was the host's, and so were the style sheets chosen for it; on an iPad WebKit says it is a Mac. An app that
    registered a user agent of its own was not heard. And today's WebKit no longer tells a page of a change to its
    document, which a scroller of the era waited for to measure itself again, nor has names one looked for first.
    """
    print("\na page is told of the guest's device")
    web = read_source("core/src/bridge/objc_bridge/standins_webview.mm")
    rules = read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")
    script = web[web.index("static NSDictionary* Ios32PageIsTold() {"):web.index("// UIKit's own word for a button")]
    view = web[web.index("- (NSString*)ios32Agent {"):web.index("// A load WebKit will not start; see -loadRequest:.")]
    agent = rules[rules.index("const GuestRelease* guestReleaseFor(const char* version) {"):]
    agent = agent[:agent.index("\n}\n", agent.index("std::string webUserAgentFor(")) + 3]
    agent = agent.replace("const GuestRelease* guestRelease() { return guestReleaseFor(systemVersionOverride()); }\n", "")
    from tests.checks.objc_standins import _catalyst_run
    error, lines = _catalyst_run(_WEB_AGENT_DRIVER.replace("//@@AGENT@@", agent).replace("//@@CUT@@", script)
                                 .replace("//@@VIEW@@", view), "web_agent")
    said = dict(lines)
    check("the script runs on a page", error, "")
    check("the device and its screen are the guest's, or the host's where it is told no other",
          (said.get("a phone, device"), said.get("a pad, device"), said.get("no screen told, device", "")[:7]),
          ("iPhone 320 568 320 568 2", "iPad 768 1024 768 1024 1", "iPhone "))
    check("...and so are the styles for one, a sheet put in later among them, and what matchMedia answers",
          (said.get("a phone, styles"), said.get("a phone, then"), said.get("a pad, styles"),
           said.get("a phone, asked"), said.get("a pad, asked")),
          ("a b e f g l m", "a b e f g j l m", "c h k l", "true false true", "false true true"))
    check("the names the era's WebKit had are there, and work",
          [said.get(f"a phone, {what}") for what in ("names", "sound", "cache", "language")],
          ["4 400 300", "true", "0 4 InvalidStateError", "true"])
    # As the iPhone 5 said it, letter for letter; a listener's own change sent nothing more.
    check("a change to the document is told of",
          {what: said.get(f"a phone, {what}") for what in
           ("append", "data", "text", "html", "remove", "attribute", "same", "class", "style", "loose", "move")},
          {"append": "NodeInserted@LI SubtreeModified@UL", "data": "CharacterDataModified@#text SubtreeModified@#text",
           "text": "NodeRemoved@#text SubtreeModified@P NodeInserted@#text SubtreeModified@P",
           "html": "NodeRemoved@LI NodeRemoved@LI SubtreeModified@UL NodeInserted@LI NodeInserted@LI SubtreeModified@UL",
           "remove": "NodeRemoved@LI SubtreeModified@UL", "attribute": "SubtreeModified@UL", "same": "nothing",
           "class": "SubtreeModified@UL", "style": "nothing", "loose": "nothing",
           "move": "NodeRemoved@P SubtreeModified@BODY NodeInserted@P SubtreeModified@BODY"})
    pad = "Mozilla/5.0 (iPad; CPU OS 9_3_5 like Mac OS X) AppleWebKit/601.1.46 (KHTML, like Gecko) Mobile/13G36"
    today = "Mozilla/5.0 (iPhone; CPU iPhone OS {} like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
    check("the user agent is UIWebView's for the version told, and today's for a guest told the host's",
          [said.get(f"agent of {who}") for who in ("a phone", "a pad", "the host's 16.7", "the host's 27")],
          ["Mozilla/5.0 (iPhone; CPU iPhone OS 9_0_2 like Mac OS X) AppleWebKit/601.1.46 (KHTML, like Gecko) Mobile/13A452",
           pad, today.format("16_7_16"), today.format("18_7")])
    check("a view asks for it once, and takes the one the guest has registered by then",
          [said.get(what) for what in ("a view's agent", "...once one is registered", "...and a view's asked after",
                                       "...its version", "the first's version", "a request with one")],
          [pad, pad, "mine", "mine", pad[8:], "mine"])
    check("...and answers what asks only of the device without a page",
          [said.get(what) for what in ("the device", "the title", "the vendor")], ["iPad", "nil", "nil"])
    build = web[web.index("- (WKWebView*)ios32WebPrimed:(BOOL)prime {"):]
    build = build[:build.index("\n}\n")]
    check("a page's view is made with all of it, and never as a Mac's",
          ("initWithSource:Ios32WebViewEraSource()\n"
           "           injectionTime:WKUserScriptInjectionTimeAtDocumentStart\n"
           "        forMainFrameOnly:NO]" in build,
           "cfg.defaultWebpagePreferences.preferredContentMode = WKContentModeMobile;" in build,
           "_web.customUserAgent = [self ios32Agent];" in build), (True, True, True))
    store = read_source("core/src/bridge/objc_bridge/standins_defaults_keychain.mm")
    check("...from what the guest registered, and not from what it set",
          '[its volatileDomainForName:NSRegistrationDomain][@"UserAgent"]' in store, True)


@tier("anywhere")
def check_a_web_view_that_does_not_scale_lays_out_at_its_width() -> None:
    """scalesPageToFit off lays a page out at the web view's own width.

    UIWebView's default, and what a nib that never mentions the key gets. It
    held the page at scale 1 and wrapped it at the view's width, so an app's
    help page of plain HTML read at full size. WKWebView lays a page with no
    viewport tag out 980 wide and shrinks it: an "about" page of plain HTML,
    a real UIWebView until nib web views became ours, came up a desktop page
    in miniature. What the script does to a page is run in
    check_a_page_is_as_wide_as_uiwebview_made_it.
    """
    print("\na web view that does not scale lays out at its width")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the scripts are installed either way, from the switch's value",
          "\n    Ios32FitPages(cfg.userContentController, _scalesPageToFit);\n" in src, True)
    setter = src[src.index("- (void)setScalesPageToFit:(BOOL)scales {"):]
    setter = setter[:setter.index("\n}\n")]
    check("...and turning it later replaces them and tells the page that is there",
          ("Ios32FitPages(_web.configuration.userContentController, scales);" in setter,
           "[_web evaluateJavaScript:Ios32WebViewFitSource(scales) completionHandler:nil];"
           in setter),
          (True, True))


@tier("anywhere")
def check_the_guest_gives_up_the_keyboard_at_its_end() -> None:
    """The guest's first responder resigns before its windows go.

    UIKit's keyboard scene delegate keeps the responder it pins input views
    for. A guest restarted while a text field is being edited leaves that field
    there, and the next launch's chrome window has UIKit pin input views for
    it, long since taken apart: objc_msgSend in -[UIKeyboardSceneDelegate
    _beginPinningInputViewsOnBehalfOfResponder:].
    """
    print("\nthe guest gives up the keyboard at its end")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::shutdown() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("shutdown resigns the first responder in each guest window before hiding them",
          (fn.index('quietly("first responder"') < fn.index('quietly("hiding"'),
           "host, @selector(isFirstResponder)))(r, @selector(isFirstResponder));" in fn,
           "host, @selector(setDelegate:)))(r, @selector(setDelegate:), nil);" in fn,
           "host, @selector(resignFirstResponder)))(r, @selector(resignFirstResponder));" in fn),
          (True, True, True, True))
    check("...and every text input in them lets go of its delegate, editing or not",
          ("classDescendsFrom((const void*)object_getClass(v), [UITextField class]) ||" in fn,
           "classDescendsFrom((const void*)object_getClass(v), [UISearchBar class])) {" in fn),
          (True, True))
    # Asked of every view and every view's controller, by -isFirstResponder;
    # the window is no longer asked for its responder by a method no header
    # has, which added only a responder that is neither.
    check("...every view's controller as well as the view, and not the window's own record",
          ('NSSelectorFromString(@"firstResponder")' in fn,
           "[UIViewController class]))\n                    resign(next);" in fn),
          (False, True))
    # And what the handles held of the keyboard itself is kept, never given
    # back: the keyboard is the process's. A session's table can hold a
    # _UIKeyboardStateManager UIKit no longer counts (2, both the table's) while
    # the keyboard still names it; given back, the next commit's key-command
    # walk asks the freed object for -inputDelegateManager.
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static bool isKeyboardMachinery(const void* cls) {")
    kb = src[i:src.index("\n}\n", i)]
    i = src.index("size_t ObjCBridge::releaseHandles() {")
    rel = src[i:i + 20000]
    check("...and the keyboard's own objects the handles held are kept, not given back",
          ('"UIKeyboard", "_UIKeyboard"' in kb, '"TUI",' in kb,
           "for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {" in kb,
           "if (isKeyboardMachinery(nativeClassOf(obj))) {\n            owedFor(obj);\n"
           "            ++keyboard_kept;\n            return;" in rel,
           rel.index("if (isKeyboardMachinery(nativeClassOf(obj))) {")
           < rel.index("const long give = referencesToGiveBack(")),
          (True,) * 5)


@tier("anywhere")
def check_the_crash_and_callback_diagnostics() -> None:
    """IOS32_CBSTACK prints a callback's host stack; a msgSend fault names its selector."""
    print("\nthe crash and callback diagnostics")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("IOS32_CBSTACK names the selectors whose callbacks print their host stack",
          ('getenv("IOS32_CBSTACK")' in src,
           'NSLog(@"ios32: callback -%s arrived from:\\n%@", t->selector.c_str(),' in src),
          (True, True))
    runtime = read_source("core/host/guest_runtime.mm")
    # What it prints, against what it printed before, is run in runtime.py's
    # check_a_fatal_signal_names_the_selector_it_names_before.
    check("...and a fault in objc_msgSend says what was asked, x1 copied out through the kernel",
          ('if (name && strstr(name, "objc_msgSend")) {' in runtime,
           "if (copySelectorName(static_cast<uintptr_t>(ss.__x[1]), sel, sizeof sel)) {" in runtime),
          (True, True))
    # The dead receiver of a crash after the stop, by what it was: the
    # teardown notes every object it lets go of with its class, publishes the
    # sorted table, and the handler looks x0 up in it without a lock.
    i = src.index("size_t ObjCBridge::tearDownGuestInstances() {")
    torn = src[i:i + 2400]
    i = src.index("auto giveBack = [&](void* obj, long table, size_t index) {")
    give = src[i:i + 900]
    i = src.index("const char* letGoClassOf(const void* obj, bool* corpse) {")
    look = src[i:src.index("\n}\n", i)]
    check("...and names the class x0 had when the last session let go of it",
          ("if (alive(p)) noteLetGo(p);" in torn,
           give.index("cfHeaderIsGone(obj)") < give.index("noteLetGo(obj);"),
           "ios32::publishLetGo();" in runtime,
           "std::atomic<const LetGo*> g_let_go{nullptr};" in src,
           "lock" not in look and "new " not in look and "push_back" not in look,
           "ios32::letGoClassOf(at, &corpse);" in runtime),
          (True,) * 6)
    # And any register's, x0 to x28, saying which were taken apart: a Swift
    # cast of a corpse to UIView ended the launcher after a session with
    # nothing to say which of the guest's views it had been.
    fn = src[src.index("size_t ObjCBridge::tearDownGuestInstances() {"):]
    fn = fn[:fn.index("\n}\n")]
    i = runtime.index("const void* named[29];")
    regs = runtime[i:i + 1600]
    i = src.index("void publishLetGo(bool adding) {")
    pub = src[i:src.index("\n}\n", i)]
    check("...and of every register x0-x28, saying which is a corpse and what it was",
          ("for (int i = 0; i <= 28 && lines < 8; ++i) {" in regs,
           "reinterpret_cast<const void*>(ss.__x[i]);" in regs,
           '"ios32:   x%d is a corpse that was a %.96s\\n"' in regs,
           "new " not in regs and "malloc" not in regs and "NSLog" not in regs,
           fn.index("memcpy(const_cast<void*>(p), &corpse, sizeof corpse);")
           < fn.index("noteLetGoCorpse(p);"),
           "if (corpses->count(e.obj)) e.corpse = true;" in pub,
           "if (corpse) *corpse = table[lo].corpse;" in look),
          (True,) * 7)


@tier("local")
def check_a_category_on_a_framework_class_is_put_back() -> None:
    """A framework method a guest category took over goes back at shutdown.

    A tweak's %hook was already put back; a plain category was not, on the
    reading that "nothing outside the guest sends a selector the guest
    invented". That is true of an invented selector and false of a taken-over
    one, and an app of this era takes over plenty: one writes a category on
    -[UITabBar sizeThatFits:], another on -[NSString containsString:], and both
    of those selectors are sent by UIKit, by Foundation and by whatever app
    runs next in the same process.

    Launched after such an app has run, another's tab bar comes up wrong -- its
    items shifted half a slot left, a title clipped at the screen edge --
    because UIKit is asking a dead session how big a tab bar should be.

    Only the first answer for a method is kept, and only for classes this app
    did not synthesise: the second answer is the session's own closure, which
    is the thing being undone.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    note = src[src.index("void ObjCBridge::noteDisplaced("):]
    note = note[:note.index("\n}\n")]
    check("a class this app made is not recorded",
          "classPrefix()" in note, True)
    check("...and a method already recorded is not recorded again",
          "return;" in note and "d.cls == cls && d.sel == sel" in note, True)

    down = src[src.index("void ObjCBridge::shutdown()"):]
    down = down[:down.index("\n// ")] if "\n// " in down else down
    check("shutdown puts back what a category displaced",
          "category_displaced_" in down and "method_setImplementation" in down,
          True)
    check("...and forgets them, so a relaunch records its own",
          "category_displaced_.clear()" in down, True)

    install = src[src.index("category %c[%s %s] displaces the host's own"):]
    install = install[:install.index("realm.imps[")]
    check("the install site records what it displaced",
          "noteDisplaced(" in install, True)
    reaim = src[src.index("// A category's trampoline may stand on a class no realm owns"):]
    reaim = reaim[:reaim.index("++trampolines_;")]
    check("...and so does the relaunch that re-aims it",
          "noteDisplaced(" in reaim, True)
    # And a method the class only inherited: added over -[NSArray firstObject]
    # on NSMutableArray, it took the framework's own sends, and after the
    # session UIScreen's asked a dead trampoline for its first screen. m32run
    # --protos asks inheritedForCategory about that pair.
    cat = src[src.index("void* inherited = inheritedForCategory((const void*)target, (const void*)sel);"):]
    cat = cat[:cat.index("realm.imps[")]
    check("...and what it stood over when the class only inherited it",
          ("} else if (inherited) {" in cat,
           "noteDisplaced((const void*)target, (const void*)sel, inherited);" in cat,
           cat.index("inheritedForCategory(") < cat.index("class_replaceMethod(target, sel")),
          (True, True, True))

    # The main nib is read when a delegate class is named as well: an app may
    # name its delegate class and keep a MainWindow.nib whose delegate and
    # window are the app's.
    uam = src[src.index('if (sym == "_UIApplicationMain") {'):]
    uam = uam[:uam.index("// Hand the process to UIKit under the guest's delegate class.")]
    named = uam[uam.index("if (embedded_) {"):]
    check("the main nib is read whether or not a delegate class is named",
          ("auto loadMainNib = [&](id* nib_delegate) -> bool {" in uam,
           "if (!loadMainNib(&from_nib)) return r;" in uam,
           "if (!loadMainNib(&nib_delegate)) {" in named and "r.error.clear();" in named,
           "launched_delegate_ = (void*)delegate;" in named),
          (True, True, True, True))

    # The idle pump runs the main queue's own due work even with no thread
    # alive and even while a thread wants the turn: a watchdog that pings
    # the main queue from a hosted thread crashes its app on purpose when two
    # pings go unanswered, on an untouched screen.
    idle = src[src.index("void ObjCBridge::idlePump() {"):]
    idle = idle[:idle.index("\n}\n")]
    check("the idle pump runs due main-queue work with no thread and with the turn wanted",
          ("const bool main_due = wanted && mainWorkDue();" in idle,
           "if (!audio_waiting && !main_due && wanted)" in idle,
           "if (!queued_blocks_.empty() || !host_work_.empty()) pumpThreads(false, main_too);" in idle),
          (True, True, True))

    # -[MPRemoteCommand addTarget:action:] raises for an action that answers
    # nothing, which is every action of the era. The action is registered as a
    # handler instead, and taken off the process-wide command centre when the
    # session ends.
    rc = src[src.index('strcmp(sel_name, "addTarget:action:") == 0 &&'):][:2600]
    down = src[src.index("void ObjCBridge::shutdown()"):]
    check("a remote command's void action is registered as a handler and removed at the end",
          ('sel_registerName("addTargetWithHandler:")' in rc,
           "remote_command_handlers_.push_back" in rc,
           'sel_registerName("removeTarget:")' in down and "remote_command_handlers_.clear();" in down),
          (True, True, True))

    # So is NSURLProtocol's class list: left in it, one session's interceptor is
    # asked about a request the next session makes before its own code has
    # registered anything. The guest's registrations are noted on the way past
    # -- the send itself still goes through -- and taken back when the session
    # ends.
    reg = src[src.index('(strcmp(sel_name, "registerClass:") == 0 ||'):]
    reg = reg[:reg.index("\n        }\n")]
    check("a guest's URL protocol classes are noted and unregistered at the end",
          ('objc_getClass("NSURLProtocol")' in reg,
           "url_protocols_.push_back(cls);" in reg and "url_protocols_.erase(it);" in reg,
           "result.handled" not in reg,
           "[NSURLProtocol unregisterClass:(Class)cls];" in down and "url_protocols_.clear();" in down),
          (True, True, True, True))

    # The appearance proxies are the process's: a guest sets a background image
    # and title attributes on UINavigationBar, and on a device that ended with
    # its process. The session records the guest's setters under an appearance
    # source of its own, set before any guest code runs, and takes everything
    # recorded under it back at the end, the source before it current again.
    ctor = src[src.index("ObjCBridge::ObjCBridge(GuestMemory& memory, const Loader& loader)"):]
    ctor = ctor[:ctor.index("\n}\n")]
    begin = src[src.index("void ObjCBridge::beginGuestAppearance() {"):]
    begin = begin[:begin.index("\n}\n")]
    end = src[src.index("void ObjCBridge::endGuestAppearance() {"):]
    end = end[:end.index("\n}\n")]
    dtor = src[src.index("ObjCBridge::~ObjCBridge() {"):]
    dtor = dtor[:dtor.index("\n}\n")]
    check("a guest's appearance customisations are recorded apart and taken back at the end",
          ("beginGuestAppearance();" in ctor and
               ctor.index("serial_ = ++sessions_made;") < ctor.index("beginGuestAppearance();") <
               ctor.index("g_bridge = this;"),
           'sel_registerName("_setCurrentAppearanceSource:")' in begin and
               "appearance_before_ = [" in begin and "appearance_source_ = [[NSString alloc]" in begin,
           end.index('sel_registerName("_removeInvocationsForSource:")') <
               end.index('sel_registerName("_setCurrentAppearanceSource:")') and
               "(id)appearance_before_);" in end,
           "endGuestAppearance();" in down, "endGuestAppearance();" in dtor),
          (True, True, True, True, True))

    # What is held is not counted, by UIKit's debugging print or by its own
    # tree. +recursiveDescription reads every recorded argument into an 8-byte
    # slot of its own frame, so a struct setter (WYPopoverBackgroundView
    # -setGlossShadowOffset:, a CGSize) wrote over the frame and the launcher
    # died at the end of every session. The tree is read through a method and
    # ivars no header has, and the count was only for the log, so the log no
    # longer says how many entries were taken back or are left.
    check("...nothing counted of what UIKit holds, by its debugging print or by its own tree",
          ('sel_registerName("recursiveDescription")' not in src,
           '"_appearanceInvocations"' not in src and '"_invocationSources"' not in src,
           "appearance entries" not in src),
          (True, True, True))

    # And the launcher's own UIApplication settings: a game's
    # -setIdleTimerDisabled:YES went to the launcher's application and stayed
    # after the game had gone. Noted before the guest runs, put back at the end.
    note = src[src.index("void ObjCBridge::noteLauncherSettings() {"):]
    note = note[:note.index("\n}\n")]
    back = src[src.index("void ObjCBridge::restoreLauncherSettings() {"):]
    back = back[:back.index("\n}\n")]
    check("the launcher's idle timer is noted before the guest and put back after",
          ("launcher_idle_timer_disabled_ = app.idleTimerDisabled;" in note,
           "app.idleTimerDisabled = launcher_idle_timer_disabled_;" in back,
           "noteLauncherSettings();" in ctor and
               ctor.index("noteLauncherSettings();") < ctor.index("g_bridge = this;"),
           "restoreLauncherSettings();" in down),
          (True, True, True, True))

    # The references a session gives back are bounded: unbounded, a stop can sit
    # in releaseHandles for as long as anyone waits for it. A sentinel count is
    # not given anything.
    give = src[src.index("static long referencesToGiveBack("):]
    give = give[:give.index("\n}\n")]
    rel = src[src.index("size_t ObjCBridge::releaseHandles() {"):]
    rel = rel[:rel.index("\n}\n")]
    check("a session's give-back is bounded and skips sentinel counts",
          ("if (count >= (1L << 30)) return 0;" in give,
           "constexpr long kMostGivenBack = 100000;" in rel,
           "for (long n = 0; n < paid; ++n) {" in rel and "out_of_time = true;" in rel),
          (True, True, True))
    check("...and the whole give-back stops after two seconds and says why",
          ("CFAbsoluteTimeGetCurrent() - began > 2.0" in rel,
           "the handle table had %zu slots for %zu objects" in rel,
           'boundedGiveBack(shelled, 2, "shelled objects");' in rel,
           'boundedGiveBack(literals, 1, "constant strings");' in rel),
          (True, True, True, True))
    # But no bound ends a call that never returns: a dead NSCFTimer kept its
    # isa, lost its CF header, and CFGetRetainCount and its -retainCount
    # called each other for ever. A bridged class's header is read first.
    gone = src[src.index("static bool cfHeaderIsGone(const void* obj) {"):]
    gone = gone[:gone.index("\n}\n")]
    check("...and a bridged object whose CF header is gone is not asked its count",
          ("class_getMethodImplementation((Class)cls, @selector(retainCount)) == plain" in gone,
           "return info == 0;" in gone,
           rel.index("if (cfHeaderIsGone(obj)) {")
           < rel.index("const long give = referencesToGiveBack(")),
          (True, True, True))
    # An ad view can go to -subviews with its array freed. UIView's own object
    # ivars are read first, without a message. A dead one is let go of (emptied,
    # never released), and then the view is taken apart as any other is: left
    # whole, its subviews go on naming its recycled block, and a navigation bar
    # walks into it after the stop.
    detach = src[src.index("static void detachGuestViewForTeardown(id self) {"):]
    detach = detach[:detach.index("\n}\n")]
    dead = src[src.index("static bool viewStorageIsDead(id self, const char** which) {"):]
    dead = dead[:dead.index("\n}\n")]
    check("a guest view whose UIView storage is dead lets go of the dead slot first",
          ('class_copyIvarList(objc_getClass("UIView"), &n);' in dead,
           "if (!isNativeObject(held) || cfHeaderIsGone(held)) {" in dead,
           detach.index("for (int cleared = 0; viewStorageIsDead(self, &dead); ++cleared) {")
           < detach.index("[[(id)self subviews] copy]"),
           "memcpy(reinterpret_cast<uint8_t*>(self) + ivar_getOffset(slot), &none, sizeof none);"
           in detach),
          (True, True, True, True))
    # A kept WKWebView is closed: its content process goes on committing layer
    # trees into the kept tree, which takes the launcher down after the stop.
    check("a kept web view has its page closed",
          ('static SEL const close = sel_registerName("_close");' in src,
           "closed the page of a kept WKWebView" in src),
          (True, True))
    check("...but a view whose layer is dead is still left as it is",
          'if (strcmp(dead, "_layer") == 0 || !slot || cleared >= 8) {' in detach, True)
    # A view can have an NSArray behind _layer, and -subviews asks it.
    check("...nor one whose layer is no longer a layer",
          ('strcmp(slot.name, "_layer") == 0' in dead,
           "!classDescendsFrom(nativeClassOf(held), layer_class)" in dead),
          (True, True))
    # "guest re-entry too deep" is a count; who holds the slices is said.
    cg = src[src.index("bool ObjCBridge::beginGuestCalls(GuestCalls& c) {"):]
    cg = cg[:cg.index("Interpreter& nested = c.nested_.emplace(*img_, memory_, loader_);")]
    claim = src[src.index("int ObjCBridge::claimCallSlot() {"):]
    claim = claim[:claim.index("\n}\n")]
    pick = src[src.index("int ObjCBridge::pickCallSlot(uint64_t held, bool main, int deepest) {"):]
    pick = pick[:pick.index("\n}\n")]
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("sixty-four slices, the main thread's from the top and others' from the bottom",
          ("constexpr uint32_t kCallStackDepth = 64;" in hdr,
           "uint64_t call_slots_ = 0;" in hdr,
           "for (int i = 0; i <= last; ++i) {" in pick,
           "for (int i = std::min(last, depth - 1 - room); i >= kMainReserve; --i) {" in pick,
           "1u << " in claim + pick),
          (True, True, True, True, False))
    # And a worker's nested call goes under its outer one, as a deeper frame
    # does on a device. Counting down from the far end put it above: a collector
    # that scans its thread from sp up to a local of the thread's entry method
    # finds that base below its sp, and reads up the rest of the mapping.
    check("a worker's nested call takes a slice below its own deepest",
          ("slot_use_[i].thread == tid" in claim,
           "const int slot = pickCallSlot(call_slots_, main, deepest);" in claim,
           "for (int i = deepest + 1; i < depth; ++i) {" in pick,
           "for (int room = kWorkerNestRoom; room >= 0; --room) {" in pick),
          (True, True, True, True))
    # And keeps room under its outer one for what it nests. With one slice of
    # room a KrollContext thread, seven deep, goes back to the far end from its
    # third level on -- above its caller -- and TiCore collects from there and
    # frees the bytecode of the script running below.
    out = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--callslices"],
                         capture_output=True, text=True).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    check("each nested call stands below the last, for a worker eight deep, two workers "
          "and the main thread",
          tuple(field(out, re.escape(w) + r": [0-9 ]+\(([a-zA-Z ]+)\)", str)
                for w in ("a worker nesting eight deep", "worker one, four deep",
                          "worker two, four deep after it", "the main thread, three deep")),
          ("each below the last",) * 4)
    # The lowest slices are the main thread's alone. Every thread's call into
    # the guest draws on the one pool, and a guest that gave an operation queue
    # more blocks than there are slices, each parked on a wait of its own, left
    # the main thread none: its display link and the main-queue blocks those
    # operations waited for were refused for the rest of the run.
    check("the main thread nests eight deep after every outer call the others can make",
          (field(out, r"outer calls from other threads until none is left: (\d+)"),
           field(out, r"the main thread after them, eight deep: ([0-9 ]+) \(", str),
           field(out, r"the main thread after them, eight deep: [0-9 ]+\(([a-zA-Z ]+)\)", str)),
          (55, "0 1 2 3 4 5 6 7", "each below the last"))
    check("...and a worker's outer call stops above that reserve",
          ("static constexpr int kMainReserve = 8;" in (
              hdr),), (True,))
    # And the call that finds no slice waits for one instead of being dropped:
    # sixty threads each make one call that waits with the turn given up,
    # fifty-five get a slice, and the other five run when those return.
    check("a call from another thread that finds no slice waits for one and runs",
          (field(out, r"60 threads, one waiting call each: (\d+) completed, \d+ refused", int),
           field(out, r"60 threads, one waiting call each: \d+ completed, (\d+) refused", int),
           field(out, r"calls that waited for a slice: (\w+)", str),
           "guest re-entry too deep" in out),
          (60, 0, "some", False))
    check("...giving back the turn and the section while it waits, for a minute at most",
          ("slot = waitForCallSlot(addr);" in cg,
           "const LentTurn lent = lendGuestTurn();" in src[src.index(
               "int ObjCBridge::waitForCallSlot(uint32_t addr) {"):][:3000],
           "static constexpr double kCallSlotWait = 60.0;" in (
               hdr)),
          (True, True, True))
    # A handle reads as a positive int, as a pointer did on the phone: code of
    # the era tests a CFReadStreamRef `>= 0`.
    check("object handles sit below 0x80000000, between the two heaps",
          ("constexpr uint32_t kHandleBase = 0x4C000000u;" in hdr,
           "kHandleBase + kHandleLimit * kHandleStride <= 0x80000000u" in hdr,
           "if (isa && !isHandle(isa)) {" in src),
          (True, True, True))
    # argv[0] is the executable's path: a guest's main() may cut its directory
    # off with strrchr(argv[0], '/').
    rt0 = read_source("core/host/guest_runtime.mm")
    check("the guest's argv[0] is its executable's path, and its environment is empty",
          ("s->memory->write<uint32_t>(kInitialSp + 4, argv0);" in rt0,
           "argv0 = s->bridge->guestCString(path.c_str());" in rt0,
           "s->memory->write<uint32_t>(kInitialSp + 12, 0);" in rt0),
          (True, True, True))
    # A guest may read UIApplication's status bar by key, which raises now.
    check("UIApplication's status bar by key is a stand-in with no items",
          ('[key isEqualToString:@"statusBar"]' in src,
           "@interface Ios32StatusBarStandIn : UIView" in src,
           '"valueForKey:",' in src),
          (True, True, True))
    # The compiler's integer helpers are answered in the interpreter's loop,
    # with the bridge's own answers for a zero divisor.
    interpreter_src = read_source("core/src/interpreter.cpp")
    check("the integer helpers are answered inside the interpreter's loop",
          ('{"___umoddi3", FastImport::UModDi}' in src,
           "cpu_.r[0] = y == 0 ? 0 : (op == FastImport::UDivSi ? x / y : x % y);" in interpreter_src,
           "if (y == -1 && x == INT32_MIN) v = op == FastImport::DivSi ? INT32_MIN : 0;" in interpreter_src),
          (True, True, True))
    # And the floating-point ones, both spellings, with the host's instruction
    # for the device's helper as LibcBridge has it (vfp_op): an Adobe AIR guest
    # takes a million and a half a second, and through the long way draws less
    # than a frame a second.
    check("the floating-point helpers are answered inside the loop as well",
          ('{"___muldf3vfp", FastImport::MulDf}' in src,
           "if (floatCompareFor(sym.c_str(), &kind, &vfp, &single)) {" in src,
           '{"___floatundidf", FastImport::FloatUnDiDf}' in src,
           "if (sym.size() < 8 || sym.compare(0, 3, \"___\") != 0) continue;" in src,
           "case FastImport::AddSf: putf(vfp_op::add(f32(0), f32(1))); break;" in interpreter_src,
           "case FastImport::FixSfSi: cpu_.r[0] = static_cast<uint32_t>(vfp_op::fix(f32(0))); break;"
           in interpreter_src),
          (True, True, True, True, True, True))
    # JSONKit makes its collections with calloc and object_setClass.
    setc = src[src.index('if (sym == "_object_setClass") {'):]
    setc = setc[:setc.index("r.handled = true;")]
    check("object_setClass on zeroed guest bytes constructs the instance there",
          ("obj = objc_constructInstance(cls, memory_.host(cpu.r[0]));" in setc,
           "memory_.read<uint32_t>(cpu.r[0]) == 0 &&" in setc),
          (True, True))
    # A guest asking UIApplication for its delegate before its own is known
    # is told nil, never the launcher's SwiftUI AppDelegate.
    check("UIApplication's delegate is the guest's, or nil before there is one",
          "returnToGuest(interpreter, launched_delegate_ ? handleFor(launched_delegate_) : 0u);" in src,
          True)
    # [[NSCharacterSet alloc] init] then addCharactersInRange: -- a guest's JSON
    # writer does it, and today's Foundation traps on it.
    check("NSCharacterSet itself is allocated as NSMutableCharacterSet",
          ('if (is("alloc") || is("allocWithZone:")) c.flags |= CachedSel::kAllocCall;' in src,
           "if ((Class)receiver == charset && mutable_charset) receiver = (id)mutable_charset;" in src),
          (True, True))
    # A freed host object's isa is malloc's link, and uikitOwnsLifetime walked
    # one. Its class is checked first, and the ARC retain and release of an
    # object whose class is not one count nothing.
    owns = src[src.index("bool ObjCBridge::uikitOwnsLifetime(const void* obj) const {"):]
    owns = owns[:owns.index("\n}\n")]
    check("a dead host object is not walked or counted",
          ("if (!c || !isRegisteredClass((const void*)c)) return false;" in owns,
           "!isRegisteredClass((const void*)object_getClass(obj))) {" in src),
          (True, True))
    # An exchange that gives a guest method a framework's body withdraws the
    # entry, and the walk of the guest's own lists honours that.
    check("a method exchanged away from the guest is not found again by walking",
          ("guest_imps_withdrawn_.insert(key);" in src,
           "if (guest_imps_.count(k) != 0 || guest_imps_withdrawn_.count(k) != 0) known_at = c;"
           in src,
           "if (guest_imps_withdrawn_.count({(const void*)c, (const void*)sel})) {" in src),
          (True, True, True))
    # After the guest has died, a framework calling its exchanged hook gets the
    # framework's own body from the other side of the exchange.
    check("a dead guest's exchanged hook answers with the framework's body",
          ("return exchangedOriginal(receiver, (const void*)sel);" in src,
           "if (orig && !isGuestCode(orig)) return (void*)orig;" in src),
          (True, True))
    # A worker's UI call while the main context waits on that worker: a guest
    # snapshots its view from a job thread Unity's main loop waits on.
    pd = src[src.index("void ObjCBridge::pumpDuringGuestWait() {"):]
    pd = pd[:pd.index("\n}\n")]
    check("the main context runs a worker's UI hop while it waits on the guest",
          ("if (!current_thread_ && !shut_down_) runPendingMainHops();" in pd,
           "main_hops_.push_back({hop, (void*)[work copy]});" in src),
          (True, True))
    # ...and at an offer of the turn mid-callback, which is where the main
    # context is when it is not waiting at all. A game shows "Loading..." from a
    # thread of its own and hides it on the main thread when the level is in;
    # the show waited for the run loop, arrived after the hide, and the notice
    # stayed over the game. Only with no guest mutex held (the depth-zero
    # branch), and after the bridge's section is given back: the guard is
    # declared before the section, so it is destroyed after it.
    offer = src[src.index("bool ObjCBridge::offerGuestTurn(bool pump) {"):]
    offer = offer[:offer.index("\n}\n")]
    zero = offer[offer.index("if (depth == 0) {"):offer.index("} else if (!current_thread_ && pthread_main_np() &&")]
    check("...and at a mid-callback offer, with no guest mutex held and outside the section",
          ("if (due) bridge->runPendingMainHops();" in offer,
           "if (!current_thread_ && pthread_main_np() && !shut_down_) hops_afterwards.due = true;" in zero,
           offer.index("} hops_afterwards{this};") < offer.index("BridgeSection section(*this);"),
           zero.index("hops_afterwards.due = true;") < zero.index("handed = handOverGuestTurn(false);")),
          (True, True, True, True))
    # ...and which send it was in the middle of.
    check("a fatal signal names the send in progress, restored as sends unwind",
          ("in a send of %s to %#x (%p)" in read_source("core/host/guest_runtime.mm"),
           "} send_crumb{g_send_selector, g_send_word, g_send_object};" in src),
          (True, True))
    # A framework calling a framework class method the guest exchanged gets
    # the framework's body; the guest's own calls keep reaching the hook.
    tc = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tc = tc[:tc.index("    // A parent chain that comes back to a controller it has already named.")]
    check("a host call into a guest's exchanged class-method hook is the framework's own",
          ("object_isClass(self_obj) && !b->isSynthesisedClass((const void*)self_obj)" in tc,
           "if (void* orig = b->exchangedOriginal((const void*)self_obj," in tc),
          (True, True))
    # RegexKitLite asserts its OSSpinLock's word is non-zero once taken.
    check("OSSpinLock's word is non-zero while held and zero once let go",
          ('const uint8_t kind = sym == "_OSSpinLockLock"     ? 1' in src,
           "if (spin == 1 || (spin == 2 && c.r[0] != 0)) {" in src,
           "if (!m || m->owner.load(std::memory_order_acquire) == 0) memory_.write<uint32_t>(word, 0);" in src),
          (True, True, True))
    # A raise from a send's hand-written path is offered to the guest and
    # otherwise fails the send, rather than leaving the bridge.
    ms = src[src.index("BridgeResult ObjCBridge::msgSend(Interpreter& interpreter, bool super, bool stret,"):]
    ms = ms[:ms.index("\n}\n")]
    check("a raise inside a send is the guest's to catch, or a failed send",
          ("r = msgSendBody(interpreter, super, stret, super2, cs);" in ms,
           "} @catch (NSException* e) {" in ms,
           "libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this, &why)" in ms),
          (True, True, True))
    # A host crash under a guest call says where the guest was.
    rt = read_source("core/host/guest_runtime.mm")
    check("a fatal signal names the guest's return address and frames",
          ("ios32::ObjCBridge::signalGuestWhere(where, sizeof where)" in rt,
           "size_t ObjCBridge::signalGuestWhere(char* out, size_t cap) {" in src),
          (True, True))
    stop = src[src.index("void ObjCBridge::stopHostedThreads() {"):]
    stop = stop[:stop.index("\n}\n")]
    check("the hosted threads' join is bounded, and one inside a host call is detached",
          ("const CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 3.0;" in stop,
           "if (t.exited.load(std::memory_order_acquire)) {" in stop,
           "t.host.detach();" in stop),
          (True, True, True))
    check("a call refused a slice says who holds them all",
          ("no call slice left for a call into %#x; held by:" in cg,
           "if (slots_full_said_ < 3) {" in cg),
          (True, True))
    # A guest asks the movie player its natural size in the load-state observer;
    # the rest of the 6.0 header came with it.
    mp = src[src.index("@implementation Ios32MoviePlayer"):]
    mp = mp[:mp.index("@end")]
    check("the movie player answers the whole 6.0 header",
          tuple(f"- ({t}){sel}" in mp for t, sel in (
              ("CGSize", "naturalSize"), ("BOOL", "readyForDisplay"),
              ("NSTimeInterval", "endPlaybackTime"), ("float", "currentPlaybackRate"),
              ("void", "beginSeekingForward"), ("void", "endSeeking"),
              ("BOOL", "allowsAirPlay"), ("UIView*", "backgroundView"),
              ("void", "cancelAllThumbnailImageRequests"), ("NSInteger", "movieMediaTypes"))) +
          ('"MPMovieNaturalSizeAvailableNotification"' in mp,),
          (True,) * 11)

    # A seed store an old Core Data wrote, whose hashes today's no longer
    # agrees with, which is error 134100 and an abort. Opened with
    # NSIgnorePersistentStoreVersioningOption put into the guest's options.
    cd = src[src.index("void* ObjCBridge::seedStoreOptions("):]
    cd = cd[:cd.index("\n}\n")]
    check("an old framework's store with drifted hashes is opened without comparing them",
          ('@"NSIgnorePersistentStoreVersioningOption"' in cd,
           "framework <= 0 || framework >= 500" in cd,
           '"isConfiguration:compatibleWithStoreMetadata:"' in cd),
          (True, True, True))

    # The guest thread bound is not tighter than a phone's: a game whose
    # seventeenth pthread_create comes back EAGAIN faults on its first frame.
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("sixty-four guest threads may be live at once",
          "static constexpr size_t kMaxGuestThreads = 64;" in hdr, True)

    # A stack block sent -copy is copied before anything asks whether it is an
    # object: the guest's __NSConcreteStackBlock cell is a guest-heap word
    # messageable() refuses, and FBRequestMetadata's `[handler copy]` ends a
    # launch as "guest bytes".
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    body = body[:body.index("\n}\n")]
    check("a stack block's -copy is answered ahead of every messageable()",
          body.index("blockCopyForGuest(recv_handle, &copy)") < body.index("messageable(receiver)"),
          True)

    # A hosted thread's -[NSCondition wait] is waited in passes, so that the
    # session's stop can end it: with a thread sitting in one, stopHostedThreads
    # joined it for ever.
    cw = src[src.index("bool ObjCBridge::waitGuestCondition("):]
    cw = cw[:cw.index("\n}\n")]
    check("a guest thread's condition wait is waited in passes the stop can end",
          ("[receiver isKindOfClass:[NSCondition class]]" in cw,
           "guest_loops_stopped_.load(std::memory_order_acquire)" in cw,
           "pthread_main_np()" in cw,
           "!waitGuestCondition((__bridge void*)receiver" in src),
          (True, True, True, True))

    # A category's resolver on a framework class is libobjc's hook, called on
    # any thread from inside lookup: one called from PlugInKit's queue deadlocks
    # the launch. It is left off, before any trampoline is made for it.
    skip = src[src.index("// Except a resolver on a framework class."):]
    skip = skip[:skip.index("auto* t = new Trampoline();")]
    check("a category's resolver is not attached to a framework class",
          ('name == "resolveInstanceMethod:" || name == "resolveClassMethod:"' in skip,
           "!isSynthesisedClass((const void*)cls)" in skip,
           "category && class_methods" in skip, skip.rstrip().endswith("}")),
          (True, True, True, True))
    # Nor a category's -hash or -isEqual: on one: a declined call is answered
    # by the method it displaced, so an object would hash two ways. A guest's
    # -[NSObject hash] rotates a handle one moment and the host a pointer the
    # next, and UIKit's text layout finds nil in a table it has just filled.
    ident = src[src.index("// Nor the identity of a framework class's instances."):]
    ident = ident[:ident.index("auto* t = new Trampoline();")]
    check("a category's -hash and -isEqual: are not attached to a framework class",
          ('(name == "hash" || name == "isEqual:")' in ident,
           "category && !class_methods" in ident,
           "!isSynthesisedClass((const void*)cls)" in ident,
           "continue;" in ident),
          (True, True, True, True))
    # A guest block passed where the encoding says only `id`, whose own bytes
    # the host cannot retain because the stack block cell is a guest-heap
    # word: the wrapper goes instead, and comes back out as the guest's block.
    # Everyplay keeps its handlers with -setValue:forKey:, and the dictionary's
    # objc_retain took the launcher down.
    marshal = src[src.index("            bool an_object =\n"):]
    marshal = marshal[:marshal.index("could not be an object; ")]
    check("a guest block in an object argument goes as its wrapper",
          ("if (t.is_object && raw &&\n                isGuestBlockLiteral(static_cast<uint32_t>(raw))) {" in marshal,
           "if (void* w = blockFor(static_cast<uint32_t>(raw), sel_name, /*hold=*/true)) {"
           in marshal),
          (True, True))
    # A Mach receive with no timeout of its own is a server waiting for good: a
    # crash handler's spins, hundreds of millions of instructions, when every
    # other thread's unlock ends its park.
    lb = read_source("core/src/bridge/libc_bridge.mm")
    mm = lb[lb.index('if (sym == "_mach_msg" || sym == "_mach_msg_overwrite") {'):]
    mm = mm[:mm.index("ret32(cpu, kMachSendInvalidDest);")]
    pk = src[src.index("void ObjCBridge::parkHostedThread(GuestThread& t) {"):]
    pk = pk[:pk.index("double slice = kParkSlice;")]
    check("a Mach receive with no timeout idles a hosted thread until the teardown",
          ("if (!(option & kMachRcvTimeout)) objc.idleGuestThread(0.25);" in mm,
           "if (t.idle_until > 0.0) {" in pk,
           "return stop_threads_.load(std::memory_order_relaxed);" in pk),
          (True, True, True))
    # A guest ivar is registered opaque, and the guest is told its own type: a
    # guest may pick what it wants out of the `@` ivars.
    ie = src[src.index('if (sym == "_ivar_getOffset" || sym == "_ivar_getName" ||'):][:1400]
    check("ivar_getTypeEncoding answers a guest ivar with the guest's own encoding",
          ("auto own = ivar_guest_types_.find((const void*)iv);" in ie,
           "if (!a.type.empty()) ivar_guest_types_[(const void*)iv] = a.type;" in src,
           'std::string enc = "[" + std::to_string(isize) + "c]";' in src),
          (True, True, True))
    # The standard streams' own buffer answers its virtuals: a guest's logger
    # reaches __stdoutbuf<char>::overflow through the vtable.
    lb2 = read_source("core/src/bridge/libc_bridge.mm")
    so = lb2[lb2.index('"__ZNSt3__111__stdoutbufI") == 0'):][:2600]
    check("libc++'s __stdoutbuf answers overflow, xsputn, sync and its destructors",
          tuple(f'member == "{m}"' in so for m in ("8overflowEi", "6xsputnEPKci", "6xsputnEPKwi",
                                                    "4syncEv", "D1Ev")),
          (True,) * 5)
    # A view whose tree holds a dead object is kept at the session's end, not
    # released: a release there faulted, at the stop, in a subview's -dealloc.
    rh = src[src.index("size_t ObjCBridge::releaseHandles() {"):]
    rh = rh[:rh.index("\n}\n")]
    check("a view with a dead object in its tree is kept rather than released at the end",
          ("viewTreeHasDeadStorage((id)obj, 0)) {" in rh,
           "++views_kept;" in rh,
           "bool viewTreeHasDeadStorage(id view, int depth) {" in src),
          (True, True, True))
    # ...and a controller whose view's tree holds one is not told it has no
    # view: -setView: walks the tree it lets go of, and an ad view whose
    # _layer was freed sat in it, unremovable, and was sent -frame. The
    # controller is cut from its view by its ivars and the tree kept.
    tg = src[src.index("size_t ObjCBridge::tearDownGuestInstances() {"):]
    tg = tg[:tg.index("\n}\n")]
    sv = tg[tg.index("size_t kept_trees = 0;"):tg.index("if (kept_trees) {")]
    check("...and a controller whose view's tree holds one is not sent -setView:nil",
          ("if (view && viewTreeHasDeadStorage(view, 0)) {" in sv,
           "detachControllerFromItsView((id)p);" in sv, "[view retain];" in sv,
           sv.index("viewTreeHasDeadStorage(view, 0)") <
           sv.index("set_view)((id)p, @selector(setView:), nil);")),
          (True, True, True, True))
    # An implementation that is _objc_msgForward forwards: Aspects makes
    # -[UIViewController viewDidLoad] the forwarder, and an ordinary resend of
    # the same selector recurses off the stack.
    tc2 = src[src.index("void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {"):]
    tc2 = tc2[:tc2.index("    // A parent chain that comes back to a controller it has already named.")]
    check("a method made the forwarder goes to the host's _objc_msgForward",
          ("b->isForwardTrap(t->guest_imp)" in tc2,
           'dlsym(RTLD_DEFAULT, "_objc_msgForward")' in tc2,
           "if (isForwardTrap(it->second)) break;" in src),
          (True, True, True))
    # A framework metaclass named by a category's class-method super send is
    # bound in __objc_superrefs: unbound, a category's +[UIView initialize]
    # sends super with the import's trap address as its class.
    bc = src[src.index("int ObjCBridge::bindClasses() {"):]
    bc = bc[:bc.index("\n}\n")]
    check("a framework metaclass import is bound where a super send reads it",
          ('const char* kMetaPrefix = "_OBJC_METACLASS_$_";' in bc,
           'if (!inGuestSection(site, "__objc_superrefs")) continue;' in bc,
           "handleFor((void*)object_getClass(cls))" in bc),
          (True, True, True))
    # The current queue is the running thread's: a shared one told the main
    # thread a worker's queue.
    hdr2 = read_source("core/include/ios32/objc_bridge.h")
    check("dispatch_get_current_queue answers the running thread's queue",
          ("static thread_local uint32_t current_queue_;" in hdr2,
           "thread_local uint32_t ObjCBridge::current_queue_ = 0;" in src),
          (True, True))
    # dispatch_sync onto a queue the main thread runs, from another thread,
    # is the main thread's work.
    ds = src[src.index('if (sym == "_dispatch_sync" || sym == "_dispatch_barrier_sync") {'):][:2400]
    check("dispatch_sync from a worker onto a main-thread queue is run on the main thread",
          ("if ((q == main_queue_ || targetsMainQueue(q)) && !pthread_main_np()) {" in ds,
           "runOnMainThread(^{" in ds),
          (True, True))
    # The FIFO drain leaves the main queue's blocks to the main thread.
    rqb = src[src.index("void ObjCBridge::runQueuedBlocks(bool from_wait, bool main_too) {"):]
    rqb = rqb[:rqb.index("\n}\n")]
    check("a drain off the main thread steps over the main queue's blocks",
          ("const bool on_main = pthread_main_np() != 0;" in rqb,
           "const bool main_queue_waits = !main_too || !on_main || onces_here_ > 0 || main_sync_waits_ > 0;"
           in rqb,
           "(main_queue_waits && isMainQueues(queued_blocks_[at]))" in rqb),
          (True, True, True))
    # A guest method class_addMethod puts on a framework class is reached with
    # handles, and is registered as a category's would be.
    agm = src[src.index("bool ObjCBridge::addGuestMethod(void* target_v, const char* name,"):]
    agm = agm[:agm.index("\n}\n")]
    check("a guest method added to a framework class registers the class as written on",
          "category_hosts_.insert((const void*)target);" in agm, True)
    # A queue aimed at the main queue runs its blocks on the main thread: a
    # deferred-initialisation queue may reach a service that exists there and
    # nowhere else.
    sab = src[src.index("void ObjCBridge::startAsyncBlock(uint32_t queue, uint32_t block, bool owned, uint32_t group) {"):]
    sab = sab[:sab.index("\n}\n")]
    rtq = src[src.index("void ObjCBridge::reapThreadedQueues() {"):]
    rtq = rtq[:rtq.index("\n}\n")]
    check("a queue whose target is the main queue is not handed to a thread",
          ("!targetsMainQueue(queue)" in sab,
           "if (targetsMainQueue(q)) continue;" in rtq,
           "if (q && target && target != q) queue_targets_[q] = target;" in src),
          (True, True, True))
    # UIApplicationMain ends the launch call rather than returning into main():
    # a destructor of one of main()'s locals would delete every lazy
    # thread-local.
    uam = src[src.index('if (sym == "_UIApplicationMain") {'):]
    uam = uam[:uam.index("#else")]
    check("UIApplicationMain in embedded mode ends the launch call, not main()'s caller",
          (uam.count("endLaunchCall(interpreter);") == 2,
           "in.cpu().pc() = kReturnSentinel;" in src),
          (True, True))
    # A wait on the main context pumps the render callbacks too: a guest may
    # sleep in its start-up until its RemoteIO callback has run once.
    pw = src[src.index("void ObjCBridge::pumpDuringGuestWait() {"):]
    pw = pw[:pw.index("\n}\n")]
    check("a wait on the main context pumps the guest's render callbacks",
          "pumpAudioOnce();" in pw, True)
    # A portrait controller is asked and never turned: a
    # -didRotateFromInterfaceOrientation: sent then can fault on something the
    # guest's startup has not made yet.
    tw = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    tw = tw[:tw.index("\n}\n")]
    check("a controller that is upright is not sent the rotation callbacks",
          tw.index("if (want == UIInterfaceOrientationPortrait) return;") <
          tw.index("willRotateToInterfaceOrientation:duration:"),
          True)
    # And the era's turn is marked, and taken off again by the launcher once
    # the window is laid on the landscape screen: a game window still upright
    # when it is turned, and put on the landscape screen afterwards, is turned
    # twice. Before the root adoption, which is what gave the view the window's
    # frame through the rotation.
    chrome = read_source("ios32/GuestChrome.swift")
    settle = chrome[chrome.index("static func settleGuestWindows() {"):]
    settle = settle[:settle.index("\n    }\n")]
    check("...and the turn is marked, and taken off once the window is landscape",
          ('[view.layer setValue:@YES forKey:@"ios32EraTurned"];' in tw,
           "static func undoEraTurns() {" in chrome,
           settle.index("undoEraTurns()") < settle.index("adoptGuestRoots()"),
           "guard around.width > around.height else { continue }" in chrome),
          (True, True, True, True))
    # The AudioUnit properties whose value is an object cross as handles in
    # both directions: Everyplay sent -objectForKeyedSubscript: to the low half
    # of the unit's ClassInfo pointer.
    au = read_source("core/src/bridge/audio_bridge.mm")
    gp = au[au.index('if (sym == "_AudioUnitGetProperty") {'):]
    gp = gp[:gp.index("\n    }\n")]
    check("an AudioUnit property that is an object is handed over as a handle",
          ("kAudioUnitProperty_ClassInfo, kAudioUnitProperty_ParameterValueStrings," in gp,
           "memory.write<uint32_t>(data, value ? objc.handleFor((void*)value) : 0);" in gp,
           "id == kAudioUnitProperty_PresentPreset" in gp,
           "CFTypeRef value = objc.objectFor(memory.read<uint32_t>(data));" in au),
          (True, True, True, True))


@tier("local")
def check_it_blocks_survive_the_sweep() -> None:
    """An IT block the recursive descent never reached still conditions its block.

    `it` gives the next one to four instructions a condition, and takes the S
    bit away from the sixteen-bit forms inside it. Capstone only knows that if
    it decodes them in the same session as the `it` itself; a halfword decoded
    on its own comes out `movs r3, #1` where the block says `movgt r3, #1`.

    The recursive descent has always decoded a block as a unit. The linear
    sweep that closes the holes behind it did not, so every IT block in a
    function nothing offline could reach was flattened: both arms of an `ite`
    ran, and the second one won.

    A function only ever reached through a jump table comes whole from the
    sweep, and there `r3 = (key & held) > 0` evaluated to 1 with nothing held:
    a menu that chose for itself twenty times a second. Hundreds of records in
    a binary were conditional and were not.

    Checked against the images rather than the source, and against capstone's
    own block decode rather than against "not AL": the answer for a covered
    halfword is whatever the block says it is, which for the zero halfword in
    a run of padding is AL. Only swept records are asked -- an address the
    descent recorded before it met the IT keeps its unconditional reading by
    a rule of its own, which is older than this one and documented where it
    is made.
    """
    import capstone as cs

    def image_bytes(blob: bytes):
        n_seg, off_seg = struct.unpack_from("<2I", blob, 8 + 5 * 4)
        segs = [struct.unpack_from("<6I", blob, off_seg + i * 24)
                for i in range(n_seg)]

        def read(addr: int, n: int):
            for vmaddr, vmsize, doff, dsize, _p, _n in segs:
                if vmaddr <= addr < vmaddr + vmsize and addr - vmaddr + n <= dsize:
                    o = doff + (addr - vmaddr)
                    return blob[o:o + n]
            return None
        return read

    def records(blob: bytes):
        n_code, off_code, base, n_pcmap, off_pcmap = struct.unpack_from(
            "<5I", blob, 8 + 17 * 4)

        def at(addr: int):
            slot = addr - base
            if slot < 0 or slot // 2 >= n_pcmap:
                return None
            (idx,) = struct.unpack_from("<I", blob, off_pcmap + (slot // 2) * 4)
            if idx == 0xFFFFFFFF or idx >= n_code:
                return None
            op, cond, flags = struct.unpack_from("<HBB", blob, off_code + idx * 16)
            (size,) = struct.unpack_from("<B", blob, off_code + idx * 16 + 14)
            return op, cond, flags, size
        return at, base, n_pcmap

    md = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)
    md.detail = True
    looked, blocks, flat = 0, 0, []
    for name, app in (("primary", PRIMARY), ("swept_it_blocks", fixture("swept_it_blocks")),
                      ("conforms_to_protocol", CONFORMS_TO_PROTOCOL_APP),
                      ("swept_it_blocks_2", fixture("swept_it_blocks_2"))):
        path = staged_image(app)
        if not path.exists():
            continue
        blob = path.read_bytes()
        looked += 1
        read = image_bytes(blob)
        at, base, n_pcmap = records(blob)
        for slot in range(n_pcmap):
            addr = base + slot * 2
            r = at(addr)
            # A two-byte NOP is where the builder puts an `it`; nop.n itself
            # has a zero mask and is excluded by the encoding test below.
            if not r or r[0] != 1 or r[3] != 2:
                continue
            hw = read(addr, 2)
            if not hw:
                continue
            (v,) = struct.unpack("<H", hw)
            if (v & 0xFF00) != 0xBF00 or (v & 0x0F) == 0:
                continue
            nxt = at(addr + 2)
            # Verified: the descent recorded it first, and that reading stands.
            if not nxt or not (nxt[1] & 0x80):
                continue
            window = read(addr, 24)
            if not window:
                continue
            block = list(md.disasm(window, addr))
            if len(block) < 2:
                continue
            blocks += 1
            # capstone's condition numbering is one above the IR's, and its
            # AL is 15 where the IR's is 14.
            want = block[1].cc - 1 if block[1].cc else 14
            if (nxt[1] & 0x0F) != want:
                flat.append((name, hex(addr), nxt[1] & 0x0F, want))
    if not looked:
        return
    check("the images carry swept IT blocks to check", blocks > 0, True)
    check("and every one of them conditions the halfword behind it",
          flat[:8], [])


@tier("local")
def check_libstdcxx_vtable() -> None:
    """libstdc++'s basic_streambuf virtual order, counted out of the apps.

    Many apps of the era link /usr/lib/libstdc++.6.dylib, which no iOS
    since 12 has had, so every iostreams vtable they name is this side's to
    supply -- and a vtable written from the class declarations is the one
    outcome the census and libc_bridge.mm both call worse than a refusal.

    It does not have to be written from the declarations. Some of them each
    carry their own instantiation of basic_stringbuf, over a different
    allocator but the same template, so the table is theirs to read rather than
    anyone's to guess: `nm -arch armv7 | grep " D __ZTVSt15basic_st"`.

    Read out, the address point is two words in and the virtuals run

        2 ~T(D1)  3 ~T(D0)  4 imbue      5 setbuf     6 seekoff  7 seekpos
        8 sync    9 showmanyc 10 xsgetn  11 underflow 12 uflow   13 pbackfail
       14 xsputn 15 overflow

    and the five the derived class does not override are left empty. That is
    what makes this checkable rather than merely plausible: the empty ones are
    4, 8, 10, 12 and 14, and the five basic_streambuf members those apps bind
    through __data -- a __data bind of a member function being a vtable slot --
    are imbue, sync, xsgetn, uflow and xsputn. Two independent facts out of the
    same binaries, agreeing.
    """
    import struct

    for name, path in (("dispatch", DISPATCH_APP), ("own_stringbuf", fixture("own_stringbuf")),
                       ("own_stringbuf_2", fixture("own_stringbuf_2"))):
        if not path.exists():
            continue
        out = subprocess.run(["nm", "-arch", "armv7", str(path)],
                             capture_output=True, text=True).stdout
        table = 0
        by_addr: dict[int, str] = {}
        for line in out.splitlines():
            parts = line.split(None, 2)
            if len(parts) != 3 or parts[1] not in "TtDdSsBb":
                continue
            addr, sym = int(parts[0], 16), parts[2].strip()
            by_addr[addr] = sym
            if sym.startswith("__ZTVSt15basic_stringbuf"):
                table = addr
        if not table:
            continue
        mo = MachO.from_file(str(path))

        def word(at: int) -> int:
            d = mo.read(at, 4)
            return struct.unpack("<I", d)[0] if d and len(d) == 4 else 0

        empty = [i for i in range(2, 16) if word(table + i * 4) == 0]
        check(f"the {name} app's stringbuf vtable leaves the inherited slots empty",
              empty, [4, 8, 10, 12, 14])
        # And what the slots it does fill point at, which says the order is
        # this class's own and not another table read at an offset. Itanium
        # mangling is length-prefixed, so a member called `setbuf` appears as
        # `6setbufE` and nothing else can spell that -- which is a cleaner test
        # than picking components apart, because the parameter types are
        # components too and `seekoff`'s last one is _Ios_Openmode.
        want = [(5, "setbuf"), (6, "seekoff"), (7, "seekpos"),
                (9, "showmanyc"), (11, "underflow"), (13, "pbackfail"),
                (15, "overflow")]

        def member(at: int, expect: str) -> str:
            sym = by_addr.get(word(table + at * 4) & ~1, "")
            return expect if f"{len(expect)}{expect}E" in sym else (sym or "empty")

        check(f"the {name} app's stringbuf vtable is in libstdc++'s declared order",
              [member(i, e) for i, e in want], [e for _, e in want])

    # And the five members those apps bind as data, which are the empty slots.
    for name, path in (("dispatch", DISPATCH_APP), ("conforms_to_protocol", CONFORMS_TO_PROTOCOL_APP)):
        if not path.exists():
            continue
        binds = {b.symbol for b in MachO.from_file(str(path)).binds()}
        want = {"__ZNSt15basic_streambufIcSt11char_traitsIcEE5imbueERKSt6locale",
                "__ZNSt15basic_streambufIcSt11char_traitsIcEE4syncEv",
                "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsgetnEPci",
                "__ZNSt15basic_streambufIcSt11char_traitsIcEE5uflowEv",
                "__ZNSt15basic_streambufIcSt11char_traitsIcEE6xsputnEPKci"}
        check(f"the {name} app binds the five inherited streambuf slots",
              sorted(want - binds), [])

    # A vtable this side does not supply is poisoned rather than left at zero:
    # an unbound data slot reads as zero, and a class with a virtual base takes
    # the base's offset out of the words in front of the table -- so the first
    # thing that happens is a read of address 0 - 12.
    check("an unprovided C++ vtable is not left reading as zero",
          "which this side does not provide" in
          read_source("core/src/bridge/objc_bridge.mm"), True)


@tier("anywhere")
def check_a_stopped_session_gives_back_what_it_made() -> None:
    """What one session of a game leaves for the rest of the process.

    A game launched four times in one process on the phone left, at each
    stop, tens of megabytes more host heap, decoded images and IOSurface; more
    sessions of it on the simulator, under malloc stack logging, kept their
    sound data under this side's alBufferData, their drawables under
    ensureEncoder, and their textures' CGImages, whose leaks --trace ended in
    the handle table. A run of sessions on the phone ends of it when a small
    malloc in libobjc comes back null.

    - OpenAL: a guest may delete its sounds after making no context current, so
      every delete fails, then destroy the context with its sources still
      holding buffers. The bridge remembers what was made, deletes a context's
      sources before letting it go, and gives the rest back at shutdown --
      through a context of its own where the guest's is gone.
    - The renderer is reset as the session stops, not when the next app is
      launched, so its textures and drawables are not the last app's for as
      long as the list is up.
    - The handle table gives back its references once the guest's code can no
      longer run: entry by entry, so a dealloc's cascade is cleared by the
      reapers it fires, and checked first. A guest's CFRelease reaches an object
      without the ledger, so an object can have fewer references than the
      table took; one of those is kept rather than freed under whoever else
      holds it.
    """
    print("\na stopped session gives back what it made")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    down = objc[objc.index("void ObjCBridge::shutdown() {"):]
    down = down[:down.index("\nbool ObjCBridge::releaseGuestCode() {")]
    check("OpenAL is given back by what was made, not by what is current",
          ("al_.teardown();" in down, "alcGetCurrentContext()" in down), (True, False))
    al = read_source("core/src/bridge/al_bridge.mm")
    destroy = al[al.index('if (sym == "_alcDestroyContext") {'):]
    destroy = destroy[:destroy.index('if (sym == "_alcMakeContextCurrent") {')]
    # The last destroy is the one that takes the context; the first is asked
    # of the current context alone, which no backend takes, and nothing is
    # deleted for it (check_a_context_made_current_once_is_taken_off_its_device_before_it_goes).
    check("...a context's sources deleted before the context goes",
          destroy.index("AL_DeleteSources(1, &name);")
          < destroy.rindex("AL_cDestroyContext(c);"), True)
    check("...a delete believed only with a context current",
          al.count("i < n && AL_cGetCurrentContext(); ++i)"), 2)
    tear = al[al.index("void AlBridge::teardown() {"):]
    check("...and the rest deleted through a context made for the purpose",
          "ALCdevice* d = AL_cOpenDevice(nullptr);" in tear, True)
    rt = read_source("core/host/guest_runtime.mm")
    stop = rt[rt.index("+ (void)stop {"):]
    stop = stop[:stop.index("\n}\n")]
    check("the renderer is reset as the session stops",
          stop.index("g_session->bridge->shutdown();") < stop.index("metalGlReset();"),
          True)
    reclaim = rt[rt.index("bool reclaimSession(Session* s) {"):]
    reclaim = reclaim[:reclaim.index("\n}\n")]
    check("the handles are given back once the guest's code cannot run",
          reclaim.index("releaseGuestCode()") < reclaim.index("releaseHandles()"), True)
    give = objc[objc.index("size_t ObjCBridge::releaseHandles() {"):]
    give = give[:give.index("\nbool ObjCBridge::releaseGuestCode() {")]
    # Emptied only after the loop: a table moved out before it is what made a
    # cascade release an object twice.
    check("...entry by entry, each checked before it is released",
          ("objects_[i] = nullptr;" in give,
           give.index("objects_[i] = nullptr;") < give.index(".swap(objects_)"),
           "isNativeObject(obj)" in give), (True, True, True))
    short = objc[objc.index("static long referencesToGiveBack("):]
    short = short[:short.index("\n}\n")]
    check("...and one kept on an object that has come up short",
          "return std::max(0L, count - 1);" in short, True)
    # What holds things goes back before what is only held: a member whose
    # table's second reference was spent is then found short and kept, where
    # it used to be freed under the array still holding it.
    rh = objc[objc.index("size_t ObjCBridge::releaseHandles() {"):]
    rh = rh[:rh.index("\n}\n")]
    check("the session's end gives back collections, then holders, then values",
          ("for (int rank = 0; rank < 4; ++rank)" in rh,
           "const int its = took || the_guests ? rankOf(obj, table_inside) : 3;" in rh,
           "const auto inside = containedAmong(shelled);" in rh,
           rh.index("table_inside = containedAmong(held);") <
               rh.index("for (int rank = 0; rank < 4; ++rank)"),
           "CFArrayGetValues((CFArrayRef)obj" in rh),
          (True, True, True, True, True))
    # A key-value proxy's count is a question put to its owner, and with the
    # owner gone it raises: "value for key viewControllers ... is nil", out of
    # the stop.
    check("...reading no key-value proxy, and ranking one that raises as empty",
          ('strncmp(class_getName((Class)cls), "NSKeyValue", 10) != 0' in rh,
           rh.find("} @catch (NSException*) {",
                   rh.index("@try {\n                membersOf(o, cls,")) > 0),
          (True, True))
    # An object that dies takes its ledger entry with it. The ledger is keyed
    # by address, and a count left behind would be given back at the session's
    # end by whatever malloc put there next.
    forget = objc[objc.index("void ObjCBridge::forgetHandle(uint32_t handle, void* obj) {"):]
    forget = forget[:forget.index("\n}\n")]
    check("a dying object's reaper drops what the ledger counted against it",
          ("if (guest_owed_.erase(obj)) ++owed_when_gone_;" in forget,
           forget.index("guest_owed_mutex_") > forget.index("++handles_outlived_;")),
          (True, True))
    check("handleFor says which entries it took references for",
          ("objects_retained_.push_back(took ? 1 : 0);" in objc,
           "if (raced) {" in objc), (True, True))
    # And the guest's own instances, whose -dealloc is guest code and refused
    # once the session is shut down: held together by the guest's own counts,
    # they never went, and each held what UIKit gave it -- its layer and the
    # drawables behind it among them.
    # Six places make one: +alloc, class_createInstance, NSCopyObject,
    # object_setClass on zeroed guest bytes (JSONKit's calloc), the first
    # send to guest bytes whose isa the guest wrote itself (the older JSONKit),
    # and the counted stand-in of an instance laid out the guest's way
    # (standInForFixedLayout), which is made in the window as an instance is.
    check("every instance of the guest's classes is noted where it is made",
          objc.count("noteGuestInstance(") - objc.count("void ObjCBridge::noteGuestInstance("),
          6)
    by_hand = objc[objc.index("    // An instance the guest made by hand:"):]
    by_hand = by_hand[:by_hand.index("    if (!receiverIsObject()) {")]
    check("...an isa written into a calloc is made an instance at its first send",
          ("guest_classes_.find(memory_.read<uint32_t>(recv_handle))" in by_hand,
           "memory_.read<uint32_t>(recv_handle + 4) == 0" in by_hand,
           "objc_constructInstance(cls, memory_.host(recv_handle))" in by_hand,
           "!class_isMetaClass(cls)" in by_hand), (True, True, True, True))
    recycle = objc[objc.index("void ObjCBridge::recycleInstance(const void* obj, size_t size) {"):]
    recycle = recycle[:recycle.index("\n}\n")]
    check("...and forgotten as it is recycled", "guest_instances_.erase(obj);" in recycle, True)
    check("...and the rest taken apart before the handles are given back",
          reclaim.index("tearDownGuestInstances()") < reclaim.index("releaseHandles()"), True)
    torn = objc[objc.index("size_t ObjCBridge::tearDownGuestInstances() {"):]
    torn = torn[:torn.index("\n}\n")]
    check("...out of their hierarchies through UIView's own implementation, "
          "past whatever UIKit raises",
          ('class_getMethodImplementation(view_class, @selector(removeFromSuperview))' in torn,
           "@catch (NSException*)" in torn), (True, True))
    check("...then destructed and marked as a corpse, and not recycled",
          ("objc_destructInstance((id)p);" in torn,
           "memcpy(const_cast<void*>(p), &corpse, sizeof corpse);" in torn,
           "recycleInstance" in torn), (True, True, False))


@tier("anywhere")
def check_a_drawn_layer_is_never_given_up() -> None:
    """A CAMetalLayer this process has drawn into is not let go of while
    anything could still reach it.

    Two frameworks hold a reference to it that this side cannot see the end of:
    FramePacing keeps an FPCAMetalLayerState per layer and retains it from a
    block on its own queue when a drawable's life ends, and UIKit's event queue
    asks a layer's view for -_identifierOfCAContext as it routes a touch.
    Releasing the layer at the end of a session, or when the guest puts a second
    view up, leaves both reaching into memory that has been handed to somebody
    else.

    Both have happened: objc_retain under +[FPCAMetalLayerState
    drawableLifetimeEnd:], and -_identifierOfCAContext arriving at an NSArray
    holding an FPInFlightCommandBuffer -- which is what that memory had become.
    And when the second one arrives anyway it is answered rather than raised,
    because the original doesNotRecognizeSelector: reads the receiver's class
    and that read is the crash.

    It used to be kept for the life of the process, and its pictures with it:
    the frames in its image queue and the drawables behind them, the size of
    the screen, at every stop of a game. Both references end long before the
    next app is started -- a drawable's when its frame is done, a touch's when
    the finger lifts -- so a retired layer is emptied as its session ends and
    let go of as the next one starts, unless it still hangs in a layer tree.
    """
    print("\na layer this process has drawn into is not let go of too soon")
    src = read_source("core/src/metal_gl.mm")
    check("there is a retirement",
          "static void retireLayer(CAMetalLayer* layer)" in src, True)
    check("...and neither release site skips it",
          "[s.layer release]" not in src
          and src.count("retireLayer(s.layer)") == 2, True)
    reset = src[src.index("void metalGlReset() {\n    // A session ending"):]
    reset = reset[:reset.index("\n}\n")]
    check("what a retired layer shows is taken from it as its session ends",
          ("retireLayer(s.layer);\n    s.layer = nil;\n" in reset,
           "for (auto& [layer, kept] : s.kept_layers) {\n        retireLayer(layer);" in reset,
           reset.index("s.kept_layers.clear();") < reset.index("emptyRetiredLayers();")),
          (True, True, True))
    letgo = src[src.index("void metalGlLetGoOfRetiredLayers() {\n    GlLock gl_lock;"):]
    letgo = letgo[:letgo.index("\n}\n")]
    check("...and it is let go of only out of every layer tree",
          "layer.superlayer" in letgo and "[layer release];" in letgo, True)
    rt = read_source("core/host/guest_runtime.mm")
    stop = rt[rt.index("+ (void)stop {"):]
    stop = stop[:stop.index("\n}\n")]
    check("...as the next session starts, and not at a stop",
          ("metalGlLetGoOfRetiredLayers();\n    metalGlReset();" in rt,
           "metalGlLetGoOfRetiredLayers" in stop), (True, False))
    objc = read_source("core/src/bridge/objc_bridge.mm")
    at = objc.index("an array was sent -%s")
    body = objc[at - 2500:at + 3500]
    check("a view's selector on an array is answered, not raised",
          "answered zero rather " in body, True)
    # ...where __forwarding__ goes on after the answer. On its last path the
    # next instruction is a brk, and a return there was SIGTRAP, a death "in
    # ___forwarding___" straight after the log line. There the raise goes ahead,
    # for the bridge's @try to take -- looked for in the callers, because
    # UIResponder's override calls up to this one and its brk is a frame further
    # out.
    check("...and raised where a return would be a trap",
          ("(*after & 0xFFE0001Fu) == 0xD4200000u" in body,
           "const uint32_t* after = (const uint32_t*)ptrauth_strip(\n                    frames[i], ptrauth_key_return_address);" in body,
           "((void (*)(id, SEL, SEL))was)(self, @selector(doesNotRecognizeSelector:)," in body),
          (True, True, True))
    # NSArray has no -doesNotRecognizeSelector: of its own, so the swizzle is
    # NSObject's and every class reaches it; a non-array is named as what it is.
    check("...and a receiver that is not an array is not called one",
          ("const bool listed = classDescendsFrom((__bridge const void*)cls, arr);" in body,
           'NSLog(@"ios32: -[%s %s] is not recognized", class_getName(cls),' in body),
          (True, True))


@tier("anywhere")
def check_the_array_swizzle_does_not_recurse() -> None:
    """A doesNotRecognizeSelector: that answers instead of raising must not ask
    the receiver anything it might not answer either.

    The NSArray swizzle says what the array holds -- count and an enumeration
    -- and then returns, so that a view's selector arriving at a dead layer's
    memory costs one touch rather than the process. But a receiver that does
    not answer count comes back into the same block through the same
    forwarding, and with the raise gone nothing stopped it: the phone died of a
    stack overflow in snprintf with this block twelve hundred frames deep. A
    level that finds itself already inside says nothing; and the receiver is
    only asked at all when it is a framework's object whose class chain really
    answers as an array.
    """
    print("\nthe array swizzle does not recurse")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("Once, not again from inside itself.")
    body = src[at:at + 2600]
    check("a level already inside returns at once",
          "static thread_local bool inside = false;" in body
          and "if (inside) return;" in body, True)
    # ...and only where it is a framework's: every object in the process
    # arrives here, and a guest's class below NSArray with no -count of its
    # own makes Foundation raise "only defined for abstract class" for the
    # log's question. See framework_object.h.
    check("...and the receiver is asked only when it is a framework's that answers as an array",
          ("ios32::frameworkObjectToAsk(self, [NSObject class], {});" in body,
           re.search(r"\{@selector\(count\),\s*"
                     r"@selector\(countByEnumeratingWithState:objects:count:\)\}\);",
                     body) is not None,
           "class_respondsToSelector(cls, @selector(count))" in body),
          (True, True, False))
    at = src.index("Over the life of the touch, not per callback")
    body = src[at:at + 3000]
    check("touches are counted from Began to Ended, not per callback",
          "static std::unordered_map<const void*, long> life;" in body
          and '!strcmp(selector, "touchesCancelled:withEvent:")' in body, True)


@tier("anywhere")
def check_an_inherited_undefined_key_answer_is_kept() -> None:
    """The bridge's key-value fallback does not shadow a superclass's answer.

    Titanium's TiProxy answers undefined keys out of its dynamic properties.
    AppModule, under it, declares object ivars of its own, so the bridge gave
    it guestUndefinedKey, which found no ivar of the key's name and raised as
    NSObject does: app.js stopped at line 1.
    """
    print("\nan inherited undefined-key answer is kept")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("    // Key-value coding's last resort, for the ivars the runtime cannot read")
    check("materialiseClass adds it through the one helper",
          "addUndefinedKeyFallback((void*)cls);" in src[i:i + 3000], True)
    # One helper, which a class the guest builds at run time is given too when
    # it has an object ivar; see the _objc_registerClassPair arm.
    i = src.index("void ObjCBridge::addUndefinedKeyFallback(void* cls_v) {")
    arm = src[i:src.index("\n}\n", i)]
    check("the fallback is added only where the class would answer with NSObject's",
          ("auto onlyFoundations = [&](const char* name) {" in arm,
           'if (onlyFoundations("setValue:forUndefinedKey:")) {' in arm,
           'if (onlyFoundations("valueForUndefinedKey:")) {' in arm,
           "method_getImplementation(mine) == method_getImplementation(base)" in arm),
          (True, True, True, True))
    check("...and each half is decided on its own",
          arm.index('onlyFoundations("setValue:forUndefinedKey:")') <
          arm.index("(IMP)guestSetUndefinedKey") <
          arm.index('onlyFoundations("valueForUndefinedKey:")') <
          arm.index("(IMP)guestUndefinedKey"), True)


@tier("anywhere")
def check_the_udid_is_a_method_of_the_device() -> None:
    """-[UIDevice uniqueIdentifier] is on the class, so asking first says yes.

    Tapjoy asks respondsToSelector:@selector(uniqueIdentifier) before it sends;
    on today's UIDevice that is NO, the identifier came back nil, and the
    launch raised in +stringWithString:.
    """
    print("\nthe UDID is a method of the device")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("void installEraUniqueIdentifier() {")
    body = src[i:i + 600]
    check("the method is added to UIDevice where it has none, answering the shared value",
          ('sel_registerName("uniqueIdentifier")' in body,
           "class_getInstanceMethod(device, sel)) return;" in body,
           "return eraUniqueIdentifier();" in body),
          (True, True, True))
    check("...installed with the other process-wide answers",
          "    installQuietStoreKit();\n    installEraUniqueIdentifier();\n" in src, True)
    j = src.index('strcmp(sel_name, "uniqueIdentifier") == 0 &&')
    check("...and a guest's own send answers the same value",
          "handleFor(eraUniqueIdentifier())" in src[j:j + 400], True)


@tier("anywhere")
def check_teardown_leaves_managed_objects_to_their_context() -> None:
    """A guest-class managed object is not taken apart when the session ends.

    Its context owns it and reads its object ID as it lets go: a context that
    goes after the session faults in _PFfastOidRetain on a corpse.
    """
    print("\nteardown leaves managed objects to their context")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("size_t ObjCBridge::tearDownGuestInstances() {"):]
    fn = fn[:fn.index("\nsize_t ObjCBridge::releaseHandles() {")]
    loop = fn[fn.index("size_t torn = 0;"):]
    rel = src[src.index("size_t ObjCBridge::releaseHandles() {"):]
    rel = rel[:rel.index("const long owed = owedFor(obj);")]
    check("...and the give-back keeps a context, whose last release reads its objects' IDs",
          ('objc_getClass("NSManagedObjectContext")' in rel and "++contexts_kept;" in rel), True)
    # And a window, whose last release runs -[UIWindow dealloc] over ivars
    # naming the session's dead objects: one that goes a few seconds into the
    # next session takes the launcher with it.
    check("...and keeps a window, before anything is given back",
          ('static Class const window_class = objc_getClass("UIWindow");' in rel
           and "++windows_kept;" in rel), True)
    check("the destruct loop passes over NSManagedObject's descendants",
          ('static Class managed_object = objc_getClass("NSManagedObject");' in fn,
           "classDescendsFrom((const void*)object_getClass((id)p), managed_object)" in loop,
           loop.index("managed_object") < loop.index("objc_destructInstance")),
          (True, True, True))


@tier("anywhere")
def check_a_window_teardown_survives_a_raise() -> None:
    """Each step of taking a guest window down is its own handler.

    UIKit can refuse to hide a window by raising, and at teardown nothing above
    the call catches anything: a window hidden into a scene whose binder says
    it does not own it ends the launcher there.
    """
    print("\na window teardown survives a raise")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::shutdown() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("hiding, unrooting and unsceneing a guest window are each caught",
          fn.count('quietly("hiding", ^{') == 2 and fn.count('quietly("scene", ^{') == 2
          and "@catch (NSException* e) {" in fn, True)


@tier("anywhere")
def check_a_presented_controller_is_left_whole() -> None:
    """Teardown leaves a guest controller still in a presentation whole.

    UIKit finishes part of a presentation transition after the next commit,
    from a block queued while the guest was alive, and that block reads a weak
    slot inside the controller. Taken apart, the slot held the corpse marker
    and libobjc aborted.
    """
    print("\na presented controller is left whole")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("size_t ObjCBridge::tearDownGuestInstances() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a controller on either end of a presentation is not destructed",
          "if (!alive(p) || presenting.count(p)) continue;" in fn
          and "@selector(presentingViewController)" in fn
          and "@selector(presentedViewController)" in fn, True)
    check("...asked through UIViewController's own getters",
          "IMP by = class_getMethodImplementation(vc_class, @selector(presentingViewController));" in fn,
          True)
    # And its family: a presented navigation controller updates its children's
    # traits after the session, and a child taken apart raises "missing its
    # initial trait collection" out of the commit.
    check("...and so is every controller related to one: children, parent, either end",
          "@selector(childViewControllers)" in fn and "@selector(parentViewController)" in fn
          and "presenting.insert((const void*)o);" in fn
          and "if (!walked.insert((const void*)o).second) continue;" in fn, True)
    # And one whose view was in a window, asked before any view is moved:
    # moving it out queues the controller's disappearance for after the next
    # commit, and that block reads a weak slot inside a controller taken apart
    # under it.
    at_detach = fn.index("IMP unparent = class_getMethodImplementation(view_class, @selector(removeFromSuperview));")
    check("...and so is one whose view was in a window before the views were moved",
          (0 <= fn.find("on_screen.insert(p);") < at_detach,
           "presenting.insert(on_screen.begin(), on_screen.end());" in fn),
          (True, True))
    # And one in the middle of a transition, whose view may already be out of
    # the window: when a session runs out during a push, the navigation
    # controller's completion collects a taken-apart child's nil navigationItem
    # into an array after the session.
    check("...and so is one in the middle of a transition, by UIViewController's own getter",
          "class_getMethodImplementation(vc_class, @selector(transitionCoordinator));" in fn
          and "((id (*)(id, SEL))coordinator)((id)p, @selector(transitionCoordinator)))" in fn
          and fn.find("@selector(transitionCoordinator)))") < at_detach, True)
    # And a presentation UIKit put off until a transition is done: the
    # controller belongs to nothing yet, so only the list written down at the
    # call reaches it. A storyboard's sign-up screen, pressed while the
    # password sheet was going, was taken apart and then presented.
    walk_at = fn.index("while (!work.empty()) {")
    waits = fn[fn.index("for (const auto& w : waiting_presentations_) {"):walk_at]
    check("...and so is one UIKit will present after the session, before the family walk",
          ("((id (*)(id, SEL))by)((id)w.first, @selector(presentingViewController))" in waits,
           "!((id (*)(id, SEL))coordinator)((id)w.second," in waits,
           "presenting.insert(shown);" in waits and "containers.push_back((id)shown);" in waits,
           "work.push_back(shown);" in waits),
          (True, True, True, True))
    letgo = fn[fn.index("struct LetGoOfWaiting {"):]
    letgo = letgo[:letgo.index("let_go_of_waiting{waiting_presentations_};")]
    check("...and the list is let go of on the way out, whichever way that is",
          ("~LetGoOfWaiting()" in letgo, "[(id)w.first release];" in letgo,
           "list.clear();" in letgo,
           fn.index("struct LetGoOfWaiting {") < fn.index("if (all.empty()) return 0;")),
          (True, True, True, True))
    # And every other controller's view told it has none before the controller
    # goes, which is what its -dealloc does on a device: a view inside another
    # controller's, never made a child, still pointed at the corpse.
    # An instance the guest freed by hand is a block with a stranger's first
    # word in it; read as an isa it took the launcher down at teardown.
    check("...and only what is still an object is taken apart at all",
          "[](const void* p) { return nativeClassOf(p) == nullptr; }" in fn, True)
    check("...and every other controller's loaded view is cut loose through UIViewController's -setView:",
          "IMP set_view = class_getMethodImplementation(vc_class, @selector(setView:));" in fn
          and "@selector(viewIfLoaded)" in fn, True)
    # And those controllers' views, whole trees: a dismissal from a guest's
    # way-out callbacks put the presenting controller's view back after the
    # commit, and a guest view taken apart answered its layer ivar's corpse
    # value to objc_retain.
    check("...and so is every view in the trees of the controllers left whole",
          ("IMP subs = class_getMethodImplementation([UIView class], @selector(subviews));" in fn,
           "if (guest && presenting.insert((const void*)v).second) ++kept_views;" in fn),
          (True, True))
    # Walked before any view is moved, and the views left whole are not
    # moved: walked after every guest view had been taken out of its
    # superview, the trees were their roots alone ("and 0 views of theirs"),
    # and a guest date picker under a kept popover was taken apart while
    # UIKit's calendar presented from it was up. After the session SwiftUI
    # cast the corpse to UIView and the launcher died.
    kept_at = fn.index("if (guest && presenting.insert((const void*)v).second) ++kept_views;")
    unparent_loop = fn[at_detach:]
    unparent_loop = unparent_loop[:unparent_loop.index("detachGuestViewForTeardown((id)p);")]
    check("...and the trees are walked before any view is moved, and what is kept is not moved",
          (kept_at < at_detach,
           fn.index("std::unordered_set<const void*> presenting;") < fn.index("on_screen.insert(p);"),
           "if (!alive(p) || presenting.count(p)) continue;" in unparent_loop,
           unparent_loop.index("presenting.count(p)")
           < unparent_loop.index("((void (*)(id, SEL))unparent)((id)p, @selector(removeFromSuperview));")),
          (True,) * 4)
    # The framework containers' views as well: a guest view in a kept
    # navigation controller's bar is in no guest controller's tree.
    walk = fn[fn.index("std::vector<id> views;"):kept_at]
    check("...and the walk starts from the framework containers' views too",
          ("for (id c : containers) {" in walk,
           "if (id v = ((id (*)(id, SEL))loaded)(c, @selector(viewIfLoaded)))" in walk),
          (True, True))
    # And a kept popover's source: through the presentation there is
    # (-popoverPresentationController would make one), the framework's
    # getters, and a guest bar button item kept with its custom view.
    check("...and the source of a popover still up is kept, through the active presentation",
          ("@selector(activePresentationController)" in walk,
           "@selector(popoverPresentationController)" not in fn,
           "class_respondsToSelector(vc_class, @selector(activePresentationController))" in walk,
           "class_getMethodImplementation(popover_class, @selector(sourceView));" in walk,
           "class_getMethodImplementation(popover_class, @selector(sourceItem))" in walk,
           "class_getMethodImplementation(popover_class, @selector(barButtonItem));" in walk,
           "class_getMethodImplementation(item_class, @selector(customView));" in walk,
           "for (const void* c : walked) {" in walk,
           "if (presenting.insert((const void*)from).second) ++kept_items;" in walk),
          (True,) * 9)


@tier("anywhere")
def check_a_parse_inside_a_parse_is_allowed() -> None:
    """An NSXMLParser may parse from inside another's callback, as it once could.

    Today's Foundation raises "NSXMLParser does not support reentrant parsing"
    when a parse starts on a thread already inside one; the test is the
    thread dictionary's __CurrentNSXMLParser. A guest that loads each scene's
    XML from a callback of the XML that names it then finds none of its scenes.
    """
    print("\na parse inside a parse is allowed")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static dispatch_once_t xml_once;")
    body = src[at:at + 1200]
    check("the outer parse's mark is put aside for the inner one and put back",
          ('@"__CurrentNSXMLParser"' in body, "[td removeObjectForKey:kCurrent];" in body,
           "[td setObject:outer forKey:kCurrent];" in body), (True, True, True))


@tier("anywhere")
def check_gone_foundation_class_names_resolve() -> None:
    """NSClassFromString(@"NSCFString") answers the class that replaced it.

    A guest's archived files may name iOS 3's private classes; six of them are
    gone on iOS 27 and the decode put nil keys into a dictionary.
    """
    print("\ngone Foundation class names resolve")
    src = read_source("core/src/bridge/objc_bridge.mm")
    for was, now in (("NSCFString", "__NSCFString"), ("NSCFNumber", "__NSCFNumber"),
                     ("NSCFBoolean", "__NSCFBoolean"), ("NSCFDate", "__NSDate")):
        check(f"{was} -> {now}", f'{{"{was}", "{now}"}},' in src, True)
    check("...and the ones still there are left alone",
          '{"NSCFDictionary"' not in src and '{"NSCFArray"' not in src, True)


@tier("anywhere")
def check_a_bitfield_ivar_shares_its_byte() -> None:
    """A bitfield ivar is laid out as the byte it shares, not at 1 << 255.

    gcc gives a `b1` ivar an alignment of ~0. Truncated to a byte it was 255,
    and the runtime aligned the ivar to 1 << 31, so a cocos2d node had
    isTransformDirty_ at 0x80000000 and its first -init wrote 2 GB past the
    object. And two bitfields at one guest offset are two bits of one byte:
    both offset globals have to name the same host byte.
    """
    print("\na bitfield ivar shares its byte")
    src = read_source("core/src/bridge/objc_bridge.mm")
    loop = src[src.index("const uint32_t align_raw = memory_.read<uint32_t>(iv + 12);"):]
    loop = loop[:loop.index("// Methods must be attached before registration")]
    check("~0 is not read as 255, and a shared bitfield reuses the first one's host ivar",
          ("if (align_raw == UINT32_MAX)" in loop,
           "align = bitfield ? 0 : isize >= 4 ? 2 : isize >= 2 ? 1 : 0;" in loop,
           "added.push_back({off_ptr, iname, object, itype, bits_host, guest_at, align_bytes});" in loop,
           "Ivar iv = class_getInstanceVariable(cls, a.host_name.c_str());" in src),
          (True, True, True, True))


@tier("anywhere")
def check_a_framework_ivar_import_gets_a_slot() -> None:
    """A framework class's ivar offset symbol is bound to a slot of the guest's.

    The frameworks of the first SDKs exported `_OBJC_IVAR_$_<Class>.<ivar>`
    for their own classes, and a subclass could store into a superclass's ivar
    by name: a load of the symbol's word and a store at self plus it. Nothing
    bound such a symbol, an unbound data symbol reads as zero, and the store
    went over the instance's isa -- an object that could not be added to a
    view, answered none of its class's selectors, and ended the process when
    its pool released it. The framework's own ivar is at another offset and
    another width here, so the guest gets room of its own past the native
    superclass, at one offset for every class of its own below the framework
    class. m32run --protos drives the store and the load; this reads the
    parts that only the placing and UIKit's classes reach.
    """
    print("\na framework ivar the guest reaches directly")
    src = read_source("core/src/bridge/objc_bridge.mm")
    bind = src[src.index("int ObjCBridge::bindDataSymbols(const Import* asked) {"):]
    bind = bind[:bind.index("\n}\n")]
    check("the import's sites are given the cell, ahead of the general rules",
          bind.index("if (uint32_t cell = frameworkIvarCell(imp.symbol)) {")
          < bind.index('if (imp.symbol == "___NSArray0__" ||')
          < bind.index("named = byInspection(imp.symbol);")
          and "memory_.write<uint32_t>(imp.sites[i], cell + imp.addend(i));" in bind, True)
    check("...and the offsets are placed once every import has been seen",
          bind.index("if (uint32_t cell = frameworkIvarCell(imp.symbol)) {")
          < bind.index("\n    if (!asked) layOutFrameworkIvars();\n"), True)
    cell = src[src.index("uint32_t ObjCBridge::frameworkIvarCell(const std::string& symbol) {"):]
    cell = cell[:cell.index("\n}\n")]
    check("only a framework's class is answered for, never one of the guest's",
          "if (!owner || isSynthesisedClass((const void*)owner) ||" in cell
          and "cls_name != class_getName(owner))" in cell, True)
    check("...and the isa is offset zero on both sides",
          'if (ivar != "isa")' in cell, True)
    lay = src[src.index("void ObjCBridge::layOutFrameworkIvars() {"):]
    lay = lay[:lay.index("\n}\n")]
    check("the room starts past the largest native superclass the image's classes have",
          ("base = std::max(base, class_getInstanceSize((Class)imp.owner));" in lay,
           'image->findSection("__DATA", "__objc_classlist")' in lay,
           "at = memory_.read<uint32_t>(at + kClassSuperclass);" in lay,
           "if (native && object_isClass((id)native) && owned((const void*)native))" in lay,
           "base = std::max(base, class_getInstanceSize(native));" in lay),
          (True, True, True, True, True))
    check("...kept with the app's classes, so a relaunch is given the same offsets",
          "ClassRealm::FrameworkIvars& plan = g_realms[guest_bundle_path_].framework_ivars;" in lay
          and "if (!plan.base) {" in lay
          and "memory_.write<uint32_t>(imp.cell, known->second);" in lay, True)
    check("...and never grown once a class has been made with it",
          lay.index("if (plan.carried) {") < lay.index("plan.size += frameworkIvarRoom("),
          True)
    check("...with a line that names the class and the ivar",
          '"ios32: the guest reaches %s\'s %s directly; it gets a slot of "' in lay, True)
    room = src[src.index("void ObjCBridge::addFrameworkIvarRoom(void* cls_v, void* native_super) {"):]
    room = room[:room.index("\n}\n")]
    check("a class is padded from its native superclass's end to where the room starts",
          ("const size_t ends = class_getInstanceSize(super);" in room,
           "if (ends > plan.base) {" in room,
           "const size_t bytes = plan.base + plan.size - ends;" in room,
           'class_addIvar(cls, "ios32_framework_ivars", bytes, 3, enc.c_str())' in room),
          (True, True, True, True))
    mat = src[src.index("void* ObjCBridge::materialiseClass(uint32_t guest_class, const Image& img, int depth) {"):]
    check("...when it is made, below a class that is not the guest's, ahead of its own ivars",
          mat.index("cls = allocateClassPairAsRegistered(super, reg_name.c_str(), 0);")
          < mat.index("if (!swift_class && isHandle(super_field))\n"
                      "            addFrameworkIvarRoom((void*)cls, (void*)super);")
          < mat.index("// Append the guest's own ivars."), True)
    pair = src[src.index('if (sym == "_objc_allocateClassPair") {'):]
    pair = pair[:pair.index('if (sym == "_class_setSuperclass") {')]
    check("...and a pair the guest makes at run time carries it too",
          "if (super && !isSynthesisedClass((const void*)super))\n"
          "                addFrameworkIvarRoom((void*)made, (void*)super);" in pair, True)
    listed = src[src.index('if (sym == "_class_copyIvarList") {'):]
    listed = listed[:listed.index("returnToGuest(interpreter, list);")]
    check("the room is not listed among the guest's ivars",
          'strcmp(iname, "ios32_framework_ivars") == 0' in listed, True)


@tier("anywhere")
def check_a_controller_asked_for_a_view_answers_with_its_view() -> None:
    """A view-only selector sent to a controller goes to its view.

    A guest may move each button's layer under a plain CALayer whose delegate
    is its view controller. Today's UIKit reads a view's superview through the
    layer tree for its safe area, found the controller, and sent it -bounds,
    which raised at the first touch.
    """
    print("\na controller asked for a view answers with its view")
    src = read_source("core/src/bridge/objc_bridge.mm")
    a = src.index("static dispatch_once_t controller_as_view_once;")
    body = src[a:src.index("static dispatch_once_t movie_once;", a)]
    check("forwardingTargetForSelector: hands UIView-only selectors to the loaded view",
          ("[UIView instancesRespondToSelector:asked] &&" in body,
           "![UIViewController instancesRespondToSelector:asked]" in body,
           "return self.view;" in body, "self.isViewLoaded" in body),
          (True, True, True, True))


@tier("anywhere")
def check_a_section_index_without_room_is_nothing() -> None:
    """A table's section index that cannot be measured yet is measured as
    nothing, not raised out of a CoreAnimation commit.

    A list may have an index of a few titles; today's UITableViewIndex, sized
    before the table had a height, read the first of no fitting titles and the
    raise took the launcher down.
    """
    print("\na section index without room is nothing")
    src = read_source("core/src/bridge/objc_bridge.mm")
    a = src.index("static dispatch_once_t table_index_once;")
    body = src[a:src.index("});", src.index("own(@selector(layoutSubviews))", a))]
    check("sizeThatFits: and layoutSubviews of UITableViewIndex contain the raise, on its own methods only",
          ("return CGSizeZero;" in body, "own(@selector(sizeThatFits:))" in body,
           "m != class_getInstanceMethod(class_getSuperclass(idx), sel)" in body),
          (True, True, True))


@tier("anywhere")
def check_a_guest_class_keeps_its_own_name() -> None:
    """A class's registered name is checked against the registered names only.

    The runtime's class-name hook answers a guest's lookups generously: a
    registered-looking name is tried at each of its underscores, so an old save
    file's `ios32_Foo` still finds Foo. Asked whether a name was *taken*, while
    the class of that name was being registered, it walked on past the app's
    prefix: `ios32_Some_Name_app_Module_StyleSheet` reached `StyleSheet`,
    another class of the same app, and every numbered form did too, so the
    class was registered as `swift_s1_...` and
    NSClassFromString(@"Module_StyleSheet") found nothing. Many apps of the
    corpus had classes named that way.

    And the bundle is in the guest's home, where a device kept it: a guest
    can open NSHomeDirectory() + "/Name.app/" and a file of its bundle.
    """
    print("\na guest class keeps its own name, and its home holds its bundle")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hook = src[src.index("BOOL guestClassForName(const char* name, Class* out) {"):]
    hook = hook[:hook.index("\n}\n")]
    check("the hook answers registered names only while a name is being chosen",
          hook.index("if (g_registered_only) return g_next_get_class")
          < hook.index("classForGuestName(name)"), True)
    helper = src[src.index("Class classRegisteredAs(const char* name) {"):]
    helper = helper[:helper.index("\n}\n")]
    taken = src[src.index("auto taken = [](const std::string& n) {"):]
    taken = taken[:taken.index("cls = allocateClassPairAsRegistered(super, reg_name.c_str(), 0);")]
    check("...and every check of a name in the registration asks that way",
          ("g_registered_only = true;" in helper
           and "bool classNameIsRegistered(const char* name) { return classRegisteredAs(name) != nil; }" in src,
           "return classNameIsRegistered(n.c_str());" in taken,
           "for (int n = 2; n < 64 && taken(reg_name); ++n) {" in taken,
           "if (taken(reg_name)) {" in taken,
           "objc_getClass(reg_name.c_str())" in taken),
          (True, True, True, True, False))
    # The guest's own objc_allocateClassPair asked the same question the
    # same way, and would have refused a name nothing holds.
    alloc = src[src.index('if (sym == "_objc_allocateClassPair") {'):]
    alloc = alloc[:alloc.index("returnToGuest(")]
    check("...and so does the guest's own objc_allocateClassPair",
          ("if (!classNameIsRegistered(reg.c_str())) {" in alloc,
           "if (!objc_getClass(reg.c_str())) {" in alloc),
          (True, False))
    # And the allocation itself, which looks the name up inside and reached
    # the hook too: "could not register guest class Module_StyleSheet".
    made = src[src.index("Class allocateClassPairAsRegistered(Class super, const char* name, size_t extra) {"):]
    made = made[:made.index("\n}\n")]
    check("...and the allocation asks only the registered names as well",
          ("g_registered_only = true;" in made,
           "made = allocateClassPairAsRegistered(super ? super : [NSObject class]," in alloc,
           "cls = allocateClassPairAsRegistered(super, reg_name.c_str(), 0);" in src),
          (True, True, True))
    home = src[src.index("std::string ObjCBridge::setGuestContainer(const std::string& bundle_id) {"):]
    home = home[:home.index("\n}\n")]
    check("the guest's home holds a link to its bundle, under the bundle's own name",
          ("[container stringByAppendingPathComponent:bundle.lastPathComponent]" in home,
           "createSymbolicLinkAtPath:link withDestinationPath:bundle" in home,
           '[leaf.pathExtension isEqualToString:@"app"]' in home),
          (True, True, True))


@tier("anywhere")
def check_an_empty_literal_is_a_variable() -> None:
    """__NSArray0__ and __NSDictionary0__ are variables holding the objects.

    The guest loads the site and loads through it; given the handle itself,
    the second load read the handle page and answered a class (an
    FBAudienceNetwork configuration was the class __NSDictionary0).
    """
    print("\nan empty literal is a variable")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('if (imp.symbol == "___NSArray0__" || imp.symbol == "___NSDictionary0__") {'):]
    arm = arm[:arm.index("continue;\n        }")]
    check("each site is given a cell that holds the singleton's handle",
          ("const uint32_t cell = allocGuest(4);" in arm,
           "memory_.write<uint32_t>(cell, handleFor((void*)empty));" in arm,
           "memory_.write<uint32_t>(imp.sites[i], cell + imp.addend(i));" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_shown_framework_controller_outlives_the_handles() -> None:
    """A framework controller whose view is in a window is not given back with the handles.

    A kept window still showed its UINavigationController's view; the
    controller went with the handles and the launcher's next alert reached it
    through the view.
    """
    print("\na shown framework controller outlives the handles")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// And a framework controller whose view is still in a window."):]
    arm = arm[:arm.index("// And a view with a dead object somewhere in its tree")]
    check("a non-guest controller with its view in a window is kept and counted",
          ("if (classDescendsFrom(nativeClassOf(obj), vc_class) && !ownsInstance(obj)) {" in arm,
           "++controllers_kept;" in arm, "owedFor(obj);" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_kept_window_keeps_its_navigation_stack() -> None:
    """The teardown's family walk passes through framework containers.

    A kept window held a UINavigationController whose guest child was taken
    apart; the launcher's next alert walked the children and died in
    objc_retain.
    """
    print("\na kept window keeps its navigation stack")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the walk starts at the guest windows' roots and walks through controllers that are not the guest's",
          ("for (void* w : guest_windows_) {" in src,
           "if (id root = [(UIWindow*)w rootViewController]) {" in src,
           "} else if (!classDescendsFrom((const void*)object_getClass(o), vc_class)) {" in src),
          (True, True, True))


@tier("anywhere")
def check_a_view_goes_to_its_later_controller() -> None:
    """A view given a second controller goes to the later one.

    A main nib may connect one EAGLView to two controllers' view outlets;
    today's UIKit raises on the second.
    """
    print("\na view goes to its later controller")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("static dispatch_once_t shared_view_once;"):]
    arm = arm[:arm.index("static dispatch_once_t movie_once;")]
    check("setView: clears the view's controller pointer when it is another's",
          ('Ivar owner_ivar = class_getInstanceVariable([UIView class], "_viewDelegate");' in arm,
           "if (owner && owner != self && ((UIViewController*)self).viewIfLoaded != view) {" in arm,
           "object_setIvar(view, owner_ivar, nil);" in arm),
          (True, True, True))


@tier("anywhere")
def check_a_tab_bar_controller_is_not_told_to_select_nil() -> None:
    """-setSelectedViewController:nil to a tab bar controller is not sent.

    iOS 4 and 5 took a nil selection; today's UIKit raises "only a view
    controller in the tab bar controller's list of view controllers can be
    selected". A guest can clear its tabs on the way to its first-launch
    welcome by setting the selection to nil and then the list, from its launch
    callback, and the raise ended the callback for every new user.

    A source check, and only that: UITabBarController is UIKit's, and the
    host this suite runs on has no UIKit.
    """
    print("\na tab bar controller is not told to select nil")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("// -setSelectedViewController:nil to a tab bar controller, which iOS 4"):]
    arm = arm[:arm.index("// A navigation controller pushed onto, or made the root of, another.")]
    flat = re.sub(r"\s+", " ", arm)
    check("only a nil selection, sent plainly to a tab bar controller or a descendant of one",
          ('if (!stret && !super && cpu.r[2] == 0 && '
           'strcmp(sel_name, "setSelectedViewController:") == 0 && '
           'classDescendsFrom(receiverNativeClass(), objc_getClass("UITabBarController"))) {'
           in flat),
          True)
    check("...is answered as a void send and never reaches UIKit",
          ("returnToGuest(interpreter, 0);" in arm, "result.handled = true;" in arm,
           "++messages_;" in arm, "objc_msgSend" in arm),
          (True, True, True, False))
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("\n}\n")]
    check("...and the selector is one the block of special cases is entered for",
          '"setSelectedViewController:",' in gate, True)


@tier("anywhere")
def check_a_managed_tab_bar_keeps_its_controller_for_a_delegate() -> None:
    """A nib that gives a controller's tab bar another delegate still loads.

    A main nib of the first SDKs may connect the delegate outlet of the
    UITabBar inside its UITabBarController to the application's delegate.
    iPhone OS 2 took the connection; today's UIKit raises "Changing the
    delegate of a tab bar managed by a tab bar controller is not allowed."
    out of the nib's connections, and the app never launches.

    The raise is caught and the bar keeps the delegate it had. The first
    version caught it only where the bar's delegate was a UITabBarController
    at that moment, and on a simulator it did not take: the nib still raised
    and the fix's own line was never logged. So the test is read off the raise
    -- its name, and a reason that names a tab bar controller -- and off the
    new delegate, which is not one. It is made around UITabBar's setter, where
    the raise is whatever class below was sent it, and around its setter by
    key, -setValue:forKey:, which is a nib's connection's way to the setter
    and goes past it where Foundation looked the setter up first. The classes
    below UITabBar are not looked for: there are none, and to read every class
    of the process for them was up to a second of a launch.

    A source check: what this holds is that the test no longer asks the bar
    for its delegate before deciding, that both places are covered, and that
    what was seen is logged. The refusal itself is run on Mac Catalyst's
    UIKit by objc_standins.py's
    check_a_managed_tab_bar_refuses_another_delegate_by_key_too.
    """
    print("\na managed tab bar keeps its controller for a delegate")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("static dispatch_once_t tab_bar_delegate_once;"):]
    arm = arm[:arm.index("static dispatch_once_t table_index_once;")]
    refusal = arm[arm.index("BOOL (^refusal)(id) = ^BOOL(id raised) {"):]
    refusal = refusal[:refusal.index("\n        };\n")]
    # The name and the reason only through the rule: a raise that may not be
    # asked them (the guest's own exception class) is not UIKit's, and is
    # raised on. See check_a_caught_exception_is_asked_its_reason_through_the_rule.
    check("the raise is told by its name and by a reason that names a tab bar controller",
          ("return ios32::frameworkExceptionIs(raised, @selector(name),\n"
           "                                               NSInternalInconsistencyException) &&"
           in refusal,
           "ios32::frameworkExceptionSays(raised, @selector(reason),\n"
           '                                                 @"tab bar controller", '
           "NSCaseInsensitiveSearch);" in refusal,
           "e.name" in refusal or "e.reason" in refusal),
          (True, True, False))
    check("...and not by what the bar's delegate is, which is what did not take",
          ("delegate" in refusal, "self" in refusal), (False, False))
    setter = arm[arm.index("if (Method m = class_getInstanceMethod(bar, set_delegate)) {"):]
    setter = setter[:setter.index("// And the setter by key")]
    check("-setDelegate: is replaced around the original, inside a @try",
          ("dispatch_once(&tab_bar_delegate_once, ^{" in arm,
           'Class bar = objc_getClass("UITabBar");' in arm,
           "class_replaceMethod(bar, set_delegate, refused, method_getTypeEncoding(m));" in setter,
           setter.index("@try {") < setter.index("was(self, set_delegate, delegate);")
           < setter.index("} @catch (NSException* e) {")),
          (True, True, True, True))
    caught = setter[setter.index("} @catch (NSException* e) {"):]
    check("it is kept for that raise unless the new delegate is a tab bar controller, "
          "and raised on otherwise",
          ("refusal(e) && !ios32::objectOfKind(delegate, controller);" in caught,
           "if (!kept) @throw;" in caught,
           "self.delegate" in caught or "[self delegate]" in caught),
          (True, True, False))
    check("on UITabBar alone, without reading the process's classes",
          ("objc_copyClassList" in arm, "objc_getClassList" in arm), (False, False))
    keyed = arm[arm.index("// And the setter by key"):]
    check("...and around their setter by key, for the key delegate alone",
          ("SEL set_value = @selector(setValue:forKey:);" in arm,
           "if (Method m = class_getInstanceMethod(bar, set_value)) {" in keyed,
           keyed.index("@try {") < keyed.index("was(self, set_value, value, key);")
           < keyed.index("} @catch (NSException* e) {"),
           "const BOOL kept = refusal(e) &&" in keyed,
           '[key isEqualToString:@"delegate"] &&' in keyed,
           "!ios32::objectOfKind(value, controller);" in keyed,
           "if (!kept) @throw;" in keyed,
           "class_replaceMethod(bar, set_value, refused, method_getTypeEncoding(m));" in keyed),
          (True, True, True, True, True, True, True, True))
    check("...and never around UIKit's outlet connection, nor by its keys",
          ("UIRuntimeOutletConnection" in arm, '@"source"' in arm, '@"label"' in arm),
          (False, False, False))
    log = arm[arm.index("void (^said)("):]
    log = log[:log.index("SEL set_value = @selector(setValue:forKey:);")]
    check("what was seen is said once: the raise, the bar, the delegate it had and the new one",
          ("ios32::exceptionNameAndReasonForTheLog(e)," in log,
           'self ? object_getClassName(self) : "nil"' in log,
           'delegate ? object_getClassName(delegate) : "nil"' in log,
           '!asked ? "" : had ? object_getClassName(had) : "nil"' in log,
           "if ((kept ? kept_said : other_said)++ >= 1) return;" in log),
          (True, True, True, True, True))
    check("the delegate is left as it was: nothing is set after the raise",
          ("setDelegate:" in caught.replace('"-setDelegate:"', ""),
           "object_setIvar" in arm),
          (False, False))


@tier("mac")
def check_a_calendar_an_old_nib_holds_is_decoded() -> None:
    """An NSCalendar archived by iPhone OS 2 decodes inside a nib.

    The old archive is NS.identifier alone. Today's Foundation takes it for a
    damaged one -- error 4864 under the policy UIKit reads a nib with, after
    which every later decode of that unarchiver is nil -- and a main nib with
    a date picker in it came back with no object at all: no delegate, no
    window, no launch.

    m32run --archivedcalendar makes such an archive, between two strings, and
    reads it as it comes and through Ios32ArchivedCalendar under both failure
    policies; a calendar this system archived has to come back through the
    stand-in equal to what went in. That a nib's unarchiver is given the
    stand-in is UIKit's side and is read out of the source.
    """
    print("\na calendar an old nib holds is decoded")
    r = subprocess.run([str(M32RUN), "--archivedcalendar"], capture_output=True, text=True,
                       timeout=60)
    if r.returncode != 0:
        raise SystemExit(f"m32run --archivedcalendar failed:\n{r.stdout}\n{r.stderr}")
    got = dict(re.findall(r"^(\S[^:\n]*): (.*)$", r.stdout, re.M))
    check("this Foundation refuses the old archive, and what follows it is lost",
          (got.get("an old archive, as it comes"), got.get("...where a failure raises")),
          ("nothing; error NSCocoaErrorDomain 4864",
           "nothing; raised NSInvalidUnarchiveOperationException"))
    whole = "a gregorian calendar in the system's time zone; what follows it decoded; no error"
    check("through the stand-in it is a gregorian NSCalendar, under either policy",
          (got.get("an old archive, through the stand-in"),
           got.get("...where a failure raises, the same")),
          (whole, whole))
    check("a time zone it was written with is kept, and so is another calendar's identifier",
          got.get("one with a time zone"),
          "a buddhist calendar in Pacific/Kiritimati; what follows it decoded; no error")
    check("no identifier, or one no calendar has, is the gregorian calendar",
          (got.get("one with no identifier"), got.get("one with an identifier nothing has")),
          (whole, whole))
    today = ("a japanese calendar in Pacific/Kiritimati, equal to the one archived; "
             "what follows it decoded; no error")
    check("a calendar this system archived comes back as it went in, either way",
          (got.get("a calendar of today's, as it comes"),
           got.get("a calendar of today's, through the stand-in")),
          (today, today))
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("static dispatch_once_t swapper_once;"):]
    arm = arm[:arm.index("quietTheStore();")]
    check("a keyed unarchiver asked for a nib's own key is given the stand-in, and no other",
          ('const bool keyed = strcmp(coder_name, "NSKeyedUnarchiver") == 0;' in arm,
           'if (keyed && [key hasPrefix:@"UINib"] &&' in arm,
           "[self isKindOfClass:[NSKeyedUnarchiver class]]) {" in arm,
           "[(NSKeyedUnarchiver*)self setClass:[Ios32ArchivedCalendar class]" in arm,
           'forClassName:@"NSCalendar"];' in arm,
           arm.index('forClassName:@"NSCalendar"];')
           < arm.index("id got = was(self, @selector(decodeObjectForKey:), key);")),
          (True, True, True, True, True, True))
    cls = src[src.index("@implementation Ios32ArchivedCalendar"):]
    cls = cls[:cls.index("@end")]
    check("an archive with a locale is the framework's own to decode",
          ('if ([coder containsValueForKey:@"NS.locale"])' in cls,
           "return (id)[[NSCalendar alloc] initWithCoder:coder];" in cls),
          (True, True))


@tier("anywhere")
def check_a_navigation_root_goes_through_the_designated_initialiser() -> None:
    """initWithRootViewController: runs a guest subclass's initWithNibName:bundle:.

    The era's UIKit made a navigation controller through its designated
    initialiser and pushed the root after; today's goes around it. A subclass
    may note in its own initWithNibName:bundle: whether it is on a phone, and
    with that unset its nibs are looked for in an iPad bundle an iPhone app
    does not ship.
    """
    print("\na navigation root goes through the designated initialiser")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("static dispatch_once_t nav_root_once;"):]
    arm = arm[:arm.index("static dispatch_once_t shared_view_once;")]
    check("only a guest class that overrides initWithNibName:bundle: is made the era's way",
          ("ObjCBridge* b = ObjCBridge::live()" in arm,
           "b->synthesised_classes_.count((const void*)k)" in arm,
           "class_getMethodImplementation(class_getSuperclass(k), by_nib)" in arm,
           "if (!overrides) return ((id(*)(id, SEL, id))was)(self, by_root, root);" in arm),
          (True, True, True, True))
    check("...through [self initWithNibName:nil bundle:nil], then the root pushed",
          ("objc_msgSend)(self, by_nib, nil, nil);" in arm,
           "pushViewController:root animated:NO]" in arm),
          (True, True))


@tier("anywhere")
def check_a_swift_instance_is_as_big_as_its_class_says() -> None:
    """A Swift class made through +allocWithZone: gets the guest's instance size.

    Its stored properties sit at constant offsets after SwiftObject's twelve
    bytes; the host class can be narrower: an instance given 16 bytes for a
    class of 20 reads its last property out of the next block.
    """
    print("\na Swift instance is as big as its class says")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("id guestAllocWithZone(id self, SEL cmd, void* zone) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the Swift block takes the larger of the host's and the guest's size",
          "if (meta || fixed)\n        size = std::max<size_t>(size, g_bridge->guestDeclaredSize((const void*)cls));" in fn,
          True)
    size = src[src.index("uint32_t ObjCBridge::guestDeclaredSize(const void* cls) const {"):]
    size = size[:size.index("\n}\n")]
    shell = src[src.index("uint32_t ObjCBridge::guestShellFor(void* obj) {"):]
    shell = shell[:shell.index("\n}\n")]
    check("...read off the class_ro_t, as the shell's size is",
          ("return memory_.read<uint32_t>(ro + kRoInstanceSize) +" in size,
           "if (const uint32_t declared = guestDeclaredSize(guest_cls)) bytes = declared;" in shell),
          (True, True))


@tier("anywhere")
def check_a_shadow_above_a_guest_class_is_that_class() -> None:
    """A shadow class's superclass is the guest's own class_t where the guest made it.

    Core Data's dynamic subclass for an entity sits under the guest's Swift
    class; its shadow's chain led only to more shadows, and Swift's `as!` to an
    array of that class failed on every fetched object.
    """
    print("\na shadow above a guest class is that class")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("uint32_t ObjCBridge::guestShadowClass(void* cls_v) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the superclass word is synthesised_guest_'s class_t when there is one",
          ("auto own = synthesised_guest_.find((const void*)super);" in fn,
           "memory_.write<uint32_t>(shadow + kClassSuperclass, up);" in fn,
           "memory_.write<uint32_t>(shadow + kClassSuperclass, super ? guestShadowClass((void*)super) : 0);" in fn),
          (True, True, False))


@tier("anywhere")
def check_getopt_reads_the_guest_argv() -> None:
    """getopt parses a guest argv, as BSD's does.

    A guest calls it as it finishes launching, and without a bridge stops
    there.
    """
    print("\ngetopt reads the guest argv")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("the guest's own optind and friends are getopt's where it imports them",
          ('imp.symbol == "_optind" || imp.symbol == "_opterr" ||' in src,
           "if (imp.symbol == \"_optind\") { oc.optind = addr; memory_.write<uint32_t>(addr, 1); }" in src),
          (True, True))


@tier("anywhere")
def check_a_guest_instance_reaches_a_root_replacement() -> None:
    """A guest's replacement of an NSObject method runs for the guest's own instances.

    Host code calling a replaced -[NSObject init] is answered by the original,
    because the launcher's and the frameworks' objects must not run guest
    code. A guest view controller is initialised by UIKit, though, and its
    -[NSObject init] is where AppleGuice injects: answered by the original, a
    controller never gets what it is injected with, and what it sends there
    goes to nil.
    """
    print("\na guest instance reaches a root replacement")
    src = read_source("core/src/bridge/objc_bridge.mm")
    belongs = src[src.index("bool ObjCBridge::belongsToTheGuest(const void* obj) const {"):]
    belongs = belongs[:belongs.index("\n}\n")]
    check("the root arm declines only for an object no guest class is behind",
          ("if (known == 1 && !b->belongsToTheGuest((const void*)self_obj)) {" in src,
           "object_isClass(o) ? (Class)o : object_getClass(o)" in belongs,
           "if (isSynthesisedClass((const void*)k)) return true;" in belongs),
          (True, True, True))


@tier("anywhere")
def check_a_managed_guest_object_is_a_shell() -> None:
    """Core Data's instances of the guest's own classes reach the guest as shells.

    Core Data allocates them on the native heap, so a handle was all the guest
    had, and its synthesised getters and objc_setProperty read and wrote the
    handle table: a timer property read back as a placeholder string, and was
    sent -invalidate.
    """
    print("\na managed guest object is a shell")
    src = read_source("core/src/bridge/objc_bridge.mm")
    mo = src[src.index("bool ObjCBridge::managedObjectOfAGuestClass(const void* cls) const {"):]
    mo = mo[:mo.index("\n}\n")]
    shell = src[src.index("uint32_t ObjCBridge::guestShellFor(void* obj) {"):]
    shell = shell[:shell.index("uint32_t ObjCBridge::guestShadowClass(void* cls_v) {")]
    check("a managed object with a guest class above it is given a shell outside Swift guests too",
          ("if (!swift_present_ && obj_class && managedObjectOfAGuestClass(obj_class)) {" in src,
           "if (k == managed) return guest;" in mo,
           "if (isSynthesisedClass((const void*)k)) guest = true;" in mo),
          (True, True, True))
    check("...laid out as the nearest guest class, with room for its relocated ivars",
          ("if (own == synthesised_guest_.end() && managedObjectOfAGuestClass(cls)) {" in shell,
           "bytes, static_cast<uint32_t>(class_getInstanceSize((Class)guest_cls)));" in shell),
          (True, True))


@tier("anywhere")
def check_a_selection_that_follows_a_scroll() -> None:
    """The assistant a modern text view leaves behind, and what it walks.

    A UITextView today builds a private _UITextInteractionEditMenuAssistant,
    and the assistant registers for UITextSelectionWillScroll and
    UITextSelectionDidScroll so an open edit menu slides with the text under
    it. It holds the _UITextLayoutCanvasView it was built over without
    retaining it, and UIKit replaces that canvas whenever it lays the text out
    again -- so the assistant outlives several of them and is told about none.
    Both names are posted by -[UIScrollView _scrollViewWillBeginDragging], for
    any scroll view in the process, so a drag of anything at all afterwards
    reaches the assistant and -[UIView _containsView:] walks a freed layer.

    Measured: a panel of text, closed, and then either a drag of the panel's
    own text or a drag of some other list, took the host down inside UIKit.
    IOS32_LAYERWATCH named the address NSZombieEnabled reported -- a layer
    freed as _UITextLayoutCanvasView's -- which is how the assistant was found
    at all.

    The same helper family takes the host down a second way: a game running,
    the phone locked or the app put away, and the host aborts. -[UIApplication
    _applicationDidEnterBackground] posts, a UITextSelectionDisplayInteraction
    answers, and -[UITextField _selectionClipRect] asks a freed field for its
    bounds -- by then a guest's own array holding one CTFeatureSetting, which
    is what the unrecognized selector names. IOS32_SELECTIONWATCH says that
    interaction registers for eleven names; the nine that happen while a field
    is being typed into are left alone, and only the lifecycle pair is refused.

    Six other shapes were measured first and none held: refusing the
    interaction in -addInteraction: (never called, UIKit installs it by a
    private route), holding the canvas from -didMoveToWindow, from
    -didMoveToSuperview, holding both, holding the view the assistant named,
    and holding every era text view for the session. Each left a later canvas
    to die. So the registration itself is refused, which is the one moment the
    assistant can be reached: what it would do on those two names is move a
    menu, and an era text view has no selection to put one over.
    """
    print("\na selection that follows a scroll")
    src = read_source("core/src/bridge/objc_bridge.mm")
    at = src.index("static dispatch_once_t selection_once;")
    body = src[at:src.index("method_setImplementation(m, now);", at)]
    check("the registration is what is swizzled",
          "@selector(addObserver:selector:name:object:)" in body, True)
    check("...refused for the two names a selection follows",
          '@"UITextSelectionWillScroll"' in body
          and '@"UITextSelectionDidScroll"' in body, True)
    check("...and only for the class that leaves one behind",
          'strstr(cls, "TextInteraction")' in body
          and 'strstr(cls, "EditMenu")' in body, True)
    check("...the display interaction gives up the lifecycle pair",
          'strstr(cls, "TextSelectionDisplayInteraction")' in body
          and "UIApplicationDidEnterBackgroundNotification" in body
          and "UIApplicationWillEnterForegroundNotification" in body, True)
    check("...and keeps every other name it asked for",
          "Dictation" not in body and "ViewportLayout" not in body, True)
    check("...every other registration is passed on",
          body.count("((void (*)(id, SEL, id, SEL, NSString*, id))was)") == 1,
          True)
    check("...said out loud, on a budget",
          "++refused <= 8" in body, True)
    check("...only where UIKit exists",
          src[src.rindex("#if TARGET_OS_IPHONE", 0, at):at].count("#endif") == 0,
          True)


@tier("anywhere")
def check_a_session_keeps_its_managed_objects() -> None:
    """A managed object the handles hold is kept with its context.

    Its last release queues it on its context, which forgets it in a block
    on its own queue after the stop; one raised from
    -[_PFManagedObjectReferenceQueue _processReferenceQueue:] and Core Data's
    performBlock: rethrew it into the launcher's run loop.
    """
    print("\na session keeps its managed objects")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("size_t ObjCBridge::releaseHandles() {"):]
    body = body[:body.index("\n}\n")]
    ctx = body.index("++contexts_kept;")
    mo = body.index('static Class managed_class = objc_getClass("NSManagedObject");')
    check("releaseHandles keeps NSManagedObjects as it keeps their contexts",
          (ctx < mo, "++managed_kept;" in body[mo:mo + 400],
           "kept %zu managed object(s) the session's handles held" in body),
          (True, True, True))


@tier("anywhere")
def check_a_collection_holding_the_dead_is_kept() -> None:
    """A framework collection that holds something no longer an object is
    kept at the session's end, not released.

    Its last release releases every member, and libobjc reads a dead one's
    first word as a class: a stop that goes through -[__NSArrayM dealloc] into
    objc_release on such a word takes the launcher with it.
    """
    print("\na collection holding the dead is kept")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("size_t ObjCBridge::releaseHandles() {"):]
    body = body[:body.index("\n}\n")]
    probe = body[body.index("std::function<bool(const void*, int)> collectionHoldsTheDead"):]
    probe = probe[:probe.index("auto giveBack = [&]")]
    check("members are asked the careful way, two levels down, without a message",
          ("membersOf(const_cast<void*>(obj), cls," in probe,
           "!isNativeObject(m) || cfHeaderIsGone(m)" in probe,
           "depth < 2 && collectionHoldsTheDead(m, depth + 1)" in probe,
           "objc_msgSend" in probe),
          (True, True, True, False))
    give = body[body.index("auto giveBack = [&]"):]
    keep = give.index("if (collectionHoldsTheDead(obj, 0)) {")
    check("giveBack keeps such a collection before any release is paid",
          (keep < give.index("const long owed = owedFor(obj);"),
           "++collections_kept" in give[keep:keep + 300],
           body.index("auto membersOf = [&]") < body.index("auto giveBack = [&]"),
           "kept %zu collection(s) the session's handles held" in body),
          (True, True, True, True))


@tier("mac")
def check_a_send_that_is_out_keeps_what_it_uses_through_a_stop() -> None:
    """What a send waiting in a framework was made with outlives the end of the session.

    A guest's thread waited in +[NSURLConnection sendSynchronousRequest:
    returningResponse:error:] when its app was closed. The stop gave back every
    reference the handle table had, the request's among them, and five seconds
    later, the wait over, CFNetwork sent the freed request a message: the
    launcher went down, with nothing running. m32run --sendoutside ends a
    session with a thread of the guest's in such a wait.
    """
    print("\na send that is out keeps what it uses through a stop")
    # And with a table that holds nothing itself, as it does of what is first
    # handed over off the main thread: the guest's own are the stop's to give
    # back all the same.
    for held in ("turn", "never"):
        with tempfile.TemporaryDirectory() as tmp:
            image = asm_image(Path(tmp), "    .globl _f\n_f:  bx lr\n")
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--sendoutside"],
                               capture_output=True, text=True, timeout=120,
                               env={**os.environ, "IOS32_HANDLES_HELD": held})
        if r.returncode != 0:
            raise SystemExit(f"m32run --sendoutside failed:\n{r.stdout}\n{r.stderr[-2000:]}")
        said = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", r.stdout, re.M))
        check(f"the session ends while the send waits ({held})",
              (said.get("the send waits in the framework"),
               said.get("the session was stood down")), ("yes", "yes"))
        check("the stop lets go of what no send uses, and of the request once the send is back",
              (said.get("the stop let go of what no send uses"),
               said.get("...and not of the request that is out"),
               said.get("the framework finds it an object after its wait"),
               said.get("the send is back, and the request has gone")), ("yes",) * 4)


@tier("local")
def check_what_a_stop_leaves_is_given_back_later() -> None:
    """What a stop's give-back does not reach in its time is given back afterwards.

    The handle table's give-back at a session's end has two seconds, and what
    was left when they ran out was let go of unreturned. A session that made
    the same few dozen objects on every tick of its timer ended with four
    hundred thousand entries: the two seconds went on counting which
    collections hold what, 5,451 objects were given back, and seven gigabytes
    stayed in the launcher.

    What is left is kept in the stop's order and given back on later turns of
    the main thread by the same giveBack, and a launch finishes it before it
    makes anything. m32run --handlesleft stops a session of three hundred
    thousand objects with a fifth of a second for its stop.
    IOS32_GIVE_BACK_LATER=0 is the stop as it was.
    """
    print("\nwhat a stop leaves is given back later")

    def ask(mode: str, **env: str) -> dict[str, str]:
        base = {k: v for k, v in os.environ.items() if k != "IOS32_GIVE_BACK_LATER"}
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--handlesleft", mode],
                           capture_output=True, text=True, timeout=900,
                           env={**base, "IOS32_TRACE": "0", **env})
        if r.returncode != 0:
            raise SystemExit(f"m32run --handlesleft {mode} failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.index("what a stop's give-back leaves when its time runs out"):]
        return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))

    def ended(said: dict[str, str]) -> tuple[int, int]:
        m = re.fullmatch(r"(\d+) of (\d+)", said.get("objects that ended", ""))
        return (int(m.group(1)), int(m.group(2))) if m else (-1, -1)

    stop = {
        "the session was stood down": "yes",
        "the stop gave back some and not all": "yes",
        "...and left the rest for later turns": "yes",
        "......all of it": "yes",
        "a hundred of what was left died while they waited": "yes",
    }
    whole = {
        "nothing is left": "yes",
        "objects that ended": "300100 of 300100",
        "what was made where the dead were is untouched": "yes",
        "the host heap grew by less than 16 MB": "yes",
    }
    turns = ask("turns")
    check("a stop out of time leaves what it did not reach, all of it",
          {k: turns.get(k) for k in stop}, stop)
    check("...which the turns of the run loop give back, every object ended once",
          ({k: turns.get(k) for k in whole},
           turns.get("the run loop turned more than once while it was given back")),
          (whole, "yes"))
    launch = ask("launch")
    check("...or what a launch calls first does, before it returns",
          ({k: launch.get(k) for k in stop}, {k: launch.get(k) for k in whole}), (stop, whole))
    since = ask("since")
    check("beside a bridge made since, nothing more is released: the rest is let go of",
          ({k: since.get(k) for k in stop}, since.get("nothing is left"),
           0 < ended(since)[0] < ended(since)[1],
           since.get("what was made where the dead were is untouched")),
          (stop, "yes", True, "yes"))
    off = ask("turns", IOS32_GIVE_BACK_LATER="0")
    check("without the rule the stop leaves nothing for later and its objects stay",
          (off.get("...and left the rest for later turns"), off.get("nothing is left"),
           ended(off)[0] < ended(off)[1], ended(off)[1],
           off.get("the host heap grew by less than 16 MB")),
          ("no", "yes", True, 300100, "no"))
    src = read_source("core/src/bridge/objc_bridge.mm")
    rh = src[src.index("size_t ObjCBridge::releaseHandles() {"):]
    rh = rh[:rh.index("\n}\n")]
    check("the stop leaves an entry only while its bridge is the newest, with what the "
          "ledger said of it",
          ("const bool leaving = !later && givesBackLater() && g_bridge == this;" in rh,
           "if (leaving) left_for_later.push_back({obj, table, owedFor(obj), i});" in rh,
           "if (leaving) left_for_later.push_back({obj, table, owedFor(obj), 0});" in rh),
          (True, True, True))
    turn = rh[rh.index("if (later) {\n        std::vector<HandlesLeft::Entry>& entries"):]
    turn = turn[:turn.index("// Watched, and bounded in time.")]
    check("a later turn gives back through the stop's own giveBack, passing over the dead",
          ("giveBack(e.obj, e.table, e.index);" in turn,
           "died = later->died.count(e.obj) != 0;" in turn,
           "[(id)" in turn or "CFRelease" in turn,
           rh.index("auto giveBack = [&]") < rh.index("if (later) {\n        std::vector")),
          (True, True, False, True))
    check("...and the count of what holds what is off the clock only where the rest is kept",
          ("if (leaving) began += counting;" in rh,
           rh.index("table_inside = containedAmong(held);") < rh.index("if (leaving) began +=")),
          (True, True))
    forget = src[src.index("void ObjCBridge::forgetHandle(uint32_t handle, void* obj) {"):]
    forget = forget[:forget.index("\n}\n")]
    check("a reaper tells the entries left of a death, under the ledger's lock",
          forget.index("std::lock_guard<std::mutex> held(guest_owed_mutex_);")
          < forget.index("noteLeftHandleDied(obj);"), True)
    later = src[src.index("void ObjCBridge::giveBackOnALaterTurn() {"):]
    later = later[:later.index("\n}\n")]
    check("a turn that finds a bridge made since lets go of the rest",
          'g_bridge == b ? nullptr : "a session made since"' in later, True)
    launch_src = read_source("core/host/guest_runtime.mm")
    check("a launch finishes what is left before it makes its bridge",
          launch_src.index("    retireClosing();\n")
          < launch_src.index("ObjCBridge::finishGivingBack(10.0);")
          < launch_src.index("s->bridge = new ObjCBridge("), True)
    check("IOS32_GIVE_BACK_LATER=0 is read and is in the notes",
          ('getenv("IOS32_GIVE_BACK_LATER")' in src,
           "`IOS32_GIVE_BACK_LATER=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (True, True))


@tier("local")
def check_a_kept_class_has_its_superclass_made_first() -> None:
    """A class kept from an earlier launch has the guest class above it made first.

    A second launch of an app in one process is handed the classes the first
    one made, and makes them its own in the order of the class list -- which
    can have a class before the one it descends from. A fresh class makes the
    class above it before anything else; a kept one did not, so on the second
    launch that class was not yet this session's when the one below asked
    whether a guest class above answers -loadView for itself. The answer was
    no, the stand-in -loadView was added over a controller that inherits the
    guest's own, and the class outlives the session: every later launch's
    controller made a plain view, and the engine that builds its drawing
    surface in -loadView failed its own assertion for want of one.

    m32run --relaunchorder writes two such class_ts and makes them through two
    bridges that share their classes, as a relaunch does;
    IOS32_REUSED_SUPER_FIRST=0 is the order as it was.

    The PERFORM line's call sites and the eight lines each of a send carried
    to the main thread and of one made again there were the process's as well,
    so a second session said nothing where the first had spoken; they go back
    with the other trace budgets.
    """
    print("\na kept class has its superclass made first")
    src = read_source("core/src/bridge/objc_bridge.mm")
    mat = src[src.index("void* ObjCBridge::materialiseClass(uint32_t guest_class, const Image& img, int depth) {"):]
    kept = mat[mat.index("    if (!fresh) {\n        static const bool super_first"):]
    kept = kept[:kept.index("\n    if (fresh) {")]
    check("a kept class makes the guest class above it, a handle being nothing to make",
          ("const uint32_t kept_super = memory_.read<uint32_t>(guest_class + kClassSuperclass);" in kept,
           "if (super_first && kept_super && !isHandle(kept_super))\n"
           "            materialiseClass(kept_super, img, depth + 1);" in kept),
          (True, True))
    check("...before anything asks what a guest class above answers for itself",
          mat.index("materialiseClass(kept_super, img, depth + 1);")
          < mat.index("addGuestMethods((void*)cls, methods, false);")
          < mat.index("auto guest_owns = [&](SEL sel, IMP ours) {")
          < mat.index("synthesised_classes_.insert((const void*)cls);"), True)
    check("...and the walk is bounded as a fresh class's is",
          mat.index("if (depth > 32) {") < mat.index("const bool fresh = cls == nil;"), True)

    reset = src[src.index("void resetTrampolineTrace() {"):]
    reset = reset[:reset.index("\n}\n")]
    check("a new session has its PERFORM call sites and its main-thread hop lines back",
          ("performSaid().clear();" in reset,
           "g_main_thread_hops.store(0, std::memory_order_relaxed);" in reset,
           "g_main_thread_retries.store(0, std::memory_order_relaxed);" in reset),
          (True, True, True))
    check("...which are what the two lines count by, and nothing function-static",
          ("std::set<uint32_t>& said = performSaid();" in src,
           "static std::set<uint32_t> said;\n        std::lock_guard" in src,
           "if (g_main_thread_hops.fetch_add(1, std::memory_order_relaxed) < 8) {" in src,
           "if (g_main_thread_retries.fetch_add(1, std::memory_order_relaxed) < 8) {" in src,
           "static std::atomic<uint64_t> hops{0};" in src),
          (True, False, True, True, False))
    ctor = src[src.index("ObjCBridge::ObjCBridge(GuestMemory& memory, const Loader& loader)"):]
    check("...put back where a session begins",
          "resetTrampolineTrace();" in ctor[:ctor.index("isaClassMask();")], True)

    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a class listed before the one it descends from, launched twice"

    def lines(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_REUSED_SUPER_FIRST", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--relaunchorder"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --relaunchorder failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find(title):]
        return dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out, re.M))

    on = lines({})
    off = lines({"IOS32_REUSED_SUPER_FIRST": "0"})
    check("a first launch makes the class above with the one listed before it, in both arms",
          (on.get("first: the class is made"), on.get("first: the one above too"),
           on.get("first: above is its super"),
           off.get("first: the one above too"), off.get("first: above is its super")),
          ("yes", "yes", "yes", "yes", "yes"))
    check("a second launch is handed the same two classes",
          (on.get("second: the class is kept"), on.get("second: above is kept"),
           on.get("second: still its super"), on.get("second: its method is there"),
           off.get("second: the class is kept"), off.get("second: above is kept")),
          ("yes", "yes", "yes", "yes", "yes", "yes"))
    check("...and has the class above before it looks at the one below",
          on.get("second: the one above too"), "yes")
    check("with IOS32_REUSED_SUPER_FIRST=0 it has it only at its own place in the list",
          (off.get("second: the one above too"), off.get("second: above, in its turn")),
          ("no", "yes"))


@tier("local")
def check_a_second_launch_knows_the_apps_classes_by_their_prefix() -> None:
    """A second launch has its app's class prefix from the start, as the first did.

    The prefix an app's classes are registered under was filled on its first
    asking, and on a first launch that is materialiseClass naming the first
    class. A second launch of the app in one process is handed the classes the
    first one made and names none, so nothing had asked by the time a
    controller was presented; guestOwnsController read the member itself, an
    empty prefix matched every class name, and every controller anyone
    presented was taken for the guest's. A crawl's second session of an app
    had UIKit's image picker marked as the guest's presentation by the hook on
    -presentViewController:animated:completion:, where its first session had
    not.

    The prefix is set with the bundle path now, and the class names are
    compared through isThisAppsClassName. m32run --relaunchprefix makes one
    class through a bridge, is handed it by a second over the same memory and
    bundle path, and asks each, after its class is made or kept, whether a
    framework controller's class and the app's own are the app's.
    """
    print("\na second launch knows the app's classes by their prefix")
    src = read_source("core/src/bridge/objc_bridge.mm")
    header = read_source("core/include/ios32/objc_bridge.h")
    prefix = src[src.index("const std::string& ObjCBridge::classPrefix() const {"):]
    prefix = prefix[:prefix.index("\n}\n")]
    check("the prefix is answered as it stands, never filled on asking",
          prefix.split("{", 1)[1].strip(), "return class_prefix_;")
    path = src[src.index("void ObjCBridge::setGuestBundlePath(const std::string& path) {"):]
    path = path[:path.index("\n}\n")]
    set_at = path.find("class_prefix_ = classPrefixFor(path);")
    check("...set with the bundle path, ahead of its first way out",
          (set_at >= 0, 0 <= set_at < path.find("return;")), (True, True))
    check("...and the bare prefix until then, with nothing mutable about it",
          ('std::string class_prefix_ = "ios32_";' in header,
           "mutable std::string class_prefix_" in header),
          (True, False))
    # The member has one writer and one reader, so nothing can read it before
    # it is set: a direct read is what a second launch found empty.
    check("...read by classPrefix() alone",
          src.count("class_prefix_"), 2)
    owns = src[src.index("bool ObjCBridge::guestOwnsController("):]
    owns = owns[:owns.index("\n}\n")]
    check("guestOwnsController asks isThisAppsClassName of each controller in the tree",
          "if (isThisAppsClassName(class_getName([vc class]))) {" in owns, True)
    named = src[src.index("bool ObjCBridge::isThisAppsClassName(const char* name) const {"):]
    named = named[:named.index("\n}\n")]
    check("...which asks classPrefix(), and takes no prefix for one that matches nothing",
          ("const std::string& mine = classPrefix();" in named, "!mine.empty()" in named),
          (True, True))

    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "an app's class prefix, and whose controller is whose, launched twice"
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--relaunchprefix"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --relaunchprefix failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find(title):]
    said = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    want = "ios32_com_example_relaunch_prefix_"
    check("a first launch makes the class, and a second is handed the same one",
          (said.get("first: the class is made"), said.get("second: the class is kept")),
          ("yes", "yes"))
    check("both launches have the app's own prefix",
          (said.get("first: the prefix"), said.get("second: the prefix")), (want, want))
    check("...which is what the class is registered under",
          (said.get("first: registered as"), said.get("second: registered as")),
          (want + "Ios32RelaunchPrefixController",) * 2)
    check("a framework's controller is not the app's, on either launch",
          (said.get("first: a framework's is the app's"),
           said.get("second: a framework's is the app's")), ("no", "no"))
    check("...and the app's own controller is, on both",
          (said.get("first: the guest's is the app's"),
           said.get("second: the guest's is the app's")), ("yes", "yes"))


def _isa_write() -> tuple[dict[str, dict[str, str]], int]:
    """What `m32run --isawrite` said, by pair of classes and then by label, and its exit status.

    A run that does not reach its end -- a send that read a class out of
    something that is no class ends in a fault in the host -- is said here
    with the end of its output, and what it had said by then is read as
    usual: the caller's checks fail by name, where raising ended the suite.
    """
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--isawrite", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    if r.returncode != 0:
        tail = out.splitlines()[-40:] + r.stderr.splitlines()[-15:]
        print(f"  m32run --isawrite exited {r.returncode}; the end of what it said:")
        print("\n".join(f"    {line}" for line in tail))
    at = out.find("an isa the guest wrote into its own instance")
    said: dict[str, dict[str, str]] = {}
    for part in re.split(r"^ (?=\S)", out[at:] if at >= 0 else "", flags=re.M)[1:]:
        title, _, body = part.partition("\n")
        said[title.strip()] = dict(re.findall(r"^  (\S.{0,40}?)\s\s+(\S.*)$", body, re.M))
    return said, r.returncode


@tier("local")
def check_an_isa_the_guest_wrote_reclasses_its_instance() -> None:
    """An instance whose isa the guest overwrote with one of its classes is of that class.

    32-bit manual-retain code could write `self->isa = X`, and on the device's
    runtime, where an isa was one pointer, that reclassed the object. An XML
    library of the time does it in the initialiser of every node: allocate the
    base class, then store the element class or the document class into the
    isa according to what was parsed, and autorelease the result. Here the
    instance is the host's and its isa is eight bytes -- the class, the retain
    count and flags -- so the store replaced the low half and left a word that
    names no class: the -autorelease was refused as "guest bytes rather than
    an object", which ended the callback reading the document.

    m32run --isawrite makes an instance of a class with an ivar, retains it,
    writes a subclass's word over the first four bytes as the guest's store
    does and sends it what a guest sends, for a class laid out as an image
    holds one (whose word is its class_t's address) and for one made at run
    time (whose word is a handle). The send is answered, the instance is the
    subclass's to the guest and to the runtime, its retain count and its ivar
    are what they were, and it can be written back. A metaclass, a class the
    block is too small for, and the same words where no instance of the
    session's is are refused as before.

    Then the same stores where the word each leaves, read as one host
    address, points at a metaclass pointer. That is what the high half the
    store keeps and the guest's word below it named in one run of a few
    hundred: the word passed for a class made at run time, it was taken for
    the instance's class, and the send faulted in class_getName on it. The
    probe plants it every time -- a page where the word points, a metaclass
    pointer where its class bits name, and the instance's class bits in the
    high half set to match -- and the subclass's store is answered and
    reclasses the instance as before, and a metaclass and a longer class are
    refused as before.

    And under the same planting, the two things that are not a packed isa of a
    live instance, which nothing tells from an object but the class read out
    of the word: the same eight bytes where no instance is, refused as guest
    bytes, and an instance whose isa was a plain pointer, reclassed by the
    store. Each passed for an object of the planted "class" while a class in
    the guest's window could be vouched for by its shape.
    """
    print("\nan isa the guest wrote reclasses its instance")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("BridgeResult ObjCBridge::msgSendBody("):]
    stored = body[body.index("    auto classTheGuestStored = [&](uint32_t word, uint32_t at) -> Class {"):]
    stored = stored[:stored.index("    // Counted here, where every send passes exactly once")]
    arm = body[body.index("    // An instance whose isa the guest wrote itself:"):]
    arm = arm[:arm.index("    // An instance the guest made by hand:")]
    check("only a class the instance may become: no metaclass, no Swift metadata, room for it",
          ("!class_isMetaClass(cls)" in stored,
           "!swiftMetadataFor((const void*)cls)" in stored,
           "class_getInstanceSize(cls) <= room" in stored),
          (True, True, True))
    check("...its isa rebuilt around what the store left, then the runtime told",
          ("const uint64_t kept = isa & ~mask & 0xffffffff00000000ull;" in stored,
           "isa = kept ? (kept | named | 1u) : (uint64_t)(uintptr_t)cls;" in stored,
           stored.index("memcpy(obj, &isa, sizeof isa);")
           < stored.index("object_setClass((id)obj, cls);")),
          (True, True, True))
    # Told by its shape before the census reads a class out of the word, and
    # for a live instance of the session's only: a word that names no class
    # the instance may have is no object for the send, and nothing asks.
    check("a store into a packed isa is seen by its shape, ahead of the census",
          ("if (__builtin_expect(!(isa & 1), 0) &&\n"
           "                (isa & ~isaClassMask() & 0xffffffff00000000ull) && isLiveGuestInstance(p)) {"
           in stored,
           "stored_isa = p;" in stored,
           body.index("isLiveGuestInstance(p)) {") < body.index("const SendKey key{census_class, sel_name};")),
          (True, True, True))
    check("...and the arm keeps the store into a plain pointer, of a live instance messageable() refused",
          ("!receiverIsObject() && (const void*)receiver != stored_isa" in arm,
           "!(memory_.read<uint64_t>(recv_handle) & ~isaClassMask() & 0xffffffff00000000ull)" in arm,
           "isLiveGuestInstance(memory_.host(recv_handle))" in arm,
           "classTheGuestStored(memory_.read<uint32_t>(recv_handle), recv_handle)" in arm),
          (True, True, True, True))
    # A plain pointer's store reaches that arm only if its word -- like the
    # guest's bytes -- cannot pass for a class by its shape.
    check("...and nothing in the guest's window passes for a class by its shape",
          ("return nativeClassInIsa(isa, mayBeRuntimeMade(obj));" in src,
           "return isRegisteredClass(cls) || (mayBeRuntimeMade(obj) && isRuntimeMadeClass(cls));"
           in src,
           "if (p != stored_isa) census_class = nativeClassInIsa(isa, false);" in body),
          (True, True, True))
    if not PRIMARY_IMAGE.exists():
        print("  (no image; skipped)")
        return
    said, status = _isa_write()
    check("m32run --isawrite runs to its end", status, 0)
    for pair in ("an image's class", "a class made at run time"):
        got = said.get(pair, {})
        check(f"{pair}: the first send after the store is answered, by the instance",
              (got.get("the classes"), got.get("the first send after the store"),
               got.get("...which answers")),
              ("made", "answered", "the instance"))
        check("...it is the subclass's, to the guest and to the runtime",
              (got.get("-class"), got.get("the runtime's class of it")),
              ("the subclass", "the subclass"))
        check("...with the retain count and the ivar it had",
              (got.get("its retain count, before and after"), got.get("its ivar")),
              ("2 then 2", "kept"))
        check("...and the base written back is the base again",
              (got.get("the base written back"), got.get("...the runtime's class of it")),
              ("answered", "the base"))
        check("...a metaclass, a longer class and bytes that are no instance are refused",
              (got.get("a metaclass written"), got.get("a class longer than the block"),
               got.get("the same words where no instance is")),
              ("refused: is guest bytes",) * 3)
    for pair in ("an image's class", "a class made at run time"):
        got = said.get(f"{pair}, a metaclass where the word points", {})
        check(f"{pair}, the word the store leaves pointing at a metaclass: the send is answered",
              (got.get("the page"), got.get("its isa"), got.get("the first send after the store"),
               got.get("...which answers")),
              ("planted", "packed", "answered", "the instance"))
        check("...it is the subclass's, to the guest and to the runtime",
              (got.get("-class"), got.get("the runtime's class of it")),
              ("the subclass", "the subclass"))
        check("...and a metaclass and a longer class stored over such a word are refused",
              (got.get("a metaclass written"), got.get("a class longer than the block")),
              ("refused: is guest bytes",) * 2)
        check("...the same words where no instance is are refused, as guest bytes",
              got.get("the same words where no instance is"), "refused: is guest bytes")
        check("...and a store into a plain pointer isa reclasses its instance",
              (got.get("a plain pointer isa stored over"), got.get("...answering with"),
               got.get("...its -class")),
              ("answered", "the instance", "the subclass"))


@tier("mac")
def check_a_class_is_told_without_reading_every_class() -> None:
    """Whether an address is a class, and what the protocols say of a method,
    were each answered by reading everything the process has: 65,000 classes
    each time an image had come or an address had a class's shape, and 12,600
    protocols on the main thread at the first of a guest's methods. On an iPad
    that was 1.0 s and 0.6 s of a first launch, and 0.07 s for every reading
    of the classes after it.

    A class an image brought is now told by the address and its name; the list
    is read for what is on the heap -- a class made as the process runs -- and
    for a word that only looks like one. The protocols are read off the main
    thread as the host starts, and the first question adds those that have
    come since.

    m32run --runtimeasks asks both of this Mac's runtime and counts."""
    print("\na class is told without reading every class")
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "a.s").write_text("    .syntax unified\n    .text\n    .globl _a\n_a:\n    bx lr\n")
        subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0",
                        "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                        str(ROOT / "tools/inject/libSystem.tbd"), str(t / "a.s"), "-o", str(t / "a.dylib")],
                       check=True, capture_output=True, timeout=120)
        subprocess.run([str(M32RUN), "--build-image", str(t / "a.dylib"), str(t / "a.i32")], check=True,
                       capture_output=True, timeout=120)
        r = subprocess.run([str(M32RUN), str(t / "a.i32"), "--classes", "0", "--runtimeasks"], capture_output=True,
                           text=True, timeout=300)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = re.findall(r"^  (\S.*?) \((-?\d+)\)\s+(-?\d+)$", out, re.M)
    for what, want, got in said:
        check(what, int(got), int(want))
    check("it was asked all of it", (r.returncode, len(said)), (0, 16))
    host = read_source("core/host/guest_runtime.mm")
    app = (ROOT / "ios32/Ios32App.swift").read_text()
    start = app[app.index("struct Ios32App: App {"):app.index("var body: some Scene {")]
    check("the host has the protocols read as it starts, except where it is m32run's --aldiff",
          ("+ (void)readAhead {\n    ObjCBridge::readProtocolsAhead();\n}" in host,
           "init() {\n        if !Ios32Runtime.alDiffRequested() { Ios32Runtime.readAhead() }\n    }" in start),
          (True, True))


# A guest's class whose accessors have the names of a framework's: one of another kind, one of the same.
_CLASS_WITH_OUTLETS = """
typedef struct objc_object *id;
typedef struct objc_selector *SEL;
__attribute__((objc_root_class)) @interface NSObject @end
@interface NSOperation : NSObject @end
@interface Ios32ProbeOutlets : NSOperation { id _held; int _asked; } @end
@implementation Ios32ProbeOutlets
- (id)threadPriority { _asked++; return _held; }
- (void)setThreadPriority:(id)outlet { _held = outlet; }
- (long)queuePriority { return 77; }
@end
"""

# And names its frameworks took since: see check_an_accessor_that_only_shares_a_name.
_CLASS_WITH_LATER_NAMES = _CLASS_WITH_OUTLETS + """@interface NSURLRequest : NSObject @end
@interface NSMutableURLRequest : NSURLRequest @end
@interface Ios32ProbeTaken : NSMutableURLRequest { int _number; id _object; } @end
@implementation Ios32ProbeTaken
- (int)attribution { return _number; }
- (void)setAttribution:(int)number { _number = number; }
- (id)cookiePartitionIdentifier { return _object; }
- (void)setCookiePartitionIdentifier:(id)object { _object = object; }
@end
@implementation NSMutableURLRequest (Own)
- (signed char)assumesHTTP3Capable { return 5; }
@end
@interface NSArray : NSObject @end
@interface NSMutableArray : NSArray @end
@implementation NSMutableArray (Own)
- (id)differenceFromArray:(id)other { return other; }
@end
"""

_FOUNDATION_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/System/Library/Frameworks/Foundation.framework/Foundation'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ __objc_empty_cache, __objc_empty_vtable, dyld_stub_binder ]
    objc-classes: [ NSObject, NSOperation ]
...
"""


def _class_image(where: Path, source: str, stub: str = _FOUNDATION_STUB) -> Path:
    """An image of `source`, Objective-C that declares the framework classes it derives from, in the directory `where`."""
    (where / "a.m").write_text(source)
    (where / "Foundation.tbd").write_text(stub)
    subprocess.run(["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-dynamiclib",
                    "-nostdlib", "-Os", "-Wl,-no_adhoc_codesign", "-install_name", "@executable_path/a.dylib",
                    str(where / "Foundation.tbd"), str(where / "a.m"), "-o", str(where / "a.dylib")],
                   check=True, capture_output=True, timeout=120)
    subprocess.run([str(M32RUN), "--build-image", str(where / "a.dylib"), str(where / "a.i32")], check=True,
                   capture_output=True, timeout=120)
    return where / "a.i32"


# A thread of the guest's started twice. Each function answers one word: what
# came of it in the tens (1 the second -start came back), the runs of its body
# in the ones.
_THREAD_AGAIN = """
typedef signed char BOOL;
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@interface NSThread : NSObject
+ (void)sleepForTimeInterval:(double)seconds;
- (id)initWithTarget:(id)target selector:(SEL)selector object:(id)object;
- (void)start;
- (void)cancel;
@end
// Not the object's own: its class is laid out here, over a root of one word, so
// clang would write the offsets of its fields into the code.
static volatile int runs, let;
@interface Loop : NSObject
- (void)loop:(id)nothing;
@end
@implementation Loop
- (void)loop:(id)nothing {
    runs++;
    for (int i = 0; i < 1000 && !let; i++) [NSThread sleepForTimeInterval:0.002];
}
@end
static int again(int ended, int cancelled) {
    Loop *loop = [[Loop alloc] init];
    NSThread *thread = [[NSThread alloc] initWithTarget:loop selector:@selector(loop:) object:0];
    runs = 0;
    let = ended;
    [thread start];
    [NSThread sleepForTimeInterval:0.1];
    if (cancelled) [thread cancel];
    [thread start];
    [NSThread sleepForTimeInterval:0.1];
    int ran = runs;
    let = 1;
    [NSThread sleepForTimeInterval:0.1];
    return 0x10 + ran;
}
int whileItRuns(void) { return again(0, 0); }
int onceCancelled(void) { return again(0, 1); }
int onceEnded(void) { return again(1, 0); }
"""

_THREAD_AGAIN_STUB = _FOUNDATION_STUB.replace("dyld_stub_binder ]", "dyld_stub_binder, _objc_alloc, _objc_msgSend ]").replace(
    "NSOperation ]", "NSOperation, NSThread ]")


@tier("mac")
def check_a_running_thread_started_again_runs_on() -> None:
    """A second -start of a thread that runs comes back for an app of before iOS 4, and raises for later ones.

    Foundation raises for it, today's and the iPhone 5's of iOS 9 whatever SDK the app was built against. A
    game built against 3.2 starts its loop's thread again as each match begins and catches nothing, so its own
    system cannot have raised: the exception ended the method that begins the match half way. A thread that has
    ended is refused as before, and so is every one of an app linked against 4.0 or later."""
    print("\na running thread started again")
    entries = ("whileItRuns", "onceCancelled", "onceEnded")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _THREAD_AGAIN, _THREAD_AGAIN_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def says(sdk: str, **env: str) -> list:
            out = []
            for name in entries:
                r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", sdk, "--guestcall",
                                    hex(at[name])], capture_output=True, text=True, timeout=120, env={**os.environ, **env})
                said = re.search(r"^  call 0x[0-9a-f]+  (?:returned .*0x([0-9a-f]+)|(stopped: .*))$",
                                 re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)
                out.append("" if not said else said[1] or
                           ("raised" if "attempt to start the thread again" in said[2] else said[2]))
            return out

        check("an app linked against 3.2: it runs on, once, and one that has ended is refused",
              says("3.2"), ["11", "11", "raised"])
        check("...and one that does not say its SDK is taken for one of those", says("0")[:2], ["11", "11"])
        check("an app linked against 4.0 is answered as an iPhone 5 answers", says("4.0"), ["raised"] * 3)
        check("IOS32_THREAD_AGAIN=0 leaves it to Foundation", says("3.2", IOS32_THREAD_AGAIN="0"), ["raised"] * 3)
    both = read_source("core/src/bridge/objc_bridge.mm")
    check("both ways a send is made ask", both.count("if (raised && ios32LetsAThreadRunOn(receiver, sel, raised)) {"), 2)


# What the runtime's lists say of properties NSObject took in iOS 8. Each function answers one word, a bit for a name
# that is there.
_PROPERTIES = """
typedef struct objc_property *objc_property_t;
@interface NSObject { Class isa; }
@end
@interface NSURLRequest : NSObject
@end
@interface Model : NSObject { int number; id word; }
@property(nonatomic, assign) int number;
@property(nonatomic, assign) id word;
@end
@implementation Model
@synthesize number, word;
@end
@interface Titled : Model { id description; }
@property(nonatomic, assign) id description;
@end
@implementation Titled
@synthesize description;
@end
@interface Third : Model { short number3; }
@property(nonatomic, assign) short number;
@end
@implementation Third
@synthesize number = number3;
@end
@interface Fourth : Model { char number4; }
@property(nonatomic, assign) char number;
@end
@implementation Fourth
@synthesize number = number4;
@end
@interface Request : NSURLRequest
@end
@implementation Request
@end
@protocol NSObject
@end
extern Class objc_getClass(const char *);
extern Class class_getSuperclass(Class);
extern objc_property_t *class_copyPropertyList(Class, unsigned *);
extern objc_property_t *protocol_copyPropertyList(void *, unsigned *);
extern void *objc_getProtocol(const char *);
extern objc_property_t class_getProperty(Class, const char *);
extern const char *property_getName(objc_property_t);
extern const char *property_getAttributes(objc_property_t);
static const char *const names[] = {"number", "word", "description", "hash", "URL"};
static int same(const char *a, const char *b) {
    while (*a && *a == *b) a++, b++;
    return *a == *b;
}
static int among(objc_property_t *all, unsigned n) {
    int found = 0;
    for (unsigned i = 0; i < n; i++)
        for (int k = 0; k < 5; k++)
            if (same(property_getName(all[i]), names[k])) found |= 1 << k;
    return found;
}
int upToTheRoot(void) {
    int found = 0;
    unsigned all = 0;
    for (Class c = objc_getClass("Model"); c; c = class_getSuperclass(c)) {
        unsigned n = 0;
        objc_property_t *list = class_copyPropertyList(c, &n);
        found |= among(list, n);
        all += n;
    }
    return found | (all > 2 ? 0x100 : 0);
}
static int asked(const char *name) {
    int found = 0;
    for (int k = 0; k < 5; k++)
        if (class_getProperty(objc_getClass(name), names[k])) found |= 1 << k;
    return found;
}
int byName(void) { return asked("Model"); }
int byNameOfItsOwn(void) { return asked("Titled"); }
int byNameBelowAFrameworks(void) { return asked("Request"); }
int ofAFrameworks(void) {
    unsigned n = 0;
    objc_property_t *list = class_copyPropertyList(objc_getClass("NSURLRequest"), &n);
    return among(list, n);
}
static int listed(const char *name, char *type) {
    unsigned n = 0;
    objc_property_t *list = class_copyPropertyList(objc_getClass(name), &n);
    *type = n ? property_getAttributes(list[0])[1] : 0;
    return n;
}
int listedAgain(void) {
    char a, b, c;
    int n = listed("Titled", &a) + listed("Third", &b) + listed("Fourth", &c);
    return n << 24 | a << 16 | b << 8 | c;
}
static int typeOf(const char *name) { return property_getAttributes(class_getProperty(objc_getClass(name), "number"))[1]; }
int typesByName(void) { return typeOf("Model") << 16 | typeOf("Third") << 8 | typeOf("Fourth"); }
int ofTheProtocol(void) {
    unsigned n = 9;
    objc_property_t *list = protocol_copyPropertyList(objc_getProtocol("NSObject"), &n);
    return n ? among(list, n) : list ? 0x100 : 0;
}
"""

_PROPERTIES_STUB = _FOUNDATION_STUB.replace(
    "dyld_stub_binder ]",
    "dyld_stub_binder, _objc_getClass, _class_getSuperclass, _class_copyPropertyList, _protocol_copyPropertyList, "
    "_objc_getProtocol, _class_getProperty, _property_getName, _property_getAttributes, _objc_getProperty, _objc_setProperty ]").replace(
    "NSOperation ]", "NSOperation, NSURLRequest ]")


@tier("mac")
def check_a_property_nsobject_took_in_ios_8_is_kept_from_an_older_app() -> None:
    """NSObject lists no property to an app linked before iOS 8, and no name of its protocol's is one.

    A model of an advertising library's reads what its classes declare, up to NSObject, and hands all the names to
    -dictionaryWithValuesForKeys: -- today's NSObject has one that raises for, as an iPhone 5's of iOS 9 has, and the
    game's -application:didFinishLaunchingWithOptions: ended there.

    And a property of the app's own by one of those names, or by any a class above has, is listed as its image says:
    class_addProperty refuses it."""
    print("\na property NSObject took in iOS 8 is kept from an older app")
    entries = ("upToTheRoot", "byName", "byNameOfItsOwn", "byNameBelowAFrameworks", "ofAFrameworks", "ofTheProtocol")
    again = ("listedAgain", "typesByName")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _PROPERTIES, _PROPERTIES_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: "0x" + addr for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        old, new = ({name: _answer_of(image, at[name], sdk=sdk) for name in entries + again}
                    for sdk in ("7.1", "8.0"))
    check("an app linked with 7.1 finds its own two on the way up to NSObject, and no more", old["upToTheRoot"], 0b00011)
    check("...and asked by name, neither -description nor -hash is a property", old["byName"], 0b00011)
    check("...but for one it has declared", old["byNameOfItsOwn"], 0b00111)
    check("a framework's class has the others it had, and a class below it",
          (old["ofAFrameworks"], old["byNameBelowAFrameworks"]), (0b10000, 0b10000))
    check("...and the protocol none, and no list", old["ofTheProtocol"], 0)
    check("an app linked with 8.0 is told all there are", [new[name] for name in entries],
          [0x10F, 0b01111, 0b01111, 0b11100, 0b11100, 0b01100])
    check("a class that declares one again, by a name a class above it has, lists it, each with a type of its own",
          [told["listedAgain"] for told in (old, new)], [3 << 24 | ord("@") << 16 | ord("s") << 8 | ord("c")] * 2)
    check("...and is asked for it by name, and the class above for its own",
          [told["typesByName"] for told in (old, new)], [ord("i") << 16 | ord("s") << 8 | ord("c")] * 2)


_STILL_AT_WORK = """
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@interface NSThread : NSObject
+ (void)sleepForTimeInterval:(double)seconds;
- (id)initWithTarget:(id)target selector:(SEL)selector object:(id)object;
- (void)start;
@end
@interface Loop : NSObject
- (void)loop:(id)nothing;
@end
@implementation Loop
- (void)loop:(id)nothing {
    for (;;) [NSThread sleepForTimeInterval:0.00001];
}
@end
int leftAtWork(void) {
    for (int i = 0; i < 6; i++)
        [[[NSThread alloc] initWithTarget:[[Loop alloc] init] selector:@selector(loop:) object:0] start];
    [NSThread sleepForTimeInterval:0.02];
    return 7;
}
"""


@tier("mac")
def check_m32run_ends_while_the_guests_threads_are_at_work() -> None:
    """m32run ends with its own answer while threads of the guest's are still in the bridge.

    It took the bridge, the loader and the guest's memory down under them as main returned: once in some dozens of runs a
    thread unlocked a lock that was gone or read a page that was, and a check that had its answer saw a crash."""
    print("\nm32run ends while the guest's threads are at work")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _STILL_AT_WORK, _THREAD_AGAIN_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _leftAtWork$", names, re.M)
        ended = [subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", "0x" + at[1]],
                                capture_output=True, text=True, errors="replace", timeout=120) for _ in range(20)]
    check("twenty runs of twenty end well", [r.returncode for r in ended], [0] * 20)
    check("...each with what the guest answered", sum("0x7" in r.stdout for r in ended), 20)


# An observation made while another thread of the guest's makes an operation, which
# takes Foundation's observing lock too. The class answers Foundation's question
# for as long as the other thread takes, bounded by what no answer needs.
_ASKED_UNDER_A_LOCK = """
typedef signed char BOOL;
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
- (void)addObserver:(id)o forKeyPath:(id)k options:(unsigned)w context:(void *)c;
- (void)willChangeValueForKey:(id)k;
@end
@interface NSThread : NSObject
+ (void)sleepForTimeInterval:(double)seconds;
+ (void)detachNewThreadSelector:(SEL)selector toTarget:(id)target withObject:(id)object;
@end
@interface NSString : NSObject
+ (id)stringWithUTF8String:(const char *)words;
@end
static volatile int asked, made;
static volatile unsigned turned;
static int wait(volatile int *until) {
    for (int i = 0; i < 2000 && !*until; i++) [NSThread sleepForTimeInterval:0.002];
    return *until;
}
@interface Model : NSObject
@end
@implementation Model
+ (BOOL)automaticallyNotifiesObserversForKey:(id)key {
    asked = 1;
    for (int i = 0; i < 20000000 && !made; i++) turned += i;
    return 1;
}
- (void)work:(id)nothing {
    wait(&asked);
    [self willChangeValueForKey:nothing];
    made = 1;
}
- (void)setLevel:(id)level {}
- (id)level { return 0; }
@end
int observed(void) {
    id key = [NSString stringWithUTF8String:"level"];
    [NSThread detachNewThreadSelector:@selector(work:) toTarget:[[Model alloc] init] withObject:key];
    [[[Model alloc] init] addObserver:[[Model alloc] init] forKeyPath:key options:0 context:0];
    return wait(&made) + 0x10 * asked;
}
"""

# A struct given to a framework's method and one it answers.
_STRUCT_WATCHED = """
typedef struct { struct { float x, y; } origin; struct { float w, h; } size; } CGRect;
typedef struct { unsigned at, count; } NSRange;
@interface NSObject { Class isa; }
@end
@interface NSValue : NSObject
+ (id)valueWithRect:(CGRect)rect;
- (CGRect)rectValue;
+ (id)valueWithRange:(NSRange)range;
- (NSRange)rangeValue;
@end
int framed(void) {
    const CGRect frame = {{10.5f, -20}, {320, 480}};
    return (int)[[NSValue valueWithRect:frame] rectValue].size.w;
}
int ranged(void) {
    return [[NSValue valueWithRange:(NSRange){2, 3}] rangeValue].count;
}
"""
_STRUCT_WATCHED_STUB = _FOUNDATION_STUB.replace(
    "dyld_stub_binder ]", "dyld_stub_binder, _objc_msgSend, _objc_msgSend_stret ]").replace("NSOperation ]", "NSValue ]")


@tier("mac")
def check_a_watched_send_says_what_its_structs_hold() -> None:
    """`IOS32_FFIWATCH` writes a struct as its fields, given or answered.

    Where a view of a guest's came out too narrow, the frames it was given one
    after another were the question, and each was one word of nothing.
    """
    print("\na watched send says what its structs hold")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _STRUCT_WATCHED, _STRUCT_WATCHED_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) | 1 for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        run = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", hex(at["framed"]),
                              "--guestcall", hex(at["ranged"])], capture_output=True, text=True, timeout=120,
                             env={**os.environ, "IOS32_FFIWATCH": "Value"})
    said = run.stdout + run.stderr
    check("the guest reads what it gave", re.findall(r"returned .*?0x([0-9a-f]+)$", said, re.M), ["140", "3"])
    check("a frame given is its numbers", re.findall(r"valueWithRect:\] \S+ ->(.*?); from", said), [" {10.5, -20, 320, 480}"])
    check("a range is its words", re.findall(r"valueWithRange:\] \S+ ->(.*?); from", said), [" {0x2, 0x3}"])
    check("...and one answered", re.findall(r" rangeValue\] answered \S+(.*)", said), [" {0x2, 0x3}"])
    check("an object answered is its address alone",
          [bool(a) for a in re.findall(r"valueWithR\w+:\] answered 0x[0-9a-f]+(.*)", said)], [False, False])


_ASKED_UNDER_A_LOCK_STUB = _THREAD_AGAIN_STUB.replace("NSThread ]", "NSThread, NSString ]")


@tier("mac")
def check_a_question_asked_under_a_lock_keeps_the_turn() -> None:
    """A class asked about its observing by Foundation answers before the guest's turn goes to anyone else.

    Foundation asks +automaticallyNotifiesObserversForKey: with its own observing lock held. The guest's method ran past
    an offer of the turn, another thread took it and changed a value or made an operation, each of which takes that
    lock, and neither moved again: two apps stood at their launch image, now and then."""
    print("\na question asked under a framework's lock")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _ASKED_UNDER_A_LOCK, _ASKED_UNDER_A_LOCK_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _observed$", names, re.M)[1]
        said = []
        for _ in range(3):
            try:
                r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", "0x" + at],
                                   capture_output=True, text=True, timeout=30)
                word = re.search(r"^  call 0x[0-9a-f]+  (?:returned .*0x([0-9a-f]+)|(stopped: .*))$",
                                 re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)
                said.append(word and (word[1] or word[2]))
            except subprocess.TimeoutExpired:
                said.append("neither thread moved")
    check("the observation is made, and the other thread's change after it", said, ["11"] * 3)


@tier("mac")
def check_a_watched_send_names_the_classes_that_have_it() -> None:
    """IOS32_SELWATCH says which of the guest's classes have a method of each name it lists.

    A game asked its delegate for a method only another app of the same makers has. The send is refused, and
    nothing in the log said whether the method was lost on the way or had never been there."""
    print("\nwho has a watched method")
    with tempfile.TemporaryDirectory() as tmp:
        r = subprocess.run([str(M32RUN), str(_class_image(Path(tmp), _CLASS_WITH_OUTLETS)), "--classes", "0", "--keyed"],
                           capture_output=True, text=True, timeout=180,
                           env={**os.environ, "IOS32_SELWATCH": "queuePriority,ios32ProbeNobodyHasThis"})
    check("the class that has it, and that none has",
          re.findall(r"ios32: sel: (\w+) is a method of (.*)$", r.stdout + r.stderr, re.M),
          [("ios32ProbeNobodyHasThis", "no class of the guest's"), ("queuePriority", "-ios32_Ios32ProbeOutlets")])


# What goes with a release. A page counts its -dealloc, and each function answers how many have gone by its end.
# -release is sent and not called as clang would for this SDK, since that is how a program of the era has it.
_GOES_WITH_ITS_RELEASE = """
typedef struct objc_object *id;
typedef struct objc_selector *SEL;
extern id objc_msgSend(id, SEL, ...);
#define SEND(object, message) ((unsigned (*)(id, SEL))objc_msgSend)((id)(object), @selector(message))
@interface NSObject { id isa; }
+ (id)alloc;
- (id)init;
- (void)dealloc;
- (void)release;
- (id)autorelease;
@end
@interface NSAutoreleasePool : NSObject @end
@interface NSMutableArray : NSObject
- (void)addObject:(id)object;
@end
@interface NSMutableString : NSObject
- (id)initWithUTF8String:(const char *)text;
- (unsigned)length;
@end
static volatile unsigned gone;
@interface Page : NSObject @end
@implementation Page
- (void)dealloc { gone++; [super dealloc]; }
@end
static id page(void) { return [[Page alloc] init]; }
unsigned aPoolAFrame(void) {
    gone = 0;
    for (int frame = 0; frame < 3; frame++) {
        id pool = [[NSAutoreleasePool alloc] init];
        SEND(page(), autorelease);
        SEND(pool, release);
    }
    return gone;
}
static id left;
unsigned aPoolLeftOpen(void) { left = [[NSAutoreleasePool alloc] init]; return left != 0; }
unsigned releasedInALaterCall(void) { SEND(left, release); return 7; }
unsigned aListLetGoOf(void) {
    gone = 0;
    id list = [[NSMutableArray alloc] init], one = page();
    [list addObject:one];
    SEND(one, release);
    SEND(list, release);
    return gone;
}
unsigned aStringLetGoOf(void) {
    id string = [[NSMutableString alloc] initWithUTF8String:"twenty-one characters"];
    SEND(string, release);
    return SEND(string, length);
}
"""

_GOES_WITH_ITS_RELEASE_STUB = _THREAD_AGAIN_STUB.replace(
    "NSThread ]", "NSThread, NSAutoreleasePool, NSMutableArray, NSMutableString ]").replace(
    "_objc_msgSend ]", "_objc_msgSend, _objc_msgSendSuper2 ]")


@tier("mac")
def check_what_goes_with_a_release() -> None:
    """A list goes, with what it holds, in the guest's last -release of it, and what a pool holds in the pool's.

    A score library lets go of its window, its pages' controller and then the engine the pages take themselves
    off in their -dealloc; the handle table kept the controller to the end of the turn, and the pages went
    after the engine. And a game that turns the run loop itself, from a loop of its own, never comes to the
    end of a turn: a pool of the main thread's was taken apart at its -release without being popped, so
    nothing such a game autoreleased went while it ran. A string has nothing to take with it, and is held to
    the end of the turn as before for a guest that reads what it has just let go of."""
    print("\nwhat goes with a release")
    entries = ("aPoolAFrame", "aPoolLeftOpen", "releasedInALaterCall", "aListLetGoOf", "aStringLetGoOf")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _GOES_WITH_ITS_RELEASE, _GOES_WITH_ITS_RELEASE_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def says(**env: str) -> list:
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0",
                                *(word for name in entries for word in ("--guestcall", hex(at[name])))],
                               capture_output=True, text=True, timeout=120, env={**os.environ, **env})
            return [int(word or "0", 16) for word in
                    re.findall(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+))$",
                               re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)]

        check("a frame's pool takes the frame's page, one left open is no trouble to a later call, "
              "a list takes its page and a string is still read", says(), [3, 1, 7, 1, 21])
        check("IOS32_POOL_RELEASE=0 leaves the pools to the host", says(IOS32_POOL_RELEASE="0"), [0, 1, 7, 1, 21])


# Objects the guest is shown, and releases it makes of them. Each function answers what the comment beside it says.
_ONLY_SHOWN = """
typedef struct objc_object *id;
typedef struct objc_selector *SEL;
extern id objc_msgSend(id, SEL, ...);
extern void CFRelease(const void *);
extern const void *CFURLCreateWithFileSystemPath(const void *, id, long, unsigned char);
extern void CFStreamCreateBoundPair(const void *, void **, void **, long);
#define SEND(object, message) ((unsigned (*)(id, SEL))objc_msgSend)((id)(object), @selector(message))
@interface NSObject { id isa; }
+ (id)alloc;
- (id)init;
- (void)dealloc;
- (id)retain;
- (void)release;
@end
@interface NSAutoreleasePool : NSObject @end
@interface NSArray : NSObject
+ (id)arrayWithObject:(id)object;
@end
@interface NSString : NSObject
+ (id)stringWithUTF8String:(const char *)text;
- (unsigned)length;
@end
@interface NSURL : NSObject
+ (id)fileURLWithPath:(id)path;
- (id)path;
@end
static volatile unsigned gone;
@interface Page : NSObject @end
@implementation Page
- (void)dealloc { gone++; [super dealloc]; }
@end
static id path(void) { return [NSString stringWithUTF8String:"/a/file/with/a/long/name.wav"]; }
static id list(void) {
    id one = [[Page alloc] init], many = [NSArray arrayWithObject:one];
    SEND(one, release);
    return many;
}
// The length of its path after the release, 28.
unsigned aURLOnlyShown(void) {
    id pool = [[NSAutoreleasePool alloc] init], url = [NSURL fileURLWithPath:path()];
    CFRelease(url);
    unsigned length = [[url path] length];
    SEND(pool, release);
    return length;
}
// The page is there after the release, and goes with the pool: 1. At the end of the turn, 0, where the table holds
// what was shown for so long.
unsigned aListOnlyShown(void) {
    gone = 0;
    id pool = [[NSAutoreleasePool alloc] init];
    CFRelease(list());
    unsigned early = gone;
    SEND(pool, release);
    return early * 16 + gone;
}
// The page is there after the pool, and goes with the release: 1.
unsigned aListKept(void) {
    gone = 0;
    id pool = [[NSAutoreleasePool alloc] init];
    id kept = list();
    SEND(kept, retain);
    SEND(pool, release);
    unsigned early = gone;
    CFRelease(kept);
    return early * 16 + gone;
}
// What a Create function answers, and what one leaves through a pointer, are the guest's: 3.
unsigned whatWasMade(void) {
    void *in = 0, *out = 0;
    id pool = [[NSAutoreleasePool alloc] init];
    const void *url = CFURLCreateWithFileSystemPath(0, path(), 0, 0);
    CFStreamCreateBoundPair(0, &in, &out, 64);
    unsigned made = (url != 0) + (in != 0) + (out != 0);
    CFRelease(url);
    CFRelease(in);
    CFRelease(out);
    SEND(pool, release);
    return made;
}
"""

_ONLY_SHOWN_STUB = _FOUNDATION_STUB.replace(
    "NSOperation ]", "NSOperation, NSAutoreleasePool, NSArray, NSString, NSURL ]").replace(
    "dyld_stub_binder ]", "dyld_stub_binder, _objc_alloc, _objc_alloc_init, _objc_msgSend, _objc_msgSendSuper2, _CFRelease, "
    " _CFURLCreateWithFileSystemPath, _CFStreamCreateBoundPair ]")


@tier("mac")
def check_a_release_of_what_the_guest_was_only_shown() -> None:
    """A CFRelease of an object the guest has only as the answer of a send takes nobody else's reference.

    A game opens each of its sounds by `(CFURLRef)[NSURL fileURLWithPath:]` and ends with a CFRelease of the URL it
    never retained. The pool's own release then freed the URL and the handle table's went to a freed object, which
    ended the launcher as the game came up. With the table holding nothing (IOS32_HANDLES_HELD=never) the pool is
    the one that finds it freed, and a zombie says so."""
    print("\na release of what the guest was only shown")
    entries = {"aURLOnlyShown": 28, "aListOnlyShown": 1, "aListKept": 1, "whatWasMade": 3}
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _ONLY_SHOWN, _ONLY_SHOWN_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        for held in ("turn", "never"):
            got, declined, dead = {}, {}, []
            for name in entries:
                r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", hex(at[name])],
                                   capture_output=True, text=True, timeout=120,
                                   env={**os.environ, "IOS32_HANDLES_HELD": held, "NSZombieEnabled": "YES"})
                said = re.search(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+))$",
                                 re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)
                got[name] = int(said[1] or "0", 16) if said else None
                declined[name] = len(re.findall(r"declined CFRelease of 0x[0-9a-f]+ \(\w+, count", r.stderr))
                dead += re.findall(r"message sent to deallocated instance", r.stderr)
            check(f"what was shown stays until its pool goes, and what the guest owns goes with its release ({held})",
                  got, {**entries, "aListOnlyShown": int(held == "never")})
            check("...only the releases of what was shown are declined",
                  declined, {"aURLOnlyShown": 1, "aListOnlyShown": 1, "aListKept": 0, "whatWasMade": 0})
            check("...and nothing is sent to a freed object", dead, [])


# What an app gets for a class it read out of an object itself: the first word of an instance, as `isa` was read when
# it was a public ivar.
_READ_ITS_ISA = """
typedef signed char BOOL;
typedef struct objc_object { Class isa; } *Raw;
typedef struct objc_method *Method;
extern Method class_getInstanceMethod(Class, SEL), class_getClassMethod(Class, SEL);
extern BOOL class_respondsToSelector(Class, SEL), class_isMetaClass(Class);
extern void *class_getMethodImplementation(Class, SEL), *class_getInstanceVariable(Class, const char *);
extern const char *class_getName(Class);
extern Class class_getSuperclass(Class), objc_getClass(const char *), object_getClass(id);
extern unsigned long class_getInstanceSize(Class);
extern void *class_copyMethodList(Class, unsigned *);
extern int strcmp(const char *, const char *);
extern BOOL class_addMethod(Class, SEL, void *, const char *);
extern id class_createInstance(Class, unsigned long);
@interface NSObject { @public Class isa; }
+ (id)alloc;
- (id)init;
- (void)addObserver:(id)o forKeyPath:(id)k options:(unsigned)w context:(void *)c;
+ (Class)class;
- (BOOL)isKindOfClass:(Class)c;
- (BOOL)isMemberOfClass:(Class)c;
- (BOOL)respondsToSelector:(SEL)s;
+ (BOOL)instancesRespondToSelector:(SEL)s;
+ (BOOL)isSubclassOfClass:(Class)c;
@end
@class Late;
@interface Entity : NSObject
@end
@implementation Entity
- (int)seven { return 7; }
+ (int)five { return 5; }
+ (int)mine { return self == objc_getClass("Late"); }
@end
@interface Late : Entity
@end
@implementation Late
- (int)eight { return 8; }
- (void)observeValueForKeyPath:(id)k ofObject:(id)o change:(id)c context:(void *)x {}
@end
@protocol Words
- (int)seven;
+ (int)five;
+ (int)mine;
- (int)ten;
@end
static int ten(id self, SEL s) { return 10; }
static id thing(void) { static id t; if (!t) t = [[Late alloc] init]; return t; }
static Class word(void) { return ((Raw)thing())->isa; }
// Each answers 1 but `imp`, `sent` and `added`, which answer what the method does.
int inherited(void) { return class_getInstanceMethod(word(), @selector(init)) != 0; }
int own(void) { return class_getInstanceMethod(word(), @selector(eight)) == class_getInstanceMethod([Late class], @selector(eight)); }
int none(void) { return class_getInstanceMethod(word(), @selector(ten)) == 0; }
int classmethod(void) { return class_getClassMethod(word(), @selector(five)) != 0; }
int responds(void) { return class_respondsToSelector(word(), @selector(seven)); }
int imp(void) { int (*f)(id, SEL) = (int (*)(id, SEL))class_getMethodImplementation(word(), @selector(seven)); return f ? f(thing(), @selector(seven)) : 0; }
int named(void) { const char *n = class_getName(word()); return n && strcmp(n, "Late") == 0; }
int up(void) { return class_getSuperclass(word()) == [Entity class]; }
int size(void) { return class_getInstanceSize(word()) == class_getInstanceSize([Late class]); }
int listed(void) { unsigned n = 0; class_copyMethodList(word(), &n); unsigned m = 0; class_copyMethodList([Late class], &m); return n && n == m; }
int meta(void) { return !class_isMetaClass(word()); }
int sent(void) { return [(id<Words>)word() five]; }
int sentmine(void) { return [(id<Words>)word() mine]; }
int asclass(void) { return [(id)word() class] == [Late class]; }
int another(void) { return [[[(id)word() alloc] init] isKindOfClass:[Late class]]; }
int kind(void) { return [thing() isKindOfClass:word()] && [thing() isMemberOfClass:word()]; }
int sub(void) { return [(id)word() isSubclassOfClass:[Entity class]] && [[Late class] isSubclassOfClass:word()]; }
int added(void) { return class_addMethod(word(), @selector(ten), (void *)ten, "i@:") ? [(id<Words>)thing() ten] : 0; }
int created(void) { return [class_createInstance(word(), 0) isKindOfClass:[Late class]]; }
int observed(void) {
    Late *t = [[Late alloc] init];
    [t addObserver:thing() forKeyPath:@"eight" options:0 context:0];
    Class isa = ((Raw)t)->isa;
    return class_getInstanceMethod(isa, @selector(eight)) != 0 && isa != word() && [(id)isa isSubclassOfClass:[Late class]];
}
int asked(void) { return object_getClass(thing()) == [Late class]; }
"""

_READ_ITS_ISA_STUB = _FOUNDATION_STUB.replace(
    "dyld_stub_binder ]", "dyld_stub_binder, ___CFConstantStringClassReference, " + ", ".join("_" + name for name in (
        "objc_msgSend", "objc_alloc", "objc_alloc_init", "objc_opt_class", "objc_opt_isKindOfClass", "objc_getClass",
        "object_getClass", "class_getInstanceMethod", "class_getClassMethod", "class_respondsToSelector",
        "class_isMetaClass", "class_getMethodImplementation", "class_getInstanceVariable", "class_getName",
        "class_getSuperclass", "class_getInstanceSize", "class_copyMethodList", "class_addMethod",
        "class_createInstance", "strcmp")) + " ]")


@tier("mac")
def check_a_class_read_out_of_an_object() -> None:
    """`obj->isa` is a class wherever the guest hands it on: to the runtime's functions, in a message, as one.

    An instance begins with libobjc's isa, whose low half is the class's address with flags in it. A game's scripts
    looked their methods up with class_getInstanceMethod(target->isa, ...), were told there is no -init, and no song
    began; where the word was mapped in the guest's window, libobjc read that place for a class and died.
    """
    print("\na class the guest read out of an object")
    entries = ("inherited", "own", "none", "classmethod", "responds", "imp", "named", "up", "size", "listed",
                 "meta", "sent", "sentmine", "asclass", "another", "kind", "sub", "added", "created", "asked",
                 "observed")
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _READ_ITS_ISA, _READ_ITS_ISA_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "3.0",
                            *(word for name in entries for word in ("--guestcall", hex(at[name])))],
                           capture_output=True, text=True, timeout=120)
        said = {int(addr, 16): int(word or "0", 16) for addr, word in
                re.findall(r"^  call 0x([0-9a-f]+)  returned (?:zero|.*0x([0-9a-f]+))$",
                           re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)}
    want = {**dict.fromkeys(entries, 1), "imp": 7, "sent": 5, "added": 10}
    # Its class lies where the host's allocator put it, and one word in sixty-four falls among the handles.
    asked = {"4c000000": "handle", "4c000004": "handle", "4ffffffc": "handle", "50000000": "none",
             "4bfffffc": "none", "4d490031": "none", "4c000001": "none", "4c000002": "none"}
    r = subprocess.run([str(M32RUN), "--is-handle", *asked], capture_output=True, text=True, timeout=30)
    check("the word is never a handle, wherever its class lies",
          dict(line.split("\t") for line in r.stdout.splitlines() if "\t" in line), asked)
    check("every function, message and comparison takes it for the class, an observed object's too",
          {name: said.get(at[name]) for name in entries}, want)


_A_SEAT = """
@interface NSObject { Class isa; }
@end
@interface Ios32ProbeSeat : NSObject
@end
@implementation Ios32ProbeSeat
- (int)seven { return 7; }
@end
"""


@tier("mac")
def check_an_instance_whose_isa_reads_as_an_address() -> None:
    """An instance stays one of its class where the low half of that class's address is mapped in the guest's window.

    The bridge makes a class on demand of the word an object begins with, for a Swift object whose class nobody
    registered. An instance of a registered class begins with the host's isa, whose low half is as good an address of the
    guest's wherever the host's allocator happened to put the class. A game's launch in some hundreds ended there: the
    word was mapped, the data it led to had something for a name, and the view it had just allocated was one of that class,
    which had no -initWithFrame:. m32run --lookalike puts such data at the address."""
    print("\nan instance whose first word is a mapped address")
    with tempfile.TemporaryDirectory() as tmp:
        r = subprocess.run([str(M32RUN), str(_class_image(Path(tmp), _A_SEAT)), "--classes", "0", "--lookalike"],
                           capture_output=True, text=True, timeout=180)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = dict(re.findall(r"^  (it \S.*?): (.*)$", out, re.M))
    check("it is one of its own class, and answers its own method",
          (said.get("it is an instance of its own class"), said.get("it answers its own method")), ("yes", "7"))


_ONLY_ALLOCATED = """
typedef signed char BOOL;
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@interface UIViewController : NSObject
- (void)setTitle:(id)title;
- (int)uikitAsksFor:(int)way;
@end
static int asked;
@interface Turns : UIViewController
@end
@implementation Turns
- (BOOL)shouldAutorotateToInterfaceOrientation:(int)way { asked++; return way != 2; }
@end
@interface KeepsToItself : Turns
@end
@implementation KeepsToItself
- (id)init { return self; }
@end
// Upright in the ones, the two landscapes in the tens and the hundreds.
static int answers(Turns *of) { return [of uikitAsksFor:1] + 10 * [of uikitAsksFor:3] + 100 * [of uikitAsksFor:4]; }
static Turns *titled(Turns *of) { [of setTitle:0]; return of; }
int initialised(void) { return answers(titled([[Turns alloc] init])); }
int allocated(void) { return answers(titled([Turns alloc])); }
int itsOwnInit(void) { return answers(titled([[KeepsToItself alloc] init])); }
int askedFirst(void) { return answers([Turns alloc]); }
int initialisedLater(void) { Turns *of = titled([Turns alloc]); return answers([of init]); }
int stillAsked(void) { Turns *of = titled([Turns alloc]); asked = 0; [of uikitAsksFor:3]; return asked; }
int askedByItself(void) { return [titled([Turns alloc]) shouldAutorotateToInterfaceOrientation:3]; }
"""


@tier("mac")
def check_a_controller_only_allocated_turns_nothing() -> None:
    """UIKit turned no view of a controller that was allocated and never initialised, whatever it answers.

    On an iPhone 5 (tools/devprobe's fw.turned.raw.*) such a controller is asked once, says yes, and its view stays
    upright in the window; so does the navigation controller whose page it is. A game that was written over such a
    controller drew its landscape itself, in an upright view. Here the bridge gives the controller the initialiser
    today's UIKit needs, its yes was taken, the view was turned to 480x320, and the game was on its side.

    m32run --host-controller makes a UIViewController for the guest's to be below, which asks as UIKit does.
    """
    print("\na controller that was only allocated")
    stub = _FOUNDATION_STUB.replace("dyld_stub_binder ]", "dyld_stub_binder, _objc_msgSend, _objc_alloc, _objc_alloc_init ]") \
        .replace("NSOperation ]", "NSOperation, UIViewController ]")
    want = {"initialised": 111, "allocated": 1, "itsOwnInit": 1, "askedFirst": 1, "initialisedLater": 111,
            "stillAsked": 1, "askedByItself": 1}
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), _ONLY_ALLOCATED, stub)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}
        r = subprocess.run([str(M32RUN), str(image), "--host-controller", "--classes", "0", "--linked-sdk", "3.0",
                            *(word for name in want for word in ("--guestcall", hex(at[name])))],
                           capture_output=True, text=True, timeout=120)
        said = {int(addr, 16): int(word or "0", 16) for addr, word in
                re.findall(r"^  call 0x([0-9a-f]+)  returned (?:zero|.*0x([0-9a-f]+))$",
                           re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)}
    check("UIKit's question is asked, and answered no for a landscape until the guest initialises it",
          {name: said.get(at[name]) for name in want}, want)


# A library's classes and what Swift puts below them, in files of their own as they are built: what one file sees of
# another's class is its header. _SWIFT_BELOW's classes are made Swift's afterwards, by the two things the runtimes go by:
# a bit of the class's data word, and the flags after it.
_LIBRARY_SEEN = """
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
- (Class)class;
@end
@interface NSOperation : NSObject
@end
@interface Plain : NSObject
@end
@interface Model : Plain
- (void)fill;
- (int)filled;
- (int)built;
@end
@interface Pair : Plain { int left, right; }
- (void)fill;
- (int)filled;
@end
@interface Work : NSOperation
- (void)fill;
- (int)filled;
@end
@interface Plainest : Plain
@end
"""

_LIBRARY = """
@interface Model () { double wide; int schema, row, realm, made; id itself; }
@end
@implementation Model
- (void)cxx_construct { made = 41; }
- (void)fill { wide = 2.5, schema = 11, row = 22, realm = 33, itself = self; }
- (int)filled { return wide == 2.5 && schema == 11 && row == 22 && realm == 33; }
- (int)built { return made; }
@end
@implementation Pair
- (void)fill { left = 1, right = 2; }
- (int)filled { return left == 1 && right == 2; }
@end
@interface Work () { int kept; }
@end
@implementation Work
- (void)fill { kept = 55; }
- (int)filled { return kept == 55; }
@end
"""

_SWIFT_BELOW = """
typedef struct objc_ivar *Ivar;
extern Ivar class_getInstanceVariable(Class, const char *);
extern long ivar_getOffset(Ivar);
extern id object_getIvar(id, Ivar);
@interface Word : Model { @public int first; id second; int third; }
@end
@implementation Word
- (int)sum { return first + third; }
@end
@interface Longer : Word { @public int fourth; }
@end
@implementation Longer
- (int)sum { return [super sum] + fourth; }
@end
@interface Short : Plain { @public int only; }
@end
@implementation Short
@end
@interface Tight : Pair { @public int only; }
@end
@implementation Tight
@end
@interface Counted : Pair { @public int only; }
@end
@implementation Counted
@end
@interface Task : Work { @public int only; }
@end
@implementation Task
@end
int told;
@interface Early : Plain
@end
@implementation Early
- (void)tell { told = 1; }
@end
@interface Late : Plain
@end
@implementation Late
- (void)tell { told = 2; }
@end
static long at(id o, const char *name) { return ivar_getOffset(class_getInstanceVariable([o class], name)); }
#define WORD(o, n) (*(int *)((char *)(o) + (n)))

int asked_apart(void) {
    Longer *w = [[Longer alloc] init];
    w->first = 1, w->second = w, w->third = 3, w->fourth = 4;
    [w fill];
    int all = (w->first == 1) | (w->second == w) << 1 | (w->third == 3) << 2 | (w->fourth == 4) << 3;
    w->first = 5, w->second = 0, w->third = 6, w->fourth = 7;
    return all | [w filled] << 4 | ([w sum] == 18) << 5;
}
int asked_built(void) { return [[[Longer alloc] init] built]; }
int asked_by_name(void) {
    Longer *w = [[Longer alloc] init];
    w->first = 101, w->second = w, w->fourth = 104;
    [w fill];
    return (WORD(w, at(w, "first")) == 101) | (WORD(w, at(w, "fourth")) == 104) << 1 | (WORD(w, at(w, "row")) == 22) << 2 |
           (object_getIvar(w, class_getInstanceVariable([w class], "second")) == w) << 3 |
           (object_getIvar(w, class_getInstanceVariable([w class], "itself")) == w) << 4;
}
int asked_two_words(void) {
    Tight *t = [[Tight alloc] init];
    t->only = 7;
    [t fill];
    return (t->only == 7) | [t filled] << 1 | (WORD(t, at(t, "only")) == 7) << 2;
}
int asked_framework(void) {
    Task *t = [[Task alloc] init];
    t->only = 7;
    [t fill];
    return (t->only == 7) | [t filled] << 1 | (WORD(t, at(t, "only")) == 7) << 2;
}
int asked_nothing_above(void) {
    Short *s = [[Short alloc] init];
    s->only = 9;
    return at(s, "only") * 100 + WORD(s, 4);
}
int asked_counted(void) {
    Counted *c = [[Counted alloc] init];
    c->only = 8;
    return at(c, "only") * 100 + WORD(c, 12);
}

@interface NSMutableArray : NSObject
+ (id)array;
- (void)addObject:(id)object;
- (signed char)containsObject:(id)object;
- (void)makeObjectsPerformSelector:(SEL)selector;
@end
extern Class object_setClass(id, Class);
extern char early[] __asm__("_OBJC_CLASS_$_Early"), late[] __asm__("_OBJC_CLASS_$_Late");
static int block[8] __attribute__((aligned(16)));
static id listed(int first) {
    block[0] = first;
    id list = [NSMutableArray array];
    [list addObject:(id)block];
    told = 0;
    [list makeObjectsPerformSelector:@selector(tell)];
    return list;
}
int asked_again(void) {
    id first = listed((int)early);
    int all = told == 1;
    id then = listed((int)late);
    all |= (told == 2) << 1 | ![first containsObject:(id)block] << 2;
    listed((int)early);
    all |= (told == 1) << 3 | [first containsObject:(id)block] << 4 | ![then containsObject:(id)block] << 5;
    block[0] = block[1] = 0;
    object_setClass((id)block, [Plainest class]);
    told = 0;
    id last = [NSMutableArray array];
    [last addObject:(id)block];
    [last makeObjectsPerformSelector:@selector(tell)];
    all |= (told == 3) << 6;
    block[1] = 0;
    listed((int)late);
    return all | (told == 2) << 7 | [then containsObject:(id)block] << 8;
}
int asked_address(void) {
    static int unknown[2][8];
    block[0] = (int)unknown[0];
    id list = [NSMutableArray array];
    [list addObject:(id)block];
    block[0] = (int)unknown[1];
    return [list containsObject:(id)block];
}
"""

_SWIFT_BELOW_STUB = _FOUNDATION_STUB.replace(
    "dyld_stub_binder ]", "dyld_stub_binder, _class_getInstanceVariable, _ivar_getOffset, _object_getIvar, _objc_alloc,"
    " _objc_alloc_init, _objc_opt_class, _objc_msgSend, _objc_msgSendSuper2, _object_setClass ]").replace(
    "NSOperation ]", "NSOperation, NSMutableArray ]")


_PLAIN = """
@implementation Plain
@end
extern int told;
@implementation Plainest
- (void)tell { told = 3; }
@end
"""


def _swift_below(where: Path) -> tuple[Path, dict[str, str], tuple[int, int]]:
    """The image of the three, where its `asked_` functions are, and how many classes and constructors were made so."""
    clang = ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-Os", "-w"]
    (where / "Foundation.tbd").write_text(_SWIFT_BELOW_STUB)
    for name, source in (("plain", _PLAIN), ("library", _LIBRARY), ("below", _SWIFT_BELOW)):
        (where / f"{name}.m").write_text(_LIBRARY_SEEN + source)
        subprocess.run([*clang, "-S", str(where / f"{name}.m"), "-o", str(where / f"{name}.s")], check=True,
                       capture_output=True, timeout=120)
    library = (where / "library.s").read_text()
    (where / "library.s").write_text(library.replace('"cxx_construct"', '".cxx_construct"'))
    below, made = re.subn(
        r"(\t\.long\t__OBJC_CLASS_RO_\$_(\w+))\n",
        lambda m: f"{m[1]}+1\n\t.long\t{2 if m[2] == 'Counted' else 0}, 0, 0, 0, 0, 0, 0\n", (where / "below.s").read_text())
    (where / "below.s").write_text(below)
    subprocess.run([*clang, "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name",
                    "@executable_path/a.dylib", str(where / "Foundation.tbd"),
                    *(str(where / f"{n}.s") for n in ("below", "library", "plain")), "-o", str(where / "a.dylib")],
                   check=True, capture_output=True, timeout=120)
    subprocess.run([str(M32RUN), "--build-image", str(where / "a.dylib"), str(where / "a.i32")], check=True,
                   capture_output=True, timeout=120)
    names = subprocess.run(["xcrun", "nm", str(where / "a.dylib")], capture_output=True, text=True).stdout
    at = {n: "0x" + a for a, n in re.findall(r"^([0-9a-f]+) . _asked_(\w+)$", names, re.M)}
    return where / "a.i32", at, (made, library.count('"cxx_construct"'))


def _answer_of(image: Path, address: str, *also: str, sdk: str = "8.0") -> object:
    """What the guest's function there returns, or how the run ended."""
    r = subprocess.run([str(M32RUN), str(image), *also, "--classes", "0", "--linked-sdk", sdk, "--guestcall", address],
                       capture_output=True, text=True, errors="replace", timeout=120)
    word = re.search(r"returned (?:guest memory )?(0x[0-9a-f]+|zero)", re.sub(r"\033\[[0-9;]*m", "", r.stdout))
    return int(word[1].replace("zero", "0"), 0) if word else (r.returncode, r.stderr[-300:])


@tier("mac")
def check_a_swift_class_begins_where_the_ivars_above_it_end() -> None:
    """The ivars of a Swift class do not lie over those of the Objective-C class it is below.

    Swift sees a library's class as its header shows it, puts the first property of a class below it after the words
    every object of its has, and reads it through a global, which the guest's runtime moved past what the library's class
    really holds as it realised the class. Here it stayed, as every offset of a Swift class did: a database library's
    base class keeps the schema of a row where its model in Swift had a string, and the first row added was sent the
    string's length for a schema. A class whose instances Swift counts itself has its offsets in the code as constants;
    moved, a dictionary of libswiftCore's read its storage where there was none and the launch ended there."""
    print("\na Swift class begins where the ivars above it end")
    with tempfile.TemporaryDirectory() as tmp:
        image, at, made = _swift_below(Path(tmp))
        check("the classes are made Swift's", made, (8, 1))
        asked = {"apart": ("the class's own ivars and the hidden ones above it keep what each was given", 0x3F),
                 "built": ("...which the class above builds as its instance is made", 41),
                 "by_name": ("the runtime's offsets and object_getIvar find both", 0x1F),
                 "two_words": ("two words above it that the header does show are not written over either", 7),
                 "framework": ("nor is what a library keeps below a class of the system's", 7),
                 "nothing_above": ("with nothing above it a class is where its image has it", 409),
                 "counted": ("...as is one whose instances Swift counts, two words above it or not", 1208)}
        for name, (what, value) in asked.items():
            check(what, _answer_of(image, at[name]), value)


@tier("mac")
def check_a_stand_in_is_for_what_lies_there_now() -> None:
    """A Swift object in the block of one that was freed is itself to the frameworks, and not the one before.

    Swift frees its objects into the guest's heap, and the next of that size is in the same block. What the frameworks
    had been given for the address stayed for whatever lay there: the array of pairs a dictionary literal is made from
    had been looked at, the dictionary made from it took its place, and the parser of a layout's format sent
    -objectForKey: to an array. The first page of an app was never made for it."""
    print("\na Swift object in the block of one that is gone")
    with tempfile.TemporaryDirectory() as tmp:
        image, at, _ = _swift_below(Path(tmp))
        got = _answer_of(image, at["again"])
        address = _answer_of(image, at["address"])
    bits = got if isinstance(got, int) else 0
    check("the first one answers as itself", bits & 1, 1)
    check("one of another class in its block does too, and is not the first one", (bits >> 1) & 3, 3)
    check("one of the first's class there again is stood for by what the first was, and not by the other's",
          (bits >> 3) & 7, 7)
    check("an object of a plain class made in the block by hand answers as itself", (bits >> 6) & 1, 1)
    check("...and one of the second's class after it", (bits >> 7) & 3, 3)
    if not isinstance(got, int):
        check("the program ran to its end", got, 0x1FF)
    check("what is no object of a class known here is its address to the frameworks, whatever its first word says", address, 1)


# Objects that count themselves, as those of Swift's roots do: two words, a
# count and here whether the last reference went, and for one of them what a
# string of Swift's has after those, which the frameworks are given a copy of.
_COUNTED_BY_SWIFT = """
typedef signed char BOOL;
typedef const void *CFTypeRef;
extern id objc_retain(id), objc_autorelease(id), objc_retainAutorelease(id), objc_initWeak(id *, id), objc_loadWeakRetained(id *),
    objc_destructInstance(id), _objc_rootAutorelease(id);
extern void objc_release(id), objc_storeStrong(id *, id), objc_destroyWeak(id *);
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
extern void CFRelease(CFTypeRef);
extern CFTypeRef CFAutorelease(CFTypeRef);
extern int usleep(unsigned);
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@interface NSMutableArray : NSObject
+ (id)array;
- (void)addObject:(id)object;
- (void)removeAllObjects;
@end
__attribute__((objc_root_class)) @interface Root { @public Class isa; int count, gone; const char *text; unsigned length; id owner; }
@end
__attribute__((objc_runtime_name("_TtCs19_NSContiguousString"))) @interface Text : Root
@end
@interface Thing : Root
@end
static id watched, late;
@implementation Root
+ (id)self { return self; }
- (id)retain { count++; return self; }
- (void)release {
    if (--count) return;
    gone++;
    late = objc_loadWeakRetained(&watched);
    objc_destructInstance(self);
}
- (id)autorelease { return _objc_rootAutorelease(self); }
- (BOOL)retainWeakReference { if (count < 1) return 0; count++; return 1; }
@end
@implementation Text
@end
@implementation Thing
@end
@interface NSOperation : NSObject
@end
// Not NSObject's own: clang would write the offset of its field into the code.
@interface Holder : NSOperation { id held; }
@property (retain) id held;
@end
@implementation Holder
@synthesize held;
@end
extern char text[] __asm__("_OBJC_CLASS_$__TtCs19_NSContiguousString"), thing[] __asm__("_OBJC_CLASS_$_Thing");
static int room[16][8] __attribute__((aligned(16)));
static Root *made(int which, int kind) {
    Root *o = (Root *)room[which];
    o->isa = (Class)(kind ? thing : text);
    o->count = 1, o->gone = 0, o->text = "kept", o->length = 4;
    return o;
}
static BOOL left(Root *o, int count) {
    for (int i = 0; i < 400 && o->count != count; i++) usleep(1000);
    return o->count == count;
}
extern void objc_msgSend(void);
#define sent(o, s) (((id(*)(id, SEL))objc_msgSend)((o), (s)))
static int all(int (*of)(int)) { return of(0) | of(1) << 8; }

static int calls(int kind) {
    Root *o = made(0, kind);
    int got = objc_retain(o) == o && o->count == 2;
    objc_release(o);
    got |= (o->count == 1) << 1;
    got |= (objc_retain(objc_retain(o)) == o && o->count == 3) << 2;
    CFRelease(o);
    CFRelease(o);
    got |= (o->count == 1 && !o->gone) << 3;
    got |= (sent(o, @selector(retain)) == o && o->count == 2) << 5;
    sent(o, @selector(release));
    got |= (o->count == 1 && !o->gone) << 6;
    objc_release(o);
    return got | (o->count == 0 && o->gone == 1) << 4;
}
int asked_calls(void) { return all(calls); }
static int stores(int kind) {
    Root *o = made(1, kind), *other = made(2, kind);
    id slot = 0;
    objc_storeStrong(&slot, o);
    int got = slot == o && o->count == 2;
    objc_storeStrong(&slot, o);
    got |= (o->count == 2) << 1;
    objc_storeStrong(&slot, other);
    got |= (slot == other && o->count == 1 && other->count == 2) << 2;
    objc_storeStrong(&slot, 0);
    return got | (!slot && other->count == 1) << 3;
}
int asked_stores(void) { return all(stores); }
static int property(int kind) {
    Root *o = made(3, kind), *other = made(4, kind);
    Holder *h = [[Holder alloc] init];
    h.held = o;
    int got = o->count == 2;
    h.held = o;
    got |= (o->count == 2) << 1;
    void *pool = objc_autoreleasePoolPush();
    got |= (h.held == o && o->count == 3) << 2;
    objc_autoreleasePoolPop(pool);
    got |= left(o, 2) << 3;
    h.held = other;
    got |= (o->count == 1 && other->count == 2) << 4;
    h.held = 0;
    return got | (other->count == 1) << 5;
}
int asked_property(void) { return all(property); }
static int pools(int kind) {
    Root *o = made(5, kind);
    void *pool = objc_autoreleasePoolPush();
    int got = objc_autorelease(objc_retain(o)) == o && o->count == 2;
    got |= (objc_retainAutorelease(o) == o && o->count == 3) << 1;
    // Sent, and not the call clang makes of the message.
    got |= (sent(objc_retain(o), @selector(autorelease)) == o && o->count == 4) << 2;
    got |= (CFAutorelease(objc_retain(o)) == o && o->count == 5) << 5;
    usleep(60000);
    got |= (o->count == 5) << 3;
    objc_autoreleasePoolPop(pool);
    return got | (left(o, 1) && !o->gone) << 4;
}
int asked_pools(void) { return all(pools); }
static int weak(int kind) {
    Root *o = made(6, kind);
    objc_initWeak(&watched, o);
    int got = o->count == 1;
    got |= (objc_loadWeakRetained(&watched) == o && o->count == 2) << 1;
    objc_release(o);
    late = o;
    objc_release(o);
    got |= (o->gone == 1 && !late) << 2;
    got |= !watched << 3;
    objc_destroyWeak(&watched);
    return got;
}
int asked_weak(void) { return all(weak); }
static int captured(int kind) {
    Root *o = made(7, kind);
    int (^again)(void) = [^{ return o->count; } copy];
    int got = again() == 2;
    [again release];
    return got | left(o, 1) << 1;
}
int asked_captured(void) { return all(captured); }
int asked_listed(void) {
    Root *o = made(0, 1);
    void *pool = objc_autoreleasePoolPush();
    id list = [NSMutableArray array];
    [list addObject:o];
    int got = o->count == 2;
    [list removeAllObjects];
    got |= left(o, 1) << 1;
    objc_autoreleasePoolPop(pool);
    return got;
}
"""

_COUNTED_STUB = _FOUNDATION_STUB.replace(
    "dyld_stub_binder ]", "dyld_stub_binder, _objc_msgSend, _objc_retain, _objc_release, _objc_autorelease,"
    " _objc_retainAutorelease, _objc_initWeak, _objc_destroyWeak, _objc_loadWeakRetained, _objc_storeStrong,"
    " _objc_destructInstance, __objc_rootAutorelease, _objc_autoreleasePoolPush, _objc_autoreleasePoolPop,"
    " _objc_getProperty, _objc_setProperty, _objc_setProperty_atomic, _objc_setProperty_nonatomic, _objc_alloc,"
    " _objc_alloc_init, _objc_opt_self, _CFRelease, _CFAutorelease, _usleep, __NSConcreteStackBlock, __Block_object_assign,"
    " __Block_object_dispose ]").replace("NSOperation ]", "NSOperation, NSMutableArray ]")


@tier("mac")
def check_an_object_swift_counts_is_counted_by_its_own_methods() -> None:
    """Every call of the runtime's that takes or gives back a reference to an object Swift counts moves the object's count.

    objc_retain of one did nothing, as the count is Swift's own; but compiled Swift takes a reference with objc_retain
    and gives it back with swift_unknownRelease, which counts. The values of a form's parameters, held as AnyObject, were
    strings of Swift's: each was freed while the dictionary had it, the next string took its block, and an app that showed
    the waiting times of a park ended as it became active. A string of Swift's is the harder half: the frameworks are
    given a copy, and a count of the copy is no count of the string. The library beside the image is there because an app
    with Swift in it has brought one."""
    print("\nan object Swift counts")
    clang = ["xcrun", "-sdk", "iphoneos", "clang", "-arch", "armv7", "-miphoneos-version-min=8.0", "-Os", "-w"]
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "Foundation.tbd").write_text(_COUNTED_STUB)
        (t / "a.m").write_text(_COUNTED_BY_SWIFT)
        (t / "b.c").write_text("int nothing;\n")
        subprocess.run([*clang, "-S", str(t / "a.m"), "-o", str(t / "a.s")], check=True, capture_output=True, timeout=120)
        marked, made = re.subn(r"(\t\.long\t__OBJC_CLASS_RO_\$_(?:Root|Thing|_Tt\w+))\n",
                               r"\1+1\n\t.long\t2, 0, 0, 0, 0, 0, 0\n", (t / "a.s").read_text())
        (t / "a.s").write_text(marked)
        check("the classes are made Swift's", made, 3)
        for name, of in (("a", "a.s"), ("b", "b.c")):
            subprocess.run([*clang, "-dynamiclib", "-nostdlib", "-Wl,-no_adhoc_codesign", "-install_name",
                            f"@executable_path/{name}.dylib", str(t / "Foundation.tbd"), str(t / of), "-o",
                            str(t / f"{name}.dylib")], check=True, capture_output=True, timeout=120)
            subprocess.run([str(M32RUN), "--build-image", str(t / f"{name}.dylib"), str(t / f"{name}.i32")], check=True,
                           capture_output=True, timeout=120)
        names = subprocess.run(["xcrun", "nm", str(t / "a.dylib")], capture_output=True, text=True).stdout
        at = {n: "0x" + a for a, n in re.findall(r"^([0-9a-f]+) . _asked_(\w+)$", names, re.M)}
        # Each way for a string of Swift's in the low byte and for any other object of its in the next.
        asked = {"calls": ("objc_retain counts one up, objc_release and CFRelease down, to the last, and so do the messages", 0x7F7F),
                 "stores": ("objc_storeStrong takes what it stores and lets go of what was there, once each", 0x0F0F),
                 "property": ("a property that retains does too, and its atomic getter's answer is the pool's", 0x3F3F),
                 "pools": ("what is autoreleased is let go of when the pool goes, and not before", 0x3F3F),
                 "weak": ("a weak variable takes one that is there, none on its way out, and is nil after", 0x0F0F),
                 "captured": ("a block that captures one holds it until the block goes", 0x0303),
                 "listed": ("a framework's list holds one, and lets go of it", 0x03)}
        for name, (what, value) in asked.items():
            got = _answer_of(t / "a.i32", at[name], "--lib", str(t / "b.i32"))
            check(what, hex(got) if isinstance(got, int) else got, hex(value))
    # CFRetain is answered in the half of the bridge m32run does not have.
    held = read_source("core/src/bridge/cg_bridge.mm")
    held = held[held.index('if (sym == "_CFRetain" ||'):][:1200]
    check("CFRetain of one is its own method's too, asked before the word is made an object here",
          0 < held.find("if (objc.countSwiftObject(word, true)) return true;") < held.find("obj(word)"), True)
    # Nothing shows from outside but what it costs: a stand-in for every string a list of them let go of.
    check("no stand-in is made for one that goes",
          "swifts ? standInThereIsFor(cpu.r[0]) : objectFor(cpu.r[0])" in read_source("core/src/bridge/objc_bridge.mm"), True)


@tier("mac")
def check_an_accessor_that_only_shares_a_name() -> None:
    """An outlet named as a framework's property of another kind is set by its key, and the framework keeps its own.

    A guest's view with `@property (assign) UIImageView *center` overrides
    -center by its name alone. Its accessors were registered under UIView's
    encoding, as an override is, so key-value coding took the outlet of a nib
    for a point, asked the image view for its -pointValue and raised out of
    -loadNibNamed: and the guest's -viewDidLoad; and today's UIKit, which asks a
    view for its centre as it is pushed, was answered with the image view.

    m32run --keyed has the same clash on a class of Foundation's: an
    NSOperation whose -threadPriority is an object. And it has the other one,
    where the kinds agree and the name came to the framework after the guest
    was built: an NSMutableURLRequest with an -attribution, iOS 15's."""
    print("\nan accessor that only shares its name with a framework's")
    with tempfile.TemporaryDirectory() as tmp:
        stub = _FOUNDATION_STUB.replace("NSOperation ]", "NSOperation, NSMutableURLRequest, NSURLRequest, NSMutableArray, NSArray ]")
        image = _class_image(Path(tmp), _CLASS_WITH_LATER_NAMES, stub)
        runs = [subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", sdk, "--keyed"],
                               capture_output=True, text=True, timeout=180) for sdk in ("4.3", "26.0")]
    r = runs[0]
    both = []
    for run in runs:
        out = re.sub(r"\033\[[0-9;]*m", "", run.stdout)
        at = out.find("accessors that share a framework's names")
        both.append(dict(re.findall(r"^  (\S.*?): (.*)$", out[at:], re.M)) if at >= 0 else {})
    said, later = both
    check("a value set by its key is the guest's own accessor's to keep, and is read by it",
          (r.returncode, said.get("a value set by its key is the guest's to read"), said.get("...and is read by its key")),
          (0, "yes", "yes"))
    check("...while the framework sets and reads the property it knows",
          (said.get("the framework is answered by its own"), said.get("...and the guest's is as it was")),
          ("0.5, and 0.25 once it has set it", "yes"))
    check("the guest's own sends reach its own", said.get("the guest's own send reaches its own"), "yes")
    check("one of the framework's kind is an override of it, and other keys are the framework's",
          (said.get("an accessor of the framework's kind is an override"), said.get("another key is the framework's")),
          ("77", "yes"))
    check("a name the framework took since is two things: the guest's own number and the framework's",
          (said.get("the guest's own number, and the framework's"), said.get("...once the framework has set its own")),
          ("7, 0", "7, 1"))
    check("...and the guest's is what key-value coding reads and sets, as the number it is",
          said.get("...and by its key"), "7, and -5 and 1 once set by it")
    check("...an object by such a name too, and what a category puts on every object of the framework's",
          (said.get("an object by such a name is the guest's"), said.get("one on every request is asked by the guest alone")),
          ("yes; the framework has its own: yes", "5, and 0 for the framework"))
    check("...and a method one of the classes above it took, which is no accessor",
          said.get("a method on every list is the guest's alone too"), "yes, and the framework has its own: yes")
    # A category of Foundation's is answered past for the framework as it is, so that this one is off the class shows in
    # the log alone.
    check("...which is not put on the class, as it is for an app linked after",
          ["category -[NSMutableArray differenceFromArray:]" in run.stderr for run in runs], [False, True])
    check("...while for an app linked after the name came it is an override, as it is on a device",
          (later.get("the guest's own number, and the framework's"), later.get("one on every request is asked by the guest alone")),
          ("7, 7", "5, and 1 for the framework"))
    src = read_source("core/src/bridge/objc_bridge.mm")
    known = src[src.index("        auto known = realm.imps.find({(const void*)target, (const void*)sel});\n"
                          "        if (known != realm.imps.end()) {"):][:900]
    check("a later session of the guest re-aims it and leaves it off the class",
          0 < known.find("known->second->guest_imp = imp;") < known.find("if (known->second->by_key_only) {")
          < known.find("class_replaceMethod("), True)


_NUMBERS_FOR_OBJECTS = """
@interface NSObject { Class isa; }
@end
@interface NSMutableArray : NSObject
+ (id)array;
- (signed char)containsObject:(id)object;
@end
int asks(void) {
    static const int words[] = {0x7fffffff, 0x7ffffffc, 0x7ffffff9, -1, 3};
    id none = [NSMutableArray array];
    int answered = 0;
    for (int i = 0; i < 5; i++) answered += ![none containsObject:(id)words[i]];
    return answered;
}
"""


@tier("mac")
def check_a_number_among_the_last_bytes_is_no_object() -> None:
    """A word that names one of the guest's last bytes is not read past them to see what object it is.

    A board game's own -setPath: takes the number of a square and is given INT_MAX for none. The argument of a method
    of that name is looked at for a path to fold, as the framework's are, and 0x7fffffff is the last byte of the
    guest's stack: the eight bytes of an isa there ran into the page after it, which is closed, and the launcher
    ended. An argument of a framework's method is looked at in the same way."""
    print("\na number where an object would be")
    with tempfile.TemporaryDirectory() as tmp:
        stub = _FOUNDATION_STUB.replace("dyld_stub_binder ]", "dyld_stub_binder, _objc_msgSend ]").replace(
            "NSOperation ]", "NSMutableArray ]")
        image = _class_image(Path(tmp), _NUMBERS_FOR_OBJECTS, stub)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = re.search(r"^([0-9a-f]+) . _asks$", names, re.M)
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--guestcall", "0x" + at[1]],
                           capture_output=True, text=True, timeout=120)
    check("each is no object, and the host goes on",
          (r.returncode, re.findall(r"returned .*(0x\w+)$", re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M)), (0, ["0x5"]))

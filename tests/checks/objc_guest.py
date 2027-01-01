"""The Objective-C bridge: what a guest is told about itself, its container, its run loop and its windows."""

from __future__ import annotations

from pathlib import Path
import os
import platform
import re
import struct
import subprocess
import sys
import tempfile

from tests.checks.objc_classes import _FOUNDATION_STUB, _class_image
from tests.harness import (CATEGORIES_APP, CATEGORIES_IMAGE, M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, field, launcher_info,
                            read_source)
from tests.harness import launcher_model, launcher_view
from tests.harness import tier  # noqa: E402
from tools import fixtures
from tools.m32 import MachO
from tools.m32 import ObjCImage


@tier("anywhere")
def check_the_stores_refusal_is_no_system_alert() -> None:
    """iTunesStoreUI's "Legacy web view not allowed" is not put on SpringBoard.

    A store page that is a web page fails on iOS 27 with SSErrorDomain 111,
    and -[SUViewController presentDialogForError:pendUntilVisible:] hands it to
    itunesstored, which shows it as a system alert. A guest may fetch its store
    at launch or on its store tab, and the alert held the launcher out of the
    foreground -- a crawl stopped on it every time.
    """
    print("\nthe store's refusal is no system alert")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index('Class dialog = objc_getClass("ISDialog");')
    arm = src[i:i + 1500]
    # Made from the error wherever it is made: SUViewController's dialog was
    # declined and the alert still arrived through another path.
    check("no ISDialog is made from error 111 of SSErrorDomain, and the rest are",
          ("error.code == 111 && [error.domain isEqualToString:@\"SSErrorDomain\"]" in arm,
           "return was(self, make, error);" in arm),
          (True, True))
    check("...patched once the class exists, not once per process",
          "static std::atomic<bool> store_dialog_patched{false};" in src, True)
    # A guest may load the store's frameworks after its classes are bound, and
    # then the alert arrived with the patch never made.
    q = src[src.index("void quietTheStoreAsImagesArrive() {"):]
    q = q[:q.index("\n}\n")]
    check("...and asked again on the main queue as each image arrives",
          ("_dyld_register_func_for_add_image(" in q,
           "dispatch_async(dispatch_get_main_queue(), ^{ quietTheStore(); });" in q,
           "quietTheStoreAsImagesArrive();" in src),
          (True, True, True))
    # And the update check, whose answer is itunesstored's own サインイン sheet.
    j = src.index('sel_registerName("startWithUpdatesResponseBlock:")')
    upd = src[j:j + 1200]
    check("...and the store is not asked for updates to the guest",
          ("copied(@[], nil);" in upd, "dispatch_async(dispatch_get_main_queue()" in upd),
          (True, True))
    # Nor to sign in: a guest's directory requests sent SSAuthenticateRequest
    # and the sign-in sheet queued with the alerts.
    k = src.index('Class req = objc_getClass("SSAuthenticateRequest");')
    auth = src[k:k + 2600]
    check("...nor to sign in, both ways a request is started ending as a Cancel",
          ("copied(nil, cancelled());" in auth,
           'sel_registerName("request:didFailWithError:")' in auth),
          (True, True))


@tier("anywhere")
def check_a_class_an_umbrella_brought_is_found() -> None:
    """A class bound to a framework that used to re-export its own is loaded.

    The bind names the image a class was found through at link time, which
    for a re-exported framework is the umbrella. A guest that links Social has
    its ACAccountStore bound there. Social re-exported Accounts then and does
    not now, so the class was missing and the guest's +alloc went to a trap.
    """
    print("\na class an umbrella brought is found")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("static const struct { const char* prefix; const char* framework; } kMoved[] = {")
    block = src[i:i + 700]
    check("Accounts is loaded for an AC class its bind did not find",
          '{"AC", "Accounts"},' in block
          and "if (loadImportLibrary(m.framework, want)) cls = objc_getClass(want);" in block, True)
    check("...and only for a prefix followed by the class's own capital",
          "!isupper((unsigned char)want[n])" in block, True)
    # And a UIKit class of the guest's era that this iOS no longer has, named
    # by a nib: the whole archive fails on one name it cannot resolve. A main
    # nib may name UIPushButton beside its UIButtons.
    era = src[src.index("constexpr EraClass kEraClasses[] = {"):]
    era = era[:era.index("};")]
    check("a retired nib class is decoded as what it would be now",
          ('{"UIRoundedRectButton", "UIButton"},' in era,
           '{"UIPushButton", "UIButton"},' in era), (True, True))
    # And a class asked of the guest's bundle by name, which NSBundle answers
    # from an executable it never loaded.
    i = src.index('strcmp(sel_name, "classNamed:") == 0) {')
    arm = src[i - 200:i + 600]
    check("the guest's bundle answers classNamed: with the guest's own classes",
          ("receiver == (id)guest_bundle_" in arm,
           "cls = classForGuestName(name.UTF8String);" in arm), (True, True))
    # The view-argument check is for UIKit's own -setView:, -addSubview: and
    # -setRootViewController:: a guest's own class may have a `view` property of
    # its own, and refusing it failed every -drawView:.
    i = src.index("auto uikitReceiverFor = [&](const char* sel) -> bool {")
    arm = src[i:i + 1600]
    check("a view argument is only checked for a UIKit receiver",
          ("strcmp(sel_name, \"setRootViewController:\") == 0) &&\n        uikitReceiverFor(sel_name)) {" in arm,
           "classDescendsFrom(nativeClassOf((const void*)receiver), want)" in arm),
          (True, True))
    # A modal change made while another is under way waits its turn rather
    # than being dropped: a guest dismissed its loading screen and presented its
    # menu before the loading screen's own presentation had finished, and the
    # loading screen stayed up over the menu for good.
    i = src.index("// A modal change made while another is still under way.")
    # To where the arm after it begins: a fixed length ran out once the
    # queue's turn learnt to move a screen of the host's.
    arm = src[i:src.index("UIViewController* moved = Ios32ScreenMovedFrom(receiver, &now);", i)]
    # A GL view an app put straight into its window, beside a controller that
    # accepts landscape, was never turned by UIKit: such an app turns its own
    # world in it, and given the landscape screen as well its menu came up
    # turned twice.
    gr = read_source("core/host/guest_runtime.mm")
    i = gr.index("draws with a GL view of the window's own")
    region = gr[i - 3200:i]
    helper = gr[gr.index("static UIView* guestGLViewBesideTheController(UIViewController* vc) {"):]
    helper = helper[:helper.index("\n}\n")]
    check("a window-owned GL view keeps the launcher's turn",
          ("UIView* const vc_view = vc.viewIfLoaded;" in helper,
           'NSClassFromString(@"CAMetalLayer")' in helper,
           "g_asked_controller_rotation = true;" in region,
           "if (UIView* found = guestGLViewBesideTheController(vc)) {" in region,
           "for (UIView* sub in v.subviews)" in helper),
          (True, True, True, True, True))
    # Asked mid-settle, so half the window rather than all of it: a guest's GL
    # view may be 576x768 of a 1024x768 window when asked.
    check("...found at half the window, as it may be between sizes",
          "const CGFloat need = 0.5 * w.bounds.size.width * w.bounds.size.height;"
          in helper, True)
    # And only where the controller shows nothing of its own: a guest's may
    # hold the menu's buttons, which UIKit did turn.
    check("...and not past a controller with something of its own to show",
          "for (UIView* sub in vc_view.subviews) shows |= !sub.hidden && sub.alpha > 0.01;" in helper
          and "if (!shows || isSeenInFrontOf(found, vc_view)) return found;" in helper, True)
    # A controller's view the app gave a quarter turn itself is the turn UIKit
    # would have made, so its window stays turned: a guest may rotate its
    # EAGLView before handing it to a controller that accepts LandscapeRight,
    # and on the landscape screen as well its menus came up on their side.
    j = region.index("UIView* const vc_view = vc.viewIfLoaded;")
    k = region.index("if (UIView* found = guestGLViewBesideTheController(vc)) {")
    turn = region[j:k]
    check("...nor for a controller whose view carries a quarter turn already",
          ("fabs(fabs(t.b) - 1) < 1e-3 && fabs(t.b + t.c) < 1e-3" in turn,
           "g_asked_controller_rotation = true;" in turn,
           "return;" in turn),
          (True, True, True))
    check("a modal change asked for mid-transition waits its turn",
          ("modalChangeUnderWay(me) || g_modal_queues[key].count" in arm,
           'strcmp(sel_name, "presentModalViewController:animated:") == 0' in arm,
           'strcmp(sel_name, "dismissModalViewControllerAnimated:") == 0' in arm,
           "drainModalQueue(me)" in arm), (True, True, True, True))
    # Queued and answered: left on the trap, the guest asked again for ever
    # and every ask was queued again.
    queued = src[src.index("[queue addObject:change];", i):]
    queued = queued[:queued.index("return result;")]
    check("...and the queued send returns to the guest",
          "returnToGuest(interpreter, 0);" in queued, True)
    # A waiting presentation never passes the arm that takes a controller out
    # of the parent its nib gave it, and UIKit raised that it had one -- out of
    # a main-queue block, which ended the launcher. A guest's screen may be a
    # navigation controller out of its nib. So the nib's parent is taken
    # away at its turn too, and one still parented or already up is dropped.
    # And it is the same code as the arm's, tab lending included: the same
    # screen is a tab of the guest's root, and taken out of the nib alone it
    # stayed the tab bar's and was dropped (before: takeOutOfNibParent, which
    # kept a listed tab).
    change = src[src.index("void (^change)(void) = [[^{", i):]
    change = change[:change.index("} copy] autorelease];")]
    free = src[src.index("void ObjCBridge::freeForPresentation(void* vc_v) {"):]
    free = free[:free.index("\n}\n")]
    arm_present = src[src.index("Something that is not a controller at all, which UIKit takes"):]
    arm_present = arm_present[:arm_present.index("The share sheet goes up on the host's side")]
    check("...and a waiting presentation is freed of its parent at its turn, as the arm does",
          ("if (shown) freeForPresentation((void*)shown);" in change,
           "freeForPresentation(shown);" in arm_present,
           "if (![listed containsObject:vc]) {" in free,
           "[vc removeFromParentViewController];" in free,
           "lendTabForPresentation((void*)vc, (void*)parent);" in free,
           "void takeOutOfNibParent(" in src),
          (True, True, True, True, True, False))
    check("...or dropped where it is still somebody's or already up",
          ("if (shown && (shown.parentViewController ||\n"
           "                                      shown.presentingViewController)) {" in change,
           change.index("freeForPresentation((void*)shown);")
           < change.index("shown.presentingViewController)) {")
           < change.index("[from presentViewController:shown\n"),
           "} else if (shown) {" in change),
          (True, True, True))
    drain = src[src.index("void drainModalQueue(UIViewController* me) {"):]
    drain = drain[:drain.index("\n}\n")]
    check("...and the queue is made in order, one transition at a time",
          ("if (modalChangeUnderWay(me)) {" in drain,
           "[queue removeObjectAtIndex:0];" in drain), (True, True))
    # A container's view going into a window loads the child it shows, as the
    # era's -addSubview: did: a guest may fill its main menu's outlets on the
    # next line, and they were all still nil.
    fn = src[src.index("void ObjCBridge::loadVisibleChildOnArrival("):]
    fn = fn[:fn.index("\n}\n")]
    check("a container's view arriving in a window loads its visible child",
          ("[(id)receiver isKindOfClass:[UIWindow class]]" in fn,
           "((UINavigationController*)owner).topViewController" in fn,
           "((UITabBarController*)owner).selectedViewController" in fn,
           "if (!child || child.isViewLoaded) return;" in fn,
           "[child loadViewIfNeeded];" in fn,
           "loadVisibleChildOnArrival(receiver, sel_name, storage);" in src),
          (True,) * 6)
    # Whose view it is, by UIView's own -nextResponder rather than its
    # _viewDelegate, which the SDK does not declare: run on Mac Catalyst by
    # objc_standins.py's
    # check_a_containers_view_is_told_its_controller_by_its_next_responder.
    check("...the container told by the view's next responder, not by an ivar of UIView's",
          ("id owner = controllerOfView(view);" in fn, "_viewDelegate" in fn), (True, False))


@tier("anywhere")
def check_the_sweep() -> None:
    """Every staged app, in one reading, because a shared fix touches them all.

    One app at a time is how this project is worked, and it is how a change to
    the interpreter or the bridge ships without anybody noticing that it moved
    three other apps -- in either direction. Two of today's fixes were in parts
    every app runs through: the pc an instruction reads, and the conditions on
    an IT block. There is no way to know what either did to the other
    twenty-odd apps except to run them.

    So: launch each in turn under IOS32_AUTOLAUNCH, wait, screenshot, read the
    log. One line per app -- whether its delegate ran, how far its interpreter
    got, whether anything is being drawn, and the first thing it asked for that
    nothing answered -- and a screenshot each, which is the half no counter can
    replace: an app can run ten million instructions a second at sixty frames
    and show a black screen.

    Deliberately not a pass or a fail. Half of these talk to servers switched
    off a decade ago and there is nothing to be done about that; what the table
    is for is the difference between two runs of it.
    """
    sweep = ROOT / "tools/sweep.py"
    check("there is a way to run every staged app in one go", sweep.exists(), True)
    if not sweep.exists():
        return
    src = sweep.read_text()
    # Read from the adoption line rather than from -didFinishLaunching: the
    # callback trace is budgeted, and an app that spends its budget during
    # +load has its own delegate call fall off the end -- which read as "it
    # never launched" for four apps that plainly run.
    check("...one at a time, each from a clean log",
          "path.unlink(missing_ok=True)" in src and "AUTOLAUNCH" in src, True)
    # The four readings that separate the cases a black screenshot cannot.
    for want in ("ios32: adopted a", "guest steps", "metal: ([0-9]+) frames",
                 "no bridge for"):
        check(f"...reading {want!r} back", want in src, True)
    check("...and a screenshot each, which no counter replaces",
          "screenshot" in src, True)
    # An app with no image is refused by the launcher rather than run, and
    # saying so is not the same as saying it failed.
    check("...saying which apps have no image rather than running them",
          "not converted" in src, True)
    rc = subprocess.run([sys.executable, str(sweep), "--help"],
                        capture_output=True, text=True)
    check("...and it runs", rc.returncode, 0)


@tier("anywhere")
def check_a_request_says_which_app_is_asking() -> None:
    """The guest introduced itself to every server as the launcher.

    CFNetwork builds a default User-Agent out of the *process's* bundle, and
    the process is ios32. A guest that does not set one itself -- which is most
    of them, because on a phone the default was already right -- has been
    telling every server it talks to that it is an app called ios32, and a good
    many servers of this era answer by who is asking.

    So a request with no agent of its own gets one built from the guest's own
    bundle: its name and version, then this machine's CFNetwork and Darwin,
    which are true. The framework is handed a copy; the guest keeps the request
    it made, unedited, and NSURLConnection copies it anyway.

    Not every server is satisfied by it: one answers 301 to the very URL it was
    asked for, forever, for any agent with "CFNetwork" in it, and 200 for every
    other one -- so the app is told its connection failed with "too many
    redirects". Which is why the trace now says both the agent that went out
    and what a failure failed with: a request App Transport Security refused, a
    host that does not resolve, a server switched off and a server that will
    not talk to this agent all reach the guest as one selector, and the app's
    answer to all four is one alert.
    """
    src = read_source("core/src/bridge/objc_bridge.mm")
    agent = src[src.index("void* ObjCBridge::guestUserAgent()"):]
    agent = agent[:agent.index("\n}\n")]
    check("the agent is built from the guest's bundle, not the host's",
          "(NSBundle*)guestBundle();" in agent and "CFBundleName" in agent, True)
    check("...in CFNetwork's own shape",
          '@"%@/%@ CFNetwork/%@ Darwin/%s"' in agent, True)
    check("...and once, because it cannot change while an app is up",
          "if (guest_agent_) return guest_agent_;" in agent, True)
    arm = src[src.index("        // Who the request says is asking."):]
    arm = arm[:arm.index("\n        }\n")]
    check("...put on a request that has none of its own",
          'valueForHTTPHeaderField:@"User-Agent"' in arm and "mutableCopy" in arm,
          True)
    check("...as a copy, so the guest's own request is untouched",
          "cpu.r[2] = handleFor([named autorelease]);" in arm, True)
    # And the two lines that made this findable at all.
    check("the trace says which agent went out",
          '@"%@ %@ as %@"' in src, True)
    check("...and what a failed request failed with",
          "net: failed -- %@ %ld: %@" in src, True)
    # The lines' budget is spent by a line, not by a callback: asked before
    # the selector, it was gone after the first thirty callbacks of any kind
    # and no connection's answer was ever written.
    asks = re.findall(r"if \(([^{]*?netSaidLessThan\(\d+\)[^{]*?)\) \{", src)
    check("...its budget asked for only once the selector is a connection's",
          (len(asks), [a.rstrip().endswith("b->netSaidLessThan(60)") and "t->selector ==" in a
                       for a in asks]),
          (2, [True, True]))


_FRAMEWORK_OBJECT_PROBE = r"""
#include "ios32/framework_object.h"
#import <Foundation/Foundation.h>
#include <ffi.h>
#include <sys/mman.h>
#include <cstdio>

static void say(const char* what, bool v) { printf("%s: %s\n", what, v ? "yes" : "no"); }

static void fromTheGuest(ffi_cif*, void* ret, void**, void*) {
    *static_cast<id*>(ret) = @"the guest's";
}

// As allocateClassPairAsRegistered makes a class where the guest carries
// Swift: objc_initializeClassPair into anonymous memory of its own.
static Class madeInReach(Class super, const char* name) {
    using Initialize = Class (*)(Class, const char*, Class, Class);
    static const auto initialize =
        reinterpret_cast<Initialize>(dlsym(RTLD_DEFAULT, "objc_initializeClassPair"));
    if (!initialize) return nil;
    auto* region = static_cast<uint8_t*>(
        mmap(nullptr, 1 << 16, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0));
    if (region == MAP_FAILED) return nil;
    Class made = initialize(super, name, (Class)region, (Class)(region + 64));
    if (made) objc_registerClassPair(made);
    return made;
}

// As it makes one everywhere else.
static Class madeAtRunTime(Class super, const char* name) {
    Class made = objc_allocateClassPair(super, name, 0);
    if (made) objc_registerClassPair(made);
    return made;
}

int main() {
    @autoreleasepool {
        // A connection delegate of the guest's own below NSData, with no
        // -length -- and what the line that took it for the data asked.
        Class loader_cls = madeAtRunTime([NSData class], "GuestLoader");
        id loader = class_createInstance(loader_cls, 0);
        say("old way: a kind of NSData", [loader isKindOfClass:[NSData class]]);
        @try {
            (void)[(NSData*)loader length];
            say("old way: -length answered", true);
        } @catch (NSException* e) {
            printf("old way: -length raised %s\n", e.name.UTF8String);
        }
        say("a class made at run time has an image", class_getImageName(loader_cls) != nullptr);
        say("guest NSData made at run time",
            ios32::frameworkObjectToAsk(loader, [NSData class], {@selector(length)}));
        Class reach_cls = madeInReach([NSData class], "GuestLoaderInReach");
        say("made in reach", reach_cls != nil);
        if (reach_cls) {
            say("a class made in reach has an image", class_getImageName(reach_cls) != nullptr);
            say("guest NSData made in reach",
                ios32::frameworkObjectToAsk(class_createInstance(reach_cls, 0), [NSData class],
                                            {@selector(length)}));
        }
        Class below = madeAtRunTime(loader_cls, "GuestLoaderBelow");
        say("guest NSData below a guest class",
            ios32::frameworkObjectToAsk(class_createInstance(below, 0), [NSData class],
                                        {@selector(length)}));
        Class err_cls = madeAtRunTime([NSError class], "GuestError");
        id guest_err = [[err_cls alloc] initWithDomain:@"d" code:1 userInfo:nil];
        say("guest NSError", ios32::frameworkObjectToAsk(guest_err, [NSError class], {@selector(domain)}));
        Class str_cls = madeAtRunTime([NSString class], "GuestString");
        id guest_str = class_createInstance(str_cls, 0);
        say("guest NSString", ios32::frameworkStringToWrite(guest_str));
        printf("guest NSString for the log: %s\n",
               [[ios32::forTheLog(guest_str, [NSString class]) description] UTF8String]);

        NSData* inline_data = [NSData dataWithBytes:"abc" length:3];
        NSMutableData* big = [NSMutableData dataWithLength:1 << 20];
        NSError* err = [NSError errorWithDomain:NSURLErrorDomain code:-1009
                                        userInfo:@{NSLocalizedDescriptionKey : @"offline"}];
        NSString* tagged = [NSString stringWithFormat:@"%d", 7];
        NSString* heap = [NSString stringWithFormat:@"%@ and a good deal more than a tag holds", @"this"];
        say("framework NSData", ios32::frameworkObjectToAsk(inline_data, [NSData class], {@selector(length)}));
        say("framework NSMutableData", ios32::frameworkObjectToAsk(big, [NSData class], {@selector(length)}));
        say("framework NSError",
            ios32::frameworkObjectToAsk(err, [NSError class],
                                        {@selector(domain), @selector(code), @selector(userInfo)}));
        say("framework NSDictionary",
            ios32::frameworkObjectToAsk(err.userInfo, [NSDictionary class], {@selector(objectForKey:)}));
        say("tagged NSString", ios32::frameworkStringToWrite(tagged));
        say("heap NSString", ios32::frameworkStringToWrite(heap));
        say("literal NSString", ios32::frameworkStringToWrite(@"literal"));
        say("tagged NSString for the log is itself", ios32::forTheLog(tagged, [NSString class]) == tagged);
        say("NSData asked as an NSError", ios32::frameworkObjectToAsk(inline_data, [NSError class], {}));
        say("a class object", ios32::frameworkObjectToAsk((id)[NSData class], [NSData class], {}));
        say("nil", ios32::frameworkObjectToAsk(nil, [NSData class], {}));
        say("a selector no class has",
            ios32::frameworkObjectToAsk(inline_data, [NSData class],
                                        {sel_registerName("noSuchSelectorAnywhere")}));

        // A guest category's method on a framework class: a libffi closure,
        // as the bridge makes every trampoline, and a block implementation.
        static ffi_cif cif;
        static ffi_type* args[] = {&ffi_type_pointer, &ffi_type_pointer};
        void* code = nullptr;
        auto* closure = static_cast<ffi_closure*>(ffi_closure_alloc(sizeof(ffi_closure), &code));
        const bool made =
            closure && ffi_prep_cif(&cif, FFI_DEFAULT_ABI, 2, &ffi_type_pointer, args) == FFI_OK &&
            ffi_prep_closure_loc(closure, &cif, fromTheGuest, nullptr, code) == FFI_OK;
        say("a closure was made", made);
        say("a closure is in an image", ios32::codeInAnImage(code));
        class_replaceMethod([NSError class], @selector(localizedFailureReason), (IMP)code, "@@:");
        printf("replaced -localizedFailureReason answers: %s\n", [[err localizedFailureReason] UTF8String]);
        say("NSError asked a closure's method",
            ios32::frameworkObjectToAsk(err, [NSError class], {@selector(localizedFailureReason)}));
        say("NSError asked its own methods beside it",
            ios32::frameworkObjectToAsk(err, [NSError class], {@selector(domain)}));
        IMP block = imp_implementationWithBlock(^id(id) { return @"the guest's block"; });
        say("a block implementation is in an image", ios32::codeInAnImage((const void*)block));
        class_replaceMethod([NSError class], @selector(localizedRecoverySuggestion), block, "@@:");
        say("NSError asked a block's method",
            ios32::frameworkObjectToAsk(err, [NSError class], {@selector(localizedRecoverySuggestion)}));
        // On a class above the receiver's, which the receiver inherits.
        class_replaceMethod([NSObject class], @selector(autoContentAccessingProxy), (IMP)code, "@@:");
        printf("an inherited replacement answers: %s\n",
               [[(id)[inline_data autoContentAccessingProxy] description] UTF8String]);
        say("NSData asked a method replaced above it",
            ios32::frameworkObjectToAsk(inline_data, [NSData class], {@selector(autoContentAccessingProxy)}));
        // _objc_msgForward, which is in libobjc's image, and which a hooking
        // library points a method at to route it to its own -forwardInvocation:.
        class_replaceMethod([NSError class], @selector(helpAnchor), (IMP)_objc_msgForward, "@@:");
        say("NSError asked a method pointed at the forwarding",
            ios32::frameworkObjectToAsk(err, [NSError class], {@selector(helpAnchor)}));
        const void* domain_imp =
            (const void*)class_getMethodImplementation([NSError class], @selector(domain));
        say("an image's code is answered the same a second time, from what was kept",
            ios32::codeInAnImage(domain_imp) && ios32::codeInAnImage(domain_imp));
        say("a closure is answered the same a second time, from what was kept",
            !ios32::codeInAnImage(code) && !ios32::codeInAnImage(code));

        // A concrete class's own storage, through its own getters: a class of
        // the guest's below it that answers nothing itself is asked as well.
        Class exc_cls = madeAtRunTime([NSException class], "GuestException");
        NSException* thrown = [[exc_cls alloc] initWithName:@"GuestError"
                                                     reason:@"the guest's reason"
                                                   userInfo:nil];
        const bool exc_asked = ios32::frameworkMethodsOfKind(
            thrown, [NSException class], {@selector(name), @selector(reason)});
        say("guest NSException that answers nothing itself, by its methods", exc_asked);
        if (exc_asked) {
            const char* n = ios32::frameworkUTF8(thrown.name);
            const char* r = ios32::frameworkUTF8(thrown.reason);
            printf("it was raised with: %s: %s\n", n ? n : "?", r ? r : "?");
        }
        say("guest NSException, by the strict rule",
            ios32::frameworkObjectToAsk(thrown, [NSException class], {@selector(name)}));
        Class own_reason = madeAtRunTime([NSException class], "GuestExceptionWithItsOwnReason");
        class_addMethod(own_reason, @selector(reason),
                        imp_implementationWithBlock(^id(id) { return @"the guest's own words"; }),
                        "@@:");
        say("guest NSException that answers -reason itself, by its methods",
            ios32::frameworkMethodsOfKind(
                [[own_reason alloc] initWithName:@"n" reason:@"r" userInfo:nil],
                [NSException class], {@selector(name), @selector(reason)}));
        NSURL* where = [NSURL URLWithString:@"http://example.invalid/"];
        Class req_cls = madeAtRunTime([NSMutableURLRequest class], "GuestRequest");
        say("guest NSMutableURLRequest, by its methods",
            ios32::frameworkMethodsOfKind([[req_cls alloc] initWithURL:where], [NSURLRequest class],
                                          {@selector(URL), @selector(HTTPMethod),
                                           @selector(valueForHTTPHeaderField:)}));
        say("framework NSMutableURLRequest, by its methods",
            ios32::frameworkMethodsOfKind([NSMutableURLRequest requestWithURL:where],
                                          [NSURLRequest class],
                                          {@selector(URL), @selector(HTTPMethod),
                                           @selector(valueForHTTPHeaderField:)}));
        say("guest NSError, by its methods",
            ios32::frameworkMethodsOfKind(guest_err, [NSError class],
                                          {@selector(domain), @selector(code), @selector(userInfo)}));
        say("NSError pointed at the forwarding, by its methods",
            ios32::frameworkMethodsOfKind(err, [NSError class], {@selector(helpAnchor)}));
        say("NSError with a closure's method, by its methods",
            ios32::frameworkMethodsOfKind(err, [NSError class], {@selector(localizedFailureReason)}));
        // And why an abstract cluster keeps the strict rule: by its methods the
        // guest's NSData with no -length passes, because the -length it
        // inherits is NSData's own -- the one that raises.
        say("guest NSData, by its methods",
            ios32::frameworkMethodsOfKind(loader, [NSData class], {@selector(length)}));
    }
    return 0;
}
"""


@tier("mac")
def check_a_log_line_asks_only_a_frameworks_object() -> None:
    """A diagnostic sends no message to an object that may be the guest's.

    The `net:` line for connection:didReceiveData: looked for the first NSData
    among the callback's arguments, from self on, with -isKindOfClass:, and
    asked it its -length. Self is the delegate, and a guest's may be a class
    of its own below NSData that never implemented -length: Foundation raised
    "-length only defined for abstract class" for the log's question, out of
    the guest's callback, and the app died at its first download. Before the
    line's budget was fixed to be spent only by a connection's callbacks it
    was hardly ever reached, which is why the app had played.

    framework_object.h is the rule every such line goes through now: every
    class from the object's up is from an image, one of them is the kind
    asked about, and every method the line will send is in an image. This
    compiles the header and holds it to that against a class below NSData
    made both ways the bridge makes a guest's class (objc_allocateClassPair,
    and objc_initializeClassPair into memory of its own), a class below that,
    the guest's NSError and NSString, the framework's own objects, and a
    framework method replaced by a libffi closure -- which is what a guest
    category's trampoline is -- by a block, by _objc_msgForward, and on a
    class above the receiver's. It shows first that the old question really
    raises.

    And the second entry point, frameworkMethodsOfKind, for a concrete class
    whose getters only read its own storage: a guest's NSException, NSError
    and URL request that answer nothing themselves are asked through the
    framework's getters -- an uncaught guest exception's report keeps its name
    and reason -- and one that answers -reason itself is not. The guest's NSData
    with no -length passes that one too, which is why the abstract clusters
    keep the strict rule.
    """
    print("\na log line asks only a framework's object")
    with tempfile.TemporaryDirectory() as tmp:
        probe = Path(tmp) / "framework_object.mm"
        probe.write_text(_FRAMEWORK_OBJECT_PROBE)
        exe = Path(tmp) / "framework_object"
        built = subprocess.run(
            ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-arch", "arm64",
             f"-I{ROOT / 'core/include'}", f"-I{ROOT / 'third_party/libffi-config'}",
             "-framework", "Foundation", str(ROOT / "build/third_party/macos/libffi.a"), "-o", str(exe), str(probe)],
            capture_output=True, text=True, timeout=300)
        check("the probe builds", built.stderr.strip() if built.returncode else "", "")
        if built.returncode:
            return
        out = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60).stdout
    said = dict(re.findall(r"^(.+?): (yes|no)$", out, re.M))
    check("the old question takes the guest's class for NSData, and -length raises",
          (said.get("old way: a kind of NSData"),
           "old way: -length raised NSInvalidArgumentException" in out),
          ("yes", True))
    check("a class made at run time, either way, has no image",
          (said.get("a class made at run time has an image"), said.get("made in reach"),
           said.get("a class made in reach has an image")),
          ("no", "yes", "no"))
    check("...so no object of the guest's is asked",
          [said.get(k) for k in ("guest NSData made at run time", "guest NSData made in reach",
                                 "guest NSData below a guest class", "guest NSError",
                                 "guest NSString")],
          ["no"] * 5)
    check("...and one is written by its class",
          "guest NSString for the log: a GuestString" in out, True)
    check("the framework's own are asked",
          [said.get(k) for k in ("framework NSData", "framework NSMutableData", "framework NSError",
                                 "framework NSDictionary", "tagged NSString", "heap NSString",
                                 "literal NSString", "tagged NSString for the log is itself")],
          ["yes"] * 8)
    check("...but not as what they are not, nor a class, nil or a method nobody has",
          [said.get(k) for k in ("NSData asked as an NSError", "a class object", "nil",
                                 "a selector no class has")],
          ["no"] * 4)
    check("a trampoline is in no image, a closure or a block",
          (said.get("a closure was made"), said.get("a closure is in an image"),
           said.get("a block implementation is in an image")),
          ("yes", "no", "no"))
    check("...so a framework method a guest's category took over is not asked, here or above",
          ("replaced -localizedFailureReason answers: the guest's" in out,
           said.get("NSError asked a closure's method"),
           said.get("NSError asked a block's method"),
           "an inherited replacement answers: the guest's" in out,
           said.get("NSData asked a method replaced above it")),
          (True, "no", "no", True, "no"))
    check("...and the methods beside it still are",
          said.get("NSError asked its own methods beside it"), "yes")
    check("a method pointed at _objc_msgForward is not asked, though libobjc is an image",
          said.get("NSError asked a method pointed at the forwarding"), "no")
    check("whether code is in an image is kept, both answers",
          (said.get("an image's code is answered the same a second time, from what was kept"),
           said.get("a closure is answered the same a second time, from what was kept")),
          ("yes", "yes"))
    # The concrete classes, by their methods: a guest's exception that overrides
    # nothing says what it was raised with -- the uncaught throw's report puts
    # that in front of the person -- and one that answers -reason itself is
    # not asked.
    check("a guest's NSException that answers nothing itself is asked by its methods",
          (said.get("guest NSException that answers nothing itself, by its methods"),
           "it was raised with: GuestError: the guest's reason" in out,
           said.get("guest NSException, by the strict rule")),
          ("yes", True, "no"))
    check("...and one that answers -reason itself is not",
          said.get("guest NSException that answers -reason itself, by its methods"), "no")
    check("...nor is a framework method a guest took over, by closure or by forwarding",
          (said.get("NSError with a closure's method, by its methods"),
           said.get("NSError pointed at the forwarding, by its methods")),
          ("no", "no"))
    check("a guest's URL request and NSError are asked by their methods, as the framework's are",
          [said.get(k) for k in ("guest NSMutableURLRequest, by its methods",
                                 "framework NSMutableURLRequest, by its methods",
                                 "guest NSError, by its methods")],
          ["yes"] * 3)
    # Which is why NSData, NSString, NSArray and NSDictionary keep the strict
    # rule: the -length a guest's NSData inherits is NSData's own, and raises.
    check("...but an abstract cluster's own method passes by its methods, so it keeps the strict rule",
          said.get("guest NSData, by its methods"), "yes")
    # And it is the header the bridge reads, in both of the units that use it.
    for unit in ("core/src/bridge/objc_bridge.mm", "core/src/bridge/libc_bridge.mm"):
        check(f"{unit.rsplit('/', 1)[1]} includes it",
              '#include "ios32/framework_object.h"' in read_source(unit), True)


# An answer without a server: a data: address, whose bytes CFNetwork makes of the address itself.
_HEARS_A_BODY = """
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@interface NSString : NSObject
+ (id)stringWithUTF8String:(const char *)words;
@end
@interface NSURL : NSObject
+ (id)URLWithString:(id)words;
@end
@interface NSURLRequest : NSObject
+ (id)requestWithURL:(id)url;
@end
@interface NSURLConnection : NSObject
+ (id)connectionWithRequest:(id)request delegate:(id)delegate;
@end
@interface NSURLSessionTask : NSObject
- (void)resume;
@end
@interface NSURLSessionConfiguration : NSObject
+ (id)ephemeralSessionConfiguration;
@end
@interface NSURLSession : NSObject
+ (id)sessionWithConfiguration:(id)how delegate:(id)delegate delegateQueue:(id)queue;
- (id)dataTaskWithURL:(id)url;
@end
@interface NSDate : NSObject
+ (id)dateWithTimeIntervalSinceNow:(double)seconds;
@end
@interface NSRunLoop : NSObject
+ (id)currentRunLoop;
- (void)runUntilDate:(id)date;
@end
static volatile int heard;
@interface Hears : NSObject
@end
@implementation Hears
- (void)connection:(id)c didReceiveData:(id)data { heard = 1; }
- (void)URLSession:(id)s dataTask:(id)t didReceiveData:(id)data { heard = 2; }
@end
static id address(void) {
    return [NSURL URLWithString:[NSString stringWithUTF8String:"data:text/plain,no%20list%0A%5C%01%C3%A9.end"]];
}
static int listen(void) {
    for (int i = 0; i < 100 && !heard; i++)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    return heard;
}
int byConnection(void) {
    [NSURLConnection connectionWithRequest:[NSURLRequest requestWithURL:address()] delegate:[[Hears alloc] init]];
    return listen();
}
int bySession(void) {
    id session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                               delegate:[[Hears alloc] init] delegateQueue:0];
    [[session dataTaskWithURL:address()] resume];
    return listen();
}
"""


@tier("mac")
def check_the_first_bytes_of_an_answer_are_written_when_asked_for() -> None:
    """IOS32_NETBODY=n writes the first n bytes of what a connection, or a session's task, hands the guest.

    An app that ends in its -connectionDidFinishLoading: leaves a length in the log, and whether its server says
    something else now than it did then is in the bytes."""
    print("\nthe first bytes of an answer")
    with tempfile.TemporaryDirectory() as tmp:
        stub = _FOUNDATION_STUB.replace("dyld_stub_binder ]", "dyld_stub_binder, _objc_alloc, _objc_msgSend ]").replace(
            "NSOperation ]", "NSString, NSURL, NSURLRequest, NSURLConnection, NSURLSessionConfiguration, NSURLSession, "
                             "NSDate, NSRunLoop ]")
        image = _class_image(Path(tmp), _HEARS_A_BODY, stub)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: addr for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def says(entry: str, **env: str) -> tuple[bool, list[str]]:
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "8.0", "--guestcall",
                                "0x" + at[entry]], capture_output=True, text=True, timeout=120,
                               env={**os.environ, **env})
            heard = {"byConnection": "0x1", "bySession": "0x2"}[entry]
            return (re.search(rf"returned .*{heard}$", re.sub(r"\033\[[0-9;]*m", "", r.stdout), re.M) is not None,
                    re.findall(r"net: body (.*)$", r.stderr, re.M))
        check("a connection's, a byte that is no printable ASCII one by its number",
              says("byConnection", IOS32_NETBODY="100"), (True, ["(16 of 16) no list\\n\\\\\\x01\\xc3\\xa9.end"]))
        check("...a session's task's, and no more of it than was asked for",
              says("bySession", IOS32_NETBODY="7"), (True, ["(7 of 16) no list"]))
        check("...and nothing without the switch", says("byConnection"), (True, []))


@tier("anywhere")
def check_the_net_lines_read_their_argument_by_place() -> None:
    """The `net:` lines read the argument their selector puts the data or the
    error at, past self and _cmd, and ask it only through the rule.

    They searched the arguments by kind from index 0, which is self -- the
    delegate, a class of the guest's -- and that is how a log line asked a
    guest's own NSData subclass its -length. See
    check_a_log_line_asks_only_a_frameworks_object.
    """
    print("\nthe net: lines read their argument by place")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("    // The selector is asked first and the budget second, here and below"):]
    arm = arm[:arm.index("    if (!say && seq % 500 == 0 && progressIsDue()) {")]
    lambda_at = arm.find("    auto netArgument = [&](size_t place) -> id {")
    take = arm[lambda_at:arm.index("    };\n", lambda_at) + 7] if lambda_at >= 0 else ""
    check("an argument is taken by its place, counted past self and _cmd",
          ("const size_t i = place + 1;" in take,
           "return *static_cast<id*>(avalues[i]);" in take),
          (True, True))
    check("...never for a block or a function, which have neither",
          "t->block || t->function" in take, True)
    check("...and nothing is searched for or asked its kind",
          ("for (unsigned i = 0;" in arm, "isKindOfClass:" in arm, "avalues[0]" in arm),
          (False, False, False))
    data = arm[arm.index('t->selector == "connection:didReceiveData:"'):]
    data = data[:data.index('t->selector == "connection:didFailWithError:"')]
    check("the data is connection:didReceiveData:'s second argument",
          "} else if (id data = netArgument(2)) {" in data, True)
    gate = data.find("ios32::frameworkObjectToAsk(data, NSData.class, {@selector(length)})")
    check("...asked its length only through the rule",
          (gate >= 0, gate < data.find("[(NSData*)data length]")), (True, True))
    check("...and named by its class otherwise, which asks it nothing",
          "object_getClassName(data)" in data, True)
    read_at = arm.find("id const net_error =")
    err = arm[read_at if read_at >= 0 else arm.index('t->selector == "connection:didFailWithError:"'):]
    check("the error is connection:didFailWithError:'s second and the task's third",
          re.search(r'id const net_error = t->selector == "connection:didFailWithError:"\s*'
                    r'\? netArgument\(2\)\s*: t->selector == '
                    r'"URLSession:task:didCompleteWithError:"\s*\? netArgument\(3\)\s*: nil;',
                    err) is not None,
          True)
    check("...and no selector no framework sends is listed",
          '"connection:didFailWithError:error:")' in err, False)
    # Read before the budget is asked: a task that succeeded is handed nil and
    # must not spend a line, or a launch's sessions finishing well leave none
    # for the one that fails.
    budget = re.search(r"\bnet_error\s*&&\s*b->netSaidLessThan\(60\)\)\s*\{", err)
    check("...read before the budget, which only an error spends",
          (budget is not None, read_at >= 0 and budget is not None),
          (True, True))
    # NSError is concrete and these three are its own storage: a guest's
    # subclass that answers none of them itself is asked as well.
    gate = re.search(r"ios32::frameworkMethodsOfKind\(\s*net_error,\s*NSError\.class,", err)
    check("...asked its domain, code and user info only through the rule",
          (gate is not None,
           gate is not None and all(gate.start() < err.find(s)
                                    for s in ("e.userInfo", "e.domain", "(long)e.code"))),
          (True, True))
    check("...the user info and the strings in it as well",
          ("ios32::frameworkObjectToAsk(info, NSDictionary.class," in err,
           err.count("ios32::forTheLog(") >= 3),
          (True, True))
    # -localizedDescription asks the domain's user-info provider for an error
    # without the key, and a guest may have registered one.
    check("...and its description read from the error, not asked for",
          ("[info objectForKey:NSLocalizedDescriptionKey]" in err,
           "localizedDescription" in err.replace("NSLocalizedDescriptionKey", "")
           .replace("-localizedDescription:", "")),
          (True, False))


@tier("anywhere")
def check_log_lines_ask_the_guests_objects_nothing() -> None:
    """The bridge's other log lines name a guest's object without a send.

    The audit that followed the `net:` death: a class asked for its name with
    -class, an argument of the guest's asked -isKindOfClass: or -description,
    a doesNotRecognizeSelector: report that asked whatever arrived for its
    -count, a guest's thrown object asked its -name and -reason after the
    guest had stopped. Each now walks the class, names it with
    object_getClassName, or asks through framework_object.h.
    """
    print("\nlog lines ask the guest's objects nothing")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    # The one -class left is not a log's: it decides whether a controller is
    # the guest's.
    asked = re.findall(r"class_getName\(\[[^\[\]]+? class\]\)", objc)
    check("no class is asked its name with a send but the one that decides ownership",
          (asked, "if (isThisAppsClassName(class_getName([vc class]))) {" in objc),
          (["class_getName([vc class])"], True))
    image = objc[objc.index('NSLog(@"ios32:    image: [%s %s] %@",'):][:400]
    check("an image's name is written only where it is a framework's string",
          ("ios32::forTheLog(arg, NSString.class)" in image, "[arg description]" in image),
          (True, False))
    title = objc[objc.index("if (title_watch && strstr(sel_name, \"itle\")) {"):][:900]
    check("...and a title's",
          ("ios32::frameworkStringToWrite(arg)" in title, "isKindOfClass:" in title),
          (True, False))
    nil_line = objc[objc.index("r2 is still the first argument here;"):][:900]
    check("...and the name a nil answer was for",
          ("ios32::frameworkStringToWrite(first)" in nil_line, "isKindOfClass:" in nil_line),
          (True, False))
    touch = objc[objc.index("for (uint32_t reg : {3u, 2u}) {"):][:400]
    check("a touch's view is found by its class, not by asking it",
          ("classDescendsFrom(object_getClass(target), [UIView class])" in touch,
           "isKindOfClass:" in touch),
          (True, False))
    net = objc[objc.index("auto where = [](NSURL* url) -> id {"):]
    net = net[:net.index("    // The other way an app of this age plays a song")]
    # The request, the response and the error by their methods, as concrete
    # classes; the URL and the user info they hand back by the strict rule.
    check("the request, the response and the error the guest asks about are asked through the rule",
          (net.count("ios32::frameworkMethodsOfKind("), net.count("ios32::frameworkObjectToAsk("),
           "isKindOfClass:" in net),
          (3, 2, False))
    check("...and the error's description read from it, not asked for",
          ("[info objectForKey:NSLocalizedDescriptionKey]" in net,
           "e.localizedDescription" in net),
          (True, False))
    rr = objc[objc.index("An invocation names what it was for, and an animation its key path"):][:2400]
    check("the retain trace asks an invocation and an animation only through the rule",
          (rr.count("ios32::frameworkObjectToAsk("), "respondsToSelector:" in rr,
           "[key description]" in rr),
          (3, False, False))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    threw = libc[libc.index("guest threw an Objective-C exception"):]
    threw = threw[:threw.index("heap_.free(exc);")]
    # By its methods: a guest's exception that overrides nothing still says
    # what it was raised with in the report the person reads, one that answers
    # -reason itself is named by its class, and the strings it hands back are
    # written only where they are a framework's.
    check("a guest's uncaught throw is asked its name and reason only through the rule",
          (re.search(r"ios32::frameworkMethodsOfKind\(\s*o,\s*\[NSException class\],\s*"
                     r"\{@selector\(name\), @selector\(reason\)\}\)", threw) is not None,
           "[o isKindOfClass:" in threw, "ios32::frameworkUTF8(s)" in threw,
           "UTF8String]" in threw),
          (True, False, True, False))


def _caught_exception_reads(root: Path) -> list[tuple[str, str]]:
    """Every read of a caught exception's name, reason, frames, user info or
    description in core/src/bridge, file by file: (file, the read).

    An exception is a variable declared NSException* or caught with
    @catch (id ...) in the same file; comments are left out.
    """
    reads = []
    for path in sorted((root / "core/src/bridge").rglob("*.mm")):
        text = re.sub(r"//[^\n]*", "", path.read_text())
        names = set(re.findall(r"NSException\s*\*\s*(?:const\s+)?(\w+)", text))
        names |= set(re.findall(r"@catch\s*\(\s*id\s+(\w+)\s*\)", text))
        for v in sorted(names):
            for m in re.finditer(rf"\b{v}\.(?:name|reason|callStackSymbols|userInfo|description)\b"
                                 rf"|\[{v}\s+(?:name|reason|callStackSymbols|userInfo|description)\]",
                                 text):
                reads.append((str(path.relative_to(root)), m.group(0)))
    return reads


@tier("anywhere")
def check_a_caught_exception_is_asked_its_reason_through_the_rule() -> None:
    """What the bridge says or decides of a caught exception asks it only through the rule.

    The sender's @catch (NSException*) blocks, and twenty-odd more across the
    bridge, read the caught exception's -name and -reason (and one its
    -description, one its frames) for a log line or for the error a failed send
    carries. What such a block holds may be a class of the guest's below
    NSException that answers them with its own code -- what a guest's callback
    raised comes back out through the framework call that made it. They now
    say ios32::exceptionForTheLog or exceptionNameAndReasonForTheLog: the
    strings where NSException's own methods answer and the strings are a
    framework's, "a <class> (reason not asked)" otherwise.

    Five tests decide by a raise's text what to do with it -- a managed tab
    bar's refusal, a made button's second -initWithFrame:, a view initialised
    twice, -init sent to a class, and UIKit refusing a thread that is not the
    main one. Each is written for one raise of UIKit's, an NSException of
    Foundation's own class with UIKit's strings; they are given the text only
    through frameworkExceptionString, and an exception it will not let be
    asked is given nil, which matches nothing: it is raised on, or not sent
    again, as every raise they do not recognise is.

    The one read left bare is the libc bridge's report of an uncaught guest
    throw, which asks only after frameworkMethodsOfKind (62fd39ca). The
    helpers are run against the guest's exceptions in
    check_the_view_dump_asks_a_guests_view_nothing.
    """
    print("\na caught exception is asked its reason through the rule")
    objc = read_source("core/src/bridge/objc_bridge.mm")
    archive = objc[objc.index("NSLog(@\"ios32: the archive of a view initialised twice could not be read: %@\","):][:200]
    composed = objc[objc.index("// A reason is not promised."):]
    composed = composed[:composed.index("return result;")]
    sent = objc[objc.index("r.error = std::string(\"exception from \") + (cs.name ? cs.name : \"?\") + \": \" +"):][:200]
    check("the sender's three caught exceptions are told of through the rule",
          ("ios32::exceptionForTheLog(e)" in archive,
           "const std::string why = ios32::exceptionForTheLogUTF8(e);" in composed,
           "ios32::exceptionForTheLogUTF8(e);" in sent),
          (True, True, True))
    reads = _caught_exception_reads(ROOT)
    unwind = "core/src/bridge/libc_bridge/call_unwind_cxx_runtime.mm"
    callback = "core/src/bridge/objc_bridge/trampoline_entry_protocols.mm"
    allowed = {(unwind, "[e name]"), (unwind, "[e reason]"), (callback, "e.callStackSymbols")}
    check("no other read of a caught exception's name, reason, frames or description is left "
          "in the bridge",
          [r for r in reads if r not in allowed], [])
    threw = read_source(unwind)
    threw = threw[threw.find("guest threw an Objective-C exception"):]
    threw = threw[:threw.index("heap_.free(exc);")]
    check("...but the uncaught guest throw's report, which asks after the rule says it may",
          (sorted(r[1] for r in reads if r[0] == unwind),
           0 <= threw.find("ios32::frameworkMethodsOfKind(") < threw.find("[e name]")),
          (["[e name]", "[e reason]"], True))
    at = objc.find("NSString* const told = ios32::exceptionNameAndReasonForTheLog(e);")
    frames = objc[at:objc.index("noteGuestDeath(ObjCBridge::Death::Exception, detail);", at)] if at >= 0 else ""
    check("a guest callback's uncaught raise is named, and its frames read, through the rule",
          (0 <= frames.find("{@selector(callStackSymbols)})) {")
           < frames.find("NSArray* frames = e.callStackSymbols;"),
           sum(1 for r in reads if r == (callback, "e.callStackSymbols")),
           "ios32::forTheLog(frame, NSString.class)" in frames),
          (True, 1, True))
    # The tests that decide.
    def cut(head: str, end: str) -> str:
        at = objc.find(head)
        return objc[at:objc.index(end, at)] if at >= 0 else ""
    button = cut("// -initWithFrame: sent to a button +buttonWithType: already made,",
                 "[(UIButton*)receiver setFrame:frame];")
    twice = cut("bool ios32AnswerRepeatedInit(id receiver, SEL sel, NSException* raised) {", "\n}\n")
    thread = cut("bool ios32MainThreadRefusal(NSException* raised) {", "\n}\n")
    made = cut("bool ios32AButtonWasMadeAlready(NSException* raised) {", "\n}\n")
    refusal = cut("        BOOL (^refusal)(id) = ^BOOL(id raised) {", "\n        };\n")
    # Through frameworkExceptionSays and frameworkExceptionIs, which send the
    # string -rangeOfString:options: (and -length) alone: never a selector a
    # guest's category on NSString commonly displaces. Run, not only read, in
    # check_a_test_that_decides_knows_uikits_raise_through_the_rule.
    deciding = button + twice + thread + made + refusal
    check("a test that decides by a raise's text is given it only through the rule",
          ("if (!ios32AButtonWasMadeAlready(e)) @throw;" in button,
           'ios32::frameworkExceptionSays(raised, @selector(reason), @"already initialized", 0)'
           in made,
           'ios32::frameworkExceptionSays(raised, @selector(reason), @"cannot init a class object",'
           in twice,
           'ios32::frameworkExceptionSays(raised, @selector(reason), @"View was already initialized",'
           in twice and "NSAnchoredSearch))" in twice,
           'ios32::frameworkExceptionSays(raised, @selector(reason), @"main thread", 0)' in thread,
           objc.count("ios32MainThreadRefusal(raised)"),
           "ios32::frameworkExceptionIs(raised, @selector(name)," in refusal
           and "ios32::frameworkExceptionSays(raised, @selector(reason)," in refusal,
           [w for w in ("containsString:", "hasPrefix:", "isEqualToString:", ".reason", ".name",
                        "frameworkExceptionString(") if w in deciding]),
          (True, True, True, True, True, 3, True, []))
    header = (ROOT / "core/include/ios32/framework_object.h").read_text()

    def function(head: str) -> str:
        at = header.find(head)
        return header[at:header.index("\n}\n", at)] if at >= 0 else ""
    told = function("inline NSString* exceptionForTheLog(id e) {")
    both = function("inline NSString* exceptionNameAndReasonForTheLog(id e) {")
    given = function("inline NSString* frameworkExceptionString(")
    says = function("inline bool frameworkExceptionSays(")
    exact = function("inline bool frameworkExceptionIs(")
    utf8 = function("inline const char* utf8ForTheLog(id s) {")
    rule = "frameworkMethodsOfKind(e, [NSException class], {@selector(name), @selector(reason)})"
    check("...and the helpers ask by NSException's own methods, and name or refuse the rest",
          (rule in told, "object_getClassName(e)" in told,
           "forTheLog(said, [NSString class])" in told,
           rule in both, "object_getClassName(e)" in both,
           rule in given, "frameworkObjectToAsk(s, [NSString class], asked)" in given,
           "frameworkExceptionString(e, getter, {@selector(rangeOfString:options:)});" in says,
           "if (s == exact) return true;" in exact,
           "{@selector(length), @selector(rangeOfString:options:)}" in exact,
           'return u ? u : "(not UTF-8)";' in utf8),
          (True,) * 11)
    # An error string is UTF-8 that is never null: -UTF8String answers null for
    # a string it cannot convert, and std::string + nullptr is strlen(0).
    check("an error string made of a caught exception is never a null C string",
          (re.findall(r"exception(?:NameAndReason)?ForTheLog\([^()]*\)\.UTF8String", objc),
           objc.count("ios32::exceptionForTheLogUTF8(e)"),
           "ios32::exceptionNameAndReasonForTheLogUTF8(e)" in objc,
           "ios32::utf8ForTheLog(told)" in objc,
           "return ios32::exceptionForTheLogUTF8(thrown);" in objc),
          ([], 6, True, True, True))
    # What a nib's load threw need not be an exception: a thrown string keeps
    # its text, through forTheLog, and only an exception goes through the
    # exception's rule.
    thrown = objc[objc.find("auto raisedForTheLog = [](id thrown) -> std::string {"):][:900]
    check("...and what a nib's load threw is written as an exception only where it is one",
          ("if (ios32::objectOfKind(thrown, [NSException class]))\n"
           "                            return ios32::exceptionForTheLogUTF8(thrown);" in thrown,
           "id told = ios32::forTheLog(thrown, NSObject.class);" in thrown,
           "[told description]" in thrown),
          (True, True, True))


_DECIDING_DRIVER = r"""// Holds the bridge's tests that decide by a raise's text -- cut out of the
// bridge as they stand -- to UIKit's real raises on Mac Catalyst, to a guest's
// exception that answers -reason itself, and to the same raises again once
// the guest's categories on NSString have displaced -containsString:,
// -hasPrefix:, -rangeOfString: and -isEqualToString:, as the bridge installs a
// guest's category on the framework class it names (class_replaceMethod).
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <cstdio>

#include "ios32/framework_object.h"

static int g_guest_sent = 0;

//@@CUT@@

static NSException* caught(void (^raise)(void)) {
    @try {
        raise();
    } @catch (NSException* e) {
        return [e retain];
    }
    return nil;
}

static void say(const char* what, bool yes) { printf("%s: %s\n", what, yes ? "yes" : "no"); }

int main() {
    @autoreleasepool {
        //@@REFUSAL@@
        // UIKit's own raises, each provoked for real.
        NSException* button = caught(^{
            UIButton* b = [UIButton buttonWithType:UIButtonTypeSystem];
            (void)[b initWithFrame:CGRectMake(0, 0, 10, 10)];
        });
        UIView* view_object = [[UIView alloc] initWithFrame:CGRectZero];
        NSException* view = caught(^{ (void)[view_object initWithFrame:CGRectZero]; });
        NSException* klass = caught(^{ (void)((id (*)(id, SEL))objc_msgSend)([NSObject class], @selector(init)); });
        UITabBarController* tc = [[UITabBarController alloc] init];
        id stranger = [[NSObject alloc] init];
        NSException* tab = caught(^{ tc.tabBar.delegate = (id<UITabBarDelegate>)stranger; });
        // UIKit's refusal of a thread is not raised on a Mac; Foundation's own
        // raise with the words UIKit uses stands in for it.
        NSException* thread = caught(^{
            [NSException raise:NSInternalInconsistencyException
                        format:@"%@ must be used from main thread only", @"UIView"];
        });
        printf("raised: %d %d %d %d %d\n", button != nil, view != nil, klass != nil, tab != nil,
               thread != nil);
        // A guest's exception class that answers -name and -reason itself with
        // UIKit's very words.
        Class GuestException = objc_allocateClassPair([NSException class], "GuestException", 0);
        objc_registerClassPair(GuestException);
        for (SEL s : {@selector(name), @selector(reason)}) {
            class_addMethod(GuestException, s, imp_implementationWithBlock(^id(id) {
                ++g_guest_sent;
                return s == @selector(name)
                           ? NSInternalInconsistencyException
                           : @"View was already initialized; cannot init a class object; "
                             @"already initialized; tab bar controller; main thread";
            }), "@@:");
        }
        NSException* guest = [[GuestException alloc] initWithName:@"G" reason:@"g" userInfo:nil];
        auto round = [&](const char* when) {
            char w[160];
            snprintf(w, sizeof w, "%s button", when);
            say(w, ios32AButtonWasMadeAlready(button));
            snprintf(w, sizeof w, "%s view initialised twice", when);
            say(w, ios32AnswerRepeatedInit(view_object, @selector(initWithFrame:), view));
            snprintf(w, sizeof w, "%s init sent to a class", when);
            say(w, ios32AnswerRepeatedInit([NSObject class], @selector(init), klass));
            snprintf(w, sizeof w, "%s managed tab bar", when);
            say(w, refusal(tab));
            snprintf(w, sizeof w, "%s main thread", when);
            say(w, ios32MainThreadRefusal(thread));
            snprintf(w, sizeof w, "%s the guest's exception", when);
            say(w, ios32AButtonWasMadeAlready(guest) ||
                       ios32AnswerRepeatedInit(view_object, @selector(initWithFrame:), guest) ||
                       ios32AnswerRepeatedInit([NSObject class], @selector(init), guest) ||
                       refusal(guest) || ios32MainThreadRefusal(guest));
            snprintf(w, sizeof w, "%s one raise taken for another", when);
            say(w, ios32AButtonWasMadeAlready(thread) || ios32MainThreadRefusal(button) ||
                       refusal(view) ||
                       ios32AnswerRepeatedInit(view_object, @selector(initWithFrame:), tab));
        };
        round("framework");
        // The guest's categories on NSString, put in as the bridge puts one in.
        __block int category_sent = 0;
        Class str = [NSString class];
        class_replaceMethod(str, @selector(containsString:), imp_implementationWithBlock(^BOOL(id, id) {
            ++category_sent;
            return NO;
        }), "c@:@");
        class_replaceMethod(str, @selector(hasPrefix:), imp_implementationWithBlock(^BOOL(id, id) {
            ++category_sent;
            return NO;
        }), "c@:@");
        class_replaceMethod(str, @selector(isEqualToString:), imp_implementationWithBlock(^BOOL(id, id) {
            ++category_sent;
            return NO;
        }), "c@:@");
        class_replaceMethod(str, @selector(rangeOfString:), imp_implementationWithBlock(^NSRange(id, id) {
            ++category_sent;
            return NSMakeRange(NSNotFound, 0);
        }), "{_NSRange=QQ}@:@");
        round("categories");
        printf("guest sent: %d\n", g_guest_sent);
    }
    return 0;
}
"""


def _deciding_answers() -> tuple[str, dict[str, str], str]:
    """The bridge's deciding tests, cut out and run on Mac Catalyst: (error, answers, output)."""
    objc = read_source("core/src/bridge/objc_bridge.mm")

    def cut(head: str, end: str) -> str:
        at = objc.find(head)
        return objc[at:objc.index(end, at) + len(end)] if at >= 0 else ""
    functions = [cut(h, "\n}\n") for h in (
        "bool ios32AnswerRepeatedInit(id receiver, SEL sel, NSException* raised) {",
        "bool ios32MainThreadRefusal(NSException* raised) {",
        "bool ios32AButtonWasMadeAlready(NSException* raised) {")]
    refusal = cut("        BOOL (^refusal)(id) = ^BOOL(id raised) {", "\n        };\n")
    if not all(functions) or not refusal:
        return "the deciding tests are not where the cut looks for them", {}, ""
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "deciding.mm"
        program.write_text(_DECIDING_DRIVER.replace("//@@CUT@@", "\n".join(functions))
                           .replace("//@@REFUSAL@@", refusal))
        exe = Path(tmp) / "deciding"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, f"-I{ROOT / 'core/include'}",
                 "-framework", "UIKit", "-framework", "Foundation", "-framework", "CoreGraphics",
                 "-o", str(exe), str(program)], capture_output=True, text=True, timeout=600)
        except subprocess.TimeoutExpired:
            return "the deciding tests took more than ten minutes to build", {}, ""
        if built.returncode != 0:
            return "the deciding tests do not build: " + built.stderr.strip()[-3000:], {}, ""
        try:
            ran = subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            return "the deciding tests did not finish in two minutes", {}, ""
        said = dict(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
        if ran.returncode != 0:
            return f"the deciding tests exited {ran.returncode}: {ran.stderr.strip()[-2000:]}", said, ran.stdout
        return "", said, ran.stdout


@tier("mac")
def check_a_test_that_decides_knows_uikits_raise_through_the_rule() -> None:
    """The five tests that decide by a raise's text, run against UIKit's real raises.

    A managed tab bar's refusal, a made button's second -initWithFrame:, a
    view initialised twice, -init sent to a class, and UIKit refusing a thread
    that is not the main one. Each is written for one raise of UIKit's and
    takes its text through the rule; and the rule, which asks whether every
    method the test sends is the framework's, would refuse UIKit's own raise
    where a guest's category had displaced that method. The bridge installs a
    guest's category on the framework class it names, and an app written
    before iOS 8 often brings its own -containsString: or -hasPrefix: on
    NSString -- so the tests send the string -rangeOfString:options: alone
    (frameworkExceptionSays, frameworkExceptionIs), the one those are built
    on. Cut out of the bridge and run on Mac Catalyst: each recognises its
    raise -- provoked for real from UIKit and Foundation, but the thread's,
    which a Mac does not raise -- before and after categories replace
    -containsString:, -hasPrefix:, -rangeOfString: and -isEqualToString:; none
    recognises a guest's exception that answers -name and -reason with
    UIKit's very words, nor sends it anything; and none takes another place's
    raise for its own.
    """
    print("\na test that decides knows UIKit's raise through the rule")
    error, said, out = _deciding_answers()
    check("the deciding tests build and run with Mac Catalyst's UIKit", error, "")
    check("UIKit and Foundation raise each of the five", said.get("raised"), "1 1 1 1 1")
    places = ("button", "view initialised twice", "init sent to a class", "managed tab bar",
              "main thread")
    check("each test recognises its raise",
          [said.get(f"framework {p}") for p in places], ["yes"] * 5)
    check("...and still does with a guest's categories on NSString's string tests",
          [said.get(f"categories {p}") for p in places], ["yes"] * 5)
    check("none recognises a guest's exception, or takes another place's raise for its own",
          [said.get(f"{w} {k}") for w in ("framework", "categories")
           for k in ("the guest's exception", "one raise taken for another")],
          ["no"] * 4)
    check("...and the guest's exception is asked nothing", said.get("guest sent"), "0")

@tier("local")
def check_categories() -> None:
    """Categories, of which an app may have dozens.

    A category is the one piece of Objective-C metadata whose target is named
    rather than defined, so the two sides can disagree in a way no class ever
    does: Python resolves `Sprite (Positions)` through the image's own
    pointers, the bridge resolves it through the classes it has already
    registered, and only a run says they arrived at the same class. What each
    method costs when they do not agree is one unrecognised selector at the
    moment the app first sends it, hundreds of frames into a launch.
    """
    print("\nobjective-c categories")
    if not CATEGORIES_APP.exists() or not CATEGORIES_IMAGE.exists():
        check("the app with categories is staged", False, True)
        return
    mo = MachO.from_file(str(CATEGORIES_APP))
    objc = ObjCImage(mo)

    def ptr_list(sect: str) -> list[int]:
        s = mo.section("__DATA", sect)
        if s is None or not s.size:
            return []
        return list(struct.unpack_from(f"<{s.size // 4}I", mo.section_data(s), 0))

    # A non-lazy category is one carrying a +load, and the compiler lists it in
    # both places -- which is what makes reading only __objc_catlist safe, and
    # what would make reading both a double attach if either list ever held
    # something the other did not.
    check("non-lazy categories are a subset of the full list",
          sorted(set(ptr_list("__objc_nlcatlist")) - set(ptr_list("__objc_catlist"))),
          [])

    r = subprocess.run(
        [str(M32RUN), str(CATEGORIES_IMAGE), "--classes", "0", "--run"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run failed on the app with categories:\n{r.stdout}\n{r.stderr}")
    out = r.stdout + r.stderr
    attached, found = re.search(r"(\d+) of (\d+) categories attached", out).groups()
    methods = field(out, r"categories attached, (\d+) methods")
    check("the bridge reads back every category in the image", int(found),
          len(objc.categories))
    # And the properties a category declares, which the runtime is asked for
    # by name: CALayer makes a @dynamic property's accessors from the one it
    # finds, and a category on CALayer may declare its own getter that way --
    # "unknown selector" in its layers' -display without it. The staged app's
    # are on its own classes.
    declared = sum(
        mo.u32(struct.unpack("<6I", mo.read(c.addr, 24))[5] + 4)
        for c in objc.categories
        if struct.unpack("<6I", mo.read(c.addr, 24))[5]
        and (c.cls_name, c.name) not in {
            (cls.removeprefix("_OBJC_CLASS_$_"), cat)
            for cls, cat in re.findall(r"category (\S+) \((\S+)\) has no class", out)})
    known = fixtures.values("check_categories")
    if known is None:
        print(f"  \033[33mskip\033[0m no [check_categories] in {fixtures.VALUES_FILE}: what the app's own "
              "categories declare and carry")
    else:
        check("a category's properties go onto the class it extends",
              (field(out, r"categories attached, \d+ methods, (\d+) properties"), declared),
              (known["properties"], known["properties"]))

    # macOS has no UIKit, so the categories on UIView and friends have nowhere
    # to go -- the same absence that leaves the UIKit-derived classes
    # unregistered above. Every one that is skipped must be one of those; a
    # category on a class the guest defines itself has no excuse.
    orphans = {
        (cls.removeprefix("_OBJC_CLASS_$_"), cat)
        for cls, cat in re.findall(r"category (\S+) \((\S+)\) has no class", out)
    }
    check("only categories on absent framework classes are skipped",
          sorted(c for c in orphans if c[0] in {k.name for k in objc.classes}),
          [])
    want = [c for c in objc.categories if (c.cls_name, c.name) not in orphans]
    check("the rest are all attached", int(attached), len(want))
    # Both method lists of every one of them, class methods included -- those go
    # on the metaclass, and a category that put them on the class instead would
    # still count them here and lose them at the first send.
    check("with every method they carry", methods,
          sum(len(c.methods) + len(c.class_methods) for c in want))

    # The selector the staged app dies on without any of this. Nothing but the
    # category carries it, and the app sends it to an instance of a subclass,
    # two links below the class it lands on -- so it is answered by the walk
    # up the chain rather than by the receiver's own class, on both sides of
    # the bridge.
    if known is not None:
        pixel = next(c for c in objc.categories if c.name == known["category"])
        layer = next(c for c in objc.classes if c.name == known["extends"])
        button = next(c for c in objc.classes if c.name == known["sent_to"])
        sel = known["selector"]
        check("the wall selector arrives only with the category",
              (sel in [m.name for m in pixel.methods], pixel.cls_name,
               sel in [m.name for m in layer.methods + button.methods],
               button.superclass_name),
              (True, known["extends"], False, known["extends"]))


@tier("local")
def check_libstdcxx_streams() -> None:
    """The streams themselves, driven with no guest of their own.

    The tables next door settle the layout; this settles that something comes
    out the other end. A guest may reach a stream from inside a song or a
    shader compile and there is no way to see one on the way past, so m32run
    --iostreams builds each kind at a known address, reads its vptrs back the
    way a guest's own inlined code does -- load the vptr, take the word three
    in front of it, add that to `this` -- and streams characters through.

    The stringstream is the one that matters most and the one that is easiest
    to get wrong: its ostream subobject is eight bytes in, so an insertion
    arrives on a *secondary* vptr whose virtual-base offset is 44 while the
    whole object's is 52. Both are asked for here, because a table with one
    number in both places still writes characters -- into the wrong object.

    The formatting state is asked for the same way. `<< 42` under hex with
    width(6) and fill '.' is "....2a" and nothing else, and a shim that read
    none of the three would answer "42" for all of them.
    """
    print("\nlibstdc++ iostreams")
    def probe(layout: str, **more: str) -> str:
        env = dict(os.environ)
        env["IOS32_STREAM_LAYOUT"] = layout
        env.update(more)
        r = subprocess.run(
            [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--iostreams"],
            capture_output=True, text=True, env=env,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run --iostreams failed:\n{r.stdout}\n{r.stderr}")
        return re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    out = probe("clang")
    gcc_out = probe("gcc")

    def line(pattern: str) -> str:
        m = re.search(pattern, out)
        return m.group(1) if m else "missing"

    def gcc_line(pattern: str) -> str:
        m = re.search(pattern, gcc_out)
        return m.group(1) if m else "missing"

    # Where basic_ios is depends on the compiler that built the guest. clang's
    # is the default: 528 in an ifstream, 536 in an fstream. gcc 4.2's is four
    # bytes shorter in each: a gcc guest reads an ifstream's eofbit at +544 and
    # an fstream's state at +548.
    check("a clang guest's file streams put basic_ios at 528 and 536",
          (line(r"ifstream vtable: vbase (-?\d+)"), line(r"fstream basic_ios at \+(\d+)")),
          ("528", "536"))
    check("...and a gcc guest's at 524 and 528",
          (gcc_line(r"ifstream vtable: vbase (-?\d+)"), gcc_line(r"fstream basic_ios at \+(\d+)")),
          ("524", "528"))
    # Which one is decided from the guest's Info.plist: DTCompiler where it
    # names one, gcc unless it says clang; and where it is empty, the SDK --
    # before iOS 5, gcc's.
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("bool ObjCBridge::guestBuiltBeforeClang() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...chosen by DTCompiler, and by the SDK where that is empty",
          ('objectForInfoDictionaryKey:@"DTCompiler"' in fn,
           'rangeOfString:@"clang"].location == NSNotFound' in fn,
           "before_clang_ = linkedSdkOf(bundle.infoDictionary) < 5.0;" in fn),
          (True, True, True))
    # And every state answer the same under both, read where basic_ios is.
    for what, pat in (
        ("an ifstream's missing and empty names", r"ifstream state: (unnamed \d+, missing \d+, empty name \d+)"),
        ("an fstream's failed open", r"fstream state: (missing \d+, present \d+)"),
        ("an fstream's short read", r'fstream short read (state \d+; written through \+8 "[^"]*")'),
        ("an fstream opened late", r'fstream opened late: (is_open \d+ then \d+, state \d+, read "[^"]*")'),
        ("an fstream from its base-object constructor", r'base-object constructor: (is_open \d+, state \d+, read "[^"]*")'),
        ("a round trip", r'fstream round trip = "([^"]*)", state \d+'),
    ):
        check(f"...{what} answer the same under gcc's layout", gcc_line(pat), line(pat))
    # An ifstream closed through its filebuf, as an inlined destructor does:
    # the stream's record kept the FILE, stdio handed the slot to the next
    # fopen, and the session's sweep fclosed that one -- a descriptor a system
    # library guarded, EXC_GUARD. Sixteen host files opened after it; all of
    # them stay open.
    # A getter copied a string member of a null object at the stop: the member's
    # address was in the unmapped poison band, and the read was the launcher's.
    check("a std::string copied from a null object's member is refused, not faulted on",
          line(r"a std::string copied from a null object's member: (\w+)"), "refused")
    check("a FILE closed through a stream's filebuf is not closed again by the sweep",
          line(r"filebuf closed that survive the sweep: (\d+ of 16 \(the filebuf closed [a-z ]+\))"),
          "16 of 16 (the filebuf closed its file)")
    # _M_tie and _M_exception, which basic_ios::init zeroes. A file stream made
    # here left both as whatever the guest's stack held, and a getline's sentry
    # flushed the stale tie: no buffer, so badbit, ORed into the word twenty
    # bytes into an object that starts with an empty std::string -- an XML
    # reader's, whose current node pointer came out one past the node. The
    # probe fills the stream's slot with a decoy of that shape before building
    # the stream; then sets the tie to the decoy outright, which must not be
    # flushed either, because it is not a stream this side knows.
    for kind in ("fstream", "ifstream"):
        pat = rf"a stale tie under an {kind}: (.*)"
        want = 'tie 0, exception 0, decoy 0x515d8900, line "shader v"; a tie set to it: decoy 0x515d8900'
        check(f"an {kind} made over a stale word is tied to nothing, under clang's layout and gcc's",
              (line(pat), gcc_line(pat)), (want, want))
    # _M_ios_locale, which init sets to the global locale. Every constructor
    # here left it as the stack had it, and a locale is copied by counting one
    # more owner in what its word names: a text archive keeps a copy of its
    # stream's locale while it reads, so each archive opened on a new ifstream
    # added one to the word a stale stack word pointed at -- a saved frame
    # pointer, in the function that then returned through it. The probe points
    # every word of the stream's slot at a canary, makes the stream each of the
    # five ways, and handles its locale as the archive does.
    for kind, *buf in (("an ifstream", "8", "8"), ("an ofstream", "8", "8"),
                      ("an fstream", "16", "12"), ("basic_ios::init", None, None),
                      ("an istream on a streambuf", None, None)):
        pat = rf"a stale locale word under {kind}: (.*)"
        want = ("locale classic, canary 0x515d8a00, imbued the made one, put back classic, "
                "the made locale's owners 1")
        # And the buffer's half of imbue, which for a file stream went to the
        # stream's own address: the locale in the filebuf's put pointer.
        tail = ("; its filebuf at +{}: imbued the made one, put back classic, "
                "put pointer 0")
        check(f"{kind} made over a stale word has the classic locale, and the word's target "
              "is not counted in",
              (line(pat), gcc_line(pat)),
              (want + (tail.format(buf[0]) if buf[0] else ""),
               want + (tail.format(buf[1]) if buf[1] else "")))
    # And the count itself is kept only in an _Impl this side built, so a word
    # no constructor of ours wrote still has nothing added to what it names.
    pat = r"a locale word naming a stack word: (.*)"
    want = ("copied as it is, the word 0x515d8a00 then 0x515d8a00; "
            "one naming an _Impl made here: owners 2 then 1")
    said = "which is no locale::_Impl made here and is on a guest stack"
    check("a locale word that names a stack word is copied without counting, and said once",
          (line(pat), gcc_line(pat), out.count(said), gcc_out.count(said)),
          (want, want, 1, 1))
    counted = re.search(pat, probe("gcc", IOS32_KNOWN_LOCALES="0"))
    check("...which IOS32_KNOWN_LOCALES=0 counts again",
          counted.group(1) if counted else "missing",
          "copied as it is, the word 0x515d8a01 then 0x515d8a00; "
          "one naming an _Impl made here: owners 2 then 1")
    # And where the locale is written. The first fix wrote all of what
    # basic_ios::init leaves, to the end of basic_ios, from where the session's
    # layout has basic_ios -- and the layout is a guess at the compiler that is
    # four or eight bytes late for a guest whose filebuf is four-aligned. Such
    # a guest's fstream is 664 bytes with a std::string in the next word, the
    # path it is opening, and the null num_put landed in the string's pointer:
    # the function's own exit disposed a _Rep at -12. So each kind of file
    # stream is made in a box of the least it can be, over stale words, with
    # canaries and a COW string behind it, with a name and empty-then-opened,
    # under both layouts; and the highest word written is basic_ios's cached
    # ctype at +124, inside the box.
    for kind, least, at, gcc_at in (("ifstream", 660, 528, 524), ("ofstream", 656, 528, 524),
                                    ("fstream", 664, 536, 528)):
        for how in ("made with a name", "made empty and opened"):
            pat = rf"an {kind} {how} in a box of {least}: (.*)"
            want = ("locale classic, basic_ios at +{0}, last word written +{1}, canaries kept, "
                    "the string behind kept")
            check(f"an {kind} {how} writes nothing behind its {least} bytes, under clang's "
                  "layout and gcc's",
                  (line(pat), gcc_line(pat)),
                  (want.format(at, at + 124), want.format(gcc_at, gcc_at + 124)))
    # The switches, which put back what was there before: no locale seated, so
    # the stream's word is the stale one, which the count's guard still leaves
    # alone; without the guard as well, the canary it names is one owner up for
    # each use, which is the saved frame pointer the first report was of.
    unseated = probe("gcc", IOS32_IOS_LOCALE="0")
    both_off = probe("gcc", IOS32_IOS_LOCALE="0", IOS32_KNOWN_LOCALES="0")
    pat = r"a stale locale word under an ifstream: (locale [^,]*, canary 0x[0-9a-f]+)"
    check("IOS32_IOS_LOCALE=0 leaves an ifstream's locale word as the slot had it",
          [m.group(1) if m else "missing" for m in (re.search(pat, unseated),
                                                   re.search(pat, both_off))],
          ["locale the canary, canary 0x515d8a00", "locale the canary, canary 0x515d8a01"])
    pat = r"a stale locale word under an ifstream: .*; its filebuf at \+8: (.*)"
    old_half = re.search(pat, probe("gcc", IOS32_FILEBUF_IMBUE="0"))
    check("IOS32_FILEBUF_IMBUE=0 gives the buffer's half of imbue to the stream's address again",
          (gcc_line(pat),
           re.sub(r"0x[0-9a-f]+", "a pointer", old_half.group(1)) if old_half else "missing"),
          ("imbued the made one, put back classic, put pointer 0",
           "imbued 0, put back 0, put pointer a pointer"))
    for doc in ("`IOS32_IOS_LOCALE=0`", "`IOS32_FILEBUF_IMBUE=0`", "`IOS32_KNOWN_LOCALES=0`"):
        check(f"{doc} is in docs/debugging.md",
              doc in (ROOT / "docs/debugging.md").read_text(), True)

    # ---- and libc++'s, which run_tests otherwise only reads statically
    #
    # check_libcxx_streams reads the offsets and the vtable order out of a
    # staged app's own armv7 slice. That says the layout is right. It does not
    # say the shims over it do anything, and the whole block was written from a
    # binary and never run until this arm existed. Two different claims, and
    # neither implies the other -- a shim can agree with the layout perfectly
    # and still put the padding on the wrong side.
    #
    # Every line here is content. "shader v" arriving in the put area is the
    # base-class xsputn walking pptr; "...-42" is an insertion reading width
    # and fill and choosing right by default; "-42..." is the one fmtflag it
    # honours; "shade" coming back out is the get area; a write that moves
    # pptr by zero after badbit is the sentry refusing.
    def lline(pattern: str) -> str:
        m = re.search(pattern, out)
        return m.group(1) if m else "missing"

    check("libc++: no shim in the block is missing",
          "NOT ANSWERED" in out, False)
    check("libc++: init links the stream to its streambuf",
          lline(r"after init: state (\d+, rdbuf [\w ]+)"),
          "0, rdbuf the streambuf")
    check("libc++: write puts the characters in the put area",
          lline(r'write\(8\): "([^"]*)"'), "shader v")
    check("...and advances pptr by what it wrote",
          lline(r"write\(8\): \"[^\"]*\", pptr \+(\d+)"), "8")
    check("libc++: an insertion pads to width with fill",
          lline(r"width\(6\) fill\('\.'\): \"([^\"]*)\""), "...-42")
    check("...and puts the width back to zero",
          lline(r'width\(6\) fill[^,]*, width now (\d+)'), "0")
    check("...and left is the one adjustment it honours",
          lline(r'and with left: "([^"]*)"'), "-42...")
    check("libc++: the get area reads the characters back",
          lline(r'xsgetn\(5\) = \d+ "([^"]*)"'), "shade")
    check("...and advances gptr by what it took",
          lline(r"xsgetn\(5\) = \d+ \"[^\"]*\", gptr \+(\d+)"), "5")
    # The stream stops. Not "the state is 1" -- that is the call under test
    # reporting itself -- but that nothing was written afterwards.
    check("libc++: a stream with badbit set writes nothing",
          lline(r"after clear\(badbit\): state \d+, write moved pptr by (\d+)"),
          "0")
    # The defaults a derived class inherits, which have to fail rather than
    # guess: eof from both character paths, and success from the two that have
    # nothing to do.
    check("libc++: the base virtuals answer as <streambuf> says",
          lline(r"base virtuals: (overflow -?\d+, underflow -?\d+, sync -?\d+, "
                r"showmanyc -?\d+)"),
          "overflow -1, underflow -1, sync 0, showmanyc 0")

    # std::cerr, which is a data import and used to be a cell of zeroes.
    #
    # An app that writes to one is writing where nobody looks, which was the
    # reason for leaving it -- but `std::endl` is inlined, and what it inlines
    # is "load the vptr, take the word three in front of it, add that to
    # this". A null vptr makes that a read at -12: not a stream that does
    # nothing, a thread that dies. The Extreme Reality SDK logs to std::cerr
    # from the thread carrying camera frames.
    check("std::cerr is laid out so endl's own arithmetic lands on it",
          line(r"cerr: (vbase \d+, flags 0x[0-9a-f]+, streambuf \d+)"),
          "vbase 8, flags 0x1002, streambuf 0")
    # And where it goes. There is no console on a phone; the host's log is the
    # only place a guest's own diagnostics have ever been readable from here.
    check("...and what a guest writes to it reaches the host's log",
          "ios32: guest cerr: a line from the guest" in out, True)

    check("an ostringstream carries the virtual-base offset a guest reads",
          line(r"ostringstream: vbase (\d+, ios vptr \w+, buf vptr \w+)"),
          "44, ios vptr set, buf vptr set")
    check("characters and a negative number stream in and come back out",
          line(r'ostringstream str = "([^"]*)"'), "shader v-42")

    # ---- the rest of libstdc++'s streams, which the 191-app survey found
    #
    # The stringstream VTT is twenty-one apps' import. Its order is the
    # Itanium ABI's, reproduced with clang over the same shape -- whose
    # ostringstream VTT is a guest's own word for word -- and what is checked
    # here is every entry's virtual-base offset, so a swap of two entries, which
    # is the mistake an order invites, is a different string.
    check("the stringstream VTT is the Itanium order",
          line(r"stringstream VTT offsets: ([-\d ]+)"),
          "52 52 52 -52 44 -44 -52 44 -52 44")
    # A stringstream built the way GCC 4.2 inlines one: the guest owns the
    # characters, so what is under test is that this side's stringbuf
    # virtuals grow the guest's own string and read it back.
    check("an inline stringstream's ostream half finds basic_ios",
          line(r"ostream half finds basic_ios at \+(\d+)"), "52")
    check("...insertions grow the guest's own string",
          line(r'inline stringstream str = "([^"]*)"'), "12345 words 7|next line")
    check("...tellp is the 64-bit end of what was written",
          line(r"tellp = (\d+:\d+)"), "23:0")
    check("...and the extractions read it back in order",
          line(r'extracted: (\d+, "[^"]*", \d+, "[^"]*", "[^"]*", state \d+)'),
          '12345, "words", 7, "", "next line", state 2')
    check("an istream built over a stringbuf extracts a short and a char",
          line(r"istream over a stringbuf: (short \d+, char '.', vbase \d+)"),
          "short 17, char 'a', vbase 8")
    # _M_extract<T> read its type one letter too far along, the E closing the
    # template arguments, so a double was parsed as an integer and written as
    # a word. operator>>(double&) was not bridged at all, and a guest may read
    # one at launch. And "010" is ten, because the stream's base is dec.
    check("a double is extracted by operator>> and by _M_extract, and a long in dec",
          line(r"doubles and a long: ([\d.]+ [\d.]+ \d+)"), "2.5 3.25 10")
    # eofbit whenever the characters ran out: a guest's integer parser may take
    # "6000" without it as a failure. And the grammar stops where num_get does
    # ("12abc" leaves the a), with gcc 4.2's failbits.
    check("a number read to the end of its stream sets eofbit, and the grammar stops where num_get does",
          line(r"num_get ends: (.*)"),
          "6000/2, 6000/0 x, 12/0 a, ?/4, ?/6, 31/2, 1/2, ?/6, ?/6, ?/6, -25/2, ")
    check("setfill and setw pad, and fill() says what the fill is",
          line(r'setfill/setw: ("[^"]*", fill \'.\')'), "\"***42!-1\", fill '*'")
    # And str("") the way <sstream> inlines it: the stringbuf's own _M_string
    # assigned, then _M_stringbuf_init. The record kept the old text, and
    # Ogre's three window handles ran into one another.
    check("str(\"\") inlined over a stream this side built starts it again",
          line(r'str\(""\) then << 7: ("[^"]*")'), '"7"')
    # An inlined str() reads string(pbase, max(pptr, egptr)) when there is a
    # put area and the stringbuf's own _M_string when there is none: Ogre
    # makes its window handle a number that way, read "" and OIS threw "Unable
    # to find a window". Both hold the text.
    check("an inlined str() finds the text in the stringbuf's _M_string",
          line(r'inline str\(\): ("[^"]*", _M_string "[^"]*")'),
          '"71275068916", _M_string "71275068916"')
    # And code that reads the three put words itself, with no call at all:
    # one JSON loader pours a file into an ostringstream with
    # operator<<(streambuf*) and builds string(pbase, pptr - pbase) from the
    # stream's fields. The words were null, the string empty, the document not
    # an object, and the guest asserted in every frame. The area is the
    # mirrored text now, with no room in it, so an inlined sputc still comes
    # to overflow() and the record.
    check("the put area of a stream this side built is its text, with no room to write in",
          [line(r'the put area, read without a call: ("[^"]*", room \d+)'),
           line(r'a new ostringstream\'s put area: ("[^"]*", inline str\(\) "[^"]*")')],
          ['"71275068916", room 0', '"", inline str() ""'])
    check("...after operator<<(streambuf*), and after the overflow() an inlined sputc calls",
          [line(r'<< streambuf\*, the put area: ("[^"]*", room \d+)'),
           line(r"\.\.\.and after overflow\('!'\): (.*)")],
          ['"events: [1, 2, 3]", room 0',
           '"events: [1, 2, 3]!", inline str() "events: [1, 2, 3]!"'])
    # str("") as some gcc 4.2 builds inline it: _M_string.assign("", 0), then
    # _M_sync(data, 0, 0) directly. On a stream this side built, a sync that
    # wrote the pointers left pbase == pptr while the text went on into the
    # record, and the guest's inlined str() read "" -- and linked every shader
    # program from empty sources. The record takes the sync instead.
    check("str(\"\") inlined as _M_sync starts a stream this side built again",
          line(r"str\(\"\"\) as _M_sync, then <<: (.*)"),
          'inline str() "void main(){}", _M_string "void main(){}", str() "void main(){}"')
    # And as gcc 4.0 inlines it, where nothing is called but the assign: the
    # guest writes the buffer's pointers itself. A guest whose preprocessor
    # keeps three characters of the last fill, empties the stringstream and
    # inserts them again read the whole fill a second time, took the middle of
    # a comment for a setting without a value, and gave up its launch.
    check("str(\"\") inlined whole starts a stream this side built again",
          line(r"str\(\"\"\) inlined whole, then <<: (.*)"),
          'inline str() "new", _M_string "new", showmanyc 3')
    check("...and a text laid out so is read and written on from where the guest left it",
          line(r"\.\.\.with a text, read and written inline, then <<: (.*)"),
          "inline str() \"ABcd\", next 'B'")
    # iostream's protected default constructor, which the stringstream some
    # gcc 4.2 builds inline calls with &VTT[1] and no buffer: its own three
    # vptrs from the VTT ([0] at this, [5] at the virtual base, [6] at +8),
    # gcount zero over memory that was not, and init(0)'s badbit and null
    # buffer until the guest's own init -- after which characters put through
    # the ostream half come back out.
    check("iostream's default C2 takes its vptrs from the VTT and leaves init(0)'s state",
          line(r"iostream\(\) over no buffer: (.*)"),
          "vptrs from the VTT, gcount 0, state 1, rdbuf 0; "
          "then init and << 'q' << 'z': \"qz\", state 0")
    # The string streams' base-object constructors, which a class derived from
    # one calls with a slice of its VTT after `this`. They were read as the
    # complete-object ones: the VTT was taken for the string and the string
    # for the mode, the stream held the bytes of a vtable, and basic_ios was
    # written four bytes short of where the derived class has it. One engine's
    # string-to-value conversion is such a class, and every "0" it read left
    # the value as it was. Under both file-stream layouts, which this does not
    # depend on.
    for layout, found in (("clang", line), ("gcc", gcc_line)):
        check(f"an istringstream built as a base ({layout}) reads its string, with basic_ios "
              "where the VTT says",
              found(r"istringstream as a base, basic_ios at \+52: (.*)"),
              "vptrs from the VTT, the member between kept; "
              "\"0\" as a bool: read 0, state 2")
        check(f"...and a stringstream ({layout}), whose ostream half has a vptr of its own",
              found(r"stringstream as a base, basic_ios at \+60: (.*)"),
              "vptrs from the VTT, the members between kept; << 77 then >>: 77, state 2")
    # The classic locale's ctype<char> is read inline by a guest: _M_widen_ok at
    # +0x1c, _M_widen at +0x1d, _M_table at +0x18, toupper through slot 2.
    check("the classic locale has its facets and its name",
          line(r'classic: (\d+ facets, name "[^"]*")'), '28 facets, name "C"')
    check("...and ctype<char> is laid out the way a guest's inlined code reads it",
          line(r"ctype (widen_ok \d+, widen\('A'\) '.', table \d+)"),
          "widen_ok 1, widen('A') 'A', table 0")
    check("...with do_toupper in slot 2",
          line(r"ctype do_toupper\('q'\) = ('.', vtable slot 2 is [\w()]+)"),
          "'Q', vtable slot 2 is do_toupper(char)")
    # Boost.Filesystem's locale(locale, new utf8_codecvt_facet), inline.
    check("a facet installed in a copied _Impl is found again",
          line(r"installed facet found (\w+, refs \d+, impl refs \d+; == classic \d+, == its copy \d+)"),
          "yes, refs 1, impl refs 2; == classic 0, == its copy 1")
    check("codecvt<wchar_t> converts UTF-8 both ways",
          line(r"codecvt<wchar_t>: (out \d+, \d+ bytes; in \d+, \d+ chars: [0-9a-f ]+)"),
          "out 0, 6 bytes; in 0, 3 chars: 61 e9 65e5")
    # A guest's wstring_convert<codecvt_utf8_utf16<char16_t>>: a surrogate pair
    # is four UTF-8 bytes one way and two units the other, and input that
    # stops in the middle of a sequence is partial.
    check("codecvt_utf8_utf16<char16_t> converts a surrogate pair both ways",
          line(r"codecvt_utf8_utf16<char16_t>: (out \d+, \d+ bytes; in \d+, \d+ units: [0-9a-f ]+; cut short \d+)"),
          "out 0, 7 bytes; in 0, 4 units: 61 e9 d83d de00; cut short 1")
    check("...and the last locale gone takes the _Impl with it",
          line(r"after both locales go: impl facets (\d+)"), "0")
    check("a filebuf opens what exists and refuses what does not",
          line(r"filebuf: (missing \w+, /dev/null \w+, open \d+, after close \d+)"),
          "missing refused, /dev/null opened, open 1, after close 0")
    check("an ostrstream writes into the caller's array",
          line(r'ostrstream: ("[^"]*", pcount \d+)'), '"abc42", pcount 5')
    check("a strstream grows its own buffer",
          line(r"strstream: (pcount \d+), str"), "pcount 40")
    # The default ostrstream, which a guest formats its log lines into and asks
    # str() for: its own buffer, grown as it fills.
    check("a default ostrstream grows its own buffer and str() hands it over",
          line(r'default ostrstream: (pcount \d+, str "[^"]*")'),
          'pcount 30, str "012345678901234567890123456789"')
    # What basic_ios::init does first, called by a guest that inlined the
    # rest; the state through rdstate(); sync_with_stdio answering what it was
    # before; and the reference count __atomic_add moves. All four were import
    # traps, the last one on every string copy of a game that reached it.
    check("ios_base::_M_init sets a new stream's formatting state and locale",
          line(r"_M_init: (.*)"), "precision 6, width 0, flags 0x1002, locale set")
    check("basic_ios::rdstate answers the state word",
          line(r"rdstate: (\d+)"), "6")
    check("exceptions() reads the mask back, and narrow() is the character in the C locale",
          line(r"exceptions\(\): (.*)"), "5, narrow('q', '?'): 'q'")
    check("sync_with_stdio answers the setting it replaces",
          line(r"sync_with_stdio: (.*)"), "1 then 0")
    check("an input stream takes setw, and answers itself",
          line(r"istream >> setw\(7\): (.*)"), "width 7, answers the stream 1")
    check("__gnu_cxx::__atomic_add adds to the word",
          line(r"__atomic_add\(5, -2\): (\d+)"), "3")

    # ---- libc++'s locale, facets and the rest of its streams
    #
    # The vtable orders are libc++'s own, read off tables clang emitted over
    # the SDK's headers; what is checked here is that the shims do what
    # <istream>, <locale> and the facets say once a stream is laid out the way
    # an app's inlined constructor lays one out.
    check("libc++ extracts an int, a double, a bool and a line, then a short read",
          line(r'libc\+\+ extractions: (-?\d+, [\d.e+]+, \d+, "[^"]*" \(gcount \d+\), read \d+, state \d+)'),
          '-42, 350, 1, " rest of it" (gcount 12), read 8, state 6')
    # putback and unget, which two apps of the corpus import and nothing
    # answered: the character handed back is the next one read, and one that
    # is not the one behind gptr goes to pbackfail and sets badbit.
    check("libc++ puts a character back and ungets one",
          line(r"libc\+\+ putback: ('.', state \d+, '.', unget '.', a wrong one state \d+)"),
          "'-', state 0, '-', unget '-', a wrong one state 1")
    check("libc++ formats a double padded to width with the fill",
          line(r'libc\+\+ << 3\.14 with width 8 and fill \'_\': "([^"]*)"'), "____3.14")
    check("libc++'s classic locale has codecvt<char>, which converts nothing",
          line(r"libc\+\+ locale: (codecvt<char> \w+, noconv \d+, slot 7 is \w+)"),
          "codecvt<char> present, noconv 1, slot 7 is do_always_noconv")
    check("...and a facet installed by locale(locale, Facet*) is found again",
          line(r"installed numpunct found (\w+, decimal '.', == classic \d+, name \"[^\"]*\", facet owners -?\d+)"),
          "yes, decimal ',', == classic 0, name \"*\", facet owners 0")
    # libc++'s is() and scan_is() are inline and index __tab_ at +8 with no
    # null check. It was null, and a guest faulted at 4 * '[' + 1 trimming its
    # configuration file.
    check("libc++'s ctype<char> carries the C locale's mask table",
          line(r"libc\+\+ ctype<char> table: (\w+, ' ' space \d, '\[' punct \d, 'a' alpha \d)"),
          "present, ' ' space 1, '[' punct 1, 'a' alpha 1")
    check("num_put<char> formats through the streambuf under hex|showbase",
          line(r'num_put<char>::do_put\(255\) under hex\|showbase: "([^"]*)"'), "0xff")
    check("num_get<char> reads a prefixed number and stops where it ends",
          line(r'num_get<char>::do_get\("0x1fz"\) = (\d+, err \d+, left at \'.\')'),
          "31, err 0, left at 'z'")
    check("libc++'s std::cout reaches the host's log",
          "ios32: guest std::__1 stream 0: 2026 from libc++'s cout" in out, True)
    check("system_error's message is what_arg and the category's text",
          line(r'system_error: ("[^"]*", value \d+)'), '"open: No such file or directory", value 2')
    check("future_error says what future_category says",
          line(r'future_error: "([^"]*)"'), "The state of the promise has already been set.")
    check("regex_error says which mistake it was",
          line(r'regex_error: "([^"]*)"'), "The expression contained mismatched ( and ).")
    check("<regex>'s helpers: a class name, a collating name, and one node's step",
          line(r"regex: (classname\(digit\) 0x[0-9a-f]+, collation\(space\) \"[^\"]\", "
               r"any-but-newline: -?\d+ next 0x[0-9a-f]+, then -?\d+)"),
          'classname(digit) 0x400, collation(space) " ", any-but-newline: -995 next 0x1234, then -993')
    check("std::align finds the first aligned address with room behind it",
          line(r"align\(16, 8\) from 0x1003 in 64: (0x[0-9a-f]+, space \d+)"), "0x1010, space 51")
    check("get(streambuf&, delim) moves the characters up to the delimiter and leaves it",
          line(r"libc\+\+ get into a streambuf up to ' ': ([^\n]*)"), "\"-42\", gcount 3, next ' '")
    check("a wide insertion writes four bytes a character",
          line(r'wostream << -7: ("[^"]*" \(\d+ bytes\))'), '"-7" (8 bytes)')
    check("...and a bool as a digit, or as a word under boolalpha",
          line(r'wostream << true, boolalpha << false: "([^"]*)"'), "1false")
    # And numbers out of a wide istream, read four bytes a character with the
    # narrow grammar: a game read its settings into floats that way, and the
    # first operator>>(float&) was an import nobody answered.
    check("a wide extraction reads a float and an int, and a word that is none fails",
          line(r"wistream >> float, int, int: ([^\n]*)"), "2.5 -7, state 0 then 4")
    check("...and get() and peek() take a wide character, and the end sets eof and fail",
          line(r"wistream peek, get, get: ([^\n]*)"), "0x78 0x78 -1, state 6")
    check("...and the base, the width and the fill are all read",
          line(r'after hex and width\(6\): "([^"]*)"'), "shader v-42....2a")
    check("...with the width put back to zero, as an insertion must",
          line(r"width now (\d+)"), "0")
    # The one thing a stream this side builds must leave in the guest's own
    # object, because a guest that inlined its destructor reads it: a
    # representation it can take the reference count off and destroy.
    check("the stringbuf's _M_string is a string the guest can destroy",
          line(r"ostringstream _M_string: (.*)"), '"shader v-42....2a", unshared')
    check("a destroyed stream is not answered from stale characters",
          line(r"after the destructor, str\(\) (.*)"), "is refused")
    check("a stringstream's ostream half finds basic_ios through its own "
          "offset, not the whole object's",
          line(r"stringstream: vbase from the ostream (\d+, from the whole \d+)"),
          "44, from the whole 52")
    check("an insertion through that half reaches the same characters str() does",
          line(r'\n  stringstream str = "([^"]*)"'), "shader")
    check("...and the istream half reads them back",
          line(r'stringstream get x3 = "([^"]*)"'), "sha")
    check("...from the start again after seekg", line(r"after seekg '(.)'"), "s")
    # ignore(numeric_limits<streamsize>::max(), '\n'), which forty of the
    # corpus's apps import: the line's rest and its newline go, and are counted.
    check("std::list's reverse turns the ring round", line(r"list reverse: (.*)"), "n3 n2 n1")
    # A script reader's case: 12, then "ab" is no number (4).
    check("an istrstream reads the caller's characters",
          line(r"istrstream: (\d+, then state \d+)"), "12, then state 4")
    check("std::locale(\"C\") is the classic locale",
          line(r'locale\("C"\) is the classic locale: (\w+)'), "yes")
    check("ignore(max, '\\n') drops the rest of the line and the newline with it",
          line(r"ignore\(max, '\\n'\) dropped (\d+, then get '.')"), "3, then get 'c'")
    # get(buf, n): the line without its newline, which stays in the stream for
    # the next read -- how a script reader takes its lines.
    check("get(buf, n) reads a line and leaves its newline to be read next",
          line(r'get\(buf, 16\) read ("[^"]*" \(\d+\), then get \S+)'), '"ab" (2), then get \'\\n\'')
    # putback, unget and sync, libstdc++'s: a guest's tokenizer may read one
    # character too far and hand it back before its first frame.
    check("putback and unget hand a character back, and sync answers 0",
          line(r"(putback '.' then get '.', unget then get '.', sync -?\d+)"),
          "putback 'x' then get 'x', unget then get 'x', sync 0")
    check("...and a character that was not the one read is refused with badbit",
          line(r"a stranger put back sets badbit (\w+)"), "yes")
    check("an ofstream and an ifstream round-trip through a real file",
          line(r'fstream round trip = "([^"]*)", state \d+'), "shader v")
    check("...leaving the stream state good", line(r"fstream round trip.*state (\d+)"), "0")
    # Opened through the filebuf eight bytes in, as an inlined ifstream::open
    # does, and read through the stream, as a guest may read a texture.
    check("...and a stream whose filebuf was opened directly reads through the stream",
          line(r'filebuf opened, stream read = "([^"]*)"'), "shader v")
    # A loader reads a whole file through istreambuf_iterator over rdbuf(),
    # which is sgetc and sbumpc on the filebuf. They read its pointers alone,
    # all null here, and the first character of every file was its end.
    check("...and sgetc and sbumpc on a file stream's filebuf read the file",
          line(r"filebuf sgetc and sbumpc: (.*)"), "s s s h a")
    # getcwd(NULL, 0) allocates its answer: Torque's current directory, which a
    # Torque game builds every path from.
    check("getcwd(NULL, 0) allocates the path for the caller",
          line(r"getcwd\(NULL, 0\) (.*)"), "allocates the path")
    # memchr(s, 0, -1) is Free Pascal's strlen: a length past the memory means
    # "until it turns up". Refused, a unit's initialisation stops on the first
    # one.
    check("memchr with a length past the memory searches what is mapped",
          line(r"memchr\(s, 0, -1\) (-?\d+) past the start"), "6")
    # The wide printf's wide conversions: %S and %ls a wchar_t string, %lc a
    # wide character, a character outside ASCII one character and not its
    # bytes. Without them a guest's file names came back as their own format.
    check("vswprintf formats %S, %lc and %s, a wide character as one",
          line(r'vswprintf %S %lc %s = "([^"]*)", \d+ characters'), "ab_J|n")
    # getopt over a guest argv, as BSD's: grouped flags, an argument after its
    # option, and the end at the first operand. A guest that parses its own
    # argv stopped on it.
    check("getopt parses a guest argv",
          line(r'getopt over -ab -c val rest = "([^"]*)"'), "abc")
    # sbrk is a contiguous break, which dlmalloc's MORECORE assumes; a guest's
    # static initialiser put its first chunk in the null page on -1.
    check("sbrk grows, shrinks and refuses as a break does",
          line(r'(sbrk: .*)'),
          "sbrk: grows from the break yes, by what was asked yes, shrinks yes, "
          "refuses past its end yes, writable yes")
    # The table readIsa reads an isa straight out of the window on: a guest's
    # guest-to-guest sends spent most of their time in vm_read_overwrite.
    check("the window says what may be read without asking the kernel",
          line(r'window readable: (.*)'),
          "heap yes, null page no, hole no, past the end no")
    # And the rest of what every send paid before it was made: a census key
    # built as a string and hashed, and five classes looked up by name ahead of
    # any selector test. Both were the larger part of such a guest's sending
    # time once the isa read was cheap.
    objc_src = read_source("core/src/bridge/objc_bridge.mm")
    census = objc_src[objc_src.index("// Counted here, where every send passes exactly once"):]
    census = census[:census.index("// Which scene a guest has just built")]
    check("the send census is keyed by pointers, not by a string built per send",
          ("const SendKey key{census_class, sel_name};" in census,
           "std::string key" in census),
          (True, False))
    check("...and the receiver is compared with classes looked up once",
          ('static const id bundle_class = (id)objc_getClass("NSBundle");' in objc_src,
           'receiver == (id)objc_getClass("NSBundle")' in objc_src,
           'receiver == (id)objc_getClass("UIImage")' in objc_src),
          (True, False, False))
    # And resolving the receiver: isMapped was a walk of every region, asked
    # two or three times per guest-to-guest send, and the refused-class set
    # was locked for every receiver whose class was already known.
    # It is the ledger's to answer, and the ledger is Rust's
    # (rust/crates/ios32-guest-memory): a search of a table published whenever a region
    # is added, where the C++ this was written for did the same of its own
    # (Ledger::isMapped, deleted with the C++ ledger). GuestMemory's isMapped
    # is that answer and nothing after it.
    gm = read_source("core/src/guest_memory.cpp")
    door = gm[gm.index("bool GuestMemory::isMapped(uint32_t addr) const {"):]
    door = door[:door.index("\n}\n")]
    window = (ROOT / "rust/crates/ios32-guest-memory/src/window.rs").read_text()
    rim = window[window.index("    pub fn is_mapped(&self, addr: GuestAddr) -> bool {"):]
    rim = rim[:rim.index("\n    }\n")]
    check("isMapped searches the published spans rather than walking the regions",
          ("let Some(spans) = Self::table(&self.spans) else { return false };" in rim,
           "let Some(span) = last_at_or_before(spans, a) else { return false };" in rim,
           ".any(" in rim, "regions" in rim), (True, True, False, False))
    check("...and GuestMemory's own isMapped is that answer, with no second ledger to ask",
          ("    return ios32_guest_memory_is_mapped(&win_, addr);" in door, "cxx_" in gm, "Ledger::" in gm),
          (True, False, False))
    of = objc_src[objc_src.index("void* ObjCBridge::objectFor(uint32_t handle) const {"):]
    of = of[:of.index("\n}\n")]
    check("...and the refused set is asked only of a class that is not known",
          "if (k == guest_classes_.end()) {\n                    std::lock_guard<std::mutex> g(refused_mutex);" in of,
          True)
    check("...and the stand-in map is looked up once per resolution",
          of.count("swift_proxies_.find(handle)"), 1)
    # handles_mutex_ is not recursive, and asking whether a word is a block
    # literal resolves its isa through objectFor when the isa is a handle.
    # A button's action sent a guest word the collection guard had boxed, whose
    # first word was a handle, and the main thread waited on itself under the
    # lookup above for good.
    def under_handles_lock(src: str) -> list[str]:
        found = []
        lines = src.split("\n")
        for i, l in enumerate(lines):
            if "handles_mutex_)" not in l or not re.search(r"lock_guard|unique_lock|scoped_lock", l):
                continue
            depth = 0
            for s in lines[i + 1:i + 400]:
                depth += s.count("{") - s.count("}")
                if depth < 0:
                    break
                m = re.search(r"\b(isGuestBlockLiteral|isStackBlockIsa|stackBlockSize|objectFor)\(", s)
                if m:
                    found.append(f"{i + 1}: {m.group(1)}")
        return found
    check("nothing that resolves a handle is asked while the handle table is locked",
          under_handles_lock(objc_src), [])
    check("...and the stand-in lookup asks about block literals after letting go",
          "if (p != swift_proxies_.end()) proxy = p->second;\n        }\n"
          "        if (proxy && !isGuestBlockLiteral(handle)) return proxy;" in of, True)
    check("...and counts characters, not bytes",
          line(r'vswprintf %S %lc %s = "[^"]*", (\d+) characters'), "6")
    # gcount, which read() is the only way to ask about: read() returns the
    # stream, so a caller learns how much arrived from the count and nothing
    # else. It answered nought for as long as it existed, and the comment there
    # worried about a guest that would loop on it -- the one that arrived does
    # not loop. CryptoPP's FileStore reads a block, asks once, believes the
    # nought, and hands its Base64 decoder an empty message; whatever was being
    # verified then fails to verify.
    check("read() says how much arrived, and says it again past the end",
          line(r"fstream round trip.*gcount (\d+ then \d+)"), "8 then 0")
    # The three cases of "does this file exist", which is how a guest asks:
    # construct an ifstream on the name and read the state word. Asserted
    # together because the middle one passed on its own while the third
    # answered "good" for a file that was never there -- the XTR3D SDK asks the
    # bundle for its configuration file, is told nil, and opens "", and a good()
    # on that made a missing configuration file into a corrupt one.
    check("an ifstream fails on a name it cannot open, empty name included",
          line(r"ifstream state: (unnamed \d+, missing \d+, empty name \d+)"),
          "unnamed 0, missing 4, empty name 4")
    # And of a std::fstream, read where a gcc 4.2 guest reads it -- inline at
    # +548, straight after the constructor. The word there was never written, so
    # a missing file in Documents passed for open, the bundle's copy was never
    # looked for, and the loading screen read -1 off a stream that did not exist
    # for ever.
    check("an fstream's failed open is seen where the guest reads it, and an open one is not",
          line(r"fstream state: (missing \d+, present \d+)"),
          "missing 4, present 0")
    # ...and its texture index is read `while (!(state & eofbit))` at the same
    # word: a short read sets eofbit and failbit there, and the ostream half
    # at +8 reaches the same file.
    check("an fstream's read past the end is seen in its state, and +8 writes the file",
          line(r'fstream short read (state \d+; written through \+8 "[^"]*")'),
          'state 6; written through +8 "shader v"')
    # GCC 4.2's tellg and seekg are both `if (!this->fail())`: a guest's walk of
    # its own load commands ends when tellg answers -1.
    check("a failed stream answers -1 from tellg and is not moved by seekg",
          line(r"a failed fstream's tellg (-?\d+, and after seekg\(0\) -?\d+)"), "-1, and after seekg(0) -1")
    # ios::ate opens at the end, so tellg() is the file's size. A guest may size
    # its config buffer that way; at zero it parsed nothing and called exit(1).
    check("a file stream opened with ate starts at the end",
          line(r"opened with ate, tellg says (ifstream \d+, fstream \d+)"),
          "ifstream 8, fstream 8")
    # An fstream made with the default constructor and opened afterwards, as a
    # guest may make it; with no answer for open() its launch stopped there.
    check("an fstream opened after it was made is open, good, and reads",
          line(r'fstream opened late: (is_open \d+ then \d+, state \d+, read "[^"]*")'),
          'is_open 0 then 1, state 0, read "shader"')
    # The base-object constructor, which a guest that inlined the complete one
    # calls between building the virtual base and storing its own vptrs. It
    # was an import trap, and the stream the guest went on to open was never
    # made.
    check("an fstream from its base-object constructor opens, and reads",
          line(r'base-object constructor: (is_open \d+, state \d+, read "[^"]*")'),
          'is_open 1, state 0, read "shader"')
    # The two halves of the stand-in vtable a shadowed file stream carries.
    # Asserted together because the offset was right from the first day and the
    # slots were zero for as long: a guest that only ever reads the offset --
    # which is every guest but one -- cannot tell the difference, and the one
    # that dispatches through the table branches to address zero. CryptoPP's
    # FileStore holds its ifstream by pointer and deletes it.
    check("a shadowed file stream's vtable has both its destructors, and puts "
          "its basic_ios where libstdc++ does",
          line(r"ifstream vtable: (vbase -?\d+, dtor slots [\w ]+)"),
          "vbase 528, dtor slots both set")
    # And its filebuf is one: a guest may call rdbuf()->pubsetbuf() on its log,
    # through the filebuf's vtable at this + 8, which was the stream's width.
    check("...and a filebuf at +8 with its own vtable, which basic_ios names",
          line(r"ifstream filebuf: (vptr \w+, setbuf slot \w+, rdbuf [\w ]+)"),
          "vptr set, setbuf slot set, rdbuf the filebuf")
    # ...and ifstream::rdbuf() out of line answers that filebuf, under either
    # compiler's layout: it is a member, eight bytes in, in both.
    check("...which ifstream::rdbuf() answers, as clang and as gcc lay the stream out",
          (line(r"ifstream::rdbuf\(\): ([\w ]+)"), gcc_line(r"ifstream::rdbuf\(\): ([\w ]+)")),
          ("the filebuf", "the filebuf"))
    # The wide string stream, driven as CConfig::WstringToNumber drives it.
    # Value and state together, because a conversion that produced the right
    # number with failbit set is one the guest throws away -- and one that
    # produced nothing without failbit is one it believes. 2 is eofbit: the
    # characters ran out, which is what a whole value converted looks like.
    check("a wstringstream converts a configuration value, and says when it "
          "could not",
          line(r'wstringstream: ("30" -> [^,]+, "0\.6" -> [^,]+, "x" -> \S+)'),
          '"30" -> 30/2, "0.6" -> 0.6/2, "x" -> 0/4')
    # The rest of the wide family, kept in guest memory as libstdc++ keeps it.
    # The width and fill pad the 7 to six; 640 characters grow the string past
    # the first 512; the istringstream reads 12, then 0x1f in hex, then -7, and
    # the x after it fails (4) and leaves the value where it was.
    check("a wostringstream formats, pads and grows",
          (line(r'wostringstream str = "([^"]*)"'), line(r"wostringstream after 640 more: (\d+)")),
          ("ab-42*****73.51", "655"))
    check("a wistringstream extracts in the base its flags say, and fails at the end",
          line(r"wistringstream: (.*)"), "12/0 31/0 -7/0 57005/4 ")
    # Some guests build their wide string streams inline, out of this side's
    # VTT; the ostream half finds basic_ios 44 bytes on.
    check("a wstringstream the guest built inline works through the shims",
          line(r"inline-built wstringstream: (.*)"),
          'ostream vbase 44, read back 1234, state 2, str "1234"')
    # Wide file streams: a byte a character, é as 0xE9.
    check("a wofstream writes a byte a character and a wifstream reads them back",
          line(r'wofstream wrote ("[^"]*", wifstream read "[^"]*" and \d+)'),
          '"h<e9>llo 42<0a>", wifstream read "h<e9>llo" and 42')
    check("a wfstream writes, seeks back and reads what it wrote",
          line(r'wfstream read back "([^"]*)"'), "xyz")
    # gcc inlines a wide file stream's is_open() as the narrow
    # __basic_file<char>::is_open of the filebuf's _M_file, which was asked of
    # the narrow streams' records alone: a wofstream that had opened its file
    # said it had not, and a guest that saves through one took the save for
    # failed. And ~__basic_file closes the file, as for a narrow one.
    check("a wide file stream's __basic_file says whether its file is open",
          line(r"a wide stream's __basic_file is open: (.*)"),
          "written 1, closed 0, read 1, destroyed 0, not there 0")
    # libstdc++'s hash of "abc": ((97 << 7) + 98) << 7, plus 99.
    check("collate<char> is in the classic locale, in byte order with libstdc++'s hash",
          line(r"collate<char>: (.*)"),
          f"facet found, abc vs abd -1, hash of abc {((97 << 7) + 98 << 7) + 99}")
    # hash() is do_hash through the facet. The second number is E3 81 hashed
    # with each byte the signed char it is on this platform: -29, rotated
    # left seven, plus -127.
    def rot7(v: int) -> int:
        return ((v << 7) | (v >> 25)) & 0xFFFFFFFF
    check("...which collate<char>::hash answers too, a char past 0x7f being negative",
          line(r"collate<char>::hash: (.*)"),
          f"abc {((97 << 7) + 98 << 7) + 99}, past 0x7f {(rot7(-29 & 0xFFFFFFFF) - 127) & 0xFFFFFFFF}")
    # A level loader asks transform() of the classic facet; with no bridge its
    # thread stopped before the first screen.
    check("...and transform and compare, the other public halves, answer through it",
          line(r"collate<char>::transform: (.*)"), '"abc", compare -1')
    check("numpunct<wchar_t> is in the classic locale",
          line(r"numpunct<wchar_t>: (.*)"), "facet found, decimal point '.'")
    # The narrow one's was eight bytes short of the class, so the last four of
    # its characters, "CDEF", were written over the first word of the block
    # behind it. Where that block was the locale's ctype<char>, the word was
    # its vtable and the guest's first widen() went through "CDEF".
    check("...and numpunct's cache of the characters has the room the class takes",
          line(r"numpunct's cache: (.*)"),
          "char ends in 'F', whole; wchar_t ends in 'F', whole")
    # Boost.Regex inlines use_facet<messages<char>> into basic_regex's
    # constructor with no has_facet first; a guest that uses it stopped on the
    # bad_cast.
    check("messages<char> is in the classic locale, with no catalogue to open",
          line(r"messages<char>: (.*)"), 'facet found, found inline, open -1, get "dflt"')
    # The other half of the family, and the one the string streams cannot
    # reach: a streambuf the *guest* laid out, with real buffer pointers it set
    # itself. Three guests each carry their own basic_stringbuf over their own
    # allocator, and what they inherit from basic_streambuf is this -- fill the
    # put area while there is room, then call the derived class's overflow. With
    # no derived class there is only the base's own overflow, which is specified
    # to fail, so six characters into a four-character area writes four and says
    # so.
    check("a guest's own streambuf is written through its put area and stops "
          "where the area does",
          line(r"a guest's own streambuf: put (\d+ of 6 into \"[^\"]*\" \(pptr \+\d+\))"),
          '4 of 6 into "shad" (pptr +4)')
    check("...and read through its get area, with the head left where it stopped",
          line(r'got (\d+ "[^"]*" \(gptr \+\d+\))'), '3 "abc" (gptr +3)')
    # sgetc looks and does not take, and past the get area asks underflow,
    # which for the base class has nothing: EOF.
    check("sgetc answers the character at the head without moving it, and EOF at the end",
          line(r"sgetc: (.*)"), "'d' then 'd' (gptr +3), at the end -1")
    libc_src = read_source("core/src/bridge/libc_bridge.mm")
    check("...under the name a compiler gives it, five letters long",
          ('"__ZNSt15basic_streambufIcSt11char_traitsIcEE5sgetcEv"' in libc_src,
           '"__ZNSt15basic_streambufIcSt11char_traitsIcEE4sgetcEv"' in libc_src),
          (True, False))
    # sungetc and sputbackc go the other way. From the end of "abcde":
    # sungetc is 'e', sputbackc('d') is 'd' and the head is three in; an 'x'
    # is not the character behind, so the base's pbackfail answers EOF and
    # nothing moves; and at the start of the area there is nothing behind.
    check("sungetc and sputbackc hand a character back, and EOF where there is none",
          line(r"\n  sungetc: (.*)"),
          "'e', sputbackc 'd' (gptr +3), a stranger -1 (gptr +3), at the start -1")
    check("...on a buffer whose characters are kept here too, the next get reading it again",
          line(r"a string stream's buffer: (.*)"),
          "sungetc 'x' then get 'x', sputbackc 'y', a stranger -1, at the start -1")
    check("...on a file, which steps back one character",
          (line(r"a filebuf's sungetc: (.*)"), gcc_line(r"a filebuf's sungetc: (.*)")),
          ("the character behind, and the next get reads it again",) * 2)
    check("...and on a wide streambuf, under the name a compiler gives it, seven letters long",
          (line(r"a wide streambuf: (.*)"),
           '"7sungetcEv"' in libc_src, '"9sungetcEv"' in libc_src),
          ("sungetc 'b', sputbackc 'a' (gptr +0), at the start -1", True, False))
    # operator bool of a sentry, for a guest that did not inline it: the
    # byte the constructor wrote, yes on a good stream and no on a bad one.
    check("a sentry's operator bool is what its constructor decided, for ostream and istream",
          line(r"sentry operator bool: (.*)"),
          "ostream 1, istream 1, on a bad stream 0 and 0")
    check("a stream nobody constructed is refused by name rather than guessed at",
          line(r"a stream nobody built: (.*)"),
          "std::stringbuf::str on a stream that was never constructed")


@tier("anywhere")
def check_fixed_offset_ivars_get_a_guest_layout() -> None:
    """An instance whose code reads its ivars at constant offsets.

    Xcode 11's clang takes NSObject's layout as fixed ABI, and for a class
    whose superclass is NSObject itself it writes the ivar offsets into the
    code as constants from the four-byte isa. Relocating the _OBJC_IVAR_$_
    globals moves nothing, so an instance made in place had its first ivar
    written over the high half of the host's eight-byte isa: the object read as
    guest bytes after its own -init, and the method that made it stopped there,
    which for a guest that does it is a hang at launch on every run. Such an
    instance is now laid out the guest's way -- its class_t in the first word
    -- with a stand-in for the host, as a Swift object is.
    """
    print("\nivars at fixed offsets")
    src = read_source("core/src/bridge/objc_bridge.mm")
    era = src[src.index("bool ObjCBridge::guestIvarsAtFixedOffsets() {"):]
    era = era[:era.index("\n}\n")]
    check("Xcode 11 or its SDK is what says so",
          "[(NSString*)xcode intValue] >= 1100;" in era
          and "fixed_offsets_ = linkedSdkOf(bundle.infoDictionary) >= 13.0;" in era, True)
    # A class two below NSObject as well: the compiler's test is that it can see
    # every class up to NSObject, so a chain of the guest's own classes takes
    # constants too, and its first ivar went over the isa all the same.
    chain = src[src.index("bool ObjCBridge::guestLayoutIsFixed(const void* cls) {"):]
    chain = chain[:chain.index("\n}\n")]
    check("...for any class whose chain up to NSObject is the guest's own",
          "for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {" in chain
          and "if (c == root) return c != (Class)cls;" in chain
          and "if (own == synthesised_guest_.end() || !own->second) return false;" in chain,
          True)
    which = src[src.index("uint32_t ObjCBridge::fixedLayoutGuestClass(const void* cls) {"):]
    which = which[:which.index("\n}\n")]
    check("...that has ivars at all",
          "if (!guestLayoutIsFixed(cls)) return 0;" in which
          and "if (guestDeclaredSize(cls) <= 4) return 0;" in which, True)
    alloc = src[src.index("id guestAllocWithZone(id self, SEL cmd, void* zone) {"):]
    alloc = alloc[:alloc.index("\n}\n")]
    fixed = alloc[alloc.index("    if (fixed) {"):]
    check("...whose first word is its guest class and whose host side is a stand-in",
          alloc.index("const uint32_t fixed = meta ? 0 : g_bridge->fixedLayoutGuestClass(")
          < alloc.index("    if (fixed) {")
          and fixed.index("g_bridge->memory().write<uint32_t>(addr, fixed);")
          < fixed.index("id stand_in = (id)g_bridge->standInForFixedLayout(addr, (void*)cls);")
          < fixed.index("if (stand_in) runGuestCxxConstructors(stand_in, cls);")
          < fixed.index("objc_constructInstance(cls, block);"), True)
    create = src[src.index('if (sym == "_class_createInstance" || sym == "_NSAllocateObject") {'):]
    create = create[:create.index("objc_constructInstance(cls, memory_.host(addr))")]
    check("...class_createInstance and NSAllocateObject lay it out the same way",
          "fixedLayoutGuestClass((const void*)cls)" in create
          and "memory_.write<uint32_t>(addr, fixed);" in create
          and "returnToGuest(interpreter, addr);" in create, True)
    mat = src[src.index("const bool fixed_layout = !swift_class && guestLayoutIsFixed((const void*)cls);"):]
    mat = mat[:mat.index("return (void*)cls;")]
    check("...its offset globals keep the guest's values, which this side remembers",
          "fixed_ivar_at_[(const void*)iv] = a.guest_at + slide;" in mat
          and "if (fixed_layout || swift_class) {\n            if (slide && a.guest_at != UINT32_MAX) {" in mat,
          True)
    # A subclass compiled without the superclass's @implementation: its first
    # ivar sat at the superclass's hidden +8 until the guest's runtime slid it,
    # as moveIvars does.
    check("...slid past a superclass's hidden ivars as the guest's runtime slides them",
          (": up == root ? 4u\n                                                 : guestDeclaredSize((const void*)up);" in mat,
           "if (start < super_size) {" in mat,
           "slide = (super_size - start + widest - 1) & ~(widest - 1);" in mat,
           "memory_.write<uint32_t>(a.off_ptr, a.guest_at + slide);" in mat),
          (True, True, True, True))
    size = src[src.index("uint32_t ObjCBridge::guestDeclaredSize(const void* cls) const {"):]
    size = size[:size.index("\n}\n")]
    check("...and the instance is as big as the slid class",
          "(slid == fixed_slide_.end() ? 0u : slid->second);" in size, True)
    word = src[src.index("uint8_t* ObjCBridge::guestIvarBytes(void* target, const void* ivar, uint32_t size) const {"):]
    word = word[:word.index("\n}\n")]
    check("...and this side's own reads of an ivar go to the guest's block",
          "if (const uint32_t block = swiftObjectOf(target)) {\n        const uint32_t guest_at = fixedIvarOffset(ivar);" in word
          and "(guest_at != UINT32_MAX ? guest_at : " in word, True)
    off = src[src.index('if (sym == "_ivar_getOffset") {'):]
    off = off[:off.index("} else {")]
    check("...as does the offset the guest is told",
          "const uint32_t fixed = fixedIvarOffset((const void*)iv);" in off, True)
    kvc = src[src.index("void guestSetUndefinedKey(id self, SEL cmd, id value, NSString* key) {"):]
    kvc = kvc[:kvc.index("\n}\n")]
    get = src[src.index("id guestUndefinedKey(id self, SEL cmd, NSString* key) {"):]
    get = get[:get.index("\n}\n")]
    check("...and an outlet connected by key",
          "if (uint32_t* word = g_bridge->guestIvarWord(self, iv)) *word = handle;" in kvc
          and "if (const uint32_t* word = g_bridge->guestIvarWord(self, iv)) handle = *word;" in get,
          True)


@tier("anywhere")
def check_a_purchase_fails_as_on_a_device_without_a_store() -> None:
    """A guest's purchase ends in a failed transaction, not in silence.

    The StoreKit stand-in answered -addPayment: with a log line and nothing
    else, and a shop waits for -paymentQueue:updatedTransactions: and nothing
    else: one sat on its progress message for the rest of the run after one tap
    on a purchase. A device with In-App Purchases turned off tells the
    observers of a transaction in the failed state, and so does this.
    """
    print("\na purchase fails as on a device without a store")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void installQuietStoreKit() {"):]
    fn = fn[:fn.index("\n}\n")]
    add = src[src.index("static Class failedTransactionClass() {"):src.index("static void letTheStoreThrough(")]
    check("a payment is failed there, for the reason the switch has",
          "failThePayment(" in fn[fn.index("replace(queue, @selector(addPayment:)"):
                                  fn.index("    replace(queue, @selector(finishTransaction:)")], True)
    check("the observers are told of a failed transaction, on the main queue",
          ('objc_allocateClassPair(base, "Ios32FailedPaymentTransaction", 0)' in add,
           "return 2;  // SKPaymentTransactionStateFailed" in add,
           "const SEL updated = @selector(paymentQueue:updatedTransactions:);" in add,
           "dispatch_async(dispatch_get_main_queue()" in add,
           "return object_getIvar(me, payment);" in add),
          (True, True, True, True, True))


@tier("mac")
def check_a_products_request_finds_stand_ins() -> None:
    """StoreKit answers as a device with In-App Purchases turned off.

    The stand-in failed every request, and a guest's failure handler may send a
    selector of its own request class to whatever request failed. It then
    answered with no products, and a shop that buys only the product it was
    answered with sat on its own "connecting" notice for good: the payment
    whose failure would have taken it down was never made. A device with
    purchases turned off answers the request with its products and fails the
    payment as not allowed; m32run --storekit asks for two and pays for one.
    """
    print("\na products request finds stand-ins, and paying for one fails")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void installQuietStoreKit() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the request keeps its identifiers, and the response is made of stand-ins",
          ("replace(products_request, init_sel, false, ^id(id self, id identifiers) {" in fn,
           "objc_setAssociatedObject(me, &kAskedFor," in fn,
           'objc_allocateClassPair(base, "Ios32StandInProduct", 0)' in fn,
           'objc_allocateClassPair(base, "Ios32ProductsResponse", 0)' in fn,
           ": 4 /* SKErrorPaymentNotAllowed */," in fn,
           fn.index("SEL received = @selector(productsRequest:didReceiveResponse:);") <
           fn.index("SEL failed = @selector(request:didFailWithError:);")),
          (True, True, True, True, True, True))
    r = subprocess.run([str(M32RUN), "--storekit"], capture_output=True, text=True, timeout=60)
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    check("asked for two products, a device with purchases off answers with both",
          got,
          {"payments allowed": "0",
           "products": "2",
           "invalid identifiers": "0",
           "then requestDidFinish": "1",
           "first identifier": "com.example.coins",
           "second identifier": "com.example.unlockall",
           "its title": "com.example.coins",
           "its description": '""',
           "its price": "0",
           "it has a price locale": "1",
           "an SKProduct": "1",
           "downloadable": "0",
           "the payment is for": "com.example.coins",
           "transaction state": "2",
           "its error": "SKErrorDomain 4",
           "its payment is for": "com.example.coins",
           "a watched product let go": "1"})
    made = fn + src[src.index("static Class failedTransactionClass() {"):src.index("static void letTheStoreThrough(")]
    check("...and the three classes made for it go up from themselves in -dealloc",
          (made.count("struct objc_super up = {me, class_getSuperclass(c)};"),
           "class_getSuperclass(object_getClass(me))" in made),
          (3, False))


@tier("mac")
def check_an_app_of_its_own_buys_only_where_the_person_said_so() -> None:
    """A standalone app's StoreKit is the system's, by which its products have
    prices and what was bought in it comes back. A payment is charged to the
    person, so it goes to the system only with the switch on the add-on's page
    on, which it is not until somebody turns it on; otherwise it fails.

    m32run --storekit-app puts counters in the place of the system's own
    methods first, so nothing of this reaches a store.
    """
    print("\nan app of its own buys only where the person said so")
    with tempfile.TemporaryDirectory() as t:
        r = subprocess.run([str(M32RUN), "--storekit-app", t], capture_output=True, text=True, timeout=60)
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    check("products, restores, past transactions and whether payments are allowed are the system's to answer",
          got.get("left to the system"), "5 of 5")
    check("a payment is not sent, and its observer is told once that it failed",
          got.get("nothing was said of purchases"), "0 sent, 1 told")
    check("...as one that is not allowed, in words that say where to allow it",
          got.get("the transaction"), "state 2, error 4, In-App Purchases are turned off in Settings, under Purple Addon.")
    check("...and the system does not hear of that transaction's end", got.get("finishing it reaches the system"), "0")
    check("the launcher's switch, which buys nothing there, does not make it buy here",
          got.get("the launcher's switch is on"), "0 sent, 1 told")
    check("with the page's switch on it is sent, once, and what comes of it is the system's to tell",
          (got.get("purchases are turned on"), got.get("finishing the system's reaches it")), ("1 sent, 0 told", "1"))
    check("...until it is off again, with the app still running", got.get("and off again"), "0 sent, 1 told")


@tier("mac")
def check_the_store_answers_the_payments_switch() -> None:
    """Whether payments are allowed is the launcher's 'In-App Purchases' switch.

    The stand-in StoreKit answered +canMakePayments NO, a phone with In-App
    Purchases turned off, which is what most shops of the era hide themselves
    for. A guest that takes YES for granted never asked for its products
    with NO, and then read the first of none. The answer is a setting, off by
    default; on, a purchase still fails, as one through a store that cannot be
    reached rather than as one that is not allowed. IOS32_PAYMENTS beats the
    switch so that a crawl can run either way.
    """
    print("\nthe store answers the payments switch")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void installQuietStoreKit() {"):]
    fn = fn[:fn.index("\n}\n")]
    check("+canMakePayments asks the switch each time",
          ("^BOOL(id) { return ios32PaymentsAllowed() ? YES : NO; });" in fn,
           "@selector(canMakePayments), true, ^BOOL(id) { return NO; }" in fn),
          (True, False))
    check("...and a purchase fails as unreachable when it is on, not allowed when off",
          ("failThePayment(self, payment, allowed ? 0 /* SKErrorUnknown */ : 4 /* SKErrorPaymentNotAllowed */,\n"
           "                       allowed ? @\"Cannot connect to iTunes Store\"" in fn,
           "const bool allowed = ios32PaymentsAllowed();" in fn),
          (True, True))
    check("...off unless set, the environment first",
          ("std::atomic<bool> g_payments_allowed{false};" in src,
           'const char* v = getenv("IOS32_PAYMENTS");' in src,
           "return forced >= 0 ? forced == 1 : g_payments_allowed.load(" in src),
          (True, True, True))
    runtime = read_source("core/host/guest_runtime.mm")
    check("...set by the runtime, which says so at a launch that has it on",
          ("+ (void)setPaymentsAllowed:(BOOL)allowed { ios32SetPaymentsAllowed(allowed); }"
           in runtime,
           'logf("ios32: In-App Purchases are allowed (%s)",' in runtime),
          (True, True))
    model = launcher_model()
    i = model.index("        Ios32Runtime.setExpandedScreen(want)")
    check("...which the launcher hands over before every launch",
          "Ios32Runtime.setPaymentsAllowed(paymentsAllowed)"
          in model[i:model.index("let ok = Ios32Runtime.launch(app,", i)], True)
    reset = model[model.index("func resetSettings()"):model.index("var settingsAreDefault")]
    check("...off by default, and put back with the other settings",
          ("paymentsAllowed = UserDefaults.launcher.bool(forKey: Self.paymentsKey)" in model,
           'private static let paymentsKey = "setting.payments"' in model,
           "choose(paymentsAllowed: false)" in reset,
           "&& !(answersForPayments && paymentsAllowed)" in model),
          (True, True, True, True))
    view = launcher_view()
    check("...from a section of its own on the settings screen",
          ("            paymentsSection\n" in view[:view.index("private var executionSection")],
           'Toggle("Enable Purchases".localised,' in view,
           'Text("In-App Purchases".localised)' in view),
          (True, True, True))
    env = dict(os.environ, IOS32_PAYMENTS="1")
    r = subprocess.run([str(M32RUN), "--storekit"], capture_output=True, text=True,
                       timeout=60, env=env)
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    check("with it on, payments are allowed and a purchase cannot reach the store",
          {k: got.get(k) for k in ("payments allowed", "products", "transaction state",
                                   "its error", "its payment is for")},
          {"payments allowed": "1",
           "products": "2",
           "transaction state": "2",
           "its error": "SKErrorDomain 0",
           "its payment is for": "com.example.coins"})
    env["IOS32_PAYMENTS"] = "0"
    r = subprocess.run([str(M32RUN), "--storekit"], capture_output=True, text=True,
                       timeout=60, env=env)
    got = dict(line.split(": ", 1) for line in r.stdout.splitlines() if ": " in line)
    check("...and IOS32_PAYMENTS=0 is off",
          (got.get("payments allowed"), got.get("its error")), ("0", "SKErrorDomain 4"))


@tier("mac")
def check_a_rotated_controllers_view_is_turned() -> None:
    """A root controller that accepts a landscape orientation gets its view
    turned as iPhone OS 3's UIKit turned it: bounds swapped, a quarter rotation
    about its centre. Without it a guest drew its landscape menu squeezed into
    the upright view it was left with, and the window's turn put that on its
    side. And the launcher does not give a view under a turned one the window's
    shape back.
    """
    print("\na rotated controller's view is turned")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    fn = fn[:fn.index("\nvoid ObjCBridge::noteRegistration(")]
    check("the view's bounds are swapped and it is turned before the rotation is announced done",
          ("view.bounds = CGRectMake(0, 0, f.size.height, f.size.width);" in fn,
           "CGAffineTransformMakeRotation(" in fn,
           "CGAffineTransformIsIdentity(view.transform)" in fn,
           fn.index("view.transform = CGAffineTransformMakeRotation(") <
           fn.index("done(vc, @selector(didRotateFromInterfaceOrientation:), from);")),
          (True, True, True, True))
    # Only an upright view: one the landscape screen has already laid out the
    # long side across is not turned again. Two guests were, to 320x568 inside a
    # 568x320 window.
    check("...but only a view still standing upright",
          "upright.size.height > upright.size.width" in fn
          and fn.index("upright.size.height > upright.size.width") <
          fn.index("view.bounds = CGRectMake(0, 0, f.size.height, f.size.width);"), True)
    # And an upright view in a window that is already landscape has its bounds
    # swapped through -setBounds: and its centre put in the window's middle,
    # with no rotation and no mark. An AIR view lay on its side across a
    # 480x320 window.
    level = fn[fn.index("around.width > around.height"):]
    level = level[:level.index("} else if (content && !on_its_side && CGAffineTransformIsIdentity(view.transform)")]
    check("...and a view in a landscape window is swapped without the quarter turn",
          ("view.bounds = CGRectMake(0, 0, f.size.height, f.size.width);" in level,
           "CGRectGetMidX(holder.bounds)" in level,
           "CGAffineTransformMakeRotation(" in level,
           "ios32EraTurned" in level,
           fn.index("around.width > around.height") <
           fn.index("view.transform = CGAffineTransformMakeRotation(")),
          (True, True, False, False, True))
    # And not while the window is the long side across on an upright guest
    # screen: that is a window the launcher has not put back yet. UIKit lays
    # it out for the landscape scene as a root controller is handed over, and
    # the settle makes it upright again a moment later. A guest decided in
    # between had its view left 1024x768 in what became a 768x1024 window, and
    # lay on its side.
    check("...and asked again once a window the launcher will put back is upright",
          ("if (sh > sw && shape.width > shape.height + 0.5) {" in fn,
           fn.index("if (sh > sw && shape.width > shape.height + 0.5) {") <
           fn.index('NSLog(@"ios32: telling %s it is orientation %ld'),
           "dispatch_get_main_queue(), ^{ (*again)(); });" in
           fn[fn.index("if (sh > sw && shape.width"):fn.index('NSLog(@"ios32: telling %s')]),
          (True, True, True))
    chrome = read_source("ios32/GuestChrome.swift")
    turn = chrome[chrome.index("private static func turnToTheWindow(_ v: UIView, in w: UIWindow) {"):]
    turn = turn[:turn.index("let inside = v.bounds.size")]
    check("...and turnToTheWindow leaves a view under a turned ancestor alone",
          "if !a.transform.isIdentity { return }" in turn, True)
    # A slant the guest left on its root view is taken off before the turn is
    # decided, and laid out to its holder: UIKit's turn set the transform
    # outright. One family of games turns its root view in -viewDidLoad by
    # CGAffineTransformMakeRotation(90) -- ninety radians -- and its whole menu
    # lay across the window at 117 degrees, three quarters of it off the
    # screen. Taken off for a content view only, and before the upright test
    # reads the frame.
    slant = fn[fn.index("if (isASlantNoTurnMeant(t.a, t.b, t.c, t.d, t.tx, t.ty)) {"):]
    slant = slant[:slant.index("NSLog(")]
    check("a slant on the root view is taken off before the turn is decided",
          ("view.transform = CGAffineTransformIdentity;" in slant,
           "view.frame = holder.bounds;" in slant,
           fn.index("const bool content =") <
           fn.index("if (isASlantNoTurnMeant(t.a, t.b, t.c, t.d, t.tx, t.ty)) {") <
           fn.index("const CGRect upright = view.frame;"),
           "if (content) {\n                const CGAffineTransform t = view.transform;" in fn),
          (True, True, True, True))
    # Which transforms are a slant: a rotation by no whole number of quarter
    # turns, unscaled and unmoved. A quarter turn is an app turning its own
    # world, and is still read as such; a scale or a shift is a picture's own
    # layout.
    asked = ["90", "0.5", "-1", "0", "1.5707963267948966", "-1.5707963267948966",
             "3.141592653589793", "0.5,0,0,0.5,-284,-160",
             "-0.4480736255645752,0.89399665594100952,-0.89399665594100952,-0.4480736255645752,0,0",
             "-0.4480736255645752,0.89399665594100952,-0.89399665594100952,-0.4480736255645752,10,0",
             "0.5,1,-1,0.5,0,0", "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0"]
    r = subprocess.run([str(M32RUN), "--slant", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and a slant is a rotation by no whole number of quarter turns",
          [got.get(a) for a in asked],
          ["slant", "slant", "slant", "-", "-", "-", "-", "-", "slant", "-", "-", "-"])
    # And a quarter turn the guest made by hand, in a window that is the long
    # side across already and with that window's bounds, is taken off in the
    # same place: UIKit's turn set the transform to that very turn in an
    # upright window, and on the landscape screen that turn is the size
    # alone. Left as "turned already", a 480x320 menu lay on its side in a
    # 480x320 window with a 320x320 corner of it showing. Only for a guest
    # whose screen follows its orientation, before the frame is read and
    # before anything is said about a turn not made. Which views those are is
    # the launcher's check to ask of m32run --turn-too-many, and of m32run
    # --root-turn for the ones only a controller's turn takes off.
    many = fn[fn.index("} else if (screenFollowsOrientation() &&\n"
                       "                           isARootTurnUIKitSetOutright("):]
    many = many[:many.index("NSLog(")]
    check("a quarter turn one too many is taken off the content view before the turn is decided",
          (re.sub(r"\s+", " ", many).count(
              "isARootTurnUIKitSetOutright( t.a, t.b, t.c, t.d, t.tx, t.ty, "
              "view.bounds.size.width, view.bounds.size.height, "
              "view.window.bounds.size.width, view.window.bounds.size.height)) {"),
           "view.transform = CGAffineTransformIdentity;" in many,
           "view.frame = holder.bounds;" in many,
           fn.index("if (isASlantNoTurnMeant(t.a, t.b, t.c, t.d, t.tx, t.ty)) {") <
           fn.index("isARootTurnUIKitSetOutright(") <
           fn.index("const CGRect upright = view.frame;") <
           fn.index('"it is turned already"')),
          (1, True, True, True))


@tier("local")
def check_a_screen_the_guest_put_up() -> None:
    """A presented screen, laid out where the guest drew it.

    Two faults a guest can show are one fault seen twice.

    One screen presents a navigation controller. Its UILayoutContainerView was
    handed the scene's `safe 62/0/0/0` -- the launcher already fitted the
    window inside the device's insets, so this is the second application of
    them -- and UIKit lays the bar at the top inset, which put it at y=62 while
    the content stayed at the y=64 its nib says. The title and the back button
    came down onto the content, and an alert put up over it settled the layout
    underneath itself. Another is the same presentation with a web view in it,
    and it came up as an iOS 13 page sheet: short of the top, rounded, with the
    screen it came from showing above it, and its bar translucent over the
    page.

    Four things.

    The presentation is caught in two places because it arrives two ways.
    msgSend sees -presentModalViewController: and
    -presentViewController:animated:completion: when the guest sends them; a
    storyboard segue performs the presentation inside UIKit and sends nothing,
    which is how a segue's screen escaped the full-screen promotion the sent
    ones get. So UIViewController's own implementation is swizzled -- the one
    every presentation goes through -- gated on the guest owning what is being
    presented, because the launcher presents things of its own and the share
    sheet and the alert controller are deliberately put up on the host's window
    instead.

    The bar goes where the era put it: at the status bar the guest asked for.
    Cancelling the inset to zero is right for a controller whose view fills the
    window and wrong for one that positions a bar from it -- content at y=64 is
    the status bar and the bar together, so a bar at 0 leaves a strip of white
    and a bar at 20 meets the content exactly. UIKit paints the bar's
    background up through the inset, so those 20 points are the bar's own
    colour rather than a gap.

    A child keeps the inset its container gives it. That one is real: the bar
    above it takes that space here exactly as it did then, and it is what iOS 7
    turned into the web view's 64-point content inset. Cancelling it put the
    first line of a web page underneath the bar.

    And an app of iOS 7 or later goes on being laid out behind its bars. The
    launcher makes every guest bar opaque -- this year's glass is not what any
    of these was drawn for -- and an opaque bar is exactly what makes UIKit
    inset the content again. The test is the SDK, which is how UIKit itself
    decided: an app built with iphoneos7.0 is laid out that way, and one built
    with iphoneos6.1 is left alone.

    Measured on the simulator: bar at 0,62 and content at 0,64 before; bar at
    0,20, the guest's view full height and the content at 0,64 after, with the
    web page full screen, opaque and starting below its bar.
    """
    print("\na screen the guest put up")
    src = read_source("core/src/bridge/objc_bridge.mm")
    # A controller its nib nested under another is that one's child today and
    # was nobody's in 2011; presenting it raised every time.
    arm = src[src.index("void ObjCBridge::freeForPresentation(void* vc_v) {"):]
    arm = arm[:arm.index("\n}\n")]
    check("a controller its nib made a child is taken out before it is presented",
          "if (![listed containsObject:vc]) {" in arm
          and "[vc removeFromParentViewController];" in arm, True)
    # And a tab bar's own controller, presented as well: lent out of the tab
    # bar for the presentation and given back after it (a guest may keep its
    # settings as a tab and present that tab).
    pre = src[src.index("Something that is not a controller at all, which UIKit takes"):]
    pre = pre[:pre.index("freeForPresentation(shown);")]
    check("something that is not a controller is not presented",
          "if (shown && !classDescendsFrom(nativeClassOf(shown)," in pre
          and "returnToGuest(interpreter, 0);" in pre, True)
    check("...and a tab bar's own controller is lent for the presentation",
          "lendTabForPresentation((void*)vc, (void*)parent);" in arm, True)
    lend = src[src.index("void ObjCBridge::lendTabForPresentation(void* vc_v, void* tabs_v) {"):]
    lend = lend[:lend.index("\n}\n")]
    check("...out of the tab bar, and back at its place once nothing presents it",
          "[rest removeObjectAtIndex:at];" in lend
          and "if (vc.presentingViewController || vc.isBeingPresented || vc.isBeingDismissed) return;" in lend
          and "[back insertObject:vc atIndex:std::min<NSUInteger>(at, back.count)];" in lend, True)
    # The presentation nothing crosses the bridge for.
    check("every presentation goes through one implementation, and it is watched",
          "SEL sel = @selector(presentViewController:animated:completion:);" in src
          and "method_setImplementation(m, now);" in src
          and "bridge->guestOwnsController(shown)" in src, True)
    check("...the style is settled before the call, not after it",
          src.index("Ios32PresentFullScreen(shown);")
          < src.index("bridge->settleGuestPresentation((void*)shown);"), True)
    # Installed once for the process, so the bridge is the one live at the
    # call: the first session's, kept from the install, read the second
    # app's storyboard screens with the first app's class prefix.
    swz = src[src.index("SEL sel = @selector(presentViewController:animated:completion:);"):]
    swz = swz[:swz.index("method_setImplementation(m, now);")]
    check("...asking for the bridge live at the call, not the one that installed it",
          ("ObjCBridge* bridge = ObjCBridge::live();" in swz,
           "= this;" in swz, "self_bridge" in swz), (True, False, False))
    # A presentation UIKit put off behind a transition is written down, so
    # the end of the session can keep it whole; see tearDownGuestInstances.
    made = swz.index("((void (*)(id, SEL, id, BOOL, id))was)(self, sel, shown, animated,", swz.index("Ios32PresentFullScreen(shown);"))
    check("...and one UIKit has put off is written down after the call",
          made < swz.index("if (!shown.presentingViewController)\n"
                           "                    bridge->noteWaitingPresentation((void*)shown, (void*)self);"),
          True)
    wait = src[src.index("void ObjCBridge::noteWaitingPresentation(void* shown, void* presenter) {"):]
    wait = wait[:wait.index("\n}\n")]
    check("...retained, and let go of once made or with no transition left to wait on",
          "waiting_presentations_.emplace_back([(id)shown retain], [(id)presenter retain]);" in wait
          and "if (!s.presentingViewController && by.transitionCoordinator) return false;" in wait
          and "[s release];" in wait and "[by release];" in wait
          and wait.index("waiting_presentations_.erase(") < wait.index("emplace_back("), True)
    owns = src[src.index("bool ObjCBridge::guestOwnsController("):]
    owns = owns[:owns.index("\n}\n")]
    check("...and the guest is looked for in the tree, not in the one object",
          "for (UIViewController* child in vc.childViewControllers) look(child);" in owns
          and "isThisAppsClassName(class_getName([vc class]))" in owns, True)

    settle = src[src.index("void ObjCBridge::settleGuestPresentation("):]
    settle = settle[:settle.index("\n}\n")]
    check("the screen is settled a turn later, when it has a window to measure",
          "dispatch_async(dispatch_get_main_queue()" in settle
          and "keepControllerOutOfTheSafeArea((void*)vc);" in settle, True)
    check("...over everything the presentation brought with it",
          "for (UIViewController* child in vc.childViewControllers)" in settle
          and "walk(vc.presentedViewController);" in settle, True)
    check("...and the bars it built are made the era's too",
          "if (g_chrome_hook) g_chrome_hook();" in settle, True)
    # The guest's controller is the guest's to release, and this outlives the
    # call that scheduled it.
    check("...holding the controller across the hop",
          "[(UIViewController*)presented retain];" in settle
          and "[top release];" in settle, True)

    keep = src[src.index("void ObjCBridge::keepControllerOutOfTheSafeArea("):]
    keep = keep[:keep.index("\n}\n")]
    check("a bar of the guest's own goes where the status bar it asked for was",
          "CGFloat keep_top = 0;" in keep
          and "[(id)receiver isKindOfClass:[UINavigationController class]] ||" in keep
          and "!guestHidesTheStatusBar()) {" in keep
          and "keep_top = 20;" in keep, True)
    check("...and the cancellation is measured against that, not against zero",
          "UIEdgeInsetsMake(keep_top - natural.top, -natural.left," in keep, True)
    check("a child keeps what its container gives it",
          "if (vc.parentViewController) {" in keep
          and "UIEdgeInsetsMake(insetKeptForABar(receiver), 0, 0, 0);" in keep
          and "vc.additionalSafeAreaInsets = own;" in keep, True)

    hides = src[src.index("bool ObjCBridge::guestHidesTheStatusBar("):]
    hides = hides[:hides.index("\n}\n")]
    check("the status bar is the guest's own word",
          'objectForInfoDictionaryKey:@"UIStatusBarHidden"' in hides, True)
    behind = src[src.index("bool ObjCBridge::guestDrawsBehindItsBars("):]
    behind = behind[:behind.index("\n}\n")]
    check("...and the layout is the SDK it was built against, as UIKit had it",
          "behind_bars_ = linkedSdkOf(bundle.infoDictionary) >= 7.0;" in behind, True)

    # Read off the apps themselves, so the rule is measured against the corpus
    # rather than asserted: one staged app on each side of it.
    import plistlib
    def sdk(bundle: Path) -> str:
        with open(bundle / "Info.plist", "rb") as f:
            info = plistlib.load(f)
        return info.get("DTSDKName", "")
    # Only the bundles' Info.plist is read, so a bundle is enough.
    bundles = {part: fixtures.where(part) for part in ("built_for_ios7", "built_for_ios6")}
    bundles = {part: exe.parent if exe is not None and (exe.parent / "Info.plist").is_file() else None
               for part, exe in bundles.items()}
    seven, six = bundles["built_for_ios7"], bundles["built_for_ios6"]
    if seven is None or six is None:
        print("  \033[33mskip\033[0m no staged app plays " + ("built_for_ios7" if seven is None else "built_for_ios6"))
    else:
        check("an app built for iOS 7 is an iOS 7 app and is laid out behind its bars",
              sdk(seven).startswith("iphoneos7"), True)
        check("...and one built for iOS 6 is not, so nothing about it changes",
              sdk(six).startswith("iphoneos6"), True)


@tier("anywhere")
def check_a_stopped_session_is_taken_apart_after_uikits_flush() -> None:
    """A stopped session is taken apart once UIKit has run what it put off.

    Taking the guest's views out of its windows queues their controllers'
    -viewDidDisappear: for after the next Core Animation commit. The session
    was taken apart in the same turn as the stop, and the queued call then
    read a guest controller's window through ivars that were gone: the
    launcher died in objc_retain after the session was over.
    """
    print("\na stopped session is taken apart after UIKit's flush")
    rt = read_source("core/host/guest_runtime.mm")
    stop = rt[rt.index("+ (void)stop {"):]
    stop = stop[:stop.index("\n}\n")]
    check("the stop hands the session to the closing list and retires it after two flushes",
          ("g_closing.push_back(finished);" in stop,
           "afterUIKitFlushes(2, ^{" in stop,
           "retireSession(finished);" in stop),
          (True, True, False))
    deferred = stop[stop.index("afterUIKitFlushes(2, ^{"):]
    deferred = deferred[:deferred.index("    });")]
    check("...and only then says what is left and forgets whose crash it would be",
          ("retireClosing();" in deferred,
           'logFootprint("after stopping");' in deferred,
           "if (!g_session) noteRunningGuest(nil);" in deferred),
          (True, True, True))
    flush = rt[rt.index("void afterUIKitFlushes(int flushes, dispatch_block_t then) {"):]
    flush = flush[:flush.index("\n}\n")]
    check("the wait is an observer after UIKit's own, as the main loop is about to wait",
          ("kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 3000000," in flush,
           "CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);" in flush),
          (True, True))
    closing = rt[rt.index("void retireClosing() {"):]
    closing = closing[:closing.index("\n}\n")]
    check("...and a launch that comes first retires it before its own image is open",
          ("for (Session* s : closing) retireSession(s);" in closing,
           # ...with nothing after it but finishing what a stop left for later
           # turns, which is the same business.
           re.search(r"    retireClosing\(\);\n(?:    //.*\n|"
                     r"    ObjCBridge::finishGivingBack\(10\.0\);\n)*"
                     r"    logFootprint\(\"before this launch\"\);", rt) is not None),
          (True, True))


@tier("anywhere")
def check_where_the_person_is() -> None:
    """Location, asked for where the guest asks for it.

    Behind a button that searches from the current position is the flow every
    app of 2013 has: +locationServicesEnabled, +authorizationStatus,
    alloc/init/setDelegate:/setDesiredAccuracy:, -startUpdatingLocation. The
    era's iOS raised the dialog at that last call. iOS 8 moved the asking to
    -requestWhenInUseAuthorization and left the start silent without it, so
    what arrived two seconds later was -locationManager:didFailWithError: --
    and the app's own error alert, every time.

    Three things, and none of them works alone.

    The question is put at the start selectors, which is the only moment that
    is both after the guest has asked for a location and before the framework
    is told to look for one. Not at the bind, which is where the camera's is
    asked -- an AR tracker counts cameras while it is still loading and never
    counts again, and nothing does that with a location. Not at launch either:
    the launcher wants no location of its own, and a dialog on an app the
    person has merely installed is a dialog nobody asked for.

    The fix that made it visible is smaller than the fix itself: the arms of
    msgSend's special cases sit behind one per-selector gate, so an arm that
    names a selector msgSendSpecialName does not know is an arm that never
    runs. The teaching below fired from -setDelegate:, which was already on
    the list, and the asking did not -- which read exactly like the ask
    failing.

    Then the callback. -locationManager:didUpdateToLocation:fromLocation: was
    the only way to hear a fix in 2013, was deprecated in iOS 6 and removed in
    iOS 10, and a guest of that year may implement it and nothing else.
    CoreLocation asks the delegate whether it responds to -didUpdateLocations:,
    is told no, and has nowhere to put the fix. So that method is added to the
    guest's own class -- the class is what -respondsToSelector: consults -- and
    only where the guest has the old one and not the new.

    Then the restart. A start made while the answer was undecided is refused
    with an error rather than held, so without telling the manager again the
    person taps Allow and nothing whatever happens.

    Measured on the simulator: before, one -didFailWithError: and no dialog.
    After, the dialog on the tap, "location settled; 1 manager(s) the guest had
    started were started again" on Allow, and
    -locationManager:didUpdateToLocation:fromLocation: delivered.
    """
    print("\nwhere the person is")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the question is put at the call that wants a location",
          'strcmp(sel_name, "startUpdatingLocation") == 0 ||' in src
          and 'strcmp(sel_name, "startMonitoringSignificantLocationChanges") == 0 ||' in src
          and 'strcmp(sel_name, "startUpdatingHeading") == 0) &&' in src
          and "askForLocationAccess((id)receiver);" in src, True)
    # The gate, which is the whole reason the arm above runs at all.
    check("...and those selectors reach the special cases at all",
          '        "startMonitoringSignificantLocationChanges",\n' in src
          and '        "startUpdatingHeading",\n' in src
          and '        "startUpdatingLocation",\n' in src, True)
    # The delegate arm rides the flag -setDelegate: already sets rather than
    # naming the selector again: check_special_case_gate holds every name an
    # arm spells to the list, and a second spelling of one the flags already
    # carry would be a name in two places that can disagree.
    check("...and the delegate arm is keyed on the flag, not on the name",
          "if ((cs.flags & CachedSel::kSetsDelegate) && !stret && cpu.r[2] &&\n"
          "            classDescendsFrom(receiverNativeClass(),\n"
          '                              objc_getClass("CLLocationManager"))) {' in src,
          True)
    # Only where it is undecided: denied and restricted are settled and asking
    # again shows nobody anything, and either authorised value needs nothing.
    ask = src[src.index("void ObjCBridge::askForLocationAccess("):]
    ask = ask[:ask.index("\n}\n")]
    check("...only while the answer is undecided",
          "if (status != 0) return;" in ask, True)
    check("...and for when in use rather than always",
          'sel_registerName("requestWhenInUseAuthorization")' in ask
          and "requestAlwaysAuthorization" not in src, True)
    # Reached by name. Linking CoreLocation would put it in every launch,
    # including the ones whose guest never wanted a location.
    pbx = (ROOT / "ios32.xcodeproj/project.pbxproj").read_text()
    check("...through the runtime, with CoreLocation left unlinked",
          'objc_getClass("CLLocationManager")' in src
          and "CoreLocation," not in pbx, True)
    # The usage string, which is what makes the dialog possible -- and which
    # on its own asks nobody anything until the guest reaches the call above.
    info = launcher_info()
    check("the bundle carries the string the dialog shows",
          bool(info.get("NSLocationWhenInUseUsageDescription")), True)
    check("...and asks for nothing it does not use",
          "NSLocationAlwaysAndWhenInUseUsageDescription" not in info
          and "NSLocationAlwaysUsageDescription" not in info, True)

    # The withdrawn callback, delivered out of the one that replaced it.
    teach = src[src.index("void ObjCBridge::teachLocationDelegate("):]
    teach = teach[:teach.index("\n}\n")]
    check("a delegate that knows only the withdrawn callback is given the new one",
          'sel_registerName("locationManager:didUpdateLocations:")' in teach
          and 'sel_registerName("locationManager:didUpdateToLocation:fromLocation:")' in teach
          and 'class_addMethod(cls, now, deliver, "v@:@@")' in teach, True)
    check("...and one that already hears the new one is left alone",
          "if (!class_respondsToSelector(cls, then)) return;" in teach
          and "if (class_respondsToSelector(cls, now)) return;" in teach, True)
    # The old callback's second argument has no modern equivalent: the array
    # carries only what is new, so the previous fix is remembered per delegate
    # and is nil the first time, exactly as the framework passed it.
    check("...with the previous fix remembered on the delegate itself",
          "objc_getAssociatedObject(self, kPrevious)" in teach
          and "OBJC_ASSOCIATION_RETAIN_NONATOMIC" in teach, True)
    # And the guest's own authorisation callback is still delivered: adding
    # the modern one is what stops CoreLocation from calling the pair-taking
    # one, so this side has to pass it on.
    check("...and a guest that watches the authorisation still hears it",
          'sel_registerName("locationManager:didChangeAuthorizationStatus:")' in teach
          and "changed_old, manager," in teach, True)

    restart = src[src.index("void ObjCBridge::restartLocationServices("):]
    restart = restart[:restart.index("\n}\n")]
    check("the managers started before the answer are told again after it",
          'sel_registerName("startUpdatingLocation")' in restart
          and "again.swap(location_started_);" in restart, True)
    # A guest may allocate a fresh manager every time its button is pressed and
    # store it in the same property, so the one before it is released there and
    # then -- and the authorisation callback that arrives with the new one would
    # send -startUpdatingLocation to where the old one was.
    check("...to managers this side is still holding",
          "location_started_.push_back((void*)[manager retain]);" in ask
          and "[manager release];" in restart, True)
    # And only to the ones the guest is still holding too: its delegate is
    # held weakly by CLLocationManager, so a manager the guest has let go of
    # would deliver a fix to nobody.
    check("...and only where the guest is holding one as well",
          "CFGetRetainCount((CFTypeRef)manager) > 1 &&" in restart, True)
    # The method stays on the class, and a synthesised class outlives the
    # session that made it.
    check("...with a callback after the session over doing nothing",
          "if (self_bridge->shut_down_ || self_bridge->died_) return;" in teach, True)
    check("...once each, so a guest that has stopped one is not restarted",
          "again.swap(location_started_);" in restart
          and "location_started_.push_back" not in restart, True)
    # A stopped guest's managers are its own, and the next app's can be
    # allocated at the same address.
    check("...and a stopped session leaves none of them behind",
          "for (void* one : location_started_) [(id)one release];" in src
          and "location_started_.clear();" in src, True)
    check("...held as this session's own state", "location_started_;" in hdr, True)


@tier("mac")
def check_the_eras_compensating_turn_is_undone() -> None:
    """A view a guest turns a quarter, into a window that is landscape already.

    In the guest's day UIScreen answered 320x480 to everyone, UIKit turned the
    root controller's view, and the *window* stayed in portrait coordinates --
    so anything an app put straight into its window came out upright in a
    sideways world and had to turn itself. A guest's panel may do exactly
    that: load a 480x320 nib, move it to (160, 240) -- the centre of a portrait
    window -- and rotate it a quarter turn.

    A guest handed the landscape screen has a window that is already the right
    way round, so that turn is one too many. The panel came up on its side,
    filling the left 320 points of a 480-point window and running off the
    bottom; rotating 480x320 about (160, 240) gives exactly that rectangle.

    No orientation answer fixes it, which is why nothing here changes what the
    guest is told: reply Portrait and the app loads its 320x480 nib instead --
    upright and two-thirds cropped -- and reply Unknown and it takes the
    landscape branch without the turn but keeps the portrait centre. The turn
    and the centre have to be corrected together, and only this side knows the
    window they were meant for.

    Only a view that is exactly the window's size -- or exactly its transpose --
    and is being turned by a quarter: that is the shape of "this was meant to
    fill the screen", and the one case where the turn can only have been the
    era's compensation. A guest that turns something smaller is turning it
    because it wants to.

    The transposed half is OpenFeint's, and it is the same story told from the
    other end. Its approval screen may load a *portrait* nib -- a bundle does
    not always carry the landscape one -- and turn it a quarter to fill what in
    2010 was a portrait window. Measured in window coordinates its buttons came
    back transposed, 32x107 and 36x188, and the second had its middle at y=380
    in a window 320 tall, which clips: the panel could not be read and could
    not be dismissed. So the bounds are set to the window's alongside the turn
    coming off, because a view whose bounds are the transpose has no room to
    lay itself out in otherwise.

    And the receiver may be the view that already fills the window as well as
    the window itself. A guest's own panel may go straight into the window;
    OpenFeint's screen goes into the controller's view, which is the same
    rectangle and the same question.
    """
    print("\nthe era's compensating turn is undone")
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("a window-sized quarter turn is undone",
          "void unturnWindowOverlay(UIWindow* win, UIView* v, int depth, int told = 0) {" in src,
          True)
    fn = src[src.index("void unturnWindowOverlay(UIWindow* win, UIView* v, int depth, int told = 0) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...only a quarter, and only at the window's own size or its transpose, which is the core's to say",
          (re.sub(r"\s+", " ", fn).count(
              "const OverlayTurn turn = overlayTurnInItsWindow(t.a, t.b, t.c, t.d, have.width, "
              "have.height, want.width, want.height, gl, told);"),
           "const CGSize want = win.bounds.size;" in fn,
           "const CGSize have = v.bounds.size;" in fn,
           "if (turn != kOverlayTurnKept) {" in fn,
           "const bool transposed = turn == kOverlayTurnTransposed;" in fn),
          (1, True, True, True, True))
    # The decision itself. Only in a window that is landscape already: a
    # library's approval screen, put up during the launch, goes into the
    # upright window its turn was written for -- 480x320 turned in 320x480.
    # Before, that was "transposed": undone, then turned again by the settle,
    # and its pages came out 640x160.
    quarter = "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0"
    asked = [
        # A landscape window: the panel with its bounds, either quarter; one
        # that has been through a turn and back; and the portrait nib.
        f"{quarter}/480x320@480x320",
        "0,-1,1,0,0,0/480x320@480x320",
        f"{quarter}/480x320@479.99999999999994x319.99999999999994",
        f"{quarter}/320x480@480x320",
        "0,1,-1,0,0,0/768x1024@1024x768",
        # A GL view: undone with the window's bounds, kept at the transpose.
        f"{quarter}/480x320@480x320/gl",
        f"{quarter}/320x480@480x320/gl",
        # A window still upright, which the turn was written for.
        f"{quarter}/480x320@320x480",
        f"{quarter}/320x480@320x480",
        "0,1,-1,0,0,0/1024x768@768x1024",
        f"{quarter}/480x320@320x480/gl",
        # A square window, no turn, a slant, a half turn, a size of its own.
        f"{quarter}/480x480@480x480",
        "1,0,0,1,0,0/480x320@480x320",
        "0.7071,0.7071,-0.7071,0.7071,0,0/480x320@480x320",
        "-1,0,0,-1,0,0/480x320@480x320",
        f"{quarter}/300x200@480x320",
    ]
    r = subprocess.run([str(M32RUN), "--overlay-turn", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and only in a window that is landscape already; one still upright keeps the turn for the settle",
          [got.get(a) for a in asked],
          ["fills", "fills", "fills", "transposed", "transposed", "fills", "kept"]
          + ["kept"] * 9)
    # Into a view that fills the window, only the turn the told landscape asks
    # for: a picture book's page is turned back from it there, and was levelled
    # and lay on its side.
    back = "0,-1,1,0,0,0/768x1024@1024x768"
    inside = [f"3:{back}", f"4:{back}", f"3:{quarter}/480x320@480x320", f"4:{quarter}/480x320@480x320", back]
    r = subprocess.run([str(M32RUN), "--overlay-turn", *inside], capture_output=True, text=True, timeout=30)
    check("...and in a view that fills the window only the way round the landscape asks",
          [line.split("\t")[1] for line in r.stdout.splitlines()],
          ["kept", "transposed", "fills", "kept", "transposed"])
    check("...which is asked of a view that goes into another, and not of one that goes into the window",
          "into == (UIWindow*)receiver ? 0 : hostInterfaceOrientation());" in src, True)
    # Compared to half a point: a window turned and turned back measures
    # 479.99999999999994 by 319.99999999999994, and a 480x320 panel the guest
    # turned itself was left on its side.
    check("...measured to half a point, the receiver as well",
          ("CGSizeEqualToSize(v.bounds.size, want)" in src,
           "fabs(v.bounds.size.width - w.bounds.size.width) < 0.5 &&" in src),
          (False, True))
    # A transposed view is given the window's box, because the turn coming off
    # leaves it 320 wide in a 480-wide window otherwise.
    check("...and a transposed one is given the window's bounds",
          "if (transposed) v.bounds = CGRectMake(0, 0, want.width, want.height);"
          in src, True)
    check("...with the centre corrected alongside it",
          "v.center = CGPointMake(CGRectGetMidX(win.bounds), CGRectGetMidY(win.bounds));"
          in src, True)
    # Only for a guest that was handed the landscape screen; a guest that turns
    # its own world is turning it for a reason.
    check("...only where the guest was handed a landscape screen",
          'if (screenFollowsOrientation() && strncmp(sel_name, "addSubview", 10) == 0) {'
          in src, True)
    # Into a window of the guest's own, or into the view that already fills one
    # -- and nothing smaller, which is a part of the guest's own layout.
    check("...and only into a window of the guest's own",
          "std::find(guest_windows_.begin(), guest_windows_.end(),\n"
          "                          (void*)receiver) != guest_windows_.end()) {" in src,
          True)
    check("...or the view that already fills one, at its size to half a point",
          "fabs(v.bounds.size.height - w.bounds.size.height) < 0.5) {" in src
          and "UIWindow* w = v.window;" in src, True)


@tier("anywhere")
def check_the_camera_frame_outlives_its_callback() -> None:
    """A delegate of this era does not read the frame where it is given it.

    GPUImage takes a semaphore, CFRetains the sample buffer, hands it to a
    queue of its own and reads it there. The block runs after the delegate has
    returned, and the frame used to be let go at the end of the delegate: by
    the time the block ran, CMSampleBufferGetImageBuffer answered 0, the upload
    was handed nothing, GPUImage's own NSAssert fired and the thread carrying
    the frame died. The app rebuilt its whole camera and did it again, once
    every two minutes.

    Two facts hold it up. The frame is reference-counted now, with the delivery
    holding one reference across the callback and the guest's own CFRetain
    holding another -- and the tokens are guest addresses rather than handles,
    so CFRetain had to be taught about them or it would go on doing nothing.

    And the upload itself. CoreVideo's OpenGL ES texture cache attaches to an
    EAGLContext, and this side's ES 2.0 is Metal underneath, so the cache would
    be built on a context nothing draws through -- which is what
    CVOpenGLESTextureCacheCreateTextureFromImage's error every frame was
    saying. The family is weak-imported, which is the app asking whether the
    system has it, and the answer here is honestly no: bound to null, GPUImage
    takes the CPU path -- CVPixelBufferLockBaseAddress and glTexImage2D, which
    this host answers whole.
    """
    print("\na camera frame outlives its callback")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    cg = read_source("core/src/bridge/cg_bridge.mm")
    img = read_source("core/src/image.cpp")

    check("the frame is counted rather than let go at the end of the call",
          "int camera_frame_refs_ = 0;" in hdr
          and "camera_frame_refs_ = 1;" in src
          and "bool ObjCBridge::cameraTokenRef(uint32_t token, bool retain) {" in src,
          True)
    check("...and the delivery drops only its own reference",
          "cameraTokenRef(camera_sample_token_, false);" in src, True)
    check("...and CFRetain knows what the camera's tokens are",
          'if (objc.cameraTokenRef(word, true)) return true;' in cg,
          True)
    # And how fast they arrive. Thirty is a phone's rate and is not always the
    # right one here: what consumes these frames is interpreted guest code, and
    # a guest may hand its analysis a frame *id* and look the address up later
    # -- so a producer far enough ahead of it looks the frame up after it has
    # been recycled ("Cannot find frame with id N", once a frame). At eight that
    # stops happening.
    check("the stand-in camera's rate can be set",
          'getenv("IOS32_FAKECAMERAFPS")' in src
          and "return n >= 1.0 && n <= 120.0 ? n : 30.0;" in src, True)
    # The other half: the path the guest takes at all.
    check("a weak import this host does not have is answered as absent",
          'name.compare(0, 23, "_CVOpenGLESTextureCache") == 0' in img
          and "(b.flags & kBindWeakImport) &&" in img, True)
    check("...and only where the import is weak",
          "// Only where the image says the import is weak. A strong import bound"
          in img, True)
    check("...and it is counted, because it changes which path the guest takes",
          "uint32_t absentBinds() const { return absent_; }"
          in read_source("core/include/ios32/image.h"), True)
    # And the upload trace can read what that path uploads. It could not: the
    # texel size table had no GL_BGRA, so every camera frame reported "0 of the
    # first 0 bytes non-zero" and printed no pixels -- which reads exactly like
    # an upload carrying nothing, and is what made a black picture on the phone
    # impossible to tell from a frame that never arrived.
    check("...and the upload trace knows the camera's own format",
          "case GL_BGRA_EXT: return 4;"
          in read_source("core/src/bridge/gles_bridge.mm"), True)


_FAKE_CAMERA_MOVIE_DRIVER = r"""// Written by tests/checks/objc_guest.py,
// check_a_fake_camera_movie_is_cancelled_through_its_reader: the bridge's
// opening and closing of the movie IOS32_FAKECAMERA names, cut out of
// core/src/bridge/objc_bridge/camera_windows_register.mm as they stand, over a
// stand-in for the members they use, on this Mac's AVFoundation, with a short
// movie the driver writes first.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

struct ObjCBridge {
    void* fake_camera_reader_ = nullptr;
    void* fake_camera_movie_reader_ = nullptr;
    void* fake_camera_asset_ = nullptr;
    uint32_t fake_camera_reader_format_ = 0;
    uint32_t fakeCameraFormat() const { return kCVPixelFormatType_32BGRA; }
    void openFakeCameraMovie();
    void closeFakeCameraMovie();
};

//@@CUT@@

// Eight frames of 64x48 in a QuickTime movie of JPEG frames.
static bool writeMovie(NSURL* url) {
    NSError* err = nil;
    AVAssetWriter* w = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&err];
    if (!w) return false;
    AVAssetWriterInput* in = [AVAssetWriterInput
        assetWriterInputWithMediaType:AVMediaTypeVideo
                       outputSettings:@{AVVideoCodecKey : AVVideoCodecTypeJPEG, AVVideoWidthKey : @64,
                                        AVVideoHeightKey : @48}];
    AVAssetWriterInputPixelBufferAdaptor* pixels = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:in
                                   sourcePixelBufferAttributes:@{
                                       (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)
                                   }];
    [w addInput:in];
    if (![w startWriting]) return false;
    [w startSessionAtSourceTime:kCMTimeZero];
    for (int i = 0; i < 8; ++i) {
        while (!in.readyForMoreMediaData) [NSThread sleepForTimeInterval:0.01];
        CVPixelBufferRef px = nullptr;
        CVPixelBufferCreate(nullptr, 64, 48, kCVPixelFormatType_32BGRA, nullptr, &px);
        CVPixelBufferLockBaseAddress(px, 0);
        memset(CVPixelBufferGetBaseAddress(px), i * 30, CVPixelBufferGetDataSize(px));
        CVPixelBufferUnlockBaseAddress(px, 0);
        [pixels appendPixelBuffer:px withPresentationTime:CMTimeMake(i, 30)];
        CVPixelBufferRelease(px);
    }
    [in markAsFinished];
    __block bool done = false;
    [w finishWritingWithCompletionHandler:^{ done = true; }];
    while (!done) [NSThread sleepForTimeInterval:0.01];
    return w.status == AVAssetWriterStatusCompleted;
}

int main(int argc, char** argv) {
    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithPath:@(argv[1])];
        printf("movie written: %s\n", writeMovie(url) ? "yes" : "no");
        setenv("IOS32_FAKECAMERA", argv[1], 1);
        ObjCBridge b;
        // Opened under a pool of its own, which is gone before the first frame
        // is asked for, as the timer's queue drains its own.
        @autoreleasepool {
            b.openFakeCameraMovie();
        }
        AVAssetReaderTrackOutput* out = [(AVAssetReaderTrackOutput*)b.fake_camera_reader_ retain];
        AVAssetReader* kept = [(AVAssetReader*)b.fake_camera_movie_reader_ retain];
        printf("opened: %s\n", out && kept ? "yes" : "no");
        @try {
            CMSampleBufferRef first = [out copyNextSampleBuffer];
            printf("a frame after the pool it was opened in: %s\n", first ? "yes" : "no");
            if (first) CFRelease(first);
        } @catch (NSException* e) {
            printf("a frame after the pool it was opened in: raised %s\n", e.name.UTF8String);
        }
        @try {
            b.closeFakeCameraMovie();
            printf("closed: %s\n", !b.fake_camera_reader_ && !b.fake_camera_movie_reader_ ? "yes" : "no");
        } @catch (NSException* e) {
            printf("closed: raised %s\n", e.name.UTF8String);
        }
        printf("the reader after the close: %s\n",
               kept.status == AVAssetReaderStatusCancelled ? "cancelled" : "not cancelled");
        @try {
            CMSampleBufferRef after = [out copyNextSampleBuffer];
            printf("a frame after the close: %s\n", after ? "yes" : "no");
            if (after) CFRelease(after);
        } @catch (NSException* e) {
            printf("a frame after the close: raised %s\n", e.name.UTF8String);
        }
    }
    return 0;
}
"""


@tier("mac")
def check_a_fake_camera_movie_is_cancelled_through_its_reader() -> None:
    """The movie IOS32_FAKECAMERA names is cancelled through the reader kept as it was opened.

    When the stand-in camera's movie is closed -- at its end, to loop, or to
    decode to another format -- its reader is cancelled. The close used to
    ask the track output for its reader by a key no header has
    (-valueForKey:@"assetReader"), and the bridge kept only the output. On
    this Mac's AVFoundation (macOS 26.7, and Mac Catalyst's alike) the output
    has no such key, so that close raised NSUnknownKeyException; and it holds
    its reader only weakly, so with the pool the reader was made in gone the
    output raised at its next frame. The reader is kept as it is made now, and
    cancelled through that. Cut out as they stand and run here over a short
    movie the driver writes: a frame is read after the pool the movie was
    opened in is gone, and the close cancels the reader the bridge kept,
    after which the output gives no frame.
    """
    print("\na fake camera movie is cancelled through its reader")
    src = read_source("core/src/bridge/objc_bridge.mm")
    try:
        cut = "".join(src[src.index(head):src.index("\n}\n", src.index(head)) + 3]
                      for head in ("void ObjCBridge::openFakeCameraMovie() {",
                                   "void ObjCBridge::closeFakeCameraMovie() {"))
    except ValueError:
        check("the movie's opening and closing are where the cut looks for them", False, True)
        return
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "fake_camera_movie.mm"
        program.write_text(_FAKE_CAMERA_MOVIE_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "fake_camera_movie"
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-isysroot", sdk,
                                "-framework", "AVFoundation", "-framework", "CoreMedia",
                                "-framework", "CoreVideo", "-framework", "Foundation",
                                "-o", str(exe), str(program)], capture_output=True, text=True)
        check("the movie's opening and closing build on this Mac",
              built.stderr.strip()[-3000:] if built.returncode else "", "")
        if built.returncode:
            return
        env = {k: v for k, v in os.environ.items() if k != "IOS32_FAKECAMERA"}
        ran = subprocess.run([str(exe), str(Path(tmp) / "movie.mov")], capture_output=True, text=True,
                             timeout=120, env=env)
    said = dict(re.findall(r"^([^:\n]+): (.*)$", ran.stdout, re.M))
    check("...and run", (ran.returncode, said.get("movie written"), said.get("opened")), (0, "yes", "yes"))
    check("a frame is read after the pool the movie was opened in is gone",
          said.get("a frame after the pool it was opened in"), "yes")
    check("...and the close cancels the reader kept, and lets go of it and the output",
          (said.get("closed"), said.get("the reader after the close"), said.get("a frame after the close")),
          ("yes", "cancelled", "no"))


@tier("anywhere")
def check_the_default_camera_and_a_session_left_half_configured() -> None:
    """The third way to ask for a camera is answered, and a capture session
    the guest left half configured does not take the launcher down at the stop.

    A guest asked +defaultDeviceWithMediaType: for video, which on the
    simulator is nil; it made an input from the nil, got nil, and -addInput:
    of it raised between -beginConfiguration and -commitConfiguration. The
    session was noted at the guest's -startRunning (which raised too), and at
    the stop -stopRunning on a session still mid-configuration raised where
    nothing catches: std::terminate, twice in one crawl.
    """
    print("\nthe default camera, and a session left half configured")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "defaultDeviceWithMediaType:") == 0'):]
    arm = arm[:arm.index("`devices` is the same question")]
    check("the default device is the stand-in where the machine has none",
          ('receiver == (id)objc_getClass("AVCaptureDevice") && fakeCameraWanted()' in arm,
           "![AVCaptureDevice defaultDeviceWithMediaType:type]" in arm,
           "returnToGuest(interpreter, handleFor(fakeCameraDevice()));" in arm,
           '"defaultDeviceWithMediaType:",' in src),
          (True, True, True, True))
    stop = src[src.index("if (AVCaptureSession* s = [(AVCaptureSession*)namedRetained(&camera_session_) autorelease]) {"):]
    stop = stop[:stop.index("nameWeakly(&camera_session_, nullptr);")]
    check("the stop asks whether the session runs, inside a @try",
          ("@try {" in stop, "if (s.isRunning) [s stopRunning];" in stop,
           "@catch (NSException* e) {" in stop,
           "[(AVCaptureSession*)camera_session_ stopRunning]" not in src),
          (True, True, True, True))


@tier("anywhere")
def check_an_insertion_syncs_a_unitbuf_stream() -> None:
    """Every insertion into a unitbuf stream ends with its buffer synced,
    as ostream::sentry's destructor does.

    An engine's console set unitbuf on a streambuf of its own whose
    overflow() is wrong, and which on a device never filled. Unsynced here,
    it filled, overflow() moved pptr below the area, and the console wrote
    over the list beside it: four episodes of one series died at launch.
    """
    print("\nan insertion syncs a unitbuf stream")
    src = read_source("core/src/bridge/libc_bridge.mm")
    sync = src[src.index("auto unitbufSync = [&](uint32_t ios, uint32_t sb) -> bool {"):]
    sync = sync[:sync.index("\n    };\n")]
    # libstdc++'s inserter, the one after the helper (libc++'s has its own).
    ins = src[src.index("auto insert = [&](uint32_t self, const std::string& body) -> bool {",
                        src.index("auto unitbufSync = [&]")):]
    ins = ins[:ins.index("\n    };\n")]
    put = src[src.index('if (sym == "__ZNSo3putEc") {'):]
    put = put[:put.index("\n    }\n")]
    write = src[src.index('if (sym == "__ZNSo5writeEPKci") {'):]
    write = write[:write.index("\n    }\n")]
    check("unitbuf (1 << 13) syncs through the buffer's own sync, or fflush for a file",
          ("!(iosWord(ios, kIosFlags) & 0x2000))" in sync,
           "if (!sbVirtual(sb, kSlotSync, {}, &out)) return false;" in sync,
           "if (st->file) ::fflush(st->file);" in sync,
           "if (out == kEof) setState(ios, kBadBit);" in sync),
          (True, True, True, True))
    check("...after every formatted insertion, put and write",
          ("return unitbufSync(ios, sb);" in ins,
           "if (!unitbufSync(iosOf(self), sb)) return false;" in put,
           "if (!unitbufSync(iosOf(self), sb)) return false;" in write),
          (True, True, True))

@tier("anywhere")
def check_a_presented_view_leaves_its_superview() -> None:
    """A controller presented while its view is inside another view is
    taken out of that view first, as the era's modal transition did.

    Today's transition leaves the view where it is: the view tree put the
    presented controller below its presenter and the presentation above, and
    the responder chain ran round the two until the stack was gone.
    """
    print("\na presented view leaves its superview")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::freeForPresentation(void* vc_v) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the view comes out of its superview unless the controller is presented already",
          ("if (UIView* view = vc.viewIfLoaded; view.superview && !vc.presentingViewController) {" in fn,
           "[view removeFromSuperview];" in fn,
           src.count("freeForPresentation((void*)shown);") + src.count("freeForPresentation(shown);")),
          (True, True, 2))

@tier("anywhere")
def check_the_stop_cuts_guest_controllers_from_their_views() -> None:
    """Before the stop moves a view of the guest's windows, the view lets go
    of the guest controller it names.

    A controller that was the target of a thread of its own was let go of by
    that thread as the session ended, and was marked as deallocating before
    its refused -dealloc had cut the view's pointer. Clearing the window's
    root dismissed the sheet it was in, the sheet's content left its window,
    and -[UIViewController viewDidMoveToWindow:shouldAppearOrDisappear:] took
    a weak reference to it: the launcher ended in weak_register_no_lock.
    """
    print("\nthe stop cuts guest controllers from their views")
    src = read_source("core/src/bridge/objc_bridge/class_lookup_appearance_shutdown.mm")
    fn = src[src.index("void ObjCBridge::shutdown() {"):]
    cut = fn[fn.index("auto forgetGuestControllers = "):]
    cut = cut[:cut.index("\n    };\n")]
    check("the view's pointer is read as an ivar, and only a guest class's controller is cut",
          ('class_getInstanceVariable([UIView class], "_viewDelegate")' in fn,
           "id named = object_getIvar(v, view_delegate);" in cut,
           "isNativeObject((const void*)named)" in cut,
           "isSynthesisedClass((const void*)object_getClass(named))" in cut,
           "object_setIvar(v, view_delegate, nil);" in cut),
          (True,) * 5)
    # Whatever the controller's state: another thread can bring its count to
    # nothing between the question and the move.
    check("...of every one, deallocating or not, with no message sent to it",
          ("_isDeallocating" in cut, "deallocating(" in cut, "[named " in cut),
          (False, False, False))
    check("...through the whole tree, by UIView's own -subviews",
          "((NSArray* (*)(id, SEL))subviews_of)(v, @selector(subviews))" in cut, True)
    check("...before the adopted windows are hidden and their roots cleared",
          fn.index("controllers_cut += forgetGuestControllers((UIView*)w);")
          < fn.index('quietly("hiding", ^{ ((void (*)(id, SEL, BOOL))hide)((id)w,')
          < fn.index('quietly("root", ^{ ((void (*)(id, SEL, id))unroot)((id)w,'), True)
    stray = fn[fn.index("if (!ours(w)) continue;"):]
    check("...and before a window made outside adoptWindow is",
          stray.index('quietly("controllers", ^{ forgetGuestControllers(w); });')
          < stray.index('quietly("hiding"') < stray.index('quietly("root"'), True)
    sweep = fn[fn.index("std::function<void(UIView*)> sweep = [&](UIView* v) {"):]
    check("...and before a view of the guest's is taken out of a window not its own",
          sweep.index("forgetGuestControllers(sub);")
          < sweep.index("((void (*)(id, SEL))unparent)(sub, @selector(removeFromSuperview));"),
          True)

@tier("anywhere")
def check_a_navigation_bar_is_pushed_no_nil_item() -> None:
    """A push of no item onto a navigation bar is nothing.

    Today's UIKit keeps the nil in the bar's stack, and every later read of
    -items raises "object cannot be nil": the launcher's pass over the guest's
    bars read it from a Swift sweep with nothing to catch the raise.
    """
    print("\na navigation bar is pushed no nil item")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index('strcmp(sel_name, "pushNavigationItem:animated:") == 0) {'):]
    arm = arm[:arm.index("auto uikitReceiverFor")]
    head = src[src.rindex("if (", 0, src.index('strcmp(sel_name, "pushNavigationItem:animated:") == 0) {')):]
    check("only a nil item on a UINavigationBar is answered, with nothing",
          ("!cpu.r[2] &&" in head[:200],
           'objc_getClass("UINavigationBar")' in arm,
           "returnToGuest(interpreter, 0);" in arm,
           '"pushNavigationItem:animated:",' in src),
          (True, True, True, True))

@tier("mac")
def check_a_turned_gl_view_keeps_its_turn() -> None:
    """unturnWindowOverlay leaves a portrait GL view's quarter turn alone.

    A guest may turn its EAGLView a quarter and glRotatef every frame into the
    portrait drawable that gives it; with the turn undone the drawable was
    landscape and the game came up on its side.

    But a GL view whose bounds the guest swapped to the window's landscape
    shape has made UIKit's turn by hand, and draws a landscape world: Unity
    4.0's OrientView sets both. Kept, such a guest came up a quarter turn out
    in the landscape window. That turn comes off like a panel's.
    """
    print("\na turned GL view keeps its turn")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void unturnWindowOverlay(UIWindow* win, UIView* v, int depth, int told = 0) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("a CAMetalLayer or CAEAGLLayer view is known as one",
          ("const bool gl = (metal_layer && [v.layer isKindOfClass:metal_layer]) ||" in fn,
           "(eagl_layer && [v.layer isKindOfClass:eagl_layer]);" in fn),
          (True, True))
    check("...and keeps its turn only at the window's transpose, its inside never looked at",
          ("have.height, want.width, want.height, gl, told);" in fn,
           fn.index("if (turn != kOverlayTurnKept) {") < fn.index("if (gl) return;")
           < fn.index("for (UIView* sub in v.subviews)")),
          (True, True))
    r = subprocess.run([str(M32RUN), "--overlay-turn",
                        "0,1,-1,0,0,0/320x480@480x320/gl", "0,1,-1,0,0,0/480x320@480x320/gl",
                        "0,1,-1,0,0,0/320x480@480x320"],
                       capture_output=True, text=True, timeout=30)
    check("...kept at the transpose, undone with the window's bounds, where a panel's is undone at both",
          [line.split("\t")[1] for line in r.stdout.splitlines() if "\t" in line],
          ["kept", "fills", "transposed"])


@tier("mac")
def check_a_root_view_handed_over_turned_is_levelled() -> None:
    """A view turned by hand is levelled when its controller is given to a window.

    An engine's plugin turns the engine's GL view itself -- a quarter turn and
    the bounds swapped -- and never adds it to a window: it sends the window
    -setRootViewController: with the view's controller. A device's UIKit
    turned a root view outright, to that same turn. Today's fits the view's
    frame to the window through the turn left on it, and in a window that is
    landscape already the bounds came out upright: a 640x1136 drawable under
    a game drawing 1136x640.

    So the rule -addSubview: asks is asked of that send too, and before it is
    forwarded: after UIKit's fit the view is a GL view at the window's
    transpose, which the rule keeps.
    """
    print("\na root view handed over turned is levelled")
    src = read_source("core/src/bridge/objc_bridge.mm")
    pre = src[src.index("// See unturnWindowOverlay. addSubview: is the moment to ask, because"):]
    pre = pre[:pre.index("// A guest window's centre, in the space the guest is about to use it in.")]
    arm = pre[pre.index("// And a view that goes into a window as its root controller's"):] \
        if "// And a view that goes into a window as its root controller's" in pre else ""
    flat = re.sub(r"\s+", " ", arm)
    check("asked of -setRootViewController: on a guest's window, before the send is forwarded",
          ('strcmp(sel_name, "setRootViewController:") == 0 &&' in arm,
           "if (screenFollowsOrientation() && !root_left_turned && arg &&" in arm,
           "std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) != "
           "guest_windows_.end()) {" in flat,
           "#endif" in arm),
          (True, True, True, True))
    check("...of the view the controller has, loading none, and not one in that window already",
          ("UIView* const view = root.viewIfLoaded;" in arm,
           "if (!view || view.window == win) return;" in arm,
           "unturnWindowOverlay(win, view, 0);" in arm,
           ".view;" in arm or "[root view]" in arm),
          (True, True, True, False))
    check("...on the main thread",
          "if ([NSThread isMainThread]) { level(); } else { runOnMainThread(level); }" in flat, True)
    fn = src[src.index("void unturnWindowOverlay(UIWindow* win, UIView* v, int depth, int told = 0) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("...and says so each time it changes a view, by the controller's class and the view's",
          ("++g_overlay_turns_undone;" in fn,
           fn.index("if (turn != kOverlayTurnKept) {") < fn.index("++g_overlay_turns_undone;")
           < fn.index("static bool said = false;") if "++g_overlay_turns_undone;" in fn else False,
           "const unsigned before = g_overlay_turns_undone;" in arm,
           "if (g_overlay_turns_undone != before && said++ < 8)" in arm,
           "object_getClassName(root), object_getClassName(view)," in arm),
          (True, True, True, True, True))
    check("...with a switch that leaves the view as the guest turned it",
          ('getenv("IOS32_ROOT_HANDED_TURNED")' in arm,
           "`IOS32_ROOT_HANDED_TURNED=0`" in (ROOT / "docs/debugging.md").read_text()),
          (True, True))
    # What the rule says of the three shapes. A GL view turned a quarter with
    # the bounds swapped, in a 568x320 window, as it is handed over: levelled,
    # whether the quarter is exact or the float's. The same view after UIKit's
    # fit through that turn, 320x568: kept -- which is why the send is not
    # forwarded first.
    float_quarter = "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08,0,0"
    asked = ["0,1,-1,0,0,0/568x320@568x320/gl", f"{float_quarter}/568x320@568x320/gl",
             "0,1,-1,0,0,0/320x568@568x320/gl"]
    r = subprocess.run([str(M32RUN), "--overlay-turn", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...a GL view with the window's bounds is levelled as it goes in; fitted first, it would be kept",
          [got.get(a) for a in asked], ["fills", "fills", "kept"])


@tier("anywhere")
def check_a_wait_lays_out_the_guests_windows() -> None:
    """A guest that waits inside its launch callback gets its layout.

    A guest may make its window key and visible in
    -applicationDidFinishLaunching: and sleep there until its renderer is
    ready, which happens in -[EAGLView layoutSubviews]. UIKit lays out when the
    run loop comes round, which it never did.
    """
    print("\na wait lays out the guest's windows")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void ObjCBridge::pumpDuringGuestWait() {"):]
    body = body[:body.index("\n}\n")]
    lay = src[src.index("void ObjCBridge::layOutGuestWindows() {"):]
    lay = lay[:lay.index("\n}\n")]
    check("pumpDuringGuestWait lays out visible guest windows on the main thread",
          ("if (now - wait_turns_since_ >= 0.5) layOutGuestWindows();" in body,
           "[win layoutIfNeeded];" in lay, "laying_out_guest_windows_ = true;" in lay,
           "[NSThread isMainThread]" in lay),
          (True, True, True, True))
    # The half second is the session's: the turn count starts again at zero
    # with every session, and a static record of it read a second launch's
    # count as one that had not moved since the first. A guest's second launch
    # was laid out inside its launch callback, before its engine had a window,
    # and its first frame shut it down.
    header = read_source("core/include/ios32/objc_bridge.h")
    check("...after half a second of the session's own, not the process's",
          ("static uint64_t turns_seen" in body, "static double turns_since" in body,
           "uint64_t wait_turns_seen_ = UINT64_MAX;" in header,
           "double wait_turns_since_ = 0.0;" in header),
          (False, False, True, True))
    # And once the launch is over, before a timer the guest scheduled in its
    # launch callbacks can fire: a guest's second launch drew from its timer
    # before -[EAGLView layoutSubviews] had made its world. But after the
    # launcher has settled the windows, not inside the launch paths: there the
    # window was laid out unturned and then again turned, and another's engine,
    # started from -layoutSubviews, threw on the second start.
    launcher = read_source("ios32/LauncherModel.swift")
    boot = launcher[launcher.index("    private func settleTheLaunch(of app: Ios32AppEntry) {"):]
    boot = boot[:boot.index("\n    }\n")]
    runtime = read_source("core/host/guest_runtime.mm")
    check("...and the launcher lays them out after settling them, not the launch paths",
          (src.count("payOwedBecomeActive();\n            endLaunchCall(interpreter);"),
           "layOutGuestWindows();\n            endLaunchCall" in src,
           0 <= boot.find("GuestTransition.settleGuestWindows()")
             < boot.find("Ios32Runtime.layOutGuestWindows()"),
           "if (g_session) g_session->bridge->layOutGuestWindows();" in runtime),
          (2, False, True, True))


@tier("local")
def check_the_launch_draws_before_its_timers() -> None:
    """The settle after a launch draws the guest's windows as well as laying
    them out.

    On a device the launch's pass of the run loop ends with the commit: layout,
    then display, so a view's first -drawRect: comes before any timer the
    launch scheduled. A guest may start a thread in -viewDidLoad that sleeps
    until the end of that -drawRect: has set a flag, and a zero timer whose
    method sleeps on the main thread until the thread is done. A second launch
    of such a guest in a session had the timer 5 ms after the settle, before
    UIKit had displayed anything, and both slept for good.

    **m32run --firstdisplay** hands the walk a tree of layers of its own --
    there are no windows there -- and a delegate that writes down who was
    asked for a picture; the calls around it are read.
    """
    print("\nthe launch draws before its timers")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--firstdisplay"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --firstdisplay failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    at = out.find("the first picture of a layer tree")
    said = dict(re.findall(r"^  (\S.{0,28}?)\s\s+(\S.*)$", out[at:], re.M)) if at >= 0 else {}
    # Before: nothing displayed a layer until UIKit's own commit came round.
    check("no tree is nothing to draw", said.get("nothing to walk"), "0")
    check("every layer that owes a picture is displayed, a parent before its children",
          (said.get("displayed"), said.get("in the order")),
          ("6", "window first inner deep grows late"))
    check("...a layer its parent hung on it while drawing among them",
          "grows late" in said.get("in the order", ""), True)
    check("...and nothing hidden or under it, which goes on owing its picture",
          said.get("the hidden one still owes"), "1 1")
    check("...and what was drawn owes nothing more",
          said.get("the drawn ones still owe"), "0 0 0")
    check("the commit that follows finds nothing left to draw",
          (said.get("displayed the second time"), said.get("drawn the second time")),
          ("0", "nothing"))
    check("a layer shown later is the next walk's, with what is under it",
          (said.get("displayed once shown"), said.get("drawn once shown")),
          ("2", "hidden under"))
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void ObjCBridge::displayGuestWindows() {"):]
    body = body[:body.index("\n}\n")]
    check("the bridge walks each visible guest window's layers, on the main thread, once at a time",
          ("if (!win.hidden) displayLayersOwed((void*)win.layer);" in body,
           "if (![NSThread isMainThread] || laying_out_guest_windows_) return;" in body,
           "laying_out_guest_windows_ = true;" in body),
          (True, True, True))
    # After the layout, in the one call the launcher makes once it has settled
    # the windows -- and not from a wait, which lays out and stops there.
    runtime = read_source("core/host/guest_runtime.mm")
    call = runtime[runtime.index("+ (void)layOutGuestWindows {"):]
    call = call[:call.index("\n}\n")]
    wait = src[src.index("void ObjCBridge::pumpDuringGuestWait() {"):]
    wait = wait[:wait.index("\n}\n")]
    check("the launcher's call lays out and then draws; a wait only lays out",
          (0 <= call.find("bridge->layOutGuestWindows();")
             < call.find("bridge->displayGuestWindows();"),
           "displayGuestWindows" in wait),
          (True, False))
    launcher = read_source("ios32/LauncherModel.swift")
    settle = launcher[launcher.index("private func settleTheLaunch(of app: Ios32AppEntry) {"):]
    settle = settle[:settle.index("\n    }\n")]
    check("...made after the windows are settled, in the turn the launch was",
          0 <= settle.find("GuestTransition.settleGuestWindows()")
            < settle.find("Ios32Runtime.layOutGuestWindows()")
            < settle.find("DispatchQueue.main.asyncAfter("), True)


@tier("anywhere")
def check_the_guest_links_live_under_tmp_where_they_may() -> None:
    """The guest's short links go in a directory of the container's own under
    /var/tmp where a write there is allowed, before the container's root.

    A guest may build filenames in a 128-byte stack buffer; the simulator's
    170-byte container ran the path over the stream object beside it, whose
    pointer read back four characters of the container's UUID.

    And not under /tmp, where they were first. No path a device handed an app
    began "/tmp/", so a port of a Unix programme kept that prefix for itself:
    it rewrites a path that starts "/tmp/" to NSTemporaryDirectory() plus the
    rest. A guest that does it twice to one name had the path it was handed
    under /tmp/i32-xxxx/h/tmp come out with the prefix in it a second time;
    the open failed and the guest ended itself.
    """
    print("\nthe guest links live under /var/tmp where they may")
    src = read_source("core/src/bridge/objc_bridge.mm")
    root = src[src.index("NSString* guestLinkRoot() {"):]
    root = root[:root.index("\n}\n")]
    check("/var/tmp/i32-xxxx is asked first, named from the container, made 0700 and taken only if this user's",
          ('char name[] = "/var/tmp/i32-xxxx";' in root,
           "home.fileSystemRepresentation" in root,
           "@{NSFilePosixPermissions : @0700}" in root,
           "S_ISDIR(st.st_mode) && st.st_uid == ::getuid()" in root,
           root.index("if (shared_writable) return shared;") < root.index("if (root_writable) return home;")),
          (True, True, True, True, True))
    names = re.findall(r'char name\[\] = "([^"]*)";', root)
    parent = re.search(r'constexpr char kGuestLinkParent\[\] = "([^"]*)";', src)
    parent = parent.group(1) if parent else ""
    check("no path the guest is handed starts with /tmp/, which a port may keep for itself",
          (names, [n.startswith("/tmp/") or n.startswith("/private/") for n in names],
           parent),
          (["/var/tmp/i32-xxxx"], [False], "/var/tmp/"))
    check("...and the build refuses a parent that does, and the name is made in it",
          ('static_assert(__builtin_memcmp(kGuestLinkParent, "/tmp/", 5) != 0,' in src,
           bool(names) and bool(parent) and names[0].startswith(parent)
           and "/" not in names[0][len(parent):]),
          (True, True))
    # The whole of what the link is for: /var/tmp/i32-xxxx/h/X.app against the
    # 84 bytes of a device's container and the 198 of the tightest buffer.
    linked = len(names[0] + "/h/X.app") if names else 0
    check("...and the linked bundle is still shorter than a device's container was",
          (linked, linked < 84,
           "static_assert(kGuestLinkedBundle == 25 && kGuestLinkedBundle < 84 &&" in src),
          (25, True, True))


@tier("anywhere")
def check_the_owed_become_active_comes_with_the_launch() -> None:
    """A guest launched under an active host is told it became active straight
    after its launch callback, not whenever the main queue next drains.

    A device delivered applicationDidBecomeActive: in the same launch as
    didFinishLaunching, ahead of the first layout pass. Posted onto the main
    queue it could come after one: a guest may make an object in
    -applicationDidBecomeActive: and read it in -layoutSubviews, and its first
    layout read a null one.
    """
    print("\nthe owed didBecomeActive comes with the launch")
    src = read_source("core/src/bridge/objc_bridge.mm")
    obs = src[src.index("void ObjCBridge::observeAppLifecycle() {"):]
    obs = obs[:obs.index("void ObjCBridge::payOwedBecomeActive() {")]
    check("the lifecycle setup notes the debt rather than queueing the post",
          ("become_active_owed_ = UIApplication.sharedApplication.applicationState ==" in obs,
           "postNotificationName:UIApplicationDidBecomeActiveNotification" in obs),
          (True, False))
    calls = src.count("payOwedBecomeActive();")
    check("...and both launch paths pay it straight after the callback",
          ("sendLaunchCallback(from_nib);\n            payOwedBecomeActive();" in src,
           "showTheMainStoryboard(delegate, ^(UIWindow* w) {" in src
           and "});\n            });\n            payOwedBecomeActive();" in src,
           calls),
          (True, True, 2))


@tier("anywhere")
def check_the_delegate_hears_before_the_apps_own_observers() -> None:
    """The guest's delegate is told of a notification before any observer of the guest's.

    UIKit told the delegate and then posted. Here it is an observer of the bridge's that tells
    it, and the notification centre calls its observers in the order they came: registered as
    the launch began, it came after those of an application object's -init or a +load. And a
    memory warning and a change of the day were told to no delegate.
    """
    print("\nthe delegate hears before the app's own observers")
    src = read_source("core/src/bridge/objc_bridge.mm")
    observe = src[src.index("void ObjCBridge::observeAppLifecycle() {"):]
    observe = observe[:observe.index("\n}\n")]
    table = dict(re.findall(r'\{(UIApplication\w+Notification), "(\w+:)"\},', observe))
    phone = [line.split("\t") for line in
             (ROOT / "tests/data/device_application_order_iphone5_ios9.txt").read_text().splitlines()
             if not line.startswith("#")]
    heard = [tuple(re.match(r"(delegate|notification) (\w+:?)", one).groups()) for _, told in phone for one in told.split("; ")]
    pairs = [(heard[k][1], heard[k + 1][1]) for k in range(0, len(heard), 2)]
    check("an iPhone 5 tells the delegate and then the observers, at the launch, short of memory, left and back",
          {(a[0], b[0]) for a, b in zip(heard[::2], heard[1::2])}, {("delegate", "notification")})
    lifecycle = {note: sel for sel, note in pairs if "StatusBar" not in note and "FinishLaunching" not in note}
    check("each of them is told here", {note: table.get(note) for note in lifecycle}, lifecycle)
    check("...and that the day changed", table.get("UIApplicationSignificantTimeChangeNotification"),
          "applicationSignificantTimeChange:")
    bind = read_source("core/src/bridge/objc_bridge/bind_classes.mm")
    bind = bind[bind.index("int ObjCBridge::bindClasses() {"):]
    launch = read_source("core/host/guest_runtime.mm")
    check("the bridge listens from the binding of the classes on, before any code of the guest's runs",
          (src.count("    observeAppLifecycle();"), "    observeAppLifecycle();" in bind[:bind.index("\n}\n")],
           launch.index("s->bridge->bindClasses();") < launch.index("s->bridge->setInitialisersRunning(true);")),
          (1, True, True))
    check("...and tells nobody before the launch",
          "if (shut_down_ || died_ || !launched_ || !launched_delegate_) return;" in observe, True)


@tier("anywhere")
def check_a_main_thread_condition_wait_serves_the_workers() -> None:
    """A main-thread NSCondition wait runs the UI sends guest threads hand it.

    A guest's -applicationWillTerminate: may wait on its game thread, whose
    last UI send waited for the main thread.
    """
    print("\na main thread condition wait serves the workers")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("bool ObjCBridge::waitGuestCondition(void* receiver_ptr, const char* sel,"):]
    body = body[:body.index("\n}\n")]
    serve = src[src.index("bool ObjCBridge::waitOnMainServingHops(void* receiver_ptr, const char* sel,"):]
    serve = serve[:serve.index("\n}\n")]
    check("a lock, a condition lock, an operation and a queue's operations waited for on the main thread serve the hops too",
          (serve.count("runPendingMainHops();"), "if (main && waitOnMainServingHops(receiver_ptr, sel, storage)) return true;" in src),
          (5, True))
    check("the main thread waits in short passes and runs the main hops between them",
          ("if (pthread_main_np()) return false;" in body,
           "const CFTimeInterval longest = main ? 0.01 : 0.5;" in body,
           "if (main) runPendingMainHops();" in body),
          (False, True, True))


@tier("anywhere")
def check_uiapplicationmain_makes_the_guest_bundle() -> None:
    """UIApplicationMain makes the guest's bundle before it reads it.

    The bundle is made on first use. A main() that asks nothing of +mainBundle
    reached here with none, so its nil delegate name skipped the main nib.
    """
    print("\nUIApplicationMain makes the guest bundle")
    src = read_source("core/src/bridge/objc_bridge.mm")
    uam = src[src.index('if (sym == "_UIApplicationMain") {'):]
    check("the bundle is made before the nil-name path reads it",
          ("guestBundle();" in uam,
           uam.index("guestBundle();") < uam.index("if (want.empty() && guest_bundle_) {")),
          (True, True))
    readers = ("void* ObjCBridge::guestUserAgent() {", "NSString* ObjCBridge::guestLproj() {",
               "NSString* ObjCBridge::guestResource(", "NSString* ObjCBridge::guestLocalizedString(",
               "bool ObjCBridge::guestClaimsURL(", "bool ObjCBridge::openURLInsideTheGuest(")
    made = []
    for r in readers:
        body = src[src.index(r):]
        body = body[:body.index("\n}\n")]
        made.append("(NSBundle*)guestBundle();" in body and "(NSBundle*)guest_bundle_;" not in body)
    check("the bundle's readers make it rather than read the field", tuple(made),
          (True,) * len(readers))


@tier("anywhere")
def check_the_turn_reads_the_window_to_half_a_point() -> None:
    """A view in a holder the window's size to half a point is the window's content.

    A window read 479.99999999999994 tall after a turn and back, its
    UIDropShadowView 480, and the exact comparison left the view unturned.
    """
    print("\nthe turn reads the window to half a point")
    src = read_source("core/src/bridge/objc_bridge.mm")
    arm = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    arm = arm[:arm.index("void ObjCBridge::noteRegistration(")]
    check("the holder is compared with the window within 0.5 points",
          ("return fabs(a.width - b.width) < 0.5 && fabs(a.height - b.height) < 0.5;" in arm,
           "aboutTheWindow(holder.bounds.size, view.window.bounds.size)" in arm,
           "CGSizeEqualToSize(holder.bounds.size, view.window.bounds.size)" in arm),
          (True, True, False))


@tier("local")
def check_a_host_without_an_accelerometer_reads_level() -> None:
    """A guest's UIAccelerometer delegate is sent level readings where there are none.

    The simulator has no accelerometer, so UIAccelerometer sends nothing, and an
    app that waits for its first reading waits for ever: one whose -update
    draws nothing until -accelerometer:didAccelerate: has arrived was a black
    screen with its timer running.

    A reading's time is good for the interval since the one before, and a
    guest that starts its last reading's time at zero takes the first interval
    to be the whole clock. Stamped with the host's uptime, that was days: a
    guest that steps a filter once for every thirty milliseconds of the
    interval spent a minute and more in it, interpreted, before its first
    frame, and longer the longer the host had been up. The readings' clock
    starts with the session's readings instead, at one second.

    m32run --levelclock asks the rule for three readings on a host ten days
    up, as the guest's delegate reads them; IOS32_LEVEL_CLOCK=0 is the host's
    uptime again.
    """
    print("\na host without an accelerometer reads level")
    src = read_source("core/src/bridge/objc_bridge.mm")
    want = src[src.index("bool ObjCBridge::levelAccelerometerWanted() {"):]
    want = want[:want.index("\n}\n")]
    check("wanted where CoreMotion has no accelerometer, or by IOS32_LEVELACCEL",
          ('getenv("IOS32_LEVELACCEL")' in want,
           'sel_registerName("isAccelerometerAvailable")' in want,
           "return has ? 0 : 1;" in want),
          (True, True, True))
    lvl = src[src.index("static id levelAcceleration() {"):]
    lvl = lvl[:lvl.index("\n}\n")]
    check("...a UIAcceleration of a phone lying face up, or of what IOS32_LEVELACCEL says",
          ('objc_getClass("UIAcceleration")' in lvl,
           'ObjCBridge::levelReading(getenv("IOS32_LEVELACCEL"))' in lvl,
           "const double x = g[0], y = g[1], z = g[2];" in lvl,
           *(f'sel_registerName("{a}"), imp_implementationWithBlock(^double(id) {{ return {a}; }})' in lvl
             for a in "xyz")),
          (True,) * 6)
    start = src[src.index("void ObjCBridge::startLevelAccelerometer() {"):]
    start = start[:start.index("\n}\n")]
    check("...sent on the main queue at the guest's interval from a second on, stopping without a delegate",
          ("dispatch_get_main_queue()" in start,
           'sel_registerName("updateInterval")' in start,
           "self_->stopLevelAccelerometer();" in start,
           "dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)," in start,
           '((void (*)(id, SEL, id, id))objc_msgSend)(del, said, acc, levelAcceleration());' in start),
          (True, True, True, True, True))
    check("...started when a guest names UIAccelerometer's delegate, stopped at teardown",
          ('if (strcmp(sel_name, "setDelegate:") == 0 && levelAccelerometerWanted())\n'
           "                        startLevelAccelerometer();" in src,
           "    stopFakeCamera();\n    // And its accelerometer, for the same reason.\n"
           "    stopLevelAccelerometer();" in src),
          (True, True))

    rule = src[src.index("double ObjCBridge::levelReadingTimestamp(double now, double started) {"):]
    rule = rule[:rule.index("\n}\n")]
    check("a reading's time counts from the session's first, from one second",
          ("constexpr double kFirst = 1.0;" in rule,
           "return uptime ? now : kFirst + (now - started);" in rule,
           'getenv("IOS32_LEVEL_CLOCK")' in rule),
          (True, True, True))
    check("...stamped as it is sent, and the reading answers that and not the host's uptime",
          ("g_level_reading_time.store(levelReadingTimestamp(now, self_->level_accel_started_)," in start,
           start.index("g_level_reading_time.store(")
           < start.index("objc_msgSend)(del, said, acc, levelAcceleration());"),
           "return g_level_reading_time.load(std::memory_order_relaxed);" in lvl,
           "systemUptime" in lvl),
          (True, True, True, False))
    check("...the clock started once a session, and the timer still paced by the host's uptime",
          ("if (level_accel_started_ == 0) level_accel_started_ = [NSProcessInfo processInfo].systemUptime;" in start,
           "const double now = [NSProcessInfo processInfo].systemUptime;\n"
           "        if (now - self_->level_accel_last_ < every - 0.002) return;" in start),
          (True, True))

    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a stand-in accelerometer reading's time, the host up ten days"

    readings: list[tuple[str, str]] = []

    def lines(env_changes: dict[str, str]) -> dict[str, int]:
        env = dict(os.environ)
        env.pop("IOS32_LEVEL_CLOCK", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--levelclock"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --levelclock failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find(title):]
        readings[:] = re.findall(r"^  told \[(.*)\]  reads (.*)$", out, re.M)
        return {k: int(v) for k, v in
                re.findall(r"^  (\S.{0,26}?)\s\s+(-?\d+) ms$", out, re.M)}

    on = lines({})
    off = lines({"IOS32_LEVEL_CLOCK": "0"})
    check("ten days up, a guest starting from zero reads its first interval as two seconds",
          on.get("first reading, from zero"), 2000)
    check("...and the readings after it by the time between them",
          (on.get("second, after the first"), on.get("third, after the second"),
           on.get("a minute after the third")),
          (250, 500, 60000))
    check("a reading is of a phone lying level, unless three numbers are asked for", readings,
          [("", "0 0 -1"), ("1", "0 0 -1"), ("1,0,0", "1 0 0"),
           ("-0.5,-0.75,0", "-0.5 -0.75 0"), ("1,0", "0 0 -1")])
    check("with IOS32_LEVEL_CLOCK=0 the first interval is the ten days",
          (off.get("first reading, from zero"), off.get("second, after the first"),
           off.get("third, after the second")),
          (864001000, 250, 500))


@tier("anywhere")
def check_the_bundle_link_is_inside_the_guests_home() -> None:
    """The guest's bundle is beside its Documents, as on a device.

    A Unity guest may find Documents as Application.dataPath less two
    components plus /Documents. With the bundle link beside the home rather
    than in it, that named nothing, and the first save threw.
    """
    print("\nthe bundle link is inside the guest's home")
    src = read_source("core/src/bridge/objc_bridge.mm")
    body = src[src.index("void ObjCBridge::setGuestBundlePath(const std::string& path) {"):]
    body = body[:body.index("\n}\n")]
    check("setGuestBundlePath makes its link in setGuestContainer's h",
          ('NSString* root = [guestLinkRoot() stringByAppendingPathComponent:@"h"];' in body,
           "if (![fm fileExistsAtPath:root isDirectory:&dir] || !dir) root = guestLinkRoot();" in body),
          (True, True))
    # And with the bundle's own extension, as a device's bundle had: an
    # engine names its directory from the executable's parent less its last
    # four characters, and a bare one-character name sent it past its buffer.
    check("...named with the bundle's own extension after its character",
          ("NSString* extension = real.pathExtension;" in body,
           "if (extension.length) name = [name stringByAppendingPathExtension:extension];" in body),
          (True, True))
    # Which the home's sweep of the last guest's .app links has to leave: it
    # took the short link out with them, and every app that opened its
    # resources by path stopped at its first one.
    home = src[src.index("std::string ObjCBridge::setGuestContainer("):]
    home = home[:home.index("\n}\n")]
    check("...and the sweep of the last guest's .app links leaves this guest's own",
          ("NSString* to = [fm destinationOfSymbolicLinkAtPath:stale error:nil];" in home,
           "if (own && [to isEqualToString:own]) continue;" in home),
          (True, True))


@tier("mac")
def check_a_scalar_ivar_is_set_and_read_by_key() -> None:
    """Key-value coding reaches a guest's scalar ivar, at the guest's width.

    A guest keeps each attribute of its behaviours in a float ivar and sets
    them with -setValue:forKey:, with no setter anywhere; another sets a BOOL
    whose property is read-only. A device finds the ivar (_key, _isKey, key,
    isKey, where +accessInstanceVariablesDirectly says yes) and writes
    -floatValue or -boolValue of the value. Here a guest's ivar is an opaque
    blob to the runtime, Foundation called the key undefined, and the bridge's
    own answer for an undefined key knew only the ivars that hold an object
    and was on only the classes that have one.

    The answer now knows c C s S i I l L q Q f d B, each at its width in the
    guest; nil is -setNilValueForKey:. A struct is set from an NSValue and read
    as one, as Foundation does with any but a union: a game's file names
    cocos2d's own ivars, a CGPoint among them, and the first of them ended its
    loading. **m32run --kvcscalars** sets and reads an image class's ivars by
    key from this side.
    """
    print("\na guest's scalar ivar is set and read by key")
    src = read_source("core/src/bridge/objc_bridge.mm")
    scalar = src[src.index("bool ObjCBridge::keyValueScalar(const std::string& type, uint32_t* bytes) {"):]
    scalar = scalar[:scalar.index("\n}\n")]
    check("the scalars and their widths in the guest: a long is a word",
          ("if (type.size() != 1) return false;" in scalar,
           "case 'c': case 'C': case 'B': n = 1; break;" in scalar,
           "case 's': case 'S': n = 2; break;" in scalar,
           "case 'i': case 'I': case 'l': case 'L': case 'f': n = 4; break;" in scalar,
           "case 'q': case 'Q': case 'd': n = 8; break;" in scalar),
          (True,) * 5)
    kind = src[src.index("char guestKeyKind(id self, NSString* key, Ivar* out, uint32_t* bytes) {"):]
    kind = kind[:kind.index("\n}\n")]
    check("an object's handle or a declared scalar, where the class lets its ivars be reached",
          ("char kind = b->holdsObject(iv) ? '@' : b->scalarIvar(iv, bytes);" in kind,
           "if (![object_getClass(self) accessInstanceVariablesDirectly]) return 0;" in kind),
          (True, True))
    kvc = src[src.index("void guestSetUndefinedKey(id self, SEL cmd, id value, NSString* key) {"):]
    kvc = kvc[:kvc.index("\n}\n")]
    check("nil is -setNilValueForKey:, and a value is asked as the ivar's type",
          ("[self setNilValueForKey:key];" in kvc,
           "case 'f': { const float v = [value floatValue]; memcpy(at, &v, 4); break; }" in kvc,
           "case 'B': { const uint8_t v = [value boolValue] ? 1 : 0; memcpy(at, &v, 1); break; }" in kvc,
           "case 'l': { const int32_t v = static_cast<int32_t>([value longValue]); memcpy(at, &v, 4); break; }" in kvc,
           "uint8_t* at = guestKeyBytes(self, iv, bytes);" in kvc),
          (True,) * 5)
    get = src[src.index("id guestUndefinedKey(id self, SEL cmd, NSString* key) {"):]
    get = get[:get.index("\n}\n")]
    check("read back as the number of that type",
          ("case 'f': { float v; memcpy(&v, at, 4); return [NSNumber numberWithFloat:v]; }" in get,
           "case 'c': { char v; memcpy(&v, at, 1); return [NSNumber numberWithChar:v]; }" in get),
          (True, True))
    mat = src[src.index("    // Key-value coding's last resort, for the ivars the runtime cannot read"):]
    mat = mat[:mat.index("addUndefinedKeyFallback((void*)cls);")]
    check("the answer is on a class that declared a scalar as well",
          "return a.object || keyValueScalar(a.type) || keyValueStruct(a.type);" in mat, True)
    add = src[src.index('if (sym == "_class_addIvar") {'):]
    add = add[:add.index("returnToGuest(interpreter, ok ? 1u : 0u);")]
    check("a long added at run time is opaque too, a word wide",
          'strchr("@#:*^lL", types[0]) != nullptr;' in add, True)
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--kvcscalars"],
                           capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --kvcscalars failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("a guest's scalar ivar, set and read by key"):]
    got = {label: want == was
           for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}
    check("each scalar is set by key into the guest's bytes and read back",
          (got.get("every key is set without a raise"),
           got.get("...into the guest's bytes at the guest's width"),
           got.get("...and read back by key"),
           got.get("nothing beside an ivar was written")),
          (True,) * 4)
    check("a float reads as a float, a BOOL under _isKey as its byte, a string sets a float",
          (got.get("a float ivar reads as a float"),
           got.get("a BOOL ivar under _isKey reads as its byte"),
           got.get("a string is asked its -floatValue")),
          (True,) * 3)
    check("nil raises as -setNilValueForKey: does and writes nothing",
          (got.get("nil raises NSInvalidArgumentException"),
           got.get("...and leaves the ivar as it was")),
          (True, True))
    check("a struct is set from a value and read as one, the frameworks' at the guest's width",
          (got.get("a CGPoint is set by key, as the guest's two floats"),
           got.get("...and read back as this side's"),
           got.get("a range is two words, NSNotFound the guest's"),
           got.get("a struct of the guest's own, a long long and a long in it"),
           got.get("nil for a struct raises too, and leaves it")),
          (True,) * 5)
    check("a value the guest made is a framework's too, and whole when it comes back",
          (got.get("a guest's value of a CGPoint is a point to a framework"),
           got.get("...and gives the guest its eight bytes back"),
           got.get("a value of two longs keeps both"),
           got.get("a value of two long longs keeps both")),
          (True,) * 4)
    check("a key with no ivar and a union are still undefined; an object still a handle",
          (got.get("a key with no ivar is still undefined"),
           got.get("a union is still undefined"),
           got.get("an object ivar still takes a handle"),
           got.get("...and the sentinels are still whole")),
          (True,) * 4)
    check("a class that answers NO to +accessInstanceVariablesDirectly is not reached",
          got.get("a class that says no to direct access is not reached"), True)
@tier("mac")
def check_a_controller_is_told_the_orientation_it_was_turned_from() -> None:
    """-didRotateFromInterfaceOrientation: is handed the orientation the
    controller was in before the turn, and
    -application:didChangeStatusBarOrientation: the status bar's.

    The bridge sends the era's rotation callbacks in UIKit's place, and it
    handed the new orientation to all of them. One engine's controller keeps
    the new orientation in -willRotate and, in -didRotate, makes its GL
    surface again only where the old one and the new differ in being a
    landscape: handed the new one twice it kept the upright surface it made
    at launch and drew a landscape picture across it, the left two thirds on
    the screen. A controller of the era began portrait, so one never turned
    is turned from portrait.

    The answer is a function in the core, asked through **m32run
    --turned-from**; where it is used is read, because the host has no UIKit
    to turn.
    """
    print("\na controller is told the orientation it was turned from")
    asked = ["-/3", "-/4", "-/2", "3/4", "4/3", "1/3", "2/4", "0/3", "7/4"]
    r = subprocess.run([str(M32RUN), "--turned-from", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    # Before: the orientation turned to, 3 for the first of these.
    check("a controller never turned is turned from portrait, and one turned before from where it was",
          [got.get(a) for a in asked], ["1", "1", "1", "3", "4", "1", "2", "1", "1"])
    env = dict(os.environ, IOS32_TURNED_FROM="0")
    r = subprocess.run([str(M32RUN), "--turned-from", "-/3", "3/4"],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_TURNED_FROM=0 hands the new orientation, as before",
          [got.get(a) for a in ("-/3", "3/4")], ["3", "4"])
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    fn = fn[:fn.index("\nvoid ObjCBridge::noteRegistration(")]
    read = fn.find("const auto turned = self_->rotation_accepted_.find((const void*)vc);")
    check("the controller's last orientation is read before the new one is written over it",
          (read >= 0,
           "orientationTurnedFrom(turned_before, turned_before ? turned->second : 0, want);" in fn,
           read < fn.index("self_->rotation_accepted_[(const void*)vc] = want;")),
          (True, True, True))
    check("...and that is what -didRotateFromInterfaceOrientation: is handed, not the new one",
          ("done(vc, @selector(didRotateFromInterfaceOrientation:), from);" in fn,
           "done(vc, @selector(didRotateFromInterfaceOrientation:), want);" in fn),
          (True, False))
    del_ = src[src.index("void ObjCBridge::tellDelegateWhichWayUp() {"):]
    del_ = del_[:del_.index("\n}\n")]
    check("the delegate's -application:didChangeStatusBarOrientation: is handed the bar's the same way",
          ("const long was = orientationTurnedFrom(false, 0, now);" in del_,
           "((void (*)(id, SEL, id, long))objc_msgSend)(del, did, app, was);" in del_,
           "objc_msgSend)(del, did, app, now);" in del_,
           # -willChange is still handed the new one.
           "((void (*)(id, SEL, id, long, double))objc_msgSend)(del, will, app,\n"
           "                                                                now, 0.0);" in del_),
          (True, True, False, True))


@tier("mac")
def check_a_view_the_guest_turned_itself_hears_no_rotation() -> None:
    """A controller whose view carries the guest's own quarter turn, and which
    the window of its day did not turn, is sent no rotation callbacks.

    A window of iPhone OS 3 to 5 turned one controller: its root, or the
    controller of the first controller-backed view put into it, and through
    that one what it presented and held. A library that adds its panel's view
    straight to the window as a second controller was never turned, so it
    turns the view itself. The bridge told every controller that accepted
    the orientation, and that panel's -willRotate framed its already turned
    view to the landscape screen: bounds transposed, centre moved, the panel
    shifted and cut and its button's touch area off its picture.

    Which controller is left alone is a function in the core, asked through
    **m32run --own-turn**; where it is asked is read.
    """
    print("\na view the guest turned itself hears no rotation")
    q, r, level = "0,1,-1,0", "0,-1,1,0", "1,0,0,1"
    asked = [
        # The library's panel: a quarter turn of either sign, unmarked,
        # straight in the window, and none of the controllers it turned.
        q + "/010000", r + "/010000",
        "-4.3711388286737929e-08,1,-1,-4.3711388286737929e-08/010000",
        # The same view as the window's root, as the first controller-backed
        # view, presented, and as a container's child.
        q + "/011000", q + "/010100", q + "/010010", q + "/010001",
        # The bridge's own turn, marked; a view inside something else.
        q + "/110000", q + "/000000",
        # A level second view in the window, as before; a half turn, a slant
        # and a scale are no quarter turn.
        level + "/010000", "-1,0,0,-1/010000",
        "-0.4480736255645752,0.89399665594100952,-0.89399665594100952,-0.4480736255645752/010000",
        "0.5,0,0,0.5/010000", "0,2,-2,0/010000",
        # The turn came off as the view went in: left like the first, whatever is
        # on the view now; but not the view of one the window turned, nor one in
        # another controller's.
        level + "/0100001", q + "/0100001",
        level + "/0110001", level + "/0101001", level + "/0100101", level + "/0100011", level + "/0000001",
    ]
    ran = subprocess.run([str(M32RUN), "--own-turn", *asked],
                         capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in ran.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such question, and every one of these was told.
    check("a second controller's view with the guest's quarter turn is left, and every other is told",
          [got.get(a) for a in asked], ["left"] * 3 + ["told"] * 11 + ["left"] * 2 + ["told"] * 5)
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {"):]
    fn = fn[:fn.index("\nvoid ObjCBridge::noteRegistration(")]
    at = fn.find("if (aSelfTurnedViewIsToldTheTurn(t.a, t.b, t.c, t.d, marked, undone, its_window != nil,")
    ask = fn[at:fn.index("NSLog(", at)] if at >= 0 else ""
    check("the question is put before anything is told or written down",
          (at >= 0,
           at < fn.index('NSLog(@"ios32: telling %s it is orientation %ld, which UIKit no longer "'),
           at < fn.index("self_->rotation_accepted_[(const void*)vc] = want;"),
           at < fn.index("turn(vc, @selector(willRotateToInterfaceOrientation:duration:), want, 0.0);"),
           # ...and after the controller has been asked, and found landscape.
           fn.index("if (want == UIInterfaceOrientationPortrait) return;") < at),
          (True, True, True, True, True))
    check("...of the view's transform and marks, where it lies, and the controllers its window turned",
          ('const bool marked = [[v.layer valueForKey:@"ios32EraTurned"] boolValue];' in fn,
           'const bool undone = [[v.layer valueForKey:@"ios32TurnUndone"] boolValue];' in fn,
           "its_window.rootViewController == outer, first == outer," in ask,
           "outer.presentingViewController != nil," in ask,
           "outer.parentViewController != nil))" in ask),
          (True, True, True, True, True))
    check("...the first of them the controller whose view went into the window first",
          "UIViewController* const first =\n"
          "                (UIViewController*)self_->firstControllerIn((void*)its_window);" in fn[:at], True)
    after = fn[at:at + 1200]
    check("...and a controller left alone is named in the log, once, and returns",
          ("is told nothing about \"\n                      @\"orientation %ld, as UIKit told it nothing\"," in after,
           after.index("NSLog(") < after.index("return;")),
          (True, True))


@tier("mac")
def check_a_presented_controller_with_no_way_up_stands_as_it_is() -> None:
    """A controller the guest presents whose orientations have none in common
    with the launcher's is shown as things are, and a presentation that never
    finishes does not hold the queue behind it.

    UIKit checks a presented controller's -supportedInterfaceOrientations
    against what the application's delegate allows and raises where there is
    nothing in common and -shouldAutorotate answers YES. On a device the
    delegate asked was the guest's own; here it is the launcher's, held to the
    way the whole guest is turned. A landscape game's start-up controller
    supports portrait alone on a phone under a delegate that allows portrait:
    the raise came out through its -presentModalViewController:, its launch
    callback ended there, and the dismissal that takes its splash down waited
    for good behind a presentation that answered -isBeingPresented for ever.

    The mark was first made in the hook on
    -presentViewController:animated:completion: alone, and the answer asked
    about the controller's own window or its presenting controller's. The
    guest sends the deprecated selector, which the bridge hands to UIKit's
    method of the same name, and a controller being presented has neither
    window yet: the raise came all the same. So the mark is one function,
    called from the msgSend arm for both selectors, from a send to super, from
    the modal queue and from the hook, and it keeps the presenter, whose
    window is asked about where the controller has none.

    Marked and asked, the controller was still raised for. The answer compared
    its mask, portrait alone, with -[UIApplication
    supportedInterfaceOrientationsForWindow:], which answered every way up
    but upside down; "it has a way up", and UIKit raised "no common
    orientation with the application" all the same. That method's answer is
    not what UIKit checks by. So the answer is made from what the
    presentation would need: the launcher never turns its scene for one screen
    of the guest's, and a marked controller whose mask leaves out the
    orientation the scene is in stands as it is.

    The two decisions are functions in the core, asked through **m32run
    --no-way-up** and **--modal-wait**; the rest is read, because the host has
    no UIKit to present with.
    """
    print("\na presented controller with no way up stands as it is")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hook = src[src.index("static dispatch_once_t present_once;"):]
    hook = hook[:hook.index("static dispatch_once_t no_turn_once;")]
    at = src.find("static void Ios32MarkGuestPresented(UIViewController* shown, "
                  "UIViewController* presenter,")
    mark = src[at:src.index("\n}\n", at)] if at >= 0 else ""
    check("a controller is marked by one function, with the controller it is presented on held weakly",
          ("[NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |" in mark,
           "if (presenter) [from addObject:presenter];" in mark,
           "objc_setAssociatedObject(shown, &kIos32GuestPresented, from," in mark),
          (True, True, True))
    check("...and nothing else sets the mark",
          len(re.findall(r"objc_setAssociatedObject\([^;]*&kIos32GuestPresented", src)), 1)
    check("...the hook marks a controller the guest presents before UIKit is asked to present it",
          ("Ios32MarkGuestPresented(shown, self," in hook,
           hook.index("bridge->guestOwnsController(shown)")
           < hook.find("Ios32MarkGuestPresented(shown, self,")
           < hook.index("((void (*)(id, SEL, id, BOOL, id))was)(self, sel, shown, animated,\n"
                        "                                                       done);\n"
                        "                // Not made yet")),
          (True, True))
    # The guest's own send does not reach UIKit through the hook for certain:
    # UIKit's -presentModalViewController:animated: is handed the deprecated
    # form as it is. So the arm that sees both forms marks, for either.
    arm = src[src.index(
        "        if (embedded_ && !super &&\n"
        "            (strcmp(sel_name, \"presentModalViewController:animated:\") == 0 ||\n"
        "             strcmp(sel_name, \"presentViewController:animated:completion:\") == 0)) {"):]
    arm = arm[:arm.index("// The one-argument openURL:, which is how an app of this age sends")]
    made = "Ios32MarkGuestPresented(vc, (UIViewController*)receiver, sel_name);"
    check("...the arm in msgSend marks one presented at once, for both selector forms",
          (made in arm,
           arm.index("freeForPresentation(shown);")
           < arm.index("} else {\n                    Ios32PresentFullScreen(vc);")
           < arm.find(made),
           # Not what goes up on the host's side: the share sheet, an alert
           # controller and the composers are UIKit's own and turn with it.
           arm.index("receiver = host;")
           < arm.index("} else {\n                    Ios32PresentFullScreen(vc);")),
          (True, True, True))
    at = arm.find("// And a guest's own override of either, going on to super's")
    over = arm[at:] if at >= 0 else ""
    check("...and one a guest's override hands on to super, for both forms",
          ("if (embedded_ && super && !stret &&" in over,
           'strcmp(sel_name, "presentModalViewController:animated:") == 0 ||' in over,
           'strcmp(sel_name, "presentViewController:animated:completion:") == 0)) {' in over,
           "Ios32MarkGuestPresented((UIViewController*)shown, (UIViewController*)receiver," in over),
          (True, True, True, True))
    change = src[src.index("void (^change)(void) = [[^{"):]
    change = change[:change.index("} copy] autorelease];")]
    check("...and the queue marks one that waited its turn, before it is made",
          ("Ios32MarkGuestPresented(shown, me," in change,
           change.index("Ios32PresentFullScreen(shown);")
           < change.find("Ios32MarkGuestPresented(shown, me,")
           < change.index("[from presentViewController:shown\n")),
          (True, True))
    check("...each mark said the first few times, with who made it",
          ("if (said.fetch_add(1, std::memory_order_relaxed) < 8) {" in mark,
           'NSLog(@"ios32: %s is marked as a presentation of the guest\'s on %s, by %s",' in mark),
          (True, True))
    turn = src[src.index("static dispatch_once_t no_turn_once;"):]
    turn = turn[:turn.index("\n    });\n")]
    check("...and UIViewController's own -shouldAutorotate answers NO for one that stands as it is",
          ("SEL sel = @selector(shouldAutorotate);" in turn,
           "if (Ios32StandsAsItIs(self)) return NO;" in turn,
           "return ((BOOL (*)(id, SEL))was)(self, sel);" in turn),
          (True, True, True))
    fn = src[src.index("static BOOL Ios32StandsAsItIs(UIViewController* vc) {"):]
    fn = fn[:fn.index("\n}\n")]
    # Before: the mask was compared with -[UIApplication
    # supportedInterfaceOrientationsForWindow:], which answered 0x1e for a
    # launcher held to landscape, and UIKit raised for the controller anyway.
    check("...which is a marked one whose orientations leave out the one its scene is in",
          ("if (!objc_getAssociatedObject(vc, &kIos32GuestPresented)) return NO;" in fn,
           "supportedInterfaceOrientationsForWindow:" in fn,
           "UIWindowScene* scene = window.windowScene;" in fn,
           "const long now = scene ? (long)scene.interfaceOrientation : 0;" in fn,
           "const UIInterfaceOrientationMask supported = vc.supportedInterfaceOrientations;" in fn,
           "stands = ios32::presentationHasNoWayUp(supported, now);" in fn,
           "return stands;" in fn),
          (True, False, True, True, True, True, True))
    # While UIKit is making the presentation the controller has no window and
    # no -presentingViewController, and that is when it asks.
    order = [fn.find(line) for line in (
        "UIWindow* window = vc.viewIfLoaded.window;",
        "window = vc.presentingViewController.viewIfLoaded.window;",
        "window = presenter.viewIfLoaded.window;",
        "window = bridge ? (UIWindow*)bridge->guestKeyWindow() : nil;",
        "UIWindowScene* scene = window.windowScene;",
        "if (!scene || one.activationState == UISceneActivationStateForegroundActive)")]
    check("...asked about the window of the controller it was marked as presented on, where it has none",
          ("UIViewController* presenter = from.anyObject;" in fn,
           min(order) >= 0 and order == sorted(order),
           fn.count("if (!window) {")),
          (True, True, 3))
    at = src.find("void* ObjCBridge::guestKeyWindow() {")
    key = src[at:src.index("\n}\n", at)] if at >= 0 else ""
    check("...and then about the guest's key window, which is the one -keyWindow is answered with",
          ("if (guest_windows_.empty()) return nullptr;" in key,
           "key_window_ &&" in key, "return key;" in key,
           "void* key = guestKeyWindow();\n        cpu.r[0] = handleFor(key);" in src),
          (True, True, True, True))
    check("...and both answers are said the first few times, with the mask, the orientation and whose scene it is",
          ('@"shown as things are and answers NO to -shouldAutorotate",' in fn,
           '@"-shouldAutorotate is left alone",' in fn,
           fn.count("object_getClassName(vc), (unsigned long)supported, now, whose);"),
           "if (stands && said_stands.fetch_add(1, std::memory_order_relaxed) < 8) {" in fn,
           "} else if (!stands && said_turns.fetch_add(1, std::memory_order_relaxed) < 8) {" in fn),
          (True, True, 2, True, True))
    # A guest's -supportedInterfaceOrientations may ask -shouldAutorotate itself.
    check("...and is not asked again from inside its own question",
          "if (asking) return NO;" in fn
          and fn.index("if (asking) return NO;") < fn.index("vc.supportedInterfaceOrientations"),
          True)
    asked = [
        # Portrait alone in a scene that is either landscape; one landscape
        # in a scene that is the other; a controller that supports nothing;
        # and a scene in no orientation that has a name.
        "0x2/3", "0x2/4", "0x8/4", "0x10/3", "0/1", "0x1e/0", "0x1e/5",
        # Portrait alone in an upright scene; all but upside down, and both
        # landscapes, in a landscape one; each landscape in its own.
        "0x2/1", "0x1a/3", "0x1a/4", "0x18/3", "0x8/3", "0x10/4", "0x1e/2",
    ]
    r = subprocess.run([str(M32RUN), "--no-way-up", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("a mask that leaves out the orientation the scene is in stands, and one that has it is left alone",
          [got.get(a) for a in asked], ["stands"] * 7 + ["left alone"] * 7)
    drain = src[src.index("void drainModalQueue(UIViewController* me) {"):]
    drain = drain[:drain.index("\n}\n")]
    check("the head of a queue waits from when it began to, and no longer than the core says",
          ("g_modal_waits[key] = since = @(now);" in drain,
           "if (!modalTurnHasWaitedLongEnough(now - since.unsignedLongLongValue)) {" in drain,
           drain.index("if (!modalTurnHasWaitedLongEnough(") < drain.index("return;\n        }\n        NSLog(")
           < drain.index("[queue removeObjectAtIndex:0];"),
           drain.count("[g_modal_waits removeObjectForKey:key];")),
          (True, True, True, 2))
    check("...and a change that raises at its turn is caught, and the ones behind it go on",
          ("@try {\n        next();\n    } @catch (NSException* e) {" in drain,
           drain.index("} @catch (NSException* e) {")
           < drain.rindex("dispatch_async(dispatch_get_main_queue(), ^{ drainModalQueue(me); });")),
          (True, True))
    waits = ["0", "500", "3999", "4000", "60000"]
    r = subprocess.run([str(M32RUN), "--modal-wait", *waits],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("a transition's length waits, four seconds and more goes on",
          [got.get(a) for a in waits], ["waits", "waits", "waits", "goes on", "goes on"])


@tier("mac")
def check_a_portrait_modal_on_a_landscape_screen_is_stood_upright() -> None:
    """A presented controller that supports no landscape has its view shown at
    the guest's upright size, a quarter turn, in the middle of a landscape
    window.

    UIKit of the guest's day turned the interface to portrait for such a
    controller. The launcher's scene is turned once for the whole guest, so
    today's UIKit lays the view out the long side across: a portrait picture
    from a nib of 320x480, under a controller that refuses every orientation,
    showed its top 320 rows, and the buttons along its bottom edge lay below
    the screen. The view is turned inside the window
    in the scene's place. A view the guest turned itself is its own
    arrangement and is kept.

    The shape is a function in the core, asked through **m32run
    --portrait-modal**; the rest is read, because the host has no UIKit to
    present with.
    """
    print("\na portrait modal on a landscape screen is stood upright")
    level, q, r = "1,0,0,1,0,0", "0,1,-1,0,0,0", "0,-1,1,0,0,0"
    asked = [
        # The view as the presentation left it, in each landscape; on an
        # iPad; one the guest framed upright already; and a window that has
        # been through a turn and back.
        "4/1/" + level + "/480x320@480x320", "3/1/" + level + "/480x320@480x320",
        "3/1/" + level + "/1024x768@1024x768", "4/1/" + level + "/320x480@480x320",
        "4/1/" + level + "/480x319.99999999999994@480x320",
        # A controller that accepts a landscape; an upright interface; a
        # holder that is upright or square.
        "4/0/" + level + "/480x320@480x320", "1/1/" + level + "/480x320@480x320",
        "2/1/" + level + "/480x320@480x320", "4/1/" + level + "/320x480@320x480",
        "4/1/" + level + "/480x480@480x480",
        # A view the guest turned, moved or scaled itself, and one of a size
        # of its own.
        "4/1/" + q + "/320x480@480x320", "4/1/" + r + "/480x320@480x320",
        "4/1/1,0,0,1,0,-160/480x320@480x320", "4/1/0.5,0,0,0.5,0,0/480x320@480x320",
        "4/1/" + level + "/300x200@480x320",
    ]
    ran = subprocess.run([str(M32RUN), "--portrait-modal", *asked],
                         capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in ran.stdout.strip().splitlines() if "\t" in line}
    # Before: there was no such shape, and every one of these was left as
    # UIKit laid it out.
    check("a level view of a controller with no landscape is given the upright screen and a quarter turn",
          [got.get(a) for a in asked],
          ["320x480 +1", "320x480 -1", "768x1024 -1", "320x480 +1", "320x480 +1"] + ["kept"] * 10)
    env = dict(os.environ, IOS32_PORTRAIT_MODAL="0")
    ran = subprocess.run([str(M32RUN), "--portrait-modal", asked[0], asked[1]],
                         capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in ran.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_PORTRAIT_MODAL=0 keeps every view, as before",
          [got.get(a) for a in asked[:2]], ["kept", "kept"])
    src = read_source("core/src/bridge/objc_bridge.mm")
    settle = src[src.index("void ObjCBridge::settleGuestPresentation(void* presented) {"):]
    settle = settle[:settle.index("\n}\n")]
    check("every presentation of the guest's that is settled is looked at",
          "standAPortraitModalUpright(presented);" in settle, True)
    at = src.find("void ObjCBridge::standAPortraitModalUpright(void* presented) {")
    fn = src[at:src.index("\n}\n", at)] if at >= 0 else ""
    check("...after its transition, held weakly meanwhile, and only while it is still presented",
          ("objc_storeWeak(slot, shown);" in fn,
           "id vc = objc_loadWeak(weak.get());" in fn,
           "const bool waiting = !view.window || (c.isBeingPresented && *tries < 60);" in fn,
           "if (!c.presentingViewController) return;" in fn,
           "if (self_->shut_down_ || self_->died_) return;" in fn,
           "!embedded_ || !presented || deallocating(presented)" in fn),
          (True, True, True, True, True, True))
    # The shape is asked first with a yes for the controller, so a view that
    # would be kept anyway costs the guest no question.
    first = fn.find("if (!aPortraitModalOnALandscapeScreen(want, true, t.a, t.b, t.c, t.d, t.tx, t.ty,")
    check("the guest is asked nothing where the view's shape already says kept",
          0 <= first < fn.find("auto asks = (GuestBOOL (*)(id, SEL, long))objc_msgSend;"), True)
    era = fn[fn.find("if (before_6) {"):fn.find("} else if (Ios32StandsAsItIs(c)) {")]
    check("in a guest linked before iOS 6, a controller whose own method refuses both landscapes",
          ("const bool before_6 = guestLinkedSdkTold() < 6.0;" in fn,
           'self_->guestImplements((void*)vc, "shouldAutorotateToInterfaceOrientation:")' in era,
           "refuses = !asks(vc, sel, (long)UIInterfaceOrientationLandscapeRight) &&\n"
           "                          !asks(vc, sel, (long)UIInterfaceOrientationLandscapeLeft);" in era),
          (True, True, True))
    # A plain UIViewController holding a navigation controller's view that the
    # app turned a quarter itself: the picture book's settings, on their side.
    check("...or one with no method of its own, whose guest turned everything in its view for an upright screen",
          0 < era.find('guestImplements((void*)vc, "shouldAutorotateToInterfaceOrientation:")')
          < era.find("} else if (aViewIsLaidOutOnItsSide((__bridge void*)view, true)) {\n                refuses = true;"),
          True)
    later = fn[fn.find("} else if (Ios32StandsAsItIs(c)) {"):]
    check("...and from iOS 6, one that stands as it is and supports neither landscape",
          ("presentationHasNoWayUp(supported, UIInterfaceOrientationLandscapeRight) &&\n"
           "                      presentationHasNoWayUp(supported, UIInterfaceOrientationLandscapeLeft);"
           in later, True),
          (True, True))
    made = fn[fn.find("if (!to.turned) return;"):]
    check("the view is given the size, the turn and the holder's middle, and marked",
          ("view.bounds = CGRectMake(0, 0, to.width, to.height);" in made,
           "view.transform = CGAffineTransformMakeRotation(to.quarter * M_PI_2);" in made,
           "view.center = CGPointMake(CGRectGetMidX(holder.bounds), CGRectGetMidY(holder.bounds));" in made,
           '[view.layer setValue:@YES forKey:@"ios32PortraitModal"];' in made,
           "so its view is %@ and a quarter \"" in made),
          (True, True, True, True, True))
    # The scene is still never turned for one screen of the guest's.
    check("...and the scene is left as it is: nothing here asks for a geometry update",
          ("requestGeometryUpdate" in fn, "g_orientation_hook" in fn), (False, False))


@tier("mac")
def check_a_waited_presentation_keeps_the_windows_order() -> None:
    """A presentation that waited its turn leaves above it the views the guest
    added to its window meanwhile.

    -presentModalViewController: was done when it returned, so a view put into
    the window on the next line went in above the presented screen. A
    presentation queued behind a change under way is made a turn later and
    UIKit puts its container at the top. A guest that asks for its menu's
    controller while its logos are going down, as a score service adds its
    first-run question to the window in the same turn, had the controller's
    see-through view over the question taking every tap meant for it.

    Which views go back is one function in the core, asked through **m32run
    --later-views**; the recording and the reordering are read.
    """
    print("\na waited presentation keeps the window's order")
    src = read_source("core/src/bridge/objc_bridge.mm")
    i = src.index("// A modal change made while another is still under way.")
    change = src[src.index("void (^change)(void) = [[^{", i):]
    change = change[:change.index("} copy] autorelease];")]
    queue = src[i:src.index("void (^change)(void) = [[^{", i)]
    check("the windows' views are noted when a presentation is asked for, before it waits",
          "presenting ? windowsAsAsked(guest_windows_, me) : nullptr;" in queue, True)
    check("...and the later ones put back as the presentation completes",
          "completion:^{ laterViewsBackOnTop(shown, *asked); }];" in change, True)
    asked_fn = src[src.index("std::shared_ptr<WindowsAsAsked> windowsAsAsked("):]
    asked_fn = asked_fn[:asked_fn.index("\n}\n")]
    check("...of the presenter's window and every window of the guest's",
          ("note(me.viewIfLoaded.window);" in asked_fn,
           "for (void* w : guest_windows) note((UIWindow*)w);" in asked_fn),
          (True, True))
    back = src[src.index("void laterViewsBackOnTop(UIViewController* shown, const WindowsAsAsked& asked) {"):]
    back = back[:back.index("\n}\n")]
    check("the container is the window's view the presented one is under, UIKit's own are told apart",
          ("if ([view isDescendantOfView:subviews[i]]) container = i;" in back,
           "furniture[i] = isPresentationFurniture(subviews[i]);" in back,
           "if (!before) return;" in back),
          (True, True, True))
    check("...and the core's answer is brought to the front in its order",
          "for (size_t i = 0; i < count; ++i) [window bringSubviewToFront:subviews[back[i]]];"
          in back, True)
    asked = [
        # The report: a view added under the container goes back above it.
        ("t,gl/t,gl,of,*c", "of"),
        # Nothing added; added above already; added on both sides, in order.
        ("t,gl/t,gl,*c", "none"),
        ("t,gl/t,gl,*c,of", "none"),
        ("t,gl/t,a,gl,*c,b", "a,b"),
        # UIKit's own under the container stays; no container, nothing moves;
        # a window that held nothing; and views that only changed places.
        ("t,gl/t,gl,~d,*c", "none"),
        ("t,gl/t,gl,of", "none"),
        ("/of,*c", "of"),
        ("t,gl/gl,of,~d,*c,t", "of"),
    ]
    r = subprocess.run([str(M32RUN), "--later-views", *[a for a, _ in asked]],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("only the guest's later views, all of them in order, and only when one is underneath",
          [got.get(a) for a, _ in asked], [want for _, want in asked])


@tier("local")
def check_the_status_bar_frame_is_the_eras() -> None:
    """-[UIApplication statusBarFrame] answers the bar's rectangle on the guest's screen.

    Today's UIKit answers CGRectNull for it, an origin at infinity. An app
    delegate that makes room for the bar by setting each of its views' y to
    the frame's origin plus its height put every full-screen view it had at
    y = infinity, and all that showed was a white window; a dozen more apps
    in the corpus were handed the same rectangle.

    A device of the era answered {0, 0, width, 20} with the bar showing and
    CGRectZero with it hidden, and before iOS 8, under a landscape interface,
    the strip the bar covers on the screen that stayed upright. The rule is
    guestStatusBarFrame, asked by **m32run --statusbar** for the screens of
    the era; IOS32_STATUS_BAR_FRAME=0 is the arm in which it answers nothing
    and UIKit's rectangle reaches the guest.
    """
    print("\nthe status bar's frame is the era's")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    arm = src[src.index('        if (embedded_ && !super && stret && '
                        'strcmp(sel_name, "statusBarFrame") == 0 &&'):]
    arm = arm[:arm.index("\n        }\n")]
    check("a guest's -statusBarFrame is answered from its own screen, orientation and word",
          ('classDescendsFrom(receiverNativeClass(), objc_getClass("UIApplication"))) {' in arm,
           "const char* bounds = screenBoundsOverride();" in arm,
           "guestStatusBarFrame(hidden, w, h, hostInterfaceOrientation()," in arm,
           "guestLinkedSdkTold() >= 8.0, r)) {" in arm,
           "memory_.writeBytes(c.r[0], r, sizeof r);" in arm),
          (True,) * 5)
    check("...the word being its last -setStatusBarHidden:, and its Info.plist's until then",
          ("const bool hidden = !guestShowsTheStatusBarNow();" in arm
           and "return status_bar_set_hidden_ >= 0 ? status_bar_set_hidden_ == 0 : "
               "!guestHidesTheStatusBar();" in src,
           "status_bar_set_hidden_ = (interpreter.cpu().r[2] & 0xff) ? 1 : 0;" in src,
           "int status_bar_set_hidden_ = -1;" in hdr), (True, True, True))
    names = src[src.index('        "statusBarOrientation",\n'):][:400]
    check("the four selectors are among the names the special cases are asked for",
          [n for n in ("statusBarFrame", "setStatusBarHidden:", "setStatusBarHidden:animated:",
                       "setStatusBarHidden:withAnimation:") if f'"{n}",' not in names], [])
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def rows(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_STATUS_BAR_FRAME", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--statusbar"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --statusbar failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("the status bar's frame, as the guest's era answered it"):]
        return {k.strip(): v.strip() for k, v in re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)}

    on = rows({})
    off = rows({"IOS32_STATUS_BAR_FRAME": "0"})
    check("upright, the bar is twenty points across the top of the screen",
          (on.get("a phone, upright"), on.get("a tall phone, upright"), on.get("an iPad, upright")),
          ("{0, 0, 320, 20}", "{0, 0, 320, 20}", "{0, 0, 768, 20}"))
    check("hidden, it is CGRectZero",
          (on.get("a phone, the bar hidden"), on.get("an iPad, landscape left, hidden")),
          ("{0, 0, 0, 0}", "{0, 0, 0, 0}"))
    check("before iOS 8 a landscape interface has it down a side of the upright screen",
          (on.get("a phone, landscape right, before iOS 8"),
           on.get("a phone, landscape left, before iOS 8"),
           on.get("an iPad, landscape right, before iOS 8"),
           on.get("a phone, upside down, before iOS 8")),
          ("{300, 0, 20, 480}", "{0, 0, 20, 480}", "{748, 0, 20, 1024}", "{0, 460, 320, 20}"))
    check("a screen that follows the interface, or is told the long side across, has it on top",
          (on.get("a phone told a landscape screen"), on.get("a phone, landscape, from iOS 8"),
           on.get("a phone, upright screen, landscape, from iOS 8")),
          ("{0, 0, 480, 20}", "{0, 0, 568, 20}", "{0, 0, 320, 20}"))
    check("IOS32_STATUS_BAR_FRAME=0 answers nothing",
          (len(off), set(off.values())), (14, {"not answered"}))
    # What an iPhone 5 told an app's delegate the bar would be as it was turned.
    told = {(line[:3], line.split()[1]): re.search(r"delegate willFrame (\S+) (\S+) \(", line).groups()
            for line in (ROOT / "tests/data/device_turn_order_iphone5_ios9.txt").read_text().splitlines()
            if not line.startswith("#")}

    def as_told(row: str) -> tuple[str, str]:
        x, y, w, h = on.get(row, "{?, ?, ?, ?}").strip("{}").split(", ")
        return f"{x},{y}", f"{w}x{h}"

    check("an iPhone 5 of iOS 9 told apps linked against 4.3 and 7.0 the same strips, and one against 8.0 the top",
          [told[sdk, turn] for sdk in ("4.3", "7.0") for turn in ("toLandscape", "toTheOther", "toPortrait")]
          + [told["8.0", "toLandscape"]],
          [as_told(f"a tall phone, {way}") for way in ("landscape right, before iOS 8", "landscape left, before iOS 8",
                                                       "upright")] * 2
          + [as_told("a phone, landscape, from iOS 8")])
    settings = src[src.index("bool ObjCBridge::statusBarFrameIn(int orientation, float out[4]) {"):]
    settings = settings[:settings.index("\n}\n")]
    check("a turn tells of the frame in either orientation by the same rule, and nothing of a bar that is hidden",
          ("if (!guestShowsTheStatusBarNow() || !bounds" in settings,
           "const bool follows = guestLinkedSdkTold() >= 8.0;" in settings,
           "return guestStatusBarFrame(false, w, h, orientation, follows, out);" in settings), (True, True, True))


@tier("anywhere")
def check_the_guests_status_bar_word_reaches_the_launcher() -> None:
    """The guest hiding or showing its status bar reaches the launcher, which hides or shows its own.

    The word is the one the guest's device read. For an app built before iOS
    7, or one whose Info.plist sets UIViewControllerBasedStatusBarAppearance
    to NO, that is its last -setStatusBarHidden: and its plist's
    UIStatusBarHidden before one. For an app built against iOS 7 or later
    that leaves the key alone, iOS 7 ignored -setStatusBarHidden: and asked
    its controllers -prefersStatusBarHidden, so the word is their answer --
    asked when a settle has given the guest's windows their roots, and when
    the guest sends -setNeedsStatusBarAppearanceUpdate, then and there, while
    its turn is held for that send -- and the plist's until one is known. The
    bridge calls the hook when, and only when, that word changes; the host's
    hook says it in the log and runs the launcher's handler on the main
    queue. -statusBarFrame and the archived-view rule keep their word.

    The answer is read as the byte a guest's BOOL is (GuestBOOL), and a
    controller whose -prefersStatusBarHidden is still the framework's is
    asked nothing: check_the_controller_that_decides_the_bar_is_found_as_uikit_finds_it
    runs the walk. The style the guest's bar had -- its last
    -setStatusBarStyle:, its plist's UIStatusBarStyle -- is noted too, for
    the look of the host's bar laid over the guest's. Every name the new
    arms test is in the special cases' gate, and the bridge's plist answers
    are written before the flag that says they were asked, since the
    launcher asks them on the main thread beside the guest's own threads.
    """
    print("\nthe guest's status bar word reaches the launcher")
    src = read_source("core/src/bridge/objc_bridge.mm")
    hdr = read_source("core/include/ios32/objc_bridge.h")
    arm = src[src.index('            (strcmp(sel_name, "setStatusBarHidden:") == 0 ||'):]
    arm = arm[:arm.index("\n        }\n")]
    check("the arm reads the host's word before it notes the new one, and has the hook called only on a change",
          ("const bool showed = guestShowsItsBarToTheHost();\n"
           "            status_bar_set_hidden_ = (interpreter.cpu().r[2] & 0xff) ? 1 : 0;\n"
           "            tellTheHostIfItsBarWordChanged(showed);" in arm,
           "void ObjCBridge::tellTheHostIfItsBarWordChanged(bool showed) {\n"
           "    const bool shows = guestShowsItsBarToTheHost();\n"
           "    if (shows != showed && g_status_bar_hook && hostBarFollowsTheGuest()) g_status_bar_hook(shows);\n}"
           in src),
          (True, True))
    word = src[src.index("bool ObjCBridge::guestShowsItsBarToTheHost() {"):]
    word = word[:word.index("\n}\n")]
    by = src[src.index("bool ObjCBridge::guestBarIsItsControllers() {"):]
    by = by[:by.index("\n}\n")]
    check("the host's word is the controllers' for an iOS 7 guest that leaves the plist's key alone, the plist's "
          "until they answer, and the old word for any other",
          ("if (!guestBarIsItsControllers()) return guestShowsTheStatusBarNow();" in word,
           "return controllers_hide_bar_ >= 0 ? controllers_hide_bar_ == 0 : !guestHidesTheStatusBar();" in word,
           "if (guestDrawsBehindItsBars()) {" in by,
           '@"UIViewControllerBasedStatusBarAppearance"' in by,
           "by = !([based respondsToSelector:@selector(boolValue)] && ![based boolValue]);" in by,
           # -statusBarFrame and the archived view keep the old word.
           "const bool hidden = !guestShowsTheStatusBarNow();" in src,
           "b && b->guestShowsTheStatusBarNow()," in src),
          (True, True, True, True, True, True, True))
    needs = src[src.index('        if (embedded_ && !stret && strcmp(sel_name, "setNeedsStatusBarAppearanceUpdate") == 0 &&'):]
    needs = needs[:needs.index("\n        }\n")]
    check("-setNeedsStatusBarAppearanceUpdate has the controllers asked in the send, the turn held, only where "
          "the launcher's bar follows the guest; from a worker on the main thread with the turn taken, one "
          "question at a time; and goes on to UIKit",
          ('strcmp(sel_name, "setNeedsStatusBarAppearanceUpdate") == 0 &&\n'
           "            hostBarFollowsTheGuest() &&\n"
           '            classDescendsFrom(receiverNativeClass(), objc_getClass("UIViewController")) &&\n'
           "            guestBarIsItsControllers()) {" in needs,
           "if ([NSThread isMainThread]) {\n"
           "                const bool showed = guestShowsItsBarToTheHost();\n"
           "                askTheControllersAboutTheBar();\n"
           "                tellTheHostIfItsBarWordChanged(showed);" in needs,
           "} else if (!bar_ask_pending_.exchange(true)) {" in needs,
           _in_order_text(needs, "bar_ask_pending_ = false;",
                          "if (shut_down_ || died_ || !hostBarFollowsTheGuest()) return;",
                          "GuestTurn turn(*this, 0.25);\n                    if (!turn.held()) return;"),
           "result.handled" in needs),
          (True, True, True, True, False))
    style = src[src.index('            (strcmp(sel_name, "setStatusBarStyle:") == 0 ||'):]
    style = style[:style.index("\n        }\n")]
    styled = src[src.index("int ObjCBridge::guestStatusBarStyleNow() {"):]
    styled = styled[:styled.index("\n}\n")]
    check("...and the style is its last -setStatusBarStyle: in either spelling, else its plist's",
          ('strcmp(sel_name, "setStatusBarStyle:animated:") == 0) &&' in style,
           "status_bar_style_set_ = static_cast<int>(interpreter.cpu().r[2]);" in style,
           "if (status_bar_style_set_ >= 0) return status_bar_style_set_;" in styled,
           '@"UIStatusBarStyle"' in styled and "statusBarStyleNamed(" in styled),
          (True, True, True, True))
    gate = src[src.index("static bool msgSendSpecialName(const char* n) {"):]
    gate = gate[:gate.index("\n}\n")]
    check("the new arms' names are in the special cases' gate",
          [n for n in ("setStatusBarStyle:", "setStatusBarStyle:animated:", "setNeedsStatusBarAppearanceUpdate")
           if f'"{n}",' not in gate], [])
    ask = src[src.index("void ObjCBridge::askTheControllersAboutTheBar() {"):]
    ask = ask[:ask.index("\n}\n")]
    walk = src[src.index("static bool barHiddenByController(UIViewController* vc, bool (^guestOwns)(id, SEL)) {"):]
    walk = walk[:walk.index("\n}\n")]
    check("the controllers are asked on the main thread, only where the launcher's bar follows the guest, not "
          "from inside their own answer, from the key window's root or a larger rooted window above it, "
          "through the walk; the guest's own code is what owns a method; the answer is the guest's byte; a "
          "change is said",
          ("if (![NSThread isMainThread] || asking_about_the_bar_ || !hostBarFollowsTheGuest() ||\n"
           "        !guestBarIsItsControllers())\n        return;" in ask,
           "UIWindow* key = (UIWindow*)key_window_;" in ask
           and "if (!shows || (w.windowLevel > shows.windowLevel &&" in ask,
           "return guestImplements((void*)obj, sel_getName(sel));" in ask,
           "UIViewController* vc = controllerDecidingTheBar(shows.rootViewController, guestIsPad(), owns);" in ask
           and _in_order_text(ask, "asking_about_the_bar_ = true;", "controllerDecidingTheBar(",
                              "barHiddenByController(", "asking_about_the_bar_ = false;"),
           "if (controllers_hide_bar_ == (hides ? 1 : 0)) return;" in ask,
           "the guest's controllers %s its status bar now: a %s answers%s" in ask,
           "if (!vc || !guestOwns(vc, sel)) return false;" in walk,
           "return ((GuestBOOL (*)(id, SEL))objc_msgSend)(vc, sel) != 0;" in walk,
           "(BOOL (*)(id, SEL))" in walk + ask),
          (True, True, True, True, True, True, True, True, False))
    hides = src[src.index("bool ObjCBridge::guestHidesTheStatusBar() {"):]
    hides = hides[:hides.index("\n}\n")]
    behind = src[src.index("bool ObjCBridge::guestDrawsBehindItsBars() {"):]
    behind = behind[:behind.index("\n}\n")]
    check("the plist's answers are written before the flag that says they were asked",
          (hides.index("status_bar_hidden_ = [hidden") < hides.index("status_bar_asked_ = true;"),
           behind.index("behind_bars_ = linkedSdkOf(") < behind.index("behind_bars_asked_ = true;"),
           by.index("bar_by_controllers_ = by;") < by.index("bar_by_controllers_asked_ = true;")),
          (True, True, True))
    check("...a hook declared beside the chrome's, null for a host with no bar of its own",
          ("void setGuestStatusBarHook(void (*hook)(bool shows));" in hdr,
           "void (*g_status_bar_hook)(bool shows) = nullptr;" in src,
           "void setGuestStatusBarHook(void (*hook)(bool shows)) { g_status_bar_hook = hook; }" in src),
          (True, True, True))
    rt = read_source("core/host/guest_runtime.mm")
    api = read_source("core/host/guest_runtime.h")
    hook = rt[rt.index("void onGuestStatusBar(bool shows) {"):]
    hook = hook[:hook.index("\n}\n")]
    check("the host's hook says it, and runs the launcher's handler on the main queue",
          ('logf("ios32: the guest %s its status bar now", shows ? "shows" : "hides");' in hook,
           "if (!g_status_bar_handler) return;" in hook,
           "dispatch_async(dispatch_get_main_queue(), ^{ handler(shows ? YES : NO); });" in hook,
           "setGuestStatusBarHook(onGuestStatusBar);" in rt,
           0 <= rt.find("setGuestChromeHook(onGuestChrome);") < rt.find("setGuestStatusBarHook(onGuestStatusBar);")
           < rt.find("    g_session = s;\n")),
          (True, True, True, True, True))
    check("...left by the launcher as the other handlers are",
          ("+ (void)setStatusBarHandler:(nullable void (^)(BOOL shows))handler;" in api,
           "+ (void)setStatusBarHandler:(void (^)(BOOL))handler {\n    [g_status_bar_handler release];\n"
           "    g_status_bar_handler = [handler copy];\n}" in rt),
          (True, True))
    now = rt[rt.index("+ (BOOL)guestShowsTheStatusBarNow {"):]
    now = now[:now.index("\n}\n")]
    asks = rt[rt.index("+ (void)askTheGuestAboutItsStatusBar {"):]
    asks = asks[:asks.index("\n}\n")]
    before = rt[rt.index("+ (BOOL)guestHidesTheStatusBarFor:(Ios32AppEntry*)app {"):]
    before = before[:before.index("\n}\n")]
    check("the runtime answers the host's word while the guest runs, YES with none, asks the controllers on the "
          "main thread with the turn, and reads the plist's word before a launch",
          ("+ (BOOL)guestShowsTheStatusBarNow;" in api,
           "if (!s || !s->bridge) return YES;" in now,
           "return s->bridge->guestShowsItsBarToTheHost() ? YES : NO;" in now,
           "+ (void)askTheGuestAboutItsStatusBar;" in api,
           _in_order_text(asks, "if (!ios32::hostBarFollowsTheGuest()) return;",
                          "if (!s || !s->bridge || ![NSThread isMainThread]) return;", "GuestTurn turn("),
           "GuestTurn turn(*b, 0.25);\n    if (!turn.held()) return;" in asks,
           _in_order_text(asks, "const bool showed = b->guestShowsItsBarToTheHost();",
                          "b->askTheControllersAboutTheBar();", "b->tellTheHostIfItsBarWordChanged(showed);"),
           "+ (BOOL)guestHidesTheStatusBarFor:(nullable Ios32AppEntry *)app;" in api,
           'id hidden = guestInfoValue(info, @"UIStatusBarHidden");' in before),
          (True, True, True, True, True, True, True, True, True))
    flag = src[src.index("std::atomic<bool> g_host_bar_follows{false};"):][:400]
    rotation = read_source("core/host/guest_runtime/runtime_rotation.mm")
    stop = rotation[rotation.index("+ (void)stop {"):]
    stop = stop[:stop.index("\n}\n")]
    hdr_bridge = read_source("core/include/ios32/objc_bridge/sends_classes.h")
    check("the flag that the launcher's bar follows the guest is false until the launcher says, set through the "
          "runtime and false again at the stop; the answers the launcher reads beside the guest's threads have "
          "atomic flags",
          ("void setHostBarFollowsTheGuest(bool follows);" in hdr and "bool hostBarFollowsTheGuest();" in hdr,
           "g_host_bar_follows.store(follows, std::memory_order_release);" in flag,
           "return g_host_bar_follows.load(std::memory_order_acquire);" in flag,
           "+ (void)setHostBarFollowsTheGuest:(BOOL)follows;" in api,
           "ios32::setHostBarFollowsTheGuest(false);" in stop,
           [f for f in ("status_bar_asked_", "bar_by_controllers_asked_", "status_bar_style_asked_",
                        "behind_bars_asked_") if f"std::atomic<bool> {f}{{false}};" not in hdr_bridge],
           "std::atomic<bool> bar_ask_pending_{false};" in hdr_bridge),
          (True, True, True, True, True, [], True))
    styles = src[src.index("static void Ios32PresentFullScreen(UIViewController* vc) {"):]
    styles = styles[:styles.index("\n}\n")]
    check("the style a guest asked a presentation in is kept before it is made full screen, and kept again only "
          "where it is not this side's own full screen",
          ("if (style != UIModalPresentationFullScreen ||\n"
           "        !objc_getAssociatedObject(vc, &kIos32AskedPresentationStyle)) {" in styles,
           _in_order_text(styles, "objc_setAssociatedObject(vc, &kIos32AskedPresentationStyle, @(style),",
                          "vc.modalPresentationStyle = UIModalPresentationFullScreen;")),
          (True, True))
    chrome = read_source("ios32/GuestChrome.swift")
    settle = chrome[chrome.index("    static func settleGuestWindows() {"):]
    settle = settle[:settle.index("\n    }\n")]
    check("...and the launcher has them asked when a settle has given the windows their roots",
          _in_order_text(settle, "adoptGuestRoots()", "Ios32Runtime.askTheGuestAboutItsStatusBar()"), True)


def _in_order_text(text: str, *parts: str) -> bool:
    """Whether every part is in the text, each after the one before it."""
    at = [text.find(p) for p in parts]
    return min(at) >= 0 and at == sorted(at)


_BAR_WALK_DRIVER = r"""// Written by tests/checks/objc_guest.py, check_the_controller_that_decides_the_bar_is_found_as_uikit_finds_it:
// the bridge's walk to the controller that decides a guest's status bar, and
// its answer, cut from core/src/bridge/objc_bridge/selectors_slots_settings.mm
// and run against Mac Catalyst's UIKit with classes made at run time, as the
// bridge makes every class of the guest's.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <cstdio>
#include <string>
#include <vector>
#include "ios32/framework_object.h"

// The style the guest asked for, kept by Ios32PresentFullScreen in the bridge.
static char kIos32AskedPresentationStyle;

namespace ios32 {
typedef unsigned char GuestBOOL;
//@@CUT@@
}  // namespace ios32

static NSMutableArray* g_guests;
static std::vector<std::string> g_sent;
static int g_framework_asked = 0;

static Class guestClass(const char* name, Class super) {
    Class c = objc_allocateClassPair(super, name, 0);
    objc_registerClassPair(c);
    [g_guests addObject:c];
    return c;
}

static void give(Class c, SEL sel, id block, const char* types) {
    class_addMethod(c, sel, imp_implementationWithBlock(block), types);
}

// A guest's -prefersStatusBarHidden, answering the byte its trampoline hands
// back for a method the guest spells `c`: any byte, 2 as readily as 1.
static void answers(Class c, signed char byte) {
    std::string name = class_getName(c);
    give(c, @selector(prefersStatusBarHidden), ^signed char(id self) {
        g_sent.push_back(name + " -prefersStatusBarHidden");
        return byte;
    }, "c@:");
}

static bool guestOwns(id obj, SEL sel) {
    for (Class c = object_getClass(obj); c && [g_guests indexOfObjectIdenticalTo:c] != NSNotFound;
         c = class_getSuperclass(c)) {
        unsigned n = 0;
        Method* m = class_copyMethodList(c, &n);
        bool found = false;
        for (unsigned i = 0; i < n; ++i) found = found || method_getName(m[i]) == sel;
        free(m);
        if (found) return true;
    }
    return false;
}

static void ask(const char* what, UIViewController* root, bool pad = true) {
    g_sent.clear();
    bool (^owns)(id, SEL) = ^bool(id obj, SEL sel) { return guestOwns(obj, sel); };
    UIViewController* vc = ios32::controllerDecidingTheBar(root, pad, owns);
    const bool hidden = ios32::barHiddenByController(vc, owns);
    std::string sent;
    for (const std::string& s : g_sent) sent += (sent.empty() ? "" : ", ") + s;
    printf("%s: %s by %s; sent %s\n", what, hidden ? "hidden" : "shown",
           vc ? object_getClassName(vc) : "nothing", sent.empty() ? "nothing" : sent.c_str());
}

int main() {
    @autoreleasepool {
        g_guests = [[NSMutableArray alloc] init];
        // UIKit's own answer, counted: a controller whose method is still the
        // framework's is to be asked nothing.
        Method own = class_getInstanceMethod([UIViewController class], @selector(prefersStatusBarHidden));
        IMP was = method_getImplementation(own);
        method_setImplementation(own, imp_implementationWithBlock(^BOOL(id self) {
            ++g_framework_asked;
            return ((BOOL (*)(id, SEL))was)(self, @selector(prefersStatusBarHidden));
        }));

        Class hides = guestClass("GuestHides", [UIViewController class]);
        answers(hides, 2);
        Class wide = guestClass("GuestShows", [UIViewController class]);
        answers(wide, 0);
        Class plain = guestClass("GuestPlain", [UIViewController class]);
        Class container = guestClass("GuestContainer", [UIViewController class]);
        answers(container, 0);
        UIViewController* child = [[hides alloc] init];
        give(container, @selector(childViewControllerForStatusBarHidden), ^id(id self) {
            g_sent.push_back("GuestContainer -childViewControllerForStatusBarHidden");
            return child;
        }, "@@:");
        Class odd = guestClass("GuestOddContainer", [UIViewController class]);
        answers(odd, 2);
        NSObject* notAController = [[NSObject alloc] init];
        give(odd, @selector(childViewControllerForStatusBarHidden), ^id(id self) {
            g_sent.push_back("GuestOddContainer -childViewControllerForStatusBarHidden");
            return notAController;
        }, "@@:");
        Class presenting = guestClass("GuestPresenting", [UIViewController class]);
        answers(presenting, 2);
        // Presented by a guest that never chose a style: the bridge keeps
        // today's "automatic", the era's full screen.
        UIViewController* over = [[wide alloc] init];
        objc_setAssociatedObject(over, &kIos32AskedPresentationStyle, @(UIModalPresentationAutomatic),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        give(presenting, @selector(presentedViewController), ^id(id self) { return over; }, "@@:");
        Class leaving = guestClass("GuestLeaving", [UIViewController class]);
        answers(leaving, 0);
        give(leaving, @selector(isBeingDismissed), ^BOOL(id self) { return YES; }, "c@:");
        Class presentingLeaving = guestClass("GuestPresentingOneLeaving", [UIViewController class]);
        answers(presentingLeaving, 1);
        UIViewController* goes = [[leaving alloc] init];
        objc_setAssociatedObject(goes, &kIos32AskedPresentationStyle, @(UIModalPresentationAutomatic),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        give(presentingLeaving, @selector(presentedViewController), ^id(id self) { return goes; }, "@@:");

        ask("a root that answers the byte 2", [[hides alloc] init]);
        ask("a root that answers 0", [[wide alloc] init]);
        ask("a root of the guest's with no answer of its own", [[plain alloc] init]);
        printf("the framework's own answer was asked %d times\n", g_framework_asked);
        ask("a container that names a child", [[container alloc] init]);
        ask("a container that names something no controller", [[odd alloc] init]);
        ask("a root with a controller presented over it", [[presenting alloc] init]);
        ask("a root with one presented that is going", [[presentingLeaving alloc] init]);
        UINavigationController* nav = [[UINavigationController alloc]
            initWithRootViewController:[[hides alloc] init]];
        ask("a navigation controller of UIKit's with the guest's on top", nav);

        // What a guest presented, as it asked for it -- the bridge then makes
        // every presentation full screen, and keeps the style asked for.
        auto presents = [&](const char* name, UIViewController* shown) {
            Class c = guestClass(name, [UIViewController class]);
            answers(c, 2);
            give(c, @selector(presentedViewController), ^id(id self) { return shown; }, "@@:");
            return (UIViewController*)[[c alloc] init];
        };
        auto asked = [](UIViewController* vc, UIModalPresentationStyle style) {
            objc_setAssociatedObject(vc, &kIos32AskedPresentationStyle, @(style),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            vc.modalPresentationStyle = UIModalPresentationFullScreen;
            return vc;
        };
        UIViewController* sheet = asked([[wide alloc] init], UIModalPresentationFormSheet);
        UIViewController* underSheet = presents("GuestUnderASheet", sheet);
        ask("an iPad's form sheet over a root that hides", underSheet);
        ask("...the same on a phone, where a sheet covered the screen", underSheet, false);
        UIViewController* full = asked([[wide alloc] init], UIModalPresentationFullScreen);
        ask("a full-screen presentation as asked", presents("GuestUnderFullScreen", full));
        UIViewController* capturing = asked([[wide alloc] init], UIModalPresentationPageSheet);
        capturing.modalPresentationCapturesStatusBarAppearance = YES;
        ask("a page sheet that captures the bar", presents("GuestUnderACapturingSheet", capturing));
        UIViewController* pop = asked([[wide alloc] init], UIModalPresentationPopover);
        ask("a popover, on a phone too", presents("GuestUnderAPopover", pop), false);
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"t" message:@"m"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        // Kept as full screen, which is what this side would have made of it:
        // an alert never takes the bar however it was presented.
        objc_setAssociatedObject(alert, &kIos32AskedPresentationStyle, @(UIModalPresentationFullScreen),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ask("an alert, on a phone too", presents("GuestUnderAnAlert", alert), false);
        ask("no root", nil);
        printf("the framework's own answer was asked %d times in all\n", g_framework_asked);
    }
    return 0;
}
"""


@tier("mac")
def check_the_controller_that_decides_the_bar_is_found_as_uikit_finds_it() -> None:
    """The controller whose -prefersStatusBarHidden decides a guest's bar is found as UIKit found it.

    From the root of the window that shows the bar: the highest controller
    presented over it that takes the bar as iOS 7 had one take it -- asked
    full screen (the style the guest asked for, which the bridge keeps before
    it makes every presentation full screen), or capturing the bar's
    appearance, or a form or page sheet on a phone; never a form sheet on an
    iPad, a popover or an alert, and not one that is going -- then the child a
    container names with
    -childViewControllerForStatusBarHidden -- the guest's method where the
    guest has one, UIKit's otherwise, which for a navigation controller is
    the one on top -- and a child that is no controller is no answer. The
    answer is that controller's own method, any byte not zero being yes; a
    controller whose method is still the framework's answers no and is asked
    nothing, UIKit's own answer being today's. The two functions are cut
    from the bridge as they stand and run against Mac Catalyst's UIKit, with
    classes made at run time as the bridge makes the guest's, and with
    UIKit's own -prefersStatusBarHidden counting the times it is asked.
    """
    print("\nthe controller that decides the bar is found as UIKit finds it")
    src = read_source("core/src/bridge/objc_bridge.mm")
    try:
        at = src.index("static bool presentedTakesTheBar(UIViewController* over, bool pad) {")
        cut = src[at:src.index("\n}\n", src.index("static bool barHiddenByController(")) + 3]
    except ValueError:
        check("the walk is where the cut looks for it", False, True)
        return
    sdk = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                         capture_output=True, text=True).stdout.strip()
    frameworks = f"{sdk}/System/iOSSupport/System/Library/Frameworks"
    with tempfile.TemporaryDirectory() as tmp:
        program = Path(tmp) / "walk.mm"
        program.write_text(_BAR_WALK_DRIVER.replace("//@@CUT@@", cut))
        exe = Path(tmp) / "walk"
        try:
            built = subprocess.run(
                ["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-w",
                 "-target", f"{platform.machine()}-apple-ios17.0-macabi", "-isysroot", sdk,
                 "-iframework", frameworks, "-F", frameworks, f"-I{ROOT / 'core/include'}",
                 "-framework", "UIKit", "-framework", "Foundation", "-o", str(exe), str(program)],
                capture_output=True, text=True, timeout=600)
            ran = (subprocess.run([str(exe)], capture_output=True, text=True, timeout=120)
                   if built.returncode == 0 else None)
        except subprocess.TimeoutExpired:
            built, ran = None, None
    check("built and run: the presented controller, a container's child by the guest's method or UIKit's, "
          "not a child that is no controller nor one that is going; the guest's byte; the framework asked "
          "nothing",
          (built.returncode if built else "timed out", built.stderr.strip()[-1500:] if built else "",
           ran.stdout.splitlines() if ran else None),
          (0, "", [
              "a root that answers the byte 2: hidden by GuestHides; sent GuestHides -prefersStatusBarHidden",
              "a root that answers 0: shown by GuestShows; sent GuestShows -prefersStatusBarHidden",
              "a root of the guest's with no answer of its own: shown by GuestPlain; sent nothing",
              "the framework's own answer was asked 0 times",
              "a container that names a child: hidden by GuestHides; sent GuestContainer "
              "-childViewControllerForStatusBarHidden, GuestHides -prefersStatusBarHidden",
              "a container that names something no controller: hidden by GuestOddContainer; sent "
              "GuestOddContainer -childViewControllerForStatusBarHidden, GuestOddContainer -prefersStatusBarHidden",
              "a root with a controller presented over it: shown by GuestShows; sent GuestShows "
              "-prefersStatusBarHidden",
              "a root with one presented that is going: hidden by GuestPresentingOneLeaving; sent "
              "GuestPresentingOneLeaving -prefersStatusBarHidden",
              "a navigation controller of UIKit's with the guest's on top: hidden by GuestHides; sent GuestHides "
              "-prefersStatusBarHidden",
              "an iPad's form sheet over a root that hides: hidden by GuestUnderASheet; sent GuestUnderASheet "
              "-prefersStatusBarHidden",
              "...the same on a phone, where a sheet covered the screen: shown by GuestShows; sent GuestShows "
              "-prefersStatusBarHidden",
              "a full-screen presentation as asked: shown by GuestShows; sent GuestShows -prefersStatusBarHidden",
              "a page sheet that captures the bar: shown by GuestShows; sent GuestShows -prefersStatusBarHidden",
              "a popover, on a phone too: hidden by GuestUnderAPopover; sent GuestUnderAPopover "
              "-prefersStatusBarHidden",
              "an alert, on a phone too: hidden by GuestUnderAnAlert; sent GuestUnderAnAlert -prefersStatusBarHidden",
              "no root: shown by nothing; sent nothing",
              "the framework's own answer was asked 0 times in all"]))


@tier("mac")
def check_a_plain_controllers_view_is_made_upright() -> None:
    """The view UIKit makes for a plain UIViewController is the upright screen.

    A view nobody gave a size to is one UIKit made, the size of the real
    screen, and fitControllerView gives it the guest's: the surface the guest
    draws into, which is the long side across for a landscape app the host is
    turned for. On a device before iOS 6, -loadView made that view at the
    application frame, upright, and a controller's view was turned only where
    the controller accepted the orientation -- UIViewController's own answer
    was portrait and no other. So the view of a controller of the framework's
    own class stayed 320x480 in a landscape app, and a guest that makes its GL
    view from that view's bounds made it upright, once, and drew its own turn
    into it.

    Given the surface's 480x320, a guest made its GL view 480x320; the settle
    then found a controller that refuses the turn, gave the app the upright
    screen it has on a device, and the GL view was made again 320x480. Its
    surface code -- a sample's of the day -- binds the framebuffer it has just
    deleted when it makes the surface a second time, and every draw after
    that went to no framebuffer at all.

    Which views are made upright is a pure function, asked through **m32run
    --plain-view**; IOS32_PLAIN_VIEW_UPRIGHT=0 gives every view the surface's
    size.
    """
    print("\na plain controller's view is made upright")
    src = read_source("core/src/bridge/objc_bridge.mm")
    fit = src[src.index("void ObjCBridge::fitControllerView(void* receiver) {"):]
    fit = fit[:fit.index("\n}\n")]
    asked_at = fit.find(
        "aPlainControllersViewIsUpright([(id)receiver class] == [UIViewController class],\n"
        "                                       guestLinkedSdkTold(), screenBoundsUpright())) {")
    check("fitControllerView asks of a controller of the framework's own class, by the guest's SDK and what its screen answers",
          (asked_at >= 0, fit.count("aPlainControllersViewIsUpright(")), (True, 1))
    check("...only for a view UIKit made, which is the size of the real screen or of the scene",
          (0 <= fit.find("if (!either_way(screen) && !either_way(scene)) return;") < asked_at,
           "CGSizeEqualToSize(have, CGSizeMake(s.height, s.width));" in fit),
          (True, True))
    check("...and gives it the upright screen the guest is told, before the frame is set",
          (0 <= asked_at < fit.find("const char* upright = screenBoundsOverride();")
           < fit.find("want_w = up_w;") < fit.find("want_h = up_h;")
           < fit.find("view.frame = CGRectMake(0, 0, want_w, want_h);"),
           fit.count("view.frame =")),
          (True, 1))
    upright = [
        # A guest of iPhone OS 2 to iOS 5 handed the landscape screen, whose
        # screen still answers upright; one whose bundle names no SDK is older
        # than the key.
        "plain/3.0/upright",
        "plain/4.3/upright",
        "plain/5.1/upright",
        "plain/0/upright",
    ]
    surface = [
        # From iOS 6 the plist and the controller's mask decided, and a plain
        # controller was turned with its app.
        "plain/6.0/upright",
        "plain/7.1/upright",
        # A screen that answers as the surface is: an upright app, an app that
        # turns its own world on the upright screen, one built since iOS 8.
        "plain/3.0/surface",
        "plain/5.1/surface",
        "plain/8.0/surface",
        # A class of the guest's answers the rotation question itself.
        "own/3.0/upright",
        "own/5.1/upright",
        "own/6.0/surface",
    ]
    asked = upright + surface
    r = subprocess.run([str(M32RUN), "--plain-view", *asked],
                       capture_output=True, text=True, timeout=30)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("m32run --plain-view: the framework's own class, before iOS 6, on a screen that answers upright, and no other",
          [got.get(a) for a in asked], ["upright"] * len(upright) + ["surface"] * len(surface))
    env = dict(os.environ, IOS32_PLAIN_VIEW_UPRIGHT="0")
    r = subprocess.run([str(M32RUN), "--plain-view", *asked],
                       capture_output=True, text=True, timeout=30, env=env)
    got = {line.split("\t")[0]: line.split("\t")[1]
           for line in r.stdout.strip().splitlines() if "\t" in line}
    check("...and IOS32_PLAIN_VIEW_UPRIGHT=0 gives every one the surface's size",
          [got.get(a) for a in asked], ["surface"] * len(asked))
    doc = (ROOT / "docs" / "debugging.md").read_text()
    check("...which docs/debugging.md says",
          "- `IOS32_PLAIN_VIEW_UPRIGHT=0` gives the view UIKit makes for a plain" in doc, True)
